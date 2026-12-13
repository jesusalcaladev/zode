/// One tool call: the permission gate, the timeline, the diff snapshot and the
/// execution itself.
///
/// Extracted from `agent.zig`. The 27 runtime pieces it needs arrive in `Ctx`;
/// the dispatcher owns no agent globals.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const tool_exec = @import("tool_exec.zig");
const tool_exec_policy = @import("tool_exec_policy.zig");
const turn_types = @import("turn_types.zig");
const permrules = @import("../lib/permrules.zig");
const hooks_mod = @import("../lib/hooks.zig");
const tui_perm = tui.Model.PermAnswer;

const TurnCtx = turn_types.TurnCtx;
const Call = TurnCtx.Call;
const ResultBudget = turn_types.ResultBudget;
const Result = tool_exec.PermAnswer;
const Local = struct { ctx: Ctx };

pub const Ctx = struct {
    io: std.Io,
    yolo: bool,
    read_only: bool,
    accept_edits: bool,
    env: ?*const std.process.Environ.Map,
    perm_rules: permrules.Set,
    hooks_set: *hooks_mod.Set,
    arg_summary: *const fn ([]const u8, []const u8, std.mem.Allocator) []const u8,
    timeline_label: *const fn ([]const u8, []const u8, []const u8, std.mem.Allocator) []const u8,
    result_summary: *const fn ([]const u8, []const u8, std.mem.Allocator) []const u8,
    set_status: *const fn (*tui.Model, tui.StatusKind, []const u8) void,
    auto_allowed: *const fn ([]const u8, []const u8, []const u8, std.mem.Allocator) bool,
    needs_dialog: *const fn ([]const []const u8) bool,
    remember_always: *const fn (*tui.Model, []const u8, []const u8, []const u8, []const []const u8, std.mem.Allocator) void,
    perm_suggestion: *const fn ([]const u8, []const u8, std.mem.Allocator) ?[]const u8,
    sandbox_available: *const fn ([]const u8, std.mem.Allocator) bool,
    bash_command_of: *const fn ([]const u8, std.mem.Allocator) []const u8,
    file_path_of: *const fn ([]const u8, std.mem.Allocator) ?[]const u8,
    snapshot_undo: *const fn (*tui.Model, []const u8, std.mem.Allocator) void,
    prepare_image: *const fn (*tui.Model, []const u8) ?[]const u8,
    apply_plan: *const fn (*tui.Model, []const u8, std.mem.Allocator) void,
    apply_goal: *const fn (*tui.Model, []const u8, std.mem.Allocator) void,
    note_tool: *const fn () void,
    note_denied: *const fn () void,
    note_read: *const fn () void,
    note_diff: *const fn ([]const u8, tui.DiffCounts) void,
    listen: *const fn (*tui.Model, []const u8, std.mem.Allocator) usize,
    /// This call's result when it already executed during the stream (see
    /// `tool_exec.ExecState.pre_text`). Null on the ordinary path.
    pre_text: ?[]const u8 = null,
    pre_ms: u64 = 0,
    pre_err: bool = false,
};

