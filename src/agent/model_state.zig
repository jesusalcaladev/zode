/// Active provider/model state and turn-scoped bash allow rules.
/// Split out of `agent.zig`; the globals stay in the facade and arrive in Ctx.
const std = @import("std");
const chat = @import("../chat.zig");
const cmdsubst = @import("../lib/cmdsubst.zig");
const runtime_buffers = @import("runtime_buffers.zig");
const runtime_state = @import("runtime_state.zig");

pub const Ctx = struct {
    provider_buf: []u8,
    provider_id: *[]const u8,
    model_buf: []u8,
    model: *[]const u8,
    model_ctx: *u32,
    effort: *chat.Effort,
    answering_buf: []u8,
    answering_len: *usize,
    turn_rules: *[]const []const u8,
};

/// Copies the provider id into a static buffer and points the global at it.
pub fn setProviderId(id: []const u8, ctx: Ctx) void {
    ctx.provider_id.* = runtime_buffers.copyToBuf(ctx.provider_buf, id);
}

pub fn curModel(ctx: Ctx) []const u8 {
    return ctx.model.*;
}

pub fn setModel(name: []const u8, ctx: Ctx) void {
    setModelCtx(name, 0, ctx);
}

/// `setModel` plus the model's context window, in tokens.
///
/// **It RESETS to 0 when called without one**, on purpose. That is not a
/// default: a `setModel("")` (switching provider, `setModel(name)` from a picker)
/// must NOT keep the previous model's window, or a 200k model followed by a
/// provider whose catalogue does not publish one would keep budgeting 200k and
/// never compact. Zero means "the provider does not say", and `contextLimit`
/// falls through to the environment and then to 128k — which is exactly what it
/// did before any of this.
pub fn setModelCtx(name: []const u8, ctx_tokens: u32, ctx: Ctx) void {
    ctx.model.* = runtime_buffers.copyToBuf(ctx.model_buf, name);
    ctx.model_ctx.* = ctx_tokens;
    ctx.effort.* = chat.clampEffort(ctx.model.*, ctx.effort.*);
}

/// The model that is answering RIGHT NOW, which is not always `curModel()`.
///
/// The status bar reads this instead of `curModel()`, and it is the only thing
/// that makes `/free-auto` and the cheap router diagnosable: a mode you cannot
/// see is a mode where "the model ignored my edit" cannot be told apart from
/// "the model was never asked".
///
/// The cheap router flips this for the duration of the turn; `/free-auto` sets
/// the same field for its own. Empty means "the active model", so the common
/// case costs nothing.
pub fn setAnswering(model: []const u8, ctx: Ctx) void {
    ctx.answering_len.* = runtime_buffers.setAnsweringBuf(ctx.answering_buf, model);
}

pub fn curAnswering(ctx: Ctx) []const u8 {
    if (ctx.answering_len.* == 0) return ctx.model.*;
    return ctx.answering_buf[0..ctx.answering_len.*];
}

/// The active model's context window, 0 when nothing knows it.
///
/// OpenRouter publishes `context_length` in the catalogue, `roster.zig` already
/// carries it for the free pool, and until this existed the compaction budget
/// ignored all of it and used a fixed 128k. On a 1M model that is a budget of
/// 102k for a window that would take 800k — the compaction starts, and the
/// tier-2 summary, and the LLM call that costs money, thousands of tokens early.
pub fn curModelContext(ctx: Ctx) u32 {
    return ctx.model_ctx.*;
}

/// The effort level that actually goes in the request.
///
/// Everybody uses this instead of `current_effort`, because `current_effort` is
/// the user's PREFERENCE and this is the reality after going through the model's
/// ladder: a model with no knob returns its default, and one that does not have
/// the requested level degrades. The preference is stored apart so that changing
/// models does not lose what the user had picked.
pub fn effectiveEffort(ctx: Ctx) chat.Effort {
    return runtime_state.effectiveEffortFor(ctx.model.*, ctx.effort.*);
}

pub fn bashAllowedByTurnRules(command: []const u8, ctx: Ctx) bool {
    if (ctx.turn_rules.*.len == 0) return false;
    return cmdsubst.matchesAllowRules(command, ctx.turn_rules.*);
}

/// Installs turn-scoped bash allow rules for the current turn; returns the
/// previous value to restore (LIFO). Used to keep global turn state scoped.
pub fn installTurnBashAllowRules(rules: []const []const u8, ctx: Ctx) []const []const u8 {
    const prev = ctx.turn_rules.*;
    ctx.turn_rules.* = rules;
    return prev;
}

pub fn restoreTurnBashAllowRules(prev: []const []const u8, ctx: Ctx) void {
    ctx.turn_rules.* = prev;
}

fn stubCtx(
    provider_buf: []u8,
    provider_id: *[]const u8,
    model_buf: []u8,
    model: *[]const u8,
    model_ctx: *u32,
    effort: *chat.Effort,
    answering_len: *usize,
    rules: *[]const []const u8,
) Ctx {
    return .{
        .provider_buf = provider_buf,
        .provider_id = provider_id,
        .model_buf = model_buf,
        .model = model,
        .model_ctx = model_ctx,
        .effort = effort,
        .answering_buf = &.{},
        .answering_len = answering_len,
        .turn_rules = rules,
    };
}

test "setModelCtx: the name is copied and an absent window resets to zero" {
    var pbuf: [128]u8 = undefined;
    var mbuf: [128]u8 = undefined;
    var pid: []const u8 = "opencode";
    var model: []const u8 = "";
    var ctx_tokens: u32 = 200_000;
    var effort: chat.Effort = .medium;
    var rules: []const []const u8 = &.{};
    var answering_len: usize = 0;
    const c = stubCtx(&pbuf, &pid, &mbuf, &model, &ctx_tokens, &effort, &answering_len, &rules);

    setModelCtx("gpt-5", 128_000, c);
    try std.testing.expectEqualStrings("gpt-5", curModel(c));
    try std.testing.expectEqual(@as(u32, 128_000), curModelContext(c));
    setModelCtx("", 0, c);
    try std.testing.expectEqual(@as(u32, 0), curModelContext(c));
}

test "turn-scoped bash rules: install returns the previous, restore is LIFO" {
    var pbuf: [128]u8 = undefined;
    var mbuf: [128]u8 = undefined;
    var pid: []const u8 = "opencode";
    var model: []const u8 = "";
    var ctx_tokens: u32 = 0;
    var effort: chat.Effort = .medium;
    var rules: []const []const u8 = &.{};
    var answering_len: usize = 0;
    const c = stubCtx(&pbuf, &pid, &mbuf, &model, &ctx_tokens, &effort, &answering_len, &rules);

    try std.testing.expect(!bashAllowedByTurnRules("git status", c));
    const prev = installTurnBashAllowRules(&.{"git status"}, c);
    try std.testing.expectEqual(@as(usize, 0), prev.len);
    restoreTurnBashAllowRules(prev, c);
    try std.testing.expectEqual(@as(usize, 0), rules.len);
}
