/// Renders a SCRIPTED scene of the TUI and prints it as ANSI-colored text.
///
/// Why this exists
/// ---------------
/// A design rewrite without a way to LOOK at the result is a rewrite done
/// blind, and the two checks that exist do not cover it:
///
///   - `tui.drawTest` reads the Surface and compares strings, which proves a
///     row contains a word and says nothing about whether the frame is
///     composed, whether two rows collide, or whether a border has a shadow.
///   - `tools/pty_smoke.py` drives the real binary in a real pty, which sees
///     the truth about vaxis, but it is timing-dependent, it needs a key, and
///     it can only look at ONE moment of a turn.
///
/// This is the third thing: deterministic, no TTY, no network, no key, and it
/// renders the REAL `drawFn` on the REAL `Model` with real content. It is what
/// a design decision gets judged against, and it is the same content the tests
/// assert on, so a change that looks wrong here is wrong in the test too.
///
/// It lives in `src/` and not `src/bin/` for the reason `check_probe.zig` and
/// `roster_probe.zig` do: a module rooted in `src/bin/` cannot import files
/// above it, and this needs `tui.zig`.
///
/// Usage: `zig build ui-frame -Drun-args="[scene] [width] [height]"`
/// Scenes: welcome · turn · tools · toolclick · toolread · compact · listening · watch · queue · pill · pillview · pillcopy · pillfind · select · dragsel · complete · search · tview · statusline · dashboard · errors · batch · stream · bash · diff ·
///         review · find · board · ask · perm ·
///         palette · picker · config · plan · long · all
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

pub const tui = @import("tui.zig");
pub const commands = @import("commands.zig");
const configmenu = @import("lib/configmenu.zig");
const fileview = @import("lib/fileview.zig");
const sleepz = @import("lib/sleep.zig");
const plan_mod = @import("lib/plan.zig");
pub const palette = @import("palette.zig");

const Scene = struct {
    name: []const u8,
    fill: *const fn (m: *tui.Model) void,
    /// What happens AFTER the first draw, when the layout exists.
    ///
    /// The first draw is what makes the SCROLL possible: the heights are
    /// estimates until the paragraphs are parsed, and without a layout there
    /// is nothing to scroll and `scrollBy` does nothing at all. A scene that
    /// wants to show the reader halfway up the conversation needs the frame
    /// that made the conversation measurable.
    after: ?*const fn (m: *tui.Model) void = null,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.next();
    var scene_name: []const u8 = "all";
    var w: u16 = 100;
    var h: u16 = 34;
    var positional: usize = 0;
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--flat")) {
            flat = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--layout")) {
            layout_dump = true;
            continue;
        }
        switch (positional) {
            0 => scene_name = a,
            1 => w = std.fmt.parseInt(u16, a, 10) catch w,
            2 => h = std.fmt.parseInt(u16, a, 10) catch h,
            else => {},
        }
        positional += 1;
    }

    var out_buf: [1 << 16]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &out_buf);
    const wtr = &fw.interface;

    const scenes = [_]Scene{
        .{ .name = "welcome", .fill = sceneWelcome },
        .{ .name = "turn", .fill = sceneTurn },
        .{ .name = "reasoning", .fill = sceneReasoning },
        .{ .name = "tools", .fill = sceneTools },
        .{ .name = "toolclick", .fill = sceneToolClick, .after = sceneToolClickAfter },
        .{ .name = "toolread", .fill = sceneToolRead, .after = sceneToolClickAfter },
        .{ .name = "compact", .fill = sceneCompact },
        .{ .name = "ops", .fill = sceneOps },
        .{ .name = "listening", .fill = sceneListening },
        .{ .name = "watch", .fill = sceneListeningView },
        .{ .name = "queue", .fill = sceneQueue },
        .{ .name = "pill", .fill = scenePill },
        .{ .name = "pillview", .fill = scenePillView },
        .{ .name = "pillcopy", .fill = scenePillCopy },
        .{ .name = "pillfind", .fill = scenePillFind },
        .{ .name = "select", .fill = sceneSelect },
        .{ .name = "complete", .fill = sceneComplete },
        .{ .name = "search", .fill = sceneSearch, .after = sceneSearchAfter },
        .{ .name = "tview", .fill = sceneTranscriptView },
        .{ .name = "dragsel", .fill = sceneDragSel },
        .{ .name = "statusline", .fill = sceneStatusline },
        .{ .name = "dashboard", .fill = sceneDashboard },
        .{ .name = "integrations", .fill = sceneIntegrations },
        .{ .name = "summary", .fill = sceneSummary },
        .{ .name = "composer", .fill = sceneComposer },
        .{ .name = "hello", .fill = sceneHello },
        .{ .name = "errors", .fill = sceneErrors },
        .{ .name = "batch", .fill = sceneBatch },
        .{ .name = "readgroup", .fill = sceneReadGroup },
        .{ .name = "stream", .fill = sceneStream },
        .{ .name = "running", .fill = sceneRunning },
        .{ .name = "bash", .fill = sceneBash },
        .{ .name = "diff", .fill = sceneDiff },
        .{ .name = "diffviewer", .fill = sceneDiffViewer },
        .{ .name = "diffviewer-split", .fill = sceneDiffViewerSplit },
        .{ .name = "review", .fill = sceneReview },
        .{ .name = "find", .fill = sceneFind },
        .{ .name = "board", .fill = sceneBoard },
        .{ .name = "bigwrite", .fill = sceneBigWrite },
        .{ .name = "ask", .fill = sceneAsk },
        .{ .name = "perm", .fill = scenePerm },
        .{ .name = "palette", .fill = scenePalette },
        .{ .name = "picker", .fill = scenePicker },
        .{ .name = "models", .fill = sceneModels },
        .{ .name = "config", .fill = sceneConfig },
        .{ .name = "config-style", .fill = sceneConfigStyle },
        .{ .name = "config-agents", .fill = sceneConfigAgents },
        .{ .name = "plan", .fill = scenePlan },
        .{ .name = "long", .fill = sceneLong },
        .{ .name = "scroll", .fill = sceneScroll, .after = sceneScrollAfter },
    };

    const all = std.mem.eql(u8, scene_name, "all");
    var ran: usize = 0;
    for (scenes) |sc| {
        if (!all and !std.mem.eql(u8, scene_name, sc.name)) continue;
        ran += 1;
        try render(wtr, gpa, io, sc, w, h);
    }
    if (ran == 0) {
        try wtr.print("no scene named '{s}'. Try: ", .{scene_name});
        for (scenes) |sc| try wtr.print("{s} ", .{sc.name});
        try wtr.print("all\n", .{});
        try wtr.flush();
        return;
    }
    try wtr.flush();
}

