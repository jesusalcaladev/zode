/// The `config` tool: read/change whitelisted settings.
///
/// Extracted from `agent.zig`. The permission state and the settings-row
/// mapping arrive as `Ops`; the whitelist itself is the `configkeys` library.
const std = @import("std");
const tui = @import("app").tui;
const commands_mod = @import("app").commands;
const session_mod = @import("../session.zig");
const turn_types = @import("turn_types.zig");
const configkeys_mod = @import("../lib/configkeys.zig");
const configmenu = @import("../lib/configmenu.zig");

const Call = turn_types.TurnCtx.Call;
const ResultBudget = turn_types.ResultBudget;

pub const Ops = struct {
    read_only: *const fn () bool,
    is_always_allowed: *const fn ([]const u8) bool,
    set_always_allowed: *const fn (*tui.Model, []const u8) void,
    to_setting: *const fn (configkeys_mod.Key) configmenu.Setting,
    cap_store: *const fn (*tui.Model, *session_mod.Session, []const u8, []const u8, []const u8, std.mem.Allocator, *ResultBudget) void,
};

pub fn configCall(m: *tui.Model, s: *session_mod.Session, call: Call, _arena: std.mem.Allocator, budget: *ResultBudget, ops: Ops) usize {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const arena = astate.allocator();
    _ = _arena;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, call.args_json, .{}) catch {
        const msg = "config needs operation=get|set and a key. Example: {\"operation\":\"get\",\"key\":\"model\"}.";
        m.pushToolDone("config", "malformed arguments", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    };
    if (parsed != .object) {
        const msg = "config needs a JSON object with operation and key.";
        m.pushToolDone("config", "malformed arguments", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    }
    const obj = parsed.object;
    const op_v = obj.get("operation") orelse {
        const msg = "config needs operation=get|set.";
        m.pushToolDone("config", "missing operation", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    };
    if (op_v != .string) {
        const msg = "operation must be the string \"get\" or \"set\".";
        m.pushToolDone("config", "bad operation", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    }
    const is_set = std.ascii.eqlIgnoreCase(op_v.string, "set");
    if (!is_set and !std.ascii.eqlIgnoreCase(op_v.string, "get")) {
        const msg = "operation must be get or set.";
        m.pushToolDone("config", "bad operation", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    }
    const key_v = obj.get("key") orelse {
        const msg = "config needs a key.";
        m.pushToolDone("config", "missing key", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    };
    if (key_v != .string) {
        const msg = "key must be a string.";
        m.pushToolDone("config", "bad key", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    }

    // Whitelist first: an unknown key is refused WITH the list of known ones.
    const key = configkeys_mod.fromName(key_v.string) orelse {
        const msg = configkeys_mod.unknownKeyText(arena, key_v.string) catch "unknown config key";
        m.pushToolDone("config", "unknown key", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    };

    // Secrets are never returned, even on a get. (No credential key is in the
    // whitelist today; this keeps the invariant explicit if one is added.)
    if (key.isSecret()) {
        const msg = configkeys_mod.secretPresenceText(arena, key.name(), false) catch "value never shown";
        m.pushToolDone("config", "value masked", 0, msg, true);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    }

    if (!is_set) {
        const cs = ops.to_setting(key);
        const value = commands_mod.settingsValue(m, cs);
        defer m.allocator.free(value);
        const msg = std.fmt.allocPrint(arena, "{s}: {s}", .{ key.name(), value }) catch key.name();
        m.pushToolDone("config", "get", 0, msg, true);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    }

    // set: validate the value first (cheap, before any dialog or write).
    const value_v = obj.get("value") orelse {
        const msg = "config set needs a `value`.";
        m.pushToolDone("config", "missing value", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    };
    if (value_v != .string or !configkeys_mod.validValue(key, value_v.string)) {
        const msg = std.fmt.allocPrint(arena, "invalid value for {s}. {s}", .{
            key.name(),
            if (key.values()) |vs| std.fmt.allocPrint(arena, "Accepted: {s}", .{std.mem.join(arena, ", ", vs) catch ""}) catch "" else "any non-empty value",
        }) catch "invalid value";
        m.pushToolDone("config", "invalid value", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    }

    // WRITE GATE: plan mode blocks; otherwise ask unless already allowed.
    var subj_buf: [64]u8 = undefined;
    const subject = configkeys_mod.permitSubject(key, &subj_buf) orelse "Config";
    if (ops.read_only()) {
        const msg = "PLAN MODE is on: config set is a write and did not run. End the plan for approval first.";
        m.pushToolDone("config", "refused (plan mode)", 0, msg, false);
        ops.cap_store(m, s, call.id, "config", msg, arena, budget);
        return 1;
    }
    if (key.needsWriteDialog() and !ops.is_always_allowed(subject)) {
        const detail = std.fmt.allocPrint(arena, "change {s} to '{s}' for this session and future ones", .{ key.name(), value_v.string }) catch key.name();
        const answer = m.requestPermission("config", detail);
        switch (answer) {
            .allow_always => {
                ops.set_always_allowed(m, subject);
            },
            .allow => {},
            else => {
                const msg = "denied: permission required to change this setting.";
                m.pushToolDone("config", "denied", 0, msg, false);
                ops.cap_store(m, s, call.id, "config", msg, arena, budget);
                return 1;
            },
        }
    }

    // Apply the value to the live session, then persist the full snapshot so a
    // single-key set does not erase other settings on disk.
    commands_mod.applySettingValue(m, ops.to_setting(key), value_v.string);
    commands_mod.persistSettings(m);
    const msg = std.fmt.allocPrint(arena, "{s} set to '{s}' (saved to config.json)", .{ key.name(), value_v.string }) catch "setting changed";
    m.pushToolDone("config", "set", 0, msg, true);
    ops.cap_store(m, s, call.id, "config", msg, arena, budget);
    return 1;
}


fn noReadOnly() bool { return false; }
fn noAllowed(_: []const u8) bool { return true; }
fn noSetAllowed(_: *tui.Model, _: []const u8) void {}
fn noSetting(k: configkeys_mod.Key) configmenu.Setting {
    return switch (k) {
        .model => .model,
        else => .effort,
    };
}
fn noStore(_: *tui.Model, _: *session_mod.Session, _: []const u8, _: []const u8, _: []const u8, _: std.mem.Allocator, _: *ResultBudget) void {}

test "configCall: an unknown key is refused with the whitelist, not applied" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var budget: ResultBudget = .{};
    const call = Call{ .id = "c1", .name = "config", .args_json = "{\"operation\":\"get\",\"key\":\"api_key\"}" };
    try std.testing.expectEqual(@as(usize, 1), configCall(&m, &s, call, arena_state.allocator(), &budget, .{
        .read_only = noReadOnly,
        .is_always_allowed = noAllowed,
        .set_always_allowed = noSetAllowed,
        .to_setting = noSetting,
        .cap_store = noStore,
    }));
}
