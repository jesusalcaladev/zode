//! The exit gate: the one rule that decides whether a turn may end on CODE.
//!
//! ## Why this module exists
//!
//! Measured over five real task runs: the same model that codes well under another
//! harness finished **none** of them, and every time the code was left not compiling.
//! The harness had the evidence the whole time — it read the exit code and built the
//! model's own error message out of the diagnostics — and then let the turn end.
//!
//! So the missing piece was never "tell the model to verify harder". The prompt block
//! `verification_prompt` already says it. The missing piece is a rule in the LOOP that
//! holds the evidence it already has, and this file is that rule, with no I/O in it.
//!
//! ## Why it is pure, and why that is the point
//!
//! Two runners exist (`zode` and `zode --chat`) and every rule that lives in one of
//! them drifts from the other: the headless prompt used to miss the routing table, and
//! the automatic typecheck used to exist only in the TUI — the runner every test in
//! this repo drives. A rule with no I/O can be written down once and asserted with no
//! TUI, no network and no terminal, so it cannot drift without a red test.
//!
//! ## What it is NOT
//!
//! It is not a judge of code quality, and it cannot be: the harness knows whether a
//! compiler accepted the files and nothing else. Whether a change is well written, well
//! named and worth reviewing is the model's judgement with the user's eyes on it. This
//! module answers exactly one question — **is the code in a state nobody has to be
//! embarrassed by** — and it answers it with a compiler, not with an opinion.

const std = @import("std");

/// What the last completed verification said.
pub const Verdict = enum { unchecked, passed, failed };

/// What the gate concluded.
pub const Decision = enum {
    /// Nothing blocks the turn.
    end,
    /// The last check was RED. Never cage-worthy, never overridable by the budget.
    refused_failed,
    /// Code was written and NO completed check covers it: unchecked, or a green from
    /// before the last edit. Both are the same failure — the evidence is stale.
    refused_unverified,
    /// Code was written, the compiler accepted it, and the project's own test
    /// suite has not passed over the current files.
    ///
    /// Separate from `refused_unverified` because the evidence is different: a
    /// typecheck says the code is well-formed, a suite says it does what it
    /// claims. The model is told which command to run.
    refused_untested,
    /// The last completed suite run was RED. As hard a stop as a red build.
    refused_tests_failed,
    /// Code was written and there is no way to check it (no command known for this
    /// project, or the one that exists could not be run).
    ///
    /// This does NOT hold the turn. A harness that refuses to end a turn it cannot
    /// verify is a harness that runs to the ceiling on every project it does not know,
    /// and a user who cannot finish a turn is worse off than one who was told the
    /// truth. It says it and it lets the turn go.
    cannot_verify,
    /// A check is in flight and outran the wait.
    ///
    /// It exists here and NOT in `decide`'s logic because it is not a property of the
    /// code: it is a property of a CLOCK. A build that takes longer than the wait is a
    /// build the user is watching, and blocking the turn on it would mean deciding that
    /// a slow compile matters more than the user's session. So the answer is: say the
    /// check is still running, and let the turn go — the job stays alive and the next
    /// turn reads it.
    still_running,
    /// Code was written, it compiles, and nobody has LOOKED at the change since.
    ///
    /// This is the one that catches what a compiler cannot: an edit to the wrong file, a
    /// duplicated block, a debug print left behind, a test deleted instead of fixed, a
    /// function whose body no longer matches its name. The rest of this file answers
    /// "does the machine accept it"; this one answers "is it what you meant to build".
    refused_review,
};

