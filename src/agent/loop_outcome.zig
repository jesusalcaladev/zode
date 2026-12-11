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
    // work in flight, and it gets the same closing no-tools call.
    if (iterations >= limit or m.gate_exhausted) ops.runCeilingSummaryTurn(m, user_text, iterations, capped, reason);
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
