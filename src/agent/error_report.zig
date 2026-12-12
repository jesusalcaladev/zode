/// Turning provider errors into lines a person can act on, and composing the
/// retry notice whose timing must match `error_policy`.
///
/// Extracted from `agent.zig`. The active provider/model and the status painter
/// arrive through `Ops`.
const std = @import("std");
const tui = @import("app").tui;
const chat = @import("../chat.zig");
const error_policy = @import("error_policy.zig");
const providers = @import("../lib/providers.zig");
const provider_failure = @import("../lib/provider_failure.zig");
const analytics = @import("../lib/analytics.zig");

const errPhrase = error_policy.errPhrase;
const retryNoticeText = error_policy.retryNoticeText;

pub const Ops = struct {
    set_status: *const fn (*tui.Model, tui.StatusKind, []const u8) void,
    env: ?*const std.process.Environ.Map,
    provider_def: *const providers.ProviderDef,
    provider_id: *const fn () []const u8,
    model: *const fn () []const u8,
};

pub fn pushRetryNotice(m: *tui.Model, err: anyerror, attempt: usize, ops: Ops) void {
    m.pushInfo(retryNoticeText(m.allocator, err, attempt));

    // The status stays short (it is a segmented line) but has the why, which is
    // what you read at a glance: "rate limited 2/3" and not "retrying…".
    //
    // `short` has to be FREED here, and it was not: `setStatusWithZo` COPIES into a
    // fixed buffer on the Model, so the allocation's work was done the moment the copy
    // was made. Every retry leaked one string — small, invisible, and forever, and it
    // is exactly the shape of leak that shows up as "the process grows" in a session
    // with a flaky provider rather than as a DebugAllocator complaint anybody can
    // attribute.
    //
    // Found by writing the first E2E test this repo has: the test's allocator is the
    // process heap's, and the DebugAllocator said where each leaked block came from.
    const short = std.fmt.allocPrint(m.allocator, "{s} {d}/3", .{ errPhrase(err), attempt + 1 }) catch return;
    defer m.allocator.free(short);
    ops.set_status(m, .warn, short);
}


/// Last failure category per provider, for `/providers`: which connection
/// has been failing, and how, without opening the transcript. Fixed buffers
/// and a spin lock, like the rest of the process state here; copies out.
const Health = struct {
    id: [48]u8 = @splat(0),
    id_len: u8 = 0,
    cat: [24]u8 = @splat(0),
    cat_len: u8 = 0,
};
var health_lock: std.atomic.Mutex = .unlocked;
var health_entries: [32]Health = @splat(.{});
var health_len: usize = 0;

fn healthLock() void {
    while (!health_lock.tryLock()) std.Thread.yield() catch {};
}

pub fn noteFailure(provider: []const u8, category: []const u8) void {
    if (provider.len == 0) return;
    healthLock();
    defer health_lock.unlock();
    for (health_entries[0..health_len]) |*h| {
        if (std.mem.eql(u8, h.id[0..h.id_len], provider)) {
            const n = @min(category.len, h.cat.len);
            @memcpy(h.cat[0..n], category[0..n]);
            h.cat_len = @intCast(n);
            return;
        }
    }
    if (health_len >= health_entries.len) return;
    var h = &health_entries[health_len];
    health_len += 1;
    const ni = @min(provider.len, h.id.len);
    @memcpy(h.id[0..ni], provider[0..ni]);
    h.id_len = @intCast(ni);
    const nc = @min(category.len, h.cat.len);
    @memcpy(h.cat[0..nc], category[0..nc]);
    h.cat_len = @intCast(nc);
}

/// Copies the last failure category for `provider` into `buf`, or null.
pub fn lastFailure(provider: []const u8, buf: []u8) ?[]const u8 {
    healthLock();
    defer health_lock.unlock();
    for (health_entries[0..health_len]) |*h| {
        if (std.mem.eql(u8, h.id[0..h.id_len], provider)) {
            const n = @min(h.cat_len, buf.len);
            @memcpy(buf[0..n], h.cat[0..n]);
            return buf[0..n];
        }
    }
    return null;
}

