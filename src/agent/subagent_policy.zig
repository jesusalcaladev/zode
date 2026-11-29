/// Pure policy for subagent batches: where a consecutive run ends and how many
/// workers may be in flight.
///
/// Extracted from `agent.zig`. This is the DECISION that makes subagents
/// parallel, and it has no IO or agent globals.
const std = @import("std");
const tui = @import("app").tui;
const turn_types = @import("turn_types.zig");

const Call = turn_types.TurnCtx.Call;

pub fn taskBatchEnd(calls: []const Call, from: usize) usize {
    var jt = from + 1;
    while (jt < calls.len and std.mem.eql(u8, calls[jt].name, "task")) jt += 1;
    return jt;
}

/// How many subagents run at the same time.
///
/// Not "all of them": each one is a full streaming request against the same key,
/// so a model that asks for six at once turns one turn into six parallel streams
/// and meets the rate limit of whichever provider answers first. Three is enough
/// to make the common case ("look in three places at the same time") one round
/// trip instead of three, and small enough not to be a self-inflicted 429.
///
/// `ZODE_TASK_PARALLEL` overrides it, and `1` restores the serial behaviour.
pub const default_task_parallel: usize = 3;

/// How many times a subagent retries a retryable error before giving up.
///
/// Fewer than the main turn's three, and on purpose: the main turn has a user's
/// attention to spend on a slow answer and a report to make; a subagent that is one
/// of three in parallel should get out of the way quickly rather than hold its slot
/// through three backoffs that the other two are also sitting in.
pub const subagent_retry_attempts: usize = 2;

pub fn taskParallelLimit(m: *tui.Model) usize {
    const override = m.taskParallelLimit();
    if (override > 0) return override;
    const raw: []const u8 = if (m.environ) |e| (e.get("ZODE_TASK_PARALLEL") orelse return default_task_parallel) else return default_task_parallel;
    const n = std.fmt.parseInt(usize, std.mem.trim(u8, raw, " "), 10) catch return default_task_parallel;
    return @max(1, @min(n, 8));
}

test "subagents: consecutive task calls form ONE batch (that is what parallelizes)" {
    const calls = [_]Call{
        .{ .id = "1", .name = "task", .args_json = "{}" },
        .{ .id = "2", .name = "task", .args_json = "{}" },
        .{ .id = "3", .name = "task", .args_json = "{}" },
    };
    // Three searches that do not depend on each other: one batch, so one round
    // trip instead of three sequential ones.
    try std.testing.expectEqual(@as(usize, 3), taskBatchEnd(&calls, 0));

    // A `write` in the middle ends the batch: after a write the world changed,
    // and a search issued before it may be answering a question that no longer
    // exists.
    const mixed = [_]Call{
        .{ .id = "1", .name = "task", .args_json = "{}" },
        .{ .id = "2", .name = "task", .args_json = "{}" },
        .{ .id = "3", .name = "write", .args_json = "{}" },
        .{ .id = "4", .name = "task", .args_json = "{}" },
    };
    try std.testing.expectEqual(@as(usize, 2), taskBatchEnd(&mixed, 0));
    try std.testing.expectEqual(@as(usize, 4), taskBatchEnd(&mixed, 3));

    // A single one is its own batch (and takes the serial path).
    const one = [_]Call{.{ .id = "1", .name = "task", .args_json = "{}" }};
    try std.testing.expectEqual(@as(usize, 1), taskBatchEnd(&one, 0));

    // The cap is a real number with a real range: N subagents are N streaming
    // requests against one key.
    try std.testing.expectEqual(@as(usize, 3), default_task_parallel);
    try std.testing.expect(default_task_parallel >= 1 and default_task_parallel <= 8);
}

test "subagents: session parallel limit overrides auto and can return to auto" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();

    try std.testing.expectEqual(@as(u8, 0), m.taskParallelLimit());
    try std.testing.expectEqual(@as(usize, default_task_parallel), taskParallelLimit(&m));
    m.setTaskParallelLimit(6);
    try std.testing.expectEqual(@as(u8, 6), m.taskParallelLimit());
    try std.testing.expectEqual(@as(usize, 6), taskParallelLimit(&m));
    m.setTaskParallelLimit(0);
    try std.testing.expectEqual(@as(usize, default_task_parallel), taskParallelLimit(&m));
}
