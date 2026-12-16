const std = @import("std");
const stopgate = @import("stopgate");

pub const Kind = enum { probe, change, long };

pub const StopReason = enum {
    done,
    blocked,
    cancelled,
    stalled,
    ceiling,
    failed,
    /// The turn's declared USD budget ran out (never invented: an unknown
    /// price spends nothing here, so this only fires on priced tokens).
    budget,
    /// The turn's declared wall-clock deadline passed.
    deadline,
};

pub const Verdict = enum { none, met, blocked };

pub const Evidence = struct {
    files_written: usize = 0,
    check_green: bool = false,
    check_red: bool = false,
    checkable: bool = true,
    plan_open: u8 = 0,
    plan_done: u8 = 0,
    tools_run: usize = 0,
    verdict: Verdict = .none,
    blocked_credible: bool = false,
};

pub const Budget = struct {
    soft: usize,
    hard: usize,
    grant: usize,
    extensions: u8 = 0,
    max_extensions: u8 = 4,
    /// Declared USD ceiling for one turn (0 = none). Fed to stopgate beside
    /// the turn ceiling; the caller supplies the spent amount it compares.
    budget_usd: f64 = 0,
    /// Declared wall-clock ceiling for one turn in seconds (0 = none). The
    /// caller measures elapsed time (this module stays clock-free) and sets
    /// `Policy.deadline_exceeded`.
    deadline_s: u64 = 0,
    /// Declared OUTPUT-token budget for one turn (0 = none). The token twin
    /// of `budget_usd`: it curves even when the model is unpriced (free
    /// pool), where the USD curve is provably inert.
    budget_tokens: u64 = 0,

    pub fn init(soft: usize, hard: usize) Budget {
        const clamped_soft = @max(soft, 4);
        const clamped_hard = @max(hard, clamped_soft);
        return .{
            .soft = clamped_soft,
            .hard = clamped_hard,
            .grant = clamped_soft,
        };
    }

    pub fn reported(self: Budget) usize {
        return self.soft;
    }

    pub fn allows(self: Budget, iterations: usize) bool {
        return iterations < self.hard;
    }

    pub fn atTarget(self: Budget, iterations: usize) bool {
        return iterations >= self.soft;
    }

    pub fn extend(self: *Budget, iterations: usize) bool {
        if (iterations < self.soft) return false;
        if (self.extensions >= self.max_extensions) return false;
        const step = if (self.grant == 0) self.soft else self.grant;
        const next = @min(self.soft + step, self.hard);
        if (next <= self.soft) return false;
        self.soft = next;
        self.extensions += 1;
        return true;
    }
};

pub const Progress = struct {
    last_change_iteration: usize = 0,
    changes: usize = 0,
    stalls: u8 = 0,

    pub fn record(self: *Progress, iteration: usize, changed: bool) void {
        if (changed) {
            self.changes += 1;
            self.last_change_iteration = iteration;
            self.stalls = 0;
        } else {
            self.stalls += 1;
        }
    }

    pub fn changedSince(self: *const Progress, iteration: usize) bool {
        return self.last_change_iteration >= iteration;
    }
};

pub const Decision = union(enum) {
    work,
    checkpoint,
    stop: StopReason,
};

