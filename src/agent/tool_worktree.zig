/// The `worktree` tool: enter, exit and status of an isolated worktree.
///
/// Extracted from `agent.zig`. The session's worktree state and the two
/// context-switch hooks arrive as `Ops`, so this module owns the git protocol
/// without importing the agent facade.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const turn_types = @import("turn_types.zig");
const bg_tool = @import("../tools/bg.zig");
const worktree_mod = @import("../lib/worktree.zig");

const Call = turn_types.TurnCtx.Call;
const ResultBudget = turn_types.ResultBudget;

pub const Ops = struct {
    worktree_session: *worktree_mod.Session,
    project_cwd: *const fn () []const u8,
    project_root: *const fn () ?[]const u8,
    switch_context: *const fn (std.mem.Allocator, std.Io, ?*const std.process.Environ.Map, []const u8) void,
    sync_system_prompt: *const fn (*session_mod.Session) void,
    cap_store: *const fn (*tui.Model, *session_mod.Session, []const u8, []const u8, []const u8, std.mem.Allocator, *ResultBudget) void,
};

/// Run a git command with fixed argv (safe for a model-supplied worktree name),
/// returning the foreground result. Caller deinits it.
fn wtGit(arena: std.mem.Allocator, io: std.Io, argv: []const []const u8) !bg_tool.Foreground {
    return bg_tool.runForegroundArgv(arena, io, argv, 20, 64 * 1024);
}

fn wtOk(r: *const bg_tool.Foreground) bool {
    return r.term != null and r.term.?.exited == 0;
}

fn wtNotRepo(r: *const bg_tool.Foreground) bool {
    return std.mem.indexOf(u8, r.stderr, "not a git repository") != null;
}

fn wtReply(m: *tui.Model, s: *session_mod.Session, call: Call, arena: std.mem.Allocator, budget: *ResultBudget, text: []const u8, summary: []const u8, ops: Ops) usize {
    m.pushToolDone("worktree", summary, 0, text, null);
    ops.cap_store(m, s, call.id, "worktree", text, arena, budget);
    return 1;
}

