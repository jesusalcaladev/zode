//! JSON writer helpers for request bodies. Split out of `chat.zig`.
const std = @import("std");
const json_escape = @import("lib/json_escape.zig");

pub fn writeJsonValue(w: *std.Io.Writer, v: std.json.Value) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string, .string => |s| {
            try w.writeByte('"');
            try jsonEscape(w, s);
            try w.writeByte('"');
        },
        .array => |a| {
            try w.writeAll("[");
            for (a.items, 0..) |item, ai| {
                if (ai > 0) try w.writeAll(",");
                try writeJsonValue(w, item);
            }
            try w.writeAll("]");
        },
        .object => |o| {
            try w.writeAll("{");
            var it = o.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try w.writeAll(",");
                first = false;
                try w.writeByte('"');
                try jsonEscape(w, e.key_ptr.*);
                try w.writeAll("\":");
                try writeJsonValue(w, e.value_ptr.*);
            }
            try w.writeAll("}");
        },
    }
}

pub fn jsonEscape(w: *std.Io.Writer, s: []const u8) !void {
    try json_escape.escape(w, s);
}

test "jsonEscape: control bytes and quotes are written as JSON escapes" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try jsonEscape(&w, "a\"b\n");
    try w.flush();
    const out = w.buffered();
    try std.testing.expectEqualStrings("a\\\"b\\n", out);
}

test "writeJsonValue: scalars are written as JSON literals" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeJsonValue(&w, .null);
    try writeJsonValue(&w, .{ .bool = true });
    try writeJsonValue(&w, .{ .integer = -7 });
    try writeJsonValue(&w, .{ .string = "x" });
    try w.flush();
    try std.testing.expectEqualStrings("nulltrue-7\"x\"", w.buffered());
}