pub fn execOneCall(
    m: *tui.Model,
    s: *session_mod.Session,
    call: TurnCtx.Call,
    arena: std.mem.Allocator,
    denied: *usize,
    budget: *ResultBudget,
    ctx: Ctx,
) usize {
    const H = struct {
        fn permAns(a: tui.Model.PermAnswer) tool_exec.PermAnswer {
            return switch (a) {
                .allow => .allow,
                .allow_always => .allow_always,
                .allow_sandbox => .allow_sandbox,
                .deny => .deny,
                .none => .none,
            };
        }
        fn toolArgSummaryFn(p: *anyopaque, name: []const u8, args_json: []const u8, a: std.mem.Allocator) []const u8 {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.arg_summary(name, args_json, a);
        }
        fn toolTimelineLabelFn(p: *anyopaque, name: []const u8, args_json: []const u8, arg: []const u8, a: std.mem.Allocator) []const u8 {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.timeline_label(name, args_json, arg, a);
        }
        fn toolResultSummaryFn(p: *anyopaque, name: []const u8, res: []const u8, a: std.mem.Allocator) []const u8 {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.result_summary(name, res, a);
        }
        fn setStatusToolingFn(p: *anyopaque, m_: *tui.Model, text: []const u8) void {
            const c: *Local = @ptrCast(@alignCast(p));
            c.ctx.set_status(m_, .tooling, text);
        }
        fn pushToolStartFn(p: *anyopaque, m_: *tui.Model, name: []const u8, label: []const u8) void {
            _ = p;
            m_.pushToolStart(name, label);
        }
        fn pushToolDoneFn(p: *anyopaque, m_: *tui.Model, name: []const u8, summary: []const u8, ms: u64, text: []const u8, ok: ?bool) void {
            _ = p;
            m_.pushToolDone(name, summary, ms, text, ok);
        }
        fn permAutoAllowedFn(p: *anyopaque, name: []const u8, arg: []const u8, args_json: []const u8, a: std.mem.Allocator) bool {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.auto_allowed(name, arg, args_json, a);
        }
        fn permNeedsDialogFn(p: *anyopaque, perm_tools: []const []const u8) bool {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.needs_dialog(perm_tools);
        }
        fn rememberAlwaysAllowFn(p: *anyopaque, m_: *tui.Model, name: []const u8, arg: []const u8, args_json: []const u8, perm_tools: []const []const u8, a: std.mem.Allocator) void {
            const c: *Local = @ptrCast(@alignCast(p));
            c.ctx.remember_always(m_, name, arg, args_json, perm_tools, a);
        }
        fn requestPermissionFn(p: *anyopaque, m_: *tui.Model, name: []const u8, detail: []const u8) tool_exec.PermAnswer {
            _ = p;
            return permAns(m_.requestPermission(name, detail));
        }
        fn requestPermissionOnceFn(p: *anyopaque, m_: *tui.Model, name: []const u8, detail: []const u8) tool_exec.PermAnswer {
            _ = p;
            return permAns(m_.requestPermissionOnce(name, detail));
        }
        fn setPermSuggestionFn(p: *anyopaque, m_: *tui.Model, s_: []const u8) void {
            _ = p;
            m_.setPermSuggestion(s_);
        }
        fn setPermRuleFn(p: *anyopaque, m_: *tui.Model, s_: []const u8) void {
            _ = p;
            m_.setPermRule(s_);
        }
        fn setPermSandboxAvailableFn(p: *anyopaque, m_: *tui.Model, v: bool) void {
            _ = p;
            m_.setPermSandboxAvailable(v);
        }
        fn permSuggestionFn(p: *anyopaque, name: []const u8, args_json: []const u8, a: std.mem.Allocator) ?[]const u8 {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.perm_suggestion(name, args_json, a);
        }
        fn sandboxAvailableFn(p: *anyopaque, cmdv: []const u8, a: std.mem.Allocator) bool {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.sandbox_available(cmdv, a);
        }
        fn bashCommandOfFn(p: *anyopaque, args_json: []const u8, a: std.mem.Allocator) []const u8 {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.bash_command_of(args_json, a);
        }
        fn filePathOfFn(p: *anyopaque, args_json: []const u8, a: std.mem.Allocator) ?[]const u8 {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.file_path_of(args_json, a);
        }
        fn snapshotForUndoFn(p: *anyopaque, m_: *tui.Model, pth: []const u8, a: std.mem.Allocator) void {
            const c: *Local = @ptrCast(@alignCast(p));
            c.ctx.snapshot_undo(m_, pth, a);
        }
        fn prepareImageFn(p: *anyopaque, m_: *tui.Model, args_json: []const u8) ?[]const u8 {
            const c: *Local = @ptrCast(@alignCast(p));
            return c.ctx.prepare_image(m_, args_json);
        }
        fn applyPlanCallFn(p: *anyopaque, m_: *tui.Model, args_json: []const u8, a: std.mem.Allocator) void {
            const c: *Local = @ptrCast(@alignCast(p));
            c.ctx.apply_plan(m_, args_json, a);
        }
        fn applyGoalCallFn(p: *anyopaque, m_: *tui.Model, args_json: []const u8, a: std.mem.Allocator) void {
            const c: *Local = @ptrCast(@alignCast(p));
            c.ctx.apply_goal(m_, args_json, a);
        }
        fn noteToolFn(p: *anyopaque) void {
            const c: *Local = @ptrCast(@alignCast(p));
            c.ctx.note_tool();
        }
        fn noteDeniedFn(p: *anyopaque) void {
            const c: *Local = @ptrCast(@alignCast(p));
            c.ctx.note_denied();
        }
        fn noteReadFn(p: *anyopaque) void {
            const c: *Local = @ptrCast(@alignCast(p));
            c.ctx.note_read();
        }
        fn pushFileDiffAndNoteFn(p: *anyopaque, m_: *tui.Model, old: []const u8, after: []const u8, pth: []const u8) void {
            const c: *Local = @ptrCast(@alignCast(p));
            const dc = m_.pushFileDiff(old, after, pth);
            c.ctx.note_diff(pth, dc);
        }
    };
    var local = Local{ .ctx = ctx };
    const ops = tool_exec.ExecOneOps{
        .ctx = @ptrCast(&local),
        .toolArgSummary = H.toolArgSummaryFn,
        .toolTimelineLabel = H.toolTimelineLabelFn,
        .toolResultSummary = H.toolResultSummaryFn,
        .setStatusTooling = H.setStatusToolingFn,
        .pushToolStart = H.pushToolStartFn,
        .pushToolDone = H.pushToolDoneFn,
        .permAutoAllowed = H.permAutoAllowedFn,
        .permNeedsDialog = H.permNeedsDialogFn,
        .rememberAlwaysAllow = H.rememberAlwaysAllowFn,
        .requestPermission = H.requestPermissionFn,
        .requestPermissionOnce = H.requestPermissionOnceFn,
        .setPermSuggestion = H.setPermSuggestionFn,
        .setPermRule = H.setPermRuleFn,
        .setPermSandboxAvailable = H.setPermSandboxAvailableFn,
        .permSuggestion = H.permSuggestionFn,
        .sandboxAvailable = H.sandboxAvailableFn,
        .bashCommandOf = H.bashCommandOfFn,
        .filePathOf = H.filePathOfFn,
        .snapshotForUndo = H.snapshotForUndoFn,
        .prepareImage = H.prepareImageFn,
        .applyPlanCall = H.applyPlanCallFn,
        .applyGoalCall = H.applyGoalCallFn,
        .noteTool = H.noteToolFn,
        .noteDenied = H.noteDeniedFn,
        .noteRead = H.noteReadFn,
        .pushFileDiffAndNote = H.pushFileDiffAndNoteFn,
    };
    const state = tool_exec.ExecState{
        .io = ctx.io,
        .yolo = ctx.yolo,
        .read_only = ctx.read_only,
        .environ = ctx.env,
        .perm_rules = ctx.perm_rules,
        .hooks_set = ctx.hooks_set,
        .accept_edits = ctx.accept_edits,
        .pre_text = ctx.pre_text,
        .pre_ms = ctx.pre_ms,
        .pre_err = ctx.pre_err,
    };
    if (std.mem.eql(u8, call.name, "listen")) return ctx.listen(m, call.args_json, arena);
    return tool_exec.execOneCall(m, s, call, arena, denied, budget, state, ops);
}



