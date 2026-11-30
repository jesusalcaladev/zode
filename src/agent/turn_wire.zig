/// Building the wire view of a turn: mentions, images, goal/plan/facts notes
/// and the compaction decision.
///
/// Extracted from `agent.zig`. The heavy compaction routines and the prompt
/// sync stay in the facade behind `Ops`; this module owns the assembly order.
const std = @import("std");
const chat = @import("../chat.zig");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const compaction = @import("../compaction.zig");
const goal_mod = @import("../lib/goal.zig");
const permrules = @import("../lib/permrules.zig");
const attachments = @import("wire_attachments.zig");
const MentionCount = attachments.MentionCount;

pub const Tier1CompactionResult = struct { comp: compaction.Compacted, used_bg: bool };

pub const Ops = struct {
    io: std.Io,
    answering: *const fn () []const u8,
    ensure_and_sync_system_prompt: *const fn (*tui.Model, std.mem.Allocator, *session_mod.Session) void,
    append_finished_autocheck_note: *const fn (*tui.Model, std.mem.Allocator, *session_mod.Session) void,
    attach_plan: *const fn (*tui.Model, *session_mod.Session) void,
    attach_facts: *const fn (*tui.Model, *session_mod.Session) void,
    snapshot_msgs: *const fn (std.mem.Allocator) []chat.ChatMessage,
    goal_hard_limit: *const fn () usize,
    goal_note: *const fn (std.mem.Allocator, *goal_mod.Goal, usize, bool, usize) anyerror![]const u8,
    cur_model_ctx: *const fn () u32,
    apply_tier1: *const fn (*tui.Model, std.mem.Allocator, std.mem.Allocator, []chat.ChatMessage, u8, compaction.Mode, u32) Tier1CompactionResult,
    apply_tier2: *const fn (*tui.Model, std.mem.Allocator, std.mem.Allocator, usize, compaction.Compacted, *[]chat.ChatMessage) void,
};

const WireSnapshot = struct {
    msgs: []chat.ChatMessage,
    mentions_in: MentionCount,
};

fn buildWireSnapshot(m: *tui.Model, arena: std.mem.Allocator, ops: Ops) WireSnapshot {
    var mentions_in: MentionCount = .{};
    const msgs1 = attachments.withMentions(arena, ops.snapshot_msgs(arena), &mentions_in, ops.io);
    return .{
        .msgs = attachments.withPendingImages(m, arena, msgs1, ops.answering()),
        .mentions_in = mentions_in,
    };
}


pub fn buildDeniedToolNames(gpa: std.mem.Allocator, rules: permrules.Set) ![]const []const u8 {
    var denied_names: std.ArrayList([]const u8) = .empty;
    for (rules.rules) |r| {
        if (r.action == .deny) try denied_names.append(gpa, r.tool);
    }
    return denied_names.toOwnedSlice(gpa);
}

fn setIterationGoalNote(m: *tui.Model, ss: *session_mod.Session, arena: std.mem.Allocator, iteration: usize, ops: Ops) void {
    const left = if (m.goal.isOpen()) @max(ops.goal_hard_limit() - iteration, 0) else 0;
    const note = if (m.goal.isSet())
        (ops.goal_note(arena, &m.goal, left, m.goal_checkpoint, m.plan.openCount()) catch null)
    else
        null;
    ss.setGoalNote(note) catch {};
}

fn announceMentionsInlined(m: *tui.Model, mentions_in: MentionCount, iteration: usize) void {
    if (!(mentions_in.files > 0 and iteration == 0)) return;
    var note_buf: [160]u8 = undefined;
    const note = if (mentions_in.missing > 0)
        std.mem.print(&note_buf, "@file: {d} inlined with the prompt, {d} not found", .{
            mentions_in.files,
            mentions_in.missing,
        }) catch "@file: inlined"
    else
        std.mem.print(&note_buf, "@file: {d} inlined with the prompt", .{
            mentions_in.files,
        }) catch "@file: inlined";
    m.pushInfo(note);
}

pub fn syncAndAttachTurnContext(m: *tui.Model, gpa: std.mem.Allocator, s: *session_mod.Session, ops: Ops) void {
    // System prompt is a stable prefix (once) and synced for current mode/skills.
    ops.ensure_and_sync_system_prompt(m, gpa, s);

    // The skill listing is now inside the system message (built by
    // `syncSystemPrompt` above). It lives at index 0, which compaction never
    // touches, so skills survive long sessions instead of being elided into a
    // "[earlier conversation summarized]" note and forgotten. `skills_sent` is
    // kept for `Session.resetSkillsSent` (screen clear) but no longer gates a
    // separate user message — that would duplicate the skills on the wire.

    // The plan goes into the CONTEXT of the turn, not only onto the screen.
    //
    // Plan mode ends with the checklist and a summary; the developer then
    // switches to Build and types "do the plan". "The plan" has to resolve: the
    // `todo` tool result that carried the steps is a tool result, and tier-1
    // compaction replaces old ones with a marker (a resumed session may not
    // carry it at all), so the CURRENT list is attached as its own message. It
    // is attached only when it changed, so the cost is one short message per
    // edit of the plan and not one per turn.
    ops.attach_plan(m, s);

    // Append finished auto-check verdict (if any) before this request is built.
    ops.append_finished_autocheck_note(m, gpa, s);

    // The verified facts go in after the check that produced them, so a new
    // blocker rides the same turn instead of the next.
    ops.attach_facts(m, s);
}
pub fn prepareTurnWireMessages(
    m: *tui.Model,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    s: *session_mod.Session,
    iteration: usize,
    ctx_pct_now: u8,
    ops: Ops,
) []chat.ChatMessage {
    // Build wire-only snapshot: resolve @file mentions and attach pending images.
    // Stored session content remains unchanged (user prompt text/base64 not persisted here).
    const wire = buildWireSnapshot(m, arena, ops);
    const mentions_in = wire.mentions_in;
    const msgs0 = wire.msgs;

    // `ZODE_COMPACT=off` is a branch HERE, not inside `elideTier`, so it cannot be
    // half-applied: with it on, nothing is elided and nothing is summarized, and the
    // wire carries the history whole.
    // Goal note goes into wire view once per iteration (after messages assembled).
    setIterationGoalNote(m, s, arena, iteration, ops);

    const cmode = compaction.effectiveMode(m.environ, m.compact_mode);
    const cur_ctx = ops.cur_model_ctx();
    const t1 = ops.apply_tier1(m, gpa, arena, msgs0, ctx_pct_now, cmode, cur_ctx);
    const comp = t1.comp;
    // Announce @file mentions inlined with this prompt (iteration 0 only).
    announceMentionsInlined(m, mentions_in, iteration);
    // Tier 2: byte elision was not enough, so the old stretch is summarized.
    var msgs_wire: []chat.ChatMessage = comp.msgs;
    ops.apply_tier2(m, gpa, arena, iteration, comp, &msgs_wire);
    return msgs_wire;
}



test "buildDeniedToolNames: an empty rule set filters nothing" {
    const set = permrules.Set{};
    const list = try buildDeniedToolNames(std.testing.allocator, set);
    defer std.testing.allocator.free(list);
    try std.testing.expectEqual(@as(usize, 0), list.len);
}