// ── the printer ────────────────────────────────────────────────

fn render(wtr: *std.Io.Writer, gpa: std.mem.Allocator, io: std.Io, sc: Scene, width: u16, height: u16) !void {
    var m = tui.Model.init(gpa);
    defer m.deinit();
    // `attachIo` first: without it `io_ready` is false and every elapsed clock
    // on screen reads 0. The `running` scene exists precisely to see that
    // number move, and a scene that rendered it as 0.0s proved nothing about
    // whether the clock advances.
    m.attachIo(io);
    // The model name the footer shows. Without it the footer's right half is
    // EMPTY, and a scene that renders the design without the half that carries
    // the session's numbers is a scene of a different design.
    tui.setStatusModel(&m, "kimi-k2.6");
    sc.fill(&m);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The FIRST draw is what makes the scene measurable: the heights are
    // estimates until the paragraphs are parsed. A scene that scrolls needs
    // it, and a scene that does not is unaffected by it.
    _ = try tui.drawTest(&m, arena, width, height);
    if (sc.after) |after| after(&m);

    const s = try tui.drawTest(&m, arena, width, height);

    if (layout_dump) try dumpLayout(wtr, &m);

    try wtr.print("\x1b[1m┌─ scene: {s}  ({d}×{d})", .{ sc.name, width, height });
    var pad: usize = sc.name.len + 10;
    while (pad < @as(usize, width)) : (pad += 1) try wtr.writeAll("─");
    try wtr.print("┐\x1b[0m\n", .{});

    var row: u16 = 0;
    while (row < height) : (row += 1) {
        try wtr.print("\x1b[1m│\x1b[0m", .{});
        var col: u16 = 0;
        var last: vaxis.Style = .{};
        var painted = false;
        while (col < width) {
            const cell = s.readCell(col, row);
            const g = cell.char.grapheme;
            const w = cell.char.width;
            if (g.len == 0) {
                col += 1;
                continue;
            }
            if (!painted or !std.meta.eql(last, cell.style)) {
                try wtr.writeAll(sgr(cell.style));
                last = cell.style;
                painted = true;
            }
            try wtr.writeAll(g);
            col += @max(1, w);
        }
        try wtr.writeAll("\x1b[0m\x1b[1m│\x1b[0m\n");
    }
    try wtr.print("\x1b[1m└", .{});
    var pad2: usize = sc.name.len + 10;
    while (pad2 < @as(usize, width)) : (pad2 += 1) try wtr.writeAll("─");
    try wtr.print("┘\x1b[0m\n\n", .{});
}

/// The SGR sequence for a style, with truecolor when the terminal has it.
///
/// `--flat` drops every escape and prints the plain text instead: the scenes
/// are then diffable and greppable, which is what a test or a code review
/// wants.
///
/// The `.default` cases are NOT decoration. `Color` is a union, so reading
/// `.rgb` off a `.default` is a jump into a payload that is not there — the
/// first version of this printed `38;2;0;0;0` for every unstyled cell, which
/// paints BLACK on a black terminal: a frame that looked like it was mostly
/// empty.
fn sgr(st: vaxis.Style) []const u8 {
    if (flat) return "";
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    const add = struct {
        fn f(b: []u8, at: usize, comptime fmt: []const u8, args: anytype) usize {
            return at + (std.mem.print(b[at..], fmt, args) catch return at).len;
        }
    }.f;
    n = add(&buf, n, "\x1b[0", .{});
    if (st.bold) n = add(&buf, n, ";1", .{});
    if (st.italic) n = add(&buf, n, ";3", .{});
    if (st.ul_style != .off) n = add(&buf, n, ";4", .{});
    if (st.dim) n = add(&buf, n, ";2", .{});
    switch (st.fg) {
        .default => {},
        .rgb => |c| n = add(&buf, n, ";38;2;{d};{d};{d}", .{ c[0], c[1], c[2] }),
        else => |i| n = add(&buf, n, ";38;5;{d}", .{i.index}),
    }
    switch (st.bg) {
        .default => {},
        .rgb => |c| n = add(&buf, n, ";48;2;{d};{d};{d}", .{ c[0], c[1], c[2] }),
        else => |i| n = add(&buf, n, ";48;5;{d}", .{i.index}),
    }
    n = add(&buf, n, "m", .{});
    return buf[0..n];
}

var flat: bool = false;
var layout_dump: bool = false;

/// Prints the layout numbers the frame was painted with.
///
/// A rendering bug is almost never a bug in the painting: it is a disagreement
/// between what the layout decided and what the painter believes, and neither
/// of them is visible from the pixels. This is how the disagreement is seen.
fn dumpLayout(wtr: *std.Io.Writer, m: *tui.Model) !void {
    try wtr.print(
        "\x1b[2m  layout: hist_rows={d} first={d} last={d} max_offset={d} cache_lo={d} live_h={d} paras={d} cache={d}\n",
        .{
            m.hist_rows, m.first_visible, m.max_offset,      m.max_offset,
            m.cache_lo,  m.live_h,        m.paras.items.len, m.seg_cache.items.len,
        },
    );
    for (m.seg_cache.items, 0..) |c, i| {
        // `cells` can be EMPTY: a separator row is a `PLine` with no cells.
        const head: []const u8 = if (c.lines.len > 0 and c.lines[0].cells.len > 0)
            c.lines[0].cells[0].text
        else
            "";
        try wtr.print(
            "\x1b[2m    cache[{d}] para={d} h={d} first={s}\x1b[0m\n",
            .{ i, c.para_idx, c.height, head },
        );
    }
    try wtr.print("\x1b[2m  paras:\x1b[0m", .{});
    for (m.paras.items, 0..) |p, i| {
        const t = if (p.text.len > 26) p.text[0..26] else p.text;
        try wtr.print("\x1b[2m {d}:{s}({d}) {s}\x1b[0m", .{ i, @tagName(p.kind), p.known_lines, t });
    }
    try wtr.print("\n", .{});
}

