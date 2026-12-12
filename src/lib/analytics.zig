//! Internal analytics: events in, counters out. Local by default, injectable
//! by design.
//!
//! The shape is borrowed from boltdocs-plus's counter model: events are
//! aggregated into bounded counters (one row per day × kind × name), so a
//! million tool calls are a handful of rows, and the panel reads counters —
//! never a raw event firehose. What leaves the machine is nothing: the
//! default sink is null, `memory` keeps a ring for `/bench`, and `jsonl`
//! appends one line per event to a local file the user owns.
//!
//! Injection is a vtable (`Sink`), the same seam the MCP and LSP clients
//! use: callers record through `record` and never know which sink answers.
//! A future HTTP/MCP sink is a third implementation, not a refactor.

const std = @import("std");
const builtin = @import("builtin");

pub const Kind = enum { turn, tool, provider, review, watch, preview };

pub fn kindName(k: Kind) []const u8 {
    return @tagName(k);
}

pub const Event = struct {
    kind: Kind,
    /// Static label (a tool name, a category word). Never user text, never
    /// a key: the sink stores/compares it verbatim, so callers pass literals.
    name: []const u8 = "",
    /// Milliseconds, tokens or a count, depending on the kind.
    value: u64 = 0,
    /// Epoch seconds; 0 means "stamp it at record time".
    at_s: i64 = 0,
};

pub const Sink = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        record: *const fn (ctx: *anyopaque, ev: Event) void,
        /// Total events of a kind (counters, not the ring length).
        countOf: *const fn (ctx: *anyopaque, kind: Kind) u64,
        name: *const fn (ctx: *anyopaque) []const u8,
    };

    pub fn record(self: Sink, ev: Event) void {
        self.vtable.record(self.ctx, ev);
    }

    pub fn countOf(self: Sink, kind: Kind) u64 {
        return self.vtable.countOf(self.ctx, kind);
    }
};

/// The null sink: recording is a no-op and counts stay zero. This is the
/// default, because analytics nobody asked for is surveillance by default.
pub const NullSink = struct {
    pub fn sink(self: *NullSink) Sink {
        return .{ .ctx = self, .vtable = &vtable };
    }
    const vtable: Sink.VTable = .{
        .record = rec,
        .countOf = cnt,
        .name = name,
    };
    fn rec(_: *anyopaque, _: Event) void {}
    fn cnt(_: *anyopaque, _: Kind) u64 {
        return 0;
    }
    fn name(_: *anyopaque) []const u8 {
        return "off";
    }
};

/// One counter row: day × kind × name. Bounded by content, not traffic.
pub const Counter = struct {
    day: i64,
    kind: Kind,
    name: []const u8,
    count: u64 = 0,
    total_value: u64 = 0,
};

pub const max_counters = 512;
pub const ring_size = 1024;

/// The memory sink: counters plus a fixed ring of recent events for `/bench`.
/// Names are compared by content and NOT copied: callers pass literals, and
/// a heap copy per event would allocate on the hot path.
pub const MemorySink = struct {
    counters: [max_counters]Counter = undefined,
    counters_len: usize = 0,
    ring: [ring_size]Event = undefined,
    ring_next: usize = 0,
    overflow: bool = false,

    pub fn sink(self: *MemorySink) Sink {
        return .{ .ctx = self, .vtable = &vtable };
    }
    const vtable: Sink.VTable = .{ .record = rec, .countOf = cnt, .name = name };

    fn rec(ctx: *anyopaque, ev_in: Event) void {
        const self: *MemorySink = @ptrCast(@alignCast(ctx));
        var ev = ev_in;
        if (ev.at_s == 0) ev.at_s = nowSeconds();
        self.ring[self.ring_next % ring_size] = ev;
        self.ring_next += 1;
        const day = @divFloor(ev.at_s, 86_400);
        for (self.counters[0..self.counters_len]) |*c| {
            if (c.day == day and c.kind == ev.kind and std.mem.eql(u8, c.name, ev.name)) {
                c.count += 1;
                c.total_value += ev.value;
                return;
            }
        }
        if (self.counters_len >= max_counters) {
            self.overflow = true;
            return;
        }
        self.counters[self.counters_len] = .{ .day = day, .kind = ev.kind, .name = ev.name, .count = 1, .total_value = ev.value };
        self.counters_len += 1;
    }

    fn cnt(ctx: *anyopaque, kind: Kind) u64 {
        const self: *MemorySink = @ptrCast(@alignCast(ctx));
        var total: u64 = 0;
        for (self.counters[0..self.counters_len]) |c| {
            if (c.kind == kind) total += c.count;
        }
        return total;
    }

    fn name(_: *anyopaque) []const u8 {
        return "memory";
    }

    pub fn totalOf(self: *const MemorySink, kind: Kind) u64 {
        return cnt(self, kind);
    }
};

