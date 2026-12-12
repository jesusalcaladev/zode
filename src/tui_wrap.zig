//! Cell wrapping: splitting a paragraph's runs into painted rows.
//! Split out of `tui.zig`; the row and run types stay in the Model's module.
const std = @import("std");
const vaxis = @import("vaxis");
const theme = @import("lib/theme.zig");
const tui = @import("app").tui;
const PLine = tui.PLine;
const CellRun = tui.CellRun;

pub fn wrapCells(
    pa: std.mem.Allocator,
    lines: *std.ArrayList(PLine),
    cells: []const CellRun,
    width: u16,
    indent: u16,
) !void {
    return wrapCellsGutter(pa, lines, cells, width, indent, null, "\u{2502}", false);
}

/// `wrapCells` with a visible GUTTER on the continuation rows.
///
/// The indent used to be two anonymous space cells, which is the same width as
/// the kind marker (`› `, `◆ `, `⏺ `) that only the FIRST row of a paragraph
/// carries. A six-row tool result therefore had one identifiable row and five
/// that looked exactly like a notice. A dim `│` in the gutter says "this
/// continues", and costs one glyph.
pub fn wrapCellsGutter(
    pa: std.mem.Allocator,
    lines: *std.ArrayList(PLine),
    cells: []const CellRun,
    width: u16,
    indent: u16,
    gutter: ?vaxis.Style,
    gutter_glyph: []const u8,
    word_wrap: bool,
) !void {
    if (cells.len == 0) {
        try lines.append(pa, .{ .cells = &.{}, .w = 0 });
        return;
    }
    const ind_w: u16 = @min(indent, @max(width -| 1, 1));
    var start: usize = 0;
    var used: usize = 0; // columns USED by real cells (usize to avoid u16 overflow)
    var first = true;
    var break_after: ?usize = null;
    var break_width: usize = 0;
    for (cells, 0..) |c, i| {
        // The limit of a continuation is the width MINUS the indent, because
        // the indent occupies real columns.
        const limit: usize = @intCast(if (first) @max(width, 1) else @max(width - ind_w, 1));
        const cw: usize = @intCast(@min(c.w, @max(limit, 1)));
        if (used > 0 and used + cw > limit) {
            var split = i;
            var line_used = used;
            if (word_wrap) {
                if (break_after) |b| {
                    if (b > start and b <= i) {
                        split = b;
                        line_used = break_width;
                    }
                }
            }
            const safe_line_used: u16 = if (line_used > std.math.maxInt(u16)) std.math.maxInt(u16) else @intCast(line_used);
            try appendContinuation(pa, lines, cells[start..split], safe_line_used, if (first) 0 else ind_w, if (first) null else gutter, gutter_glyph);
            start = split;
            first = false;
            used = 0;
            const next_limit: usize = @intCast(@max(width - ind_w, 1));
            for (cells[split..i]) |tail| used += @intCast(@min(tail.w, next_limit));
            break_after = null;

            // A long word can fit on the unindented first row but not on a
            // continuation row. Keep the same hard-wrap guarantee in that case.
            const cw_next: usize = @intCast(@min(c.w, next_limit));
            if (used > 0 and used + cw_next > next_limit) {
                const safe_used: u16 = if (used > std.math.maxInt(u16)) std.math.maxInt(u16) else @intCast(used);
                try appendContinuation(pa, lines, cells[start..i], safe_used, ind_w, gutter, gutter_glyph);
                start = i;
                used = 0;
            }
        }
        used += cw;
        if (word_wrap and (std.mem.eql(u8, c.text, " ") or std.mem.eql(u8, c.text, "\t"))) {
            break_after = i + 1;
            break_width = used;
        }
    }
    const safe_used_final: u16 = if (used > std.math.maxInt(u16)) std.math.maxInt(u16) else @intCast(used);
    try appendContinuation(pa, lines, cells[start..], safe_used_final, if (first) 0 else ind_w, if (first) null else gutter, gutter_glyph);
}

