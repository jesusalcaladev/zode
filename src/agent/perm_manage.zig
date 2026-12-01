/// Managing "always allow": scoped rules persisted to permissions.json, with
/// a legacy flat allowlist fallback.
///
/// Extracted from `agent.zig`. Permission state, IO and the written file arrive
/// through `Ctx`.
const std = @import("std");
const tui = @import("app").tui;
const tools_mod = @import("../tools/dispatch.zig");
const permrules = @import("../lib/permrules.zig");
const config_mod = @import("../config.zig");

pub const max_always: usize = 8;
pub const max_bash_patterns: usize = 16;

pub const Ctx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    perm_rules: *permrules.Set,
    rules_arena: *?std.heap.ArenaAllocator,
    file_path: *const fn ([]u8) ?[]const u8,
    read_file: *const fn (std.mem.Allocator, []const u8) ?[]const u8,
    is_always_allowed: *const fn ([]const u8) bool,
    set_always: *const fn (*tui.Model, []const u8) void,
    allow_always: *const fn (*tui.Model, []const u8, []const u8) void,
    suggestion: *const fn ([]const u8, []const u8, std.mem.Allocator) ?[]const u8,
    push_info: *const fn (*tui.Model, []const u8) void,
    push_info_owned: *const fn (*tui.Model, []const u8) void,
};

/// Does this call need the permission dialog?
///
/// The permission set is the union of the tools the call is a call to, and a
/// tool that is already on the allowlist does not ask again.
pub fn permNeedsDialog(perm_tools: []const []const u8, ctx: Ctx) bool {
    for (perm_tools) |t| {
        if (tools_mod.needsPermission(t) and !ctx.is_always_allowed(t)) return true;
    }
    return false;
}

/// The `a` key on the permission dialog, for a call whose permission set is a
/// UNION.
///
/// For a batch it remembers the TOOLS its steps are calls to, and not
/// "batch": what the user approved, having just read a dialog that named the
/// files, is the write. Remembering "batch" would make one approval cover
/// every batch the model writes later, which is not what anybody answered.

/// Learns the rule of an "always allow" answer.
///
/// It goes in TWO places: the in-memory set (source `local`, the strongest,
/// because the user just said it) and the USER file, so it survives the
/// session. The project file is NOT touched: a rule the user just made is
/// theirs, not the project's.
const LearnRuleResult = enum { none, saved, refused_dangerous };

pub fn learnRuleForCall(m: *tui.Model, call_name: []const u8, args_json: []const u8, arena: std.mem.Allocator, ctx: Ctx) LearnRuleResult {
    const text = ctx.suggestion(call_name, args_json, arena) orelse return .none;
    const rule = permrules.parseRule(text, .local, arena) orelse return .none;
    // Refuse to persist a dangerously broad rule (e.g. Bash(*), Bash(python *)).
    // The user should scope "always allow" to a specific command or prefix.
    if (permrules.isDangerousPattern(rule.tool, rule.pattern)) {
        const msg = std.fmt.allocPrint(ctx.gpa, "not saved as a broad rule (too dangerous): {s} — approve specific commands instead", .{text}) catch return .refused_dangerous;
        ctx.push_info_owned(m, msg);
        return .refused_dangerous;
    }

    // The in-memory set: the strongest source, so the rule the user just
    // made wins over the ones in the files.
    if (ctx.rules_arena.* == null) {
        ctx.rules_arena.* = std.heap.ArenaAllocator.init(ctx.gpa);
    }
    const a = ctx.rules_arena.*.?.allocator();
    var all: std.ArrayList(permrules.Rule) = .empty;
    for (ctx.perm_rules.*.rules) |r| all.append(a, r) catch {};
    all.append(a, rule) catch {};
    ctx.perm_rules.* = .{ .rules = all.items };

    // And the file, so it is there tomorrow.
    if (savePermRule(rule, ctx)) {
        const msg = std.fmt.allocPrint(m.allocator, "always allowed: {s}", .{text}) catch return .saved;
        ctx.push_info_owned(m, msg);
    }
    return .saved;
}

pub fn rememberAlwaysAllow(
    m: *tui.Model,
    name: []const u8,
    arg: []const u8,
    args_json: []const u8,
    perm_tools: []const []const u8,
    arena: std.mem.Allocator,
    ctx: Ctx,
) void {
    const learned = learnRuleForCall(m, name, args_json, arena, ctx);
    // A scoped pattern rule was learned and saved (the 34.1 answer: "always
    // allow Bash(git *)", not a flat tool name). The rule lives in `perm_rules`
    // as `local` (strongest) and in the user file, so it auto-allows the same
    // call next time through `permDecision` — without adding the whole tool to
    // the coarse flat allowlist.
    if (learned == .saved) return;
    // Refused as dangerously broad: do not persist legacy broad behavior either.
    if (learned == .refused_dangerous) return;
    // No safe rule suggestion (e.g. inline-code interpreter): fall back to the
    // legacy scoped mechanism (bash exact-command prefix, or the flat allowlist
    // for tools with no narrower shape).
    allowAlwaysForCall(m, name, arg, perm_tools, ctx);
}

