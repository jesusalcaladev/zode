/// The provider, effort, connect and command pickers.
///
/// Extracted from `agent.zig`. Provider catalogue, command list, free-auto
/// state and the two callbacks arrive as `Ctx`; nothing reads agent globals.
const std = @import("std");
const tui = @import("app").tui;
const palette = @import("app").palette;
const commands_mod = @import("app").commands;
const providers = @import("../lib/providers.zig");
const chat = @import("../chat.zig");
const usercmds_cache = @import("cmd_usercmds.zig");

fn neverDisabled(_: []const u8) bool {
    return false;
}

pub const Ctx = struct {
    all_providers: *const fn (std.mem.Allocator) []const providers.ProviderDef,
    provider_disabled: *const fn ([]const u8) bool = neverDisabled,
    provider_id: *const fn () []const u8,
    cur_model: *const fn () []const u8,
    effective_effort: *const fn () chat.Effort,
    key_hint: *const fn (std.mem.Allocator, *const providers.ProviderDef, bool, bool) ?[]u8,
    on_provider_pick: *const fn (*tui.Model, u32, []const u8) void,
    on_effort_pick: *const fn (*tui.Model, u32, []const u8) void,
    refresh_cmds: *const fn (*tui.Model) void,
    user_commands: *const fn () []const commands_mod.Cmd,
    commands: *const fn () []const commands_mod.Cmd,
    cmd_group: *const fn ([]const u8) u8,
    cmd_group_public: *const fn ([]const u8) u8,
    free_on: *const fn () bool,
    free_label: *const fn (std.mem.Allocator) []const u8,
};

pub fn openProviderPicker(m: *tui.Model, ctx: Ctx) void {
    const gpa = m.allocator;
    var defs_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer defs_arena_state.deinit();
    const defs = ctx.all_providers(defs_arena_state.allocator());
    const items = gpa.alloc(tui.PickerItem, defs.len) catch return;
    var count: usize = 0;
    for (defs) |*d| {
        if (ctx.provider_disabled(d.id)) continue;
        const has_key = providers.hasKey(d, m.environ);
        const desc = std.fmt.allocPrint(
            gpa,
            "{s}{s}",
            .{ if (has_key) "" else "no key · ", d.default_model },
        ) catch "";
        items[count] = .{
            .label = gpa.dupe(u8, d.id) catch return,
            .desc = desc,
        };
        count += 1;
    }
    m.openPicker(2, "provider", items[0..count], ctx.on_provider_pick);
}


/// `/effort` without args: the levels the CURRENT model accepts.
///
/// It used to be a fixed `low/medium/high/xhigh`, which offered `xhigh` to a
/// model whose top rung is `high` and never offered `none`/`minimal` to one
/// that has them below `low`. Offering a level the model does not take is not a
/// harmless extra row: picking it means the request 400s, and the picker had no
/// way to say so. The list is `chat.effortLevels(ctx.cur_model())`, so it is exactly
/// the vocabulary that `effortFor` will send.
pub fn openEffortPicker(m: *tui.Model, ctx: Ctx) void {
    const gpa = m.allocator;
    const levels = chat.effortLevels(ctx.cur_model());
    const items = gpa.alloc(tui.PickerItem, levels.len) catch return;
    for (levels, 0..) |lv, i| {
        // The one that is really active is marked with an arrow, so that at a glance
        // you can see the model decided (or the user moved it).
        const desc = if (lv == ctx.effective_effort())
            std.fmt.allocPrint(gpa, "← {s}", .{effortDesc(lv)}) catch ""
        else
            gpa.dupe(u8, effortDesc(lv)) catch "";
        items[i] = .{
            .label = gpa.dupe(u8, lv.label()) catch return,
            .desc = desc,
        };
    }
    // The TITLE says which ladder the model has. It is the "automatic" made
    // visible: the user does not need to know in advance that this model goes up
    // to `high` and another one to `xhigh` — the picker shows it.
    var title_buf: [128]u8 = undefined;
    const title = if (chat.effortSupport(ctx.cur_model()) == .none)
        std.mem.print(&title_buf, "effort · {s} (no effort control)", .{ctx.cur_model()}) catch "effort"
    else
        std.mem.print(&title_buf, "effort · {s} goes up to {s}", .{
            ctx.cur_model(),
            chat.maxEffortFor(ctx.cur_model()).label(),
        }) catch "effort";

    m.openPicker(3, title, items, ctx.on_effort_pick);
}

/// One line per level, saying what it COSTS, not what it is. "minimal" on its
/// own tells the user nothing they can act on.
fn effortDesc(e: chat.Effort) []const u8 {
    return switch (e) {
        .none => "no reasoning at all (fastest)",
        .minimal => "barely thinks",
        .low => "fast",
        .medium => "balanced",
        .high => "slower, more thorough",
        .xhigh => "maximum",
        // The same rung as `xhigh`, under the name of the providers that call
        // it `max`. The picker never offers it while no model takes it, so this
        // line only ever describes a level that is already in effect.
        .max => "maximum",
    };
}


/// Groups of the command palette, in the order they are painted.
pub const cmd_groups = [_]palette.Group{
    .{ .name = "Connect" },
    .{ .name = "Suggested" },
    // Its own group, third, and it used to be the last item of "Session" with a
    // dozen others above it: a command that rotates the model for you and
    // survives a quota dying is not something you should have to go looking for.
    .{ .name = "Free models" },
    .{ .name = "Model" },
    .{ .name = "Session" },
    // The user's OWN commands, appended: `cmdGroup`'s numbers are positions in
    // this array, and renumbering five of them to move Yours up would be five
    // constants changed to save one scroll — the filter finds them anyway.
    .{ .name = "Yours" },
};

