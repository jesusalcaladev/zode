//! Pure formatting helpers behind the slash commands. Split out of
//! `commands.zig`; every function here is over plain values, not Model state.
const std = @import("std");
const cost_mod = @import("lib/cost.zig");
const selfupdate = @import("lib/selfupdate.zig");

/// Commands whose whole output is a report about the harness, not a model
/// result. Their `.info` lines are collected and shown in one read-only picker
/// so they never become transcript paragraphs. Tool results (/diff, /cost)
/// and model summaries are deliberately NOT in this list.
pub fn chromeCaptureTitle(cmd: []const u8) ?[]const u8 {
    const names = [_][]const u8{
        "status", "doctor", "diag", "usage", "agents", "mcp", "sandbox",
        "skills", "plugin", "keybinds", "release-notes", "cache",
        "permissions", "hooks",
    };
    for (names) |name| {
        if (std.mem.eql(u8, cmd, name)) return name;
    }
    return null;
}

pub fn formatTokenCount(buf: []u8, value: i64) []const u8 {
    // The grouping lives in `lib/cost.zig` now that `/cost` writes the same
    // numbers: two renderings of a token count in two commands is how one of them
    // ends up with a format the other does not have.
    return cost_mod.groupDigits(buf, value);
}

/// Draws a horizontal progress bar: 20 cells wide at eighth-cell
/// resolution (█ full, a fractional block for the remainder), ░ = empty.
/// `pct` is 0..100. Returns the rendered bytes (no trailing newline).
pub fn renderProgressBar(pct: u8, out: []u8) []const u8 {
    const eighths: usize = @min(@as(usize, 160), @as(usize, @intFromFloat(@as(f64, @floatFromInt(pct)) * 1.6)));
    const full: usize = eighths / 8;
    const rem: usize = eighths % 8;
    const partials = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };
    var gi: usize = 0;
    var i: usize = 0;
    while (i < full) : (i += 1) {
        if (gi + 3 > out.len) break;
        @memcpy(out[gi .. gi + 3], "█");
        gi += 3;
    }
    if (rem > 0 and i < 20 and gi + 3 <= out.len) {
        @memcpy(out[gi .. gi + 3], partials[rem]);
        gi += 3;
        i += 1;
    }
    while (i < 20) : (i += 1) {
        if (gi + 3 > out.len) break;
        @memcpy(out[gi .. gi + 3], "░");
        gi += 3;
    }
    return out[0..gi];
}

pub fn formatBytes(n: usize) []const u8 {
    // Static strings only: the screen paints this and frees nothing.
    if (n >= 10 * 1024 * 1024) return "10M";
    if (n >= 4 * 1024 * 1024) return "4M";
    if (n >= 1024 * 1024) return "1M";
    if (n >= 256 * 1024) return "256K";
    return "64K";
}

pub fn parseBytes(s: []const u8) usize {
    const mult: usize = if (std.mem.endsWith(u8, s, "M")) 1024 * 1024 else if (std.mem.endsWith(u8, s, "K")) 1024 else 1;
    const digits = if (mult == 1) s else s[0 .. s.len - 1];
    const n = std.fmt.parseInt(usize, digits, 10) catch return 1024 * 1024;
    return n * mult;
}

pub fn usageBar(pct: f64) []const u8 {
    if (pct >= 80) return "▓▓▓▓▓";
    if (pct >= 40) return "▓▓▓░░";
    if (pct > 0) return "▓░░░░";
    return "░░░░░";
}

pub fn extractReleaseSection(gpa: std.mem.Allocator, changelog: []const u8, version: []const u8) !?[]u8 {
    var needle_buf: [128]u8 = undefined;
    const is_dev = std.mem.eql(u8, version, "dev") or selfupdate.Version.parse(version) == null;
    const needle = if (is_dev)
        "## [Unreleased]"
    else blk: {
        const v = if (version.len > 0 and (version[0] == 'v' or version[0] == 'V')) version[1..] else version;
        break :blk std.mem.print(&needle_buf, "## [{s}]", .{v}) catch return null;
    };

    const start = std.mem.indexOf(u8, changelog, needle) orelse return null;
    var body_start = start;
    if (std.mem.indexOfScalarPos(u8, changelog, start, '\n')) |nl| {
        body_start = nl + 1;
    } else {
        return try gpa.dupe(u8, "");
    }

    var end = changelog.len;
    if (std.mem.indexOfPos(u8, changelog, body_start, "\n## [")) |next| {
        end = next;
    }

    const raw = std.mem.trim(u8, changelog[body_start..end], " \t\r\n");
    if (raw.len == 0) return try gpa.dupe(u8, "(no entries)");
    return try gpa.dupe(u8, raw);
}

