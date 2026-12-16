/// 0600, because a session is a transcript of everything you did.
///
/// It is not a secret store — nothing in it is encrypted — but it holds file contents
/// the agent read, command output, and whatever you pasted, and it is written into the
/// PROJECT DIRECTORY, which on a shared machine or a laptop with several accounts is
/// world-readable by default. Measured before this: `sessions/*.jsonl` came out
/// `-rw-r--r--`.
///
/// The directory gets 0700 for the same reason: a 0755 directory leaks the NAMES of
/// every session you have had, and with the files at 0644 those names were enough to
/// read all of them.
///
/// `auth.json` was already written 0600 (`config.zig`), so the principle was already in
/// the repo and this one file was simply outside it.
pub const session_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(0o600));
pub const sessions_dir_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(0o700));

/// Base directory for session files (default "sessions", override with setSessionsDir).
///
/// `setSessionsDir` COPIES into a static buffer: the string comes from an arena that
/// dies, and the pointer must stay valid. The buffer is sized for max_path_bytes.
pub var sessions_dir: []const u8 = "sessions";
var sessions_dir_buf: [std.fs.max_path_bytes]u8 = undefined;

pub fn setSessionsDir(dir: []const u8) void {
    if (dir.len > sessions_dir_buf.len) return;
    @memcpy(sessions_dir_buf[0..dir.len], dir);
    sessions_dir = sessions_dir_buf[0..dir.len];
}

const std = @import("std");
const json_escape = @import("lib/json_escape.zig");
const sessionindex = @import("lib/sessionindex.zig");

/// The first bytes of the goal note, so it can be found again and replaced.
pub const goal_note_marker = "\u{1}ZODE-GOAL\u{1}";
const chat = @import("chat.zig");
const cache_stats = @import("cache_stats.zig");
const cost_mod = @import("lib/cost.zig");
const zjsonl = @import("lib/zjsonl.zig");
const repeat = @import("lib/repeat.zig");
const resultcap = @import("lib/resultcap.zig");
const redact_mod = @import("lib/redact.zig");
const providers = @import("lib/providers.zig");

/// Test-only global used by the resume replay test: `resumePath` constructs
/// its own Session internally, so there is no instance to configure.
var fail_writes_for_resume: bool = false;

var redact_env: ?*const std.process.Environ.Map = null;
var redact_extra_key: []const u8 = "";
var redact_extra_keys: []const []const u8 = &.{};

pub fn setRedactionContext(env: ?*const std.process.Environ.Map, extra_key: ?[]const u8) void {
    redact_env = env;
    redact_extra_key = extra_key orelse "";
}

pub fn setRedactionExtraKeys(keys: []const []const u8) void {
    redact_extra_keys = keys;
}

pub fn redactionEnv() ?*const std.process.Environ.Map {
    return redact_env;
}

pub fn redactionExtraKey() []const u8 {
    return redact_extra_key;
}

pub fn redactionExtraKeys() []const []const u8 {
    return redact_extra_keys;
}

/// A conversation message. Efficient design:
/// - `content` is the plain text (what goes in and out of the LLM).
/// - For an assistant with tool_calls we store the raw JSON from the server
///   (`tool_calls_json`): the replay is byte-identical without re-serializing.
pub const Message = struct {
    role: Role,
    content: []const u8,
    tool_calls_json: ?[]const u8 = null,
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,

    pub const Role = enum { system, user, assistant, tool };
};

/// Scroll state of the transcript, serializable so the reader's position
/// survives a session resume. All fields are primitives (no allocations),
/// so the struct is trivial to copy and to persist as a single JSONL record.
pub const ScrollState = struct {
    /// Absolute line of the top of the view (0 = top of history).
    anchor_line: usize = 0,
    /// Pinned to the bottom: new text follows the reader down.
    follow_bottom: bool = true,
    /// Index of the first paragraph that existed when the reader scrolled away;
    /// baseline for the "N unread" counter.
    unseen_base_para: usize = 0,
    /// Whether the reader is currently away from the bottom.
    was_away: bool = false,

    /// Serializes to the JSON object fields of a scroll-state record.
    /// Written inline by `persistScrollState`; no separate buffer needed.
    pub fn writeFields(self: *const ScrollState, w: *std.Io.Writer) !void {
        try w.writeAll("{\"event\":\"scroll\",\"anchor_line\":");
        try w.print("{d}", .{self.anchor_line});
        try w.writeAll(",\"follow_bottom\":");
        try w.writeAll(if (self.follow_bottom) "true" else "false");
        try w.writeAll(",\"unseen_base_para\":");
        try w.print("{d}", .{self.unseen_base_para});
        try w.writeAll(",\"was_away\":");
        try w.writeAll(if (self.was_away) "true" else "false");
        try w.writeAll("}");
    }

    /// Parses one scroll-state JSONL record into `self`. Returns null when the
    /// line is not a scroll event or is malformed; a missing record is not an
    /// error — defaults are used and the reader starts at the bottom.
    pub fn parseFromLine(line: []const u8) ?ScrollState {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), line, .{}) catch return null;
        if (parsed != .object) return null;
        const obj = parsed.object;
        const event = obj.get("event") orelse return null;
        if (event != .string or !std.mem.eql(u8, event.string, "scroll")) return null;
        var result = ScrollState{};
        if (obj.get("anchor_line")) |v| {
            if (v == .integer) {
                result.anchor_line = @intCast(v.integer);
            }
        }
        if (obj.get("follow_bottom")) |v| {
            if (v == .bool) {
                result.follow_bottom = v.bool;
            }
        }
        if (obj.get("unseen_base_para")) |v| {
            if (v == .integer) {
                result.unseen_base_para = @intCast(v.integer);
            }
        }
        if (obj.get("was_away")) |v| {
            if (v == .bool) {
                result.was_away = v.bool;
            }
        }
        return result;
    }
};

