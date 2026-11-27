//! Human durations for the transcript. Raw milliseconds are a debugging unit:
//! `12400ms` is harder to scan than `12.4s`, and a timeline is read at a
//! glance. Pure so the value painted in the TUI is the value the tests check.

const std = @import("std");

/// `3ms`, `1.2s`, `2m 04s`. Never a negative or a fractional millisecond.
pub fn format(buf: []u8, ms: u64) []const u8 {
    if (ms < 1_000) return std.fmt.bufPrint(buf, "{d}ms", .{ms}) catch "0ms";
    if (ms < 60_000) {
        return std.fmt.bufPrint(buf, "{d}.{d}s", .{ ms / 1_000, (ms % 1_000) / 100 }) catch "0.0s";
    }
    const minutes = ms / 60_000;
    const seconds = (ms % 60_000) / 1_000;
    return std.fmt.bufPrint(buf, "{d}m {d:0>2}s", .{ minutes, seconds }) catch "0m 00s";
}

test "duration: milliseconds, seconds and minutes" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0ms", format(&buf, 0));
    try std.testing.expectEqualStrings("3ms", format(&buf, 3));
    try std.testing.expectEqualStrings("999ms", format(&buf, 999));
    try std.testing.expectEqualStrings("1.2s", format(&buf, 1240));
    try std.testing.expectEqualStrings("12.4s", format(&buf, 12400));
    try std.testing.expectEqualStrings("2m 04s", format(&buf, 124000));
}