pub fn updateErrorPhrase(err: selfupdate.InstallError) []const u8 {
    return switch (err) {
        error.AlreadyNewest => "already the newest release",
        error.NoAssetForPlatform => "this platform has no release binary",
        error.DownloadFailed => "could not download it (network, GitHub, or no release yet)",
        error.BinaryDoesNotRun => "the downloaded binary does not run here; nothing was replaced",
        error.BadChecksum => "SHA256 mismatch: the downloaded asset was not what the release published; nothing was replaced",
        error.NotWritable => "could not replace the running binary (permissions?)",
        error.UnsupportedPlatform => "no releases for this OS/arch",
    };
}

/// Group (+1 index over command groups) of each command key.
pub fn cmdGroup(key: []const u8) u8 {
    if (std.mem.eql(u8, key, "connect")) return 1;
    const k = if (key.len > 0 and key[0] == '/') key[1..] else key;
    if (std.mem.eql(u8, k, "help") or std.mem.eql(u8, k, "new") or
        std.mem.eql(u8, k, "resume") or std.mem.eql(u8, k, "yolo")) return 2;
    if (std.mem.eql(u8, k, "free-auto") or std.mem.eql(u8, k, "free")) return 3;
    if (std.mem.eql(u8, k, "model") or
        std.mem.eql(u8, k, "provider") or std.mem.eql(u8, k, "providers") or
        std.mem.eql(u8, k, "effort") or
        std.mem.eql(u8, k, "submodel") or std.mem.eql(u8, k, "task-parallel")) return 4;
    return 5;
}

/// Public wrapper for tests/external callers.
pub fn cmdGroupPublic(key: []const u8) u8 {
    return cmdGroup(key);
}

test "formatTokenCount: groups digits from the right" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1,234,567", formatTokenCount(&buf, 1234567));
    try std.testing.expectEqualStrings("42", formatTokenCount(&buf, 42));
}

test "formatBytes and parseBytes: the four UI budgets round-trip" {
    try std.testing.expectEqualStrings("64K", formatBytes(0));
    try std.testing.expectEqualStrings("256K", formatBytes(256 * 1024));
    try std.testing.expectEqualStrings("1M", formatBytes(1024 * 1024));
    try std.testing.expectEqual(@as(usize, 1024 * 1024), parseBytes("1M"));
    try std.testing.expectEqual(@as(usize, 256 * 1024), parseBytes("256K"));
}

test "renderProgressBar and usageBar: bounded gauges" {
    var out0: [80]u8 = undefined;
    var out1: [80]u8 = undefined;
    const empty = renderProgressBar(0, &out0);
    const full = renderProgressBar(100, &out1);
    try std.testing.expect(!std.mem.eql(u8, empty, full));
    try std.testing.expect(std.mem.indexOf(u8, full, "░") == null);
    try std.testing.expectEqualStrings("░░░░░", usageBar(0));
    try std.testing.expectEqualStrings("▓▓▓▓▓", usageBar(100));
    // Eighth-cell resolution: 33% is 6 full cells plus a half block, where
    // the old 5%-stepped bar painted 6 cells flat.
    var out2: [80]u8 = undefined;
    const third = renderProgressBar(33, &out2);
    try std.testing.expect(std.mem.indexOf(u8, third, "▌") != null);
    try std.testing.expect(std.mem.indexOf(u8, third, "█") == 0);
}

test "cmdGroup: the palette's five groups" {
    try std.testing.expectEqual(@as(u8, 1), cmdGroup("connect"));
    try std.testing.expectEqual(@as(u8, 2), cmdGroup("/help"));
    try std.testing.expectEqual(@as(u8, 3), cmdGroup("/free-auto"));
    try std.testing.expectEqual(@as(u8, 4), cmdGroup("/model"));
    try std.testing.expectEqual(@as(u8, 5), cmdGroup("nope"));
    try std.testing.expectEqual(cmdGroup("/model"), cmdGroupPublic("/model"));
}

test "chromeCaptureTitle: report commands are captured, tools are not" {
    try std.testing.expectEqualStrings("status", chromeCaptureTitle("status").?);
    try std.testing.expect(chromeCaptureTitle("diff") == null);
}
