/// The staged pipeline: Explorer → Investigator? → Implementer → Tester →
/// harness-run suite → Reviewer. The model works INSIDE a stage; the harness
/// owns the order.
///
/// Extracted from `agent.zig`. All agent-global actions arrive as `Ops`.
const std = @import("std");
const tui = @import("app").tui;
const pipeline_support = @import("pipeline_support.zig");
const pipeline_mod = @import("../lib/pipeline.zig");
const subagent_mod = @import("../lib/subagent.zig");
const chat = @import("../chat.zig");
const agent_types = @import("types.zig");
const testplan_mod = @import("../lib/testplan.zig");

const explorer_prompt = pipeline_support.explorer_prompt;
const investigator_prompt = pipeline_support.investigator_prompt;
const tester_prompt = pipeline_support.tester_prompt;
const implementer_seed = pipeline_support.implementer_seed;
const verify_repair_prompt = pipeline_support.verify_repair_prompt;
const review_repair_prompt = pipeline_support.review_repair_prompt;
const reviewer_prompt = pipeline_support.reviewer_prompt;
const review_files_prompt = pipeline_support.review_files_prompt;



pub const Ops = struct {
    io: std.Io,
    set_status: *const fn (*tui.Model, tui.StatusKind, []const u8) void,
    end_turn: *const fn (*tui.Model, usize, bool) void,
    turn_iterations: *const fn () usize,
    append_prompt: *const fn (*tui.Model, []const u8) void,
    run_agent_loop: *const fn (*tui.Model, []const u8) agent_types.TurnOutcome,
    stop: *const fn (*tui.Model, bool) void,
    run_subagent: *const fn (*tui.Model, *subagent_mod.Report, []const u8, []const u8, []const u8, []const u8) []const u8,
    write_artifact: *const fn (std.mem.Allocator, []const u8, []const u8, []const u8, []const u8) void,
    verify_tests: *const fn (std.mem.Allocator, std.Io, []const pipeline_support.Snapshot) anyerror![]const pipeline_support.Violation,
    format_violations: *const fn (std.mem.Allocator, []const pipeline_support.Violation) anyerror![]const u8,
    run_suite: *const fn (std.mem.Allocator, std.Io, testplan_mod.Plan) pipeline_support.SuiteResult,
    finish: *const fn (*tui.Model, pipeline_mod.Verdict, bool, std.Io, []const u8) void,
};

pub fn runPipelineExplorerStage(
    m: *tui.Model,
    arena: std.mem.Allocator,
    task_text: []const u8,
    run_dir: []const u8,
    ops: Ops,
) ?[]const u8 {
    m.setPipelineStage("explorer");
    ops.set_status(m, .thinking, "Pipeline · explorer");
    var rep: subagent_mod.Report = undefined;
    const prompt = std.fmt.allocPrint(arena, explorer_prompt, .{task_text}) catch {
        m.pushError("Pipeline: could not compose the explorer prompt");
        m.streamEnd();
        ops.end_turn(m, ops.turn_iterations(), false);
        return null;
    };
    const out = ops.run_subagent(m, &rep, "explorer", prompt, run_dir, "evidence.md");
    const evidence = arena.dupe(u8, out) catch out;
    m.pushInfo("· pipeline: explorer — evidence in .zode/pipeline/");
    // Consolidated implementation brief artifact for traceability/handoff.
    ops.write_artifact(arena, run_dir, task_text, evidence, "No investigation was needed for this task.");
    return evidence;
}

pub fn runPipelineInvestigatorStage(
    m: *tui.Model,
    arena: std.mem.Allocator,
    task_text: []const u8,
    run_dir: []const u8,
    evidence: []const u8,
    ops: Ops,
) ?[]const u8 {
    if (!pipeline_support.needsInvestigation(task_text, evidence)) {
        m.pushInfo("· pipeline: investigator — skipped (nothing outside the repo to verify)");
        return null;
    }
    m.setPipelineStage("investigator");
    ops.set_status(m, .thinking, "Pipeline · investigator");
    var rep: subagent_mod.Report = undefined;
    const prompt = std.fmt.allocPrint(arena, investigator_prompt, .{ task_text, evidence }) catch return null;
    const out = ops.run_subagent(m, &rep, "investigator", prompt, run_dir, "notes.md");
    const notes = arena.dupe(u8, out) catch out;
    m.pushInfo("· pipeline: investigator — notes in .zode/pipeline/");
    ops.write_artifact(arena, run_dir, task_text, evidence, notes);
    return notes;
}

pub fn runPipelineImplementerStage(
    m: *tui.Model,
    arena: std.mem.Allocator,
    task_text: []const u8,
    evidence: []const u8,
    notes: ?[]const u8,
    ops: Ops,
) bool {
    m.setPipelineStage("implementer");
    ops.set_status(m, .thinking, "Pipeline · implementer");
    const seed = std.fmt.allocPrint(arena, implementer_seed, .{
        task_text,
        evidence,
        if (notes) |n| n else "No investigation was needed for this task.",
    }) catch {
        m.pushError("Pipeline: could not compose the implementer seed");
        m.streamEnd();
        ops.end_turn(m, ops.turn_iterations(), false);
        return false;
    };
    ops.append_prompt(m, seed);
    if (ops.run_agent_loop(m, task_text).reason == .cancelled or pipelineCancelled()) {
        ops.stop(m, true);
        return false;
    }
    return true;
}