/// The state of the code as far as the harness knows it.
///
/// Every field is per TURN and reset by `reset`: a stale red would otherwise refuse to
/// let any later turn end, forever, with a message about a build from another task.
pub const Gate = struct {
    /// How many checks the GATE may start past the turn's quota.
    ///
    /// Bounded, because the gate's whole job is to be sure before it ends a turn, and
    /// an unbounded "just check again" is how a turn that cannot be verified becomes a
    /// turn that never returns. Two is enough: one to check what was just written, one
    /// to re-check after the model fixed it. The iteration ceiling is the backstop past
    /// this and it exists anyway.
    pub const max_forced: u32 = 2;

    /// Successful writes to code a compiler would care about, this turn.
    ///
    /// Counted from calls that SUCCEEDED. A denied or failed `edit` wrote nothing, and
    /// counting it would make the gate wait for a check of a file that still has its
    /// old contents — a check that would be green and mean nothing.
    writes: u32 = 0,
    /// How many of `writes` the newest COMPLETED check was looking at.
    ///
    /// A number and not a bool because "a green check exists" is not the question: a
    /// green check from BEFORE the last edit is not evidence about the current files.
    /// `verified_writes` is the value of `writes` at the moment that check started, so
    /// an edit made afterwards leaves the difference non-zero and the evidence stale.
    verified_writes: u32 = 0,
    verdict: Verdict = .unchecked,
    /// A verification command is known for this project.
    checkable: bool = false,
    /// A check is in flight.
    running: bool = false,
    /// Checks the GATE started, past the per-turn quota.
    forced: u32 = 0,
    /// Writes a completed review was looking at.
    ///
    /// The same staleness arithmetic as `verified_writes`, and for the same reason: a
    /// review of the diff BEFORE the last edit is not a review of the current diff. If
    /// this were a bool the model would review once at the start of the turn and the
    /// harness would call the last three files "reviewed" for the rest of it.
    reviewed_writes: u32 = 0,
    /// An INDEPENDENT review (a subagent that did not write the diff) is
    /// required before the turn may end. Set by the caller from the turn's
    /// strictness and `ZODE_REVIEW_GATE`; the gate only counts coverage.
    independent_required: bool = false,
    /// Writes a completed independent review was looking at.
    independent_reviewed_writes: u32 = 0,
    /// A review is possible here: the project is a git repository, so there is a diff
    /// to read. Without it the gate says so and does not hold the turn — the same
    /// direction as `cannot_verify`, and for the same reason.
    reviewable: bool = false,
    /// The caller asked for the project's test suite as evidence, and one is
    /// known. Set by `AutoCheck` at gate time, never guessed here.
    testable: bool = false,
    /// The last completed suite run's verdict.
    test_verdict: Verdict = .unchecked,
    /// How many of `writes` that run was looking at. The same staleness
    /// arithmetic as `verified_writes`: a green from before the last edit is
    /// not evidence about the current files.
    tested_writes: u32 = 0,

    pub fn reset(self: *Gate) void {
        self.* = .{};
    }

    /// A writing tool changed code.
    pub fn noteWrite(self: *Gate) void {
        self.writes += 1;
    }

    /// A check was started. `forced` is the gate's, not the quota's.
    pub fn noteStarted(self: *Gate, forced: bool) void {
        self.running = true;
        if (forced) self.forced += 1;
    }

    /// A check finished, and `covers` is how many writes it was actually looking at.
    ///
    /// `covers` is smaller than `writes` when the model edited while the check ran,
    /// which is the normal shape of a turn: the check is then a fact about an older
    /// state of the files and the gate keeps asking for the current one.
    pub fn noteCompleted(self: *Gate, v: Verdict, covers: u32) void {
        self.running = false;
        self.verdict = v;
        self.verified_writes = covers;
    }

    /// A review of the diff as it is right now finished.
    ///
    /// It records `writes` and not a number the caller supplies, because the only
    /// question is whether the review covers the files as they are NOW, and a caller
    /// that could pass its own number would eventually pass a stale one.
    pub fn noteReview(self: *Gate) void {
        self.reviewed_writes = self.writes;
    }

    pub fn noteIndependentReview(self: *Gate) void {
        self.independent_reviewed_writes = self.writes;
    }

    /// The suite finished, and `covers` is how many writes it was looking at.
    pub fn noteTestsCompleted(self: *Gate, v: Verdict, covers: u32) void {
        self.test_verdict = v;
        self.tested_writes = covers;
    }

    /// Writes no completed check covers.
    pub fn unverified(self: Gate) u32 {
        return if (self.writes > self.verified_writes) self.writes - self.verified_writes else 0;
    }

    /// Writes no completed suite run covers.
    pub fn untested(self: Gate) u32 {
        return if (self.writes > self.tested_writes) self.writes - self.tested_writes else 0;
    }

    /// Writes no completed review covers.
    pub fn unreviewed(self: Gate) u32 {
        return if (self.writes > self.reviewed_writes) self.writes - self.reviewed_writes else 0;
    }

    /// Writes no completed independent review covers.
    pub fn unreviewedIndependent(self: Gate) u32 {
        return if (self.writes > self.independent_reviewed_writes) self.writes - self.independent_reviewed_writes else 0;
    }

    pub fn wroteCode(self: Gate) bool {
        return self.writes > 0;
    }

    /// May the gate start one more check of its own?
    pub fn canForce(self: Gate) bool {
        return self.forced < max_forced;
    }

    /// THE RULE. Everything else in this feature exists to feed this function.
    ///
    /// The order is the whole thing, and each branch answers a different question:
    ///
    /// 1. **Was any code written?** No → the turn is prose, a question, or a README.
    ///    Demanding a compile there is the harness nagging about work that has none.
    /// 2. **Can this project be checked at all?** No → say so, do not cage. This is
    ///    the direction that is safe to be wrong in: a turn that ends with an honest
    ///    "not verified" costs one line, and a turn that never ends costs the user the
    ///    whole task.
    /// 3. **Was the last check RED?** → refuse. Not "usually", not "unless the budget
    ///    is over": the code does not compile, and the ceiling's job is to say
    ///    UNFINISHED, not to wave broken code through.
    /// 4. **Does a completed check cover the current files?** No → refuse, because a
    ///    green from before the last edit is the failure this repo measured: a model
    ///    that fixed the build, edited again, and was believed.
    ///
    /// The model always has the way out: `goal` with `blocked`. It is honoured ABOVE
    /// this rule by the caller, never inside it — a loop that cannot be stopped is not
    /// a safe loop with an exit hatch, it is a cage.
    pub fn decide(self: Gate) Decision {
        if (!self.wroteCode()) return .end;
        if (!self.checkable) return .cannot_verify;
        if (self.verdict == .failed) return .refused_failed;
        if (self.unverified() > 0) return .refused_unverified;
        // The suite after the compiler: a red suite is as hard a stop as a red
        // build, and a suite that has not run over the current files is the
        // difference between "it compiles" and "it works".
        if (self.testable) {
            if (self.test_verdict == .failed) return .refused_tests_failed;
            if (self.untested() > 0) return .refused_untested;
        }
        // The review comes LAST, and the order is a decision rather than an accident:
        // a red build is worth more than an unread diff. Making the model read its own
        // diff before it has fixed a compile error is a worse turn than either problem
        // alone, and it costs an iteration on top of the one the build already cost.
        if (self.reviewable and self.unreviewed() > 0) return .refused_review;
        // The independent review after the author's own: same decision, same
        // staleness arithmetic, because the reviewer must have seen the diff
        // as it is now.
        if (self.reviewable and self.independent_required and self.unreviewedIndependent() > 0) return .refused_review;
        return .end;
    }
};

