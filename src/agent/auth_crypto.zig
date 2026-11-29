/// At-rest protection for provider keys: master key, passphrase and the
/// encrypted `auth.json` envelope.
///
/// Extracted from `agent.zig`. `io` is a parameter, never `io_global`: the
/// keychain and file operations must not reach into the TUI's event loop from a
/// module that only owns key material.
const std = @import("std");
const builtin = @import("builtin");
const authstore = @import("../lib/authstore.zig");
const config_mod = @import("../config.zig");
const keychain_mod = @import("../lib/keychain.zig");

pub const auth_master_label = "__auth_master__";

var cached_auth_master_key: ?[32]u8 = null;
var cached_auth_master_key_set: bool = false;

fn setCachedAuthMasterKey(k: [32]u8) void {
    cached_auth_master_key = k;
    cached_auth_master_key_set = true;
}

pub fn clearCachedAuthMasterKey() void {
    if (cached_auth_master_key_set) {
        if (cached_auth_master_key) |*k| authstore.secureZero(k);
    }
    cached_auth_master_key = null;
    cached_auth_master_key_set = false;
}

pub fn authMasterPath(env: ?*const std.process.Environ.Map, buf: []u8) ?[]const u8 {
    const dir = config_mod.configDir(env, buf) orelse return null;
    if (dir.len + "/auth.master".len > buf.len) return null;
    @memcpy(buf[dir.len..][0.."/auth.master".len], "/auth.master");
    return buf[0 .. dir.len + "/auth.master".len];
}

fn envAuthMasterKey(env: ?*const std.process.Environ.Map) ?[32]u8 {
    const e = env orelse return null;
    const v = e.get("ZODE_AUTH_MASTER_KEY") orelse return null;
    const trimmed = std.mem.trim(u8, v, " \t\r\n");
    if (trimmed.len == 0) return null;
    return authstore.decodeKeyB64(trimmed);
}

pub fn authPassphrase(env: ?*const std.process.Environ.Map) ?[]const u8 {
    const e = env orelse return null;
    if (e.get("ZODE_AUTH_PASSPHRASE")) |p| {
        const t = std.mem.trim(u8, p, "\r\n");
        if (t.len > 0) return t;
    }
    return null;
}

fn promptAuthPassphrase(alloc: std.mem.Allocator) ?[]u8 {
    // Best-effort interactive prompt from /dev/tty with echo disabled when possible.
    // Returns allocated passphrase.
    if (comptime !builtin.os.tag.isDarwin() and builtin.os.tag != .linux) return null;

    const fd = std.posix.openatZ(std.posix.AT.FDCWD, "/dev/tty", .{ .ACCMODE = .RDWR }, 0) catch return null;
    defer {
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.close(fd);
        } else {
            _ = std.c.close(fd);
        }
    }

    // Disable echo (best-effort) while reading the passphrase.
    var old_term: ?std.posix.termios = null;
    if (std.posix.tcgetattr(fd)) |t| {
        old_term = t;
        var raw = t;
        raw.lflag.ECHO = false;
        raw.lflag.ECHONL = false;
        std.posix.tcsetattr(fd, .NOW, raw) catch {};
    } else |_| {}

    _ = if (comptime builtin.os.tag == .linux)
        std.os.linux.write(fd, "zode auth passphrase: ".ptr, "zode auth passphrase: ".len)
    else
        std.c.write(fd, "zode auth passphrase: ".ptr, "zode auth passphrase: ".len);
    // (best-effort write; ignore short/error)
    _ = {};

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var buf: [256]u8 = undefined;
    var done = false;
    while (!done) {
        const n = std.posix.read(fd, &buf) catch break;
        if (n == 0) break;
        for (buf[0..n]) |c| {
            if (c == '\n' or c == '\r') {
                done = true;
                break;
            }
            // Basic backspace/delete handling.
            if (c == 0x7f or c == 0x08) {
                if (out.items.len > 0) {
                    const last = out.items.len - 1;
                    authstore.secureZero(out.items[last .. last + 1]);
                    out.items.len = last;
                }
                continue;
            }
            // Ignore other control chars.
            if (c < 0x20) continue;
            out.append(alloc, c) catch {
                if (old_term) |t| std.posix.tcsetattr(fd, .NOW, t) catch {};
                _ = if (comptime builtin.os.tag == .linux) std.os.linux.write(fd, "\n".ptr, 1) else std.c.write(fd, "\n".ptr, 1);
                return null;
            };
        }
    }

    if (old_term) |t| std.posix.tcsetattr(fd, .NOW, t) catch {};
    _ = if (comptime builtin.os.tag == .linux) std.os.linux.write(fd, "\n".ptr, 1) else std.c.write(fd, "\n".ptr, 1);

    if (out.items.len == 0) return null;
    const dup = alloc.dupe(u8, out.items) catch return null;
    authstore.secureZero(out.items);
    return dup;
}