pub fn reportErr(m: *tui.Model, err: anyerror, ops: Ops) void {
    const reason = chat.lastErrorBody();
    const gpa = m.allocator;
    {
        const f = provider_failure.classify(err, reason, ops.provider_id(), ops.model());
        analytics.record(.{ .kind = .provider, .name = @tagName(f.category), .value = 1 });
        noteFailure(ops.provider_id(), @tagName(f.category));
    }
    switch (err) {
        error.Cancelled => {
            ops.set_status(m, .warn, "Interrupted");
            return;
        },
        // 401. It USUALLY is the key, but not always: openrouter answers
        // `{"error":{"message":"User not found."}}`, which is the ACCOUNT and not
        // the key, so the server's message is always shown when there is one.
        error.AuthFailed => {
            // The names go in VERBATIM, not wrapped in a `ZODE_{s}_KEY` template.
            // `key_env` already holds the WHOLE variable name
            // ("ZODE_OPENROUTER_KEY"), so the template produced
            // "check ZODE_ZODE_OPENROUTER_KEY_KEY": a variable that cannot exist,
            // in the one message whose entire job is to name a variable. It is
            // the whole list too, because `key_env` is a fallback chain and the
            // key can be sitting in any of them.
            const names = providerEnvNames(gpa, ops.env, ops.provider_def);
            defer gpa.free(names);
            // And the server's own words come along, which this branch is the
            // only one that used to throw away. A 401 is NOT always a bad key:
            // openrouter answers `{"error":{"message":"User not found."}}`, which
            // is the ACCOUNT and not the key, and saying "key rejected" sends the user
            // off to rotate a key that is perfectly fine. `reason` is empty when the
            // server said nothing, and then the old wording is all there is.
            if (reason.len > 0) {
                m.pushErrorFmt("auth failed on {s}: {s}\n  check {s} (/provider shows the state)", .{
                    ops.provider_id(),
                    reason,
                    names,
                });
            } else {
                m.pushErrorFmt("key rejected by {s}. check {s} (/provider shows the state)", .{
                    ops.provider_id(),
                    names,
                });
            }
        },
        // 402: the account has no balance. It is not a zode bug nor the key.
        error.NoCredits => {
            m.pushErrorFmt("out of credits on {s}: {s}\n  pick a `-free` model or switch with /provider", .{
                ops.provider_id(),
                reason,
            });
        },
        // 404: the model does not exist on that provider. Almost always it is an old
        // HARDCODED id left over (which is why the default is changed when the
        // provider retires it) or a typed model id that never existed.
        error.ModelNotFound => {
            m.pushErrorFmt("model `{s}` does not exist on {s}: {s}\n  /model for the ones you have", .{
                ops.model(),
                ops.provider_id(),
                reason,
            });
        },
        // 403: in practice it is almost always the MODEL that is not available for
        // this account, not the key. Saying that plainly saves hours of
        // debugging.
        error.Forbidden => {
            m.pushErrorFmt("`{s}` is not available on your {s} account: {s}\n  /model for your models, /provider to switch", .{
                ops.model(),
                ops.provider_id(),
                reason,
            });
        },
        error.BadRequest => {
            // 400: the server did not accept the request. With free-auto on, this pair is
            // already set aside for the next turn (`noteTurnFailure`), so all
            // that is left to say here is what it asked for and what it replied.
            m.pushInfoFmt("{s} rejected the request for `{s}`: {s}", .{
                ops.provider_id(),
                ops.model(),
                reason,
            });
        },
        error.RateLimited, error.Overloaded => {
            // The structured line: category, THIS request's server words, and
            // the next action (/retry resumes the same turn).
            const f = provider_failure.classify(err, reason, ops.provider_id(), ops.model());
            const line = provider_failure.format(gpa, f) orelse {
                m.pushErrorFmt("{s} after several attempts: {s}", .{ errPhrase(err), reason });
                return;
            };
            m.pushErrorOwned(line);
        },
        else => {
            // Every other failure (TLS, DNS, transport, 5xx) goes through the
            // same classified line, so a transport error can never wear the
            // previous request's HTTP body: `reason` here is this request's
            // own captured detail, and empty means the phrase, not history.
            const f = provider_failure.classify(err, reason, ops.provider_id(), ops.model());
            const line = provider_failure.format(gpa, f) orelse {
                m.pushErrorFmt("{s}: {s}", .{ errPhrase(err), reason });
                return;
            };
            m.pushErrorOwned(line);
        },
    }
}