pub const Session = struct {
    allocator: std.mem.Allocator,
    io: std.Io = undefined,
    id: [8]u8,
    /// Messages in memory (owned).
    messages: std.ArrayList(Message),
    /// File handle opened in append mode; null = session purely in memory (tests).
    file: ?std.Io.File = null,
    write_buf: [4096]u8 = undefined,
    compress_buf: [1 << 16]u8 = undefined,
    /// Reusable DEFLATE window + writer for persisted lines. Without these,
    /// every compressible message page-allocates a 64 KB window and a fresh
    /// allocating writer.
    compress_window: [std.compress.flate.max_window_len]u8 = undefined,
    compress_writer: std.Io.Writer.Allocating = undefined,
    compress_writer_ready: bool = false,
    /// Session path (owned, to show in the TUI).
    path: ?[]const u8 = null,
    fw: ?std.Io.File.Writer = null,
    /// Deterministic write-failure injection for the durability tests. A real
    /// disk-full or I/O error is not reproducible in CI; this is the same code
    /// path with a known trigger, so a lost transcript is a failing test.
    fail_writes: bool = false,

    /// Provider-reported usage for this session, persisted as metadata records
    /// in the JSONL and never sent back to the model.
    usage_stats: cache_stats.CacheStats = .{},
    /// Scroll state of the TUI transcript, serializable so the reader's
    /// position survives a session resume. `anchor_line` is the absolute line
    /// of the top of the view; `follow_bottom` pins the view to new text;
    /// `unseen_base_para` / `was_away` drive the "N unread" counter.
    scroll_state: ScrollState = .{},
    /// The skill listing has been attached to this session's prompt (once per
    /// session, at the end, outside the cacheable system prefix). Reset on
    /// config reload; not persisted to disk.
    skills_sent: bool = false,
    /// Custom title from /rename. Never overwritten by the AI. Persisted via
    /// sessionindex Meta sidecar.
    custom_title: []const u8 = "",
    /// AI-generated title (turn 3). Safe to regenerate. Persisted via
    /// sessionindex Meta sidecar.
    ai_title: []const u8 = "",
    /// Generation of ai_title (30.2): 1=turn-1 derive, 3=turn-3 AI upgrade.
    ai_title_gen: u32 = 0,
    /// Session tag (35.3), stored without leading '#'. Persisted via Meta sidecar.
    tag: []const u8 = "",
    /// Running one-line summary for session list (30.3), persisted in Meta sidecar.
    summary: []const u8 = "",
    /// 30.3: count of persisted message steps since last summary update.
    summary_steps: usize = 0,
    /// 30.3: unix seconds of last summary update (0 = never).
    summary_last_update_s: i64 = 0,
    /// 30.5: lifetime session counters (restored on resume).
    prompts_asked: u32 = 0,
    permissions_asked: u32 = 0,
    escs: u32 = 0,
    /// Active agent definition name (30.5 restore), if any.
    agent_name: []const u8 = "",
    /// 30.5: last consistency checkpoint expected message count vs actual on load.
    checkpoint_expected_messages: ?usize = null,
    checkpoint_actual_messages: usize = 0,
    consistency_mismatch: bool = false,
    /// Suppress running-summary/meta rewrites during bulk resume replay.
    suppress_summary_update: bool = false,

    /// Frozen result-cap decisions (34.2): re-applied on every turn/resume for
    /// cache-prefix stability. Persisted as a sidecar next to the session file.
    result_caps: resultcap.Caps = .{},
    /// Phase 7: compaction boundary state. When set, snapshot/wire views keep
    /// leading system messages + the summary + the most recent tail messages,
    /// avoiding re-sending summarized history after resume.
    compact_summary: ?[]const u8 = null,
    compact_tail_keep: usize = 0,
    /// Absolute index into `messages` where the preserved post-compaction
    /// tail starts, recorded when the boundary is set. Null for sidecars
    /// written before this field existed (snapshot falls back to the
    /// legacy sliding `compact_tail_keep` window for those). A count-based
    /// tail FIXED at compaction time is wrong the moment the session
    /// grows: every new message pushes the oldest preserved message out
    /// of the snapshot, uncovered by either the summary or the tail.
    compact_from: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) Session {
        return .{
            .allocator = allocator,
            .id = undefined,
            .messages = .empty,
            .result_caps = .{},
            .compact_summary = null,
            .compact_tail_keep = 0,
        };
    }

    /// Reset the per-session "skills already attached" flag so the next turn
    /// re-sends the listing. Called on config reload.
    pub fn resetSkillsSent(self: *Session) void {
        self.skills_sent = false;
    }

    /// Creates a new session on disk. Returns a heap pointer because the internal
    /// File.Writer references the write_buf of the struct itself (moving it by
    /// value would break it).
    pub fn create(allocator: std.mem.Allocator, io: std.Io) !*Session {
        const s = try allocator.create(Session);
        errdefer allocator.destroy(s);
        s.* = Session.init(allocator);
        // id: microseconds in base32 (no collisions between sessions)
        const now = std.Io.Timestamp.now(io, .real);
        const ts: u64 = @intCast(@divTrunc(now.nanoseconds, 1000));
        const names = "0123456789abcdefghjkmnpqrstvwxyz";
        var i: usize = 0;
        var v = ts;
        while (i < 8) : (i += 1) {
            s.id[i] = names[@intCast(v & 31)];
            v >>= 5;
        }

        s.path = try sessionPath(allocator, &s.id);

        var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
        defer dir.close(io);
        // `sessions_dir` and not the literal "sessions": it is the BASE for
        // `sessionPath` below, so creating the literal while the file goes to
        // `<state>/projects/<hash>/sessions` left the new session in a directory
        // that did not exist — the first turn of the first session after the
        // state-dir move failed with "could not open the session file".
        if (std.fs.path.isAbsolute(sessions_dir)) {
            // An absolute path does not resolve against `dir`; the state dir is
            // almost always absolute.
            try std.Io.Dir.cwd().createDirPath(io, sessions_dir);
        } else {
            _ = try dir.createDirPathStatus(io, sessions_dir, sessions_dir_mode);
        }
        const file = try dir.createFile(io, s.path.?, .{ .truncate = false });
        // `createFile` takes no mode: POSIX gives 0666 & ~umask, which is 0644 on a
        // default umask. The mode is set on the open file, so there is no window in
        // which the transcript exists at 0644 — which a `create` + `chmod` would have.
        // A session holds everything the user did. A silent 0644 here used to
        // publish the whole transcript to every account on the machine, so the
        // mode is VERIFIED, not just requested — a filesystem that ignores
        // chmod fails the create instead of looking fine.
        file.setPermissions(io, session_mode) catch return error.SessionPermissionsFailed;
        const st = file.stat(io) catch return error.SessionPermissionsFailed;
        if (@backingInt(st.permissions) & 0o077 != 0) return error.SessionPermissionsFailed;
        s.file = file;
        s.io = io;
        // Streaming writer: appends at the end of the fd (no 0xFF hole).
        s.fw = std.Io.File.Writer.initStreaming(file, io, &s.write_buf);
        // Persist the empty Meta sidecar so titles/tags/summary can be added later.
        sessionindex.writeMeta(io, allocator, s.path.?, .{
            .name = "",
            .model = "",
            .created_at = @intCast(@divTrunc(now.nanoseconds, 1_000_000_000)),
            .custom_title = "",
            .ai_title = "",
            .tag = "",
            .ai_title_gen = 0,
            .summary = "",
            .agent_name = "",
        }) catch {};
        return s;
    }

    pub fn deinit(self: *Session) void {
        if (self.compress_writer_ready) self.compress_writer.deinit();
        self.saveCapsSidecar();
        self.saveCompactSidecar();
        if (self.fw != null) self.fw.?.interface.flush() catch {};
        if (self.file) |f| f.close(self.io);
        for (self.messages.items) |m| {
            self.allocator.free(m.content);
            if (m.tool_calls_json) |t| self.allocator.free(t);
            if (m.tool_call_id) |t| self.allocator.free(t);
            if (m.tool_name) |t| self.allocator.free(t);
        }
        self.messages.deinit(self.allocator);
        self.result_caps.deinit(self.allocator);
        if (self.compact_summary) |s| self.allocator.free(s);
        if (self.path) |p| self.allocator.free(p);
        if (self.custom_title.len > 0) self.allocator.free(self.custom_title);
        if (self.ai_title.len > 0) self.allocator.free(self.ai_title);
        if (self.tag.len > 0) self.allocator.free(self.tag);
        if (self.summary.len > 0) self.allocator.free(self.summary);
        if (self.agent_name.len > 0) self.allocator.free(self.agent_name);
    }

    fn compactSidecarPath(self: *const Session, buf: []u8) ?[]const u8 {
        const p = self.path orelse return null;
        return std.mem.print(buf, "{s}.compact.json", .{p}) catch null;
    }

    pub fn setCompactionBoundary(self: *Session, summary: []const u8, tail_keep: usize) void {
        if (self.compact_summary) |s| self.allocator.free(s);
        self.compact_summary = self.allocator.dupe(u8, summary) catch null;
        self.compact_tail_keep = tail_keep;
        self.compact_from = self.messages.items.len -| tail_keep;
        self.saveCompactSidecar();
    }

    pub fn saveCompactSidecar(self: *Session) void {
        const io = self.io;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.compactSidecarPath(&pbuf) orelse return;
        if (self.compact_summary == null) {
            std.Io.Dir.cwd().deleteFile(io, path) catch {};
            return;
        }
        var out: [256 * 1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&out);
        w.writeAll("{\"summary\":\"") catch return;
        for (self.compact_summary.?) |ch| {
            switch (ch) {
                '"' => w.writeAll("\\\"") catch return,
                '\\' => w.writeAll("\\\\") catch return,
                '\n' => w.writeAll("\\n") catch return,
                '\r' => w.writeAll("\\r") catch return,
                '\t' => w.writeAll("\\t") catch return,
                else => if (ch < 0x20) w.print("\\u00{x:0>2}", .{ch}) catch return else w.writeByte(ch) catch return,
            }
        }
        w.writeAll("\",\"tail_keep\":") catch return;
        w.print("{d}", .{self.compact_tail_keep}) catch return;
        if (self.compact_from) |from| {
            w.writeAll(",\"from\":") catch return;
            w.print("{d}", .{from}) catch return;
        }
        w.writeAll("}") catch return;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = w.buffered() }) catch {};
    }

    pub fn loadCompactSidecar(self: *Session) void {
        const io = self.io;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.compactSidecarPath(&pbuf) orelse return;
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(1024 * 1024)) catch return;
        defer self.allocator.free(data);
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{}) catch return;
        if (parsed != .object) return;
        const sv = parsed.object.get("summary") orelse return;
        if (sv != .string) return;
        var tail: usize = 0;
        if (parsed.object.get("tail_keep")) |tv| {
            tail = switch (tv) {
                .integer => |i| if (i >= 0) @intCast(i) else 0,
                .string => std.fmt.parseInt(usize, tv.string, 10) catch 0,
                else => 0,
            };
        }
        if (self.compact_summary) |s| self.allocator.free(s);
        self.compact_summary = self.allocator.dupe(u8, sv.string) catch null;
        self.compact_tail_keep = tail;
        // Absent in legacy sidecars: null keeps the sliding-tail fallback.
        self.compact_from = null;
        if (parsed.object.get("from")) |fv| {
            self.compact_from = switch (fv) {
                .integer => |i| if (i >= 0) @intCast(i) else null,
                .string => std.fmt.parseInt(usize, fv.string, 10) catch null,
                else => null,
            };
        }
    }

    fn capsSidecarPath(self: *const Session, buf: []u8) ?[]const u8 {
        const p = self.path orelse return null;
        return std.mem.print(buf, "{s}.caps.json", .{p}) catch null;
    }

    pub fn saveCapsSidecar(self: *Session) void {
        const io = self.io;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.capsSidecarPath(&pbuf) orelse return;
        var out: [64 * 1024]u8 = undefined;
        const json = resultcap.serializeCaps(&self.result_caps, &out);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json }) catch {};
    }

    pub fn loadCapsSidecar(self: *Session) void {
        const io = self.io;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.capsSidecarPath(&pbuf) orelse return;
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(1024 * 1024)) catch return;
        defer self.allocator.free(data);
        self.result_caps.deinit(self.allocator);
        self.result_caps = resultcap.deserializeCaps(self.allocator, data) catch std.Io.Writer.Allocating.init(self.allocator);
    }

    pub fn scrubForPersist(self: *Session, content: []const u8) ![]u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(self.allocator);
        providers.appendSavedRedactionKeys(&keys, self.allocator);
        providers.appendEnvRedactionKeys(&keys, self.allocator, redact_env);
        if (redact_extra_key.len >= 8) keys.append(self.allocator, redact_extra_key) catch {};
        for (redact_extra_keys) |k| {
            if (k.len >= 8) keys.append(self.allocator, k) catch {};
        }
        return redact_mod.redact(self.allocator, content, keys.items);
    }

    /// Adds a message to memory and persists it (1 linear write).
    /// Content is scrubbed for key shapes and known saved provider keys before
    /// persist (defense in depth).
    pub fn append(self: *Session, role: Message.Role, content: []const u8) !void {
        const scrubbed = self.scrubForPersist(content) catch content;
        defer if (scrubbed.ptr != content.ptr) self.allocator.free(scrubbed);
        const copy = try self.allocator.dupe(u8, scrubbed);
        var keep = false;
        errdefer if (!keep) self.allocator.free(copy);
        try self.messages.append(self.allocator, .{ .role = role, .content = copy });
        keep = true;
        if (self.fw != null) {
            self.persist(&self.messages.items[self.messages.items.len - 1]) catch |err| {
                // The disk copy did not land. Undo the in-memory append too, or
                // the next request replays a message the file never had — and
                // deinit frees `copy` a second time.
                _ = self.messages.pop();
                self.allocator.free(copy);
                return err;
            };
        }
    }

    /// Replaces the content of the existing `system` message, or appends one if
    /// there is none.
    ///
    /// It exists because the system prompt now DEPENDS on things that change
    /// during a session (read-only mode on/off, a skill that appeared on disk).
    /// Appending a second `system` would be the exact bug the agent loop had
    /// before: two system messages on the wire, one at the end, and providers
    /// reject or misread that.
    ///
    /// Returns true if it wrote. The JSONL on disk keeps the FIRST system
    /// message: the file is the record of the session, and rewriting it would
    /// mean rewriting an append-only log. So `/resume` brings back the original
    /// prompt and the first request of the resumed session fixes it.
    pub fn replaceSystem(self: *Session, content: []const u8) !bool {
        for (self.messages.items) |*m| {
            if (m.role != .system) continue;
            const copy = try self.allocator.dupe(u8, content);
            errdefer self.allocator.free(copy);
            self.allocator.free(m.content);
            m.content = copy;
            m.tool_calls_json = null;
            return true;
        }
        try self.append(.system, content);
        return true;
    }

    /// Appends a SECOND system message, at the end, and removes the previous one.
    ///
    /// Separate from `replaceSystem` because the two have opposite cache behaviour.
    /// `replaceSystem` rewrites message 0, which is the FIRST thing on the wire and
    /// therefore invalidates the whole prefix after it — every tool schema, every
    /// message, every turn. That is the right trade for a prompt that changes once at
    /// startup.
    ///
    /// The goal changes WITHIN a turn, and it is small, so it goes at the END: the
    /// cache is read up to the first byte that differs, so the tools+system+history
    /// prefix keeps hitting across every iteration of the run and only this last
    /// message is new. It also replaces any previous goal note, because a turn that
    /// declares `met` must not leave "keep working towards it" in the next request.
    pub fn setGoalNote(self: *Session, note: ?[]const u8) !void {
        // Drop a previous one. Found by MARKER, not by index: the list is append-only
        // and the note may not be the last message.
        var i: usize = 0;
        while (i < self.messages.items.len) : (i += 1) {
            const m = self.messages.items[i];
            if (m.role != .system) continue;
            if (!std.mem.startsWith(u8, m.content, goal_note_marker)) continue;
            const owned = m.content;
            _ = self.messages.orderedRemove(i);
            self.allocator.free(owned);
            i -= 1;
        }
        const n = note orelse return;
        try self.append(.system, n);
    }

    /// Adds a message with tool_calls metadata (assistant).
    pub fn appendAssistant(
        self: *Session,
        content: []const u8,
        tool_calls_json: ?[]const u8,
    ) !void {
        const copy = try self.allocator.dupe(u8, content);
        var keep = false;
        errdefer if (!keep) self.allocator.free(copy);
        var tj: ?[]const u8 = null;
        if (tool_calls_json) |j| {
            tj = try self.allocator.dupe(u8, j);
        }
        errdefer if (!keep) if (tj) |t| self.allocator.free(t);
        try self.messages.append(self.allocator, .{
            .role = .assistant,
            .content = copy,
            .tool_calls_json = tj,
        });
        keep = true;
        if (self.fw != null) {
            self.persist(&self.messages.items[self.messages.items.len - 1]) catch |err| {
                const m = self.messages.pop().?;
                self.allocator.free(m.content);
                if (m.tool_calls_json) |t| self.allocator.free(t);
                return err;
            };
        }
    }

    /// Adds a tool_result.
    pub fn appendToolResult(
        self: *Session,
        tool_call_id: []const u8,
        tool_name: []const u8,
        content: []const u8,
    ) !void {
        const scrubbed = self.scrubForPersist(content) catch content;
        defer if (scrubbed.ptr != content.ptr) self.allocator.free(scrubbed);
        const copy = try self.allocator.dupe(u8, scrubbed);
        var keep = false;
        errdefer if (!keep) self.allocator.free(copy);
        const id = try self.allocator.dupe(u8, tool_call_id);
        errdefer if (!keep) self.allocator.free(id);
        const name = try self.allocator.dupe(u8, tool_name);
        errdefer if (!keep) self.allocator.free(name);
        try self.messages.append(self.allocator, .{
            .role = .tool,
            .content = copy,
            .tool_call_id = id,
            .tool_name = name,
        });
        keep = true;
        if (self.fw != null) {
            self.persist(&self.messages.items[self.messages.items.len - 1]) catch |err| {
                const m = self.messages.pop().?;
                self.allocator.free(m.content);
                if (m.tool_call_id) |t| self.allocator.free(t);
                if (m.tool_name) |t| self.allocator.free(t);
                return err;
            };
        }
    }

    /// Serializes and writes one JSONL line. No pretty-print: 1 line = 1 message.
    /// The content is DEFLATE-compressed if it saves >=25% (marker "z").
    /// Content is redacted again at persist boundary (defense in depth).
    fn persist(self: *Session, m: *const Message) !void {
        if (self.fw == null) return;
        // Deterministic failure injection: the same early return a disk-full or
        // I/O error takes, so the caller sees the error and no bytes are written.
        if (self.fail_writes) return error.SessionWriteFailed;
        const w = &self.fw.?.interface;
        const scrubbed = self.scrubForPersist(m.content) catch m.content;
        defer if (scrubbed.ptr != m.content.ptr) self.allocator.free(scrubbed);
        // Every write and the flush PROPAGATE. Swallowing them here used to let
        // `appendUser` return success while the transcript on disk stayed one
        // line behind (or stopped entirely on a full disk): the session then
        // replayed an older conversation after resume, with no error anywhere.
        try w.writeAll("{\"role\":\"");
        try w.writeAll(@tagName(m.role));
        try w.writeAll("\",\"content\":\"");
        if (!self.compress_writer_ready) {
            self.compress_writer = std.Io.Writer.Allocating.initCapacity(self.allocator, 4096) catch std.Io.Writer.Allocating.init(self.allocator);
            self.compress_writer_ready = true;
        }
        if (zjsonl.compressLineWith(&self.compress_buf, scrubbed, &self.compress_window, &self.compress_writer)) |cline| {
            try writeEscaped(w, cline);
        } else {
            try writeEscaped(w, scrubbed);
        }
        try w.writeAll("\"");
        if (m.tool_calls_json) |tj| {
            try w.writeAll(",\"tool_calls\":");
            try w.writeAll(tj); // raw JSON from the server
        }
        if (m.tool_call_id) |id| {
            try w.writeAll(",\"tool_call_id\":\"");
            try writeEscaped(w, id);
            try w.writeAll("\",\"tool_name\":\"");
            try writeEscaped(w, m.tool_name orelse "");
            try w.writeAll("\"");
        }
        try w.writeAll("}\n");
        try w.flush(); // durable per line
        self.maybeUpdateRunningSummary();
    }

    /// 30.3: update running summary in Meta every min(5 steps, 2 min), no model call.
    fn maybeUpdateRunningSummary(self: *Session) void {
        self.summary_steps += 1;
        const now_s = std.Io.Timestamp.now(self.io, .real).toSeconds();
        const due_steps = self.summary_steps >= 5;
        const due_time = self.summary_last_update_s == 0 or (now_s - self.summary_last_update_s) >= 120;
        if (!due_steps and !due_time) return;

        var buf: [160]u8 = undefined;
        const new_summary = deriveRunningSummary(&buf, self.messages.items) orelse return;

        if (self.summary.len > 0 and std.mem.eql(u8, self.summary, new_summary)) {
            self.summary_steps = 0;
            self.summary_last_update_s = now_s;
            return;
        }
        if (self.summary.len > 0) self.allocator.free(self.summary);
        self.summary = self.allocator.dupe(u8, new_summary) catch "";
        self.summary_steps = 0;
        self.summary_last_update_s = now_s;

        const path = self.path orelse return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const meta = sessionindex.readMeta(arena, self.io, path);
        sessionindex.writeMeta(self.io, arena, path, .{
            .name = meta.name,
            .model = meta.model,
            .created_at = meta.created_at,
            .custom_title = meta.custom_title,
            .ai_title = meta.ai_title,
            .tag = meta.tag,
            .forked_from = meta.forked_from,
            .ai_title_gen = meta.ai_title_gen,
            .summary = self.summary,
            .prompts_asked = self.prompts_asked,
            .permissions_asked = self.permissions_asked,
            .escs = self.escs,
            .agent_name = meta.agent_name,
        }) catch {};
    }

    fn deriveRunningSummary(buf: []u8, msgs: []const Message) ?[]const u8 {
        // Recent context wins: prefer latest assistant response, else latest user prompt.
        var i: usize = msgs.len;
        while (i > 0) {
            i -= 1;
            const m = msgs[i];
            if (m.role == .assistant) {
                if (summaryLineFromText(buf, m.content)) |s| return s;
            }
        }
        i = msgs.len;
        while (i > 0) {
            i -= 1;
            const m = msgs[i];
            if (m.role == .user) {
                // Skip obvious harness-internal/system-like user messages when possible.
                if (std.mem.startsWith(u8, m.content, "\x01ZODE-")) continue;
                if (summaryLineFromText(buf, m.content)) |s| return s;
            }
        }
        return null;
    }

    fn summaryLineFromText(buf: []u8, text: []const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return null;
        var it = std.mem.splitScalar(u8, trimmed, '\n');
        var line: []const u8 = "";
        while (it.next()) |raw| {
            const t = std.mem.trim(u8, raw, " \t\r");
            if (t.len == 0) continue;
            line = t;
            break;
        }
        if (line.len == 0) return null;
        // Collapse whitespace and cap length for a one-line list summary.
        var n: usize = 0;
        var prev_space = true;
        for (line) |c| {
            if (n + 1 >= buf.len) break;
            const ch: u8 = if (c == '\t' or c == '\r') ' ' else c;
            if (ch == ' ') {
                if (prev_space) continue;
                prev_space = true;
                buf[n] = ' ';
                n += 1;
            } else {
                prev_space = false;
                buf[n] = ch;
                n += 1;
            }
        }
        while (n > 0 and buf[n - 1] == ' ') n -= 1;
        const max_len: usize = 72;
        if (n > max_len) {
            var cut = max_len;
            while (cut > 20 and buf[cut] != ' ') cut -= 1;
            if (cut < 20) cut = max_len;
            n = cut;
            while (n > 0 and buf[n - 1] == ' ') n -= 1;
            if (n + 3 <= buf.len) {
                buf[n] = '.';
                buf[n + 1] = '.';
                buf[n + 2] = '.';
                n += 3;
            }
        }
        if (n == 0) return null;
        return buf[0..n];
    }

    /// Reopens an existing session: loads the history and keeps persisting.
    /// Strategy without seek APIs: rewrite the whole history once (truncate)
    /// and from there on a normal append. O(session) exactly once.
    pub fn resumePath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !*Session {
        const s = try allocator.create(Session);
        errdefer allocator.destroy(s);
        s.* = try load(allocator, io, path);
        s.io = io;
        // Load titles/tag/summary from the Meta sidecar.
        var meta_arena_state = std.heap.ArenaAllocator.init(allocator);
        defer meta_arena_state.deinit();
        const meta_arena = meta_arena_state.allocator();
        const meta = sessionindex.readMeta(meta_arena, io, path);
        if (meta.custom_title.len > 0) {
            s.custom_title = try allocator.dupe(u8, meta.custom_title);
        }
        if (meta.ai_title.len > 0) {
            s.ai_title = try allocator.dupe(u8, meta.ai_title);
        }
        s.ai_title_gen = meta.ai_title_gen;
        if (meta.tag.len > 0) {
            s.tag = try allocator.dupe(u8, meta.tag);
        }
        if (meta.summary.len > 0) {
            s.summary = try allocator.dupe(u8, meta.summary);
        }
        s.prompts_asked = meta.prompts_asked;
        s.permissions_asked = meta.permissions_asked;
        s.escs = meta.escs;
        if (meta.agent_name.len > 0) {
            s.agent_name = try allocator.dupe(u8, meta.agent_name);
        }
        // Every failure from here on must release the loaded messages, not just
        // the Session struct: the outer `errdefer` destroys the pointer.
        errdefer s.deinit();
        var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
        defer dir.close(io);
        try rewriteOnResume(io, dir, s, path);

        const file = try dir.createFile(io, path, .{ .truncate = false });
        file.setPermissions(io, session_mode) catch return error.SessionPermissionsFailed;
        const st = file.stat(io) catch return error.SessionPermissionsFailed;
        if (@backingInt(st.permissions) & 0o077 != 0) return error.SessionPermissionsFailed;
        s.file = file;
        s.fw = std.Io.File.Writer.initStreaming(file, io, &s.write_buf);
        return s;
    }

    /// Replays the messages into a temp file and renames it over the session.
    ///
    /// The old code truncated first and rewrote in place, so a crash during a
    /// resume destroyed the transcript it was trying to restore. `s.fw`/`s.file`
    /// are left null on BOTH paths: the temp writer points at this frame's
    /// stack buffer and at a file `replace` has closed, and must not escape.
    fn rewriteOnResume(io: std.Io, dir: std.Io.Dir, s: *Session, path: []const u8) !void {
        var atomic_file = try dir.createFileAtomic(io, path, .{
            .replace = true,
            .permissions = session_mode,
        });
        errdefer atomic_file.deinit(io);
        var rewrite_buf: [8192]u8 = undefined;
        s.file = atomic_file.file;
        s.fw = atomic_file.file.writer(io, &rewrite_buf);
        defer {
            s.fw = null;
            s.file = null;
        }
        for (s.messages.items) |*m| {
            if (fail_writes_for_resume) return error.SessionWriteFailed;
            try s.persist(m);
        }
        if (s.usage_stats.requests > 0) try s.persistUsageSnapshot();
        try s.persistScrollState();
        try s.fw.?.interface.flush();
        try atomic_file.file.sync(io);
        try atomic_file.replace(io);
        atomic_file.deinit(io);
    }

    /// 50.5: drops every message added after `count` and rewrites the session
    /// file atomically. The old code treated the JSONL as append-only forever;
    /// a turn rewind is the one case where the user explicitly asks to go back,
    /// and atomic rewrite (Phase 48) makes it safe.
    pub fn rewindMessagesTo(self: *Session, count: usize) !void {
        if (self.path == null or count >= self.messages.items.len) return;
        var i = count;
        while (i < self.messages.items.len) : (i += 1) {
            const m = &self.messages.items[i];
            self.allocator.free(m.content);
            if (m.tool_calls_json) |t| self.allocator.free(t);
            if (m.tool_call_id) |t| self.allocator.free(t);
            if (m.tool_name) |t| self.allocator.free(t);
        }
        self.messages.shrinkRetainingCapacity(count);
        try self.rewriteAll();
    }

    /// Rewrites every in-memory message to a temp file and renames it over the
    /// session path. Used by rewind; resume uses the same primitive.
    pub fn rewriteAll(self: *Session) !void {
        const path = self.path orelse return;
        var dir = try std.Io.Dir.cwd().openDir(self.io, ".", .{});
        defer dir.close(self.io);
        try rewriteOnResume(self.io, dir, self, path);
    }

    /// Path of the most recent session (by mtime); null if there is none.
    pub fn latestSessionPath(arena: std.mem.Allocator, io: std.Io) !?[]const u8 {
        return latestSessionPathIn(arena, io, sessions_dir);
    }

    /// The most recent `.jsonl` inside `dir_path`, as a path relative to the
    /// cwd. Split from `latestSessionPath` so a test can point it at a temp
    /// directory instead of the real `sessions/` (hijacking the repo's sessions
    /// would redirect whoever resumes next to a fixture).
    ///
    /// `.iterate = true` is MANDATORY here: without it the directory opens
    /// fine but its cursor cannot be read, `next()` fails on the first call,
    /// the loop ends with nothing and the function reports "no sessions" —
    /// which is how `--resume`, `ZODE_RESUME=1` and `/resume` all answered
    /// "nothing to resume" over a sessions/ full of files, in every release
    /// build (a missing flag only panics in debug, so nothing else saw it).
    pub fn latestSessionPathIn(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8) !?[]const u8 {
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
        defer dir.close(io);

        var it = dir.iterate();
        var best_path: ?[]const u8 = null;
        var best_mtime: i64 = std.math.minInt(i64);
        while (it.next(io) catch null) |e| {
            if (e.kind != .file) continue;
            if (!std.mem.endsWith(u8, e.name, ".jsonl")) continue;
            const full = try std.fs.path.join(arena, &.{ dir_path, e.name });
            const st = dir.statFile(io, e.name, .{}) catch continue;
            const mtime_s = st.mtime.toSeconds();
            if (mtime_s > best_mtime) {
                best_mtime = mtime_s;
                best_path = full;
            }
        }
        return best_path;
    }

    pub fn flush(self: *Session) void {
        if (self.fw != null) self.fw.?.interface.flush() catch {};
    }

    /// Save a compact cumulative snapshot outside the conversation messages.
    /// Rewriting a session on resume keeps only the latest snapshot.
    pub fn appendUsageSnapshot(self: *Session, stats: cache_stats.CacheStats) !void {
        self.usage_stats = stats;
        try self.persistUsageSnapshot();
    }

    fn persistUsageSnapshot(self: *Session) !void {
        const file_writer = &(self.fw orelse return).interface;
        var buffer: [512]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buffer);
        const json = try std.json.Stringify.valueAlloc(
            fba.allocator(),
            .{ .event = "usage", .stats = self.usage_stats },
            .{},
        );
        try file_writer.writeAll(json);
        try file_writer.writeByte('\n');
        try file_writer.flush();
    }

    /// Persist per-model cost tracker snapshot for 30.5 resume restoration.
    pub fn appendCostSnapshot(self: *Session) !void {
        if (cost_mod.session.len == 0 and cost_mod.session.spill_requests == 0) return;
        const file_writer = &(self.fw orelse return).interface;
        try file_writer.writeAll("{\"event\":\"cost\",\"entries\":[");
        var i: usize = 0;
        while (i < cost_mod.session.len) : (i += 1) {
            if (i != 0) try file_writer.writeByte(',');
            const e = &cost_mod.session.entries[i];
            try file_writer.writeAll("{\"model\":");
            try writeEscaped(file_writer, e.text());
            try file_writer.print(",\"prompt\":{d},\"completion\":{d}}}", .{ e.prompt_tokens, e.completion_tokens });
        }
        try file_writer.print("],\"spill_prompt\":{d},\"spill_completion\":{d},\"spill_requests\":{d}}}\n", .{
            cost_mod.session.spill_prompt,
            cost_mod.session.spill_completion,
            cost_mod.session.spill_requests,
        });
        try file_writer.flush();
    }

    /// Persists the current scroll state as a JSONL record. Called when the
    /// session is rewritten (on resume) and when the session is about to be
    /// replaced, so the reader's position survives.
    pub fn persistScrollState(self: *Session) !void {
        const file_writer = &(self.fw orelse return).interface;
        try self.scroll_state.writeFields(file_writer);
        try file_writer.writeByte('\n');
        try file_writer.flush();
    }

    /// Clears conversation/content state in-place while keeping the same session
    /// identity (id/path/titles/meta). Rewrites the session file so resume/reopen
    /// sees an empty conversation and 0% context.
    pub fn clearContents(self: *Session) !void {
        // Free messages.
        for (self.messages.items) |m| {
            self.allocator.free(m.content);
            if (m.tool_calls_json) |tj| self.allocator.free(tj);
            if (m.tool_call_id) |id| self.allocator.free(id);
            if (m.tool_name) |n| self.allocator.free(n);
        }
        self.messages.clearRetainingCapacity();

        // Reset compaction/summary state.
        if (self.compact_summary) |cs| {
            self.allocator.free(cs);
            self.compact_summary = null;
        }
        self.compact_tail_keep = 0;
        self.compact_from = null;
        if (self.summary.len > 0) {
            self.allocator.free(self.summary);
            self.summary = "";
        }
        self.summary_steps = 0;
        self.summary_last_update_s = 0;

        // Reset session-local runtime state that should behave like a fresh session.
        self.usage_stats = .{};
        self.scroll_state = .{};
        self.skills_sent = false;
        self.checkpoint_expected_messages = null;
        self.checkpoint_actual_messages = 0;
        self.result_caps.deinit(self.allocator);
        self.result_caps = .{};

        // Rewrite file (truncate) with empty conversation.
        const path = self.path orelse return;
        if (self.fw) |*fw| {
            fw.interface.flush() catch {};
        }
        if (self.file) |f| {
            f.close(self.io);
            self.file = null;
            self.fw = null;
        }
        var dir = try std.Io.Dir.cwd().openDir(self.io, ".", .{});
        defer dir.close(self.io);
        const file = try dir.createFile(self.io, path, .{ .truncate = true });
        file.setPermissions(self.io, session_mode) catch {};
        self.file = file;
        self.fw = std.Io.File.Writer.initStreaming(file, self.io, &self.write_buf);
        try self.persistScrollState();
        try self.fw.?.interface.flush();
        // Keep sidecar/meta in sync (summary/titles preserved by callers/meta).
        self.persistMetaNow();
        self.saveCapsSidecar();
    }

    /// 30.5: defensive consistency marker (expected message count at turn boundary).
    pub fn persistConsistencyCheckpoint(self: *Session) void {
        const file_writer = &(self.fw orelse return);
        const w = &file_writer.interface;
        w.print("{{\"event\":\"checkpoint\",\"messages\":{d}}}\n", .{self.messages.items.len}) catch return;
        w.flush() catch {};
    }

    fn persistMetaNow(self: *Session) void {
        const path = self.path orelse return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const meta = sessionindex.readMeta(arena, self.io, path);
        sessionindex.writeMeta(self.io, arena, path, .{
            .name = meta.name,
            .model = meta.model,
            .created_at = meta.created_at,
            .custom_title = self.custom_title,
            .ai_title = self.ai_title,
            .tag = self.tag,
            .forked_from = meta.forked_from,
            .ai_title_gen = self.ai_title_gen,
            .summary = self.summary,
            .prompts_asked = self.prompts_asked,
            .permissions_asked = self.permissions_asked,
            .escs = self.escs,
            .agent_name = meta.agent_name,
        }) catch {};
    }

    pub fn bumpPromptsAsked(self: *Session) void {
        self.prompts_asked +%= 1;
        self.persistMetaNow();
    }

    pub fn bumpPermissionsAsked(self: *Session) void {
        self.permissions_asked +%= 1;
        self.persistMetaNow();
    }

    pub fn bumpEscs(self: *Session) void {
        self.escs +%= 1;
        self.persistMetaNow();
    }

    /// Returns a copy of the current scroll state.
    pub fn getScrollState(self: *Session) ScrollState {
        return self.scroll_state;
    }

    /// Replaces the scroll state. Called by the TUI when the reader scrolls or
    /// when new text arrives while following.
    pub fn setScrollState(self: *Session, state: ScrollState) void {
        self.scroll_state = state;
    }
};

