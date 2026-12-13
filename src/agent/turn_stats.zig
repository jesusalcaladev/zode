/// What happened in one turn: tools, files, lines and duration.
///
/// Extracted from `agent.zig` (facade keeps `agent.TurnStats` as a re-export).
/// The struct owns two lists of gpa-allocated strings, so `reset`/`deinit` carry
/// the double-free history that made them careful: they stay here, next to the
/// state they protect, instead of in a module that merely displays the result.
const std = @import("std");
const tui = @import("app").tui;
const tools_registry = @import("../tools/registry.zig");

/// What happened in the current turn: tools, files, lines, duration.
///
/// Lives as a MODULE GLOBAL (like `CacheStats`) and not inside the `TurnCtx`,
/// because the `TurnCtx` is destroyed in `runOneTurn`'s `defer` exactly when
/// the summary has to be written. The alternative (accumulating in `TurnCtx`
/// and handing it to `chatWorker`) would force returning the struct through the
/// same path that returns the synthesized text.
pub const TurnStats = struct {
    gpa: std.mem.Allocator = undefined,
    iterations: usize = 0,
    tools: usize = 0,
    reads: usize = 0,
    denied: usize = 0,
    /// How many times the model reviewed its own diff this turn.
    ///
    /// It is on the summary line because a turn that ends having reviewed nothing is
    /// worth seeing as a number rather than as an absence: "0 reviews" reads as a fact
    /// and a missing line reads as something nobody looked for.
    reviews: usize = 0,
    /// Questions the harness answered on its own because nobody was going to
    /// answer them (YOLO mode).
    yolo_auto: usize = 0,
    /// The questions that were LEFT OPEN (YOLO mode, nothing to take).
    ///
    /// They are kept because the summary has to name them: a question nobody
    /// was asked and nobody mentions is a question that is lost, and the user
    /// is the only one who can answer it.
    yolo_open: std.ArrayList([]const u8) = .empty,
    /// Files touched, in order of appearance, without repeats.
    files: std.ArrayList([]const u8) = .empty,
    lines_added: usize = 0,
    lines_removed: usize = 0,
    t0_ns: i128 = 0,
    /// USD this turn actually spent, summed per request from the model's
    /// published price. Stays 0 when no price is published (`cost_known`
    /// false): an unknown price must never read as a measured spend, and the
    /// loop's USD ceiling keys off this staying 0.
    cost_usd: f64 = 0,
    cost_known: bool = false,

    /// Starts counting a turn. Frees the previous one.
    ///
    /// CAREFUL with the order: `deinit` uses `self.gpa` (the one from the
    /// PREVIOUS turn), so you must free before overwriting the allocator. With
    /// the struct initialized to `.{}` (`gpa` undefined) that would be a `free`
    /// with garbage.
    pub fn reset(self: *TurnStats, gpa: std.mem.Allocator, t0_ns: i128) void {
        self.deinit();
        self.* = .{ .gpa = gpa, .t0_ns = t0_ns };
    }

    pub fn deinit(self: *TurnStats) void {
        // `capacity == 0` = list with no memory of its own: there is nothing
        // to free and `gpa` may be uninitialized. Each list is checked on its
        // OWN: one early return for the files used to skip the open questions,
        // and they leaked.
        if (self.files.capacity > 0) {
            for (self.files.items) |f| self.gpa.free(f);
            self.files.deinit(self.gpa);
        }
        if (self.yolo_open.capacity > 0) {
            for (self.yolo_open.items) |q| self.gpa.free(q);
            self.yolo_open.deinit(self.gpa);
        }
        // FORGET BOTH LISTS, and this is the half that was missing.
        //
        // `chatWorker` calls `reset()` at the start of every turn and
        // `deinit()` in a `defer` at the end, so the sequence for the SECOND
        // turn is deinit (turn 1) → reset → deinit AGAIN. Without these two
        // lines the second `deinit` still saw `capacity > 0` over freed memory
        // and freed the same pointers again — a double free that showed up as
        // a general protection exception at `self.gpa.free(f)` in a WORKER
        // thread, which is exactly the shape of the open crash this repo has
        // been hunting: silent in ReleaseSmall, immediate in a debug build.
        //
        // Reproduced (2026-10-23) with two turns in one session, the second
        // one after a turn that had written a file: `tools/stress_tui.py`.
        // Only turns that TOUCHED a file (or asked a question) have a non-empty
        // list, which is why it looked random instead of every second turn.
        self.files = .empty;
        self.yolo_open = .empty;
    }

    /// Records a question that nobody answered and nobody will.
    pub fn noteYoloOpen(self: *TurnStats, question: []const u8) void {
        const copy = self.gpa.dupe(u8, question) catch return;
        self.yolo_open.append(self.gpa, copy) catch {
            self.gpa.free(copy);
            return;
        };
    }

    /// Records a touched file with its diff. If it was already there, it only adds
    /// the line counts: writing the same file twice in a turn is one line, not
    /// two files.
    pub fn noteDiff(self: *TurnStats, path: []const u8, counts: tui.DiffCounts) void {
        if (counts.added == 0 and counts.removed == 0) return;
        for (self.files.items) |f| {
            if (std.mem.eql(u8, f, path)) {
                self.lines_added += counts.added;
                self.lines_removed += counts.removed;
                return;
            }
        }
        const copy = self.gpa.dupe(u8, path) catch return;
        self.files.append(self.gpa, copy) catch {
            self.gpa.free(copy);
            return;
        };
        self.lines_added += counts.added;
        self.lines_removed += counts.removed;
    }

    pub fn noteTool(self: *TurnStats) void {
        self.tools += 1;
    }

    pub fn noteRead(self: *TurnStats) void {
        self.reads += 1;
    }

    pub fn isReadOnlyTool(name: []const u8) bool {
        const d = tools_registry.find(name) orelse return false;
        return d.read_only;
    }

    pub fn noteDenied(self: *TurnStats) void {
        self.denied += 1;
    }

    /// Milliseconds the turn has been running (0 if there is no clock).
    pub fn elapsedMs(self: *const TurnStats, now_ns: i128) u64 {
        if (self.t0_ns == 0) return 0;
        return @intCast(@max(0, now_ns - self.t0_ns) / std.time.ns_per_ms);
    }

    /// `⏺ Done · 3 tools · 2 files changed · 12.4s · ~18k tokens (62% cached)`
    ///
    /// Returns memory from the allocator it is given (a copy of `gpa`), not
    /// internal pointers: the `files` belong to the turn and may be freed.
    ///
    /// Writes into `buf` (the caller's) and returns a slice of it: no
    /// allocations, because this line is composed once per turn but the caller
    /// puts it into the history, which already copies.
    pub fn summaryLine(
        self: *const TurnStats,
        buf: []u8,
        ms: u64,
        tokens_used: i64,
        cache_pct: u8,
    ) ![]const u8 {
        var w: std.Io.Writer = .fixed(buf);
        try w.writeAll("\u{23ba} Done \u{b7} ");
        try w.print("{d} tool{s}", .{ self.tools, if (self.tools == 1) "" else "s" });
        if (self.denied > 0) try w.print(" \u{b7} {d} denied", .{self.denied});
        if (self.yolo_auto > 0) {
            try w.print(" \u{b7} {d} question{s} answered for you", .{
                self.yolo_auto,
                if (self.yolo_auto == 1) "" else "s",
            });
        }
        if (self.yolo_open.items.len > 0) {
            try w.print(" \u{b7} {d} question{s} still OPEN", .{
                self.yolo_open.items.len,
                if (self.yolo_open.items.len == 1) "" else "s",
            });
        }
        if (self.files.items.len > 0) {
            try w.print(" \u{b7} {d} file{s} changed", .{
                self.files.items.len,
                if (self.files.items.len == 1) "" else "s",
            });
            if (self.lines_added > 0 or self.lines_removed > 0) {
                try w.print(" (+{d} \u{2212}{d})", .{ self.lines_added, self.lines_removed });
            }
        }
        try w.print(" \u{b7} {d}.{d}s", .{ ms / 1000, (ms % 1000) / 100 });
        if (tokens_used > 0) {
            try w.print(" \u{b7} ~{d}k tokens", .{@divTrunc(tokens_used + 500, 1000)});
            if (cache_pct > 0) try w.print(" ({d}% cached)", .{cache_pct});
        }
        return w.buffered();
    }

    /// Second line: `src/agent.zig · src/tui.zig` (the files touched).
    ///
    /// The files go alone: the summary already says how many tools ran, and
    /// what is useful here is the WHAT, not the tool. When there are many,
    /// the list is capped so one turn does not dump a wall of paths.
    pub fn detailLine(self: *const TurnStats, buf: []u8) ![]const u8 {
        var w: std.Io.Writer = .fixed(buf);
        const max_show: usize = 3;
        const shown = @min(self.files.items.len, max_show);
        var first = true;
        for (self.files.items[0..shown]) |f| {
            if (!first) try w.writeAll(" \u{b7} ");
            first = false;
            var pbuf: [160]u8 = undefined;
            const shown_path = if (f.len > 48) blk: {
                const prefix = "\u{2026}/";
                if (48 <= prefix.len + 1) break :blk f;
                const keep = 48 - prefix.len;
                var cut = if (f.len > keep) f.len - keep else 0;
                if (std.mem.indexOfScalarPos(u8, f, cut, '/')) |s| {
                    if (f.len - (s + 1) <= keep) cut = s + 1;
                }
                const tail = f[cut..];
                @memcpy(pbuf[0..prefix.len], prefix);
                @memcpy(pbuf[prefix.len..][0..tail.len], tail);
                break :blk pbuf[0 .. prefix.len + tail.len];
            } else f;
            try w.writeAll(shown_path);
        }
        if (self.files.items.len > shown) {
            if (!first) try w.writeAll(" \u{b7} ");
            try w.print("+{d} more", .{self.files.items.len - shown});
        }
        return w.buffered();
    }

    /// The questions that are still open, one per line.
    ///
    /// They are the user's to answer, and the summary says there are some: a
    /// number ("1 question still OPEN") says that something needs a human,
    /// and the TEXT of the question is what lets them answer it.
    pub fn yoloOpenLine(self: *const TurnStats, buf: []u8) ![]const u8 {
        if (self.yolo_open.items.len == 0) return "";
        var w: std.Io.Writer = .fixed(buf);
        try w.writeAll("still open (nobody was asked): ");
        const q = self.yolo_open.items[0];
        try w.writeAll(if (q.len > 120) q[0..120] else q);
        if (self.yolo_open.items.len > 1) {
            try w.print(" (+{d} more)", .{self.yolo_open.items.len - 1});
        }
        return w.buffered();
    }
};

