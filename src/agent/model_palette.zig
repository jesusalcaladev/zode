/// Building the model palette items from connected providers' cached catalogs.
///
/// Extracted from `agent.zig`. The provider catalogue and IO arrive via `Ctx`;
/// item ownership stays with the caller (palette.freeItems).
const std = @import("std");
const tui = @import("app").tui;
const palette = @import("app").palette;
const models_mod = @import("../lib/models.zig");
const providers = @import("../lib/providers.zig");
const modelcache = @import("../lib/modelcache.zig");
const model_catalog = @import("model_catalog.zig");
const config_mod = @import("../config.zig");

fn neverDisabled(_: []const u8) bool {
    return false;
}

pub const Ctx = struct {
    io: std.Io,
    all_providers: *const fn (std.mem.Allocator) []const providers.ProviderDef,
    active_def: *const fn (?*const std.process.Environ.Map) *const providers.ProviderDef,
    cur_provider: *const fn () []const u8,
    /// The model in use, so its row can say `current`.
    cur_model: *const fn () []const u8,
    provider_disabled: *const fn ([]const u8) bool = neverDisabled,
};

pub fn buildModelItems(m: *tui.Model, list: []models_mod.Model, ctx: Ctx) ?[]palette.Item {
    // A fresh network list wins over the disk cache. The old version ignored
    // the argument and re-read the cache, so the worker's fetch was discarded
    // and the palette never showed the update (it kept reading `ctx.io`
    // from the worker thread too).
    if (list.len > 0) return fallbackModelItems(m, list, ctx);
    const gpa = m.allocator;
    var defs_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer defs_arena_state.deinit();
    const defs = ctx.all_providers(defs_arena_state.allocator());

    // Single pass into ArrayList: the old count-then-fill re-read the cache
    // twice and could overflow `items` if a warmupWorker write landed
    // between the passes (TOCTOU).
    //
    // PROVIDER rows come first. The palette is two columns (providers on the
    // left, models on the right), and without these rows the left column only
    // held "+ connect": Tab into it and typing a provider name filtered
    // nothing, because `provider_query` in `palette.refilter` needs a provider
    // item to match. The tests had providers injected by hand, so the suite
    // stayed green while the real modal was broken.
    var items: std.ArrayList(palette.Item) = .empty;
    defer items.deinit(gpa);
    var any_connected = false;
    var model_count: usize = 0;
    for (defs) |d| {
        if (ctx.provider_disabled(d.id)) continue;
        if (!providers.hasKey(&d, m.environ)) continue;
        any_connected = true;
        appendProviderRow(gpa, &items, &d, std.mem.eql(u8, d.id, ctx.cur_provider()), true, ctx);
        var cache_arena = std.heap.ArenaAllocator.init(gpa);
        defer cache_arena.deinit();
        if (modelcache.read(ctx.io, m.environ, cache_arena.allocator(), d.id, d.models_url)) |entry| {
            // Sort each provider's cache free-first for stable order.
            const sorted = cache_arena.allocator().dupe(models_mod.Model, entry.models) catch continue;
            defer cache_arena.allocator().free(sorted);
            std.mem.sort(models_mod.Model, sorted, {}, model_catalog.freeFirst);
            for (sorted) |mi| {
                if (appendModelRow(gpa, &items, d.id, mi, std.mem.eql(u8, mi.id, ctx.cur_model()))) model_count += 1;
            }
        }
    }
    // Fallback to active provider when no connected cache had models
    if (model_count == 0 and !any_connected) {
        const active_def = ctx.active_def(m.environ);
        const active_id = ctx.cur_provider();
        if (active_def.id.len > 0 and !ctx.provider_disabled(active_def.id)) {
            appendProviderRow(gpa, &items, active_def, true, providers.hasKey(active_def, m.environ), ctx);
            var cache_arena = std.heap.ArenaAllocator.init(gpa);
            defer cache_arena.deinit();
            if (modelcache.read(ctx.io, m.environ, cache_arena.allocator(), active_def.id, active_def.models_url)) |entry| {
                const sorted = cache_arena.allocator().dupe(models_mod.Model, entry.models) catch return null;
                defer cache_arena.allocator().free(sorted);
                std.mem.sort(models_mod.Model, sorted, {}, model_catalog.freeFirst);
                for (sorted) |mi| {
                    const owner = if (active_id.len > 0) active_id else active_def.id;
                    if (appendModelRow(gpa, &items, owner, mi, std.mem.eql(u8, mi.id, ctx.cur_model()))) model_count += 1;
                }
            }
        }
    }
    if (items.items.len == 0) return null;
    const out = gpa.alloc(palette.Item, items.items.len + 1) catch return null;
    const count = items.items.len;
    @memcpy(out[0..count], items.items[0..count]);
    items.items.len = 0;
    out[count] = .{
        .kind = .connect,
        .group = 3,
        .label = gpa.dupe(u8, "+ connect") catch return null,
        .hint = gpa.dupe(u8, "ctrl+a") catch return null,
    };
    return out;
}

