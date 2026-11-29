/// A one-line excerpt of a compaction summary for the transcript.
///
/// Extracted from `agent.zig`. Pure: no compaction state, no `Model`.
const std = @import("std");

/// A single-line excerpt of a compaction summary for the transcript.
/// Picks the first non-empty line, strips common bullet markers, and truncates
/// on a UTF-8 boundary so the info line stays compact and honest.
pub fn compactSummaryExcerpt(summary: []const u8) []const u8 {
    var i: usize = 0;
    while (i < summary.len) {
        while (i < summary.len and (summary[i] == '\n' or summary[i] == '\r' or summary[i] == ' ' or summary[i] == '\t')) : (i += 1) {}
        if (i >= summary.len) break;
        var end = i;
        while (end < summary.len and summary[end] != '\n' and summary[end] != '\r') : (end += 1) {}
        var line = std.mem.trim(u8, summary[i..end], " \t");
        while (line.len > 0) {
            const c = line[0];
            if (c == '-' or c == '*' or c == '+' or c == '#' or c == '>' or c == '`') {
                line = std.mem.trimStart(u8, line[1..], " \t");
                continue;
            }
            if (std.ascii.isDigit(c)) {
                var j: usize = 1;
                while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
                if (j < line.len and (line[j] == '.' or line[j] == ')')) {
                    line = std.mem.trimStart(u8, line[j + 1 ..], " \t");
                    continue;
                }
            }
            break;
        }
        if (line.len > 0) {
            const max_len: usize = 120;
            if (line.len <= max_len) return line;
            var cut = max_len;
            while (cut > 0 and (line[cut] & 0xC0) == 0x80) cut -= 1;
            while (cut > 0 and line[cut - 1] != ' ' and cut > max_len * 3 / 4) cut -= 1;
            if (cut == 0 or cut < max_len * 3 / 4) {
                cut = max_len;
                while (cut > 0 and (line[cut] & 0xC0) == 0x80) cut -= 1;
            }
            return line[0..cut];
        }
        i = end;
    }
    return "";
}

test "compactSummaryExcerpt returns a single-line summary excerpt" {
    const bullets =
        \\- Goal: fix the crash in parser
        \\- Decision: keep UTF-8 boundaries
        \\- Unfinished: add a regression test
    ;
    try std.testing.expectEqualStrings(
        "Goal: fix the crash in parser",
        compactSummaryExcerpt(bullets),
    );

    const numbered = "1. First step\n2. Second step";
    try std.testing.expectEqualStrings("First step", compactSummaryExcerpt(numbered));

    const long = "This is a very long summary line that should be truncated to keep the transcript compact and readable without taking over the whole screen while still saying something honest about what was summarized.";
    const excerpt = compactSummaryExcerpt(long);
    try std.testing.expect(excerpt.len <= 120);
    try std.testing.expect(excerpt.len > 0);
    try std.testing.expect(std.unicode.utf8ValidateSlice(excerpt));

    try std.testing.expectEqualStrings("", compactSummaryExcerpt(" \n\t\n"));
}
