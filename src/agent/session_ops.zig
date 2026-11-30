/// Session lifecycle actions: picker callbacks, rename, branch and resume.
///
/// Extracted from `agent.zig`. Shared state (the active session, project roots,
/// usage counters) arrives as `Ctx`; nothing here imports the agent facade.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const sessionpath = @import("../lib/sessionpath.zig");
const sessionindex = @import("../lib/sessionindex.zig");
const cache_stats = @import("../cache_stats.zig");
const autochk = @import("../autochk.zig");
const summary_policy = @import("summary_policy.zig");
const session_replay = @import("session_replay.zig");

pub const Ctx = struct {
    io: std.Io,
    env: ?*const std.process.Environ.Map,
    session: *?*session_mod.Session,
    session_elided: *usize,
    project_root: *const fn () ?[]const u8,
    project_cwd: *const fn () []const u8,
    append_harness_prompt: *const fn (*tui.Model, []const u8) void,
    refresh_context_usage: *const fn (*tui.Model) void,
    reset_session_files: *const fn (*tui.Model) void,
    sched_load: *const fn (*tui.Model, std.mem.Allocator) void,
};

pub fn onSessionPick(m: *tui.Model, _: u32, index: usize, ctx: Ctx) void {
    if (index >= m.session_picker_paths.items.len) return;
    const path = m.session_picker_paths.items[index];
    // Keep the path alive across the picker close/resume work by copying it;
    // the picker owns its path strings.
    const owned = m.allocator.dupe(u8, path) catch return;
    defer m.allocator.free(owned);
    resumeSessionAtPath(m, owned, ctx);
}

