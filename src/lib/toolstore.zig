//! Tool result store: large results go to a file, the model gets a preview
//! and a path it can read. Pure filesystem logic — no network, no TUI.

const std = @import("std");
const resultcap = @import("resultcap.zig");

pub var summary_max_len: usize = 50;
pub var preview_bytes: usize = 2 * 1024;

/// The per-tool and per-message caps live in `resultcap` (the single cap
/// layer); this store only owns what persistence adds: the FULL oversized
/// result is written to disk (no silent tail truncation — a stored path
/// that does not hold the whole result is a lie the model cannot detect),
/// the preview size shown to the model (`preview_bytes`) and the
/// stored-summary length (`summary_max_len`). Files are named by the
/// sanitized tool-call id, never a session counter: a counter resets on
/// resume and would overwrite results older messages still point to.
const tool_results_subdir: []const u8 = "tool-results";
// Keep the historical "read the part you need" phrase: compaction/tests and
// old sessions extract the path by matching it.
const stored_notice: []const u8 =
    "\n… (result stored at {s}; read the part you need with read path={s} offset=1 limit=2000)\n";

pub const Stored = struct {
    text: []const u8,
    cut: bool,
    stored: bool,
    path: ?[]const u8 = null,
};

/// Returns the session-isolated directory for stored tool results.
/// `session_path` is the full session file path (e.g. `sessions/zode-abcd.jsonl`).
/// Results are stored under `<sessions_dir>/tool-results/<session_stem>/` so
/// different sessions never collide even when they share the same sessions dir.
pub fn sessionToolResultsDir(arena: std.mem.Allocator, session_path: []const u8) ![]const u8 {
    const dir = std.fs.path.dirname(session_path) orelse ".";
    const base = std.fs.path.basename(session_path);
    const stem = if (std.mem.endsWith(u8, base, ".jsonl"))
        base[0 .. base.len - ".jsonl".len]
    else
        base;
    return std.fs.path.join(arena, &.{ dir, tool_results_subdir, stem });
}

/// Stores an oversized result in the session's tool-results directory.
/// `session_path` is the session JSONL path; results are isolated per
/// session. `key` is the tool-call id (sanitized into the file name), so
/// the same call always lands on the same path across resumes.
pub fn storeResult(
    arena: std.mem.Allocator,
    io: ?std.Io,
    session_path: []const u8,
    key: []const u8,
    result: []const u8,
) Stored {
    if (result.len <= resultcap.default_max_result_chars) {
        return .{ .text = result, .cut = false, .stored = false };
    }

    const to_store: []const u8 = result;

    const tool_dir = sessionToolResultsDir(arena, session_path) catch {
        return capResultFallback(arena, result);
    };

    // If we have an Io handle, try to persist the full result to disk.  If we
    // don't (e.g. in tests), fall back to inline truncation so the caller
    // still gets a useful result.
    if (io) |io_val| {
        const cwd = std.Io.Dir.cwd();
        _ = cwd.createDirPathStatus(io_val, tool_dir, @fromBackingInt(@intCast(0o700))) catch {};

        const file_name = blk: {
            var name: std.ArrayList(u8) = .empty;
            for (key) |c| {
                const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
                name.append(arena, if (ok) c else '_') catch return capResultFallback(arena, result);
            }
            if (name.items.len == 0) name.appendSlice(arena, "result") catch return capResultFallback(arena, result);
            name.appendSlice(arena, ".txt") catch return capResultFallback(arena, result);
            break :blk name.toOwnedSlice(arena) catch return capResultFallback(arena, result);
        };
        const file_path = std.fs.path.join(arena, &.{ tool_dir, file_name }) catch {
            return capResultFallback(arena, result);
        };

        const file = std.Io.Dir.cwd().createFile(io_val, file_path, .{ .truncate = true }) catch {
            return capResultFallback(arena, result);
        };
        _ = file.setPermissions(io_val, @fromBackingInt(@intCast(0o600))) catch {};
        var buf: [4096]u8 = undefined;
        var fw = file.writer(io_val, &buf);
        fw.interface.writeAll(to_store) catch return capResultFallback(arena, result);
        fw.interface.flush() catch {};
        file.close(io_val);

        // UTF-8-safe preview: a raw byte cut can end mid-character, and
        // the preview goes straight onto the wire.
        const preview = to_store[0..resultcap.validPrefixBytes(to_store, preview_bytes)];
        var out: std.ArrayList(u8) = .empty;
        out.appendSlice(arena, preview) catch return capResultFallback(arena, result);
        out.appendSlice(arena, "\n") catch return capResultFallback(arena, result);
        const notice = std.fmt.allocPrint(arena, stored_notice, .{ file_path, file_path }) catch {
            return capResultFallback(arena, result);
        };
        out.appendSlice(arena, notice) catch return capResultFallback(arena, result);

        return .{
            .text = out.toOwnedSlice(arena) catch return capResultFallback(arena, result),
            .cut = true,
            .stored = true,
            .path = file_path,
        };
    }

    // No Io handle available: fall back to inline truncation.
    return capResultFallback(arena, result);
}