test "TurnStats: a file touched twice counts as one" {
    var s = TurnStats{};
    var backing: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    const g = fba.allocator();
    s.reset(g, 0);
    s.noteDiff("a.zig", .{ .added = 3, .removed = 1 });
    s.noteDiff("a.zig", .{ .added = 2, .removed = 0 });
    s.noteDiff("b.zig", .{ .added = 5, .removed = 5 });
    s.noteTool();
    try std.testing.expectEqual(@as(usize, 2), s.files.items.len);
    try std.testing.expectEqual(@as(usize, 10), s.lines_added);
    try std.testing.expectEqual(@as(usize, 6), s.lines_removed);
    s.deinit();
}

test "TurnStats: the summary reports tools, files and lines" {
    var s = TurnStats{};
    var backing: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    const g = fba.allocator();
    s.reset(g, 0);
    s.noteTool();
    s.noteTool();
    s.noteTool();
    s.noteDiff("src/tui.zig", .{ .added = 12, .removed = 3 });
    var line_buf: [256]u8 = undefined;
    const line = try s.summaryLine(&line_buf, 12_400, 18_000, 62);
    try std.testing.expect(std.mem.indexOf(u8, line, "3 tools") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "1 file changed") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "+12 \u{2212}3") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "12.4s") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "18k tokens") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "62% cached") != null);
    var detail_buf: [128]u8 = undefined;
    const detail = try s.detailLine(&detail_buf);
    try std.testing.expectEqualStrings("src/tui.zig", detail);
    s.deinit();
}

test "TurnStats: a 0-line diff invents no files" {
    var s = TurnStats{};
    var backing: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    const g = fba.allocator();
    s.reset(g, 0);
    s.noteDiff("nada.zig", .{});
    try std.testing.expectEqual(@as(usize, 0), s.files.items.len);
    s.deinit();
}

test "TurnStats: detailLine caps a long file list" {
    var s = TurnStats{};
    var backing: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    const g = fba.allocator();
    s.reset(g, 0);
    s.noteDiff("a.zig", .{ .added = 1, .removed = 0 });
    s.noteDiff("b.zig", .{ .added = 1, .removed = 0 });
    s.noteDiff("c.zig", .{ .added = 1, .removed = 0 });
    s.noteDiff("d.zig", .{ .added = 1, .removed = 0 });
    var detail_buf: [256]u8 = undefined;
    const detail = try s.detailLine(&detail_buf);
    try std.testing.expect(std.mem.indexOf(u8, detail, "a.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "c.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "+1 more") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "d.zig") == null);
    s.deinit();
}
