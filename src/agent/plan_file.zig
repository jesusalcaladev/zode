/// `.zode/plans/<session>.md` is the source of truth for the visible plan;
/// these helpers sync it with the Model and attach it to the turn's context.
///
/// Extracted from `agent.zig`. IO, the active session and the mtime cache are
/// passed through `Ctx` rather than read from agent globals.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const plan_mod = @import("../lib/plan.zig");

pub const Ctx = struct {
    io: std.Io,
    session: *?*session_mod.Session,
    plan_mtime: *i96,
    plan_mtime_live: *bool,
};

pub fn planFilePath(alloc: std.mem.Allocator, ctx: Ctx) []const u8 {
    const id: []const u8 = if (ctx.session.*) |s| s.id[0..] else "current";
    return std.fmt.allocPrint(alloc, ".zode/plans/{s}.md", .{id}) catch ".zode/plans/current.md";
}

// ── plan file sync: .zode/plans/<id>.md is the source of truth ────────────
// The [Plan] user message is only the view (cacheable after the prefix);
// the file survives /clear, --resume and manual edits. Load happens on
// entering Build and at loop checkpoints; write on every attach.

pub fn planFileStatMtime(m: *tui.Model, ctx: Ctx) i96 {
    if (!m.io_ready) return 0;
    var path_buf: [512]u8 = undefined;
    const path = if (ctx.session.*) |s|
        std.mem.print(&path_buf, ".zode/plans/{s}.md", .{s.id[0..]}) catch ".zode/plans/current.md"
    else
        ".zode/plans/current.md";
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return 0;
    return st.mtime.nanoseconds;
}

pub fn loadPlanFileIfChanged(m: *tui.Model, ctx: Ctx) void {
    if (!m.io_ready) return;
    const mt = planFileStatMtime(m, ctx);
    if (ctx.plan_mtime_live.* and mt <= ctx.plan_mtime.*) return;
    if (mt == 0) return;
    loadPlanFile(m, ctx);
    ctx.plan_mtime.* = mt;
    ctx.plan_mtime_live.* = true;
}