// ── scenes ─────────────────────────────────────────────────────
//
// They use the SAME public API the agent uses (`pushToolStart`,
// `pushToolDone`, `streamStart`, `requestAsk`…), not the internals. A scene
// that reached into `paras` directly would render a frame the app can never
// produce, and it would keep rendering fine after the real path broke.

fn sceneWelcome(m: *tui.Model) void {
    m.pushHeader(.idle);
}

fn sceneTurn(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "rewrite the theme and tell me what contrasts badly");
    m.pushToolStart("Read", "src/lib/theme.zig");
    m.toolRunEnd();
    m.pushToolDone("Read", "Read 60 lines", 3, "src/lib/theme.zig\n  60 lines\n", null);
    m.streamStart();
    m.streamDelta("The real problem: `brand_faint` is at 1.9:1 and you use it ");
    m.streamDelta("for text, not only for hairlines.\n\n");
    m.streamDelta("- Change the ramp to four levels.\n");
    m.streamDelta("- Each color gets its own contrast test.\n");
    m.streamDelta("\nThis is the only change needed:\n\n");
    m.streamDelta("```zig\npub const ink = fg(0xf2f2f2); // 18:1\npub const line = fg(0x2e2e2e); // 1.6:1\n```\n");
    m.streamEnd();
}

fn sceneReasoning(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "check the compaction boundary and tell me what breaks");
    m.pushReasoning(
        \\The boundary marker is written by trimToBoundary but resumed sessions
        \\read compact_summary from the sidecar. If the summary is stale, the
        \\next request replays turns that were already summarised, so the real
        \\risk is double billing rather than a wrong answer.
        \\
        \\I should check the sidecar fallback before changing the writer.
        \\
    );
    m.streamStart();
    m.streamDelta("The fallback is honest: a stale sidecar is reported, not trusted.\n");
    m.streamEnd();
}

/// The operation strip STORY: a provider, subagents running, a background
/// job alive and a queue behind it — all at once, in the footer row. The
/// point of the scene is that the user never has to guess which of these
/// is happening; the row says all of them.
fn sceneOps(m: *tui.Model) void {
    m.pushKind(.user, "fix the parser and run the suite");
    m.pushToolStart("Grep", "src/lib/filerange.zig");
    m.toolRunEnd();
    m.pushToolDone("Grep", "3 matches", 42, "3 matches", null);
    m.pushToolStart("Bash", "zig build test --summary all");
    m.streamStart();
    m.busy = true;
    _ = m.enqueueTurn(.{ .text = m.allocator.dupe(u8, "then update the docs") catch return });
    m.task_batch_total = 3;
    m.task_batch_completed = 1;
    m.task_batch_running = 2;
    const now_ns = std.Io.Timestamp.now(m.io, .real).nanoseconds;
    m.bg.slots[0] = .{ .state = .running, .id = 7, .cmd_len = 14, .started_ns = now_ns - 42 * std.time.ns_per_s };
    @memcpy(m.bg.slots[0].cmd_buf[0..14], "zig build test");
    sleepz.nap(60);
}

fn sceneRunning(m: *tui.Model) void {
    // A tool that is STILL RUNNING: no `toolRunEnd`, no `streamEnd`, so the draw
    // takes the live-paragraph branch and the strip's clock path. This is the
    // state the user was reporting as indistinguishable from a freeze.
    m.pushHeader(.idle);
    m.pushKind(.user, "run the tests");
    m.pushToolStart("Bash", "zig build test --summary all && ls -la src/lib");
    // Hold it open long enough for the clock to read something. `sleepMs` is
    // the bare `nanosleep`: going through the shared `Io` from here would take
    // its event loop with it, and a design harness that hangs is worse than no
    // design harness.
    sleepz.nap(1200);
}

fn sceneTools(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "read the three files and check the tests");
    m.pushToolStart("Grep", "brand_faint");
    m.toolRunEnd();
    m.pushToolDone("Grep", "Grep  14 matches", 9, "x", null);
    m.pushToolStart("Read", "src/tui.zig");
    m.toolRunEnd();
    m.pushToolDone("Read", "Read 10407 lines", 12, "x", null);
    m.pushError("grep: brand_faint: matched 14 lines in 3 files");
}

fn sceneBash(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "run the tests");
    m.pushToolStart("Bash", "zig build test --summary all");
    m.toolRunEnd();
    m.pushToolDone(
        "Bash",
        "Bash",
        12400,
        "Compiling 62 files...\n" ++
            "build.zig:1:19: warning: unused variable\n" ++
            "run test 854 pass, 1 skip, 4 fail (859 total)\n",
        null,
    );
}

fn sceneDiffViewer(m: *tui.Model) void {
    _ = m.pushDiffLang(
        "const a = 1;\nconst b = 2;\nconst c = 3;\n",
        "const a = 1;\nconst b = 22;\nconst c = 3;\n",
        "zig",
        "src/a.zig",
    );
    m.recordFileIntel("src/a.zig", 0, 1, 1, false, .modified);
    _ = m.openDiffViewer();
}

fn sceneDiffViewerSplit(m: *tui.Model) void {
    sceneDiffViewer(m);
    m.diff_side_by_side = true;
}

fn sceneDiff(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "fix the contrast");
    const before =
        \\pub const brand_faint: Style = .{ .fg = .{ .rgb = .{ 0x3b, 0x42, 0x61 } } };
        \\pub const rule: Style = brand_faint;
        \\pub const hint: Style = .{ .fg = .{ .index = 8 } };
        \\
    ;
    const after =
        \\pub const ink: Style = .{ .fg = .{ .rgb = .{ 0xf2, 0xf2, 0xf2 } } };
        \\pub const ink_line: Style = .{ .fg = .{ .rgb = .{ 0x2e, 0x2e, 0x2e } } };
        \\pub const hint: Style = .{ .fg = .{ .rgb = .{ 0x7a, 0x7a, 0x7a } } };
        \\pub const contrastOk: bool = contrast(ink, ink_line) >= 4.5;
        \\
    ;
    m.pushToolStart("Edit", "src/lib/theme.zig");
    m.toolRunEnd();
    _ = m.pushDiffLang(before, after, "zig", "");
    m.pushToolDone("Edit", "Edit  src/lib/theme.zig", 7, "x", null);
    m.pushInfoFmt("{d} tool results elided", .{3});
}