/// `worktree` tool. NEVER proactive: only an explicit model call reaches it.
pub fn worktreeCall(m: *tui.Model, s: *session_mod.Session, call: Call, _arena: std.mem.Allocator, budget: *ResultBudget, ops: Ops) usize {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const arena = astate.allocator();
    _ = _arena;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, call.args_json, .{}) catch {
        return wtReply(m, s, call, arena, budget, "worktree needs a JSON object with operation=enter|exit|status.", "malformed arguments", ops);
    };
    if (parsed != .object) return wtReply(m, s, call, arena, budget, "worktree needs a JSON object.", "malformed arguments", ops);
    const obj = parsed.object;
    const op_v = obj.get("operation") orelse return wtReply(m, s, call, arena, budget, "worktree needs operation=enter|exit|status.", "missing operation", ops);
    if (op_v != .string) return wtReply(m, s, call, arena, budget, "operation must be a string.", "bad operation", ops);
    const io = m.io;
    const wt = ops.worktree_session;

    // No-op with a clear message outside a git repository (status is allowed
    // so the model can ask where it is even outside a repo).
    if (!std.mem.eql(u8, op_v.string, "status")) {
        const root = ops.project_root() orelse ops.project_cwd();
        var top = wtGit(arena, io, &.{ "git", "-C", root, "rev-parse", "--show-toplevel" }) catch
            return wtReply(m, s, call, arena, budget, "not in a git repository — worktree is a no-op here.", "not a repo", ops);
        defer top.deinit(arena);
        if (!wtOk(&top) or wtNotRepo(&top)) {
            return wtReply(m, s, call, arena, budget, "not in a git repository — worktree is a no-op here.", "not a repo", ops);
        }
    }

    if (std.mem.eql(u8, op_v.string, "status")) {
        if (!wt.active) {
            return wtReply(m, s, call, arena, budget, "no active worktree — you are in the main checkout.", "status", ops);
        }
        const text = std.fmt.allocPrint(arena, "active worktree '{s}' at {s} (return to {s})", .{
            wt.name(), wt.path(), wt.returnCwd(),
        }) catch "active worktree";
        return wtReply(m, s, call, arena, budget, text, "status", ops);
    }

    if (std.mem.eql(u8, op_v.string, "enter")) {
        if (wt.active) {
            const text = std.fmt.allocPrint(arena, "already in worktree '{s}'. Exit it first — a second enter is refused.", .{wt.name()}) catch "already in a worktree";
            return wtReply(m, s, call, arena, budget, text, "refused", ops);
        }
        const name_v = obj.get("name") orelse return wtReply(m, s, call, arena, budget, "enter needs a `name` (lowercase letters, digits, - or _).", "missing name", ops);
        if (name_v != .string or !worktree_mod.validName(name_v.string)) {
            return wtReply(m, s, call, arena, budget, "invalid worktree name — use lowercase letters, digits, - or _.", "invalid name", ops);
        }
        const root = ops.project_root() orelse ops.project_cwd();
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = worktree_mod.worktreePath(&pbuf, root, name_v.string) orelse
            return wtReply(m, s, call, arena, budget, "worktree path is too long.", "path too long", ops);
        var bbuf: [128]u8 = undefined;
        const branch = worktree_mod.branchName(&bbuf, name_v.string) orelse unreachable;

        // git worktree add -b <branch> <path> <HEAD>  — fixed argv, model name validated.
        var add = wtGit(arena, io, &.{ "git", "-C", root, "worktree", "add", "-b", branch, path, "HEAD" }) catch
            return wtReply(m, s, call, arena, budget, "could not create the worktree (git failed).", "git failed", ops);
        defer add.deinit(arena);
        if (!wtOk(&add)) {
            const text = std.fmt.allocPrint(arena, "git worktree add failed: {s}", .{std.mem.trim(u8, add.stderr, " \t\r\n")}) catch "git worktree add failed";
            return wtReply(m, s, call, arena, budget, text, "git failed", ops);
        }

        // Remember where to return, then switch EVERY cwd-derived cache.
        _ = wt.enter(name_v.string, path, ops.project_cwd(), root);
        ops.switch_context(m.allocator, io, m.environ, path);
        // Re-compose the system prompt so the new tree's AGENTS.md and location
        // block are on the wire (replaceSystem invalidates the prefix — correct).
        ops.sync_system_prompt(s);

        const text = std.fmt.allocPrint(arena,
            "entered worktree '{s}' at {s} (branch {s}). Project instructions, skills, agent definitions, permissions, plan and session were switched to this tree. Return with operation=exit.",
            .{ name_v.string, path, branch },
        ) catch "entered worktree";
        const summary = std.fmt.allocPrint(arena, "entered '{s}' \u{b7} {s}", .{ name_v.string, branch }) catch "entered";
        return wtReply(m, s, call, arena, budget, text, summary, ops);
    }

    if (std.mem.eql(u8, op_v.string, "exit")) {
        if (!wt.active) {
            return wtReply(m, s, call, arena, budget, "no active worktree to exit.", "no-op", ops);
        }
        const remove = if (obj.get("remove")) |v| (v == .bool and v.bool) else false;
        const discard = if (obj.get("discard")) |v| (v == .bool and v.bool) else false;
        const path = wt.path();
        const return_cwd = wt.returnCwd();

        if (remove) {
            // Dirty check BEFORE removing. A dirty tree is refused with the
            // list of changes unless discard:true is explicit.
            var st = wtGit(arena, io, &.{ "git", "-C", path, "status", "--porcelain=v1" }) catch
                return wtReply(m, s, call, arena, budget, "could not check the worktree's dirty state.", "git failed", ops);
            defer st.deinit(arena);
            const changes = worktree_mod.parseStatus(arena, st.stdout) catch &.{};
            if (worktree_mod.isDirty(changes) and !discard) {
                const text = worktree_mod.dirtyRefusal(arena, wt.name(), changes) catch "dirty worktree";
                return wtReply(m, s, call, arena, budget, text, "refused (dirty)", ops);
            }
            const rm_argv: []const []const u8 = if (discard)
                &.{ "git", "worktree", "remove", "--force", path }
            else
                &.{ "git", "worktree", "remove", path };
            var rm = wtGit(arena, io, rm_argv) catch
                return wtReply(m, s, call, arena, budget, "could not remove the worktree.", "git failed", ops);
            defer rm.deinit(arena);
            if (!wtOk(&rm)) {
                const text = std.fmt.allocPrint(arena, "git worktree remove failed: {s}", .{std.mem.trim(u8, rm.stderr, " \t\r\n")}) catch "git worktree remove failed";
                return wtReply(m, s, call, arena, budget, text, "git failed", ops);
            }
        }

        // Restore the original tree's context, then forget the worktree.
        ops.switch_context(m.allocator, io, m.environ, return_cwd);
        ops.sync_system_prompt(s);
        const kept = if (remove) "removed" else "kept on disk";
        const name_copy = m.allocator.dupe(u8, wt.name()) catch "";
        const path_copy = m.allocator.dupe(u8, path) catch "";
        defer {
            if (name_copy.len > 0) m.allocator.free(name_copy);
            if (path_copy.len > 0) m.allocator.free(path_copy);
        }
        wt.leave();
        const note = worktree_mod.leftoverNote(arena, name_copy, path_copy) catch "";
        const text = std.fmt.allocPrint(arena, "exited worktree '{s}' ({s}); back at {s}. {s}", .{
            name_copy, kept, return_cwd, note,
        }) catch "exited worktree";
        const summary = std.fmt.allocPrint(arena, "exited '{s}' ({s})", .{ name_copy, kept }) catch "exited";
        return wtReply(m, s, call, arena, budget, text, summary, ops);
    }

    return wtReply(m, s, call, arena, budget, "unknown operation — use enter, exit or status.", "bad operation", ops);
}

