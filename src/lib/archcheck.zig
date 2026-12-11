//! Layering rules, as a test instead of a convention.
//!
//! `AGENTS.md` says `src/lib/` is pure and testable (no TUI) and that `src/agent/`
//! modules are pieces of `agent.zig`, not a second app that imports its root
//! back. Both are easy to violate with one convenient `@import`, and a cycle or a
//! TUI dependency in `lib/` compiles fine until the day it makes a pure module
//! untestable. This walks the real tree and fails with file:line.
//!
//! The rule is a NEEDLE search and not a parser on purpose: an import is a
//! literal string in this codebase, and a parser would be a second thing to keep
//! correct. False positives are avoided by matching the exact import text.

const std = @import("std");

pub const Rule = struct {
    dir: []const u8,
    forbidden: []const []const u8,
};

pub const rules = [_]Rule{
    // The pure layer never reaches the TUI. `vaxis` is allowed: markdown,
    // highlight and theme use its Style types.
    .{ .dir = "src/lib", .forbidden = &.{
        "@import(\"app\")",
        "@import(\"../tui.zig\")",
    } },
    // A module split out of agent.zig must not import agent.zig back: that is a
    // cycle, and Zig resolves it by making the split pointless.
    .{ .dir = "src/agent", .forbidden = &.{
        "@import(\"../agent.zig\")",
    } },
};

fn collectZigFiles(
    arena: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = try std.fs.path.join(arena, &.{ dir_path, entry.name });
        switch (entry.kind) {
            .directory => try collectZigFiles(arena, io, child, out),
            .file => if (std.mem.endsWith(u8, entry.name, ".zig")) try out.append(arena, child),
            else => {},
        }
    }
}

/// The first forbidden needle in one file, with its line, or null.
pub fn violationIn(data: []const u8, forbidden: []const []const u8) ?struct { needle: []const u8, line: usize } {
    for (forbidden) |needle| {
        if (std.mem.indexOf(u8, data, needle)) |at| {
            return .{ .needle = needle, .line = std.mem.count(u8, data[0..at], "\n") + 1 };
        }
    }
    return null;
}

test "layering: lib never imports the TUI, agent modules never import the agent root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    for (rules) |rule| {
        var files: std.ArrayList([]const u8) = .empty;
        try collectZigFiles(arena, io, rule.dir, &files);
        // A walk that found nothing would pass for the wrong reason.
        try std.testing.expect(files.items.len > 0);
        for (files.items) |path| {
            const data = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 * 1024 * 1024));
            if (violationIn(data, rule.forbidden)) |v| {
                std.debug.print("layering violation: {s}:{d} uses {s}\n", .{ path, v.line, v.needle });
                return error.LayeringViolation;
            }
        }
    }
}

test "layering: the needle match reports the line and ignores prose mentions" {
    const forbidden = [_][]const u8{ "@import(\"app\")"};
    const data = "const a = 1;\n// not an import: app\nconst tui = @import(\"app\").tui;\n";
    const v = violationIn(data, &forbidden).?;
    try std.testing.expectEqual(@as(usize, 3), v.line);
    try std.testing.expect(violationIn("const tui = @import(\"../tui.zig\");\n", &forbidden) == null);
}