/// Callback for F2 rename in the session picker.
/// `m.picker_rename_target` holds the session path (set by the TUI's F2 handler).
/// Renames the current session's custom title/tag and persists to the Meta sidecar.
pub fn onSessionRename(m: *tui.Model, _: u32, label: []const u8, ctx: Ctx) void {
    const path = m.picker_rename_target orelse {
        m.pushInfo("rename: could not find session path");
        return;
    };

    // The label may have " (current)" appended; strip it for display only.
    const display = if (std.mem.endsWith(u8, label, "  (current)"))
        label[0 .. label.len - "  (current)".len]
    else
        label;

    const s = ctx.session.* orelse {
        m.pushInfoFmt("rename: no active session to rename {s}", .{display});
        return;
    };

    // Only rename if this picker item is the current session.
    if (s.path == null or !std.mem.eql(u8, path, s.path.?)) {
        m.pushInfoFmt("rename: {s} is not the current session (use /rename <name>)", .{display});
        return;
    }

    const trimmed = std.mem.trim(u8, display, " \t\r\n");
    if (trimmed.len == 0) {
        m.pushInfo("rename: empty name");
        return;
    }

    var new_title: ?[]const u8 = null;
    var new_tag: ?[]const u8 = null;
    if (trimmed[0] == '#' and std.mem.indexOfAny(u8, trimmed, " \t\r\n") == null) {
        const t = std.mem.trim(u8, trimmed[1..], " \t\r\n");
        new_tag = t;
    } else if (std.mem.lastIndexOfScalar(u8, trimmed, '#')) |hash| blk: {
        if (hash > 0 and (trimmed[hash - 1] == ' ' or trimmed[hash - 1] == '\t')) {
            const t = std.mem.trim(u8, trimmed[hash + 1 ..], " \t\r\n");
            if (t.len > 0 and std.mem.indexOfAny(u8, t, " \t\r\n") == null) {
                new_title = std.mem.trim(u8, trimmed[0..hash], " \t\r\n");
                new_tag = t;
                break :blk;
            }
        }
        new_title = trimmed;
    } else {
        new_title = trimmed;
    }
    if (new_title) |t| {
        if (t.len == 0) {
            m.pushInfo("rename: empty title");
            return;
        }
        if (t.len > 64) {
            m.pushInfo("rename: title too long (max 64 chars)");
            return;
        }
    }
    if (new_tag) |t| {
        if (t.len > 32) {
            m.pushInfo("rename: tag too long (max 32 chars)");
            return;
        }
    }

    if (new_title) |t| {
        if (s.custom_title.len > 0) s.allocator.free(s.custom_title);
        s.custom_title = s.allocator.dupe(u8, t) catch {
            m.pushInfo("rename: out of memory");
            return;
        };
    }
    if (new_tag) |t| {
        if (s.tag.len > 0) s.allocator.free(s.tag);
        s.tag = if (t.len == 0) "" else (s.allocator.dupe(u8, t) catch {
            m.pushInfo("rename: out of memory");
            return;
        });
    }

    var arena_state = std.heap.ArenaAllocator.init(s.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const meta = sessionindex.readMeta(arena, ctx.io, path);
    sessionindex.writeMeta(ctx.io, arena, path, .{
        .name = meta.name,
        .model = meta.model,
        .created_at = meta.created_at,
        .custom_title = s.custom_title,
        .ai_title = meta.ai_title,
        .tag = s.tag,
        .forked_from = meta.forked_from,
        .ai_title_gen = meta.ai_title_gen,
        .summary = meta.summary,
        .prompts_asked = meta.prompts_asked,
        .permissions_asked = meta.permissions_asked,
        .escs = meta.escs,
    }) catch |err| {
        m.pushInfoFmt("rename: could not save: {s}", .{@errorName(err)});
        return;
    };

    if (new_title != null and new_tag != null) {
        if (s.tag.len > 0)
            m.pushInfoFmt("renamed to \"{s}\" #{s}", .{ s.custom_title, s.tag })
        else
            m.pushInfoFmt("renamed to \"{s}\"", .{s.custom_title});
    } else if (new_title != null) {
        m.pushInfoFmt("renamed to \"{s}\"", .{s.custom_title});
    } else if (s.tag.len > 0) {
        m.pushInfoFmt("session tag set to #{s}", .{s.tag});
    } else {
        m.pushInfo("session tag cleared");
    }
}

// ── turn stats (ROADMAP phase 3) ──────────────────────────────

/// Stats of one turn: tools, files, lines and duration.
///
/// Implementation, ownership rules and tests live in `agent/turn_stats.zig`.
/// The re-export keeps every call site and the public API on one name.

/// 29.6: a session may only be resumed from the project it belongs to (or a
/// worktree of the same repo, best-effort). A foreign project gets the exact,
/// shell-quoted command copied to the clipboard and delivered as a user message
/// — never a silent cross-project resume, and never an error-shaped refusal that
/// hides how to fix it.
fn resumeBelongsHere(arena: std.mem.Allocator, path: []const u8, ctx: Ctx) bool {
    const project_root = ctx.project_root() orelse ctx.project_cwd();
    if (sessionpath.sessionBelongsToProject(arena, ctx.io, ctx.env, project_root, path)) return true;
    // Best-effort same-repo worktree: if the session lives under a legacy
    // `<root>/sessions/` of a git worktree that shares this repo, allow it when
    // our project root and the session's apparent root resolve to the same git
    // root? Without stored project metadata we cannot prove it cheaply; the safe
    // default is to refuse and give the user the command.
    return false;
}

fn refuseForeignResume(m: *tui.Model, path: []const u8, ctx: Ctx) void {
    const id = sessionpath.sessionDisplayId(path);
    // We do not know the foreign project's directory from the session path in
    // the state-dir layout (it is hashed). Give the actionable id and tell the
    // user to run it from that project; copy the resume command.
    const cmd = std.fmt.allocPrint(m.allocator, "zode --resume {s}", .{id}) catch return;
    defer m.allocator.free(cmd);
    m.setCopyPending(cmd);
    m.pushInfoFmt("that session belongs to a different project. Resume it from that project: {s} (copied to clipboard)", .{cmd});
    ctx.append_harness_prompt(m, "The user asked to resume a session that belongs to a different project. Do not resume it here. Tell them to run the copied command from that session's project directory.");
}

fn copySidecarIfExists(arena: std.mem.Allocator, src_session_path: []const u8, suffix: []const u8, dst_session_path: []const u8, ctx: Ctx) !void {
    const src = try std.fmt.allocPrint(arena, "{s}{s}", .{ src_session_path, suffix });
    const dst = try std.fmt.allocPrint(arena, "{s}{s}", .{ dst_session_path, suffix });
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, src, arena, .limited(4 * 1024 * 1024)) catch return;
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = dst, .data = data }) catch {};
}

