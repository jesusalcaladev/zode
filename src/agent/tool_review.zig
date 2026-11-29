/// The `advisor` and `review` tools: an independent read-only opinion, and the
/// model's own diff with a checklist.
///
/// Extracted from `agent.zig`. The turn's touched files and the review gate are
/// borrowed through `Ops`; no agent global is read here.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const turn_types = @import("turn_types.zig");
const subagent_mod = @import("../lib/subagent.zig");
const agentroles = @import("../lib/agentroles.zig");
const agent_loop = @import("loop.zig");
const bg_tool = @import("../tools/bg.zig");
const review_mod = @import("../lib/review.zig");

const Call = turn_types.TurnCtx.Call;
const ResultBudget = turn_types.ResultBudget;

pub const Ops = struct {
    io: std.Io,
    turn_files: *const fn () []const []const u8,
    note_review: *const fn (*tui.Model) void,
    note_reviews: *const fn () void,
    set_not_repo: *const fn (*tui.Model) void,
    run_subagent: *const fn (*tui.Model, subagent_mod.Task, *subagent_mod.Report) []const u8,
    cap_store: *const fn (*tui.Model, *session_mod.Session, []const u8, []const u8, []const u8, std.mem.Allocator, *ResultBudget) void,
};

/// `advisor` — one independent LLM call at a checkpoint.
///
/// No arguments: the whole conversation is forwarded automatically. The
/// advisor is a `task`-shaped subagent: effort low, read-only tools, no
/// conversation it did not receive, no new transport. It sees the serialized
/// session and the anti-sycophancy calibration; it cannot change anything.
fn advisorCall(m: *tui.Model, s: *session_mod.Session, call: Call, _arena: std.mem.Allocator, budget: *ResultBudget, ops: Ops) usize {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const arena = astate.allocator();
    _ = _arena;

    m.pushToolStart("advisor", "independent review of the conversation");

    // Forward the WHOLE conversation: role + content of every message, in
    // order. Tool calls and results are included as their text, so the advisor
    // sees the evidence, not just the model's summary of it.
    var wm: std.ArrayList(agentroles.WindowMsg) = .empty;
    for (s.messages.items) |sm| {
        if (agent_loop.isHarnessInternalUserMessage(sm.content)) continue;
        const role_name: []const u8 = switch (sm.role) {
            .system => "system",
            .user => "user",
            .assistant => "assistant",
            .tool => "tool",
        };
        wm.append(arena, .{ .role = role_name, .content = sm.content }) catch break;
    }
    const transcript = agentroles.serializeWindow(arena, wm.items) catch "";

    const prompt = std.fmt.allocPrint(arena,
        "You are an independent advisor. Read the conversation below and give one short, specific piece of advice about the work in progress.\n" ++
            "CALIBRATION: a passing self-test is NOT evidence the advice is wrong — it is evidence your test does not check what the advice is checking. " ++
            "If your advice conflicts with data the agent already retrieved, say so plainly; do not assume the agent is wrong. " ++
            "Be concrete: name the file, the step or the assumption. 'Looks good' is not advice.\n\n" ++
            "--- conversation ---\n{s}\n--- end ---\n",
        .{transcript},
    ) catch "Advise on the conversation above.";

    const task = subagent_mod.Task{
        .description = "independent checkpoint advice",
        .prompt = prompt,
        .role = "explore", // read-only tool set, effort low (the default)
    };
    var rep = subagent_mod.Report{};
    const text = ops.run_subagent(m, task, &rep);
    m.pushToolDone("advisor", "advice", 0, text, true);
    ops.cap_store(m, s, call.id, "advisor", text, arena, budget);
    return 1;
}

