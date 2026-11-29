/// The user's slash commands: a bounded static cache of `.zode/commands` and
/// `~/.config/zode/commands`, scanned on demand and read on every keystroke.
///
/// Extracted from `agent.zig` together with its state: a cache whose mtimes and
/// roots live in a different module from the scan is a cache nobody can reason
/// about. The bodies of the commands are still read from disk at run time.
const std = @import("std");
const usercmds_mod = @import("../lib/usercmds.zig");
const commands_mod = @import("app").commands;
const sleep_mod = @import("../lib/sleep.zig");

var uc_entries: [usercmds_mod.max_cmds]usercmds_mod.Entry = undefined;
var uc_cmds: [usercmds_mod.max_cmds]commands_mod.Cmd = undefined;
var uc_len: usize = 0;
var uc_roots_buf: [std.fs.max_path_bytes * 2]u8 = undefined;
var uc_roots: [2][]const u8 = undefined;
var uc_roots_n: usize = 0;
/// Last mtime (ns) of each root directory at scan time; 0 = the directory did
/// not exist. A missing directory stores 0, so CREATING it later is a non-zero
/// mtime and invalidates the cache exactly like a new file would.
var uc_root_mtime_ns: [2]i128 = .{ 0, 0 };
/// A scan has happened at least once. Without it the very first call would
/// compare against uninitialised roots and could decide "unchanged" over
/// garbage: an empty list, forever, with no error anywhere.
var uc_scanned: bool = false;

/// The roots, in shadowing order: the project's, then the user's.
///
/// The HOME path goes into the CALLER's buffer: every path has to survive the
/// function, and one shared scratch leaves the earlier roots pointing at the
/// last one written (the `sb.path` trap).
pub fn userCmdRoots(
    buf: *[std.fs.max_path_bytes]u8,
    out: *[3][]const u8,
    env: ?*const std.process.Environ.Map,
) usize {
    var n: usize = 0;
    out[n] = usercmds_mod.project_dir; // a literal: static, no buffer needed
    n += 1;
    // 50.6: read the Claude Code convention too. A repo can use both layouts;
    // `.zode/commands` wins by being scanned first (`scan` keeps the first name).
    out[n] = usercmds_mod.compat_project_dir;
    n += 1;
    if (env) |e| {
        if (e.get("HOME")) |home| {
            if (home.len > 0) {
                if (std.mem.print(buf, "{s}/.config/{s}", .{ home, usercmds_mod.user_subdir })) |p| {
                    out[n] = p;
                    n += 1;
                } else |_| {}
            }
        }
    }
    return n;
}

/// Scans `roots` into the static list. Its own function so a test can point it
/// at a temp directory; `refreshUserCommands` builds the real roots.
pub fn refreshUserCommandsFrom(gpa: std.mem.Allocator, io: std.Io, roots: []const []const u8) void {
    refreshUserCommandsFromForce(gpa, io, roots, false);
}

pub fn refreshUserCommandsFromForce(gpa: std.mem.Allocator, io: std.Io, roots: []const []const u8, force: bool) void {
    // The cache: two stat calls instead of a directory walk per keystroke. The
    // scan only happens when the ROOTS differ or a root's mtime says something
    // moved (a file created, removed or renamed inside it). Editing a file in
    // place does NOT move the directory's mtime — that is the cache's one blind
    // spot and the reason `/reload-cmds` takes `force`.
    //
    // `force` bypasses every check. And `uc_scanned` guards the first call:
    // without it, `roots.len == uc_roots_n` over uninitialised state could
    // "confirm" a scan that never ran and the list would stay empty forever.
    if (!force and uc_scanned and roots.len == uc_roots_n) {
        var fresh = true;
        for (roots, 0..) |r, i| {
            if (!std.mem.eql(u8, r, uc_roots[i]) or rootMtimeNs(io, r) != uc_root_mtime_ns[i]) {
                fresh = false;
                break;
            }
        }
        if (fresh) return;
    }

    // Remember the roots and their mtimes for the next call. Each root that
    // does not fit the buffer is remembered as `""`, which never compares equal
    // to a real root: the next call rescans. A bounds check instead of a
    // panic — a path the cache cannot hold is a cache miss, not a crash.
    uc_roots_n = @min(roots.len, uc_roots.len);
    uc_scanned = true;
    var buf_off: usize = 0;
    for (roots[0..uc_roots_n], 0..) |r, i| {
        uc_root_mtime_ns[i] = 0;
        if (buf_off + r.len <= uc_roots_buf.len) {
            const copy = uc_roots_buf[buf_off .. buf_off + r.len];
            @memcpy(copy, r);
            uc_roots[i] = copy;
            buf_off += r.len;
        } else {
            uc_roots[i] = "";
        }
        uc_root_mtime_ns[i] = rootMtimeNs(io, uc_roots[i]);
    }

    const found = usercmds_mod.scan(gpa, io, roots, &uc_entries);
    uc_len = found.len;
    // Sort for stable, predictable order in help/palette
    std.mem.sort(usercmds_mod.Entry, uc_entries[0..uc_len], {}, struct {
        fn less(_: void, a: usercmds_mod.Entry, b: usercmds_mod.Entry) bool {
            return std.ascii.lessThanIgnoreCase(a.name(), b.name());
        }
    }.less);
    for (uc_entries[0..uc_len], 0..) |*e, i| {
        uc_cmds[i] = .{ .key = e.key(), .desc = e.desc() };
    }
}