/// The default Claude-Code-like transcript: a compact two-line timeline per
/// tool, real durations, heavy diffs folded away, and the answer on top.
fn sceneCompact(m: *tui.Model) void {
    m.quiet_output = true;
    m.tool_lines_visible = true;
    m.pushHeader(.idle);
    m.pushKind(.user, "run the tests and tell me what changed");
    m.pushToolStart("Bash", "zig build test");
    m.toolRunEnd();
    m.pushToolDone("Bash", "exit 0 · stdout 3 lines", 12400, "full output", true);
    m.pushToolStart("Read", "src/lib/mentions.zig");
    m.toolRunEnd();
    m.pushToolDone("Read", "Read 104 lines", 9, "1|const std\n2|fn main()", null);
    m.pushKindEx(.diff, "@@ -1 +1 @@\n-old\n+new", true);
    m.streamStart();
    m.streamDelta("All 2244 tests pass. The only change is the range mention in `mentions.zig`.\n");
    m.streamEnd();
}

/// The integrations board: every connection zode can make, on one screen.
/// The composer mid-work: a turn running (busy placeholder becomes queue
/// mode), a parked draft announced on the rule, and shell mode recoloring
/// the accent bar. One frame, three composer states that used to be
/// indistinguishable.
fn sceneComposer(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "fix the parser and run the tests");
    m.pushToolStart("Bash", "zig build test --summary all");
    m.streamStart();
    m.busy = true;
    m.ed.insert("then update the docs") catch {};
    _ = m.stashDraft();
    m.ed.insert("!zig build test") catch {};
    sleepz.nap(30);
}

/// A finished task: the user's rail, two tool pairs, the model's answer,
/// and the closing card every harness owes at the end of a task.
/// The greeting from the bug report: a one-word user message, the model's
/// durable answer via send_user_message (assistant paragraph only, no ack
/// line), and the user's next one-word message — each in its own role rail.
fn sceneHello(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "hola");
    m.pushKind(.assistant, "¡Hola! Soy zode, tu agente de programación en la terminal.\n\nPuedo corregir errores, añadir funcionalidades, refactorizar código, explicar un proyecto o ejecutar tests — y mientras trabajo te explico el porqué de cada decisión.\n\n¿En qué proyecto quieres que trabajemos?");
    m.pushKind(.user, "done!");
}

fn sceneSummary(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "fix the parser and run the tests");
    m.pushToolStart("Read", "src/lib/filerange.zig");
    m.toolRunEnd();
    m.pushToolDone("Read", "Read 142 lines", 9, "src/lib/filerange.zig\n  142 lines\n", true);
    m.pushToolStart("Edit", "src/lib/filerange.zig");
    m.toolRunEnd();
    _ = m.pushDiffLang(
        "const r = parse(\"40-120\");\n",
        "const r = parseRange(\"40-120\").?;\n",
        "zig",
        "src/lib/filerange.zig",
    );
    m.pushToolDone("Edit", "applied", 31, "x", true);
    m.streamStart();
    m.streamDelta("Fixed: the range parser now honours the 1-based contract, and both callers compile against it.\n");
    m.streamEnd();
    m.pushInfo("Done \u{b7} 48.2s \u{b7} 12 tools \u{b7} 84k tok (51% cached)\nFiles: src/lib/filerange.zig (+12 \u{2212}4) \u{b7} /file board\nEvidence: tested");
}

fn sceneIntegrations(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "show me everything zode can connect to");
    commands.cmdIntegrations(m, null);
}

/// A task the agent decided to wait for: the footer says how many watches are
/// armed, and the completion toast will name the one that just finished.
fn sceneListening(m: *tui.Model) void {
    m.quiet_output = true;
    m.tool_lines_visible = true;
    m.pushHeader(.idle);
    m.pushKind(.user, "run the tests and keep going when they finish");
    m.pushToolStart("Bash", "zig build test");
    m.pushToolDone("Bash", "exit 0 · 2244 tests", 12400, "still running", true);
    m.listening.add(m.allocator, .background, 7, "full test suite", 0) catch {};
    m.pushToolStart("listen", "id 7");
    m.pushToolDone("listen", "Listening to 1 task · full test suite", 0, "watching", true);
    m.streamStart();
    m.streamDelta("I will keep reviewing the diff while the suite runs.\n");
    m.streamEnd();
}

/// The full-surface listening view: one row per watch, with its id, label and
/// age. A reading surface only — no watch is changed by being displayed.
fn sceneListeningView(m: *tui.Model) void {
    m.listening.add(m.allocator, .background, 7, "full test suite", 0) catch {};
    m.listening.add(m.allocator, .subagent, 3, "reviewer", 0) catch {};
    m.listening.add(m.allocator, .background, 8, "npm install", 0) catch {};
    commands.cmdListening(m, "view");
}

/// The queue editor: prompts waiting behind the running turn, editable,
/// droppable and reorderable before they run.
fn sceneQueue(m: *tui.Model) void {
    m.pushKind(.user, "refactor the parser and run the suite");
    m.busy = true;
    _ = m.enqueueTurn(.{ .text = m.allocator.dupe(u8, "fix the two failing tests in editor.zig") catch return });
    _ = m.enqueueTurn(.{
        .text = m.allocator.dupe(u8, "/pipeline review the diff for unchecked errors") catch return,
        .mode = .pipeline,
    });
    _ = m.enqueueTurn(.{ .text = m.allocator.dupe(u8, "update AGENTS.md with the new Ctrl+Q shortcut") catch return });
    _ = m.openQueueView();
}

/// A large paste collapsed into a pill: the composer stays readable while the
/// bytes are kept for the submit.
fn scenePill(m: *tui.Model) void {
    m.pushKind(.user, "here is the failing log");
    var log: [2600]u8 = undefined;
    for (&log, 0..) |*c, i| c.* = if (i % 65 == 64) '\n' else 'x';
    tui.insertIntoInput(m, &log);
    m.ed.insert(" what broke?") catch {};
}

