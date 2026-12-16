const std = @import("std");
const tui = @import("app").tui;
const resultcap = @import("../lib/resultcap.zig");

pub const TurnCtx = struct {
    m: *tui.Model,
    /// Assistant text of this turn (dumped into the session at the end).
    text: std.ArrayList(u8) = .empty,
    /// Reasoning lives ONLY here and in the TUI. It is never appended to
    /// `text`, so it cannot enter the wire message or the cache prefix twice.
    reasoning: std.ArrayList(u8) = .empty,
    /// When the first reasoning delta arrived (ns); 0 = none yet. The
    /// thinking block's duration is measured from here, not guessed from
    /// the turn clock.
    reasoning_first_ns: i128 = 0,
    /// Tool calls requested in this turn.
    calls: std.ArrayList(Call) = .empty,
    /// Pre-executions started during the stream, in arrival order.
    pre: std.ArrayList(*PreResult) = .empty,
    /// A write (or a call whose write-ness cannot be ruled out) has been
    /// seen in this assistant message. Once set, stream-time pre-execution
    /// stops: a read racing ahead of the write it follows would return
    /// stale content, and the serial order is the only correct one.
    seen_write: bool = false,
    /// A tool in flight: its header is already painted and the line has to be
    /// closed.
    tool_open: bool = false,
    /// Stream chars, for the tok/s.
    chars: usize = 0,
    /// Moment of the first token (ns). 0 = nothing has arrived yet.
    stream_start_ns: i128 = 0,
    /// Rolling window for the LIVE tok/s.
    tps_win_ns: i128 = 0,
    tps_win_chars: usize = 0,
    /// Finish reason of the request.
    finish: [32]u8 = undefined,
    finish_len: usize = 0,

    pub const Call = struct {
        id: []const u8,
        name: []const u8,
        args_json: []const u8,
    };

    /// One tool call already executing during the stream. Allocated
    /// individually (never in the list's buffer) because the worker thread
    /// writes `text`/`ms`/`err` while the stream thread may still append
    /// more results — a reallocation would move the struct under it.
    pub const PreResult = struct {
        id: []const u8,
        thread: ?std.Thread = null,
        joined: bool = false,
        /// gpa-owned once the thread finishes; ownership transfers to the
        /// taker in `takePre`, after which this is empty again.
        text: []u8 = &.{},
        ms: u64 = 0,
        err: bool = false,
    };

    pub const Taken = struct {
        text: []u8,
        ms: u64,
        err: bool,
    };

    /// Joins the pre-execution for `id` and takes its result. Null when no
    /// pre-execution ran (or its spawn failed): the caller executes as
    /// usual, in order. Joining here is the synchronization point — after
    /// this returns, the thread's writes are visible and its field writes
    /// are finished for good.
    pub fn takePre(self: *TurnCtx, id: []const u8) ?Taken {
        for (self.pre.items) |pre| {
            if (!std.mem.eql(u8, pre.id, id)) continue;
            const th = pre.thread orelse return null;
            if (!pre.joined) {
                th.join();
                pre.joined = true;
            }
            const taken: Taken = .{ .text = pre.text, .ms = pre.ms, .err = pre.err };
            pre.text = &.{};
            return taken;
        }
        return null;
    }

    /// Joins and frees every pre-execution. Shared by `deinit` (cancelled
    /// turns) and `discardAttempt` (a failed stream attempt whose calls
    /// must never be reused by the retry).
    fn joinAndFreePre(self: *TurnCtx, gpa: std.mem.Allocator) void {
        for (self.pre.items) |pre| {
            if (pre.thread) |th| {
                if (!pre.joined) th.join();
            }
            if (pre.text.len > 0) gpa.free(pre.text);
            gpa.free(pre.id);
            gpa.destroy(pre);
        }
        self.pre.clearRetainingCapacity();
    }

    /// Drops everything the failed stream attempt produced — text,
    /// reasoning, tool calls and their pre-executions — so the retry
    /// starts from an empty slate instead of appending to a half-answer
    /// (which put the failed fragment AND its retry on the wire). The
    /// on-screen half is the Model's job (`discardStream`); both halves
    /// must go, or the wire and the screen tell different stories.
    pub fn discardAttempt(self: *TurnCtx) void {
        const gpa = self.m.allocator;
        self.joinAndFreePre(gpa);
        for (self.calls.items) |c| {
            gpa.free(c.id);
            gpa.free(c.name);
            gpa.free(c.args_json);
        }
        self.calls.clearRetainingCapacity();
        self.seen_write = false;
        self.text.clearRetainingCapacity();
        self.reasoning.clearRetainingCapacity();
        self.reasoning_first_ns = 0;
        self.chars = 0;
        self.finish_len = 0;
        self.m.reason_live_chars.store(0, .seq_cst);
    }

    pub fn deinit(self: *TurnCtx) void {
        const gpa = self.m.allocator;
        // Join anything never taken (cancelled turns): a thread writing
        // into a PreResult whose TurnCtx is being freed is the crash this
        // loop exists to prevent.
        self.joinAndFreePre(gpa);
        self.pre.deinit(gpa);
        for (self.calls.items) |c| {
            gpa.free(c.id);
            gpa.free(c.name);
            gpa.free(c.args_json);
        }
        self.calls.deinit(gpa);
        self.text.deinit(gpa);
        self.reasoning.deinit(gpa);
    }

};