pub fn enforceImplementerTestGuard(
    m: *tui.Model,
    arena: std.mem.Allocator,
    io: std.Io,
    task_text: []const u8,
    snaps: []const pipeline_support.Snapshot,
    ops: Ops,
) bool {
    const violations = ops.verify_tests(arena, io, snaps) catch &.{};
    if (violations.len == 0) return true;

    const detail = ops.format_violations(arena, violations) catch "existing tests were modified";
    m.pushErrorFmt("Pipeline: existing tests were modified — this is not allowed:\n{s}\nRestoring them is required.", .{detail});
    const reprimand = std.fmt.allocPrint(arena, "[Pipeline] The existing tests changed during your work:\n{s}\nRestore them exactly as they were. Do not re-add your version of them by hand in any other file — the point is the ORIGINAL tests, byte for byte.", .{detail}) catch {
        m.streamEnd();
        ops.end_turn(m, ops.turn_iterations(), false);
        return false;
    };
    ops.append_prompt(m, reprimand);
    if (ops.run_agent_loop(m, task_text).reason == .cancelled or pipelineCancelled()) {
        ops.stop(m, true);
        return false;
    }
    const left = ops.verify_tests(arena, io, snaps) catch &.{};
    if (left.len > 0) {
        m.pushError("Pipeline: existing tests are still modified — stopping. The tree is left as it is; review the diff before deciding.");
        m.streamEnd();
        ops.end_turn(m, ops.turn_iterations(), false);
        return false;
    }
    m.pushInfo("· pipeline: existing tests restored");
    return true;
}

pub fn runPipelineTesterStage(
    m: *tui.Model,
    arena: std.mem.Allocator,
    io: std.Io,
    task_text: []const u8,
    evidence: []const u8,
    run_dir: []const u8,
    snaps: []const pipeline_support.Snapshot,
    omit_tests: bool,
    ops: Ops,
) bool {
    if (omit_tests) {
        m.pushInfo("· pipeline: tests omitted at the task's request");
        return true;
    }

    m.setPipelineStage("tester");
    ops.set_status(m, .thinking, "Pipeline · tester");
    var rep: subagent_mod.Report = undefined;
    const prompt = std.fmt.allocPrint(arena, tester_prompt, .{ task_text, evidence }) catch {
        m.streamEnd();
        ops.end_turn(m, ops.turn_iterations(), false);
        return false;
    };
    _ = ops.run_subagent(m, &rep, "tester", prompt, run_dir, "tester-report.md");
    m.pushInfo("· pipeline: tester — report in .zode/pipeline/");
    if (pipelineCancelled()) {
        ops.stop(m, true);
        return false;
    }
    const violations2 = ops.verify_tests(arena, io, snaps) catch &.{};
    if (violations2.len > 0) {
        const detail = ops.format_violations(arena, violations2) catch "existing tests were modified";
        m.pushErrorFmt("Pipeline: the tester modified existing tests — refusing to trust its report:\n{s}", .{detail});
    }
    return true;
}

fn pipelineCancelled() bool {
    return chat.cancel_current.load(.seq_cst);
}

pub const PipelineVerifyResult = struct {
    stopped: bool,
    tests_passed: bool,
};