/// The read-only pill viewer: a paste too big to expand in place, still
/// readable line by line.
fn scenePillView(m: *tui.Model) void {
    var log: [2600]u8 = undefined;
    for (&log, 0..) |*c, i| c.* = if (i % 65 == 64) '\n' else 'x';
    tui.insertIntoInput(m, &log);
    _ = m.openPillView(0);
}

/// The pill viewer right after `y`: the header confirms the copy, which is
/// otherwise invisible (OSC 52).
fn scenePillCopy(m: *tui.Model) void {
    var log: [2600]u8 = undefined;
    for (&log, 0..) |*c, i| c.* = if (i % 65 == 64) '\n' else 'x';
    tui.insertIntoInput(m, &log);
    _ = m.openPillView(0);
    m.pill_view_copied = true;
}

/// Finding inside a pill body: the hint carries the query and the match count,
/// matching lines carry the search background.
fn scenePillFind(m: *tui.Model) void {
    var log: [2600]u8 = undefined;
    for (&log, 0..) |*c, i| c.* = if (i % 65 == 64) '\n' else 'x';
    tui.insertIntoInput(m, &log);
    _ = m.openPillView(0);
    _ = m.pillViewSearchSet("xxx");
}

/// The user's own footer line: the right group is the expanded template.
fn sceneStatusline(m: *tui.Model) void {
    m.pushKind(.user, "make the footer mine");
    m.pushKind(.assistant, "Done: the right side is the template now.");
    m.setStatusline("{model} \u{00b7} {mode} \u{00b7} {queue}q \u{00b7} {view}");
}

fn noopPick(_: *tui.Model, _: u32, _: usize) void {}

/// The generic modal picker (the one `/session`, `/copy` and the rest use),
/// with synthetic rows so the layout is what is being judged.
fn scenePicker(m: *tui.Model) void {
    const gpa = m.allocator;
    const items = gpa.alloc(tui.PickerItem, 3) catch return;
    items[0] = .{
        .label = gpa.dupe(u8, "zode-9rws598v  (current)") catch "",
        .desc = gpa.dupe(u8, "now · 42 KB · #tui · composer selection and pills") catch "",
    };
    items[1] = .{
        .label = gpa.dupe(u8, "zode-e20k598v") catch "",
        .desc = gpa.dupe(u8, "2h ago · 1.2 MB · #mcp · transport ownership refactor") catch "",
    };
    items[2] = .{
        .label = gpa.dupe(u8, "zode-38p1cd8v") catch "",
        .desc = gpa.dupe(u8, "3d ago · 180 KB · #docs · workspace layout") catch "",
    };
    m.openPickerIdx(0x1234, "Resume (3 sessions)", items, noopPick, null);
}

/// The command center: every structured state on one screen.
fn sceneDashboard(m: *tui.Model) void {
    m.pushKind(.user, "where is everything?");
    m.pushKind(.assistant, "One screen: here.");
    var items: [plan_mod.max_items]plan_mod.Item = undefined;
    const texts = [_][]const u8{ "read the state", "draw the cards", "ship it" };
    for (0..3) |i| {
        var it = plan_mod.Item{ .status = if (i == 0) .done else if (i == 1) .in_progress else .pending };
        @memcpy(it.text[0..texts[i].len], texts[i]);
        it.len = @intCast(texts[i].len);
        items[i] = it;
    }
    _ = m.applyPlan(&items, 3);
    _ = m.enqueueTurn(.{ .text = m.allocator.dupe(u8, "run the suite after this") catch return });
    m.openDashboard();
}

/// The autocomplete popup over the composer, as `/mo` types it.
fn sceneComplete(m: *tui.Model) void {
    m.pushKind(.user, "pick a command");
    m.ed.insert("/mo") catch {};
    tui.syncAutocomplete(m);
}

/// The transcript search bar with a live query and matches.
fn sceneSearch(m: *tui.Model) void {
    m.pushKind(.user, "why did the parser fail?");
    m.pushKind(.assistant, "Because the range was empty.\nThe parser keeps the endpoints 1-based.");
    m.pushKind(.assistant, "The parser again: a second mention.");
    m.openTranscriptSearch();
    const q = "parser";
    @memcpy(m.search_query_buf[0..q.len], q);
    m.search_query_len = q.len;
    m.runTranscriptSearch();
}

/// The paragraphs exist only after the first draw, so the search (which reads
/// their heights) runs then.
fn sceneSearchAfter(m: *tui.Model) void {
    m.runTranscriptSearch();
}

/// The full-transcript view (Ctrl+O): the dialog over the history.
fn sceneTranscriptView(m: *tui.Model) void {
    m.pushKind(.user, "first question");
    m.pushKind(.assistant, "first answer\nwith two lines");
    m.pushKind(.user, "second question");
    m.pushKind(.assistant, "second answer");
    m.toggleTranscriptView();
}

/// A range selected in the composer: the next key replaces it.
fn sceneSelect(m: *tui.Model) void {
    m.ed.insert("the quick brown fox") catch {};
    m.ed.moveToStart();
    for (0..9) |_| m.ed.moveRightExtend();
}

/// The same painted range a mouse drag produces: the handler extends with
/// `moveTo(pos, true)` from the press anchor, which is all this sets up.
fn sceneDragSel(m: *tui.Model) void {
    m.ed.insert("drag from here to there") catch {};
    m.ed.setCursor(10);
    m.ed.moveTo(16, true);
}

/// The expanded state a CLICK on a tool result produces: the full output is
/// back in the paragraph, no chord to learn.
fn sceneToolClick(m: *tui.Model) void {
    m.pushToolStart("Bash", "zig build test");
    m.pushToolDone("Bash", "exit 0 \u{00b7} 3 lines", 12, "line one\nline two\nline three", true);
}

/// The toggle runs AFTER the first draw: the result is still pending during
/// `fill`, and only the draw turns it into a paragraph the toggle can reach.
fn sceneToolClickAfter(m: *tui.Model) void {
    _ = m.toggleLastTool();
}

/// An expanded file read: the language comes from the path, so the result
/// renders through the code-block path with its chip and highlighting.
fn sceneToolRead(m: *tui.Model) void {
    m.pushToolStart("read", "src/theme.zig");
    m.pushToolDone("read", "Read 4 lines", 3,
        \\pub const ink = fg(0xf2f2f2);
        \\pub const line = fg(0x2e2e2e);
        \\pub fn contrast() f32 {
        \\    return 18.0;
        \\}
    , true);
}