fn copyDirRecursiveIfExists(arena: std.mem.Allocator, src: []const u8, dst: []const u8, ctx: Ctx) !void {
    var dir = std.Io.Dir.cwd().openDir(ctx.io, src, .{ .iterate = true }) catch return;
    defer dir.close(ctx.io);
    std.Io.Dir.cwd().createDirPath(ctx.io, dst) catch {};
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |e| {
        const sp = try std.fs.path.join(arena, &.{ src, e.name });
        const dp = try std.fs.path.join(arena, &.{ dst, e.name });
        switch (e.kind) {
            .file => {
                const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, sp, arena, .limited(64 * 1024 * 1024)) catch continue;
                std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = dp, .data = data }) catch {};
            },
            .directory => copyDirRecursiveIfExists(arena, sp, dp, ctx) catch {},
            else => {},
        }
    }
}

fn makeBranchTitle(gpa: std.mem.Allocator, arena: std.mem.Allocator, base: []const u8, ctx: Ctx) []const u8 {
    const entries = sessionindex.scan(arena, ctx.io, session_mod.sessions_dir);
    var n: usize = 0;
    while (n < 1000) : (n += 1) {
        const cand = if (n == 0)
            (std.fmt.allocPrint(gpa, "{s}", .{base}) catch return base)
        else if (n == 1)
            (std.fmt.allocPrint(gpa, "{s} (Branch)", .{base}) catch return base)
        else
            (std.fmt.allocPrint(gpa, "{s} (Branch {d})", .{ base, n }) catch return base);
        var taken = false;
        for (entries) |e| {
            const t = e.title(sessionpath.sessionDisplayId(e.path));
            if (std.mem.eql(u8, t, cand)) {
                taken = true;
                break;
            }
            if (e.custom_title.len > 0 and std.mem.eql(u8, e.custom_title, cand)) {
                taken = true;
                break;
            }
            if (e.name.len > 0 and std.mem.eql(u8, e.name, cand)) {
                taken = true;
                break;
            }
        }
        if (!taken) return cand;
        gpa.free(cand);
    }
    return std.fmt.allocPrint(gpa, "{s} (Branch)", .{base}) catch base;
}

