/// One-line text for a tool call and its result: the `⏺ tool(arg)` header and
/// the `⎿ ...` summary under it.
///
/// Extracted from `agent.zig`. The important invariant stays here next to the
/// code: the permission path reads the COMMAND (`toolArgSummary`), while the
/// timeline may read the model's own `description` (`toolTimelineLabel`).
const std = @import("std");
const mcp_tool = @import("../tools/mcp.zig");
const cmdsafety = @import("../lib/cmdsafety.zig");
const textcap = @import("../lib/textcap.zig");
const toolstore = @import("../lib/toolstore.zig");

/// Identifying argument of a tool, for the `⏺ tool(arg)` line.
pub fn toolArgSummary(name: []const u8, args_json: []const u8, arena: std.mem.Allocator) []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch return "";
    if (parsed != .object) return "";
    // A batch's arguments are a LIST of steps: there is no single path to
    // name, and the "first string wins" fallback below would find none (the
    // strings are inside the steps). The COUNT is what one row can say, and
    // it is the thing the user wants to know: how much this one call does.
    if (std.mem.eql(u8, name, "batch")) {
        const steps_v = parsed.object.get("steps") orelse return "steps";
        if (steps_v != .array) return "steps";
        return std.fmt.allocPrint(arena, "{d} steps", .{steps_v.array.items.len}) catch "steps";
    }
    // An MCP call's one interesting argument is the tool it is about:
    // `mcp(call)` says nothing, and the line the user reads is the line they
    // are approving. The qualified name is decided by the tool's own module,
    // so the timeline and the permission rule cannot disagree about it.
    if (std.mem.eql(u8, name, "mcp")) {
        if (mcp_tool.qualifiedOf(parsed.object, arena)) |qualified| return qualified;
        // A search names its query instead: there is no tool yet.
        if (parsed.object.get("query")) |query| {
            if (query == .string) return query.string;
        }
        // Non-call operations (resources, read_resource, get_prompt) name
        // what they act on, or the header is a bare `mcp()`.
        const op_v = parsed.object.get("operation") orelse return "";
        if (op_v != .string) return "";
        const subject: ?[]const u8 = blk: {
            for ([_][]const u8{ "uri", "server", "name" }) |field| {
                if (parsed.object.get(field)) |v| {
                    if (v == .string and v.string.len > 0) break :blk v.string;
                }
            }
            break :blk null;
        };
        if (subject) |s| return std.fmt.allocPrint(arena, "{s} {s}", .{ op_v.string, s }) catch op_v.string;
        return op_v.string;
    }
    const wanted: []const u8 = if (std.mem.eql(u8, name, "read") or
        std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit") or
        std.mem.eql(u8, name, "list_files"))
        "path"
    else if (std.mem.eql(u8, name, "bash"))
        "command"
    else if (std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "grep"))
        "pattern"
    else if (std.mem.eql(u8, name, "web_fetch"))
        "url"
    else if (std.mem.eql(u8, name, "web_search"))
        "query"
    else if (std.mem.eql(u8, name, "notebook_edit"))
        // Named, not left to the "first string wins" fallback below: the timeline
        // line should show WHICH notebook, and relying on field order for that is
        // one schema reorder away from showing a cell index instead.
        "notebook_path"
    else if (std.mem.eql(u8, name, "lsp"))
        ""
    else
        "";
    const raw: []const u8 = if (wanted.len > 0) blk: {
        if (parsed.object.get(wanted)) |v| {
            if (v == .string) break :blk v.string;
        }
        break :blk "";
    } else "";
    // Without the expected field, the first string there is will do.
    var fallback: []const u8 = if (raw.len > 0) raw else blk: {
        var it = parsed.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* == .string) break :blk kv.value_ptr.*.string;
        }
        break :blk "";
    };
    // Per-tool suffixes the identifying argument alone cannot carry: the
    // range a read covered, the directory a search ran in, the cell an
    // edit touched. Without them the header says "read(a.zig)" for a
    // 40-line window and a whole-file read alike.
    if (std.mem.eql(u8, name, "read") and raw.len > 0) {
        if (parsed.object.get("pdf_page_start")) |ps| {
            if (ps == .integer and ps.integer > 0) {
                const end: i64 = if (parsed.object.get("pdf_page_end")) |pe| (if (pe == .integer and pe.integer >= ps.integer) pe.integer else ps.integer) else ps.integer;
                fallback = std.fmt.allocPrint(arena, "{s} \u{b7} pages {d}-{d}", .{ raw, ps.integer, end }) catch fallback;
            }
        } else if (parsed.object.get("offset")) |off| {
            if (off == .integer and off.integer > 1) {
                if (parsed.object.get("limit")) |lim| {
                    if (lim == .integer and lim.integer > 0) {
                        fallback = std.fmt.allocPrint(arena, "{s} \u{b7} lines {d}-{d}", .{ raw, off.integer, off.integer + lim.integer - 1 }) catch fallback;
                    } else {
                        fallback = std.fmt.allocPrint(arena, "{s} \u{b7} from line {d}", .{ raw, off.integer }) catch fallback;
                    }
                } else {
                    fallback = std.fmt.allocPrint(arena, "{s} \u{b7} from line {d}", .{ raw, off.integer }) catch fallback;
                }
            }
        }
    } else if ((std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "grep")) and raw.len > 0) {
        if (parsed.object.get("path")) |pv| {
            if (pv == .string and pv.string.len > 0 and !std.mem.eql(u8, pv.string, ".")) {
                fallback = std.fmt.allocPrint(arena, "{s} \u{b7} in {s}", .{ raw, pv.string }) catch fallback;
            }
        }
    } else if (std.mem.eql(u8, name, "notebook_edit") and raw.len > 0) {
        if (parsed.object.get("cell_number")) |cv| {
            if (cv == .integer) {
                fallback = std.fmt.allocPrint(arena, "{s} @cell {d}", .{ raw, cv.integer }) catch fallback;
            }
        }
    } else if (std.mem.eql(u8, name, "sleep")) {
        if (parsed.object.get("seconds")) |sv| {
            if (sv == .integer) {
                fallback = std.fmt.allocPrint(arena, "{d}s", .{sv.integer}) catch fallback;
            } else if (sv == .float) {
                fallback = std.fmt.allocPrint(arena, "{d}s", .{sv.float}) catch fallback;
            }
        }
    } else if (std.mem.eql(u8, name, "lsp")) {
        const op_v = parsed.object.get("operation") orelse null;
        if (op_v) |ov| {
            if (ov == .string) {
                const file_v = parsed.object.get("file");
                const line_v = parsed.object.get("line");
                const sym_v = parsed.object.get("symbol");
                if (file_v) |fv| {
                    if (fv == .string and fv.string.len > 0) {
                        if (line_v) |lv| {
                            if (lv == .integer) {
                                fallback = std.fmt.allocPrint(arena, "{s} {s}:{d}", .{ ov.string, fv.string, lv.integer }) catch fallback;
                            } else {
                                fallback = std.fmt.allocPrint(arena, "{s} {s}", .{ ov.string, fv.string }) catch fallback;
                            }
                        } else {
                            fallback = std.fmt.allocPrint(arena, "{s} {s}", .{ ov.string, fv.string }) catch fallback;
                        }
                    }
                } else if (sym_v) |sv| {
                    if (sv == .string and sv.string.len > 0) {
                        fallback = std.fmt.allocPrint(arena, "{s} {s}", .{ ov.string, sv.string }) catch fallback;
                    }
                }
                if (fallback.len == 0 or std.mem.eql(u8, fallback, ov.string)) {
                    // No subject field matched: the operation alone still
                    // beats whatever string the fallback found first.
                    if (parsed.object.get("query")) |qv| {
                        if (qv == .string and qv.string.len > 0) {
                            fallback = std.fmt.allocPrint(arena, "{s} {s}", .{ ov.string, qv.string }) catch ov.string;
                        }
                    }
                }
            }
        }
    }

    // CLIPPED, and this is the fix for the timeline filling with garbage. A
    // `bash` argument is whatever the model wrote, and a real one is a
    // three-pipeline command of several hundred columns. Returned as is, it
    // goes into the header `*bash*(<command>)` and into the status bar, and
    // the header is a PARAGRAPH: it wraps. One long command was worth eight
    // rows of the history and pushed the answer off screen.
    //
    // `arg_max_cols` is what one row can show before it stops being a header,
    // and the clip is in COLUMNS (`textcap`), so a command with CJK or an emoji
    // counts correctly rather than by bytes. The full command stays in the
    // session and in Ctrl+R; this is what the human reads.
    var buf: [textcap.scratchFor(arg_max_cols)]u8 = undefined;
    const clipped = textcap.clipInto(fallback, arg_max_cols, &buf);
    if (clipped.len == 0) return "";
    return arena.dupe(u8, clipped) catch fallback;
}

