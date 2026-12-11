//! The diff viewer's view model: rows with BOTH line numbers, per-hunk
//! gutter widths and stats, folding and search.
//!
//! It is pure (arena only, no Painter) on purpose: every rule the viewer shows
//! can be tested without a terminal, and the painter stays a thin layer that
//! only decides colours and columns.
const std = @import("std");
const diffview = @import("diffview.zig");
const diff_tokenizer = @import("diff/tokenizer.zig");

pub const Kind = enum {
    /// `--- a/x` / `+++ b/x` and any other non-hunk line outside a hunk.
    header,
    /// `@@ -a,b +c,d @@`
    hunk,
    ctx,
    add,
    del,
    /// `\ No newline at end of file` and other notes.
    note,
};

/// One row of the diff, as the painter needs it.
pub const Row = struct {
    kind: Kind,
    /// The raw line, newline stripped (the `+`/`-`/` ` prefix included).
    text: []const u8,
    old_no: ?usize = null,
    new_no: ?usize = null,
    /// Gutter widths for THIS hunk (0 when the row has no number on that side).
    old_w: usize = 0,
    new_w: usize = 0,
    /// Changed byte ranges in the BODY (after the prefix).
    ranges: []const diff_tokenizer.DiffRange = &.{},
    /// 0-based hunk this row belongs to, or `no_hunk` before the first `@@`.
    hunk: usize = no_hunk,
};

pub const no_hunk: usize = std.math.maxInt(usize);

/// A changed byte range in a line body (re-exported so the painter does not
/// have to know the tokenizer).
pub const Range = diff_tokenizer.DiffRange;

pub const HunkStats = struct {
    added: usize = 0,
    removed: usize = 0,
};

pub const View = struct {
    rows: []const Row = &.{},
    hunks: []const HunkStats = &.{},
    total_added: usize = 0,
    total_removed: usize = 0,

    pub fn hunkCount(self: View) usize {
        return self.hunks.len;
    }
};

/// A visible row: either a diff row or the marker that replaces a folded hunk.
pub const Visible = union(enum) {
    row: Row,
    folded: FoldMarker,
};

pub const FoldMarker = struct {
    lines: usize,
    added: usize,
    removed: usize,
};

