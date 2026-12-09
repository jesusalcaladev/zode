//! Personal prompt snippets: named text expanded in the composer.
//!
//! Two files, both a flat `{ "name": "text" }` object:
//!   - `~/.config/zode/snippets.json` (XDG-aware) for the personal ones
//!   - `.zode/snippets.json` for the project ones, which WIN on a name clash
//!
//! The composer decides when to look (a `:name` token); this module owns the
//! file format, the precedence and the memory.

const std = @import("std");
const configdir = @import("configdir.zig");

pub const max_file = 256 * 1024;
pub const max_entries = 256;
pub const max_name = 32;

pub const Entry = struct { name: []u8, text: []u8 };

pub const List = struct {
    items: []Entry = &.{},

    /// Frees every name, every text and the slice.
    pub fn deinit(self: *List, gpa: std.mem.Allocator) void {
        for (self.items) |e| {
            gpa.free(e.name);
            gpa.free(e.text);
        }
        gpa.free(self.items);
        self.* = .{};
    }

    pub fn find(self: *const List, name: []const u8) ?[]const u8 {
        for (self.items) |e| {
            if (std.mem.eql(u8, e.name, name)) return e.text;
        }
        return null;
    }
};

/// A snippet name: what can be typed after ':', bounded and without spaces.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    }
    return true;
}

/// Loads project snippets first, then the user's: the first entry of a name
/// wins, so the project shadows the personal file.
pub fn load(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: ?*const std.process.Environ.Map,
    project_root: []const u8,
) !List {
    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |e| {
            gpa.free(e.name);
            gpa.free(e.text);
        }
        out.deinit(gpa);
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (project_root.len > 0) {
        const path = std.mem.print(&path_buf, "{s}/.zode/snippets.json", .{project_root}) catch "";
        if (path.len > 0) loadFile(gpa, io, &out, path);
    }
    var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (configdir.dir(env, &cfg_buf)) |dir| {
        const path = std.mem.print(&path_buf, "{s}/snippets.json", .{dir}) catch "";
        if (path.len > 0) loadFile(gpa, io, &out, path);
    }
    return .{ .items = try out.toOwnedSlice(gpa) };
}

/// One file into `out`. A missing or malformed file is simply nothing: a
/// broken personal file must never break the composer.
fn loadFile(gpa: std.mem.Allocator, io: std.Io, out: *std.ArrayList(Entry), path: []const u8) void {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file)) catch return;
    defer gpa.free(data);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), data, .{}) catch return;
    if (parsed != .object) return;
    var it = parsed.object.iterator();
    while (it.next()) |kv| {
        if (out.items.len >= max_entries) return;
        const name = kv.key_ptr.*;
        if (!validName(name)) continue;
        const val = kv.value_ptr.*;
        if (val != .string) continue;
        var exists = false;
        for (out.items) |e| {
            if (std.mem.eql(u8, e.name, name)) exists = true;
        }
        if (exists) continue;
        const name_copy = gpa.dupe(u8, name) catch continue;
        const text_copy = gpa.dupe(u8, val.string) catch {
            gpa.free(name_copy);
            continue;
        };
        out.append(gpa, .{ .name = name_copy, .text = text_copy }) catch {
            gpa.free(name_copy);
            gpa.free(text_copy);
        };
    }
}

test "snippets: project file shadows user and invalid entries are skipped" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    try tmp.dir.createDirPath(std.testing.io, ".zode");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".zode/snippets.json",
        .data = "{\"review\":\"project text\",\"bad name\":\"x\",\"num\":3}",
    });
    try tmp.dir.createDirPath(std.testing.io, ".config/zode");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".config/zode/snippets.json",
        .data = "{\"review\":\"user text\",\"commit\":\"user only\"}",
    });

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", root);

    var list = try load(std.testing.allocator, std.testing.io, &env, root);
    defer list.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    // Project wins on the shared name; the user file still contributes.
    try std.testing.expectEqualStrings("project text", list.find("review").?);
    try std.testing.expectEqualStrings("user only", list.find("commit").?);
}
