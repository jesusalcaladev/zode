/// `!cmd` lines inside a skill body: run them behind the bash permission gate
/// and substitute their stdout.
///
/// Extracted from `agent.zig`. The permission decision arrives as a function
/// pointer so this module never reads the agent's allowlist globals.
const std = @import("std");
const bg_tool = @import("../tools/bg.zig");

/// Cap on the output of a `!cmd` run from inside a skill. A skill is a set of
/// instructions, not a script runner, and a command that prints megabytes drowns
/// the skill itself.
pub const skill_cmd_cap = 16 * 1024;

/// Expands `!cmd` lines inside a skill body: each command is run (behind Phase 6
/// bash permissions) and its stdout replaces the `!cmd` line.
///
/// Returns `body` unchanged when there is no `!cmd` line (no copy, no alloc).
/// Otherwise returns a slice allocated in `arena`; the caller consumes it
/// immediately and the tool result copies it, so the slice outliving this call
/// is not a problem.
pub fn expandSkillCommands(
    body: []const u8,
    io: std.Io,
    arena: std.mem.Allocator,
    bash_allowed: *const fn ([]const u8) bool,
) ![]const u8 {
    // Fast path: no `!` at the start of any line.
    var i: usize = 0;
    var has_cmd = false;
    while (i < body.len) {
        if (body[i] == '!' and (i == 0 or body[i - 1] == '\n')) {
            has_cmd = true;
            break;
        }
        i += 1;
    }
    if (!has_cmd) return body;

    var out: std.ArrayList(u8) = .empty;
    // Buffer lives in `arena`; no deinit here so the returned slice stays valid
    // until the caller's arena dies (the tool result copies it).
    var expanded = false;
    var last: usize = 0;
    i = 0;
    while (i < body.len) {
        if (body[i] == '!' and (i == 0 or body[i - 1] == '\n')) {
            var j = i + 1;
            while (j < body.len and body[j] != '\n') j += 1;
            const cmd_line = body[i + 1 .. j];
            const cmd = std.mem.trim(u8, cmd_line, " \t\r\n");
            if (last < i) try out.appendSlice(arena, body[last..i]);
            expanded = true;
            // Phase 6 permissions: the command runs only if bash is always
            // allowed or this exact command matches a persisted prefix.
            if (bash_allowed(cmd)) {
                const fg = bg_tool.runForeground(arena, io, cmd, 30, skill_cmd_cap) catch {
                    try out.appendSlice(arena, "[command failed: ");
                    try out.appendSlice(arena, cmd);
                    try out.appendSlice(arena, "]\n");
                    last = j + 1;
                    i = last;
                    continue;
                };
                try out.appendSlice(arena, fg.stdout);
                // `fg.stdout`/`fg.stderr` live in `arena`, reclaimed when the
                // caller's arena dies; no separate deinit here.
            } else {
                try out.appendSlice(arena, "[permission required: ");
                try out.appendSlice(arena, cmd);
                try out.appendSlice(arena, "]\n");
            }
            last = j + 1;
            i = last;
            continue;
        }
        i += 1;
    }
    if (last < body.len) try out.appendSlice(arena, body[last..]);
    if (!expanded) return body;
    return out.items;
}

fn noBash(_: []const u8) bool {
    return false;
}

test "expandSkillCommands: no !cmd returns the body untouched (no copy)" {
    const body: []const u8 = "just some instructions";
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try expandSkillCommands(body, std.testing.io, arena_state.allocator(), noBash);
    try std.testing.expect(got.ptr == body.ptr);
}

test "expandSkillCommands: !cmd without bash permission shows the marker and does not run" {
    const body = "!cat /tmp/does-not-exist-marker.txt\nand continue\n";
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try expandSkillCommands(body, std.testing.io, arena_state.allocator(), noBash);
    try std.testing.expect(std.mem.indexOf(u8, got, "!cat") == null);
    try std.testing.expect(std.mem.indexOf(u8, got, "[permission required") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "and continue") != null);
}