/// What the TIMELINE shows for a tool call: the model's own one-line
/// `description` when it sent one, else the argument summary.
///
/// `bash` gained an optional `description` (what the command is FOR), and the
/// timeline leads with it: `⏺ bash(running the test suite)` is what the human
/// reads at a glance, where a clipped three-pipeline command was noise. Only
/// the FIRST line is used and control bytes become spaces — the timeline row
/// is one line, and an interior newline painted raw is a bug this repo has
/// already paid for (the ask panel).
///
/// **The two consumers of a call's text stay apart on purpose.** The
/// permission dialog and the allowlist matching keep receiving `arg` (the
/// COMMAND, from `toolArgSummary`): a permission matched against the model's
/// own prose would be no permission at all — `description: "git status"` over
/// `command: "rm -rf /"` must never ride the `git status` allowlist. The
/// timeline reads intent; the machine reads the command.
/// The dynamic safety tag for a bash call, from the same classifier the
/// permission dialog reads: empty for read-only/unknown commands (the
/// common case stays clean), a short verdict word otherwise. This is the
/// per-call description the static schema cannot carry — the command's
/// consequence, computed from the command itself at label time.
fn bashSafetyTag(args_json: []const u8, arena: std.mem.Allocator) []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch return "";
    if (parsed != .object) return "";
    const cv = parsed.object.get("command") orelse return "";
    if (cv != .string) return "";
    return switch (cmdsafety.classify(cv.string, arena).verdict) {
        .writes => "writes files",
        .deletes => "deletes",
        .executes => "runs a program",
        .forbidden => "interactive — refused",
        else => "",
    };
}