/// One row of `/sessions`.
///
/// `path` is the identity: it is what `--resume` reopens. `name` is what the user
/// called it (empty when they never did), `preview` is the first user message, and
/// the rest is what the filesystem already knows.
///
/// There is no message count on purpose: counting means reading every session to
/// the end, and a `/sessions` that takes a second on a machine with 300 of them is a
/// command people stop typing. `bytes` is a fact `stat` gives for free.
pub const Entry = struct {
    /// Full path (or relative to the cwd) of the `.jsonl`.
    path: []const u8,
    /// File stem: `zode-<id>`.
    id: []const u8,
    /// User-given name; empty when unnamed.
    name: []const u8,
    /// The model the session mostly ran on (from the sidecar); empty when unknown.
    model: []const u8,
    /// First line of the first user message, trimmed and safely cut.
    preview: []const u8,
    /// From the sidecar, or the file's mtime when it has none.
    created_at: i64,
    /// The file's mtime: what "recent" means here.
    last_active: i64,
    bytes: u64,

    /// What the picker shows on the left: the name the user chose, else the first
    /// thing they typed, else the file name. Never empty, so a row is clickable.
    pub fn label(self: Entry) []const u8 {
        if (self.name.len > 0) return self.name;
        if (self.preview.len > 0) return self.preview;
        return self.id;
    }
};

