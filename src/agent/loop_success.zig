const tui = @import("app").tui;
const repeats_mod = @import("../lib/repeat_guard.zig");
const taskloop = @import("../lib/taskloop.zig");
const loop_guards = @import("loop_guards.zig");
const loop_end_checks = @import("loop_end_checks.zig");

pub const LoopFlowAction = loop_end_checks.LoopFlowAction;

pub const Ops = struct {
    applyExitGateCheck: *const fn (*tui.Model, *u8, u8) loop_guards.ExitGateAction,
    applyStopHookGuard: *const fn (*tui.Model, *u8, u8) bool,
    applyRepeatGuard: *const fn (*tui.Model, *repeats_mod.Recovery) loop_guards.LoopGuardAction,
    applyNaturalTurnEndChecks: *const fn (*tui.Model, *u8, *taskloop.StopReason) LoopFlowAction,
};

pub fn handle(
    m: *tui.Model,
    again: bool,
    gate_continue_count: *u8,
    gate_continue_limit: u8,
    repeat_recovery: *repeats_mod.Recovery,
    plan_gate_asks: *u8,
    reason: *taskloop.StopReason,
    ops: Ops,
) LoopFlowAction {
    // 0. Exit gate: refuse to end on red/stale/unverified code.
    //
    // Only when the turn could actually end (`!again`). With tool results just
    // back the loop continues no matter what the gate says, and the gate's
    // `decideNow` WAITS up to 4 s for a running check: paying that on every
    // mid-work iteration buys a refusal nobody is going to act on. The
    // diagnostics still reach the model, because the finished check's note is
    // appended to the wire before the next request.
    if (!again) {
        switch (ops.applyExitGateCheck(m, gate_continue_count, gate_continue_limit)) {
            .proceed => {},
            .continue_loop => return .continue_loop,
            .break_loop => return .break_loop,
        }

        // Stop hook may claim the turn only after exit gate passes.
        if (ops.applyStopHookGuard(m, gate_continue_count, gate_continue_limit)) return .continue_loop;
    }

    switch (ops.applyRepeatGuard(m, repeat_recovery)) {
        .proceed => {},
        .continue_loop => return .continue_loop,
        .break_loop => return .break_loop,
    }

    if (!again) {
        switch (ops.applyNaturalTurnEndChecks(m, plan_gate_asks, reason)) {
            .proceed => {},
            .continue_loop => return .continue_loop,
            .break_loop => return .break_loop,
        }
    }

    if (again) return .continue_loop; // tool results are already in the session; ask the model again
    return .proceed; // Goal contract + natural end decides final stop/continue.
}

test "the exit gate is not asked mid-work: tool results already continue the loop" {
    const t = @import("std").testing;
    var m = tui.Model.init(t.allocator);
    defer m.deinit();

    const C = struct {
        var gate: usize = 0;
        var hook: usize = 0;
        var repeat: usize = 0;
        fn gateFn(_: *tui.Model, _: *u8, _: u8) loop_guards.ExitGateAction {
            gate += 1;
            return .proceed;
        }
        fn hookFn(_: *tui.Model, _: *u8, _: u8) bool {
            hook += 1;
            return false;
        }
        fn repeatFn(_: *tui.Model, _: *repeats_mod.Recovery) loop_guards.LoopGuardAction {
            repeat += 1;
            return .proceed;
        }
        fn naturalFn(_: *tui.Model, _: *u8, _: *taskloop.StopReason) LoopFlowAction {
            return .break_loop;
        }
    };
    C.gate = 0;
    C.hook = 0;
    C.repeat = 0;
    var count: u8 = 0;
    var recovery: repeats_mod.Recovery = .{};
    var asks: u8 = 0;
    var reason: taskloop.StopReason = .done;
    const ops: Ops = .{
        .applyExitGateCheck = C.gateFn,
        .applyStopHookGuard = C.hookFn,
        .applyRepeatGuard = C.repeatFn,
        .applyNaturalTurnEndChecks = C.naturalFn,
    };

    // again = true: the loop continues no matter what, so the gate and the stop
    // hook (which can only claim an ending turn) are skipped; the repeat guard
    // still runs because it is about the calls that just happened.
    try t.expectEqual(LoopFlowAction.continue_loop, handle(&m, true, &count, 3, &recovery, &asks, &reason, ops));
    try t.expectEqual(@as(usize, 0), C.gate);
    try t.expectEqual(@as(usize, 0), C.hook);
    try t.expectEqual(@as(usize, 1), C.repeat);

    // again = false: the turn could end, so the gate is asked.
    _ = handle(&m, false, &count, 3, &recovery, &asks, &reason, ops);
    try t.expectEqual(@as(usize, 1), C.gate);
    try t.expectEqual(@as(usize, 1), C.hook);
}