/// The left-column row of one provider: its id and key state. Owned strings
/// (the palette frees them), and a failure to append frees them here.
fn appendProviderRow(gpa: std.mem.Allocator, items: *std.ArrayList(palette.Item), def: *const providers.ProviderDef, active: bool, has_key: bool, ctx: Ctx) void {
    const hint = providerKeyHint(gpa, def, active, has_key, ctx) orelse "";
    const label = gpa.dupe(u8, def.id) catch {
        if (hint.len > 0) gpa.free(hint);
        return;
    };
    items.append(gpa, .{
        .kind = .provider,
        .group = 1,
        .label = label,
        .hint = hint,
    }) catch {
        gpa.free(label);
        if (hint.len > 0) gpa.free(hint);
    };
}

/// The right-column row of one model. Returns false when it could not be
/// appended (the caller then does not count it). `active` marks the model in
/// use, so the palette says which one you already have.
fn appendModelRow(gpa: std.mem.Allocator, items: *std.ArrayList(palette.Item), provider_id: []const u8, mi: models_mod.Model, active: bool) bool {
    var hint_buf: [32]u8 = undefined;
    const tag: []const u8 = if (!mi.supports_tools) "no tools" else if (mi.is_free) "free" else if (mi.context_length > 0)
        std.mem.print(&hint_buf, "{d}k", .{mi.context_length / 1024}) catch ""
    else
        "";
    const hint_owned = if (active and tag.len > 0)
        std.fmt.allocPrint(gpa, "{s} · {s} · current", .{ provider_id, tag }) catch gpa.dupe(u8, provider_id) catch ""
    else if (active)
        std.fmt.allocPrint(gpa, "{s} · current", .{provider_id}) catch gpa.dupe(u8, provider_id) catch ""
    else if (tag.len > 0)
        std.fmt.allocPrint(gpa, "{s} · {s}", .{ provider_id, tag }) catch gpa.dupe(u8, provider_id) catch ""
    else
        gpa.dupe(u8, provider_id) catch "";
    const label = gpa.dupe(u8, mi.id) catch return false;
    const prov = gpa.dupe(u8, provider_id) catch "";
    items.append(gpa, .{
        .kind = .model,
        .group = 2,
        .label = label,
        .hint = hint_owned,
        .provider = prov,
        .ctx_tokens = mi.context_length,
        .is_free = mi.is_free,
        .price_prompt = mi.price_prompt,
        .price_completion = mi.price_completion,
    }) catch {
        gpa.free(label);
        if (hint_owned.len > 0) gpa.free(hint_owned);
        if (prov.len > 0) gpa.free(prov);
        return false;
    };
    return true;
}


pub fn providerKeyHint(gpa: std.mem.Allocator, def: *const providers.ProviderDef, active: bool, has_key: bool, ctx: Ctx) ?[]u8 {
    _ = ctx;
    const state: []const u8 = if (def.key_env.len == 0)
        "no key needed"
    else if (has_key)
        "connected"
    else
        "key needed";
    if (active) return std.fmt.allocPrint(gpa, "active · {s}", .{state}) catch null;
    return gpa.dupe(u8, state) catch null;
}


