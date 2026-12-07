//! Plugin disk storage (Phase 13.1). The pure rules live in `plugins.zig`;
//! this module owns the filesystem: discover, install from the bundled
//! catalog, remove, and toggle. Project plugins shadow user plugins by name.
//! All writes stay inside `.zode/plugins/` of the project root (or the user
//! config dir for reads), so a plugin name can never escape its directory.

const std = @import("std");
const plugins = @import("plugins.zig");
const configdir = @import("configdir.zig");

pub const project_dir = ".zode/plugins";
pub const filename = "plugin.json";
pub const max_manifest = 64 * 1024;
pub const max_installed = 64;

pub const Installed = struct {
    name: []const u8,
    path: []const u8,
    manifest: plugins.Manifest,
    /// "project" or "user" — shown by `/plugin list`.
    source: []const u8,
};

pub fn projectPath(gpa: std.mem.Allocator, project_root: []const u8, name: []const u8) ![]u8 {
    if (!plugins.validName(name)) return error.BadName;
    return std.fmt.allocPrint(gpa, "{s}/{s}/{s}/{s}", .{ project_root, project_dir, name, filename });
}

pub fn userRoot(gpa: std.mem.Allocator, env: ?*const std.process.Environ.Map) !?[]u8 {
    // The SAME precedence as every other user config: XDG_CONFIG_HOME/zode,
    // then HOME/.config/zode. Hand-building `HOME/.config` ignored XDG.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = configdir.dir(env, &buf) orelse return null;
    return @as(?[]u8, try std.fmt.allocPrint(gpa, "{s}/plugins", .{dir}));
}

/// Scan one root. Only `<name>/plugin.json` entries are considered; malformed
/// manifests are skipped so one bad plugin cannot hide the others.
pub fn scanRoot(gpa: std.mem.Allocator, io: std.Io, root: []const u8, source: []const u8, out: *std.ArrayList(Installed), cap: usize) void {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (out.items.len >= cap) return;
        if (entry.kind != .directory or !plugins.validName(entry.name)) continue;
        const rel = std.fmt.allocPrint(gpa, "{s}/{s}/{s}", .{ root, entry.name, filename }) catch continue;
        defer gpa.free(rel);
        const data = std.Io.Dir.cwd().readFileAlloc(io, rel, gpa, .limited(max_manifest)) catch continue;
        defer gpa.free(data);
        var m = plugins.parse(gpa, data) catch continue;
        // From here `m` owns its strings, so EVERY early exit must release it.
        // A folder named `review` containing a plugin called `other` is not
        // installed under `other`: keep the on-disk identity honest.
        if (!std.mem.eql(u8, m.name, entry.name)) {
            m.deinit(gpa);
            continue;
        }
        var duplicate = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.name, m.name)) duplicate = true;
        }
        if (duplicate) {
            m.deinit(gpa);
            continue;
        }
        const name_copy = gpa.dupe(u8, m.name) catch {
            m.deinit(gpa);
            continue;
        };
        const path_copy = gpa.dupe(u8, rel) catch {
            gpa.free(name_copy);
            m.deinit(gpa);
            continue;
        };
        out.append(gpa, .{
            .name = name_copy,
            .path = path_copy,
            .manifest = m,
            .source = source,
        }) catch {
            gpa.free(name_copy);
            gpa.free(path_copy);
            m.deinit(gpa);
        };
    }
}

