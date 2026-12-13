/// The end-of-turn summary line: what tools ran, which files changed, and
/// whether the code was actually checked.
///
/// Extracted from `agent.zig`. The turn counters and cache number arrive in
/// `Ctx`; `pushInfo` copies the composed strings, so no stack pointer escapes.
const std = @import("std");
const tui = @import("app").tui;
const turn_stats_mod = @import("turn_stats.zig");
const lib_duration = @import("../lib/duration.zig");
const cache_stats = @import("../cache_stats.zig");

const duration = lib_duration;
const taskloop = @import("../lib/taskloop.zig");

/// The card's first words for a turn a ceiling ended. Null for a clean end:
/// `Done` is the default the summary line already prints.
pub fn stopLabel(r: taskloop.StopReason) ?[]const u8 {
    return switch (r) {
        .budget => "Stopped · budget",
        .deadline => "Stopped · deadline",
        .ceiling => "Stopped · ceiling",
        .stalled => "Stopped · stalled",
        else => null,
    };
}

pub const Ctx = struct {
    io: std.Io,
    stats: *turn_stats_mod.TurnStats,
    ctx_used: *const fn () i64,
    cache_hit: *const fn () u8,
    /// Why the loop ended; read once when the card is composed.
    stop_reason: taskloop.StopReason = .done,
    /// User decision time at dialogs (permission/question), already measured
    /// by the Model. The card's clock excludes it: it was never work time.
    user_wait_ms: u64 = 0,
    /// The word for what the harness actually proved this turn ("tested",
    /// "typechecked", ...), or null when nothing was proven. Static text.
    proof_word: *const fn (*tui.Model) ?[]const u8,
};

pub fn pushTurnSummary(m: *tui.Model, ctx: Ctx) void {
    const s = ctx.stats;
    const now_ns = std.Io.Timestamp.now(ctx.io, .real).nanoseconds;
    const ms = s.elapsedMs(now_ns) -| ctx.user_wait_ms;

    // CAREFUL: `pushInfo` (which COPIES) and not `pushInfoOwned`.
    // `pushInfoOwned` TAKES OWNERSHIP of the text and frees it in
    // `Model.deinit`, so handing it a pointer to a STACK buffer leaves the
    // pending queue with a pointer to a frame that dies when this function
    // returns: the next draw paints freed memory (SIGSEGV in
    // `ensureParaHeights`) and the exit would be an "Invalid free".
    // A finished checklist has done its job: it goes off the row above the
    // input, and the history keeps the full list. Without this the block stayed
    // for the rest of the session — "the plan is always there" — and it is the
    // one row of chrome that survives a completed task on its own.
    const plan_now = m.planCopy();
    if (plan_now.allDone()) m.clearPlan();

    // The closing card: ONE paragraph, because the old shape (a Done line, a
    // blank row, a detail line) read as three unrelated notices. In quiet
    // output an ordinary answer still ends with no card at all — only a turn
    // that changed something earns one. Verbose keeps its always-on line,
    // now as the card's first line.
    // A ceiling-stopped turn always earns its card, even in quiet output with
    // nothing written: it did not finish what it promised, and silence reads
    // as a hang. The label names the wall so /retry or the env fix is obvious.
    const stopped_label = stopLabel(ctx.stop_reason);
    if (m.quiet_output and stopped_label == null and s.files.items.len == 0 and s.yolo_open.items.len == 0 and s.denied == 0) return;
    {
        var card_buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&card_buf);
        if (m.quiet_output or stopped_label != null) {
            var dur_buf: [24]u8 = undefined;
            const dur = duration.format(&dur_buf, ms);
            if (stopped_label) |label| {
                w.print("{s} · {s} · {d} tool{s}", .{ label, dur, s.tools, if (s.tools == 1) "" else "s" }) catch return;
            } else {
                w.print("Done · {s} · {d} tool{s}", .{ dur, s.tools, if (s.tools == 1) "" else "s" }) catch return;
            }
            if (s.denied > 0) w.print(" · {d} denied", .{s.denied}) catch {};
            const hit = ctx.cache_hit();
            if (hit > 0) w.print(" · {d}% cached", .{hit}) catch {};
            if (stopped_label != null and ctx.ctx_used() > 0) {
                w.print(" · ~{d}k tokens", .{@divTrunc(ctx.ctx_used() + 500, 1000)}) catch {};
            }
        } else {
            var line_buf: [256]u8 = undefined;
            const line = s.summaryLine(&line_buf, ms, ctx.ctx_used(), ctx.cache_hit()) catch return;
            w.writeAll(line) catch return;
        }
        if (s.files.items.len > 0) {
            var detail_buf: [512]u8 = undefined;
            const detail = s.detailLine(&detail_buf) catch "";
            w.writeAll("\nFiles: ") catch {};
            w.writeAll(detail) catch {};
            if (s.lines_added > 0 or s.lines_removed > 0) {
                w.print(" (+{d} \u{2212}{d})", .{ s.lines_added, s.lines_removed }) catch {};
            }
            w.writeAll(" · /file board") catch {};
        }
        if (ctx.proof_word(m)) |word| {
            w.print("\nEvidence: {s}", .{word}) catch {};
        }
        m.pushInfo(w.buffered());
    }

    // The questions nobody answered, in the summary.
    //
    // The model is TOLD to mention them in its own answer, and it usually
    // does. But "usually" is not a guarantee, and the one thing the user has
    // to act on is exactly the thing the model might forget: a question that
    // nobody was asked and nobody mentions is a question that is lost.
    if (s.yolo_open.items.len > 0) {
        var ybuf: [256]u8 = undefined;
        const y = s.yoloOpenLine(&ybuf) catch return;
        if (y.len > 0) {
            if (m.quiet_output) m.pushFeedback(y) else m.pushInfo(y);
        }
    }
}

/// Cache hit-rate of the session, rounded (0 = no data).
pub fn cacheHitPct(stats: cache_stats.CacheStats) u8 {
    const r = stats.hitRatePct();
    if (r <= 0) return 0;
    return @intFromFloat(std.math.clamp(r, 0, 100));
}



test "cacheHitPct: no data is zero, a real rate is rounded and clamped" {
    const empty = cache_stats.CacheStats{};
    try std.testing.expectEqual(@as(u8, 0), cacheHitPct(empty));
}
