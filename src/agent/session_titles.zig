/// Session titles: the local derivation at turn 1 and the optional cheap AI
/// upgrade at turn 3.
///
/// Extracted from `agent.zig`. The background worker receives its `Io` and a
/// pointer to the active session in the job instead of reaching for globals.
const std = @import("std");
const session_mod = @import("../session.zig");
const sessionindex = @import("../lib/sessionindex.zig");
const chat = @import("../chat.zig");
const http_client = @import("../lib/http_client.zig");
const agent_loop = @import("loop.zig");
const providers = @import("../lib/providers.zig");

pub fn isRealUserTurnMessage(sm: session_mod.Message) bool {
    return sm.role == .user and !agent_loop.isHarnessInternalUserMessage(sm.content);
}

pub fn deriveTitleFromPrompt(buf: []u8, prompt: []const u8) []const u8 {
    // First non-empty line, trimmed and collapsed to a short single line.
    var it = std.mem.splitScalar(u8, prompt, '\n');
    var line: []const u8 = "";
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        if (t.len == 0) continue;
        line = t;
        break;
    }
    if (line.len == 0) line = std.mem.trim(u8, prompt, " \t\r\n");
    if (line.len == 0) return "";

    var n: usize = 0;
    var prev_space = true;
    for (line) |c| {
        if (n + 1 >= buf.len) break;
        const ch = if (c == '\t' or c == '\r') ' ' else c;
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

    // Keep it short; prefer breaking on word boundary.
    const max_len: usize = 60;
    if (n > max_len) {
        var cut = max_len;
        while (cut > 0 and buf[cut] != ' ') cut -= 1;
        if (cut < 20) cut = max_len;
        n = cut;
        while (n > 0 and buf[n - 1] == ' ') n -= 1;
    }
    return buf[0..n];
}

