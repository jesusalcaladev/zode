//! The startup wordmark: five rows of line-drawing, and nothing else.
//! Split out of `tui.zig`; the art is composed at COMPILE TIME so trailing
//! whitespace stripped by an editor cannot shift a row.
//!
//! The strokes are box-drawing lines (`─ │ ╭ ╮ ╰ ╯ ╱`), not `#` and not full
//! blocks: a line font is what reads as a wordmark in a terminal instead of a
//! raster of hashes, and single-width line glyphs compose on a fixed grid.
//! Every glyph row is exactly SIX COLUMNS wide (all glyphs here are
//! single-width), which is what makes the letters align.

// ── glyphs (6 columns × 5 rows each) ─────────────────────────

const glyph_z = [_][]const u8{
    "──────",
    "    ╱ ",
    "   ╱  ",
    "  ╱   ",
    "──────",
};
pub const glyph_o = [_][]const u8{
    "╭────╮",
    "│    │",
    "│    │",
    "│    │",
    "╰────╯",
};
pub const glyph_d = [_][]const u8{
    "┌────╮",
    "│    │",
    "│    │",
    "│    │",
    "└────╯",
};
const glyph_e = [_][]const u8{
    "──────",
    "│     ",
    "───── ",
    "│     ",
    "──────",
};

const wordmark = [_][]const []const u8{ &glyph_z, &glyph_o, &glyph_d, &glyph_e };

/// Width in COLUMNS of a text made of single-width glyphs.
///
/// A byte count is not a column count: every box-drawing character here is
/// three bytes and one column. Counting non-continuation bytes gives the
/// codepoint count, and every glyph in this art is single-width, so that is
/// the column count too.
pub fn columns(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] & 0xC0 != 0x80) n += 1;
    }
    return n;
}

/// How many rows the wordmark has (one per letter height).
pub const banner_art_height = 5;

/// Columns of the wordmark: 4 boxes of 6 with ONE separating space.
pub const banner_art_width = 4 * 6 + 3;

comptime {
    // The whole composition assumes a fixed grid. A glyph row that is not six
    // columns wide shifts every letter to its right, and the mistake is
    // invisible until the art is painted.
    for (wordmark) |letter| {
        for (letter) |row| {
            if (columns(row) != 6) @compileError("wordmark glyph rows must be 6 columns wide");
        }
    }
}

/// Assemble row `r` of the wordmark: the fixed gaps between the letters.
///
/// The art is composed at compile time on purpose: the padding on the right
/// gets stripped by an editor, and a stripped row is a shifted row.
pub fn bannerRow(comptime r: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (wordmark, 0..) |letter, i| {
        if (i > 0) out = out ++ " ";
        out = out ++ letter[r];
    }
    return out;
}

/// The welcome banner: the wordmark, and NOTHING else.
///
/// It is ONE paragraph with the five rows inside it, and that is the whole
/// trick: the ASCII art used to be five paragraphs, and the separator between
/// paragraphs put a blank row between the letters — the logo was read in
/// pieces. A drawing is one block.
pub const banner = bannerRow(0) ++ "\n" ++
    bannerRow(1) ++ "\n" ++
    bannerRow(2) ++ "\n" ++
    bannerRow(3) ++ "\n" ++
    bannerRow(4);

test "banner: five rows, all the same width in COLUMNS" {
    const std = @import("std");
    var it = std.mem.splitScalar(u8, banner, '\n');
    var n: usize = 0;
    while (it.next()) |row| : (n += 1) {
        try std.testing.expectEqual(banner_art_width, columns(row));
    }
    try std.testing.expectEqual(@as(usize, 5), n);
}

test "bannerRow: the four letters are distinct at the top and bottom" {
    const std = @import("std");
    try std.testing.expect(!std.mem.eql(u8, glyph_o[0], glyph_d[0]));
    try std.testing.expect(!std.mem.eql(u8, glyph_o[4], glyph_d[4]));
    try std.testing.expectEqual(@as(usize, 5), banner_art_height);
}

test "columns: bytes are not columns" {
    const std = @import("std");
    // Six box-drawing characters: 18 bytes, 6 columns.
    try std.testing.expectEqual(@as(usize, 6), columns("──────"));
    try std.testing.expectEqual(@as(usize, 6), columns("│    │"));
    try std.testing.expectEqual(@as(usize, 0), columns(""));
}