/// The JSONL sink: one line per event, appended to a local file. Opens per
/// record (events are per turn/tool completion, not per token), so there is
/// no buffered state to flush at shutdown and a crash loses at most the
/// line it was writing.
pub const JsonlSink = struct {
    io: std.Io,
    path_buf: [512]u8 = undefined,
    path_len: usize = 0,
    counts: [8]u64 = @splat(0),

    pub fn init(io: std.Io, path: []const u8) JsonlSink {
        var self: JsonlSink = .{ .io = io };
        const n = @min(path.len, self.path_buf.len);
        @memcpy(self.path_buf[0..n], path[0..n]);
        self.path_len = n;
        return self;
    }

    pub fn sink(self: *JsonlSink) Sink {
        return .{ .ctx = self, .vtable = &vtable };
    }
    const vtable: Sink.VTable = .{ .record = rec, .countOf = cnt, .name = name };

    fn rec(ctx: *anyopaque, ev_in: Event) void {
        const self: *JsonlSink = @ptrCast(@alignCast(ctx));
        var ev = ev_in;
        if (ev.at_s == 0) ev.at_s = nowSeconds();
        self.counts[@intFromEnum(ev.kind)] += 1;
        if (self.path_len == 0) return;
        const path = self.path_buf[0..self.path_len];
        var dir_buf: [512]u8 = undefined;
        const dir_name = std.fs.path.dirname(path) orelse ".";
        const dlen = @min(dir_name.len, dir_buf.len);
        @memcpy(dir_buf[0..dlen], dir_name[0..dlen]);
        const dir_path = dir_buf[0..dlen];
        std.Io.Dir.cwd().createDirPath(self.io, dir_path) catch {};
        var file = std.Io.Dir.cwd().openFile(self.io, path, .{ .mode = .read_write }) catch
            std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false }) catch return;
        defer file.close(self.io);
        const st = file.stat(self.io) catch return;
        var wbuf: [512]u8 = undefined;
        var w = file.writer(self.io, &wbuf);
        w.seekTo(st.size) catch return;
        w.interface.print("{{\"kind\":\"{s}\",\"name\":\"{s}\",\"value\":{d},\"at\":{d}}}\n", .{
            kindName(ev.kind), ev.name, ev.value, ev.at_s,
        }) catch return;
        w.interface.flush() catch {};
    }

    fn cnt(ctx: *anyopaque, kind: Kind) u64 {
        const self: *JsonlSink = @ptrCast(@alignCast(ctx));
        return self.counts[@intFromEnum(kind)];
    }

    fn name(_: *anyopaque) []const u8 {
        return "jsonl";
    }
};

fn nowSeconds() i64 {
    if (builtin.os.tag == .linux) {
        var ts: std.os.linux.timespec = undefined;
        _ = std.os.linux.clock_gettime(.REALTIME, &ts);
        return @intCast(ts.sec);
    }
    return 0;
}

// ── the process sink ───────────────────────────────────────────────────────