pub fn maybeSetTurn1Title(s: *session_mod.Session, user_text: []const u8) void {
    if (s.custom_title.len > 0 or s.ai_title.len > 0) return;
    // Count existing real user turns (exclude harness-internal prompts).
    var user_turns: usize = 0;
    for (s.messages.items) |sm| {
        if (isRealUserTurnMessage(sm)) user_turns += 1;
    }
    if (user_turns != 0) return;

    var buf: [128]u8 = undefined;
    const title = deriveTitleFromPrompt(&buf, user_text);
    if (title.len == 0) return;

    if (s.ai_title.len > 0) s.allocator.free(s.ai_title);
    s.ai_title = s.allocator.dupe(u8, title) catch "";
    if (s.ai_title.len == 0) return;
    s.ai_title_gen = 1;

    const path = s.path orelse return;
    var arena_state = std.heap.ArenaAllocator.init(s.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const existing = sessionindex.readMeta(arena, s.io, path);
    sessionindex.writeMeta(s.io, arena, path, .{
        .name = existing.name,
        .model = existing.model,
        .created_at = existing.created_at,
        .custom_title = s.custom_title,
        .ai_title = s.ai_title,
        .tag = s.tag,
        .forked_from = existing.forked_from,
        .ai_title_gen = s.ai_title_gen,
        .summary = existing.summary,
        .prompts_asked = existing.prompts_asked,
        .permissions_asked = existing.permissions_asked,
        .escs = existing.escs,
    }) catch {};
}

pub const AiTitleJob = struct {
    allocator: std.mem.Allocator,
    session_path: []u8,
    expected_gen: u32,
    tail: []u8,
    provider_id: []u8,
    base_url: []u8,
    model: []u8,
    api_key: ?[]u8,
    kind: chat.ProviderKind,
    /// The worker owns none of these: they are borrowed from the app for the
    /// duration of the one request, and are never written by the worker.
    io: std.Io,
    active_session: ?*?*session_mod.Session = null,

    pub fn deinit(self: *AiTitleJob) void {
        self.allocator.free(self.session_path);
        self.allocator.free(self.tail);
        self.allocator.free(self.provider_id);
        self.allocator.free(self.base_url);
        self.allocator.free(self.model);
        if (self.api_key) |k| self.allocator.free(k);
        self.allocator.destroy(self);
    }
};

/// Runtime pieces the turn-3 scheduler needs. The facade assembles them; this
/// module never reads an `agent.zig` global.
pub const ScheduleCtx = struct {
    io: std.Io,
    api_key_global: ?[]const u8,
    model: []const u8,
    def: *const providers.ProviderDef,
    provider_key: ?[]const u8,
    active_session: ?*?*session_mod.Session,
};

pub fn maybeScheduleTurn3AiTitle(
    alloc: std.mem.Allocator,
    s: *session_mod.Session,
    user_text: []const u8,
    ctx: ScheduleCtx,
) void {
    if (s.custom_title.len > 0) return;
    // Only upgrade from turn-1 derived title (gen 1) or when no AI title yet but we want
    // to be safe; spec says "turn 3 AI upgrade..." so trigger on 3rd real user turn.
    // Count existing real user turns (current not appended yet).
    var user_turns: usize = 0;
    for (s.messages.items) |sm| {
        if (isRealUserTurnMessage(sm)) user_turns += 1;
    }
    const this_turn = user_turns + 1;
    if (this_turn != 3) return;
    // Do not clobber a newer/richer title generation.
    if (s.ai_title_gen >= 3) return;

    const path = s.path orelse return;
    const tail = collectConversationTailForTitle(alloc, s, user_text) catch return;
    errdefer alloc.free(tail);

    // Snapshot active target/config (best-effort). Title upgrade must never block.
    const def = ctx.def;
    const key = ctx.provider_key orelse ctx.api_key_global;
    const job = alloc.create(AiTitleJob) catch {
        alloc.free(tail);
        return;
    };
    job.* = .{
        .allocator = alloc,
        .session_path = alloc.dupe(u8, path) catch {
            alloc.destroy(job);
            alloc.free(tail);
            return;
        },
        .expected_gen = 3,
        .tail = tail,
        .provider_id = alloc.dupe(u8, def.id) catch {
            alloc.free(job.session_path);
            alloc.destroy(job);
            alloc.free(tail);
            return;
        },
        .base_url = alloc.dupe(u8, def.base_url) catch {
            alloc.free(job.provider_id);
            alloc.free(job.session_path);
            alloc.destroy(job);
            alloc.free(tail);
            return;
        },
        .model = alloc.dupe(u8, ctx.model) catch {
            alloc.free(job.base_url);
            alloc.free(job.provider_id);
            alloc.free(job.session_path);
            alloc.destroy(job);
            alloc.free(tail);
            return;
        },
        .api_key = if (key) |k| (alloc.dupe(u8, k) catch null) else null,
        .kind = chat.kindForProvider(def.id),
        .io = ctx.io,
        .active_session = ctx.active_session,
    };
    // Mark intent so a late turn-1 async result (if ever introduced) cannot win over turn-3.
    s.ai_title_gen = 3;

    const th = std.Thread.spawn(.{}, aiTitleWorker, .{job}) catch {
        job.deinit();
        return;
    };
    th.detach();
}

pub fn collectConversationTailForTitle(gpa: std.mem.Allocator, s: *session_mod.Session, current_user: []const u8) ![]u8 {
    // Recent context wins, bounded to last 1000 chars total.
    var rev_chunks: std.ArrayList([]const u8) = .empty;
    defer rev_chunks.deinit(gpa);

    var total: usize = 0;
    const max_chars: usize = 1000;

    const pushChunk = struct {
        fn f(alloc: std.mem.Allocator, list: *std.ArrayList([]const u8), tot: *usize, label: []const u8, text: []const u8, limit: usize) void {
            if (tot.* >= limit) return;
            const t = std.mem.trim(u8, text, " \t\r\n");
            if (t.len == 0) return;
            const prefix_len = label.len + 2; // "U: "
            const room = limit - tot.*;
            if (room <= prefix_len) return;
            const take = @min(t.len, room - prefix_len);
            const start = if (t.len > take) t.len - take else 0;
            const slice = t[start..];
            const chunk = std.fmt.allocPrint(alloc, "{s}: {s}\n", .{ label, slice }) catch return;
            list.append(alloc, chunk) catch {
                alloc.free(chunk);
                return;
            };
            tot.* += chunk.len;
        }
    }.f;

    // Include current user prompt first (most recent).
    pushChunk(gpa, &rev_chunks, &total, "U", current_user, max_chars);
    // Then walk backwards through session messages.
    var i: usize = s.messages.items.len;
    while (i > 0 and total < max_chars) {
        i -= 1;
        const msg = s.messages.items[i];
        switch (msg.role) {
            .user => {
                if (agent_loop.isHarnessInternalUserMessage(msg.content)) continue;
                pushChunk(gpa, &rev_chunks, &total, "U", msg.content, max_chars);
            },
            .assistant => pushChunk(gpa, &rev_chunks, &total, "A", msg.content, max_chars),
            else => {},
        }
    }

    // Reverse to chronological order, keep within 1000 chars from the end.
    var out: std.ArrayList(u8) = .empty;
    errdefer {
        for (rev_chunks.items) |c| gpa.free(c);
        out.deinit(gpa);
    }
    var j: usize = rev_chunks.items.len;
    while (j > 0) {
        j -= 1;
        try out.appendSlice(gpa, rev_chunks.items[j]);
        gpa.free(rev_chunks.items[j]);
    }
    // Trim to last 1000 chars if needed (recent context wins).
    if (out.items.len > max_chars) {
        const start = out.items.len - max_chars;
        std.mem.copyForwards(u8, out.items[0 .. out.items.len - start], out.items[start..]);
        out.shrinkRetainingCapacity(out.items.len - start);
    }
    return out.toOwnedSlice(gpa);
}

pub fn extractAiTitleJson(arena: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.mem.eql(u8, trimmed, "null")) return null;

    // Try parse whole response as JSON value first.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch null;
    if (parsed) |v| {
        switch (v) {
            .null => return null,
            .string => |s| return normalizeAiTitleCandidate(s),
            .object => |o| {
                if (o.get("title")) |tv| {
                    if (tv == .string) return normalizeAiTitleCandidate(tv.string);
                    if (tv == .null) return null;
                }
            },
            else => {},
        }
    }

    // Fallback: find a JSON object/string snippet in noisy output.
    if (std.mem.indexOf(u8, trimmed, "\"title\"")) |k| {
        if (std.mem.indexOfScalarPos(u8, trimmed, k, ':')) |colon| {
            var i = colon + 1;
            while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t' or trimmed[i] == '\n' or trimmed[i] == '\r')) i += 1;
            if (i + 4 <= trimmed.len and std.mem.eql(u8, trimmed[i .. i + 4], "null")) return null;
            if (i < trimmed.len and trimmed[i] == '"') {
                i += 1;
                const start = i;
                var esc = false;
                while (i < trimmed.len) : (i += 1) {
                    if (esc) {
                        esc = false;
                        continue;
                    }
                    if (trimmed[i] == '\\') {
                        esc = true;
                        continue;
                    }
                    if (trimmed[i] == '"') {
                        return normalizeAiTitleCandidate(trimmed[start..i]);
                    }
                }
            }
        }
    }
    return null;
}

