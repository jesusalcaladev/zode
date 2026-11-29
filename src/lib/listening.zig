//! Explicit "listening" state: tasks the agent decided to wait for.
//!
//! Background jobs already announce their own completion, but a listener is
//! a DECISION: "I am waiting for this test run / subagent, tell me when it is
//! done and then continue". Keeping the decision as structured state means the
//! TUI can show it and the completion hook can resolve it without parsing the
//! model's prose.

const std = @import("std");

pub const Kind = enum {
    /// `bgproc` job id (`bash` with run_in_background, `check`).
    background,
    /// Subagent / team task id.
    subagent,

    pub fn word(self: Kind) []const u8 {
        return switch (self) {
            .background => "task",
            .subagent => "subagent",
        };
    }
};

pub const Watch = struct {
    id: u32,
    kind: Kind,
    label: [128]u8 = @splat(0),
    label_len: usize = 0,
    started_ms: u64 = 0,

    pub fn labelOf(self: *const Watch) []const u8 {
        return self.label[0..self.label_len];
    }
};

pub const max_watches = 32;

pub const Registry = struct {
    items: std.ArrayList(Watch) = .empty,

    pub fn deinit(self: *Registry, gpa: std.mem.Allocator) void {
        self.items.deinit(gpa);
    }

    pub fn count(self: *const Registry) usize {
        return self.items.items.len;
    }

    pub fn find(self: *const Registry, kind: Kind, id: u32) ?*const Watch {
        for (self.items.items) |*w| {
            if (w.kind == kind and w.id == id) return w;
        }
        return null;
    }

    /// Add or refresh a watch. Re-listening on the same task is idempotent:
    /// one completion, one notification, never two.
    pub fn add(
        self: *Registry,
        gpa: std.mem.Allocator,
        kind: Kind,
        id: u32,
        label: []const u8,
        now_ms: u64,
    ) !void {
        for (self.items.items) |*w| {
            if (w.kind == kind and w.id == id) {
                const n = @min(label.len, w.label.len);
                @memcpy(w.label[0..n], label[0..n]);
                w.label_len = n;
                return;
            }
        }
        if (self.items.items.len >= max_watches) return error.TooManyWatches;
        var w = Watch{ .id = id, .kind = kind, .started_ms = now_ms };
        const n = @min(label.len, w.label.len);
        @memcpy(w.label[0..n], label[0..n]);
        w.label_len = n;
        try self.items.append(gpa, w);
    }

    /// Removes the watch and returns its label. Used by the completion hook.
    pub fn take(self: *Registry, gpa: std.mem.Allocator, kind: Kind, id: u32) ?[]u8 {
        for (self.items.items, 0..) |w, i| {
            if (w.kind != kind or w.id != id) continue;
            const owned = gpa.dupe(u8, w.labelOf()) catch null;
            _ = self.items.orderedRemove(i);
            return owned;
        }
        return null;
    }

    pub fn clear(self: *Registry, gpa: std.mem.Allocator) void {
        self.items.clearRetainingCapacity();
        _ = gpa;
    }
};

test "listening: adding twice keeps one watch and refreshes its label" {
    var r: Registry = .{};
    defer r.deinit(std.testing.allocator);
    try r.add(std.testing.allocator, .background, 7, "running tests", 100);
    try r.add(std.testing.allocator, .background, 7, "running the full suite", 200);
    try std.testing.expectEqual(@as(usize, 1), r.count());
    try std.testing.expectEqualStrings("running the full suite", r.find(.background, 7).?.labelOf());
}

test "listening: taking a watch returns the label and removes it" {
    var r: Registry = .{};
    defer r.deinit(std.testing.allocator);
    try r.add(std.testing.allocator, .background, 3, "npm install", 0);
    try r.add(std.testing.allocator, .subagent, 9, "reviewer", 0);
    const label = r.take(std.testing.allocator, .background, 3).?;
    defer std.testing.allocator.free(label);
    try std.testing.expectEqualStrings("npm install", label);
    try std.testing.expectEqual(@as(usize, 1), r.count());
    try std.testing.expect(r.find(.background, 3) == null);
    try std.testing.expect(r.find(.subagent, 9) != null);
}

test "listening: kinds do not collide on the same numeric id" {
    var r: Registry = .{};
    defer r.deinit(std.testing.allocator);
    try r.add(std.testing.allocator, .background, 1, "build", 0);
    try r.add(std.testing.allocator, .subagent, 1, "explorer", 0);
    try std.testing.expectEqual(@as(usize, 2), r.count());
}