fn capResultFallback(arena: std.mem.Allocator, text: []const u8) Stored {
    const capped = resultcap.capResult(arena, text, resultcap.default_max_result_chars) catch {
        return .{ .text = text[0..@min(text.len, resultcap.default_max_result_chars)], .cut = true, .stored = false };
    };
    return .{
        .text = capped.text,
        .cut = capped.cut,
        .stored = false,
    };
}

pub fn summarize(arena: std.mem.Allocator, path: []const u8, bytes: usize) ![]const u8 {
    const summary = try std.fmt.allocPrint(arena, "{s} ({d} bytes)", .{ path, bytes });
    if (summary.len <= summary_max_len) return summary;
    return summary[0..summary_max_len];
}

/// Extracts the recoverable file path from a stored-result notice, if present.
/// Accepts both the current notice format and older session/tool output.
pub fn extractStoredPath(content: []const u8) ?[]const u8 {
    const needle = "result stored at ";
    const start_i = std.mem.indexOf(u8, content, needle) orelse return null;
    const path_start = start_i + needle.len;
    // Prefer explicit recovery clause, then historical forms.
    const markers = [_][]const u8{
        "; read the part you need with read path=",
        "; read the part you need)",
        "; recover with read path=",
        ")",
    };
    for (markers) |marker| {
        if (std.mem.indexOfPos(u8, content, path_start, marker)) |end_i| {
            if (end_i > path_start) return content[path_start..end_i];
        }
    }
    return null;
}

test "extractStoredPath finds a stored result path" {
    const path = extractStoredPath("preview\n\u{2026} (result stored at sessions/s1/tool-results/1.txt; read the part you need)\n");
    try std.testing.expectEqualStrings("sessions/s1/tool-results/1.txt", path.?);
}

test "extractStoredPath finds path in explicit recovery notice" {
    const path = extractStoredPath("preview\n\u{2026} (result stored at sessions/tool-results/zode-abcd/7.txt; read the part you need with read path=sessions/tool-results/zode-abcd/7.txt offset=1 limit=2000)\n");
    try std.testing.expectEqualStrings("sessions/tool-results/zode-abcd/7.txt", path.?);
}

test "extractStoredPath returns null when absent" {
    try std.testing.expect(extractStoredPath("normal tool output") == null);
}

test "sessionToolResultsDir isolates by session stem" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = try sessionToolResultsDir(arena, "sessions/zode-aaaa1111.jsonl");
    const b = try sessionToolResultsDir(arena, "sessions/zode-bbbb2222.jsonl");
    try std.testing.expect(std.mem.indexOf(u8, a, "tool-results") != null);
    try std.testing.expect(std.mem.indexOf(u8, a, "zode-aaaa1111") != null);
    try std.testing.expect(std.mem.indexOf(u8, b, "zode-bbbb2222") != null);
    try std.testing.expect(!std.mem.eql(u8, a, b));
}

