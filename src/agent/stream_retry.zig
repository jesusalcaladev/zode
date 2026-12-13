const std = @import("std");
const tui = @import("app").tui;
const chat = @import("../chat.zig");
const router_mod = @import("../lib/router.zig");
const roster_mod = @import("../roster.zig");
const free_auto = @import("app").free_auto;
const submodel_mod = @import("submodel.zig");

pub const Target = submodel_mod.Target;

pub const Action = union(enum) {
    retry_request,
    cancelled,
    fail: anyerror,
};

fn noFailoverTarget(_: *tui.Model, _: []const u8) ?Target {
    return null;
}
fn noFailoverNotice(_: *tui.Model, _: Target, _: Target) void {}

pub const Ops = struct {
    cheap_router: *router_mod.State,
    quotaVerdict: *const fn (anyerror, []const u8) ?roster_mod.Why,
    switchTo: *const fn (std.mem.Allocator, roster_mod.Why, []const u8) ?free_auto.Switch,
    /// A different provider with a key and a tool-capable cached model, for
    /// when the quota verdict fires but the free pool has nothing live (or
    /// free-auto is off). Quota is a property of the pair, not of the user.
    failoverTarget: *const fn (*tui.Model, []const u8) ?Target = noFailoverTarget,
    pushFailoverNotice: *const fn (*tui.Model, Target, Target) void = noFailoverNotice,
    targetForCandidate: *const fn (*tui.Model, roster_mod.Candidate) ?Target,
    updateModelContextFromPick: *const fn (Target) void,
    pushSwitchNotice: *const fn (*tui.Model, free_auto.Switch, Target) void,
    isRetryable: *const fn (anyerror) bool,
    pushRetryNotice: *const fn (*tui.Model, anyerror, usize) void,
    waitRetry: *const fn (usize) anyerror!void,
    noteTurnFailure: *const fn (*tui.Model, anyerror, Target) void,
    setAnswering: *const fn ([]const u8) void,
    pushCheapFallbackInfo: *const fn (*tui.Model, router_mod.Why, []const u8) void,
};

pub fn handleTurnStreamError(
    gpa: std.mem.Allocator,
    m: *tui.Model,
    err: anyerror,
    attempt: usize,
    active_pick: Target,
    pick: *Target,
    used_cheap: *bool,
    rotations: *u8,
    ops: Ops,
) Action {
    // Cheap router fallback before quota/retry handling.
    if (used_cheap.*) {
        if (router_mod.onFailure(ops.cheap_router, err, chat.lastErrorBody(), active_pick.model)) {
            pick.* = active_pick;
            used_cheap.* = false;
            ops.setAnswering(pick.model);
            const w = router_mod.why(err, chat.lastErrorBody());
            ops.pushCheapFallbackInfo(m, w, pick.model);
            return .retry_request;
        }
        // Account error: fallback would fail the same way; keep cheap state off for normal handling.
        used_cheap.* = false;
        ops.setAnswering("");
    }

    // Free-auto quota rotation before retry backoff.
    if (ops.quotaVerdict(err, chat.lastErrorBody())) |why| {
        if (rotations.* < roster_mod.max_rotations_per_turn) {
            if (ops.switchTo(gpa, why, chat.lastErrorBody())) |sw| {
                if (ops.targetForCandidate(m, sw.cand)) |next| {
                    rotations.* += 1;
                    pick.* = next;
                    ops.updateModelContextFromPick(pick.*);
                    ops.pushSwitchNotice(m, sw, pick.*);
                    return .retry_request;
                }
            }
            // No live pair in the free pool: fail over to another CONNECTED
            // provider before burning three retries against a dead quota.
            // Retrying the same exhausted pair was the observed behavior:
            // "retrying in 2.0s" against a free-usage wall that cannot move.
            if (ops.failoverTarget(m, pick.*.def.id)) |next| {
                if (!std.mem.eql(u8, next.def.id, pick.*.def.id)) {
                    const prev = pick.*;
                    rotations.* += 1;
                    pick.* = next;
                    ops.updateModelContextFromPick(pick.*);
                    ops.pushFailoverNotice(m, prev, pick.*);
                    return .retry_request;
                }
            }
            // No live pair left: fall through to normal retry/terminal handling.
        }
    }

    if (ops.isRetryable(err) and attempt < 3) {
        ops.pushRetryNotice(m, err, attempt);
        ops.waitRetry(attempt) catch return .cancelled; // ESC cuts it short
        return .retry_request;
    }

    // Retries exhausted/terminal: drop pair for future turns and fail this turn.
    ops.noteTurnFailure(m, err, pick.*);
    return .{ .fail = err };
}