/// The budget continuation curve, adapted from token budgets to USD:
/// while the turn is below 90% of its declared ceiling, a loop that would
/// otherwise stop gets a checkpoint nudge to keep going — but only a
/// bounded number of times, and repeating nudges that buy almost no spend
/// (the model is spinning cheaply) stop the turn as diminishing returns.
/// Inert without a declared budget, and inert at zero measured spend: an
/// unpriced model invents no curve, exactly as it trips no USD ceiling.
pub const Continuation = struct {
    count: u8 = 0,
    last_delta_usd: f64 = 0,
    last_total_usd: f64 = 0,
    /// Token-twin counters (same curve, token units).
    tok_count: u8 = 0,
    tok_last_delta: u64 = 0,
    tok_last_total: u64 = 0,

    pub const CurveVerdict = enum { none, continue_turn, stop };

    /// USD spent since the previous consideration below this counts as
    /// "almost nothing bought": five tenths of a cent of progress.
    pub const diminishing_delta_usd: f64 = 0.005;
    pub const completion_pct: f64 = 0.9;

    pub fn consider(self: *Continuation, spent_usd: f64, budget_usd: f64) CurveVerdict {
        if (budget_usd <= 0 or spent_usd <= 0) return .none;
        const delta = @max(spent_usd - self.last_total_usd, 0);
        const diminishing = self.count >= 3 and
            delta < diminishing_delta_usd and
            self.last_delta_usd < diminishing_delta_usd;
        if (diminishing) return .stop;
        if (spent_usd < budget_usd * completion_pct) {
            self.count += 1;
            self.last_delta_usd = delta;
            self.last_total_usd = spent_usd;
            return .continue_turn;
        }
        return .none;
    }

    /// Output tokens bought since the previous consideration below this
    /// counts as "almost nothing": the reference curve's 500-token floor.
    pub const diminishing_delta_tokens: u64 = 500;

    /// The token-denominated twin of `consider`: same 90% / three-
    /// continuations / two-small-deltas curve, in output tokens. Works
    /// for unpriced models (spend 0), where the USD curve cannot.
    pub fn considerTokens(self: *Continuation, used_tokens: u64, budget_tokens: u64) CurveVerdict {
        if (budget_tokens == 0 or used_tokens == 0) return .none;
        const delta = used_tokens -| self.tok_last_total;
        const diminishing = self.tok_count >= 3 and
            delta < diminishing_delta_tokens and
            self.tok_last_delta < diminishing_delta_tokens;
        if (diminishing) return .stop;
        if (@as(f64, @floatFromInt(used_tokens)) < @as(f64, @floatFromInt(budget_tokens)) * completion_pct) {
            self.tok_count += 1;
            self.tok_last_delta = delta;
            self.tok_last_total = used_tokens;
            return .continue_turn;
        }
        return .none;
    }
};

pub const Policy = struct {
    budget: Budget,
    progress: Progress = .{},
    marks_at_target: usize = 0,
    /// USD spent so far this turn, as measured by the caller from priced
    /// usage. 0 with an unknown price, which is why an unpriced model can
    /// never trip the USD ceiling.
    cost_usd: f64 = 0,
    /// Output tokens produced so far this turn, fed by the caller beside
    /// `cost_usd` (works unpriced, where cost stays 0).
    output_tokens: u64 = 0,
    /// Set by the caller when the turn's wall-clock deadline has passed.
    deadline_exceeded: bool = false,
    /// Budget continuation curve state (see `Continuation`).
    continuation: Continuation = .{},

    pub fn init(soft: usize, hard: usize) Policy {
        return .{ .budget = Budget.init(soft, hard) };
    }

    pub fn note(self: *Policy, iteration: usize, changed: bool) void {
        self.progress.record(iteration, changed);
    }

    pub fn decide(self: *Policy, iteration: usize) Decision {
        // The ceiling is the ordered stop rule in stopgate, fed EVERY ceiling
        // the turn declared — turns, USD and deadline — in stopgate's
        // priority order (deadline, then budget, then turns). `Budget.allows`
        // is kept for callers that only ask "is there room for another
        // iteration"; the decision itself lives in stopgate.
        switch (stopgate.firstStop(.{
            .turn = iteration,
            .max_turns = self.budget.hard,
            .cost_usd = self.cost_usd,
            .budget_usd = self.budget.budget_usd,
            .deadline_exceeded = self.deadline_exceeded and self.budget.deadline_s > 0,
        })) {
            .none => {},
            .deadline => return .{ .stop = .deadline },
            .budget => return .{ .stop = .budget },
            else => return .{ .stop = .ceiling },
        }
        if (!self.budget.atTarget(iteration)) return .work;
        if (self.progress.changes > self.marks_at_target and self.budget.extend(iteration)) {
            self.marks_at_target = self.progress.changes;
            return .checkpoint;
        }
        // No progress extension left: the budget curve gets the last word.
        // Below 90% of the declared ceiling it nudges the turn onward (a
        // bounded number of times); spinning cheaply past that bound stops
        // here, named budget, instead of stalling without a reason.
        switch (self.continuation.consider(self.cost_usd, self.budget.budget_usd)) {
            .continue_turn => return .checkpoint,
            .stop => return .{ .stop = .budget },
            .none => {},
        }
        // The token twin gets the same last word when the USD curve is
        // inert (unpriced model) or its budget is spent.
        switch (self.continuation.considerTokens(self.output_tokens, self.budget.budget_tokens)) {
            .continue_turn => return .checkpoint,
            .stop => return .{ .stop = .budget },
            .none => {},
        }
        return .{ .stop = .stalled };
    }
};

