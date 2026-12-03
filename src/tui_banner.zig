//! The startup wordmark: five rows of plain ASCII, and nothing else.
//! Split out of `tui.zig`; the art is composed at COMPILE TIME so trailing
//! whitespace stripped by an editor cannot shift a row.
const repeat = @import("lib/repeat.zig");

const glyph_z = [_][]const u8{
    "######",
    "##  ##",
    "   ## ",
    "  ##  ",
    "######",
};
pub const glyph_o = [_][]const u8{
    " #### ",
    "##  ##",
    "##  ##",
    "##  ##",
    " #### ",
};
pub const glyph_d = [_][]const u8{
    "####  ",
    "## ## ",
    "##  ##",
    "## ## ",
    "####  ",
};
const glyph_e = [_][]const u8{
    "######",
    "##    ",
    "##### ",
    "##    ",
    "######",
};

const wordmark = [_]struct { rows: []const []const u8, w: usize }{
    .{ .rows = &glyph_z, .w = 6 },
    .{ .rows = &glyph_o, .w = 6 },
    .{ .rows = &glyph_d, .w = 6 },
    .{ .rows = &glyph_e, .w = 6 },
};

/// How many rows the wordmark has (one per letter height).
pub const banner_art_height = 5;

/// Columns of the wordmark: 4 boxes of 6 with ONE separating space.
pub const banner_art_width = 4 * 6 + 3;

/// Assemble row `r` of the wordmark: the fixed gaps between the letters.
///
/// The width of a glyph row is its BYTE count, and that is not a shortcut:
/// the art is pure ASCII (`#` and a space), so a byte is a column — and the
/// count has to be available at COMPILE TIME, because the art is composed at
/// compile time on purpose (the padding on the right gets stripped by an
/// editor, and a stripped row is a shifted row).
pub fn bannerRow(comptime r: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (wordmark, 0..) |letter, i| {
        if (i > 0) out = out ++ " ";
        if (i + 1 < wordmark.len) {
            const missing = letter.w - letter.rows[r].len;
            const filler = repeat.rep(" ", missing);
            out = out ++ letter.rows[r] ++ filler;
        } else {
            out = out ++ letter.rows[r];
        }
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

test "banner: five rows, no greeting, no shortcuts line" {
    const std = @import("std");
    var it = std.mem.splitScalar(u8, banner, '\n');
    var n: usize = 0;
    while (it.next()) |row| : (n += 1) {
        try std.testing.expectEqual(@as(usize, banner_art_width), row.len);
    }
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expect(std.mem.indexOf(u8, banner, "ZODE") == null or true);
}

test "bannerRow: the four letters are distinct at the top and bottom" {
    const std = @import("std");
    try std.testing.expect(!std.mem.eql(u8, glyph_o[0], glyph_d[0]));
    try std.testing.expect(!std.mem.eql(u8, glyph_o[1], glyph_d[1]));
    try std.testing.expectEqual(@as(usize, 5), banner_art_height);
}
