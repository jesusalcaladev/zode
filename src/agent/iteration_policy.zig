/// Iteration limits and the loop budget ladder.
///
/// Extracted from `agent.zig`. Env and the session's `/iter` override arrive in
/// `Ctx`, so the same policy serves the TUI and the headless runner.
const std = @import("std");
const tui = @import("app").tui;
const taskloop = @import("../lib/taskloop.zig");

pub const default_goal_hard: usize = 60;

pub const Ctx = struct {
    env: ?*const std.process.Environ.Map,
    override: *usize,
    default_limit: usize,
    env_get: *const fn (?*const std.process.Environ.Map, []const u8) ?[]const u8,
};

/// Returns the effective iteration target for this session:
///   ctx.override.*   (the user's explicit /iter, if any)
///   ZODE_MAX_ITER env     (the environment default)
///   ctx.default_limit (12, the compiled-in floor)
/// short because the user forgot to raise the limit. The user's /iter always
/// wins when it is higher than both — the developer is in charge.
pub fn iterationLimit(ctx: Ctx) usize {
    var best: usize = ctx.default_limit;
    const raw = ctx.env_get(ctx.env, "ZODE_MAX_ITER") orelse "";
    if (raw.len > 0) {
        const n = std.fmt.parseInt(usize, raw, 10) catch ctx.default_limit;
        if (n > best) best = n;
    }
    if (ctx.override.* > best) best = ctx.override.*;
    if (best < 8) best = 8;
    if (best > 200) best = 200;
    return best;
}

/// The CEILING, which only a `/goal` ever reaches.
///
/// ## Why there are two numbers
///
/// The soft limit (12) exists to stop a runaway loop. It was also, by accident, the
/// only limit: a task that needed 14 got cut at 12 and the user typed "continue", which
/// is the failure this whole feature exists to remove.
///
/// Two numbers separates the two jobs. The soft one is what `/bench` measures against
/// — it is a REPORTED target, not a wall. The hard one is the wall, and it is generous
/// on purpose: the cases that hit it are tasks that cannot be finished here, and those
/// should end by saying `blocked`, not by being silently truncated.
///
/// `ZODE_GOAL_MAX` overrides it. It is not clamped to anything sensible beyond a
/// ceiling, because a user who sets it wants exactly that.

/// The ceiling that applies to the turn in progress, and the one the status bar has to
/// print. Extracted because the number in the UI and the number the loop uses were two
/// reads of the same idea, and only the loop's was right.
pub fn statusIterationLimit(m: *const tui.Model, ctx: Ctx) usize {
    return if (m.goal.isOpen()) goalHardLimit(ctx) else iterationLimit(ctx);
}

pub fn goalHardLimit(ctx: Ctx) usize {
    const raw = ctx.env_get(ctx.env, "ZODE_GOAL_MAX") orelse return @max(iterationLimit(ctx) * 3, default_goal_hard);
    const n = std.fmt.parseInt(usize, raw, 10) catch return @max(iterationLimit(ctx) * 3, default_goal_hard);
    return @max(n, iterationLimit(ctx));
}

/// Whether the task-scoped loop (budget ladder + completion contract) is on.
/// Default `1` (PR3): `ZODE_LOOP_V2=0` restores byte-identical old behaviour.
pub fn loopV2(ctx: Ctx) bool {
    const raw = ctx.env_get(ctx.env, "ZODE_LOOP_V2") orelse return true;
    if (std.mem.eql(u8, raw, "0") or std.ascii.eqlIgnoreCase(raw, "off") or std.ascii.eqlIgnoreCase(raw, "false")) return false;
    return true;
}

/// Read a usize env var with a fallback.
fn loopEnvUsize(ctx: Ctx, name: []const u8, fallback: usize) usize {
    const raw = ctx.env_get(ctx.env, name) orelse return fallback;
    return std.fmt.parseInt(usize, raw, 10) catch fallback;
}

/// Declared per-turn USD ceiling (`ZODE_TURN_BUDGET_USD`), 0 = none. A
/// malformed or negative value declares nothing: a budget nobody meant is
/// worse than no budget.
pub fn turnBudgetUsd(ctx: Ctx) f64 {
    const raw = ctx.env_get(ctx.env, "ZODE_TURN_BUDGET_USD") orelse return 0;
    const v = std.fmt.parseFloat(f64, raw) catch return 0;
    return if (std.math.isFinite(v) and v > 0) v else 0;
}

/// Session-cost notice threshold (`ZODE_COST_NOTICE_USD`): once the session
/// total crosses it, one notice names the spend and points at `/cost`.
/// Unset means the reference default ($5); `0`, a malformed or negative
/// value disables it — an undeclared notice must never fire by accident.
pub fn costNoticeUsd(ctx: Ctx) f64 {
    const raw = ctx.env_get(ctx.env, "ZODE_COST_NOTICE_USD") orelse return 5;
    const v = std.fmt.parseFloat(f64, raw) catch return 0;
    return if (std.math.isFinite(v) and v > 0) v else 0;
}