/// 30.4: fork/branch the current session into a new session file.
pub fn branchSession(m: *tui.Model, arg: ?[]const u8, ctx: Ctx) void {
    const s = ctx.session.* orelse {
        m.pushInfo("no active session to branch");
        return;
    };
    const src_path = s.path orelse {
        m.pushInfo("current session has no file path to branch");
        return;
    };

    s.flush();
    s.persistScrollState() catch {};
    s.saveCapsSidecar();
    s.saveCompactSidecar();

    var arena_state = std.heap.ArenaAllocator.init(m.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const now = std.Io.Timestamp.now(ctx.io, .real);
    const ts_us: u64 = @intCast(@divTrunc(now.nanoseconds, 1000));
    const alphabet = "0123456789abcdefghjkmnpqrstvwxyz";
    var new_id: [8]u8 = undefined;
    var v = ts_us;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        new_id[i] = alphabet[@intCast(v & 31)];
        v >>= 5;
    }
    const new_path = std.fmt.allocPrint(a, "{s}{c}zode-{s}.jsonl", .{ session_mod.sessions_dir, std.fs.path.sep, &new_id }) catch {
        m.pushError("could not create branch session path");
        return;
    };

    const src_data = std.Io.Dir.cwd().readFileAlloc(ctx.io, src_path, a, .limited(64 * 1024 * 1024)) catch |err| {
        m.pushErrorFmt("could not read session to branch: {t}", .{err});
        return;
    };
    std.Io.Dir.cwd().createDirPath(ctx.io, session_mod.sessions_dir) catch {};
    {
        var dst = std.Io.Dir.cwd().createFile(ctx.io, new_path, .{ .truncate = true, .permissions = session_mod.session_mode }) catch |err| {
            m.pushErrorFmt("could not create branch session: {t}", .{err});
            return;
        };
        defer dst.close(ctx.io);
        dst.setPermissions(ctx.io, session_mod.session_mode) catch {};
        dst.writeStreamingAll(ctx.io, src_data) catch |err| {
            m.pushErrorFmt("could not write branch session: {t}", .{err});
            return;
        };
    }

    const src_stem = std.fs.path.stem(src_path);
    const new_stem = std.fs.path.stem(new_path);
    const src_id = sessionpath.sessionDisplayId(src_path);

    copySidecarIfExists(a, src_path, ".caps.json", new_path, ctx) catch {};
    copySidecarIfExists(a, src_path, ".compact.json", new_path, ctx) catch {};

    const src_tr = std.fmt.allocPrint(a, "{s}{c}tool-results{c}{s}", .{ session_mod.sessions_dir, std.fs.path.sep, std.fs.path.sep, src_stem }) catch null;
    const dst_tr = std.fmt.allocPrint(a, "{s}{c}tool-results{c}{s}", .{ session_mod.sessions_dir, std.fs.path.sep, std.fs.path.sep, new_stem }) catch null;
    if (src_tr != null and dst_tr != null) {
        copyDirRecursiveIfExists(a, src_tr.?, dst_tr.?, ctx) catch {};
    }

    const src_meta = sessionindex.readMeta(a, ctx.io, src_path);
    const base_title = blk: {
        if (src_meta.custom_title.len > 0) break :blk src_meta.custom_title;
        if (src_meta.ai_title.len > 0) break :blk src_meta.ai_title;
        if (src_meta.name.len > 0) break :blk src_meta.name;
        break :blk src_id;
    };
    const requested = if (arg) |x| std.mem.trim(u8, x, " \t\r\n") else "";
    const branch_title = if (requested.len > 0)
        (m.allocator.dupe(u8, requested) catch requested)
    else
        makeBranchTitle(m.allocator, a, base_title, ctx);
    defer if (requested.len == 0) m.allocator.free(branch_title);

    sessionindex.writeMeta(ctx.io, a, new_path, .{
        .name = src_meta.name,
        .model = src_meta.model,
        .created_at = @intCast(@divTrunc(now.nanoseconds, 1_000_000_000)),
        .custom_title = branch_title,
        .ai_title = "",
        .tag = src_meta.tag,
        .forked_from = src_id,
        .ai_title_gen = 0,
        .summary = src_meta.summary,
        .prompts_asked = src_meta.prompts_asked,
        .permissions_asked = src_meta.permissions_asked,
        .escs = src_meta.escs,
    }) catch |err| {
        m.pushErrorFmt("branched session created but could not write metadata: {t}", .{err});
    };

    const resume_cmd = std.fmt.allocPrint(m.allocator, "zode --resume {s}", .{src_id}) catch null;
    if (resume_cmd) |cmd| {
        m.setCopyPending(cmd);
        m.allocator.free(cmd);
    }
    m.pushInfoFmt("Branched \"{s}\". To resume the original: zode --resume {s}", .{ branch_title, src_id });
}

fn resumeSessionAtPath(m: *tui.Model, path: []const u8, ctx: Ctx) void {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const a = astate.allocator();
    if (!resumeBelongsHere(a, path, ctx)) {
        refuseForeignResume(m, path, ctx);
        return;
    }
    if (ctx.session.*) |old| {
        old.persistScrollState() catch {};
        m.allocator.destroy(old);
        ctx.session.* = null;
    }
    cache_stats.session.reset();
    const s = session_mod.Session.resumePath(m.allocator, ctx.io, path) catch |err| {
        // 29.6: "when the index says not found, read the file directly before
        // telling the user it does not exist" — resumePath already reads the file;
        // a missing/corrupt file is reported honestly.
        m.pushInfoFmt("could not resume {s}: {t}", .{ path, err });
        return;
    };
    ctx.session.* = s;
    m.session = s;
    m.bg.setSession(m.allocator, ctx.io, s.path);
    cache_stats.session = s.usage_stats;
    // 30.5: restore session counters/cost-visible usage state on resume.
    // cache_stats is the source of live cost/usage UI; session usage_stats holds the persisted snapshot.
    // (cost_mod is per-session module state reset elsewhere; usage snapshot is what we persist/restore.)
    ctx.session_elided.* = 0;
    summary_policy.resetSummaries();
    autochk.forgetGitRepoProbe();
    ctx.reset_session_files(m);
    m.clearPlan();
    session_replay.replaySessionMessages(m, s);
    session_replay.hydratePlanFromSession(m, s);
    m.applyScrollState(s.getScrollState());
    if (s.consistency_mismatch) {
        if (s.checkpoint_expected_messages) |expected| {
            m.pushInfoFmt("session resumed with consistency mismatch: expected {d} messages, found {d}", .{ expected, s.checkpoint_actual_messages });
        } else {
            m.pushInfo("session resumed with consistency mismatch");
        }
    }
    m.pushInfoFmt("session resumed: {s} · {d} messages · prompts {d} · permissions {d} · ESCs {d}", .{
        std.fs.path.basename(path),
        s.messages.items.len,
        s.prompts_asked,
        s.permissions_asked,
        s.escs,
    });
    ctx.refresh_context_usage(m);
}