/// `review`: hand the model its own diff, with a checklist, and RECORD that it did.
fn reviewCall(m: *tui.Model, s: *session_mod.Session, call: Call, _arena: std.mem.Allocator, budget: *ResultBudget, ops: Ops) usize {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const arena = astate.allocator();
    _ = _arena;

    m.pushToolStart("review", "your own diff");

    const files = ops.turn_files();
    if (files.len == 0) {
        const none =
            "Nothing to review: you have not changed a file this turn, so there is no " ++
            "diff of yours to read.";
        m.pushToolDone("review", "nothing to review", 0, none, true);
        ops.cap_store(m, s, call.id, "review", none, arena, budget);
        return 1;
    }

    // The diff of the turn's own files, and ONLY those. `git diff -- <paths>` with the
    // paths this turn produced; without them a review in a dirty tree is a review of
    // the whole repository, which is not a review of anything.
    var argv: std.ArrayList(u8) = .empty;
    argv.appendSlice(arena, "git diff --") catch {};
    for (files) |f| {
        argv.append(arena, ' ') catch {};
        argv.appendSlice(arena, f) catch {};
    }

    const r = bg_tool.runForeground(arena, ops.io, argv.items, 20, 64 * 1024) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "could not read the diff ({t}). If this is not a git repository there is nothing to review with, and the harness cannot require it.",
            .{err},
        ) catch "could not read the diff";
        m.pushToolDone("review", "no diff", 0, msg, true);
        ops.cap_store(m, s, call.id, "review", msg, arena, budget);
        return 1;
    };

    if (std.mem.startsWith(u8, r.stdout, "fatal:") or std.mem.startsWith(u8, r.stderr, "fatal:")) {
        // Not a repository, or no git. The same direction as `cannot_verify`: the
        // reviewable flag is cleared so the gate stops asking for something that cannot
        // be produced, and the model is told why in one sentence.
        ops.set_not_repo(m);
        const msg = review_mod.notARepoText;
        m.pushToolDone("review", "not a git repository", 0, msg, true);
        ops.cap_store(m, s, call.id, "review", msg, arena, budget);
        return 1;
    }

    var out: std.ArrayList(u8) = .empty;
    if (r.stdout.len == 0) {
        // An empty diff with files touched happens: the model wrote a file identical to
        // what was already there, or committed it. Either way there is nothing to read,
        // and a review step that says so is more useful than a diff of zero bytes with
        // eight checklist items above it.
        out.appendSlice(arena, "The diff of the files you changed this turn is EMPTY: they match what is already in the repository. Nothing to review.") catch {};
    } else {
        out.appendSlice(arena, r.stdout) catch {};
        if (r.stdout[r.stdout.len - 1] != '\n') out.append(arena, '\n') catch {};
        if (r.truncated) out.appendSlice(arena, bg_tool.foreground_truncation_notice) catch {};
    }

    const body = review_mod.checklist(arena, files, r.stdout.len) catch
        "Read the diff above and look at it.";
    out.appendSlice(arena, "\n") catch {};
    out.appendSlice(arena, body) catch {};

    // The record. AFTER the diff is in hand, never before: a review that produced
    // nothing must not count, or the model satisfies the gate by calling `review` in a
    // project where git cannot see the change.
    ops.note_review(m);
    ops.note_reviews();

    const text = out.items;
    m.pushToolDone("review", std.fmt.allocPrint(arena, "{d} file(s), ~{d} KB", .{
        files.len,
        r.stdout.len / 1024,
    }) catch "your own diff", 0, text, null);
    ops.cap_store(m, s, call.id, "review", text, arena, budget);
    return 1;
}

pub fn dispatch(m: *tui.Model, s: *session_mod.Session, call: Call, arena: std.mem.Allocator, budget: *ResultBudget, ops: Ops, name: []const u8) usize {
    if (std.mem.eql(u8, name, "advisor")) return advisorCall(m, s, call, arena, budget, ops);
    return reviewCall(m, s, call, arena, budget, ops);
}

fn noFiles() []const []const u8 {
    return &.{};
}
fn noNote() void {}
fn noNoteModel(_: *tui.Model) void {}
fn noSub(_: *tui.Model, _: subagent_mod.Task, _: *subagent_mod.Report) []const u8 {
    return "";
}
fn noStore(_: *tui.Model, _: *session_mod.Session, _: []const u8, _: []const u8, _: []const u8, _: std.mem.Allocator, _: *ResultBudget) void {}

test "reviewCall: with no files touched there is nothing to review" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var budget: ResultBudget = .{};
    const call = Call{ .id = "c1", .name = "review", .args_json = "{}" };
    try std.testing.expectEqual(@as(usize, 1), reviewCall(&m, &s, call, arena_state.allocator(), &budget, .{
        .io = std.testing.io,
        .turn_files = noFiles,
        .note_review = noNoteModel,
        .note_reviews = noNote,
        .set_not_repo = noNoteModel,
        .run_subagent = noSub,
        .cap_store = noStore,
    }));
}