pub fn fallbackModelItems(m: *tui.Model, list: []models_mod.Model, ctx: Ctx) ?[]palette.Item {
    const gpa = m.allocator;
    const total_models = list.len;
    const items = gpa.alloc(palette.Item, total_models + 2) catch return null; // provider + models + "+ connect"
    var i: usize = 0;

    const active_provider = if (ctx.cur_provider().len > 0) ctx.cur_provider() else "unknown";
    const active_def = ctx.active_def(m.environ);
    // The provider row first, so the left column is never empty and a provider
    // query has something to match.
    const phint = providerKeyHint(gpa, active_def, true, providers.hasKey(active_def, m.environ), ctx) orelse "";
    items[i] = .{
        .kind = .provider,
        .group = 1,
        .label = gpa.dupe(u8, active_provider) catch return null,
        .hint = phint,
    };
    i += 1;

    for (list) |mi| {
        var hint_buf: [32]u8 = undefined;
        const hint: []const u8 = if (model_catalog.isFree(mi)) "free" else if (mi.context_length > 0)
            std.mem.print(&hint_buf, "{d}k", .{mi.context_length / 1024}) catch ""
        else
            "";
        items[i] = .{
            .kind = .model,
            .group = 2,
            .label = gpa.dupe(u8, mi.id) catch return null,
            .hint = if (hint.len > 0)
                std.fmt.allocPrint(gpa, "{s} · {s}", .{ active_provider, hint }) catch gpa.dupe(u8, active_provider) catch ""
            else
                gpa.dupe(u8, active_provider) catch "",
            .provider = gpa.dupe(u8, active_provider) catch "",
            .ctx_tokens = mi.context_length,
            .is_free = mi.is_free,
            .price_prompt = mi.price_prompt,
            .price_completion = mi.price_completion,
        };
        i += 1;
    }

    // "+ connect" item at the end
    items[i] = .{
        .kind = .connect,
        .group = 3,
        .label = gpa.dupe(u8, "+ connect") catch return null,
        .hint = gpa.dupe(u8, "ctrl+a") catch return null,
    };

    return items;
}

/// Position of `cur_model` inside the models column of an open palette, or
/// null when it is not there (provider switched, catalog refreshed…).
/// Opening the model list should start on the model in use: Enter then
/// CONFIRMS instead of silently changing it.
pub fn currentModelPos(pal: *const palette.Palette, cur_model: []const u8) ?usize {
    if (cur_model.len == 0) return null;
    for (pal.filtered[1].items, 0..) |item_idx, pos| {
        const it = pal.items[item_idx];
        if (it.kind == .model and std.mem.eql(u8, it.label, cur_model)) return pos;
    }
    return null;
}

/// Groups of the model palette: providers (left column), models (right
/// column) and the separator that holds the "Connect an integration" row.
pub const model_groups = [_]palette.Group{
    .{ .name = "Providers" },
    .{ .name = "Models" },
    .{ .name = "" }, // separator for the "Connect an integration" item
};

/// `/provider`: picker with all the providers and their key state.

fn allDefs(a: std.mem.Allocator) []const providers.ProviderDef {
    return config_mod.allDefs(a, .{});
}
fn activeDef(_: ?*const std.process.Environ.Map) *const providers.ProviderDef {
    return providers.byId("opencode").?;
}
fn noProvider() []const u8 {
    return "openrouter";
}
fn noModel() []const u8 {
    return "";
}
fn testCtx() Ctx {
    return .{ .io = std.testing.io, .all_providers = allDefs, .active_def = activeDef, .cur_provider = noProvider, .cur_model = noModel };
}

