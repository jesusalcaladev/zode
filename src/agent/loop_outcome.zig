const tui = @import("app").tui;
const agent_types = @import("types.zig");
const chat = @import("../chat.zig");
const taskloop = @import("../lib/taskloop.zig");

pub const TurnOutcome = agent_types.TurnOutcome;

pub const ErrorOps = struct {
    pushStopped: *const fn (*tui.Model) void,
    reportErr: *const fn (*tui.Model, anyerror) void,
    notePoolState: *const fn (*tui.Model) void,
};

pub fn handleRunOneTurnLoopError(m: *tui.Model, err: anyerror, iterations: usize, ops: ErrorOps) TurnOutcome {
    if (err == error.Cancelled or chat.cancel_current.load(.seq_cst)) {
        chat.cancel_current.store(false, .seq_cst);
        ops.pushStopped(m);
        return .{ .iterations = iterations, .capped = false, .reason = .cancelled };
    }
    ops.reportErr(m, err);
    ops.notePoolState(m);
    return .{ .iterations = iterations, .capped = false, .reason = .done };
}

pub const FinishOps = struct {
    runCeilingSummaryTurn: *const fn (*tui.Model, []const u8, usize, *bool, *taskloop.StopReason) void,
};

pub fn finishAgentLoopOutcome(
    m: *tui.Model,
    user_text: []const u8,
    iterations: usize,
    limit: usize,
    capped: *bool,
    reason: *taskloop.StopReason,
    ops: FinishOps,
) TurnOutcome {
    // Not only the iteration ceiling: a turn the exit gate cut also ends with
    // work in flight, and gets the same closing no-tools call. A turn stopped
    // by a DECLARED ceiling (USD budget, deadline) or by stalling gets it too:
    // ending on a budget without a closing word reads as a hang, and the
    // caller preserves the reason so the summary can name it.
    const declared_stop = switch (reason.*) {
        .budget, .deadline, .ceiling, .stalled => true,
        else => false,
    };
    if (iterations >= limit or m.gate_exhausted or declared_stop) ops.runCeilingSummaryTurn(m, user_text, iterations, capped, reason);
    return .{
        .iterations = iterations,
        .capped = capped.*,
        .reason = reason.*,
    };
}

test "a gate-exhausted turn still gets its closing call under the hard wall" {
    const t = @import("std").testing;
    var m = tui.Model.init(t.allocator);
    defer m.deinit();
    m.gate_exhausted = true;

    const C = struct {
        var calls: usize = 0;
        fn run(_: *tui.Model, _: []const u8, _: usize, _: *bool, _: *taskloop.StopReason) void {
            calls += 1;
        }
    };
    C.calls = 0;
    var capped = false;
    var reason: taskloop.StopReason = .done;
    _ = finishAgentLoopOutcome(&m, "do it", 3, 60, &capped, &reason, .{ .runCeilingSummaryTurn = C.run });
    try t.expectEqual(@as(usize, 1), C.calls);

    // A natural end under the wall does not pay for a closing call.
    m.gate_exhausted = false;
    capped = false;
    _ = finishAgentLoopOutcome(&m, "do it", 3, 60, &capped, &reason, .{ .runCeilingSummaryTurn = C.run });
    try t.expectEqual(@as(usize, 1), C.calls);
}

test "a budget or deadline stop under the wall still gets its closing call, reason kept" {
    const t = @import("std").testing;
    var m = tui.Model.init(t.allocator);
    defer m.deinit();
    const C = struct {
        var calls: usize = 0;
        fn run(_: *tui.Model, _: []const u8, _: usize, capped: *bool, _: *taskloop.StopReason) void {
            calls += 1;
            capped.* = true; // the real closing call owns this flag
        }
    };
    for ([_]taskloop.StopReason{ .budget, .deadline, .stalled }) |why| {
        C.calls = 0;
        var capped = false;
        var reason = why;
        const out = finishAgentLoopOutcome(&m, "do it", 3, 60, &capped, &reason, .{ .runCeilingSummaryTurn = C.run });
        try t.expectEqual(@as(usize, 1), C.calls);
        try t.expectEqual(why, out.reason);
        try t.expect(capped);
    }
    // A natural done under the wall pays nothing.
    C.calls = 0;
    var capped = false;
    var done: taskloop.StopReason = .done;
    _ = finishAgentLoopOutcome(&m, "do it", 3, 60, &capped, &done, .{ .runCeilingSummaryTurn = C.run });
    try t.expectEqual(@as(usize, 0), C.calls);
}
