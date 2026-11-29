/// Rehydrating visible state from a resumed session.
///
/// Extracted from `agent.zig`. The session file is the truth; this module only
/// paints it back into the TUI and rebuilds the in-memory plan.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const plan_mod = @import("../lib/plan.zig");
const agent_loop = @import("loop.zig");
const plan_apply = @import("plan_apply.zig");

/// Rehydrates the in-memory plan on resume by replaying todo tool calls (30.5).
pub fn hydratePlanFromSession(m: *tui.Model, s: *session_mod.Session) void {
    var arena_state = std.heap.ArenaAllocator.init(m.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var plan = plan_mod.Plan.init();
    plan_apply.replayPlanFromSessionMessages(&plan, s.messages.items, arena);
    m.replacePlan(plan);
}

/// Replays the session messages into the TUI history so they are visible
/// when a session is resumed. Reconstructs conversation output (including tool
/// results/summaries and compaction notes) so prior work is visible again.
///
/// Internal harness/pipeline prompts are kept in the session (the model needs
/// them on the wire) but hidden from the visible transcript.
pub fn replaySessionMessages(m: *tui.Model, s: *session_mod.Session) void {
    if (s.compact_summary) |summary| {
        const note = std.fmt.allocPrint(m.allocator, "compaction summary\n{s}", .{summary}) catch null;
        if (note) |n| {
            m.pushKind(.info, n);
            m.allocator.free(n);
        }
    }

    for (s.messages.items) |sm| {
        if (sm.role == .user and agent_loop.isHarnessInternalUserMessage(sm.content)) continue;
        switch (sm.role) {
            .user => m.pushKind(.user, sm.content),
            .assistant => {
                if (sm.tool_calls_json) |tj| {
                    replayAssistantToolCalls(m, tj);
                }
                if (sm.content.len > 0) m.pushKind(.assistant, sm.content);
            },
            .tool => {
                if (sm.tool_name) |name| {
                    const labeled = std.fmt.allocPrint(m.allocator, "tool {s}\n{s}", .{ name, sm.content }) catch null;
                    if (labeled) |txt| {
                        m.pushKindEx(.tool_res, txt, true);
                        m.allocator.free(txt);
                    } else {
                        m.pushKindEx(.tool_res, sm.content, true);
                    }
                } else {
                    m.pushKindEx(.tool_res, sm.content, true);
                }
            },
            .system => m.pushKind(.info, sm.content),
        }
    }
    // Drain the pending queue so the paragraphs are in `paras` immediately
    m.drainPending();
}

fn replayAssistantToolCalls(m: *tui.Model, tool_calls_json: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(m.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, tool_calls_json, .{}) catch return;
    if (parsed != .array) return;
    for (parsed.array.items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        var name: []const u8 = "tool";
        if (obj.get("function")) |f| {
            if (f == .object) {
                if (f.object.get("name")) |n| if (n == .string) {
                    name = n.string;
                };
            }
        } else if (obj.get("name")) |n| {
            if (n == .string) name = n.string;
        }
        const line = std.fmt.allocPrint(m.allocator, "tool call: {s}", .{name}) catch continue;
        defer m.allocator.free(line);
        m.pushKindEx(.info, line, true);
    }
}

test "replaySessionMessages: the visible transcript comes back from the file" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();

    try s.append(.user, "the user line");
    try s.append(.assistant, "the answer");
    replaySessionMessages(&m, &s);

    try std.testing.expect(m.paras.items.len >= 2);
    var seen_user = false;
    var seen_answer = false;
    for (m.paras.items) |p| {
        if (std.mem.indexOf(u8, p.text, "the user line") != null) seen_user = true;
        if (std.mem.indexOf(u8, p.text, "the answer") != null) seen_answer = true;
    }
    try std.testing.expect(seen_user);
    try std.testing.expect(seen_answer);
}

test "hydratePlanFromSession: todo calls in the file rebuild the plan" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();

    try s.append(.assistant, "");
    // Owned: Session.deinit frees this field, and freeing a literal is an
    // "Invalid free" with the testing allocator.
    s.messages.items[0].tool_calls_json = try s.allocator.dupe(u8,
        "[{\"function\":{\"name\":\"todo\",\"arguments\":\"{\\\"items\\\":[{\\\"content\\\":\\\"step one\\\"}]}\"}}]");
    hydratePlanFromSession(&m, &s);
    try std.testing.expectEqual(@as(u8, 1), m.plan.len);
    try std.testing.expectEqualStrings("step one", m.plan.items[0].textOf());
}
