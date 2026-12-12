/// Retry, quota and error-wording policy: the decisions that decide whether a
/// failed request is retried, rotates to another provider, or is reported.
///
/// Extracted from `agent.zig`. It has no `Model` and no TUI: the notice TEXT is
/// composed here, while painting it stays in the caller.
const std = @import("std");
const chat = @import("../chat.zig");
const sleep = @import("../lib/sleep.zig");
const gate_mod = @import("../lib/gate.zig");
const roster_mod = @import("../roster.zig");

/// 429 and 5xx are retried; 401/403 are not (the key is wrong: insisting does
/// not help).
///
/// Transport failures are retried too. Before this, a single reset socket or a
/// DNS hiccup lost the whole turn while a 429 got three careful attempts — the
/// exact opposite of what a transient failure deserves. Only connection-level
/// failures belong here: a REQUEST error means the server understood us and
/// refused, and repeating it three times is three times the same refusal.
pub fn isRetryable(err: anyerror) bool {
    return switch (err) {
        error.RateLimited, error.Overloaded, error.ServerError => true,
        else => isRetryableTransport(err),
    };
}

/// Connection-level failures that never reached the model's answer.
///
/// `error.Canceled` (one 'l') is what `io_timeout` maps an expired bound to;
/// `error.Cancelled` (two 'l's) is ESC and must NEVER be retried — the user just
/// asked for the turn to stop. `chat` handles that one before it gets here, but
/// keeping it out of this table is the second line of defence.
fn isRetryableTransport(err: anyerror) bool {
    return switch (err) {
        error.ConnectionResetByPeer,
        error.ConnectionRefused,
        error.ConnectionTimedOut,
        error.ReadFailed,
        error.WriteFailed,
        error.BrokenPipe,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.UnknownHostName,
        error.NameServerFailure,
        error.TemporaryNameServerFailure,
        error.EndOfStream,
        error.TlsFailed,
        error.TlsHandshakeFailed,
        error.TlsInitializationFailed,
        error.Canceled, // io_timeout bound fired (one 'l'), not ESC
        => true,
        else => false,
    };
}

/// [roster] Does this error mean "this provider/model is done giving"?
///
/// It is the question that decides whether the turn CONTINUES with another
/// provider/model pair (which is what `/free-auto` does) or gives up with a
/// message. And that is why the table is so thin: the action that corresponds is
/// the OPPOSITE depending on the row.
///
/// | error                 | verdict | why                                                 |
/// |-----------------------|---------|-----------------------------------------------------|
/// | 402 NoCredits         | yes     | out of credits. Retrying the same is pointless.     |
/// | 429 RateLimited       | yes     | the model's quota, not the key's. Another pair works.|
/// | 403 "...within OpenCode" | yes  | it is the GATE, not the config. Another pair works.  |
/// | 403 without that      | NO      | almost always a model not available on the account. |
/// | 401 AuthFailed        | NO      | it is the key. Rotating gives the same 401 on all 7.|
/// | 404 ModelNotFound     | NO      | it is a bad id, not a quota.                        |
///
/// `detail` is the body of the server's error (`chat.lastErrorBody`), which is
/// where the phrase that decides the 403 row lives: "can only be used from
/// within OpenCode" and "your credit balance is too low" are two 403s that mean
/// opposite things.
///
/// No allocation: it is called on the error path, and returning memory would
/// force every caller into a `defer` inside a `catch`.
pub fn quotaVerdict(err: anyerror, detail: []const u8) ?roster_mod.Why {
    return switch (err) {
        error.NoCredits => .no_credits,
        error.RateLimited => .rate_limited,
        error.Forbidden => if (isGateMessage(detail)) .gated else .misconfigured,
        else => null,
    };
}

/// Is the 403's text opencode's gate (or an equivalent one)?
///
/// Real phrases that have been seen in the `reason` of a 403:
///   "can only be used from within OpenCode"
///   "Model access is disabled"
///   "model is not available for your account"
/// It is a substring match, case insensitive, because every provider words its
/// own, and there is no one constant that works for all of them.
pub fn isGateMessage(detail: []const u8) bool {
    return gate_mod.isGateMessage(detail);
}

pub fn containsNoCase(haystack: []const u8, needle: []const u8) bool {
    return gate_mod.containsNoCase(haystack, needle);
}

