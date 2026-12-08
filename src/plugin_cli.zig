//! `zode plugin …`: the headless frontend of the plugin marketplace.
//!
//! It shares the core with the TUI (`lib/plugins.zig` ranks, `lib/pluginstore.zig`
//! touches the disk), so the CLI and the picker cannot disagree about what
//! exists or what an install does.

const std = @import("std");
const plugins = @import("lib/plugins.zig");
const pluginstore = @import("lib/pluginstore.zig");

pub const usage =
    \\usage: zode plugin <command> [args]
    \\  list [--json]              bundled + installed plugins
    \\  search <keywords> [--json] ranked matches (all words must match)
    \\  info <name>               one plugin in detail
    \\  install <name>            install a bundled plugin into this project
    \\  remove <name>             delete an installed plugin
    \\  enable <name>             turn an installed plugin on
    \\  disable <name>            turn an installed plugin off
    \\
;

/// What `--json` prints. One shape for list and search, so a script parses
/// both with the same code.
const Row = struct {
    name: []const u8,
    description: []const u8,
    version: []const u8,
    tags: []const []const u8,
    installed: bool,
    enabled: bool,
    source: []const u8 = "",
};

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: ?*const std.process.Environ.Map,
    it: *std.process.Args.Iterator,
) !u8 {
    var out_buf: [1 << 14]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const w = &out_file.interface;

    const sub = it.next() orelse return usageErr(w);
    var json = false;
    var pos: [16][]const u8 = undefined;
    var np: usize = 0;
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "--json")) {
            json = true;
            continue;
        }
        if (np < pos.len) {
            pos[np] = tok;
            np += 1;
        }
    }
    const rest = pos[0..np];

    // The project root is where the command runs: same rule as the TUI, which
    // installs under `<root>/.zode/plugins`.
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = std.Io.Dir.cwd().realPath(io, &root_buf) catch 0;
    const root: []const u8 = if (root_len > 0) root_buf[0..root_len] else ".";

    const installed = pluginstore.discover(gpa, io, env, root) catch &.{};
    defer if (installed.len > 0) pluginstore.freeInstalled(gpa, installed);

    if (std.mem.eql(u8, sub, "list")) {
        if (json) {
            try w.writeAll("[");
            var first = true;
            for (plugins.catalog) |e| {
                const inst = findInstalled(installed, e.name);
                try emitRow(w, &first, .{
                    .name = e.name,
                    .description = e.description,
                    .version = e.version,
                    .tags = e.tags,
                    .installed = inst != null,
                    .enabled = if (inst) |i| i.manifest.enabled else false,
                    .source = if (inst) |i| i.source else "",
                });
            }
            for (installed) |inst| {
                if (plugins.findInCatalog(inst.name) != null) continue;
                try emitRow(w, &first, .{
                    .name = inst.name,
                    .description = inst.manifest.description,
                    .version = inst.manifest.version,
                    .tags = inst.manifest.tags,
                    .installed = true,
                    .enabled = inst.manifest.enabled,
                    .source = inst.source,
                });
            }
            try w.writeAll("]\n");
        } else {
            try w.writeAll("bundled:\n");
            for (plugins.catalog) |e| {
                try writePluginLine(w, e.name, e.description, e.version, e.tags, findInstalled(installed, e.name));
            }
            var header = false;
            for (installed) |inst| {
                if (plugins.findInCatalog(inst.name) != null) continue;
                if (!header) {
                    try w.writeAll("installed (not bundled):\n");
                    header = true;
                }
                try writePluginLine(w, inst.name, inst.manifest.description, inst.manifest.version, inst.manifest.tags, inst);
            }
        }
        try w.flush();
        return 0;
    }

    if (std.mem.eql(u8, sub, "search")) {
        var qbuf: [512]u8 = undefined;
        var qlen: usize = 0;
        for (rest) |r| {
            if (qlen > 0 and qlen < qbuf.len) {
                qbuf[qlen] = ' ';
                qlen += 1;
            }
            const n = @min(r.len, qbuf.len - qlen);
            @memcpy(qbuf[qlen..][0..n], r[0..n]);
            qlen += n;
        }
        const query = qbuf[0..qlen];
        var out: [plugins.catalog.len]plugins.Match = undefined;
        const ranked = plugins.rank(query, &out);
        if (json) {
            try w.writeAll("[");
            var first = true;
            for (ranked) |mt| {
                const e = plugins.catalog[mt.index];
                const inst = findInstalled(installed, e.name);
                try emitRow(w, &first, .{
                    .name = e.name,
                    .description = e.description,
                    .version = e.version,
                    .tags = e.tags,
                    .installed = inst != null,
                    .enabled = if (inst) |i| i.manifest.enabled else false,
                    .source = if (inst) |i| i.source else "",
                });
            }
            try w.writeAll("]\n");
        } else if (ranked.len == 0) {
            if (plugins.suggestName(query)) |sug| {
                try w.print("no plugin matches '{s}' \u{00b7} did you mean '{s}'?\n", .{ query, sug });
            } else {
                try w.print("no plugin matches '{s}'\n", .{query});
            }
        } else {
            for (ranked) |mt| {
                const e = plugins.catalog[mt.index];
                try writePluginLine(w, e.name, e.description, e.version, e.tags, findInstalled(installed, e.name));
            }
        }
        try w.flush();
        return 0;
    }

    if (std.mem.eql(u8, sub, "info")) {
        if (rest.len == 0) return usageErr(w);
        const name = rest[0];
        if (plugins.findInCatalog(name)) |e| {
            const inst = findInstalled(installed, name);
            try w.print("{s} {s}\n  {s}\n", .{ e.name, e.version, e.description });
            if (e.tags.len > 0) {
                try w.writeAll("  tags:");
                for (e.tags) |t| try w.print(" {s}", .{t});
                try w.writeAll("\n");
            }
            try w.print("  status: {s}\n", .{if (inst) |i| (if (i.manifest.enabled) "installed · enabled" else "installed · disabled") else "available"});
            try w.print("  instructions: {s}\n", .{e.instructions});
        } else if (findInstalled(installed, name)) |inst| {
            try w.print("{s} {s} ({s})\n  {s}\n", .{ inst.name, inst.manifest.version, inst.source, inst.manifest.description });
        } else {
            if (plugins.suggestName(name)) |sug| {
                try w.print("unknown plugin '{s}' \u{00b7} did you mean '{s}'?\n", .{ name, sug });
            } else {
                try w.print("unknown plugin '{s}' \u{00b7} try: zode plugin list\n", .{name});
            }
            try w.flush();
            return 1;
        }
        try w.flush();
        return 0;
    }

    if (std.mem.eql(u8, sub, "install")) {
        if (rest.len == 0) return usageErr(w);
        const name = rest[0];
        const path = pluginstore.install(gpa, io, root, name) catch |err| {
            switch (err) {
                error.UnknownPlugin => {
                    if (plugins.suggestName(name)) |sug| {
                        try w.print("unknown plugin '{s}' \u{00b7} did you mean '{s}'?\n", .{ name, sug });
                    } else {
                        try w.print("unknown plugin '{s}' \u{00b7} try: zode plugin list\n", .{name});
                    }
                },
                // Idempotent: a script may install twice.
                error.AlreadyInstalled => try w.print("{s} is already installed\n", .{name}),
                error.BadName => try w.print("bad plugin name '{s}'\n", .{name}),
                else => try w.print("install failed: {t}\n", .{err}),
            }
            try w.flush();
            return if (err == error.AlreadyInstalled) 0 else 1;
        };
        defer gpa.free(path);
        pluginstore.invalidate();
        try w.print("installed {s} at {s}\n", .{ name, path });
        try w.flush();
        return 0;
    }

    if (std.mem.eql(u8, sub, "remove") or std.mem.eql(u8, sub, "enable") or std.mem.eql(u8, sub, "disable")) {
        if (rest.len == 0) return usageErr(w);
        const name = rest[0];
        const inst = findInstalled(installed, name) orelse {
            try w.print("plugin '{s}' is not installed here\n", .{name});
            try w.flush();
            return 1;
        };
        if (std.mem.eql(u8, sub, "remove")) {
            pluginstore.remove(gpa, io, root, name) catch |err| {
                try w.print("remove failed: {t}\n", .{err});
                try w.flush();
                return 1;
            };
            pluginstore.invalidate();
            try w.print("removed {s}\n", .{name});
        } else {
            const on = std.mem.eql(u8, sub, "enable");
            pluginstore.setEnabled(gpa, io, inst.path, on) catch |err| {
                try w.print("update failed: {t}\n", .{err});
                try w.flush();
                return 1;
            };
            pluginstore.invalidate();
            try w.print("{s} {s}\n", .{ name, if (on) "enabled" else "disabled" });
        }
        try w.flush();
        return 0;
    }

    return usageErr(w);
}

