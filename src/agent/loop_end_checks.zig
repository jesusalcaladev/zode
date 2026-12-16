const std = @import("std");
const tui = @import("app").tui;
const goal_mod = @import("../lib/goal.zig");
const taskloop = @import("../lib/taskloop.zig");
const loop_evidence = @import("loop_evidence.zig");
const analytics = @import("../lib/analytics.zig");
const cost_mod = @import("../lib/cost.zig");

pub const LoopFlowAction = enum { proceed, continue_loop, break_loop };

fn noOutputTokens(_: *const tui.Model) u64 {
    return 0;
}

pub const Ops = struct {
    appendHarnessPrompt: *const fn (*tui.Model, []const u8) void,
    pushError: *const fn (*tui.Model, []const u8) void,
    pushErrorOwned: *const fn (*tui.Model, []u8) void,
    pushGoalMetOpenSteps: *const fn (*tui.Model, usize, usize, usize) void,
    currentPermModeIsReadOnly: *const fn () bool,
    planApprovalNudge: *const fn (*tui.Model) ?[]u8,
    loopV2: *const fn () bool,
    loopEvidence: *const fn (*const tui.Model) taskloop.Evidence,
    loopMark: *const fn (*const tui.Model) loop_evidence.LoopMark,
    progressText: *const fn (taskloop.Evidence) []const u8,
    /// USD spent this turn so far (0 when unpriced: the ceiling stays inert).
    turnCostUsd: *const fn (*const tui.Model) f64,
    /// Whether the turn passed its declared wall-clock deadline.
    turnDeadlineExceeded: *const fn (*const tui.Model) bool,
    /// Output tokens produced this turn so far (the token-budget curve's
    /// measure; meaningful even when the model is unpriced).
    turnOutputTokens: *const fn (*const tui.Model) u64 = noOutputTokens,
};

pub fn applyGoalContractAndEnd(
    m: *tui.Model,
    reason: *taskloop.StopReason,
    tools_run: usize,
    ops: Ops,
) LoopFlowAction {
    // Goal `met` contradicting open plan steps: refuse once and continue.
    if (!goal_mod.verdictIsFinal(m.goal, m.plan.openCount()) and
        m.goal.status == goal_mod.Status.met and
        m.goal.checkpoints == 0)
    {
        var g = m.goal;
        g.checkpoints += 1;
        m.goal = g;
        m.goal.status = goal_mod.Status.none;
        ops.pushGoalMetOpenSteps(m, m.plan.openCount(), m.plan.doneCount(), m.plan.items.len);
        ops.appendHarnessPrompt(m, "The harness will not accept `met` yet: your plan still has open steps. Finish them, tick them with `todo`, and call `goal` again — or, if they genuinely cannot be finished here, call `goal` with status blocked and what_would_unblock.");
        return .continue_loop;
    }

    // Non-credible `blocked` (no real attempt/evidence): refuse once and continue.
    if (!goal_mod.verdictCredible(&m.goal, tools_run)) {
        m.goal.blocked_refusals += 1;
        m.goal.status = goal_mod.Status.none;
        const why = goal_mod.blockedRetryText(m.allocator) catch return .break_loop;
        ops.pushErrorOwned(m, why);
        ops.appendHarnessPrompt(m, goal_mod.blockedRetryPrompt());
        return .continue_loop;
    }

    if (m.goal.status != goal_mod.Status.none) {
        reason.* = .done;
        return .break_loop;
    }

    return .break_loop; // natural end
}