pub fn toolTimelineLabel(name: []const u8, args_json: []const u8, arg: []const u8, arena: std.mem.Allocator) []const u8 {
    if (!std.mem.eql(u8, name, "bash")) return arg;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch return arg;
    if (parsed != .object) return arg;
    const tag = bashSafetyTag(args_json, arena);
    const dv = parsed.object.get("description") orelse {
        if (tag.len == 0) return arg;
        return std.fmt.allocPrint(arena, "{s} · {s}", .{ arg, tag }) catch arg;
    };
    if (dv != .string) return arg;
    const line_end = std.mem.indexOfScalar(u8, dv.string, '\n') orelse dv.string.len;
    var clean_buf: [textcap.scratchFor(arg_max_cols)]u8 = undefined;
    var clen: usize = 0;
    for (dv.string[0..line_end]) |c| {
        // Over the scratch is clipped later anyway, and a cut mid-character is
        // healed by `clipInto`'s walk back to a char start.
        if (clen >= clean_buf.len) break;
        clean_buf[clen] = if (c < 0x20) ' ' else c;
        clen += 1;
    }
    const clean = std.mem.trim(u8, clean_buf[0..clen], " \t\r");
    if (clean.len == 0) {
        if (tag.len > 0) return std.fmt.allocPrint(arena, "{s} · {s}", .{ arg, tag }) catch arg;
        return arg;
    }
    // The tag shares the row's column budget: clip the description shorter
    // so description + tag still fits one timeline row.
    const desc_budget: usize = if (tag.len > 0) arg_max_cols -| (tag.len + 3) else arg_max_cols;
    var clip_buf: [textcap.scratchFor(arg_max_cols)]u8 = undefined;
    const clipped = textcap.clipInto(clean, desc_budget, &clip_buf);
    if (clipped.len == 0) return arg;
    if (tag.len > 0) {
        return std.fmt.allocPrint(arena, "{s} · {s}", .{ clipped, tag }) catch clipped;
    }
    return arena.dupe(u8, clipped) catch arg;
}