/// Appends a rule to the USER's `permissions.json`.
///
/// The file is written WHOLE, and the parts this code does not know about
/// are kept: it is hand-edited, it carries the allowlist too, and dropping
/// what the user wrote by hand is the one thing a permission file must never
/// do.
pub fn savePermRule(rule: permrules.Rule, ctx: Ctx) bool {
    var pbuf: [512]u8 = undefined;
    const path = ctx.file_path(&pbuf) orelse return false;

    var astate = std.heap.ArenaAllocator.init(ctx.gpa);
    defer astate.deinit();
    const a = astate.allocator();

    // What is in there now: the tools, the bash patterns and the rules.
    var names: [max_always][]const u8 = undefined;
    var n: usize = 0;
    var pats: [max_bash_patterns][]const u8 = undefined;
    var np: usize = 0;
    var rules: std.ArrayList([]const u8) = .empty;
    if (ctx.read_file(a, path)) |data| {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, data, .{})) |parsed| {
            switch (parsed) {
                .object => |o| {
                    if (o.get("tools")) |tv| {
                        if (tv == .array) for (tv.array.items) |v| {
                            if (v == .string and n < names.len) {
                                names[n] = v.string;
                                n += 1;
                            }
                        };
                    }
                    if (o.get("bash")) |bv| {
                        if (bv == .array) for (bv.array.items) |v| {
                            if (v == .string and np < pats.len) {
                                pats[np] = v.string;
                                np += 1;
                            }
                        };
                    }
                    if (o.get("rules")) |rv| {
                        if (rv == .array) for (rv.array.items) |v| {
                            if (v == .string) rules.append(a, v.string) catch {};
                        };
                    }
                },
                .array => |arr| {
                    // The old shape: a bare array is the tool allowlist.
                    for (arr.items) |v| {
                        if (v == .string and n < names.len) {
                            names[n] = v.string;
                            n += 1;
                        }
                    }
                },
                else => {},
            }
        } else |_| {}
    }

    // The new rule, as the STRING the grammar is written in: it is the shape
    // a human reads, and the parser accepts it.
    rules.append(a, rule.text) catch return false;

    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print("{{\"tools\":", .{}) catch return false;
    config_mod.writeStringArray(&w, ctx.gpa, names[0..n]) catch return false;
    w.print(",\"bash\":", .{}) catch return false;
    config_mod.writeStringArray(&w, ctx.gpa, pats[0..np]) catch return false;
    w.print(",\"rules\":[", .{}) catch return false;
    for (rules.items, 0..) |r, i| {
        if (i > 0) w.print(",", .{}) catch return false;
        config_mod.writeJsonString(&w, ctx.gpa, r) catch return false;
    }
    w.print("]}}", .{}) catch return false;
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = w.buffered() }) catch return false;
    return true;
}

pub fn allowAlwaysForCall(m: *tui.Model, name: []const u8, arg: []const u8, perm_tools: []const []const u8, ctx: Ctx) void {
    // An MCP call remembers the QUALIFIED name of the tool it is about
    // (`github.create_issue`), and not the tool `mcp`: what the user approved,
    // having just read a dialog that named the tool, is that one tool.
    // Remembering `mcp` would make one approval cover every server the user
    // ever configures, which is not what anybody answered.
    if (std.mem.eql(u8, name, "mcp")) {
        for (perm_tools) |t| {
            if (!tools_mod.needsPermission(t)) continue;
            ctx.set_always(m, t);
        }
        return;
    }
    if (!std.mem.eql(u8, name, "batch")) {
        ctx.allow_always(m, name, arg);
        return;
    }
    for (perm_tools) |t| {
        if (!tools_mod.needsPermission(t)) continue;
        ctx.set_always(m, t);
    }
}



fn noAllowed(_: []const u8) bool {
    return false;
}
fn noPathStub(_: []u8) ?[]const u8 {
    return null;
}
fn noRead(_: std.mem.Allocator, _: []const u8) ?[]const u8 {
    return null;
}
fn noSet(_: *tui.Model, _: []const u8) void {}
fn noAllow(_: *tui.Model, _: []const u8, _: []const u8) void {}
fn noSuggestion(_: []const u8, _: []const u8, _: std.mem.Allocator) ?[]const u8 {
    return null;
}
fn noInfo(_: *tui.Model, _: []const u8) void {}

fn stubCtx() Ctx {
    return .{
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .perm_rules = undefined,
        .rules_arena = undefined,
        .file_path = noPathStub,
        .read_file = noRead,
        .is_always_allowed = noAllowed,
        .set_always = noSet,
        .allow_always = noAllow,
        .suggestion = noSuggestion,
        .push_info = noInfo,
        .push_info_owned = noInfo,
    };
}

test "permNeedsDialog: no allowlisted tool needs a dialog" {
    var set = permrules.Set{};
    var arena_slot: ?std.heap.ArenaAllocator = null;
    var c = stubCtx();
    c.perm_rules = &set;
    c.rules_arena = &arena_slot;
    defer if (arena_slot) |*a| a.deinit();
    try std.testing.expect(!permNeedsDialog(&.{}, c));
    // A tool that needs permission is flagged when it is not allowlisted.
    try std.testing.expect(permNeedsDialog(&.{"bash"}, c));
}
