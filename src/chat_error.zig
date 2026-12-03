/// Error-message buffers and the optional stderr debug dump.
/// Split out of `chat.zig`. The two process-lifetime globals stay in the
/// facade and arrive here through `Ctx`.
const std = @import("std");
const providers = @import("lib/providers.zig");
const session_mod = @import("session.zig");
const redact_mod = @import("lib/redact.zig");

pub const Ctx = struct {
    main_err: *ErrBuf,
    dbg_flag: *bool,
};

/// The server's own explanation of a failure, kept per REQUEST.
///
/// It used to be two module globals (`last_error_buf`, `last_error_len`). That is
/// fine for one request at a time and wrong the moment two run at once, which is
/// what a parallel subagent is: two failures interleaving into one buffer means
/// each request reports the OTHER one's error.
pub const ErrBuf = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const ErrBuf) []const u8 {
        return self.buf[0..self.len];
    }
};

pub fn setServerMessageInto(out: *ErrBuf, body: []const u8) void {
    out.len = 0;
    setServerMessageRaw(out, body);
}

/// Stores an already-extracted message. Not the same as `setServerMessageInto`,
/// which PARSES the `"message"` key out of a JSON body.
pub fn storeErrText(out: *ErrBuf, msg: []const u8) void {
    out.len = 0;
    const n = @min(msg.len, out.buf.len);
    @memcpy(out.buf[0..n], msg[0..n]);
    out.len = n;
    scrubErrBuf(out);
}

pub fn setServerMessage(body: []const u8, ctx: Ctx) void {
    setServerMessageRaw(ctx.main_err, body);
}

pub fn scrubErrBuf(out: *ErrBuf) void {
    if (out.len == 0) return;
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(std.heap.page_allocator);
    providers.appendSavedRedactionKeys(&keys, std.heap.page_allocator);
    providers.appendEnvRedactionKeys(&keys, std.heap.page_allocator, session_mod.redactionEnv());
    if (session_mod.redactionExtraKey().len >= 8) keys.append(std.heap.page_allocator, session_mod.redactionExtraKey()) catch {};
    for (session_mod.redactionExtraKeys()) |k| if (k.len >= 8) keys.append(std.heap.page_allocator, k) catch {};
    const msg = out.buf[0..out.len];
    const scrubbed = redact_mod.redact(std.heap.page_allocator, msg, keys.items) catch return;
    defer if (scrubbed.ptr != msg.ptr) std.heap.page_allocator.free(scrubbed);
    // redact returns the SAME slice when nothing was hidden. msg aliases
    // out.buf, so memcpy'ing it back onto itself panics with "arguments
    // alias" — leave the buffer as-is in that case.
    if (scrubbed.ptr != msg.ptr) {
        out.len = @min(scrubbed.len, out.buf.len);
        @memcpy(out.buf[0..out.len], scrubbed[0..out.len]);
    }
}

pub fn setServerMessageRaw(out: *ErrBuf, body: []const u8) void {
    out.len = 0;
    // Try "message" first (OpenAI, Anthropic, OpenRouter, etc.)
    const key = "\"message\"";
    var at = std.mem.indexOf(u8, body, key);
    if (at) |pos| {
        var i = pos + key.len;
        while (i < body.len and (body[i] == ' ' or body[i] == ':')) i += 1;
        if (i < body.len and body[i] == '"') {
            i += 1;
            var n: usize = 0;
            while (i < body.len and body[i] != '"') : (i += 1) {
                if (body[i] == '\\' and i + 1 < body.len) i += 1;
                if (n + 1 >= out.buf.len) break;
                out.buf[n] = body[i];
                n += 1;
            }
            if (n > 0) {
                out.len = n;
                scrubErrBuf(out);
                return;
            }
        }
    }
    // Fallback: "detail" (NVIDIA NIM uses problem+json with "detail" field)
    const detail_key = "\"detail\"";
    at = std.mem.indexOf(u8, body, detail_key);
    if (at) |pos| {
        var i = pos + detail_key.len;
        while (i < body.len and (body[i] == ' ' or body[i] == ':')) i += 1;
        if (i < body.len and body[i] == '"') {
            i += 1;
            var n: usize = 0;
            while (i < body.len and body[i] != '"') : (i += 1) {
                if (body[i] == '\\' and i + 1 < body.len) i += 1;
                if (n + 1 >= out.buf.len) break;
                out.buf[n] = body[i];
                n += 1;
            }
            if (n > 0) {
                out.len = n;
                scrubErrBuf(out);
                return;
            }
        }
    }
}