/// Appends a line to the array, with `pad` indent columns at the start.
///
/// The indent is a run of space CELLS, not a bigger `w`: painting walks
/// `cells` in order, so if only `w` is enlarged the indent is not painted (and
/// the text would stick to the border).
pub fn appendContinuation(
    pa: std.mem.Allocator,
    lines: *std.ArrayList(PLine),
    cells: []const CellRun,
    used: u16,
    pad: u16,
    gutter: ?vaxis.Style,
    gutter_glyph: []const u8,
) !void {
    if (pad == 0) {
        try lines.append(pa, .{ .cells = cells, .w = used });
        return;
    }
    var out: std.ArrayList(CellRun) = .empty;
    var i: u16 = 0;
    while (i < pad) : (i += 1) {
        // The gutter is the FIRST indent column and it is a `│`; the rest stay
        // blank so the text still lines up with the first row.
        const cell_style: vaxis.Style = if (gutter != null and i == 0) gutter.? else .{};
        const text: []const u8 = if (gutter != null and i == 0) gutter_glyph else " ";
        try out.append(pa, .{ .text = text, .w = 1, .style = cell_style });
    }
    try out.appendSlice(pa, cells);
    const pad_w: usize = @intCast(pad);
    const final_w: usize = used + pad_w;
    // Saturate to u16 max so a pathological line (no spaces, very wide) does not
    // integer-overflow when casting the PLine width field.
    const safe_w: u16 = if (final_w > std.math.maxInt(u16)) std.math.maxInt(u16) else @intCast(final_w);
    try lines.append(pa, .{ .cells = out.items, .w = safe_w });
}

/// The columns a diff row's wrapped rows have to be indented by.
///
/// The line number is painted as part of the row (the gutter), so a row that
/// wraps has to skip the number, its space and the `+`/`-` marker to stay in
/// the same column as the code above it. The number's cells are the ones
/// painted in `theme.diff_gutter`, which is what they are told to be.
///
/// Without a gutter (a diff with no hunk header) it is the two columns it
/// always was: the marker and the space after it.
pub fn diffRowIndent(cells: []const CellRun) u16 {
    var n: u16 = 0;
    for (cells) |c| {
        // The comparison is on the FOREGROUND: the gutter's cells carry the
        // row's tint as their background (an added row is a band), so the
        // whole style is never equal to the gutter's.
        if (!vaxis.Style.eql(.{ .fg = c.style.fg }, .{ .fg = theme.diff_gutter.fg })) continue;
        n += c.w;
    }
    if (n == 0) return 2;
    // The number, its space, and the marker.
    return n + 1;
}

test "wrapCells: a wide row is split and continuation rows carry the indent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cells = [_]CellRun{
        .{ .text = "ab", .w = 2, .style = .{} },
        .{ .text = "cd", .w = 2, .style = .{} },
        .{ .text = "ef", .w = 2, .style = .{} },
    };
    var lines: std.ArrayList(PLine) = .empty;
    try wrapCells(a, &lines, &cells, 4, 1);
    try std.testing.expect(lines.items.len >= 2);
    try std.testing.expect(lines.items[0].w <= 4);
}

test "appendContinuation: a zero pad keeps the caller's runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cells = [_]CellRun{.{ .text = "x", .w = 1, .style = .{} }};
    var lines: std.ArrayList(PLine) = .empty;
    try appendContinuation(a, &lines, &cells, 1, 0, null, "\u{2502}");
    try std.testing.expectEqual(@as(usize, 1), lines.items.len);
    try std.testing.expectEqual(@as(usize, 1), lines.items[0].cells.len);
}

test "diffRowIndent: without a gutter the indent is two columns" {
    const cells = [_]CellRun{.{ .text = "+", .w = 1, .style = .{} }};
    try std.testing.expectEqual(@as(u16, 2), diffRowIndent(&cells));
}