test "buildModelItems: the model in use is marked current" {
    const root = "/tmp/zode-modelcache-test-current";
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("ZODE_OPENROUTER_KEY", "not-a-real-key");
    try env.put("ZODE_PROVIDER", "openrouter");

    const list = [_]models_mod.Model{
        .{ .id = "current/model", .owned_by = "?", .context_length = 128000, .is_free = false, .price_prompt = 1, .price_completion = 1 },
        .{ .id = "other/model", .owned_by = "?", .context_length = 128000, .is_free = true, .price_prompt = 0, .price_completion = 0 },
    };
    modelcache.write(std.testing.io, &env, "openrouter", "https://openrouter.ai/api/v1/models", &list);

    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    m.environ = &env;

    const ctx = Ctx{
        .io = std.testing.io,
        .all_providers = allDefs,
        .active_def = activeDef,
        .cur_provider = noProvider,
        .cur_model = struct {
            fn f() []const u8 {
                return "current/model";
            }
        }.f,
    };
    const items = buildModelItems(&m, &.{}, ctx) orelse return error.ExpectedModelItems;
    defer palette.freeItems(std.testing.allocator, items);
    var found = false;
    for (items) |it| {
        if (std.mem.eql(u8, it.label, "current/model")) {
            found = true;
            try std.testing.expect(std.mem.indexOf(u8, it.hint, "current") != null);
        }
        if (std.mem.eql(u8, it.label, "other/model")) {
            try std.testing.expect(std.mem.indexOf(u8, it.hint, "current") == null);
        }
    }
    try std.testing.expect(found);
}


test "currentModelPos: finds the model in use in the models column" {
    var pal = palette.Palette.init(std.testing.allocator);
    defer pal.deinit();
    pal.mode = .models;
    const items = [_]palette.Item{
        .{ .kind = .provider, .label = "openrouter" },
        .{ .kind = .model, .label = "a/model", .provider = "openrouter" },
        .{ .kind = .model, .label = "b/model", .provider = "openrouter" },
    };
    pal.setItems(&items, &model_groups);
    try std.testing.expectEqual(@as(?usize, 1), currentModelPos(&pal, "b/model"));
    try std.testing.expectEqual(@as(?usize, null), currentModelPos(&pal, "nope"));
    try std.testing.expectEqual(@as(?usize, null), currentModelPos(&pal, ""));
}

test "buildModelItems: a free model in the cache does not corrupt the heap [crash]" {
    // Building the Ctrl+T / `/model` list used to free the LITERAL "free" (a
    // slice into the binary) as if it were a heap allocation. With the safe
    // allocator that aborted with "free of invalid memory [addr, len: 4 (0x4)
    // align: 1]"; in ReleaseSmall it was heap metadata overwritten in silence,
    // and the app died later somewhere else, which is why a user reported it
    // as garbage on screen rather than as an error.
    const root = "/tmp/zode-modelcache-test";
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("ZODE_OPENROUTER_KEY", "not-a-real-key");
    try env.put("ZODE_PROVIDER", "openrouter");

    const list = [_]models_mod.Model{
        .{
            .id = "stealth/crouton-alpha",
            .owned_by = "?",
            .context_length = 1048576,
            .is_free = true,
            .price_prompt = 0,
            .price_completion = 0,
        },
    };
    modelcache.write(std.testing.io, &env, "openrouter", "https://openrouter.ai/api/v1/models", &list);

    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    m.environ = &env;

    const items = buildModelItems(&m, &.{}, testCtx()) orelse return error.ExpectedModelItems;
    defer palette.freeItems(std.testing.allocator, items);
    var found = false;
    for (items) |it| {
        if (std.mem.eql(u8, it.label, "stealth/crouton-alpha")) {
            found = true;
            // The hint comes from the provider id plus the literal "free",
            // and it has to survive the round trip, not merely be produced.
            try std.testing.expect(std.mem.eql(u8, it.hint, "openrouter · free"));
        }
    }
    try std.testing.expect(found);

    // The REAL builder emits the provider row, and a provider query filters
    // the models column to that provider. The palette tests inject provider
    // items by hand, which is exactly how the empty providers column shipped
    // unnoticed: Tab into it, type a provider, and nothing happened.
    var pal = palette.Palette.init(std.testing.allocator);
    defer pal.deinit();
    pal.mode = .models;
    pal.setItems(items, &model_groups);
    var saw_provider = false;
    for (items) |it| {
        if (it.kind == .provider and std.mem.eql(u8, it.label, "openrouter")) saw_provider = true;
    }
    try std.testing.expect(saw_provider);
    pal.setQuery("openrouter");
    try std.testing.expectEqual(@as(usize, 1), pal.countIn(1));
    try std.testing.expectEqualStrings("openrouter", pal.selectedIn(1).?.provider);
}