/// Wrapper of `cmdGroup` for the tests (see the `key[1..]` note).
pub fn cmdGroupPublic(key: []const u8, ctx: Ctx) u8 {
    return ctx.cmd_group_public(key);
}

/// Ctrl+P → Connect: the modal to connect providers. A single list with all the
/// providers and their key state; Enter opens the field to paste the key.
///
/// This is the path the user asked for: palette → Connect → provider → key,
/// without having to go through the left column of the model palette.
pub fn openConnectPalette(m: *tui.Model, ctx: Ctx) void {
    const gpa = m.allocator;
    var defs_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer defs_arena_state.deinit();
    const defs = ctx.all_providers(defs_arena_state.allocator());
    const items = gpa.alloc(palette.Item, defs.len) catch return;
    for (defs, 0..) |*d, i| {
        const active = std.mem.eql(u8, d.id, ctx.provider_id());
        const has_key = providers.hasKey(d, m.environ);
        const hint: []u8 = if (ctx.provider_disabled(d.id))
            std.fmt.allocPrint(gpa, "disabled · /provider enable {s}", .{d.id}) catch return
        else
            ctx.key_hint(gpa, d, active, has_key) orelse return;
        items[i] = .{
            .kind = .provider,
            .group = 0,
            .label = gpa.dupe(u8, d.id) catch return,
            .hint = hint,
        };
    }
    if (m.pal.mode == .models) m.invalidateCatalogRequest();
    m.pal.mode = .connect;
    m.pal.active = true;
    m.pal.query_len = 0;
    m.pal.setItemsOwned(items, &.{});
}

/// Ctrl+P: the command palette.
///
/// The items are copied into the model's allocator (not a frame arena) because
/// the palette lives between frames: if they pointed at the frame's arena, they
/// would dangle when the streamer redraws.
pub fn openCommandPalette(m: *tui.Model, ctx: Ctx) void {
    const gpa = m.allocator;
    // A file added a minute ago has to be here: this is where a user looks
    // for "what can I type".
    ctx.refresh_cmds(m);
    const uc = ctx.user_commands();
    // +1 for the header's "Connect" item: it is the shortcut to connect a
    // provider without leaving the command palette.
    var visible_count: usize = 0;
    for (ctx.commands()) |c| if (c.palette_visible) {
        visible_count += 1;
    };
    const items = gpa.alloc(palette.Item, visible_count + 1 + uc.len) catch return;
    items[0] = .{
        .kind = .command,
        .group = 1,
        .label = gpa.dupe(u8, "Connect") catch return,
        .hint = gpa.dupe(u8, "add a provider API key") catch "",
    };
    var item_idx: usize = 1;
    for (ctx.commands()) |c| {
        if (!c.palette_visible) continue;
        // `/free-auto` carries its STATE in the hint: seeing "on · 3/8" next to it
        // in the palette is what tells you the rotation is running, without
        // having to go and ask for the status.
        const hint: []const u8 = if (std.mem.eql(u8, c.key, "/free-auto"))
            (if (ctx.free_on()) ctx.free_label(gpa) else "rotate free models of every provider · off")
        else if (c.key_hint) |h| h else "";
        items[item_idx] = .{
            .kind = .command,
            .group = ctx.cmd_group(c.key),
            .label = gpa.dupe(u8, c.key) catch return,
            .hint = gpa.dupe(u8, hint) catch "",
        };
        item_idx += 1;
    }
    // The user's own commands, in "Yours" (the group AFTER `cmd_groups`'s
    // builtins, 1-based: index 5 → id 6 = `cmd_groups.len`).
    for (uc, 0..) |c, i| {
        items[visible_count + 1 + i] = .{
            .kind = .command,
            .group = @intCast(cmd_groups.len),
            .label = gpa.dupe(u8, c.key) catch return,
            .hint = gpa.dupe(u8, c.desc) catch "",
        };
    }
    // Stable order by group: otherwise the headers repeat and the list jumps from
    // "Model" to "Session" and back to "Suggested".
    std.mem.sort(palette.Item, items, {}, byGroupThenName);
    if (m.pal.mode == .models) m.invalidateCatalogRequest();
    m.pal.mode = .commands;
    m.pal.active = true;
    m.pal.query_len = 0;
    m.pal.setItemsOwned(items, &cmd_groups);
}

fn byGroupThenName(_: void, a: palette.Item, b: palette.Item) bool {
    if (a.group != b.group) return a.group < b.group;
    return std.mem.lessThan(u8, a.label, b.label);
}



test "effortDesc: each rung says what it costs, not what it is" {
    try std.testing.expectEqualStrings("fast", effortDesc(.low));
    try std.testing.expectEqualStrings("balanced", effortDesc(.medium));
    try std.testing.expectEqualStrings("maximum", effortDesc(.xhigh));
    try std.testing.expectEqualStrings("maximum", effortDesc(.max));
}

test "byGroupThenName: stable grouping for the command palette" {
    const a = palette.Item{ .kind = .command, .group = 2, .label = "b" };
    const b = palette.Item{ .kind = .command, .group = 1, .label = "z" };
    const c = palette.Item{ .kind = .command, .group = 1, .label = "a" };
    try std.testing.expect(byGroupThenName({}, a, b) == false);
    try std.testing.expect(byGroupThenName({}, c, b));
}