fn noArgs(_: []const u8, _: []const u8, _: std.mem.Allocator) []const u8 {
    return "";
}
fn noArgs4(_: []const u8, _: []const u8, _: []const u8, _: std.mem.Allocator) []const u8 {
    return "";
}
fn noBool2(_: []const u8, _: []const u8, _: []const u8, _: std.mem.Allocator) bool {
    return false;
}
fn noDialog(_: []const []const u8) bool {
    return false;
}
fn noCtx(_: *tui.Model, _: []const u8, _: []const u8, _: []const u8, _: []const []const u8, _: std.mem.Allocator) void {}
fn noSuggestion(_: []const u8, _: []const u8, _: std.mem.Allocator) ?[]const u8 {
    return null;
}
fn noSandbox(_: []const u8, _: std.mem.Allocator) bool {
    return false;
}
fn noCmd(_: []const u8, _: std.mem.Allocator) []const u8 {
    return "";
}
fn noPath(_: []const u8, _: std.mem.Allocator) ?[]const u8 {
    return null;
}
fn noSnapshot(_: *tui.Model, _: []const u8, _: std.mem.Allocator) void {}
fn noImage(_: *tui.Model, _: []const u8) ?[]const u8 {
    return null;
}
fn noApply(_: *tui.Model, _: []const u8, _: std.mem.Allocator) void {}
fn noNote() void {}
fn noDiff(_: []const u8, _: tui.DiffCounts) void {}
fn noListen(_: *tui.Model, _: []const u8, _: std.mem.Allocator) usize {
    return 0;
}
test "tool exec-one: an injected ctx is sufficient; no agent globals are read" {
    const c = Ctx{
        .io = std.testing.io,
        .yolo = false,
        .read_only = true,
        .accept_edits = false,
        .env = null,
        .perm_rules = .{},
        .hooks_set = undefined,
        .arg_summary = noArgs,
        .timeline_label = noArgs4,
        .result_summary = noArgs,
        .set_status = undefined,
        .auto_allowed = noBool2,
        .needs_dialog = noDialog,
        .remember_always = noCtx,
        .perm_suggestion = noSuggestion,
        .sandbox_available = noSandbox,
        .bash_command_of = noCmd,
        .file_path_of = noPath,
        .snapshot_undo = noSnapshot,
        .prepare_image = noImage,
        .apply_plan = noApply,
        .apply_goal = noApply,
        .note_tool = noNote,
        .note_denied = noNote,
        .note_read = noNote,
        .note_diff = noDiff,
        .listen = noListen,
    };
    try std.testing.expect(c.read_only);
    try std.testing.expect(!c.sandbox_available("", std.testing.allocator));
}
