//! One provider failure, classified once, for the request that actually failed.
//!
//! The old shape was two globals (`lastErrorBody`, `@errorName(err)` at the
//! report site): a transport failure carried no server body, so the report
//! glued the PREVIOUS request's HTTP message onto this request's TLS error.
//! The user saw `TlsInitializationFailed: Free usage limit reached…` — two
//! unrelated failures in one line. Classification here is pure and per
//! request: the caller hands in the detail captured for THIS request.

const std = @import("std");

pub const Category = enum {
    auth,
    no_credits,
    forbidden,
    model_not_found,
    bad_request,
    rate_limited,
    overloaded,
    server,
    tls,
    dns,
    transport,
    timeout,
    cancelled,
    unknown,
};

pub const Failure = struct {
    category: Category,
    provider: []const u8,
    model: []const u8,
    /// The server's own words for this request, or "" when it said nothing.
    detail: []const u8,
    /// The error name, kept for the rare case nothing else describes it.
    err_name: []const u8,
};

pub fn phrase(category: Category) []const u8 {
    return switch (category) {
        .auth => "auth failed",
        .no_credits => "no credits",
        .forbidden => "forbidden",
        .model_not_found => "model not found",
        .bad_request => "bad request",
        .rate_limited => "rate limited",
        .overloaded => "server overloaded",
        .server => "server error",
        .tls => "tls failed",
        .dns => "dns failed",
        .transport => "connection failed",
        .timeout => "timed out",
        .cancelled => "cancelled",
        .unknown => "provider error",
    };
}

/// What the user can do next, in the words the UI already understands.
pub fn nextAction(category: Category) []const u8 {
    return switch (category) {
        .auth => "check the saved key (/provider disconnect, then paste a fresh one), or switch provider",
        .no_credits => "pick a free model or switch provider (/model, /provider)",
        .forbidden => "that model is not on this account: /model for yours, /provider to switch",
        .model_not_found => "/model for the models this provider publishes",
        .bad_request => "the request was refused: /retry after switching model if it persists",
        .rate_limited => "wait for the window, or /retry (free-auto rotates when on)",
        .overloaded, .server => "/retry resumes this turn",
        .tls => "check the endpoint in /providers, then /retry",
        .dns => "check the endpoint host in /providers, then /retry",
        .transport => "/retry resumes this turn",
        .timeout => "/retry resumes this turn",
        .cancelled => "type to continue",
        .unknown => "/retry resumes this turn, or /provider to switch",
    };
}

pub fn classify(err: anyerror, detail: []const u8, provider: []const u8, model: []const u8) Failure {
    const category: Category = switch (err) {
        error.AuthFailed => .auth,
        error.NoCredits => .no_credits,
        error.Forbidden => .forbidden,
        error.ModelNotFound => .model_not_found,
        error.BadRequest => .bad_request,
        error.RateLimited => .rate_limited,
        error.Overloaded => .overloaded,
        error.ServerError => .server,
        error.TlsFailed, error.TlsHandshakeFailed, error.TlsInitializationFailed => .tls,
        error.TemporaryNameServerFailure, error.NameServerFailure, error.UnknownHostName, error.HostLackingDnsResolver => .dns,
        error.ReadTimeout, error.ConnectionTimedOut => .timeout,
        error.Cancelled => .cancelled,
        error.ConnectionFailed, error.ConnectionRefused, error.ConnectionResetByPeer, error.NetworkUnreachable, error.HostUnreachable, error.BrokenPipe, error.ReadFailed, error.WriteFailed, error.EndOfStream, error.Canceled => .transport,
        else => .unknown,
    };
    return .{
        .category = category,
        .provider = provider,
        .model = model,
        .detail = detail,
        .err_name = @errorName(err),
    };
}

pub fn retryable(f: Failure) bool {
    return switch (f.category) {
        .rate_limited, .overloaded, .server, .tls, .dns, .transport, .timeout => true,
        else => false,
    };
}

/// One line for the transcript / status: what failed, whose words they are,
/// and what to do. Detail falls back to the phrase, never to another
/// request's body, because `detail` is captured per request by the caller.
pub fn format(arena: std.mem.Allocator, f: Failure) ?[]const u8 {
    const detail = if (f.detail.len > 0) f.detail else phrase(f.category);
    if (f.provider.len > 0 and f.model.len > 0) {
        return std.fmt.allocPrint(arena, "provider error: {s} on {s}/{s}: {s} · next: {s}", .{
            phrase(f.category), f.provider, f.model, detail, nextAction(f.category),
        }) catch null;
    }
    if (f.provider.len > 0) {
        return std.fmt.allocPrint(arena, "provider error: {s} on {s}: {s} · next: {s}", .{
            phrase(f.category), f.provider, detail, nextAction(f.category),
        }) catch null;
    }
    return std.fmt.allocPrint(arena, "provider error: {s}: {s} · next: {s}", .{
        phrase(f.category), detail, nextAction(f.category),
    }) catch null;
}

const t = std.testing;

test "classify: a tls failure is never dressed in another request's words" {
    // The screenshot bug: detail is empty for a transport failure, so the
    // line says tls failed — not the free-limit body of an earlier request.
    const f = classify(error.TlsInitializationFailed, "", "openrouter", "muse");
    try t.expectEqual(Category.tls, f.category);
    try t.expect(retryable(f));
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const line = format(arena_state.allocator(), f).?;
    try t.expect(std.mem.indexOf(u8, line, "tls failed") != null);
    try t.expect(std.mem.indexOf(u8, line, "Free usage limit") == null);
    try t.expect(std.mem.indexOf(u8, line, "/retry") != null);
}

test "classify: http categories keep the server's own detail and the right next step" {
    const auth = classify(error.AuthFailed, "User not found.", "openrouter", "m");
    try t.expectEqual(Category.auth, auth.category);
    try t.expect(std.mem.indexOf(u8, nextAction(auth.category), "/provider") != null);

    const rl = classify(error.RateLimited, "Too many requests", "groq", "m");
    try t.expectEqual(Category.rate_limited, rl.category);
    try t.expect(retryable(rl));

    const nf = classify(error.ModelNotFound, "HTTP 404", "openai", "gone");
    try t.expectEqual(Category.model_not_found, nf.category);
    try t.expect(!retryable(nf));
}

test "classify: cancel is not a transport failure" {
    const f = classify(error.Cancelled, "", "openai", "m");
    try t.expectEqual(Category.cancelled, f.category);
    try t.expect(!retryable(f));
}