pub fn runPipelineVerifyStage(
    m: *tui.Model,
    arena: std.mem.Allocator,
    io: std.Io,
    task_text: []const u8,
    snaps: []const pipeline_support.Snapshot,
    omit_tests: bool,
    ops: Ops,
) PipelineVerifyResult {
    var tests_passed = omit_tests;
    if (!omit_tests) {
        m.setPipelineStage("verify");
        ops.set_status(m, .tooling, "Pipeline · running the test suite");
        if (testplan_mod.planAt(io, ".")) |plan| {
            var cycle: usize = 0;
            while (cycle <= pipeline_mod.max_repair_cycles) {
                if (pipelineCancelled()) {
                    ops.stop(m, true);
                    return .{ .stopped = true, .tests_passed = tests_passed };
                }
                const suite = ops.run_suite(arena, io, plan);
                if (suite.passed) {
                    tests_passed = true;
                    m.pushInfoFmt("· pipeline: {s} — all tests pass", .{plan.label});
                    break;
                }
                cycle += 1;
                if (cycle > pipeline_mod.max_repair_cycles) {
                    m.pushErrorFmt("· pipeline: {s} is still failing after {d} repair passes — see the output", .{ plan.label, pipeline_mod.max_repair_cycles });
                    break;
                }
                m.pushInfoFmt("· pipeline: {s} failed — repair pass {d}/{d}", .{ plan.label, cycle, pipeline_mod.max_repair_cycles });
                const repair = std.fmt.allocPrint(arena, verify_repair_prompt, .{ plan.label, suite.tail }) catch break;
                ops.append_prompt(m, repair);
                m.setPipelineStage("implementer");
                ops.set_status(m, .thinking, "Pipeline · implementer (repair)");
                if (ops.run_agent_loop(m, task_text).reason == .cancelled or pipelineCancelled()) {
                    ops.stop(m, true);
                    return .{ .stopped = true, .tests_passed = tests_passed };
                }
                m.setPipelineStage("verify");
                ops.set_status(m, .tooling, "Pipeline · running the test suite");
                const touch = ops.verify_tests(arena, io, snaps) catch &.{};
                if (touch.len > 0) {
                    const detail = ops.format_violations(arena, touch) catch "existing tests were modified";
                    m.pushErrorFmt("Pipeline: a repair modified existing tests:\n{s}\nRestoring them is required.", .{detail});
                    const reprimand = std.fmt.allocPrint(arena, "[Pipeline] The repair pass changed existing tests:\n{s}\nRestore them exactly as they were.", .{detail}) catch break;
                    ops.append_prompt(m, reprimand);
                    m.setPipelineStage("implementer");
                    if (ops.run_agent_loop(m, task_text).reason == .cancelled or pipelineCancelled()) {
                        ops.stop(m, true);
                        return .{ .stopped = true, .tests_passed = tests_passed };
                    }
                    m.setPipelineStage("verify");
                    const left = ops.verify_tests(arena, io, snaps) catch &.{};
                    if (left.len > 0) {
                        m.pushError("Pipeline: existing tests are still modified after repair — stopping. Review the diff before deciding.");
                        m.streamEnd();
                        ops.end_turn(m, ops.turn_iterations(), false);
                        return .{ .stopped = true, .tests_passed = tests_passed };
                    }
                }
            }
        } else {
            m.pushInfo("· pipeline: no test command known for this project — tests not run");
            tests_passed = true;
        }
        if (!tests_passed) ops.set_status(m, .warn, "Pipeline · tests failing");
    }
    return .{ .stopped = false, .tests_passed = tests_passed };
}

pub fn runPipelineReviewStage(
    m: *tui.Model,
    arena: std.mem.Allocator,
    io: std.Io,
    task_text: []const u8,
    evidence: []const u8,
    run_dir: []const u8,
    omit_review: bool,
    omit_tests: bool,
    tests_passed_in: bool,
    ops: Ops,
) PipelineVerifyResult {
    var tests_passed = tests_passed_in;
    if (omit_review) {
        m.pushInfo("· pipeline: review omitted at the task's request");
        return .{ .stopped = false, .tests_passed = tests_passed };
    }

    m.setPipelineStage("reviewer");
    ops.set_status(m, .thinking, "Pipeline · reviewer");
    var rep: subagent_mod.Report = undefined;
    const diff = pipeline_support.gitDiffHEAD(arena, io);
    const status = pipeline_support.gitStatusShort(arena, io);
    const prompt = std.fmt.allocPrint(arena, reviewer_prompt, .{ task_text, evidence, diff, status }) catch "";
    const report = ops.run_subagent(m, &rep, "reviewer", prompt, run_dir, "review.md");
    const counts = pipeline_mod.parseReviewReport(report);
    if (pipelineCancelled()) {
        ops.stop(m, true);
        return .{ .stopped = true, .tests_passed = tests_passed };
    }
    if (counts.high > 0) {
        m.pushInfoFmt("· pipeline: review found {d} high-severity problem(s) — running one repair pass", .{counts.high});
        const repair = std.fmt.allocPrint(arena, review_repair_prompt, .{report}) catch "";
        if (repair.len > 0) ops.append_prompt(m, repair);
        m.setPipelineStage("implementer");
        ops.set_status(m, .thinking, "Pipeline · implementer (review fix)");
        if (ops.run_agent_loop(m, task_text).reason == .cancelled or pipelineCancelled()) {
            ops.stop(m, true);
            return .{ .stopped = true, .tests_passed = tests_passed };
        }
        if (!omit_tests) {
            if (testplan_mod.planAt(io, ".")) |plan| {
                m.setPipelineStage("verify");
                ops.set_status(m, .tooling, "Pipeline · running the test suite");
                const suite = ops.run_suite(arena, io, plan);
                m.pushInfo(if (suite.passed) "· pipeline: tests still pass after the repair" else "· pipeline: tests are RED after the repair");
                if (!suite.passed) tests_passed = false;
            }
        }
    }
    m.pushInfoFmt("· pipeline: review — {d} high, {d} medium, {d} low", .{ counts.high, counts.medium, counts.low });
    return .{ .stopped = false, .tests_passed = tests_passed };
}

test "pipelineCancelled: the shared cancel flag is the one the stages poll" {
    const before = chat.cancel_current.load(.seq_cst);
    defer chat.cancel_current.store(before, .seq_cst);
    chat.cancel_current.store(false, .seq_cst);
    try std.testing.expect(!pipelineCancelled());
    chat.cancel_current.store(true, .seq_cst);
    try std.testing.expect(pipelineCancelled());
}