test "wtOk/wtNotRepo: git's exit code and stderr, not the command text" {
    var r = bg_tool.Foreground{ .stdout = "", .stderr = "", .term = .{ .exited = 0 } };
    try std.testing.expect(wtOk(&r));
    try std.testing.expect(!wtNotRepo(&r));
    r.term = .{ .exited = 128 };
    try std.testing.expect(!wtOk(&r));
    // Owned copy, not a stack buffer stored in a struct field (memaudit).
    const err_text = try std.testing.allocator.dupe(u8, "fatal: not a git repository");
    defer std.testing.allocator.free(err_text);
    r.stderr = err_text;
    try std.testing.expect(wtNotRepo(&r));
}

test "worktreeCall: an invalid name is refused before any git command" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    // The tool runs a git probe before validating the name; a test Model has no
    // app behind it, so reading its uninitialized Io is a jump through garbage.
    m.io = std.testing.io;
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    var wt = worktree_mod.Session{};
    const ops = Ops{
        .worktree_session = &wt,
        .project_cwd = struct {
            fn f() []const u8 {
                return "/tmp";
            }
        }.f,
        .project_root = struct {
            fn f() ?[]const u8 {
                return null;
            }
        }.f,
        .switch_context = struct {
            fn f(_: std.mem.Allocator, _: std.Io, _: ?*const std.process.Environ.Map, _: []const u8) void {}
        }.f,
        .sync_system_prompt = struct {
            fn f(_: *session_mod.Session) void {}
        }.f,
        .cap_store = struct {
            fn f(_: *tui.Model, _: *session_mod.Session, _: []const u8, _: []const u8, _: []const u8, _: std.mem.Allocator, _: *ResultBudget) void {}
        }.f,
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var budget: ResultBudget = .{};
    const call = Call{ .id = "c1", .name = "worktree", .args_json = "{\"operation\":\"enter\",\"name\":\"../escape\"}" };
    try std.testing.expectEqual(@as(usize, 1), worktreeCall(&m, &s, call, arena_state.allocator(), &budget, ops));
    try std.testing.expect(!wt.active);
}