var sink_lock: std.atomic.Mutex = .unlocked;
var null_sink: NullSink = .{};
var memory_sink: MemorySink = .{};
var jsonl_sink: JsonlSink = undefined;
var active: Sink = .{ .ctx = &null_sink, .vtable = &NullSink.vtable };

fn lock() void {
    while (!sink_lock.tryLock()) std.Thread.yield() catch {};
}
fn unlock() void {
    sink_lock.unlock();
}

/// Selects the sink from `ZODE_ANALYTICS`: unset/off, memory, or jsonl
/// (path from `ZODE_ANALYTICS_FILE`, default under the cache dir handled by
/// the caller). Pure selection so the wiring is testable without the app.
pub fn selectSink(io: std.Io, env: ?*const std.process.Environ.Map, jsonl_path: []const u8) Sink {
    const mode = if (env) |e| (e.get("ZODE_ANALYTICS") orelse "") else "";
    if (std.ascii.eqlIgnoreCase(mode, "memory")) {
        memory_sink = .{};
        return memory_sink.sink();
    }
    if (std.ascii.eqlIgnoreCase(mode, "jsonl")) {
        jsonl_sink = JsonlSink.init(io, jsonl_path);
        return jsonl_sink.sink();
    }
    return null_sink.sink();
}

pub fn install(s: Sink) void {
    lock();
    defer unlock();
    active = s;
}

pub fn record(ev: Event) void {
    lock();
    defer unlock();
    active.record(ev);
}

pub fn countOf(kind: Kind) u64 {
    lock();
    defer unlock();
    return active.countOf(kind);
}

pub fn activeName() []const u8 {
    lock();
    defer unlock();
    return active.vtable.name(active.ctx);
}

const t = std.testing;

test "memory sink: counters agree with the events, one row per day/kind/name" {
    var ms: MemorySink = .{};
    const s = ms.sink();
    const day = @as(i64, 20_000) * 86_400;
    s.record(.{ .kind = .tool, .name = "bash", .value = 12, .at_s = day + 10 });
    s.record(.{ .kind = .tool, .name = "bash", .value = 30, .at_s = day + 20 });
    s.record(.{ .kind = .tool, .name = "read", .value = 1, .at_s = day + 30 });
    s.record(.{ .kind = .turn, .name = "", .value = 900, .at_s = day + 40 });
    try t.expectEqual(@as(usize, 3), ms.counters_len);
    try t.expectEqual(@as(u64, 3), s.countOf(.tool));
    try t.expectEqual(@as(u64, 42), ms.counters[0].total_value);
    try t.expectEqual(@as(u64, 1), s.countOf(.turn));
}

test "jsonl sink: one line per event, counts still agree" {
    const path = "/tmp/opencode/zode-analytics-test.jsonl";
    std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    var js = JsonlSink.init(std.testing.io, path);
    const s = js.sink();
    s.record(.{ .kind = .provider, .name = "tls", .value = 1, .at_s = 100 });
    s.record(.{ .kind = .provider, .name = "tls", .value = 1, .at_s = 200 });
    try t.expectEqual(@as(u64, 2), s.countOf(.provider));
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, t.allocator, .limited(8192));
    defer t.allocator.free(data);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, data, "\"kind\":\"provider\""));
    std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
}

test "selectSink: unset means off, memory means memory" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try t.expectEqualStrings("off", selectSink(std.testing.io, &env, "").vtable.name(selectSink(std.testing.io, &env, "").ctx));
    try env.put("ZODE_ANALYTICS", "memory");
    const s = selectSink(std.testing.io, &env, "");
    try t.expectEqualStrings("memory", s.vtable.name(s.ctx));
    try env.put("ZODE_ANALYTICS", "jsonl");
    const j = selectSink(std.testing.io, &env, "/tmp/opencode/zode-analytics-sel.jsonl");
    try t.expectEqualStrings("jsonl", j.vtable.name(j.ctx));
}