pub fn writePlanFile(m: *tui.Model, ctx: Ctx) void {
    if (!m.io_ready) return;
    const plan = m.planCopy();
    if (plan.isEmpty()) return;
    var path_buf: [512]u8 = undefined;
    const path = if (ctx.session.*) |s|
        std.mem.print(&path_buf, ".zode/plans/{s}.md", .{s.id[0..]}) catch ".zode/plans/current.md"
    else
        ".zode/plans/current.md";
    var arena_state = std.heap.ArenaAllocator.init(m.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dir = std.fs.path.dirname(path) orelse return;
    std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch return;
    var f = std.Io.Dir.cwd().createFile(ctx.io, path, .{ .truncate = true }) catch return;
    defer f.close(ctx.io);
    var bw: [8192]u8 = undefined;
    var fw = f.writer(ctx.io, &bw);
    const w = &fw.interface;
    const id = if (ctx.session.*) |s| s.id[0..] else "current";
    w.print("# Plan {s}\n\n", .{id}) catch return;
    if (plan.objectiveOf().len > 0) w.print("## Objective\n{s}\n\n", .{plan.objectiveOf()}) catch return;
    if (plan.approachOf().len > 0) w.print("## Approach\n{s}\n\n", .{plan.approachOf()}) catch return;
    if (plan.guardrailsOf().len > 0) w.print("## Guardrails\n{s}\n\n", .{plan.guardrailsOf()}) catch return;
    w.print("## Steps ({d}/{d} done)\n\n", .{ plan.doneCount(), plan.len }) catch return;
    for (plan.items[0..plan.len]) |it| {
        const mark = switch (it.status) {
            .done => "x",
            .pending => " ",
            .in_progress => " ",
        };
        w.print("- [{s}] {s} ({s})\n", .{ mark, it.textOf(), @tagName(it.status) }) catch return;
        if (it.howOf().len > 0) w.print("  - how: {s}\n", .{it.howOf()}) catch return;
        if (it.verifyOf().len > 0) w.print("  - verify: {s}\n", .{it.verifyOf()}) catch return;
    }
    fw.interface.flush() catch {};
    _ = a;
}

pub fn loadPlanFile(m: *tui.Model, ctx: Ctx) void {
    if (!m.io_ready) return;
    var path_buf: [512]u8 = undefined;
    const path = if (ctx.session.*) |s|
        std.mem.print(&path_buf, ".zode/plans/{s}.md", .{s.id[0..]}) catch ".zode/plans/current.md"
    else
        ".zode/plans/current.md";
    var arena_state = std.heap.ArenaAllocator.init(m.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .limited(64 * 1024)) catch return;

    var plan = plan_mod.Plan.init();
    var section: enum { none, objective, approach, guardrails, steps } = .none;
    var obj_buf: [plan_mod.objective_max]u8 = undefined;
    var obj_len: usize = 0;
    var app_buf: [plan_mod.approach_max]u8 = undefined;
    var app_len: usize = 0;
    var grd_buf: [plan_mod.guardrails_max]u8 = undefined;
    var grd_len: usize = 0;
    var last_item: ?u8 = null;

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const raw = std.mem.trimEnd(u8, line, "\r");
        const t = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, t, "## Objective")) {
            section = .objective;
            continue;
        }
        if (std.mem.eql(u8, t, "## Approach")) {
            section = .approach;
            continue;
        }
        if (std.mem.eql(u8, t, "## Guardrails")) {
            section = .guardrails;
            continue;
        }
        if (std.mem.startsWith(u8, t, "## Steps")) {
            section = .steps;
            continue;
        }
        if (std.mem.startsWith(u8, t, "# ")) continue;

        if (std.mem.startsWith(u8, t, "- [")) {
            if (plan.len >= plan_mod.max_items) {
                last_item = null;
                continue;
            }
            const close = std.mem.indexOf(u8, t, "] ") orelse continue;
            const rest = t[close + 2 ..];
            var text_end = rest.len;
            var status: plan_mod.Status = .pending;
            if (std.mem.lastIndexOf(u8, rest, " (")) |p| {
                const tail = rest[p + 2 ..];
                if (tail.len > 0 and tail[tail.len - 1] == ')') {
                    const inside = tail[0 .. tail.len - 1];
                    status = plan_mod.Status.parse(inside) orelse .pending;
                }
                text_end = p;
            }
            const text = std.mem.trim(u8, rest[0..text_end], " \t");
            if (text.len == 0) continue;
            var it = plan_mod.Item{ .status = status };
            const cp = @min(text.len, plan_mod.text_max);
            @memcpy(it.text[0..cp], text[0..cp]);
            it.len = @intCast(cp);
            plan.items[plan.len] = it;
            last_item = plan.len;
            plan.len += 1;
            section = .steps;
            continue;
        }

        if (section == .steps and last_item != null and std.mem.startsWith(u8, raw, "  - ")) {
            const sub = raw[4..];
            if (std.mem.startsWith(u8, sub, "how: ")) {
                const v = sub["how: ".len..];
                const cp = @min(v.len, plan_mod.how_max);
                @memcpy(plan.items[last_item.?].how[0..cp], v[0..cp]);
                plan.items[last_item.?].how_len = @intCast(cp);
            } else if (std.mem.startsWith(u8, sub, "verify: ")) {
                const v = sub["verify: ".len..];
                const cp = @min(v.len, plan_mod.verify_max);
                @memcpy(plan.items[last_item.?].verify[0..cp], v[0..cp]);
                plan.items[last_item.?].verify_len = @intCast(cp);
            }
            continue;
        }

        if (t.len == 0) continue;
        switch (section) {
            .objective => appendPlanText(&obj_buf, &obj_len, t, ctx),
            .approach => appendPlanText(&app_buf, &app_len, t, ctx),
            .guardrails => appendPlanText(&grd_buf, &grd_len, t, ctx),
            else => {},
        }
    }
    if (plan.len == 0) return;
    _ = plan.setBrief(.{
        .objective = obj_buf[0..obj_len],
        .approach = app_buf[0..app_len],
        .guardrails = grd_buf[0..grd_len],
    });
    m.replacePlan(plan);
}