/// The environment variables that can hold the active provider's key, as a
/// comma-separated list the caller owns.
///
/// It is the WHOLE chain and not just the first, because `key_env` is a
/// fallback list (`ZODE_OPENCODE_KEY` then `ZODE_API_KEY` for opencode) and
/// telling the user to check only the first one sends them to fix a variable
/// that was never set while the one that was set stayed broken.
///
/// A provider that needs no key gets "none", so the message still says
/// something true instead of a variable name invented out of nothing.
pub fn providerEnvNames(gpa: std.mem.Allocator, env: ?*const std.process.Environ.Map, def: *const providers.ProviderDef) []u8 {
    const d = def;
    _ = env;
    if (d.key_env.len == 0) return gpa.dupe(u8, "none") catch unreachable;
    // The allocation is EXACTLY the length of the result, not a 512-byte buffer
    // with the answer written at the front: the caller frees this, and
    // `std.testing.allocator` (rightly) treats freeing a 20-byte slice of a
    // 512-byte block as an "Invalid free". A fixed writer is the wrong shape for
    // memory that changes hands.
    const sep = " or ";
    const sep_len = sep.len;
    var need: usize = sep_len * (d.key_env.len - 1); // the separator goes BETWEEN
    for (d.key_env) |name| need += name.len;
    const buf = gpa.alloc(u8, need) catch return gpa.dupe(u8, d.key_env[0]) catch unreachable;
    var n: usize = 0;
    for (d.key_env, 0..) |name, i| {
        if (i != 0) {
            @memcpy(buf[n..][0..sep_len], sep);
            n += sep_len;
        }
        @memcpy(buf[n..][0..name.len], name);
        n += name.len;
    }
    return buf[0..n];
}


test "the key error names a variable that EXISTS, and lists them all" {
    // The 401 message has ONE job: say which variable to look at. It used to
    // compose the name with a `ZODE_{s}_KEY` template over `key_env[0]`, which
    // is ALREADY the whole name ("ZODE_OPENROUTER_KEY"), and it came out as
    // "check ZODE_ZODE_OPENROUTER_KEY_KEY": a variable that cannot exist. Read
    // on a real 401, in the middle of an error, it says nothing.
    //
    // And it only cited the first of the chain: in opencode the key can be in
    // `ZODE_OPENCODE_KEY` or in `ZODE_API_KEY`, and sending the user to the
    // first when it is the second one that is broken leaves them exactly where
    // they were.
    const names = providerEnvNames(std.testing.allocator, null, providers.byId("opencode").?);
    defer std.testing.allocator.free(names);

    try std.testing.expect(names.len > 0);
    // What gets composed does not carry the template's prefix twice.
    try std.testing.expect(std.mem.indexOf(u8, names, "ZODE_ZODE_") == null);
    try std.testing.expect(std.mem.indexOf(u8, names, "_KEY_KEY") == null);
    // And both pieces of the opencode chain are in there.
    try std.testing.expect(std.mem.indexOf(u8, names, "ZODE_OPENCODE_KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, names, "ZODE_API_KEY") != null);
}



test "provider health: last failure category is recorded and copied out" {
    noteFailure("healthtestprov", "tls");
    var buf: [24]u8 = undefined;
    const got = lastFailure("healthtestprov", &buf) orelse return error.NoHealth;
    try std.testing.expectEqualStrings("tls", got);
    noteFailure("healthtestprov", "auth");
    try std.testing.expectEqualStrings("auth", lastFailure("healthtestprov", &buf) orelse return error.NoHealth);
    try std.testing.expect(lastFailure("never-seen-prov", &buf) == null);
}
