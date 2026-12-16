const std = @import("std");
const session_mod = @import("../session.zig");
const models_mod = @import("../lib/models.zig");
const hooks_mod = @import("../lib/hooks.zig");
const analytics = @import("../lib/analytics.zig");
const loop_guards = @import("loop_guards.zig");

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
        // Stop hooks fire ONCE per turn-end attempt: the loop guard fires
        // (and paints) them before deciding whether the turn may end; this
        // stamp check keeps the end-of-turn fallback from firing twice.
        // Paths that reach endTurn without the guard (errors) still paint.
        if (m.stop_hook_turn != m.bench.turns) {
            const stop_res = hooks_mod.fire(allocator, hooks_set, .{ .event = .Stop }, io) catch &[_]hooks_mod.RunResult{};
            defer if (stop_res.len > 0) hooks_mod.freeResults(allocator, stop_res);
            m.stop_hook_turn = m.bench.turns;
            loop_guards.paintStopHookResults(m, allocator, stop_res);
        }
    }
    m.last_turn_end_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    m.bench.noteTurn(turn_iterations, elapsed_ms, ttft_ms, capped);
    analytics.record(.{ .kind = .turn, .name = if (capped) "capped" else "done", .value = elapsed_ms });
    m.bench.read_hits = read_hits;
    ops.finishAutoCheck(m);
    ops.maybeProposeMemories(m);
    ops.pushTurnSummary(m);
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
