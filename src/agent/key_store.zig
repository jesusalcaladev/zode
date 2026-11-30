/// Connecting and disconnecting a provider: keychain first, encrypted
/// auth.json fallback.
///
/// Extracted from `agent.zig`. The configuration reload and palette refresh are
/// passed as Ops; the crypto itself lives in `agent/auth_crypto.zig`.
const std = @import("std");
const tui = @import("app").tui;
const config_mod = @import("../config.zig");
const keychain_mod = @import("../lib/keychain.zig");
const auth_crypto = @import("auth_crypto.zig");
const key_validation = @import("key_validation.zig");

const normalizeKey = key_validation.normalizeKey;
const auth_master_label = auth_crypto.auth_master_label;

pub const Ops = struct {
    io: std.Io,
    reload_config: *const fn () void,
    load_keys: *const fn (std.mem.Allocator) void,
    reset_throttle: *const fn () void,
    rebuild_pool: *const fn (*tui.Model) void,
    open_connect: *const fn (*tui.Model) void,
};

/// Removes a stored provider key from keychain and `auth.json` (best-effort).
pub fn removeProviderKey(m: *tui.Model, provider: []const u8, ops: Ops) void {
    return removeProviderKeyBody(m, provider, ops);
}
fn removeProviderKeyBody(m: *tui.Model, provider: []const u8, ops: Ops) void {
    const gpa = m.allocator;
    _ = keychain_mod.clear(gpa, ops.io, provider);

    var dir_buf: [1024]u8 = undefined;
    const dir_path = config_mod.configDir(m.environ, &dir_buf) orelse {
        m.pal.setKeyMessage("could not locate ~/.config/zode", true);
        return;
    };
    var path_buf: [1200]u8 = undefined;
    const auth_path = std.mem.print(&path_buf, "{s}/auth.json", .{dir_path}) catch return;

    var astate = std.heap.ArenaAllocator.init(gpa);
    defer astate.deinit();
    const a = astate.allocator();

    var obj = auth_crypto.readAuthObjectForUpdate(a, auth_path, m.environ, ops.io);

    var pairs: [64][2][]const u8 = undefined;
    var np: usize = 0;
    var it = obj.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, provider)) continue;
        if (np >= pairs.len) break;
        const v = kv.value_ptr.*;
        if (v != .string) continue;
        pairs[np] = .{ kv.key_ptr.*, v.string };
        np += 1;
    }

    if (np == 0) {
        std.Io.Dir.cwd().deleteFile(ops.io, auth_path) catch {};
        // Also remove auth master keys when no stored provider keys remain.
        _ = keychain_mod.clear(a, ops.io, auth_master_label);
        auth_crypto.removeAuthMasterKeyFile(m.environ, ops.io);
    } else {
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        config_mod.writeStringMap(&w, gpa, pairs[0..np]) catch {
            m.pal.setKeyMessage("could not update auth.json", true);
            return;
        };
        auth_crypto.writeAuthFileSecureMaybeEncrypted(a, m.environ, ops.io, auth_path, w.buffered()) catch {
            m.pal.setKeyMessage("could not write auth.json", true);
            return;
        };
    }

    ops.reload_config();
    ops.load_keys(gpa);
    ops.reset_throttle();
    ops.rebuild_pool(m);
    ops.open_connect(m);
    m.pal.setKeyMessagef("removed key: {s}", .{provider}, false);
}

