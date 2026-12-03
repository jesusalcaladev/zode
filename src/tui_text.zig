//! Small pure text helpers: surface inspection, @-token lookup and command
//! vocabulary. Split out of `tui.zig`; none of these touch Model state.
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

/// All the rows of the surface as a single text (drawing tests).
pub fn allText(s: vxfw.Surface) []const u8 {
    var buf: [8192]u8 = undefined;
    var n: usize = 0;
    var row: u16 = 0;
    while (row < s.size.height and n < buf.len) : (row += 1) {
        const line = rowText(s, row, buf[n..]);
        n += @min(line.len, buf.len - n);
        if (n < buf.len) {
            buf[n] = '\n';
            n += 1;
        }
    }
    return buf[0..n];
}

/// Rebuilds the visible text of one surface row (for tests).
/// The frame's `arena` must still be alive: the graphemes are read from it.
pub fn rowText(surface: vxfw.Surface, row: u16, buf: []u8) []const u8 {
    if (row >= surface.size.height) return buf[0..0];
    var n: usize = 0;
    var col: u16 = 0;
    while (col < surface.size.width) : (col += 1) {
        const cell = surface.readCell(col, row);
        const g = cell.char.grapheme;
        if (n + g.len > buf.len) break;
        @memcpy(buf[n .. n + g.len], g);
        n += g.len;
        // A wide cell occupies 2 columns: skip the occupied one.
        if (cell.char.width > 1) col += 1;
    }
    return buf[0..n];
}


/// The `@token` under the cursor: where it starts and what it says, or null
/// when the cursor is not on (or right after) an at-mention.
///
/// PURE over the input text: the disk is `refreshFileMatches`' business, so the
/// tests can pin down the token logic without a filesystem.
pub fn fileQueryAt(text: []const u8, cursor: usize) ?struct { token_start: usize, token: []const u8 } {
    if (cursor > text.len) return null;
    // Walk back to the last `@` before the cursor; the token between them must
    // be unbroken (no spaces/newlines), or there is no mention under the
    // cursor. The token may be EMPTY: `@` alone still opens the listing.
    var i = cursor;
    while (i > 0) : (i -= 1) {
        const c = text[i - 1];
        if (c == '@') {
            // An `@` that is part of an email (`a@b`) does not count. Same rule
            // as `mentions.scan`, which is what will parse this text later: if
            // the two disagree, the user completes a path that never expands.
            if (i >= 2) {
                const prev = text[i - 2];
                if (std.ascii.isAlphanumeric(prev) or prev == '_' or prev == '.' or prev == '/') return null;
            }
            return .{ .token_start = i - 1, .token = text[i..cursor] };
        }
        if (c == ' ' or c == '\n' or c == '\t' or c == '\r') return null;
    }
    return null;
}


/// Does `haystack` start with `needle` (case-insensitive)?
pub fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (needle, 0..) |nc, i| {
        if (std.ascii.toLower(haystack[i]) != std.ascii.toLower(nc)) return false;
    }
    return true;
}

/// Command name without the slash: "/effort none|minimal|low|…" → "effort".
///
/// Autocompletion matches against this and not against the whole line: with
/// the whole line, "/e" would match the argument vocabulary too.
pub fn commandToken(key: []const u8) []const u8 {
    var k = key;
    if (k.len > 0 and k[0] == '/') k = k[1..];
    if (std.mem.indexOfAny(u8, k, " \t")) |i| k = k[0..i];
    return k;
}

test "fileQueryAt: only an unbroken @token under the cursor counts" {
    const t = "see @src/lib/edi now";
    const hit = fileQueryAt(t, 16).?;
    try std.testing.expectEqual(@as(usize, 4), hit.token_start);
    try std.testing.expectEqualStrings("src/lib/edi", hit.token);
    try std.testing.expect(fileQueryAt("a@b", 3) == null);
    try std.testing.expect(fileQueryAt("hi @one two", 11) == null);
}

test "startsWithIgnoreCase and commandToken: command vocabulary" {
    try std.testing.expect(startsWithIgnoreCase("EFFORT", "eff"));
    try std.testing.expect(!startsWithIgnoreCase("ef", "effort"));
    try std.testing.expectEqualStrings("effort", commandToken("/effort high"));
    try std.testing.expectEqualStrings("model", commandToken("model"));
}