pub fn digits(n: usize) usize {
    var v = n;
    var d: usize = 1;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

pub const HunkHeader = struct {
    old_start: usize,
    old_count: usize,
    new_start: usize,
    new_count: usize,
};

const HunkRange = struct { start: usize, count: usize };

fn parseRange(s: []const u8) ?HunkRange {
    var it = std.mem.splitScalar(u8, s, ',');
    const start = std.fmt.parseInt(usize, it.next() orelse return null, 10) catch return null;
    const count = if (it.next()) |c| std.fmt.parseInt(usize, c, 10) catch 1 else 1;
    return .{ .start = start, .count = count };
}

/// `@@ -a,b +c,d @@` (and the `-a +c` short form). Null for anything else.
pub fn parseHunkHeader(line: []const u8) ?HunkHeader {
    if (!std.mem.startsWith(u8, line, "@@")) return null;
    const minus = std.mem.indexOfScalar(u8, line, '-') orelse return null;
    const plus = std.mem.indexOfScalarPos(u8, line, minus + 1, '+') orelse return null;
    const old_part = std.mem.trim(u8, line[minus + 1 .. plus], " ");
    const new_end = std.mem.indexOfPos(u8, line, plus + 1, " @@") orelse line.len;
    const new_part = std.mem.trim(u8, line[plus + 1 .. new_end], " ");
    const o = parseRange(old_part) orelse return null;
    const n = parseRange(new_part) orelse return null;
    return .{
        .old_start = o.start,
        .old_count = o.count,
        .new_start = n.start,
        .new_count = n.count,
    };
}

/// Parses a unified diff into the viewer's rows. The word-level ranges come
/// from `diffview.analyze` (the same pure layer the transcript uses); this
/// module adds the TWO line numbers, the per-hunk gutter and the stats.
pub fn parse(arena: std.mem.Allocator, text: []const u8) !View {
    const lines = try diffview.analyze(arena, text, .{ .word_diff = true });
    const rows = try arena.alloc(Row, lines.len);

    var hunk_no: usize = 0;
    var have_hunk = false;
    var old_no: usize = 0;
    var new_no: usize = 0;
    for (lines, 0..) |ln, i| {
        var r = Row{
            .kind = .note,
            .text = ln.text,
            .ranges = ln.ranges,
            .hunk = if (have_hunk) hunk_no else no_hunk,
        };
        // The file headers start with `---`/`+++`, so the analyzer files them
        // as del/add. Before the first hunk they are HEADERS: no number, no
        // stats, no counter.
        const is_file_header = !have_hunk and
            (std.mem.startsWith(u8, ln.text, "--- ") or
                std.mem.startsWith(u8, ln.text, "+++ ") or
                std.mem.startsWith(u8, ln.text, "diff --git"));
        if (is_file_header) {
            r.kind = .header;
            rows[i] = r;
            continue;
        }
        switch (ln.kind) {
            .hunk => {
                if (parseHunkHeader(ln.text)) |hh| {
                    if (have_hunk) hunk_no += 1;
                    have_hunk = true;
                    old_no = hh.old_start;
                    new_no = hh.new_start;
                    r.hunk = hunk_no;
                }
                r.kind = .hunk;
            },
            .add => {
                r.kind = .add;
                r.new_no = new_no;
                new_no += 1;
            },
            .del => {
                r.kind = .del;
                r.old_no = old_no;
                old_no += 1;
            },
            .ctx => {
                r.kind = .ctx;
                r.old_no = old_no;
                r.new_no = new_no;
                old_no += 1;
                new_no += 1;
            },
            .other => {},
        }
        rows[i] = r;
    }
    const hunk_count: usize = if (have_hunk) hunk_no + 1 else 0;

    // Per-hunk gutter: independent widths for the old and the new side, sized
    // by the biggest number in THAT hunk (a 10k-line file has a 5-digit hunk
    // at the end and a 2-digit one at the start).
    const max_old = try arena.alloc(usize, hunk_count);
    const max_new = try arena.alloc(usize, hunk_count);
    @memset(max_old, 0);
    @memset(max_new, 0);
    for (rows) |r| {
        if (r.hunk >= hunk_count) continue;
        if (r.old_no) |n| max_old[r.hunk] = @max(max_old[r.hunk], n);
        if (r.new_no) |n| max_new[r.hunk] = @max(max_new[r.hunk], n);
    }
    const hunks = try arena.alloc(HunkStats, hunk_count);
    @memset(hunks, .{});
    var total_added: usize = 0;
    var total_removed: usize = 0;
    for (rows) |*r| {
        if (r.hunk >= hunk_count) continue;
        if (r.old_no != null) r.old_w = digits(max_old[r.hunk]);
        if (r.new_no != null) r.new_w = digits(max_new[r.hunk]);
        switch (r.kind) {
            .add => hunks[r.hunk].added += 1,
            .del => hunks[r.hunk].removed += 1,
            else => {},
        }
    }
    for (hunks) |h| {
        total_added += h.added;
        total_removed += h.removed;
    }
    return .{
        .rows = rows,
        .hunks = hunks,
        .total_added = total_added,
        .total_removed = total_removed,
    };
}

/// One item of the painted sequence: a diff row or a fold marker, plus the
/// index of the underlying row in `View.rows` (the marker carries its header's).
pub const VisibleRow = struct {
    item: Visible,
    src: usize,
};

/// Walks the rows with `folded` hunks collapsed, WITHOUT allocating: the
/// painter, the mouse hit test and the tests all use this one sequence.
pub const VisibleIter = struct {
    view: View,
    folded: []const usize,
    i: usize = 0,
    hunk: usize = 0,
    pending: ?FoldMarker = null,
    pending_src: usize = 0,

    pub fn next(self: *VisibleIter) ?VisibleRow {
        if (self.pending) |fm| {
            self.pending = null;
            return .{ .item = .{ .folded = fm }, .src = self.pending_src };
        }
        while (self.i < self.view.rows.len) {
            const idx = self.i;
            const r = self.view.rows[idx];
            self.i += 1;
            if (r.kind == .hunk) {
                var is_folded = false;
                for (self.folded) |f| {
                    if (f == self.hunk) is_folded = true;
                }
                self.hunk += 1;
                if (is_folded) {
                    var j = self.i;
                    while (j < self.view.rows.len and self.view.rows[j].kind != .hunk) : (j += 1) {}
                    if (j > self.i) {
                        const st = if (self.hunk - 1 < self.view.hunks.len) self.view.hunks[self.hunk - 1] else HunkStats{};
                        self.pending = .{ .lines = j - self.i, .added = st.added, .removed = st.removed };
                        self.pending_src = idx;
                        self.i = j;
                    }
                }
            }
            return .{ .item = .{ .row = r }, .src = idx };
        }
        return null;
    }
};

pub fn visibleIter(view: View, folded: []const usize) VisibleIter {
    return .{ .view = view, .folded = folded };
}


fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Text match of a row (case-insensitive), used by the in-diff search.
pub fn rowMatches(row: Row, query: []const u8) bool {
    return containsIgnoreCase(row.text, query);
}

/// Next row (wrapping) whose text contains `query`, starting at `from`.
pub fn find(rows: []const Row, query: []const u8, from: usize) ?usize {
    if (query.len == 0 or rows.len == 0) return null;
    var k: usize = 0;
    while (k < rows.len) : (k += 1) {
        const i = (from + k) % rows.len;
        if (rowMatches(rows[i], query)) return i;
    }
    return null;
}

/// Visible index under a screen row, given where the content starts and the
/// current scroll. Null outside the content window.
pub fn visibleAt(top: u16, row: u16, scroll: usize, rows: usize, total: usize) ?usize {
    if (rows == 0 or row < top) return null;
    const shown: usize = row - top;
    if (shown >= rows) return null;
    const idx = scroll + shown;
    if (idx >= total) return null;
    return idx;
}

// ── tests ────────────────────────────────────────────────────

const t = std.testing;

const sample =
    "--- a/src/a.zig\n" ++
    "+++ b/src/a.zig\n" ++
    "@@ -10,4 +10,5 @@\n" ++
    " const a = 1;\n" ++
    "-const b = 2;\n" ++
    "+const b = 22;\n" ++
    "+const c = 3;\n" ++
    " const d = 4;\n" ++
    "@@ -100,2 +101,2 @@\n" ++
    "-old\n" ++
    "+new\n";

test "parse: both line numbers, per-hunk gutter and stats" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v = try parse(arena, sample);
    try t.expectEqual(@as(usize, 2), v.hunkCount());
    try t.expectEqual(@as(usize, 3), v.total_added);
    try t.expectEqual(@as(usize, 2), v.total_removed);

    // The header rows are outside every hunk.
    try t.expectEqual(no_hunk, v.rows[0].hunk);
    try t.expectEqual(Kind.header, v.rows[0].kind);
    // The first hunk header carries the @@ range.
    try t.expectEqual(Kind.hunk, v.rows[2].kind);

    var first_ctx: ?Row = null;
    var first_del: ?Row = null;
    var first_add: ?Row = null;
    for (v.rows) |r| {
        if (r.kind == .ctx and first_ctx == null) first_ctx = r;
        if (r.kind == .del and first_del == null) first_del = r;
        if (r.kind == .add and first_add == null) first_add = r;
    }
    // @@ -10,4 +10,5 @@: the first context is line 10 on both sides.
    try t.expectEqual(@as(?usize, 10), first_ctx.?.old_no);
    try t.expectEqual(@as(?usize, 10), first_ctx.?.new_no);
    // Then the deletion is old 11, the addition new 11.
    try t.expectEqual(@as(?usize, 11), first_del.?.old_no);
    try t.expectEqual(@as(?usize, 11), first_add.?.new_no);
    // The second hunk starts at 100/101 and its gutter is 3 digits wide (the
    // trailing empty row after the final newline is a note, so the last rows
    // are searched by kind).
    var last_del: ?Row = null;
    var last_add: ?Row = null;
    for (v.rows) |r| {
        if (r.kind == .del) last_del = r;
        if (r.kind == .add) last_add = r;
    }
    try t.expectEqual(@as(usize, 3), last_del.?.old_w);
    try t.expectEqual(@as(usize, 3), last_add.?.new_w);
}