// ── tests ────────────────────────────────────────────────────────────────

const t = std.testing;
const providers = @import("../lib/providers.zig");

var failover_notices: usize = 0;
var retry_waits: usize = 0;

fn quotaAlways(_: anyerror, _: []const u8) ?roster_mod.Why {
    return .rate_limited;
}
fn noSwitch(_: std.mem.Allocator, _: roster_mod.Why, _: []const u8) ?free_auto.Switch {
    return null; // free pool empty / free-auto off
}
fn otherProvider(_: *tui.Model, current: []const u8) ?Target {
    _ = current;
    const def = providers.byId("openrouter").?;
    return .{ .def = def, .model = "other/model", .kind = .openai, .base_url = def.base_url, .key = null };
}
fn countNotice(_: *tui.Model, _: Target, _: Target) void {
    failover_notices += 1;
}
fn countWait(_: usize) anyerror!void {
    retry_waits += 1;
}
fn noTarget(_: *tui.Model, _: roster_mod.Candidate) ?Target {
    return null;
}
fn noopModelCtx(_: Target) void {}
fn noopSwitch(_: *tui.Model, _: free_auto.Switch, _: Target) void {}
fn retryableYes(_: anyerror) bool {
    return true;
}
fn noopNotice(_: *tui.Model, _: anyerror, _: usize) void {}
fn noopFail(_: *tui.Model, _: anyerror, _: Target) void {}
fn noopAnswer(_: []const u8) void {}
fn noopCheap(_: *tui.Model, _: router_mod.Why, _: []const u8) void {}

test "quota with no free pool fails over to another provider instead of retrying the dead pair" {
    var m = tui.Model.init(t.allocator);
    defer m.deinit();
    var cheap: router_mod.State = .{};
    const oc = providers.byId("opencode").?;
    var pick: Target = .{ .def = oc, .model = "muse...:free", .kind = .openai, .base_url = oc.base_url, .key = null };
    const active = pick;
    var used_cheap = false;
    var rotations: u8 = 0;
    failover_notices = 0;
    retry_waits = 0;

    const action = handleTurnStreamError(t.allocator, &m, error.RateLimited, 0, active, &pick, &used_cheap, &rotations, .{
        .cheap_router = &cheap,
        .quotaVerdict = quotaAlways,
        .switchTo = noSwitch,
        .failoverTarget = otherProvider,
        .pushFailoverNotice = countNotice,
        .targetForCandidate = noTarget,
        .updateModelContextFromPick = noopModelCtx,
        .pushSwitchNotice = noopSwitch,
        .isRetryable = retryableYes,
        .pushRetryNotice = noopNotice,
        .waitRetry = countWait,
        .noteTurnFailure = noopFail,
        .setAnswering = noopAnswer,
        .pushCheapFallbackInfo = noopCheap,
    });
    try t.expect(action == .retry_request);
    try t.expectEqualStrings("openrouter", pick.def.id);
    try t.expectEqual(@as(u8, 1), rotations);
    try t.expectEqual(@as(usize, 1), failover_notices);
    try t.expectEqual(@as(usize, 0), retry_waits); // never waited against the dead quota
}