/// Project plugins are added first, so they shadow user plugins of the same
/// name. Returns owned strings; caller frees with `freeInstalled`.
pub fn discover(gpa: std.mem.Allocator, io: std.Io, env: ?*const std.process.Environ.Map, project_root: []const u8) ![]Installed {
    var out: std.ArrayList(Installed) = .empty;
    errdefer {
        // NOT `freeInstalled(out.items)`: the list's len is usually shorter
        // than its capacity, and freeing that slice is an invalid free in
        // 0.17. Release the elements, then the list itself.
        for (out.items) |*it| {
            gpa.free(it.name);
            gpa.free(it.path);
            it.manifest.deinit(gpa);
        }
        out.deinit(gpa);
    }
    const proj = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ project_root, project_dir });
    defer gpa.free(proj);
    scanRoot(gpa, io, proj, "project", &out, max_installed);
    if (try userRoot(gpa, env)) |ur| {
        defer gpa.free(ur);
        scanRoot(gpa, io, ur, "user", &out, max_installed);
    }
    return try out.toOwnedSlice(gpa);
}

/// Discovery is a directory scan + a manifest read per plugin. System-prompt
/// composition is rare but repeats on every mode/worktree change; cache the
/// result and invalidate it on any mutation. Single-threaded by construction:
/// the system prompt is composed on the main thread, never from a tool worker.
///
/// The cache OWNS its memory in its own arena, so `invalidate` can free it.
/// It used to be built with the caller's allocator and dropped on the floor:
/// every mutation leaked a full copy, and actually freeing it was a
/// use-after-free once a test's arena was gone. An arena of its own removes
/// both: the lifetime is the cache's, not the caller's.
const Cache = struct { arena: std.heap.ArenaAllocator, items: []Installed };
var cached: ?Cache = null;

/// Drops the cache and its memory. Items returned by `discoverCached` are
/// borrowed from the cache: do not keep them past this call.
pub fn invalidate() void {
    if (cached) |*c| c.arena.deinit();
    cached = null;
}

pub fn discoverCached(gpa: std.mem.Allocator, io: std.Io, env: ?*const std.process.Environ.Map, project_root: []const u8) ![]Installed {
    // The parameter stays for the signature every caller shares with
    // `discover`, but the cache cannot live in it (see above).
    _ = gpa;
    if (cached) |c| return c.items;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    errdefer arena.deinit();
    const items = try discover(arena.allocator(), io, env, project_root);
    cached = .{ .arena = arena, .items = items };
    return items;
}

pub fn freeInstalled(gpa: std.mem.Allocator, items: []const Installed) void {
    const mut: []Installed = @constCast(items);
    for (mut) |*it| {
        gpa.free(it.name);
        gpa.free(it.path);
        it.manifest.deinit(gpa);
    }
    gpa.free(mut);
}

/// Install a bundled catalog entry into the project. Refuses to overwrite an
/// existing plugin: use `remove` first so an edit is never silently lost.
pub fn install(gpa: std.mem.Allocator, io: std.Io, project_root: []const u8, name: []const u8) ![]u8 {
    const entry = plugins.findInCatalog(name) orelse return error.UnknownPlugin;
    const path = try projectPath(gpa, project_root, name);
    defer gpa.free(path);
    // Only "not there" means installable: a permission error or an oversized
    // manifest must not be treated as "absent" and overwritten.
    const existing: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_manifest)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |e| {
        gpa.free(e);
        return error.AlreadyInstalled;
    }
    const body = try plugins.catalogManifest(gpa, entry);
    defer gpa.free(body);
    const dir_path = path[0 .. path.len - filename.len - 1];
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{path});
    defer gpa.free(tmp);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = body });
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
    try std.Io.Dir.rename(.cwd(), tmp, .cwd(), path, io);
    invalidate();
    return gpa.dupe(u8, path);
}

pub fn remove(gpa: std.mem.Allocator, io: std.Io, project_root: []const u8, name: []const u8) !void {
    if (!plugins.validName(name)) return error.BadName;
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/{s}/{s}", .{ project_root, project_dir, name });
    defer gpa.free(dir_path);
    try std.Io.Dir.cwd().deleteTree(io, dir_path);
    invalidate();
}