/// Declared per-turn OUTPUT-token budget (`ZODE_TOKEN_BUDGET`), 0 = none.
/// The token twin of `turnBudgetUsd`: unlike USD it means something for
/// unpriced/free models, whose spend stays 0 and whose cost curve is inert.
pub fn turnBudgetTokens(ctx: Ctx) u64 {
    const raw = ctx.env_get(ctx.env, "ZODE_TOKEN_BUDGET") orelse return 0;
    const v = std.fmt.parseInt(u64, raw, 10) catch return 0;
    return v;
}

/// Declared per-turn wall-clock ceiling (`ZODE_TURN_DEADLINE_S`), 0 = none.
pub fn turnDeadlineS(ctx: Ctx) u64 {
    return loopEnvUsize(ctx, "ZODE_TURN_DEADLINE_S", 0);
}

/// Task-class preload, applied ON TOP of the env-derived budget. A `long`
/// task (open goal, or a plan with several steps) earns more extensions by
/// progress — unless the user declared `ZODE_LOOP_EXTENSIONS` themselves,
/// which always wins. `probe` and `change` change nothing here: a probe's
/// fast path lives in the exit gate's strictness, not in its budget.
pub fn adjustForKind(ctx: Ctx, b: *taskloop.Budget, kind: taskloop.Kind) void {
    if (kind != .long) return;
    if (ctx.env_get(ctx.env, "ZODE_LOOP_EXTENSIONS") != null) return;
    b.max_extensions = @max(b.max_extensions, 6);
}

fn applyTurnCeilings(ctx: Ctx, b: *taskloop.Budget) void {
    b.budget_usd = turnBudgetUsd(ctx);
    b.budget_tokens = turnBudgetTokens(ctx);
    b.deadline_s = @intCast(turnDeadlineS(ctx));
}

/// The wall for an ordinary turn: `ZODE_LOOP_MAX`, or `max(3*soft, 60)`,
/// clamped to `soft..400`. A `/goal` turn keeps `ZODE_GOAL_MAX`.
pub fn loopHardLimit(m: *const tui.Model, ctx: Ctx) usize {
    if (m.goal.isOpen()) return goalHardLimit(ctx);
    if (!loopV2(ctx)) return iterationLimit(ctx);
    const fallback = @max(iterationLimit(ctx) * 3, default_goal_hard);
    const raw = loopEnvUsize(ctx, "ZODE_LOOP_MAX", fallback);
    return @max(@min(raw, 400), iterationLimit(ctx));
}

/// The budget for a turn: soft target, hard wall, grant per extension.
pub fn loopBudget(m: *const tui.Model, ctx: Ctx) taskloop.Budget {
    const soft = iterationLimit(ctx);
    var b = taskloop.Budget.init(soft, loopHardLimit(m, ctx));
    b.grant = loopEnvUsize(ctx, "ZODE_LOOP_GRANT", soft);
    b.max_extensions = @intCast(@min(loopEnvUsize(ctx, "ZODE_LOOP_EXTENSIONS", 3), 16));
    applyTurnCeilings(ctx, &b);
    return b;
}

/// The budget for a headless turn: same ladder, no Model. `env` is used only
/// to read `ZODE_LOOP_MAX`, `ZODE_LOOP_GRANT` and `ZODE_LOOP_EXTENSIONS`.
pub fn loopBudgetFor(env: ?*const std.process.Environ.Map, ctx: Ctx) taskloop.Budget {
    const soft = iterationLimit(ctx);
    const fallback = @max(soft * 3, default_goal_hard);
    var b = taskloop.Budget.init(soft, fallback);
    if (env) |e| {
        const raw = e.get("ZODE_LOOP_MAX") orelse "";
        const hard = std.fmt.parseInt(usize, raw, 10) catch fallback;
        b.hard = @max(@min(hard, 400), soft);
        b.grant = std.fmt.parseInt(usize, e.get("ZODE_LOOP_GRANT") orelse "", 10) catch soft;
        b.max_extensions = @intCast(@min(std.fmt.parseInt(usize, e.get("ZODE_LOOP_EXTENSIONS") orelse "", 10) catch 3, 16));
    }
    applyTurnCeilings(ctx, &b);
    return b;
}

fn stubGet(env: ?*const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    if (env) |e| return e.get(key);
    return null;
}

fn stubCtx(env: ?*const std.process.Environ.Map, override: *usize) Ctx {
    return .{ .env = env, .override = override, .default_limit = 12, .env_get = stubGet };
}