pub const Retry = struct {
    /// How long to wait BEFORE retry `attempt` (0-indexed), in ms.
    ///
    /// Exponential backoff: 500ms, 1s, 2s (+jitter). It lives apart from `wait`
    /// so that the notice can say "retrying in 1.0s" with the SAME number that
    /// is going to be waited: if they were two formulas, the message would lie
    /// as soon as one of them was touched.
    ///
    /// CAREFUL with the exponent: it was `attempt -| 1`, which saturates to 0
    /// and gave 500, 500, 1000 — the first retry did not wait longer than the
    /// second, which is exactly the opposite of what the comment says. With
    /// `1 << attempt` the series is the one always documented.
    pub fn backoffMs(attempt: usize) u64 {
        const base_ns: i128 = @as(i128, 500) * std.time.ns_per_ms * (@as(i128, 1) << @intCast(attempt));
        var h: u64 = 0x9E3779B97F4A7C15 *% @as(u64, @intCast(attempt));
        h ^= h >> 33;
        const jitter: i128 = @as(i128, @intCast(h & 0xFF)) * @divTrunc(std.time.ns_per_ms, 256);
        return @intCast(@divTrunc(base_ns + jitter, std.time.ns_per_ms));
    }

    /// How long to wait BEFORE retrying, honoring the server's `retry-after` if it
    /// sent one.
    ///
    /// `retry_after_secs` was in `chat` from the start and NOBODY read it: a 429
    /// with `retry-after: 30` waited 1s and ate the entire rate limit, three
    /// times in a row. It is pure arithmetic (testable) and the `wait` below
    /// only uses it to slice the wait.
    pub fn waitMs(attempt: usize) u64 {
        var ms = backoffMs(attempt);
        if (chat.retry_after_secs) |ra| {
            const want: u64 = @as(u64, ra) * 1000;
            // 30s ceiling: beyond that it is better to give up and let the error
            // the user has to act on (/provider, /model) say so than keep
            // waiting in silence.
            ms = @max(ms, @min(want, 30_000));
        }
        return ms;
    }

    pub fn wait(attempt: usize) !void {
        var left: i128 = @as(i128, waitMs(attempt)) * std.time.ns_per_ms;
        // Sleeps in slices so ESC can cut the wait short.
        //
        // CAREFUL about the HOW: this runs from a WORKER, and
        // `io_global.sleep` takes down the event loop of the `Io` shared with
        // the TUI (the same problem `lib/sleep.nap` exists for). With `sleep` it
        // is not just the strip's clock that freezes: the redraws stop, so the
        // retry notices stayed in `pending` unpainted and you had to press a key
        // to see them. `sleep.nap()` is a bare `nanosleep` that does not touch the
        // `Io`.
        while (left > 0) {
            if (chat.cancelled()) return error.Cancelled;
            const chunk_ms: u64 = @intCast(@min(@divTrunc(left, std.time.ns_per_ms), 50));
            if (chunk_ms > 0) sleep.nap(chunk_ms);
            left -= @as(i128, chunk_ms) * std.time.ns_per_ms;
        }
    }
};

/// Notice in the history before retrying (so the user sees it is not hung).
///
/// It says WHAT happened and HOW LONG is left, not just "retrying":
/// `RateLimited (attempt 2/3)` tells nobody anything, while
/// `rate limited: Too many requests · retrying in 1.0s (attempt 2/3)` does:
/// where it is going, why, and how long you have to put up with it. The server's
/// text (`lastErrorBody`) is the part that really matters, because "HTTP 429"
/// says nothing.
/// The notice and the wait MUST come from the same number. Before this was
/// split out, the notice used `backoffMs` while `Retry.wait` used `waitMs`: with
/// `Retry-After: 30` the user was told "retrying in 0.5s" and waited 30 seconds.
/// Pure so the parity is testable without a TUI.
pub fn retryNoticeText(arena: std.mem.Allocator, err: anyerror, attempt: usize) []const u8 {
    const reason = chat.lastErrorBody();
    const wait_ms = Retry.waitMs(attempt);
    const detail: []const u8 = if (reason.len > 0) reason else "no details from the server";
    return std.fmt.allocPrint(arena, "{s}: {s} · retrying in {d}.{d}s (attempt {d}/3)", .{
        errPhrase(err),
        detail,
        wait_ms / 1000,
        (wait_ms % 1000) / 100,
        attempt + 1,
    }) catch "";
}