test "parseHunkHeader: counts are optional and the header is exact" {
    const a = parseHunkHeader("@@ -1,4 +2,6 @@ fn main").?;
    try t.expectEqual(@as(usize, 1), a.old_start);
    try t.expectEqual(@as(usize, 4), a.old_count);
    try t.expectEqual(@as(usize, 2), a.new_start);
    try t.expectEqual(@as(usize, 6), a.new_count);
    const b = parseHunkHeader("@@ -7 +8 @@").?;
    try t.expectEqual(@as(usize, 7), b.old_start);
    try t.expectEqual(@as(usize, 1), b.old_count);
    try t.expectEqual(@as(usize, 8), b.new_start);
    try t.expect(parseHunkHeader("+not a header") == null);
}

test "visible: a folded hunk keeps its header and one stats marker" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v = try parse(arena, sample);
    const folded = [_]usize{0};
    var it = visibleIter(v, &folded);
    var count: usize = 0;
    var marker: ?FoldMarker = null;
    var marker_src: usize = 0;
    while (it.next()) |vr| : (count += 1) {
        switch (vr.item) {
            .folded => |f| {
                marker = f;
                marker_src = vr.src;
            },
            else => {},
        }
    }
    try t.expect(count < v.rows.len);
    const f = marker orelse return error.ExpectedMarker;
    // The first hunk hides 5 rows: 2 additions and 1 deletion among them.
    try t.expectEqual(@as(usize, 5), f.lines);
    try t.expectEqual(@as(usize, 2), f.added);
    try t.expectEqual(@as(usize, 1), f.removed);
    // The marker points at the hunk header it replaces the body of.
    try t.expectEqual(@as(usize, 2), marker_src);
}

