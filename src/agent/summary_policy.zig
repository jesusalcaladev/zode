const SummaryBreaker = @import("../lib/summary_breaker.zig").SummaryBreaker;

pub const summary_gap: usize = 6;
pub const summary_max: usize = 3;

pub var summaries_done: usize = 0;
pub var summarized_at_iteration: usize = 0;
var summary_breaker: SummaryBreaker = .{};

pub fn tripped() bool { return summary_breaker.tripped(); }
pub fn noteSuccess() void { summary_breaker.noteSuccess(); }

pub fn maySummarize(iteration: usize) bool {
    if (summary_breaker.tripped()) return false;
    if (summaries_done == 0) return true;
    return iteration >= summarized_at_iteration + summary_gap;
}

/// A successful summary: counts toward the gap throttle and resets the
/// breaker's consecutive-failure counter.
pub fn noteSummarized(iteration: usize) void {
    summaries_done += 1;
    summarized_at_iteration = iteration;
    summary_breaker.noteSuccess();
}

/// A FAILED attempt: counts toward the gap throttle (so a failing
/// summarizer is not retried every iteration) and records the failure
/// with the breaker — WITHOUT the success reset. Counting a failure as
/// a success here used to zero the breaker's counter every time, so it
/// could never trip.
pub fn noteAttempt(iteration: usize) void {
    summaries_done += 1;
    summarized_at_iteration = iteration;
    summary_breaker.noteFailure();
}

pub fn noteFailure() void {
    summary_breaker.noteFailure();
}

pub fn resetSummaries() void {
    summaries_done = 0;
    summarized_at_iteration = 0;
    summary_breaker.reset();
}
