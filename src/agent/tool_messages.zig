/// Two tools that deliver text: `send_user_message` (durable answer) and
/// `schedule` (recurring prompts stored beside the session).
///
/// Extracted from `agent.zig`. File IO and result persistence arrive as `Ops`
/// instead of being read from agent globals.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const turn_types = @import("turn_types.zig");
const usermessage_mod = @import("../lib/usermessage.zig");
const tools_mod = @import("../tools/dispatch.zig");
const schedule_mod = @import("../lib/schedule.zig");

const Call = turn_types.TurnCtx.Call;
const ResultBudget = turn_types.ResultBudget;

pub const Ops = struct {
    io: std.Io,
    ensure_session: *const fn (*tui.Model, std.mem.Allocator) *session_mod.Session,
    cap_store: *const fn (*tui.Model, *session_mod.Session, []const u8, []const u8, []const u8, std.mem.Allocator, *ResultBudget) void,
};

pub fn sendUserMessageCall(m: *tui.Model, s: *session_mod.Session, call: Call, _arena: std.mem.Allocator, budget: *ResultBudget, ops: Ops) usize {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const arena = astate.allocator();
    _ = _arena;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, call.args_json, .{}) catch {
        const msg = "send_user_message needs a JSON object with a `message`.";
        m.pushToolDone("send_user_message", "malformed arguments", 0, msg, false);
        ops.cap_store(m, s, call.id, "send_user_message", msg, arena, budget);
        return 1;
    };
    if (parsed != .object) {
        const msg = "send_user_message needs a JSON object with a `message`.";
        m.pushToolDone("send_user_message", "malformed arguments", 0, msg, false);
        ops.cap_store(m, s, call.id, "send_user_message", msg, arena, budget);
        return 1;
    }

    const msg = usermessage_mod.parse(arena, parsed.object) catch |err| {
        const text = tools_mod.describeError(arena, err, "send_user_message", call.args_json);
        m.pushToolDone("send_user_message", "invalid message", 0, text, false);
        ops.cap_store(m, s, call.id, "send_user_message", text, arena, budget);
        return 1;
    };

    // Every attachment path must exist BEFORE anything is rendered.
    if (usermessage_mod.missingAttachment(ops.io, msg)) |bad| {
        const text = usermessage_mod.missingAttachmentText(arena, bad) catch "an attachment path does not exist.";
        m.pushToolDone("send_user_message", "attachment not found", 0, text, false);
        ops.cap_store(m, s, call.id, "send_user_message", text, arena, budget);
        return 1;
    }

    // Attachments: images go to the wire on the next request; diff/log paths
    // are named in a note appended to the message text (their content stays
    // readable via `read`). A missing path was already refused above.
    var note: std.ArrayList(u8) = .empty;
    for (msg.attachments) |att| {
        note.appendSlice(arena, "\n\n[attachment: ") catch {};
        note.appendSlice(arena, att.path) catch {};
        note.appendSlice(arena, "]") catch {};
    }
    const full = if (note.items.len > 0)
        std.fmt.allocPrint(arena, "{s}{s}", .{ msg.text, note.items }) catch msg.text
    else
        msg.text;

    // The durable, user-facing answer: an assistant paragraph, not a log line.
    m.pushKind(.assistant, full);
    s.appendAssistant(full, null) catch {};

    if (usermessage_mod.routesToNotification(msg.status)) {
        // Toasts are short and plain; the full markdown message is in the
        // transcript above. Keep the toast to the first line.
        var short = msg.text;
        if (std.mem.indexOfScalar(u8, short, '\n')) |nl| short = short[0..nl];
        if (short.len > 140) short = short[0..140];
        m.pushNotification(short);
    }

    const ack = std.fmt.allocPrint(arena, "message delivered to the user ({s})", .{msg.status.name()}) catch "message delivered";
    // No screen line for the ack: the assistant paragraph above IS the
    // delivery. A `⎿ delivered · 0ms` under it read as machine output glued
    // to the model's words (and to the user's next prompt). The ack still
    // goes to the session, where the wire needs a result for this call.
    ops.cap_store(m, s, call.id, "send_user_message", ack, arena, budget);
    return 1;
}

fn schedReply(m: *tui.Model, s: *session_mod.Session, call: Call, arena: std.mem.Allocator, budget: *ResultBudget, text: []const u8, summary: []const u8, ops: Ops) usize {
    m.pushToolDone("schedule", summary, 0, text, null);
    ops.cap_store(m, s, call.id, "schedule", text, arena, budget);
    return 1;
}

/// Persist the schedule sidecar next to the session (best-effort: a failed
/// write costs schedules on resume, not the turn).
pub fn schedSave(m: *tui.Model, arena: std.mem.Allocator, ops: Ops) void {
    if (!m.io_ready) return;
    const sess = ops.ensure_session(m, m.allocator);
    const sp = sess.path orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = schedule_mod.pathForSession(&buf, sp) catch return;
    const data = m.schedule_store.toJson(arena) catch return;
    std.Io.Dir.cwd().writeFile(m.io, .{ .sub_path = path, .data = data }) catch {};
}

/// Load a schedules sidecar on resume (mirrors taskstore.bind / loadCaps).
pub fn schedLoad(m: *tui.Model, arena: std.mem.Allocator, ops: Ops) void {
    if (!m.io_ready) return;
    const sess = ops.ensure_session(m, m.allocator);
    const sp = sess.path orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = schedule_mod.pathForSession(&buf, sp) catch return;
    const data = std.Io.Dir.cwd().readFileAlloc(m.io, path, arena, .limited(1024 * 1024)) catch return;
    m.schedule_store.fromJson(arena, data);
}