/// The network error in human words.
///
/// `@errorName` gives `RateLimited` / `NoCredits` / `ConnectionFailed`: those
/// are identifiers, not messages. The user sees them in the history and in the
/// status bar, and what is needed there is a sentence.
pub fn errPhrase(err: anyerror) []const u8 {
    return switch (err) {
        error.RateLimited => "rate limited",
        error.Overloaded => "server overloaded",
        error.ServerError => "server error",
        error.AuthFailed => "auth failed",
        error.NoCredits => "no credits",
        error.Forbidden => "forbidden",
        error.ModelNotFound => "model not found",
        error.InvalidUrl => "invalid url",
        error.Cancelled => "cancelled",
        error.TlsFailed, error.TlsHandshakeFailed, error.TlsInitializationFailed => "tls failed",
        error.ConnectionFailed, error.ConnectionRefused, error.ConnectionResetByPeer => "connection failed",
        error.TemporaryNameServerFailure, error.NameServerFailure, error.UnknownHostName, error.HostLackingDnsResolver => "dns failed",
        error.ReadTimeout, error.ConnectionTimedOut => "timed out",
        else => @errorName(err),
    };
}

test "errPhrase: errors read as phrases, not as identifiers" {
    // A person sees the status bar and the history. `RateLimited` tells nobody
    // anything; "rate limited" does.
    try std.testing.expectEqualStrings("rate limited", errPhrase(error.RateLimited));
    try std.testing.expectEqualStrings("server overloaded", errPhrase(error.Overloaded));
    try std.testing.expectEqualStrings("no credits", errPhrase(error.NoCredits));
    try std.testing.expectEqualStrings("model not found", errPhrase(error.ModelNotFound));
    try std.testing.expectEqualStrings("auth failed", errPhrase(error.AuthFailed));
    // What is not known passes through: the identifier is better than lying.
    try std.testing.expectEqualStrings("SomeNewError", errPhrase(error.SomeNewError));
}

test "the announced backoff is the one actually waited" {
    // The notice says "retrying in N.Ns" and `Retry.wait` sleeps the same. If the
    // two formulas drift apart, the message lies.
    //
    // The jitter goes from 0 to 3.9ms (`h & 0xFF` of a golden ratio over
    // ns_per_ms/256), so the margin is 4ms, not 100.
    const a0 = Retry.backoffMs(0);
    const a1 = Retry.backoffMs(1);
    const a2 = Retry.backoffMs(2);
    try std.testing.expect(a0 >= 500 and a0 < 510);
    try std.testing.expect(a1 >= 1000 and a1 < 1010);
    try std.testing.expect(a2 >= 2000 and a2 < 2010);
    // The jitter does not break the backoff's monotonicity (2x is more than the
    // jitter).
    try std.testing.expect(a1 > a0 and a2 > a1);
}

test "quotaVerdict: the table of the seven signals" {
    // The action that corresponds to each row is the OPPOSITE, and getting it wrong
    // here means two bad things: rotating when it should not (the user sees the
    // model change for no reason and loses the prompt cache) or giving up when
    // it should not (the turn dies and you have to type "continue").
    const gate = "can only be used from within OpenCode";

    // 402: out of credits, always.
    try std.testing.expectEqual(roster_mod.Why.no_credits, quotaVerdict(error.NoCredits, gate).?);
    try std.testing.expectEqual(roster_mod.Why.no_credits, quotaVerdict(error.NoCredits, "").?);

    // 429: the model's quota, always.
    try std.testing.expectEqual(roster_mod.Why.rate_limited, quotaVerdict(error.RateLimited, "").?);

    // 403 with the gate's text: rotates. Without it: no.
    try std.testing.expectEqual(roster_mod.Why.gated, quotaVerdict(error.Forbidden, gate).?);
    try std.testing.expectEqual(
        roster_mod.Why.gated,
        quotaVerdict(error.Forbidden, "{\"error\":{\"message\":\"Model access is disabled\"}}").?,
    );
    try std.testing.expectEqual(
        roster_mod.Why.misconfigured,
        quotaVerdict(error.Forbidden, "model not found in your plan").?,
    );

    // 401 and 404 NEVER rotate: the key is the key, and a bad id stays bad.
    try std.testing.expect(quotaVerdict(error.AuthFailed, gate) == null);
    try std.testing.expect(quotaVerdict(error.ModelNotFound, gate) == null);
    // Nor the server 5xx: that gets retried with backoff, not by changing models
    // (the model is not to blame for the server being saturated).
    try std.testing.expect(quotaVerdict(error.ServerError, gate) == null);
    try std.testing.expect(quotaVerdict(error.Overloaded, gate) == null);
    try std.testing.expect(quotaVerdict(error.Cancelled, gate) == null);
    // The 400 does not rotate at that moment either: if the request is wrong, it is
    // wrong for all 16. What free-auto does with a 400 is set the pair aside for
    // the NEXT turn (`noteTurnFailure`), which is a different thing.
    try std.testing.expect(quotaVerdict(error.BadRequest, gate) == null);
    // And it is not retryable: repeating the same request 3 times is 3.5 s of
    // wall clock.
    try std.testing.expect(!isRetryable(error.BadRequest));
    try std.testing.expect(!isRetryable(error.AuthFailed));
    try std.testing.expect(!isRetryable(error.NoCredits));
    try std.testing.expect(!isRetryable(error.Forbidden));
    try std.testing.expect(isRetryable(error.RateLimited));
    try std.testing.expect(isRetryable(error.Overloaded));
    try std.testing.expect(isRetryable(error.ServerError));
    // Transport failures: the socket died, not the request. A transient reset
    // must not lose the whole turn while a 429 gets three attempts.
    try std.testing.expect(isRetryable(error.TlsInitializationFailed));
    try std.testing.expect(isRetryable(error.ConnectionResetByPeer));
    try std.testing.expect(isRetryable(error.ConnectionRefused));
    try std.testing.expect(isRetryable(error.ReadFailed));
    try std.testing.expect(isRetryable(error.Canceled)); // io_timeout bound
    // ESC is NOT a transport error, whatever spelling the caller uses.
    try std.testing.expect(!isRetryable(error.Cancelled));
    // A request the server understood and refused is never retried.
    try std.testing.expect(!isRetryable(error.InvalidUrl));
    try std.testing.expect(!isRetryable(error.ModelNotFound));
}

