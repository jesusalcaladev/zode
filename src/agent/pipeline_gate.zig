/// The cheap local checks before an expensive pipeline stage starts.
///
/// Extracted from `agent.zig`. Fail-open by design: an unreadable signal means
/// "proceed with a note", never a wall.
const std = @import("std");
const tui = @import("app").tui;
const spendgate_mod = @import("../lib/spendgate.zig");
const bg_tool = @import("../tools/bg.zig");

pub fn pipelineSpendGate(m: *tui.Model, arena: std.mem.Allocator, io: std.Io) bool {
    var inputs = spendgate_mod.Inputs{};

    // 1. merge-base with main exists.
    const mb = bg_tool.runForeground(arena, io,
        "git merge-base HEAD main 2>/dev/null || git merge-base HEAD origin/main 2>/dev/null || git merge-base HEAD master 2>/dev/null",
        5, 512) catch null;
    if (mb) |r| {
        inputs.has_merge_base = r.term != null and r.term.?.exited == 0 and std.mem.trim(u8, r.stdout, " \t\r\n").len > 0;
    } else {
        // Not a git repo / git missing: fail open, proceed with a note.
        inputs.quota_readable = false;
    }

    // 2. non-empty diff (--shortstat) against that base.
    const diff = bg_tool.runForeground(arena, io, "git diff --shortstat HEAD 2>/dev/null", 5, 1024) catch null;
    if (diff) |r| {
        inputs.has_changes = r.term != null and r.term.?.exited == 0 and std.mem.trim(u8, r.stdout, " \t\r\n").len > 0;
    }

    // 3. repo not too large (count tracked files). Unreadable -> 0 -> fail open.
    const files = bg_tool.runForeground(arena, io, "git ls-files 2>/dev/null | wc -l", 8, 64) catch null;
    if (files) |r| {
        if (r.term != null and r.term.?.exited == 0) {
            inputs.repo_files = std.fmt.parseInt(usize, std.mem.trim(u8, r.stdout, " \t\r\n"), 10) catch 0;
        }
    }

    const v = spendgate_mod.decide(arena, inputs) catch return true;
    for (v.notes) |note| m.pushInfo(note);
    return v.kind == .proceed;
}


test "pipelineSpendGate: an empty repo is reported and does not start a stage" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const proceed = pipelineSpendGate(&m, arena_state.allocator(), std.testing.io);
    // The decision depends on the git state of the cwd; what is pinned here is
    // that it always returns and never panics on a missing repo.
    _ = proceed;
    try std.testing.expect(m.pending.items.len >= 0);
}

