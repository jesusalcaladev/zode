/// The single dispatcher for one assistant message's tool calls.
///
/// Extracted from `agent.zig`. It owns only the wiring: the actual handlers and
/// the agent state they need arrive in `Ctx`.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const tool_exec = @import("tool_exec.zig");
const turn_types = @import("turn_types.zig");
const permrules = @import("../lib/permrules.zig");

const TurnCtx = turn_types.TurnCtx;
const Call = TurnCtx.Call;
const ResultBudget = turn_types.ResultBudget;

pub const Ctx = struct {
    io: std.Io,
    perm_rules: permrules.Set,
    /// Any user hooks loaded: parallel workers cannot run hooks, so a
    /// loaded hook set forces the serial path (which fires them).
    hooks_loaded: bool = false,
    ask: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    skill: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    review: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    advisor: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    config: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    send_user_message: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    worktree: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    schedule: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    memory: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    task: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *ResultBudget) usize,
    task_batch: *const fn (*tui.Model, *session_mod.Session, *TurnCtx, usize, usize, std.mem.Allocator, *ResultBudget) tool_exec.ParallelResult,
    exec_one: *const fn (*tui.Model, *session_mod.Session, Call, std.mem.Allocator, *usize, *ResultBudget) usize,
    arg_summary: *const fn ([]const u8, []const u8, std.mem.Allocator) []const u8,
    result_summary: *const fn ([]const u8, []const u8, std.mem.Allocator) []const u8,
    set_status: *const fn (*tui.Model, tui.StatusKind, []const u8) void,
    cap_store: *const fn (*tui.Model, *session_mod.Session, []const u8, []const u8, []const u8, std.mem.Allocator, *ResultBudget) void,
    note_tool: *const fn () void,
};

pub fn execToolCalls(m: *tui.Model, s: *session_mod.Session, t: *TurnCtx, ctx: Ctx) !void {
    const SCtx = struct { m: *tui.Model, s: *session_mod.Session, ctx: Ctx };
    var sctx = SCtx{ .m = m, .s = s, .ctx = ctx };
    const S = struct {
        fn askW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.ask(m_, s_, call, a, b);
        }
        fn skillW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.skill(m_, s_, call, a, b);
        }
        fn reviewW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.review(m_, s_, call, a, b);
        }
        fn advisorW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.advisor(m_, s_, call, a, b);
        }
        fn configW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.config(m_, s_, call, a, b);
        }
        fn sendUserMessageW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.send_user_message(m_, s_, call, a, b);
        }
        fn worktreeW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.worktree(m_, s_, call, a, b);
        }
        fn scheduleW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.schedule(m_, s_, call, a, b);
        }
        fn memoryW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.memory(m_, s_, call, a, b);
        }
        fn taskW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.task(m_, s_, call, a, b);
        }
        fn runTaskBatchW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, t_: *TurnCtx, from: usize, to: usize, a: std.mem.Allocator, b: *ResultBudget) tool_exec.ParallelResult {
            const c: *SCtx = @ptrCast(@alignCast(p));
            const r = c.ctx.task_batch(m_, s_, t_, from, to, a, b);
            return .{ .ok = r.ok, .denied = r.denied };
        }
        fn execOneCallW(p: *anyopaque, m_: *tui.Model, s_: *session_mod.Session, call: TurnCtx.Call, a: std.mem.Allocator, denied: *usize, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.exec_one(m_, s_, call, a, denied, b);
        }
        fn toolArgSummaryW(p: *anyopaque, name: []const u8, args_json: []const u8, a: std.mem.Allocator) []const u8 {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.arg_summary(name, args_json, a);
        }
        fn toolResultSummaryW(p: *anyopaque, name: []const u8, res: []const u8, a: std.mem.Allocator) []const u8 {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.result_summary(name, res, a);
        }
        fn setStatusToolingW(p: *anyopaque, text: []const u8) void {
            const c: *SCtx = @ptrCast(@alignCast(p));
            c.ctx.set_status(c.m, .tooling, text);
        }
        fn execOneCallSerialW(p: *anyopaque, call: TurnCtx.Call, a: std.mem.Allocator, denied: *usize, b: *ResultBudget) usize {
            const c: *SCtx = @ptrCast(@alignCast(p));
            return c.ctx.exec_one(c.m, c.s, call, a, denied, b);
        }
        fn capStoreAppendW(p: *anyopaque, call_id: []const u8, tool_name: []const u8, result: []const u8, a: std.mem.Allocator, b: *ResultBudget) void {
            const c: *SCtx = @ptrCast(@alignCast(p));
            c.ctx.cap_store(c.m, c.s, call_id, tool_name, result, a, b);
        }
        fn noteToolW(p: *anyopaque) void {
            const c: *SCtx = @ptrCast(@alignCast(p));
            c.ctx.note_tool();
        }
    };
    const pops = tool_exec.ParallelOps{
        .ctx = @ptrCast(&sctx),
        .toolArgSummary = S.toolArgSummaryW,
        .toolResultSummary = S.toolResultSummaryW,
        .setStatusTooling = S.setStatusToolingW,
        .execOneCallSerial = S.execOneCallSerialW,
        .capStoreAppendToolResult = S.capStoreAppendW,
        .noteTool = S.noteToolW,
    };
    const tcops = tool_exec.ToolCallsOps{
        .ctx = @ptrCast(&sctx),
        .askCall = S.askW,
        .skillCall = S.skillW,
        .reviewCall = S.reviewW,
        .advisorCall = S.advisorW,
        .configCall = S.configW,
        .sendUserMessageCall = S.sendUserMessageW,
        .worktreeCall = S.worktreeW,
        .scheduleCall = S.scheduleW,
        .memoryCall = S.memoryW,
        .taskCall = S.taskW,
        .runTaskBatch = S.runTaskBatchW,
        .execOneCall = S.execOneCallW,
        .parallel = pops,
        .perm_rules = sctx.ctx.perm_rules,
        .hooks_loaded = sctx.ctx.hooks_loaded,
    };
    return tool_exec.execToolCalls(m, s, t, sctx.ctx.io, tcops);
}