/// Everything in `dir_path` that is a session, most recent first.
///
/// A missing directory is an empty list: `/sessions` before the first session and
/// `/sessions` on a machine whose state dir was just wiped are the same answer.
pub fn list(arena: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]Entry {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch
        return &.{};
    defer dir.close(io);

    // One buffer for every file's head, instead of one per file: the head is only
    // needed to find the first user message.
    const head = try arena.alloc(u8, 64 * 1024);

    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(arena);

    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".jsonl")) continue;
        const st = dir.statFile(io, e.name, .{}) catch continue;

        const path = try std.fs.path.join(arena, &.{ dir_path, e.name });
        const meta = sessionindex.readMeta(arena, io, path);

        var entry = Entry{
            .path = path,
            .id = e.name[0 .. e.name.len - ".jsonl".len],
            .name = meta.name,
            .model = meta.model,
            .preview = "",
            .created_at = if (meta.created_at > 0) meta.created_at else st.mtime.toSeconds(),
            .last_active = st.mtime.toSeconds(),
            .bytes = st.size,
        };
        // Only when it can be the LABEL: a named session already shows the
        // user's own words, and reading 64 KB of every named file to fill a
        // field nobody will see is what makes a 300-session list slow.
        entry.preview = if (entry.name.len > 0) "" else previewOf(arena, io, path, head);
        try out.append(arena, entry);
    }

    const items = try out.toOwnedSlice(arena);
    sortEntriesRecent(items);
    return items;
}

