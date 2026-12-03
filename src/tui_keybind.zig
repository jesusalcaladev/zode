//! Canonical key names and custom-binding resolution. Split out of
//! `tui.zig`; the binding map remains a field of the Model.
const std = @import("std");
const vaxis = @import("vaxis");
const keybinds = @import("lib/keybinds.zig");
const tui = @import("app").tui;

/// Turn a Vaxis key into the canonical string `keybinds` looks up. Returns
/// null for a key we deliberately do not bind (a Unicode codepoint with no
/// single-byte name). Named keys use their Vaxis codepoints; modifiers are
/// spelled in the same order as `keybinds.canonicalize` produces.
pub fn keyToBinding(gpa: std.mem.Allocator, key: vaxis.Key) !?[]u8 {
    var one: [1]u8 = undefined;
    var fbuf: [4]u8 = undefined;
    const base: []const u8 = blk: {
        const cp = key.codepoint;
        if (cp == vaxis.Key.tab) break :blk "tab";
        if (cp == vaxis.Key.backspace) break :blk "backspace";
        if (cp == 27) break :blk "esc";
        if (cp == 13 or cp == 10) break :blk "enter";
        if (cp == 32) break :blk "space";
        if (cp == 57349) break :blk "delete";
        if (cp == 57350) break :blk "left";
        if (cp == 57351) break :blk "right";
        if (cp == 57352) break :blk "up";
        if (cp == 57353) break :blk "down";
        if (cp == 57354) break :blk "pageup";
        if (cp == 57355) break :blk "pagedown";
        if (cp == 57356) break :blk "home";
        if (cp == 57357) break :blk "end";
        if (cp >= vaxis.Key.f1 and cp <= vaxis.Key.f12) {
            break :blk std.mem.print(&fbuf, "f{d}", .{cp - vaxis.Key.f1 + 1}) catch return null;
        }
        if (cp < 0x20 or cp > 0x7e) return null;
        one[0] = @intCast(cp);
        break :blk one[0..];
    };
    // A one-byte base already carries its shifted spelling (e.g. 'P'); adding
    // `shift` would make the canonical form unmatchable. Named keys need it.
    const with_shift = key.mods.shift and base.len > 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (key.mods.ctrl) try out.appendSlice(gpa, "ctrl+");
    if (key.mods.alt) try out.appendSlice(gpa, "alt+");
    if (with_shift) try out.appendSlice(gpa, "shift+");
    try out.appendSlice(gpa, base);
    return try out.toOwnedSlice(gpa);
}

/// The command bound to this key, or null. Custom bindings do not fire while
/// vim is in normal mode — in that mode vim owns every key by design.
pub fn boundCommand(self: *const tui.Model, gpa: std.mem.Allocator, key: vaxis.Key) !?[]const u8 {
    // In vim normal mode a LETTER is a command and must stay one. Function keys
    // and modifier-only combos cannot be typed as text, so a custom binding on
    // them never steals a motion or an operator.
    const is_fn_key = key.codepoint >= vaxis.Key.f1 and key.codepoint <= vaxis.Key.f12;
    if (self.vim_mode and self.vim_normal and !is_fn_key and
        key.codepoint < 128 and !key.mods.ctrl and !key.mods.alt)
        return null;
    if (self.keybindings.len == 0) return null;
    const name = (try keyToBinding(gpa, key)) orelse return null;
    defer gpa.free(name);
    return (keybinds.Map{ .bindings = self.keybindings }).resolve(name);
}

test "keyToBinding: named keys, modifiers and rejected Unicode" {
    const gpa = std.testing.allocator;
    const f2 = (try keyToBinding(gpa, .{ .codepoint = vaxis.Key.f2 })).?;
    defer gpa.free(f2);
    try std.testing.expectEqualStrings("f2", f2);
    const ctrl_k = (try keyToBinding(gpa, .{ .codepoint = 'k', .mods = .{ .ctrl = true } })).?;
    defer gpa.free(ctrl_k);
    try std.testing.expectEqualStrings("ctrl+k", ctrl_k);
    const alt_r = (try keyToBinding(gpa, .{ .codepoint = 'r', .mods = .{ .alt = true } })).?;
    defer gpa.free(alt_r);
    try std.testing.expectEqualStrings("alt+r", alt_r);
    try std.testing.expect((try keyToBinding(gpa, .{ .codepoint = 0x1F600 })) == null);
}