/// Columns a tool argument gets in the header and the status row.
///
/// Chosen from the row, not from taste: a header is one visual row wide on the
/// widest text the user can read, and past that it wraps and stops being a
/// header. The command is what the model SENT, and the full text stays in the
/// session and in Ctrl+R; this is what the human reads.
pub const arg_max_cols: usize = 60;

/// One-line summary of a tool's result (`⎿ Read 12 lines`).
pub fn toolResultSummary(name: []const u8, res: []const u8, arena: std.mem.Allocator) []const u8 {
    if (res.len == 0) return "";
    var it = std.mem.splitScalar(u8, res, '\n');
    const first = it.next() orelse return "";
    if (std.mem.eql(u8, name, "bash")) {
        const status = if (std.mem.indexOf(u8, first, "exit=")) |at|
            first[at + "exit=".len ..]
        else
            first;
        var summary: std.ArrayList(u8) = .empty;
        summary.appendSlice(arena, "exit ") catch return first;
        summary.appendSlice(arena, status) catch return first;

        var section: enum { none, stdout, stderr } = .none;
        var stdout_lines: usize = 0;
        var stderr_lines: usize = 0;
        var capped = false;
        var lines = std.mem.splitScalar(u8, res, '\n');
        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, "--- stdout ---")) {
                section = .stdout;
                continue;
            }
            if (std.mem.eql(u8, line, "--- stderr ---")) {
                section = .stderr;
                continue;
            }
            if (std.mem.indexOf(u8, line, "output cut at the tool's cap") != null) {
                capped = true;
                continue;
            }
            if (std.mem.trim(u8, line, " \t\r").len == 0 or std.mem.startsWith(u8, line, "exit=")) continue;
            switch (section) {
                .stdout => stdout_lines += 1,
                .stderr => stderr_lines += 1,
                .none => {},
            }
        }
        if (stdout_lines > 0) {
            summary.print(arena, " · stdout {d} line{s}", .{ stdout_lines, if (stdout_lines == 1) "" else "s" }) catch return first;
        }
        if (stderr_lines > 0) {
            summary.print(arena, " · stderr {d} line{s}", .{ stderr_lines, if (stderr_lines == 1) "" else "s" }) catch return first;
        }
        if (capped) summary.appendSlice(arena, " · output capped") catch return first;
        return summary.items;
    }
    // `write` says "wrote X (N bytes, M lines)" and then a preview. The one-line
    // summary is that first line: the preview is the tool result (what the
    // model sees) and shows up in the history under it.
    if (std.mem.eql(u8, name, "read")) {
        // The read lines carry "   12│ text": count them.
        var n: usize = 0;
        var probe = std.mem.splitScalar(u8, res, '\n');
        while (probe.next() != null) n += 1;
        return std.fmt.allocPrint(arena, "Read {d} lines", .{n}) catch first;
    }
    if (std.mem.eql(u8, name, "list_files")) {
        var n: usize = 0;
        var it2 = std.mem.splitScalar(u8, res, '\n');
        while (it2.next()) |l| {
            if (l.len > 0) n += 1;
        }
        return std.fmt.allocPrint(arena, "{d} entries", .{n}) catch first;
    }
    if (std.mem.eql(u8, name, "grep")) {
        var n: usize = 0;
        var it2 = std.mem.splitScalar(u8, res, '\n');
        while (it2.next()) |l| {
            if (l.len > 0) n += 1;
        }
        return std.fmt.allocPrint(arena, "{d} matches", .{n}) catch first;
    }
    // Web: the first line of a fetch is the title of the first hit, which as a
    // summary says nothing. Count what is really there.
    if (std.mem.eql(u8, name, "web_fetch")) {
        var n: usize = 0;
        var it2 = std.mem.splitScalar(u8, res, '\n');
        while (it2.next()) |l| {
            if (l.len > 0) n += 1;
        }
        if (res.len > 1024 * 1024) {
            return std.fmt.allocPrint(arena, "{d} lines · {d} MB", .{ n, res.len / (1024 * 1024) }) catch first;
        }
        return std.fmt.allocPrint(arena, "{d} lines · {d} KB", .{ n, res.len / 1024 }) catch first;
    }
    if (std.mem.eql(u8, name, "web_search")) {
        // Counts the numbered lines (`1. Title`) of the `web.searchResults` format.
        // Counting indented URLs was fragile: the indentation changes and the
        // counter comes out at zero.
        var n: usize = 0;
        var it2 = std.mem.splitScalar(u8, res, '\n');
        while (it2.next()) |l| {
            var k: usize = 0;
            while (k < l.len and l[k] >= '0' and l[k] <= '9') k += 1;
            if (k > 0 and k + 1 < l.len and l[k] == '.' and l[k + 1] == ' ') n += 1;
        }
        return std.fmt.allocPrint(arena, "{d} result{s}", .{ n, if (n == 1) "" else "s" }) catch first;
    }
    // Phase 3 per-tool render: make recoverable/capped/special results obvious.
    if (toolstore.extractStoredPath(res)) |p| {
        const base = std.fs.path.basename(p);
        return std.fmt.allocPrint(arena, "{s} · result stored ({s}), recoverable with read", .{ name, base }) catch first;
    }
    if (std.mem.indexOf(u8, res, "(result cut at the tool's cap") != null or
        std.mem.indexOf(u8, res, "output cut at the tool's cap") != null)
    {
        return std.fmt.allocPrint(arena, "{s} · capped ({d} KB)", .{ name, res.len / 1024 }) catch first;
    }
    if (std.mem.eql(u8, name, "task") or std.mem.eql(u8, name, "review") or std.mem.eql(u8, name, "skill") or std.mem.eql(u8, name, "goal")) {
        var lines_n: usize = 0;
        var it2 = std.mem.splitScalar(u8, res, '\n');
        while (it2.next()) |_| lines_n += 1;
        if (lines_n > 1 or res.len > 160) {
            return std.fmt.allocPrint(arena, "{s} · {d} lines, {d} KB", .{ name, lines_n, @max(@as(usize, 1), res.len / 1024) }) catch first;
        }
    }
    if (std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "list_files")) {
        var n: usize = 0;
        var it2 = std.mem.splitScalar(u8, res, '\n');
        while (it2.next()) |l| {
            if (l.len > 0) n += 1;
        }
        const label: []const u8 = if (std.mem.eql(u8, name, "glob")) "path" else "entry";
        return std.fmt.allocPrint(arena, "{d} {s}{s}", .{ n, label, if (n == 1) "" else "s" }) catch first;
    }
    if (std.mem.eql(u8, name, "read")) {
        var lines_n: usize = 0;
        var it2 = std.mem.splitScalar(u8, res, '\n');
        while (it2.next()) |_| lines_n += 1;
        if (lines_n > 4 or res.len > 512) {
            return std.fmt.allocPrint(arena, "read · {d} lines, {d} KB", .{ lines_n, @max(@as(usize, 1), res.len / 1024) }) catch first;
        }
    }
    if (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "check") or
        std.mem.eql(u8, name, "git_status") or std.mem.eql(u8, name, "git_diff") or
        std.mem.eql(u8, name, "git_log") or std.mem.eql(u8, name, "mcp") or std.mem.eql(u8, name, "lsp"))
    {
        var lines_n: usize = 0;
        var it2 = std.mem.splitScalar(u8, res, '\n');
        while (it2.next()) |_| lines_n += 1;
        if (lines_n > 6 or res.len > 240) {
            return std.fmt.allocPrint(arena, "{s} · {d} lines", .{ name, lines_n }) catch first;
        }
    }
    if (std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "notebook_edit") or
        std.mem.eql(u8, name, "git_add") or std.mem.eql(u8, name, "git_commit") or std.mem.eql(u8, name, "git_stash"))
    {
        if (first.len > 0 and first.len <= 120) return first;
    }
    return first;
}

