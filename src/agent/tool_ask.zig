/// The `ask` tool: one question, answered by the user or decided by the
/// harness in YOLO mode.
///
/// Extracted from `agent.zig`. The three things it borrows from the agent —
/// permission mode, turn stats and result persistence — arrive as `Ops`.
const std = @import("std");
const tui = @import("app").tui;
const ask = @import("../lib/ask.zig");
const session_mod = @import("../session.zig");
const turn_types = @import("turn_types.zig");

const Call = turn_types.TurnCtx.Call;
const ResultBudget = turn_types.ResultBudget;

pub const max_asks_per_turn = 3;

pub const Ops = struct {
    is_bypass: *const fn () bool,
    set_status: *const fn (*tui.Model, tui.StatusKind, []const u8) void,
    note_yolo_open: *const fn ([]const u8) void,
    cap_store: *const fn (*tui.Model, *session_mod.Session, []const u8, []const u8, []const u8, std.mem.Allocator, *ResultBudget) void,
};

pub fn askCall(m: *tui.Model, s: *session_mod.Session, call: Call, _arena: std.mem.Allocator, budget: *ResultBudget, ops: Ops) usize {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const arena = astate.allocator();
    _ = _arena;

    const question = ask.parse(arena, call.args_json) catch {
        // A malformed question is the model's mistake, and it gets told what a
        // valid one looks like rather than "BadQuestion".
        const bad =
            \\The `ask` call was not usable: it needs a non-empty "question" and,
            \\optionally, "options" (2 to 5 short strings) and a "header" (2-3 words).
            \\Do not retry the same call. Either ask again properly with one question, or,
            \\if you already know enough, just continue.
        ;
        m.pushToolDone("ask", "malformed question", 0, bad, false);
        ops.cap_store(m, s, call.id, "ask", bad, arena, budget);
        return 1;
    };

    if (m.asks_this_turn >= max_asks_per_turn) {
        m.pushInfoFmt("the model wanted to ask a 4th question this turn: not showing it (the cap is {d}). It will decide on its own.", .{max_asks_per_turn});
        m.pushToolDone("ask", "refused (too many questions this turn)", 0, ask.declined_text, false);
        ops.cap_store(m, s, call.id, "ask", ask.declined_text, arena, budget);
        return 1;
    }

    m.asks_this_turn += 1;
    m.bench.asks += 1;

    // ── YOLO: nobody is going to answer ──
    //
    // `/yolo` exists so the app does not stop to wait for the human, and a
    // question that opens a dialog stops the app exactly as much as a
    // permission dialog does. So the question is NOT shown to anybody:
    //
    // - With OPTIONS, the harness takes the model's OWN recommendation (the
    //   schema tells it to put the recommendation FIRST, so the first option
    //   IS the recommendation) and carries on.
    // - Without options there is nothing to take, so the question stays OPEN
    //   and the model has to decide by itself.
    //
    // In BOTH cases the model is told to SAY it in its final summary: a
    // decision the user never saw is a decision the user cannot check, and an
    // open question nobody mentions is a question that is lost.
    const decision = ask.decide(ops.is_bypass(), question.options.len > 0);
    if (decision != .ask) {
        m.pushToolStart("ask", question.question);
        var ybuf: [ask.yolo_buf_len]u8 = undefined;
        var sum_buf: [96]u8 = undefined;
        var sum: []const u8 = "yolo";
        const res: []const u8 = switch (decision) {
            .take_recommendation => blk: {
                const opt = question.options[0];
                m.bench.asks_auto += 1;
                const head = if (opt.len > 48) opt[0..48] else opt;
                sum = std.mem.print(&sum_buf, "answered for you (yolo): {s}{s}", .{
                    head,
                    if (opt.len > 48) "…" else "",
                }) catch "answered for you (yolo)";
                break :blk ask.formatYoloTaken(&ybuf, opt);
            },
            .leave_open => blk: {
                m.bench.asks_open += 1;
                ops.note_yolo_open(question.question);
                sum = std.mem.print(&sum_buf, "left open (yolo): {s}", .{
                    if (question.header.len > 0) question.header else "the question",
                }) catch "left open (yolo)";
                break :blk ask.formatYoloDeferred(&ybuf);
            },
            .ask => unreachable,
        };
        m.pushToolDone("ask", sum, 0, res, null);
        ops.cap_store(m, s, call.id, "ask", res, arena, budget);
        return 1;
    }

    // The header shows the question, so that is what goes into the history next
    // to `ask(...)`. A history that says `ask(Which database?)` is the difference
    // between being able to scroll back and understanding what happened.
    m.pushToolStart("ask", question.question);
    ops.set_status(m, .warn, "The model has a question");

    // The answer comes back as a gpa copy that this function OWNS. It is freed
    // exactly once, right after the two things that read it (the result text and
    // the one-line summary) have been built — reading it after the free is the
    // use-after-free that the "pointer to a stack buffer in the pending queue"
    // bug is made of.
    const answer = m.requestAsk(question.question, question.header, question.options);

    var res_buf: [ask.answered_buf_len]u8 = undefined;
    var sum_buf: [80]u8 = undefined;
    var res: []const u8 = ask.declined_text;
    var sum: []const u8 = "no answer";
    if (answer) |a| {
        const t = std.mem.trim(u8, a, " \t\r\n");
        const formatted = ask.formatAnswered(t);
        @memcpy(res_buf[0..formatted.len], formatted.slice());
        res = res_buf[0..formatted.len];
        // The summary is the user's own words, cut to one line. NOT the framed
        // result: the history line next to `ask(...)` has to read as what they
        // said, not as what zode told the model about it.
        const head = if (t.len > 60) t[0..60] else t;
        sum = std.mem.print(&sum_buf, "{s}{s}", .{ head, if (t.len > 60) "…" else "" }) catch "answer";
    }
    if (answer) |a| m.allocator.free(a);

    m.pushToolDone("ask", sum, 0, res, null);
    ops.cap_store(m, s, call.id, "ask", res, arena, budget);
    return 1;
}

fn noStatus(_: *tui.Model, _: tui.StatusKind, _: []const u8) void {}
fn noNote(_: []const u8) void {}
fn noStore(_: *tui.Model, _: *session_mod.Session, _: []const u8, _: []const u8, _: []const u8, _: std.mem.Allocator, _: *ResultBudget) void {}
fn bypass() bool {
    return true;
}

test "askCall: YOLO takes the model's recommendation without a dialog" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();

    const call = Call{
        .id = "c1",
        .name = "ask",
        .args_json = "{\"question\":\"which database?\",\"header\":\"db\",\"options\":[\"postgres (recommended)\",\"sqlite\"]}",
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var budget: ResultBudget = .{};
    try std.testing.expectEqual(@as(usize, 1), askCall(&m, &s, call, arena_state.allocator(), &budget, .{
        .is_bypass = bypass,
        .set_status = noStatus,
        .note_yolo_open = noNote,
        .cap_store = noStore,
    }));
    try std.testing.expect(!m.askActive());
    try std.testing.expectEqual(@as(usize, 1), m.bench.asks_auto);
    try std.testing.expectEqual(@as(usize, 0), m.bench.asks_open);
}
