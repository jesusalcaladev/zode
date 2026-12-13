/// Catalog choices that must be made in ONE place: the TUI and `--chat` pick
/// the same fallback model and the same output cap from the same provider data.
///
/// Extracted from `agent.zig`. Pure: no `Model`, no network, no globals.
const std = @import("std");
const providers = @import("../lib/providers.zig");
const models_mod = @import("../lib/models.zig");

/// The catalog choice for a provider the user has NOT picked a model for.
///
/// ONE function and not two, because the TUI (`resolveModel`) and `--chat`
/// (`resolveModelHeadless`) must not disagree: two pickers that each decide "the
/// first free model" drift the day one of them learns a new rule, and the drift
/// only shows up as a bug report about `--chat` behaving differently against the
/// same provider.
pub const CatalogChoice = struct {
    model: models_mod.Model,
    /// The sentence that says WHY, for the history: a silent choice is
    /// indistinguishable from a hardcoded default.
    why: []const u8,
};

pub fn chooseCatalogModel(def: *const providers.ProviderDef, list: []const models_mod.Model) ?CatalogChoice {
    if (list.len == 0) return null;

    // 1. The provider's OWN preference list, in the order the provider wrote it.
    //
    // NVIDIA publishes 85 models and the first one is `01-ai/yi-large`, long
    // retired: "the first entry in the catalog" is not a choice there, it is the
    // oldest row. The preference list is a suggestion (a retired id fails loudly
    // at the first request), and anything not present in the catalog is skipped
    // instead of guessed.
    // A model that declares no tool support can never drive the loop, so it
    // is skipped at every rung (the last resort below keeps it only when
    // NOTHING in the catalog supports tools).
    for (def.preferred_models) |want| {
        for (list) |info| {
            if (!info.supports_tools) continue;
            if (std.mem.eql(u8, info.id, want)) {
                return .{ .model = info, .why = "one of its preferred models" };
            }
        }
    }

    // 2. The first free model (alphabetical, so the answer is stable between
    //    runs), else the first tool-capable entry, else the first entry.
    var best: ?models_mod.Model = null;
    for (list) |info| {
        if (!info.supports_tools) continue;
        if (!isFree(info)) continue;
        if (best == null or std.mem.lessThan(u8, info.id, best.?.id)) best = info;
    }
    if (best) |b| return .{ .model = b, .why = "the first free model in its catalog" };
    for (list) |info| {
        if (info.supports_tools) return .{ .model = info, .why = "the first tool-capable model in its catalog" };
    }
    return .{ .model = list[0], .why = "the first model in its catalog (it publishes no free ones)" };
}

/// What a cached catalog says about one model id's tool support.
///
/// `unknown` covers BOTH "the catalog has no row for this id" and "no catalog
/// was read": publishing nothing is not publishing incapability, and the
/// preflight must only block on an explicit `supports_tools = false`.
pub const Capability = enum { capable, incapable, unknown };

pub fn capabilityOf(list: []const models_mod.Model, model_id: []const u8) Capability {
    for (list) |info| {
        if (std.mem.eql(u8, info.id, model_id)) {
            return if (info.supports_tools) .capable else .incapable;
        }
    }
    return .unknown;
}

/// Is this model free?
///
/// [roster] It used to look only at the `-free` suffix, which is opencode's
/// convention. OpenRouter uses `:free`, and some providers use no suffix at all
/// and just publish a price of 0, so `/model` marked one single provider as
/// "free" and the free-model pool came out nearly empty. It is `models.is_free`
/// now, which combines the three signals (`models.isFreeId` +
/// `models.isFreeByPrice`).
pub fn isFree(m: models_mod.Model) bool {
    return m.is_free;
}

pub fn freeFirst(_: void, a: models_mod.Model, b: models_mod.Model) bool {
    const fa = isFree(a);
    const fb = isFree(b);
    if (fa != fb) return fa;
    return std.mem.lessThan(u8, a.id, b.id);
}

/// How many output tokens this request may ask for: the provider's cap, and the
/// user's ceiling on top of it.
///
/// Two numbers because they answer different questions. The provider cap
/// (`max_output_tokens` in the provider table) exists because a hosted service
/// validates `max_tokens` per MODEL and some of its models top out at 4096:
/// `medium` sends 32768 and the turn dies before the first token. A user can
/// SURPASS that by picking a model with a lower limit still (NVIDIA's catalog
/// mixes 4096 and 32768), which is why `ZODE_MAX_OUTPUT_TOKENS` is a hard
/// ceiling on top instead of a replacement: the smaller of the two wins, and 0
/// means "no opinion".
pub fn outputCapFor(def: *const providers.ProviderDef, env: ?*const std.process.Environ.Map) u32 {
    const from_env: u32 = blk: {
        const raw = if (env) |e| (e.get("ZODE_MAX_OUTPUT_TOKENS") orelse break :blk 0) else break :blk 0;
        break :blk std.fmt.parseInt(u32, raw, 10) catch 0;
    };
    if (from_env == 0) return def.max_output_tokens;
    if (def.max_output_tokens == 0) return from_env;
    return @min(def.max_output_tokens, from_env);
}

