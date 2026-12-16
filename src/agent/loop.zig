const std = @import("std");
const session_mod = @import("../session.zig");
const models_mod = @import("../lib/models.zig");
const hooks_mod = @import("../lib/hooks.zig");
const analytics = @import("../lib/analytics.zig");

pub const harness_pipeline_marker = "[zode-harness:pipeline]";

/// Appends a harness-authored prompt as a `user` message in the session.
/// The wire of every iteration IS the session, so a prompt that is not appended
/// is one the model cannot read.
pub fn appendHarnessPromptToSession(s: *session_mod.Session, text: []const u8) void {
    // The same prompt twice in a row is one prompt: nothing was said in
    // between, so the model already has it and the second copy is tokens the
    // user pays for. A reply in between makes the next one legitimate.
    if (s.messages.items.len > 0) {
        const last = s.messages.items[s.messages.items.len - 1];
        if (last.role == .user and std.mem.eql(u8, last.content, text)) return;
    }
    s.append(.user, text) catch |err| {
        models_mod.dbg("harness prompt: could not be appended to the session ({t})\n", .{err});
    };
}

/// Pipeline-internal prompt: reaches the model (session/wire) but is marked so
/// the TUI can hide it from the visible transcript.
pub fn appendPipelineHarnessPromptToSession(
    s: *session_mod.Session,
    allocator: std.mem.Allocator,
    text: []const u8,
) void {
    const marked = std.fmt.allocPrint(
        allocator,
        "{s}\n{s}",
        .{ harness_pipeline_marker, text },
    ) catch {
        s.append(.user, text) catch |err| {
            models_mod.dbg("pipeline harness prompt: could not be appended ({t})\n", .{err});
        };
        return;
    };
    defer allocator.free(marked);
    s.append(.user, marked) catch |err| {
        models_mod.dbg("pipeline harness prompt: could not be appended ({t})\n", .{err});
    };
}

/// The user line of the turn goes into the session file FIRST.
pub fn appendUserLineToSession(s: *session_mod.Session, user_text: []const u8) void {
    s.append(.user, user_text) catch {};
    s.flush();
}

/// Ops for end-of-turn steps coupled to agent/TUI/runtime state.
pub fn EndTurnOps(comptime Model: type) type {
    return struct {
        finishAutoCheck: *const fn (*Model) void,
        maybeProposeMemories: *const fn (*Model) void,
        pushTurnSummary: *const fn (*Model) void,
    };
}

/// End-of-turn orchestration: Stop hooks, bench/stats snapshot, then delegated
/// finalization steps (auto-check, memory proposals, turn summary).
pub fn endTurn(
    comptime Model: type,
    m: *Model,
    allocator: std.mem.Allocator,
    io: std.Io,
    hooks_set: *hooks_mod.Set,
    turn_iterations: usize,
    elapsed_ms: u64,
    ttft_ms: u64,
    read_hits: usize,
    capped: bool,
    ops: EndTurnOps(Model),
) void {
    {
        const stop_res = hooks_mod.fire(allocator, hooks_set, .{ .event = .Stop }, io) catch &[_]hooks_mod.RunResult{};
        defer if (stop_res.len > 0) hooks_mod.freeResults(allocator, stop_res);
        paintStopHookResults(Model, m, allocator, stop_res);
    }
    m.last_turn_end_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    m.bench.noteTurn(turn_iterations, elapsed_ms, ttft_ms, capped);
    analytics.record(.{ .kind = .turn, .name = if (capped) "capped" else "done", .value = elapsed_ms });
    m.bench.read_hits = read_hits;
    ops.finishAutoCheck(m);
    ops.maybeProposeMemories(m);
    ops.pushTurnSummary(m);
}

/// Surfaces what Stop hooks said. Successful notes aggregate into one
/// `[stop hook]` paragraph (the same aggregator PostToolUse notes use);
/// blocked/timed-out/failed hooks each paint a one-line verdict with the
/// first line of their output. Previously the aggregated note was computed
/// and thrown away, so a project's Stop hook could speak only to nobody.
pub fn paintStopHookResults(comptime Model: type, m: *Model, allocator: std.mem.Allocator, results: []const hooks_mod.RunResult) void {
    if (hooks_mod.notesText(allocator, results) catch null) |note| {
        defer allocator.free(note);
        const text = std.fmt.allocPrint(allocator, "[stop hook]\n{s}", .{note}) catch note;
        if (text.ptr != note.ptr) {
            defer allocator.free(text);
            m.pushInfo(text);
        } else {
            m.pushInfo(text);
        }
    }
    for (results) |r| {
        if (!r.ran) continue;
        const verdict: ?[]const u8 = if (r.blocked) "blocked" else if (r.timed_out) "timed out" else if (r.exit_code != 0) "failed" else null;
        const word = verdict orelse continue;
        const src: []const u8 = if (r.output.len > 0) r.output else r.system_message;
        const line_end = std.mem.indexOfScalar(u8, src, '\n') orelse src.len;
        const line = src[0..@min(line_end, 160)];
        if (line.len > 0) {
            m.pushInfoFmt("stop hook {s}: {s}", .{ word, line });
        } else {
            m.pushInfoFmt("stop hook {s}", .{word});
        }
    }
}

test "paintStopHookResults: notes and failures reach the transcript instead of being discarded" {
    const tui = @import("app").tui;
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    const results = [_]hooks_mod.RunResult{
        .{ .ran = true, .output = "remember to update the changelog" },
        .{ .ran = true, .blocked = true, .output = "tests are red, do not stop\nextra detail" },
        .{ .ran = true, .exit_code = 3, .output = "lint exploded" },
        .{ .ran = false },
    };
    paintStopHookResults(tui.Model, &m, std.testing.allocator, &results);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(std.testing.allocator);
    for (m.pending.items) |p| {
        try joined.appendSlice(std.testing.allocator, p.text);
        try joined.appendSlice(std.testing.allocator, "\n");
    }
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "[stop hook]") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "remember to update the changelog") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "stop hook blocked: tests are red") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "stop hook failed: lint exploded") != null);
}

/// Internal pipeline/control prompts that must reach the model via the session
/// wire but must not be rendered in the TUI transcript.
pub fn isHarnessInternalUserMessage(content: []const u8) bool {
    if (std.mem.startsWith(u8, content, harness_pipeline_marker)) return true;
    // Backward compat with sessions written before the marker existed.
    if (std.mem.startsWith(u8, content, "[Pipeline evidence]")) return true;
    if (std.mem.startsWith(u8, content, "[Pipeline verification]")) return true;
    if (std.mem.startsWith(u8, content, "[Pipeline review]")) return true;
    if (std.mem.startsWith(u8, content, "[Pipeline]")) return true;
    return false;
}

test "harness prompt: a back-to-back duplicate is not appended twice" {
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    appendHarnessPromptToSession(&s, "the build is red");
    appendHarnessPromptToSession(&s, "the build is red");
    try std.testing.expectEqual(@as(usize, 1), s.messages.items.len);
    appendHarnessPromptToSession(&s, "a different reason");
    try std.testing.expectEqual(@as(usize, 2), s.messages.items.len);
    // A reply in between means the model may need the reminder again.
    s.append(.assistant, "ok") catch return error.Append;
    appendHarnessPromptToSession(&s, "a different reason");
    try std.testing.expectEqual(@as(usize, 4), s.messages.items.len);
}