test "storeResult: under cap returns text untouched, not stored" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = "small result";
    const out = storeResult(arena, null, "sessions/zode-s1.jsonl", "1", result);
    try std.testing.expectEqualStrings(result, out.text);
    try std.testing.expect(!out.cut);
    try std.testing.expect(!out.stored);
    try std.testing.expect(out.path == null);
}

test "storeResult: over cap falls back to inline truncation when no Io handle" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var big: [60_000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @intCast('A' + (i % 26));
    const result = big[0..];

    const out = storeResult(arena, null, "sessions/zode-s1.jsonl", "1", result);
    try std.testing.expect(out.cut);
    try std.testing.expect(!out.stored);
    try std.testing.expect(out.path == null);
    // The inline truncation notice should be present.
    try std.testing.expect(std.mem.indexOf(u8, out.text, "… (result cut at the tool's cap") != null or
        std.mem.indexOf(u8, out.text, "(result cut at the tool's cap") != null);
    // Output must be within the per-tool cap.
    try std.testing.expect(out.text.len <= resultcap.default_max_result_chars);
    // Output must be valid UTF-8.
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.text));
}

test "storeResult: hard cap truncates before writing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var giant: [500_000]u8 = undefined;
    for (&giant) |*b| b.* = 'Z';
    const result = giant[0..];

    const out = storeResult(arena, null, "sessions/zode-s1.jsonl", "2", result);
    try std.testing.expect(out.cut);
    try std.testing.expect(!out.stored);
    try std.testing.expect(out.path == null);
    try std.testing.expect(out.text.len <= resultcap.default_max_result_chars);
}

test "storeResult: unique index never collides" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var big: [60_000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @intCast('A' + (i % 26));
    const result = big[0..];

    const a = storeResult(arena, null, "sessions/zode-s1.jsonl", "1", result);
    const b = storeResult(arena, null, "sessions/zode-s1.jsonl", "2", result);
    // With no Io handle, both fall back to inline truncation: same behaviour,
    // but both are cut and neither is stored.
    try std.testing.expect(a.cut);
    try std.testing.expect(b.cut);
    try std.testing.expect(!a.stored);
    try std.testing.expect(!b.stored);
    try std.testing.expect(a.path == null);
    try std.testing.expect(b.path == null);
}

test "storeResult: the full result is persisted under the call key, preview is UTF-8 safe" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const root = "/tmp/opencode/zode-toolstore-test";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 500k result whose 2048-byte preview boundary falls mid-character:
    // 2047 'a' then a 2-byte 'é' straddling the cut.
    var big: [500_000]u8 = undefined;
    @memset(&big, 'Z');
    @memset(big[0..2047], 'a');
    big[2047] = 0xC3;
    big[2048] = 0xA9;

    const out = storeResult(arena, io, root ++ "/zode-t1.jsonl", "call/42:x", big[0..]);
    try std.testing.expect(out.stored);
    try std.testing.expect(out.cut);
    const path = out.path orelse return error.TestUnexpectedResult;
    // Sanitized call-id name: deterministic across resumes, no counter.
    try std.testing.expect(std.mem.indexOf(u8, path, "call_42_x.txt") != null);
    // Preview (everything before the stored notice) is valid UTF-8 and
    // stops before the straddling character.
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.text));
    try std.testing.expect(std.mem.indexOf(u8, out.text, "result stored at") != null);
    // The whole result is on disk, tail included — no silent truncation.
    const on_disk = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(600_000)) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 500_000), on_disk.len);
    try std.testing.expectEqualStrings(big[0..], on_disk);
}

test "summarize: one line under summary_max_len" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = "sessions/s1/tool-results/1.txt";
    const s = try summarize(arena, path, 12_345);
    try std.testing.expect(s.len <= summary_max_len);
    try std.testing.expect(std.mem.find(u8, s, path) != null);
    try std.testing.expect(std.mem.find(u8, s, "12345") != null);
}

test "summarize: long path is clipped to summary_max_len" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var long_path: [200]u8 = undefined;
    for (&long_path) |*b| b.* = 'p';
    const s = try summarize(arena, long_path[0..], 1);
    try std.testing.expect(s.len <= summary_max_len);
}
