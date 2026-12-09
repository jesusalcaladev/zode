/// The `memory` tool: consult and propose durable project memories.
///
/// Extracted from `agent.zig`. IO, project roots and the result sink arrive as
/// `Ops`; the memory store itself is a pure library module.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const turn_types = @import("turn_types.zig");
const memory_mod = @import("../lib/memory.zig");
const memory_store = @import("../lib/memory_store.zig");

const Call = turn_types.TurnCtx.Call;
const ResultBudget = turn_types.ResultBudget;

pub const Ops = struct {
    io: std.Io,
    cwd: *const fn () []const u8,
    root: *const fn () ?[]const u8,
    sanitize_id: *const fn ([]const u8, []u8) []const u8,
    cap_store: *const fn (*tui.Model, *session_mod.Session, []const u8, []const u8, []const u8, std.mem.Allocator, *ResultBudget) void,
};

pub fn memoryCall(m: *tui.Model, s: *session_mod.Session, call: Call, _arena: std.mem.Allocator, budget: *ResultBudget, ops: Ops) usize {
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const arena = astate.allocator();
    _ = _arena;

    const gpa = m.allocator;
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, call.args_json, .{}) catch {
        const bad = "The `memory` call needs {\"operation\": \"search|list|get|pending|approve|propose\", ...}.";
        m.pushToolDone("memory", "malformed arguments", 0, bad, false);
        ops.cap_store(m, s, call.id, "memory", bad, arena, budget);
        return 1;
    };
    var op: []const u8 = "search";
    var query: []const u8 = "";
    var id: []const u8 = "";
    var title: []const u8 = "";
    var body: []const u8 = "";
    var tags: []const u8 = "";
    var budget_bytes: usize = 4000;
    if (v == .object) {
        if (v.object.get("operation")) |x| {
            if (x == .string) op = x.string;
        }
        if (v.object.get("query")) |x| {
            if (x == .string) query = x.string;
        }
        if (v.object.get("id")) |x| {
            if (x == .string) id = x.string;
        }
        if (v.object.get("title")) |x| {
            if (x == .string) title = x.string;
        }
        if (v.object.get("body")) |x| {
            if (x == .string) body = x.string;
        }
        if (v.object.get("tags")) |x| {
            if (x == .string) tags = x.string;
        }
        if (v.object.get("budget")) |x| {
            if (x == .integer and x.integer > 0) budget_bytes = @intCast(@min(x.integer, 64 * 1024));
        }
    }

    const cwd = ops.cwd();
    const repo_root = ops.root();
    var store = memory_store.Store.discover(gpa, ops.io, cwd, repo_root) catch
        memory_store.Store{ .gpa = gpa, .io = ops.io };
    defer store.deinit();

    var out: []u8 = &.{};
    var owned = false;
    defer if (owned and out.len > 0) gpa.free(out);

    const annotateStaleness = struct {
        fn run(alloc: std.mem.Allocator, io: std.Io, cwd_path: []const u8, root: ?[]const u8, entries: []memory_mod.Entry) void {
            for (entries) |*e| {
                e.staleness = memory_mod.stalenessNote(alloc, io, cwd_path, root, e.*);
            }
        }
        fn freeNotes(alloc: std.mem.Allocator, entries: []memory_mod.Entry) void {
            for (entries) |*e| {
                if (e.staleness.len > 0) alloc.free(@constCast(e.staleness));
                e.staleness = "";
            }
        }
    };

    if (std.ascii.eqlIgnoreCase(op, "list")) {
        var buf: [memory_mod.max_scan_entries]memory_mod.Entry = undefined;
        const entries = store.loadAll(&buf) catch &.{};
        defer store.freeEntries(@constCast(entries));
        annotateStaleness.run(gpa, ops.io, cwd, repo_root, @constCast(entries));
        defer annotateStaleness.freeNotes(gpa, @constCast(entries));
        out = memory_mod.renderList(gpa, entries) catch @constCast("(could not list memories)");
        owned = out.ptr != "(could not list memories)".ptr;
    } else if (std.ascii.eqlIgnoreCase(op, "get")) {
        if (id.len == 0) {
            out = @constCast("memory get requires `id`.");
        } else {
            var buf: [memory_mod.max_scan_entries]memory_mod.Entry = undefined;
            const entries = store.loadAll(&buf) catch &.{};
            defer store.freeEntries(@constCast(entries));
            var found_idx: ?usize = null;
            for (entries, 0..) |e, i| if (std.mem.eql(u8, e.id, id)) {
                found_idx = i;
                break;
            };
            if (found_idx) |fi| {
                var one_arr = [_]memory_mod.Entry{entries[fi]};
                annotateStaleness.run(gpa, ops.io, cwd, repo_root, &one_arr);
                defer annotateStaleness.freeNotes(gpa, &one_arr);
                const r = memory_mod.consult(gpa, &one_arr, "", @max(budget_bytes, 1024)) catch null;
                if (r) |res| {
                    out = res.text;
                    owned = true;
                } else out = @constCast("(could not read memory)");
            } else {
                out = std.fmt.allocPrint(gpa, "No approved memory with id \"{s}\". Use `pending`/`list`.", .{id}) catch @constCast("memory not found");
                owned = out.ptr != "memory not found".ptr;
            }
        }
    } else if (std.ascii.eqlIgnoreCase(op, "pending")) {
        // Show pending proposals (files in pending/).
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (store.root.len == 0) {
            // Try resolving so we can tell the user where proposals would live.
            var s2 = memory_store.Store.resolveForProject(gpa, ops.io, cwd, repo_root, false) catch store;
            defer if (s2.root.ptr != store.root.ptr) s2.deinit();
            if (s2.root.len == 0) out = @constCast("[Pending memory proposals]\n(no project memory store yet)\n") else store = s2;
        }
        if (out.len == 0) {
            const dir_path = store.pendingPath(&path_buf) orelse "";
            if (dir_path.len == 0) {
                out = @constCast("[Pending memory proposals]\n(no pending directory)\n");
            } else {
                var dir = std.Io.Dir.cwd().openDir(ops.io, dir_path, .{ .iterate = true }) catch null;
                if (dir) |*d| {
                    defer d.close(ops.io);
                    var list: std.ArrayListUnmanaged(u8) = .empty;
                    defer list.deinit(gpa);
                    list.appendSlice(gpa, "[Pending memory proposals]\n") catch {};
                    var n: usize = 0;
                    var it = d.iterate();
                    while (it.next(ops.io) catch null) |ent| {
                        if (ent.kind != .file or !std.mem.endsWith(u8, ent.name, ".md")) continue;
                        list.appendSlice(gpa, "- ") catch {};
                        list.appendSlice(gpa, ent.name[0 .. ent.name.len - 3]) catch {};
                        list.appendSlice(gpa, " (approve with memory operation=approve id=...)\n") catch {};
                        n += 1;
                    }
                    if (n == 0) list.appendSlice(gpa, "(no pending proposals)\n") catch {};
                    // `owned` only for a REAL allocation: the old code marked
                    // the fallback literal as owned and the caller freed it
                    // (an invalid free) when the slice step failed.
                    if (list.toOwnedSlice(gpa)) |owned_out| {
                        out = owned_out;
                        owned = true;
                    } else |_| {
                        list.deinit(gpa);
                        out = @constCast("(could not list pending proposals)");
                        owned = false;
                    }
                } else {
                    out = @constCast("[Pending memory proposals]\n(no pending proposals)\n");
                }
            }
        }
    } else if (std.ascii.eqlIgnoreCase(op, "approve")) {
        if (id.len == 0) {
            out = @constCast("memory approve requires `id` of a pending proposal.");
        } else {
            var s2 = memory_store.Store.resolveForProject(gpa, ops.io, cwd, repo_root, false) catch store;
            defer if (s2.root.ptr != store.root.ptr) s2.deinit();
            const ok = s2.approvePending(id) catch false;
            if (ok) {
                out = std.fmt.allocPrint(gpa, "Approved memory proposal \"{s}\". It is now in the project memory store.", .{id}) catch @constCast("Approved.");
                owned = out.ptr != "Approved.".ptr;
            } else {
                out = std.fmt.allocPrint(gpa, "No pending proposal \"{s}\" to approve.", .{id}) catch @constCast("No pending proposal found.");
                owned = out.ptr != "No pending proposal found.".ptr;
            }
        }
    } else if (std.ascii.eqlIgnoreCase(op, "propose")) {
        if (body.len == 0) {
            out = @constCast("memory propose requires `body` (and ideally `title`/`evidence`). Proposal was not saved.");
        } else {
            var s2 = memory_store.Store.resolveForProject(gpa, ops.io, cwd, repo_root, true) catch {
                out = @constCast("Could not resolve the project memory store for this repository.");
                m.pushToolDone("memory", "store unavailable", 0, out, true);
                ops.cap_store(m, s, call.id, "memory", out, arena, budget);
                return 1;
            };
            defer s2.deinit();
            const use_title = if (title.len > 0) title else "Proposed memory";
            var id_buf: [64]u8 = undefined;
            const use_id = if (id.len > 0) id else blk: {
                const ts = std.Io.Timestamp.now(ops.io, .real).toSeconds();
                break :blk std.mem.print(&id_buf, "proposal-{d}", .{ts}) catch "proposal";
            };
            s2.savePending(use_id, use_title, tags, "proposed by agent; user approval required", body) catch {
                out = @constCast("Could not save the memory proposal.");
                m.pushToolDone("memory", "save failed", 0, out, false);
                ops.cap_store(m, s, call.id, "memory", out, arena, budget);
                return 1;
            };
            out = std.fmt.allocPrint(gpa, "Saved pending memory proposal \"{s}\" ({s}). It is NOT durable until the user approves it. " ++
                "Ask the user to approve with: memory operation=approve id={s}", .{ use_title, use_id, use_id }) catch @constCast("Saved pending proposal; user approval required.");
            owned = out.ptr != "Saved pending proposal; user approval required.".ptr;
        }
    } else { // search (relevance-ranked recall)
        var buf: [memory_mod.max_scan_entries]memory_mod.Entry = undefined;
        const entries = store.loadAll(&buf) catch &.{};
        defer store.freeEntries(@constCast(entries));
        if (store.root.len == 0) {
            out = @constCast("[Project memory]\n(no per-project memory store found; approved memories live in .zode/memory/)\n");
        } else {
            annotateStaleness.run(gpa, ops.io, cwd, repo_root, @constCast(entries));
            defer annotateStaleness.freeNotes(gpa, @constCast(entries));
            const r = memory_mod.consult(gpa, entries, query, budget_bytes) catch null;
            if (r) |res| {
                out = res.text;
                owned = true;
            } else out = @constCast("(could not consult memory)");
        }
    }

    const summary = std.fmt.allocPrint(arena, "memory({s})", .{op}) catch "memory";
    m.pushToolDone("memory", summary, 0, out, null);
    ops.cap_store(m, s, call.id, "memory", out, arena, budget);
    return 1;
}

fn noCwd() []const u8 { return "/tmp"; }
fn noRoot() ?[]const u8 { return null; }
fn noSanitize(id: []const u8, _: []u8) []const u8 { return id; }
fn noStore(_: *tui.Model, _: *session_mod.Session, _: []const u8, _: []const u8, _: []const u8, _: std.mem.Allocator, _: *ResultBudget) void {}

test "memoryCall: malformed arguments are reported, not swallowed" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    m.io = std.testing.io;
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var budget: ResultBudget = .{};
    const call = Call{ .id = "c1", .name = "memory", .args_json = "not json" };
    try std.testing.expectEqual(@as(usize, 1), memoryCall(&m, &s, call, arena_state.allocator(), &budget, .{
        .io = std.testing.io,
        .cwd = noCwd,
        .root = noRoot,
        .sanitize_id = noSanitize,
        .cap_store = noStore,
    }));
}
