//! The frame painter: the only place a cell is written, with the control-byte
//! backstop and the resolved colour ladder. Split out of `tui.zig`.
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const theme = @import("lib/theme.zig");

/// True when a grapheme is a raw control byte (C0, DEL, or a C1 byte in
/// UTF-8). Those never belong in a cell: vaxis writes cell bytes raw, so
/// they come out as broken frames instead of text.
pub fn isControlGrapheme(g: []const u8) bool {
    if (g.len == 0) return false;
    const b = g[0];
    if (b < 0x20 or b == 0x7f) return true;
    // UTF-8 lead byte of a C1 control (U+0080..U+009F = 0xC2 0x80..0x9F).
    if (b == 0xc2 and g.len >= 2 and g[1] >= 0x80 and g[1] <= 0x9f) return true;
    return false;
}


pub const Painter = struct {
    surface: *vxfw.Surface,
    arena: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    width: u16,
    height: u16,

    pub fn measure(self: *const Painter, g: []const u8) u8 {
        return theme.graphemeWidth(self.ctx, g);
    }

    /// Writes an ALREADY stable grapheme (literal or arena that outlives the
    /// frame). Allocates no memory.
    pub fn putStable(self: *Painter, col: u16, row: u16, g: []const u8, w: u8, style: vaxis.Style) void {
        self.putStableLinked(col, row, g, w, style, .{});
    }

    /// Like `putStable`, but with an OSC 8 hyperlink.
    pub fn putStableLinked(self: *Painter, col: u16, row: u16, g: []const u8, w: u8, style: vaxis.Style, link: vaxis.Cell.Hyperlink) void {
        // Resolve once per call; the bulk painters below resolve once per
        // STRING/ROW and call the resolved variant directly, so a 200-column
        // hairline does not redo the RGB→ANSI256 ladder 200 times per frame.
        self.putStableLinkedResolved(col, row, g, w, theme.resolve(style), link);
    }

    /// The same as `putStableLinked`, but `style` is ALREADY resolved for the
    /// current terminal capabilities (via `theme.resolve`). Only call this
    /// from loops that resolve once and then paint many cells with that style.
    pub fn putStableLinkedResolved(self: *Painter, col: u16, row: u16, g: []const u8, w: u8, style: vaxis.Style, link: vaxis.Cell.Hyperlink) void {
        // A control byte must NEVER reach a cell: vaxis emits grapheme bytes
        // raw, so a `\r`, `\n`, ESC or DEL from tool output or streamed text
        // breaks the frame (interleaved text, weird glyphs, broken layout).
        // The width measured it as 1, so it slipped past the clipping below.
        // Render it as a visible replacement instead of dropping it silently.
        if (isControlGrapheme(g)) {
            self.putStableLinkedResolved(col, row, "\u{fffd}", 1, style, link);
            return;
        }
        if (col >= self.width or row >= self.height or col + w > self.width) return;
        self.surface.writeCell(col, row, .{
            .char = .{ .grapheme = g, .width = w },
            // THE LADDER, in the one place a cell is written: a color the
            // terminal cannot show never reaches the wire. vaxis does not
            // convert rgb→256 (it sends `38;2;r;g;b` whatever the terminal
            // said), so a 256-color terminal got a byte sequence it does not
            // understand, and what it did with it was undefined.
            // `style` is already resolved by the caller; see putStableLinked.
            .style = style,
            .link = link,
        });
    }

    /// Writes ephemeral text: copies it into the frame arena once and then
    /// advances grapheme by grapheme. Returns the next column.
    /// Writes text and returns the **final column** (not the width).
    ///
    /// CAREFUL: `col += p.putText(col, ...)` is WRONG, because it adds one
    /// absolute position to another and the next text goes all the way right
    /// (outside the panel). To chain calls you must write
    /// `col = p.putText(col, ...)`.
    /// That bug left the options of the permission dialog with the "A" in
    /// column 92 of a 68-wide panel.
    pub fn putText(self: *Painter, col: u16, row: u16, text: []const u8, style: vaxis.Style) u16 {
        if (text.len == 0 or col >= self.width or row >= self.height) return col;
        const stable = self.arena.dupe(u8, text) catch return col;
        const resolved = theme.resolve(style);
        var it = vaxis.unicode.graphemeIterator(stable);
        var c = col;
        while (it.next()) |g| {
            const b = g.bytes(stable);
            const gw = self.measure(b);
            if (c + gw > self.width) break;
            self.putStableLinkedResolved(c, row, b, gw, resolved, .{});
            c += gw;
        }
        return c;
    }

    /// Like `putText` but stops at `max_cols` COLUMNS from `col`, so a string
    /// that does not fit its BOX stops at the box and not at the terminal edge.
    ///
    /// This is not a nicety: `putText` clips against the surface width, so a long
    /// option in a 64-wide picker used to be painted 56 columns past the picker's
    /// right border, over whatever was there. Anything drawn inside a bordered
    /// box has to clip against the box.
    pub fn putClipped(
        self: *Painter,
        col: u16,
        row: u16,
        text: []const u8,
        max_cols: u16,
        style: vaxis.Style,
    ) u16 {
        if (text.len == 0 or max_cols == 0 or col >= self.width or row >= self.height) return col;
        const stable = self.arena.dupe(u8, text) catch return col;
        const resolved = theme.resolve(style);
        var it = vaxis.unicode.graphemeIterator(stable);
        var c: u16 = 0;
        while (it.next()) |g| {
            const b = g.bytes(stable);
            const gw = self.measure(b);
            if (c + gw > max_cols) break;
            if (col + c + gw > self.width) break;
            self.putStableLinkedResolved(col + c, row, b, gw, resolved, .{});
            c += gw;
        }
        return col + c;
    }

    /// Fills a whole row with a 1-column grapheme (line, border).
    /// The grapheme must be a static literal (e.g. "─").
    pub fn fillRow(self: *Painter, row: u16, g: []const u8, style: vaxis.Style) void {
        if (row >= self.height) return;
        const resolved = theme.resolve(style);
        var c: u16 = 0;
        while (c < self.width) : (c += 1) {
            self.putStableLinkedResolved(c, row, g, 1, resolved, .{});
        }
    }

    /// Fills `[c0, c1)` of a row. For modal backgrounds and selection.
    pub fn fillRange(self: *Painter, c0: u16, c1: u16, row: u16, g: []const u8, style: vaxis.Style) void {
        if (row >= self.height) return;
        const resolved = theme.resolve(style);
        var c = c0;
        while (c < @min(c1, self.width)) : (c += 1) {
            self.putStableLinkedResolved(c, row, g, 1, resolved, .{});
        }
    }
};

test "isControlGrapheme: C0, DEL and C1 are backstops; UTF-8 text is not" {
    try std.testing.expect(isControlGrapheme("\x1b"));
    try std.testing.expect(isControlGrapheme("\r"));
    try std.testing.expect(isControlGrapheme("\x7f"));
    try std.testing.expect(isControlGrapheme("\u{0085}"));
    try std.testing.expect(!isControlGrapheme("a"));
    try std.testing.expect(!isControlGrapheme("\xc3\xb1"));
    try std.testing.expect(!isControlGrapheme(""));
}