fn noHandler(_: *tui.Model, _: *session_mod.Session, _: Call, _: std.mem.Allocator, _: *ResultBudget) usize {
    return 0;
}
fn noBatch(_: *tui.Model, _: *session_mod.Session, _: *TurnCtx, _: usize, _: usize, _: std.mem.Allocator, _: *ResultBudget) tool_exec.ParallelResult {
    return .{ .ok = 0, .denied = 0 };
}
fn noExec(_: *tui.Model, _: *session_mod.Session, _: Call, _: std.mem.Allocator, _: *usize, _: *ResultBudget) usize {
    return 0;
}
fn noSummary(_: []const u8, _: []const u8, _: std.mem.Allocator) []const u8 {
    return "";
}
fn noStatus(_: *tui.Model, _: tui.StatusKind, _: []const u8) void {}
fn noStore(_: *tui.Model, _: *session_mod.Session, _: []const u8, _: []const u8, _: []const u8, _: std.mem.Allocator, _: *ResultBudget) void {}
fn noNote() void {}

test "tool dispatch: handlers are wired through Ctx, not agent globals" {
    // The dispatcher's only job is to assemble tool_exec's ops tables from the
    // injected handlers. A stub table must be constructible without a TUI app.
    const stub = Ctx{
        .io = std.testing.io,
        .perm_rules = .{},
        .ask = noHandler,
        .skill = noHandler,
        .review = noHandler,
        .advisor = noHandler,
        .config = noHandler,
        .send_user_message = noHandler,
        .worktree = noHandler,
        .schedule = noHandler,
        .memory = noHandler,
        .task = noHandler,
        .task_batch = noBatch,
        .exec_one = noExec,
        .arg_summary = noSummary,
        .result_summary = noSummary,
        .set_status = noStatus,
        .cap_store = noStore,
        .note_tool = noNote,
    };
    try std.testing.expectEqual(@as(usize, 0), stub.ask(undefined, undefined, undefined, undefined, undefined));
}