/// Saves a provider's key in `~/.config/zode/auth.json`.
///
/// The keys do NOT go in `config.json` (that is text people version): they go in
/// a separate file with 0600 permissions, which is what opencode does.
/// `auth.json` is a flat object `{ "<provider>": "<key>" }`.
pub fn storeKey(m: *tui.Model, provider: []const u8, key: []const u8, ops: Ops) void {
    return storeKeyBody(m, provider, key, ops);
}
fn storeKeyBody(m: *tui.Model, provider: []const u8, key: []const u8, ops: Ops) void {
    // Trim and validate: see `normalizeKey` (the comment there explains why a key
    // pasted with spaces leaves the provider at 401 forever).
    const norm = normalizeKey(key);
    if (norm.problem.len > 0) {
        m.pal.setKeyMessage(norm.problem, true);
        return;
    }
    const trimmed = norm.key;

    // Keychain first: store in OS secret store when available. Fallback to
    // auth.json (0600) only when keychain is unavailable or store fails.
    if (keychain_mod.store(m.allocator, ops.io, provider, trimmed)) {
        ops.reload_config();
        ops.load_keys(m.allocator);
        ops.reset_throttle();
        ops.rebuild_pool(m);
        ops.open_connect(m);
        m.pal.setKeyMessagef("saved: {s} (keychain)", .{provider}, false);
        return;
    }

    const gpa = m.allocator;

    var dir_buf: [1024]u8 = undefined;
    const dir_path = config_mod.configDir(m.environ, &dir_buf) orelse {
        m.pal.setKeyMessage("could not locate ~/.config/zode", true);
        return;
    };
    var path_buf: [1200]u8 = undefined;
    const auth_path = std.mem.print(&path_buf, "{s}/auth.json", .{dir_path}) catch return;

    var astate = std.heap.ArenaAllocator.init(gpa);
    defer astate.deinit();
    const a = astate.allocator();

    // Read whatever is there (plaintext legacy or encrypted), add/update this
    // entry and rewrite. Saving a key must not lose the other providers' keys.
    var obj = auth_crypto.readAuthObjectForUpdate(a, auth_path, m.environ, ops.io);
    obj.put(a, provider, .{ .string = trimmed }) catch return;

    // `auth.json` is a handful of keys: it fits easily in a stack buffer, so
    // there is no need to wrestle with a writer over a map. The whole map is
    // serialized, already with the new key put in above: if it were also added
    // by hand, it came out duplicated (`{"a":"x","a":"x"}`).
    var pairs: [64][2][]const u8 = undefined;
    var np: usize = 0;
    var it = obj.iterator();
    while (it.next()) |kv| {
        if (np >= pairs.len) {
            m.pal.setKeyMessage("too many stored keys", true);
            return;
        }
        const v = kv.value_ptr.*;
        if (v != .string) continue;
        pairs[np] = .{ kv.key_ptr.*, v.string };
        np += 1;
    }

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    config_mod.writeStringMap(&w, gpa, pairs[0..np]) catch {
        m.pal.setKeyMessage("auth.json is too large", true);
        return;
    };

    auth_crypto.writeAuthFileSecureMaybeEncrypted(a, m.environ, ops.io, auth_path, w.buffered()) catch {
        m.pal.setKeyMessage("could not write auth.json", true);
        return;
    };
    ops.reload_config();
    ops.load_keys(gpa);
    ops.reset_throttle();
    // The free-auto pool is built ONCE, from the providers that had a key at
    // that moment. Connecting a provider afterwards left the rotation offering
    // the models of the old set, which is exactly what "rotate the free models
    // of EVERY provider" is supposed to mean. Rebuild it here, and only if it is
    // on: with it off there is no pool to rebuild and no reason to spend the
    // network calls.
    ops.rebuild_pool(m);
    // Go back to the providers list with the state already updated ("key
    // ok"), which is where you see that it worked. Dumping the user into the
    // model palette leaves them with an empty column and no idea why.
    // `provider` points at an item of the previous palette, which
    // `openConnectPalette` does not free (the items are copied into the model's
    // allocator), so it is still valid to format the message.
    ops.open_connect(m);
    m.pal.setKeyMessagef("saved: {s}", .{provider}, false);
}



fn noReload() void {}
fn noLoad(_: std.mem.Allocator) void {}
fn noThrottle() void {}
fn noPool(_: *tui.Model) void {}
fn noConnect(_: *tui.Model) void {}

fn stubOps() Ops {
    return .{
        .io = std.testing.io,
        .reload_config = noReload,
        .load_keys = noLoad,
        .reset_throttle = noThrottle,
        .rebuild_pool = noPool,
        .open_connect = noConnect,
    };
}

test "storeKey: a pasted key with spaces is refused before any write" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    storeKey(&m, "opencode", "pasted text with spaces", stubOps());
    try std.testing.expect(m.pal.key_msg_error);
}