test "find: wraps and matches without case" {
    const rows = [_]Row{
        .{ .kind = .ctx, .text = " alpha" },
        .{ .kind = .add, .text = "+BETA" },
        .{ .kind = .ctx, .text = " gamma" },
    };
    try t.expectEqual(@as(?usize, 1), find(&rows, "beta", 0));
    try t.expectEqual(@as(?usize, 1), find(&rows, "beta", 2)); // wraps
    try t.expectEqual(@as(?usize, null), find(&rows, "nope", 0));
}

test "visibleAt: the screen row maps to the scrolled row" {
    try t.expectEqual(@as(?usize, 0), visibleAt(3, 3, 0, 5, 10));
    try t.expectEqual(@as(?usize, 4), visibleAt(3, 7, 0, 5, 10));
    try t.expectEqual(@as(?usize, null), visibleAt(3, 8, 0, 5, 10));
    try t.expectEqual(@as(?usize, 12), visibleAt(3, 3, 12, 5, 20));
    try t.expectEqual(@as(?usize, null), visibleAt(3, 7, 18, 5, 20)); // 18 + 4 past the end
    try t.expectEqual(@as(?usize, null), visibleAt(3, 2, 0, 5, 10));
}

test "digits: the gutter width" {
    try t.expectEqual(@as(usize, 1), digits(0));
    try t.expectEqual(@as(usize, 1), digits(9));
    try t.expectEqual(@as(usize, 2), digits(10));
    try t.expectEqual(@as(usize, 5), digits(12345));
}
