//! Link detection for rendered paragraphs. Split out of `tui.zig`; the spans
//! are byte ranges into the ORIGINAL text, so painting and clicking agree.
const std = @import("std");

const LinkSpan = struct {
    start: usize,
    end: usize,
    uri: []const u8,
};

fn isLinkChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '-', '_', '.', '~', '/', ':', '?', '#', '[', ']', '@', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '%', '=', '\\' => true,
        else => false,
    };
}

fn trimLinkEnd(text: []const u8, start: usize, end: usize) usize {
    var e = end;
    while (e > start) {
        const c = text[e - 1];
        if (c == '.' or c == ',' or c == ';' or c == ':' or c == '!' or c == '?' or c == ')' or c == ']' or c == '\'' or c == '"' or c == '>') {
            e -= 1;
            continue;
        }
        break;
    }
    return e;
}

fn isPathTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '/', '.', '_', '-', '~', ':', '@', '+', '%' => true,
        else => false,
    };
}

pub fn detectLinks(pa: std.mem.Allocator, text: []const u8) []const LinkSpan {
    var out: std.ArrayList(LinkSpan) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const at_token_start = i == 0 or std.ascii.isWhitespace(text[i - 1]) or switch (text[i - 1]) {
            '(', '[', '{', '"', '\'', '`', '<', '=', ',', ';' => true,
            else => false,
        };
        const rest = text[i..];
        if (at_token_start and (std.mem.startsWith(u8, rest, "https://") or std.mem.startsWith(u8, rest, "http://"))) {
            var e = i;
            while (e < text.len and isLinkChar(text[e]) and text[e] != '<' and text[e] != '>' and text[e] != '"') : (e += 1) {}
            e = trimLinkEnd(text, i, e);
            if (e > i + 8) {
                const uri = pa.dupe(u8, text[i..e]) catch text[i..e];
                out.append(pa, .{ .start = i, .end = e, .uri = uri }) catch {};
                i = e;
                continue;
            }
        }
        if (at_token_start and isPathTokenChar(text[i])) {
            var e = i;
            var has_slash = false;
            var dots_only = true;
            while (e < text.len and isPathTokenChar(text[e])) : (e += 1) {
                if (text[e] == '/') has_slash = true;
                if (text[e] != '.' and text[e] != '/') dots_only = false;
            }
            e = trimLinkEnd(text, i, e);
            const token = text[i..e];
            const path_like = has_slash and !dots_only and token.len > 1;
            if (path_like) {
                const uri = if (std.mem.startsWith(u8, token, "/"))
                    (std.fmt.allocPrint(pa, "file://{s}", .{token}) catch token)
                else
                    (std.fmt.allocPrint(pa, "file:{s}", .{token}) catch token);
                out.append(pa, .{ .start = i, .end = e, .uri = uri }) catch {};
                i = e;
                continue;
            }
        }
        i += 1;
    }
    return out.items;
}

pub fn linkForOffset(spans: []const LinkSpan, off: usize) ?[]const u8 {
    for (spans) |s| {
        if (off >= s.start and off < s.end) return s.uri;
    }
    return null;
}

test "detectLinks: URLs keep their byte range and trailing punctuation is trimmed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "see https://example.com/path.";
    const spans = detectLinks(a, text);
    try std.testing.expectEqual(@as(usize, 1), spans.len);
    try std.testing.expectEqualStrings("https://example.com/path", text[spans[0].start..spans[0].end]);
    try std.testing.expectEqualStrings("https://example.com/path", spans[0].uri);
}

test "detectLinks: slash-containing tokens become file links" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "edit src/tui.zig and /tmp/out.txt";
    const spans = detectLinks(a, text);
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectEqualStrings("file:src/tui.zig", spans[0].uri);
    try std.testing.expectEqualStrings("file:///tmp/out.txt", spans[1].uri);
}

test "linkForOffset: only bytes inside a span resolve to a URI" {
    const spans = [_]LinkSpan{.{ .start = 4, .end = 10, .uri = "file:x/y" }};
    try std.testing.expectEqualStrings("file:x/y", linkForOffset(&spans, 5).?);
    try std.testing.expect(linkForOffset(&spans, 10) == null);
    try std.testing.expect(linkForOffset(&spans, 3) == null);
}
