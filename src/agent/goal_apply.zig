/// Applying a `goal` verdict to the Model, from the TUI runner.
///
/// Extracted from `agent.zig`. Parsing lives in `lib/goal.zig`; this module
/// owns only the Model update and the user-facing line, with the status bar
/// painted through `Ops`.
const std = @import("std");
const tui = @import("app").tui;
const goal_mod = @import("../lib/goal.zig");

pub const Ops = struct {
    set_status: *const fn (*tui.Model, tui.StatusKind, []const u8) void,
};

/// Applies a `goal` tool call to the session's goal, and returns the line the model
/// reads.
///
/// ## Why it lives here and not in the tool
///
/// The same reason `applyPlanCall` does: the goal lives in the `Model`, which is the
/// TUI's, and the tool has no `Model`. Intercepted in the agent loop, after the tool
/// returns, so BOTH runners (the TUI and `--chat`) get it by going through the same
/// place — the recurring bug of this repo is a second, lesser implementation of the
/// agent, and this is the piece that would drift first.
///
/// ## Why the verdict is a TOOL and not the harness asking
///
/// The harness cannot tell whether an objective was reached. Only the model can, and
/// only by committing: "here is the evidence" is a different claim from "I think it
/// worked". A harness that guessed would either stop on unfinished work or never stop.
pub fn applyGoalCall(m: *tui.Model, args_json: []const u8, arena: std.mem.Allocator, ops: Ops) void {
    // NOT a plain `catch return`: a call that cannot be read has to say so. Silently
    // dropping it is the same failure as the one this function used to have — the model
    // gets no answer, cannot tell whether the verdict landed, and the turn runs to the
    // ceiling. The refusal is what lets it try again.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch {
        m.pushInfoFmt("goal: the arguments were not valid JSON — {s}", .{goal_err_text(error.BadArgs)});
        return;
    };
    if (parsed != .object) {
        m.pushInfoFmt("goal: the arguments were not a JSON object — {s}", .{goal_err_text(error.BadArgs)});
        return;
    }
    const v = goal_mod.parseVerdict(parsed.object, arena) catch |err| {
        // The model gets the SAME refusal the parser gives a human, in words, because a
        // bare `error.BadStatus` is not something it can act on. `goal` is the one tool
        // whose error text decides whether the turn can finish.
        //
        // `pushInfoFmt` and NOT `pushInfoOwned(allocPrint(arena, …))`: `arena` here is
        // the TURN's arena, and `pushInfoOwned` frees with the model's allocator. That
        // is an "Invalid free" on every single refusal — which is every time the model
        // gets the verdict wrong, the one path that most needs to work. The symptom was
        // a test crashing with `signal ABRT` while the refusal under test was a typo.
        m.pushInfoFmt("goal: {s}", .{goal_err_text(err)});
        return;
    };

    var g = m.goal;
    g.status = v.status;
    @memcpy(g.summary[0..v.summary.len], v.summary);
    g.summary_len = v.summary.len;
    const ub = if (v.unblock.len > 0) v.unblock else "";
    @memcpy(g.unblock[0..ub.len], ub);
    g.unblock_len = ub.len;
    m.goal = g;

    switch (v.status) {
        .met => {
            m.pushInfoFmt("goal met: {s}", .{v.summary});
            ops.set_status(m, .done, "Goal met");
        },
        .blocked => {
            // Said the way the user needs it: what is wrong, and what would change it.
            // A blocker without the second half is a shrug and reads as one.
            m.pushInfoFmt("goal blocked: {s}", .{v.summary});
            if (ub.len > 0) m.pushInfoFmt("  would unblock it: {s}", .{ub});
            ops.set_status(m, .warn, "Goal blocked");
        },
        .none => {},
    }
}

fn goal_err_text(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingStatus => "goal needs a `status`: \"met\" if the objective is reached (with the evidence), or \"blocked\" if it cannot be done here (with `what_would_unblock`).",
        error.BadStatus => "`status` must be `met` or `blocked`. Nothing else ends the turn, so do not invent a third one.",
        error.MissingSummary => "goal needs a `summary`: what you finished and how you know, or why it cannot be done.",
        error.SummaryTooShort => "the `summary` is too short to be one. Say what happened and what proves it.",
        error.MissingUnblock => "`blocked` needs `what_would_unblock`: the one thing that would change the answer. Without it the harness cannot tell a real blocker from giving up.",
        error.BadArgs => "the arguments could not be read as JSON. Send the two fields as a JSON object.",
        else => "the goal verdict was not understood; send status plus summary.",
    };
}


fn noStatus(_: *tui.Model, _: tui.StatusKind, _: []const u8) void {}
fn testOps() Ops {
    return .{ .set_status = noStatus };
}

test "a `goal` CALL reaches the Model, which the two pure tests could not see" {
    // The bug this pins, measured: `applyGoalCall` existed, `toolGoal` existed, the
    // schema was declared, the model called the tool and the tool answered "recorded:
    // the goal is BLOCKED" — and the harness never applied it, ran to the hard ceiling
    // and printed `the goal was never decided`.
    //
    // `goal.test` checked the PARSING and `tools.dispatch` checked the TEXT. Neither
    // went from a tool call to the Model, so the seam between them had nothing watching
    // it. This goes through `applyGoalCall` exactly as `execOneCall` does, which is the
    // only level at which the bug was visible.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();

    // No goal set: the call still has to land, because refusing it would leave the turn
    // with no way to finish and no message about why.
    try std.testing.expectEqual(goal_mod.Status.none, m.goal.status);

    const blocked =
        \\{"status":"blocked","summary":"the upstream service is down","what_would_unblock":"a working key"}
    ;
    applyGoalCall(&m, blocked, arena, testOps());

    try std.testing.expectEqual(goal_mod.Status.blocked, m.goal.status);
    try std.testing.expectEqualStrings("the upstream service is down", m.goal.say());
    try std.testing.expectEqualStrings("a working key", m.goal.whatUnblocks());

    const met =
        \\{"status":"met","summary":"the build passes"}
    ;
    applyGoalCall(&m, met, arena, testOps());
    try std.testing.expectEqual(goal_mod.Status.met, m.goal.status);
    try std.testing.expectEqualStrings("the build passes", m.goal.say());
}

test "a malformed goal call leaves the goal OPEN and says why, and never closes it" {
    // The dangerous direction is silent: if a bad call set the status anyway, the turn
    // would end as "goal met" or "goal blocked" on a call the model never made.
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();

    // Four ways of being wrong, including the one that matters most: `blocked`
    // without `what_would_unblock` must NOT be taken, because a goal that can be
    // given up without saying what would fix it is a goal that gets given up.
    //
    // Multiline literals throughout: a JSON string in a plain Zig literal needs
    // `\"` everywhere, and a heredoc that writes those doubles them into
    // `{\\"status...`, which stops compiling three characters later with "expected
    // ',' after initializer" — pointing at a line with nothing wrong on it.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "{\"status\":\"finishd\",\"summary\":\"typo\"}",
        "{\"summary\":\"no status\"}",
        "{\"status\":\"blocked\",\"summary\":\"no unblocker\"}",
        "not json at all",
    }) |bad| {
        applyGoalCall(&m, bad, arena, testOps());
        try std.testing.expectEqual(goal_mod.Status.none, m.goal.status);
    }
}