/// Most recent first; ties broken by path so the order is total (and a list does not
/// reshuffle between two runs on files with the same second).
pub fn sortEntriesRecent(items: []Entry) void {
    std.mem.sort(Entry, items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            if (a.last_active != b.last_active) return a.last_active > b.last_active;
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
}

/// The first user message of a session, on one line and cut to a readable width.
///
/// It reads the HEAD of the file and not the whole of it: the system prompt is the
/// first line and the first user message is right after it, so a transcript of 40 MB
/// costs the same as one of 4 KB. A session with no user message answers "" and the
/// caller falls back to the id.
fn previewOf(arena: std.mem.Allocator, io: std.Io, path: []const u8, head: []u8) []const u8 {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return "";
    defer file.close(io);
    const n = file.readPositionalAll(io, head, 0) catch return "";

    // A line can be cut by the buffer's end; it is then unparseable and skipped,
    // which is correct: we are looking for the FIRST complete user message.
    var lines = std.mem.splitScalar(u8, head[0..n], '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const m = parseLine(arena, line) catch continue;
        if (m.role != .user) continue;
        return firstLineCut(arena, m.content, 96);
    }
    return "";
}

/// One line, trimmed, at most `max_bytes` bytes and never inside a UTF-8 sequence.
fn firstLineCut(arena: std.mem.Allocator, text: []const u8, max_bytes: usize) []const u8 {
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const line = text[0..nl];
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len <= max_bytes) return arena.dupe(u8, trimmed) catch "";
    // Cut at byte boundary, then walk back to UTF-8 boundary.
    var cut = trimmed[0..max_bytes];
    while (cut.len > 0 and (cut[cut.len - 1] & 0xC0) == 0x80) {
        cut = cut[0 .. cut.len - 1];
    }
    return arena.dupe(u8, cut) catch "";
}