fn usageErr(w: *std.Io.Writer) !u8 {
    try w.writeAll(usage);
    try w.flush();
    return 2;
}

fn findInstalled(installed: []const pluginstore.Installed, name: []const u8) ?pluginstore.Installed {
    for (installed) |it| {
        if (std.mem.eql(u8, it.name, name)) return it;
    }
    return null;
}

fn emitRow(w: *std.Io.Writer, first: *bool, row: Row) !void {
    if (!first.*) try w.writeAll(",");
    first.* = false;
    try std.json.Stringify.value(row, .{}, w);
}

/// `●` installed+enabled, `◐` installed+disabled, `○` available; then name,
/// version, tags and the description on its own line.
fn writePluginLine(
    w: *std.Io.Writer,
    name: []const u8,
    desc: []const u8,
    version: []const u8,
    tags: []const []const u8,
    inst: ?pluginstore.Installed,
) !void {
    const mark: []const u8 = if (inst) |i| (if (i.manifest.enabled) "\u{25cf}" else "\u{25d0}") else "\u{25cb}";
    try w.print("{s} {s} {s}", .{ mark, name, version });
    if (tags.len > 0) {
        try w.writeAll(" [");
        for (tags, 0..) |t, i| {
            if (i > 0) try w.writeAll(" ");
            try w.writeAll(t);
        }
        try w.writeAll("]");
    }
    if (inst) |i| try w.print(" ({s})", .{i.source});
    try w.print("\n  {s}\n", .{desc});
}