// ── tests ────────────────────────────────────────────────────────

const t = std.testing;

test "no code written: the turn is prose, and nothing is required of it" {
    // The direction that is safe to be wrong in. A turn of questions, of an
    // explanation or of a README must end normally — demanding a compiler here is
    // the harness nagging about work that has no code in it.
    var g: Gate = .{};
    try t.expectEqual(Decision.end, g.decide());
    // Even with a check that is somehow red: there is nothing it is about.
    g.verdict = .failed;
    try t.expectEqual(Decision.end, g.decide());
}

test "code written, no check possible: said out loud, but the turn may end" {
    var g: Gate = .{};
    g.noteWrite();
    // `checkable` false is the default: a project with no build.zig, no
    // Cargo.toml, nothing the harness knows how to run.
    try t.expectEqual(Decision.cannot_verify, g.decide());
    // And it is NOT a cage: the refusal states exist for red and for unchecked, and
    // this is neither.
    try t.expectEqual(Verdict.unchecked, g.verdict);
}

test "RED never lets a turn end, with a goal open or not" {
    // This is the rule the whole loop was missing. It is deliberately independent of
    // whether a `/goal` was set: a plain "fix this bug" is a task about code, and it
    // has no less need of a working build than one with an objective attached.
    var g: Gate = .{};
    g.checkable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.failed, 1);
    try t.expectEqual(Decision.refused_failed, g.decide());

    // And it stays refused after further edits: a red is a red.
    g.noteWrite();
    try t.expectEqual(Decision.refused_failed, g.decide());
}