/// Frees a list of entries (their path/name/model/preview are in the arena).
pub fn freeEntries(arena: std.mem.Allocator, entries: []Entry) void {
    // Entries are arena-allocated, nothing to free individually.
    _ = arena;
    _ = entries;
}

fn writeEscaped(w: *std.Io.Writer, s: []const u8) !void {
    try json_escape.escape(w, s);
}

fn sessionPath(allocator: std.mem.Allocator, id: *const [8]u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}{c}zode-{s}.jsonl", .{ sessions_dir, std.fs.path.sep, id });
}

/// Rebuilds a session from a JSONL file (for `zode --resume`).
pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Session {
    var s = Session.init(allocator);
    s.io = io;
    s.path = try allocator.dupe(u8, path);

    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    const data = try dir.readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(data);

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (parseUsageSnapshot(allocator, line)) |stats| {
            s.usage_stats = stats;
            continue;
        }
        if (parseCostSnapshot(line)) |tr| {
            cost_mod.session = tr;
            continue;
        }
        if (ScrollState.parseFromLine(line)) |st| {
            s.scroll_state = st;
            continue;
        }
        if (parseCheckpointEvent(line)) |expected| {
            s.checkpoint_expected_messages = expected;
            continue;
        }
        const m = parseLine(allocator, line) catch continue;
        try s.messages.append(allocator, m);
    }
    s.checkpoint_actual_messages = s.messages.items.len;
    if (s.checkpoint_expected_messages) |expected| {
        s.consistency_mismatch = expected != s.messages.items.len;
    }
    s.loadCapsSidecar();
    s.loadCompactSidecar();
    return s;
}

fn parseUsageSnapshot(gpa: std.mem.Allocator, line: []const u8) ?cache_stats.CacheStats {
    _ = gpa;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), line, .{}) catch return null;
    if (parsed != .object) return null;
    const event = parsed.object.get("event") orelse return null;
    const stats_value = parsed.object.get("stats") orelse return null;
    if (event != .string or !std.mem.eql(u8, event.string, "usage") or stats_value != .object) return null;
    const obj = stats_value.object;
    return .{
        .prompt_tokens = getI64(obj, "prompt_tokens") orelse return null,
        .cached_tokens = getI64(obj, "cached_tokens") orelse return null,
        .completion_tokens = getI64(obj, "completion_tokens") orelse return null,
        .requests = getUsize(obj, "requests") orelse return null,
        .cache_hits = getUsize(obj, "cache_hits") orelse return null,
        .cache_write_tokens = getI64(obj, "cache_write_tokens") orelse return null,
        .cache_writes = getUsize(obj, "cache_writes") orelse return null,
        .prev_prompt = getI64(obj, "prev_prompt") orelse return null,
        .prompt_shrinks = getUsize(obj, "prompt_shrinks") orelse return null,
        .compacted_at = getUsize(obj, "compacted_at") orelse return null,
        .unexplained_shrinks = getUsize(obj, "unexplained_shrinks") orelse return null,
    };
}

fn getI64(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = obj.get(key) orelse return null;
    return if (value == .integer) value.integer else null;
}

fn getUsize(obj: std.json.ObjectMap, key: []const u8) ?usize {
    const value = getI64(obj, key) orelse return null;
    if (value < 0) return null;
    return std.math.cast(usize, value);
}

fn parseCheckpointEvent(line: []const u8) ?usize {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), line, .{}) catch return null;
    if (parsed != .object) return null;
    const event = parsed.object.get("event") orelse return null;
    if (event != .string or !std.mem.eql(u8, event.string, "checkpoint")) return null;
    const msg_v = parsed.object.get("messages") orelse return null;
    if (msg_v != .integer or msg_v.integer < 0) return null;
    return std.math.cast(usize, msg_v.integer);
}

fn parseCostSnapshot(line: []const u8) ?cost_mod.Tracker {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), line, .{}) catch return null;
    if (parsed != .object) return null;
    const event = parsed.object.get("event") orelse return null;
    if (event != .string or !std.mem.eql(u8, event.string, "cost")) return null;
    var tr = cost_mod.Tracker{};
    if (parsed.object.get("entries")) |ev| {
        if (ev == .array) {
            for (ev.array.items) |it| {
                if (tr.len >= cost_mod.max_models) break;
                if (it != .object) continue;
                const m = it.object.get("model") orelse continue;
                if (m != .string) continue;
                const p = getI64(it.object, "prompt") orelse 0;
                const c = getI64(it.object, "completion") orelse 0;
                const e = &tr.entries[tr.len];
                e.* = .{};
                const n = @min(m.string.len, e.model_buf.len);
                @memcpy(e.model_buf[0..n], m.string[0..n]);
                e.model_len = n;
                e.prompt_tokens = p;
                e.completion_tokens = c;
                tr.len += 1;
            }
        }
    }
    tr.spill_prompt = getI64(parsed.object, "spill_prompt") orelse 0;
    tr.spill_completion = getI64(parsed.object, "spill_completion") orelse 0;
    tr.spill_requests = getUsize(parsed.object, "spill_requests") orelse 0;
    return tr;
}

fn parseLine(gpa: std.mem.Allocator, line: []const u8) !Message {
    // JSON tree parsing uses a FixedBufferAllocator with a stack buffer;
    // the returned data is copied into the gpa.
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), line, .{});
    if (parsed != .object) return error.Bad;
    const obj = parsed.object;
    const role_str = obj.get("role") orelse return error.Bad;
    if (role_str != .string) return error.Bad;
    const role: Message.Role = std.meta.stringToEnum(Message.Role, role_str.string) orelse return error.Bad;

    var content: []const u8 = "";
    if (obj.get("content")) |c| {
        if (c == .string) {
            if (zjsonl.isCompressed(c.string)) {
                content = zjsonl.decompressInto(gpa, c.string, 64 * 1024 * 1024) catch
                    try gpa.dupe(u8, c.string);
            } else {
                content = try gpa.dupe(u8, c.string);
            }
        }
    }
    var tcj: ?[]const u8 = null;
    if (obj.get("tool_calls")) |tc| {
        // Re-serialize compactly (only on load).
        tcj = try std.json.Stringify.valueAlloc(gpa, tc, .{});
    }
    var tcid: ?[]const u8 = null;
    var tname: ?[]const u8 = null;
    if (obj.get("tool_call_id")) |v| {
        if (v == .string) tcid = try gpa.dupe(u8, v.string);
    }
    if (obj.get("tool_name")) |v| {
        if (v == .string) tname = try gpa.dupe(u8, v.string);
    }
    return .{ .role = role, .content = content, .tool_calls_json = tcj, .tool_call_id = tcid, .tool_name = tname };
}