pub fn normalizeAiTitleCandidate(s: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n\"'");
    if (t.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(t, "null")) return null;
    // Basic sanity: 3-7 words preferred; reject obviously bad long/vague forms softly by trimming.
    var words: usize = 0;
    var in_word = false;
    for (t) |c| {
        const ws = c == ' ' or c == '\t' or c == '\n' or c == '\r';
        if (ws) {
            in_word = false;
        } else if (!in_word) {
            in_word = true;
            words += 1;
        }
    }
    if (words == 0) return null;
    if (words > 12) return null; // clearly not a short title
    if (t.len > 80) return null;
    return t;
}

pub fn aiTitleWorker(job: *AiTitleJob) void {
    defer job.deinit();

    var arena_state = std.heap.ArenaAllocator.init(job.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Build request.
    var url_buf: [1024]u8 = undefined;
    const url = if (job.kind == .anthropic)
        (std.mem.print(&url_buf, "{s}/messages", .{job.base_url}) catch return)
    else
        (std.mem.print(&url_buf, "{s}/chat/completions", .{job.base_url}) catch return);

    const sys =
        "Generate a short session title for this coding conversation. " ++
        "Return JSON only: {\"title\":\"...\"} or null. " ++
        "Rules: 3-7 words, sentence case, specific, no trailing period. " ++
        "Good: Fix login button on mobile. " ++
        "Bad: Code changes. Bad: Investigate and fix the issue where... Bad: Fix Login Button On Mobile. " ++
        "If you cannot produce a good title, return null.";
    const user_prompt = std.fmt.allocPrint(
        arena,
        "Conversation tail (most recent context):\n{s}\n\nReturn only JSON.",
        .{job.tail},
    ) catch return;

    const msgs = [_]chat.ChatMessage{
        .{ .role = "system", .content = sys },
        .{ .role = "user", .content = user_prompt },
    };

    var body_buf: [32 * 1024]u8 = undefined;
    // Use low effort for cheap/fast upgrade.
    const body = chat.buildBodyMessages(&body_buf, job.model, &msgs, .low, "", job.kind) catch return;

    var http = http_client.Http.init(job.allocator, job.io);
    defer http.deinit();

    const extra_headers: []const http_client.Http.ExtraHeader = &.{};

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(job.allocator);
    const Sink = struct { gpa: std.mem.Allocator, buf: *std.ArrayList(u8) };
    var sink = Sink{ .gpa = job.allocator, .buf = &out };
    const cb: chat.Callbacks = .{
        .userdata = &sink,
        .onDelta = struct {
            fn f(ud: ?*anyopaque, d: []const u8) void {
                const s: *Sink = @ptrCast(@alignCast(ud.?));
                s.buf.appendSlice(s.gpa, d) catch {};
            }
        }.f,
    };

    chat.streamChat(job.allocator, &http, url, job.api_key, @constCast(body), cb, job.kind, false, extra_headers) catch return;
    if (out.items.len == 0) return;

    const title = extractAiTitleJson(arena, out.items) orelse return;

    // Apply only if conditions still hold: no custom title, generation matches, session unchanged (same path/meta state).
    const meta_now = sessionindex.readMeta(arena, job.io, job.session_path);
    if (meta_now.custom_title.len > 0) return;
    // A newer/richer generation must not be clobbered.
    if (meta_now.ai_title_gen > job.expected_gen) return;
    // Turn-3 upgrade may replace turn-1 derived title (gen 1) or empty/unset (gen 0), or the same gen.
    if (job.expected_gen == 3) {
        if (!(meta_now.ai_title_gen == 0 or meta_now.ai_title_gen == 1 or meta_now.ai_title_gen == 3)) return;
    } else if (meta_now.ai_title_gen != 0 and meta_now.ai_title_gen != job.expected_gen) {
        return;
    }

    sessionindex.writeMeta(job.io, arena, job.session_path, .{
        .name = meta_now.name,
        .model = meta_now.model,
        .created_at = meta_now.created_at,
        .custom_title = meta_now.custom_title,
        .ai_title = title,
        .tag = meta_now.tag,
        .forked_from = meta_now.forked_from,
        .ai_title_gen = job.expected_gen,
        .summary = meta_now.summary,
        .prompts_asked = meta_now.prompts_asked,
        .permissions_asked = meta_now.permissions_asked,
        .escs = meta_now.escs,
    }) catch return;

    // Best-effort in-memory update if this is still the active session.
    if (job.active_session) |sp| {
        if (sp.*) |s| {
            if (s.path) |p| {
                if (std.mem.eql(u8, p, job.session_path) and s.custom_title.len == 0 and s.ai_title_gen <= job.expected_gen) {
                    if (s.ai_title.len > 0) s.allocator.free(s.ai_title);
                    s.ai_title = s.allocator.dupe(u8, title) catch s.ai_title;
                    if (s.ai_title.len > 0) s.ai_title_gen = job.expected_gen;
                }
            }
        }
    }
}

test "deriveTitleFromPrompt: first non-empty line, collapsed and bounded" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Fix login button on mobile",
        deriveTitleFromPrompt(&buf, "\n\n  Fix   login\tbutton  on mobile \nsecond line"),
    );
    try std.testing.expectEqualStrings("", deriveTitleFromPrompt(&buf, "\n \t \n"));
    const long = "a very long prompt line that keeps going well past the title bound and should be cut on a word boundary instead of mid word";
    const got = deriveTitleFromPrompt(&buf, long);
    try std.testing.expect(got.len <= 60);
    try std.testing.expect(std.mem.indexOf(u8, got, "mid word") == null);
}

test "normalizeAiTitleCandidate: only short, specific titles pass" {
    try std.testing.expectEqualStrings("Fix login on mobile", normalizeAiTitleCandidate("  \"Fix login on mobile\" ").?);
    try std.testing.expect(normalizeAiTitleCandidate("null") == null);
    try std.testing.expect(normalizeAiTitleCandidate("") == null);
    try std.testing.expect(normalizeAiTitleCandidate("one two three four five six seven eight nine ten eleven twelve thirteen") == null);
}

test "extractAiTitleJson: object, string, noisy snippet and null" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings("Fix the parser", extractAiTitleJson(a, "{\"title\":\"Fix the parser\"}").?);
    try std.testing.expectEqualStrings("Fix the parser", extractAiTitleJson(a, "\"Fix the parser\"").?);
    try std.testing.expectEqualStrings("Fix the parser", extractAiTitleJson(a, "noise before {\"title\":\"Fix the parser\"} noise after").?);
    try std.testing.expect(extractAiTitleJson(a, "{\"title\":null}") == null);
    try std.testing.expect(extractAiTitleJson(a, "null") == null);
    try std.testing.expect(extractAiTitleJson(a, "") == null);
}
