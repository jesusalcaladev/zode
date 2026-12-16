const std = @import("std");
const tui = @import("app").tui;
const chat = @import("../chat.zig");
const taskloop = @import("../lib/taskloop.zig");
const loop_evidence = @import("loop_evidence.zig");

pub const LoopIterStart = enum { proceed, stop };

fn noopPrompt(_: *tui.Model, _: []const u8) void {}

pub const Ops = struct {
    drainBackgroundTaskNotifications: *const fn (*tui.Model) void,
    pushStopped: *const fn (*tui.Model) void,
    applyLoopV2BudgetCheckpoint: *const fn (*tui.Model, usize, *?taskloop.Policy, *?loop_evidence.LoopMark, *taskloop.StopReason) bool,
    setTurnIteration: *const fn (usize) void,
    appendHarnessPrompt: *const fn (*tui.Model, []const u8) void = noopPrompt,
};

/// Iterations without a todo/task-graph write before the open-work reminder.
pub const reminder_after_iters: u8 = 10;

/// Re-injects the open plan steps and open tasks, capped, when any exist.
/// The model wrote this list itself and then, ten iterations later, is
/// working from memory instead — the reminder is its own words back.
fn appendOpenWorkReminder(m: *tui.Model, ops: Ops) void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(m.allocator);
    var shown: usize = 0;
    var open_total: usize = 0;
    for (m.plan.items[0..m.plan.len]) |it| {
        if (it.status == .done) continue;
        open_total += 1;
        if (shown < 8) {
            if (shown == 0) buf.appendSlice(m.allocator, "Open work reminder — your own list, still unfinished:\n") catch return;
            buf.print(m.allocator, "- plan: {s}\n", .{it.text[0..it.len]}) catch return;
            shown += 1;
        }
    }
    for (m.tasks.items.items) |t| {
        if (!t.isOpen()) continue;
        open_total += 1;
        if (shown < 8) {
            if (shown == 0) buf.appendSlice(m.allocator, "Open work reminder — your own list, still unfinished:\n") catch return;
            buf.print(m.allocator, "- task #{d}: {s} ({s})\n", .{ t.id, t.subject, @tagName(t.status) }) catch return;
            shown += 1;
        }
    }
    if (open_total == 0 or shown == 0) return;
    if (open_total > shown) buf.print(m.allocator, "- …and {d} more open\n", .{open_total - shown}) catch {};
    if (buf.items.len > 0) ops.appendHarnessPrompt(m, buf.items);
}

pub fn begin(
    m: *tui.Model,
    iterations: usize,
    policy: *?taskloop.Policy,
    last_mark: *?loop_evidence.LoopMark,
    reason: *taskloop.StopReason,
    ops: Ops,
) LoopIterStart {
    ops.drainBackgroundTaskNotifications(m);
    // ESC is a STOP, not a "skip this answer".
    if (chat.cancel_current.load(.seq_cst)) {
        chat.cancel_current.store(false, .seq_cst);
        ops.pushStopped(m);
        reason.* = .cancelled;
        return .stop;
    }

    // Open-work reminder: ten iterations without touching the todo/task
    // graph means the list the model wrote has faded from its working
    // memory. Re-inject it (its own words), then restart the clock.
    if (m.iters_since_task_write < 255) m.iters_since_task_write += 1;
    if (m.iters_since_task_write >= reminder_after_iters) {
        m.iters_since_task_write = 0;
        appendOpenWorkReminder(m, ops);
    }

    // Task-scoped budget checkpoint (ZODE_LOOP_V2 only).
    if (ops.applyLoopV2BudgetCheckpoint(m, iterations, policy, last_mark, reason)) return .stop;

    ops.setTurnIteration(iterations + 1);
    return .proceed;
}

test "open-work reminder fires at the threshold with the model's own list, then restarts the clock" {
    const t = std.testing;
    var m = tui.Model.init(t.allocator);
    defer m.deinit();
    // One open plan step.
    const txt = "fix the parser";
    @memcpy(m.plan.items[0].text[0..txt.len], txt);
    m.plan.items[0].len = @intCast(txt.len);
    m.plan.items[0].status = .pending;
    m.plan.len = 1;

    const C = struct {
        var captured: ?[]u8 = null;
        fn drain(_: *tui.Model) void {}
        fn stopped(_: *tui.Model) void {}
        fn checkpoint(_: *tui.Model, _: usize, _: *?taskloop.Policy, _: *?loop_evidence.LoopMark, _: *taskloop.StopReason) bool {
            return false;
        }
        fn setIter(_: usize) void {}
        fn capture(_: *tui.Model, text: []const u8) void {
            captured = std.testing.allocator.dupe(u8, text) catch null;
        }
    };
    C.captured = null;
    defer if (C.captured) |c| t.allocator.free(c);
    const ops: Ops = .{
        .drainBackgroundTaskNotifications = C.drain,
        .pushStopped = C.stopped,
        .applyLoopV2BudgetCheckpoint = C.checkpoint,
        .setTurnIteration = C.setIter,
        .appendHarnessPrompt = C.capture,
    };
    var reason: taskloop.StopReason = .done;
    var policy: ?taskloop.Policy = null;
    var mark: ?loop_evidence.LoopMark = null;

    // Below the threshold: no reminder.
    m.iters_since_task_write = 3;
    try t.expectEqual(LoopIterStart.proceed, begin(&m, 0, &policy, &mark, &reason, ops));
    try t.expect(C.captured == null);
    try t.expectEqual(@as(u8, 4), m.iters_since_task_write);

    // At the threshold: the reminder fires with the open step, clock reset.
    m.iters_since_task_write = reminder_after_iters - 1;
    try t.expectEqual(LoopIterStart.proceed, begin(&m, 0, &policy, &mark, &reason, ops));
    try t.expectEqual(@as(u8, 0), m.iters_since_task_write);
    const text = C.captured orelse return error.TestUnexpectedResult;
    try t.expect(std.mem.indexOf(u8, text, "Open work reminder") != null);
    try t.expect(std.mem.indexOf(u8, text, "fix the parser") != null);
}