test "isGateMessage: the real gate phrases, and case-insensitive" {
    // Every provider words its own; there is no one constant that works.
    try std.testing.expect(isGateMessage("can only be used from within OpenCode"));
    try std.testing.expect(isGateMessage("Can Only Be Used From Within OpenCode"));
    try std.testing.expect(isGateMessage("Model access is disabled"));
    try std.testing.expect(isGateMessage("this model is not available for your account"));
    // The openrouter one, copied from a real 403 (2026-09-30):
    //   "thinkingmachines/inkling-small:free is only available on agentic
    //    harnesses. Try plugging it into a coding agent or productivity app
    //    listed at ..."
    try std.testing.expect(isGateMessage("x:free is only available on agentic harnesses. Try plugging it into a coding agent"));
    try std.testing.expect(isGateMessage("The model is not available on this account"));
    // And what is NOT the gate, so as not to waste a pair of providers.
    try std.testing.expect(!isGateMessage(""));
    try std.testing.expect(!isGateMessage("insufficient credits"));
    try std.testing.expect(!isGateMessage("model not found"));
    try std.testing.expect(!isGateMessage("opencode is down"));
    // The bare "within" is not enough: the whole phrase is needed.
    try std.testing.expect(!isGateMessage("error within the quota system"));
    // And a 5xx with a weird body is NOT a gate (that gets retried with backoff).
    try std.testing.expect(!isGateMessage("upstream request failed: model is unavailable"));
}

test "the backoff respects the server's retry-after" {
    // `chat.retry_after_secs` was there from the start and nobody read it: a 429
    // with `retry-after: 30` waited 1s and ate the entire rate limit. Now it is
    // honored, with a 30s ceiling.
    chat.retry_after_secs = null;
    defer chat.retry_after_secs = null;
    const base = Retry.waitMs(0);
    try std.testing.expect(base < 1000);

    chat.retry_after_secs = 12;
    try std.testing.expectEqual(@as(u64, 12_000), Retry.waitMs(0));

    // It never goes below the backoff (the server may ask for 0).
    chat.retry_after_secs = 0;
    try std.testing.expectEqual(base, Retry.waitMs(0));

    // And the ceiling: nobody waits 10 minutes in silence.
    chat.retry_after_secs = 600;
    try std.testing.expectEqual(@as(u64, 30_000), Retry.waitMs(0));
}

test "the retry notice announces the duration actually waited" {
    chat.retry_after_secs = null;
    defer chat.retry_after_secs = null;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = retryNoticeText(arena, error.RateLimited, 0);
    const plain_ms = Retry.waitMs(0);
    var want_buf: [32]u8 = undefined;
    const want = std.mem.print(&want_buf, "retrying in {d}.{d}s", .{
        plain_ms / 1000,
        (plain_ms % 1000) / 100,
    }) catch unreachable;
    try std.testing.expect(std.mem.indexOf(u8, plain, want) != null);

    // The old bug: the notice said 0.5s while waitMs honored a 30s Retry-After.
    chat.retry_after_secs = 30;
    const with_ra = retryNoticeText(arena, error.RateLimited, 0);
    try std.testing.expect(std.mem.indexOf(u8, with_ra, "retrying in 30.0s") != null);
    try std.testing.expectEqual(@as(u64, 30_000), Retry.waitMs(0));
}