pub fn classify(wants_change: bool, plan_items: usize) Kind {
    if (!wants_change) return .probe;
    if (plan_items > 2) return .long;
    return .change;
}

pub fn endReason(e: Evidence) ?StopReason {
    if (e.verdict == .blocked) {
        if (!e.blocked_credible) return null;
        return .blocked;
    }
    if (e.verdict == .met) {
        if (e.plan_open > 0) return null;
        return .done;
    }
    if (e.check_red) return null;
    if (e.files_written > 0 and e.checkable and !e.check_green) return null;
    if (e.plan_open > 0 and e.plan_done > 0 and e.tools_run > 0) return null;
    return .done;
}

// ════════════════════════════════════════════════════════════════════════════════
// Tests
// ════════════════════════════════════════════════════════════════════════════════

const t = std.testing;

test "a short probe ends without touching the budget ladder" {
    var p = Policy.init(12, 60);
    try t.expectEqual(@as(usize, 12), p.budget.reported());
    try t.expectEqual(Decision.work, p.decide(3));
    try t.expectEqual(StopReason.done, endReason(.{ .tools_run = 1 }).?);
}

test "a long task earns an extension only while it is making progress" {
    var p = Policy.init(12, 60);
    var i: usize = 0;
    while (i < 12) : (i += 1) p.note(i, i == 2);
    try t.expectEqual(Decision.checkpoint, p.decide(12));
    try t.expectEqual(@as(usize, 24), p.budget.soft);

    switch (p.decide(24)) {
        .stop => |why| try t.expectEqual(StopReason.stalled, why),
        else => return error.TestExpectedEqual,
    }
}

test "extensions never walk past the hard wall" {
    var b = Budget.init(4, 10);
    var iter: usize = 4;
    var granted: usize = 0;
    while (b.extend(iter)) : (iter = b.soft) {
        granted += 1;
        try t.expect(b.soft <= b.hard);
        if (granted > 10) return error.TestExpectedEqual;
    }
    try t.expectEqual(@as(usize, 10), b.soft);
    try t.expect(!b.allows(10));
}

test "the model may not end a written change without a green check" {
    const unverified = Evidence{ .files_written = 2, .tools_run = 4 };
    try t.expect(endReason(unverified) == null);
    const red = Evidence{ .files_written = 2, .tools_run = 4, .check_red = true };
    try t.expect(endReason(red) == null);
    const green = Evidence{ .files_written = 2, .tools_run = 4, .check_green = true };
    try t.expectEqual(StopReason.done, endReason(green).?);
}

test "a project the harness cannot check may end, and says so" {
    const unchecked = Evidence{ .files_written = 2, .tools_run = 4, .checkable = false };
    try t.expectEqual(StopReason.done, endReason(unchecked).?);
}

test "met with open plan steps is refused, blocked without evidence is refused" {
    try t.expect(endReason(.{ .verdict = .met, .plan_open = 2, .plan_done = 1 }) == null);
    try t.expectEqual(StopReason.done, endReason(.{ .verdict = .met }).?);
    try t.expect(endReason(.{ .verdict = .blocked }) == null);
    try t.expectEqual(StopReason.blocked, endReason(.{ .verdict = .blocked, .blocked_credible = true }).?);
}

test "an open plan with work behind it is not a finished task" {
    try t.expect(endReason(.{ .plan_open = 1, .plan_done = 2, .tools_run = 5 }) == null);
    try t.expectEqual(StopReason.done, endReason(.{ .plan_open = 1, .plan_done = 2, .tools_run = 0 }).?);
}

test "task kind is a hint, never a permission" {
    try t.expectEqual(Kind.probe, classify(false, 0));
    try t.expectEqual(Kind.change, classify(true, 0));
    try t.expectEqual(Kind.long, classify(true, 3));
}
test "usd budget stops the loop by name, and only on priced spend" {
    var p = Policy.init(12, 60);
    p.budget.budget_usd = 1.00;
    p.cost_usd = 0.50;
    try t.expectEqual(Decision.work, p.decide(3));
    p.cost_usd = 1.00;
    switch (p.decide(3)) {
        .stop => |why| try t.expectEqual(StopReason.budget, why),
        else => return error.TestExpectedEqual,
    }
    // No declared budget: any spend is allowed (unknown price spends 0 here).
    var open = Policy.init(12, 60);
    open.cost_usd = 999;
    try t.expectEqual(Decision.work, open.decide(3));
}

