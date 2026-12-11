//! What the prompt is MADE OF, without touching it: file mentions, pasted
//! blocks, snippets, a leading command and the staged images.
//!
//! The composer keeps all of that as text plus side state. This module reads it
//! and describes it, so the UI can show "what you are about to send" as chips
//! before Enter — and so the description is testable without a terminal.
const std = @import("std");
const mentions = @import("mentions.zig");

pub const Kind = enum {
    command,
    file,
    image,
    paste,
    snippet,
};

/// One chip of the manifest.
pub const Item = struct {
    kind: Kind,
    /// Arena-owned label, already human readable ("src/a.zig:10-20").
    label: []const u8,
};

pub const Summary = struct {
    items: []const Item = &.{},
    /// Bytes the prompt will send (the text itself; pills expand later).
    bytes: usize = 0,
    /// The text starts with a `/` command.
    command: bool = false,

    pub fn countOf(self: Summary, kind: Kind) usize {
        var n: usize = 0;
        for (self.items) |it| {
            if (it.kind == kind) n += 1;
        }
        return n;
    }
};

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/';
}

/// Parses one `[Pasted #N · M lines]` pill at `at` (which points at `[`).
fn parsePill(text: []const u8, at: usize) ?struct { id: usize, lines: usize, end: usize } {
    const close = std.mem.indexOfScalarPos(u8, text, at, ']') orelse return null;
    const body = text[at..close];
    if (!std.mem.startsWith(u8, body, "[Pasted #")) return null;
    const hash = std.mem.indexOfScalar(u8, body, '#') orelse return null;
    var i = hash + 1;
    const id_start = i;
    while (i < body.len and std.ascii.isDigit(body[i])) i += 1;
    if (i == id_start) return null;
    const id = std.fmt.parseInt(usize, body[id_start..i], 10) catch return null;
    var lines: usize = 0;
    if (std.mem.indexOfPos(u8, body, i, "\u{00b7}")) |dot| {
        var j = dot + "\u{00b7}".len;
        while (j < body.len and (body[j] == ' ' or body[j] == '\t')) j += 1;
        const l_start = j;
        while (j < body.len and std.ascii.isDigit(body[j])) j += 1;
        if (j > l_start) lines = std.fmt.parseInt(usize, body[l_start..j], 10) catch 0;
    }
    return .{ .id = id, .lines = lines, .end = close + 1 };
}

/// Reads the prompt and returns its chips. `image_names` are the labels of the
/// staged images (the caller already has them; they are not text).
pub fn summarize(
    arena: std.mem.Allocator,
    text: []const u8,
    image_names: []const []const u8,
) !Summary {
    var items: std.ArrayList(Item) = .empty;
    const out = Summary{ .bytes = text.len };

    // A leading `/command`: only the first token, and only at the start.
    if (text.len > 0 and text[0] == '/') {
        var end: usize = 0;
        while (end < text.len and text[end] != ' ' and text[end] != '\n') end += 1;
        try items.append(arena, .{ .kind = .command, .label = try arena.dupe(u8, text[0..end]) });
    }

    // File mentions: the real scanner (it already knows `@path:10-20`, bare
    // `@` and the email case).
    var scanned = try mentions.scan(text);
    for (scanned.mentions[0..scanned.count]) |mn| {
        const path = mn.pathOf();
        const label = if (mn.range) |r|
            try std.fmt.allocPrint(arena, "{s}:{d}-{d}", .{ path, r.first, r.last })
        else
            try arena.dupe(u8, path);
        try items.append(arena, .{ .kind = .file, .label = label });
    }

    // Staged images: one chip each, with the name the composer shows.
    for (image_names) |name| {
        try items.append(arena, .{ .kind = .image, .label = try arena.dupe(u8, name) });
    }

    // Pasted blocks and snippets, in one pass over the text.
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '[' and std.mem.startsWith(u8, text[i..], "[Pasted #")) {
            if (parsePill(text, i)) |pill| {
                const label = if (pill.lines > 0)
                    try std.fmt.allocPrint(arena, "paste #{d} · {d} line{s}", .{ pill.id, pill.lines, if (pill.lines == 1) "" else "s" })
                else
                    try std.fmt.allocPrint(arena, "paste #{d}", .{pill.id});
                try items.append(arena, .{ .kind = .paste, .label = label });
                i = pill.end;
                continue;
            }
        }
        if (text[i] == ':') {
            // A snippet token: `:name`, at a word boundary.
            const boundary = i == 0 or !isTokenChar(text[i - 1]);
            var j = i + 1;
            while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_' or text[j] == '-')) j += 1;
            if (boundary and j > i + 1) {
                try items.append(arena, .{ .kind = .snippet, .label = try arena.dupe(u8, text[i..j]) });
                i = j;
                continue;
            }
        }
        i += 1;
    }

    var sum = out;
    sum.items = items.items;
    sum.command = text.len > 0 and text[0] == '/';
    return sum;
}

/// One-line, plain-text version of the summary (for logs and tests).
pub fn describe(arena: std.mem.Allocator, s: Summary) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s.items, 0..) |it, i| {
        if (i > 0) try out.appendSlice(arena, " · ");
        try out.appendSlice(arena, it.label);
    }
    return out.items;
}

// ── tests ────────────────────────────────────────────────────

const t = std.testing;

test "summarize: plain text has no chips" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const s = try summarize(arena_state.allocator(), "just a sentence", &.{});
    try t.expectEqual(@as(usize, 0), s.items.len);
    try t.expectEqual(@as(usize, 15), s.bytes);
    try t.expect(!s.command);
}

test "summarize: a file mention keeps its line range" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try summarize(arena, "review @src/tui.zig:10-20 and @a.zig please", &.{});
    try t.expectEqual(@as(usize, 2), s.countOf(.file));
    try t.expectEqualStrings("src/tui.zig:10-20", s.items[0].label);
    try t.expectEqualStrings("a.zig", s.items[1].label);
}

test "summarize: a command, a pill, a snippet and images" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try summarize(
        arena,
        "/deploy now [Pasted #3 · 120 lines] :rollback go",
        &.{ "shot.png", "clip.png" },
    );
    try t.expect(s.command);
    try t.expectEqualStrings("/deploy", s.items[0].label);
    try t.expectEqual(@as(usize, 2), s.countOf(.image));
    try t.expectEqual(@as(usize, 1), s.countOf(.paste));
    try t.expectEqual(@as(usize, 1), s.countOf(.snippet));
    try t.expectEqualStrings("paste #3 · 120 lines", s.items[3].label);
    try t.expectEqualStrings(":rollback", s.items[4].label);
}

test "summarize: a colon that is not at a boundary is not a snippet" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const s = try summarize(arena_state.allocator(), "http://x:8080 :ok", &.{});
    try t.expectEqual(@as(usize, 1), s.countOf(.snippet));
    try t.expectEqualStrings(":ok", s.items[0].label);
}

test "describe: the chips in one line" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try summarize(arena, "@a.zig [Pasted #1 · 2 lines]", &.{});
    try t.expectEqualStrings("a.zig · paste #1 · 2 lines", try describe(arena, s));
}