/// Whether a finished result reads as a failure for TIMELINE STYLING: the
/// tool ran, but the work failed. For `bash` that is the exit code the tool
/// itself prints on its first line (`exit=1`): a red command that painted
/// green taught the reader that red and green mean the same thing. A
/// stopped-at-cap exit (`exit=(stopped ...)`) carries no code and is a
/// failure too. Other tools keep their `err` flag as the only verdict.
pub fn resultIsFailure(name: []const u8, res: []const u8) bool {
    if (!std.mem.eql(u8, name, "bash")) return false;
    const nl = std.mem.indexOfScalar(u8, res, '\n') orelse res.len;
    const first_line = res[0..nl];
    const at = std.mem.indexOf(u8, first_line, "exit=") orelse return false;
    var rest = first_line[at + "exit=".len ..];
    var negative = false;
    if (rest.len > 0 and rest[0] == '-') {
        negative = true;
        rest = rest[1..];
    }
    var digits: usize = 0;
    while (digits < rest.len and rest[digits] >= '0' and rest[digits] <= '9') digits += 1;
    if (digits == 0) return true;
    if (negative) return true;
    for (rest[0..digits]) |c| {
        if (c != '0') return true;
    }
    return false;
}

test "a tool argument is clipped so one row cannot fill the timeline" {
    // The timeline-filling garbage. A `bash` argument is whatever the model
    // wrote, and a real one is a three-pipeline command of several hundred
    // columns. It went into the header `*bash*(<command>)`, and a header is a
    // PARAGRAPH: it wraps. One long command was worth eight rows of history and
    // pushed the answer off screen.
    //
    // The clip is measured in COLUMNS, not bytes: a command with CJK or an emoji
    // counts correctly, and a byte-sized clip would come out mid-character.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const long_bash =
        \\{"command":"zig build test --summary all && zig build -p /tmp/opencode/x && cat /very/long/path/to/some/directory/that/goes/on/and/on/forever/and/ever/file.zig"}
    ;
    const arg = toolArgSummary("bash", long_bash, arena);
    try std.testing.expect(textcap.fits(arg, arg_max_cols));
    // And it ends with the ellipsis, so a clipped command is visibly clipped
    // rather than silently truncated to another command.
    try std.testing.expect(std.mem.endsWith(u8, arg, textcap.ellipsis));

    // A short one is returned whole, which is the common case.
    const short = toolArgSummary("bash", "{\"command\":\"ls -la\"}", arena);
    try std.testing.expectEqualStrings("ls -la", short);

    // A path is clipped by the same rule.
    const deep = toolArgSummary("read", "{\"path\":\"src/some/very/deep/nested/directory/structure/that/never/ends/file.zig\"}", arena);
    try std.testing.expect(textcap.fits(deep, arg_max_cols));

    // A multi-byte command is not cut mid-character: invalid UTF-8 would reach
    // the markdown parser, the renderer and the session file.
    const wide = toolArgSummary("bash", "{\"command\":\"日本語のとても長いコマンドをここに書きます。これはテストです。\"}", arena);
    try std.testing.expect(std.unicode.utf8ValidateSlice(wide));
    try std.testing.expect(textcap.fits(wide, arg_max_cols));

    // An MCP call names the TOOL it is about, because that is the line the
    // user reads and the line they are approving. `mcp(call)` says nothing.
    const mcp_call = toolArgSummary(
        "mcp",
        "{\"operation\":\"call\",\"server\":\"github\",\"tool\":\"create_issue\",\"arguments\":{\"title\":\"x\"}}",
        arena,
    );
    try std.testing.expectEqualStrings("github.create_issue", mcp_call);
    // And a search names its query: there is no tool yet.
    const mcp_search = toolArgSummary("mcp", "{\"operation\":\"search\",\"query\":\"issue\"}", arena);
    try std.testing.expectEqualStrings("issue", mcp_search);
}