/// A root directory's mtime in nanoseconds, or 0 when it cannot be read —
/// which is also what a directory that does not exist records, so "missing"
/// and "missing since the last scan" compare equal and do not rescan.
fn rootMtimeNs(io: std.Io, path: []const u8) i128 {
    const d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return 0;
    defer d.close(io);
    const st = d.stat(io) catch return 0;
    return st.mtime.toNanoseconds();
}

/// Scan the real roots (project + `~/.config/zode/commands`).
pub fn refreshUserCommands(gpa: std.mem.Allocator, io: std.Io, env: ?*const std.process.Environ.Map) void {
    refreshUserCommandsForce(gpa, io, env, false);
}

pub fn refreshUserCommandsForce(gpa: std.mem.Allocator, io: std.Io, env: ?*const std.process.Environ.Map, force: bool) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var roots: [3][]const u8 = undefined;
    const n = userCmdRoots(&buf, &roots, env);
    refreshUserCommandsFromForce(gpa, io, roots[0..n], force);
}

/// The cached list, without touching the disk: the `/` completion and the draw
/// read this on every keystroke. The SCAN happens at startup (`main.zig`) and
/// on `/help`, the palette, and an unknown `/name` — the moments that are
/// already doing I/O or are about to report something to the user.
pub fn userCommands() []const commands_mod.Cmd {
    return uc_cmds[0..uc_len];
}

pub const UserCmdInfo = struct {
    key: []const u8,
    desc: []const u8,
    root: u8, // 0 = project .zode/commands, 1 = user ~/.config/zode/commands
};

pub fn userCommandInfo(i: usize) ?UserCmdInfo {
    if (i >= uc_len) return null;
    return UserCmdInfo{
        .key = uc_cmds[i].key,
        .desc = uc_cmds[i].desc,
        .root = uc_entries[i].root,
    };
}

pub fn entryAt(i: usize) ?usercmds_mod.Entry {
    if (i >= uc_len) return null;
    return uc_entries[i];
}

/// Command `i`: the builtins first, then the user's. ONE iterator for the four
/// places that used to walk `commands` alone — a second list walked separately
/// in each is four lists to keep in sync.
pub fn commandAt(i: usize) ?commands_mod.Cmd {
    if (i < commands_mod.commands.len) return commands_mod.commands[i];
    const u = userCommands();
    const j = i - commands_mod.commands.len;
    if (j < u.len) return u[j];
    return null;
}

/// The user command this token names (`review` → its index), or null.
///
/// Builtins are NOT here on purpose: `submit` only reaches this in its final
/// else, so `/help` can never be shadowed by a file named `help.md`.
pub fn findUserCmd(token: []const u8) ?usize {
    for (uc_entries[0..uc_len], 0..) |*e, i| {
        if (std.mem.eql(u8, e.name(), token)) return i;
    }
    return null;
}

