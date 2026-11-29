//! Dispatch fallback for `listen`. The TUI registers the watch itself in
//! `agent.execOneCall` (it owns the Model); headless runs have no UI to update,
//! so the tool only validates the arguments and says so honestly.

const std = @import("std");
const common = @import("common.zig");

pub fn toolListen(obj: std.json.ObjectMap, arena: std.mem.Allocator) ![]const u8 {
    var n: usize = 0;
    if (obj.get("ids")) |v| {
        if (v != .array) return error.BadArgs;
        n = v.array.items.len;
    } else if (obj.get("id") != null) {
        n = 1;
    } else {
        return error.BadArgs;
    }
    const label = common.getStr(obj, "label") orelse "task";
    return std.fmt.allocPrint(arena, "Listening to {d} task{s} ({s}); no TUI is attached, so no watch was registered.", .{
        n,
        if (n == 1) "" else "s",
        label,
    });
}
