/// Applying a provider or model chosen in the palette, from the TUI.
///
/// Extracted from `agent.zig`. Provider lookup, model setters and the two
/// startup-side effects (context refresh, "last model" memory) arrive as Ops.
const std = @import("std");
const tui = @import("app").tui;
const providers = @import("../lib/providers.zig");

pub const Ops = struct {
    config_find: *const fn ([]const u8) ?*const providers.ProviderDef,
    set_provider: *const fn ([]const u8) void,
    set_model: *const fn ([]const u8) void,
    set_model_ctx: *const fn ([]const u8, u32) void,
    cur_model: *const fn () []const u8,
    clear_router_warning: *const fn () void,
    router_warn: *const fn (*tui.Model, []const u8) void,
    reset_cheap: *const fn (*tui.Model) void,
    refresh: *const fn (*tui.Model) void,
    persist: *const fn () void,
};

pub fn applyProvider(m: *tui.Model, id: []const u8, ops: Ops) !void {
    try applyProviderOpts(m, id, ops, true);
}

/// Same switch with NO toast. Used when the provider change is a side effect
/// of picking a model: the model toast is the one the user needs, and three
/// stacked notifications for one action ("Provider → …", "that model was from
/// another provider…", "Model → …") read as noise.
pub fn applyProviderQuiet(m: *tui.Model, id: []const u8, ops: Ops) !void {
    try applyProviderOpts(m, id, ops, false);
}

fn applyProviderOpts(m: *tui.Model, id: []const u8, ops: Ops, announce: bool) !void {
    const def = ops.config_find(id) orelse providers.byId(id) orelse {
        const msg = std.fmt.allocPrint(m.allocator, "unknown provider: {s}", .{id}) catch return;
        m.pushInfoOwned(msg);
        return;
    };
    ops.set_provider(def.id);
    // A model from the PREVIOUS provider is no good for the new one (that is what
    // happened when going from opencode to anthropic: an opencode id in a
    // Messages API request is a 400). With no compiled `default_model`, the only
    // honest thing is to leave it empty and let the new provider's catalogue
    // resolve it.
    const had_model = ops.cur_model().len > 0;
    ops.set_model("");
    // And ONLY if the provider declares one of its own (the user's config.json)
    // is it used.
    if (def.default_model.len > 0) ops.set_model(def.default_model);
    if (announce) {
        if (had_model and def.default_model.len == 0) {
            // ONE toast, not two: the model of the previous provider is gone,
            // and the next step is to pick one from this provider's catalog.
            m.pushFeedbackFmt("Provider → {s} · pick a model", .{def.id});
        } else {
            m.pushFeedbackFmt("Provider → {s} · model {s}", .{
                def.id,
                if (ops.cur_model().len > 0) ops.cur_model() else "(auto: picked from the catalog)",
            });
        }
    }
    ops.refresh(m);
    ops.persist();
}

/// Applies a model chosen in the palette (or in `/model`).
///
/// `ctx_tokens` is the model's context window, 0 when the provider does not
/// publish it. It goes through `setModelCtx` so the compaction budget is the
/// model's instead of a constant, and it is reset on every model change: keeping
/// the previous model's window after switching to one that does not publish
/// theirs would budget against a model that is no longer answering.
pub fn applyModel(m: *tui.Model, name: []const u8, ctx_tokens: u32, ops: Ops) !void {
    ops.set_model_ctx(name, ctx_tokens);
    ops.clear_router_warning(); // a new model deserves a new verdict
    ops.router_warn(m, name);
    ops.reset_cheap(m);
    m.pushFeedbackFmt("Model → {s}", .{name});
    ops.refresh(m);
    ops.persist();
}




var test_model_name: []const u8 = "";
var test_ctx_tokens: u32 = 0;
fn noFind(_: []const u8) ?*const providers.ProviderDef {
    return null;
}
fn noSet(_: []const u8) void {}
fn testSetModelCtx(name: []const u8, ctx: u32) void {
    test_model_name = name;
    test_ctx_tokens = ctx;
}
fn noModel() []const u8 {
    return "";
}
fn noClear() void {}
fn noWarn(_: *tui.Model, _: []const u8) void {}
fn noCheap(_: *tui.Model) void {}
fn noRefresh(_: *tui.Model) void {}
fn noPersist() void {}

test "applyModel: a chosen model carries its context window into setModelCtx" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    test_model_name = "";
    test_ctx_tokens = 0;
    try applyModel(&m, "a-model", 200_000, .{
        .config_find = noFind,
        .set_provider = noSet,
        .set_model = noSet,
        .set_model_ctx = testSetModelCtx,
        .cur_model = noModel,
        .clear_router_warning = noClear,
        .router_warn = noWarn,
        .reset_cheap = noCheap,
        .refresh = noRefresh,
        .persist = noPersist,
    });
    try std.testing.expectEqualStrings("a-model", test_model_name);
    try std.testing.expectEqual(@as(u32, 200_000), test_ctx_tokens);
}