test "session append + persist in memory" {
    var s = Session.init(std.testing.allocator);
    defer s.deinit();
    try s.append(.user, "hola \"mundo\"\nlinea2");
    try s.appendAssistant("respuesta", "[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}]");
    try s.appendToolResult("c1", "read", "contenido");
    try std.testing.expectEqual(@as(usize, 3), s.messages.items.len);
    try std.testing.expectEqualStrings("hola \"mundo\"\nlinea2", s.messages.items[0].content);
}

test "round trip: session compressed on disk" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Create a real session and add a big message (typical tool output).
    var used_path: []const u8 = "";
    {
        const s = try Session.create(alloc, io);
        defer alloc.destroy(s); // LIFO: runs AFTER deinit
        defer s.deinit();
        used_path = try alloc.dupe(u8, s.path.?);
        const big = &repeat.rep("const std = @import(\"std\");\n", 100); // ~2.8KB
        try s.appendToolResult("call_1", "read", big);
        try s.append(.user, "hola");
        var stats: cache_stats.CacheStats = .{};
        stats.record(.{ .prompt = 1200, .cached = 800, .completion = 250 });
        try s.appendUsageSnapshot(stats);
        s.flush();
    }
    defer alloc.free(used_path);
    defer std.Io.Dir.cwd().deleteFile(io, used_path) catch {};

    // Verify the line came out compressed: content starts with the "z" marker.
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, used_path, alloc, .limited(1 << 20));
    defer alloc.free(raw);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    const first = lines.next().?;
    try std.testing.expect(std.mem.indexOf(u8, first, "\"tool_call_id\":\"call_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"content\":\"z") != null);
    try std.testing.expect(first.len < 1400); // 2.8KB -> compressed

    // Resume: load and verify byte-identical content.
    const s2 = try Session.resumePath(alloc, io, used_path);
    defer alloc.destroy(s2); // LIFO: runs AFTER deinit
    defer s2.deinit();
    try std.testing.expectEqual(@as(usize, 2), s2.messages.items.len);
    const expected = &repeat.rep("const std = @import(\"std\");\n", 100);
    try std.testing.expectEqualStrings(expected, s2.messages.items[0].content);
    try std.testing.expectEqualStrings("hola", s2.messages.items[1].content);
    try std.testing.expectEqual(@as(usize, 2), s2.messages.items.len);
    try std.testing.expectEqual(@as(usize, 1), s2.usage_stats.requests);
    try std.testing.expectEqual(@as(i64, 1200), s2.usage_stats.prompt_tokens);
    try std.testing.expectEqual(@as(i64, 800), s2.usage_stats.cached_tokens);
}

test "persist: a write failure is reported and the last good line survives" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const s = try Session.create(alloc, io);
    defer alloc.destroy(s);
    defer s.deinit();
    const path = try alloc.dupe(u8, s.path.?);
    defer alloc.free(path);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    try s.append(.user, "first line survives");
    const before = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20));
    defer alloc.free(before);

    s.fail_writes = true;
    try std.testing.expectError(error.SessionWriteFailed, s.append(.user, "this one fails"));
    s.fail_writes = false;

    const after = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
    // Memory AND disk agree: the failed message is rolled back in both, and
    // the caller got an error it can act on instead of a silent divergence.
    try std.testing.expectEqual(@as(usize, 1), s.messages.items.len);
}

test "resume: a replay failure leaves the old session byte-identical" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const s = try Session.create(alloc, io);
    defer alloc.destroy(s);
    defer s.deinit();
    const path = try alloc.dupe(u8, s.path.?);
    defer alloc.free(path);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    try s.append(.user, "the original transcript");
    const before = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20));
    defer alloc.free(before);
    s.flush();

    // Load the file, then make the REPLAY fail deterministically. The old code
    // truncated first and lost everything at this point. A global flag is used
    // because `load` returns a Session BY VALUE and `resumePath` loads its own
    // copy from disk — there is no instance to configure before the replay.
    fail_writes_for_resume = true;
    defer fail_writes_for_resume = false;
    try std.testing.expectError(error.SessionWriteFailed, Session.resumePath(alloc, io, path));

    const after = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "rewindMessagesTo: drops later messages and persists the shorter transcript" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const s = try Session.create(alloc, io);
    defer alloc.destroy(s);
    defer s.deinit();
    const path = try alloc.dupe(u8, s.path.?);
    defer alloc.free(path);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    try s.append(.user, "first");
    try s.append(.assistant, "second");
    try s.append(.user, "third");
    try s.rewindMessagesTo(1);

    try std.testing.expectEqual(@as(usize, 1), s.messages.items.len);
    try std.testing.expectEqualStrings("first", s.messages.items[0].content);
    const disk = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20));
    defer alloc.free(disk);
    // One line per retained message, no trace of the dropped ones.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, disk, "\"role\":\"user\""));
    try std.testing.expect(std.mem.indexOf(u8, disk, "third") == null);
}

test "latestSessionPath: finds a .jsonl in the directory (the iterate flag)" {
    // The regression this pins: the directory was opened WITHOUT
    // `.iterate = true`, so `next()` failed on the first call, the loop ended
    // empty and the function answered "no sessions" — which is how `--resume`,
    // `ZODE_RESUME=1` and `/resume` all said "nothing to resume" over a
    // sessions/ full of files in every release build. Here it answers with the
    // file, or the bug is back.
    const io = std.testing.io;
    const root = "/tmp/zode-latest-session-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = "/tmp/zode-latest-session-test/zode-fixture.jsonl",
        .data = "{\"role\":\"user\",\"content\":\"x\"}\n",
    });
    // Not a session file: ignored rather than resumed.
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = "/tmp/zode-latest-session-test/notes.txt",
        .data = "x",
    });

    var astate = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer astate.deinit();
    const found = try Session.latestSessionPathIn(astate.allocator(), io, root);
    try std.testing.expect(found != null);
    try std.testing.expect(std.mem.endsWith(u8, found.?, "/zode-fixture.jsonl"));

    // An empty directory is null, not a panic and not the first name it saw.
    const empty = "/tmp/zode-latest-session-test-empty";
    std.Io.Dir.cwd().deleteTree(io, empty) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, empty) catch {};
    try std.Io.Dir.cwd().createDirPath(io, empty);
    try std.testing.expect(try Session.latestSessionPathIn(astate.allocator(), io, empty) == null);
}

test "create: an ABSOLUTE sessions_dir is created, and the file lands inside it" {
    // The state dir move (`sessionpath`): `create` used to `createDirPath` the
    // literal "sessions" while writing the file to `sessions_dir`, so the first
    // session of a project without a legacy dir failed with "file not found" —
    // or worse, wrote into a `sessions/` inside the repository. An absolute path
    // does not resolve against the cwd dir handle, which is the other half.
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const root = try std.fmt.allocPrint(a, "/tmp/zode-session-create-{d}/nested", .{std.testing.random_seed});
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    setSessionsDir(root);
    defer setSessionsDir("sessions");

    const s = try Session.create(std.testing.allocator, io);
    defer {
        s.deinit();
        std.testing.allocator.destroy(s);
    }

    const path = s.path orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, path, root));
    try std.testing.expect(std.mem.endsWith(u8, path, ".jsonl"));
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(std.Io.File.Kind.file, st.kind);
    // The repo-relative dir was NOT created as a side effect.
    try std.testing.expect(!std.mem.startsWith(u8, path, "sessions/"));
}

test "ScrollState: defaults are follow-the-bottom at line zero" {
    const s = ScrollState{};
    try std.testing.expectEqual(@as(usize, 0), s.anchor_line);
    try std.testing.expect(s.follow_bottom);
    try std.testing.expectEqual(@as(usize, 0), s.unseen_base_para);
    try std.testing.expect(!s.was_away);
}

test "ScrollState: writeFields produces valid JSON" {
    const orig = ScrollState{
        .anchor_line = 1234,
        .follow_bottom = false,
        .unseen_base_para = 7,
        .was_away = true,
    };
    var buf: [128]u8 = undefined;
    buf[0] = 0; // touch the buffer so the compiler sees it as mutable
    var written_len: usize = 0;
    var w: std.Io.Writer = .fixed(&buf);
    try orig.writeFields(&w);
    // Find the end of the written JSON: the FixedBufferWriter doesn't expose
    // the length, so scan for the closing brace.
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == '}') {
            written_len = i + 1;
            break;
        }
    }
    try std.testing.expect(written_len > 0);
    const written = buf[0..written_len];
    // Should look like a JSON object with event=scroll.
    try std.testing.expect(std.mem.startsWith(u8, written, "{\"event\":\"scroll\""));
    try std.testing.expect(std.mem.endsWith(u8, written, "}"));

    const parsed = ScrollState.parseFromLine(written) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(orig.anchor_line, parsed.anchor_line);
    try std.testing.expectEqual(orig.follow_bottom, parsed.follow_bottom);
    try std.testing.expectEqual(orig.unseen_base_para, parsed.unseen_base_para);
    try std.testing.expectEqual(orig.was_away, parsed.was_away);
}