fn unlockPassphraseProtectedMasterKey(alloc: std.mem.Allocator, env: ?*const std.process.Environ.Map, protected: []const u8) ?[]u8 {
    // Returns allocated master-key base64 (as stored/usable by decodeKeyB64).
    if (authPassphrase(env)) |p| {
        return authstore.decryptMasterKeyWithPassphrase(alloc, protected, p) catch null;
    }
    const prompted = promptAuthPassphrase(alloc) orelse return null;
    defer {
        authstore.secureZero(prompted);
        alloc.free(prompted);
    }
    return authstore.decryptMasterKeyWithPassphrase(alloc, protected, prompted) catch null;
}

fn readFileTo(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch null;
}

fn readAuthMasterKeyFile(alloc: std.mem.Allocator, env: ?*const std.process.Environ.Map, io: std.Io) ?[32]u8 {
    if (cached_auth_master_key_set) return cached_auth_master_key;
    if (envAuthMasterKey(env)) |k| {
        setCachedAuthMasterKey(k);
        return cached_auth_master_key;
    }

    var pbuf: [1024]u8 = undefined;
    const path = authMasterPath(env, &pbuf) orelse return null;
    if (!config_mod.isSafeSensitivePath(io, env, path)) return null;
    config_mod.tightenPermissions(io, path);
    const data = readFileTo(alloc, io, path) orelse return null;
    const trimmed = std.mem.trim(u8, data, " \t\r\n");

    if (authstore.isPassphraseProtectedMasterKey(trimmed)) {
        const mk_b64 = unlockPassphraseProtectedMasterKey(alloc, env, trimmed) orelse return null;
        defer {
            authstore.secureZero(@constCast(mk_b64));
            alloc.free(mk_b64);
        }
        const k = authstore.decodeKeyB64(mk_b64) orelse return null;
        setCachedAuthMasterKey(k);
        return cached_auth_master_key;
    }

    const k = authstore.decodeKeyB64(trimmed) orelse return null;
    // Opportunistic hardening: if passphrase is configured, rewrap plaintext master key.
    if (authPassphrase(env)) |_| {
        _ = writeAuthMasterKeyFile(alloc, env, io, trimmed);
    }
    setCachedAuthMasterKey(k);
    return cached_auth_master_key;
}

pub fn writeAuthMasterKeyFile(alloc: std.mem.Allocator, env: ?*const std.process.Environ.Map, io: std.Io, key_b64: []const u8) bool {
    var pbuf: [1024]u8 = undefined;
    const path = authMasterPath(env, &pbuf) orelse return false;

    // If a passphrase is provided, protect the local master-key file with it.
    // (Keychain-backed master keys are still preferred by authMasterKeyForWrite.)
    if (authPassphrase(env)) |pass| {
        const protected = authstore.encryptMasterKeyWithPassphrase(alloc, key_b64, pass) catch return false;
        defer {
            authstore.secureZero(@constCast(protected));
            alloc.free(protected);
        }
        config_mod.writeFileSecure(io, env, path, protected) catch return false;
        return true;
    }

    config_mod.writeFileSecure(io, env, path, key_b64) catch return false;
    return true;
}

pub fn removeAuthMasterKeyFile(env: ?*const std.process.Environ.Map, io: std.Io) void {
    var pbuf: [1024]u8 = undefined;
    const path = authMasterPath(env, &pbuf) orelse return;
    if (!config_mod.isSafeSensitivePath(io, env, path)) return;
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    clearCachedAuthMasterKey();
}

pub fn decryptAuthFileData(alloc: std.mem.Allocator, raw: []const u8, env: ?*const std.process.Environ.Map, io: std.Io) ?[]const u8 {
    if (!authstore.isEncrypted(raw)) return raw;
    if (cached_auth_master_key_set) {
        if (cached_auth_master_key) |key| {
            if (authstore.decrypt(alloc, raw, key)) |pt| return pt else |_| {}
        }
    }
    if (envAuthMasterKey(env)) |key| {
        if (authstore.decrypt(alloc, raw, key)) |pt| return pt else |_| {}
    }
    if (keychain_mod.available(io)) {
        if (keychain_mod.lookup(alloc, io, auth_master_label)) |key_b64| {
            defer alloc.free(key_b64);
            if (authstore.decodeKeyB64(key_b64)) |key| {
                if (authstore.decrypt(alloc, raw, key)) |pt| return pt else |_| {}
            }
        }
    }
    if (readAuthMasterKeyFile(alloc, env, io)) |key| {
        return authstore.decrypt(alloc, raw, key) catch null;
    }
    return null;
}