/// Toggle `enabled` in a manifest while preserving every other field.
pub fn setEnabled(gpa: std.mem.Allocator, io: std.Io, path: []const u8, enabled: bool) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_manifest));
    defer gpa.free(data);
    // The parsed tree is scratch and used to be parsed LEAKY into `gpa`: every
    // enable/disable leaked the whole manifest.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var root = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{}) catch return error.BadPlugin;
    if (root != .object) return error.BadPlugin;
    try root.object.put(a, "enabled", .{ .bool = enabled });
    const out = try std.json.Stringify.valueAlloc(gpa, root, .{ .whitespace = .indent_1 });
    defer gpa.free(out);
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{path});
    defer gpa.free(tmp);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = out });
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
    try std.Io.Dir.rename(.cwd(), tmp, .cwd(), path, io);
    invalidate();
}

test "pluginstore: install, discover and remove a bundled plugin" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try a.dupe(u8, ".");
    _ = root;
    // Use the fixture root that tmpDir gives us, via dir.path resolved by the
    // walker-free helper below (tmpDir exposes a real path through `dir`).
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const installed = try install(a, std.testing.io, cwd, "review-checklist");
    try std.testing.expect(std.mem.endsWith(u8, installed, "review-checklist/plugin.json"));
    try std.testing.expectError(error.AlreadyInstalled, install(a, std.testing.io, cwd, "review-checklist"));

    const list = try discover(a, std.testing.io, null, cwd);
    defer freeInstalled(a, list);
    var found = false;
    for (list) |it| {
        if (std.mem.eql(u8, it.name, "review-checklist")) found = true;
    }
    try std.testing.expect(found);

    try setEnabled(a, std.testing.io, installed, false);
    const list2 = try discover(a, std.testing.io, null, cwd);
    defer freeInstalled(a, list2);
    for (list2) |it| {
        if (std.mem.eql(u8, it.name, "review-checklist")) try std.testing.expect(!it.manifest.enabled);
    }

    try remove(a, std.testing.io, cwd, "review-checklist");
    const list3 = try discover(a, std.testing.io, null, cwd);
    defer freeInstalled(a, list3);
    try std.testing.expectEqual(@as(usize, 0), list3.len);
}

test "pluginstore: discovery is cached until invalidated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    invalidate();
    defer invalidate();
    const installed = try install(a, std.testing.io, root, "review-checklist");
    a.free(installed);
    const first = try discoverCached(a, std.testing.io, null, root);
    const second = try discoverCached(a, std.testing.io, null, root);
    try std.testing.expect(first.ptr == second.ptr);
    invalidate();
    const third = try discoverCached(a, std.testing.io, null, root);
    try std.testing.expect(first.ptr != third.ptr);
}

test "pluginstore: manifests survive the scan and every byte is released" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    invalidate();
    defer invalidate();
    const installed_path = try install(std.testing.allocator, std.testing.io, root, "commit-hygiene");
    std.testing.allocator.free(installed_path);

    const list = try discover(std.testing.allocator, std.testing.io, null, root);
    defer freeInstalled(std.testing.allocator, list);
    try std.testing.expectEqual(@as(usize, 1), list.len);
    // These slices point into the manifest JSON the scan freed: the manifest
    // owns copies now, so they are still valid after it.
    try std.testing.expectEqualStrings("commit-hygiene", list[0].manifest.name);
    try std.testing.expect(list[0].manifest.instructions.len > 0);
}

test "pluginstore: the user root follows XDG_CONFIG_HOME" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect((try userRoot(std.testing.allocator, &env)) == null);

    try env.put("HOME", "/home/x");
    const home = (try userRoot(std.testing.allocator, &env)).?;
    defer std.testing.allocator.free(home);
    try std.testing.expectEqualStrings("/home/x/.config/zode/plugins", home);

    try env.put("XDG_CONFIG_HOME", "/var/conf");
    const xdg = (try userRoot(std.testing.allocator, &env)).?;
    defer std.testing.allocator.free(xdg);
    try std.testing.expectEqualStrings("/var/conf/zode/plugins", xdg);
}