test "a GREEN from before the last edit is not evidence about the current files" {
    // The failure this pins, and it is not hypothetical: the model fixed the build,
    // edited a second file, and the harness believed the first green. One number of
    // writes versus one number of covered writes is the whole difference between
    // "verified" and "verified a moment ago".
    var g: Gate = .{};
    g.checkable = true;
    g.noteWrite(); // edit A
    g.noteStarted(false);
    g.noteCompleted(.passed, 1); // green, covering A
    try t.expectEqual(Decision.end, g.decide());

    g.noteWrite(); // edit B, after the check had started
    try t.expectEqual(@as(u32, 1), g.unverified());
    try t.expectEqual(Decision.refused_unverified, g.decide());

    // Re-checking the CURRENT files closes it, and only that does.
    g.noteStarted(true);
    g.noteCompleted(.passed, 2);
    try t.expectEqual(@as(u32, 0), g.unverified());
    try t.expectEqual(Decision.end, g.decide());
}

test "a check that is still running cannot be called green" {
    var g: Gate = .{};
    g.checkable = true;
    g.noteWrite();
    g.noteStarted(false);
    // Running, and nothing completed: the verdict is still `unchecked`, and the
    // files are unverified. The caller waits for this before deciding.
    try t.expectEqual(Decision.refused_unverified, g.decide());
    try t.expect(g.running);
}

test "the gate's own checks are bounded, and the quota is the harness's business" {
    var g: Gate = .{};
    g.checkable = true;
    try t.expect(g.canForce());
    g.noteStarted(true);
    try t.expect(g.canForce());
    g.noteStarted(true);
    // Past `max_forced`: the gate stops checking, and the iteration ceiling takes
    // over from here. An unbounded "just check again" is how a turn that cannot be
    // verified becomes a turn that never returns.
    try t.expect(!g.canForce());
    // A quota check (not the gate's) never counts against that budget.
    var h: Gate = .{};
    for (0..50) |_| h.noteStarted(false);
    try t.expect(h.canForce());
}

test "reset: the next turn is judged by its own code" {
    var g: Gate = .{};
    g.checkable = true;
    g.noteWrite();
    g.noteStarted(true);
    g.noteCompleted(.failed, 1);
    try t.expectEqual(Decision.refused_failed, g.decide());

    g.reset();
    // A stale red is worse than no red: it would refuse to let any later turn end,
    // with a message about a build from another task.
    try t.expectEqual(Verdict.unchecked, g.verdict);
    try t.expectEqual(Decision.end, g.decide());
    try t.expectEqual(@as(u32, 0), g.forced);
}

test "code that compiles but was never LOOKED AT does not let a turn end" {
    // The rule that catches what a compiler cannot: an edit to the wrong file, a print
    // left behind, a test weakened instead of fixed. Everything else in this file is the
    // machine's opinion of the code; this is the model's.
    var g: Gate = .{};
    g.checkable = true;
    g.reviewable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    // Green, and still not reviewed.
    try t.expectEqual(Decision.refused_review, g.decide());

    g.noteReview();
    try t.expectEqual(Decision.end, g.decide());
}

test "a review goes stale exactly like a check, and for the same reason" {
    // The same arithmetic as `verified_writes`, and it has to be the same arithmetic:
    // a review of the diff BEFORE the last edit is not a review of the current diff, and
    // a bool would have called the last three files "reviewed" for the rest of the turn.
    //
    // The sequence below is the REAL one, and writing it down is what showed the two
    // rules compose: after the second edit BOTH are stale, and the verification is
    // reported first. The test version of "the review is now missing" is not "edit and
    // assert refused_review" — it is "edit, let the build catch up, and only THEN assert
    // refused_review". Skipping the middle step would have asserted a decision the gate
    // never makes.
    var g: Gate = .{};
    g.checkable = true;
    g.reviewable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    g.noteReview();
    try t.expectEqual(Decision.end, g.decide());

    g.noteWrite(); // another edit, after the review AND after the check
    // Both stale, and the build is what the model has to deal with first.
    try t.expectEqual(@as(u32, 1), g.unverified());
    try t.expectEqual(@as(u32, 1), g.unreviewed());
    try t.expectEqual(Decision.refused_unverified, g.decide());

    // The build catches up. Now, and only now, the review is what is missing.
    g.noteStarted(true);
    g.noteCompleted(.passed, 2);
    try t.expectEqual(Decision.refused_review, g.decide());

    g.noteReview();
    try t.expectEqual(@as(u32, 0), g.unreviewed());
    try t.expectEqual(Decision.end, g.decide());
}

test "a RED build outranks an unread diff" {
    // The ORDER is the decision and it is not obvious. Reading your own diff while the
    // code does not compile is a worse turn than either problem alone: the model spends
    // an iteration reading a diff it is about to invalidate by fixing the build.
    //
    // So the red build is reported first, and the review only becomes the model's next
    // problem once the code compiles.
    var g: Gate = .{};
    g.checkable = true;
    g.reviewable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.failed, 1);
    try t.expectEqual(Decision.refused_failed, g.decide());
}