pub fn authMasterKeyForWrite(alloc: std.mem.Allocator, env: ?*const std.process.Environ.Map, io: std.Io) ?[32]u8 {
    if (cached_auth_master_key_set) return cached_auth_master_key;
    if (envAuthMasterKey(env)) |k| {
        setCachedAuthMasterKey(k);
        return cached_auth_master_key;
    }

    if (keychain_mod.available(io)) {
        if (keychain_mod.lookup(alloc, io, auth_master_label)) |key_b64| {
            defer alloc.free(key_b64);
            if (authstore.decodeKeyB64(key_b64)) |k| {
                setCachedAuthMasterKey(k);
                return cached_auth_master_key;
            }
            // Corrupt/stale master key entry: replace it below.
        }
        var b64_buf: [128]u8 = undefined;
        const b64 = authstore.generateKeyB64(&b64_buf) catch return null;
        if (keychain_mod.store(alloc, io, auth_master_label, b64)) {
            if (authstore.decodeKeyB64(b64)) |k| {
                setCachedAuthMasterKey(k);
                return cached_auth_master_key;
            }
        }
        // Fall through to local key-file fallback.
    }

    // Reuse/unlock existing local master key (supports passphrase-protected envelopes).
    if (readAuthMasterKeyFile(alloc, env, io)) |k| return k;

    var b64_buf2: [128]u8 = undefined;
    const b64 = authstore.generateKeyB64(&b64_buf2) catch return null;
    if (!writeAuthMasterKeyFile(alloc, env, io, b64)) return null;
    if (authstore.decodeKeyB64(b64)) |k| {
        setCachedAuthMasterKey(k);
        return cached_auth_master_key;
    }
    return null;
}

pub fn writeAuthFileSecureMaybeEncrypted(
    alloc: std.mem.Allocator,
    env: ?*const std.process.Environ.Map,
    io: std.Io,
    auth_path: []const u8,
    plaintext_json: []const u8,
) !void {
    if (authMasterKeyForWrite(alloc, env, io)) |key| {
        const enc = authstore.encrypt(alloc, plaintext_json, key) catch {
            try config_mod.writeFileSecure(io, env, auth_path, plaintext_json);
            return;
        };
        defer alloc.free(enc);
        try config_mod.writeFileSecure(io, env, auth_path, enc);
        return;
    }
    // Last resort: plaintext fallback with strict file permissions.
    try config_mod.writeFileSecure(io, env, auth_path, plaintext_json);
}

pub fn readAuthObjectForUpdate(alloc: std.mem.Allocator, auth_path: []const u8, env: ?*const std.process.Environ.Map, io: std.Io) std.json.ObjectMap {
    var obj: std.json.ObjectMap = .{};
    if (readFileTo(alloc, io, auth_path)) |raw| {
        const data = decryptAuthFileData(alloc, raw, env, io) orelse raw;
        if (std.json.parseFromSliceLeaky(std.json.Value, alloc, data, .{})) |v| {
            if (v == .object) obj = v.object;
        } else |_| {}
    }
    return obj;
}

test "authPassphrase: an empty or absent value is no passphrase" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(authPassphrase(&env) == null);
    try env.put("ZODE_AUTH_PASSPHRASE", "\r\n");
    try std.testing.expect(authPassphrase(&env) == null);
    try env.put("ZODE_AUTH_PASSPHRASE", "a secret phrase\n");
    try std.testing.expectEqualStrings("a secret phrase", authPassphrase(&env).?);
}

test "authMasterPath: lives under the config dir" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/tmp/zode-auth-path-test");
    var buf: [1024]u8 = undefined;
    const path = authMasterPath(&env, &buf) orelse return error.NoPath;
    try std.testing.expect(std.mem.endsWith(u8, path, "/auth.master"));
    try std.testing.expect(std.mem.indexOf(u8, path, "/tmp/zode-auth-path-test") != null);
    try std.testing.expect(authMasterPath(null, &buf) == null);
}