/// Budget for tool results of one assistant message.
pub const ResultBudget = struct {
    used: usize = 0,

    pub fn capFor(self: *const ResultBudget, per_tool: usize) usize {
        const total = resultcap.max_results_per_message_chars;
        const left = if (self.used < total) total - self.used else 0;
        if (per_tool == 0) return left;
        return @min(per_tool, left);
    }

    pub fn charge(self: *ResultBudget, n: usize) void {
        self.used += n;
    }
};

test "takePre: joins the worker, transfers the text once, and misses cleanly" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var t = TurnCtx{ .m = &m };
    defer t.deinit();

    const Job = struct {
        pre: *TurnCtx.PreResult,
        gpa: std.mem.Allocator,
        fn run(j: *@This()) void {
            j.pre.text = j.gpa.dupe(u8, "hello from the thread") catch &.{};
            j.pre.ms = 12;
        }
    };
    const pre = try std.testing.allocator.create(TurnCtx.PreResult);
    pre.* = .{ .id = try std.testing.allocator.dupe(u8, "call-1") };
    try t.pre.append(std.testing.allocator, pre);
    const job = try std.testing.allocator.create(Job);
    job.* = .{ .pre = pre, .gpa = std.testing.allocator };
    pre.thread = try std.Thread.spawn(.{}, Job.run, .{job});

    // Unknown id: nothing taken, nothing joined yet.
    try std.testing.expect(t.takePre("nope") == null);

    const taken = t.takePre("call-1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("hello from the thread", taken.text);
    try std.testing.expectEqual(@as(u64, 12), taken.ms);
    try std.testing.expectEqual(@as(usize, 0), pre.text.len); // transferred
    std.testing.allocator.free(taken.text);
    std.testing.allocator.destroy(job);
    // Second take: already joined, text already moved -> empty but present.
    const again = t.takePre("call-1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), again.text.len);
}

test "discardAttempt: drops text, calls and pre-executions of the failed attempt" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var t = TurnCtx{ .m = &m };
    defer t.deinit();
    const gpa = std.testing.allocator;
    try t.text.appendSlice(gpa, "half an answer");
    try t.calls.append(gpa, .{
        .id = try gpa.dupe(u8, "c1"),
        .name = try gpa.dupe(u8, "read"),
        .args_json = try gpa.dupe(u8, "{}"),
    });
    const pre = try gpa.create(TurnCtx.PreResult);
    pre.* = .{ .id = try gpa.dupe(u8, "c1"), .text = try gpa.dupe(u8, "stale") };
    try t.pre.append(gpa, pre);

    t.discardAttempt();
    try std.testing.expectEqual(@as(usize, 0), t.text.items.len);
    try std.testing.expectEqual(@as(usize, 0), t.calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), t.pre.items.len);
    // Nothing to take from a discarded attempt, even for the same id.
    try std.testing.expect(t.takePre("c1") == null);
}
