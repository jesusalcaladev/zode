/// Where the last used provider/model pair lives (`~/.config/zode/last_model`).
///
/// Extracted from `agent.zig`. The file format and the path are pure; the
/// writes that need `io` and the global model state stay in the facade.
const std = @import("std");

/// Where the habit lives. Not in `config.json`: that file is the person's
/// (hand-written, meant to be versioned) — zode writing its own state into it
/// would rewrite what the user edits.
pub fn filePath(buf: []u8, env: ?*const std.process.Environ.Map) ?[]const u8 {
    const e = env orelse return null;
    const home = e.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.mem.print(buf, "{s}/.config/zode/last_model", .{home}) catch null;
}

/// The file's two lines: provider, then model. An empty model line is honest —
/// "the provider changed and no model is resolved yet" — and `parse`
/// restores nothing for it.
pub fn text(buf: []u8, provider: []const u8, model: []const u8) ?[]const u8 {
    if (provider.len == 0) return null;
    return std.mem.print(buf, "{s}\n{s}\n", .{ provider, model }) catch null;
}

/// The other half of the round trip. Anything malformed answers "nothing to
/// restore", which is the same degradation as no file at all.
pub const Last = struct { provider: []const u8 = "", model: []const u8 = "" };

pub fn parse(data: []const u8) Last {
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    const provider = it.next() orelse return .{};
    const model = it.next() orelse return .{};
    if (provider.len == 0 or model.len == 0) return .{};
    return .{ .provider = provider, .model = model };
}

test "lastModelText/parseLastModel: the round trip, and the garbage it refuses" {
    var buf: [296]u8 = undefined;
    const written = text(&buf, "opencode", "kimi-k2.6").?;
    const back = parse(written);
    try std.testing.expectEqualStrings("opencode", back.provider);
    try std.testing.expectEqualStrings("kimi-k2.6", back.model);

    // No model line: nothing to restore.
    try std.testing.expectEqualStrings("", parse("opencode\n\n").model);
    // Half a file is not a file.
    try std.testing.expectEqualStrings("", parse("opencode").model);
    try std.testing.expectEqualStrings("", parse("").model);
    // No provider is refused at the door.
    try std.testing.expect(text(&buf, "", "x") == null);
}