/// Errors must be the most visible thing in the transcript: a failed tool and
/// a harness error use different wording but the same unambiguous `✗` rail.
fn sceneErrors(m: *tui.Model) void {
    m.quiet_output = true;
    m.tool_lines_visible = true;
    m.pushHeader(.idle);
    m.pushKind(.user, "try the request again");
    m.pushToolStart("Bash", "curl -sS https://opencode.ai/inference/v1/models");
    m.toolRunEnd();
    m.pushToolDone("Bash", "exit 1 · stderr 1 line", 840, "error: 401 Unauthorized", false);
    m.pushError("Provider key rejected (401). Check ZODE_API_KEY and retry.");
    m.pushNotifTone("Provider key rejected · check ZODE_API_KEY", .err);
    m.streamStart();
    m.streamDelta("The key was rejected; the request never reached the model.\n");
    m.streamEnd();
}

/// A parallel wave: every call gets its own header and result line, in the
/// order the model issued them, with the real per-call duration.
/// Four serial reads in a row: the transcript collapses them to one group
/// header line (members expand with Ctrl+R / click on the header).
fn sceneReadGroup(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "audit the parser entry points");
    const calls = [_][2][]const u8{
        .{ "read", "src/lib/markdown.zig" },
        .{ "grep", "parseBase" },
        .{ "read", "src/lib/filerange.zig" },
        .{ "glob", "src/lib/*.zig" },
    };
    const sums = [_][]const u8{ "Read 2400 lines", "12 matches", "Read _peak 140 lines", "38 files" };
    for (calls, 0..) |c, i| {
        m.pushToolStart(c[0], c[1]);
        m.pushToolDone(c[0], sums[i], @intCast(3 + i * 7), "body", true);
    }
    m.streamStart();
    m.streamDelta("Entry points mapped; the parser is the only writer.\n");
    m.streamEnd();
}

fn sceneBatch(m: *tui.Model) void {
    m.quiet_output = true;
    m.tool_lines_visible = true;
    m.pushHeader(.idle);
    m.pushKind(.user, "check the three modules for range handling");
    const calls = [_][2][]const u8{
        .{ "Grep", "src/lib/filerange.zig" },
        .{ "Read", "src/lib/mentions.zig" },
        .{ "Grep", "src/lib/fileview.zig" },
    };
    m.pushKindEx(.tool_run, "*3 tools in parallel*", false);
    m.pushToolStart("Grep", calls[0][1]);
    m.pushToolDone("Grep", "3 matches", 42, "3 matches", null);
    m.pushToolStart("Read", calls[1][1]);
    m.pushToolDone("Read", "Read 104 lines", 9, "1|const std\n2|fn main()", null);
    m.pushToolStart("Grep", calls[2][1]);
    m.pushToolDone("Grep", "7 matches", 56, "7 matches", null);
    m.streamStart();
    m.streamDelta("Range handling lives in `filerange.zig`; the other two consume it.\n");
    m.streamEnd();
}

/// A half-written answer, including a fenced block, is rendered live — not
/// dumped as raw markdown while the stream is still open.
fn sceneStream(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "explain the range parser");
    m.streamStart();
    m.streamDelta("The parser keeps the endpoints 1-based:\n\n```zig\nconst r = parse(\"40-120\").?;\n");
    // No streamEnd: the draw takes the live-paragraph branch on purpose.
}

/// The full-surface code review view: gutter, syntax colours, a real change
/// marker and a Vim-style line selection staged for the prompt.
fn sceneReview(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "review the parser and explain lines 4-8");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(m.allocator);
    for (1..26) |n| {
        if (n == 4) body.appendSlice(m.allocator, "fn parseRange(text: []const u8) ?Range {\n") catch {} else
            body.print(m.allocator, "const line_{d}: usize = {d}; // sample code\n", .{ n, n * 3 }) catch {};
    }
    m.file_ed.load(body.items) catch {};
    m.file_ed_path = m.allocator.dupe(u8, "src/lib/filerange.zig") catch null;
    m.file_ed_baseline = m.allocator.dupe(u8, body.items) catch null;
    m.file_ed_active = true;
    m.file_ed_visual = true;
    m.file_ed_anchor = fileview.offsetOfLine(body.items, 4);
    const last_start = fileview.offsetOfLine(body.items, 8);
    m.file_ed.cursor = fileview.lineEnd(body.items, last_start);
    m.file_ed_sel = .{ .first = 4, .last = 8 };
    m.file_ed_added = 2;
    m.file_ed_removed = 1;
    m.fileEditorSetNotice("Selection L4-8 · Ctrl+Enter adds it to the prompt");
}

/// In-file search inside the review editor: the caret sits on the first hit
/// and every occurrence is highlighted from the same byte offsets.
fn sceneFind(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "find the range parser call");
    const body =
        \\const a = parse("40-120") orelse return;
        \\const b = otherCall();
        \\const c = parse("1-5") orelse return;
        \\
    ;
    m.file_ed.load(body) catch {};
    m.file_ed_path = m.allocator.dupe(u8, "src/lib/filerange.zig") catch null;
    m.file_ed_active = true;
    @memcpy(m.file_ed_search_buf[0..6], "parse(");
    m.file_ed_search_len = 6;
    m.fileEditorApplySearch();
}

/// The file-intelligence board: one card per touched file, with real stats.
fn sceneBoard(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "show me the files the agent touched");
    m.recordFileIntel("src/tui.zig", null, 148, 32, false, .modified);
    m.recordFileIntel("src/lib/mentions.zig", null, 61, 9, false, .modified);
    m.recordFileIntel("src/lib/filerange.zig", null, 95, 0, true, .created);
    m.recordFileIntel("docs/commands.md", null, 22, 3, false, .modified);
    _ = m.openFileBoard();
}