test "toolTimelineLabel: the timeline reads the description, the permission reads the command" {
    // The `bash` `description` field is a HUMAN label ("running the test
    // suite"), and the timeline shows it instead of a clipped pipeline. The
    // half that matters is what it must NOT reach: `permAutoAllowed` and the
    // dialog keep receiving the COMMAND (`toolArgSummary`), because a prefix
    // allowlist matched against model-written prose would let
    // `description: "git status"` ride `rm -rf /` unattended.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const with_desc = "{\"command\":\"zig build test --summary all\",\"description\":\"running the test suite\"}";
    const arg = toolArgSummary("bash", with_desc, arena);
    // The permission path keeps seeing the command, description or no
    // description: this is the whole safety argument of the feature.
    try std.testing.expectEqualStrings("zig build test --summary all", arg);
    const label = toolTimelineLabel("bash", with_desc, arg, arena);
    try std.testing.expectEqualStrings("running the test suite", label);

    // No description: the timeline falls back to the command, exactly as
    // before the field existed.
    const bare = "{\"command\":\"ls -la\"}";
    const bare_arg = toolArgSummary("bash", bare, arena);
    try std.testing.expectEqualStrings("ls -la", toolTimelineLabel("bash", bare, bare_arg, arena));

    // A call the parser cannot read degrades to the command, never to nothing.
    try std.testing.expectEqualStrings("ls -la", toolTimelineLabel("bash", "not json", bare_arg, arena));

    // Only the FIRST line: the timeline row is one row, and an interior
    // newline painted raw has already been a bug in this repo (the ask panel).
    const multiline = "{\"command\":\"make\",\"description\":\"build the release\\nand then some\"}";
    // `make` writes build outputs, so the dynamic safety tag rides along (the
    // description still leads; the tag is computed, not model-written).
    try std.testing.expectEqualStrings("build the release · writes files", toolTimelineLabel("bash", multiline, "make", arena));

    // An empty (or whitespace-only) description is no description: it falls
    // back to the command instead of painting an empty argument.
    const blank = "{\"command\":\"make\",\"description\":\"   \"}";
    try std.testing.expectEqualStrings("make · writes files", toolTimelineLabel("bash", blank, "make", arena));

    // A description longer than the row is clipped with the ellipsis, in
    // columns, and stays valid UTF-8 — the same rules as any argument.
    const long_desc = "{\"command\":\"make\",\"description\":\"this description is far longer than any timeline row should ever be and keeps going and going\"}";
    const long_label = toolTimelineLabel("bash", long_desc, "make", arena);
    try std.testing.expect(textcap.fits(long_label, arg_max_cols));
    // Clipped within the shared budget, tag last.
    try std.testing.expect(std.mem.endsWith(u8, long_label, "writes files"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(long_label));

    // A tool other than bash ignores a stray description: `read` shows its
    // path, because the field belongs to bash alone.
    const read_args = "{\"path\":\"src/x.zig\",\"description\":\"whatever\"}";
    try std.testing.expectEqualStrings("src/x.zig", toolArgSummary("read", read_args, arena));
    try std.testing.expectEqualStrings("src/x.zig", toolTimelineLabel("read", read_args, "src/x.zig", arena));
}

test "toolArgSummary and toolResultSummary know the web tools" {
    // `⏺ web_fetch(ziglang.org/…)` and `⎿ 412 lines · 78 KB` are useful feedback;
    // without this the first loose string came out and just "web_fetch".
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const arg = toolArgSummary("web_fetch", "{\"url\":\"https://ziglang.org/\"}", arena);
    try std.testing.expectEqualStrings("https://ziglang.org/", arg);
    const q = toolArgSummary("web_search", "{\"query\":\"zig 0.16\",\"max_results\":3}", arena);
    try std.testing.expectEqualStrings("zig 0.16", q);

    const res = toolResultSummary("web_fetch", "line one\nline two\nline three", arena);
    try std.testing.expect(std.mem.indexOf(u8, res, "3 lines") != null);
    const hits = toolResultSummary("web_search", "1. One\n   https://a.example\n   snip\n\n2. Two\n   https://b.example\n   snip\n", arena);
    try std.testing.expectEqualStrings("2 results", hits);

    const bash = toolResultSummary("bash", "exit=0\n--- stdout ---\nfirst\nsecond\n--- stderr ---\nwarning\n", arena);
    try std.testing.expectEqualStrings("exit 0 · stdout 2 lines · stderr 1 line", bash);
    const capped = toolResultSummary("bash", "exit=(stopped at the tool's output cap)\n--- stdout ---\npartial\n… (output cut at the tool's cap and the command was stopped)\n", arena);
    try std.testing.expectEqualStrings("exit (stopped at the tool's output cap) · stdout 1 line · output capped", capped);
}

test "toolArgSummary carries range, search path, cell and duration suffixes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("a.zig \u{b7} lines 40-120", toolArgSummary("read", "{\"path\":\"a.zig\",\"offset\":40,\"limit\":81}", arena));
    try std.testing.expectEqualStrings("a.zig \u{b7} from line 9", toolArgSummary("read", "{\"path\":\"a.zig\",\"offset\":9}", arena));
    try std.testing.expectEqualStrings("a.zig", toolArgSummary("read", "{\"path\":\"a.zig\",\"offset\":1,\"limit\":50}", arena));
    try std.testing.expectEqualStrings("doc.pdf \u{b7} pages 2-4", toolArgSummary("read", "{\"path\":\"doc.pdf\",\"pdf_page_start\":2,\"pdf_page_end\":4}", arena));
    try std.testing.expectEqualStrings("foo \u{b7} in src/", toolArgSummary("grep", "{\"pattern\":\"foo\",\"path\":\"src/\"}", arena));
    try std.testing.expectEqualStrings("foo", toolArgSummary("grep", "{\"pattern\":\"foo\",\"path\":\".\"}", arena));
    try std.testing.expectEqualStrings("nb.ipynb @cell 3", toolArgSummary("notebook_edit", "{\"notebook_path\":\"nb.ipynb\",\"cell_number\":3}", arena));
    try std.testing.expectEqualStrings("5s", toolArgSummary("sleep", "{\"seconds\":5}", arena));
    try std.testing.expectEqualStrings("findReferences a.zig:12", toolArgSummary("lsp", "{\"operation\":\"findReferences\",\"file\":\"a.zig\",\"line\":12}", arena));
    try std.testing.expectEqualStrings("resources fs", toolArgSummary("mcp", "{\"operation\":\"resources\",\"server\":\"fs\"}", arena));
    try std.testing.expectEqualStrings("read_resource file:///a", toolArgSummary("mcp", "{\"operation\":\"read_resource\",\"server\":\"fs\",\"uri\":\"file:///a\"}", arena));
}

