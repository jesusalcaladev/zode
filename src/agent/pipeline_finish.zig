/// Final reporting for pipeline runs and on-demand code review.
///
/// Extracted from `agent.zig`. The status bar, turn finalizer and review
/// subagent arrive as `Ops`; the verdict formatting stays in `lib/pipeline`.
const std = @import("std");
const tui = @import("app").tui;
const pipeline_mod = @import("../lib/pipeline.zig");
const pipeline_support = @import("pipeline_support.zig");
const testplan_mod = @import("../lib/testplan.zig");
const subagent_mod = @import("../lib/subagent.zig");

pub const Ops = struct {
    set_status: *const fn (*tui.Model, tui.StatusKind, []const u8) void,
    end_turn: *const fn (*tui.Model, usize, bool) void,
    run_subagent: *const fn (*tui.Model, *subagent_mod.Report, []const u8, []const u8, []const u8, []const u8) []const u8,
    turn_iterations: *const fn () usize,
};

pub fn finishPipelineRun(
    m: *tui.Model,
    verdict: pipeline_mod.Verdict,
    tests_passed: bool,
    io: std.Io,
    run_dir: []const u8,
    ops: Ops,
) void {
    m.setPipelineStage("done");
    const verify_label = if (verdict.omit_tests)
        pipeline_mod.verifyWord(.skipped)
    else if (tests_passed)
        pipeline_mod.verifyWord(.passed)
    else if (testplan_mod.planAt(io, ".")) |_|
        pipeline_mod.verifyWord(.failed)
    else
        pipeline_mod.verifyWord(.not_detectable);
    m.pushInfoFmt("· pipeline: done — {s} — artifacts in {s}", .{ verify_label, run_dir });
    m.streamEnd();
    ops.set_status(m, if (tests_passed or verdict.omit_tests) .done else .warn, "Pipeline done");
    ops.end_turn(m, ops.turn_iterations(), false);
}


pub fn resolveCodeReviewPrompt(m: *tui.Model, arena: std.mem.Allocator, io: std.Io, trimmed: []const u8, ops: Ops) ?[]const u8 {
    if (trimmed.len == 0) {
        switch (pipeline_support.buildDiffReviewPrompt(arena, io)) {
            .prompt => |p| return p,
            .nothing_to_review => {
                m.pushFeedback("Code-review: nothing to review — the working tree is clean");
                m.streamEnd();
                ops.set_status(m, .done, "Code-review done");
                ops.end_turn(m, ops.turn_iterations(), false);
                return null;
            },
            .compose_failed => {
                m.pushError("Code-review: could not compose the review prompt");
                m.streamEnd();
                ops.end_turn(m, ops.turn_iterations(), false);
                return null;
            },
        }
    }
    switch (pipeline_support.buildFilesReviewPrompt(arena, io, trimmed)) {
        .prompt => |p| return p,
        .nothing_to_review => unreachable,
        .compose_failed => {
            m.pushError("Code-review: could not compose the review prompt");
            m.streamEnd();
            ops.end_turn(m, ops.turn_iterations(), false);
            return null;
        },
    }
}

pub fn finishCodeReviewRun(m: *tui.Model, prompt: []const u8, run_dir: []const u8, ops: Ops) void {
    var rep: subagent_mod.Report = undefined;
    const report = ops.run_subagent(m, &rep, "reviewer", prompt, run_dir, "review.md");
    const counts = pipeline_mod.parseReviewReport(report);
    m.streamEnd();
    ops.set_status(m, .done, "Code-review done");
    m.pushFeedbackFmt("Code-review: {d} high · {d} medium · {d} low", .{ counts.high, counts.medium, counts.low });
    m.pushFeedbackFmt("Report: {s}/review.md", .{run_dir});
    if (counts.high > 0) {
        m.pushFeedback("To fix the high-severity findings, say so — the harness will not touch tests to make them pass");
    }
    ops.end_turn(m, ops.turn_iterations(), false);
}



fn noStatus(_: *tui.Model, _: tui.StatusKind, _: []const u8) void {}
fn noEnd(_: *tui.Model, _: usize, _: bool) void {}
fn noSub(_: *tui.Model, _: *subagent_mod.Report, _: []const u8, _: []const u8, _: []const u8, _: []const u8) []const u8 {
    return "SEVERITY: low\n";
}
fn noIterations() usize {
    return 0;
}

test "finishCodeReviewRun: a report is printed and the turn ends" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    finishCodeReviewRun(&m, "review the diff", ".zode/pipeline/test", .{
        .set_status = noStatus,
        .end_turn = noEnd,
        .run_subagent = noSub,
        .turn_iterations = noIterations,
    });
    try std.testing.expect(m.pending.items.len > 0 or m.notification_len > 0);
}