/// A `write` of a 600-line file: the diff does not fit, so it collapses into
/// a preview.
///
/// The scene exists because the composition of the collapsed diff is a
/// question no unit test answers: the preview is twelve rows, the summary is
/// above them, and the way to expand it is below them. A scene that shows a
/// hundred rows of diff proves nothing about how a big change reads.
fn sceneBigWrite(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "write the task list module");
    m.pushToolStart("Write", "src/lib/taskstore.zig");
    m.toolRunEnd();

    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(std.heap.page_allocator);
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(std.heap.page_allocator);
    var i: usize = 0;
    while (i < 600) : (i += 1) {
        const line = std.fmt.allocPrint(
            std.heap.page_allocator,
            "pub fn task_{d}(m: *Model) void {{ m.note(\"line {d}\"); }}\n",
            .{ i, i },
        ) catch break;
        defer std.heap.page_allocator.free(line);
        if (i % 7 == 3) {
            // Every seventh line CHANGED, and it is a small change: the word
            // diff has something to point at, and the diff is long enough to
            // collapse into a preview.
            const changed = std.fmt.allocPrint(
                std.heap.page_allocator,
                "pub fn task_{d}(m: *Model) void {{ m.note(\"LINE {d}\"); }}\n",
                .{ i, i },
            ) catch break;
            defer std.heap.page_allocator.free(changed);
            before.appendSlice(std.heap.page_allocator, line) catch break;
            after.appendSlice(std.heap.page_allocator, changed) catch break;
            continue;
        }
        before.appendSlice(std.heap.page_allocator, line) catch break;
        after.appendSlice(std.heap.page_allocator, line) catch break;
    }
    _ = m.pushDiffLang(before.items, after.items, "zig", "");
    m.pushToolDone("Write", "Write  src/lib/taskstore.zig (600 lines)", 31, "x", null);
}

fn sceneAsk(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "install the dependencies");
    m.streamStart();
    m.streamDelta("I need your decision before continuing.\n");
    m.streamEnd();
    // Set ask state directly (like scenePerm) to avoid blocking on waitAskAnswer
    // Inline freeAskStringsLocked:
    if (m.ask_question) |q| m.allocator.free(q);
    if (m.ask_header) |h| m.allocator.free(h);
    for (m.ask_options.items) |o| m.allocator.free(o);
    m.ask_options.clearRetainingCapacity();
    m.ask_question = null;
    m.ask_header = null;
    const q = "Should I run the tests with your API key, or use a build that needs none?";
    const h = "zode needs your decision";
    m.ask_question = m.allocator.dupe(u8, q) catch null;
    m.ask_header = m.allocator.dupe(u8, h) catch null;
    // The dialog always appends its own free-text option; adding one here
    // showed the same choice twice.
    const opts = [_][]const u8{
        "Run the tests with the key from the environment",
        "Only the build, without a key",
        "Both in parallel",
    };
    for (opts) |o| {
        m.ask_options.append(m.allocator, m.allocator.dupe(u8, o) catch "") catch {};
    }
    m.ask_answer = null;
    m.ask_typing = false;
    m.ask_active = true;
    m.ask_started_ns = 0;
    m.ask_sel = 0;
    m.requestRedraw();
    m.dirty = true;
}

fn scenePerm(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "install the dependencies");
    m.pushToolStart("Bash", "npm install");
    // In the app the dialog is answered from a second thread; here the same
    // state is set directly, which is exactly what `permView` reads. The
    // `perm_active` flag is required: without it the draw skips the modal and
    // the scene silently exercised only the tool timeline.
    @memcpy(m.perm_tool[0..4], "Bash");
    m.perm_tool_len = 4;
    const detail = "npm install --no-audit --no-fund";
    @memcpy(m.perm_detail[0..detail.len], detail);
    m.perm_detail_len = detail.len;
    const rule = "project .zode/permissions.json";
    @memcpy(m.perm_rule[0..rule.len], rule);
    m.perm_rule_len = rule.len;
    m.perm_answer = .none;
    m.perm_active = true;
}

fn scenePalette(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "/mo");
    m.openPaletteWith(.commands, paletteItems(), paletteGroups());
}

/// The interactive `/config` modal: a Claude-Code-style settings list with
/// current values and a value picker on Enter. Rendered through the real
/// `openPicker` + `drawPicker` path so layout bugs show up here.
fn sceneConfig(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "/config");
    commands.cmdConfig(m, null);
}

/// The Output style section, where the description + body preview lives.
fn sceneConfigStyle(m: *tui.Model) void {
    sceneConfig(m);
    m.settings_section = 1;
    m.settings_row = 0;
    m.settings_col = 1;
}

/// The MODELS palette (Ctrl+T): two columns, providers on the left and the
/// models on the right.
///
/// It is a scene of its own because the two-column modal is where the
/// geometry shows: how wide the box is, how many rows the list has, and
/// whether the columns line up.
fn sceneModels(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "/model");
    m.openPaletteWith(.models, modelItems(), modelGroups());
}

/// A catalogue with enough models to overflow the list, which is the case
/// where the geometry has to work.
fn modelItems() []const palette.Item {
    const gpa = std.heap.page_allocator;
    var items: std.ArrayList(palette.Item) = .empty;
    const providers = [_][]const u8{ "opencode", "openrouter", "anthropic", "groq" };
    for (providers) |p| {
        items.append(gpa, .{
            .kind = .provider,
            .group = 1,
            .label = gpa.dupe(u8, p) catch return &.{},
            .hint = gpa.dupe(u8, "active · connected") catch return &.{},
        }) catch return &.{};
    }
    const models = [_][]const u8{
        "xingchen-agi/xing4.0-29b-a4b:free",
        "nvidia/nemotron-3.5-super-v1:free",
        "dots-studio/dots-3-note-preview:free",
        "liquid/lfm-2.5-2.6b:free",
        "nvidia/nemotron-3.5-lightning:free",
        "thinkingmachines/inkling-small:free",
        "poolside/llama-s-2.1:free",
        "cohere/north-mini-code:free",
        "nvidia/nemotron-3-content-safety:free",
        "nvidia/nemotron-3-ultra-550b-a55b:free",
        "google/gemma-4-26b-a4b-it:free",
        "google/lyria-3-pro-preview",
        "nvidia/nemotron-3-super-120b-a12b:free",
        "openai/gpt-oss-120b:free",
        "openai/gpt-oss-20b:free",
        "mistralai/mistral-small-3.2-24b-instruct:free",
        "qwen/qwen3-coder-30b-a3b:free",
        "deepseek/deepseek-r1-0528:free",
        "meta-llama/llama-4-scout-17b-16e-instruct:free",
        "google/gemma-3-27b-it:free",
        "openai/gpt-5-mini:free",
        "z-ai/glm-4.5-air:free",
        "arcee-ai/merge-labs-merge-model:free",
        "bytedance/seed-oss-36b:free",
    };
    for (models) |mi| {
        items.append(gpa, .{
            .kind = .model,
            .group = 2,
            .label = gpa.dupe(u8, mi) catch return &.{},
            .hint = gpa.dupe(u8, "openrouter · free") catch return &.{},
            .ctx_tokens = 200_000,
        }) catch return &.{};
    }
    items.append(gpa, .{
        .kind = .connect,
        .group = 3,
        .label = gpa.dupe(u8, "+ connect") catch return &.{},
        .hint = gpa.dupe(u8, "ctrl+a") catch return &.{},
    }) catch return &.{};
    return items.toOwnedSlice(gpa) catch return &.{};
}