test "ScrollState: parseFromLine rejects non-scroll events" {
    // A usage-snapshot record must not be mistaken for scroll state.
    const not_scroll = "{\"event\":\"usage\",\"stats\":{}}";
    try std.testing.expect(ScrollState.parseFromLine(not_scroll) == null);
    // Garbage is null, not an error.
    try std.testing.expect(ScrollState.parseFromLine("not json at all") == null);
    try std.testing.expect(ScrollState.parseFromLine("") == null);
}

test "ScrollState: parseFromLine missing fields uses defaults" {
    const partial = "{\"event\":\"scroll\",\"anchor_line\":42}";
    const parsed = ScrollState.parseFromLine(partial) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 42), parsed.anchor_line);
    // Missing fields fall back to defaults.
    try std.testing.expect(parsed.follow_bottom);
    try std.testing.expectEqual(@as(usize, 0), parsed.unseen_base_para);
    try std.testing.expect(!parsed.was_away);
}

test "Session: scroll state persists across resume" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var used_path: []const u8 = "";
    {
        const s = try Session.create(alloc, io);
        defer {
            s.deinit();
            alloc.destroy(s);
        }
        used_path = try alloc.dupe(u8, s.path.?);
        // Set a non-default scroll state and persist it to disk so resume can read it.
        s.setScrollState(.{
            .anchor_line = 99,
            .follow_bottom = false,
            .unseen_base_para = 5,
            .was_away = true,
        });
        try s.persistScrollState();
        // resumePath truncates and rewrites, re-persisting the scroll state.
        const s2 = try Session.resumePath(alloc, io, used_path);
        defer {
            s2.deinit();
            alloc.destroy(s2);
        }
        try std.testing.expectEqual(@as(usize, 99), s2.getScrollState().anchor_line);
        try std.testing.expectEqual(false, s2.getScrollState().follow_bottom);
        try std.testing.expectEqual(@as(usize, 5), s2.getScrollState().unseen_base_para);
        try std.testing.expectEqual(true, s2.getScrollState().was_away);
    }
    // Clean up: delete the file first (needs the path), then free the path string.
    defer alloc.free(used_path);
    defer std.Io.Dir.cwd().deleteFile(io, used_path) catch {};
}

test "load: checkpoint event detects consistency mismatch" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const p = try std.fmt.allocPrint(a, ".zode-ckpt-{d}.jsonl", .{std.testing.random_seed});
    defer std.Io.Dir.cwd().deleteFile(io, p) catch {};
    defer {
        const caps = std.fmt.allocPrint(a, "{s}.caps.json", .{p}) catch null;
        if (caps) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
        const compact = std.fmt.allocPrint(a, "{s}.compact.json", .{p}) catch null;
        if (compact) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
    }
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = p,
        .data =
        \\{"role":"user","content":"hi"}
        \\{"role":"assistant","content":"hello"}
        \\{"event":"checkpoint","messages":3}
        \\
        ,
    });

    var sess = try load(alloc, io, p);
    defer sess.deinit();
    try std.testing.expectEqual(@as(usize, 2), sess.messages.items.len);
    try std.testing.expectEqual(@as(?usize, 3), sess.checkpoint_expected_messages);
    try std.testing.expect(sess.consistency_mismatch);
}

test "load: matching checkpoint has no consistency mismatch" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const p = try std.fmt.allocPrint(a, ".zode-ckpt-ok-{d}.jsonl", .{std.testing.random_seed});
    defer std.Io.Dir.cwd().deleteFile(io, p) catch {};
    defer {
        const caps = std.fmt.allocPrint(a, "{s}.caps.json", .{p}) catch null;
        if (caps) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
        const compact = std.fmt.allocPrint(a, "{s}.compact.json", .{p}) catch null;
        if (compact) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
    }
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = p,
        .data =
        \\{"role":"user","content":"hi"}
        \\{"role":"assistant","content":"hello"}
        \\{"event":"checkpoint","messages":2}
        \\
        ,
    });

    var sess = try load(alloc, io, p);
    defer sess.deinit();
    try std.testing.expectEqual(@as(usize, 2), sess.messages.items.len);
    try std.testing.expect(!sess.consistency_mismatch);
}

test "resumePath: restores 30.3/30.5 meta fields and counters" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const s = try Session.create(alloc, io);
    const path = try alloc.dupe(u8, s.path.?);
    defer alloc.free(path);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    defer {
        var arena2 = std.heap.ArenaAllocator.init(alloc);
        defer arena2.deinit();
        const a2 = arena2.allocator();
        const caps = std.fmt.allocPrint(a2, "{s}.caps.json", .{path}) catch null;
        if (caps) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
        const compact = std.fmt.allocPrint(a2, "{s}.compact.json", .{path}) catch null;
        if (compact) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
        const meta = std.fmt.allocPrint(a2, "{s}.meta.json", .{path}) catch null;
        if (meta) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
    }
    {
        defer {
            s.deinit();
            alloc.destroy(s);
        }
        try s.append(.user, "hello there");
        try s.append(.assistant, "general kenobi");
        // Set fields and persist meta/checkpoint as resume would expect.
        if (s.summary.len > 0) alloc.free(s.summary);
        s.summary = try alloc.dupe(u8, "general kenobi");
        s.prompts_asked = 4;
        s.permissions_asked = 2;
        s.escs = 1;
        s.persistConsistencyCheckpoint();
        var meta_arena = std.heap.ArenaAllocator.init(alloc);
        defer meta_arena.deinit();
        const ma = meta_arena.allocator();
        sessionindex.writeMeta(io, ma, path, .{
            .name = "",
            .model = "m",
            .created_at = 1,
            .custom_title = "ct",
            .ai_title = "at",
            .tag = "t",
            .forked_from = "fork1234",
            .ai_title_gen = 3,
            .summary = s.summary,
            .prompts_asked = s.prompts_asked,
            .permissions_asked = s.permissions_asked,
            .escs = s.escs,
        }) catch unreachable;
    }

    const s2 = try Session.resumePath(alloc, io, path);
    defer {
        s2.deinit();
        alloc.destroy(s2);
    }
    try std.testing.expectEqualStrings("ct", s2.custom_title);
    try std.testing.expectEqualStrings("at", s2.ai_title);
    try std.testing.expectEqualStrings("t", s2.tag);
    try std.testing.expectEqualStrings("general kenobi", s2.summary);
    try std.testing.expectEqual(@as(u32, 4), s2.prompts_asked);
    try std.testing.expectEqual(@as(u32, 2), s2.permissions_asked);
    try std.testing.expectEqual(@as(u32, 1), s2.escs);
}

test "consistency checkpoint fixture: persisted checkpoint line is detected on load" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const p = try std.fmt.allocPrint(a, ".zode-ckpt-fixture-{d}.jsonl", .{std.testing.random_seed});
    defer std.Io.Dir.cwd().deleteFile(io, p) catch {};
    defer {
        const caps = std.fmt.allocPrint(a, "{s}.caps.json", .{p}) catch null;
        if (caps) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
        const compact = std.fmt.allocPrint(a, "{s}.compact.json", .{p}) catch null;
        if (compact) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
    }

    // Fixture JSONL: two messages then a checkpoint expecting 2 (no truncation).
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = p,
        .data =
        \\{"role":"user","content":"plan it"}
        \\{"role":"assistant","content":"ok"}
        \\{"event":"checkpoint","messages":2}
        \\
        ,
    });
    var sess = try load(alloc, io, p);
    defer sess.deinit();
    try std.testing.expectEqual(@as(usize, 2), sess.checkpoint_actual_messages);
    try std.testing.expectEqual(@as(?usize, 2), sess.checkpoint_expected_messages);
    try std.testing.expect(!sess.consistency_mismatch);
}

test "load: a corrupt line is skipped and the rest of the session survives" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try std.fmt.allocPrint(a, ".zode-corrupt-{d}.jsonl", .{std.testing.random_seed});
    defer std.Io.Dir.cwd().deleteFile(io, p) catch {};
    defer {
        const caps = std.fmt.allocPrint(a, "{s}.caps.json", .{p}) catch null;
        if (caps) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
        const compact = std.fmt.allocPrint(a, "{s}.compact.json", .{p}) catch null;
        if (compact) |c| std.Io.Dir.cwd().deleteFile(io, c) catch {};
    }
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = p,
        .data =
        \\{"role":"user","content":"first"}
        \\{"role":"assistant","content":NOT_JSON
        \\{"role":"assistant","content":"second"}
        \\
        ,
    });

    var sess = try load(alloc, io, p);
    defer sess.deinit();
    try std.testing.expectEqual(@as(usize, 2), sess.messages.items.len);
    try std.testing.expectEqualStrings("first", sess.messages.items[0].content);
    try std.testing.expectEqualStrings("second", sess.messages.items[1].content);
}