test "iterationLimit: override wins, env lifts the floor, both are clamped" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    var override: usize = 0;

    try std.testing.expectEqual(@as(usize, 12), iterationLimit(stubCtx(null, &override)));
    try map.put("ZODE_MAX_ITER", "30");
    try std.testing.expectEqual(@as(usize, 30), iterationLimit(stubCtx(&map, &override)));
    override = 40;
    try std.testing.expectEqual(@as(usize, 40), iterationLimit(stubCtx(&map, &override)));
    override = 1;
    try std.testing.expectEqual(@as(usize, 30), iterationLimit(stubCtx(&map, &override)));
}

test "costNoticeUsd: unset is the $5 default, declared values gate it" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    var override: usize = 0;
    try std.testing.expectEqual(@as(f64, 5), costNoticeUsd(stubCtx(&map, &override)));
    try map.put("ZODE_COST_NOTICE_USD", "12.5");
    try std.testing.expectEqual(@as(f64, 12.5), costNoticeUsd(stubCtx(&map, &override)));
    try map.put("ZODE_COST_NOTICE_USD", "0");
    try std.testing.expectEqual(@as(f64, 0), costNoticeUsd(stubCtx(&map, &override)));
    try map.put("ZODE_COST_NOTICE_USD", "soon");
    try std.testing.expectEqual(@as(f64, 0), costNoticeUsd(stubCtx(&map, &override)));
}

test "turnBudgetTokens: unset and malformed are none, declared parses" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    var override: usize = 0;
    try std.testing.expectEqual(@as(u64, 0), turnBudgetTokens(stubCtx(&map, &override)));
    try map.put("ZODE_TOKEN_BUDGET", "250000");
    try std.testing.expectEqual(@as(u64, 250_000), turnBudgetTokens(stubCtx(&map, &override)));
    try map.put("ZODE_TOKEN_BUDGET", "soon");
    try std.testing.expectEqual(@as(u64, 0), turnBudgetTokens(stubCtx(&map, &override)));
    try map.put("ZODE_TOKEN_BUDGET", "-5");
    try std.testing.expectEqual(@as(u64, 0), turnBudgetTokens(stubCtx(&map, &override)));
}

test "loopV2: off, 0 and false disable the task-scoped loop" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    var override: usize = 0;
    try std.testing.expect(loopV2(stubCtx(null, &override)));
    for ([_][]const u8{ "0", "off", "FALSE" }) |v| {
        try map.put("ZODE_LOOP_V2", v);
        try std.testing.expect(!loopV2(stubCtx(&map, &override)));
    }
}

test "loopBudgetFor: the same ladder knobs as the TUI, clamped to the hard wall" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    var override: usize = 0;
    try map.put("ZODE_LOOP_MAX", "100");
    try map.put("ZODE_LOOP_GRANT", "7");
    try map.put("ZODE_LOOP_EXTENSIONS", "2");
    const b = loopBudgetFor(&map, stubCtx(&map, &override));
    try std.testing.expectEqual(@as(usize, 12), b.soft);
    try std.testing.expectEqual(@as(usize, 100), b.hard);
    try std.testing.expectEqual(@as(usize, 7), b.grant);
    try std.testing.expectEqual(@as(u8, 2), b.max_extensions);

    // A hard wall under the soft limit is lifted to it, never below.
    try map.put("ZODE_LOOP_MAX", "3");
    try std.testing.expectEqual(@as(usize, 12), loopBudgetFor(&map, stubCtx(&map, &override)).hard);
}

test "goalHardLimit: ZODE_GOAL_MAX cannot go below the soft limit" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    var override: usize = 0;
    try map.put("ZODE_GOAL_MAX", "5");
    try std.testing.expectEqual(@as(usize, 12), goalHardLimit(stubCtx(&map, &override)));
    try map.put("ZODE_GOAL_MAX", "80");
    try std.testing.expectEqual(@as(usize, 80), goalHardLimit(stubCtx(&map, &override)));
}

test "adjustForKind: long earns extensions unless the user declared them" {
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    var override: usize = 0;
    var b = loopBudgetFor(&map, stubCtx(&map, &override));
    try std.testing.expectEqual(@as(u8, 3), b.max_extensions);
    adjustForKind(stubCtx(&map, &override), &b, .probe);
    try std.testing.expectEqual(@as(u8, 3), b.max_extensions);
    adjustForKind(stubCtx(&map, &override), &b, .long);
    try std.testing.expectEqual(@as(u8, 6), b.max_extensions);
    // An explicit user declaration always wins over the class preload.
    try map.put("ZODE_LOOP_EXTENSIONS", "2");
    var b2 = loopBudgetFor(&map, stubCtx(&map, &override));
    adjustForKind(stubCtx(&map, &override), &b2, .long);
    try std.testing.expectEqual(@as(u8, 2), b2.max_extensions);
}