fn modelGroups() []const palette.Group {
    return &.{
        .{ .name = "Providers" },
        .{ .name = "Models" },
        .{ .name = "Connect" },
    };
}

fn scenePlan(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "rewrite the theme");
    m.pushInfo("I will touch the theme and the contrast tests.");
    var items = @as([3]plan_mod.Item, @splat(.{}));
    planItem(&items[0], "New ramp of 4 levels in theme.zig", .pending);
    planItem(&items[1], "Re-theme the syntax colors", .in_progress);
    planItem(&items[2], "Contrast test for every pair", .done);
    _ = m.applyPlan(&items, 3);
}

/// `plan_mod.Item.text` is a FIXED BUFFER, not a slice: assigning a string
/// literal to it is a compile error, which is exactly the guard this repo
/// wanted when the plan was written.
fn planItem(dst: *plan_mod.Item, text: []const u8, status: plan_mod.Status) void {
    @memset(&dst.text, undefined);
    const n = @min(text.len, dst.text.len);
    @memcpy(dst.text[0..n], text[0..n]);
    dst.len = @intCast(n);
    dst.status = status;
}

fn sceneLong(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "give me a summary of the repo");
    m.pushToolStart("Task", "how is the tool split?");
    m.toolRunEnd();
    m.pushToolDone(
        "Task",
        "Task  a code agent in 3 sentences",
        8200,
        "src/tools/ holds one file per tool.",
        null,
    );
    m.streamStart();
    m.streamDelta("The files in `src/tools/` are one per tool.\n\n");
    m.streamDelta("- `dispatch.zig` is the only one that knows them all\n");
    m.streamDelta("- `common.zig` holds the shared parts (`getStr`, `getInt`)\n");
    m.streamDelta("- `bash.zig` has the part that blocks\n\n");
    m.streamDelta("### What is not split\n\n");
    m.streamDelta("`agent.zig` is a shared-state hub: moving it requires\n");
    m.streamDelta("reducing the state first.\n\n");
    m.streamDelta("> The rule is: a module does not import upward.\n\n");
    m.streamDelta("| module | lines | notes |\n");
    m.streamDelta("|---|---|---|\n");
    m.streamDelta("| `tui.zig` | 10407 | state + drawing |\n");
    m.streamDelta("| `agent.zig` | 11868 | the loop |\n");
    m.streamEnd();
}

fn paletteItems() []const palette.Item {
    return &.{
        .{ .kind = .command, .group = 1, .label = "help", .hint = "ctrl+p" },
        .{ .kind = .command, .group = 1, .label = "context" },
        .{ .kind = .command, .group = 1, .label = "cache" },
        .{ .kind = .command, .group = 1, .label = "bench" },
        .{ .kind = .command, .group = 2, .label = "model", .hint = "ctrl+t" },
        .{ .kind = .command, .group = 2, .label = "provider" },
        .{ .kind = .command, .group = 2, .label = "effort" },
        .{ .kind = .command, .group = 3, .label = "clean" },
        .{ .kind = .command, .group = 3, .label = "resume" },
    };
}

fn paletteGroups() []const palette.Group {
    return &.{
        .{ .name = "Suggested" },
        .{ .name = "Model" },
        .{ .name = "Session" },
    };
}

/// The reader is halfway up a long conversation, and an answer arrived while
/// they were reading.
///
/// This scene exists for the TWO pieces of chrome that only exist when the
/// reader is away from the bottom: the sticky header (the prompt of the turn
/// you are reading) and the pill (how many answers you are missing). Neither
/// of them can be judged from a frame that is sitting at the bottom.
fn sceneScroll(m: *tui.Model) void {
    m.pushHeader(.idle);
    m.pushKind(.user, "rewrite the theme and tell me what contrasts badly");
    m.pushKind(.assistant, "The real problem: `brand_faint` is at 1.9:1 and you use it for text, not only hairlines.");
    m.pushKind(.user, "now do it, and add the contrast test");
    m.pushKind(.assistant, "Done: the ramp has four levels and each color has its test.");
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        m.pushInfoFmt("filler line {d}", .{i});
        m.pushKind(.assistant, "a filler answer, a little longer than the previous one");
    }
}

/// What happens after the first frame: the reader scrolls up, and an answer
/// arrives while they are away.
fn sceneScrollAfter(m: *tui.Model) void {
    // Far enough up that the reader is INSIDE a turn and not in the hero: the
    // header names the turn, and in the hero there is no prompt yet.
    m.scrollBy(10);
    m.pushKind(.assistant, "an answer that arrived while the reader was on another turn");
}

/// Agent definitions section (Phase 9): default agent + New agent action.
fn sceneConfigAgents(m: *tui.Model) void {
    sceneConfig(m);
    for (configmenu.all_sections, 0..) |s, i| {
        if (s == .agents) {
            m.settings_section = i;
            break;
        }
    }
    m.settings_row = 0;
    m.settings_col = 1;
}

// Exports for the `@import("app")` self-import (42.8).
pub const agent = @import("agent.zig");
pub const free_auto = @import("free_auto.zig");
pub const headless = @import("headless.zig");
pub const tui_events = @import("tui_events.zig");
pub const tui_draw = @import("tui_draw.zig");
pub const tui_tests = @import("tui_tests.zig");