/// Phase 19: `schedule` — add/list/remove recurring prompts stored next to the
/// session. Scheduled prompts arrive as ordinary user messages, so their tool
/// calls go through the same permission gate as typed ones (no special case).
pub fn scheduleCall(m: *tui.Model, s: *session_mod.Session, call: Call, _arena: std.mem.Allocator, budget: *ResultBudget, ops: Ops) usize {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const arena = astate.allocator();
    _ = _arena;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, call.args_json, .{}) catch
        return schedReply(m, s, call, arena, budget, "schedule needs a JSON object with operation=add|list|remove.", "malformed arguments", ops);
    if (parsed != .object) return schedReply(m, s, call, arena, budget, "schedule needs a JSON object.", "malformed arguments", ops);
    const obj = parsed.object;
    const op_v = obj.get("operation") orelse return schedReply(m, s, call, arena, budget, "schedule needs operation=add|list|remove.", "missing operation", ops);
    if (op_v != .string) return schedReply(m, s, call, arena, budget, "operation must be a string.", "bad operation", ops);

    if (std.mem.eql(u8, op_v.string, "add")) {
        const cron_v = obj.get("cron") orelse return schedReply(m, s, call, arena, budget, "add needs a 5-field cron expression.", "missing cron", ops);
        const prompt_v = obj.get("prompt") orelse return schedReply(m, s, call, arena, budget, "add needs a prompt.", "missing prompt", ops);
        if (cron_v != .string or prompt_v != .string) return schedReply(m, s, call, arena, budget, "cron and prompt must be strings.", "bad arguments", ops);
        const once = if (obj.get("once")) |v| (v == .bool and v.bool) else false;
        var id_buf: [32]u8 = undefined;
        const id = std.mem.print(&id_buf, "s{d}", .{m.schedule_store.len + 1}) catch "s1";
        m.schedule_store.add(id, cron_v.string, prompt_v.string, once) catch |err| {
            const text = tools_mod.describeError(arena, err, "schedule", call.args_json);
            return schedReply(m, s, call, arena, budget, text, "add refused", ops);
        };
        schedSave(m, arena, ops);
        const text = std.fmt.allocPrint(arena, "schedule '{s}' added: {s} → {s}{s}.", .{
            id, cron_v.string, prompt_v.string, if (once) " (once)" else "",
        }) catch "schedule added";
        const summary = std.fmt.allocPrint(arena, "added {s} \u{b7} {s}", .{ id, cron_v.string }) catch "added";
        return schedReply(m, s, call, arena, budget, text, summary, ops);
    }

    if (std.mem.eql(u8, op_v.string, "list")) {
        if (m.schedule_store.len == 0) return schedReply(m, s, call, arena, budget, "no schedules for this project.", "list", ops);
        var out: std.ArrayList(u8) = .empty;
        for (m.schedule_store.items[0..m.schedule_store.len], 0..) |sc, i| {
            if (i > 0) out.append(arena, '\n') catch {};
            out.print(arena, "[{s}] {s} → {s}{s}", .{
                sc.id(), sc.expr(), sc.prompt(), if (sc.once) " (once)" else "",
            }) catch {};
        }
        const summary = std.fmt.allocPrint(arena, "{d} schedule{s}", .{ m.schedule_store.len, if (m.schedule_store.len == 1) "" else "s" }) catch "list";
        return schedReply(m, s, call, arena, budget, out.items, summary, ops);
    }

    if (std.mem.eql(u8, op_v.string, "remove")) {
        const id_v = obj.get("id") orelse return schedReply(m, s, call, arena, budget, "remove needs an id (see schedule list).", "missing id", ops);
        if (id_v != .string or !m.schedule_store.remove(id_v.string)) {
            return schedReply(m, s, call, arena, budget, "no schedule with that id.", "not found", ops);
        }
        schedSave(m, arena, ops);
        const text = std.fmt.allocPrint(arena, "schedule '{s}' removed.", .{id_v.string}) catch "removed";
        const summary = std.fmt.allocPrint(arena, "removed {s}", .{id_v.string}) catch "removed";
        return schedReply(m, s, call, arena, budget, text, summary, ops);
    }

    return schedReply(m, s, call, arena, budget, "unknown operation — use add, list or remove.", "bad operation", ops);
}

fn testEnsure(m: *tui.Model, _: std.mem.Allocator) *session_mod.Session {
    return m.session.?;
}
fn noStore(_: *tui.Model, _: *session_mod.Session, _: []const u8, _: []const u8, _: []const u8, _: std.mem.Allocator, _: *ResultBudget) void {}

test "scheduleCall: add then list keeps the recurring prompt in the store" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    m.session = &s;

    const ops = Ops{ .io = std.testing.io, .ensure_session = testEnsure, .cap_store = noStore };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var budget: ResultBudget = .{};

    const add = Call{ .id = "c1", .name = "schedule", .args_json = "{\"operation\":\"add\",\"cron\":\"0 9 * * *\",\"prompt\":\"check the build\"}" };
    try std.testing.expectEqual(@as(usize, 1), scheduleCall(&m, &s, add, arena_state.allocator(), &budget, ops));
    try std.testing.expectEqual(@as(usize, 1), m.schedule_store.len);
    const list = Call{ .id = "c2", .name = "schedule", .args_json = "{\"operation\":\"list\"}" };
    try std.testing.expectEqual(@as(usize, 1), scheduleCall(&m, &s, list, arena_state.allocator(), &budget, ops));
    try std.testing.expectEqualStrings("check the build", m.schedule_store.items[0].prompt());
}