test "user commands: commandAt walks builtins AND the disk list, and a rescan replaces it" {
    // The dispatch (`submit`'s final else) and the `/` completion read the SAME
    // list through `commandAt`; this pins that a scanned command really lands
    // there (builtins first) and that a rescan REPLACES rather than appends —
    // an append-only list would grow a phantom entry for every file rename.
    const root = "/tmp/zode-usercmds-agent-test";
    std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = "/tmp/zode-usercmds-agent-test/hola.md",
        .data = "---\ndescription: says hola\n---\nSay hola to $ARGUMENTS.",
    });

    var roots = [_][]const u8{root};
    refreshUserCommandsFrom(std.testing.allocator, std.testing.io, &roots);
    // Leftovers in a static would leak into every later test that walks the
    // list: clear it whatever happens below.
    defer refreshUserCommandsFrom(std.testing.allocator, std.testing.io, &.{});

    try std.testing.expectEqual(@as(usize, 1), userCommands().len);
    try std.testing.expectEqualStrings("/hola", userCommands()[0].key);
    try std.testing.expectEqualStrings("says hola", userCommands()[0].desc);

    // Builtins first, then the user's — and then nothing.
    try std.testing.expectEqualStrings("/help", commandAt(0).?.key);
    const found = commandAt(commands_mod.commands.len).?;
    try std.testing.expectEqualStrings("/hola", found.key);
    try std.testing.expect(commandAt(commands_mod.commands.len + 1) == null);

    // The dispatch token arrives WITHOUT the slash, and a builtin is never a
    // user command (builtins win in `submit` because it checks them first).
    try std.testing.expect(findUserCmd("hola") != null);
    try std.testing.expect(findUserCmd("/hola") == null);
    try std.testing.expect(findUserCmd("help") == null);

    // Where it came from: this is what `/which-cmd` prints, and the index is
    // the SAME one `findUserCmd` returns — two lists with different orders is
    // how a command would be reported as coming from the wrong folder.
    const info = userCommandInfo(0).?;
    try std.testing.expectEqual(@as(u8, 0), info.root);
    try std.testing.expectEqualStrings("/hola", info.key);
    try std.testing.expect(userCommandInfo(userCommands().len) == null);

    // A rescan with no roots empties the list (a renamed file disappears).
    refreshUserCommandsFrom(std.testing.allocator, std.testing.io, &.{});
    try std.testing.expectEqual(@as(usize, 0), userCommands().len);
}

test "the user command cache: an in-place edit needs /reload-cmds, a new file does not" {
    // The cache keys on each root directory's mtime: creating, removing or
    // renaming a file inside it bumps the directory, but REWRITING an existing
    // file does not (only the file's own mtime moves). That blind spot is the
    // trade the cache makes and `/reload-cmds` (force) is its way out, so both
    // halves are pinned here: a cache that skipped everything would fail step
    // 1, one that never cached would fail nothing but is covered by the roots
    // comparison it shares with this path.
    const root = "/tmp/zode-usercmds-cache-test";
    const io = std.testing.io;
    const a = std.testing.allocator;
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = "/tmp/zode-usercmds-cache-test/one.md",
        .data = "---\ndescription: old\n---\nbody",
    });

    var roots = [_][]const u8{root};
    refreshUserCommandsFrom(a, io, &roots);
    // Clean the statics whatever happens below: they outlive this test.
    defer refreshUserCommandsFrom(a, io, &.{});
    try std.testing.expectEqual(@as(usize, 1), userCommands().len);

    // 1. Rewritten in place: the directory's mtime does not move, so the
    //    ordinary refresh keeps the old description.
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = "/tmp/zode-usercmds-cache-test/one.md",
        .data = "---\ndescription: NEW\n---\nbody",
    });
    refreshUserCommandsFrom(a, io, &roots);
    try std.testing.expectEqualStrings("old", userCommands()[0].desc);

    // 2. `force` — exactly what `/reload-cmds` passes — reads the disk.
    refreshUserCommandsFromForce(a, io, &roots, true);
    try std.testing.expectEqualStrings("NEW", userCommands()[0].desc);

    // 3. A NEW file bumps the directory, so it is picked up WITHOUT force.
    //    The nap is the filesystem's timestamp clock, not the cache: mtimes
    //    come from the coarse (per-tick) clock, so two operations inside one
    //    tick record the SAME mtime and the cache would then be right to keep
    //    the old list. No real user creates two files within a tick.
    sleep_mod.nap(50);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = "/tmp/zode-usercmds-cache-test/two.md",
        .data = "---\ndescription: second\n---\nbody",
    });
    refreshUserCommandsFrom(a, io, &roots);
    try std.testing.expectEqual(@as(usize, 2), userCommands().len);
}