/// `/resume <term>` (29.6): resolve UUID → file → exact title. Never opens a
/// picker. Ambiguity is an error with the count.
pub fn resumeTerm(m: *tui.Model, term: []const u8, ctx: Ctx) void {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const a = astate.allocator();

    // Direct file path.
    if (std.mem.endsWith(u8, term, ".jsonl")) {
        if (std.Io.Dir.cwd().statFile(ctx.io, term, .{})) |_| {
            resumeSessionAtPath(m, term, ctx);
            return;
        } else |_| {}
    }

    // Scan sessions for id/filename and exact title matches.
    var matches: std.ArrayList([]const u8) = .empty;
    defer matches.deinit(a);
    const all = sessionindex.scan(a, ctx.io, session_mod.sessions_dir);
    for (all) |e| {
        const base = std.fs.path.basename(e.path);
        const id = sessionpath.sessionDisplayId(e.path);
        const title = e.title(base);
        const by_id = std.mem.eql(u8, term, id) or std.mem.eql(u8, term, base) or
            std.mem.eql(u8, term, e.path) or std.mem.indexOf(u8, base, term) != null;
        const by_title = std.mem.eql(u8, term, title);
        if (by_id or by_title) matches.append(a, e.path) catch {};
    }
    if (matches.items.len == 1) {
        resumeSessionAtPath(m, matches.items[0], ctx);
        return;
    }
    if (matches.items.len > 1) {
        m.pushInfoFmt("Found {d} sessions matching {s}. Use /resume to pick.", .{ matches.items.len, term });
        return;
    }
    // 29.6: index said not found — try reading a direct `zode-<term>.jsonl` path
    // before giving up.
    const direct = std.fmt.allocPrint(a, "{s}/zode-{s}.jsonl", .{ session_mod.sessions_dir, term }) catch null;
    if (direct) |p| {
        if (std.Io.Dir.cwd().statFile(ctx.io, p, .{})) |_| {
            resumeSessionAtPath(m, p, ctx);
            return;
        } else |_| {}
    }
    m.pushInfoFmt("no session matching {s}. Use /resume to pick.", .{term});
}




fn testRoot() ?[]const u8 {
    return null;
}
fn testCwd() []const u8 {
    return "/tmp";
}
fn noPrompt(_: *tui.Model, _: []const u8) void {}
fn noRefresh(_: *tui.Model) void {}
fn noReset(_: *tui.Model) void {}
fn noSched(_: *tui.Model, _: std.mem.Allocator) void {}

fn testCtx(session: *?*session_mod.Session, elided: *usize) Ctx {
    return .{
        .io = std.testing.io,
        .env = null,
        .session = session,
        .session_elided = elided,
        .project_root = testRoot,
        .project_cwd = testCwd,
        .append_harness_prompt = noPrompt,
        .refresh_context_usage = noRefresh,
        .reset_session_files = noReset,
        .sched_load = noSched,
    };
}

test "onSessionRename: no active session is reported, not a crash" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var current: ?*session_mod.Session = null;
    var elided: usize = 0;
    const target = try std.testing.allocator.dupe(u8, "/tmp/zode-rename-test.jsonl");
    defer std.testing.allocator.free(target);
    m.picker_rename_target = target;
    onSessionRename(&m, 0, "new title", testCtx(&current, &elided));
    var found = false;
    for (m.pending.items) |p| {
        if (std.mem.indexOf(u8, p.text, "no active session to rename") != null) found = true;
    }
    try std.testing.expect(found);
}