pub fn appendPlanText(buf: []u8, len: *usize, text: []const u8, ctx: Ctx) void {
    _ = ctx;
    if (len.* >= buf.len) return;
    if (len.* > 0 and len.* < buf.len) {
        buf[len.*] = '\n';
        len.* += 1;
    }
    const avail = buf.len - len.*;
    const cp = @min(text.len, avail);
    @memcpy(buf[len.*..][0..cp], text[0..cp]);
    len.* += cp;
}

pub fn syncPlanFile(m: *tui.Model, ctx: Ctx) void {
    writePlanFile(m, ctx);
}

pub fn attachPlanContext(m: *tui.Model, s: *session_mod.Session, ctx: Ctx) void {
    const plan = m.planCopy();
    if (plan.isEmpty()) return;
    writePlanFile(m, ctx);
    // `details` allocates (a Writer over an arena); one arena per turn, because
    // the text is copied into the session right after.
    var arena_state = std.heap.ArenaAllocator.init(m.allocator);
    defer arena_state.deinit();
    const details = plan.details(arena_state.allocator());
    const text = std.fmt.allocPrint(
        s.allocator,
        "[Plan] The todo list on screen right now. Act on it when the user asks for it, and keep the steps in order.\n{s}",
        .{details},
    ) catch return;
    defer s.allocator.free(text); // `append` COPIES it.

    // Already in context? Compare against the LAST plan message: the same list
    // twice is tokens for nothing, and a new one only when a step changed.
    var i = s.messages.items.len;
    while (i > 0) {
        i -= 1;
        const msg = s.messages.items[i];
        if (msg.role != .user or !std.mem.startsWith(u8, msg.content, "[Plan]")) continue;
        if (std.mem.eql(u8, msg.content, text)) return;
        break;
    }
    s.append(.user, text) catch {};
}

/// Puts the verified facts into the conversation when they changed, for the
/// same reason `[Plan]` exists: the tool results that proved them are
/// exactly what tier-1 compaction elides, and a resumed session may not carry
/// them at all. Attached only when it changed, so the cost is one short
/// message per new or invalidated fact and not one per turn.
pub fn attachFactsContext(m: *tui.Model, s: *session_mod.Session, ctx: Ctx) void {
    _ = ctx;
    const facts = m.factsCopy();
    if (facts.isEmpty()) return;
    var arena_state = std.heap.ArenaAllocator.init(m.allocator);
    defer arena_state.deinit();
    const text = facts.render(arena_state.allocator()) orelse return;
    var i = s.messages.items.len;
    while (i > 0) {
        i -= 1;
        const msg = s.messages.items[i];
        if (msg.role != .user or !std.mem.startsWith(u8, msg.content, "[Facts]")) continue;
        if (std.mem.eql(u8, msg.content, text)) return;
        break;
    }
    s.append(.user, text) catch {};
}



test "appendPlanText: joins sections with newlines and respects the cap" {
    var buf: [16]u8 = undefined;
    var len: usize = 0;
    appendPlanText(&buf, &len, "one", .{
        .io = std.testing.io,
        .session = undefined,
        .plan_mtime = undefined,
        .plan_mtime_live = undefined,
    });
    appendPlanText(&buf, &len, "two", .{
        .io = std.testing.io,
        .session = undefined,
        .plan_mtime = undefined,
        .plan_mtime_live = undefined,
    });
    try std.testing.expectEqualStrings("one\ntwo", buf[0..len]);
}
