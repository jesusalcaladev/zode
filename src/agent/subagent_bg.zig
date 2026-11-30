/// The background-subagent completion queue.
///
/// Extracted from `agent.zig`. A worker publishes a finished report here; the
/// turn thread drains it once at the top of an iteration and injects it as a
/// harness prompt. The mutex protects only the queue, never the model.
const std = @import("std");
const tui = @import("app").tui;
const loop_runtime = @import("loop_runtime.zig");

pub const BgSubagentCompletion = loop_runtime.SubagentDone;

var bg_subagent_mutex: std.atomic.Mutex = .unlocked;
var bg_subagent_next_id: u32 = 1;
var bg_subagent_pending: std.ArrayList(BgSubagentCompletion) = .empty;

pub fn push(m: *tui.Model, id: u32, description: []const u8, report: []const u8) void {
    const gpa = m.allocator;
    while (!bg_subagent_mutex.tryLock()) std.Thread.yield() catch {};
    defer bg_subagent_mutex.unlock();
    const desc_copy = gpa.dupe(u8, description) catch "";
    const rep_copy = gpa.dupe(u8, report) catch "";
    bg_subagent_pending.append(gpa, .{ .id = id, .description = desc_copy, .report = rep_copy }) catch {
        if (desc_copy.len > 0) gpa.free(desc_copy);
        if (rep_copy.len > 0) gpa.free(rep_copy);
    };
}

pub fn allocId() u32 {
    while (!bg_subagent_mutex.tryLock()) std.Thread.yield() catch {};
    defer bg_subagent_mutex.unlock();
    const id = bg_subagent_next_id;
    bg_subagent_next_id +%= 1;
    if (bg_subagent_next_id == 0) bg_subagent_next_id = 1;
    return id;
}

pub fn drain(gpa: std.mem.Allocator) []const BgSubagentCompletion {
    while (!bg_subagent_mutex.tryLock()) std.Thread.yield() catch {};
    defer bg_subagent_mutex.unlock();
    if (bg_subagent_pending.items.len == 0) return &.{};
    const out = gpa.dupe(BgSubagentCompletion, bg_subagent_pending.items) catch return &.{};
    bg_subagent_pending.clearRetainingCapacity();
    return out;
}

pub fn pushSubagentInfo(m: *tui.Model, id: u32, status_word: []const u8, watched: ?[]const u8) void {
    _ = status_word;
    if (watched) |label| {
        var buf: [192]u8 = undefined;
        const note = std.mem.print(&buf, "Listening complete: {s} — subagent finished", .{label}) catch "Listening complete";
        m.pushNotifTone(note, .ok);
        return;
    }
    m.pushInfoFmt("bg subagent {d} finished", .{id});
}

pub fn pushBgTaskInfo(m: *tui.Model, id: u32, status_word: []const u8, watched: ?[]const u8) void {
    if (watched) |label| {
        var buf: [192]u8 = undefined;
        const msg = std.mem.print(&buf, "Listening complete: {s} — {s}", .{ label, status_word }) catch "Listening complete";
        m.pushNotifTone(msg, .ok);
        return;
    }
    m.pushInfoFmt("bg task {d} {s}", .{ id, status_word });
}

/// Releases the queue's own buffer. The app never calls this (module lifetime);
/// a test with the DebugAllocator must, or the list capacity reads as a leak.
pub fn deinitForTest(gpa: std.mem.Allocator) void {
    bg_subagent_pending.deinit(gpa);
    bg_subagent_pending = .empty;
    bg_subagent_next_id = 1;
}

test "background subagent ids are unique and never wrap to zero" {
    const first = allocId();
    const second = allocId();
    try std.testing.expectEqual(first + 1, second);
    try std.testing.expect(second != 0);
}

fn freeDrained(out: []const BgSubagentCompletion) void {
    for (out) |c| {
        if (c.description.len > 0) std.testing.allocator.free(@constCast(c.description));
        if (c.report.len > 0) std.testing.allocator.free(@constCast(c.report));
    }
    if (out.len > 0) std.testing.allocator.free(@constCast(out));
}

test "a published report is drained once and owns its copies" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    defer deinitForTest(std.testing.allocator);
    // Consume anything left by another test before asserting exact counts.
    freeDrained(drain(std.testing.allocator));

    push(&m, 42, "the reviewer", "two medium findings");
    const out = drain(std.testing.allocator);
    defer freeDrained(out);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqual(@as(u32, 42), out[0].id);
    try std.testing.expectEqualStrings("the reviewer", out[0].description);
    try std.testing.expectEqualStrings("two medium findings", out[0].report);
    try std.testing.expectEqual(@as(usize, 0), drain(std.testing.allocator).len);
}