/// How many bytes of the last error message are valid.
pub fn lastErrorLen(ctx: Ctx) usize {
    return ctx.main_err.len;
}

/// The capacity of the error buffer, for the tests that check it does not overrun.
pub fn lastErrorCap(ctx: Ctx) usize {
    return ctx.main_err.buf.len;
}


// ── ZODE_DBG_ERR: dump the server response ────────────────────
//
// `ZODE_DBG_ERR=1` prints to stderr the status and the first bytes of EVERY
// response (good or bad). It exists for one concrete reason: the error message
// shown in the TUI comes from `"message":"..."` in the body, and when the body
// has no such field (or arrives chunked) all that is displayed is "HTTP 403"
// with nothing to pull on. With this you read what the server actually said.
//
// It is read ONCE at startup (`dbgInitEnv`): the `Io` does not expose the
// environment, and reading it per response would be a lookup per request.
pub fn dbgInitEnv(env: ?*const std.process.Environ.Map, ctx: Ctx) void {
    const v = if (env) |e| e.get("ZODE_DBG_ERR") else null;
    ctx.dbg_flag.* = if (v) |x| x.len > 0 and x[0] != '0' else false;
}

pub fn dbg_err(ctx: Ctx) bool {
    return ctx.dbg_flag.*;
}

pub fn dbgPrint(comptime fmt: []const u8, args: anytype) void {
    var raw: [1024]u8 = undefined;
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(std.heap.page_allocator);
    providers.appendSavedRedactionKeys(&keys, std.heap.page_allocator);
    providers.appendEnvRedactionKeys(&keys, std.heap.page_allocator, session_mod.redactionEnv());
    if (session_mod.redactionExtraKey().len >= 8) keys.append(std.heap.page_allocator, session_mod.redactionExtraKey()) catch {};
    for (session_mod.redactionExtraKeys()) |k| if (k.len >= 8) keys.append(std.heap.page_allocator, k) catch {};
    const msg = std.mem.print(&raw, fmt, args) catch return;
    const scrubbed = redact_mod.redact(std.heap.page_allocator, msg, keys.items) catch msg;
    defer if (scrubbed.ptr != msg.ptr) std.heap.page_allocator.free(scrubbed);
    std.debug.print("{s}", .{scrubbed});
}



fn stubCtx(buf: *ErrBuf, flag: *bool) Ctx {
    return .{ .main_err = buf, .dbg_flag = flag };
}

test "ErrBuf: storeErrText truncates at capacity and never overruns" {
    var buf = ErrBuf{};
    var flag = false;
    const c = stubCtx(&buf, &flag);
    storeErrText(&buf, "hello");
    try std.testing.expectEqualStrings("hello", buf.slice());
    var huge: [1024]u8 = @splat('x');
    storeErrText(&buf, &huge);
    try std.testing.expectEqual(@as(usize, 512), buf.len);
    try std.testing.expectEqual(@as(usize, 512), lastErrorCap(c));
}

test "dbgInitEnv: only a non-empty, non-zero value enables the dump" {
    var buf = ErrBuf{};
    var flag = false;
    const c = stubCtx(&buf, &flag);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    dbgInitEnv(null, c);
    try std.testing.expect(!dbg_err(c));
    try env.put("ZODE_DBG_ERR", "0");
    dbgInitEnv(&env, c);
    try std.testing.expect(!dbg_err(c));
    try env.put("ZODE_DBG_ERR", "1");
    dbgInitEnv(&env, c);
    try std.testing.expect(dbg_err(c));
}