test "chooseCatalogModel: the preferred list wins over the first catalog row" {
    // NVIDIA publishes 85 models and the first is `01-ai/yi-large`, long
    // retired. "First entry in the catalog" is not a choice there: it is the
    // oldest row, and the request dies with a 410 on the first turn.
    const def = providers.byId("nvidia").?;
    const list = [_]models_mod.Model{
        .{ .id = "01-ai/yi-large", .owned_by = "nvidia" },
        .{ .id = "nvidia/nemotron-3-super-120b-a12b", .owned_by = "nvidia" },
        .{ .id = "z-ai/glm-5.3", .owned_by = "nvidia" },
    };
    const choice = chooseCatalogModel(def, &list) orelse return error.TestUnexpectedResult;
    // The PREFERENCE LIST is the priority, not the catalog's row order: the
    // first preferred id present here is GLM-5.3, even though Nemotron is
    // published before it.
    try std.testing.expectEqualStrings("z-ai/glm-5.3", choice.model.id);
    try std.testing.expect(std.mem.indexOf(u8, choice.why, "preferred") != null);
}

test "chooseCatalogModel: a preferred id absent from the catalog is skipped, not guessed" {
    const def = providers.byId("nvidia").?;
    const list = [_]models_mod.Model{
        .{ .id = "some/other-model", .owned_by = "nvidia" },
        .{ .id = "nvidia/nemotron-3.5-lightning-30b-a3b", .owned_by = "nvidia" },
    };
    const choice = chooseCatalogModel(def, &list) orelse return error.TestUnexpectedResult;
    // GLM leads the preference list but is not in THIS catalog, so the answer is
    // the next preferred id that is, not a guess and not the first row.
    try std.testing.expectEqualStrings("nvidia/nemotron-3.5-lightning-30b-a3b", choice.model.id);
}

test "chooseCatalogModel: without a preference list, the first free, else the first entry" {
    const def = providers.byId("groq").?;
    const list = [_]models_mod.Model{
        .{ .id = "z-model", .owned_by = "groq" },
        .{ .id = "a-model", .owned_by = "groq", .is_free = true },
    };
    const choice = chooseCatalogModel(def, &list) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("a-model", choice.model.id);
    const paid = [_]models_mod.Model{.{ .id = "z-model", .owned_by = "groq" }};
    const fallback = chooseCatalogModel(def, &paid) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("z-model", fallback.model.id);
}

test "outputCapFor: the provider cap and the user's ceiling, smaller wins" {
    // The provider cap alone is not enough: NVIDIA's catalog mixes models whose
    // per-model maxima are 4096 and 32768, so the value that works for the
    // preferred model can still be a 400 on the one the user picked by hand.
    // `ZODE_MAX_OUTPUT_TOKENS` is the escape hatch, and it can only LOWER.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const nvidia = providers.byId("nvidia").?;

    // No variable: the provider's own cap.
    try std.testing.expectEqual(@as(u32, 16384), outputCapFor(nvidia, null));

    // Lower than the provider cap: the user's number wins.
    const low: [:0]const u8 = "ZODE_MAX_OUTPUT_TOKENS=4096\x00";
    try env.putPosixBlock(.{ .slice = &.{low} });
    try std.testing.expectEqual(@as(u32, 4096), outputCapFor(nvidia, &env));

    // Higher: the provider cap still protects the request.
    var env2 = std.process.Environ.Map.init(std.testing.allocator);
    defer env2.deinit();
    const high: [:0]const u8 = "ZODE_MAX_OUTPUT_TOKENS=65536\x00";
    try env2.putPosixBlock(.{ .slice = &.{high} });
    try std.testing.expectEqual(@as(u32, 16384), outputCapFor(nvidia, &env2));

    // A provider with no cap of its own takes the user's ceiling as-is.
    const groq = providers.byId("groq").?;
    try std.testing.expectEqual(@as(u32, 65536), outputCapFor(groq, &env2));

    // Garbage or 0 means "no opinion", not "send zero tokens".
    var env3 = std.process.Environ.Map.init(std.testing.allocator);
    defer env3.deinit();
    const bad: [:0]const u8 = "ZODE_MAX_OUTPUT_TOKENS=not-a-number\x00";
    try env3.putPosixBlock(.{ .slice = &.{bad} });
    try std.testing.expectEqual(@as(u32, 16384), outputCapFor(nvidia, &env3));
}

test "chooseCatalogModel: a free model without tools is skipped for a tool-capable one" {
    const def = providers.byId("openrouter").?;
    const list = [_]models_mod.Model{
        .{ .id = "aaa/chat-only:free", .owned_by = "x", .is_free = true, .supports_tools = false },
        .{ .id = "zzz/with-tools:free", .owned_by = "x", .is_free = true, .supports_tools = true },
    };
    const choice = chooseCatalogModel(def, &list) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("zzz/with-tools:free", choice.model.id);
}

test "capabilityOf: only an explicit no-tools row blocks" {
    const list = [_]models_mod.Model{
        .{ .id = "chat/only", .owned_by = "x", .supports_tools = false },
        .{ .id = "with/tools", .owned_by = "x", .supports_tools = true },
    };
    try std.testing.expectEqual(Capability.incapable, capabilityOf(&list, "chat/only"));
    try std.testing.expectEqual(Capability.capable, capabilityOf(&list, "with/tools"));
    try std.testing.expectEqual(Capability.unknown, capabilityOf(&list, "not-published"));
    try std.testing.expectEqual(Capability.unknown, capabilityOf(&[_]models_mod.Model{}, "chat/only"));
}
