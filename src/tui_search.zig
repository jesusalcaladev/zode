//! Search queries and match highlighting for the transcript and file editor.
//! Split out of `tui.zig`; these are pure functions over byte offsets.
const std = @import("std");
const regex = @import("lib/regex.zig");
const textcase = @import("lib/textcase.zig");
const codeguides = @import("lib/codeguides.zig");
const vaxis = @import("vaxis");
const theme = @import("lib/theme.zig");

pub fn searchIsRegex(q: []const u8) bool {
    return q.len > 1 and q[0] == '/';
}

pub fn searchPattern(q: []const u8) []const u8 {
    return if (searchIsRegex(q)) q[1..] else q;
}

/// One occurrence as BYTE offsets into the buffer. The editor keeps these
/// ranges so `n/N`, the caret and the painted highlight all use the same hit.
pub const SearchHit = struct { start: usize, end: usize };

/// Every non-empty match of a query in `text`. Shared by the file editor's
/// hit list and by its painter: a regex and a literal query both produce the
/// same kind of range, so painting can never disagree with navigation.
/// `icase` lowercases ASCII into `gpa` (a caller arena on the paint path);
/// byte offsets are preserved, so the ranges index the ORIGINAL `text`.
pub fn searchHits(
    gpa: std.mem.Allocator,
    text: []const u8,
    query: []const u8,
    icase: bool,
    out: *std.ArrayList(SearchHit),
) void {
    if (query.len == 0) return;
    var hay = text;
    var needle = searchPattern(query);
    var hay_copy: ?[]u8 = null;
    var needle_copy: ?[]u8 = null;
    defer if (hay_copy) |h| gpa.free(h);
    defer if (needle_copy) |n| gpa.free(n);
    if (icase) {
        hay_copy = std.ascii.allocLowerString(gpa, text) catch null;
        needle_copy = std.ascii.allocLowerString(gpa, needle) catch null;
        if (hay_copy) |h| hay = h;
        if (needle_copy) |n| needle = n;
    }
    if (searchIsRegex(query)) {
        const re = regex.Regex.compile(needle);
        if (!re.isValid()) return;
        var pos: usize = 0;
        while (re.findFrom(hay, pos)) |m| {
            if (m.end > m.start) out.append(gpa, .{ .start = m.start, .end = m.end }) catch return;
            pos = if (m.end > pos) m.end else pos + 1;
        }
    } else {
        if (needle.len == 0) return;
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, hay, pos, needle)) |at| {
            const end = at + needle.len;
            out.append(gpa, .{ .start = at, .end = end }) catch return;
            pos = end;
        }
    }
}

/// Does a paragraph match the active query? Used by Enter (navigation); the
/// cell-level marks below use the same rule, so navigation and highlighting
/// can never disagree.
pub fn searchTextMatches(text: []const u8, query: []const u8) bool {
    if (query.len == 0) return false;
    if (searchIsRegex(query)) {
        const re = regex.Regex.compile(searchPattern(query));
        return re.find(text) != null;
    }
    return textcase.indexOf(text, query) != null;
}

/// Is the byte at `off` inside an occurrence of `query`?
/// Layout-time only (never called from the paint loop); byte offsets into the
/// segment are enough because cell graphemes keep their source offsets.
pub fn searchHitAt(text: []const u8, off: usize, query: ?[]const u8) bool {
    const q = query orelse return false;
    if (q.len == 0) return false;
    if (searchIsRegex(q)) {
        const re = regex.Regex.compile(searchPattern(q));
        var pos: usize = 0;
        while (re.findFrom(text, pos)) |hit| {
            if (hit.start == hit.end) return false; // never mark an empty span
            if (off >= hit.start and off < hit.end) return true;
            if (hit.start >= off) return false;
            pos = hit.end;
        }
        return false;
    }
    var pos: usize = 0;
    while (pos + q.len <= text.len) {
        const rel = textcase.indexOf(text[pos..], q) orelse return false;
        const start = pos + rel;
        const end = start + q.len;
        if (off >= start and off < end) return true;
        if (start >= off) return false;
        pos = start + 1; // this hit ended before `off`; look at the next one
    }
    return false;
}

/// Matching brackets get the same foreground by nesting depth. Only `fg`
/// changes — bold/italic from the language highlighter survive.
pub fn bracketStyle(base: vaxis.Style, c: u8, text: []const u8, off: usize) vaxis.Style {
    if (!codeguides.isBracket(c)) return base;
    const bracket_palette = [_]vaxis.Style{ theme.code_kw, theme.code_type, theme.code_str, theme.code_num };
    var st = base;
    st.fg = bracket_palette[codeguides.bracketLevelAt(text, off) % bracket_palette.len].fg;
    return st;
}

test "searchIsRegex and searchPattern: a leading slash selects a regex" {
    try std.testing.expect(searchIsRegex("/foo_[0-9]+"));
    try std.testing.expect(!searchIsRegex("foo"));
    try std.testing.expectEqualStrings("foo_[0-9]+", searchPattern("/foo_[0-9]+"));
    try std.testing.expectEqualStrings("foo", searchPattern("foo"));
}

test "searchHits: literal and regex queries agree on byte offsets" {
    const text = "foo_1 bar_2 foo_3";
    var literal: std.ArrayList(SearchHit) = .empty;
    defer literal.deinit(std.testing.allocator);
    searchHits(std.testing.allocator, text, "foo", false, &literal);
    try std.testing.expectEqual(@as(usize, 2), literal.items.len);
    try std.testing.expectEqualStrings("foo", text[literal.items[0].start..literal.items[0].end]);

    var re: std.ArrayList(SearchHit) = .empty;
    defer re.deinit(std.testing.allocator);
    searchHits(std.testing.allocator, text, "/[a-z]+_[0-9]", false, &re);
    try std.testing.expectEqual(@as(usize, 3), re.items.len);
}

test "searchHitAt: an offset inside a match is marked, a gap is not" {
    const text = "foo_1 bar_2";
    try std.testing.expect(searchHitAt(text, 2, "foo_1"));
    try std.testing.expect(!searchHitAt(text, 6, "foo_1"));
    try std.testing.expect(!searchHitAt(text, 2, "/nope_[0-9]+"));
}

test "searchTextMatches: case-insensitive literals, compiled regexes" {
    const text = "foo_1 bar_2";
    try std.testing.expect(searchTextMatches(text, "FOO"));
    try std.testing.expect(searchTextMatches(text, "/bar_[0-9]+"));
    try std.testing.expect(!searchTextMatches(text, ""));
}