test "deadline stops before budget, and needs a declared deadline" {
    var p = Policy.init(12, 60);
    p.budget.budget_usd = 1.00;
    p.budget.deadline_s = 120;
    p.cost_usd = 5;
    p.deadline_exceeded = true;
    switch (p.decide(3)) {
        .stop => |why| try t.expectEqual(StopReason.deadline, why),
        else => return error.TestExpectedEqual,
    }
    // A stray flag with no declared deadline invents no stop.
    var no_deadline = Policy.init(12, 60);
    no_deadline.deadline_exceeded = true;
    try t.expectEqual(Decision.work, no_deadline.decide(3));
}

test "continuation: below 90% nudges, near the ceiling it leaves the stop to stopgate" {
    var c = Continuation{};
    try t.expectEqual(Continuation.CurveVerdict.none, c.consider(0.5, 0)); // no budget declared
    try t.expectEqual(Continuation.CurveVerdict.none, c.consider(0, 1.0)); // unpriced/free: inert
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.50, 1.0));
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.60, 1.0));
    // At/above 90% the curve keeps out of the way: stopgate owns the stop.
    try t.expectEqual(Continuation.CurveVerdict.none, c.consider(0.95, 1.0));
    try std.testing.expectEqual(@as(u8, 2), c.count);
}

test "continuation: three nudges buying almost nothing stop as diminishing returns" {
    var c = Continuation{};
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.100, 1.0));
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.101, 1.0));
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.102, 1.0));
    // Fourth look: three continuations spent, both deltas under half a cent.
    try t.expectEqual(Continuation.CurveVerdict.stop, c.consider(0.103, 1.0));
}

test "continuation tokens: the curve works when spend is zero (unpriced)" {
    var c = Continuation{};
    try t.expectEqual(Continuation.CurveVerdict.none, c.considerTokens(1000, 0)); // no budget declared
    try t.expectEqual(Continuation.CurveVerdict.none, c.considerTokens(0, 100_000)); // nothing produced yet
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.considerTokens(10_000, 100_000));
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.considerTokens(10_300, 100_000));
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.considerTokens(10_600, 100_000));
    // Three nudges, deltas of 300 tokens each: diminishing returns.
    try t.expectEqual(Continuation.CurveVerdict.stop, c.considerTokens(10_900, 100_000));
    // At/above 90% the curve stands down (the token stop is its own note,
    // decided by the caller reading the same numbers).
    var hot = Continuation{};
    try t.expectEqual(Continuation.CurveVerdict.none, hot.considerTokens(95_000, 100_000));
}

test "continuation: real spend between nudges resets the diminishing clock" {
    var c = Continuation{};
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.100, 1.0));
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.101, 1.0));
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.102, 1.0));
    // A meaningful purchase since the last nudge: not diminishing.
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.150, 1.0));
    try t.expectEqual(Continuation.CurveVerdict.continue_turn, c.consider(0.151, 1.0));
}

test "policy: at the soft target with budget left, continuation checkpoints before stalling" {
    var p = Policy.init(4, 40);
    p.budget.budget_usd = 1.00;
    p.cost_usd = 0.10;
    // No progress recorded: extensions cannot fire, the curve nudges.
    try t.expectEqual(Decision.checkpoint, p.decide(4));
    p.cost_usd = 0.1001;
    try t.expectEqual(Decision.checkpoint, p.decide(5));
    p.cost_usd = 0.1002;
    try t.expectEqual(Decision.checkpoint, p.decide(6));
    // Spinning cheaply: the curve stops it, by name.
    p.cost_usd = 0.1003;
    switch (p.decide(7)) {
        .stop => |why| try t.expectEqual(StopReason.budget, why),
        else => return error.TestExpectedEqual,
    }
    // Without a declared budget the same shape stalls as before.
    var plain = Policy.init(4, 40);
    plain.cost_usd = 0.10;
    switch (plain.decide(4)) {
        .stop => |why| try t.expectEqual(StopReason.stalled, why),
        else => return error.TestExpectedEqual,
    }
}