test "no git means the review is not required, and the turn is not held forever" {
    // The direction that is safe to be wrong in, and the same one as `cannot_verify`: a
    // harness that waits for a review it can never obtain never ends a turn in a project
    // that is not a repository, which is a lot of projects.
    var g: Gate = .{};
    g.checkable = true;
    g.reviewable = false; // no repository here
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    try t.expectEqual(Decision.end, g.decide());

    // And a turn of prose never needs one either.
    var prose: Gate = .{};
    prose.reviewable = true;
    try t.expectEqual(Decision.end, prose.decide());
}

test "reset: the review does not survive into the next turn" {
    // Same shape as every other per-turn counter: a review of the PREVIOUS turn's diff
    // is not a review of this turn's, and inheriting it would let turn two end without
    // reading anything it wrote.
    //
    // `reviewable` resets too, which is not a detail — it is the git probe's answer,
    // and a `git init` in the middle of a session has to be picked up. The gate asks
    // again rather than trusting the previous turn.
    var g: Gate = .{};
    g.checkable = true;
    g.reviewable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    g.noteReview();
    try t.expectEqual(Decision.end, g.decide());

    g.reset();
    try t.expectEqual(@as(u32, 0), g.reviewed_writes);
    try t.expectEqual(@as(u32, 0), g.writes);
    try t.expect(!g.reviewable);

    // Turn two, same directory: the probe says yes again, the model edits, and the
    // review is required from scratch.
    g.checkable = true;
    g.reviewable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    try t.expectEqual(Decision.refused_review, g.decide());
}

test "a test suite that has not passed over the current files holds the turn" {
    var g: Gate = .{};
    g.checkable = true;
    g.testable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    // Compiles, but nothing has shown it works.
    try t.expectEqual(Decision.refused_untested, g.decide());

    g.noteTestsCompleted(.failed, 1);
    try t.expectEqual(Decision.refused_tests_failed, g.decide());

    // A red suite stays red until a new run says otherwise.
    g.noteTestsCompleted(.passed, 1);
    try t.expectEqual(Decision.end, g.decide());
}

test "a test green goes stale exactly like a check green" {
    var g: Gate = .{};
    g.checkable = true;
    g.testable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    g.noteTestsCompleted(.passed, 1);
    try t.expectEqual(Decision.end, g.decide());

    g.noteWrite(); // an edit after the suite ran
    try t.expectEqual(@as(u32, 1), g.untested());
    // The typecheck is stale too, and it is reported first.
    try t.expectEqual(Decision.refused_unverified, g.decide());
    g.noteStarted(true);
    g.noteCompleted(.passed, 2);
    try t.expectEqual(Decision.refused_untested, g.decide());
}

test "the suite is only required when the caller asked for it" {
    var g: Gate = .{};
    g.checkable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    try t.expectEqual(Decision.end, g.decide()); // testable stays false
}

test "a red suite outranks an unread diff, and a red build outranks the suite" {
    var g: Gate = .{};
    g.checkable = true;
    g.reviewable = true;
    g.testable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    g.noteTestsCompleted(.failed, 1);
    try t.expectEqual(Decision.refused_tests_failed, g.decide());

    var h: Gate = .{};
    h.checkable = true;
    h.testable = true;
    h.noteWrite();
    h.noteStarted(false);
    h.noteCompleted(.failed, 1);
    try t.expectEqual(Decision.refused_failed, h.decide());
}

test "an independent review is required only when the caller asked for it" {
    var g: Gate = .{};
    g.checkable = true;
    g.reviewable = true;
    g.noteWrite();
    g.noteStarted(false);
    g.noteCompleted(.passed, 1);
    g.noteReview();
    // Not required: the author's own review ends the turn, as before.
    try t.expectEqual(Decision.end, g.decide());

    g.independent_required = true;
    try t.expectEqual(Decision.refused_review, g.decide());
    g.noteIndependentReview();
    try t.expectEqual(Decision.end, g.decide());

    // A later edit makes the independent review stale too.
    g.noteWrite();
    g.noteStarted(true);
    g.noteCompleted(.passed, 2);
    g.noteReview();
    try t.expectEqual(@as(u32, 1), g.unreviewedIndependent());
    try t.expectEqual(Decision.refused_review, g.decide());
}