pub fn applyNaturalTurnEndChecks(
    m: *tui.Model,
    plan_gate_asks: *u8,
    reason: *taskloop.StopReason,
    ops: Ops,
) LoopFlowAction {
    // Plan approval gate: in read-only/plan mode, do not end with unanswered plan.
    if (ops.currentPermModeIsReadOnly()) {
        if (m.plan_write_blocked_this_turn and !m.plan_touched_this_turn and m.plan_missing_nudges_this_turn < 2) {
            m.plan_missing_nudges_this_turn += 1;
            ops.appendHarnessPrompt(m, "Plan mode blocked a write because no implementation plan has been recorded yet. Use `todo` to show a complete, concrete plan: include objective (what success looks like), approach (how/files/strategy), guardrails (what must not break and how to verify), and concrete steps with how/verify notes. Then end your turn so the user can approve or revise it. Do not retry the blocked write.");
            return .continue_loop;
        }
        if (m.plan_write_blocked_this_turn and !m.plan_touched_this_turn) {
            ops.pushError(m, "plan mode is still active: no implementation plan was recorded, so no approval was requested and no write was allowed");
            return .break_loop;
        }
        if (m.plan_touched_this_turn and !m.plan.isEmpty() and plan_gate_asks.* < 2) {
            plan_gate_asks.* += 1;
            if (ops.planApprovalNudge(m)) |nudge| {
                ops.appendHarnessPrompt(m, nudge);
                m.allocator.free(nudge);
                return .continue_loop;
            }
        }
    }

    // LoopV2 completion contract before natural end.
    if (ops.loopV2()) {
        const evidence = ops.loopEvidence(m);
        if (taskloop.endReason(evidence)) |why| {
            reason.* = why;
            return .break_loop;
        }
        if (m.plan_touched_this_turn and m.plan.openCount() > 0 and plan_gate_asks.* < 2) {
            plan_gate_asks.* += 1;
            ops.appendHarnessPrompt(m, "Your plan still has open steps. Continue the task and close them, or call `goal` with status blocked and what_would_unblock if they cannot be finished here.");
            return .continue_loop;
        }
        if (m.goal.isOpen() and m.goal.checkpoints < 2) {
            m.goal.checkpoints += 1;
            ops.appendHarnessPrompt(m, "The goal is still open. Keep going until it is met, or call `goal` with status blocked and what_would_unblock.");
            return .continue_loop;
        }
        reason.* = .stalled;
        return .break_loop;
    }
    return .break_loop;
}


/// Task-scoped budget checkpoint (LoopV2). Returns true if loop should stop.
pub fn applyLoopV2BudgetCheckpoint(
    m: *tui.Model,
    iterations: usize,
    policy: *?taskloop.Policy,
    last_mark: *?loop_evidence.LoopMark,
    reason: *taskloop.StopReason,
    ops: Ops,
) bool {
    if (!(ops.loopV2() and iterations > 0)) return false;
    const mark = ops.loopMark(m);
    const changed = if (last_mark.*) |prev| loop_evidence.progressed(prev, mark) else false;
    if (policy.*) |*p| {
        // The ceilings the turn declared, measured fresh at every checkpoint:
        // spend from priced usage, deadline from the turn's own clock.
        p.cost_usd = ops.turnCostUsd(m);
        p.output_tokens = ops.turnOutputTokens(m);
        p.deadline_exceeded = ops.turnDeadlineExceeded(m);
        p.note(iterations, changed);
        last_mark.* = mark;
        switch (p.decide(iterations)) {
            .work => {},
            .checkpoint => {
                analytics.record(.{ .kind = .turn, .name = "budget_extended", .value = @intCast(iterations) });
                // The declared budget in the nudge, when it is measured: the
                // model should hear the ceiling it is spending against, not
                // discover it at the stop. Silent at zero spend (unpriced).
                var budget_note: [48]u8 = undefined;
                const budget_text: []const u8 = if (p.budget.budget_usd > 0 and p.cost_usd > 0) blk: {
                    var spent_buf: [24]u8 = undefined;
                    var cap_buf: [24]u8 = undefined;
                    break :blk std.fmt.bufPrint(&budget_note, " Budget so far: {s} of {s}.", .{
                        cost_mod.formatUsd(&spent_buf, p.cost_usd),
                        cost_mod.formatUsd(&cap_buf, p.budget.budget_usd),
                    }) catch "";
                } else if (p.budget.budget_tokens > 0 and p.output_tokens > 0) blk: {
                    break :blk std.fmt.bufPrint(&budget_note, " Token budget so far: ~{d}k of ~{d}k output tokens.", .{
                        @divTrunc(p.output_tokens + 500, 1000),
                        @divTrunc(p.budget.budget_tokens + 500, 1000),
                    }) catch "";
                } else "";
                const prompt = std.fmt.allocPrint(
                    m.allocator,
                    "Checkpoint: {d} iterations used, {d} left before the next one. {s}.{s} Keep going and finish what is open; do not restart work that is already done. If it genuinely cannot be finished here, call `goal` with status blocked and what_would_unblock.\n",
                    .{ iterations, p.budget.soft - iterations, ops.progressText(ops.loopEvidence(m)), budget_text },
                ) catch null;
                if (prompt) |text| {
                    ops.appendHarnessPrompt(m, text);
                    m.allocator.free(text);
                }
            },
            .stop => |why| {
                // The declared-ceiling stops are the ones worth counting by
                // name: they say the turn ended on purpose, not on evidence.
                if (why == .budget or why == .deadline or why == .ceiling or why == .stalled) {
                    analytics.record(.{ .kind = .turn, .name = @tagName(why), .value = @intCast(iterations) });
                }
                reason.* = why;
                return true;
            },
        }
    }
    return reason.* != .done;
}