test "resultIsFailure: a non-zero bash exit is a failure, exit 0 is not" {
    try std.testing.expect(!resultIsFailure("bash", "exit=0\nout"));
    try std.testing.expect(resultIsFailure("bash", "exit=1\nout"));
    try std.testing.expect(resultIsFailure("bash", "exit=127"));
    try std.testing.expect(resultIsFailure("bash", "exit=(stopped at the tool's output cap)\npartial"));
    try std.testing.expect(!resultIsFailure("bash", "no code here"));
    try std.testing.expect(!resultIsFailure("read", "exit=1 is just file text"));
}

test "toolTimelineLabel: a bash label carries its safety verdict when it writes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Read-only command: no tag, the label stays the description.
    try std.testing.expectEqualStrings("list files", toolTimelineLabel("bash", "{\"command\":\"ls -la\",\"description\":\"list files\"}", "ls -la", a));
    // A redirect writes: the verdict rides along.
    const w = toolTimelineLabel("bash", "{\"command\":\"echo hi > out.txt\",\"description\":\"save greeting\"}", "echo hi", a);
    try std.testing.expect(std.mem.indexOf(u8, w, "writes files") != null);
    // Without a description the command itself carries the tag.
    const bare = toolTimelineLabel("bash", "{\"command\":\"rm -rf build\"}", "rm -rf build", a);
    try std.testing.expect(std.mem.indexOf(u8, bare, "deletes") != null);
}
