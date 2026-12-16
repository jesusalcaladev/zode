const std = @import("std");
const textcase = @import("lib/textcase.zig");
const regex = @import("lib/regex.zig");
const codeguides = @import("lib/codeguides.zig");
const selectgeom = @import("lib/selectgeom.zig");
const cliptext = @import("lib/cliptext.zig");
const builtin = @import("builtin");

const vaxis = @import("vaxis");
const tui_events = @import("app").tui_events;
const tui_draw = @import("app").tui_draw;
const vxfw = vaxis.vxfw;
const agent = @import("app").agent;
const chat = @import("chat.zig");
const md = @import("lib/markdown.zig");
const ansi = @import("lib/ansi.zig");
const theme = @import("lib/theme.zig");
const lang_icons = @import("lib/lang_icons.zig");
const filechange = @import("lib/filechange.zig");
const diffhunks = @import("lib/diffhunks.zig");
const diffrows = @import("lib/diffrows.zig");
const promptseg = @import("lib/promptseg.zig");
const diffview = @import("lib/diff/view.zig");
const ed = @import("lib/editor.zig");
const hl = @import("lib/highlight.zig");
const filerange = @import("lib/filerange.zig");
const fileview = @import("lib/fileview.zig");
const listening = @import("lib/listening.zig");
const textcap = @import("lib/textcap.zig");
const duration = @import("lib/duration.zig");
const prompthistory = @import("lib/prompthistory.zig");
const snippets = @import("lib/snippets.zig");
const typecheck_mod = @import("lib/typecheck.zig");
const sleepz = @import("lib/sleep.zig");
const taskstore = @import("lib/taskstore.zig");
const team_mod = @import("lib/team.zig");
const verifycounts = @import("lib/verifycounts.zig");
const configmenu = @import("lib/configmenu.zig");
const keybinds = @import("lib/keybinds.zig");
const schedule_mod = @import("lib/schedule.zig");
const tick_mod = @import("lib/tick.zig");
const diag_mod = @import("lib/diag.zig");
const palette = @import("app").palette;
const compaction = @import("compaction.zig");
const plan_mod = @import("lib/plan.zig");
const facts_mod = @import("lib/facts.zig");
const goal_mod = @import("lib/goal.zig");
const checkpoint = @import("lib/checkpoint.zig");
const bgproc = @import("bgproc.zig");
const images_mod = @import("lib/images.zig");
const readcache = @import("lib/readcache.zig");
const subagent_mod = @import("lib/subagent.zig");
const session_mod = @import("session.zig");
const permrules = @import("lib/permrules.zig");
const tools_registry = @import("tools/registry.zig");
const filesview = @import("lib/filesview.zig");
const bench_mod = @import("lib/bench.zig");
const cache_stats = @import("cache_stats.zig");
const models_mod = @import("lib/models.zig");
const modelcache = @import("lib/modelcache.zig");
const zjsonl = @import("lib/zjsonl.zig");
const copytext = @import("lib/copytext.zig");
const fuzzy = @import("lib/fuzzy.zig");
const filesearch = @import("lib/filesearch.zig");
const mascot = @import("lib/mascot.zig");
const sessionindex = @import("lib/sessionindex.zig");
const session_search = @import("lib/session_search.zig");
const commands = @import("app").commands;
const repeat = @import("lib/repeat.zig");

/// The kind of the status: what color the face is and what phase the app is in.
/// Replaces `StatusKind`; lives here so `agent.zig` can reference it as
/// `tui.StatusKind` without importing the mascot module.
pub const StatusKind = enum {
    idle,
    thinking,
    tooling,
    done,
    warn,
    err,
};

/// 33.9: transient notifications channel (absolutely positioned, no layout shift).
pub const Notification = struct {
    pub const Tone = enum { info, ok, warn, err };

    text: [160]u8 = undefined,
    len: usize = 0,
    frames: u64 = 0,
    /// Structured tone: the painter never guesses severity from the text.
    tone: Tone = .info,

    pub fn slice(self: *const Notification) []const u8 {
        return self.text[0..self.len];
    }
};

pub const max_notifications: usize = 4;

/// Phase 5 workbench view mode (presentation layer only).
/// Must not change agent/session/permission/tool runtime behavior.
pub const ViewMode = enum {
    normal,
    focus,
    flow,
    review,

    pub fn name(self: ViewMode) []const u8 {
        return switch (self) {
            .normal => "normal",
            .focus => "focus",
            .flow => "flow",
            .review => "review",
        };
    }

    pub fn desc(self: ViewMode) []const u8 {
        return switch (self) {
            .normal => "default presentation",
            .focus => "reduced chrome/metadata (presentation only)",
            .flow => "conversation/streaming emphasis (presentation only)",
            .review => "diff/file/review emphasis (presentation only)",
        };
    }
};

/// The face is always SEVEN columns wide, and that is what the footer's layout
/// is built on.
///
/// The faces themselves live in `lib/mascot.zig` — the keyframes, the motion
/// layer and the tests that every frame of every track is seven ASCII columns.
/// The width is repeated here because the LAYOUT needs it: the legend starts a
/// fixed number of columns after home, so the face can lean without pushing the
/// words, and a face that changed width would move the legend instead.
pub const face_width: u16 = 7;

/// The colour of a mood, from the THEME and not from the 16-colour palette.
///
/// A 16-colour index (idle -> cyan, thinking -> magenta…) is the terminal's
/// own palette on a truecolor terminal, not this app's: the mascot came out in
/// a colour that belonged to nothing around it.
fn moodStyle(kind: StatusKind) vaxis.Style {
    return switch (kind) {
        .idle => theme.ink2,
        .thinking => theme.brand,
        .tooling => theme.brand_hi,
        .done => theme.ok,
        .warn => theme.warn,
        .err => theme.err,
    };
}


/// The wordmark, one glyph per letter, 6 columns wide and 5 rows tall.
///
/// The letters are drawn to be READ, and the two that used to be confusable
/// are the two that were fixed:
///
/// - **D** has a FLAT left stem and a curved right bowl (`┌ └` on the left,
///   `╮ ╯` on the right). The O is rounded on both sides: a D with a rounded
///   stem is an O with a different letter's name.
/// - **E** has a five-wide middle bar. With a three-wide one it read as an F
///   with a stub.
///
/// It is a LINE font (`─ │ ╭ ╮ ╰ ╯ ╱`), all single-width glyphs on a fixed
/// grid. An earlier v2 mixed FULL BLOCKS with box corners (`█ ╗ ╝ ═ ║`) and
/// was illegible in the user's terminal: a relief smudge that read as
/// nothing. A flat line drawing does not depend on how the font fills a cell,
/// which is the difference that matters.
/// The wordmark lives in `tui_banner.zig`.
const tui_banner = @import("tui_banner.zig");
pub const banner_art_height = tui_banner.banner_art_height;
pub const banner_art_width = tui_banner.banner_art_width;
pub const bannerColumns = tui_banner.columns;
pub const bannerRow = tui_banner.bannerRow;
pub const banner = tui_banner.banner;
pub const glyph_o = tui_banner.glyph_o;
pub const glyph_d = tui_banner.glyph_d;

/// Item of the modal picker (opencode style). Labels/descs are gpa-owned
/// and closePicker frees them.
pub const PickerItem = struct {
    label: []const u8,
    desc: []const u8 = "",
};

/// Tag for read-only notice pickers ("NOTE").
pub const notice_tag: u32 = 0x4e4f5445;
/// Tag for the prompt-history picker ("HIST").
pub const history_tag: u32 = 0x48495354;

pub const PickerCb = *const fn (*Model, tag: u32, label: []const u8) void;

/// The callback that gets the INDEX of the chosen item instead of its label.
///
/// A label is a thing to READ; an index is a thing to ACT on. `/copy` needs
/// the index: its rows are "the whole answer", then one per code block, and
/// two blocks can start with the SAME line, so matching the label back to
/// the entry is a guess — and a wrong guess copies the wrong block while
/// showing the right row.
pub const PickerCbIdx = *const fn (*Model, tag: u32, index: usize) void;

/// Called when the picker is closed with ESC.
///
/// A cancel is NOT an error: `/copy` says "Copy cancelled" as a system line,
/// and without this callback the command could not tell a cancel from a
/// choice.
pub const PickerCancelCb = *const fn (*Model, tag: u32) void;

/// Tag for the sessions picker (used for footer hint).
pub const sessions_picker_tag: u32 = 99;

/// Debounce delay (seconds) for the tier-2 transcript search of the sessions
/// picker. While the user is typing, only tier-1 (title) runs. After the user
/// pauses for this long, tier-2 (transcript) runs (Phase 29.5).
pub const picker_transcript_debounce_s: i64 = 1;

/// Immutable copy of the picker state for drawing (frame memory).
const PickerSnapshot = struct {
    title: []const u8,
    query: []const u8,
    sel: usize,
    first_visible: usize,
    total: usize,
    tag: u32,
    items: []PickerItem,
    semantic_searching: bool = false,
    semantic_mode: bool = false,
    preview: bool = false,
    /// Preview lines: first byte is kind prefix (U/A/T/E/D/I), rest is text.
    preview_lines: []const []const u8 = &.{},
};

// ── painter: cell writes with stable graphemes ─────────────────
//
// TRAP (vaxis 0.6): `vxfw.Surface.writeCell` stores the `vaxis.Cell` BY
// VALUE, and vaxis reads the BYTES of `char.grapheme` in `Vaxis.render()`,
// that is, after the draw callback returns. A pointer to a stack temporary
// (`&[_]u8{c}`) reaches the renderer as garbage (NULs) → blank screen.
// Rule: the grapheme must live at least until the end of the frame, that is,
// be a static literal, owned by the Model, or owned by the frame's arena
// (`ctx.arena`, which is reset at the start of the NEXT frame).

/// The control-byte backstop lives with the painter.
pub const isControlGrapheme = tui_painter.isControlGrapheme;

/// Sleeps `ms` milliseconds with a bare `nanosleep`, without going through the
/// `Io`.
///
/// CAREFUL: `Io.sleep` does NOT work here. The `Io` is the same one as vaxis's
/// event loop, so sleeping through it takes the redraws with it (the screen
/// freezes exactly while there is something to show). `nanosleep` is a system
/// call on the calling thread and touches nothing shared.
fn napMs(ms: u64) void {
    if (builtin.os.tag != .linux) {
        std.Thread.yield() catch {};
        return;
    }
    const ts = std.os.linux.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = std.os.linux.nanosleep(&ts, null);
}

/// The painter lives in `tui_painter.zig`.
const tui_painter = @import("tui_painter.zig");
pub const Painter = tui_painter.Painter;

// ── layout: paragraphs → already-wrapped lines ─────────────────
//
// Wrapping is resolved HERE (not in draw) because the paragraph cache already
// invalidates on width change. That way `lineas.len` is the EXACT height and
// cannot drift from what draw paints (before, it measured and painted with two
// different loops that could disagree).
pub const CellRun = struct {
    text: []const u8, // grapheme, stable (paragraph arena)
    w: u8, // 1 o 2 columnas
    style: vaxis.Style,
    link: vaxis.Cell.Hyperlink = .{},
    /// Part of a Ctrl+F hit. Computed at LAYOUT time (once per paragraph), so
    /// the paint loop only reads a bool and never allocates or searches.
    match: bool = false,
};

pub const PLine = struct {
    cells: []const CellRun,
    w: u16, // columns occupied
};

/// The `─` row that goes between the banner and the first thing the user says.
///
/// It lives here and not inline because of two details that are easy to get
/// wrong and impossible to see in a code review:
///
///  - The BYTES go in `text` and the draw reads them AFTER this returns (the
///    `&[_]u8{c}` bug that has bitten this repo eight times). So they are
///    allocated in the paragraph's arena, not on the stack.
///  - `CellRun.w` is a **u8 in COLUMNS**, capped at 255. One run wider than
///    that silently stops drawing halfway across a wide terminal. So the line is
///    split into as many runs as it takes, each ≤255 columns, and `w` on the
///    PLine is the real total.
///
/// `─` is 3 bytes and ONE column wide: allocating `width` bytes and filling them
/// would produce a third of the line and a lot of NULs.
fn bannerRuleLine(pa: std.mem.Allocator, width: u16) PLine {
    const cols = width -| historyMargin(width);
    var runs: std.ArrayList(CellRun) = .empty;
    runs.ensureTotalCapacity(pa, (cols / 255) + 1) catch return .{ .cells = &.{}, .w = 0 };
    var made: u16 = 0;
    while (made < cols) {
        const take: u16 = @min(cols - made, 255);
        const buf = pa.alloc(u8, @as(usize, take) * 3) catch break;
        for (0..take) |i| @memcpy(buf[@as(usize, i) * 3 ..][0..3], "\xe2\x94\x80");
        runs.appendAssumeCapacity(.{ .text = buf, .w = @intCast(take), .style = theme.rule });
        made += take;
    }
    return .{ .cells = runs.items, .w = made };
}

/// Lines of a diff shown before it collapses into a preview.
///
/// Twelve is where a diff stops being "what just happened" and starts being the
/// file. The counts and the rest of the lines are one Ctrl+R away, and the
/// marker says so — a collapsed view that does not say it is collapsed is the
/// bug this exists to avoid.
pub const diff_preview_lines = 12;

/// Large code blocks are previewed in the rendered transcript for readability.
/// The full content remains in the message/session (honest fallback). When a
/// generic per-block expand state is added, this becomes the default collapsed
/// size; until then, the preview is stable and non-destructive.
pub const code_preview_lines = 80;
pub const code_preview_head = 50;
pub const code_preview_tail = 20;

const max_net_baselines: usize = 64;
const max_net_baseline_file: usize = 256 * 1024;
const max_net_baseline_total: usize = 1024 * 1024;

const NetBaseline = struct {
    path: [filesview.path_max]u8 = undefined,
    path_len: u16 = 0,
    baseline: ?[]u8 = null,
    /// Latest honest net diff stats from `baseline` to the most recent `after`.
    /// Valid once `has_stats` is set; sourced from real diffs only.
    net_added: usize = 0,
    net_removed: usize = 0,
    has_stats: bool = false,
};

const max_file_intel: usize = 128;

/// One file-change event in the timeline (file intelligence): structured state
/// for focus/actions/navigation. Backed by real diff stats and paragraph indices.
pub const FileIntelEntry = struct {
    path: [filesview.path_max]u8 = @splat(0),
    path_len: u16 = 0,
    diff_para: ?usize = null,
    added: u32 = 0,
    removed: u32 = 0,
    is_net: bool = false,
    op: filechange.Operation = .modified,

    pub fn pathOf(self: *const FileIntelEntry) []const u8 {
        return self.path[0..self.path_len];
    }
};

/// The hairline under the hero's tagline. A LITERAL and not a composed run of
/// `─`, because `CellRun.w` is a **u8 in COLUMNS**: one run wider than 255
/// silently stops drawing halfway across a wide terminal. This is the same trap
/// `bannerRuleLine` documented, and the rule now lives here because the banner
/// it was written for is gone.
pub const hero_rule = "───────────────────────────────";

/// Lines added and removed by a diff (what is shown as `+N −M`).
pub const DiffCounts = struct { added: usize = 0, removed: usize = 0 };

/// Splits `cells` into lines of at most `width` columns.
///
/// `indent` is the indent columns of the CONTINUATION lines. Without them, a
/// sentence broken across the width looks like a new sentence: nothing marks
/// that "this continues below". With two columns of indent it reads as a
/// continuation, which is what any line wrapping does.
/// Cell wrapping lives in `tui_wrap.zig`.
const tui_wrap = @import("tui_wrap.zig");
const wrapCells = tui_wrap.wrapCells;
const wrapCellsGutter = tui_wrap.wrapCellsGutter;
const appendContinuation = tui_wrap.appendContinuation;
const diffRowIndent = tui_wrap.diffRowIndent;

/// Turns a paragraph (markdown already parsed) into lines of cells.
/// All the memory comes out of `pa` (the paragraph's own arena or the frame
/// arena).
pub fn buildLines(
    pa: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    para: *Model.Para,
    width: u16,
    nerd_icons: bool,
    search: ?[]const u8,
) ![]const PLine {
    return buildLinesBase(pa, ctx, para, width, nerd_icons, search);
}

/// Search helpers live in `tui_search.zig`.
const tui_search = @import("tui_search.zig");
pub const SearchHit = tui_search.SearchHit;
pub const searchIsRegex = tui_search.searchIsRegex;
pub const searchPattern = tui_search.searchPattern;
pub const searchHits = tui_search.searchHits;
pub const searchTextMatches = tui_search.searchTextMatches;
pub const searchHitAt = tui_search.searchHitAt;
pub const bracketStyle = tui_search.bracketStyle;

/// Decimal digits into a caller-owned buffer, in place. No temporary slice
/// ever escapes, which keeps the goto field clear of memaudit's stack-buffer
/// rule without giving up formatting.
fn appendDecimal(buf: []u8, at: *usize, value: usize) void {
    var tmp: [24]u8 = undefined;
    var k: usize = 0;
    var v = value;
    while (v > 0) : (v /= 10) {
        tmp[k] = @intCast('0' + (v % 10));
        k += 1;
    }
    if (k == 0) {
        tmp[0] = '0';
        k = 1;
    }
    while (k > 0) {
        k -= 1;
        if (at.* >= buf.len) return;
        buf[at.*] = tmp[k];
        at.* += 1;
    }
}


/// Link detection lives in `tui_links.zig`.
const tui_links = @import("tui_links.zig");
pub const LinkSpan = tui_links.LinkSpan;
pub const detectLinks = tui_links.detectLinks;
const linkForOffset = tui_links.linkForOffset;

/// Paragraph layout lives in `tui_blocks.zig`.
const tui_blocks = @import("tui_blocks.zig");
const appendTextRun = tui_blocks.appendTextRun;
const appendLangChipLine = tui_blocks.appendLangChipLine;
const buildCodeBlockLines = tui_blocks.buildCodeBlockLines;
const buildDiffBlockLines = tui_blocks.buildDiffBlockLines;
const buildLinesBase = tui_blocks.buildLinesBase;

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return textcase.contains(haystack, needle);
}

/// Runs `command` through `sh -c` with `env`, bounded by `timeout_ms`, and
/// returns its first stdout line, sanitized and copied into `out`.
///
/// Control bytes become spaces (an ESC in the footer would be a sequence
/// injected into the terminal), the result is cut on a UTF-8 boundary and
/// trimmed. Null when it failed, timed out or said nothing.
pub fn runStatuslineCommand(
    gpa: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    env: *const std.process.Environ.Map,
    out: []u8,
    timeout_ms: u64,
) ?[]const u8 {
    const argv = [_][]const u8{ "sh", "-c", command };
    const res = std.process.run(gpa, io, .{
        .argv = &argv,
        .environ_map = env,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(1024),
        .timeout = .{ .duration = .{
            .raw = .fromMilliseconds(@intCast(@min(timeout_ms, 5000))),
            .clock = .awake,
        } },
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    var first: []const u8 = res.stdout;
    if (std.mem.indexOfScalar(u8, first, '\n')) |nl| first = first[0..nl];
    var n: usize = 0;
    for (first) |c| {
        if (n >= out.len) break;
        out[n] = if (c < 0x20 or c == 0x7f) ' ' else c;
        n += 1;
    }
    // The cap can land inside a multibyte sequence: back off to a valid one.
    while (n > 0 and !std.unicode.utf8ValidateSlice(out[0..n])) n -= 1;
    const trimmed = std.mem.trim(u8, out[0..n], " ");
    return if (trimmed.len > 0) trimmed else null;
}

/// The note a `#…` prompt proposes as a durable memory, or null when the line
/// is an ordinary prompt (a lone `#`, or `#` with nothing after it). The
/// caller passes an already-trimmed line.
pub fn memoryNote(trimmed: []const u8) ?[]const u8 {
    if (trimmed.len < 2 or trimmed[0] != '#') return null;
    const note = std.mem.trim(u8, trimmed[1..], " \t\r\n");
    if (note.len == 0) return null;
    return note;
}

/// `ZODE_TUI_HISTORY_MAX`: a byte size with an optional K/M/G suffix. Junk
/// and 0 mean "no cap", so a typo can never throw the transcript away.
pub fn parseHistoryCap(raw: []const u8) usize {
    if (raw.len == 0) return 0;
    var mult: usize = 1;
    var digits = raw;
    switch (std.ascii.toLower(raw[raw.len - 1])) {
        'k' => {
            mult = 1024;
            digits = raw[0 .. raw.len - 1];
        },
        'm' => {
            mult = 1024 * 1024;
            digits = raw[0 .. raw.len - 1];
        },
        'g' => {
            mult = 1024 * 1024 * 1024;
            digits = raw[0 .. raw.len - 1];
        },
        else => {},
    }
    const n = std.fmt.parseInt(usize, digits, 10) catch return 0;
    return n *| mult;
}

/// Compact terminal workspace: scrollable history, contextual work indicators,
/// a borderless multiline prompt, and the composer's footer — the mascot, its
/// legend and the session's numbers, all inside the prompt's own surface.
/// Per-frame copy of an open question. Everything in it is in the FRAME arena,
/// which is the only memory whose lifetime matches "being painted right now".
pub const AskSnapshot = struct {
    question: []const u8 = "",
    header: []const u8 = "",
    options: []const []const u8 = &.{},
    /// The input box is the answer field (the "Other" path).
    typing: bool = false,
    /// Which option row is highlighted (`options.len` is the "Other" row).
    sel: usize = 0,
};

/// Which screen rows of the open ask menu are clickable. Recorded by
/// `drawAskPanel` (the layout owner) and read by `askHandleMouse`.
pub const AskHit = struct {
    rows: [16]u16 = @splat(0),
    valid: [16]bool = @splat(false),
    left: u16 = 0,
    right: u16 = 0,
};

/// Label of the last row of the `ask` menu: the way out of the model's options.
///
/// It is an INDEX now, not a prefix compared against a string: the row IS the
/// other option, so there is nothing to match and no way for a model to write an
/// option starting with the same words and get sent to a text box instead of
/// being answered.
pub const ask_other_label = "Type your own answer…";

/// After this with nobody answering, the worker stops waiting and the model is
/// told to decide. See `ask.timed_out_text`.
pub const ask_timeout_ms: u64 = 5 * 60 * 1000;

/// The result of a command the user ran with `!`.
///
/// Both strings are OWNED copies: the worker thread that produced them dies right
/// after pushing, and the arena it ran the command in dies with it.
pub const ShellOut = struct {
    cmd: []u8,
    text: []u8,
    ms: u64,
};

/// Turn context preserved across the prompt queue. `text` is owned by the
/// queue (freed on take/clear/deinit); the other fields are value types or
/// static slices with turn/command lifetime.
pub const QueuedTurn = struct {
    text: []u8,
    mode: agent.ChatJob.Mode = .normal,
    bash_allow_rules: []const []const u8 = &.{},
    expand_cmdsubst: bool = false,
};

/// One row of the queue editor: a PREVIEW copy of a queued prompt plus the
/// mode it will run in. The queue itself stays under the lock; the panel paints
/// this snapshot.
pub const QueueViewItem = struct {
    text: []u8,
    mode: agent.ChatJob.Mode,
};

/// Turn context kept when a queued prompt is pulled into the composer for
/// editing: re-submitting it must run with the mode and rules it was queued
/// with, not with whatever mode happens to be active later.
pub const QueuedEditCtx = struct {
    mode: agent.ChatJob.Mode = .normal,
    bash_allow_rules: []const []const u8 = &.{},
    expand_cmdsubst: bool = false,
};

/// A large paste kept OUT of the editor and shown as a one-line pill.
///
/// Pasting 500 lines used to put all of them in the buffer: the composer grew
/// to its cap, the caret scrolled away, and editing around the paste was
/// miserable. The text is stored here (owned) and the editor holds only
/// `[Pasted #N · M lines]`; `expandPastePills` puts the real bytes back at
/// submit time, so the model never sees the placeholder.
pub const PasteBlock = struct {
    id: u32,
    text: []u8,
    lines: usize,
};

/// A paste at least this big becomes a pill. Both limits must be crossed:
/// twelve short lines are still readable inline, 2 KB of one line is not.
pub const paste_pill_min_lines: usize = 12;
pub const paste_pill_min_bytes: usize = 2048;
/// Total body bytes kept across all pills of the draft. More than this can
/// never be sent as one prompt anyway (the send cap is the same), and an
/// orphaned pill body would otherwise live until the next submit.
pub const paste_blocks_max_bytes: usize = ed.max_bytes;

/// The pill text for block `id`: `[Pasted #1 · 120 lines]`.
pub fn pastePill(buf: []u8, id: u32, lines: usize) []const u8 {
    return std.mem.print(buf, "[Pasted #{d} · {d} {s}]", .{
        id,
        lines,
        if (lines == 1) @as([]const u8, "line") else "lines",
    }) catch "";
}

/// How many prompt dots fit on the rail.
///
/// Six, because they are painted one row apart at the right margin: a seventh
/// would either overlap the fifth or push the ladder past the end of the
/// transcript. When a seventh prompt arrives the OLDEST dot falls off, which is
/// the useful direction — the rail is "my recent prompts", not an index of the
/// session.
pub const timeline_max_dots: usize = 6;

/// One dot of the prompt rail: a prompt, and where its dot was painted.
pub const PromptDot = struct {
    /// Paragraph index of the user prompt (what a click scrolls to).
    para: usize,
    /// Absolute history line the prompt starts at. Stored at draw time so a
    /// click does not have to recompute heights over a history that may have
    /// changed since the frame the user is pointing at.
    line: usize,
    /// Row inside the transcript.
    row: u16,
};

/// One watch a worker asked for, before the UI thread moves it into the
/// registry. `label` is owned here until then.
pub const PendingWatch = struct {
    kind: listening.Kind,
    id: u32,
    label: []u8,
    started_ms: u64,
};

pub const Model = struct {
    allocator: std.mem.Allocator,

    /// Nerd Font language icons in code block chips (`ZODE_NERD_ICONS`). Default
    /// enabled (`auto`): the language label is always shown, so a missing font
    /// degrades to a replacement glyph plus a readable label.
    nerd_icons: bool = true,

    /// Interactive Settings screen (the Claude-Code-style internal config).
    /// A full-screen two-column surface, deliberately NOT the generic picker —
    /// that one is used by Ctrl+P / model selection and looking alike was the
    /// source of the "is this the model picker again?" confusion.
    settings_active: bool = false,
    settings_section: usize = 0,
    settings_row: usize = 0,
    /// 0 = section column, 1 = value rows. Tab switches.
    settings_col: u8 = 0,

    /// Whether the terminal window currently has focus. `true` at startup;
    /// `focus_in`/`focus_out` from vaxis flip it, and the composer's caret is
    /// dimmed while it is `false` so the reader sees at a glance that typing
    /// here does nothing until the window is focused again.
    focused: bool = true,

    /// Own input: `vxfw.TextField` is single-line and has no history, so the
    /// prompt is edited with `editor.Editor`.
    ed: ed.Editor,
    /// 51.9: an in-TUI file editor. No external process and no terminal
    /// suspend — that path needed SIGCONT/re-enter and was a crash risk.
    file_ed: ed.Editor,
    file_ed_active: bool = false,
    file_ed_path: ?[]const u8 = null,
    file_ed_dirty: bool = false,
    /// Disk snapshot taken when the file opened. The diff shown in the modal
    /// is ALWAYS against this baseline, never against a guessed "original".
    file_ed_baseline: ?[]u8 = null,
    file_ed_marks: []fileview.Mark = &.{},
    file_ed_removed: usize = 0,
    file_ed_added: usize = 0,
    /// Vim-style visual-line selection, in 1-based lines. Keyboard only.
    file_ed_visual: bool = false,
    file_ed_anchor: usize = 0,
    file_ed_sel: ?filerange.Range = null,
    /// Where the text pane landed on screen, recorded by the draw and read by
    /// the mouse (click a row = put the caret on that line).
    file_ed_geom: FileEdGeom = .{},
    /// Line (1-based) under the pointer, painted with a subtle band distinct
    /// from the selection. Cleared when the pointer leaves the text pane.
    file_ed_hover_line: ?usize = null,
    /// `Ctrl+G` mini prompt inside the modal: `40` jumps, `40-120` selects.
    file_ed_goto_active: bool = false,
    file_ed_goto: [32]u8 = undefined,
    file_ed_goto_len: usize = 0,
    /// In-file search: byte offsets of every hit, so n/N and the painter use
    /// exactly the same matches (no re-parsing of rendered text).
    file_ed_search_active: bool = false,
    file_ed_search_buf: [64]u8 = undefined,
    file_ed_search_len: usize = 0,
    file_ed_search_hits: std.ArrayList(SearchHit) = .empty,
    file_ed_search_idx: usize = 0,
    file_ed_search_icase: bool = false,
    /// code → diff → split, cycled with Ctrl+R in the editor.
    file_ed_pane: enum { code, diff, split } = .code,
    file_ed_notice: [128]u8 = undefined,
    file_ed_notice_len: usize = 0,
    file_ed_dirty_ack: bool = false,

    /// Per-cell file links captured from the painted surface. The transcript
    /// owns the text; this map is only a hit-test so a click on a path opens
    /// the editor instead of starting a text selection.
    link_map: std.ArrayList(?u32) = .empty,
    link_uris: std.ArrayList([]u8) = .empty,

    /// File-intelligence board: a card per file the agent touched, with real
    /// diff stats and a click-to-open path. Presentation only.
    file_board_active: bool = false,
    file_board_sel: usize = 0,

    /// Tasks the agent explicitly decided to wait for. Presentation-only:
    /// completion still comes from bgproc / the task store.
    listening: listening.Registry = .{},
    listening_active: bool = false,
    /// Watches a WORKER asked for, waiting for the UI thread to move them into
    /// `listening`. The registry is UI-owned: a worker appending to it while
    /// the draw walks it is a use-after-free waiting for one reallocation.
    listen_pending: std.ArrayList(PendingWatch) = .empty,

    /// User keybindings (Phase 13.3), owned by the config arena. Resolved
    /// before the composer sees a key, so a binding can call any slash command.
    keybindings: []const keybinds.Binding = &.{},
    /// Vim-like modal editing for the input (Phase 13/35.13): `/vim` toggles.
    /// When enabled, starts in insert mode; Esc enters normal mode.
    vim_mode: bool = false,
    vim_normal: bool = false,
    /// Pending vim operator/key (e.g. 'd', 'g') in normal mode.
    vim_pending: u8 = 0,
    /// First half of the Ctrl+X Ctrl+E chord (open the external editor):
    /// armed by a Ctrl+X with no selection to cut, disarmed by any other key.
    ctrl_x_armed: bool = false,
    /// First Ctrl+C on an empty box armed the exit (with a hint toast); the
    /// second press quits. Any other key disarms. An instant quit on a stray
    /// Ctrl+C with nothing to clear cost more sessions than it saved.
    exit_armed: bool = false,
    /// Pending text-object MODIFIER after an operator: `diw` = pending 'd'
    /// plus this 'i'. Zero when no object is being read.
    vim_pending2: u8 = 0,
    /// Count prefix (`3w`, `5dd`). Digits accumulate until a command consumes
    /// them, and are reset on Esc, a mode change and any non-command key.
    vim_count: usize = 0,
    vim_visual: bool = false,
    vim_visual_anchor: usize = 0,
    /// One unnamed register, enough for `x`/`d`/`y` then `p`.
    vim_register: [512]u8 = undefined,
    vim_register_len: usize = 0,
    /// Pending register name from `"` (0 = none), consumed by the next op.
    vim_reg_name: u8 = 0,
    /// Named registers a-z: `"ayy`, `"ap`, `"adiw`…
    vim_named: [26][512]u8 = undefined,
    vim_named_len: [26]usize = @splat(0),
    /// Dot-repeat of an operator over a text object (`diw` then `.`), which
    /// is NOT the same as `dd`: the old code stored 'd' and `.` deleted a
    /// whole line.
    vim_dot_obj: u8 = 0,
    vim_dot_mod: u8 = 0,
    vim_dot_op: u8 = 0,
    /// Last mutating command for `.` (one key + the count it had).
    vim_dot: u8 = 0,
    vim_dot_count: usize = 0,

    /// Additional directories added via `/add-dir` (35.13). Owned strings.
    extra_dirs: std.ArrayList([]u8) = .empty,

    /// Transient "input too long" note: an edit was rejected because it would
    /// exceed `ed.max_bytes`. The message names the limit; it is painted inside
    /// the composer zone (the affected zone) by `drawInput` and cleared on the
    /// next keystroke. The buffer itself is never touched by a rejected edit
    /// and no UTF-8 grapheme is ever split.
    input_err_buf: [160]u8 = undefined,
    input_err: []const u8 = "",
    input_too_long: bool = false,

    /// Bracketed-paste aggregation.
    ///
    /// vaxis forwards `paste_start`/`paste_end` as boundary markers and parses
    /// everything between them as ordinary key events. Without aggregation a
    /// 40-line paste submits 40 prompts: every Enter inside the paste reaches
    /// `submitInput` like a real keypress, each line echoes as its own `›`
    /// paragraph and queues behind the worker the first line started. While
    /// `pasting` is set, key events accumulate in `paste_buf` and go into the
    /// editor in one insert when the paste ends.
    pasting: bool = false,
    paste_buf: std.ArrayList(u8) = .empty,

    /// Bodies of the large pastes whose pills are in the editor. Owned here,
    /// expanded back into the text at submit time (see `PasteBlock`).
    paste_blocks: std.ArrayList(PasteBlock) = .empty,
    /// `:name` snippets from the personal files, cached for a few seconds:
    /// the files are small, but the lookup runs on every keystroke.
    snippet_cache: snippets.List = .{},
    snippet_cache_ready: bool = false,
    snippet_cache_at: i64 = 0,
    /// Monotonic pill number. Never reused, so a pill restored from the stash
    /// cannot silently point at a different block.
    paste_next_id: u32 = 1,

    /// Read-only viewer for a pill that cannot expand inline (its body fits
    /// the cap, the draft around it does not). It reads `paste_blocks[idx]`
    /// and owns no text, so the modal must be closed before the draft dies.
    pill_view_active: bool = false,
    pill_view_idx: usize = 0,
    /// First visible hard line of the body.
    pill_view_top: usize = 0,
    pill_view_lines: usize = 0,
    /// Body rows painted in the last frame: the page size for PgUp/PgDn.
    pill_view_rows: u16 = 0,
    /// The last `y` succeeded. OSC 52 is invisible, so the header says it
    /// until the next key: a copy with no feedback is a copy you repeat.
    pill_view_copied: bool = false,
    /// `/` inside the viewer: the query and how many body lines hold it.
    pill_view_search: bool = false,
    pill_view_query_buf: [128]u8 = undefined,
    pill_view_query_len: usize = 0,
    pill_view_matches: usize = 0,

    /// Raw paragraphs (owned). The parse into blocks is on-demand in draw,
    /// with an arena: the memory lives for one frame, we don't accumulate
    /// styles.
    paras: std.ArrayList(Para),
    pending: std.ArrayList(Pending),
    spin: std.atomic.Mutex = .unlocked,

    /// Prompts sent while a turn is in progress.
    ///
    /// Without this, sending a second prompt while the first one was working
    /// launched ANOTHER worker and the two fought over the session and the
    /// streaming state: the input froze, the history got cut off and there was
    /// no way to tell whether it was working. Now they are queued and the UI
    /// tick starts them as soon as no turn is in flight.
    ///
    /// Each queued item carries its full turn context (mode, scoped bash allow
    /// rules, cmdsubst expansion). Losing that context on queue/dequeue is a
    /// context leak: a queued `/commit`/`/pr` or pipeline turn would run as a
    /// plain normal turn without its allowlist or substitutions. The rules are
    /// static slices (turn lifetime); only `text` is owned and freed.
    queue: std.ArrayList(QueuedTurn) = .empty,

    /// Full-surface queue editor (Ctrl+Q): what is waiting behind the current
    /// turn, editable, droppable and reorderable BEFORE it runs. The rows are
    /// an owned snapshot so the draw never holds the queue lock.
    queue_view_active: bool = false,
    queue_view_sel: usize = 0,
    /// The command center: one live screen with every piece of structured
    /// state (turn, context, plan, queue, background, memory, session).
    dash_active: bool = false,
    /// Scroll of the one-column dashboard, and what the last frame laid out
    /// (the key handler clamps against it).
    dash_scroll: usize = 0,
    dash_rows_total: usize = 0,
    dash_rows_visible: usize = 0,
    queue_view_items: std.ArrayList(QueueViewItem) = .empty,
    /// Context of the queued prompt currently loaded in the composer (see
    /// `QueuedEditCtx`). Cleared when the draft is sent or discarded.
    queue_edit_ctx: ?QueuedEditCtx = null,
    /// The same context while the edited prompt is stashed (Ctrl+S): stash and
    /// restore round-trip the WHOLE draft, semantics included.
    stashed_queue_ctx: ?QueuedEditCtx = null,
    /// Pill bodies that belong to the STASHED draft. They travel with it: a
    /// submit in between clears `paste_blocks` (they were the live draft's),
    /// and the stashed pill would otherwise come back with no body behind it.
    stashed_paste_blocks: std.ArrayList(PasteBlock) = .empty,

    /// The visible plan (the `todo` tool). The worker writes it from another
    /// thread and the draw reads it every frame, so it lives under the SAME lock
    /// as the rest.
    ///
    /// It is not an `ArrayList`: the list is a fixed-size array (see `plan.zig`),
    /// so the draw paints it without allocating.
    plan: plan_mod.Plan = .{},
    /// Verified facts for the session (`lib/facts.zig`). Written by the worker
    /// (typecheck verdicts, poll invalidation), read by the turn loop, same
    /// lock as `plan`. Not drawn: the `[Facts]` block is context, not UI.
    facts: facts_mod.Store = .{},
    /// Worker-only plan-mode state, reset for each user turn.
    plan_touched_this_turn: bool = false,
    /// Whether this prompt asked for a change, classified once at submit
    /// (before the worker spawns, so the read is race-free) and consumed by
    /// the loop budget + exit-gate strictness. False for questions/probes.
    turn_wants_change: bool = false,
    plan_write_blocked_this_turn: bool = false,
    plan_missing_nudges_this_turn: u8 = 0,

    /// Parallel subagent limit for this session. Zero follows ZODE_TASK_PARALLEL
    /// or the compiled default.
    task_parallel_override: u8 = 0,

    /// Live progress for one `task` batch. All fields are protected by `lock`.
    task_batch_total: usize = 0,
    task_batch_completed: usize = 0,
    task_batch_running: usize = 0,

    /// Live progress for one parallel TOOL batch, same shape. Without it the
    /// footer could only name the last tool that started, and a wave of
    /// three reads looked like one slow call.
    tool_batch_total: usize = 0,
    tool_batch_completed: usize = 0,
    tool_batch_running: usize = 0,

    /// The file snapshots per turn, for `/undo`. It is the only thing that
    /// survives from one turn to the next (the worker's arena does not), which
    /// is why the stack carries its own allocator.
    checkpoints: checkpoint.Stack = undefined,

    /// Moment the current turn started, in nanoseconds, for the footer's
    /// clock. 0 = no turn. Written by `streamStart`.
    busy_started_ns: i128 = 0,
    /// Moment the last turn ENDED (ns), for idle-gap context clearing: a
    /// request after a long idle gap re-sends a cold cache anyway, so old
    /// tool dumps beyond the recent few are elided before it. 0 = no turn
    /// has ended yet. Written by the loop's end-of-turn hook.
    last_turn_end_ns: i128 = 0,
    /// Bench turn count at which Stop hooks last fired (the guard and the
    /// end-of-turn painter share one firing per turn). maxInt = never.
    stop_hook_turn: u64 = std.math.maxInt(u64),
    /// Nanoseconds the user spent deciding this turn (permission and
    /// question dialogs), accumulated at the two wait choke points and
    /// stored atomic because the paint thread's clock reads it while the
    /// worker writes. The turn clocks subtract it: a minute spent reading a
    /// permission prompt is not a minute of work, and a summary that counts
    /// it as one lies about how long the turn took.
    user_wait_ns: std.atomic.Value(i64) = .init(0),
    /// ESC stopped the turn in flight. The face says `warn` until the next turn
    /// starts: a cancelled harness did not finish, and `done` would be a lie.
    cancelled: bool = false,
    /// Time until the FIRST token of the last stream (ms), and whether the
    /// stream in progress already has text.
    ///
    /// This is the number that separates "the model is slow" from "the network
    /// is slow", and the one that shows most when the prompt is long: with an
    /// 8 s TTFT and then 200 tok/s, the wait is the model's; with an 8 s TTFT
    /// and then 2 tok/s, it's something else. Before only the TOTAL clock was
    /// shown, which tells you nothing.
    ttft_ms: u64 = 0,
    ttft_pending: bool = false,

    /// The app's `Io`, for the clock. Tests build a Model without an app, so it
    /// is stored apart from `agent.io_global` and with a flag: reading an
    /// uninitialized `Io` is using garbage as a vtable.
    io: std.Io = undefined,
    io_ready: bool = false,

    /// Workers in flight (chat and model download).
    ///
    /// Threads are spawned with `detach`, so nobody joins them. Without this
    /// counter, on exit `app.deinit()` destroyed the `Io` while a worker was
    /// still inside `io.async` → use-after-free and segfault in
    /// `Threaded.cancelThreads`. `waitWorkers` lets them finish BEFORE the
    /// teardown.
    workers: std.atomic.Value(usize) = .init(0),

    /// Back-pointer to the owning Session, so scroll-state changes are
    /// persisted for resume. Set by agent.zig on create/resume; null in tests.
    session: ?*session_mod.Session = null,

    /// `/` command autocompletion: visible + selection.
    ac: Autocomplete = .{},
    /// Screen row where the autocomplete popup starts, recorded by the draw
    /// and read by the mouse (the popup's position depends on the composer's
    /// height, which only the layout knows).
    ac_top: u16 = 0,

    /// Ctrl+P modal palette (commands and models in two columns).
    pal: palette.Palette = undefined,
    /// Size of the last painted frame.
    ///
    /// A mouse event carries a screen cell and nothing else: the modal's box is
    /// computed FROM the terminal size, so hit-testing it needs the size the
    /// user is looking at. Stored at draw time because that is the only place
    /// the size is known (the event handler gets no `DrawContext`).
    frame_w: u16 = 0,
    frame_h: u16 = 0,
    /// Models the worker has downloaded and that have not been painted yet.
    ///
    /// The worker CANNOT fill the palette directly: the UI thread draws it
    /// without a lock (the lock only covers the history), and touching both at
    /// once brought the app down with a segfault. The worker leaves the models
    /// here and draw picks them up; the handover goes through the lock, so
    /// there is no race.
    pending_items: ?[]palette.Item = null,
    pal_inited: bool = false,
    catalog_request_id: usize = 0,
    catalog_notice_buf: [160]u8 = undefined,
    catalog_notice_len: usize = 0,

    /// Streaming state: the assistant's last paragraph is still open.
    streaming: bool = false,
    stream_buf: std.ArrayList(u8) = .empty, // gpa-owned
    /// ZODE_CRASH_TEST: panic inside the draw path (alt screen active), to
    /// exercise the panic handler with something real to restore.
    crash_test: bool = false,
    /// No tools for the rest of this turn: used by the ceiling turn, where
    /// the model is asked for its final word with every tool removed from
    /// the schema.
    deny_all_tools: bool = false,
    /// The exit gate refused the turn until its limit. The turn still gets a
    /// closing no-tools call, so it ends with the model's own summary instead
    /// of a harness note the model never read.
    gate_exhausted: bool = false,
    /// Which pipeline stage is active right now: "explorer", "investigator",
    /// "implementer", "tester", "reviewer", or null when not in a pipeline.
    /// Zo paints this so the user always knows what the harness is doing.
    pipeline_stage: ?[]const u8 = null,
    /// Phase 32: three-way verify counts from a verify-role subagent report.
    /// Painted in the activity strip as "N found · N verified" (refuted hidden
    /// at zero). Empty counts read as "setting up", never "0 findings".
    verify_counts: verifycounts.Counts = .{},
    verify_phase: verifycounts.Phase = .setting_up,
    verify_counter: verifycounts.Counter = .{},
    /// How many times the harness has nudged the model to implement instead of
    // just exploring. Reset each turn; bounded to avoid endless nudges.
    implementation_nudges: u8 = 0,
    /// How many times the harness has nudged the model after an empty reply.
    // Reset each turn; bounded to avoid endless nudges.
    empty_reply_nudges: u8 = 0,
    /// How many times this turn was continued after the provider cut the reply
    /// at its output limit. Bounded so a provider that always truncates cannot
    /// spin the loop forever.
    truncation_continuations: u8 = 0,
    /// Max-output escalation spent this turn: the first truncation raises
    /// the request cap (see `output_cap_override`) before plain resume
    /// continuations are spent. Reset per turn.
    max_output_escalated: bool = false,
    /// Iterations since the last todo/task-graph write. At 10 the loop
    /// re-injects the open plan/task list (the model forgets its own list
    /// over a long turn). Reset by execToolCalls on todo/task writes.
    iters_since_task_write: u8 = 0,
    /// Elapsed-threshold footer tips shown this turn (30s side-question,
    /// 30min context-clear). Reset by streamStart.
    tip30_shown: bool = false,
    tip30m_shown: bool = false,
    /// Per-turn output cap override (0 = provider/model default). Set by
    /// the truncation escalate; read when the request body is built.
    output_cap_override: u32 = 0,
    /// Set true when a real allocation failure stopped stream_buf growth.
    stream_truncated: bool = false,

    /// There is work pending to paint (the worker enqueued text). The .tick
    /// handler reads it to know whether it must keep asking for frames:
    /// without this the UI only repaints when the user presses a key.
    dirty: bool = false,
    tick_armed: bool = false,
    /// The worker asks for a frame with this. It lives outside the lock on
    /// purpose: it is the only signal the TUI thread can read without taking
    /// the model lock (which the worker may hold in `requestPermission`).
    redraw_requested: std.atomic.Value(bool) = .init(false),
    /// Bytes of reasoning received so far in this turn. The worker writes it,
    /// the draw reads it: an atomic keeps the footer honest without letting the
    /// worker touch the paragraph tree (which would be a use-after-free).
    reason_live_chars: std.atomic.Value(usize) = .init(0),
    /// Reasoning paragraphs start COLLAPSED: the header says a model thought,
    /// the body is one alt+t away. Long reasoning used to bury the answer.
    reasoning_expanded: bool = false,

    /// First history line on screen, in ABSOLUTE terms. This is an ANCHOR, not a
    /// distance from the bottom: that is the difference between being able to
    /// read while the model writes and not being able to.
    ///
    /// It used to be `scroll: usize` meaning "0 = bottom, N = N lines up", which
    /// was broken twice over (see `computeVisible`): the offset kept growing
    /// past the top with no visible effect, and because `first = max_offset -
    /// scroll` is itself bottom-relative, every new line moved the view.
    anchor: usize = 0,
    /// The top of the view as (paragraph, lines into it), which is what `anchor`
    /// is DERIVED from every frame.
    ///
    /// Why not just the line number: a paragraph's height is an ESTIMATE until it
    /// has been parsed, and parsing replaces the estimate with the real height.
    /// An absolute line index therefore means one thing before the parse and
    /// another after, so the view jumped by however many rows the estimate was
    /// off by — in the middle of a scroll, which is exactly where a jump is least
    /// welcome. With (paragraph, offset) the correction lands on some paragraph
    /// and the line is recomputed from the corrected heights, so the text under
    /// your eyes stays put.
    anchor_para: usize = 0,
    anchor_off: usize = 0,
    /// Pinned to the bottom. When true the draw ignores `anchor` and shows
    /// `max_offset`, which is what makes new text follow you down.
    follow_bottom: bool = true,
    /// The number of paragraphs that existed when the reader scrolled AWAY
    /// from the bottom.
    ///
    /// It is the baseline for the "N new" counter: everything appended after
    /// this point is what the reader has not seen. The reference implementation
    /// counts the same thing and calls it the unseen divider.
    unseen_base_para: usize = 0,
    /// Next read/search group id (0 means ungrouped, so ids start at 1).
    next_group_id: u32 = 1,
    /// Whether the reader is away from the bottom right now.
    ///
    /// It is a separate flag and not `!follow_bottom`, because the flag also
    /// has to be true when the reader was away and the new text ARRIVED: the
    /// counter must keep counting while the reader reads, not reset because
    /// the view did not move.
    was_away: bool = false,
    /// Which paragraph the cached divider state belongs to (see
    /// layoutWindow): the baseline para index + whether its cached parse
    /// included the divider row. A flip evicts that parse.
    divider_cache_para: usize = std.math.maxInt(usize),
    divider_cache_shown: bool = false,
    /// What the LAST frame painted, published for the `↓ N` indicator and for
    /// the tests. `max_offset - first_visible` is what has to be shown to the
    /// user: the raw offset used to be shown, debt included.
    first_visible: usize = 0,
    max_offset: usize = 0,
    /// Lines of the live paragraph in the last frame. The key handlers do not
    /// know how many it has (only the draw measures it), but they need it to
    /// clamp the anchor: without this a `PageUp` before the first frame would
    /// not move anything.
    live_h: usize = 0,
    /// Columns the history was last laid out with (width minus the margin).
    /// `estHeight` needs it to estimate a WRAPPED height, and without it the
    /// estimate was the height of an infinitely wide terminal.
    wrap_w: u16 = 80,
    /// History rows in the last frame. The key handler uses it to jump a
    /// PAGE (the whole window) instead of a fixed number: with 5 fixed, in a
    /// tall terminal PageUp barely moved anything.
    hist_rows: usize = 10,
    scrollbar_dragging: bool = false,

    /// The prompt rail as it was PAINTED: the right-margin dots, newest at the
    /// bottom.
    ///
    /// Written by the draw and read by the mouse handler, for the same reason
    /// as `selectable_width`: the draw is the only place that knows the frame's
    /// width and the track's height, and the dot the pointer is over has to be
    /// the dot that was painted there. `null` hover = the pointer is not on the
    /// rail.
    prompt_dots: [timeline_max_dots]PromptDot = undefined,
    prompt_dot_len: usize = 0,
    prompt_dot_col: u16 = 0,
    prompt_dot_hover: ?usize = null,
    /// Prompt rail dots on the right margin (`/dots on|off`). ON by default:
    /// with fewer than two prompts it hides itself, so the only conversations
    /// that pay for it are the ones it can help. A dot jumps back to its
    /// prompt on click.
    show_prompt_dots: bool = true,

    /// Paragraph cache: 1 arena per closed paragraph, with the lines ALREADY
    /// wrapped at the current width. Invalidated on width change; frees the
    /// oldest ones as it grows.
    seg_cache: std.ArrayList(CachedPara) = .empty,
    /// Height in LINES of each history paragraph, in the same order as
    /// `paras`. It always lives (8 bytes per paragraph) even when its cells
    /// are out of the window: that is what makes it possible to compute the
    /// scroll offset over the WHOLE history without having everything
    /// parsed, and it enables the Phase 6 byte-based pruning without
    /// reparsing the world on rehydrate. What has not been measured yet has
    /// an estimate (see `ensureParaHeights`), replaced by the exact one when
    /// it is parsed.
    para_heights: std.ArrayList(usize) = .empty,
    /// Segment tree over paragraph heights: long-history scroll queries are
    /// logarithmic instead of scanning every paragraph on every frame.
    height_tree: std.ArrayList(usize) = .empty,
    height_tree_capacity: usize = 0,
    cache_width: u16 = 0,
    /// Index of the first paragraph whose layout is invalidated (Ctrl+R
    /// expands a tool in-place). `null` = cache is up to date.
    cache_from: ?usize = null,

    /// Last tool call executed, to expand it with Ctrl+R.
    last_tool: ?ToolMemo = null,
    /// Active hunk selection for the last diff (UI navigation, Phase 3).
    hunk_nav_para: ?usize = null,
    hunk_nav_idx: ?usize = null,

    /// The footer's legend, in a fixed buffer.
    status_buf: [160]u8 = undefined,
    status_len: usize = 0,
    scroll_bottom_row: u16 = 0,
    scroll_bottom_start: u16 = 0,
    scroll_bottom_end: u16 = 0,
    selectable_text: std.ArrayList(u8) = .empty,
    selectable_map: std.ArrayList(usize) = .empty,
    selectable_rows: u16 = 0,
    selectable_width: u16 = 0,
    /// Screen-to-buffer map for the composer, published by `drawInput` and
    /// read by the click handler. Byte offsets into the displayed text, never
    /// parsed back out of rendered cells.
    input_top_row: u16 = 0,
    input_rows: usize = 0,
    /// A mouse drag that started inside the composer is in progress: the
    /// press anchored the caret and the drag extends the painted selection.
    input_selecting: bool = false,
    /// Last left press, for double/triple click: the same cell within 400 ms
    /// counts up (word, then line), any other cell starts over.
    click_count: u8 = 0,
    click_ms: u64 = 0,
    click_row: i32 = -1,
    click_col: i32 = -1,
    input_row_starts: [8]usize = undefined,
    input_row_ends: [8]usize = undefined,
    input_text_start: usize = 0,
    selection_start: ?SelectionPoint = null,
    selection_end: ?SelectionPoint = null,
    selecting_text: bool = false,
    /// Non-zero while a drag sits near a viewport edge; the tick applies it.
    selection_edge_dir: i8 = 0,
    /// Kind the status was composed with (to color the face).
    status_kind: StatusKind = .idle,
    status_kind_set: bool = false,
    /// Animated mascot state: the kind, and when its track started (ms).
    mascot_animator: mascot.Animator = .{},
    /// The face that is ON SCREEN: its cells and its lean.
    ///
    /// The tick cannot know whether to paint without this: an idle face changes
    /// eleven times in 7.9 s and the tick fires in between, so "paint because
    /// there is an animation" would repaint the whole transcript fifteen times
    /// per beat. Comparing the CELLS (and not the frame index) also skips the
    /// repaint between two beats that draw the same `( o o )`.
    face_painted: bool = false,
    face_painted_text: [7]u8 = undefined,
    face_painted_dx: u8 = 0,

    /// Phase 4 (Zode Motion): motion accessibility/performance controls.
    /// `no_animation` disables decorative/continuous motion and renders final
    /// states immediately. `reduced_motion` keeps essential status changes but
    /// avoids continuous motion (e.g. mascot lean/jitter loops). Correctness
    /// and responsiveness take priority over motion.
    reduced_motion: bool = false,
    no_animation: bool = false,
    motion_tick_count: u64 = 0,
    mascot_motion_repaints: u64 = 0,

    /// Phase 5 (Workbench): presentation-only workspace view mode.
    /// This is a UI layer over shared runtime state; it must not change agent,
    /// session, permission, or tool execution behavior.
    view_mode: ViewMode = .normal,
    /// Presentation only: tool/diff/reasoning chatter is kept in structured
    /// state but folded out of the transcript until the user asks for it
    /// (Ctrl+R for the last tool result, /diff for diffs, alt+t for reasoning).
    quiet_output: bool = false,
    /// Compact transcript: the two-line tool timeline stays visible (as in
    /// Claude Code), while diffs, reasoning and full results stay folded.
    /// `ZODE_VERBOSE_OUTPUT=clean` turns these lines off as well.
    tool_lines_visible: bool = true,

    /// Permission dialog (fixed buffers, no churn between threads).
    perm_tool: [64]u8 = undefined,
    perm_tool_len: usize = 0,
    perm_detail: [384]u8 = undefined,
    perm_detail_len: usize = 0,
    /// First wrapped row of the command shown in the dialog. Presentation-only
    /// state: scrolling never changes the permission decision.
    perm_detail_scroll: usize = 0,
    /// Which answer ↑/↓/Enter will send. An ANSWER, not a row index: the list
    /// of visible options changes with sandbox/always availability, and a
    /// stale index could point at a hidden (therefore trap) option. Starts on
    /// deny, so Enter without reading the command never approves it.
    perm_focus: PermAnswer = .deny,
    /// Clickable spans of the options row, recorded by the draw and read by
    /// the mouse: the dialog's layout depends on the wrapped detail text, so
    /// recomputing it in the event handler would be a second copy that drifts.
    perm_hit: PermHit = .{},
    perm_active: bool = false,
    /// The rule that matched and caused this permission question.
    ///
    /// Shown as its own line in the dialog so the user sees WHY they are
    /// being asked ("your rule `Write(.git/**) deny` blocks this"), not just
    /// a blind "may I run this?".
    perm_rule: [128]u8 = undefined,
    perm_rule_len: usize = 0,
    /// The rule the "Always allow" option would remember.
    ///
    /// It is shown IN the dialog, because the user is answering "allow this
    /// command from now on?" and the answer has to name what it is: "always
    /// allow" alone says nothing about what is being remembered.
    perm_suggestion: [96]u8 = undefined,
    perm_suggestion_len: usize = 0,
    /// Whether the open dialog offers "Always allow".
    ///
    /// It is false for the questions that must not become a standing
    /// permission (a write into `.git/`), and the "A" key does not answer
    /// them: the option is not on the table, so the key is not a key.
    perm_allow_always: bool = true,
    /// Whether the open dialog offers "run in sandbox" (Phase 25).
    ///
    /// True for a flagged `bash` command when a sandbox (bwrap/firejail) is
    /// installed: the sandbox is a real alternative to running with full
    /// permissions, so the dialog is not the only answer.
    perm_sandbox_available: bool = false,
    perm_answer: PermAnswer = .none,
    /// The dialog's OWN lock, separate from the history's `spin` (1.7).
    ///
    /// Before, the worker waited for the user with
    /// `while(true) { yield; lock; read; unlock }` over the HISTORY lock.
    /// That burns a whole core for the 30 s you take to decide, and makes
    /// EVERY lock acquisition in the UI a failed `yield`: the permission
    /// dialog degraded the whole app, not just the worker.
    ///
    /// Here the lock only protects state (held for microseconds) and the wait
    /// is SLEEPING with a growing `nanosleep`. `std.Io.Condition` is not used
    /// because it needs an `Io` and the tests build the Model without an app.
    perm_mutex: std.atomic.Mutex = .unlocked,

    // ── `ask`: the model asks the user ───────────────
    //
    // The worker parks HERE while the user reads a question. That is the whole
    // design and it is the same shape as the permission dialog (own lock,
    // sleeping wait, epoch to wake up), but it is NOT the permission dialog:
    // permission asks yes/no about a command that is about to run, while `ask`
    // asks the one question that decides what gets built at all.
    //
    // It has its own lock and its own buffers, and NOT a `std.Io.Condition`,
    // because the tests build a Model without an app and there is no Io to
    // condition on (the same reason `perm_mutex` is there).
    ask_mutex: std.atomic.Mutex = .unlocked,
    ask_active: bool = false,
    /// The question, its header and its options: OWN COPIES (gpa).
    ///
    /// They come from the worker's arena, which dies at the end of `runOneTurn`.
    /// A slice kept in `pending` that points at that arena is read by the
    /// renderer after the memory is gone: this is the `&[_]u8{c}` bug family,
    /// the sixth appearance.
    ask_question: ?[]u8 = null,
    ask_header: ?[]u8 = null,
    ask_options: std.ArrayList([]u8) = .empty,
    /// The answer, once there is one. `null` = not answered yet.
    ask_answer: ?[]u8 = null,
    /// Nobody answered within this: the worker stops waiting and tells the model
    /// to decide on its own.
    ///
    /// Without this the worker stays parked FOREVER, and a parked worker with
    /// nothing painting it is exactly the "the app froze" bug that took a whole
    /// afternoon to find. Five minutes is long enough that nobody who is there
    /// hits it, and short enough that an AFK user does not come back to a turn
    /// that quietly did nothing.
    ask_started_ns: i128 = 0,
    /// Answer is being typed in the input box (the "Other" path).
    ask_typing: bool = false,
    /// Which row of the panel's option list is highlighted.
    ///
    /// The list is `ask_options` plus a final "Other" row, so `ask_sel ==
    /// ask_options.items.len` is "Other", not out of range. Kept here instead of
    /// in the modal picker because the PANEL is the list now: with at most five
    /// options (`ask.max_options`) a filter-and-scroll picker was a widget with
    /// a scrollbar for a menu that cannot scroll, drawn on top of the question.
    ask_sel: usize = 0,
    /// Screen rows of the ask menu's clickable rows, recorded by the draw and
    /// read by the mouse handler (index i = option i, the "Other" row is
    /// `ask_options.len`). The draw owns the layout; recomputing it in the
    /// event handler would be a second copy that drifts.
    ask_hit: AskHit = .{},
    /// Fixed buffer for `askTitle` (see the comment there).
    ask_title_buf: [48]u8 = undefined,
    ask_title_len: usize = 0,
    /// How many questions this turn has asked (`ask` gives up after
    /// `max_asks_per_turn`).
    asks_this_turn: usize = 0,
    /// Read-only mode: write/edit/bash come back as tool_results instead of
    /// running. See `/ask`.
    read_only: bool = false,
    /// Accept-edits: write/edit/rename run without a dialog, bash still
    /// asks. See `/mode`; `agent.currentPermMode()` is what the status
    /// bar reads, these two fields only mirror it for the draw.
    accept_edits: bool = false,
    /// Background jobs (see `bgproc.zig`): id, how many were started, whether
    /// ESC has been pressed since the last one.
    bg: bgproc.Registry = .{},
    /// Images a `read` left behind, waiting to go on the next user message.
    ///
    /// Cleared as soon as the message goes out: an image is worth seeing once, and
    /// keeping the base64 would make this the largest thing in the process after a
    /// session with a few screenshots. It is NOT cached and NOT persisted for the
    /// same reason — and because a cached image prefix is a permanently uncacheable
    /// tail on every subsequent iteration.
    pending_images: images_mod.Pending = .{},
    /// Images the USER staged for the message being typed (Ctrl+V off the
    /// clipboard). They move to `pending_images` at submit and die with a
    /// Ctrl+C'd draft: a staged image belongs to the text it was pasted next
    /// to, and the two must never disagree about what is being sent.
    draft_images: images_mod.Pending = .{},
    /// Ctrl+S stash. The image struct is MOVED in and out (no deep copy): both
    /// sides hold gpa-owned paths, so exactly one side frees them.
    stashed_text: ?[]u8 = null,
    stashed_images: images_mod.Pending = .{},
    /// While a config/report command runs, its `.info` lines are collected here
    /// and shown in one read-only picker instead of N transcript paragraphs.
    /// Text at the moment Esc dismissed the autocomplete popup. While the
    /// buffer still equals this, edits must NOT re-open it.
    ac_suppressed_token: ?[]const u8 = null,
    chrome_capture: bool = false,
    chrome_lines: std.ArrayList([]const u8) = .empty,
    /// Heights as they were before entering focus mode, so leaving it restores
    /// the EXACT layout instead of re-estimating from `known_lines` (which the
    /// first focus frame had already changed).
    normal_heights: std.ArrayList(usize) = .empty,
    /// The automatic typecheck the harness starts after a write tool touches code.
    ///
    /// It is a struct and not three fields because the headless runner keeps one on
    /// its stack (`agent.AutoCheck`), and the automatic check used to exist only here
    /// — so `zode --chat`, the runner every pty test and measurement drives, edited
    /// code and never compiled it. One implementation, two owners.
    auto_check: agent.AutoCheck = .{},
    /// Which files the agent has already read, and which of those are STILL in the
    /// context (see `readcache.zig`).
    ///
    /// In the `Model` and not a module global for the same reason as `bg`: the
    /// tests build their own `Model`s, and two of them must not share a cache that
    /// says "you already have this file". Fixed buffers inside, so there is
    /// nothing to deinit.
    reads: readcache.Cache = .{},
    /// The files the agent has WRITTEN to, this session (`/files`).
    ///
    /// The read cache knows what the model has READ; a file that was written
    /// and never read is not in it at all. This is the other half of "what is
    /// the model looking at", and it is a fixed table inside the `Model`: no
    /// allocator, nothing to deinit, and it dies with the session.
    changed: filesview.Changed = .{},
    /// File paths that already emitted a compact card in the current turn.
    turn_file_cards: filesview.Changed = .{},
    /// Last file path that produced a file-diff card/change event (session-scoped).
    /// Used by explicit file navigation/copy actions (no rendered-string parsing).
    last_changed_file: [filesview.path_max]u8 = undefined,
    last_changed_file_len: u16 = 0,
    /// File intelligence timeline: structured file-change entries (card + diff)
    /// for focus/actions/navigation. Runtime-owned; never inferred from rendered UI.
    file_intel: [max_file_intel]FileIntelEntry = @splat(.{}),
    file_intel_len: usize = 0,
    file_focus: ?usize = null,
    /// Turn-scoped baseline content for honest net diffs: first edit stores the
    /// "before" content, subsequent edits diff against that baseline.
    net_baselines: [max_net_baselines]NetBaseline = @splat(.{}),
    net_baselines_len: usize = 0,
    net_baselines_bytes: usize = 0,
    /// A `bash` command that was NOT read-only ran in this session.
    ///
    /// A command is a string and not a list of files, so the files it changed
    /// are not knowable. `/files` says so instead of implying that the changed
    /// list is complete.
    bash_may_write: bool = false,
    /// The session's task graph (`task_create`/`task_get`/`task_list`/
    /// `task_update`/`task_stop`).
    ///
    /// In the `Model` for the same reason as `bg` and `reads`, and bound to the
    /// session's file by `agent.bindTasks` (which compares the path, so `/new` and
    /// `--resume` rebind by themselves). The `gpa` is set from the model's allocator
    /// in `init`: the default is `page_allocator`, which is merely WRONG rather than
    /// a garbage vtable — see `taskstore.Store.gpa`.
    tasks: taskstore.Store = .{},
    /// The active team (Phase 20). Team equals TaskList: the roster and
    /// mailboxes live here, while the shared work list is `tasks` above.
    team: team_mod.Team = .{ .gpa = std.heap.page_allocator },
    /// Phase 19: recurring prompts for this project (sidecar next to the
    /// session) and the periodic-tick state (off by default).
    schedule_store: schedule_mod.Store = .{},
    tick_state: tick_mod.State = .{},
    /// Bench counters for `/bench`.
    bench: bench_mod.Stats = .{},
    /// Phase 37: recent /proc memory samples for leak detection. Fixed ring,
    /// no allocator, so the UI thread can read while a worker pushes.
    diag_monitor: diag_mod.Monitor = .{},
    diag_seq: usize = 0,
    /// When the automatic cache prune last ran (ms clock), so a big RSS does
    /// not re-clear the render cache on every tick.
    last_prune_ms: u64 = 0,
    /// A turn has run since the last notification: the tick fires one
    /// notification when the work stops and nothing is queued behind it.
    notify_armed: bool = false,
    /// `ZODE_TUI_HISTORY_MAX` (bytes, 0 = keep everything). The in-memory
    /// transcript is the one thing that grows with the SESSION, not with the
    /// draft, so a very long session can opt into dropping its oldest
    /// paragraphs from the VIEW while the session file keeps every byte.
    history_cap: usize = 0,
    history_cap_resolved: bool = false,

    /// Spinner (counters, no alloc).
    busy: bool = false,

    /// Tool in progress. It is what keeps a 30s `bash` from looking like a
    /// hung app: while it is set, a `⎿ ⠋ running 12.3s` line is drawn BELOW
    /// the tool header, and it is repainted every frame with the clock.
    ///
    /// There can only be one: the turn's tools run in series.
    tool_run: ?ToolRun = null,

    /// Results of the `!` commands the user ran, from their worker to the draw.
    ///
    /// They CANNOT run on the UI thread: `submitInput` is called from the event
    /// handler, and a foreground command blocks it for as long as it runs, which
    /// is the frozen-app bug this repo has paid for several times. It is the
    /// `pending` pattern: the worker enqueues, the DRAW drains, and the session
    /// append happens in the drain because the session is not thread-safe.
    shell_out: std.ArrayList(ShellOut) = .empty,

    /// ── modal picker (arrows + filter, opencode style) ──
    picker_items: std.ArrayList(PickerItem) = .empty,
    picker_filtered: std.ArrayList(usize) = .empty, // visible indices
    picker_query: [64]u8 = undefined,
    picker_query_len: usize = 0,
    picker_title: [64]u8 = undefined,
    picker_title_len: usize = 0,
    picker_sel: usize = 0,
    picker_scroll: usize = 0,
    picker_active: bool = false,
    picker_tag: u32 = 0,
    picker_cb: ?PickerCb = null,
    /// The index flavour of the callback (see `PickerCbIdx`).
    picker_cb_idx: ?PickerCbIdx = null,
    /// Called when the picker is closed with ESC.
    picker_cancel_cb: ?PickerCancelCb = null,

    /// Paths of sessions for the `/session` picker, aligned with the items.
    /// Owned by gpa; freed on deinit and before each new picker open.
    session_picker_paths: std.ArrayList([]const u8) = .empty,
    /// The session picker's canonical entries, gpa-owned with duplicated strings,
    /// so the picker can re-search them on every keystroke (Phase 29.5).
    session_picker_entries: std.ArrayList(sessionindex.Entry) = .empty,
    /// Paths of sessions that matched semantically (tier 3, Phase 29.5).
    /// Owned by gpa; freed on deinit and before each new picker open.
    session_picker_semantic_results: std.ArrayList([]const u8) = .empty,
    /// Seconds since epoch when the picker query last changed. Used to debounce
    /// the expensive tier-2 (transcript) search of the sessions picker:
    /// tier-1 (title) always runs instantly; tier-2 only runs after the user
    /// pauses typing for `picker_transcript_debounce_s` (Phase 29.5).
    picker_query_changed_at: i64 = 0,
    /// Semantic search mode (tier 3, Phase 29.5). When active, the picker
    /// delegates to the `task` subagent (effort low, depth 1, 24k budget)
    /// instead of local fuzzy matching. Requires network/LLM to actually run.
    session_picker_semantic: bool = false,
    /// Whether a semantic search is currently in flight. Shown as "Searching…"
    /// in the picker footer (where the shortcuts hint normally is).
    session_picker_semantic_searching: bool = false,
    /// Scope for the session/resume picker (29.4): .project = this project (default),
    /// .all = all projects under the sessions dir, .branch = this git branch when known.
    session_picker_scope: enum { project, all, branch } = .project,
    /// In-place session preview (29.4): shows focused session content with the
    /// live markdown renderer styles, never a summary. Lazily loaded.
    session_picker_preview: bool = false,
    session_picker_preview_path: ?[]u8 = null,
    session_picker_preview_lines: std.ArrayList([]u8) = .empty,
    /// Called when F2 is pressed on a picker item (for renaming).
    picker_rename_cb: ?PickerCb = null,
    /// The session path being renamed (for the sessions picker).
    picker_rename_target: ?[]u8 = null,

    // ── modal diff viewer (33.18) ──
    diff_viewer_active: bool = false,
    diff_viewer_sel: usize = 0,
    diff_viewer_scroll: usize = 0,
    /// Presentation-only: render the diff in two columns instead of one.
    diff_side_by_side: bool = false,
    /// Every tool result, not just the last one, can be expanded. `last_tool`
    /// keeps Ctrl+R's meaning; this registry lets alt+R open ANY result in the
    /// transcript. There is no mouse target on tool rows: the key is the path.
    tool_memos: std.ArrayList(ToolMemo) = .empty,
    /// Hunk indices folded in the diff viewer. Structured state, never parsed
    /// back out of the rendered text. `f` toggles the hunk under the cursor.
    folded_hunks: std.ArrayList(usize) = .empty,
    /// Line cursor over the VISIBLE rows of the diff content (fold included).
    diff_line_sel: usize = 0,
    /// In-diff search query and whether its prompt owns the keys.
    diff_search: [64]u8 = undefined,
    diff_search_len: usize = 0,
    diff_search_active: bool = false,
    /// Long-lived arena for the analyzed rows: a multi-thousand-line diff is
    /// parsed when the file changes, not on every frame.
    diff_arena: std.heap.ArenaAllocator,
    diff_view: diffrows.View = .{},
    diff_view_para: ?usize = null,
    diff_view_len: usize = 0,
    /// Geometry of the last painted content area, for the mouse.
    diff_view_top: u16 = 0,
    diff_view_rows: usize = 0,
    diff_view_scroll: usize = 0,
    diff_view_total: usize = 0,

    // ── transcript search (33.13) ──
    search_bar_active: bool = false,
    search_query_buf: [128]u8 = undefined,
    search_query_len: usize = 0,
    search_matches: std.ArrayList(usize) = .empty, // paragraph indices
    search_current: usize = 0,
    search_has_query: bool = false,

    // ── per-message targeting (33.12) ──
    message_target_para: ?usize = null,

    // ── transcript screen (33.4) ──
    transcript_view_active: bool = false,
    transcript_view_scroll: usize = 0,
    transcript_view_show_all: bool = false,

    // ── `/copy` ──────────────────────────────────────────────────────────
    //
    /// The text waiting to go to the clipboard as OSC 52.
    ///
    /// It goes through the RENDER (vaxis writes the escape sequence with the
    /// frame), never straight to the tty: a sequence written outside the
    /// render is a sequence the next frame paints over, and on a terminal that
    /// does not implement OSC 52 it is a wall of visible `^[]52;c;…`.
    copy_pending: ?[]u8 = null,

    /// `/copy` remembers this for the session: "always copy the full
    /// response". A picker that reappears identically teaches the user it is
    /// broken.
    copy_always_full: bool = false,

    /// What the `/copy` picker needs while it is open (owned).
    copy_ctx: ?copytext.Ctx = null,

    /// History paragraph that `seg_cache.items[0]` corresponds to.
    /// The cache is a WINDOW `[cache_lo, cache_lo + len)`, not a queue: that is
    /// why the history indices and the cache indices differ and you have to be
    /// careful when mixing them.
    cache_lo: usize = 0,

    /// Iterations of the layout loop of the last frame, and whether the safety
    /// cap was hit.
    ///
    /// The cap exists so that a regression in the loop (which before never
    /// terminated above `max_cached_paras` paragraphs) HANGS A TEST AND NOT THE
    /// APP: when it is exceeded, layout stops, leaves `layout_overflow` true,
    /// and the test fails in 1 s with a number instead of hanging until the
    /// kill.
    layout_iters: usize = 0,
    layout_overflow: bool = false,
    /// Monotonically increasing frame counter for LRU cache eviction.
    frame_counter: u64 = 0,
    /// Phase 41.8: cached render of the streaming paragraph. `live_src` is
    /// re-copied into `live_lines_arena` every time the text CHANGES, so the
    /// cached cells never point at a previous frame's arena.
    live_lines_arena: std.heap.ArenaAllocator = undefined,
    live_lines: []const PLine = &.{},
    live_hash: u64 = 0,
    live_width: u16 = 0,
    live_inited: bool = false,
    /// Toast notification: text shown when user copies to clipboard, and frames remaining.
    /// `copy_toast_buf` is Model-owned so the text slice stays valid across the
    /// frames the toast is drawn (a stack local here dangles - the `memaudit`
    /// stack-field-slice crash class).
    copy_toast_text: []const u8 = "",
    copy_toast_buf: [64]u8 = undefined,
    copy_toast_frames: u64 = 0,

    /// 33.9: transient notifications channel (absolutely positioned, no layout shift).
    notifications: [max_notifications]Notification = .{ .{}, .{}, .{}, .{} },
    notification_len: usize = 0,

    environ: ?*const std.process.Environ.Map = null,
    /// The model the footer shows, resolved ONCE and cached here.
    ///
    /// The row is `provider/model`, and it used to show nothing but the
    /// provider at the start of a session: `curAnswering()` is empty until the
    /// first turn, and the compiled providers carry no `default_model` on
    /// purpose (a name in the code stops existing the day the provider
    /// withdraws it). So for the first minute — the moment you are deciding
    /// whether to trust the app — the row answered "what am I talking to" with
    /// only half the answer.
    ///
    /// It is resolved from the provider's CACHED catalogue (never from the
    /// network: the draw runs at 60 fps and must not block on a socket), and
    /// re-resolved on `/provider` and `/model`. `0` means "not yet", not
    /// "empty", because "not yet" is the one that should look up again.
    status_model_len: usize = 0,
    status_model_buf: [128]u8 = undefined,
    /// The user's footer template (allocator-owned). Empty = the built-in
    /// right group. `setStatusline` is the one door that changes it.
    statusline_fmt: []u8 = &.{},
    /// Optional command; its first output line wins over the template. Runs on
    /// a detached thread at most every 2 s and is bounded to 1 s.
    statusline_cmd: []u8 = &.{},
    statusline_cmd_out: [256]u8 = undefined,
    /// Guarded by `statusline_cmd_mu`: the worker writes it, the draw reads it.
    statusline_cmd_out_len: usize = 0,
    statusline_cmd_mu: std.atomic.Mutex = .unlocked,
    statusline_cmd_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    statusline_cmd_last_ms: u64 = 0,
    /// Compact session cost for the footer, published by the worker at turn
    /// end. Computed ONCE from the cached price catalogue; the paint path only
    /// copies these bytes, so a 60 fps redraw never reads a file or races the
    /// tracker that the worker is still writing.
    status_cost_len: usize = 0,
    status_cost_buf: [24]u8 = undefined,
    /// This turn's declared ceiling, as one footer segment ("$0.42/$1.00 · 3m
    /// left"), published by the worker at each budget checkpoint. Empty when
    /// the turn declared no USD budget and no deadline: the footer does not
    /// grow a segment nobody asked for.
    status_budget_len: usize = 0,
    status_budget_buf: [48]u8 = undefined,
    /// The lazy resolve ran once already. Without it, every frame of a session
    /// with no catalogue on disk would open, parse and free a JSON file that is
    /// not there — a stat and two open attempts per frame, forever, for a value
    /// that can only change when the catalogue worker finishes (which resets
    /// this flag).
    status_model_tried: bool = false,
    /// What `/compact` set, or null to follow `ZODE_COMPACT`.
    ///
    /// It lives in the Model and not in a module global because the env map is what
    /// the other policies read and this one has to be changeable WHILE a session
    /// runs: the whole point of `/compact` is to answer "the budget is 40% and I do
    /// not want that", and an env var cannot be changed from inside the app.
    ///
    /// Null means "ask the environment", which is the default and what a fresh
    /// session does — so there is exactly one answer to "what is compaction doing"
    /// and it is `compaction.effectiveMode`, not this field on its own.
    compact_mode: ?compaction.Mode = null,
    /// One-shot instructions for the next tier-2 summary (`/compact now …`).
    /// Owned; consumed by the summarizer.
    compact_hint: []u8 = &.{},
    /// Set after the first frame so the startup probe can mark it once.
    boot_painted: bool = false,
    /// Set for the one iteration where the harness asks for a verdict.
    ///
    /// A flag and not an argument because `runOneTurn` builds the prompt from four
    /// places and threading a `bool` through all of them is how one of them gets
    /// missed. The draw does not read it.
    goal_checkpoint: bool = false,
    /// Set when the same tool call has now happened three times running.
    loop_repeated: ?[]const u8 = null,
    /// The objective of this turn, when `/goal` set one.
    ///
    /// In the Model and not a module global because the draw reads it every frame and
    /// the loop writes it from a worker; a global would need the same lock the plan
    /// already has and would be one more thing to get wrong.
    goal: goal_mod.Goal = .{},
    /// The repetition guard for this turn. Lives here and not in the worker because
    /// `runToolCall` is where a call is seen, and that is the only place that can see
    /// a call repeated.
    repeats: agent.Repeats = .{},

    pub const PermAnswer = enum { none, allow, allow_always, allow_sandbox, deny };

    /// Clickable spans of the permission dialog's options row. `answers[i]`
    /// is what a click on `x0[i]..x1[i]` at `rows[i]` decides.
    pub const PermHit = struct {
        rows: [4]u16 = @splat(0),
        x0: [4]u16 = @splat(0),
        x1: [4]u16 = @splat(0),
        answers: [4]PermAnswer = @splat(.none),
        n: usize = 0,
    };

    const CachedPara = struct {
        arena: ?*std.heap.ArenaAllocator, // owns the lines + cells
        lines: []const PLine,
        height: usize,
        /// History paragraph these lines belong to.
        ///
        /// MANDATORY since the cache is a WINDOW and not a queue: the old loop
        /// assumed `seg_cache.items[i]` corresponded to `paras.items[i]`, so
        /// evicting from the front made the indices stop lining up and —
        /// worse — the `while (cache.len < paras.len)` loop had no way to
        /// terminate (see `layoutWindow`).
        para_idx: usize,
        /// Last frame this entry was accessed (for LRU eviction).
        last_frame_used: u64 = 0,
    };

    /// Max paragraphs with cells in memory at once (the ones outside the
    /// window are re-parsed when you look at them again).
    /// Kept small (64) so a session with long tool outputs does not OOM:
    /// 64 × 1 MB cap = 64 MB worst case, not 128 × 10 MB = 1.28 GB.
    pub const max_cached_paras = 64;
    /// Paragraphs parsed beyond the TOP edge of the visible window.
    /// Without overscan, scrolling up evicts the paragraph that just left
    /// and re-parses it on the way back; with it, small upward scrolls are
    /// pure repaints of already-laid-out lines. Bounded by the same cap.
    pub const overscan_paras = 2;
    /// Bounded per-call result registry: the oldest memos are dropped so a
    /// long session cannot keep every full tool result alive at once.
    pub const max_tool_memos = 128;

    const SelectionPoint = struct { row: u16, col: u16 };

    pub const Para = struct {
        kind: md.Kind,
        /// Structured marker for a reasoning block. Never inferred from the
        /// rendered `◇ Thinking` string (that would be parsing UI text).
        reasoning: bool = false,
        /// Whether the FULL reasoning text is shown for this paragraph.
        reasoning_expanded: bool = false,
        /// Presentation only: this paragraph is execution chatter. It is kept
        /// in full (Ctrl+R, /diff, alt+t still work) but folded out of the
        /// transcript while quiet output is on.
        quiet_hidden: bool = false,
        /// The tool that produced this paragraph, structured state copied at
        /// push time ("" for non-tool paragraphs). Grouping decisions read
        /// this, never the rendered text.
        tool: []const u8 = "",
        /// Read/search group this paragraph belongs to (0 = ungrouped). A
        /// run of ≥3 consecutive read/search pairs collapses to its header;
        /// members stay in full behind the header until expanded.
        group: u32 = 0,
        /// This paragraph IS the group's one-line header (the first pair's
        /// header, rewritten to the group count when the group forms).
        group_header: bool = false,
        /// The group is expanded: members take their normal rows.
        group_expanded: bool = false,
        /// Set by an explicit reveal (Ctrl+R): wins over the default folding
        /// in clean/compact mode. A paragraph the user asked to see must get a
        /// real height in BOTH the layout tree and the paint loop.
        force_visible: bool = false,
        /// This paragraph is the first unseen one: its painted block starts
        /// with the inline unseen divider row. Set per-frame by the layout
        /// (see layoutWindow) from the reader's scroll state, never stored.
        unseen_divider: bool = false,
        /// The unseen count the divider names (valid when unseen_divider).
        unseen_count: u16 = 0,
        /// The text, or the COMPRESSED text when the paragraph is cold.
        ///
        /// See `is_cold`. A cold paragraph keeps its bytes as `zjsonl`
        /// compressed base64: still gpa-owned, still byte-exact, just ~10x
        /// smaller until something scrolls back into the window and rehydrates
        /// it. The reason it is compression and not "drop it and re-read it
        /// from the JSONL" is that NOT every paragraph has a session message
        /// behind it (tool headers, diffs, notices), so there would be nothing
        /// to re-read; compression loses nothing and needs no mapping.
        text: []const u8,
        base: ?md.Style = null,
        mood: ?vaxis.Style = null,
        /// Language of the content (only the diff uses it, to tokenize the body
        /// of each line). `""` = unknown.
        lang: []const u8 = "",
        /// Milliseconds since app clock when the paragraph became visible
        /// (drained to history). Used by Phase 4 motion for layout-neutral,
        /// deterministic reveal/entrance accents. 0 means "not recent / unknown".
        born_ms: u64 = 0,
        /// The paragraph is outside the window and `text` is compressed.
        is_cold: bool = false,
        /// Best known height in LINES: the exact one if the paragraph has been
        /// parsed, the best estimate otherwise.
        ///
        /// It lives HERE, in the paragraph, and not only in `para_heights`,
        /// because `clearSegCache` empties `para_heights` on every resize. With
        /// the height only in that list, a resize threw away every measurement
        /// and `ensureParaHeights` had to re-estimate from the text: for a
        /// compressed paragraph that text is base64 with no newlines at all, so
        /// the estimate was 1 line for a paragraph that takes 70. The total
        /// collapsed, `max_offset` with it, and the view jumped thousands of
        /// lines up (to the very top, banner included) on every resize.
        ///
        /// It is written in BOTH places that can know the height: `layoutOne`
        /// with the exact one, and `pruneCold` with whatever `para_heights`
        /// holds BEFORE the text turns into base64 (without that, compression
        /// would throw the height away with the newlines it was counted from).
        known_lines: usize = 0,
        /// Wrap width at which `known_lines` was measured (0 = never parsed).
        /// Overscan only extends over paragraphs measured at the CURRENT
        /// width: measuring a stale paragraph above the window rewrites the
        /// prefix sums under the anchor and the view drifts on resize.
        known_width: u16 = 0,
        /// Whether the WORD-level diff is painted for this paragraph.
        ///
        /// A diff row says THAT something changed; the word diff says WHAT.
        /// It is off for a collapsed preview: twelve rows of a bigger diff
        /// are a summary, and a word-level highlight inside a summary is
        /// confetti. The expanded diff has them.
        word_diff: bool = true,

        /// The paragraph's text, ready to be parsed. Rehydrates if needed.
        pub fn textLive(self: *Para, gpa: std.mem.Allocator) []const u8 {
            if (!self.is_cold) return self.text;
            // `max_out` generous on purpose: this only ever runs on text that
            // was OUR OWN compressed output, so it cannot be a decompression
            // bomb.
            const back = zjsonl.decompressInto(gpa, self.text, 64 << 20) catch return self.text;
            gpa.free(self.text);
            self.text = back;
            self.is_cold = false;
            return self.text;
        }
    };

    /// What the scrollback is holding, in bytes and in pieces.
    ///
    /// It exists because "6 MB" was a startup number quoted as if it were the
    /// number, and the number that decides whether a two-hour session is usable is
    /// the one nobody had: does it grow. `tools/ram_probe.py` measures the slope
    /// with a real model answering; this says WHERE the bytes are, so a slope can
    /// be attributed instead of guessed at.
    ///
    /// `hot_bytes` counts the paragraph text as it sits, and `cold_bytes` counts
    /// the COMPRESSED form `pruneCold` leaves behind — together they are the
    /// scrollback, and the ratio between them is what says whether the compression
    /// is doing its job.
    pub const RamReport = struct {
        paras: usize,
        hot: usize,
        cold: usize,
        hot_bytes: usize,
        cold_bytes: usize,
        cache_entries: usize,
        cache_arena_bytes: usize,
        read_cache_entries: usize,
        /// The process's own RSS, 0 where it cannot be read (a non-Linux target).
        rss_kb: usize,

        pub fn scrollbackBytes(self: RamReport) usize {
            return self.hot_bytes + self.cold_bytes;
        }
    };

    /// `VmRSS` from `/proc/self/status`, in KB. 0 when there is no `/proc`.
    ///
    /// It is here, next to the breakdown and not in a separate tool, because the
    /// interesting question is not "how much memory" but "how much of it is the
    /// scrollback": a total on its own says nothing about which part to fix, and
    /// the breakdown on its own does not say whether it is a lot.
    ///
    /// Read on demand and never cached: a cached RSS is wrong within a second, and
    /// this is a command the user types, not a per-frame value.
    pub fn selfRssKb() usize {
        if (@import("builtin").os.tag != .linux) return 0;
        // `std.posix` and not the `Io`: `/context` is a command, it runs on the UI
        // thread, and taking an `Io` for a 200-byte read would mean the caller has
        // to have one attached — which the tests deliberately do not.
        const fd = std.posix.openat(std.posix.AT.FDCWD, "/proc/self/status", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return 0;
        // `std.posix.close` does not exist in 0.16 (close takes an `Io`); the raw
        // syscall is under `system`, and this is the one place that wants it: a
        // 200-byte diagnostic read should not require the caller to own an `Io`.
        defer _ = std.posix.system.close(fd);
        var buf: [8192]u8 = undefined;
        const n = std.posix.read(fd, &buf) catch return 0;
        const text = buf[0..n];
        const key = "VmRSS:";
        const at = std.mem.indexOf(u8, text, key) orelse return 0;
        var i = at + key.len;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
        var v: usize = 0;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) v = v * 10 + (text[i] - '0');
        return v;
    }

    pub fn ramReport(self: *Model) RamReport {
        self.lock();
        defer self.unlock();
        var r = RamReport{
            .paras = self.paras.items.len,
            .hot = 0,
            .cold = 0,
            .hot_bytes = 0,
            .cold_bytes = 0,
            .cache_entries = 0,
            .cache_arena_bytes = 0,
            .read_cache_entries = 0,
            .rss_kb = selfRssKb(),
        };
        for (self.paras.items) |p| {
            if (p.is_cold) {
                r.cold += 1;
                r.cold_bytes += p.text.len;
            } else {
                r.hot += 1;
                r.hot_bytes += p.text.len;
            }
        }
        for (self.seg_cache.items) |e| {
            r.cache_entries += 1;
            if (e.arena) |a| {
                // `ArenaAllocator` does not report its used size; the buffer it
                // owns is the honest upper bound and it is what the process pays.
                r.cache_arena_bytes += a.queryCapacity();
            }
        }
        r.read_cache_entries = self.reads.liveEntries();
        return r;
    }

    /// Last tool call, so Ctrl+R can show its full result.
    /// Tool running right now. `pushToolStart` sets it and `pushToolDone`
    /// clears it; while it exists a clock line is drawn.
    const ToolRun = struct {
        name: []const u8,
        arg: []const u8,
        started_ns: i128,

        fn deinit(self: ToolRun, gpa: std.mem.Allocator) void {
            gpa.free(self.name);
            gpa.free(self.arg);
        }
    };

    const ToolMemo = struct {
        /// Index of the `.tool_res` paragraph in `paras`.
        para_idx: usize = 0,
        /// Full result, immutable (gpa-owned).
        result: []u8 = &.{},
        /// One-line text with the result (gpa-owned).
        summary: []u8 = &.{},
        /// Already expanded.
        expanded: bool = false,
        /// Language of the expanded result, in a fixed buffer: the memo
        /// outlives the tool run (whose argument the language came from), so
        /// a slice into that argument would dangle.
        lang_buf: [16]u8 = undefined,
        lang_len: u8 = 0,

        /// The diff this tool produced, when it was COLLAPSED into a preview.
        ///
        /// Both forms live here because the paragraph can only hold one of them
        /// at a time and Ctrl+R swaps between them. `null` = no diff of its own
        /// (a `read`, a `grep`), so Ctrl+R keeps doing what it always did.
        diff_para_idx: ?usize = null,
        diff_full: []u8 = &.{},
        diff_short: []u8 = &.{},
        diff_expanded: bool = false,
        /// File path associated with the diff (when known). Honest metadata for
        /// navigation/review context; never inferred from rendered text.
        diff_path: []u8 = &.{},

        fn lang(self: *const ToolMemo) []const u8 {
            return self.lang_buf[0..self.lang_len];
        }

        fn setLang(self: *ToolMemo, l: []const u8) void {
            const n = @min(l.len, self.lang_buf.len);
            @memcpy(self.lang_buf[0..n], l[0..n]);
            self.lang_len = @intCast(n);
        }

        /// Collapsible diff (Ctrl+R toggles between short/full).
        pub fn hasDiff(self: *const ToolMemo) bool {
            return self.diff_para_idx != null and self.diff_full.len > 0 and self.diff_short.len > 0;
        }

        /// Any diff text available for hunk navigation (collapsed or expanded).
        fn hasNavigableDiff(self: *const ToolMemo) bool {
            return self.diff_para_idx != null and self.diff_full.len > 0;
        }

        fn deinit(self: *ToolMemo, gpa: std.mem.Allocator) void {
            if (self.result.len > 0) gpa.free(self.result);
            if (self.summary.len > 0) gpa.free(self.summary);
            if (self.diff_full.len > 0) gpa.free(self.diff_full);
            if (self.diff_short.len > 0) gpa.free(self.diff_short);
            if (self.diff_path.len > 0) gpa.free(self.diff_path);
            self.diff_full = &.{};
            self.diff_short = &.{};
            self.diff_path = &.{};
            self.diff_para_idx = null;
        }
    };

    /// Frees a paragraph's own buffers (`text` and `lang`).
    ///
    /// Only the diff fills `lang`, and it is gpa-owned like `text` because it
    /// comes from the worker's arena. Freeing both together avoids the typical
    /// forget: if one is left behind, it is a leak per paragraph; if one is
    /// freed twice, it is a crash.
    fn freePara(gpa: std.mem.Allocator, p: anytype) void {
        gpa.free(p.text);
        if (p.lang.len > 0) gpa.free(p.lang);
        if (p.tool.len > 0) gpa.free(p.tool);
    }

    const Pending = struct {
        kind: md.Kind,
        reasoning: bool = false,
        quiet_hidden: bool = false,
        text: []const u8, // gpa copy, freed on drain
        /// Base style imposed on the paragraph. `null` = whatever `kind` says.
        base: ?md.Style = null,
        /// Zo's mood color: paints what is marked with `~…~` in the header.
        mood: ?vaxis.Style = null,
        /// Language of the content (see `Para.lang`). gpa-owned like `text`.
        lang: []const u8 = "",
        /// The producing tool's name (see `Para.tool`). gpa-owned like `text`.
        tool: []const u8 = "",
        /// Whether the WORD-level diff is painted (see `Para.word_diff`).
        word_diff: bool = true,
    };

    pub fn hasInput(self: *const Model) bool {
        return !self.ed.isEmpty();
    }

    /// Text OR a staged image is work in progress. Ctrl+C clears the draft
    /// first and exits only on the second press: with a staged image and an
    /// empty box the old `hasInput()` said "nothing to lose" and quit the app.
    /// Kept separate from `hasInput()` so history arrows and message targeting
    /// still treat an empty text box as empty even when an image is staged.
    pub fn hasDraft(self: *const Model) bool {
        return !self.ed.isEmpty() or !self.draft_images.isEmpty();
    }

    /// Appends the `[name] ` tags of the staged images to `out` (the same
    /// text the composer paints above the prompt).
    pub fn appendImageTags(self: *const Model, out: *std.ArrayList(u8), gpa: std.mem.Allocator) void {
        var i: usize = 0;
        while (i < self.draft_images.len) : (i += 1) {
            const img = self.draft_images.images[i];
            const base = if (img.path.len > 0) std.fs.path.basename(img.path) else "image";
            out.appendSlice(gpa, "[") catch return;
            out.appendSlice(gpa, base) catch return;
            out.appendSlice(gpa, "] ") catch return;
        }
    }

    /// Rows the staged-image tag block adds above the prompt.
    ///
    /// The layout used to size the composer from the TEXT alone, so with an
    /// image staged the tags were painted into a window that did not have
    /// room for them (and on an empty draft the caret was not drawn at all:
    /// its row fell past the box).
    pub fn imageTagRows(self: *const Model, width: u16, m: ed.Measurer, arena: std.mem.Allocator) usize {
        if (self.draft_images.len == 0) return 0;
        var tags: std.ArrayList(u8) = .empty;
        self.appendImageTags(&tags, arena);
        if (tags.items.len == 0) return 0;
        var it = ed.RowIter.init(tags.items, width, m);
        var n: usize = 0;
        while (it.next() != null) n += 1;
        return n;
    }

    /// Replaces the editor's in-memory history with the persisted one. Called
    /// once after `attachIo`, so ↑ works on a fresh process too.
    pub fn loadPromptHistory(self: *Model) void {
        if (!self.io_ready) return;
        const loaded = prompthistory.load(self.allocator, self.io, self.environ) catch return;
        for (self.ed.history.items) |h| self.allocator.free(h);
        self.ed.history.deinit(self.allocator);
        self.ed.history = loaded;
        self.ed.hist_idx = -1;
    }

    /// Opens the history picker. Its own filter box gives Ctrl+F-style search
    /// over past prompts; Enter loads the chosen one into the composer.
    pub fn openHistoryPicker(self: *Model) void {
        const n = self.ed.history.items.len;
        if (n == 0) {
            self.pushFeedback("History: no prompts recorded yet");
            return;
        }
        const items = self.allocator.alloc(PickerItem, n) catch return;
        for (self.ed.history.items, 0..) |text, i| {
            items[i] = .{ .label = self.allocator.dupe(u8, text) catch "" };
        }
        self.openPickerIdx(history_tag, "Prompt history", items, historyChosen, null);
    }

    fn historyChosen(m: *Model, _: u32, index: usize) void {
        _ = m.ed.loadHistoryEntry(index);
        resetAutocomplete(m);
        m.requestRedraw();
    }

    pub fn beginChromeCapture(self: *Model) void {
        self.chrome_capture = true;
        self.chrome_lines.clearRetainingCapacity();
    }

    pub fn endChromeCapture(self: *Model, title: []const u8) void {
        self.chrome_capture = false;
        if (self.chrome_lines.items.len == 0) return;
        const items = self.allocator.alloc(PickerItem, self.chrome_lines.items.len) catch return;
        for (self.chrome_lines.items, 0..) |line, i| items[i] = .{ .label = line };
        self.chrome_lines.clearRetainingCapacity(); // labels now owned by the picker
        self.openPickerIdx(notice_tag, title, items, noticeChosen, null);
    }

    pub fn savePromptHistory(self: *Model) void {
        if (!self.io_ready) return;
        prompthistory.save(self.allocator, self.io, self.environ, self.ed.history.items);
    }

    /// Ctrl+S with a draft: park the text and the staged images and empty the
    /// composer, so you can start a different message and come back.
    pub fn stashDraft(self: *Model) bool {
        if (!self.hasDraft()) return false;
        // Replacing an older stash has to release it first.
        if (self.stashed_text) |old| self.allocator.free(old);
        self.stashed_images.clear(self.allocator);
        self.stashed_text = self.allocator.dupe(u8, self.ed.text()) catch null;
        if (self.stashed_text == null and !self.ed.isEmpty()) return false;
        self.stashed_images = self.draft_images;
        self.draft_images = .{};
        // The queued turn's context travels with the stash: restoring the text
        // without it would run an edited `/pipeline` prompt as a plain turn.
        self.stashed_queue_ctx = self.queue_edit_ctx;
        self.queue_edit_ctx = null;
        // The pill bodies go WITH the text. The live list is cleared by the
        // next submit, and a stashed pill without its body expands to nothing.
        for (self.stashed_paste_blocks.items) |b| self.allocator.free(b.text);
        // deinit, not clear: the assignment below overwrites the list and its
        // buffer would be unreachable.
        self.stashed_paste_blocks.deinit(self.allocator);
        self.stashed_paste_blocks = self.paste_blocks;
        self.paste_blocks = .empty;
        self.ed.clear();
        resetAutocomplete(self);
        self.pushNotification("Draft stashed · Ctrl+S to restore");
        return true;
    }

    /// Ctrl+S with an empty composer: put the parked draft back, images included.
    pub fn restoreDraft(self: *Model) bool {
        if (self.stashed_text == null and self.stashed_images.isEmpty()) return false;
        self.ed.clear();
        if (self.stashed_text) |t| {
            self.ed.insert(t) catch {};
            self.allocator.free(t);
            self.stashed_text = null;
        }
        self.draft_images = self.stashed_images;
        self.stashed_images = .{};
        self.queue_edit_ctx = self.stashed_queue_ctx;
        self.stashed_queue_ctx = null;
        for (self.paste_blocks.items) |b| self.allocator.free(b.text);
        self.paste_blocks.deinit(self.allocator);
        self.paste_blocks = self.stashed_paste_blocks;
        self.stashed_paste_blocks = .empty;
        resetAutocomplete(self);
        self.pushNotification("Draft restored");
        return true;
    }

    /// After a submit emptied the composer: a plain (non-slash) message
    /// brings the parked draft back on its own. Slash commands are not
    /// messages, so they leave the stash parked for the next real prompt.
    /// Split out of `submitInput` so the rule is testable without a submit.
    pub fn restoreStashAfterSubmit(self: *Model, sent: []const u8) bool {
        if (sent.len > 0 and sent[0] == '/') return false;
        if (!self.ed.isEmpty() or !self.draft_images.isEmpty()) return false;
        return self.restoreDraft();
    }

    // ── lifecycle ────────────────────────────────────
    pub fn init(allocator: std.mem.Allocator) Model {
        var m = Model{
            .allocator = allocator,
            // The job registry gets the MODEL's allocator, never a turn's: a background
            // job's reader thread is detached and outlives the turn that started it, so a
            // turn-scoped allocator there is a use-after-free waiting for a slow build.
            // See `bgproc.Registry.gpa`.
            .bg = bgproc.Registry.init(allocator),
            .pal = palette.Palette.init(allocator),
            .pal_inited = true,
            .ed = ed.Editor.init(allocator),
            .file_ed = ed.Editor.init(allocator),
            .paras = .empty,
            .pending = .empty,
            .seg_cache = .empty,
            .live_lines_arena = std.heap.ArenaAllocator.init(allocator),
            .live_inited = true,
            // The checkpoint stack needs the allocator when it is created (it is
            // who holds the memory of the snapshots). It could be left
            // `undefined` and set in `deinit`, but then any test that calls
            // `snapshotFile` without it reads garbage.
            .checkpoints = .init(allocator),
            .mascot_animator = mascot.Animator.init(.idle),
            .diff_arena = std.heap.ArenaAllocator.init(allocator),
        };
        m.tasks.gpa = allocator;
        m.team.gpa = allocator;
        // Empty initial status; real content appears once there's a model/turn.
        m.setStatusText("");
        // The read cache's table is heap-allocated (it is ~300 KB by VALUE at
        // the default ladder step and 1.2 MB for a 1M-window model; the Model
        // is carried everywhere, so the header stays a slice). `runOneTurn`
        // re-sizes it per model; this is the floor that makes `read` work from
        // the first moment, headless or TUI.
        m.reads.configure(allocator, 0);
        return m;
    }

    pub fn deinit(self: *Model) void {
        self.diff_arena.deinit();
        self.ac.cmd_keys.deinit(self.allocator);
        self.ac.arg_values.deinit(self.allocator);
        self.ac.arg_descs.deinit(self.allocator);
        self.ac.snippet_matches.deinit(self.allocator);
        self.snippet_cache.deinit(self.allocator);
        if (self.live_inited) self.live_lines_arena.deinit();
        // Custom keybindings are owned by the model's allocator.
        if (self.keybindings.len > 0) {
            keybinds.freeBindings(self.allocator, self.keybindings);
        }
        // The read cache's table is heap memory of the model's allocator.
        self.reads.deinit();
        // The task graph holds its own strings and its file path.
        self.tasks.deinit();
        // The team (roster + mailboxes) owns its own strings. Acknowledge any
        // teammate still live first — no teammate outlives the app.
        _ = self.team.sweepOnExit();
        self.team.deinit();
        // `/copy`: the pending clipboard text and the picker's context are
        // the model's memory, and nobody else frees them.
        if (self.copy_pending) |p| self.allocator.free(p);
        if (self.copy_ctx) |*c| c.deinit();
        // The checkpoint snapshots are memory of the model's allocator and
        // nobody else frees them: without this, every turn with tools leaves the
        // whole repo in memory until exit.
        self.checkpoints.deinit();
        self.clearNetBaselinesLocked();
        // `clearQueue` keeps the capacity (good, so we don't reallocate on
        // every prompt), so the list's buffer must be freed separately or it
        // leaks on exit.
        self.clearQueue();
        self.queue.deinit(self.allocator);
        for (self.queue_view_items.items) |it| self.allocator.free(it.text);
        self.queue_view_items.deinit(self.allocator);
        self.paste_buf.deinit(self.allocator);
        if (self.statusline_fmt.len > 0) self.allocator.free(self.statusline_fmt);
        if (self.statusline_cmd.len > 0) self.allocator.free(self.statusline_cmd);
        if (self.compact_hint.len > 0) self.allocator.free(self.compact_hint);
        clearPasteBlocks(self);
        self.paste_blocks.deinit(self.allocator);
        for (self.stashed_paste_blocks.items) |b| self.allocator.free(b.text);
        self.stashed_paste_blocks.deinit(self.allocator);
        for (self.shell_out.items) |so| {
            self.allocator.free(so.cmd);
            self.allocator.free(so.text);
        }
        self.shell_out.deinit(self.allocator);
        if (self.ac_suppressed_token) |t| self.allocator.free(t);
        for (self.chrome_lines.items) |line| self.allocator.free(line);
        self.chrome_lines.deinit(self.allocator);
        self.normal_heights.deinit(self.allocator);
        self.search_matches.deinit(self.allocator);
        self.folded_hunks.deinit(self.allocator);
        for (self.tool_memos.items) |*memo| memo.deinit(self.allocator);
        self.tool_memos.deinit(self.allocator);
        self.destroyPalette();
        if (self.pending_items) |items| palette.freeItems(self.allocator, items);
        self.ed.deinit();
        self.file_ed.deinit();
        if (self.file_ed_path) |p| self.allocator.free(p);
        if (self.file_ed_baseline) |b| self.allocator.free(b);
        if (self.file_ed_marks.len > 0) self.allocator.free(self.file_ed_marks);
        self.file_ed_search_hits.deinit(self.allocator);
        self.listening.deinit(self.allocator);
        for (self.listen_pending.items) |w| self.allocator.free(w.label);
        self.listen_pending.deinit(self.allocator);
        for (self.link_uris.items) |u| self.allocator.free(u);
        self.link_uris.deinit(self.allocator);
        self.link_map.deinit(self.allocator);
        if (self.stashed_text) |t| self.allocator.free(t);
        self.stashed_images.clear(self.allocator);
        for (self.extra_dirs.items) |d| self.allocator.free(d);
        self.extra_dirs.deinit(self.allocator);
        for (self.paras.items) |p| freePara(self.allocator, p);
        self.paras.deinit(self.allocator);
        for (self.pending.items) |p| freePara(self.allocator, .{ .kind = p.kind, .text = p.text, .lang = p.lang, .tool = p.tool });
        self.pending.deinit(self.allocator);
        if (self.last_tool) |*lt| lt.deinit(self.allocator);
        if (self.tool_run) |tr| tr.deinit(self.allocator);
        self.stream_buf.deinit(self.allocator);
        self.clearSegCache(); // empties `para_heights`
        self.para_heights.deinit(self.allocator);
        self.height_tree.deinit(self.allocator);
        self.selectable_text.deinit(self.allocator);
        self.selectable_map.deinit(self.allocator);
        self.closePicker();
        self.picker_items.deinit(self.allocator);
        self.picker_filtered.deinit(self.allocator);
        for (self.session_picker_preview_lines.items) |l| self.allocator.free(l);
        self.session_picker_preview_lines.deinit(self.allocator);
        if (self.session_picker_preview_path) |p| self.allocator.free(p);
        // `@` completion matches: gpa-owned paths (see `freeFileMatches`).
        freeFileMatches(self);
        self.ac.file_matches.deinit(self.allocator);
        freeFilePool(self);
        self.ac.file_pool.deinit(self.allocator);
        // Background jobs: killed FIRST (a child writing to a pipe nobody reads
        // would keep the process alive), then their buffers freed.
        // `null` when there is no `Io`: a test Model has none, and `bgproc.deinit`
        // only touches the vtable when a job is actually alive, which there never
        // is in a test.
        self.bg.deinit(if (self.io_ready) self.io else null, self.allocator);
        self.askLock();
        self.freeAskStringsLocked();
        if (self.ask_answer) |a| self.allocator.free(a);
        self.askUnlock();
        // The LIST's buffer, not just the strings inside it: `clearRetainingCapacity`
        // keeps the capacity, so without this every Model leaks the array on
        // exit. (Same rule as `queue.deinit` next to `clearQueue`.)
        self.ask_options.deinit(self.allocator);
        // Free the path strings stored in session_picker_paths (duplicated in
        // pickerRefilter so paths stay aligned with picker_items across searches).
        for (self.session_picker_paths.items) |p| {
            self.allocator.free(p);
        }
        self.session_picker_paths.deinit(self.allocator);
        // Free the gpa-owned entry strings (session_picker_entries deep-copies
        // all slices from the arena into gpa).
        for (self.session_picker_entries.items) |e| {
            self.allocator.free(e.path);
            if (e.name.len > 0) self.allocator.free(e.name);
            if (e.model.len > 0) self.allocator.free(e.model);
            if (e.custom_title.len > 0) self.allocator.free(e.custom_title);
            if (e.ai_title.len > 0) self.allocator.free(e.ai_title);
            if (e.first_prompt.len > 0) self.allocator.free(e.first_prompt);
            if (e.last_prompt.len > 0) self.allocator.free(e.last_prompt);
            if (e.agent_name.len > 0) self.allocator.free(e.agent_name);
            if (e.summary.len > 0) self.allocator.free(e.summary);
        }
        self.session_picker_entries.deinit(self.allocator);
        // Free semantic search results (tier 3, Phase 29.5).
        for (self.session_picker_semantic_results.items) |p| {
            self.allocator.free(p);
        }
        self.session_picker_semantic_results.deinit(self.allocator);
    }

    // ── modal picker ──────────────────────────────────
    /// Opens the picker. Takes ownership of `items` (labels/descs gpa-owned).
    /// Thread-safe: called by the model catalog worker.
    pub fn openPicker(self: *Model, tag: u32, title: []const u8, items: []PickerItem, cb: PickerCb) void {
        self.openPickerInner(tag, title, items);
        self.lock();
        self.picker_cb = cb;
        self.picker_cb_idx = null;
        self.picker_cancel_cb = null;
        self.unlock();
    }

    /// Opens the picker with a callback that gets the INDEX of the chosen
    /// item, and one that is called when it is closed with ESC.
    ///
    /// The index is the ORIGINAL index (not the position in the filtered
    /// list): the filter is a way of finding a row, not a way of renumbering
    /// the rows.
    pub fn openPickerIdx(
        self: *Model,
        tag: u32,
        title: []const u8,
        items: []PickerItem,
        cb: PickerCbIdx,
        cancel: ?PickerCancelCb,
    ) void {
        self.openPickerInner(tag, title, items);
        self.lock();
        self.picker_cb = null;
        self.picker_cb_idx = cb;
        self.picker_cancel_cb = cancel;
        self.picker_rename_cb = null;
        self.unlock();
    }

    /// Opens the picker with a rename callback (for F2).
    pub fn openPickerIdxRename(
        self: *Model,
        tag: u32,
        title: []const u8,
        items: []PickerItem,
        cb: PickerCbIdx,
        cancel: ?PickerCancelCb,
        rename: PickerCb,
    ) void {
        self.openPickerInner(tag, title, items);
        self.lock();
        self.picker_cb = null;
        self.picker_cb_idx = cb;
        self.picker_cancel_cb = cancel;
        self.picker_rename_cb = rename;
        self.unlock();
    }

    /// The part both openers share: the items, the title and the state.
    fn openPickerInner(self: *Model, tag: u32, title: []const u8, items: []PickerItem) void {
        self.lock();
        defer self.unlock();
        // Re-opening without close must not leak the previous list.
        for (self.picker_items.items) |it| {
            self.allocator.free(it.label);
            if (it.desc.len > 0) self.allocator.free(it.desc);
        }
        self.picker_items.clearRetainingCapacity();
        for (self.session_picker_paths.items) |p| self.allocator.free(p);
        self.session_picker_paths.clearRetainingCapacity();
        for (items) |it| {
            self.picker_items.append(self.allocator, it) catch {
                self.allocator.free(it.label);
                if (it.desc.len > 0) self.allocator.free(it.desc);
            };
        }
        self.allocator.free(items);
        const nt = @min(title.len, self.picker_title.len);
        @memcpy(self.picker_title[0..nt], title[0..nt]);
        self.picker_title_len = nt;
        self.picker_tag = tag;
        self.picker_query_len = 0;
        self.picker_query_changed_at = 0;
        // Reset semantic search state when the picker (re)opens.
        self.session_picker_semantic = false;
        self.session_picker_semantic_searching = false;
        for (self.session_picker_semantic_results.items) |p| {
            self.allocator.free(p);
        }
        self.session_picker_semantic_results.clearRetainingCapacity();
        self.clearSessionPickerPreview();
        if (tag == sessions_picker_tag) {
            self.session_picker_scope = .project;
        }
        self.picker_sel = 0;
        self.picker_scroll = 0;
        self.pickerRefilter();
        self.picker_active = true;
    }

    // ── per-message targeting (33.12) ─────────────────
    pub fn clearMessageTarget(self: *Model) void {
        if (self.message_target_para != null) {
            self.message_target_para = null;
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
        }
    }

    fn isTargetableMessagePara(self: *const Model, idx: usize) bool {
        if (idx >= self.paras.items.len) return false;
        return switch (self.paras.items[idx].kind) {
            .user, .assistant => true,
            else => false,
        };
    }

    fn targetBasePara(self: *const Model) usize {
        if (self.paras.items.len == 0) return 0;
        const last = self.paras.items.len - 1;
        if (self.follow_bottom) return last;
        return @min(self.anchor_para, last);
    }

    pub fn targetPrevMessage(self: *Model) bool {
        const n = self.paras.items.len;
        if (n == 0) return false;
        var i: usize = if (self.message_target_para) |tp|
            (if (tp == 0) return true else tp - 1)
        else
            self.targetBasePara();
        while (true) {
            if (self.isTargetableMessagePara(i)) {
                self.message_target_para = i;
                self.scrollToParaIndex(i);
                self.dirty = true;
                self.redraw_requested.store(true, .seq_cst);
                return true;
            }
            if (i == 0) break;
            i -= 1;
        }
        return false;
    }

    pub fn targetNextMessage(self: *Model) bool {
        const n = self.paras.items.len;
        if (n == 0) return false;
        var i: usize = if (self.message_target_para) |tp| tp + 1 else self.targetBasePara();
        while (i < n) : (i += 1) {
            if (self.isTargetableMessagePara(i)) {
                self.message_target_para = i;
                self.scrollToParaIndex(i);
                self.dirty = true;
                self.redraw_requested.store(true, .seq_cst);
                return true;
            }
        }
        return self.message_target_para != null;
    }

    pub fn targetedMessageText(self: *Model) ?[]const u8 {
        const idx = self.message_target_para orelse return null;
        if (idx >= self.paras.items.len) return null;
        if (!self.isTargetableMessagePara(idx)) return null;
        const p = &self.paras.items[idx];
        return p.textLive(self.allocator);
    }

    // ── transcript screen (33.4) ──────────────────────
    pub fn transcriptViewActive(self: *const Model) bool {
        return self.transcript_view_active;
    }

    pub fn openTranscriptView(self: *Model) void {
        self.transcript_view_active = true;
        self.transcript_view_scroll = 0;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    pub fn closeTranscriptView(self: *Model) void {
        self.transcript_view_active = false;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    pub fn toggleTranscriptView(self: *Model) void {
        if (self.transcript_view_active) self.closeTranscriptView() else self.openTranscriptView();
    }

    pub fn toggleTranscriptShowAll(self: *Model) void {
        self.transcript_view_show_all = !self.transcript_view_show_all;
        self.transcript_view_scroll = 0;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    pub fn transcriptViewHandleKey(self: *Model, key: vaxis.Key) bool {
        if (!self.transcript_view_active) return false;
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{}) or key.matches('o', .{ .ctrl = true })) {
            self.closeTranscriptView();
            return true;
        }
        if (key.matches('e', .{ .ctrl = true })) {
            self.toggleTranscriptShowAll();
            return true;
        }
        if (key.codepoint == 57352 or key.matches('k', .{})) { // up
            self.transcript_view_scroll -|= 1;
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
            return true;
        }
        if (key.codepoint == 57353 or key.matches('j', .{})) { // down
            self.transcript_view_scroll +|= 1;
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
            return true;
        }
        if (key.matches(vaxis.Key.page_up, .{}) or key.codepoint == 2 or key.matches('u', .{ .ctrl = true })) {
            self.transcript_view_scroll -|= 10;
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
            return true;
        }
        if (key.matches(vaxis.Key.page_down, .{}) or key.codepoint == 6 or key.matches('d', .{ .ctrl = true })) {
            self.transcript_view_scroll +|= 10;
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
            return true;
        }
        if (key.matches('g', .{})) {
            self.transcript_view_scroll = 0;
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
            return true;
        }
        if (key.matches('G', .{})) {
            self.transcript_view_scroll = std.math.maxInt(usize) / 4;
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
            return true;
        }
        return true; // consume keys while transcript view is open
    }

    // ── transcript search (33.13) ─────────────────────
    pub fn transcriptSearchActive(self: *const Model) bool {
        return self.search_bar_active;
    }

    pub fn openTranscriptSearch(self: *Model) void {
        self.search_bar_active = true;
        self.search_query_len = 0;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    pub fn closeTranscriptSearch(self: *Model) void {
        self.search_bar_active = false;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }


    fn scrollToParaIndex(self: *Model, para_idx: usize) void {
        if (para_idx >= self.paras.items.len) return;
        self.ensureParaHeights();
        const line = self.heightPrefix(para_idx);
        self.scrollTo(line);
        self.follow_bottom = false;
        self.anchor_para = para_idx;
        self.anchor_off = 0;
        self.anchor = line;
    }

    pub fn runTranscriptSearch(self: *Model) void {
        self.search_matches.clearRetainingCapacity();
        self.search_current = 0;
        self.search_has_query = self.search_query_len > 0;
        // Match cells are baked into the cached PLines at layout time. The
        // cache is keyed by paragraph index only, so a new query MUST evict it
        // or the highlight from the previous search stays on screen.
        self.clearSegCache();
        if (self.search_query_len == 0) return;
        const q = self.search_query_buf[0..self.search_query_len];
        if (searchIsRegex(q)) {
            const re = regex.Regex.compile(searchPattern(q));
            if (!re.isValid()) {
                self.pushNotifTone("Search: invalid regex (check [ ] or trailing \\)", .warn);
                return;
            }
        }
        for (self.paras.items, 0..) |*p, i| {
            const text = p.textLive(self.allocator);
            var matched = searchTextMatches(text, q);
            if (!matched) {
                // Structured haystacks beyond the painted summary: the tool
                // name, and the FULL result body in the memo. A collapsed
                // `⎿ Read 3 lines` must still be findable by what it read —
                // the hit navigates here and Ctrl+R opens the body (the
                // layout highlight covers the painted text only, honestly).
                if (p.tool.len > 0 and searchTextMatches(p.tool, q)) {
                    matched = true;
                } else {
                    for (self.tool_memos.items) |memo| {
                        if (memo.para_idx == i and searchTextMatches(memo.result, q)) {
                            matched = true;
                            break;
                        }
                    }
                }
            }
            if (matched) {
                self.search_matches.append(self.allocator, i) catch {};
            }
        }
        if (self.search_matches.items.len > 0) {
            self.search_current = 0;
            self.scrollToParaIndex(self.search_matches.items[0]);
        }
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    pub fn transcriptSearchNext(self: *Model, forward: bool) bool {
        const n = self.search_matches.items.len;
        if (n == 0) {
            // A toast, not a transcript paragraph: search feedback used to be
            // appended to the session and re-sent to the model on later turns.
            if (self.search_has_query) self.pushNotifTone("Search: no matches", .warn);
            return false;
        }
        if (forward) {
            self.search_current = if (self.search_current + 1 < n) self.search_current + 1 else 0;
        } else {
            self.search_current = if (self.search_current == 0) n - 1 else self.search_current - 1;
        }
        self.scrollToParaIndex(self.search_matches.items[self.search_current]);
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
        return true;
    }

    /// Handles keys while the transcript search bar is active.
    pub fn searchBarHandleKey(self: *Model, key: vaxis.Key) bool {
        if (!self.search_bar_active) return false;
        if (key.matches(vaxis.Key.escape, .{})) {
            self.closeTranscriptSearch();
            return true;
        }
        if (key.codepoint == 0x0D) { // enter
            self.runTranscriptSearch();
            self.closeTranscriptSearch();
            if (self.search_matches.items.len == 0 and self.search_query_len > 0) {
                self.pushNotifTone("Search: no matches", .warn);
            } else if (self.search_matches.items.len > 0) {
                var note_buf: [64]u8 = undefined;
                const note = std.mem.print(&note_buf, "Search: {d}/{d}", .{ self.search_current + 1, self.search_matches.items.len }) catch "Search";
                self.pushNotification(note);
            }
            return true;
        }
        if (key.matches(vaxis.Key.backspace, .{})) {
            if (self.search_query_len > 0) self.search_query_len -= 1;
            self.search_has_query = self.search_query_len > 0;
            self.clearSegCache();
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
            return true;
        }
        if (key.text) |txt| {
            if (txt.len > 0 and !key.mods.ctrl and palette.isPrintableText(txt)) {
                const space = self.search_query_buf.len - self.search_query_len;
                const ncopy = @min(space, txt.len);
                if (ncopy > 0) {
                    @memcpy(self.search_query_buf[self.search_query_len..][0..ncopy], txt[0..ncopy]);
                    self.search_query_len += ncopy;
                }
                self.search_has_query = self.search_query_len > 0;
                self.clearSegCache();
                self.dirty = true;
                self.redraw_requested.store(true, .seq_cst);
                return true;
            }
        }
        if (!key.mods.ctrl and !key.mods.alt and key.codepoint >= 32 and key.codepoint < 127) {
            if (self.search_query_len < self.search_query_buf.len) {
                self.search_query_buf[self.search_query_len] = @intCast(key.codepoint);
                self.search_query_len += 1;
                self.search_has_query = true;
                self.clearSegCache();
                self.dirty = true;
                self.redraw_requested.store(true, .seq_cst);
            }
            return true;
        }
        return true;
    }

    // ── modal diff viewer (33.18) ─────────────────────
    pub fn diffViewerActive(self: *const Model) bool {
        return self.diff_viewer_active;
    }

    pub fn openDiffViewer(self: *Model) bool {
        if (self.file_intel_len == 0) return false;
        const focus = @min(self.file_focus orelse (self.file_intel_len - 1), self.file_intel_len - 1);
        self.diff_viewer_active = true;
        self.diff_viewer_sel = focus;
        self.diff_viewer_scroll = 0;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
        return true;
    }

    pub fn closeDiffViewer(self: *Model) void {
        self.diff_viewer_active = false;
        self.diff_viewer_scroll = 0;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    fn diffViewerSelectedPara(self: *const Model) ?usize {
        if (self.file_intel_len == 0) return null;
        const idx = @min(self.diff_viewer_sel, self.file_intel_len - 1);
        return self.file_intel[idx].diff_para;
    }

    /// Handles keys while the diff viewer modal is active. Returns true if consumed.
    /// Which hunk header the viewer is currently looking at. Counting the
    /// headers above the scroll offset is enough: a hunk fold is a presentation
    /// decision, not a cursor into the model's wire state.
    fn diffViewerHunkAtScroll(self: *const Model) usize {
        const idx = self.diffViewerSelectedPara() orelse return 0;
        if (idx >= self.paras.items.len) return 0;
        var n: usize = 0;
        var i: usize = 0;
        var it = std.mem.splitScalar(u8, self.paras.items[idx].text, '\n');
        while (it.next()) |line| : (i += 1) {
            if (i >= self.diff_viewer_scroll) break;
            if (std.mem.startsWith(u8, line, "@@ -")) n += 1;
        }
        return n;
    }

    fn foldedHunkIsFolded(self: *const Model, h: usize) bool {
        for (self.folded_hunks.items) |f| {
            if (f == h) return true;
        }
        return false;
    }

    /// Visible-list position of the content cursor.
    fn diffCursorVi(self: *const Model) usize {
        var it = diffrows.visibleIter(self.diff_view, self.folded_hunks.items);
        var vi: usize = 0;
        while (it.next()) |vr| : (vi += 1) {
            if (vr.src == self.diff_line_sel) return vi;
        }
        return 0;
    }

    /// Scrolls the content window so the cursor is inside it. Called when the
    /// cursor MOVES, not on every draw: the wheel has to stay free.
    fn diffEnsureCursorVisible(self: *Model) void {
        const vi = self.diffCursorVi();
        const rows = if (self.diff_view_rows > 0) self.diff_view_rows else 1;
        if (vi < self.diff_viewer_scroll) self.diff_viewer_scroll = vi;
        if (vi >= self.diff_viewer_scroll + rows) self.diff_viewer_scroll = vi - rows + 1;
    }

    /// Moves the content cursor over the VISIBLE sequence (a folded hunk has
    /// no lines to land on).
    fn diffMoveCursor(self: *Model, delta: isize) void {
        if (self.diff_view.rows.len == 0) return;
        const cur_vi: isize = @intCast(self.diffCursorVi());
        var target = cur_vi + delta;
        if (target < 0) target = 0;
        var it = diffrows.visibleIter(self.diff_view, self.folded_hunks.items);
        var vi: isize = 0;
        var last: usize = self.diff_line_sel;
        while (it.next()) |vr| : (vi += 1) {
            last = vr.src;
            if (vi == target) {
                self.diff_line_sel = vr.src;
                self.diffEnsureCursorVisible();
                return;
            }
        }
        self.diff_line_sel = last;
        self.diffEnsureCursorVisible();
    }

    /// Jumps the cursor to the next (dir > 0) or previous matching row.
    fn diffSearchMove(self: *Model, dir: i8) void {
        const n = self.diff_view.rows.len;
        if (self.diff_search_len == 0 or n == 0) return;
        const q = self.diff_search[0..self.diff_search_len];
        const from = if (dir > 0) (self.diff_line_sel + 1) % n else (self.diff_line_sel + n - 1) % n;
        const hit = diffrows.find(self.diff_view.rows, q, from) orelse return;
        self.diff_line_sel = hit;
        self.diffEnsureCursorVisible();
    }

    /// `y` copies the cursor's line, `Y` the whole diff of the file.
    fn diffCopy(self: *Model, whole: bool) void {
        if (whole) {
            const pi = self.diffViewerSelectedPara() orelse return;
            self.setCopyPending(self.paras.items[pi].text);
            return;
        }
        const n = self.diff_view.rows.len;
        if (n == 0) return;
        self.setCopyPending(self.diff_view.rows[@min(self.diff_line_sel, n - 1)].text);
    }

    pub fn diffViewerHandleKey(self: *Model, key: vaxis.Key) bool {
        if (!self.diff_viewer_active) return false;
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
            self.closeDiffViewer();
            return true;
        }
        const n = self.file_intel_len;
        if (n == 0) {
            self.closeDiffViewer();
            return true;
        }
        // The search prompt owns the keys while it is open.
        if (self.diff_search_active) {
            if (key.matches(vaxis.Key.escape, .{})) {
                self.diff_search_active = false;
                self.diff_search_len = 0;
                return true;
            }
            if (key.matches(vaxis.Key.enter, .{})) {
                self.diff_search_active = false;
                self.diffSearchMove(1);
                return true;
            }
            if (key.matches(vaxis.Key.backspace, .{})) {
                self.diff_search_len -|= 1;
                return true;
            }
            const cp = key.codepoint;
            if (!key.mods.ctrl and !key.mods.alt and cp >= 32 and cp < 127 and self.diff_search_len < self.diff_search.len) {
                self.diff_search[self.diff_search_len] = @intCast(cp);
                self.diff_search_len += 1;
                return true;
            }
            return true;
        }
        if (key.matches('/', .{})) {
            self.diff_search_active = true;
            self.diff_search_len = 0;
            return true;
        }
        if (self.diff_search_len > 0 and key.matches('n', .{})) {
            self.diffSearchMove(1);
            return true;
        }
        if (self.diff_search_len > 0 and key.matches('N', .{})) {
            self.diffSearchMove(-1);
            return true;
        }
        if (key.matches('y', .{})) {
            self.diffCopy(false);
            return true;
        }
        if (key.matches('Y', .{})) {
            self.diffCopy(true);
            return true;
        }
        // The content cursor, before the file switch (which matches the bare
        // arrow codepoints and would swallow the modified ones).
        if (key.matches(vaxis.Key.up, .{ .alt = true })) {
            self.diffMoveCursor(-1);
            return true;
        }
        if (key.matches(vaxis.Key.down, .{ .alt = true })) {
            self.diffMoveCursor(1);
            return true;
        }
        if (key.codepoint == 57352 or key.matches('k', .{})) { // up
            self.diff_viewer_sel = if (self.diff_viewer_sel == 0) n - 1 else self.diff_viewer_sel - 1;
            self.diff_viewer_scroll = 0;
            self.diff_line_sel = 0;
            return true;
        }
        if (key.codepoint == 57353 or key.matches('j', .{})) { // down
            self.diff_viewer_sel = if (self.diff_viewer_sel + 1 < n) self.diff_viewer_sel + 1 else 0;
            self.diff_viewer_scroll = 0;
            self.diff_line_sel = 0;
            return true;
        }
        if (key.matches(vaxis.Key.home, .{}) or (!key.mods.ctrl and key.codepoint == 'g')) {
            self.diff_viewer_sel = 0;
            self.diff_viewer_scroll = 0;
            self.diff_line_sel = 0;
            return true;
        }
        if (key.matches(vaxis.Key.end, .{}) or (!key.mods.ctrl and key.codepoint == 'G')) {
            self.diff_viewer_sel = n - 1;
            self.diff_viewer_scroll = 0;
            self.diff_line_sel = 0;
            return true;
        }
        if (key.matches(vaxis.Key.page_down, .{}) or key.codepoint == 6) { // ctrl+f
            self.diff_viewer_scroll +|= 10;
            return true;
        }
        if (key.matches(vaxis.Key.page_up, .{}) or key.codepoint == 2) { // ctrl+b
            self.diff_viewer_scroll -|= 10;
            return true;
        }
        if (key.matches('d', .{ .ctrl = true })) {
            self.diff_viewer_scroll +|= 10;
            return true;
        }
        if (key.matches('u', .{ .ctrl = true })) {
            self.diff_viewer_scroll -|= 10;
            return true;
        }
        if (key.matches('s', .{})) {
            self.diff_side_by_side = !self.diff_side_by_side;
            self.diff_viewer_scroll = 0;
            return true;
        }
        if (key.matches('f', .{})) {
            const h = self.diffViewerHunkAtScroll();
            if (self.foldedHunkIsFolded(h)) {
                var i: usize = 0;
                while (i < self.folded_hunks.items.len) : (i += 1) {
                    if (self.folded_hunks.items[i] == h) {
                        _ = self.folded_hunks.orderedRemove(i);
                        break;
                    }
                }
            } else {
                self.folded_hunks.append(self.allocator, h) catch {};
            }
            return true;
        }
        if (key.codepoint == 0x0D) { // enter: jump to diff in transcript
            const idx = @min(self.diff_viewer_sel, n - 1);
            self.closeDiffViewer();
            _ = self.showFileIntelFocus(idx, true);
            return true;
        }
        return true; // consume other keys while modal is open
    }

    /// File row under the pointer in the diff viewer, or null. Mirrors the
    /// geometry in `drawDiffViewer`.
    pub fn diffViewerHitTest(self: *const Model, width: u16, height: u16, row: u16, col: u16) ?usize {
        if (!self.diff_viewer_active or self.file_intel_len == 0) return null;
        const box_w: u16 = @min(width -| 4, 120);
        const box_h: u16 = @min(height -| 4, 32);
        if (box_w < 40 or box_h < 10) return null;
        const x0 = (width - box_w) / 2;
        const y0 = (height - box_h) / 6;
        if (col < x0 + 1 or col >= x0 + box_w - 1) return null;
        const n = self.file_intel_len;
        const list_rows: u16 = @min(@as(u16, @intCast(@min(n, 6))), box_h -| 8);
        if (row < y0 + 1 or row >= y0 + 1 + list_rows) return null;
        const i: usize = row - (y0 + 1);
        if (i >= n) return null;
        return i;
    }

    /// Mouse in the diff viewer: motion selects the file under the pointer,
    /// a click does the same, and the wheel scrolls the diff content.
    pub fn diffViewerHandleMouse(self: *Model, width: u16, height: u16, m: vaxis.Mouse) bool {
        if (!self.diff_viewer_active or m.row < 0) return false;
        const row: u16 = @intCast(m.row);
        switch (m.type) {
            .motion, .press => {
                if (m.col >= 0) {
                    if (self.diffViewerHitTest(width, height, row, @intCast(m.col))) |i| {
                        if (m.type == .press and m.button != .left) return false;
                        if (self.diff_viewer_sel == i) return false;
                        self.diff_viewer_sel = i;
                        self.diff_viewer_scroll = 0;
                        self.diff_line_sel = 0;
                        return true;
                    }
                }
                // A left click inside the content puts the line cursor on that
                // row (the same visible sequence the painter walks).
                if (m.type == .press and m.button == .left) {
                    if (diffrows.visibleAt(self.diff_view_top, row, self.diff_view_scroll, self.diff_view_rows, self.diff_view_total)) |vi| {
                        var it = diffrows.visibleIter(self.diff_view, self.folded_hunks.items);
                        var k: usize = 0;
                        while (it.next()) |vr| : (k += 1) {
                            if (k == vi) {
                                self.diff_line_sel = vr.src;
                                return true;
                            }
                        }
                    }
                }
                if (m.type == .press) {
                    if (m.button == .wheel_up) {
                        self.diff_viewer_scroll -|= 3;
                        return true;
                    }
                    if (m.button == .wheel_down) {
                        self.diff_viewer_scroll +|= 3;
                        return true;
                    }
                }
                return false;
            },
            else => return false,
        }
    }

    /// Closes and frees. UI thread.
    pub fn closePicker(self: *Model) void {
        self.lock();
        defer self.unlock();
        if (!self.picker_active and self.picker_items.items.len == 0) return;
        self.picker_active = false;
        self.picker_cb = null;
        self.picker_cb_idx = null;
        self.picker_cancel_cb = null;
        self.picker_rename_cb = null;
        if (self.picker_rename_target) |t| {
            self.allocator.free(t);
            self.picker_rename_target = null;
        }
        // Free semantic search results (tier 3, Phase 29.5).
        for (self.session_picker_semantic_results.items) |p| {
            self.allocator.free(p);
        }
        self.session_picker_semantic_results.clearRetainingCapacity();
        self.session_picker_semantic = false;
        self.session_picker_semantic_searching = false;
        self.clearSessionPickerPreview();
        self.session_picker_scope = .project;
        for (self.picker_items.items) |it| {
            self.allocator.free(it.label);
            if (it.desc.len > 0) self.allocator.free(it.desc);
        }
        self.picker_items.clearRetainingCapacity();
        self.picker_filtered.clearRetainingCapacity();
    }

    pub fn pickerActive(self: *Model) bool {
        self.lock();
        defer self.unlock();
        return self.picker_active;
    }

    /// Is any modal surface currently on top of the composer? Used so global
    /// keys (Ctrl+C especially) do not quit the app while a picker is open.
    pub fn anyModalActive(self: *Model) bool {
        return self.pal.active or self.pickerActive() or self.transcript_view_active or
            self.search_bar_active or self.diff_viewer_active or self.settings_active or
            self.file_ed_active or self.queue_view_active or self.pill_view_active;
    }

    /// Close the topmost modal. Returns false when there was none. The order
    /// is the reverse of the key handler's modal checks.
    pub fn closeTopModal(self: *Model, ctx: *vxfw.EventContext) !bool {
        if (self.pill_view_active) {
            self.closePillView();
            ctx.redraw = true;
            return true;
        }
        if (self.file_ed_active) {
            self.closeFileEditor();
            ctx.redraw = true;
            return true;
        }
        if (self.queue_view_active) {
            self.closeQueueView();
            ctx.redraw = true;
            return true;
        }
        if (self.pal.active) {
            self.closePalette();
            ctx.redraw = true;
            return true;
        }
        if (self.pickerActive()) {
            self.closePicker();
            ctx.redraw = true;
            return true;
        }
        if (self.transcript_view_active) {
            self.closeTranscriptView();
            ctx.redraw = true;
            return true;
        }
        if (self.search_bar_active) {
            self.closeTranscriptSearch();
            ctx.redraw = true;
            return true;
        }
        if (self.diff_viewer_active) {
            self.closeDiffViewer();
            ctx.redraw = true;
            return true;
        }
        if (self.settings_active) {
            self.settingsClose();
            ctx.redraw = true;
            return true;
        }
        return false;
    }

    pub fn settingsOpen(self: *Model) void {
        self.settings_active = true;
        self.settings_section = 0;
        self.settings_row = 0;
        self.settings_col = 0;
    }

    pub fn settingsClose(self: *Model) void {
        self.settings_active = false;
    }

    /// Open a file in the in-TUI review editor. No process is spawned and no
    /// tty is suspended. The disk bytes are kept as the diff baseline; the
    /// editor works on its own copy, so nothing on disk changes until Ctrl+S.
    pub fn openFileEditor(self: *Model, path: []const u8) bool {
        self.file_board_active = false;
        self.listening_active = false;
        if (!self.io_ready) {
            self.pushInfo("file: the in-TUI editor needs a live terminal IO");
            return false;
        }
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(ed.max_bytes + 1)) catch {
            self.pushInfoFmt("file: could not read {s}", .{path});
            return false;
        };
        defer self.allocator.free(data);
        if (data.len > ed.max_bytes) {
            self.pushInfo("file: too large for the in-TUI editor (256 KB cap)");
            return false;
        }
        self.file_ed.load(data) catch {
            self.pushInfo("file: could not load the file into the editor");
            return false;
        };
        if (self.file_ed_path) |p| self.allocator.free(p);
        self.file_ed_path = self.allocator.dupe(u8, path) catch null;
        if (self.file_ed_path == null) {
            self.file_ed.clear();
            return false;
        }
        if (self.file_ed_baseline) |b| self.allocator.free(b);
        self.file_ed_baseline = self.allocator.dupe(u8, data) catch null;
        if (self.file_ed_baseline == null) {
            self.file_ed.clear();
            return false;
        }
        self.file_ed_active = true;
        self.file_ed_dirty = false;
        self.file_ed_dirty_ack = false;
        self.file_ed_visual = false;
        self.file_ed_sel = null;
        self.file_ed_anchor = 0;
        self.file_ed_goto_active = false;
        self.file_ed_goto_len = 0;
        self.file_ed_search_active = false;
        self.file_ed_search_len = 0;
        self.file_ed_search_hits.clearRetainingCapacity();
        self.file_ed_search_idx = 0;
        self.file_ed_search_icase = false;
        self.file_ed_pane = .code;
        self.fileEditorRefreshMarks();
        self.fileEditorSetNotice("v select · Ctrl+R diff · Ctrl+Enter selection to prompt · Ctrl+S save");
        self.requestRedraw();
        return true;
    }

    pub fn closeFileEditor(self: *Model) void {
        self.file_ed_active = false;
        self.file_ed_dirty = false;
        self.file_ed_dirty_ack = false;
        self.file_ed_visual = false;
        self.file_ed_sel = null;
        self.file_ed_hover_line = null;
        self.file_ed_goto_active = false;
        self.file_ed_goto_len = 0;
        self.file_ed_search_active = false;
        self.file_ed_search_len = 0;
        self.file_ed_pane = .code;
        self.file_ed_notice_len = 0;
        self.requestRedraw();
    }

    /// One line of status inside the modal. Bounded and owned by the model so
    /// the painter never has to allocate or parse a rendered string.
    pub fn fileEditorSetNotice(self: *Model, text: []const u8) void {
        const n = @min(text.len, self.file_ed_notice.len);
        @memcpy(self.file_ed_notice[0..n], text[0..n]);
        self.file_ed_notice_len = n;
        self.requestRedraw();
    }

    /// Recomputed once per edit, never in draw: the painter only reads marks.
    fn fileEditorRefreshMarks(self: *Model) void {
        if (self.file_ed_marks.len > 0) {
            self.allocator.free(self.file_ed_marks);
            self.file_ed_marks = &.{};
        }
        self.file_ed_added = 0;
        self.file_ed_removed = 0;
        const base = self.file_ed_baseline orelse return;
        const changes = fileview.docChanges(self.allocator, base, self.file_ed.text()) catch return;
        self.file_ed_marks = changes.marks;
        self.file_ed_added = changes.added;
        self.file_ed_removed = changes.removed;
    }

    fn fileEditorAfterEdit(self: *Model) void {
        self.file_ed_dirty = true;
        self.file_ed_dirty_ack = false;
        self.fileEditorRefreshMarks();
        self.requestRedraw();
    }

    pub fn fileEditorSave(self: *Model) void {
        const path = self.file_ed_path orelse return;
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = self.file_ed.text() }) catch {
            self.fileEditorSetNotice("Save failed: check permissions and retry");
            return;
        };
        if (self.file_ed_baseline) |b| self.allocator.free(b);
        self.file_ed_baseline = self.allocator.dupe(u8, self.file_ed.text()) catch null;
        self.file_ed_dirty = false;
        self.file_ed_dirty_ack = false;
        self.fileEditorRefreshMarks();
        self.fileEditorSetNotice("Saved · diff baseline refreshed");
    }

    /// The current selection, in 1-based lines. Visual mode is line-wise,
    /// like Vim's `V`: the anchored end and the caret are both included.
    pub fn fileEditorSelection(self: *const Model) ?filerange.Range {
        const text = self.file_ed.text();
        const total = filerange.lineCount(text);
        const raw = if (self.file_ed_visual)
            fileview.rangeForOffsets(text, self.file_ed_anchor, self.file_ed.cursor)
        else if (self.file_ed_sel) |r| r else blk: {
            const line = fileview.lineOfOffset(text, self.file_ed.cursor);
            break :blk filerange.Range{ .first = line, .last = line };
        };
        return filerange.normalize(raw.first, raw.last, total);
    }

    /// Ctrl+Enter / visual `y`: put `@path:first-last` into the composer so the
    /// user can type the instruction and send it with Enter. Nothing is sent
    /// behind their back and the mention expands ONLY the selected lines.
    pub fn fileEditorStageSelection(self: *Model) void {
        const path = self.file_ed_path orelse return;
        const r = self.fileEditorSelection() orelse return;
        var token_buf: [filesview.path_max + 32]u8 = undefined;
        const token = filerange.format(&token_buf, path, r) catch return;
        var msg_buf: [filesview.path_max + 64]u8 = undefined;
        const msg = std.mem.print(&msg_buf, "Review @{s}: ", .{token}) catch return;
        self.closeFileEditor();
        insertIntoInput(self, msg);
        self.pushInfoFmt("file: selected lines {d}-{d} added to the prompt", .{ r.first, r.last });
    }

    /// Ctrl+C in the file editor: copies the selected lines to the clipboard
    /// (OSC 52 through the render, like every other copy). Returns false when
    /// there is no selection, so the key can keep its "close" meaning.
    pub fn fileEditorCopySelection(self: *Model) bool {
        if (!self.file_ed_visual and self.file_ed_sel == null) return false;
        const r = self.fileEditorSelection() orelse return false;
        const text = self.file_ed.text();
        const start = fileview.offsetOfLine(text, r.first);
        const end = if (r.last >= filerange.lineCount(text)) text.len else fileview.offsetOfLine(text, r.last + 1);
        if (start >= end) return false;
        // setCopyPending COPIES the bytes: the editor buffer stays free to
        // change before the copy is flushed with the next render.
        self.setCopyPending(text[start..end]);
        return true;
    }

    fn fileEditorDeleteSelection(self: *Model) void {
        const r = self.fileEditorSelection() orelse return;
        const text = self.file_ed.text();
        const start = fileview.offsetOfLine(text, r.first);
        const end = if (r.last >= filerange.lineCount(text)) text.len else fileview.offsetOfLine(text, r.last + 1);
        self.file_ed.deleteRange(start, end) catch return;
        self.file_ed_visual = false;
        self.file_ed_sel = null;
        self.file_ed.cursor = @min(start, self.file_ed.text().len);
        self.fileEditorAfterEdit();
    }

    /// Programmatic form of `Ctrl+G`, used by clickable `path:line` links.
    /// Writes digits straight into the model-owned field: no stack buffer is
    /// ever handed to a function that stores its slice (memaudit's rule).
    pub fn fileEditorGotoSpec(self: *Model, spec: filerange.Spec) void {
        var n: usize = 0;
        switch (spec) {
            .line => |line| appendDecimal(&self.file_ed_goto, &n, line),
            .range => |r| {
                appendDecimal(&self.file_ed_goto, &n, r.first);
                if (n < self.file_ed_goto.len) {
                    self.file_ed_goto[n] = '-';
                    n += 1;
                }
                appendDecimal(&self.file_ed_goto, &n, r.last);
            },
        }
        if (n == 0) return;
        self.file_ed_goto_len = n;
        self.fileEditorApplyGoto();
    }

    /// Literal search, or regex when the query starts with `/` (same rule as
    /// the transcript). Ranges are stored once so the caret, `n/N` and the
    /// painter cannot disagree — especially for a variable-width regex hit.
    pub fn fileEditorApplySearch(self: *Model) void {
        const q = self.file_ed_search_buf[0..self.file_ed_search_len];
        self.file_ed_search_active = false;
        if (q.len == 0) {
            self.fileEditorSetNotice("Search needs a word");
            return;
        }
        if (searchIsRegex(q) and !regex.Regex.compile(searchPattern(q)).isValid()) {
            self.fileEditorSetNotice("Invalid regex pattern");
            return;
        }
        self.file_ed_search_hits.clearRetainingCapacity();
        searchHits(self.allocator, self.file_ed.text(), q, self.file_ed_search_icase, &self.file_ed_search_hits);
        if (self.file_ed_search_hits.items.len == 0) {
            self.fileEditorSetNotice("No matches in this file");
            return;
        }
        var idx: usize = 0;
        while (idx < self.file_ed_search_hits.items.len and self.file_ed_search_hits.items[idx].start < self.file_ed.cursor) idx += 1;
        if (idx == self.file_ed_search_hits.items.len) idx = 0;
        self.fileEditorSearchSelect(idx);
        var buf: [96]u8 = undefined;
        const mode: []const u8 = if (searchIsRegex(q)) " (re)" else "";
        const msg = std.mem.print(&buf, "{d} matches{s} · n/N to move · Ctrl+Enter sends the line", .{ self.file_ed_search_hits.items.len, mode }) catch "Matches found";
        self.fileEditorSetNotice(msg);
    }

    fn fileEditorSearchSelect(self: *Model, idx: usize) void {
        if (self.file_ed_search_hits.items.len == 0) return;
        self.file_ed_search_idx = idx % self.file_ed_search_hits.items.len;
        const hit = self.file_ed_search_hits.items[self.file_ed_search_idx];
        self.file_ed.cursor = @min(hit.end, self.file_ed.text().len);
        self.file_ed_visual = false;
        self.file_ed_sel = null;
        self.requestRedraw();
    }

    pub fn fileEditorSearchNext(self: *Model, delta: i8) void {
        const n = self.file_ed_search_hits.items.len;
        if (n == 0) return;
        const cur: isize = @intCast(self.file_ed_search_idx);
        const step: isize = if (delta > 0) 1 else -1;
        const next = @mod(cur + step, @as(isize, @intCast(n)));
        self.fileEditorSearchSelect(@intCast(next));
    }

    fn fileEditorApplyGoto(self: *Model) void {
        const spec = filerange.parse(self.file_ed_goto[0..self.file_ed_goto_len]);
        self.file_ed_goto_active = false;
        self.file_ed_goto_len = 0;
        const s = spec orelse {
            self.fileEditorSetNotice("Go to: use a line (40) or a range (40-120)");
            return;
        };
        const r = s.asRange();
        const total = filerange.lineCount(self.file_ed.text());
        const first = fileview.clampLine(self.file_ed.text(), r.first);
        self.file_ed.cursor = fileview.offsetOfLine(self.file_ed.text(), first);
        if (s == .range) {
            self.file_ed_anchor = self.file_ed.cursor;
            const last = fileview.clampLine(self.file_ed.text(), r.last);
            const last_start = fileview.offsetOfLine(self.file_ed.text(), last);
            self.file_ed.cursor = if (last >= total)
                self.file_ed.text().len
            else
                fileview.lineEnd(self.file_ed.text(), last_start);
            self.file_ed_visual = true;
            self.file_ed_sel = filerange.normalize(first, last, total);
            self.fileEditorSetNotice("Selected lines in prompt with Ctrl+Enter");
        } else {
            self.file_ed_visual = false;
            self.file_ed_sel = null;
            self.fileEditorSetNotice("Jumped to line");
        }
        self.requestRedraw();
    }

    /// Paste lands in the file editor while it is open, never in the composer.
    pub fn fileEditorInsertText(self: *Model, text: []const u8) void {
        if (!self.file_ed_active or text.len == 0) return;
        if (self.file_ed_visual) self.fileEditorDeleteSelection();
        self.file_ed.insert(text) catch {
            self.fileEditorSetNotice("Buffer is full (256 KB cap)");
            return;
        };
        self.fileEditorAfterEdit();
    }

    /// The file editor owns every key while open, before global shortcuts.
    pub fn fileEditorHandleKey(self: *Model, key: vaxis.Key) bool {
        if (!self.file_ed_active) return false;
        const ctrl = key.mods.ctrl;
        const alt = key.mods.alt;

        // Ctrl+C is COPY in an editor, not "close the modal" (the global
        // handler used to close the whole file editor on a copy). It also
        // cancels the two mini prompts. With nothing to copy it returns
        // false, so Ctrl+C keeps its old "close" meaning.
        if (key.matches('c', .{ .ctrl = true })) {
            if (self.file_ed_goto_active) {
                self.file_ed_goto_active = false;
                self.file_ed_goto_len = 0;
                self.requestRedraw();
                return true;
            }
            if (self.file_ed_search_active) {
                self.file_ed_search_active = false;
                self.file_ed_search_len = 0;
                self.requestRedraw();
                return true;
            }
            return self.fileEditorCopySelection();
        }
        // Ctrl+X: cut. Copy first, then delete the same range.
        if (key.matches('x', .{ .ctrl = true })) {
            if (!self.fileEditorCopySelection()) return false;
            self.fileEditorDeleteSelection();
            return true;
        }

        // The go-to-line mini prompt owns keys until Enter or Esc.
        if (self.file_ed_goto_active) {
            if (key.matches(vaxis.Key.escape, .{})) {
                self.file_ed_goto_active = false;
                self.file_ed_goto_len = 0;
                self.requestRedraw();
                return true;
            }
            if (key.matches(vaxis.Key.enter, .{})) {
                self.fileEditorApplyGoto();
                return true;
            }
            if (key.matches(vaxis.Key.backspace, .{})) {
                self.file_ed_goto_len -|= 1;
                self.requestRedraw();
                return true;
            }
            const cp = key.codepoint;
            if (!ctrl and !alt and self.file_ed_goto_len < self.file_ed_goto.len and
                (cp == '-' or (cp < 128 and std.ascii.isDigit(@intCast(cp)))))
            {
                self.file_ed_goto[self.file_ed_goto_len] = @intCast(cp);
                self.file_ed_goto_len += 1;
                self.requestRedraw();
            }
            return true;
        }

        // The search prompt owns keys until Enter or Esc, exactly like Ctrl+G.
        if (self.file_ed_search_active) {
            if (key.matches(vaxis.Key.escape, .{})) {
                self.file_ed_search_active = false;
                self.file_ed_search_len = 0;
                self.requestRedraw();
                return true;
            }
            if (key.matches(vaxis.Key.enter, .{})) {
                self.fileEditorApplySearch();
                return true;
            }
            if (key.matches(vaxis.Key.backspace, .{})) {
                self.file_ed_search_len -|= 1;
                self.requestRedraw();
                return true;
            }
            if (key.matches('i', .{ .ctrl = true })) {
                self.file_ed_search_icase = !self.file_ed_search_icase;
                self.fileEditorSetNotice(if (self.file_ed_search_icase) "Search: case-insensitive" else "Search: case-sensitive");
                return true;
            }
            const cp = key.codepoint;
            if (!ctrl and !alt and cp >= 32 and cp < 127 and self.file_ed_search_len < self.file_ed_search_buf.len) {
                self.file_ed_search_buf[self.file_ed_search_len] = @intCast(cp);
                self.file_ed_search_len += 1;
                self.requestRedraw();
            }
            return true;
        }

        if (key.matches(vaxis.Key.escape, .{})) {
            if (self.file_ed_visual) {
                self.file_ed_visual = false;
                self.file_ed_sel = null;
                self.requestRedraw();
                return true;
            }
            if (self.file_ed_dirty and !self.file_ed_dirty_ack) {
                self.file_ed_dirty_ack = true;
                self.fileEditorSetNotice("Unsaved changes · Esc again to discard, Ctrl+S to save");
                return true;
            }
            self.closeFileEditor();
            return true;
        }
        if (key.matches(vaxis.Key.enter, .{ .ctrl = true })) {
            self.fileEditorStageSelection();
            return true;
        }
        if (key.matches('s', .{ .ctrl = true })) {
            self.fileEditorSave();
            self.requestRedraw();
            return true;
        }
        if (key.matches('b', .{ .ctrl = true })) {
            // The editor owns every key, so the global Ctrl+B never reaches it.
            // Close the file first, then show the touched-files review queue.
            self.closeFileEditor();
            if (!self.openFileBoard()) self.pushInfo("file: no changed files to put on the board");
            return true;
        }
        if (key.matches('r', .{ .ctrl = true })) {
            self.file_ed_pane = switch (self.file_ed_pane) {
                .code => .diff,
                .diff => .split,
                .split => .code,
            };
            self.fileEditorSetNotice(switch (self.file_ed_pane) {
                .code => "Code view",
                .diff => "Diff vs the file as opened",
                .split => "Side by side: opened / current",
            });
            return true;
        }
        if (key.matches('g', .{ .ctrl = true })) {
            self.file_ed_goto_active = true;
            self.file_ed_goto_len = 0;
            self.requestRedraw();
            return true;
        }
        if (key.matches('f', .{ .ctrl = true })) {
            self.file_ed_search_active = true;
            self.file_ed_search_len = 0;
            self.requestRedraw();
            return true;
        }
        if (!ctrl and !alt and (key.codepoint == 'n' or key.codepoint == 'N') and self.file_ed_search_hits.items.len > 0) {
            self.fileEditorSearchNext(if (key.codepoint == 'n') 1 else -1);
            return true;
        }
        if (ctrl and (key.codepoint == 'z' or key.codepoint == 'Z')) {
            const changed = if (key.mods.shift) self.file_ed.redo() else self.file_ed.undo();
            if (changed) self.fileEditorAfterEdit();
            return true;
        }
        if (key.codepoint == 'd' and ctrl) {
            if (key.mods.shift) self.file_ed.duplicateLine() else self.file_ed.deleteLine();
            self.fileEditorAfterEdit();
            return true;
        }
        if (key.matches(vaxis.Key.up, .{ .alt = true })) {
            self.file_ed.moveLine(false);
            self.fileEditorAfterEdit();
            return true;
        }
        if (key.matches(vaxis.Key.down, .{ .alt = true })) {
            self.file_ed.moveLine(true);
            self.fileEditorAfterEdit();
            return true;
        }
        if (key.matches('a', .{ .ctrl = true })) {
            self.file_ed_visual = true;
            self.file_ed_anchor = 0;
            self.file_ed.cursor = self.file_ed.text().len;
            self.file_ed_sel = filerange.normalize(1, filerange.lineCount(self.file_ed.text()), filerange.lineCount(self.file_ed.text()));
            self.requestRedraw();
            return true;
        }
        // Vim-style visual line mode, as in the composer: `v` anchors, motions
        // extend, `y` sends the selection to the prompt, `d` deletes it.
        if (!ctrl and !alt and key.codepoint == 'v') {
            self.file_ed_visual = !self.file_ed_visual;
            if (self.file_ed_visual) {
                self.file_ed_anchor = self.file_ed.cursor;
            } else {
                self.file_ed_sel = null;
            }
            self.requestRedraw();
            return true;
        }
        if (self.file_ed_visual and !ctrl and !alt and (key.codepoint == 'y' or key.codepoint == 'Y')) {
            self.fileEditorStageSelection();
            return true;
        }
        if (self.file_ed_visual and !ctrl and !alt and (key.codepoint == 'd' or key.codepoint == 'D')) {
            self.fileEditorDeleteSelection();
            return true;
        }
        if (self.file_ed_visual and !ctrl and !alt and (key.codepoint == 'j' or key.codepoint == 'k')) {
            if (key.codepoint == 'j') self.file_ed.moveDown() else self.file_ed.moveUp();
            self.file_ed_sel = fileview.rangeForOffsets(self.file_ed.text(), self.file_ed_anchor, self.file_ed.cursor);
            self.requestRedraw();
            return true;
        }

        if (key.matches(vaxis.Key.backspace, .{})) {
            if (self.file_ed_visual) self.fileEditorDeleteSelection() else self.file_ed.deleteBefore();
            self.fileEditorAfterEdit();
            return true;
        }
        if (key.matches(vaxis.Key.delete, .{})) {
            if (self.file_ed_visual) {
                self.fileEditorDeleteSelection();
            } else if (ctrl or alt) {
                self.file_ed.deleteWordAfter();
            } else {
                self.file_ed.deleteAfter();
            }
            self.fileEditorAfterEdit();
            return true;
        }
        const up = key.matches(vaxis.Key.up, .{}) or (!ctrl and !alt and key.codepoint == 'k');
        const down = key.matches(vaxis.Key.down, .{}) or (!ctrl and !alt and key.codepoint == 'j');
        if (up or down) {
            if (up) self.file_ed.moveUp() else self.file_ed.moveDown();
            if (self.file_ed_visual) self.file_ed_sel = fileview.rangeForOffsets(self.file_ed.text(), self.file_ed_anchor, self.file_ed.cursor);
            self.requestRedraw();
            return true;
        }
        if (key.matches(vaxis.Key.home, .{}) or (ctrl and key.matches('h', .{}))) {
            self.file_ed.moveToStart();
            if (self.file_ed_visual) self.file_ed_sel = fileview.rangeForOffsets(self.file_ed.text(), self.file_ed_anchor, self.file_ed.cursor);
            self.requestRedraw();
            return true;
        }
        if (key.matches(vaxis.Key.end, .{}) or (ctrl and key.matches('e', .{}))) {
            self.file_ed.moveToEnd();
            if (self.file_ed_visual) self.file_ed_sel = fileview.rangeForOffsets(self.file_ed.text(), self.file_ed_anchor, self.file_ed.cursor);
            self.requestRedraw();
            return true;
        }
        if (key.matches(vaxis.Key.left, .{})) {
            if (ctrl or alt) self.file_ed.moveWordLeft() else self.file_ed.moveLeft();
            self.requestRedraw();
            return true;
        }
        if (key.matches(vaxis.Key.right, .{})) {
            if (ctrl or alt) self.file_ed.moveWordRight() else self.file_ed.moveRight();
            self.requestRedraw();
            return true;
        }
        if (!ctrl and !alt and key.codepoint > 0) {
            if (key.matches(vaxis.Key.enter, .{})) {
                if (self.file_ed_visual) self.fileEditorDeleteSelection();
                // Carry the current line's leading whitespace into the new
                // line. Tabs and spaces are copied verbatim: no invented
                // indentation width, no configuration to teach the user.
                const text = self.file_ed.text();
                const line_no = fileview.lineOfOffset(text, self.file_ed.cursor);
                const line = filerange.lineAt(text, line_no);
                var indent_len: usize = 0;
                while (indent_len < line.len and (line[indent_len] == ' ' or line[indent_len] == '\t')) indent_len += 1;
                // Copy BEFORE insert: the editor may reallocate its buffer and
                // `line` would then point into freed memory.
                var indent_buf: [64]u8 = undefined;
                const n = @min(indent_len, indent_buf.len);
                @memcpy(indent_buf[0..n], line[0..n]);
                self.file_ed.insert("\n") catch {};
                if (n > 0) self.file_ed.insert(indent_buf[0..n]) catch {};
            } else {
                if (self.file_ed_visual) self.fileEditorDeleteSelection();
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(key.codepoint, &buf) catch return true;
                self.file_ed.insert(buf[0..n]) catch {};
            }
            self.fileEditorAfterEdit();
        }
        return true;
    }

    /// Line under a screen row of the file editor's text pane, or null when
    /// the row is not part of it. 1-based, clamped to the file.
    fn fileEditorLineAt(self: *const Model, row: u16) ?usize {
        const g = self.file_ed_geom;
        if (!g.active) return null;
        const rows: u16 = @intCast(g.rows);
        if (row < g.top_row or row >= g.top_row +| rows) return null;
        const text = self.file_ed.text();
        const line = g.first_line + @as(usize, row - g.top_row);
        return fileview.clampLine(text, line);
    }

    /// Mouse in the file editor: the wheel scrolls (the caret is the scroll
    /// anchor), a click puts the caret on the clicked line and Shift+click or
    /// a drag extends the line selection.
    ///
    /// Column-precise placement is deliberately not attempted: the row-to-line
    /// map is exact, but the column would have to re-measure graphemes without
    /// the terminal, and a caret one cell off is worse than one on the line.
    pub fn fileEditorHandleMouse(self: *Model, m: vaxis.Mouse) bool {
        if (!self.file_ed_active) return false;
        switch (m.type) {
            .motion => {
                // Hover feedback: the line under the pointer gets a subtle
                // band. Leaving the text pane clears it.
                const line: ?usize = if (m.row < 0) null else self.fileEditorLineAt(@intCast(m.row));
                if (self.file_ed_hover_line == line) return false;
                self.file_ed_hover_line = line;
                self.requestRedraw();
                return true;
            },
            .press => switch (m.button) {
                .wheel_up, .wheel_down => {
                    var i: usize = 0;
                    while (i < 3) : (i += 1) {
                        if (m.button == .wheel_up) self.file_ed.moveUp() else self.file_ed.moveDown();
                    }
                    self.requestRedraw();
                    return true;
                },
                .left => {
                    if (m.row < 0) return false;
                    const line = self.fileEditorLineAt(@intCast(m.row)) orelse return false;
                    const text = self.file_ed.text();
                    const old_cursor = self.file_ed.cursor;
                    self.file_ed.cursor = fileview.offsetOfLine(text, line);
                    if (m.mods.shift) {
                        if (!self.file_ed_visual) {
                            self.file_ed_visual = true;
                            self.file_ed_anchor = old_cursor;
                        }
                    } else {
                        self.file_ed_visual = false;
                        self.file_ed_sel = null;
                    }
                    if (self.file_ed_visual) {
                        self.file_ed_sel = fileview.rangeForOffsets(text, self.file_ed_anchor, self.file_ed.cursor);
                    }
                    self.requestRedraw();
                    return true;
                },
                else => return false,
            },
            .drag => {
                if (m.row < 0) return false;
                const line = self.fileEditorLineAt(@intCast(m.row)) orelse return false;
                const text = self.file_ed.text();
                if (!self.file_ed_visual) {
                    self.file_ed_visual = true;
                    self.file_ed_anchor = self.file_ed.cursor;
                }
                self.file_ed.cursor = fileview.offsetOfLine(text, line);
                self.file_ed_sel = fileview.rangeForOffsets(text, self.file_ed_anchor, self.file_ed.cursor);
                self.requestRedraw();
                return true;
            },
            else => return false,
        }
    }

    pub fn openListening(self: *Model) bool {
        if (self.listening.count() == 0) return false;
        if (self.file_ed_active) self.closeFileEditor();
        if (self.file_board_active) self.closeFileBoard();
        self.listening_active = true;
        self.requestRedraw();
        return true;
    }

    pub fn closeListening(self: *Model) void {
        self.listening_active = false;
        self.requestRedraw();
    }

    pub fn listeningHandleKey(self: *Model, key: vaxis.Key) bool {
        if (!self.listening_active) return false;
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
            self.closeListening();
        }
        return true;
    }

    /// Open the file-intelligence board. It is a presentation of the SAME
    /// structured entries `/file list` uses — no new truth is invented here.
    pub fn openFileBoard(self: *Model) bool {
        if (self.file_intel_len == 0) return false;
        if (self.file_ed_active) self.closeFileEditor();
        self.listening_active = false;
        // The review queue opens on the most recent file, like `/file show`.
        self.file_board_sel = self.file_intel_len - 1;
        self.file_board_active = true;
        self.requestRedraw();
        return true;
    }

    pub fn closeFileBoard(self: *Model) void {
        self.file_board_active = false;
        self.requestRedraw();
    }

    fn fileBoardMove(self: *Model, delta: i8) void {
        if (self.file_intel_len == 0) return;
        const n: isize = @intCast(self.file_intel_len);
        var cur: isize = @intCast(self.file_board_sel);
        cur = @mod(cur + @as(isize, delta), n);
        self.file_board_sel = @intCast(cur);
        self.requestRedraw();
    }

    /// Card under a screen row of the file board, or null (header, gap
    /// between cards, or past the list). Mirrors the layout in
    /// `drawFileBoard`: cards are three rows apart, two rows each, starting
    /// at row 2.
    pub fn fileBoardHitTest(self: *const Model, height: u16, row: u16) ?usize {
        if (!self.file_board_active or height < 10 or row < 2) return null;
        const body_h: usize = height - 3;
        const first: usize = if (self.file_board_sel >= body_h / 3) self.file_board_sel - body_h / 3 else 0;
        const rel: usize = row - 2;
        if (rel % 3 >= 2) return null; // the gap row between cards
        const shown = rel / 3;
        if (shown + 2 >= body_h) return null; // same guard as the draw
        const idx = first + shown;
        if (idx >= @min(self.file_intel_len, max_file_intel)) return null;
        return idx;
    }

    /// Mouse over the file board: motion selects the card under the pointer,
    /// the wheel moves and a left click opens it (the same as Enter).
    pub fn fileBoardHandleMouse(self: *Model, height: u16, m: vaxis.Mouse) bool {
        if (!self.file_board_active or m.row < 0) return false;
        const row: u16 = @intCast(m.row);
        switch (m.type) {
            .motion => {
                const idx = self.fileBoardHitTest(height, row) orelse return false;
                if (self.file_board_sel == idx) return false;
                self.file_board_sel = idx;
                self.requestRedraw();
                return true;
            },
            .press => switch (m.button) {
                .wheel_up, .wheel_down => {
                    self.fileBoardMove(if (m.button == .wheel_up) -1 else 1);
                    return true;
                },
                .left => {
                    const idx = self.fileBoardHitTest(height, row) orelse return false;
                    self.file_board_sel = idx;
                    _ = self.fileBoardHandleKey(.{ .codepoint = vaxis.Key.enter });
                    return true;
                },
                else => return false,
            },
            else => return false,
        }
    }

    /// Enter opens the selected entry in the review editor; Ctrl+D jumps to
    /// its diff paragraph; Esc closes the board.
    pub fn fileBoardHandleKey(self: *Model, key: vaxis.Key) bool {
        if (!self.file_board_active) return false;
        if (key.matches(vaxis.Key.escape, .{})) {
            self.closeFileBoard();
            return true;
        }
        if (key.matches(vaxis.Key.up, .{}) or (!key.mods.ctrl and key.codepoint == 'k')) {
            self.fileBoardMove(-1);
            return true;
        }
        if (key.matches(vaxis.Key.down, .{}) or (!key.mods.ctrl and key.codepoint == 'j')) {
            self.fileBoardMove(1);
            return true;
        }
        if (key.matches(vaxis.Key.home, .{}) or (!key.mods.ctrl and key.codepoint == 'g')) {
            self.file_board_sel = 0;
            self.requestRedraw();
            return true;
        }
        if (key.matches(vaxis.Key.end, .{}) or (!key.mods.ctrl and key.codepoint == 'G')) {
            self.file_board_sel = self.file_intel_len -| 1;
            self.requestRedraw();
            return true;
        }
        if (key.matches(vaxis.Key.enter, .{})) {
            const e = &self.file_intel[self.file_board_sel];
            const path = e.pathOf();
            self.closeFileBoard();
            _ = self.openFileEditor(path);
            return true;
        }
        if (key.matches('d', .{ .ctrl = true })) {
            const idx = self.file_board_sel;
            self.closeFileBoard();
            _ = self.showFileIntelFocus(idx, true);
            return true;
        }
        if (key.matches(vaxis.Key.enter, .{ .ctrl = true })) {
            const e = &self.file_intel[self.file_board_sel];
            var buf: [filesview.path_max + 4]u8 = undefined;
            const msg = std.mem.print(&buf, "@{s} ", .{e.pathOf()}) catch return true;
            self.closeFileBoard();
            insertIntoInput(self, msg);
            return true;
        }
        // Any other key closes the board instead of leaking into the composer.
        return true;
    }

    /// The Settings screen owns every key while it is open, like the picker.
    /// Returns true when the key was consumed.
    pub fn settingsHandleKey(self: *Model, key: vaxis.Key) bool {
        if (!self.settings_active) return false;
        const sec = configmenu.all_sections[@min(self.settings_section, configmenu.all_sections.len - 1)];
        const rows = configmenu.settingsFor(sec);
        switch (key.codepoint) {
            9 => { // Tab: switch column
                self.settings_col = if (self.settings_col == 0) 1 else 0;
                return true;
            },
            57352 => { // up
                if (self.settings_col == 0) {
                    if (self.settings_section > 0) {
                        self.settings_section -= 1;
                        self.settings_row = 0;
                    }
                } else if (self.settings_row > 0) {
                    self.settings_row -= 1;
                }
                return true;
            },
            57353 => { // down
                if (self.settings_col == 0) {
                    if (self.settings_section + 1 < configmenu.all_sections.len) {
                        self.settings_section += 1;
                        self.settings_row = 0;
                    }
                } else if (self.settings_row + 1 < rows.len) {
                    self.settings_row += 1;
                }
                return true;
            },
            0x0D => { // Enter
                if (self.settings_col == 0) {
                    self.settings_col = 1;
                    self.settings_row = @min(self.settings_row, rows.len -| 1);
                    return true;
                }
                if (self.settings_row >= rows.len) return true;
                agent.applySettingsRow(self, rows[self.settings_row], .enter);
                return true;
            },
            0x1b => { // Esc: back to sections, then close
                if (self.settings_col == 1) {
                    self.settings_col = 0;
                } else {
                    self.settingsClose();
                }
                return true;
            },
            0x08, 127 => { // backspace: previous value
                if (self.settings_col == 1 and self.settings_row < rows.len) {
                    agent.applySettingsRow(self, rows[self.settings_row], .prev);
                }
                return true;
            },
            else => {
                // ← / → cycle a value when a row is selected.
                if (key.codepoint == 57356 or key.codepoint == 57357) {
                    if (self.settings_col == 1 and self.settings_row < rows.len) {
                        agent.applySettingsRow(self, rows[self.settings_row], if (key.codepoint == 57357) .next else .prev);
                    }
                    return true;
                }
                return true; // capture everything else while the screen is up
            },
        }
    }

    // ── `/copy` ──────────────────────────────────────────────────────────

    /// Keeps what the picker needs while it is open. It takes OWNERSHIP: the
    /// previous one is freed, so opening the picker twice does not leak the
    /// first answer.
    pub fn setCopyCtx(self: *Model, ctx: copytext.Ctx) void {
        if (self.copy_ctx) |*old| old.deinit();
        self.copy_ctx = ctx;
    }

    /// Takes the context back. The caller owns it from that moment on.
    pub fn takeCopyCtx(self: *Model) ?copytext.Ctx {
        const ctx = self.copy_ctx orelse return null;
        self.copy_ctx = null;
        return ctx;
    }

    /// The text waiting to go to the clipboard as OSC 52.
    pub fn setCopyPending(self: *Model, text: []const u8) void {
        if (self.copy_pending) |old| self.allocator.free(old);
        self.copy_pending = self.allocator.dupe(u8, text) catch null;
    }

    /// Hands the pending text to vaxis, which writes it as OSC 52.
    ///
    /// It goes through the RENDER: vaxis writes the escape sequence with the
    /// frame, so the next frame knows about it. Writing it straight to the
    /// tty is what produced the `^[]52;c;…` wall of visible text on the
    /// terminals that do not implement OSC 52 (see `copySelectedText`).
    pub fn flushCopyPending(self: *Model, ctx: *vxfw.EventContext) void {
        const text = self.copy_pending orelse return;
        self.copy_pending = null;
        defer self.allocator.free(text);
        // Every clipboard route gets the SAME cleanup: a path copied by
        // `/file copy`, a selected answer, or a diff snippet should not carry
        // CRLF or trailing padding from the painted grid.
        const cleaned = cliptext.clean(self.allocator, text) catch {
            ctx.copyToClipboard(text) catch {};
            return;
        };
        defer self.allocator.free(cleaned.text);
        if (cleaned.text.len == 0) return;
        ctx.copyToClipboard(cleaned.text) catch {};
    }

    fn pickerRefilter(self: *Model) void {
        // caller holds lock
        const q = self.picker_query[0..self.picker_query_len];
        self.picker_filtered.clearRetainingCapacity();

        if (self.picker_tag == sessions_picker_tag) {
            // Phase 29.5: three-tier search over session_picker_entries.
            // Rebuild picker_items from the canonical entries (or search results).
            for (self.picker_items.items) |it| {
                self.allocator.free(it.label);
                if (it.desc.len > 0) self.allocator.free(it.desc);
            }
            self.picker_items.clearRetainingCapacity();
            // Keep paths aligned with picker_items so onSessionPick resolves correctly.
            for (self.session_picker_paths.items) |p| self.allocator.free(p);
            self.session_picker_paths.clearRetainingCapacity();

            const now = if (self.io_ready) std.Io.Timestamp.now(self.io, .real).toSeconds() else 0;
            var now_buf: [32]u8 = undefined;

            if (q.len == 0) {
                // Show all entries.
                for (self.session_picker_entries.items) |e| {
                    const session_id = std.fs.path.basename(e.path);
                    const title = e.title(session_id);
                    const age = sessionindex.ageLabel(now, e.created_at, &now_buf);
                    const label = self.allocator.dupe(u8, title) catch "";
                    var sbuf: [24]u8 = undefined;
                    const sz = if (e.size_bytes > 0) (std.mem.print(&sbuf, "{d} KB", .{e.size_bytes / 1024}) catch "") else "";
                    const summary = if (e.summary.len > 0) e.summary else (if (e.last_prompt.len > 0) e.last_prompt else "");
                    const desc = if (summary.len > 0 and e.tag.len > 0 and sz.len > 0)
                        (std.fmt.allocPrint(self.allocator, "{s} · {s} · #{s} · {s}", .{ age, sz, e.tag, summary }) catch self.allocator.dupe(u8, age) catch "")
                    else if (summary.len > 0 and e.tag.len > 0)
                        (std.fmt.allocPrint(self.allocator, "{s} · #{s} · {s}", .{ age, e.tag, summary }) catch self.allocator.dupe(u8, age) catch "")
                    else if (summary.len > 0 and sz.len > 0)
                        (std.fmt.allocPrint(self.allocator, "{s} · {s} · {s}", .{ age, sz, summary }) catch self.allocator.dupe(u8, age) catch "")
                    else if (summary.len > 0)
                        (std.fmt.allocPrint(self.allocator, "{s} · {s}", .{ age, summary }) catch self.allocator.dupe(u8, age) catch "")
                    else if (e.tag.len > 0 and sz.len > 0)
                        (std.fmt.allocPrint(self.allocator, "{s} · {s} · #{s}", .{ age, sz, e.tag }) catch self.allocator.dupe(u8, age) catch "")
                    else if (e.tag.len > 0)
                        (std.fmt.allocPrint(self.allocator, "{s} · #{s}", .{ age, e.tag }) catch self.allocator.dupe(u8, age) catch "")
                    else if (sz.len > 0)
                        (std.fmt.allocPrint(self.allocator, "{s} · {s}", .{ age, sz }) catch self.allocator.dupe(u8, age) catch "")
                    else
                        self.allocator.dupe(u8, age) catch "";
                    self.picker_items.append(self.allocator, .{ .label = label, .desc = desc }) catch {
                        self.allocator.free(label);
                        if (desc.len > 0) self.allocator.free(desc);
                    };
                    const pd = self.allocator.dupe(u8, e.path) catch "";
                    _ = self.session_picker_paths.append(self.allocator, pd) catch self.allocator.free(pd);
                }
            } else {
                // Tier 3: semantic search — stateful, optional. When active,
                // delegate to the `task` subagent (effort low, depth 1, 24k
                // budget). While searching, show "Searching…" in the footer
                // and wait for results (requires network/LLM).
                if (self.session_picker_semantic and self.session_picker_semantic_searching) {
                    // Waiting for semantic results — show nothing but the
                    // "Searching…" status in the footer (painted by drawPicker).
                    self.picker_sel = 0;
                } else if (self.session_picker_semantic and self.session_picker_semantic_results.items.len > 0) {
                    // Show semantic results.
                    for (self.session_picker_semantic_results.items) |path| {
                        var found: ?sessionindex.Entry = null;
                        for (self.session_picker_entries.items) |e| {
                            if (std.mem.eql(u8, e.path, path)) {
                                found = e;
                                break;
                            }
                        }
                        if (found) |e| {
                            const session_id = std.fs.path.basename(e.path);
                            const title = e.title(session_id);
                            const age = sessionindex.ageLabel(now, e.created_at, &now_buf);
                            const label = self.allocator.dupe(u8, title) catch "";
                            const summary = if (e.summary.len > 0) e.summary else (if (e.last_prompt.len > 0) e.last_prompt else "");
                            const desc = if (summary.len > 0 and e.tag.len > 0)
                                (std.fmt.allocPrint(self.allocator, "{s} · #{s} · {s}", .{ age, e.tag, summary }) catch self.allocator.dupe(u8, age) catch "")
                            else if (summary.len > 0)
                                (std.fmt.allocPrint(self.allocator, "{s} · {s}", .{ age, summary }) catch self.allocator.dupe(u8, age) catch "")
                            else if (e.tag.len > 0)
                                (std.fmt.allocPrint(self.allocator, "{s} · #{s}", .{ age, e.tag }) catch self.allocator.dupe(u8, age) catch "")
                            else
                                self.allocator.dupe(u8, age) catch "";
                            self.picker_items.append(self.allocator, .{ .label = label, .desc = desc }) catch {
                                self.allocator.free(label);
                                if (desc.len > 0) self.allocator.free(desc);
                            };
                            const pd2 = self.allocator.dupe(u8, e.path) catch "";
                            _ = self.session_picker_paths.append(self.allocator, pd2) catch self.allocator.free(pd2);
                        }
                    }
                } else {
                    var all_hits: std.ArrayList(session_search.SessionHit) = .empty;
                    defer all_hits.deinit(self.allocator);

                    // Tier 1: title substring — always runs, instant.
                    const title_hits: ?[]session_search.SessionHit = session_search.searchTitle(self.allocator, self.session_picker_entries.items, q) catch null;
                    if (title_hits) |h| {
                        defer self.allocator.free(h);
                        for (h) |hit| {
                            all_hits.append(self.allocator, hit) catch {};
                        }
                    }

                    // Tier 2: transcript fuzzy — debounced. Only runs after the user
                    // pauses typing for `picker_transcript_debounce_s`. While typing,
                    // only tier-1 results are shown (Phase 29.5).
                    const debounce_ok = self.picker_query_changed_at == 0 or now - self.picker_query_changed_at >= picker_transcript_debounce_s;
                    if (debounce_ok) {
                        const transcript_hits: ?[]session_search.SessionHit = session_search.searchTranscript(self.allocator, self.io, self.session_picker_entries.items, q) catch null;
                        if (transcript_hits) |h| {
                            defer self.allocator.free(h);
                            for (h) |hit| {
                                all_hits.append(self.allocator, hit) catch {};
                            }
                        }
                    }

                    const ranked: ?[]session_search.SessionHit = session_search.rankHits(self.allocator, all_hits.items) catch null;
                    if (ranked) |h| {
                        defer self.allocator.free(h);
                        // `ranked` may be empty on error; that's fine, shows nothing.
                        for (h) |hit| {
                            const session_id = std.fs.path.basename(hit.entry.path);
                            const title = hit.entry.title(session_id);
                            const label = self.allocator.dupe(u8, title) catch "";
                            var desc: []const u8 = "";
                            var desc_owned: ?[]u8 = null;
                            if (hit.tier == .transcript and hit.snippet.len > 0) {
                                desc_owned = self.allocator.dupe(u8, hit.snippet) catch null;
                                if (desc_owned) |d| desc = d;
                            } else {
                                const age = sessionindex.ageLabel(now, hit.entry.created_at, &now_buf);
                                const summary = if (hit.entry.summary.len > 0) hit.entry.summary else (if (hit.entry.last_prompt.len > 0) hit.entry.last_prompt else "");
                                desc_owned = if (summary.len > 0 and hit.entry.tag.len > 0)
                                    (std.fmt.allocPrint(self.allocator, "{s} · #{s} · {s}", .{ age, hit.entry.tag, summary }) catch null)
                                else if (summary.len > 0)
                                    (std.fmt.allocPrint(self.allocator, "{s} · {s}", .{ age, summary }) catch null)
                                else if (hit.entry.tag.len > 0)
                                    (std.fmt.allocPrint(self.allocator, "{s} · #{s}", .{ age, hit.entry.tag }) catch null)
                                else
                                    (self.allocator.dupe(u8, age) catch null);
                                if (desc_owned) |d| desc = d;
                            }
                            self.picker_items.append(self.allocator, .{ .label = label, .desc = desc }) catch {
                                self.allocator.free(label);
                                if (desc_owned) |d| self.allocator.free(d);
                            };
                            const pdupe = self.allocator.dupe(u8, hit.entry.path) catch "";
                            _ = self.session_picker_paths.append(self.allocator, pdupe) catch self.allocator.free(pdupe);
                        }
                    }
                }
            }
            // The session branch rebuilds items, so the visible list must be
            // rebuilt too. Without this `picker_filtered` stays empty and the
            // picker opens blank: `/session` showed nothing even with sessions
            // on disk. Paths stay aligned 1:1 with items so `onSessionPick`
            // and F2 never see an index past the end (index 22 len 21).
            for (0..self.picker_items.items.len) |ix| {
                self.picker_filtered.append(self.allocator, ix) catch break;
            }
        } else if (q.len == 0) {
            for (self.picker_items.items, 0..) |_, ix| {
                self.picker_filtered.append(self.allocator, ix) catch {};
            }
        } else {
            // Score-ranked, like the palette: the best match leads, ties
            // keep caller order (stable insertion sort, the same one
            // `fuzzy.rank` uses for the @file popup).
            var scored: std.ArrayList(fuzzy.Scored) = .empty;
            defer scored.deinit(self.allocator);
            var buf: [128]u32 = undefined;
            for (self.picker_items.items, 0..) |it, ix| {
                if (fuzzy.highlightPositions(it.label, q, &buf)) |n| {
                    scored.append(self.allocator, .{ .index = ix, .score = fuzzy.score(it.label, q, n, buf[0..n]) }) catch {};
                }
            }
            const items = scored.items;
            var i: usize = 1;
            while (i < items.len) : (i += 1) {
                const key = items[i];
                var j = i;
                while (j > 0 and items[j - 1].score < key.score) : (j -= 1) {
                    items[j] = items[j - 1];
                }
                items[j] = key;
            }
            for (items) |s| self.picker_filtered.append(self.allocator, s.index) catch {};
        }

        if (self.picker_sel >= self.picker_filtered.items.len) {
            self.picker_sel = if (self.picker_filtered.items.len > 0) self.picker_filtered.items.len - 1 else 0;
        }
    }

    /// Handles a key with the picker open. Returns true if it consumed it.
    pub fn pickerHandleKey(self: *Model, key: vaxis.Key) bool {
        self.lock();
        if (!self.picker_active) {
            self.unlock();
            return false;
        }
        const is_sessions = self.picker_tag == sessions_picker_tag;
        const visible: usize = self.pickerVisibleRows();

        // Session picker chords (29.4/29.5): must not become filter text.
        if (is_sessions) {
            if (key.matches('s', .{ .ctrl = true })) {
                if (self.session_picker_semantic_searching) {
                    self.session_picker_semantic_searching = false;
                    self.session_picker_semantic = false;
                    for (self.session_picker_semantic_results.items) |p| self.allocator.free(p);
                    self.session_picker_semantic_results.clearRetainingCapacity();
                    self.pickerRefilter();
                    self.unlock();
                    return true;
                }
                self.session_picker_semantic = true;
                self.session_picker_semantic_searching = true;
                self.beginWorker();
                self.unlock();
                const th = std.Thread.spawn(.{}, sessionSemanticSearchThread, .{self}) catch {
                    self.endWorker();
                    self.lock();
                    self.session_picker_semantic_searching = false;
                    self.pickerRefilter();
                    self.unlock();
                    return true;
                };
                th.detach();
                return true;
            }
            if (key.matches('a', .{ .ctrl = true })) {
                self.session_picker_scope = .all;
                self.unlock();
                self.reloadSessionPickerScope();
                return true;
            }
            if (key.matches('b', .{ .ctrl = true })) {
                self.session_picker_scope = .branch;
                self.unlock();
                self.reloadSessionPickerScope();
                return true;
            }
            if (key.matches('v', .{ .ctrl = true })) {
                self.session_picker_preview = !self.session_picker_preview;
                if (self.session_picker_preview) self.loadSessionPickerPreview();
                self.unlock();
                return true;
            }
        }

        switch (key.codepoint) {
            57352 => { // up (29.4): on first row, stay (filter remains the input)
                if (self.picker_sel > 0) self.picker_sel -= 1;
                if (is_sessions and self.session_picker_preview) self.loadSessionPickerPreview();
            },
            57353 => { // down
                if (self.picker_sel + 1 < self.picker_filtered.items.len) self.picker_sel += 1;
                if (is_sessions and self.session_picker_preview) self.loadSessionPickerPreview();
            },
            0x0D => { // enter: select
                const ix = if (self.picker_sel < self.picker_filtered.items.len)
                    self.picker_filtered.items[self.picker_sel]
                else
                    null;
                const cb = self.picker_cb;
                const cb_idx = self.picker_cb_idx;
                const tag = self.picker_tag;
                const label = if (ix) |i|
                    if (i < self.picker_items.items.len)
                        self.allocator.dupe(u8, self.picker_items.items[i].label) catch null
                    else
                        null
                else
                    null;
                self.unlock();
                self.closePicker();
                // The INDEX flavour first: it is the one that knows WHICH row
                // was chosen, and the label is only a thing to read.
                if (cb_idx) |f| {
                    if (ix) |i| f(self, tag, i);
                } else if (label) |l| {
                    if (cb) |f| f(self, tag, l);
                }
                if (label) |l| self.allocator.free(l);
                return true;
            },
            27 => { // esc (29.4): clear filter when filtering, else cancel semantic/close
                if (self.session_picker_semantic_searching) {
                    self.session_picker_semantic_searching = false;
                    self.unlock();
                    self.pickerRefilter();
                    return true;
                }
                if (self.session_picker_semantic) {
                    self.session_picker_semantic = false;
                    self.session_picker_semantic_results.clearRetainingCapacity();
                    self.unlock();
                    self.pickerRefilter();
                    return true;
                }
                if (self.picker_query_len > 0) {
                    self.picker_query_len = 0;
                    self.picker_sel = 0;
                    self.picker_scroll = 0;
                    self.pickerRefilter();
                    self.unlock();
                    return true;
                }
                const cancel = self.picker_cancel_cb;
                const tag = self.picker_tag;
                self.unlock();
                self.closePicker();
                if (cancel) |f| f(self, tag);
                return true;
            },
            57365 => { // F2: rename
                const rename_cb = self.picker_rename_cb;
                const ix = if (self.picker_sel < self.picker_filtered.items.len)
                    self.picker_filtered.items[self.picker_sel]
                else
                    null;
                if (rename_cb) |f| {
                    if (ix) |i| {
                        // Bounds guard: stale filtered indices after a rebuild
                        // must not panic (index 22 len 21).
                        if (i >= self.session_picker_paths.items.len or i >= self.picker_items.items.len) {
                            self.unlock();
                            return true;
                        }
                        // Remember which session path is being renamed so the
                        // callback can look it up (the label alone is not enough
                        // — two sessions can share a title).
                        self.picker_rename_target = self.allocator.dupe(u8, self.session_picker_paths.items[i]) catch null;
                        const label = self.allocator.dupe(u8, self.picker_items.items[i].label) catch null;
                        if (label) |l| {
                            self.unlock();
                            f(self, self.picker_tag, l);
                            self.allocator.free(l);
                            return true;
                        }
                    }
                }
                self.unlock();
                return true;
            },
            127, 8 => { // backspace
                if (self.picker_query_len > 0) self.picker_query_len -= 1;
                self.picker_sel = 0;
                self.picker_scroll = 0;
                self.picker_query_changed_at = if (self.io_ready) std.Io.Timestamp.now(self.io, .real).toSeconds() else 0;
                self.pickerRefilter();
                if (is_sessions and self.session_picker_preview) self.loadSessionPickerPreview();
            },
            else => |cp| {
                if (!key.mods.ctrl and !key.mods.alt and cp >= 0x20 and cp < 0x7F and self.picker_query_len < self.picker_query.len) {
                    self.picker_query[self.picker_query_len] = @intCast(cp);
                    self.picker_query_len += 1;
                    self.picker_sel = 0;
                    self.picker_scroll = 0;
                    self.picker_query_changed_at = if (self.io_ready) std.Io.Timestamp.now(self.io, .real).toSeconds() else 0;
                    self.pickerRefilter();
                    if (is_sessions and self.session_picker_preview) self.loadSessionPickerPreview();
                }
            },
        }
        // adjust scroll so sel is visible
        if (self.picker_sel < self.picker_scroll) self.picker_scroll = self.picker_sel;
        if (self.picker_sel >= self.picker_scroll + visible) self.picker_scroll = self.picker_sel - visible + 1;
        self.unlock();
        return true;
    }

    fn clearSessionPickerPreview(self: *Model) void {
        self.session_picker_preview = false;
        if (self.session_picker_preview_path) |p| {
            self.allocator.free(p);
            self.session_picker_preview_path = null;
        }
        for (self.session_picker_preview_lines.items) |l| self.allocator.free(l);
        self.session_picker_preview_lines.clearRetainingCapacity();
    }

    fn loadSessionPickerPreview(self: *Model) void {
        // Lazily render the focused session with the same markdown parser/styles
        // as the live transcript (never a summary). 29.4.
        self.clearSessionPickerPreview();
        self.session_picker_preview = true;
        if (self.picker_tag != sessions_picker_tag) return;
        const ix = if (self.picker_sel < self.picker_filtered.items.len)
            self.picker_filtered.items[self.picker_sel]
        else
            return;
        if (ix >= self.session_picker_paths.items.len) return;
        const path = self.session_picker_paths.items[ix];
        self.session_picker_preview_path = self.allocator.dupe(u8, path) catch null;
        if (!self.io_ready) return;

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(1024 * 1024)) catch return;
        var line_it = std.mem.splitScalar(u8, data, '\n');
        while (line_it.next()) |raw| {
            if (raw.len == 0) continue;
            const line = if (raw[0] == 'z' and zjsonl.isCompressed(raw))
                (zjsonl.decompressInto(a, raw, 1024 * 1024) catch continue)
            else
                raw;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch continue;
            if (parsed != .object) continue;
            const obj = parsed.object;
            const role_v = obj.get("role") orelse continue;
            if (role_v != .string) continue;
            const role = role_v.string;
            const content_v = obj.get("content") orelse continue;
            if (content_v != .string) continue;
            const content = content_v.string;
            if (std.mem.eql(u8, role, "user")) {
                if (agent.isHarnessInternalUserMessage(content)) continue;
                self.appendPreviewBlock(.user, content);
            } else if (std.mem.eql(u8, role, "assistant")) {
                self.appendPreviewBlock(.assistant, content);
            } else if (std.mem.eql(u8, role, "tool")) {
                self.appendPreviewBlock(.tool_res, content);
            }
        }
        if (self.session_picker_preview_lines.items.len == 0) {
            self.appendPreviewBlock(.info, "(no previewable messages)");
        }
    }

    fn appendPreviewBlock(self: *Model, kind: md.Kind, text: []const u8) void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const blocks = md.parse(a, kind, text) catch {
            self.appendPreviewLine(kind, text);
            return;
        };
        for (blocks) |blk| {
            for (blk.lines) |segs| {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(self.allocator);
                for (segs) |seg| buf.appendSlice(self.allocator, seg.text) catch {};
                self.appendPreviewLine(blk.kind, buf.items);
            }
        }
    }

    fn appendPreviewLine(self: *Model, kind: md.Kind, text: []const u8) void {
        const prefix: u8 = switch (kind) {
            .user => 'U',
            .assistant => 'A',
            .tool, .tool_run, .tool_res => 'T',
            .error_msg => 'E',
            .diff => 'D',
            else => 'I',
        };
        const max_take: usize = 400;
        const take = @min(text.len, max_take);
        const owned = self.allocator.alloc(u8, take + 1) catch return;
        owned[0] = prefix;
        if (take > 0) @memcpy(owned[1..][0..take], text[0..take]);
        self.session_picker_preview_lines.append(self.allocator, owned) catch self.allocator.free(owned);
    }

    fn reloadSessionPickerScope(self: *Model) void {
        if (self.picker_tag != sessions_picker_tag) return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        const gpa = self.allocator;
        self.lock();
        for (self.session_picker_entries.items) |e| {
            gpa.free(e.path);
            if (e.name.len > 0) gpa.free(e.name);
            if (e.model.len > 0) gpa.free(e.model);
            if (e.custom_title.len > 0) gpa.free(e.custom_title);
            if (e.ai_title.len > 0) gpa.free(e.ai_title);
            if (e.first_prompt.len > 0) gpa.free(e.first_prompt);
            if (e.last_prompt.len > 0) gpa.free(e.last_prompt);
            if (e.agent_name.len > 0) gpa.free(e.agent_name);
        }
        self.session_picker_entries.clearRetainingCapacity();
        for (self.session_picker_paths.items) |p| gpa.free(p);
        self.session_picker_paths.clearRetainingCapacity();
        for (self.picker_items.items) |it| {
            gpa.free(it.label);
            if (it.desc.len > 0) gpa.free(it.desc);
        }
        self.picker_items.clearRetainingCapacity();
        self.picker_filtered.clearRetainingCapacity();
        self.clearSessionPickerPreview();
        const scope = self.session_picker_scope;
        const state_dir = session_mod.sessions_dir;
        const io_ready = self.io_ready;
        self.unlock();

        var entries: []sessionindex.Entry = &.{};
        if (io_ready and scope == .all) {
            const parent = std.fs.path.dirname(state_dir) orelse state_dir;
            if (std.Io.Dir.cwd().openDir(self.io, parent, .{ .iterate = true })) |dir_val| {
                var dir = dir_val;
                defer dir.close(self.io);
                var acc: std.ArrayList(sessionindex.Entry) = .empty;
                var it = dir.iterate();
                while (it.next(self.io) catch null) |ent| {
                    if (ent.kind != .directory) continue;
                    const sub = std.fs.path.join(a, &.{ parent, ent.name }) catch continue;
                    const found = sessionindex.scan(a, self.io, sub);
                    acc.appendSlice(a, found) catch {};
                }
                const here = sessionindex.scan(a, self.io, state_dir);
                acc.appendSlice(a, here) catch {};
                entries = acc.toOwnedSlice(a) catch &.{};
            } else |_| {
                entries = sessionindex.scan(a, self.io, state_dir);
            }
        } else if (io_ready) {
            // .project and .branch (branch metadata not persisted: project scope)
            entries = sessionindex.scan(a, self.io, state_dir);
        }

        self.lock();
        const now = if (self.io_ready) std.Io.Timestamp.now(self.io, .real).toSeconds() else 0;
        for (entries) |e| {
            const pth = gpa.dupe(u8, e.path) catch continue;
            const ne = sessionindex.Entry{
                .path = pth,
                .name = gpa.dupe(u8, e.name) catch "",
                .model = gpa.dupe(u8, e.model) catch "",
                .custom_title = gpa.dupe(u8, e.custom_title) catch "",
                .ai_title = gpa.dupe(u8, e.ai_title) catch "",
                .created_at = e.created_at,
                .first_prompt = gpa.dupe(u8, e.first_prompt) catch "",
                .last_prompt = gpa.dupe(u8, e.last_prompt) catch "",
                .agent_name = gpa.dupe(u8, e.agent_name) catch "",
                .size_bytes = e.size_bytes,
                .summary = gpa.dupe(u8, e.summary) catch "",
            };
            self.session_picker_entries.append(gpa, ne) catch {
                gpa.free(pth);
                continue;
            };
            const session_id = std.fs.path.basename(ne.path);
            const title = ne.title(session_id);
            const label = gpa.dupe(u8, title) catch continue;
            var age_buf: [24]u8 = undefined;
            const age = sessionindex.ageLabel(now, ne.created_at, &age_buf);
            const summary = if (ne.summary.len > 0) ne.summary else (if (ne.last_prompt.len > 0) ne.last_prompt else "");
            var desc_buf: [96]u8 = undefined;
            const desc_text = if (summary.len > 0 and ne.size_bytes > 0)
                (std.mem.print(&desc_buf, "{s} · {d} KB · {s}", .{ age, ne.size_bytes / 1024, summary }) catch age)
            else if (summary.len > 0)
                (std.mem.print(&desc_buf, "{s} · {s}", .{ age, summary }) catch age)
            else if (ne.size_bytes > 0)
                (std.mem.print(&desc_buf, "{s} · {d} KB", .{ age, ne.size_bytes / 1024 }) catch age)
            else
                age;
            const desc = gpa.dupe(u8, desc_text) catch "";
            self.picker_items.append(gpa, .{ .label = label, .desc = desc }) catch {};
            self.session_picker_paths.append(gpa, gpa.dupe(u8, ne.path) catch "") catch {};
        }
        var tbuf: [64]u8 = undefined;
        const scope_label: []const u8 = switch (scope) {
            .project => "",
            .all => " · all projects",
            .branch => " · branch (project)",
        };
        const ttext = std.mem.print(&tbuf, "Resume ({d} sessions){s}", .{ entries.len, scope_label }) catch "Resume";
        const nt = @min(ttext.len, self.picker_title.len);
        @memcpy(self.picker_title[0..nt], ttext[0..nt]);
        self.picker_title_len = nt;
        self.pickerRefilter();
        self.unlock();
    }

    fn sessionSemanticSearchThread(self: *Model) void {
        defer self.endWorker();
        self.sessionSemanticSearch();
    }

    fn sessionSemanticSearch(self: *Model) void {
        self.lock();
        const q_owned = self.allocator.dupe(u8, self.picker_query[0..self.picker_query_len]) catch {
            self.session_picker_semantic_searching = false;
            self.unlock();
            return;
        };
        self.unlock();
        defer self.allocator.free(q_owned);

        if (q_owned.len == 0) {
            self.lock();
            self.session_picker_semantic_searching = false;
            self.unlock();
            return;
        }

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const sarena = arena_state.allocator();
        const task = subagent_mod.Task{
            .description = sarena.dupe(u8, "semantic session search") catch "",
            .prompt = std.fmt.allocPrint(
                sarena,
                "Find zode session files semantically relevant to this query: \"{s}\"\n\nSession files are JSONL in the sessions directory. Each line is a message with role, content, etc. Use glob to list session files, then read to examine promising ones. Look at titles and user/assistant messages to judge semantic relevance.\n\nReturn ONLY the file paths of relevant sessions, one per line, no other text. Return nothing if none match.",
                .{q_owned},
            ) catch "",
        };
        if (task.description.len == 0 or task.prompt.len == 0) {
            self.lock();
            self.session_picker_semantic_searching = false;
            self.unlock();
            return;
        }
        var rep = subagent_mod.Report{};
        const text = agent.runSubagent(self, task, &rep);

        self.lock();
        for (self.session_picker_semantic_results.items) |p| self.allocator.free(p);
        self.session_picker_semantic_results.clearRetainingCapacity();
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            if (std.mem.indexOf(u8, trimmed, ".jsonl") == null) continue;
            if (std.mem.indexOf(u8, trimmed, "zode-") == null) continue;
            const pdupe = self.allocator.dupe(u8, trimmed) catch continue;
            self.session_picker_semantic_results.append(self.allocator, pdupe) catch {
                self.allocator.free(pdupe);
            };
        }
        self.session_picker_semantic_searching = false;
        self.pickerRefilter();
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
        self.unlock();
    }


    /// Per-frame snapshot: copies into ctx.arena (≤10 visible items).
    /// Rows the picker list paints right now (the same number the draw uses).
    /// `frame_h` is 0 before the first frame; the fallback keeps the math sane
    /// for tests that never draw.
    fn pickerVisibleRows(self: *const Model) usize {
        const preview = self.session_picker_preview and self.picker_tag == sessions_picker_tag;
        return @max(pickerRowsFor(if (self.frame_h > 0) self.frame_h else 24, preview), 1);
    }

    pub fn pickerSnapshot(self: *Model, arena: std.mem.Allocator) ?PickerSnapshot {
        self.lock();
        defer self.unlock();
        if (!self.picker_active) return null;
        const visible: usize = self.pickerVisibleRows();
        const total = self.picker_filtered.items.len;
        const start = @min(self.picker_scroll, if (total > visible) total - visible else 0);
        const end = @min(start + visible, total);
        var items = arena.alloc(PickerItem, end - start) catch return null;
        var out_ix: usize = 0;
        var fi = start;
        while (fi < end) : (fi += 1) {
            const target = self.picker_filtered.items[fi];
            if (target >= self.picker_items.items.len) continue;
            const it = self.picker_items.items[target];
            items[out_ix] = .{
                .label = arena.dupe(u8, it.label) catch "",
                .desc = arena.dupe(u8, it.desc) catch "",
            };
            out_ix += 1;
        }
        // Trim if we skipped stale indices (keeps the snapshot from exposing
        // uninitialized holes).
        var preview_lines: []const []const u8 = &.{};
        if (self.session_picker_preview and self.picker_tag == sessions_picker_tag) {
            if (arena.alloc([]const u8, self.session_picker_preview_lines.items.len)) |pl| {
                var pi: usize = 0;
                for (self.session_picker_preview_lines.items) |l| {
                    pl[pi] = arena.dupe(u8, l) catch "";
                    pi += 1;
                }
                preview_lines = pl[0..pi];
            } else |_| {}
        }
        return .{
            .title = arena.dupe(u8, self.picker_title[0..self.picker_title_len]) catch "",
            .query = arena.dupe(u8, self.picker_query[0..self.picker_query_len]) catch "",
            .sel = self.picker_sel,
            .first_visible = start,
            .total = total,
            .tag = self.picker_tag,
            .items = items[0..out_ix],
            .semantic_searching = self.session_picker_semantic_searching,
            .semantic_mode = self.session_picker_semantic,
            .preview = self.session_picker_preview and self.picker_tag == sessions_picker_tag,
            .preview_lines = preview_lines,
        };
    }

    /// Row under the pointer in the modal picker, as an index into
    /// `picker_filtered`, or null. Mirrors `drawPicker`'s geometry exactly:
    /// same box, same content rows, same first visible item.
    pub fn pickerHitTest(self: *Model, width: u16, height: u16, row: u16) ?usize {
        _ = width;
        if (!self.picker_active) return null;
        const preview = self.session_picker_preview and self.picker_tag == sessions_picker_tag;
        const desired_h: u16 = @as(u16, if (preview) 20 else 13);
        const bottom: u16 = if (height > 4) height - 4 else height;
        var box_h: u16 = @min(desired_h, bottom);
        if (box_h < 7) box_h = @min(@as(u16, 7), bottom);
        if (box_h < 6 or height < 8) return null;
        const y0: u16 = bottom - box_h;
        const content_top = y0 + 3;
        const item_rows: usize = pickerRowsFor(height, preview);
        if (row < content_top) return null;
        const shown: usize = @as(usize, row - content_top);
        if (shown >= item_rows) return null;
        const visible: usize = @max(item_rows, 1);
        const total = self.picker_filtered.items.len;
        const start = @min(self.picker_scroll, if (total > visible) total - visible else 0);
        if (shown >= visible) return null;
        const target = start + shown;
        if (target >= total) return null;
        return target;
    }

    /// Mouse over the modal picker: motion moves the highlight, the wheel
    /// moves the selection and a left click activates the row, exactly like
    /// Enter. Returns true when something changed.
    pub fn pickerHandleMouse(self: *Model, width: u16, height: u16, m: vaxis.Mouse) bool {
        if (m.row < 0 or m.col < 0) return false;
        const row: u16 = @intCast(m.row);
        switch (m.type) {
            .motion => {
                const target = self.pickerHitTest(width, height, row) orelse return false;
                if (self.picker_sel == target) return false;
                self.picker_sel = target;
                return true;
            },
            .press => switch (m.button) {
                .wheel_up => {
                    _ = self.pickerHandleKey(.{ .codepoint = 57352 });
                    return true;
                },
                .wheel_down => {
                    _ = self.pickerHandleKey(.{ .codepoint = 57353 });
                    return true;
                },
                .left => {
                    const target = self.pickerHitTest(width, height, row) orelse return false;
                    self.picker_sel = target;
                    _ = self.pickerHandleKey(.{ .codepoint = 13 });
                    return true;
                },
                else => return false,
            },
            else => return false,
        }
    }

    pub fn status(self: *const Model) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    /// Mouse over the autocomplete popup: hover selects the row, a click
    /// accepts it (the same as Tab). Returns true when something changed.
    pub fn acHandleMouse(self: *Model, m: vaxis.Mouse) bool {
        if (!self.ac.active or m.row < 0) return false;
        const n = matchCount(self);
        if (n == 0) return false;
        const row: u16 = @intCast(m.row);
        // Row ac_top is the frame's top border; items start one row below.
        if (row <= self.ac_top) return false;
        const item_rows: u16 = @intCast(@min(n, self.ac.max_visible));
        const off: u16 = row - self.ac_top - 1;
        if (off >= item_rows) return false;
        const index: usize = self.ac.first + @as(usize, off);
        if (index >= n) return false;
        switch (m.type) {
            .motion => {
                if (self.ac.sel == index) return false;
                self.ac.sel = index;
                recomputeMatches(self);
                return true;
            },
            .press => {
                if (m.button != .left) return false;
                self.ac.sel = index;
                recomputeMatches(self);
                _ = acceptAutocomplete(self);
                return true;
            },
            else => return false,
        }
    }

    pub fn setStatusText(self: *Model, text: []const u8) void {
        self.lock();
        defer self.unlock();
        const n = @min(text.len, self.status_buf.len);
        @memcpy(self.status_buf[0..n], text[0..n]);
        self.status_len = n;
        // The status is painted in draw: without `dirty` the change sits in the
        // buffer until another key arrives. With a worker running that means
        // "the status doesn't move" for the whole call.
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// Text + mood. The footer uses this mood for the mascot's colour, and the
    /// text is its legend: the two are ONE widget.
    pub fn setStatusWithMood(self: *Model, new_mood: StatusKind, text: []const u8) void {
        self.lock();
        defer self.unlock();
        const n = @min(text.len, self.status_buf.len);
        @memcpy(self.status_buf[0..n], text[0..n]);
        self.status_len = n;
        self.status_kind = new_mood;
        self.status_kind_set = true;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// `setStatusWithMood` that composes the text into the fixed buffer.
    ///
    /// Same reasoning as `pushInfoFmt`: the footer copies, so composing here
    /// cannot leak a literal into an ownership-taking path, and the mood stays
    /// paired with the text in one call (which is what makes the face come out in
    /// the right color).
    pub fn setStatusFmt(self: *Model, new_mood: StatusKind, comptime fmt: []const u8, args: anytype) void {
        var buf: [160]u8 = undefined;
        const s = std.mem.print(&buf, fmt, args) catch {
            self.setStatusWithMood(new_mood, fmt);
            return;
        };
        self.setStatusWithMood(new_mood, s);
    }

    /// Phase 32.1: fold a verify-role subagent report into the activity strip.
    /// The protocol lines ("found:", "verified:", "refuted:") are counted; the
    /// pill animates +1 toward the target on each tick via `verify_counter`.
    pub fn setVerifyReport(self: *Model, report: []const u8) void {
        self.lock();
        defer self.unlock();
        self.verify_counts = verifycounts.parseReport(report);
        self.verify_phase = if (self.verify_counts.hasData()) .verifying else .setting_up;
        self.verify_counter.setTarget(self.verify_counts.found + self.verify_counts.verified + self.verify_counts.refuted);
        self.dirty = true;
    }

    /// Sets the active pipeline stage label ("explorer", "investigator",
    /// "implementer", "tester", "verify", "reviewer") or null. The draw path
    /// uses it to show what the harness is doing and to keep the mascot/legend
    /// in sync. Pass static string literals.
    pub fn setPipelineStage(self: *Model, stage: ?[]const u8) void {
        self.lock();
        defer self.unlock();
        self.pipeline_stage = stage;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// `pushError` that composes the text (the `.error_msg` kind, in red).
    pub fn pushErrorFmt(self: *Model, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.allocator, fmt, args) catch {
            self.pushError(fmt);
            return;
        };
        self.pushErrorOwned(text);
    }

    /// Mood of the current state. If nobody set it, it is deduced from the
    /// work.
    pub fn mood(self: *Model) StatusKind {
        self.lock();
        defer self.unlock();
        if (self.status_kind_set) return self.status_kind;
        if (self.perm_active) return .warn;
        if (self.busy or self.streaming) return .thinking;
        return .idle;
    }


    // ── permission dialog (thread-safe) ────────────────
    /// Called by the worker BEFORE running a tool that needs permission.
    /// Blocks until the user answers in the UI.
    pub fn requestPermission(self: *Model, tool: []const u8, detail: []const u8) PermAnswer {
        // Copy of the prompt BEFORE taking the lock: `tool` and `detail` come
        // from a worker arena, but the memcpy is short, so the dialog's lock is
        // only used for state.
        self.permLock();
        const n_tool = @min(tool.len, self.perm_tool.len);
        @memcpy(self.perm_tool[0..n_tool], tool[0..n_tool]);
        self.perm_tool_len = n_tool;
        const n_det = @min(detail.len, self.perm_detail.len);
        @memcpy(self.perm_detail[0..n_det], detail[0..n_det]);
        self.perm_detail_len = n_det;
        self.perm_detail_scroll = 0;
        // Deny is always available, so it is always a safe focus default.
        self.perm_focus = .deny;
        self.perm_answer = .none;
        // `perm_sandbox_available` is set by the caller before this blocks:
        // clearing it here would discard a "Run sandboxed" offer (Phase 25).
        self.perm_active = true;
        // The tick must keep running while the user decides: without this the
        // dialog appears but is not repainted (the clock, the face...).
        self.redraw_requested.store(true, .seq_cst);
        const sess = self.session;
        self.permUnlock();
        if (sess) |sp| sp.bumpPermissionsAsked();

        // SLEEPING wait: the backoff grows up to 20 ms, so the worker burns no
        // CPU while the user decides (before it was spin-yield).
        const wait_t0: i128 = if (self.io_ready) std.Io.Timestamp.now(self.io, .real).nanoseconds else 0;
        self.waitPermAnswer();
        if (self.io_ready) self.noteUserWait(wait_t0, std.Io.Timestamp.now(self.io, .real).nanoseconds);

        self.permLock();
        const a = self.perm_answer;
        self.perm_active = false;
        self.perm_rule_len = 0;
        self.perm_suggestion_len = 0;
        self.perm_sandbox_available = false;
        self.permUnlock();
        return a;
    }

    /// Asks a question that must NOT become a standing permission.
    ///
    /// "Always allow" is not on the table: the question is about ONE write
    /// into a place where writing is a bad idea, and a rule that remembers
    /// it would put that whole place on the list of places the agent writes
    /// without asking — which is the opposite of what the question is for.
    ///
    /// The answer is "Allow once" or "Deny", and nothing else.
    pub fn requestPermissionOnce(self: *Model, tool: []const u8, detail: []const u8) PermAnswer {
        self.permLock();
        const was = self.perm_allow_always;
        self.perm_allow_always = false;
        self.permUnlock();
        defer {
            self.permLock();
            self.perm_allow_always = was;
            self.permUnlock();
        }
        return self.requestPermission(tool, detail);
    }

    /// The rule the "Always allow" option would remember.
    pub fn setPermSuggestion(self: *Model, text: []const u8) void {
        self.permLock();
        defer self.permUnlock();
        const n = @min(text.len, self.perm_suggestion.len);
        @memcpy(self.perm_suggestion[0..n], text[0..n]);
        self.perm_suggestion_len = n;
    }

    /// The rule the open dialog would remember, or "" when there is none.
    pub fn permSuggestion(self: *Model) []const u8 {
        self.permLock();
        defer self.permUnlock();
        return self.perm_suggestion[0..self.perm_suggestion_len];
    }

    /// The rule that caused this permission question, or "" when none matched.
    pub fn setPermRule(self: *Model, text: []const u8) void {
        self.permLock();
        defer self.permUnlock();
        const n = @min(text.len, self.perm_rule.len);
        @memcpy(self.perm_rule[0..n], text[0..n]);
        self.perm_rule_len = n;
    }

    /// The rule that caused this permission question, or "" when none matched.
    pub fn permRule(self: *Model) []const u8 {
        self.permLock();
        defer self.permUnlock();
        return self.perm_rule[0..self.perm_rule_len];
    }

    /// Whether the open dialog offers "Always allow".
    pub fn permAllowAlways(self: *Model) bool {
        self.permLock();
        defer self.permUnlock();
        return self.perm_allow_always;
    }

    /// Whether the open dialog offers "run in sandbox" (a flagged bash command
    /// with bwrap/firejail available). Set by the worker before asking.
    pub fn setPermSandboxAvailable(self: *Model, available: bool) void {
        self.permLock();
        defer self.permUnlock();
        self.perm_sandbox_available = available;
    }

    pub fn permSandboxAvailable(self: *Model) bool {
        self.permLock();
        defer self.permUnlock();
        return self.perm_sandbox_available;
    }

    /// The answers the open dialog actually offers, in paint order. One
    /// source for the painter, the arrow keys and the mouse: a click can
    /// never send an answer the dialog is not showing.
    pub fn permOfferedAnswers(self: *Model, out: *[4]PermAnswer) usize {
        self.permLock();
        defer self.permUnlock();
        const tool = self.perm_tool[0..self.perm_tool_len];
        const sandbox = self.perm_sandbox_available and std.ascii.eqlIgnoreCase(tool, "bash");
        return permissionAnswers(self.perm_allow_always, sandbox, out);
    }

    /// UI: answers the open dialog.
    pub fn answerPermission(self: *Model, a: PermAnswer) void {
        self.permLock();
        self.perm_answer = a;
        self.permUnlock();
        // Wakes the worker (which may be in a `nanosleep` of up to 20 ms).
        self.redraw_requested.store(true, .seq_cst);
    }

    /// Moves the arrow-key focus over the SAME answers the letter keys offer.
    /// Presentation only: the worker still learns the choice through
    /// `answerPermission`, never through the focused row.
    pub fn movePermFocus(self: *Model, delta: i8) void {
        self.permLock();
        defer self.permUnlock();
        // Same visibility rule as the painter: the sandbox row only exists for
        // a flagged bash command, even if the flag was left set by a caller.
        const tool = self.perm_tool[0..self.perm_tool_len];
        const sandbox = self.perm_sandbox_available and std.ascii.eqlIgnoreCase(tool, "bash");
        var answers: [4]PermAnswer = undefined;
        const n = permissionAnswers(self.perm_allow_always, sandbox, &answers);
        if (n == 0) return;
        var i: usize = 0;
        while (i < n and answers[i] != self.perm_focus) : (i += 1) {}
        const next: usize = if (delta > 0)
            (i + 1) % n
        else if (i == 0)
            n - 1
        else
            i - 1;
        self.perm_focus = answers[next];
    }

    pub fn permActive(self: *Model) bool {
        self.permLock();
        defer self.permUnlock();
        return self.perm_active;
    }

    /// Mouse over the permission dialog: hover moves the focus and a left
    /// click answers, through the same `answerPermission` the keys use. The
    /// clickable spans come from the last draw (`perm_hit`), so the pointer can
    /// never approve a row that is not painted.
    pub fn permHandleMouse(self: *Model, m: vaxis.Mouse) bool {
        if (m.row < 0 or m.col < 0) return false;
        if (!self.permActive()) return false;
        const row: u16 = @intCast(m.row);
        const col: u16 = @intCast(m.col);
        var answer: ?PermAnswer = null;
        for (0..self.perm_hit.n) |i| {
            if (self.perm_hit.rows[i] != row) continue;
            if (col < self.perm_hit.x0[i] or col >= self.perm_hit.x1[i]) continue;
            answer = self.perm_hit.answers[i];
            break;
        }
        const a = answer orelse return false;
        // The map can be one frame old (the answer set changes with sandbox/
        // always availability): never send an answer the dialog no longer
        // offers.
        var offered: [4]PermAnswer = undefined;
        const n = self.permOfferedAnswers(&offered);
        var offered_now = false;
        for (offered[0..n]) |o| {
            if (o == a) offered_now = true;
        }
        if (!offered_now) return false;
        switch (m.type) {
            .motion => {
                self.permLock();
                const changed = self.perm_focus != a;
                if (changed) self.perm_focus = a;
                self.permUnlock();
                return changed;
            },
            .press => {
                if (m.button != .left) return false;
                self.answerPermission(a);
                return true;
            },
            else => return false,
        }
    }

    pub fn permView(self: *Model, tool: *[]const u8, detail: *[]const u8) bool {
        self.permLock();
        defer self.permUnlock();
        if (!self.perm_active) return false;
        tool.* = self.perm_tool[0..self.perm_tool_len];
        detail.* = self.perm_detail[0..self.perm_detail_len];
        return true;
    }

    /// Throws away the parsed segments, so the next frame reads the text
    /// again.
    ///
    /// It is what a change of PALETTE needs: the styles are baked into the
    /// cached segments, so a diff painted in the green/red pair keeps being
    /// painted in the green/red pair after the user asks for the blue/orange
    /// one.
    pub fn clearSegCache(self: *Model) void {
        for (self.seg_cache.items) |*c| {
            if (c.arena) |a| {
                a.deinit();
                self.allocator.destroy(a);
            }
        }
        self.seg_cache.deinit(self.allocator);
        self.seg_cache = .empty;
        self.cache_lo = 0;
        // The heights depend on the WIDTH (wrapping changes them), so
        // invalidating the cache has to forget them too. Otherwise the scroll
        // would be computed with the heights of the previous width.
        //
        // CAREFUL: `clearRetainingCapacity` does `@memset(items, undefined)`,
        // and in `deinit` this function is called AFTER `para_heights.deinit()`:
        // a touch of undefined on freed memory is what triggers the segfault.
        // That's why it is emptied by lowering `len` directly (there is nothing
        // to overwrite here: the heights get estimated as whole numbers
        // again).
        self.para_heights.items.len = 0;
        if (self.height_tree.items.len > 0) {
            @memset(self.height_tree.items, 0);
        }
    }

    /// Frees cache entry `i` and removes it (keeping order).
    pub fn evictCached(self: *Model, i: usize) void {
        if (i >= self.seg_cache.items.len) return;
        if (self.seg_cache.items[i].arena) |a| {
            a.deinit();
            self.allocator.destroy(a);
        }
        _ = self.seg_cache.orderedRemove(i);
    }

    /// Paragraph heights, with an estimate for the ones not yet measured.
    ///
    /// A paragraph's height depends on the parse (markdown + wrap), which is
    /// the expensive part. Scrolling needs the total of the whole history, so
    /// paragraphs outside the window are ESTIMATED, and the estimate is
    /// replaced by the exact one as soon as the paragraph enters the window.
    ///
    /// Two things make the estimate good enough to scroll with:
    ///
    /// 1. It counts the WRAP, not just the line breaks. It used to be
    ///    `count('\n') + 1`, i.e. the height of the text as if the terminal were
    ///    infinitely wide, and measured against reality that is off by a factor
    ///    of three on a 100-column terminal (a 3-line paragraph estimated as 1).
    ///    The whole scroll range was therefore wrong by ~2/3 for every
    ///    paragraph that had not been parsed yet.
    /// 2. `known_lines` (in the paragraph) wins over any estimate, because it
    ///    survives BOTH the compression (which turns the text into base64 with
    ///    no newlines) and the resize (which empties `para_heights`).
    pub fn ensureParaHeights(self: *Model) void {
        const n = self.paras.items.len;
        while (self.para_heights.items.len > n) {
            const idx = self.para_heights.items.len - 1;
            self.setHeightTreeValue(idx, 0);
            _ = self.para_heights.pop();
        }
        self.ensureHeightTree(n);
        self.para_heights.ensureTotalCapacity(self.allocator, n) catch return;
        while (self.para_heights.items.len < n) {
            const p = self.paras.items[self.para_heights.items.len];
            const idx = self.para_heights.items.len;
            const est: usize = if (p.known_lines > 0)
                p.known_lines
            else
                self.estHeight(p.text);
            // `assumeCapacity`: the indices of `para_heights` are the same as
            // those of `paras` and draw walks them assuming they measure the
            // same thing, so an OOM here cannot leave the list short (that
            // would be an out-of-range index in the next frame).
            self.para_heights.appendAssumeCapacity(est);
            self.setHeightTreeValue(idx, est);
        }
    }

    /// Grows geometrically and rebuilds only when the indexed history outgrows
    /// its current leaf capacity. A failed allocation leaves the linear
    /// fallback available and never publishes a partial tree.
    fn ensureHeightTree(self: *Model, n: usize) void {
        if (n <= self.height_tree_capacity) return;
        var cap: usize = @max(self.height_tree_capacity, 1);
        while (cap < n) {
            const doubled = std.math.mul(usize, cap, 2) catch return;
            cap = doubled;
        }
        const tree_len = std.math.mul(usize, cap, 2) catch return;
        self.height_tree.ensureTotalCapacity(self.allocator, tree_len) catch return;
        self.height_tree.items.len = tree_len;
        @memset(self.height_tree.items, 0);
        self.height_tree_capacity = cap;
        for (self.para_heights.items, 0..) |h, i| {
            self.height_tree.items[satAdd(cap, i)] = h;
        }
        var node = cap - 1;
        while (node > 0) : (node -= 1) {
            self.height_tree.items[node] =
                satAdd(
                    self.height_tree.items[satMul(node, 2)],
                    self.height_tree.items[satAdd(satMul(node, 2), 1)],
                );
        }
    }

    pub fn setHeightTreeValue(self: *Model, index: usize, value: usize) void {
        const cap = self.height_tree_capacity;
        if (cap == 0 or index >= cap or self.height_tree.items.len < satMul(cap, 2)) return;
        var node = satAdd(cap, index);
        self.height_tree.items[node] = value;
        node /= 2;
        while (node > 0) : (node /= 2) {
            self.height_tree.items[node] =
                satAdd(
                    self.height_tree.items[satMul(node, 2)],
                    self.height_tree.items[satAdd(satMul(node, 2), 1)],
                );
        }
    }

    /// Sum of the first `end` paragraph heights. Falls back to a direct scan if
    /// allocating a larger tree failed.
    /// In focus mode the tool/diff noise is folded away. This is checked in
    /// BOTH the height tree and the paint loop, so the viewport positions
    /// derived from `heightPrefix` stay consistent with what is on screen.
    pub fn paraVisible(self: *const Model, idx: usize) bool {
        if (idx >= self.paras.items.len) return false;
        const p = self.paras.items[idx];
        // An explicit reveal beats the default folding. Without this, Ctrl+R
        // in clean mode swapped the text but the layout kept the row at zero
        // height — a paragraph that was both "shown" and invisible.
        if (!p.force_visible) {
            // A collapsed read/search group folds its members behind the
            // header. Checked before quiet folding so verbose mode (which
            // unhides everything) does not resurrect the spray it collapsed.
            if (p.group != 0 and !p.group_header and !p.group_expanded) return false;
            // `quiet_hidden` is already a decision made at enqueue time: an
            // explicit `pushKindEx(..., true)` must stay folded even when the
            // global quiet-output switch is off.
            if (p.quiet_hidden) return false;
            // Compact mode keeps the timeline's two lines per tool visible.
            // They are the map of what the agent did; the full result stays
            // behind Ctrl+R. `clean` is the only mode that removes them.
            if (!self.tool_lines_visible and (p.kind == .tool_run or p.kind == .tool_res)) return false;
        }
        if (self.view_mode != .focus) return true;
        return switch (p.kind) {
            .tool_run, .tool_res, .diff => false,
            else => true,
        };
    }

    pub const OutputMode = enum { compact, clean, verbose };

    pub fn outputMode(self: *const Model) OutputMode {
        if (!self.quiet_output) return .verbose;
        return if (self.tool_lines_visible) .compact else .clean;
    }

    /// Presentation-only switch, no session/model state changes. The folded
    /// bytes are already in `paras`; this decides which of them get a row.
    pub fn setOutputMode(self: *Model, mode: OutputMode) void {
        self.quiet_output = mode != .verbose;
        self.tool_lines_visible = mode != .clean;
        self.lock();
        for (self.paras.items) |*p| {
            p.quiet_hidden = switch (mode) {
                .verbose => false,
                .compact => p.kind == .diff or p.reasoning,
                .clean => p.kind == .diff or p.kind == .tool_run or p.kind == .tool_res or p.reasoning,
            };
            p.force_visible = false;
        }
        self.unlock();
        self.refreshViewHeights();
    }

    pub fn cycleOutputMode(self: *Model) OutputMode {
        const next: OutputMode = switch (self.outputMode()) {
            .compact => .clean,
            .clean => .verbose,
            .verbose => .compact,
        };
        self.setOutputMode(next);
        const label: []const u8 = switch (next) {
            .compact => "compact · tool timeline, heavy output folded",
            .clean => "clean · answer only",
            .verbose => "verbose · everything in the transcript",
        };
        var buf: [96]u8 = undefined;
        const msg = std.mem.print(&buf, "Output: {s}", .{label}) catch "Output changed";
        self.pushNotification(msg);
        return next;
    }

    /// Recomputes all paragraph heights after the view mode changed. Hidden
    /// paragraphs get height 0 so both the scroll bar and the anchor derive
    /// from the same compact layout.
    pub fn refreshViewHeights(self: *Model) void {
        self.clearSegCache();
        self.ensureParaHeights();
        if (self.view_mode == .focus or self.quiet_output) {
            if (self.normal_heights.items.len != self.para_heights.items.len) {
                self.normal_heights.clearRetainingCapacity();
                self.normal_heights.appendSlice(self.allocator, self.para_heights.items) catch return;
            }
            for (0..self.para_heights.items.len) |i| {
                if (self.paraVisible(i)) continue;
                self.para_heights.items[i] = 0;
                self.setHeightTreeValue(i, 0);
            }
        } else if (self.normal_heights.items.len == self.para_heights.items.len) {
            for (self.normal_heights.items, 0..) |h, i| {
                self.para_heights.items[i] = h;
                self.setHeightTreeValue(i, h);
            }
            self.normal_heights.clearRetainingCapacity();
        }
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    pub fn heightPrefix(self: *const Model, end: usize) usize {
        const stop = @min(end, self.para_heights.items.len);
        const cap = self.height_tree_capacity;
        if (cap == 0 or stop > cap or self.height_tree.items.len < satMul(cap, 2)) {
            var sum: usize = 0;
            for (self.para_heights.items[0..stop]) |h| sum = satAdd(sum, h);
            return sum;
        }
        var left = cap;
        var right = satAdd(cap, stop);
        var sum: usize = 0;
        while (left < right) {
            if ((left & 1) != 0) {
                sum = satAdd(sum, self.height_tree.items[left]);
                left += 1;
            }
            if ((right & 1) != 0) {
                right -= 1;
                sum = satAdd(sum, self.height_tree.items[right]);
            }
            left /= 2;
            right /= 2;
        }
        return sum;
    }

    /// Paragraph index containing an absolute history line; total height maps
    /// to `len`, the position just after the final paragraph.
    pub fn heightIndexAt(self: *const Model, line: usize) usize {
        const n = self.para_heights.items.len;
        const total = self.heightPrefix(n);
        if (line >= total) return n;
        const cap = self.height_tree_capacity;
        if (cap == 0 or n > cap or self.height_tree.items.len < satMul(cap, 2)) {
            var sum: usize = 0;
            for (self.para_heights.items, 0..) |h, i| {
                if (line < satAdd(sum, h)) return i;
                sum = satAdd(sum, h);
            }
            return n;
        }
        var node: usize = 1;
        var offset = line;
        while (node < cap) {
            const left = node * 2;
            const left_sum = self.height_tree.items[left];
            if (offset < left_sum) {
                node = left;
            } else {
                offset -= left_sum;
                node = left + 1;
            }
        }
        return @min(node - cap, n);
    }

    /// First paragraph count whose cumulative height reaches `line`.
    fn heightLowerBound(self: *const Model, line: usize) usize {
        return self.heightIndexAt(line);
    }

    /// Cheap height estimate for a paragraph that has never been parsed.
    ///
    /// Wrapping included: `newlines + 1` rows, plus one more per `per_line`
    /// bytes of the text. It is only an estimate (markdown lists, code blocks
    /// and the blank separator row all add rows it cannot know about) but it is
    /// within a factor of the real height, which is what the scroll needs.
    ///
    /// `wrap_w` is the width the last frame laid out with, published by the
    /// draw. Initialized to 80 (common terminal default) so `estHeight` has a
    /// reasonable fallback before the first frame.
    /// Saturating add for usize: UI layout tolerates approximate heights,
    /// but never a panic from integer overflow.
    fn satAdd(a: usize, b: usize) usize {
        if (a > std.math.maxInt(usize) - b) return std.math.maxInt(usize);
        return a + b;
    }

    /// Saturating multiply for usize.
    fn satMul(a: usize, b: usize) usize {
        if (b != 0 and a > std.math.maxInt(usize) / b) return std.math.maxInt(usize);
        return a * b;
    }

    pub fn estHeight(self: *const Model, text: []const u8) usize {
        const per_line: usize = @intCast(self.wrap_w);
        // The wrap is counted PER LINE, not as "every line is as wide as the
        // terminal".
        //
        // It used to be `(text.len - nl) / per_line` added to `nl + 1`, which
        // charges every line the extra rows of a FULL line. Prose is the shape
        // that breaks it: a 2.5 KB answer in 43 short lines estimated 70 rows
        // for a paragraph that renders in 48, and the overshoot is not
        // cosmetic — the estimate holds the scroll until the parse corrects it,
        // and the bigger the gap, the bigger the jump the reader feels (this
        // was the era of "it finished and left an empty space").
        //
        // A line of `n` bytes takes `ceil(n / per_line)` rows and never fewer
        // than one. Bytes stand in for columns: this is an estimate, and a
        // multi-byte character only makes it a little bigger, never smaller.
        var rows: usize = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const line_rows: usize = if (per_line == 0 or line.len <= per_line)
                1
            else
                line.len / per_line + @intFromBool(line.len % per_line != 0);
            rows = satAdd(rows, line_rows);
        }
        // A fenced block adds rows the line count cannot see, but NOT the
        // three-per-marker this used to charge: the fence LINES themselves
        // become the top and bottom borders (1:1 with the rows already
        // counted), and the only extra row a closed block draws is its
        // language chip. Charging 3 per marker made a code-heavy answer
        // estimate six rows too tall per block, and an over-estimate is what
        // paints the black holes: above the lazy-parse threshold the
        // paragraph keeps this number as its height, so the scroll reserves
        // rows the text never fills.
        //
        // Walking the lines (and not counting "```" occurrences) keeps the
        // open/close state honest: an UNCLOSED fence (mid-stream) has no
        // closing line to become the bottom border, so it adds one more row
        // than a closed one.
        var extra: usize = 0;
        var in_block = false;
        var fit = std.mem.splitScalar(u8, text, '\n');
        while (fit.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (!std.mem.startsWith(u8, t, "```") and !std.mem.startsWith(u8, t, "~~~")) continue;
            if (in_block) {
                in_block = false; // the closing fence became the bottom border
            } else {
                in_block = true;
                if (t.len > 3) extra += 1; // ```zig -> the chip row
            }
        }
        if (in_block) extra += 1; // unclosed: a bottom border with no line behind it
        return @max(1, satAdd(rows, extra));
    }

    /// Parses and wraps a paragraph, and puts it in the cache with its height.
    ///
    /// ALWAYS the whole paragraph. An earlier version wrapped only the visible
    /// lines of long ones and kept the ESTIMATE as the height forever, and that
    /// was the last systematic hole in the transcript: an over-estimate reserved
    /// rows the text never filled (the black space), an under-estimate clipped
    /// the tail nobody had laid out (the erased output). The height is now,
    /// always, whatever the painter actually produced, so the two cannot
    /// disagree.
    fn layoutOne(
        self: *Model,
        ctx: vxfw.DrawContext,
        idx: usize,
        width: u16,
    ) !void {
        const p_ = &self.paras.items[idx];

        const para_arena = try self.allocator.create(std.heap.ArenaAllocator);
        para_arena.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer {
            para_arena.deinit();
            self.allocator.destroy(para_arena);
        }

        // Rehydrate if the paragraph was pruned to its compressed form.
        _ = p_.textLive(self.allocator);

        const query: ?[]const u8 = if (self.search_has_query and self.search_query_len > 0)
            self.search_query_buf[0..self.search_query_len]
        else
            null;
        var lines = try buildLinesBase(para_arena.allocator(), ctx, p_, width, self.nerd_icons, query);
        // A blank row BETWEEN paragraphs: without it the history is a wall of
        // text and you can't see where one response ends and another begins.
        //
        // The row is ADDED to the lines array, not added to the height: if it
        // were only added to the height, `drawLines` (which walks `c.lines`)
        // would paint one row fewer than the height says and the last block
        // would be lost. The first paragraph carries NO separator (it would be
        // an empty row above the header, which misaligns the banner art).
        //
        // The banner used to be exempted via `prev_banner` too: when the header
        // was a multi-part drawing (wordmark + robot + tagline) a blank row
        // split the art. It is the wordmark alone now, and WITHOUT the gap the
        // user's first prompt sat glued to the logo — which reads as one blob
        // ("the banner and my prompt are the same thing"). A drawing of
        // `banner_art_height` full rows survives one blank row below it.
        //
        // Under the banner the gap is a RULE and not a blank row (bug 4). One
        // empty row is not enough separation when what is above it is a 5-row
        // drawing and what is below is the user's own words: the prompt reads as
        // the last line of the logo. A `─` in the dim brand color says "the
        // header ends here" without spending two more rows on whitespace, and it
        // is the same mark the popup and the input box already use, so it is not
        // a new idea in the middle of the screen.
        const prev_kind = if (idx > 0) self.paras.items[idx - 1].kind else null;
        const after_banner = prev_kind == .banner;
        // A tool result belongs to the header above it: the rail already says
        // "this came from that call". A blank row between them doubled the
        // height of every tool and broke the compact timeline's density.
        const tight_tool_pair = prev_kind == .tool_run and p_.kind == .tool_res;
        if (idx > 0 and p_.kind != .banner and !tight_tool_pair) {
            const grown = try para_arena.allocator().alloc(PLine, lines.len + 1);
            // IN FRONT, not behind: the blank row separates this paragraph
            // from the previous one. Placed at the end, the gap showed up
            // after "second" and the history was still a wall of text.
            if (after_banner) {
                grown[0] = bannerRuleLine(para_arena.allocator(), width);
            } else {
                grown[0] = .{ .cells = &.{}, .w = 0 };
            }
            @memcpy(grown[1..], lines);
            lines = grown;
        }

        try self.seg_cache.append(self.allocator, .{
            .arena = para_arena,
            .lines = lines,
            .height = lines.len,
            .para_idx = idx,
        });
        // The exact height replaces the estimate, in the list AND in the paragraph:
        // the paragraph copy is what survives a resize (`ensureParaHeights`).
        if (idx < self.para_heights.items.len) {
            self.para_heights.items[idx] = lines.len;
            self.setHeightTreeValue(idx, lines.len);
        }
        self.paras.items[idx].known_lines = lines.len;
        self.paras.items[idx].known_width = width;
    }

    /// Range of visible history lines (absolute over the whole history, not
    /// over the cached window).
    pub const Visible = struct { first: usize, last: usize, total: usize, max_offset: usize };

    /// Total history lines (closed paragraphs + the live one) and how far up the
    /// view can go before leaving the history.
    ///
    /// Split out of `computeVisible` because the key handlers need it too (to
    /// clamp the anchor) and they cannot know how tall the live paragraph is:
    /// they use the last frame's value, through `currentMaxOffset`.
    fn totalsFor(self: *Model, live_lines: usize, history_h: usize) struct { total: usize, max_offset: usize } {
        const closed = self.heightPrefix(self.para_heights.items.len);
        const total: usize = closed + live_lines;
        const hh = @max(history_h, 1);
        return .{
            .total = total,
            .max_offset = if (total > hh) total - hh else 0,
        };
    }

    /// `max_offset` computed with the last frame's numbers, for the callers that
    /// cannot measure it themselves.
    pub fn currentMaxOffset(self: *Model) usize {
        self.ensureParaHeights();
        return self.totalsFor(self.live_h, self.hist_rows).max_offset;
    }

    /// Computes which lines are visible with the current anchor.
    ///
    /// The total comes from `para_heights` (the WHOLE history, not just the
    /// cached window): with the cache as a window, summing its heights would
    /// give a total that depends on what is cached, and the scroll would jump
    /// on eviction.
    ///
    /// `first` comes from the ANCHOR, which is absolute. It used to be
    /// `max_offset - scroll`, which is bottom-relative too, and that is why
    /// reading was impossible: `scroll` did not change but `max_offset` grew with
    /// every line of the live paragraph, so the window moved at the model's
    /// writing speed (~2-5 lines per second). With the anchor, new text does not
    /// move you.
    fn computeVisible(self: *Model, live_lines: usize, history_h: usize) Visible {
        self.ensureParaHeights();
        const t = self.totalsFor(live_lines, history_h);
        // The welcome hero is a drawing read from its TOP: bottom-anchoring it
        // on a short terminal cut the first row of the wordmark. It only applies
        // while nothing has been scrolled (`follow_bottom`), so the reader can
        // still scroll down to the shortcut grid, and the first real message
        // turns `onlyHero` off and restores the normal bottom anchor.
        const hero_top = onlyHero(self) and self.follow_bottom and t.max_offset > 0;
        if (hero_top) self.setAnchorLine(0);
        var first = if (self.follow_bottom) t.max_offset else self.anchorLine();
        if (hero_top) first = 0;
        if (first >= t.max_offset) {
            // Being at the very bottom re-arms the follow, and only there is the
            // anchor re-derived. Re-deriving it anywhere else is the bug: a
            // correction to a paragraph ABOVE the view shifts the absolute line
            // of the top, and turning that shifted line back into (paragraph,
            // offset) lands on a different paragraph, so the reader is moved by
            // exactly the amount the fix was supposed to absorb.
            first = t.max_offset;
            self.follow_bottom = true;
            // The reader is back at the bottom (or never left): the "N new"
            // count ends here, and the baseline moves with the history.
            self.was_away = false;
            self.unseen_base_para = self.paras.items.len;
            self.setAnchorLine(first);
        } else {
            // The hero-top exception keeps the follow armed: the first message
            // must still jump into view.
            if (!hero_top) self.follow_bottom = false;
            // A paragraph can shrink (e.g. collapsing an expanded tool result).
            // Keep the anchor offset within the paragraph's current height so the
            // viewport does not jump past it.
            if (self.anchor_para < self.para_heights.items.len) {
                const ph = self.para_heights.items[self.anchor_para];
                if (self.anchor_off > ph) self.anchor_off = ph;
            }
            first = self.anchorLine();
        }
        self.anchor = first;
        return .{ .first = first, .last = satAdd(first, @max(history_h, 1)), .total = t.total, .max_offset = t.max_offset };
    }

    /// The absolute line of the top of the view, from (paragraph, offset).
    pub fn anchorLine(self: *const Model) usize {
        const upto = @min(self.anchor_para, self.para_heights.items.len);
        return satAdd(self.heightPrefix(upto), self.anchor_off);
    }

    /// The other direction: turn an absolute line into (paragraph, offset).
    ///
    /// The offset is clamped to the paragraph's CURRENT height, which is what
    /// keeps a shrink from leaving the anchor pointing past its own paragraph.
    fn setAnchorLine(self: *Model, line: usize) void {
        const i = self.heightIndexAt(line);
        if (i < self.para_heights.items.len) {
            self.anchor_para = i;
            const base = self.heightPrefix(i);
            self.anchor_off = if (line >= base) line - base else 0;
            return;
        }
        // Past the last paragraph: the top of the view is below all of them.
        self.anchor_para = self.para_heights.items.len;
        self.anchor_off = 0;
    }

    /// Layout + scroll until the visible range stabilizes.
    ///
    /// Needed because the heights start as an ESTIMATE and are corrected on
    /// parse: parsing changes the total, the total changes `first_visible`, and
    /// `first_visible` changes which paragraphs have to be parsed. Without this
    /// second pass the text stays offset (you saw the history jump when you
    /// started scrolling). With a cap of passes (4) in case a pathological case
    /// doesn't converge: the scroll stays at the closest instead of going in
    /// circles.
    pub fn layoutFor(
        self: *Model,
        ctx: vxfw.DrawContext,
        width: u16,
        live_lines: usize,
        history_h: usize,
    ) !Visible {
        self.ensureParaHeights();
        var v = self.computeVisible(live_lines, history_h);
        var pass: usize = 0;
        while (pass < 4) : (pass += 1) {
            try self.layoutWindow(ctx, width, v.first, v.last);
            const next = self.computeVisible(live_lines, history_h);
            if (next.first == v.first and next.last == v.last) return next;
            v = next;
        }
        // It did NOT converge in 4 passes: what we return is the range computed
        // AFTER the last `layoutWindow`, which means a range nobody has parsed
        // yet. `drawLines` clips on this `first`, so the top rows came out blank
        // until the next frame (which does parse it). One more pass, and the
        // range we return is in the cache.
        //
        // Still a hard cap of 5 `layoutWindow` calls: the loop cannot run away
        // because the iteration count does not depend on the data.
        try self.layoutWindow(ctx, width, v.first, v.last);
        return v;
    }

    /// Leaves the cache covering EXACTLY the window of paragraphs that contains
    /// the visible lines, and only that.
    ///
    /// The previous loop (`while (cache.len < paras.len)` + `orderedRemove(0)`
    /// when going over the cap) never terminated with 129+ paragraphs: append →
    /// 129 → evict → 128 → back in. With `pushDiff` putting one paragraph per
    /// diff line, a single `write` of a 129-line file hung the app instantly.
    /// Here the number of iterations is bounded by `max_cached_paras`, so it
    /// terminates by construction.
    fn layoutWindow(
        self: *Model,
        ctx: vxfw.DrawContext,
        width: u16,
        first_visible: usize,
        last_visible: usize,
    ) !void {
        self.ensureParaHeights();
        // Unseen divider state sync: the baseline paragraph carries the
        // inline divider row while the reader is away and something new
        // arrived. When the baseline or the shown state flips, evict the
        // stale cached parse of the affected paragraph(s) so the next
        // parse includes (or drops) the divider row, height included.
        {
            const base = self.unseen_base_para;
            const want = self.was_away and base < self.paras.items.len and self.unseenTurns() > 0;
            if (self.divider_cache_para != base or self.divider_cache_shown != want) {
                const stale = [_]?usize{
                    if (self.divider_cache_para < self.paras.items.len) self.divider_cache_para else null,
                    if (base < self.paras.items.len) base else null,
                };
                for (stale) |maybe_idx| {
                    const idx = maybe_idx orelse continue;
                    var ci: usize = 0;
                    while (ci < self.seg_cache.items.len) {
                        if (self.seg_cache.items[ci].para_idx == idx) {
                            self.evictCached(ci);
                            break;
                        }
                        ci += 1;
                    }
                }
                self.divider_cache_para = base;
                self.divider_cache_shown = want;
            }
            if (base < self.paras.items.len) {
                self.paras.items[base].unseen_divider = want;
                self.paras.items[base].unseen_count = @intCast(@min(self.unseenTurns(), 65535));
            }
        }
        self.layout_iters = 0;
        self.layout_overflow = false;
        self.frame_counter += 1;
        if (self.paras.items.len == 0) return;

        // ── target window: the paragraphs covering [first, last] ──
        var lo = self.heightIndexAt(first_visible);
        var hi = self.heightLowerBound(last_visible);
        if (hi < lo) hi = lo;

        // ── VIRTUAL SCROLL: compute how many paragraphs actually fit in history_h ──
        // Instead of parsing every paragraph in [lo, hi), we only parse the ones
        // that can actually appear on screen. `para_heights` has the height of
        // every paragraph (estimate or exact), so we can walk from `first_visible`
        // and count how many paragraphs fit before exceeding `history_h` rows.
        const viewport_rows = last_visible - first_visible;
        var visible_para_count: usize = 0;
        var lines_used: usize = 0;
        var p = lo;
        while (p < self.para_heights.items.len and lines_used < viewport_rows) {
            // Only the rows of this paragraph that are INSIDE the window.
            //
            // It used to add the whole height, including the lines above
            // `first_visible` of the paragraph that straddles the top. Those
            // rows are not on screen, so they made the window look full one
            // paragraph too early and the last visible paragraph was never
            // parsed — it painted nothing, and its rows came out blank (the
            // turn summary under an answer, for one).
            const para_start = self.heightPrefix(p);
            const para_end = satAdd(para_start, self.para_heights.items[p]);
            const from = @max(para_start, first_visible);
            const to = @min(para_end, last_visible);
            lines_used = satAdd(lines_used, to -| from);
            visible_para_count += 1;
            p += 1;
        }
        // Cap the window to what fits on screen, plus one paragraph for context.
        if (visible_para_count > 0) {
            hi = lo + visible_para_count;
            if (hi > self.para_heights.items.len) hi = self.para_heights.items.len;
        }

        // Overscan ABOVE the window only, and only over paragraphs already
        // measured at THIS width: they stay laid out so scrolling up a few
        // lines repaints instead of re-parsing. Below the window there is
        // deliberately none, and a stale-width paragraph above is never
        // measured early — its exact height would rewrite the prefix sums
        // under the anchor and the view would drift on resize (pinned by
        // the anchor test).
        {
            var extended: usize = 0;
            while (extended < Model.overscan_paras and lo > 0 and
                self.paras.items[lo - 1].known_width == width)
            {
                lo -= 1;
                extended += 1;
            }
        }

        // If the visible window is wider than the cap, we must choose which
        // paragraphs to keep in the cache. When at the bottom (follow_bottom),
        // keep the tail so new arriving text is cached. When scrolled up, keep
        // the window around the anchor (what the user is reading) so the
        // content doesn't disappear.
        if (hi - lo > Model.max_cached_paras) {
            if (self.follow_bottom) {
                lo = hi - Model.max_cached_paras;
            } else {
                hi = lo + Model.max_cached_paras;
            }
        }

        // ── drop what is cached outside the window ──
        var i: usize = 0;
        while (i < self.seg_cache.items.len) {
            const idx = self.seg_cache.items[i].para_idx;
            if (idx < lo or idx >= hi) {
                self.evictCached(i);
            } else {
                // Mark as recently used for LRU.
                self.seg_cache.items[i].last_frame_used = self.frame_counter;
                i += 1;
            }
        }
        self.cache_lo = lo;

        // ── prune: compress what is outside the window ──
        self.pruneCold(lo, hi);

        // ── LRU: if cache is full, evict the least recently used entry ──
        while (self.seg_cache.items.len > Model.max_cached_paras) {
            var lru_idx: usize = 0;
            var lru_frame: u64 = self.frame_counter;
            var j: usize = 0;
            while (j < self.seg_cache.items.len) {
                if (self.seg_cache.items[j].last_frame_used < lru_frame) {
                    lru_frame = self.seg_cache.items[j].last_frame_used;
                    lru_idx = j;
                }
                j += 1;
            }
            self.evictCached(lru_idx);
        }

        // ── parse whatever is missing in the window ──
        for (lo..hi) |idx| {
            if (self.hasCached(idx)) continue;
            // Safety net: the window cannot exceed the cap, but if someone
            // changed that this would be an infinite loop again. With the cap
            // here the failure is a `layout_overflow` (and a red test), not a
            // hung process.
            self.layout_iters += 1;
            if (self.layout_iters > Model.max_cached_paras) {
                self.layout_overflow = true;
                return;
            }
            // The whole paragraph, always: the height the parse leaves behind
            // (see `layoutOne`) is the painter's own line count, so the scroll
            // math and the screen cannot disagree — which is exactly what the
            // old lazy path, keeping the estimate above a row threshold, could
            // not guarantee (holes when over, clipped text when under).
            try self.layoutOne(ctx, idx, width);
            // Mark as recently used.
            if (self.seg_cache.items.len > 0) {
                self.seg_cache.items[self.seg_cache.items.len - 1].last_frame_used = self.frame_counter;
            }
        }

        // ── keep the cache SORTED by `para_idx` ──
        //
        // The painter walks the cache accumulating `line_cursor`, so it needs
        // the entries in paragraph order. It USED to get that order for free
        // because the window only ever moved forwards: `for (lo..hi)` appends
        // ascending, and everything below `lo` was evicted. But the window also
        // moves BACKWARDS — a height correction, a resize, anything that lowers
        // `first_visible` — and then those paragraphs are re-parsed and APPENDED
        // at the end, after the ones with a higher index.
        //
        // The result was a frame painted in the wrong order: `seg_cache` read
        // `3,4,5,6,7,8,0,1,2`, so paragraphs 0-2 were painted at the line where
        // paragraph 8 ended. The banner appeared twice, in the middle of a
        // conversation, and a resized window scrambled a long turn. Measured on
        // `tools/ui_frame` (`zig build ui-frame -Drun-args="--layout turn 96 30"`) and
        // caught by the red test "correcting a paragraph's height does not move
        // the text under the reader", which had been failing since the window
        // became a window.
        //
        // Sorted here rather than in `layoutOne` because the invariant belongs
        // to the FUNCTION THAT CAN BREAK IT: `layoutOne` is called in ascending
        // order and does not know what else is already in the list.
        if (!self.cacheSorted()) {
            std.mem.sort(CachedPara, self.seg_cache.items, {}, cachedLessThan);
        }
    }

    /// Is `seg_cache` in paragraph order? The invariant `drawLines`'s
    /// `line_cursor` walk depends on. Checked once per frame over at most
    /// `max_cached_paras` entries, which is cheaper than sorting them.
    fn cacheSorted(self: *const Model) bool {
        var i: usize = 1;
        while (i < self.seg_cache.items.len) : (i += 1) {
            if (self.seg_cache.items[i - 1].para_idx >= self.seg_cache.items[i].para_idx) return false;
        }
        return true;
    }

    fn cachedLessThan(_: void, a: CachedPara, b: CachedPara) bool {
        return a.para_idx < b.para_idx;
    }

    /// Compresses the paragraphs outside `[lo, hi)` (Phase 6 of the ROADMAP).
    ///
    /// `Model.paras` is the only structure that grows without bound: the segment
    /// cache is a sliding window, but every paragraph keeps its TEXT forever.
    /// Measured with 128 paragraphs holding 16 KB tool results (the
    /// `max_tool_output` cap) that is 2 MB of raw text, and it never comes back
    /// down however far you scroll.
    ///
    /// Freeing the text outright is not an option: nothing can bring it back
    /// (`/resume` reads the session, but the session has no message behind half of
    /// these paragraphs — tool headers, diffs, notices). Compressing keeps it
    /// byte-exact and needs no mapping, and the round trip is already covered by
    /// the `zjsonl` tests.
    ///
    /// Only paragraphs that are actually worth compressing are touched: below
    /// `zjsonl.min_compress_len` the base64 overhead costs more than it saves, and
    /// `compressLine` returns null in that case anyway.
    fn pruneCold(self: *Model, lo: usize, hi: usize) void {
        for (self.paras.items, 0..) |*p, i| {
            if (i >= lo and i < hi) continue; // inside the window
            if (p.is_cold) continue;
            if (p.text.len < zjsonl.min_compress_len) continue;
            // The height is banked in the paragraph BEFORE the text is swapped out.
            // The estimate is computed from the text (newlines and wrap), and
            // base64 has no newlines: without this, compressing a paragraph
            // would leave `ensureParaHeights` with nothing to estimate from and
            // the scroll range would collapse — which is the whole reason the
            // height also lives in `Para.known_lines`.
            if (i >= self.para_heights.items.len) continue;
            if (p.known_lines == 0) p.known_lines = self.para_heights.items[i];

            // `compressLine` needs a destination buffer; one allocation per
            // paragraph, freed right after.
            const gpa = self.allocator;
            const buf = gpa.alloc(u8, p.text.len + 1) catch continue;
            defer gpa.free(buf);
            const packed_z = zjsonl.compressLine(buf, p.text) orelse continue;
            if (packed_z.len == 0) continue;
            const copy = gpa.dupe(u8, packed_z) catch continue;
            gpa.free(p.text);
            p.text = copy;
            p.is_cold = true;
        }
    }

    fn hasCached(self: *const Model, idx: usize) bool {
        for (self.seg_cache.items) |c| {
            if (c.para_idx == idx) return true;
        }
        return false;
    }

    pub fn lock(self: *Model) void {
        while (!self.spin.tryLock()) std.Thread.yield() catch {};
    }
    pub fn unlock(self: *Model) void {
        self.spin.unlock();
    }

    // ── permission dialog lock (1.7) ──────────────
    //
    // The HISTORY lock (`spin`) is no good for waiting on the user: the worker
    // goes through `requestPermission` on every `write`/`edit`/`bash` that is
    // not in the allowlist, and spinning with `yield` on that lock while the
    // user thinks (which can be 30 s) burns a whole core and makes EVERY lock
    // acquisition in the UI a failed `yield`. In other words, the permission
    // dialog degraded the whole app.
    //
    // Here there is an OWN mutex, with a condition: the worker waits on the
    // condition (asleep, no CPU) and only wakes when the user answers. And since
    // it is not the history lock, draw keeps breathing while the worker waits.
    fn permLock(self: *Model) void {
        while (!self.perm_mutex.tryLock()) std.Thread.yield() catch {};
    }
    fn permUnlock(self: *Model) void {
        self.perm_mutex.unlock();
    }

    /// Waits for the user to answer, SLEEPING.
    ///
    /// The backoff grows from 1 ms to 20 ms: the first answer is usually
    /// immediate (the user already had a finger on `y`), and if they are slow
    /// it does not wake 1000 times per second. With pure `std.Thread.yield` it
    /// was ~1M iterations in 30 s.
    // ── `ask`: the model asks the user ───────────────
    //
    // Deliberately a COPY of the permission machinery rather than a shared one:
    // the two are different questions with different timeouts, and merging them
    // means every change to one is a change to the other's behaviour. What they
    // share is the SHAPE, which is what makes the second one cheap to get right.

    pub fn askLock(self: *Model) void {
        while (!self.ask_mutex.tryLock()) std.Thread.yield() catch {};
    }
    pub fn askUnlock(self: *Model) void {
        self.ask_mutex.unlock();
    }

    /// Called by the WORKER when the model asks something. Blocks until the user
    /// answers, declines, or the timeout passes.
    ///
    /// Returns the answer as a fresh gpa copy the CALLER owns, or null if there
    /// was none (declined / timed out). A copy and not a slice into the dialog's
    /// buffer because the caller puts it in the session, which outlives the
    /// dialog.
    pub fn requestAsk(
        self: *Model,
        question: []const u8,
        header: []const u8,
        options: []const []const u8,
    ) ?[]u8 {
        // Copies made BEFORE the lock: `question` and `options` point into the
        // worker's arena, and that arena is freed at the end of the turn — which
        // happens as soon as this function returns. Copying under the lock would
        // be correct too, but the lock is held by the UI thread at that moment
        // and this is on the hot path of "the user pressed a key".
        const q_copy = self.allocator.dupe(u8, question) catch return null;
        errdefer self.allocator.free(q_copy);
        const h_copy = self.allocator.dupe(u8, header) catch return null;
        errdefer self.allocator.free(h_copy);

        self.askLock();
        self.freeAskStringsLocked();
        self.ask_question = q_copy;
        self.ask_header = h_copy;
        for (options) |o| {
            const oc = self.allocator.dupe(u8, o) catch break;
            self.ask_options.append(self.allocator, oc) catch {
                self.allocator.free(oc);
                break;
            };
        }
        self.ask_answer = null;
        self.ask_typing = false;
        self.ask_active = true;
        self.ask_started_ns = if (self.io_ready) std.Io.Timestamp.now(self.io, .real).nanoseconds else 0;
        const ask_t0 = self.ask_started_ns;
        self.askUnlock();
        // The question has to be painted NOW: the user cannot answer what they
        // cannot see, and this is the whole interaction.
        self.requestRedraw();
        self.dirty = true;

        const outcome = self.waitAskAnswer();
        if (self.io_ready) self.noteUserWait(ask_t0, std.Io.Timestamp.now(self.io, .real).nanoseconds);

        self.askLock();
        const answer = self.ask_answer;
        self.ask_answer = null;
        self.ask_active = false;
        self.ask_typing = false;
        // The buffers stay until the NEXT question (`freeAskStringsLocked` at the
        // top) or until `deinit`. Freeing them here is what would be wrong: the
        // draw is one frame behind and still paints the question.
        self.askUnlock();
        self.requestRedraw();
        self.dirty = true;
        return outcome orelse answer;
    }

    /// Frees the question/header/options. Holds the lock.
    pub fn freeAskStringsLocked(self: *Model) void {
        if (self.ask_question) |q| self.allocator.free(q);
        if (self.ask_header) |h| self.allocator.free(h);
        for (self.ask_options.items) |o| self.allocator.free(o);
        self.ask_options.clearRetainingCapacity();
        self.ask_question = null;
        self.ask_header = null;
    }

    /// Waits, SLEEPING, until there is an answer or the timeout.
    ///
    /// Returns null when nobody answered (ESC or timeout) and the answer slice
    /// otherwise. Same backoff as the permission dialog: 1 ms growing to 20 ms,
    /// because the first answer is usually instant and a spin here would burn a
    /// core for the whole five minutes.
    fn waitAskAnswer(self: *Model) ?[]u8 {
        var wait_ms: u64 = 1;
        while (true) {
            self.askLock();
            const has_answer = self.ask_answer != null;
            const timed_out = self.askTimedOutLocked();
            self.askUnlock();
            if (has_answer) {
                self.askLock();
                const a = self.ask_answer;
                self.askUnlock();
                return a;
            }
            if (timed_out) return null;
            napMs(wait_ms);
            wait_ms = @min(wait_ms * 2, 20);
        }
    }

    /// Five minutes with nobody answering. After that the worker stops waiting
    /// and tells the model to decide (see `ask.timed_out_text`).
    fn askTimedOutLocked(self: *Model) bool {
        if (self.ask_started_ns == 0) return false;
        if (!self.io_ready) return false;
        const now = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        return now - self.ask_started_ns > ask_timeout_ms * std.time.ns_per_ms;
    }

    /// UI: the user answered. TAKES OWNERSHIP of `text` (the callback frees it),
    /// which is why it is not `[]const u8` here.
    pub fn answerAskOwned(self: *Model, text: []u8) void {
        self.askLock();
        if (self.ask_answer) |old| self.allocator.free(old);
        self.ask_answer = text;
        self.askUnlock();
        self.requestRedraw();
        self.dirty = true;
    }

    /// UI: ESC on the question means "decide it yourself", not "stop the turn".
    ///
    /// It also closes the question (`ask_active = false`) so the panel disappears
    /// on the very same frame. Without that the question would stay painted for
    /// the few milliseconds until the worker wakes up, reads the answer and
    /// returns — a visible flash of a dialog the user already answered, which
    /// reads as "it did not take my answer".
    pub fn declineAsk(self: *Model) void {
        self.askLock();
        if (self.ask_answer != null) {
            // Already answered. A second ESC must not free the answer the worker
            // has not picked up yet.
            self.askUnlock();
            return;
        }
        const msg = self.allocator.dupe(u8, "no answer") catch {
            self.askUnlock();
            return;
        };
        self.ask_answer = msg;
        self.ask_active = false;
        self.ask_typing = false;
        self.askUnlock();
        self.requestRedraw();
        self.dirty = true;
    }

    pub fn askActive(self: *Model) bool {
        self.askLock();
        defer self.askUnlock();
        return self.ask_active;
    }

    /// True when the question is open AND the input box is the answer field.
    pub fn askTyping(self: *Model) bool {
        self.askLock();
        defer self.askUnlock();
        return self.ask_active and self.ask_typing;
    }

    /// Milliseconds the question has been waiting. 0 when none.
    pub fn askMillis(self: *Model) u64 {
        self.askLock();
        defer self.askUnlock();
        if (!self.ask_active or self.ask_started_ns == 0) return 0;
        if (!self.io_ready) return 0;
        const now = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        if (now <= self.ask_started_ns) return 0;
        return @intCast(@divTrunc(now - self.ask_started_ns, std.time.ns_per_ms));
    }

    /// For the draw: a copy of the open question into the frame arena.
    ///
    /// The copy is what the painter needs, and it is COPIED because the worker
    /// owns those strings: painting them from the dialog while the worker is
    /// blocked is fine, but the draw outlives nothing here and the frame arena is
    /// the only memory with a lifetime that matches "being painted right now".
    pub fn askSnapshot(self: *Model, arena: std.mem.Allocator) ?AskSnapshot {
        self.askLock();
        defer self.askUnlock();
        if (!self.ask_active) return null;
        if (self.ask_question == null) return null;
        return .{
            .question = arena.dupe(u8, self.ask_question.?) catch "",
            .header = if (self.ask_header) |h| arena.dupe(u8, h) catch "" else "",
            .options = blk: {
                const n = self.ask_options.items.len;
                const out = arena.alloc([]const u8, n) catch break :blk &.{};
                for (self.ask_options.items, 0..) |o, i| out[i] = arena.dupe(u8, o) catch "";
                break :blk out;
            },
            .typing = self.ask_typing,
            .sel = @min(self.ask_sel, self.ask_options.items.len),
        };
    }

    /// Rows of the panel's OWN option list: the model's options plus a final
    /// "Other" row. Zero for a free-text question.
    ///
    /// The list lives in the panel and not in the modal picker because of what
    /// the two widgets did to each other: the panel was painted AFTER the picker
    /// (`tui.zig:4191` over `tui.zig:4124`) and erased whatever the picker had
    /// drawn inside its rectangle, and the panel is wider than the picker for any
    /// question over ~56 columns. The result was a menu with its last option
    /// overwritten by a border. One widget cannot overlap itself.
    pub fn askChoiceRows(self: *Model) usize {
        self.askLock();
        defer self.askUnlock();
        if (!self.ask_active or self.ask_typing) return 0;
        if (self.ask_options.items.len == 0) return 0;
        return self.ask_options.items.len + 1;
    }

    /// Is the question a menu (as opposed to free text)?
    ///
    /// `typing` is what says the free-text path was taken: once it is set the
    /// list must never come back, or the panel re-lists the options on top of
    /// the text the user is typing.
    pub fn askNeedsChoice(self: *Model) bool {
        return self.askChoiceRows() > 0;
    }

    pub fn askSelection(self: *Model) usize {
        self.askLock();
        defer self.askUnlock();
        return self.ask_sel;
    }

    /// Moves the highlight, saturating at both ends.
    pub fn askMove(self: *Model, delta: isize) void {
        self.askLock();
        defer self.askUnlock();
        if (!self.ask_active or self.ask_typing) return;
        const n_opts = self.ask_options.items.len;
        if (n_opts == 0) return;
        const rows = n_opts + 1; // the last row is "Other"
        const cur = @min(self.ask_sel, rows - 1);
        const step: usize = @intCast(@abs(delta));
        self.ask_sel = if (delta < 0)
            (if (cur > step) cur - step else 0)
        else
            @min(cur + step, rows - 1);
        self.dirty = true;
    }

    /// Highlights `index` (mouse hover). Returns true when the highlight
    /// moved. Clamped to the selectable rows like `askMove` is.
    pub fn askSelect(self: *Model, index: usize) bool {
        self.askLock();
        defer self.askUnlock();
        if (!self.ask_active or self.ask_typing) return false;
        const rows = self.ask_options.items.len + 1; // + the "Other" row
        if (index >= rows) return false;
        if (self.ask_sel == index) return false;
        self.ask_sel = index;
        self.dirty = true;
        return true;
    }

    /// Mouse over the open ask menu: hover highlights, a left click answers
    /// the row (the same as Enter on it). The rows come from the last draw
    /// (`ask_hit`), so the pointer can never answer a row that is not painted.
    pub fn askHandleMouse(self: *Model, m: vaxis.Mouse) bool {
        if (m.row < 0 or m.col < 0) return false;
        const row: u16 = @intCast(m.row);
        const col: u16 = @intCast(m.col);
        if (col < self.ask_hit.left or col >= self.ask_hit.right) return false;
        var hit_index: ?usize = null;
        for (self.ask_hit.valid, 0..) |ok, i| {
            if (ok and self.ask_hit.rows[i] == row) {
                hit_index = i;
                break;
            }
        }
        const idx = hit_index orelse return false;
        switch (m.type) {
            .motion => return self.askSelect(idx),
            .press => {
                if (m.button != .left) return false;
                _ = self.askSelect(idx);
                // A stale click map must not answer whatever happens to be
                // selected now.
                if (self.askSelection() != idx) return false;
                return self.askAnswerSelected();
            },
            else => return false,
        }
    }

    /// Answers option `index` directly (the `1..5` keys). The panel owns those
    /// keys while a choice is open, so a numbered shortcut cannot leak into the
    /// composer. Returns false for an index that is not on the table.
    pub fn askAnswerIndex(self: *Model, index: usize) bool {
        if (!self.askNeedsChoice()) return false;
        self.askLock();
        if (index >= self.ask_options.items.len) {
            self.askUnlock();
            return false;
        }
        self.ask_sel = index;
        self.askUnlock();
        return self.askAnswerSelected();
    }

    /// The submitted text answers the open question instead of starting a turn.
    ///
    /// Split out of `submitInput` so it can be tested without an `EventContext`:
    /// `submitInput` arms the tick, which needs a real `Io`, and a test that
    /// cannot run the path cannot pin the behaviour.
    ///
    /// An EMPTY answer is a valid answer ("you decide"): the check has to come
    /// before the empty-prompt check below it, or Enter on an empty box would
    /// send a turn with an empty user message.
    pub fn askAnswerFromInput(self: *Model, trimmed: []const u8) bool {
        if (!self.askActive()) return false;
        const copy = self.allocator.dupe(u8, if (trimmed.len > 0) trimmed else "you decide") catch return true;
        self.answerAskOwned(copy);
        return true;
    }

    /// Enter on the highlighted row. False when there is no menu to answer, so
    /// the key can fall through to whatever else handles Enter.
    pub fn askAnswerSelected(self: *Model) bool {
        const rows = self.askChoiceRows();
        if (rows == 0) return false;
        const sel = self.askSelection();
        const n_opts = rows - 1; // the last row is "Other"
        if (sel >= n_opts) {
            // "Other": not an answer, it hands the input box over.
            self.askBeginTyping();
            self.ed.clear();
            resetAutocomplete(self);
            return true;
        }
        self.askLock();
        const copy = self.allocator.dupe(u8, self.ask_options.items[sel]) catch {
            self.askUnlock();
            return true;
        };
        self.askUnlock();
        self.answerAskOwned(copy);
        // Closed in the SAME frame: otherwise the panel stays painted for the few
        // milliseconds until the worker wakes up and reads the answer, which
        // reads as "it did not take my answer".
        self.askLock();
        self.ask_active = false;
        self.askUnlock();
        return true;
    }

    /// Title of the picker: the header if the model gave one, else a default.
    ///
    /// A fixed buffer, because this is called from the draw (once per frame) and
    /// the returned slice has to survive the lock being released.
    pub fn askTitle(self: *Model) []const u8 {
        self.askLock();
        self.ask_title_len = 0;
        const h = self.ask_header orelse "";
        if (h.len > 0) {
            const n = @min(h.len, self.ask_title_buf.len);
            @memcpy(self.ask_title_buf[0..n], h[0..n]);
            self.ask_title_len = n;
        } else {
            const dflt = "the model has a question";
            @memcpy(self.ask_title_buf[0..dflt.len], dflt);
            self.ask_title_len = dflt.len;
        }
        const out = self.ask_title_buf[0..self.ask_title_len];
        self.askUnlock();
        return out;
    }

    /// Switches the input box to answer mode (the "Other" path).
    pub fn askBeginTyping(self: *Model) void {
        self.askLock();
        if (!self.ask_active) {
            self.askUnlock();
            return;
        }
        self.ask_typing = true;
        self.askUnlock();
        self.requestRedraw();
        self.dirty = true;
    }

    fn waitPermAnswer(self: *Model) void {
        var wait_ms: u64 = 1;
        while (true) {
            self.permLock();
            const done = self.perm_answer != .none;
            self.permUnlock();
            if (done) return;
            napMs(wait_ms);
            wait_ms = @min(wait_ms * 2, 20);
        }
    }

    // ── thread-safe API (enqueue; draw drains) ──────────
    pub fn pushKind(self: *Model, kind: md.Kind, text: []const u8) void {
        self.pushKindEx(kind, text, false);
    }

    /// `pushKindEx` plus the producing tool's name as structured state, so
    /// transcript grouping reads facts, never rendered strings.
    pub fn pushKindTool(self: *Model, kind: md.Kind, text: []const u8, quiet_hidden: bool, tool: []const u8) void {
        const copy = self.allocator.dupe(u8, text) catch return;
        const tool_copy = self.allocator.dupe(u8, tool) catch "";
        self.lock();
        defer self.unlock();
        self.pending.append(self.allocator, .{ .kind = kind, .text = copy, .quiet_hidden = quiet_hidden, .tool = tool_copy }) catch {
            self.allocator.free(copy);
            if (tool_copy.len > 0) self.allocator.free(tool_copy);
        };
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// Same enqueue, with an explicit "execution chatter" marker. The bytes
    /// are never dropped: a folded paragraph still lives in the history and
    /// the tool memo, so Ctrl+R, /diff and alt+t can still reveal it.
    pub fn pushKindEx(self: *Model, kind: md.Kind, text: []const u8, quiet_hidden: bool) void {
        const copy = self.allocator.dupe(u8, text) catch return;
        self.lock();
        defer self.unlock();
        self.pending.append(self.allocator, .{ .kind = kind, .text = copy, .quiet_hidden = quiet_hidden }) catch {
            self.allocator.free(copy);
        };
        self.dirty = true;
        // Ask for a frame now: the tick can be up to 120 ms away.
        self.redraw_requested.store(true, .seq_cst);
    }

    /// `/diff` is an explicit request to see the diff. Unfold diff paragraphs
    /// that quiet output had hidden, without changing any tool/session state.
    pub fn showQuietDiffs(self: *Model) void {
        self.lock();
        defer self.unlock();
        var changed = false;
        for (self.paras.items) |*p| {
            if (p.kind != .diff or !p.quiet_hidden) continue;
            p.quiet_hidden = false;
            changed = true;
        }
        if (!changed) return;
        self.clearSegCache();
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// Same enqueue, with an imposed base style. The style travels with the
    /// paragraph (structured state), so the draw never has to sniff the text
    /// to decide how important it is.
    pub fn pushKindBase(self: *Model, kind: md.Kind, text: []const u8, base: md.Style) void {
        const copy = self.allocator.dupe(u8, text) catch return;
        self.lock();
        defer self.unlock();
        self.pending.append(self.allocator, .{ .kind = kind, .text = copy, .base = base }) catch {
            self.allocator.free(copy);
        };
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// The end-of-turn proof line. `tested` is green, `typechecked` /
    /// `syntax-checked` are warnings, and a missing check is an error — the
    /// words stay exactly as `proofWord` wrote them, only the colour differs.
    /// One-line feedback for a user command. A toast, not a transcript
    /// paragraph: it must not be re-sent to the model on the next turn.
    pub fn pushFeedback(self: *Model, text: []const u8) void {
        self.pushNotification(text);
    }

    pub fn pushFeedbackFmt(self: *Model, comptime fmt: []const u8, args: anytype) void {
        var buf: [192]u8 = undefined;
        const text = std.mem.print(&buf, fmt, args) catch return;
        self.pushNotification(text);
    }

    /// A multi-line report (help, config, permissions, hooks...) goes to a
    /// read-only picker instead of N paragraphs in the history. `lines` are
    /// gpa-owned; the picker takes ownership of the item array, not of the
    /// line bytes themselves.
    pub fn pushNotice(self: *Model, title: []const u8, lines: []const []const u8) void {
        if (lines.len == 0) return;
        const items = self.allocator.alloc(PickerItem, lines.len) catch return;
        for (lines, 0..) |line, i| items[i] = .{ .label = line };
        self.openPickerIdx(notice_tag, title, items, noticeChosen, null);
    }

    fn noticeChosen(_: *Model, _: u32, _: usize) void {}

    pub fn pushProof(self: *Model, text: []const u8, proof: typecheck_mod.Kind) void {
        const style: md.Style = switch (proof) {
            .tests => theme.ok,
            .types, .syntax => theme.warn,
            .nothing => theme.err,
        };
        self.pushKindBase(.info, text, style);
    }

    /// Shows a compact reasoning block. Called ONCE at turn end, not per
    /// delta: a reasoning-only model then appears in the transcript as a
    /// thinking block, never as assistant text (which would re-send it on the
    /// next request and break the single cache breakpoint).
    pub fn pushReasoning(self: *Model, text: []const u8) void {
        self.pushReasoningTimed(text, 0);
    }

    /// Same block with its measured duration: "✻ Thinking · 3.2s · 1.2k chars".
    /// `ms == 0` means unmeasured (older paths/fixtures) and keeps the plain
    /// header rather than inventing a duration.
    pub fn pushReasoningTimed(self: *Model, text: []const u8, ms: u64) void {
        if (text.len == 0) return;
        // The full reasoning text travels behind the folded header (alt+t
        // expands it): cutting it at push time made the expansion a lie for
        // every long block.
        var dur_buf: [24]u8 = undefined;
        const copy = if (ms > 0)
            std.fmt.allocPrint(self.allocator, "\u{273b} Thinking \u{b7} {s} \u{b7} {d} chars\n{s}", .{
                duration.format(&dur_buf, ms),
                text.len,
                text,
            }) catch return
        else
            std.fmt.allocPrint(self.allocator, "\u{273b} Thinking \u{b7} {d} chars\n{s}", .{
                text.len,
                text,
            }) catch return;
        self.lock();
        defer self.unlock();
        self.pending.append(self.allocator, .{
            .kind = .info,
            .text = copy,
            .reasoning = true,
            .quiet_hidden = self.quiet_output,
        }) catch {
            self.allocator.free(copy);
            return;
        };
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// alt+t: expand or collapse every reasoning block at once. The full text
    /// is never deleted — only its painted form is hidden while collapsed.
    pub fn toggleReasoning(self: *Model) bool {
        var any = false;
        self.lock();
        const next = !self.reasoning_expanded;
        self.reasoning_expanded = next;
        for (self.paras.items) |*p| {
            if (!p.reasoning) continue;
            p.reasoning_expanded = next;
            any = true;
        }
        for (self.pending.items) |*p| {
            if (p.reasoning) any = true;
        }
        self.unlock();
        if (any) self.clearSegCache();
        return any;
    }

    pub fn pushInfo(self: *Model, text: []const u8) void {
        self.pushKind(.info, text);
    }

    /// Error to the history: `✗ …` in red.
    ///
    /// The `.error_msg` Kind existed from the beginning (with its `✗` prefix)
    /// and NO caller used it: errors came out as `.info`, in the same gray as
    /// "session resumed" or "3 tool results elided". In a long history, the
    /// error — the only thing you have to read — was one more line.
    pub fn pushError(self: *Model, text: []const u8) void {
        self.pushKind(.error_msg, text);
    }

    /// Like `pushError` but the text is ALREADY caller-owned memory (it frees
    /// it).
    pub fn pushErrorOwned(self: *Model, text: []const u8) void {
        self.lock();
        defer self.unlock();
        self.pending.append(self.allocator, .{ .kind = .error_msg, .text = text }) catch {
            self.allocator.free(text);
        };
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }


    /// The opening screen: a hero with the wordmark on top.
    ///
    /// The art is a LINE font (`─ │ ╭ ╮ ╰ ╯ ╱`, six columns per letter), not a
    /// `#` raster and not full blocks: AGENTS.md records that `▀`/`▄` paint
    /// HALF a cell and that a 12-row `#` reads as a smudge. A flat line drawing
    /// does not depend on how the font fills a cell.
    ///
    /// Below it is TYPE, and a reason to be here: one line of what this is,
    /// and the four commands that are actually useful in the first thirty
    /// seconds. That last part is the part the ASCII never was: it earned its
    /// rows.
    ///
    /// Three tones, from the paragraph's own `base` and `mood` slots plus the
    /// `*…*` mark. The `.banner` kind used to paint EVERYTHING in the brand
    /// green, which is how a five-line hero came out as five green lines — and
    /// a page where everything is the accent has no accent.
    ///
    /// `start_mood` is no longer used to paint anything here: the face is in the
    /// activity row, which is where it is read. The parameter stays to avoid
    /// changing the signature at the two call sites.
    pub fn pushHeader(self: *Model, start_mood: StatusKind) void {
        _ = start_mood;
        // NO leading spaces: the draw centers this block (`heroFrame`), so the
        // indent is a function of the terminal width and not a guess made at
        // startup and frozen into eight paragraphs.
        //
        // THE WORDMARK IS THE ART, and it is ONE paragraph with the five rows
        // inside it. It used to be the word "zode" in a colour, and the ASCII
        // art was in the tree but nobody drew it.
        self.pushHero(banner, theme.brand, theme.brand_hi);
        self.pushHero("a code agent in your terminal", theme.ink3, theme.ink3);
        self.pushHero(hero_rule, theme.line, theme.line);
        // A blank row between the rule and the grid, and one after it. Without
        // them the grid is part of the rule and the hero reads as three blocks.
        self.pushHero("", theme.brand, theme.brand_hi);
        self.pushHeroRow("/help", "commands", "ctrl+p", "palette");
        self.pushHeroRow("/model", "choose a model", "ctrl+t", "models");
        self.pushHeroRow("@file", "attach a file", "\u{23ce}", "ask anything");
        // A quiet status line under the grid: where you are, what answers, and
        // that you can act. Runtime truth, read here once at startup; the row
        // the footer paints every frame is the live one.
        {
            var buf: [256]u8 = undefined;
            const where = agent.project_info.root() orelse agent.project_info.cwd();
            const pdef = agent.activeProviderDef(self.environ orelse agent.environ_global);
            var w: std.Io.Writer = .fixed(&buf);
            w.print("~{s}~", .{where}) catch {};
            if (agent.project_info.branch()) |b| w.print(" ({s})", .{b}) catch {};
            w.print(" · {s}·{s} · ready — /help to begin", .{ pdef.name, shownModelName(self) }) catch {};
            self.pushHero(w.buffered(), theme.ink3, theme.brand_soft);
        }
    }

    /// One hero line with its own tones. `*…*` paints in `hi` and `~…~` in
    /// `mood`; everything else is `base`. The markers are REMOVED from the
    /// text, so the caller sees the clean string and the drawing comes out in
    /// three colors.
    fn pushHero(self: *Model, text: []const u8, base: md.Style, third: md.Style) void {
        const copy = self.allocator.dupe(u8, text) catch return;
        self.lock();
        defer self.unlock();
        self.pending.append(self.allocator, .{ .kind = .banner, .text = copy, .base = base, .mood = third }) catch {
            self.allocator.free(copy);
        };
        self.dirty = true;
    }

    /// One row of the hero's two-column grid.
    ///
    /// The KEY is lit, the description is dim and the shortcut is dimmer. The
    /// grid is scanned for "what do I press", and a grid where all three columns
    /// look the same is a paragraph, not a menu.
    ///
    /// Fixed column widths, not computed: a grid whose columns move when a
    /// label changes length is not a grid. They are byte counts and every label
    /// here is ASCII, so they are also column counts.
    fn pushHeroRow(self: *Model, key: []const u8, what: []const u8, kbd: []const u8, hint: []const u8) void {
        const line = std.fmt.allocPrint(
            self.allocator,
            "*{s}*  {s: <16}~{s}~  {s}",
            .{ key, what, kbd, hint },
        ) catch return;
        defer self.allocator.free(line);
        self.pushHero(line, theme.ink3, theme.status);
    }

    pub fn beginCatalogRequest(self: *Model, provider_id: []const u8) usize {
        self.lock();
        self.catalog_request_id +%= 1;
        if (self.catalog_request_id == 0) self.catalog_request_id = 1;
        const request_id = self.catalog_request_id;
        if (self.pending_items) |items| {
            palette.freeItems(self.allocator, items);
            self.pending_items = null;
        }
        const notice = std.mem.print(&self.catalog_notice_buf, "Loading {s} model catalog…", .{provider_id}) catch "";
        self.catalog_notice_len = notice.len;
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
        return request_id;
    }

    pub fn catalogRequestCurrent(self: *Model, request_id: usize) bool {
        self.lock();
        defer self.unlock();
        return self.catalog_request_id == request_id;
    }

    pub fn setCatalogNotice(self: *Model, request_id: usize, text: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.catalog_request_id != request_id) return;
        const n = @min(text.len, self.catalog_notice_buf.len);
        @memcpy(self.catalog_notice_buf[0..n], text[0..n]);
        self.catalog_notice_len = n;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    pub fn catalogNotice(self: *Model, arena: std.mem.Allocator) []const u8 {
        self.lock();
        defer self.unlock();
        return arena.dupe(u8, self.catalog_notice_buf[0..self.catalog_notice_len]) catch "";
    }

    pub fn invalidateCatalogRequest(self: *Model) void {
        self.lock();
        self.catalog_request_id +%= 1;
        if (self.catalog_request_id == 0) self.catalog_request_id = 1;
        self.catalog_notice_len = 0;
        if (self.pending_items) |items| {
            palette.freeItems(self.allocator, items);
            self.pending_items = null;
        }
        self.dirty = true;
        self.unlock();
        agent.resetModelPaletteRefreshThrottle();
        self.requestRedraw();
    }

    pub fn setPendingCatalogItems(self: *Model, request_id: usize, items: []palette.Item) void {
        self.lock();
        defer self.unlock();
        if (self.catalog_request_id != request_id) {
            palette.freeItems(self.allocator, items);
            return;
        }
        if (self.pending_items) |old| palette.freeItems(self.allocator, old);
        self.pending_items = items;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// The UI thread picks up the items and returns ownership.
    pub fn takePendingItems(self: *Model) ?[]palette.Item {
        self.lock();
        defer self.unlock();
        const items = self.pending_items;
        self.pending_items = null;
        return items;
    }

    /// Enqueues a prompt as a normal turn (compatibility shim). Prefer
    /// `enqueueTurn` when the turn carries scoped rules or a non-normal mode.
    /// The text MUST be a copy already made by the caller (the queue owns and
    /// frees it).
    pub fn enqueuePrompt(self: *Model, text: []u8) usize {
        return self.enqueueTurn(.{ .text = text });
    }

    /// Enqueues a turn with its full context preserved. Losing mode/rules on
    /// queue would make a queued git workflow or pipeline turn run with wrong
    /// semantics (context leak).
    pub fn enqueueTurn(self: *Model, turn: QueuedTurn) usize {
        self.lock();
        defer self.unlock();
        self.queue.append(self.allocator, turn) catch {
            self.allocator.free(turn.text);
            return self.queue.items.len;
        };
        self.dirty = true;
        return self.queue.items.len;
    }

    /// Takes the next queued turn out of the queue. `null` if there is none.
    /// The caller owns `text` and must free it.
    pub fn takeQueued(self: *Model) ?QueuedTurn {
        self.lock();
        defer self.unlock();
        if (self.queue.items.len == 0) return null;
        const first = self.queue.orderedRemove(0);
        self.dirty = true;
        return first;
    }

    /// Takes the front queued prompt ONLY if it may ride along mid-turn as
    /// an attachment: a plain normal-mode prompt with no scoped rules and
    /// no command substitution. Slash commands, `!` lines, pipeline/review
    /// turns and anything queued behind the open queue editor stay queued
    /// to run as their own turn later — mid-turn delivery must never turn a
    /// `/commit` into a sentence the model merely reads. Caller owns text.
    pub fn takeQueuedAttachment(self: *Model) ?[]u8 {
        self.lock();
        defer self.unlock();
        if (self.queue_view_active) return null;
        if (self.queue.items.len == 0) return null;
        const front = self.queue.items[0];
        if (front.mode != .normal) return null;
        if (front.expand_cmdsubst or front.bash_allow_rules.len > 0) return null;
        const txt = std.mem.trim(u8, front.text, " \t\r\n");
        if (txt.len == 0 or txt[0] == '/' or txt[0] == '!') return null;
        const taken = self.queue.orderedRemove(0);
        self.dirty = true;
        return taken.text;
    }

    /// Takes the next queued turn ONLY when it is time to run one: the
    /// queue is not empty and no turn is in flight. The caller starts it.
    ///
    /// The gate lives here, and not inline in the tick, because the starting
    /// (`agent.startChat`) spawns threads and writes the session — nothing a
    /// unit test can call — while the GATE is exactly what regresses when a
    /// queued prompt is shown in the footer and never runs.
    pub fn takeQueuedWhenIdle(self: *Model) ?QueuedTurn {
        if (self.isBusy()) return null;
        // The queue editor is the queue's owner while it is open: starting a
        // turn behind it shifts the indices under the user's selection, so
        // Enter could edit (or `d` drop) a different prompt than the one on
        // screen. The drain resumes when the panel closes.
        if (self.queue_view_active) return null;
        return self.takeQueued();
    }

    /// The text of the NEXT queued prompt, without taking it out.
    ///
    /// It is what the footer shows: the count says there is a queue, and the
    /// TEXT says what is coming. "2 queued" makes the user open their
    /// memory; "2 queued · fix the tests" does not.
    ///
    /// The slice belongs to the queue and the queue is drained by the WORKER,
    /// so the caller has to copy it before painting it. The footer does.
    pub fn queuedNext(self: *Model) ?[]const u8 {
        self.lock();
        defer self.unlock();
        if (self.queue.items.len == 0) return null;
        return self.queue.items[0].text;
    }

    /// Tenths of a second the current turn has been running. An instant is
    /// stored when streaming opens because `Timestamp.now` through the `Io`
    /// from draw is exactly what you don't want in the hot path.
    /// Hands the app's `Io` over. `runTui` calls it at startup.
    pub fn attachIo(self: *Model, io: std.Io) void {
        self.io = io;
        self.io_ready = true;
        self.refreshMotionEnv();
    }

    /// Compact vim state for the footer: mode plus the unnamed register when
    /// it holds something. The register is sanitized to one line and capped —
    /// a pasted paragraph must not take over the status row.
    pub fn vimStatus(self: *const Model, buf: []u8) ?[]const u8 {
        if (!self.vim_mode) return null;
        const mode: []const u8 = if (self.vim_visual) "V" else if (self.vim_normal) "N" else "i";
        const reg = self.vim_register[0..self.vim_register_len];
        if (reg.len == 0) return std.mem.print(buf, "vim {s}", .{mode}) catch null;
        var clean: [24]u8 = undefined;
        var n: usize = 0;
        for (reg) |c| {
            if (c == '\n' or c == '\r' or c == '\t') {
                if (n < clean.len) {
                    clean[n] = ' ';
                    n += 1;
                }
            } else if (n < clean.len) {
                clean[n] = c;
                n += 1;
            }
        }
        const shown = std.mem.trim(u8, clean[0..n], " ");
        if (shown.len == 0) return std.mem.print(buf, "vim {s}", .{mode}) catch null;
        return std.mem.print(buf, "vim {s} @{s}", .{ mode, shown }) catch null;
    }

    /// Reads motion preferences from the environment. Safe to call repeatedly.
    /// `ZODE_NO_ANIMATION=1|true|yes|on` disables decorative motion.
    /// `ZODE_REDUCED_MOTION=1|true|yes|on` avoids continuous motion.
    pub fn refreshMotionEnv(self: *Model) void {
        self.no_animation = agent.envTruthyIn(self.environ, "ZODE_NO_ANIMATION", false) or
            agent.envTruthyIn(self.environ, "NO_ANIMATION", false);
        self.reduced_motion = agent.envTruthyIn(self.environ, "ZODE_REDUCED_MOTION", false) or
            agent.envTruthyIn(self.environ, "REDUCED_MOTION", false) or
            self.no_animation;
    }

    pub fn motionAllowed(self: *const Model) bool {
        return !self.no_animation and !self.reduced_motion;
    }

    /// Mascot pose for rendering. Reduced/no animation returns a stable
    /// representative pose (frame 0, no lean, no jump hint) so status remains
    /// readable without continuous motion. Final state/correctness first.
    fn mascotPose(self: *Model, kind: mascot.StatusKind, now_ms: u64) mascot.Pose {
        // Note: setKind mutates animator clock; only meaningful in animated mode.
        if (self.no_animation or self.reduced_motion) {
            return .{ .text = mascot.face(kind), .hint = .none, .dx = 0 };
        }
        self.mascot_animator.setKind(kind, now_ms);
        return self.mascot_animator.pose(now_ms);
    }

    /// Milliseconds since `start`. 0 if there is no clock or no turn.
    pub fn millisSince(self: *Model, start: i128) i128 {
        if (!self.io_ready) return 0;
        const now = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        if (now <= start) return 0;
        return @divTrunc(now - start, std.time.ns_per_ms);
    }

    /// Milliseconds the current turn has been running (0 if there is no turn or
    /// no clock). CAREFUL: milliseconds, not tenths: it was displayed as
    /// "153.3s" with 1.5s elapsed because the value was treated as tenths.
    /// Adds one completed user wait `[from_ns, to_ns]` to the turn's paused
    /// time. Called by the worker at the two dialog choke points only.
    pub fn noteUserWait(self: *Model, from_ns: i128, to_ns: i128) void {
        if (from_ns <= 0 or to_ns <= from_ns) return;
        const delta: i64 = @intCast(@min(to_ns - from_ns, std.math.maxInt(i64)));
        _ = self.user_wait_ns.fetchAdd(delta, .seq_cst);
    }

    /// Completed user-wait time this turn, in milliseconds.
    pub fn userWaitMillis(self: *const Model) u64 {
        const ns = self.user_wait_ns.load(.seq_cst);
        if (ns <= 0) return 0;
        return @intCast(@divTrunc(ns, std.time.ns_per_ms));
    }

    pub fn busyMillis(self: *const Model) u64 {
        const started = self.busy_started_ns;
        if (started == 0) return 0;
        var m2 = @constCast(self);
        const elapsed: u64 = @intCast(m2.millisSince(started));
        return elapsed -| self.userWaitMillis();
    }


    pub fn isBusyFlag(self: *Model) bool {
        return self.isBusy();
    }

    /// Is there a turn in progress? `agent.startChat` asks this to decide
    /// between spawning a worker and enqueueing.
    pub fn isBusy(self: *Model) bool {
        self.lock();
        defer self.unlock();
        return self.workingLocked();
    }

    /// "Something is running" with the lock already held.
    ///
    /// A tool in progress COUNTS as work even without a stream: between
    /// `streamEnd` and `pushToolDone` there is a window (the whole execution of
    /// the tool) in which `busy` is already false, and without this a
    /// half-minute `bash` was left with no spinner, no clock and the strip
    /// saying "queued" — which is exactly the feeling of a hung app.
    pub fn workingLocked(self: *const Model) bool {
        return self.busy or self.streaming or self.tool_run != null or self.task_batch_total > 0;
    }

    pub fn taskParallelLimit(self: *Model) u8 {
        self.lock();
        defer self.unlock();
        return self.task_parallel_override;
    }

    pub fn setTaskParallelLimit(self: *Model, limit: u8) void {
        self.lock();
        self.task_parallel_override = if (limit == 0) 0 else @min(limit, 8);
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
    }

    pub fn beginTaskBatch(self: *Model, total: usize) void {
        self.lock();
        self.task_batch_total = total;
        self.task_batch_completed = 0;
        self.task_batch_running = 0;
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
    }

    pub fn taskBatchStarted(self: *Model) void {
        self.lock();
        if (self.task_batch_total > 0) self.task_batch_running += 1;
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
    }

    pub fn taskBatchFinished(self: *Model) void {
        self.lock();
        if (self.task_batch_total > 0) {
            self.task_batch_running -|= 1;
            self.task_batch_completed = @min(self.task_batch_completed + 1, self.task_batch_total);
        }
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
    }

    pub fn beginToolBatch(self: *Model, total: usize) void {
        self.lock();
        self.tool_batch_total = total;
        self.tool_batch_completed = 0;
        self.tool_batch_running = 0;
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
    }

    pub fn toolBatchStarted(self: *Model) void {
        self.lock();
        if (self.tool_batch_total > 0) self.tool_batch_running += 1;
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
    }

    pub fn toolBatchFinished(self: *Model) void {
        self.lock();
        if (self.tool_batch_total > 0) {
            self.tool_batch_running -|= 1;
            self.tool_batch_completed = @min(self.tool_batch_completed + 1, self.tool_batch_total);
        }
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
    }

    pub fn endToolBatch(self: *Model) void {
        self.lock();
        self.tool_batch_total = 0;
        self.tool_batch_completed = 0;
        self.tool_batch_running = 0;
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
    }

    pub fn endTaskBatch(self: *Model) void {
        self.lock();
        self.task_batch_total = 0;
        self.task_batch_completed = 0;
        self.task_batch_running = 0;
        self.dirty = true;
        self.unlock();
        self.requestRedraw();
    }

    /// `workingLocked` for callers outside this file, and NOT renamed: the "locked"
    /// suffix is what says "this one wants the lock and `main`'s exit report must not
    /// block on a turn in flight to find out why the app is leaving".
    ///
    /// Reading `busy`/`streaming`/`tool_run` without the lock is a torn read, and a torn
    /// read in a DIAGNOSTIC is worse than a wrong one: it would print a state that never
    /// existed. This one is a three-word `or` over words, and the alternative is a report
    /// that lies about the moment it exists to explain.
    pub fn workingPublic(self: *const Model) bool {
        return self.workingLocked();
    }

    pub fn queuedCount(self: *Model) usize {
        self.lock();
        defer self.unlock();
        return self.queue.items.len;
    }

    /// Empties the queue, freeing the texts (Ctrl+C clears the input).
    pub fn clearQueue(self: *Model) void {
        self.lock();
        defer self.unlock();
        for (self.queue.items) |item| self.allocator.free(item.text);
        self.queue.clearRetainingCapacity();
    }

    // ── queue editor (Ctrl+Q) ────────────────────────────────
    //
    // The queue is the one place where a fast typist's next three messages
    // live while the current turn runs, and until now the only way to see them
    // was the footer's "N queued · next…" and the only way to change them was
    // to wait. The panel is a SNAPSHOT: the queue stays under its lock and the
    // draw never holds it.

    fn freeQueueViewItems(self: *Model) void {
        for (self.queue_view_items.items) |it| self.allocator.free(it.text);
        self.queue_view_items.clearRetainingCapacity();
    }

    fn refreshQueueView(self: *Model) void {
        self.lock();
        defer self.unlock();
        self.freeQueueViewItems();
        for (self.queue.items) |t| {
            const copy = self.allocator.dupe(u8, t.text) catch continue;
            self.queue_view_items.append(self.allocator, .{ .text = copy, .mode = t.mode }) catch self.allocator.free(copy);
        }
        const n = self.queue_view_items.items.len;
        if (n == 0) {
            self.queue_view_sel = 0;
        } else if (self.queue_view_sel >= n) {
            self.queue_view_sel = n - 1;
        }
    }

    pub fn openQueueView(self: *Model) bool {
        if (self.queuedCount() == 0) return false;
        if (self.file_ed_active) self.closeFileEditor();
        if (self.file_board_active) self.closeFileBoard();
        if (self.listening_active) self.closeListening();
        self.queue_view_active = true;
        self.queue_view_sel = 0;
        self.refreshQueueView();
        self.requestRedraw();
        return true;
    }

    pub fn closeQueueView(self: *Model) void {
        self.queue_view_active = false;
        self.freeQueueViewItems();
        self.requestRedraw();
    }

    /// Opens the dashboard. It is a full-surface view, so the others close:
    /// two full-surface views at once would only fight over the frame.
    pub fn openDashboard(self: *Model) void {
        if (self.file_ed_active) self.closeFileEditor();
        if (self.file_board_active) self.closeFileBoard();
        if (self.listening_active) self.closeListening();
        if (self.queue_view_active) self.closeQueueView();
        if (self.pill_view_active) self.closePillView();
        self.dash_active = true;
        self.dash_scroll = 0;
        self.requestRedraw();
    }

    pub fn closeDashboard(self: *Model) void {
        self.dash_active = false;
        self.requestRedraw();
    }

    /// Keys while the dashboard is open. It has nothing to edit: q/Esc close,
    /// the movement keys scroll the one-column form, and everything else is
    /// consumed so a stray key cannot edit the hidden draft.
    pub fn dashboardHandleKey(self: *Model, key: vaxis.Key) bool {
        if (!self.dash_active) return false;
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
            self.closeDashboard();
            return true;
        }
        const max = self.dash_rows_total -| self.dash_rows_visible;
        const page = @max(1, self.dash_rows_visible -| 1);
        if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
            self.dash_scroll -|= 1;
        } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
            self.dash_scroll = @min(self.dash_scroll + 1, max);
        } else if (key.matches(vaxis.Key.page_up, .{})) {
            self.dash_scroll -|= page;
        } else if (key.matches(vaxis.Key.page_down, .{})) {
            self.dash_scroll = @min(self.dash_scroll + page, max);
        } else if (key.matches('g', .{})) {
            self.dash_scroll = 0;
        } else if (key.matches('G', .{}) or key.matches('g', .{ .shift = true })) {
            self.dash_scroll = max;
        }
        return true;
    }

    fn queueDropAt(self: *Model, idx: usize) void {
        self.lock();
        defer self.unlock();
        if (idx >= self.queue.items.len) return;
        const t = self.queue.orderedRemove(idx);
        self.allocator.free(t.text);
        self.dirty = true;
    }

    fn queueSwap(self: *Model, a: usize, b: usize) void {
        self.lock();
        defer self.unlock();
        if (a >= self.queue.items.len or b >= self.queue.items.len) return;
        std.mem.swap(QueuedTurn, &self.queue.items[a], &self.queue.items[b]);
        self.dirty = true;
    }

    /// Pulls the queued prompt at `idx` into the composer, keeping its turn
    /// context for the re-submit. False when there is nothing there or the
    /// text does not fit (put back, never lost). Shared by the queue editor
    /// and the ↑/Esc pop-to-edit gesture.
    fn queueLoadAt(self: *Model, idx: usize) bool {
        self.lock();
        if (idx >= self.queue.items.len) {
            self.unlock();
            return false;
        }
        const turn = self.queue.orderedRemove(idx);
        self.unlock();
        // A draft in the box is parked, not destroyed.
        if (self.hasDraft()) _ = self.stashDraft();
        self.ed.load(turn.text) catch {
            // Too big for the editor: put it back rather than lose it.
            _ = self.enqueueTurn(turn);
            self.pushInfo("queue: the prompt is too long for the composer");
            return false;
        };
        self.queue_edit_ctx = .{
            .mode = turn.mode,
            .bash_allow_rules = turn.bash_allow_rules,
            .expand_cmdsubst = turn.expand_cmdsubst,
        };
        self.allocator.free(turn.text);
        self.pushNotification("Queued prompt loaded · Enter runs it with its original turn context");
        return true;
    }

    /// Pop-to-edit gesture (↑ on an empty box at the bottom, Esc while
    /// idle): recall the FRONT queued turn into the composer.
    pub fn queuePopFrontToComposer(self: *Model) bool {
        return self.queueLoadAt(0);
    }

    /// Pulls the selected prompt into the composer. Its turn context is kept
    /// for the re-submit, so editing a queued `/pipeline` turn does not run it
    /// as a plain one.
    fn queueEditSelected(self: *Model) void {
        if (self.queueLoadAt(self.queue_view_sel)) self.closeQueueView();
    }

    /// Keys while the queue panel is open. Modal: every key is consumed.
    pub fn queueViewHandleKey(self: *Model, key: vaxis.Key) bool {
        if (!self.queue_view_active) return false;
        const n = self.queue_view_items.items.len;
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
            self.closeQueueView();
            return true;
        }
        if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
            if (self.queue_view_sel > 0) self.queue_view_sel -= 1;
            self.requestRedraw();
            return true;
        }
        if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
            if (self.queue_view_sel + 1 < n) self.queue_view_sel += 1;
            self.requestRedraw();
            return true;
        }
        if (key.matches('g', .{})) {
            self.queue_view_sel = 0;
            self.requestRedraw();
            return true;
        }
        if (key.matches('G', .{}) or key.matches('g', .{ .shift = true })) {
            if (n > 0) self.queue_view_sel = n - 1;
            self.requestRedraw();
            return true;
        }
        if (key.matches('d', .{}) or key.matches(vaxis.Key.delete, .{})) {
            self.queueDropAt(self.queue_view_sel);
            self.refreshQueueView();
            if (self.queue_view_items.items.len == 0) self.closeQueueView();
            return true;
        }
        const up = key.matches('K', .{}) or key.matches('k', .{ .shift = true }) or key.matches(vaxis.Key.up, .{ .alt = true });
        if (up) {
            if (self.queue_view_sel > 0) {
                self.queueSwap(self.queue_view_sel, self.queue_view_sel - 1);
                self.queue_view_sel -= 1;
                self.refreshQueueView();
            }
            return true;
        }
        const down = key.matches('J', .{}) or key.matches('j', .{ .shift = true }) or key.matches(vaxis.Key.down, .{ .alt = true });
        if (down) {
            if (self.queue_view_sel + 1 < n) {
                self.queueSwap(self.queue_view_sel, self.queue_view_sel + 1);
                self.queue_view_sel += 1;
                self.refreshQueueView();
            }
            return true;
        }
        if (key.codepoint == vaxis.Key.enter) {
            self.queueEditSelected();
            return true;
        }
        return true;
    }

    // ── read-only pill viewer ───────────────────────────────
    //
    // The fallback for a pill that cannot expand inline: the body fits the
    // cap but the draft around it does not. Reading is always possible, so a
    // pill is never something you have to trust blindly.

    pub fn pillViewActive(self: *const Model) bool {
        return self.pill_view_active;
    }

    pub fn openPillView(self: *Model, idx: usize) bool {
        if (idx >= self.paste_blocks.items.len) return false;
        self.pill_view_active = true;
        self.pill_view_idx = idx;
        self.pill_view_top = 0;
        self.pill_view_copied = false;
        self.pill_view_search = false;
        self.pill_view_query_len = 0;
        self.pill_view_matches = 0;
        self.pill_view_lines = hardLineCount(self.paste_blocks.items[idx].text);
        self.requestRedraw();
        return true;
    }

    pub fn closePillView(self: *Model) void {
        self.pill_view_active = false;
        self.requestRedraw();
    }

    fn pillViewPage(self: *const Model) usize {
        return @max(1, @as(usize, self.pill_view_rows) -| 1);
    }

    fn pillViewClamp(self: *Model) void {
        self.pill_view_top = @min(self.pill_view_top, self.pill_view_lines -| 1);
    }

    fn pillLineAt(self: *const Model, idx: usize) ?[]const u8 {
        const body = self.paste_blocks.items[self.pill_view_idx].text;
        var it = std.mem.splitScalar(u8, body, '\n');
        var i: usize = 0;
        while (it.next()) |ln| : (i += 1) {
            if (i == idx) return ln;
        }
        return null;
    }

    fn pillQuery(self: *const Model) []const u8 {
        return self.pill_view_query_buf[0..self.pill_view_query_len];
    }

    fn pillViewLineMatches(self: *const Model, line: []const u8) bool {
        if (self.pill_view_query_len == 0) return false;
        return containsIgnoreCase(line, self.pillQuery());
    }

    fn pillViewRecount(self: *Model) void {
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.pill_view_lines) : (i += 1) {
            if (self.pillViewLineMatches(self.pillLineAt(i) orelse "")) n += 1;
        }
        self.pill_view_matches = n;
    }

    /// Moves the window to the next matching line, wrapping around. The
    /// direction is a parameter so `n` and `N` share one walk.
    fn pillViewJump(self: *Model, from: usize, forward: bool) void {
        const n = self.pill_view_lines;
        if (n == 0 or self.pill_view_query_len == 0) return;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const idx = if (forward) (from + k) % n else (from + n - (k % n)) % n;
            if (self.pillViewLineMatches(self.pillLineAt(idx) orelse "")) {
                self.pill_view_top = idx;
                return;
            }
        }
    }

    /// Sets the find query from scratch: the `/` flow after a reset, and the
    /// design scene. Returns how many lines match.
    pub fn pillViewSearchSet(self: *Model, query: []const u8) usize {
        self.pill_view_search = true;
        self.pill_view_query_len = 0;
        self.pillSearchPush(query);
        return self.pill_view_matches;
    }

    /// Previous match: the walk starts one line BEFORE the current one, so
    /// pressing it on a match moves instead of staying.
    fn pillViewPrev(self: *Model) void {
        const n = self.pill_view_lines;
        if (n == 0) return;
        self.pillViewJump(if (self.pill_view_top == 0) n - 1 else self.pill_view_top - 1, false);
    }

    fn pillSearchPush(self: *Model, s: []const u8) void {
        if (self.pill_view_query_len + s.len > self.pill_view_query_buf.len) return;
        @memcpy(self.pill_view_query_buf[self.pill_view_query_len..][0..s.len], s);
        self.pill_view_query_len += s.len;
        self.pillViewRecount();
        self.pillViewJump(self.pill_view_top, true);
    }

    fn pillSearchBackspace(self: *Model) void {
        if (self.pill_view_query_len == 0) return;
        var end = self.pill_view_query_len - 1;
        // Never leave half a UTF-8 sequence in the query.
        while (end > 0 and (self.pill_view_query_buf[end] & 0xC0) == 0x80) end -= 1;
        self.pill_view_query_len = end;
        self.pillViewRecount();
        self.pillViewJump(self.pill_view_top, true);
    }

    /// Keys while the viewer is open. Modal: every key is consumed.
    ///
    /// It is READ-ONLY by default but not a dead end: `y` copies the body and
    /// `e` expands the pill into the composer when it fits. When it does not
    /// fit, `e` leaves the viewer open: reading is the fallback, never a lost
    /// key.
    pub fn pillViewHandleKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key) bool {
        if (!self.pill_view_active) return false;

        // Search owns the keys while it is open: every printable byte is
        // part of the query (including `q`, `y` and `e`).
        if (self.pill_view_search) {
            if (key.matches(vaxis.Key.escape, .{})) {
                self.pill_view_search = false;
                self.pill_view_query_len = 0;
                self.pill_view_matches = 0;
                return true;
            }
            if (key.matches(vaxis.Key.backspace, .{})) {
                self.pillSearchBackspace();
                return true;
            }
            if (key.codepoint == vaxis.Key.enter) {
                if (key.mods.shift) self.pillViewPrev() else self.pillViewJump(self.pill_view_top + 1, true);
                return true;
            }
            if (key.matches('N', .{}) or key.matches('n', .{ .shift = true })) {
                self.pillViewPrev();
                return true;
            }
            if (key.text) |txt| {
                if (txt.len > 0 and !key.mods.ctrl and !key.mods.alt and palette.isPrintableText(txt)) {
                    self.pillSearchPush(txt);
                    return true;
                }
            }
            return true;
        }
        if (key.matches('/', .{}) or key.matches('f', .{ .ctrl = true })) {
            self.pill_view_search = true;
            self.pill_view_query_len = 0;
            self.pill_view_matches = 0;
            return true;
        }
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{})) {
            self.closePillView();
            return true;
        }
        if (key.matches('y', .{})) {
            const body = self.paste_blocks.items[self.pill_view_idx].text;
            self.setCopyPending(body);
            self.flushCopyPending(ctx);
            self.pill_view_copied = true;
            return true;
        }
        if (key.matches('e', .{})) {
            if (expandPillAtCursor(self) == .expanded) self.closePillView();
            return true;
        }
        self.pill_view_copied = false;
        const page = self.pillViewPage();
        if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
            self.pill_view_top -|= 1;
            return true;
        }
        if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
            self.pill_view_top +|= 1;
            self.pillViewClamp();
            return true;
        }
        if (key.matches(vaxis.Key.page_up, .{})) {
            self.pill_view_top -|= page;
            return true;
        }
        if (key.matches(vaxis.Key.page_down, .{})) {
            self.pill_view_top +|= page;
            self.pillViewClamp();
            return true;
        }
        if (key.matches('g', .{})) {
            self.pill_view_top = 0;
            return true;
        }
        if (key.matches('G', .{}) or key.matches('g', .{ .shift = true })) {
            self.pill_view_top = self.pill_view_lines -| 1;
            return true;
        }
        return true;
    }

    /// Marks the start of a worker. Called right after `Thread.spawn`.
    pub fn beginWorker(self: *Model) void {
        _ = self.workers.fetchAdd(1, .seq_cst);
    }

    /// Marks the end of a worker (normal or on error): goes in `defer`.
    pub fn endWorker(self: *Model) void {
        _ = self.workers.fetchSub(1, .seq_cst);
    }

    /// Waits until no worker is in flight.
    ///
    /// With a time cap: a worker stuck in a network read cannot leave the app
    /// hanging on exit. Once the cap passes it moves on (a warning is better
    /// than never exiting).
    pub fn waitWorkers(self: *Model, budget_ms: u64) void {
        // It counts iterations, not clock time: `waitWorkers` is called during
        // shutdown, when the `Io` may already be in the process of being
        // destroyed, and asking the time through it is exactly what you must
        // not do.
        // `yield` gives up the processor, so a blocked worker still makes
        // progress.
        var spins: u64 = 0;
        const max_spins = budget_ms * 200; // ~5 iterations/ms as a practical cap
        while (self.workers.load(.seq_cst) > 0) {
            if (spins >= max_spins) return;
            spins += 1;
            std.Thread.yield() catch {};
        }
    }


    /// The visible half of a `!` command: one compact header with the real
    /// duration, then the FULL output. Kept here (not in the session writer) so
    /// presentation can be tested without creating a session.
    pub fn pushShellTranscript(self: *Model, cmd: []const u8, text: []const u8, ms: u64) void {
        var dur_buf: [24]u8 = undefined;
        const dur = duration.format(&dur_buf, ms);
        self.pushInfoFmt("*$ {s}* · {s}", .{ cmd, dur });
        if (text.len > 0) self.pushInfo(text);
    }

    /// From the worker: hand the result of a `!` command over. Takes OWNERSHIP of
    /// both strings (they are freed here on failure and in `deinit` otherwise).
    pub fn pushShellOut(self: *Model, cmd: []u8, text: []u8, ms: u64) void {
        self.lock();
        defer self.unlock();
        self.shell_out.append(self.allocator, .{ .cmd = cmd, .text = text, .ms = ms }) catch {
            self.allocator.free(cmd);
            self.allocator.free(text);
            return;
        };
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    pub fn pushInfoOwned(self: *Model, text: []const u8) void {
        self.enqueueOwned(.info, text);
    }

    /// A line of history, formatted, and the OWNERSHIP is this function's
    /// problem. Use it instead of `pushInfoOwned(allocPrint(...) catch "…")`.
    ///
    /// That pattern is the "Invalid free" of this repo, and it is a landmine
    /// with a very long fuse: `allocPrint` returns heap memory, so on the happy
    /// path the literal fallback is never used, and when the allocator IS out of
    /// memory `pushInfoOwned` stores a pointer to `.rodata` and `Model.deinit`
    /// frees it -> "Invalid free" while the app is dying of something else.
    /// Thirteen call sites had it. The two failures cancel out into "zode
    /// crashed and I do not know why", which is the worst possible outcome.
    ///
    /// The ownership has to live in the SIGNATURE and not in a comment (the same
    /// rule as `Palette.setItemsOwned`): here the `[]u8` is created and consumed
    /// inside, so there is no way to get it wrong.
    pub fn pushInfoFmt(self: *Model, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.allocator, fmt, args) catch {
            // `pushInfo` COPIES, and a dupe that fails just returns: a literal
            // is safe here, which is the whole difference.
            self.pushInfo(fmt);
            return;
        };
        self.pushInfoOwned(text);
    }

    fn enqueueOwned(self: *Model, kind: md.Kind, text: []const u8) void {
        if (self.chrome_capture and kind == .info) {
            self.chrome_lines.append(self.allocator, text) catch self.allocator.free(text);
            return;
        }
        self.lock();
        defer self.unlock();
        self.pending.append(self.allocator, .{ .kind = kind, .text = text }) catch {
            self.allocator.free(text);
        };
        self.dirty = true;
    }

    /// Opens an assistant streaming paragraph.
    pub fn streamStart(self: *Model) void {
        self.lock();
        defer self.unlock();
        self.streaming = true;
        self.busy = true;
        self.cancelled = false;
        self.busy_started_ns = if (self.io_ready)
            std.Io.Timestamp.now(self.io, .real).nanoseconds
        else
            0;
        self.stream_buf.clearRetainingCapacity();
        self.ttft_pending = true;
        self.ttft_ms = 0;
        self.tip30_shown = false;
        self.tip30m_shown = false;
        self.dirty = true;
    }

    /// Opens the live paragraph of an agent-loop ITERATION (the one that comes
    /// after a tool) WITHOUT resetting the turn clock.
    ///
    /// With `streamStart` the strip's clock went back to zero on every
    /// iteration and the user saw time jump backwards just as the tool
    /// finished: the "the clock is running" feedback is what tells you
    /// something is hung, and a clock that resets is useless for that.
    pub fn streamStartIteration(self: *Model) void {
        self.lock();
        defer self.unlock();
        self.streaming = true;
        self.busy = true;
        self.stream_buf.clearRetainingCapacity();
        // TTFT is measured per ITERATION: the first one is the interesting one,
        // the following ones already come warm (the prefix is cached) and
        // there is no `streamStart` to reset them anyway.
        self.ttft_pending = true;
        self.dirty = true;
    }

    /// Assistant text delta (thread-safe). Grows without an artificial byte
    // cap: output renders indefinitely until the allocator itself refuses
    // (real OOM). Allocation failure sets stream_truncated so streamEnd can
    // emit a truncation marker.
    pub fn streamDelta(self: *Model, text: []const u8) void {
        self.lock();
        defer self.unlock();
        // The FIRST delta closes the TTFT: the clock we had was the whole
        // turn's, and with a 20 s stream that says nothing about how long it
        // took to start.
        if (self.ttft_pending and self.stream_buf.items.len == 0 and text.len > 0) {
            self.ttft_pending = false;
            self.ttft_ms = self.busyMillis();
        }
        // Grow without an artificial cap. A real OOM sets stream_truncated and
        // drops further chunks; nothing is silently truncated by a fixed budget.
        if (self.stream_truncated) {
            // Already hit an allocation limit: drop all further chunks.
        } else if (self.stream_buf.appendSlice(self.allocator, text)) |_| {
            // appended successfully
        } else |err| {
            if (err == error.OutOfMemory) self.stream_truncated = true;
        }
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// Throws away the in-flight streamed text without fixing it into the
    /// history. This is the retry path: the attempt failed, its half-answer
    /// must leave neither the screen nor (via the caller's buffer discard)
    /// the wire. The turn stays busy/streaming — a retry is coming — but
    /// TTFT re-arms, because the retry's first token is a new attempt's.
    pub fn discardStream(self: *Model) void {
        self.lock();
        defer self.unlock();
        self.stream_buf.clearRetainingCapacity();
        self.stream_truncated = false;
        self.ttft_pending = true;
        self.ttft_ms = 0;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// Closes the streaming and fixes the paragraph into the history.
    pub fn streamEnd(self: *Model) void {
        self.lock();
        defer self.unlock();
        // The assistant paragraph goes into `pending`, NOT into `paras`.
        //
        // `pending` is FIFO and is drained into `paras` by the DRAW, so
        // enqueueing here gives the SAME ordering the old code fought for: the
        // assistant text lands after the `⏺ tool` / `⎿ result` lines that were
        // already queued, instead of on top of them. (Doing it with an explicit
        // `drainPendingLocked()` first used to be the way to get that order, and
        // it is what this replaces.)
        //
        // AND, more importantly: `streamEnd` runs on the WORKER thread. Appending
        // to `paras` from there reallocates `paras.items` while the UI thread is
        // in the draw reading `paras[i].text` WITHOUT the lock — the old buffer
        // gets freed under its feet. That was a hard crash (SIGSEGV inside
        // `mem.count` on a freed paragraph), reproducible with any prompt that
        // ran a tool. Enqueueing keeps `paras` owned by the UI thread alone.
        //
        // `or stream_buf.len > 0`: if nobody opened a paragraph (an iteration
        // that never got a `streamStart`) the text is NOT lost. Before, the `if
        // (streaming)` discarded it silently and the final answer of a turn
        // with tools never appeared.
        //
        // And ONLY if there IS text. A turn that dies with an error (403, 5xx
        // after 3 retries) opened the live paragraph and closed it empty, leaving
        // a "◆" alone in the history: noise that looks like content. With no
        // text there is nothing to keep, and the `busy = false` below still does
        // its job.
        const has_text = !std.mem.eql(u8, std.mem.trim(u8, self.stream_buf.items, " \t\n\r"), "");
        if (has_text and (self.streaming or self.stream_buf.items.len > 0)) {
            const text = self.allocator.dupe(u8, self.stream_buf.items) catch {
                self.stream_truncated = false;
                return;
            };
            self.pending.append(self.allocator, .{ .kind = .assistant, .text = text }) catch {
                self.allocator.free(text);
            };
            self.stream_buf.clearRetainingCapacity();
            self.stream_truncated = false;
        }
        // `streaming` goes down HERE, unconditionally, and not inside the `if`.
        //
        // It was inside, which meant that any turn that ended with an EMPTY
        // stream buffer left the model "streaming" forever. `workingLocked()`
        // counts it, so the activity strip kept reporting a live turn forever:
        // a clock that never stops, a spinner that never stops, and a status bar
        // that says the app is busy long after the turn is over.
        //
        // The empty-buffer paths are not exotic: every turn error before the
        // first token (401, 403, 429 given up, 5xx after 3 retries), ESC, and
        // "no model to talk to" all land here with nothing streamed.
        //
        // The test that covers this (`streamEnd` with no text) asserted `!busy`
        // and the paragraph count, but never `!streaming`, which is exactly why
        // it went unnoticed.
        self.streaming = false;
        self.busy = false;
        // `dirty` is MANDATORY here: a paragraph has just been enqueued, and
        // without `dirty` draw is not requested until a key arrives. The window
        // between this `streamEnd` and the next `pushToolStart` (with a session
        // write(2) and a DEFLATE-9 in between) was exactly where the tick chain
        // failed to rearm and the screen died.
        self.dirty = true;
    }


    // ── tool calls in the timeline ─────────────────────────
    /// Header of a tool in progress: "⏺ Read(src/tui.zig)".
    /// Header of a tool: `⏺ write(hola.js)`.
    ///
    /// The name is marked with `*…*` so the parser paints it in the tool's
    /// bright color and the argument in the dim one. Without the mark, `write`
    /// and `hola.js` came out the same cyan and were indistinguishable.
    pub fn pushToolStart(self: *Model, tool: []const u8, arg: []const u8) void {
        // Timeline presentation: collapse control whitespace and cap very long
        // arguments so one tool line stays readable. The full argument is still
        // kept in `tool_run` state for live status/details.
        var arg_buf: [160]u8 = undefined;
        const display_arg = if (arg.len == 0)
            ""
        else blk: {
            const max_display: usize = 120;
            const limit = @min(arg.len, max_display);
            var n: usize = 0;
            var i: usize = 0;
            while (i < limit and n < arg_buf.len) : (i += 1) {
                const c = arg[i];
                arg_buf[n] = switch (c) {
                    '\n', '\r', '\t' => ' ',
                    else => if (c < 0x20) ' ' else c,
                };
                n += 1;
            }
            if (arg.len > max_display) {
                // Avoid cutting inside a UTF-8 continuation byte.
                while (n > 0 and (arg_buf[n - 1] & 0xc0) == 0x80) n -= 1;
                if (n > 0 and arg_buf[n - 1] >= 0x80 and (arg_buf[n - 1] & 0xc0) != 0xc0) n -= 1;
                if (n + 3 <= arg_buf.len) {
                    @memcpy(arg_buf[n..][0..3], "...");
                    n += 3;
                }
            }
            break :blk arg_buf[0..n];
        };

        const line = if (display_arg.len == 0)
            std.fmt.allocPrint(self.allocator, "*{s}*", .{tool}) catch return
        else
            std.fmt.allocPrint(self.allocator, "*{s}*({s})", .{ tool, display_arg }) catch return;
        defer self.allocator.free(line);
        self.pushKindTool(.tool_run, line, self.quiet_output and !self.tool_lines_visible, tool);

        // Registers the tool in progress for the "running" line. Own copies:
        // `arg` comes from a worker arena that is freed at the end of the turn.
        const name_copy = self.allocator.dupe(u8, tool) catch return;
        const arg_copy = self.allocator.dupe(u8, arg) catch {
            self.allocator.free(name_copy);
            return;
        };
        self.lock();
        defer self.unlock();
        if (self.tool_run) |tr| tr.deinit(self.allocator);
        self.tool_run = .{
            .name = name_copy,
            .arg = arg_copy,
            .started_ns = if (self.io_ready) std.Io.Timestamp.now(self.io, .real).nanoseconds else 0,
        };
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// Language of the running tool's result, copied into `buf`, or null when
    /// the tool has none (a bash command is not a file). Read under the lock:
    /// the argument it is derived from is freed by `toolRunEnd`.
    pub fn toolRunLang(self: *Model, buf: []u8) ?[]const u8 {
        self.lock();
        defer self.unlock();
        const tr = self.tool_run orelse return null;
        if (!isFileTool(tr.name)) return null;
        const lang = langFromPath(toolPath(tr.arg));
        if (lang.len == 0 or lang.len > buf.len) return null;
        for (lang, 0..) |c, i| buf[i] = std.ascii.toLower(c);
        return buf[0..lang.len];
    }

    /// The tools whose result is FILE content (and therefore has a language).
    fn isFileTool(name: []const u8) bool {
        const file_tools = [_][]const u8{ "read", "write", "edit", "notebook_edit" };
        for (file_tools) |t| {
            if (std.ascii.eqlIgnoreCase(name, t)) return true;
        }
        return false;
    }

    /// The path at the start of a tool argument: up to a space, a tab or a
    /// comma, and without a `:range` suffix (`a.zig:10-20`).
    fn toolPath(arg: []const u8) []const u8 {
        const end = std.mem.indexOfAny(u8, arg, " \t,") orelse arg.len;
        const tok = arg[0..end];
        if (std.mem.indexOfScalar(u8, tok, ':')) |c| {
            if (c + 1 < tok.len and std.ascii.isDigit(tok[c + 1])) return tok[0..c];
        }
        return tok;
    }

    /// Closes the "running" line (`pushToolDone` sets it).
    pub fn toolRunEnd(self: *Model) void {
        self.lock();
        defer self.unlock();
        if (self.tool_run) |tr| {
            tr.deinit(self.allocator);
            self.tool_run = null;
            // The clock line disappears: that is a change that has to be
            // painted.
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
        }
    }

    /// Time until the first token of the last stream (0 if none arrived).
    pub fn ttftMillis(self: *const Model) u64 {
        var m2 = @constCast(self);
        m2.lock();
        defer m2.unlock();
        return m2.ttft_ms;
    }

    /// Has the stream in progress still not received its first token?
    pub fn ttftPending(self: *const Model) bool {
        var m2 = @constCast(self);
        m2.lock();
        defer m2.unlock();
        return m2.ttft_pending;
    }

    /// Name of the tool in progress, or null. The caller owns the result: it is a
    /// COPY, because the name lives in the Model and `toolRunEnd` frees it from
    /// the worker thread the moment the tool is done.
    ///
    /// It used to return `tr.name` with the lock already released, which hands
    /// out a pointer that can be freed before the draw reads it. Same ownership
    /// violation as the live paragraph copy, on the hot path of every tool.
    pub fn toolRunName(self: *Model, out: []u8) ?[]const u8 {
        self.lock();
        defer self.unlock();
        const tr = self.tool_run orelse return null;
        const n = @min(tr.name.len, out.len);
        @memcpy(out[0..n], tr.name[0..n]);
        return out[0..n];
    }

    /// Milliseconds the tool in progress has been running (0 if there is none).
    ///
    /// TAKES THE LOCK, and that is the whole point. This used to call
    /// `toolRunMillisLocked` directly while holding nothing — which is what the
    /// `_Locked` suffix is supposed to mean the opposite of. The UI thread read
    /// `self.tool_run` while the worker thread could be inside `toolRunEnd`,
    /// which frees it: a use-after-free of the `ToolRun` the moment a 3ms
    /// `read` finishes.
    ///
    /// It also made the CLOCK read 0. `drawActivityStrip` asks for the name
    /// (locked) and then for the time (unlocked); between the two a fast tool
    /// could finish and free the whole thing, so the row painted a stale or
    /// zero elapsed time — the reported symptom of a timer that does not move.
    pub fn toolRunMillis(self: *Model) u64 {
        self.lock();
        defer self.unlock();
        return self.toolRunMillisLocked();
    }

    /// Same, but for when the caller ALREADY holds the lock.
    pub fn toolRunMillisLocked(self: *const Model) u64 {
        const tr = self.tool_run orelse return 0;
        if (!self.io_ready or tr.started_ns == 0) return 0;
        const now = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        if (now <= tr.started_ns) return 0;
        return @intCast(@divTrunc(now - tr.started_ns, std.time.ns_per_ms));
    }

    /// Inline preview for a bash result: first stdout lines (≤3) plus the
    /// first stderr lines (≤2, prefixed), each clipped to one visual row.
    /// Null when the result carries no output section to preview.
    fn bashPreviewText(result: []const u8, gpa: std.mem.Allocator) ?[]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var section: enum { none, stdout, stderr } = .none;
        var shown_out: usize = 0;
        var shown_err: usize = 0;
        var lines = std.mem.splitScalar(u8, result, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, " \t\r");
            if (std.mem.eql(u8, line, "--- stdout ---")) {
                section = .stdout;
                continue;
            }
            if (std.mem.eql(u8, line, "--- stderr ---")) {
                section = .stderr;
                continue;
            }
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "exit=")) continue;
            const take: ?usize = switch (section) {
                .stdout => if (shown_out < 3) blk: {
                    shown_out += 1;
                    break :blk shown_out;
                } else null,
                .stderr => if (shown_err < 2) blk: {
                    shown_err += 1;
                    break :blk shown_err;
                } else null,
                .none => null,
            };
            _ = take orelse continue;
            var clipped: []const u8 = line;
            if (clipped.len > 160) {
                clipped = clipped[0..160];
                while (clipped.len > 0 and !std.unicode.utf8ValidateSlice(clipped)) {
                    clipped = clipped[0 .. clipped.len - 1];
                }
            }
            if (out.items.len > 0) out.append(gpa, '\n') catch return null;
            if (section == .stderr) out.appendSlice(gpa, "stderr: ") catch return null;
            out.appendSlice(gpa, clipped) catch return null;
        }
        if (out.items.len == 0) {
            out.deinit(gpa);
            return null;
        }
        return out.toOwnedSlice(gpa) catch null;
    }

    /// A tool result: "│  Read 1006 lines · 3ms · ^R". Stores the
    /// full result so Ctrl+R can expand it to the full transcript. When the
    /// full result equals the summary there is nothing to expand and no hint
    /// is painted.
    pub fn pushToolDone(
        self: *Model,
        tool: []const u8,
        summary: []const u8,
        ms: u64,
        result: []const u8,
        ok: ?bool,
    ) void {
        var line_buf: [256]u8 = undefined;
        var head_buf: [180]u8 = undefined;
        const raw_head: []const u8 = if (summary.len > 0) summary else tool;
        // Keep the timeline result on one readable line; full details remain in
        // the expandable result.
        const head = blk: {
            const max_head: usize = 140;
            const limit = @min(raw_head.len, max_head);
            var n: usize = 0;
            var i: usize = 0;
            while (i < limit and n < head_buf.len) : (i += 1) {
                const c = raw_head[i];
                head_buf[n] = switch (c) {
                    '\n', '\r', '\t' => ' ',
                    else => if (c < 0x20) ' ' else c,
                };
                n += 1;
            }
            if (raw_head.len > max_head) {
                while (n > 0 and (head_buf[n - 1] & 0xc0) == 0x80) n -= 1;
                if (n > 0 and head_buf[n - 1] >= 0x80 and (head_buf[n - 1] & 0xc0) != 0xc0) n -= 1;
                if (n + 3 <= head_buf.len) {
                    @memcpy(head_buf[n..][0..3], "...");
                    n += 3;
                }
            }
            break :blk head_buf[0..n];
        };
        // The ✗ marker is presentation only; the verdict comes from the tool
        // result (`ok`), never from sniffing the rendered summary. `null` is
        // the legacy fallback for callers that have no structured verdict.
        var failed_result = false;
        // The verdict comes from the tool result (`ok`), never from sniffing
        // the rendered summary. `null` is the legacy fallback for callers with
        // no structured verdict; the keyword check below is only for those.
        {
            const s = std.mem.trimStart(u8, head, " \t");
            if (s.len > 0 and ok != true) {
                failed_result = ok == false;
                if (!failed_result and
                    !std.mem.startsWith(u8, s, "\xe2\x9c\x97") and
                    !std.mem.startsWith(u8, s, "!"))
                {
                    const prefixes = [_][]const u8{ "error", "denied", "refused", "failed", "panic", "aborted", "killed" };
                    for (prefixes) |pfx| {
                        if (s.len >= pfx.len and std.ascii.eqlIgnoreCase(s[0..pfx.len], pfx)) {
                            const boundary = if (s.len == pfx.len)
                                true
                            else blk_b: {
                                const c = s[pfx.len];
                                break :blk_b (c == ':' or c == ' ' or c == ',' or c == '!' or c == '.');
                            };
                            if (boundary) {
                                failed_result = true;
                                break;
                            }
                        }
                    }
                }
            }
        }
        // The ✗ comes from the `.error_msg` prefix below, not from the text:
        // one marker, painted with the error role, never two.
        const display_head: []const u8 = head;
        // Marked summary and dim time: you read "what happened" and then "how
        // long it took" without them mixing. When the full result differs from
        // the summary, append a Ctrl+R hint so the user knows the tool result
        // is condensed and can be expanded to the full transcript.
        const can_expand = result.len > 0 and !std.mem.eql(u8, result, summary);
        var dur_buf: [24]u8 = undefined;
        const dur = duration.format(&dur_buf, ms);
        const line = if (can_expand)
            std.mem.print(&line_buf, "*{s}* · {s} · ^R^", .{ display_head, dur }) catch display_head
        else
            std.mem.print(&line_buf, "*{s}* · {s}", .{ display_head, dur }) catch display_head;

        // Bash preview: the folded result shows the first lines of output
        // inline (stdout up to 3, stderr up to 2 prefixed) instead of
        // hiding everything behind ^R. The full text stays one ^R away.
        var preview_owned: ?[]u8 = null;
        var folded: []const u8 = line;
        if (can_expand and std.mem.eql(u8, tool, "bash")) {
            if (bashPreviewText(result, self.allocator)) |prev| {
                defer self.allocator.free(prev);
                if (std.fmt.allocPrint(self.allocator, "{s}\n{s}", .{ line, prev })) |combined| {
                    preview_owned = combined;
                    folded = combined;
                } else |_| {}
            }
        }
        defer if (preview_owned) |p| self.allocator.free(p);

        // Three copies: the paragraph's (pending), the summary and the full
        // result (for Ctrl+R). All gpa-owned.
        const copy = self.allocator.dupe(u8, folded) catch return;
        const full = self.allocator.dupe(u8, result) catch {
            self.allocator.free(copy);
            return;
        };
        const sum = self.allocator.dupe(u8, folded) catch {
            self.allocator.free(copy);
            self.allocator.free(full);
            return;
        };
        // The language comes FROM the running tool (its argument), so it is
        // read before the run is ended; the getter makes its own copy.
        var lang_buf: [16]u8 = undefined;
        const code_lang: []const u8 = self.toolRunLang(&lang_buf) orelse "";
        // Before the lock: `toolRunEnd` takes it on its own and `std.atomic.Mutex`
        // is not reentrant (deadlocking on it inside = the app hangs).
        self.toolRunEnd();
        self.lock();
        defer self.unlock();
        if (self.last_tool) |*lt| lt.deinit(self.allocator);
        const result_kind: md.Kind = if (failed_result) .error_msg else .tool_res;
        const tool_copy = self.allocator.dupe(u8, tool) catch "";
        self.pending.append(self.allocator, .{
            .kind = result_kind,
            .text = copy,
            // A failure is never execution noise: it stays visible even in
            // clean mode, where successful tool lines are folded away.
            .quiet_hidden = if (failed_result) false else (self.quiet_output and !self.tool_lines_visible),
            .tool = tool_copy,
        }) catch {
            if (tool_copy.len > 0) self.allocator.free(tool_copy);
            self.allocator.free(copy);
            self.allocator.free(full);
            self.allocator.free(sum);
            return;
        };
        // `dirty` is not decoration: it is what keeps the tick chain alive. A
        // state change WITHOUT `dirty` leaves a window where no redraw is
        // requested and the screen goes dead (see `armTick`).
        self.dirty = true;
        // The paragraph index is fixed on drain; `pending` is not in `paras` yet.
        const para_idx = self.paras.items.len + self.pending.items.len - 1;
        var last = ToolMemo{
            .para_idx = para_idx,
            .result = full,
            .summary = sum,
            .expanded = false,
        };
        last.setLang(code_lang);
        self.last_tool = last;
        // Independent copy for the per-call registry: `last_tool` owns the
        // strings above and is overwritten on the next tool. Cap the registry
        // so a long session does not keep every result's full text alive.
        var empty: [0]u8 = .{};
        const full_copy = self.allocator.dupe(u8, full) catch empty[0..];
        const sum_copy = self.allocator.dupe(u8, sum) catch empty[0..];
        var memo = ToolMemo{
            .para_idx = para_idx,
            .result = full_copy,
            .summary = sum_copy,
        };
        memo.setLang(code_lang);
        if (self.tool_memos.items.len >= max_tool_memos) {
            var old = self.tool_memos.orderedRemove(0);
            old.deinit(self.allocator);
        }
        self.tool_memos.append(self.allocator, memo) catch memo.deinit(self.allocator);
    }

    /// A diff: ONE paragraph with the lines joined by `\n`.
    ///
    /// Before it was one paragraph PER LINE. With ≥129 lines that blew past
    /// the segment cache cap and hung the app instantly (the layout loop bug):
    /// a single `write` of a 129-line file, total freeze. And on top of that
    /// each line was a paragraph, so besides hanging it came out "very spaced
    /// out" (a blank row between each diff line).
    ///
    /// `md.parse` splits on `\n` just like on paragraphs, so the render does
    /// not change: they are still N rows, but N-1 fewer blank rows.
    ///
    /// Returns how many lines were added and how many removed (they were
    /// already counted and thrown away); the caller can show it in the
    /// summary.
    pub fn pushDiff(self: *Model, before: []const u8, after: []const u8) DiffCounts {
        return self.pushDiffLang(before, after, "", "");
    }

    /// Like `pushDiffLang` but also emits a compact file-change card using the
    /// file path and real diff statistics. The card is shown before the diff so
    /// the change is scannable.
    ///
    /// Net diff is honest: on the first edit of a path in the current turn, the
    /// operation's `before` is stored as a bounded baseline. Subsequent edits of
    /// the same path compute and display the real net diff from that baseline to
    /// the new `after` content. If baseline storage is unavailable (caps or
    /// allocation failure), this falls back to the real operation diff without
    /// inventing net stats.
    pub fn pushFileDiff(self: *Model, before: []const u8, after: []const u8, path: []const u8) DiffCounts {
        return self.pushFileDiffOp(before, after, path, .modified);
    }

    /// Returns the last changed file path, if any (structured state, not parsed UI).
    pub fn lastChangedFile(self: *const Model) ?[]const u8 {
        if (self.last_changed_file_len == 0) return null;
        return self.last_changed_file[0..self.last_changed_file_len];
    }

    /// Focused file-intelligence entry (runtime state), or the most recent one.
    pub fn focusedFileIntel(self: *const Model) ?*const FileIntelEntry {
        if (self.file_intel_len == 0) return null;
        const idx = self.file_focus orelse (self.file_intel_len - 1);
        if (idx >= self.file_intel_len) return &self.file_intel[self.file_intel_len - 1];
        return &self.file_intel[idx];
    }

    pub fn focusedFilePath(self: *const Model) ?[]const u8 {
        const e = self.focusedFileIntel() orelse return self.lastChangedFile();
        const p = e.pathOf();
        return if (p.len > 0) p else self.lastChangedFile();
    }

    pub fn clearFileIntel(self: *Model) void {
        self.file_intel_len = 0;
        self.file_focus = null;
    }

    pub fn recordFileIntel(
        self: *Model,
        path: []const u8,
        diff_para: ?usize,
        added: usize,
        removed: usize,
        is_net: bool,
        op: filechange.Operation,
    ) void {
        if (path.len == 0 or path.len > filesview.path_max) return;
        // ONE card per path. A second write to the same file must not add a
        // card: the board footer would sum the intermediate and the net stats
        // twice and report a file count the turn never had. Only a net diff
        // (real turn baseline -> current content) may replace an existing
        // card's stats; an operation-level diff never displaces an honest one.
        var idx: usize = self.file_intel_len;
        var i: usize = 0;
        while (i < self.file_intel_len) : (i += 1) {
            if (std.mem.eql(u8, self.file_intel[i].pathOf(), path)) {
                idx = i;
                break;
            }
        }
        const updating = idx < self.file_intel_len;
        if (updating and !is_net) return;
        if (!updating and self.file_intel_len >= max_file_intel) {
            // Keep the newest entries: drop the oldest so navigation stays useful.
            const keep = max_file_intel - 1;
            std.mem.copyForwards(FileIntelEntry, self.file_intel[0..keep], self.file_intel[1..self.file_intel_len]);
            self.file_intel_len = keep;
            if (self.file_focus) |f| {
                self.file_focus = if (f == 0) 0 else f - 1;
            }
            idx = keep;
        }
        // Keep the first jump target and the first special operation (a file
        // created this turn is still "created" when a later net edit lands).
        const existing_diff: ?usize = if (updating) self.file_intel[idx].diff_para else null;
        const existing_op: filechange.Operation = if (updating) self.file_intel[idx].op else op;
        var e = &self.file_intel[idx];
        @memcpy(e.path[0..path.len], path);
        e.path_len = @intCast(path.len);
        e.diff_para = diff_para orelse existing_diff;
        e.added = @intCast(@min(added, std.math.maxInt(u32)));
        e.removed = @intCast(@min(removed, std.math.maxInt(u32)));
        e.is_net = is_net;
        e.op = switch (op) {
            .created, .deleted, .renamed, .restored => op,
            else => existing_op,
        };
        self.file_intel_len = if (updating) self.file_intel_len else idx + 1;
        // Focus follows the latest change by default (matches "last changed").
        self.file_focus = idx;
    }

    fn fileIntelLabel(self: *const Model, path: []const u8) struct { has: bool, label: []const u8 } {
        _ = self;
        const chip = lang_icons.forPath(path, false);
        const base = filechange.pathParts(path).base;
        const has = chip.label.len > 0 and !std.mem.eql(u8, chip.label, base);
        return .{ .has = has, .label = chip.label };
    }

    fn fileIntelOpWord(e: *const FileIntelEntry) []const u8 {
        // A created/deleted file stays created/deleted even when the card is
        // a net card: "net" describes modified files, not the operation.
        return switch (e.op) {
            .created => "created",
            .deleted => "deleted",
            .renamed => "renamed",
            .restored => "restored",
            else => if (e.is_net) "net" else "changed",
        };
    }

    fn showFileIntelFocus(self: *Model, idx: usize, jump: bool) bool {
        if (idx >= self.file_intel_len) return false;
        self.file_focus = idx;
        const e = &self.file_intel[idx];
        const path = e.pathOf();
        const n = self.file_intel_len;

        if (path.len > 0 and path.len <= self.last_changed_file.len) {
            @memcpy(self.last_changed_file[0..path.len], path);
            self.last_changed_file_len = @intCast(path.len);
        }

        if (jump) {
            if (e.diff_para) |ti| {
                self.ensureParaHeights();
                self.lock();
                const lt = self.last_tool;
                const needs_expand = if (lt) |t| t.diff_para_idx == ti and !t.diff_expanded else false;
                self.scrollTo(self.heightPrefix(ti));
                self.follow_bottom = false;
                self.anchor_para = ti;
                self.anchor_off = 0;
                self.dirty = true;
                self.redraw_requested.store(true, .seq_cst);
                self.unlock();
                if (needs_expand) {
                    _ = self.toggleLastTool();
                    self.ensureParaHeights();
                    self.scrollTo(self.heightPrefix(ti));
                }
            }
        }

        const info = self.fileIntelLabel(path);
        const op_word = fileIntelOpWord(e);
        var path_buf: [200]u8 = undefined;
        const shown_path = filechange.shortenPathInto(&path_buf, path, 56);
        if (e.added == 0 and e.removed == 0) {
            if (info.has)
                self.pushInfoFmt("  [{d}/{d}] {s} [{s}] {s}  (unchanged)", .{ idx + 1, n, op_word, info.label, shown_path })
            else
                self.pushInfoFmt("  [{d}/{d}] {s} {s}  (unchanged)", .{ idx + 1, n, op_word, shown_path });
        } else {
            if (info.has)
                self.pushInfoFmt("  [{d}/{d}] {s} [{s}] {s}  +{d} -{d}", .{ idx + 1, n, op_word, info.label, shown_path, e.added, e.removed })
            else
                self.pushInfoFmt("  [{d}/{d}] {s} {s}  +{d} -{d}", .{ idx + 1, n, op_word, shown_path, e.added, e.removed });
        }
        return true;
    }

    /// Jump to and report the currently focused file-intelligence entry.
    pub fn showFocusedFileIntel(self: *Model) bool {
        if (self.file_intel_len == 0) return false;
        const idx = self.file_focus orelse (self.file_intel_len - 1);
        return self.showFileIntelFocus(@min(idx, self.file_intel_len - 1), true);
    }

    /// List tracked file-intelligence entries (compact, navigable state).
    pub fn pushFileIntelList(self: *Model) bool {
        const n = self.file_intel_len;
        if (n == 0) {
            self.pushInfo("File: no changed files in this session");
            return false;
        }
        const focus = @min(self.file_focus orelse (n - 1), n - 1);
        self.pushInfoFmt("File changes  ({d})", .{n});
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const e = &self.file_intel[i];
            const path = e.pathOf();
            const marker: []const u8 = if (i == focus) ">" else " ";
            const info = self.fileIntelLabel(path);
            const op_word = fileIntelOpWord(e);
            var path_buf: [200]u8 = undefined;
            const shown_path = filechange.shortenPathInto(&path_buf, path, 52);
            if (e.added == 0 and e.removed == 0) {
                if (info.has)
                    self.pushInfoFmt("{s} [{d}] {s} [{s}] {s}  (unchanged)", .{ marker, i + 1, op_word, info.label, shown_path })
                else
                    self.pushInfoFmt("{s} [{d}] {s} {s}  (unchanged)", .{ marker, i + 1, op_word, shown_path });
            } else {
                if (info.has)
                    self.pushInfoFmt("{s} [{d}] {s} [{s}] {s}  +{d} -{d}", .{ marker, i + 1, op_word, info.label, shown_path, e.added, e.removed })
                else
                    self.pushInfoFmt("{s} [{d}] {s} {s}  +{d} -{d}", .{ marker, i + 1, op_word, shown_path, e.added, e.removed });
            }
        }
        self.pushInfo("  /file next|prev · /file show · /file copy|open");
        return true;
    }

    /// Navigate file-intelligence entries (changed files/diffs) and focus one.
    /// Scrolls to its diff (expanding when it is the tracked collapsed diff),
    /// updates the focused file path for actions, and reports position/stats.
    pub fn navigateFileIntel(self: *Model, delta: i8) bool {
        if (self.file_intel_len == 0) {
            self.pushInfo("File: no changed files in this session");
            return false;
        }
        const cur = self.file_focus orelse (self.file_intel_len - 1);
        const n = self.file_intel_len;
        const next_idx: usize = if (delta > 0)
            if (cur + 1 < n) cur + 1 else 0
        else if (cur == 0) n - 1 else cur - 1;
        return self.showFileIntelFocus(next_idx, true);
    }

    pub fn pushFileDiffOp(
        self: *Model,
        before: []const u8,
        after: []const u8,
        path: []const u8,
        operation: filechange.Operation,
    ) DiffCounts {
        const lang = langFromPath(path);
        if (path.len > 0 and path.len <= self.last_changed_file.len) {
            @memcpy(self.last_changed_file[0..path.len], path);
            self.last_changed_file_len = @intCast(path.len);
        }

        // Under lock: resolve/create baseline for honest net diffs.
        // Copy baseline bytes out before diffing so we never hold the model lock
        // across diff computation or rendering (pushInfoFmt/pushDiffLang lock).
        var baseline_copy: ?[]u8 = null;
        var is_net = false;
        var first_card = false;
        var can_record_net = false;
        self.lock();
        const existing = self.netBaselineFor(path);
        if (existing) |base| {
            baseline_copy = self.allocator.dupe(u8, base) catch null;
            if (baseline_copy != null) {
                is_net = true;
                can_record_net = true;
            }
            // If copy failed, fall back to operation diff and keep prior net stats.
        } else {
            self.noteNetBaseline(path, before);
            if (self.netBaselineFor(path) != null) can_record_net = true;
            // Check if a card was already shown for this path this turn (defensive).
            var seen = false;
            var i: usize = 0;
            while (i < self.turn_file_cards.count()) : (i += 1) {
                if (std.mem.eql(u8, self.turn_file_cards.at(i), path)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                self.turn_file_cards.note(path);
                first_card = true;
            }
        }
        self.unlock();
        defer if (baseline_copy) |b| self.allocator.free(b);

        const diff_from = if (is_net) baseline_copy.? else before;
        const dc = self.peekDiffCounts(diff_from, after);

        // Record honest net stats for grouped summaries when the diff is
        // relative to the turn baseline (or operation==net on first edit).
        if (can_record_net) {
            self.lock();
            self.updateNetBaselineStats(path, dc);
            self.unlock();
        }

        // Card policy: show the first operation card, and show net cards on
        // subsequent edits (honest cumulative state vs original baseline).
        // If net becomes empty, still report it explicitly — but compactly.
        const show_card = first_card or is_net;
        var pre_count: usize = 0;
        self.lock();
        pre_count = self.paras.items.len + self.pending.items.len;
        self.unlock();
        if (show_card) {
            const chip = lang_icons.forPath(path, false);
            const base = filechange.pathParts(path).base;
            const has_label = chip.label.len > 0 and !std.mem.eql(u8, chip.label, base);
            const op_word: []const u8 = switch (operation) {
                .created => "created",
                .deleted => "deleted",
                .renamed => "renamed",
                .restored => "restored",
                else => if (is_net) "net" else "changed",
            };
            var path_buf: [200]u8 = undefined;
            const shown_path = filechange.shortenPathInto(&path_buf, path, 64);
            // The shortened label stays readable; the LINK carries the full
            // path so a click opens exactly the file the agent touched.
            if (is_net and dc.added == 0 and dc.removed == 0) {
                if (has_label)
                    self.pushInfoFmt("  {s} [{s}] [{s}](file:{s})  (unchanged)", .{ op_word, chip.label, shown_path, path })
                else
                    self.pushInfoFmt("  {s} [{s}](file:{s})  (unchanged)", .{ op_word, shown_path, path });
            } else if (is_net or dc.added > 0 or dc.removed > 0) {
                if (has_label)
                    self.pushInfoFmt("  {s} [{s}] [{s}](file:{s})  +{d} -{d}", .{ op_word, chip.label, shown_path, path, dc.added, dc.removed })
                else
                    self.pushInfoFmt("  {s} [{s}](file:{s})  +{d} -{d}", .{ op_word, shown_path, path, dc.added, dc.removed });
            }
        }

        _ = self.pushDiffLang(diff_from, after, lang, path);

        // Record structured file-intelligence entry for focus/navigation/actions.
        if (show_card or dc.added > 0 or dc.removed > 0) {
            const expected_diff = pre_count + @as(usize, if (show_card) 1 else 0);
            var focus_para: ?usize = null;
            self.lock();
            if (self.last_tool) |lt| {
                if (lt.diff_para_idx) |dpi| {
                    if (dpi == expected_diff and lt.diff_path.len > 0 and std.mem.eql(u8, lt.diff_path, path)) {
                        focus_para = dpi;
                    }
                }
            }
            self.unlock();
            if (focus_para == null and show_card) focus_para = pre_count;
            self.recordFileIntel(path, focus_para, dc.added, dc.removed, is_net, operation);
        }
        return dc;
    }

    fn peekDiffCounts(self: *Model, before: []const u8, after: []const u8) DiffCounts {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const diff_lines = md.unifiedDiff(arena, before, after) catch return .{};
        var added: usize = 0;
        var removed: usize = 0;
        for (diff_lines) |l| {
            if (l.len > 0 and l[0] == '+') added += 1;
            if (l.len > 0 and l[0] == '-') removed += 1;
        }
        return .{ .added = added, .removed = removed };
    }

    fn langFromPath(path: []const u8) []const u8 {
        const ext = std.fs.path.extension(path);
        if (ext.len > 1) return ext[1..];
        return std.fs.path.basename(path);
    }

    pub fn pushDiffLang(
        self: *Model,
        before: []const u8,
        after: []const u8,
        lang: []const u8,
        path: []const u8,
    ) DiffCounts {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const diff_lines = md.unifiedDiff(arena, before, after) catch return .{};
        var added: usize = 0;
        var removed: usize = 0;
        for (diff_lines) |l| {
            if (l.len > 0 and l[0] == '+') added += 1;
            if (l.len > 0 and l[0] == '-') removed += 1;
        }
        if (added == 0 and removed == 0) {
            // Either nothing changed, or the file goes over
            // `md.max_diff_lines` and what there is is a notice. In the second
            // case it IS shown: staying quiet would be "I saw nothing" (which
            // is what the model would conclude).
            if (diff_lines.len == 1 and std.mem.startsWith(u8, diff_lines[0], "diff omitted")) {
                const copy = self.allocator.dupe(u8, diff_lines[0]) catch return .{};
                defer self.allocator.free(copy);
                self.pushInfo(copy);
            }
            return .{}; // nothing changed: don't dirty the history
        }

        var joined: std.ArrayList(u8) = .empty;
        // `allocatedSlice` and not `items`: in 0.16 `items` is the LENGTH slice
        // and the capacity is separate, so freeing `items` with a bigger
        // capacity is an `Invalid free` (it blew up in the diff test).
        defer self.allocator.free(joined.allocatedSlice());
        for (diff_lines) |l| {
            if (joined.items.len > 0) joined.append(self.allocator, '\n') catch return .{};
            joined.appendSlice(self.allocator, l) catch return .{};
        }

        // A long diff COLLAPSES into a preview: a `write` of a 500-line file is
        // 500 rows of history, and the timeline is where the user is trying to
        // follow what the agent is doing. Put the summary before the excerpt so
        // the scale and the way to expand it are visible immediately.
        var short: ?[]const u8 = null;
        if (diff_lines.len > diff_preview_lines) {
            var hunks: usize = 0;
            for (diff_lines) |l| {
                if (std.mem.startsWith(u8, l, "@@ -")) hunks += 1;
            }
            var s: std.ArrayList(u8) = .empty;
            if (hunks > 0)
                s.print(arena, "diff preview · +{d} −{d} · {d} hunk{s}\n", .{ added, removed, hunks, if (hunks == 1) "" else "s" }) catch {}
            else
                s.print(arena, "diff preview · +{d} −{d}\n", .{ added, removed }) catch {};
            for (diff_lines[0..diff_preview_lines], 0..) |l, i| {
                if (i > 0 or s.items.len > 0) s.append(arena, '\n') catch break;
                s.appendSlice(arena, l) catch break;
            }
            s.print(
                arena,
                "\n… {d} more lines  ·  Ctrl+R to expand",
                .{diff_lines.len - diff_preview_lines},
            ) catch {};
            if (s.items.len > 0) short = s.items;
        }

        // The WORD-level diff is painted when the paragraph shows the whole
        // diff. A preview is a summary, and a word-level highlight inside a
        // summary is confetti: the reader cannot see the whole change, so
        // which words changed inside those twelve rows is noise.
        self.pushDiffKind(joined.items, short, lang, path, short == null);
        return .{ .added = added, .removed = removed };
    }

    /// Enqueues a diff paragraph WITH its language (`agent.langFromPath` gets
    /// it from the path's extension), collapsing it into `short` when the
    /// caller built one.
    ///
    /// Both slices are BORROWED: everything that outlives this call is copied
    /// here, and the caller frees its own buffers. (The old version took
    /// ownership of `text` in two of its three paths and the caller freed it
    /// anyway — a double free that only ever ran on out-of-memory.)
    ///
    /// The language is not stored as its own string but as the SAME slice
    /// `pushToolStart` already copied from the path: otherwise the paragraph
    /// would point at the worker's arena, which is freed at the end of the
    /// turn.
    fn pushDiffKind(self: *Model, text: []const u8, short: ?[]const u8, lang: []const u8, path: []const u8, word_diff: bool) void {
        const gpa = self.allocator;

        // What the paragraph shows, and what is kept for Ctrl+R. When either
        // copy fails the diff is shown WHOLE instead: a collapsed view nothing
        // can open is worse than a long one.
        var para_src: []const u8 = text;
        var keep_full: []u8 = &.{};
        var keep_short: []u8 = &.{};
        if (short) |s| {
            const f = gpa.dupe(u8, text) catch null;
            const sh = gpa.dupe(u8, s) catch null;
            if (f != null and sh != null) {
                keep_full = f.?;
                keep_short = sh.?;
                para_src = s;
            } else {
                if (f) |x| gpa.free(x);
                if (sh) |x| gpa.free(x);
            }
        }
        const collapsed = keep_short.len > 0;

        const text_copy = gpa.dupe(u8, para_src) catch {
            freeDiffMemoParts(gpa, keep_full, keep_short);
            return;
        };
        const lang_copy = gpa.dupe(u8, lang) catch {
            gpa.free(text_copy);
            freeDiffMemoParts(gpa, keep_full, keep_short);
            self.pushKindEx(.diff, para_src, self.quiet_output);
            return;
        };
        const path_copy: []u8 = if (path.len > 0)
            (gpa.dupe(u8, path) catch gpa.dupe(u8, "") catch @constCast(@as([]const u8, "")))
        else
            (gpa.dupe(u8, "") catch @constCast(@as([]const u8, "")));

        self.lock();
        defer self.unlock();
        self.hunk_nav_para = null;
        self.hunk_nav_idx = null;
        const idx = self.paras.items.len + self.pending.items.len;
        self.pending.append(self.allocator, .{
            .kind = .diff,
            .text = text_copy,
            .lang = lang_copy,
            .word_diff = word_diff,
            .quiet_hidden = self.quiet_output,
        }) catch {
            gpa.free(text_copy);
            gpa.free(lang_copy);
            if (path_copy.len > 0) gpa.free(path_copy);
            freeDiffMemoParts(gpa, keep_full, keep_short);
            return;
        };
        // Track diff for Ctrl+R (collapsed) and hunk navigation (any diff).
        if (self.last_tool) |*lt| {
            // Always keep full text for hunk navigation.
            const nav_full = if (collapsed)
                keep_full
            else
                gpa.dupe(u8, text) catch &.{};
            if (lt.diff_full.len > 0) gpa.free(lt.diff_full);
            if (lt.diff_short.len > 0) gpa.free(lt.diff_short);
            if (lt.diff_path.len > 0) gpa.free(lt.diff_path);
            lt.diff_para_idx = idx;
            lt.diff_full = if (nav_full.len > 0) @constCast(nav_full) else @constCast(@as([]const u8, &.{}));
            lt.diff_short = if (collapsed) keep_short else @constCast(@as([]const u8, &.{}));
            lt.diff_path = @constCast(path_copy);
            lt.diff_expanded = !collapsed;
            if (collapsed) {
                keep_full = &.{}; // ownership moved to lt.diff_full
                keep_short = &.{};
            } else if (nav_full.len > 0) {
                // nav_full is a separate copy for non-collapsed case
            }
            // path_copy ownership moved to lt.diff_path (even if empty, it's &.{}).
        } else if (path_copy.len > 0) {
            gpa.free(path_copy);
        }
        freeDiffMemoParts(gpa, keep_full, keep_short);
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    fn freeDiffMemoParts(gpa: std.mem.Allocator, full: []u8, short: []u8) void {
        if (full.len > 0) gpa.free(full);
        if (short.len > 0) gpa.free(short);
    }

    /// Navigate between diff paragraphs in the timeline (Phase 3 file/diff
    /// navigation foundation). Scrolls to the target diff and reports position.
    /// Presentation-only navigation: history and runtime state are unchanged.
    pub fn navigateDiff(self: *Model, delta: i8) bool {
        self.ensureParaHeights();
        self.lock();
        var count: usize = 0;
        for (self.paras.items) |p| {
            if (p.kind == .diff) count += 1;
        }
        if (count == 0) {
            self.unlock();
            self.pushInfo("Diff nav: no diff blocks in the timeline");
            return false;
        }
        const cur_para = if (self.follow_bottom and self.paras.items.len > 0)
            self.paras.items.len - 1
        else
            @min(self.anchor_para, if (self.paras.items.len == 0) 0 else self.paras.items.len - 1);

        var target: ?usize = null;
        var target_ord: usize = 0;
        if (delta > 0) {
            // Next diff after the current position; wrap to first.
            var ord: usize = 0;
            for (self.paras.items, 0..) |p, i| {
                if (p.kind != .diff) continue;
                ord += 1;
                if (i > cur_para) {
                    target = i;
                    target_ord = ord;
                    break;
                }
            }
            if (target == null) {
                ord = 0;
                for (self.paras.items, 0..) |p, i| {
                    if (p.kind != .diff) continue;
                    ord += 1;
                    target = i;
                    target_ord = ord;
                    break;
                }
            }
        } else {
            // Previous diff before the current position; wrap to last.
            var ord: usize = 0;
            var last: ?struct { i: usize, ord: usize } = null;
            for (self.paras.items, 0..) |p, i| {
                if (p.kind != .diff) continue;
                ord += 1;
                if (i < cur_para) last = .{ .i = i, .ord = ord };
            }
            if (last) |l| {
                target = l.i;
                target_ord = l.ord;
            } else {
                ord = 0;
                for (self.paras.items, 0..) |p, i| {
                    if (p.kind != .diff) continue;
                    ord += 1;
                    target = i;
                    target_ord = ord;
                }
            }
        }

        const ti = target orelse {
            self.unlock();
            return false;
        };
        // Expand collapsed diff if this target is the tracked last diff.
        const lt = self.last_tool;
        const needs_expand = if (lt) |t| t.diff_para_idx == ti and !t.diff_expanded else false;
        self.ensureParaHeights();
        const target_line = self.heightPrefix(ti);
        self.scrollTo(target_line);
        self.follow_bottom = false;
        self.anchor_para = ti;
        self.anchor_off = 0;
        self.anchor = target_line;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
        self.unlock();

        if (needs_expand) {
            _ = self.toggleLastTool();
            // Expanding changes paragraph height; re-scroll to the diff.
            self.ensureParaHeights();
            self.scrollTo(self.heightPrefix(ti));
        }
        self.pushInfoFmt("Diff {d}/{d}  (use /diff next|prev)", .{ target_ord, count });
        return true;
    }

    /// Navigate to next/prev hunk in the last diff (Phase 3). Expands the diff
    /// when collapsed. Scrolls to the diff paragraph and reports hunk position.
    pub fn navigateLastDiffHunk(self: *Model, delta: i8) bool {
        // Expand collapsed diff first (toggleLastTool manages locking).
        {
            self.lock();
            const lt = self.last_tool;
            const needs_expand = if (lt) |t| t.hasDiff() and !t.diff_expanded else false;
            self.unlock();
            if (needs_expand) _ = self.toggleLastTool();
        }

        self.lock();
        const lt = self.last_tool orelse {
            self.unlock();
            self.pushInfo("Hunk nav: no active diff (expand or run a file edit first)");
            return false;
        };
        if (!lt.hasNavigableDiff()) {
            self.unlock();
            self.pushInfo("Hunk nav: no active diff (expand or run a file edit first)");
            return false;
        }
        const para_idx = lt.diff_para_idx.?;
        const full = lt.diff_full;
        // Parse hunks from full diff text.
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var lines_list: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, full, '\n');
        while (it.next()) |line| lines_list.append(arena, line) catch {
            self.unlock();
            self.pushError("Hunk nav: out of memory");
            return false;
        };
        const parsed = diffhunks.parse(arena, lines_list.items) catch {
            self.unlock();
            self.pushError("Hunk nav: could not parse diff hunks");
            return false;
        };
        if (parsed.count() == 0) {
            self.unlock();
            self.pushInfo("Hunk nav: no hunks in diff");
            return false;
        }
        const cur = if (self.hunk_nav_para == para_idx) self.hunk_nav_idx else null;
        const next_idx = if (delta > 0) parsed.next(cur) else parsed.prev(cur);
        const idx = next_idx orelse {
            self.unlock();
            return false;
        };
        const boundary = if (cur) |c| c == idx else false;
        const h = parsed.at(idx).?;
        var path_buf: [filesview.path_max]u8 = undefined;
        var path_len: usize = 0;
        if (self.last_tool) |lt2| {
            if (lt2.diff_path.len > 0) {
                path_len = @min(lt2.diff_path.len, path_buf.len);
                @memcpy(path_buf[0..path_len], lt2.diff_path[0..path_len]);
            }
        }
        self.hunk_nav_para = para_idx;
        self.hunk_nav_idx = idx;
        // Best-effort scroll to the selected hunk header. `header_line` is the
        // 0-based unified-diff line index; rendered rows can differ with
        // wrapping/word-diff layout, so this is approximate and clamped by
        // scroll bounds. Precise layout-aware focus is a follow-up.
        self.ensureParaHeights();
        const para_start = if (para_idx < self.para_heights.items.len) self.heightPrefix(para_idx) else 0;
        const para_h = if (para_idx < self.para_heights.items.len) self.para_heights.items[para_idx] else 0;
        const approx_off: usize = @min(h.header_line, if (para_h > 0) para_h - 1 else h.header_line);
        const target_line = para_start + approx_off;
        self.scrollTo(target_line);
        self.follow_bottom = false;
        self.anchor_para = para_idx;
        self.anchor_off = 0;
        self.anchor = target_line;
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
        self.unlock();

        const path = path_buf[0..path_len];
        if (boundary) {
            if (path.len > 0)
                self.pushInfoFmt("Hunk {d}/{d} (boundary)  {s}  @@ -{d},{d} +{d},{d} @@  (/hunk next|prev)", .{
                    idx + 1, parsed.count(), path, h.old_start, h.old_count, h.new_start, h.new_count,
                })
            else
                self.pushInfoFmt("Hunk {d}/{d} (boundary)  @@ -{d},{d} +{d},{d} @@  (/hunk next|prev)", .{
                    idx + 1, parsed.count(), h.old_start, h.old_count, h.new_start, h.new_count,
                });
        } else {
            if (path.len > 0)
                self.pushInfoFmt("Hunk {d}/{d}  {s}  @@ -{d},{d} +{d},{d} @@  (Alt+] next, Alt+[ prev)", .{
                    idx + 1, parsed.count(), path, h.old_start, h.old_count, h.new_start, h.new_count,
                })
            else
                self.pushInfoFmt("Hunk {d}/{d}  @@ -{d},{d} +{d},{d} @@  (Alt+] next, Alt+[ prev)", .{
                    idx + 1, parsed.count(), h.old_start, h.old_count, h.new_start, h.new_count,
                });
        }
        return true;
    }

    /// Ctrl+R: expands or collapses the last tool's result.
    ///
    /// When the last tool produced a COLLAPSED diff, the diff is what it
    /// toggles: that is the thing that was hidden, and the tool result under a
    /// `write` is a preview of the same file. With no diff (a `read`, a `grep`)
    /// it behaves as it always has.
    pub fn toggleLastTool(self: *Model) bool {
        self.lock();
        var lt = self.last_tool orelse {
            self.unlock();
            return false;
        };
        if (lt.hasDiff()) {
            const ok = toggleParagraph(self, lt.diff_para_idx.?, lt.diff_expanded, lt.diff_full, lt.diff_short, "");
            if (ok) {
                lt.diff_expanded = !lt.diff_expanded;
                self.last_tool = lt;
            }
            self.unlock();
            return ok;
        }
        const idx = lt.para_idx;
        // Inside a collapsed group, Ctrl+R opens the GROUP: the user asked
        // to see the reads, not one line of them.
        if (idx < self.paras.items.len and self.paras.items[idx].group != 0) {
            const ok = self.toggleGroupAt(idx);
            self.unlock();
            return ok;
        }
        const ok = toggleParagraph(self, idx, lt.expanded, lt.result, lt.summary, lt.lang());
        if (ok) {
            lt.expanded = !lt.expanded;
            self.last_tool = lt;
        }
        self.unlock();
        return ok;
    }

    /// 49.8: expand/collapse ANY tool result, not only the last one. The
    /// paragraph text is swapped in place (never re-parsed from rendered text)
    /// and the layout cache is invalidated from this paragraph onward.
    /// Expands or collapses a whole read/search group from any member (or
    /// its header). Expansion is an explicit reveal like Ctrl+R's: members
    /// get a row even where the output mode would fold them.
    pub fn toggleGroupAt(self: *Model, para_idx: usize) bool {
        if (para_idx >= self.paras.items.len) return false;
        const gid = self.paras.items[para_idx].group;
        if (gid == 0) return false;
        const next = !self.paras.items[para_idx].group_expanded;
        for (self.paras.items) |*p| {
            if (p.group == gid and !p.group_header) {
                p.group_expanded = next;
                p.force_visible = next;
            }
        }
        // The header carries the group's state too, so the next click (on
        // any member) flips from the same truth.
        for (self.paras.items) |*p| {
            if (p.group == gid and p.group_header) p.group_expanded = next;
        }
        self.refreshViewHeights();
        return true;
    }

    pub fn toggleToolAt(self: *Model, para_idx: usize) bool {
        if (para_idx < self.paras.items.len and self.paras.items[para_idx].group != 0) {
            return self.toggleGroupAt(para_idx);
        }
        for (self.tool_memos.items) |*memo| {
            if (memo.para_idx != para_idx) continue;
            const ok = toggleParagraph(self, para_idx, memo.expanded, memo.result, memo.summary, memo.lang());
            if (ok) memo.expanded = !memo.expanded;
            return ok;
        }
        return false;
    }

    /// Which paragraph of the transcript is under a visible row. Uses the
    /// measured heights rather than rendered strings, as the TUI rules demand.
    pub fn paraAtVisibleRow(self: *const Model, row: usize) ?usize {
        if (row >= self.hist_rows) return null;
        const abs = self.first_visible + row;
        var sum: usize = 0;
        for (self.para_heights.items, 0..) |h, i| {
            if (abs >= sum and abs < sum + h) return i;
            sum += h;
        }
        return null;
    }

    /// Swaps paragraph `idx` between the two texts (`expanded` says which one
    /// it is showing). Returns false when there is nothing to swap.
    ///
    /// `textLive` runs FIRST: a paragraph outside the scroll window is stored
    /// COMPRESSED (`is_cold`), and overwriting that with raw text while the
    /// flag stays set makes the next rehydrate call `decompressInto` on text
    /// that was never compressed — an assert in debug and a garbage paragraph
    /// in release. Toggling a tool result you scrolled away from is exactly
    /// when this happens.
    fn toggleParagraph(
        self: *Model,
        idx: usize,
        expanded: bool,
        full: []const u8,
        short: []const u8,
        lang: []const u8,
    ) bool {
        if (idx >= self.paras.items.len) return false;
        const want = if (expanded) short else full;
        if (want.len == 0) return false;
        const p = &self.paras.items[idx];

        _ = p.textLive(self.allocator);
        const copy = self.allocator.dupe(u8, want) catch return false;
        self.allocator.free(p.text);
        p.text = copy;
        p.is_cold = false;
        // The language follows the CONTENT: the summary is prose, the full
        // result is code (the block renders as a highlighted code block).
        // `Para.lang` is owned, so it is freed and copied, never borrowed.
        if (p.lang.len > 0) self.allocator.free(p.lang);
        p.lang = if (expanded or lang.len == 0) "" else (self.allocator.dupe(u8, lang) catch "");
        // Explicit expansion is a request to SEE this paragraph. In quiet
        // output it was folded; revealing it here keeps Ctrl+R and /diff
        // working without polluting the default transcript.
        p.quiet_hidden = false;
        p.force_visible = true;
        self.refreshViewHeights();
        // The word-level diff belongs to the WHOLE diff: a preview is a
        // summary and its highlights are noise, so expanding it turns them
        // on and collapsing it turns them off.
        p.word_diff = !expanded;
        // The layout of this and the following paragraphs changes: re-cache.
        if (self.cache_from == null or idx < self.cache_from.?) self.cache_from = idx;
        // The anchor is NOT touched: Ctrl+R used to set `scroll = 0`, which
        // yanked the view to the bottom while you were reading something else.
        return true;
    }


    /// Applies the list the `todo` tool sends and returns what the history has
    /// to say about it (`.same` when the list did not change, which is the
    /// normal case: the model resends the same list).
    ///
    /// The caller owns the summary text: here the plan is only copied into
    /// fixed buffers, which is what can live between frames.
    pub fn applyPlan(self: *Model, items: []const plan_mod.Item, n: u8) plan_mod.Plan.Applied {
        self.lock();
        defer self.unlock();
        const r = self.plan.apply(items, n);
        if (r == .changed or r == .empty) {
            self.dirty = true;
            self.redraw_requested.store(true, .seq_cst);
        }
        return r;
    }

    /// Opens the checkpoint of a turn (`startChat` calls it, once per prompt,
    /// before spawning the worker).
    pub fn beginCheckpoint(self: *Model, label: []const u8) void {
        self.beginCheckpointWithMessages(label, 0);
    }

    /// 50.5: same as `beginCheckpoint`, but records how many messages the
    /// session had before this turn so `/undo` can also rewind the conversation.
    pub fn beginCheckpointWithMessages(self: *Model, label: []const u8, msg_count: usize) void {
        self.lock();
        defer self.unlock();
        self.clearNetBaselinesLocked();
        self.turn_file_cards.clear();
        self.checkpoints.begin(label, msg_count);
    }

    fn clearNetBaselinesLocked(self: *Model) void {
        var i: usize = 0;
        while (i < self.net_baselines_len) : (i += 1) {
            if (self.net_baselines[i].baseline) |b| self.allocator.free(b);
            self.net_baselines[i] = .{};
        }
        self.net_baselines_len = 0;
        self.net_baselines_bytes = 0;
    }

    fn updateNetBaselineStats(self: *Model, path: []const u8, dc: DiffCounts) void {
        var i: usize = 0;
        while (i < self.net_baselines_len) : (i += 1) {
            const nb = &self.net_baselines[i];
            if (std.mem.eql(u8, nb.path[0..nb.path_len], path)) {
                nb.net_added = dc.added;
                nb.net_removed = dc.removed;
                nb.has_stats = true;
                return;
            }
        }
    }


    fn netBaselineFor(self: *Model, path: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (i < self.net_baselines_len) : (i += 1) {
            const nb = &self.net_baselines[i];
            const p = nb.path[0..nb.path_len];
            if (std.mem.eql(u8, p, path)) return nb.baseline;
        }
        return null;
    }

    fn noteNetBaseline(self: *Model, path: []const u8, before: []const u8) void {
        if (path.len == 0 or path.len > filesview.path_max) return;
        if (self.netBaselineFor(path) != null) return;
        if (self.net_baselines_len >= max_net_baselines) return;
        if (before.len > max_net_baseline_file) return;
        if (self.net_baselines_bytes + before.len > max_net_baseline_total) return;
        const copy = self.allocator.dupe(u8, before) catch return;
        var nb = &self.net_baselines[self.net_baselines_len];
        nb.* = .{};
        @memcpy(nb.path[0..path.len], path);
        nb.path_len = @intCast(path.len);
        nb.baseline = copy;
        self.net_baselines_len += 1;
        self.net_baselines_bytes += copy.len;
    }

    /// Appends a compact grouped summary of turn-scoped file changes with honest
    /// net stats (from real baseline->after diffs). Returns false when there is
    /// nothing to report or output could not be produced.
    pub fn appendTurnFileSummary(self: *Model, out: *std.ArrayList(u8), gpa: std.mem.Allocator) bool {
        self.lock();
        defer self.unlock();
        if (self.net_baselines_len == 0) return false;
        var total_added: usize = 0;
        var total_removed: usize = 0;
        var files: usize = 0;
        var i: usize = 0;
        while (i < self.net_baselines_len) : (i += 1) {
            if (!self.net_baselines[i].has_stats) continue;
            files += 1;
            total_added += self.net_baselines[i].net_added;
            total_removed += self.net_baselines[i].net_removed;
        }
        if (files == 0) return false;
        out.appendSlice(gpa, "files (turn net)\n") catch return false;
        i = 0;
        while (i < self.net_baselines_len) : (i += 1) {
            const nb = &self.net_baselines[i];
            if (!nb.has_stats) continue;
            const path = nb.path[0..nb.path_len];
            const chip = lang_icons.forPath(path, false);
            const base = filechange.pathParts(path).base;
            const has_label = chip.label.len > 0 and !std.mem.eql(u8, chip.label, base);
            var path_buf: [200]u8 = undefined;
            const shown_path = filechange.shortenPathInto(&path_buf, path, 64);
            if (nb.net_added == 0 and nb.net_removed == 0) {
                if (has_label)
                    out.print(gpa, "  net [{s}] {s}  (unchanged)\n", .{ chip.label, shown_path }) catch return false
                else
                    out.print(gpa, "  net {s}  (unchanged)\n", .{shown_path}) catch return false;
            } else {
                if (has_label)
                    out.print(gpa, "  net [{s}] {s}  +{d} -{d}\n", .{ chip.label, shown_path, nb.net_added, nb.net_removed }) catch return false
                else
                    out.print(gpa, "  net {s}  +{d} -{d}\n", .{ shown_path, nb.net_added, nb.net_removed }) catch return false;
            }
        }
        out.print(gpa, "  total  {d} file{s}  +{d} -{d}", .{ files, if (files == 1) "" else "s", total_added, total_removed }) catch return false;
        return true;
    }

    pub fn pushTurnFileSummary(self: *Model) void {
        var out: std.ArrayList(u8) = .empty;
        defer self.allocator.free(out.allocatedSlice());
        if (self.appendTurnFileSummary(&out, self.allocator)) {
            self.pushInfoOwned(out.toOwnedSlice(self.allocator) catch return);
            return;
        }
    }

    /// Adds the snapshot of a file to the checkpoint of the turn in progress.
    ///
    /// `existed` is explicit and not deduced from the contents: "the file was
    /// not there" and "the file was empty" are undone differently (delete vs
    /// write empty), and a `catch ""` does not tell the two apart.
    pub fn snapshotFile(
        self: *Model,
        path: []const u8,
        content: []const u8,
        existed: bool,
    ) void {
        self.lock();
        defer self.unlock();
        if (self.checkpoints.isEmpty()) return;
        _ = self.checkpoints.last().?.addFile(self.allocator, path, content, existed);
    }

    /// Takes the checkpoint of the last turn to undo it, and CONSUMES it (it
    /// leaves the stack): otherwise two `/undo` in a row would restore the same
    /// thing twice, and a second `/undo` would have to undo the PREVIOUS turn.
    ///
    /// The memory of the snapshots goes to the CALLER, which has to do
    /// `defer cp.deinit(...)`. That is why the name says `_Owned`: the first
    /// version did `deinit` here and returned a copy whose `data` was already
    /// freed, and `/undo` wrote released memory (a segfault when WRITING the
    /// file, not when reading it, which is why the test caught it in
    /// `expectEqualStrings` and not in the undo itself).
    pub fn takeCheckpointOwned(self: *Model) ?checkpoint.Checkpoint {
        self.lock();
        defer self.unlock();
        const cp = self.checkpoints.last() orelse return null;
        const taken = cp.*;
        // `len = 0` BEFORE shifting: the source slot stops having snapshots to
        // free (or the teardown's `deinit` would free them A SECOND time).
        cp.len = 0;
        cp.bytes = 0;
        // The rest moves down one. With a single element the stack ends empty.
        var i: usize = 0;
        while (i + 1 < self.checkpoints.len) : (i += 1) {
            self.checkpoints.items[i] = self.checkpoints.items[i + 1];
        }
        self.checkpoints.items[self.checkpoints.len - 1].len = 0;
        self.checkpoints.len -= 1;
        return taken;
    }

    /// Is there anything to undo? (so `/undo` does not say "nothing" when there
    /// is)
    pub fn canUndo(self: *Model) bool {
        self.lock();
        defer self.unlock();
        const cp = self.checkpoints.last() orelse return false;
        return cp.len > 0;
    }

    /// Copy of the plan for the draw (under the lock, because the worker writes
    /// it).
    pub fn planCopy(self: *Model) plan_mod.Plan {
        self.lock();
        defer self.unlock();
        return self.plan;
    }

    /// Puts a whole plan back, under the lock.
    ///
    /// It exists for the PATCH form of `todo`: the worker computes the new list on
    /// a copy (`Plan` is a plain value with fixed buffers, so a copy is a memcpy)
    /// and hands it over once it is complete. Doing it in place would mean a
    /// half-applied patch visible to the draw, and the draw runs 60 times a second
    /// on another thread.
    pub fn replacePlan(self: *Model, p: plan_mod.Plan) void {
        self.lock();
        defer self.unlock();
        self.plan = p;
        self.dirty = true;
    }

    pub fn clearPlan(self: *Model) void {
        self.lock();
        defer self.unlock();
        self.plan.clear();
        self.dirty = true;
        self.redraw_requested.store(true, .seq_cst);
    }

    /// Adds a verified fact. Returns true when the store changed (add
    /// dedupes, so a repeated verdict is no event).
    pub fn addFact(self: *Model, kind: facts_mod.Kind, text: []const u8, source: []const u8, source_hash: u64) bool {
        self.lock();
        defer self.unlock();
        return self.facts.add(kind, text, source, source_hash);
    }

    /// Copy of the store for the turn loop (a value with fixed buffers:
    /// a memcpy, like `planCopy`).
    pub fn factsCopy(self: *Model) facts_mod.Store {
        self.lock();
        defer self.unlock();
        return self.facts;
    }

    /// Forgets every fact. Facts belong to the session: a new or resumed
    /// session starts empty, exactly like the read cache and the plan.
    pub fn clearFacts(self: *Model) void {
        self.lock();
        defer self.unlock();
        self.facts.clear();
    }

    /// Drops the facts whose source file changed (see `facts.Store`).
    /// Returns how many were removed.
    pub fn invalidateFactSource(self: *Model, path: []const u8, new_hash: u64) usize {
        self.lock();
        defer self.unlock();
        return self.facts.invalidateSource(path, new_hash);
    }

    /// Drops the project-wide verdicts (check pass/fail): the project
    /// changed under them. Returns how many were removed.
    pub fn invalidateProjectFacts(self: *Model) usize {
        self.lock();
        defer self.unlock();
        return self.facts.invalidateProject();
    }

    /// Moves `pending` to `paras`. Called by draw; `pub` so the tests can check
    /// what got enqueued without setting up an `Io` (draw needs one).
    pub fn drainPending(self: *Model) void {
        // Before the lock: the trim resets through `clearHistory`, which locks.
        self.maybeTrimHistory();
        // Watches queued by a worker enter the UI-owned registry HERE.
        self.drainListen();
        self.lock();
        defer self.unlock();
        self.drainPendingLocked();
    }

    /// Applies `ZODE_TUI_HISTORY_MAX` when the reader is at the bottom (never
    /// move what they are reading). The environment is read once.
    fn maybeTrimHistory(self: *Model) void {
        if (!self.history_cap_resolved) {
            const env = self.environ orelse return;
            self.history_cap_resolved = true;
            self.history_cap = if (env.get("ZODE_TUI_HISTORY_MAX")) |raw| parseHistoryCap(raw) else 0;
        }
        if (self.history_cap == 0 or !self.follow_bottom) return;
        _ = self.trimHistoryBytes(self.history_cap);
    }

    /// Drops the OLDEST paragraphs from the in-memory transcript until it
    /// fits `cap` bytes. The session file keeps everything: this is the
    /// view's memory, not the conversation.
    ///
    /// It resets through `clearHistory` (the one place that knows every
    /// index-bearing structure) after moving the kept tail out, so no stale
    /// paragraph index can survive the shift.
    pub fn trimHistoryBytes(self: *Model, cap: usize) bool {
        if (cap == 0 or self.paras.items.len == 0) return false;
        var total: usize = 0;
        for (self.paras.items) |p| total += p.text.len;
        if (total <= cap) return false;
        var k: usize = 0;
        while (k < self.paras.items.len and total > cap) : (k += 1) {
            total -= self.paras.items[k].text.len;
        }
        // Never trim everything: the newest paragraphs are what is being read.
        if (k >= self.paras.items.len) k = self.paras.items.len - 1;
        if (k == 0) return false;

        var keep: std.ArrayList(Para) = .empty;
        defer keep.deinit(self.allocator);
        keep.appendSlice(self.allocator, self.paras.items[k..]) catch return false;
        // Hand the tail to `keep` BEFORE the reset frees `paras`.
        self.paras.items.len = k;
        self.clearHistory();
        self.paras.appendSlice(self.allocator, keep.items) catch {
            for (keep.items) |p| freePara(self.allocator, p);
            keep.clearRetainingCapacity();
            return false;
        };
        keep.clearRetainingCapacity(); // the texts belong to `paras` now
        self.pushInfoFmt("\u{2026} {d} older entries trimmed from the view (the session file keeps them)", .{k});
        return true;
    }

    /// Takes the finished `!` commands out of the queue and hands them to the
    /// agent, which paints them and puts them in the session.
    ///
    /// On the UI thread on purpose: `pushShellOut` is called from a worker, and
    /// the session's message list and its file handle are one thing with one
    /// owner. `agent.shellOutputArrived` does both the history and the session.
    pub fn drainShellOut(self: *Model) void {
        self.lock();
        var batch = self.shell_out;
        self.shell_out = .empty;
        self.unlock();
        // Moved OUT under the lock: the array itself is now ours, so the worker
        // can go on filling the (new, empty) one while this is being painted.
        if (batch.items.len == 0) return;
        defer batch.deinit(self.allocator);
        for (batch.items) |so| {
            agent.shellOutputArrived(self, so);
            self.allocator.free(so.cmd);
            self.allocator.free(so.text);
        }
    }

    /// Moves `pending` to `paras`. The caller holds the lock.
    ///
    /// THE ONLY PLACE `paras` GROWS, and it runs on the UI thread (from the
    /// draw). That is a hard invariant, not a style preference: the draw then
    /// reads `paras[i].text` WITHOUT the lock (it is the whole history, every
    /// frame), so if the worker could append here, the reallocation would free
    /// the old `items` buffer underneath it. `streamEnd` used to append from the
    /// worker and crashed with SIGSEGV on any turn that ran a tool.
    ///
    /// If you need a new paragraph from the worker: enqueue it in `pending`.
    /// Tools whose consecutive pairs collapse into one group line: reads and
    /// searches, the pairs a long investigation sprays across the transcript.
    /// Structured names only — never matched against rendered text.
    fn isReadGroupTool(name: []const u8) bool {
        // The registry's category, plus the display-capitalized spellings
        // some callers still push ("Read", "Grep"): canonicalize through
        // find's case-sensitive match first, then the lowered comparison.
        if (tools_registry.isSearchOrRead(name)) return true;
        var lower_buf: [32]u8 = undefined;
        if (name.len > lower_buf.len) return false;
        const lower = std.ascii.lowerString(&lower_buf, name);
        return tools_registry.isSearchOrRead(lower);
    }

    /// Forms (or extends) read/search groups over runs of ≥3 consecutive
    /// successful pairs anywhere in the freshly drained history. A run's
    /// first header becomes the group line with the live count; members
    /// fold until expanded. A run already headed by a wave header
    /// (parallel batch) is left alone — it is already one group. Lock held.
    /// Returns true when visibility changed and heights must refresh.
    fn formReadGroupsLocked(self: *Model) bool {
        var changed = false;
        var i: usize = 0;
        while (i + 1 < self.paras.items.len) {
            const head = &self.paras.items[i];
            const res = &self.paras.items[i + 1];
            if (head.kind != .tool_run or res.kind != .tool_res or
                !isReadGroupTool(head.tool) or !isReadGroupTool(res.tool))
            {
                i += 1;
                continue;
            }
            // Measure the whole run starting here.
            var j = i;
            while (j + 1 < self.paras.items.len) {
                const h = &self.paras.items[j];
                const r = &self.paras.items[j + 1];
                if (h.kind != .tool_run or r.kind != .tool_res or
                    !isReadGroupTool(h.tool) or !isReadGroupTool(r.tool)) break;
                j += 2;
            }
            const pairs = (j - i) / 2;
            const wave_headed = i > 0 and self.paras.items[i - 1].kind == .tool_run and self.paras.items[i - 1].tool.len == 0;
            if (pairs >= 3 and !wave_headed) {
                if (self.groupRunLocked(i, j, pairs)) changed = true;
            }
            i = j;
        }
        return changed;
    }

    /// Assigns/extends one group over paras[start..end]; the first header
    /// carries the count. Lock held.
    fn groupRunLocked(self: *Model, start: usize, end: usize, pairs: usize) bool {
        const header = &self.paras.items[start];
        var changed = false;
        var gid = header.group;
        if (gid == 0) {
            gid = self.next_group_id;
            self.next_group_id += 1;
            changed = true;
        }
        for (self.paras.items[start..end]) |*p| {
            if (p.group == 0) {
                p.group = gid;
                p.group_expanded = header.group_expanded;
                changed = true;
            }
        }
        if (!header.group_header) {
            header.group_header = true;
            changed = true;
        }
        var buf: [96]u8 = undefined;
        const label = std.mem.print(&buf, "*{d} reads & searches* · ^R^", .{pairs}) catch return changed;
        if (!std.mem.eql(u8, header.text, label)) {
            const copy = self.allocator.dupe(u8, label) catch return changed;
            _ = header.textLive(self.allocator);
            self.allocator.free(header.text);
            header.text = copy;
            header.is_cold = false;
            changed = true;
        }
        return changed;
    }

    fn drainPendingLocked(self: *Model) void {
        // Re-anchor at the bottom ONLY if something really came in. Before,
        // `scroll = 0` was set every frame, and since `drainPending` is always
        // called, any scroll was wiped on the next frame: PageUp moved NOTHING
        // and it looked like scrolling didn't work.
        const hubo_nuevo = self.pending.items.len > 0;
        const born_ms = if (hubo_nuevo) self.nowMs() else 0;
        var fold_quiet = false;
        for (self.pending.items) |p| {
            if (self.quiet_output and p.quiet_hidden) fold_quiet = true;
            self.paras.append(self.allocator, .{
                .kind = p.kind,
                .reasoning = p.reasoning,
                .reasoning_expanded = self.reasoning_expanded,
                .quiet_hidden = p.quiet_hidden,
                .text = p.text,
                .base = p.base,
                .mood = p.mood,
                .lang = p.lang,
                .tool = p.tool,
                .born_ms = born_ms,
                .word_diff = p.word_diff,
            }) catch {
                self.allocator.free(p.text);
                if (p.lang.len > 0) self.allocator.free(p.lang);
                if (p.tool.len > 0) self.allocator.free(p.tool);
            };
        }
        const grouped = self.formReadGroupsLocked();
        self.pending.clearRetainingCapacity();
        // New paragraphs never consume a row in quiet mode. Without this the
        // draw skips them but the height tree still reserves their lines.
        if (fold_quiet or grouped) self.refreshViewHeights();
        self.dirty = false;
        // NOTHING to do about the scroll here, and that is the point.
        //
        // There used to be a "sticky bottom" line here:
        //   `if (hubo_nuevo and self.scroll == 0) self.scroll = 0;`
        // which assigned 0 to the value the guard had just proven was 0. A
        // literal no-op that had been read as a feature for months.
        //
        // Stickiness is now a property of the data, not of a line of code: the
        // anchor is ABSOLUTE, so appending paragraphs cannot move the view, and
        // `follow_bottom` is what makes new text follow you when you ARE at the
        // bottom. Both fall out of `computeVisible`.

    }

    /// Empties the visible history (Ctrl+L). The cached paragraphs are freed
    /// and the on-disk session is left alone. The plan block goes with the
    /// transcript: a checklist written next to paragraphs that no longer
    /// exist is orphaned noise above the input.
    pub fn clearHistory(self: *Model) void {
        self.clearSegCache();
        for (self.paras.items) |p| freePara(self.allocator, p);
        self.paras.clearRetainingCapacity();
        self.anchor = 0;
        self.anchor_para = 0;
        self.anchor_off = 0;
        self.follow_bottom = true;
        self.clearFileIntel();
        self.last_changed_file_len = 0;
        self.lock();
        defer self.unlock();
        self.plan.clear();
    }

    /// Whether the end of a turn deserves a notification: only when the
    /// window does not have focus (you are not looking) and the user did not
    /// turn it off. Pure so the policy is testable.
    pub fn shouldNotifyTurnDone(focused: bool, disabled: bool) bool {
        return !focused and !disabled;
    }

    /// Says a turn finished, through the terminal's notification channel.
    /// Silent when the window is focused or `ZODE_NOTIFY=off`.
    pub fn notifyTurnDone(self: *Model, ctx: *vxfw.EventContext) void {
        var disabled = false;
        if (self.environ) |env| {
            if (env.get("ZODE_NOTIFY")) |v| {
                disabled = std.ascii.eqlIgnoreCase(v, "off") or
                    std.ascii.eqlIgnoreCase(v, "0") or
                    std.ascii.eqlIgnoreCase(v, "false");
            }
        }
        if (!shouldNotifyTurnDone(self.focused, disabled)) return;
        ctx.sendNotification("zode", "Turn finished") catch {};
    }

    /// The welcome hero is a STARTUP screen. Once the first prompt is sent it
    /// scrolls away, and on a short terminal what is left is a fragment (the
    /// tail of its grid floating above the answer). Drop it whole instead.
    ///
    /// It keeps every non-banner paragraph: the update notice, a resumed
    /// transcript, anything already said. Only the hero goes.
    pub fn dropWelcomeHero(self: *Model) void {
        var has = false;
        for (self.paras.items) |p| {
            if (p.kind == .banner) has = true;
        }
        if (!has) return;
        // Tool memos and the last tool hold PARAGRAPH INDICES: shifting the
        // list under them would make them point at the wrong row. The hero is
        // only ever dropped at the start, where there is no tool yet; if there
        // is, leave it (a stray hero is better than a wrong index).
        if (self.tool_memos.items.len > 0 or self.last_tool != null) return;

        var keep: std.ArrayList(Para) = .empty;
        defer keep.deinit(self.allocator);
        keep.ensureTotalCapacity(self.allocator, self.paras.items.len) catch return;
        for (self.paras.items) |p| {
            if (p.kind == .banner) {
                freePara(self.allocator, p);
                continue;
            }
            keep.appendAssumeCapacity(p);
        }
        self.paras.clearRetainingCapacity();
        // The heights and the render cache index the OLD list.
        self.clearSegCache();
        self.cache_from = null;
        self.anchor = 0;
        self.anchor_para = 0;
        self.anchor_off = 0;
        self.follow_bottom = true;
        for (keep.items) |p| {
            self.paras.append(self.allocator, p) catch freePara(self.allocator, p);
        }
        self.requestRedraw();
    }

    /// The RSS threshold and cooldown of the automatic prune. Pure so the
    /// policy is testable without a process to measure.
    pub const auto_prune_rss_kb: usize = 1024 * 1024; // 1 GiB
    pub const auto_prune_interval_ms: u64 = 60_000;

    pub fn autoPruneDue(rss_kb: usize, since_ms: u64) bool {
        return rss_kb >= auto_prune_rss_kb and since_ms >= auto_prune_interval_ms;
    }

    /// Releases memory that can be REBUILT, without touching the transcript,
    /// the session or the user's draft. `deep` also drops the undo snapshots
    /// and trims the prompt history (both are recoverable: undo history is
    /// not user data, and history is capped by bytes anyway).
    ///
    /// The tick calls it with `deep = false` when RSS crosses the threshold;
    /// `/prune` is the manual door.
    pub fn pruneMemory(self: *Model, deep: bool) struct { segs: usize, undo: usize } {
        const segs = self.seg_cache.items.len;
        self.clearSegCache();
        self.cache_from = null;
        // The live paragraph's lines point into this arena; forget them in
        // the same breath or the next draw would reuse a dangling slice.
        self.live_lines = &.{};
        self.live_hash = 0;
        if (self.live_inited) {
            self.live_lines_arena.deinit();
            self.live_lines_arena = .init(self.allocator);
        }
        var undo: usize = 0;
        if (deep) {
            undo = self.ed.undoDepth();
            self.ed.dropUndo();
            self.ed.trimHistory();
        }
        self.requestRedraw();
        return .{ .segs = segs, .undo = undo };
    }

    /// "There is work pending" snapshot under a single lock (the getters take
    /// the lock, so they cannot be called from inside).
    ///
    /// `streaming` lives here and is not read bare in draw: the worker writes
    /// it from another thread, and a `bool` read unsynchronized on every frame
    /// is a data race (benign, but for free hard to debug).
    pub const Activity = struct {
        busy: bool,
        dirty: bool,
        perm: bool,
        ask: bool,
        picker: bool,
        streaming: bool,
        subagent_total: usize,
        subagent_completed: usize,
        subagent_running: usize,
        tool_total: usize = 0,
        tool_completed: usize = 0,
        tool_running: usize = 0,
        /// Background jobs, as the footer says them: how many run, and the
        /// first one by id (the one the user would poll).
        bg_running: usize = 0,
        bg_first_id: u32 = 0,
        bg_first_started_ns: i128 = 0,
        bg_first_cmd_len: usize = 0,
    };

    pub fn activity(self: *Model) Activity {
        self.lock();
        defer self.unlock();
        return .{
            .busy = self.workingLocked(),
            .dirty = self.dirty,
            .perm = self.perm_active,
            // Read from the ASK lock, not this one: the ask dialog has its own
            // mutex on purpose (the permission one does too) so a parked worker
            // never holds the history lock. Reading `ask_active` here without it
            // would be the unsynchronized read of a bool from another thread.
            .ask = blk: {
                self.askLock();
                defer self.askUnlock();
                break :blk self.ask_active;
            },
            .picker = self.picker_active,
            .streaming = self.streaming,
            .subagent_total = self.task_batch_total,
            .subagent_completed = self.task_batch_completed,
            .subagent_running = self.task_batch_running,
            .tool_total = self.tool_batch_total,
            .tool_completed = self.tool_batch_completed,
            .tool_running = self.tool_batch_running,
            .bg_running = self.bg.runningCount(),
            .bg_first_id = if (self.bg.firstRunningJob()) |j| j.id else 0,
            .bg_first_started_ns = if (self.bg.firstRunningJob()) |j| j.started_ns else 0,
            .bg_first_cmd_len = if (self.bg.firstRunningJob()) |j| j.cmd_len else 0,
        };
    }

    /// Requests a frame within `ms` ms. Idempotent: it does not stack timers.
    /// If the timer fails to register (rare, but can happen under load or in
    /// ReleaseSmall due to vaxis internals), we log and leave `tick_armed`
    /// false so the next event will retry. This prevents the tick chain from
    /// dying silently and leaving the app frozen.
    pub fn armTick(self: *Model, ctx: *vxfw.EventContext) !void {
        if (self.tick_armed) return;
        const ms = self.tickInterval();
        // Set armed AFTER successful registration, so a failure doesn't leave
        // the flag stuck and block future retries.
        self.tick_armed = true;
        ctx.tick(ms, self.widget()) catch |err| {
            // Timer registration failed — reset flag so next event retries.
            // We don't propagate the error because the app must stay responsive.
            self.tick_armed = false;
            if (builtin.single_threaded) {
                // In single-threaded tests, propagate to surface the issue.
                return err;
            }
            // Log to stderr for post-mortem (only in ReleaseSmall this path is hit).
            std.debug.print("zode: tick registration failed: {}\n", .{err});
            // The alt screen hides stderr. A dead tick timer looks like a
            // frozen app, so say it where the user is looking.
            self.pushNotification("Redraw clock failed - press a key to refresh");
        };
    }

    /// Wall clock in MILLISECONDS — the clock the mascot animation runs on.
    ///
    /// `toSeconds() * 1000` used to be here, and it is what made the keyframes
    /// invisible: every beat of `err` (70, 70, 130, 150 ms) and the launch of
    /// `done` (90 ms) rounded to the same instant, so the tracks the module
    /// describes never actually ran. A TUI test has no `Io`, and its clock is
    /// 0, which is frame 0 of whatever state it is painting.
    fn nowMs(self: *Model) u64 {
        if (!self.io_ready) return 0;
        const ns = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        return @intCast(@divTrunc(ns, std.time.ns_per_ms));
    }

    /// Milliseconds until the next frame is worth painting.
    ///
    /// One ceiling, one floor and one exception, and each is a different
    /// requirement:
    ///
    ///  * the CEILING wakes the loop even when nothing is moving, because a
    ///    worker's `requestRedraw` cannot wake it by itself (a tick is the only
    ///    thing that does) — 120 ms at rest, 25 ms while the app is working;
    ///  * the FLOOR is the mascot's own beat: the next paint is scheduled for
    ///    when the current frame ENDS, so a 100 ms blink is not sampled by a
    ///    120 ms metronome and shown for a random 120 ms;
    ///  * the EXCEPTION is a face whose motion layer moves: ~30 fps, the
    ///    fastest a terminal needs, because the lean is whole cells and there
    ///    is nothing between two of them to draw.
    ///
    /// Phase 4 (reduced/no animation): continuous mascot motion ticks are
    /// disabled; the loop keeps worker-wakeup cadence only.
    fn tickInterval(self: *Model) u32 {
        const a = self.activity();
        var cap: u32 = if (a.busy or a.dirty) 25 else 120;
        if (self.no_animation or self.reduced_motion) return cap;
        if (mascot.moves(self.mascot_animator.kind)) cap = 25;
        const left = mascot.frames.remainingMs(
            self.mascot_animator.kind,
            self.mascot_animator.elapsed(self.nowMs()),
        );
        const wait: u32 = @intCast(@min(@as(u64, cap), left));
        return @max(wait, 8);
    }

    /// True when the face on screen is not the face the clock says it should
    /// be: a tick that lands on a new beat (or a new lean) has something to
    /// paint, and one that lands mid-beat does not.
    pub fn mascotMoved(self: *Model) bool {
        if (!self.face_painted) return true;
        if (self.no_animation or self.reduced_motion) return false;
        const p = self.mascot_animator.pose(self.nowMs());
        return p.dx != self.face_painted_dx or !std.mem.eql(u8, p.text, &self.face_painted_text);
    }

    /// Marks that a paint is needed. The worker calls it on EVERY `push*`.
    ///
    /// The tick always rearms itself (see the `.tick` handler), so this is not
    /// essential to avoid dying: it is to avoid waiting for the next tick when
    /// the worker has just enqueued text, which is exactly what makes the TUI
    /// look up to date. An atomic and not a `bool` because one thread writes
    /// it and another reads it without the lock.
    pub fn requestRedraw(self: *Model) void {
        self.redraw_requested.store(true, .seq_cst);
    }

    /// WORKER side: queue a watch instead of touching the registry. Safe from
    /// any thread (the model lock guards the pending list).
    pub fn queueListen(self: *Model, kind: listening.Kind, id: u32, label: []const u8, started_ms: u64) void {
        const copy = self.allocator.dupe(u8, label) catch return;
        self.lock();
        defer self.unlock();
        self.listen_pending.append(self.allocator, .{
            .kind = kind,
            .id = id,
            .label = copy,
            .started_ms = started_ms,
        }) catch self.allocator.free(copy);
    }

    /// UI side: moves the queued watches into the registry. Called at the top
    /// of every draw (see `drainPending`), so a queued watch is on screen in
    /// the next frame.
    pub fn drainListen(self: *Model) void {
        if (self.listen_pending.items.len == 0) return;
        self.lock();
        var batch = self.listen_pending;
        self.listen_pending = .empty;
        self.unlock();
        defer batch.deinit(self.allocator);
        for (batch.items) |w| {
            self.listening.add(self.allocator, w.kind, w.id, w.label, w.started_ms) catch {};
            self.allocator.free(w.label);
        }
    }

    /// Watches on screen plus the ones a worker queued: the number the `listen`
    /// tool reports and the footer shows.
    pub fn listeningTotal(self: *Model) usize {
        self.lock();
        defer self.unlock();
        return self.listening.items.items.len + self.listen_pending.items.len;
    }

    /// Stores the one-shot instructions for the next summary (empty clears).
    pub fn setCompactHint(self: *Model, hint: []const u8) void {
        if (self.compact_hint.len > 0) self.allocator.free(self.compact_hint);
        self.compact_hint = self.allocator.dupe(u8, hint) catch &.{};
    }

    pub fn compactHint(self: *const Model) []const u8 {
        return self.compact_hint;
    }

    pub fn clearCompactHint(self: *Model) void {
        if (self.compact_hint.len > 0) self.allocator.free(self.compact_hint);
        self.compact_hint = &.{};
    }

    /// Sets the footer template (empty restores the built-in right group).
    /// The model owns the copy; `/statusline` is the live door and
    /// `config.json` `settings.statusline` is the persistent one.
    pub fn setStatusline(self: *Model, tmpl: []const u8) void {
        if (self.statusline_fmt.len > 0) self.allocator.free(self.statusline_fmt);
        self.statusline_fmt = self.allocator.dupe(u8, tmpl) catch &.{};
        self.requestRedraw();
    }

    /// Sets the statusline command (empty clears it and its last output).
    pub fn setStatuslineCommand(self: *Model, cmd: []const u8) void {
        if (self.statusline_cmd.len > 0) self.allocator.free(self.statusline_cmd);
        self.statusline_cmd = self.allocator.dupe(u8, cmd) catch &.{};
        self.lockStatusCmd();
        self.statusline_cmd_out_len = 0;
        self.statusline_cmd_mu.unlock();
        self.requestRedraw();
    }

    /// `std.atomic.Mutex` has no blocking `lock`: spin with a yield, which is
    /// what the rest of the tree does.
    fn lockStatusCmd(self: *Model) void {
        while (!self.statusline_cmd_mu.tryLock()) std.Thread.yield() catch {};
    }

    /// The environment the statusline command sees: the process environment
    /// plus the live session values, so `git branch` or a script can use them.
    pub fn buildStatuslineEnv(self: *Model) ?std.process.Environ.Map {
        var map: std.process.Environ.Map = .init(self.allocator);
        errdefer map.deinit();
        if (self.environ) |base| {
            var it = base.iterator();
            while (it.next()) |kv| map.put(kv.key_ptr.*, kv.value_ptr.*) catch {};
        }
        var num: [24]u8 = undefined;
        const model = shownModelName(self);
        if (model.len > 0) map.put("ZODE_MODEL", model) catch {};
        map.put("ZODE_MODE", permModeWord()) catch {};
        const used: u64 = if (agent.ctx_used > 0) @intCast(agent.ctx_used) else 0;
        map.put("ZODE_CTX_TOKENS", std.mem.print(&num, "{d}", .{used}) catch "") catch {};
        map.put("ZODE_CTX_PCT", std.mem.print(&num, "{d}", .{agent.ctx_pct}) catch "") catch {};
        map.put("ZODE_QUEUE", std.mem.print(&num, "{d}", .{self.queuedCount()}) catch "") catch {};
        map.put("ZODE_CWD", agent.project_info.cwd()) catch {};
        if (self.session) |s| map.put("ZODE_SESSION", &s.id) catch {};
        return map;
    }

    /// One run of the command, off the UI thread. The job owns its command and
    /// environment copies, so `/statusline` can change them while it runs.
    const StatusJob = struct {
        m: *Model,
        gpa: std.mem.Allocator,
        io: std.Io,
        cmd: []u8,
        env: std.process.Environ.Map,

        fn deinit(self: *StatusJob) void {
            self.gpa.free(self.cmd);
            self.env.deinit();
        }
    };

    /// Starts one run if none is in flight. Called from the tick; it never
    /// blocks on the shell.
    pub fn startStatuslineCommand(self: *Model) void {
        if (self.statusline_cmd.len == 0) return;
        if (self.statusline_cmd_running.swap(true, .acq_rel)) return;
        const gpa = self.allocator;
        const job = gpa.create(StatusJob) catch {
            self.statusline_cmd_running.store(false, .release);
            return;
        };
        job.* = .{
            .m = self,
            .gpa = gpa,
            .io = self.io,
            .cmd = gpa.dupe(u8, self.statusline_cmd) catch {
                gpa.destroy(job);
                self.statusline_cmd_running.store(false, .release);
                return;
            },
            .env = self.buildStatuslineEnv() orelse {
                gpa.free(job.cmd);
                gpa.destroy(job);
                self.statusline_cmd_running.store(false, .release);
                return;
            },
        };
        const th = std.Thread.spawn(.{}, statusJobThread, .{job}) catch {
            job.deinit();
            gpa.destroy(job);
            self.statusline_cmd_running.store(false, .release);
            return;
        };
        th.detach();
    }

    fn statusJobThread(job: *StatusJob) void {
        const m = job.m;
        defer {
            job.deinit();
            job.gpa.destroy(job);
            m.statusline_cmd_running.store(false, .release);
            m.requestRedraw();
        }
        var out: [256]u8 = undefined;
        const line = runStatuslineCommand(job.gpa, job.io, job.cmd, &job.env, &out, 1000) orelse return;
        m.lockStatusCmd();
        defer m.statusline_cmd_mu.unlock();
        @memcpy(m.statusline_cmd_out[0..line.len], line);
        m.statusline_cmd_out_len = line.len;
    }

    /// Scrolls the history up (`n` > 0) or down, in display lines.
    ///
    /// The anchor is clamped to `[0, max_offset]` on EVERY call, and that clamp
    /// is the whole fix for "I scrolled up and then could not scroll back
    /// down". It used to clamp only to a `1_000_000` constant while
    /// `computeVisible` clamped a local copy of the offset for drawing, never
    /// writing it back. So `scroll` could sit hundreds of lines above
    /// `max_offset` with nothing moving on screen: in a 50-row terminal, 8
    /// PageUps left `scroll = 336` against a `max_offset` of 57, and the first
    /// SIX PageDowns did not move the view at all (the seventh jumped 15).
    ///
    /// Clamping to the real maximum means the debt cannot exist: what you can
    /// scroll is what there is to scroll.
    pub fn scrollBy(self: *Model, n: isize) void {
        if (n == 0) return;
        const mo = self.currentMaxOffset();
        var first = if (self.follow_bottom) mo else @min(self.anchor, mo);
        // DIRECTION, spelled out because getting it backwards is invisible in
        // the tests and fatal in the app: `first` is the TOP line on screen, so
        // scrolling UP means going towards EARLIER lines, which means `first`
        // goes DOWN. `n > 0` is up (PageUp, Ctrl+U, wheel up).
        if (n > 0) {
            const up: usize = @intCast(n);
            first = if (first > up) first - up else 0;
        } else {
            const down: usize = @intCast(-n);
            first = @min(first + down, mo);
        }
        self.scrollTo(first);
    }

    pub fn scrollTo(self: *Model, first_line: usize) void {
        self.selection_start = null;
        self.selection_end = null;
        self.selecting_text = false;
        const mo = self.currentMaxOffset();
        const first = @min(first_line, mo);
        self.setAnchorLine(first);
        self.anchor = first;
        // Scrolling changes what is visible: full redraw needed next frame.
        // Reaching the bottom re-arms the follow, so the next line that arrives
        // keeps coming at you instead of freezing the view where you happened to
        // land.
        const was_following = self.follow_bottom;
        self.follow_bottom = (first >= mo);
        // The "N new" baseline moves with the reader: leaving the bottom starts
        // a new count, and coming back to it ends the one that was running.
        //
        // It is set HERE, where the reader's decision is, and not in the draw:
        // the draw knows what arrived, but only this knows when the reader
        // stopped looking.
        if (self.follow_bottom) {
            self.was_away = false;
            self.unseen_base_para = self.paras.items.len;
        } else if (was_following) {
            self.was_away = true;
            self.unseen_base_para = self.paras.items.len;
        }
        // Published HERE, not only by the draw. The key handler knows the new
        // view the moment it computes it, and the `↓ N` indicator must not show
        // the previous frame's number while waiting for one.
        self.first_visible = first;
        self.max_offset = mo;
        self.persistScrollState();
    }

    /// Persists the current scroll state to the owning Session, so it survives
    /// a resume. No-op when there is no session (tests).
    fn persistScrollState(self: *Model) void {
        if (self.session) |s| {
            s.setScrollState(self.getScrollState());
        }
    }

    /// Returns the current scroll state as a serializable `ScrollState`, so the
    /// reader's position can be persisted with the session and restored on
    /// resume. `anchor` is the absolute line of the top of the view.
    pub fn getScrollState(self: *const Model) session_mod.ScrollState {
        return .{
            .anchor_line = self.anchor,
            .follow_bottom = self.follow_bottom,
            .unseen_base_para = self.unseen_base_para,
            .was_away = self.was_away,
        };
    }

    /// Applies a previously saved scroll state to this Model. `anchor_line` is
    /// re-derived into (paragraph, offset) through `setAnchorLine`, so it stays
    /// correct even if paragraph heights changed (different terminal width).
    /// A missing or zero state defaults to following the bottom.
    pub fn applyScrollState(self: *Model, state: session_mod.ScrollState) void {
        self.ensureParaHeights();
        self.follow_bottom = state.follow_bottom;
        self.was_away = state.was_away;
        self.unseen_base_para = state.unseen_base_para;
        if (state.follow_bottom) {
            // At the bottom: the anchor is re-derived on the next frame when
            // computeVisible sees first >= max_offset.
            self.anchor = 0;
        } else {
            self.setAnchorLine(state.anchor_line);
            self.anchor = state.anchor_line;
        }
    }

    // ── the prompt rail ─────────────────────────────────────

    /// Recomputes the rail for the frame about to be painted.
    ///
    /// The dots are the LAST `timeline_max_dots` user prompts, and they are
    /// painted as a ladder anchored to the BOTTOM row of the transcript: the
    /// newest is the lowest dot and each older one sits one row above it.
    ///
    /// Anchoring to the bottom is the whole design. Placing them proportionally
    /// to their line in the history would put the six most recent prompts —
    /// which are always the last few screens — on top of each other, and dots
    /// that overlap are dots you cannot hit. With the ladder, sending a prompt
    /// pushes the rail UP by one row and the dot you were aiming at does not
    /// move.
    pub fn refreshPromptDots(self: *Model, width: u16, history_h: u16) void {
        self.prompt_dot_len = 0;
        if (!self.show_prompt_dots) {
            self.prompt_dot_hover = null;
            return;
        }
        // The rail lives in the right margin, one column left of the
        // scrollbar (scrollbar is at width-1). Below 12 columns there is no
        // margin left to use, and drawing there would paint over the text.
        self.prompt_dot_col = if (width >= 12) width - 2 else 0;
        if (self.prompt_dot_col == 0 or history_h == 0) {
            self.prompt_dot_hover = null;
            return;
        }
        if (self.paras.items.len == 0) return;

        self.ensureParaHeights();

        var found: [timeline_max_dots]usize = undefined; // NEWEST first
        var n: usize = 0;
        var i = self.paras.items.len;
        while (i > 0 and n < timeline_max_dots) {
            i -= 1;
            const p = self.paras.items[i];
            if (p.kind == .user and p.text.len > 0) {
                found[n] = i;
                n += 1;
            }
        }

        // One dot is not a rail: with a single prompt there is nowhere to
        // navigate, and the dot is just a speck on the margin.
        if (n < 2) {
            self.prompt_dot_hover = null;
            return;
        }

        const track: usize = history_h;
        const cap = @min(n, track);
        for (0..cap) |k| {
            const para = found[k]; // 0 = newest → lowest row
            self.prompt_dots[k] = .{
                .para = para,
                .line = self.heightPrefix(para),
                .row = @intCast(track - 1 - k),
            };
        }
        self.prompt_dot_len = cap;

        // A hover that points at a paragraph that is gone is a hover that
        // paints nothing and, worse, one that never clears.
        if (self.prompt_dot_hover) |p| {
            if (p >= self.paras.items.len) self.prompt_dot_hover = null;
        }
    }

    /// The dot under the pointer, or null when the pointer is not on one.
    pub fn promptDotAt(self: *const Model, m: vaxis.Mouse) ?PromptDot {
        if (!self.show_prompt_dots) return null;
        if (self.prompt_dot_len == 0 or self.prompt_dot_col == 0) return null;
        if (m.row < 0 or m.col < 0) return null;
        const col: u16 = @intCast(m.col);
        // One column of slack to the LEFT: the dot is a single cell and the
        // scrollbar owns the column to its right, so a near miss should still
        // hit the rail.
        if (col != self.prompt_dot_col and col + 1 != self.prompt_dot_col) return null;
        const row: u16 = @intCast(m.row);
        for (self.prompt_dots[0..self.prompt_dot_len]) |d| {
            if (d.row == row) return d;
        }
        return null;
    }

    /// Puts the prompt one row below the top of the view, so the sticky header
    /// (painted OVER row 0) names it without covering it.
    ///
    /// Landing it exactly on row 0 would hide the line the reader just asked
    /// for behind a copy of itself, which is the one row of the prompt they
    /// least want to lose.
    pub fn jumpToPrompt(self: *Model, d: PromptDot) void {
        if (d.para >= self.paras.items.len) return;
        self.scrollTo(d.line -| 1);
    }

    /// How many assistant turns the reader has not seen.
    ///
    /// It counts TURNS and not paragraphs, the way the reference implementation
    /// counts them: a tool-only entry must not tick the counter, or "3 new"
    /// would be "3 tool calls" and the reader would come back to a turn that
    /// says nothing.
    pub fn unseenTurns(self: *const Model) usize {
        if (!self.was_away) return 0;
        const base = @min(self.unseen_base_para, self.paras.items.len);
        var n: usize = 0;
        for (self.paras.items[base..]) |p| {
            if (p.kind == .assistant) n += 1;
        }
        // Floored at 1 once anything arrived past the baseline: a tool-only
        // stretch still happened, and "nothing new" while tools are running
        // below the fold reads as a stall.
        if (n == 0 and self.paras.items.len > base) return 1;
        return n;
    }

    pub fn snapshotSelectableHistory(self: *Model, surface: vxfw.Surface, rows: u16) !void {
        const height = @min(rows, surface.size.height);
        const width = surface.size.width;
        self.selectable_text.clearRetainingCapacity();
        self.selectable_map.clearRetainingCapacity();
        self.selectable_rows = height;
        self.selectable_width = width;
        self.link_map.clearRetainingCapacity();
        for (self.link_uris.items) |u| self.allocator.free(u);
        self.link_uris.clearRetainingCapacity();

        const map_len = std.math.mul(usize, @as(usize, height), @as(usize, width) + 1) catch return error.OutOfMemory;
        try self.selectable_map.ensureTotalCapacity(self.allocator, map_len);
        try self.link_map.ensureTotalCapacity(self.allocator, map_len);
        for (0..height) |row| {
            if (row > 0) try self.selectable_text.append(self.allocator, '\n');
            try self.selectable_map.append(self.allocator, self.selectable_text.items.len);
            try self.link_map.append(self.allocator, null);
            var col: u16 = 0;
            while (col < width) {
                const cell = surface.readCell(col, row);
                const text = cell.char.grapheme;
                try self.selectable_text.appendSlice(self.allocator, text);
                // Only file links are interactive here. Web URLs keep their
                // terminal OSC-8 behaviour and must not open the code editor.
                var link_idx: ?u32 = null;
                if (std.mem.startsWith(u8, cell.link.uri, "file:")) {
                    const last_is_same = self.link_uris.items.len > 0 and
                        std.mem.eql(u8, self.link_uris.items[self.link_uris.items.len - 1], cell.link.uri);
                    if (!last_is_same) {
                        const owned = try self.allocator.dupe(u8, cell.link.uri);
                        self.link_uris.append(self.allocator, owned) catch {
                            self.allocator.free(owned);
                            return error.OutOfMemory;
                        };
                    }
                    link_idx = @intCast(self.link_uris.items.len - 1);
                }
                const cell_width: u16 = @max(@as(u16, cell.char.width), 1);
                var step: u16 = 0;
                while (step < cell_width and col + step < width) : (step += 1) {
                    try self.selectable_map.append(self.allocator, self.selectable_text.items.len);
                    try self.link_map.append(self.allocator, link_idx);
                }
                col += cell_width;
            }
        }
    }

    /// A gesture that must not survive losing the pointer or the focus.
    ///
    /// Every mouse mode flag here has exactly one natural exit — the `.release`
    /// that ends it — and the terminal is under no obligation to deliver that
    /// release to US: alt-tabbing mid-drag, a notification stealing focus, or a
    /// release that lands outside the last drawn surface all lose it. A flag
    /// with no other exit is a flag that can be stranded for the rest of the
    /// session, and a stranded drag flag turns every later mouse event into a
    /// scroll jump.
    /// Byte offset in the editor for a pointer position over the composer,
    /// using the row map `drawInput` published from the SAME wrap it painted.
    ///
    /// `clamp_to_text` is for a drag in progress: once the gesture started,
    /// the pointer may leave the input and the selection should still follow
    /// to the start or the end of the text instead of freezing.
    pub fn inputPosAt(self: *const Model, m: vaxis.Mouse, clamp_to_text: bool) ?usize {
        if (m.row < 0 or m.col < 0) return null;
        if (self.input_rows == 0) return null;
        const row: u16 = @intCast(m.row);
        const last_row: u16 = self.input_top_row + @as(u16, @intCast(self.input_rows)) - 1;
        const bytes = self.ed.text();
        if (row < self.input_top_row or row > last_row) {
            if (!clamp_to_text) return null;
            return if (row < self.input_top_row) 0 else bytes.len;
        }
        const rel: usize = @intCast(row - self.input_top_row);
        const start = self.input_row_starts[rel];
        const end = self.input_row_ends[rel];
        const col: usize = @as(usize, @intCast(m.col)) -| 3;
        const off = @min(start + col, end);
        const pos = @min(off -| self.input_text_start, bytes.len);
        // A click past the end of the text is the end of the text, and that is
        // a valid caret position. Reading `bytes[pos]` there was out of bounds
        // (a Debug panic) on a click at the right edge of the last row.
        var at = pos;
        while (at > 0 and at < bytes.len and (bytes[at] & 0xC0) == 0x80) at -= 1;
        return at;
    }

    /// Any open surface that owns the keyboard also owns the mouse: while one
    /// is up, a wheel or a click must not move or select the transcript behind
    /// it. The palette is handled before this (it has its own mouse support).
    pub fn mouseModalActive(self: *Model) bool {
        return self.pickerActive() or self.transcript_view_active or self.diff_viewer_active or
            self.settings_active or self.file_ed_active or self.file_board_active or
            self.listening_active or self.queue_view_active or self.pill_view_active or
            self.askActive() or self.permActive();
    }

    /// Shape of the mouse pointer for the cell under it: a hand over anything
    /// clickable, a text cursor over the composer's text. Cosmetic and allowed
    /// to be approximate: it decides nothing, the hit tests do.
    pub fn mouseShape(self: *Model, m: vaxis.Mouse) vaxis.Mouse.Shape {
        if (m.row < 0 or m.col < 0) return .default;
        const row: u16 = @intCast(m.row);
        const col: u16 = @intCast(m.col);
        if (self.pal.active) {
            return if (palette.hitTest(&self.pal, self.frame_w, self.frame_h, row, col) != null) .pointer else .default;
        }
        if (self.pickerActive()) {
            return if (self.pickerHitTest(self.frame_w, self.frame_h, row) != null) .pointer else .default;
        }
        if (self.askActive()) {
            for (self.ask_hit.valid, 0..) |ok, i| {
                if (ok and self.ask_hit.rows[i] == row and col >= self.ask_hit.left and col < self.ask_hit.right) return .pointer;
            }
            return .default;
        }
        if (self.permActive()) {
            for (0..self.perm_hit.n) |i| {
                if (self.perm_hit.rows[i] == row and col >= self.perm_hit.x0[i] and col < self.perm_hit.x1[i]) return .pointer;
            }
            return .default;
        }
        if (self.file_ed_active) {
            return if (self.fileEditorLineAt(row) != null) .text else .default;
        }
        if (self.ac.active and matchCount(self) > 0) {
            const item_rows: u16 = @intCast(@min(matchCount(self), self.ac.max_visible));
            if (row > self.ac_top and row - self.ac_top - 1 < item_rows) return .pointer;
        }
        return if (self.inputPosAt(m, false) != null) .text else .default;
    }

    /// Wheel inside an open modal. Lists scroll their selection, the pill
    /// viewer pages its body, and every other surface simply consumes it: the
    /// one thing it must never do is move the hidden transcript.
    pub fn modalWheel(self: *Model, m: vaxis.Mouse) void {
        if (m.type != .press) return;
        const up = m.button == .wheel_up;
        const down = m.button == .wheel_down;
        if (!up and !down) return;
        if (self.pill_view_active) {
            if (up) {
                self.pill_view_top -|= 3;
            } else {
                self.pill_view_top +|= 3;
                self.pillViewClamp();
            }
            self.pill_view_copied = false;
            self.requestRedraw();
            return;
        }
        if (self.queue_view_active) {
            if (up) {
                if (self.queue_view_sel > 0) self.queue_view_sel -= 1;
            } else if (self.queue_view_sel + 1 < self.queue_view_items.items.len) {
                self.queue_view_sel += 1;
            }
            self.requestRedraw();
            return;
        }
        if (self.file_board_active) {
            self.fileBoardMove(if (up) -1 else 1);
            return;
        }
    }

    /// Counts a left press: 1 = click, 2 = double, 3 = triple. The window is
    /// 400 ms and the CELL must be the same, so a fast click elsewhere is a
    /// new click and not a double.
    pub fn advanceClickCount(self: *Model, now_ms: u64, row: i32, col: i32) u8 {
        const same = self.click_count > 0 and now_ms -| self.click_ms <= 400 and
            self.click_row == row and self.click_col == col;
        self.click_count = if (same) @min(self.click_count + 1, 3) else 1;
        self.click_ms = now_ms;
        self.click_row = row;
        self.click_col = col;
        return self.click_count;
    }

    /// Word class of the transcript cell at (row, col), read from the
    /// selectable snapshot: word bytes are alphanumerics, `_` and anything
    /// non-ASCII (multibyte graphemes are letters far more often than not).
    fn selectableWordClass(self: *const Model, row: u16, col: u16) bool {
        const stride = @as(usize, self.selectable_width) + 1;
        const idx = @as(usize, row) * stride + @as(usize, col);
        if (idx >= self.selectable_map.items.len) return false;
        const ti = self.selectable_map.items[idx];
        if (ti >= self.selectable_text.items.len) return false;
        const c = self.selectable_text.items[ti];
        return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
    }

    /// Double click in the transcript: the word under the pointer becomes the
    /// selection (the release then copies it, like a drag).
    pub fn selectWordAtPoint(self: *Model, point: SelectionPoint) void {
        if (self.selectable_width == 0 or point.row >= self.selectable_rows) return;
        const cls = self.selectableWordClass(point.row, point.col);
        var start = point.col;
        while (start > 0 and self.selectableWordClass(point.row, start - 1) == cls) start -= 1;
        var end = point.col;
        while (end + 1 < self.selectable_width and self.selectableWordClass(point.row, end + 1) == cls) end += 1;
        self.selection_start = .{ .row = point.row, .col = start };
        self.selection_end = .{ .row = point.row, .col = end };
    }

    /// Triple click: the whole row.
    pub fn selectLineAtPoint(self: *Model, point: SelectionPoint) void {
        if (self.selectable_width == 0 or point.row >= self.selectable_rows) return;
        self.selection_start = .{ .row = point.row, .col = 0 };
        self.selection_end = .{ .row = point.row, .col = self.selectable_width - 1 };
    }

    pub fn cancelMouseGestures(self: *Model) void {
        self.scrollbar_dragging = false;
        self.selecting_text = false;
        // The gesture ends, the selection stays: it is text state, not a drag.
        self.input_selecting = false;
        self.selection_edge_dir = 0;
        self.selection_start = null;
        self.selection_end = null;
        // The pointer is gone, so nothing on the rail is under it. Without this
        // the last hovered dot stayed filled forever when the pointer left by
        // the window edge instead of over another cell.
        self.prompt_dot_hover = null;
    }

    /// Called on every drag: the pointer near a viewport edge arms auto-scroll.
    /// Two rows of margin is enough that an ordinary selection near the edge
    /// does not run away, but a deliberate drag to the top keeps scrolling.
    pub fn updateSelectionEdge(self: *Model, row: u16) void {
        self.selection_edge_dir = selectgeom.edgeDirection(row, self.selectable_rows, 2);
    }

    /// Applied once per tick (never from the draw or the mouse handler). Moves
    /// the anchor by one line and shifts the selection START with the document;
    /// the live END stays pinned to the edge row under the pointer, so the
    /// selection grows while older/newer text scrolls underneath it.
    pub fn autoScrollSelection(self: *Model) bool {
        if (!self.selecting_text or self.selection_edge_dir == 0 or self.selectable_rows == 0) return false;
        const before = self.anchorLine();
        const max_off = self.currentMaxOffset();
        const steps: usize = @intCast(@abs(self.selection_edge_dir));
        const after = if (self.selection_edge_dir < 0)
            before -| steps
        else
            @min(before +| steps, max_off);
        if (after == before) return false;
        const moved: i64 = @as(i64, @intCast(after)) - @as(i64, @intCast(before));

        self.setAnchorLine(after);
        self.anchor = after;
        self.follow_bottom = false;
        if (self.selection_start) |p| {
            const shifted = selectgeom.shift(.{ .row = p.row, .col = p.col }, moved, self.selectable_rows);
            self.selection_start = .{ .row = shifted.row, .col = shifted.col };
        }
        const edge_row: u16 = if (self.selection_edge_dir < 0) 0 else self.selectable_rows - 1;
        if (self.selection_end) |p| self.selection_end = .{ .row = edge_row, .col = p.col };
        return true;
    }

    pub fn selectionPoint(self: *const Model, mouse: vaxis.Mouse) ?SelectionPoint {
        if (mouse.row < 0 or mouse.col < 0) return null;
        const row = @as(u16, @intCast(mouse.row));
        const col = @as(u16, @intCast(mouse.col));
        if (row >= self.selectable_rows or self.selectable_width == 0) return null;
        return .{ .row = row, .col = @min(col, self.selectable_width - 1) };
    }

    pub fn clampedSelectionPoint(self: *const Model, mouse: vaxis.Mouse) ?SelectionPoint {
        if (mouse.row < 0 or mouse.col < 0 or self.selectable_rows == 0 or self.selectable_width == 0) return null;
        return .{
            .row = @min(@as(u16, @intCast(mouse.row)), self.selectable_rows - 1),
            .col = @min(@as(u16, @intCast(mouse.col)), self.selectable_width - 1),
        };
    }

    pub const LinkTarget = struct {
        path: []const u8,
        spec: ?filerange.Spec = null,
    };

    /// `file:src/a.zig:40-120` is a link to a RANGE, not a file literally
    /// named `a.zig:40-120`. Splitting it here is what makes a click on a
    /// compiler error jump to the offending lines instead of failing to open.
    pub fn fileLinkTarget(self: *const Model, mouse: vaxis.Mouse) ?LinkTarget {
        const raw = self.fileLinkAt(mouse) orelse return null;
        if (std.mem.lastIndexOfScalar(u8, raw, ':')) |colon| {
            if (filerange.parse(raw[colon + 1 ..])) |spec| {
                const path = raw[0..colon];
                if (std.mem.indexOfScalar(u8, path, '/') != null or
                    std.mem.indexOfScalar(u8, path, '.') != null)
                {
                    return .{ .path = path, .spec = spec };
                }
            }
        }
        return .{ .path = raw };
    }

    /// A click on a `file:` cell resolves to a real path. Only the painted
    /// surface is consulted — no state is parsed out of rendered strings.
    pub fn fileLinkAt(self: *const Model, mouse: vaxis.Mouse) ?[]const u8 {
        const point = self.clampedSelectionPoint(mouse) orelse return null;
        const idx = @as(usize, point.row) * (@as(usize, self.selectable_width) + 1) + point.col;
        if (idx >= self.link_map.items.len) return null;
        const uri_idx = self.link_map.items[idx] orelse return null;
        if (uri_idx >= self.link_uris.items.len) return null;
        const uri = self.link_uris.items[uri_idx];
        if (std.mem.startsWith(u8, uri, "file://")) return uri[7..];
        if (std.mem.startsWith(u8, uri, "file:")) return uri[5..];
        return null;
    }

    /// One place for the endpoint order: the copy and the highlight must
    /// agree on which end is first, or a drag upward paints one range and
    /// copies another.
    fn selectionOrdered(self: *const Model) ?struct { first: SelectionPoint, last: SelectionPoint } {
        const start = self.selection_start orelse return null;
        const end = self.selection_end orelse return null;
        return if (selectionPointLess(end, start))
            .{ .first = end, .last = start }
        else
            .{ .first = start, .last = end };
    }

    fn selectedText(self: *const Model, allocator: std.mem.Allocator) !?[]u8 {
        const ordered = self.selectionOrdered() orelse return null;
        const first = ordered.first;
        const last = ordered.last;
        if (first.row >= self.selectable_rows or last.row >= self.selectable_rows) return null;
        const stride = @as(usize, self.selectable_width) + 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var row = first.row;
        while (row <= last.row) : (row += 1) {
            const from_col: u16 = if (row == first.row) first.col else 0;
            const to_col: u16 = if (row == last.row) @min(last.col + 1, self.selectable_width) else self.selectable_width;
            const map_base = @as(usize, row) * stride;
            if (map_base + to_col >= self.selectable_map.items.len) return null;
            const from = self.selectable_map.items[map_base + from_col];
            const to = self.selectable_map.items[map_base + to_col];
            if (from > to or to > self.selectable_text.items.len) return null;
            const part = std.mem.trimEnd(u8, self.selectable_text.items[from..to], " \t");
            try out.appendSlice(allocator, part);
            if (row < last.row) try out.append(allocator, '\n');
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn paintTextSelection(self: *const Model, surface: vxfw.Surface) void {
        const ordered = self.selectionOrdered() orelse return;
        const first = ordered.first;
        const last = ordered.last;
        if (first.row >= self.selectable_rows or last.row >= self.selectable_rows) return;
        var row = first.row;
        while (row <= last.row) : (row += 1) {
            const from = if (row == first.row) first.col else 0;
            const to = if (row == last.row) @min(last.col + 1, self.selectable_width) else self.selectable_width;
            var col = from;
            while (col < to and col < surface.size.width) : (col += 1) {
                var cell = surface.readCell(col, row);
                cell.style.bold = true;
                cell.style.fg = theme.selected.fg;
                surface.writeCell(col, row, cell);
            }
        }
    }

    /// Push a transient notification (33.9). Absolutely positioned; no layout shift.
    /// Keeps a bounded queue (drops the oldest when full). Safe to call from UI thread.
    pub fn pushNotification(self: *Model, text: []const u8) void {
        self.pushNotifTone(text, .info);
    }

    pub fn pushNotifTone(self: *Model, text: []const u8, tone: Notification.Tone) void {
        if (text.len == 0) return;
        // The same message twice in a row is ONE message: refresh its clock
        // instead of stacking a duplicate (two identical boxes read as a bug).
        if (self.notification_len > 0) {
            const last = &self.notifications[self.notification_len - 1];
            if (std.mem.eql(u8, last.slice(), text)) {
                last.frames = 240;
                last.tone = tone;
                self.requestRedraw();
                return;
            }
        }
        if (self.notification_len == max_notifications) {
            // Drop oldest: shift left.
            var i: usize = 1;
            while (i < self.notification_len) : (i += 1) {
                self.notifications[i - 1] = self.notifications[i];
            }
            self.notification_len -= 1;
        }
        var n = &self.notifications[self.notification_len];
        const nlen = @min(text.len, n.text.len);
        @memcpy(n.text[0..nlen], text[0..nlen]);
        n.len = nlen;
        n.tone = tone;
        n.frames = 240; // ~4s at 60fps
        self.notification_len += 1;
        self.requestRedraw();
        // 54.1: Notification is the one hook event whose producer is the UI
        // itself, so it is fired here. Only the first line is used as the
        // subject: a hook should match on the headline, not a wrapped body.
        const subject = if (std.mem.indexOfScalar(u8, text, '\n')) |nl| text[0..nl] else text;
        agent.fireLifecycleHook(self.allocator, .Notification, subject[0..@min(subject.len, 160)]);
    }

    pub fn copySelectedText(self: *Model, ctx: *vxfw.EventContext) !void {
        // A PRESS followed by a RELEASE at the same point is a CLICK, not a
        // selection, and it used to fire OSC 52 anyway: `selectedText` on one
        // cell yields that one trimmed grapheme, which is non-empty, so every
        // plain click in the transcript emitted
        // `ESC ]52;c;<base64> ESC \` — written and flushed by vaxis OUTSIDE
        // `vx.render`, so the renderer never knew about it and the next frame
        // drew over it. On a terminal that does not implement OSC 52 that is a
        // wall of visible `^[]52;c;…` text, and it appeared exactly when the
        // user clicked or dragged across the history.
        //
        // A selection is more than one cell. A click is not a selection and
        // there is nothing anyone wants copied from it.
        const start = self.selection_start orelse return;
        const end = self.selection_end orelse return;
        if (start.row == end.row and start.col == end.col) return;
        const raw = (try self.selectedText(ctx.alloc)) orelse return;
        defer ctx.alloc.free(raw);
        const cleaned = try cliptext.clean(ctx.alloc, raw);
        defer ctx.alloc.free(cleaned.text);
        if (cleaned.text.len == 0) return;
        try ctx.copyToClipboard(cleaned.text);
        // Show a toast in the top-right corner; say so when the selection was
        // too large to copy whole (the cap protects the OSC 52 payload).
        self.copy_toast_text = if (cleaned.truncated)
            "Copied 1 MB (selection truncated)"
        else
            "Copied to clipboard";
        self.copy_toast_frames = 60; // ~1 s at 60 fps
    }

    fn selectionPointLess(a: SelectionPoint, b: SelectionPoint) bool {
        return a.row < b.row or (a.row == b.row and a.col < b.col);
    }

    // ── modal palette (Ctrl+P) ─────────────────────────────

    /// Opens the palette in the given mode. `items` and `groups` are filled by
    /// the caller (the agent) and must stay alive while it is open; in
    /// practice they live in the model's allocator.
    pub fn openPaletteWith(self: *Model, mode: palette.Mode, items: []const palette.Item, groups: []const palette.Group) void {
        if (self.pal.mode == .models) self.invalidateCatalogRequest();
        self.pal.mode = mode;
        self.pal.active = true;
        self.pal.query_len = 0;
        self.pal.setItems(items, groups);
        if (mode == .models) self.pal.col = 1 else self.pal.col = 0;
    }

    pub fn closePalette(self: *Model) void {
        if (self.pal.mode == .models) self.invalidateCatalogRequest();
        self.pal.close();
    }

    /// Closes the palette, freeing whatever is its own. On process exit.
    pub fn destroyPalette(self: *Model) void {
        if (self.pal_inited) self.pal.destroy();
    }

    /// Returns true if the palette consumed the key.
    ///
    /// Translating the action (running a command, switching provider) is the
    /// AGENT's job, not the TUI's: here we only pass along what was selected
    /// and wait for an "I consumed it" bool.
    pub fn paletteKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key) !bool {
        // Read BEFORE the key is handled: `palette.close()` also sets the mode
        // back to `.commands`, and the catalog request of a model palette has
        // to be invalidated even so.
        const models_open = self.pal.mode == .models;
        const act = palette.handleKey(&self.pal, key);
        // CAREFUL: redraw must be requested ALWAYS. The palette mutates its
        // state (query, selection) and without `ctx.redraw` the screen stays
        // as it was: you typed "cache" and the list did not filter, and Esc
        // "did not close".
        ctx.redraw = true;
        if (std.meta.activeTag(act) == .close) {
            if (models_open) self.invalidateCatalogRequest();
            self.closePalette();
            return true;
        }
        try self.applyPaletteAction(ctx, act);
        return true;
    }

    /// Runs what a chosen palette item means. Shared by the keyboard and the
    /// mouse so that clicking a row and pressing Enter on it cannot diverge.
    pub fn applyPaletteAction(self: *Model, ctx: *vxfw.EventContext, act: palette.Action) !void {
        ctx.redraw = true;
        switch (act) {
            .none => {},
            .close => self.closePalette(),
            .run_command => |cmd| {
                // Without `eqlIgnoreCase` the label "Connect" did not match
                // "connect", the item fell into the generic case and got run
                // LITERALLY as if it were a command.
                if (std.ascii.eqlIgnoreCase(cmd, "connect")) {
                    // The palette is replaced in place, without closing first:
                    // otherwise you see the history blink between modal and
                    // modal.
                    agent.openConnectPalette(self);
                    return;
                }
                // Picking a command EXECUTES it. Before it went to the input
                // and you had to press Enter, and since the palette closed
                // before writing to the input, the command was left half-done
                // until the next key (which was exactly the symptom of "this
                // does nothing").
                //
                // The palette is closed BEFORE dispatching: some commands
                // reopen it with other content (`/model` → models palette) and
                // if it were still active, that one would draw on top and the
                // `esc` of the new one would not close the old one.
                self.closePalette();
                switch (agent.runPaletteCommand(self, cmd)) {
                    .done => {},
                    .quit => ctx.quit = true,
                }
                ctx.redraw = true;
            },
            .set_provider => |p| {
                self.closePalette();
                try agent.applyProvider(self, p);
                agent.openModelPaletteAsync(self);
            },
            .open_connect => {
                agent.openConnectPalette(self);
            },
            .set_model => |mo| {
                self.closePalette();
                // The window goes with the model: it is what the compaction
                // budget is computed from, and dropping it here is what kept the
                // budget at 128k for every model.
                // If the model belongs to a different provider, switch to it first.
                // The switch is QUIET: the model toast below is the one that
                // matters, and three stacked notifications for one pick read
                // as noise.
                if (mo.provider.len > 0 and !std.mem.eql(u8, mo.provider, agent.cur_provider_id)) {
                    try agent.applyProviderQuiet(self, mo.provider);
                }
                try agent.applyModel(self, mo.id, mo.ctx_tokens);
            },
            .refresh_models => {
                self.closePalette();
                self.invalidateCatalogRequest();
                agent.openModelPaletteAsync(self);
            },
            .connect => |conn| {
                // Saving/removing the key is I/O: the agent does it. The palette
                // stays open so you can see the result. Empty submit removes key.
                const trimmed = std.mem.trim(u8, conn.key, " \t\r\n");
                if (trimmed.len == 0) {
                    agent.removeProviderKey(self, conn.provider);
                } else {
                    agent.storeKey(self, conn.provider, conn.key);
                }
                self.pal.key_len = 0;
            },
        }
    }

    /// Call once at startup (the input no longer needs callbacks).
    pub fn attach(self: *Model) void {
        _ = self;
    }

    pub fn widget(self: *Model) vxfw.Widget {
        return .{
            .userdata = self,
            .eventHandler = tui_events.typeErasedEventHandler,
            .drawFn = tui_draw.typeErasedDrawFn,
        };
    }
};

/// State of the `/` command autocompletion.
pub const Autocomplete = struct {
    pub const Mode = enum { none, command, file, argument, snippet };

    /// The popup is open.
    active: bool = false,
    /// What is being completed: `/` commands or `@` file paths.
    mode: Mode = .none,
    /// COMMANDS: length of the prefix typed after the slash (`/mo` → 2).
    /// FILES: the byte offset where the `@token` starts in the input.
    prefix_len: usize = 0,
    /// Position in `agent.commands` of the highlighted item.
    sel: usize = 0,
    /// How many items fit (recomputed in draw from the height).
    max_visible: usize = 6,
    /// First visible index (list scroll).
    first: usize = 0,
    /// FILE matches, owned by the model (freed on the next sync / on deinit
    /// via `freeFileMatches`). Strings, not a `Palette`: the popup is one
    /// column and the paths need no descriptions.
    file_matches: std.ArrayList([]u8) = .empty,
    /// COMMANDS: the matching keys, in list order, materialized once per query
    /// by `recomputeMatches`. The draw reads this instead of re-scanning all
    /// ~99 commands (and their fuzzy tiers) several times per frame.
    /// Keys are static string literals from `commands.commands` — no ownership.
    cmd_keys: std.ArrayList([]const u8) = .empty,
    cmd_cache_valid: bool = false,
    /// ARGUMENT mode: the values the command under the cursor accepts, and
    /// their descriptions (empty when the value is self-explanatory). Slices
    /// point at static tables or at the command table, so nothing is owned.
    arg_values: std.ArrayList([]const u8) = .empty,
    arg_descs: std.ArrayList([]const u8) = .empty,
    /// SNIPPET mode: indices into `Model.snippet_cache`, best match first.
    /// Indices, not copies: the cache owns the strings and outlives the popup.
    snippet_matches: std.ArrayList(usize) = .empty,
    /// EVERY file of the project, walked once and kept (`filesearch.collect`).
    /// The popup is refiltered on every keystroke, so the disk is read once per
    /// `file_pool_ttl_s` and not once per character. A test Model has no `Io`,
    /// so this stays empty there.
    file_pool: std.ArrayList([]u8) = .empty,
    file_pool_ready: bool = false,
    /// Unix seconds of the last walk: the pool is rebuilt when it stales, so a
    /// file created by the agent during the session shows up without a restart.
    file_pool_at: i64 = 0,

    /// Is the current input text a command in progress?
    /// Only offered if there are no spaces yet: "/mod" yes, "/mod x" no.
    pub fn queryFor(text: []const u8) ?struct { prefix_len: usize } {
        if (text.len == 0 or text[0] != '/') return null;
        for (text) |c| {
            if (c == ' ' or c == '\n') return null;
        }
        return .{ .prefix_len = text.len };
    }
};

/// Pure text helpers live in `tui_text.zig`.
const tui_text = @import("tui_text.zig");
pub const allText = tui_text.allText;
pub const rowText = tui_text.rowText;
pub const fileQueryAt = tui_text.fileQueryAt;
pub const snippetQueryAt = tui_text.snippetQueryAt;
pub const startsWithIgnoreCase = tui_text.startsWithIgnoreCase;
pub const commandToken = tui_text.commandToken;

// ── submit ───────────────────────────────────────────────────
/// Sends the input's contents to the agent and clears it (with history).
fn submitInput(self: *Model, ctx: *vxfw.EventContext) !void {
    const raw = std.mem.trim(u8, self.ed.text(), " \t\r\n");
    // A pill is a view of bytes stored aside: the model gets the bytes.
    const expanded: ?[]u8 = expandPastePills(self, ctx.alloc, raw) catch |err| {
        if (std.mem.eql(u8, @errorName(err), "InputTooLong")) inputTooLongRejected(self);
        return;
    };
    defer if (expanded) |e| ctx.alloc.free(e);
    const trimmed: []const u8 = expanded orelse raw;

    // `ask` in free-text mode: Enter ANSWERS, it does not start a new turn.
    //
    // It has to be checked BEFORE the `!cmd` shortcut and the empty check: an
    // empty answer is a legitimate answer ("you decide"), and a free-text
    // answer may legitimately start with `!` ("!what does this do?"). Running
    // the shell shortcut first meant answering a question with such text
    // started a background command instead, while the worker stayed parked
    // waiting for the answer.
    //
    // `askActive()` and not just `askTyping()`: with a FREE-TEXT question open
    // there are no options, so nothing ever set `ask_typing`, and the panel said
    // "type your answer below" while the input box was in normal prompt mode.
    // Typing there started a NEW TURN instead of answering, and the turn got
    // queued behind the worker that was parked waiting for the answer. From
    // outside: the panel asks a question, you answer it, and it ignores you.
    if (self.askAnswerFromInput(trimmed)) {
        self.ed.clear();
        clearPasteBlocks(self);
        resetAutocomplete(self);
        ctx.redraw = true;
        try self.armTick(ctx);
        return;
    }

    // `#note` proposes a durable memory instead of sending a prompt. Checked
    // after the ask answer (a `#` answer IS an answer) and before `!`.
    if (memoryNote(trimmed)) |note| {
        self.ed.clear();
        clearPasteBlocks(self);
        resetAutocomplete(self);
        commands.rememberNote(self, note);
        ctx.redraw = true;
        try self.armTick(ctx);
        return;
    }

    // `!cmd` runs a shell command and puts its output in the context. It is
    // checked before the prompt path because it is NOT a prompt: there is no
    // turn, no model and no worker for the model. The command itself runs on
    // its own thread (see `Model.shell_out`).
    if (trimmed.len > 1 and trimmed[0] == '!') {
        const cmd = std.mem.trim(u8, trimmed[1..], " \t");
        self.ed.clear();
        clearPasteBlocks(self);
        resetAutocomplete(self);
        if (cmd.len == 0) {
            self.pushInfo("! needs a command: !git status");
        } else {
            agent.startShell(self, cmd);
        }
        ctx.redraw = true;
        try self.armTick(ctx);
        return;
    }

    if (trimmed.len == 0) {
        self.ed.clear();
        clearPasteBlocks(self);
        resetAutocomplete(self);
        if (!self.draft_images.isEmpty()) {
            // Enter on an empty box with a staged image is not a message: the
            // model gets bytes and no question. Say the image is still waiting
            // instead of letting it ride on a message nobody typed.
            self.pushInfo("· message is empty — the staged image goes with your next message");
            ctx.redraw = true;
        }
        return;
    }
    if (std.mem.eql(u8, trimmed, "/quit") or std.mem.eql(u8, trimmed, "/exit")) {
        self.ed.clear();
        clearPasteBlocks(self);
        ctx.quit = true;
        return;
    }

    const owned = ctx.alloc.dupe(u8, trimmed) catch return;
    defer ctx.alloc.free(owned);

    // The welcome screen ends with the first prompt: keeping the hero around
    // leaves fragments of it above the answer on short terminals.
    self.dropWelcomeHero();
    // Echo of the user in the history, before dispatching.
    self.pushKind(.user, trimmed);

    // A new message from the user starts a new turn: images read in previous
    // turns do not ride along (short life, not cached between turns).
    self.pending_images.clear(self.allocator);
    // Images the user staged with Ctrl+V DO ride along: they were pasted for
    // this very message.
    if (!self.draft_images.isEmpty()) {
        self.pending_images = self.draft_images;
        self.draft_images = .{};
    }
    // `@shot.png` typed in the prompt becomes a real attachment, not 32 KB of
    // binary inlined as text. Vision is checked here AND at the wire (the
    // answering model can change mid-turn).
    agent.stageImageMentions(self, owned);

    dispatchPrompt(self, owned, trimmed);

    // History keeps what was SENT (pills expanded), not the pill text: a
    // placeholder restored later would have no block behind it.
    self.ed.commitAs(trimmed);
    clearPasteBlocks(self);
    self.savePromptHistory();
    resetAutocomplete(self);
    // A parked draft comes back on its own after a plain submit: the box it
    // was parked from is empty again, and a stash nobody is reminded of is a
    // draft that looks lost.
    _ = self.restoreStashAfterSubmit(trimmed);
    // `/copy` (and any other command) may have queued a clipboard write.
    self.flushCopyPending(ctx);
    ctx.redraw = true;
    try self.armTick(ctx);
}

/// Sends a prompt that came out of the composer.
///
/// A prompt pulled out of the queue for editing re-enters with the turn
/// context it was queued with (mode, scoped bash rules, cmdsubst), because
/// editing the text must not silently change what the turn IS. The one
/// exception is a slash command: once edited into `/…` it is a command again,
/// and it goes through the normal dispatcher.
fn dispatchPrompt(self: *Model, owned: []const u8, trimmed: []const u8) void {
    if (self.queue_edit_ctx) |qc| {
        self.queue_edit_ctx = null;
        if (trimmed.len == 0 or trimmed[0] != '/') {
            agent.startTurn(self, owned, qc.mode, qc.bash_allow_rules, qc.expand_cmdsubst) catch |err| {
                self.pushInfoFmt("error: {t}", .{err});
            };
            return;
        }
    }
    agent.submit(self, owned) catch |err| {
        // `pushInfoFmt` and NOT `allocPrint(ctx.alloc, …) + pushInfoOwned`: the
        // frame arena is reset at the end of the frame and is NOT the model's
        // allocator, so handing its memory to `pushInfoOwned` was two bugs at
        // once — a dangling pointer read by the renderer, and an "Invalid free"
        // on exit because it was freed with the wrong allocator. This is the
        // fifth time that family of bug shows up in this repo.
        self.pushInfoFmt("error: {t}", .{err});
    };
}

// ── input key handler ──────────────────────────────
/// Translates a key into an input edit. Returns true if it consumed it.
/// The keyboard shortcuts, as a picker.
///
/// `?` on an empty input opens it. The reference implementation has a footer
/// hint for it, and the HINT is the discoverability: a binding nobody knows
/// about is a binding nobody presses, and half of ours were written down
/// nowhere until `/help` grew a second block.
pub fn openShortcutsPicker(self: *Model) void {
    const gpa = self.allocator;
    // The LEGEND of the permission glyphs travels with the shortcut list: the
    // footer shows a bare "●" to save twelve columns, and a glyph with no
    // legend is a glyph nobody can read.
    const modes = [_][2][]const u8{
        .{ "○", "build (the default: every write asks)" },
        .{ "◐", "accept-edits (writes go through without asking)" },
        .{ "●", "plan (read-only: every write is refused)" },
        .{ "◉", "bypass (nothing asks)" },
    };
    const n = agent.shortcuts.len + modes.len;
    const items = gpa.alloc(PickerItem, n) catch return;
    // The legend goes FIRST: the picker shows one page, and a legend appended
    // after twenty-odd shortcuts is a legend nobody sees. It is also what the
    // reader needs most — the shortcuts have their own keys printed on screen.
    for (modes, 0..) |m, i| {
        items[i] = .{
            .label = gpa.dupe(u8, m[0]) catch return,
            .desc = gpa.dupe(u8, m[1]) catch return,
        };
    }
    for (agent.shortcuts, 0..) |s, i| {
        // The palette OWNS the labels and frees them when it closes: a literal
        // here is an "Invalid free" on exit.
        items[modes.len + i] = .{
            .label = gpa.dupe(u8, s.key) catch return,
            .desc = gpa.dupe(u8, s.desc) catch return,
        };
    }
    self.openPicker(9, "Keyboard shortcuts", items, onShortcutPick);
}

/// Picking a shortcut does nothing: the list is a REFERENCE, not a menu.
/// The callback exists because the picker's contract is a callback.
fn onShortcutPick(_: *Model, _: u32, _: []const u8) void {}

/// Keybinding helpers live in `tui_keybind.zig`.
const tui_keybind = @import("tui_keybind.zig");
pub const keyToBinding = tui_keybind.keyToBinding;
pub const boundCommand = tui_keybind.boundCommand;

pub fn editorKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key) !bool {
    const k = key;

    // Custom keybindings run here, AFTER every modal had its chance: the
    // global key handler calls editorKey last. A binding executes an existing
    // slash command through the same door the palette uses, so permissions,
    // session writes and the transcript are identical either way.
    if (try boundCommand(self, self.allocator, key)) |command| {
        _ = agent.runPaletteCommand(self, command);
        ctx.redraw = true;
        return true;
    }

    // Inline reverse history search owns its keys while it is open. It runs
    // before vim: in vim normal mode Ctrl+/ must still search, and Esc here
    // means "cancel the search", not "go to normal mode".
    if (self.ed.searchActive()) {
        if (k.matches(vaxis.Key.escape, .{})) {
            self.ed.searchCancel();
            ctx.redraw = true;
            return true;
        }
        if (k.matches(vaxis.Key.backspace, .{})) {
            // Backspace past an empty query leaves the search (the draft
            // comes back), the way erasing a fish search does.
            if (self.ed.searchQuery().len == 0) {
                self.ed.searchCancel();
            } else {
                self.ed.searchBackspace();
            }
            ctx.redraw = true;
            return true;
        }
        if (k.text) |txt| {
            if (txt.len > 0 and !k.mods.ctrl and !k.mods.alt and palette.isPrintableText(txt)) {
                self.ed.searchPush(txt);
                ctx.redraw = true;
                return true;
            }
        }
        // Enter, arrows, Ctrl+J…: keep the match and let the normal handler
        // decide (Enter submits it, arrows move the caret in it).
        self.ed.searchAccept();
        ctx.redraw = true;
    }

    // In-draft find (Ctrl+F with text in the box): the query is typed here,
    // Enter/Shift+Enter walk the matches and move the caret, Esc closes.
    if (self.ed.draftSearchActive()) {
        if (k.matches(vaxis.Key.escape, .{})) {
            self.ed.draftSearchCancel();
            ctx.redraw = true;
            return true;
        }
        if (k.matches(vaxis.Key.backspace, .{})) {
            self.ed.draftSearchBackspace();
            ctx.redraw = true;
            return true;
        }
        if (k.codepoint == vaxis.Key.enter) {
            if (k.mods.shift) self.ed.draftSearchPrev() else self.ed.draftSearchNext();
            ctx.redraw = true;
            return true;
        }
        if (k.text) |txt| {
            if (txt.len > 0 and !k.mods.ctrl and !k.mods.alt and palette.isPrintableText(txt)) {
                self.ed.draftSearchPush(txt);
                ctx.redraw = true;
                return true;
            }
        }
        // Any other key leaves the find and acts normally.
        self.ed.draftSearchCancel();
        ctx.redraw = true;
    }

    // Alt+E: expand the paste pill under the caret into its body (Ctrl+Z puts
    // the pill back). Checked before vim so it also works in normal mode.
    if (k.matches('e', .{ .alt = true })) {
        switch (expandPillAtCursor(self)) {
            .expanded => {
                syncAutocomplete(self);
                ctx.redraw = true;
            },
            .no_pill => self.pushInfo("no paste pill at the caret"),
            .too_large => {
                // It cannot go inline, but it can still be READ: a pill whose
                // body is inaccessible is a pill you have to trust blindly.
                if (pillAtCursor(self)) |hit| {
                    if (self.openPillView(hit.block)) return true;
                }
                self.pushInfo("that paste cannot expand here: the draft around it fills the byte cap");
            },
        }
        return true;
    }

    // Vim mode (35.13 / Phase 13): modal input editing.
    if (self.vim_mode) {
        if (!self.vim_normal) {
            // Insert mode: Esc returns to normal mode.
            if (k.matches(vaxis.Key.escape, .{})) {
                self.vim_normal = true;
                self.vim_pending = 0;
                ctx.redraw = true;
                return true;
            }
        } else {
            // Normal mode: interpret keys as commands (minimal subset).
            const handled = try vimNormalKey(self, ctx, k);
            if (handled) return true;
        }
    }

    // `?` on an EMPTY input opens the shortcut list.
    //
    // Only when the input is empty: a `?` inside a prompt is a question
    // mark, and stealing it would be the kind of shortcut that makes people
    // hate shortcuts.
    //
    // THE CHARACTER IS LOOKED FOR IN `text` AND NOT ONLY IN THE CODEPOINT.
    // The editor inserts printable keys from `key.text`, and with the kitty
    // keyboard protocol the codepoint of a text key is not the character
    // itself. The first version checked the codepoint only, and the key was
    // inserted into the prompt like any other: the unit test opened the
    // picker directly and the pty smoke typed the key and nothing happened.
    // **A test that calls the function is not a test of the key.**
    const is_question = (k.text != null and std.mem.eql(u8, k.text.?, "?")) or k.codepoint == '?';
    if (is_question and !k.mods.ctrl and !k.mods.alt and
        self.ed.text().len == 0 and !self.pal.active and !self.pickerActive())
    {
        openShortcutsPicker(self);
        ctx.redraw = true;
        return true;
    }

    // Enter submits; Shift+Enter / Alt+Enter insert a line break.
    //
    // The codepoint is checked DIRECTLY and not through `key.matches(enter, .{})`,
    // and that is not a style choice. `matches` requires the modifiers to be
    // EXACTLY the ones asked for, so `enter + shift` does NOT match
    // `matches(enter, .{})` — the whole branch was skipped and Shift+Enter did
    // nothing at all. The modifier was checked AGAIN on the next line, which is
    // the only reason the bug survived the reading: both lines look right
    // together.
    //
    // Every other key here is matched by codepoint and then filtered by its own
    // mods, which is the order that works for a key that means two things.
    if (k.codepoint == vaxis.Key.enter) {
        if (k.mods.shift or k.mods.alt) {
            if (self.ed.insertChar('\n')) |_| {} else |err| {
                if (std.mem.eql(u8, @errorName(err), "InputTooLong")) inputTooLongRejected(self);
            }
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        }
        // `\` at the very end continues the line: terminals that cannot
        // report Shift+Enter still get a way to write a newline. Only at the
        // end, so a backslash in the middle of the draft is left alone.
        const t = self.ed.text();
        if (self.ed.cursor == t.len and t.len > 0 and t[t.len - 1] == '\\') {
            self.ed.deleteBefore();
            if (self.ed.insertChar('\n')) |_| {} else |err| {
                if (std.mem.eql(u8, @errorName(err), "InputTooLong")) inputTooLongRejected(self);
            }
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        }
        try submitInput(self, ctx);
        return true;
    }
    // Whole-line editing, in the same language as the review editor.
    // Ctrl+D deletes the line, Ctrl+Shift+D duplicates it, Alt+Up/Down moves it.
    if (k.codepoint == 'd' and k.mods.ctrl) {
        if (k.mods.shift) self.ed.duplicateLine() else self.ed.deleteLine();
        syncAutocomplete(self);
        ctx.redraw = true;
        return true;
    }
    if (k.matches(vaxis.Key.up, .{ .alt = true }) or k.matches(vaxis.Key.up, .{ .alt = true, .shift = true })) {
        self.ed.moveLine(false);
        ctx.redraw = true;
        return true;
    }
    if (k.matches(vaxis.Key.down, .{ .alt = true }) or k.matches(vaxis.Key.down, .{ .alt = true, .shift = true })) {
        self.ed.moveLine(true);
        ctx.redraw = true;
        return true;
    }

    // Ctrl+J also submits (legacy from vaxis's TextField).
    if (k.matches('j', .{ .ctrl = true })) {
        try submitInput(self, ctx);
        return true;
    }

    if (k.matches(vaxis.Key.backspace, .{})) {
        if (k.mods.alt or k.mods.ctrl) {
            self.ed.deleteWordBefore();
        } else {
            self.ed.deleteBefore();
        }
        syncAutocomplete(self);
        ctx.redraw = true;
        return true;
    }
    if (k.matches(vaxis.Key.delete, .{})) {
        // Ctrl/Alt+Delete is the forward twin of Ctrl+Backspace.
        if (k.mods.ctrl or k.mods.alt) self.ed.deleteWordAfter() else self.ed.deleteAfter();
        syncAutocomplete(self);
        ctx.redraw = true;
        return true;
    }
    if (k.matches('d', .{ .ctrl = true })) {
        self.ed.deleteAfter();
        syncAutocomplete(self);
        ctx.redraw = true;
        return true;
    }

    const ctrl = k.mods.ctrl;
    const alt = k.mods.alt;

    // Text undo/redo (49.5). Ctrl+Z is the one every editor teaches; the redo
    // spelling accepts both Ctrl+Shift+Z and a shifted 'Z' from terminals that
    // report the uppercase codepoint.
    if (ctrl and (k.codepoint == 'z' or k.codepoint == 'Z')) {
        const redoing = k.mods.shift;
        const changed = if (redoing) self.ed.redo() else self.ed.undo();
        if (changed) syncAutocomplete(self);
        ctx.redraw = true;
        return true;
    }

    // Cut the selection (Ctrl+X): the clipboard half of selection editing.
    // Ctrl+C is handled globally (it COPIES a selection before it means
    // "clear the draft"), so only the destructive half lives here.
    if (ctrl and k.codepoint == 'x') {
        if (self.ed.selectionRange()) |r| {
            self.setCopyPending(self.ed.text()[r.start..r.end]);
            self.ed.deleteRange(r.start, r.end) catch {};
            syncAutocomplete(self);
        } else {
            // No selection to cut: arm the readline chord. Ctrl+E next
            // opens the external editor (checked in the global handler).
            self.ctrl_x_armed = true;
        }
        ctx.redraw = true;
        return true;
    }

    // Movement. Shift EXTENDS the selection (the anchor is where the caret
    // was); Ctrl/Alt turn left/right into word moves.
    //
    // The old branches required `matches(left, .{})` exactly, i.e. NO
    // modifiers, so the `if (ctrl or alt)` inside them was unreachable and
    // Ctrl+← did nothing at all. Matching the codepoint and then the mods is
    // the only order that works for a key that means several things.
    const shift = k.mods.shift;
    if (k.codepoint == vaxis.Key.left) {
        if (ctrl or alt) {
            if (shift) self.ed.moveWordLeftExtend() else self.ed.moveWordLeft();
        } else {
            if (shift) self.ed.moveLeftExtend() else self.ed.moveLeft();
        }
        ctx.redraw = true;
        return true;
    }
    if (k.codepoint == vaxis.Key.right) {
        if (ctrl or alt) {
            if (shift) self.ed.moveWordRightExtend() else self.ed.moveWordRight();
        } else if (!shift) {
            // At the very end, Right accepts the ghost suggestion instead
            // of doing nothing (there is nowhere to move to).
            if (ghostSuffix(self)) |suffix| {
                self.ed.insert(suffix) catch {};
                syncAutocomplete(self);
            } else {
                self.ed.moveRight();
            }
        } else {
            self.ed.moveRightExtend();
        }
        ctx.redraw = true;
        return true;
    }
    if (k.codepoint == vaxis.Key.up) {
        if (shift) {
            self.ed.moveUpExtend();
            ctx.redraw = true;
            return true;
        }
        // A multiline draft owns its arrows: move between logical lines while
        // there is one above the caret, and browse prompt history only at the
        // top. Before this, a five-line draft could not be navigated without
        // discarding it into the history browser.
        const before = self.ed.cursor;
        self.ed.moveUp();
        if (self.ed.cursor != before) {
            ctx.redraw = true;
            return true;
        }
        if (self.ed.historyPrev()) {
            syncAutocomplete(self);
            ctx.redraw = true;
        }
        return true;
    }
    if (k.codepoint == vaxis.Key.down) {
        if (shift) {
            self.ed.moveDownExtend();
            ctx.redraw = true;
            return true;
        }
        const before = self.ed.cursor;
        self.ed.moveDown();
        if (self.ed.cursor != before) {
            ctx.redraw = true;
            return true;
        }
        if (self.ed.historyNext()) {
            syncAutocomplete(self);
            ctx.redraw = true;
        }
        return true;
    }
    if (k.codepoint == vaxis.Key.home) {
        if (ctrl) {
            if (shift) self.ed.moveToStartExtend() else self.ed.moveToStart();
        } else {
            if (shift) self.ed.moveHomeExtend() else self.ed.moveHome();
        }
        ctx.redraw = true;
        return true;
    }
    if (k.codepoint == vaxis.Key.end) {
        if (ctrl) {
            if (shift) self.ed.moveToEndExtend() else self.ed.moveToEnd();
        } else {
            if (shift) self.ed.moveEndExtend() else self.ed.moveEnd();
        }
        ctx.redraw = true;
        return true;
    }
    if (k.matches('a', .{ .ctrl = true })) {
        self.ed.moveHome();
        ctx.redraw = true;
        return true;
    }
    if (k.matches('e', .{ .ctrl = true })) {
        self.ed.moveEnd();
        ctx.redraw = true;
        return true;
    }
    // PgUp/PgDn inside a multiline draft (the global scroll branch leaves
    // them here). The composer window is bottom-anchored to the caret, so
    // paging the caret is paging the view.
    if (k.codepoint == vaxis.Key.page_up) {
        const rows = @max(1, self.input_rows);
        if (shift) self.ed.movePageUpExtend(rows) else self.ed.movePageUp(rows);
        ctx.redraw = true;
        return true;
    }
    if (k.codepoint == vaxis.Key.page_down) {
        const rows = @max(1, self.input_rows);
        if (shift) self.ed.movePageDownExtend(rows) else self.ed.movePageDown(rows);
        ctx.redraw = true;
        return true;
    }

    // Whole-line deletion
    if (k.matches('u', .{ .ctrl = true })) {
        self.ed.deleteToStart();
        syncAutocomplete(self);
        ctx.redraw = true;
        return true;
    }
    if (k.matches('k', .{ .ctrl = true })) {
        self.ed.deleteToEnd();
        syncAutocomplete(self);
        ctx.redraw = true;
        return true;
    }
    if (k.matches('w', .{ .ctrl = true })) {
        self.ed.deleteWordBefore();
        syncAutocomplete(self);
        ctx.redraw = true;
        return true;
    }

    // Any other printable character (key.text decodes UTF-8).
    if (k.text) |txt| {
        // Same hole as the palette: a terminal reply (kitty `CSI 13;129;3u`,
        // an SGR mouse report) reaches this path as key text with control
        // bytes inside, and the composer would insert the sequence into the
        // prompt — which then goes to the model. Only printable text enters.
        if (txt.len > 0 and !ctrl and palette.isPrintableText(txt)) {
            if (self.ed.insert(txt)) |_| {} else |err| {
                if (std.mem.eql(u8, @errorName(err), "InputTooLong")) inputTooLongRejected(self);
            }
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        }
    }
    return false;
}

/// Opens/updates the autocompletion based on what is in the input.
pub fn syncAutocomplete(self: *Model) void {
    // Every edit is a NEW query, so the list starts at its best match.
    //
    // The selection used to survive an edit: type `/mo`, arrow down to `/mode`,
    // then keep typing, and the highlight stayed on whatever item now happened
    // to hold that index — Enter accepted a command the user had not looked at.
    // The arrows do not come through here, so browsing with them still keeps
    // the selection where the reader put it.
    self.ac.sel = 0;
    self.ac.first = 0;

    // Esc dismissed the popup for THIS text. Re-opening it on the very next
    // keystroke made Esc look broken; a different token clears the suppression.
    const text = self.ed.text();
    if (self.ac_suppressed_token) |suppressed| {
        // Appending to the same token is still the same dismissed intent;
        // deleting back past it (or replacing it) is a fresh one.
        if (std.mem.startsWith(u8, text, suppressed)) {
            setAcMode(self, .none, 0);
            return;
        }
        self.allocator.free(suppressed);
        self.ac_suppressed_token = null;
    }

    if (Autocomplete.queryFor(text)) |q| {
        setAcMode(self, .command, q.prefix_len);
        recomputeMatches(self);
        return;
    }
    // `@path`: completes file paths, cursor at the end of the token.
    //
    // Offered from ANYWHERE in the input (mid-sentence too), which is how the
    // user actually types it: "revisa @src/a" — and the token is whatever
    // follows the LAST `@` up to the cursor. Empty token (just typed `@` or
    // nothing after it) offers the directory listing of `.`: the popup is also
    // the DISCOVERY UI for "what files can I mention?".
    if (fileQueryAt(self.ed.text(), self.ed.cursor)) |q| {
        setAcMode(self, .file, q.token_start);
        refreshFileMatches(self, q.token);
        recomputeMatches(self);
        return;
    }
    // `/command <arg>`: complete the argument from what the command accepts.
    if (argumentQuery(self)) |q| {
        setAcMode(self, .argument, q.start);
        refreshArgumentMatches(self, q);
        recomputeMatches(self);
        return;
    }
    // `:name`: personal snippets. Last, so it never steals a `/` or `@` token.
    if (snippetQueryAt(self.ed.text(), self.ed.cursor)) |q| {
        refreshSnippetCache(self);
        setAcMode(self, .snippet, q.token_start);
        rebuildSnippetMatches(self, q.name);
        recomputeMatches(self);
        return;
    }
    setAcMode(self, .none, 0);
}

/// How long the snippet files are trusted. Short on purpose: edit
/// snippets.json, type again, and the change is there.
const snippet_ttl_s: i64 = 5;

fn refreshSnippetCache(self: *Model) void {
    if (!self.io_ready) return;
    const now = std.Io.Timestamp.now(self.io, .real).toSeconds();
    if (self.snippet_cache_ready and now -| self.snippet_cache_at < snippet_ttl_s) return;
    self.snippet_cache.deinit(self.allocator);
    const root = agent.project_info.root() orelse agent.project_info.cwd();
    self.snippet_cache = snippets.load(self.allocator, self.io, self.environ, root) catch .{};
    self.snippet_cache_ready = true;
    self.snippet_cache_at = now;
}

/// The popup list for `query`: names starting with it first, then the ones
/// that merely contain it (the same ladder as the command popup).
fn rebuildSnippetMatches(self: *Model, query: []const u8) void {
    self.ac.snippet_matches.clearRetainingCapacity();
    for (self.snippet_cache.items, 0..) |e, i| {
        if (startsWithIgnoreCase(e.name, query)) self.ac.snippet_matches.append(self.allocator, i) catch {};
    }
    if (query.len == 0) return;
    for (self.snippet_cache.items, 0..) |e, i| {
        if (startsWithIgnoreCase(e.name, query)) continue;
        if (containsIgnoreCase(e.name, query)) self.ac.snippet_matches.append(self.allocator, i) catch {};
    }
}

/// First line of a snippet, for the popup's description column.
fn snippetFirstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..end];
}

/// A command argument being typed: `/mode pl` → cmd `/mode`, prefix `pl`,
/// replacing the token at `start`, argument index 0.
const ArgQuery = struct {
    cmd: []const u8,
    index: usize,
    start: usize,
    prefix: []const u8,
};

/// Enumerable arguments of the commands that have them. The table is the ONE
/// source: the parser in commands.zig accepts these exact words, and a value
/// offered here that it rejects would be a completion that completes into an
/// error message.
const ArgSource = struct { cmd: []const u8, values: []const []const u8 };
const arg_sources = [_]ArgSource{
    .{ .cmd = "/effort", .values = &.{ "none", "minimal", "low", "medium", "high", "xhigh" } },
    .{ .cmd = "/mode", .values = &.{ "build", "accept-edits", "plan", "bypass" } },
    .{ .cmd = "/output", .values = &.{ "compact", "clean", "verbose" } },
    .{ .cmd = "/view", .values = &.{ "normal", "focus", "flow", "review" } },
    .{ .cmd = "/compact", .values = &.{ "off", "elide", "full", "now" } },
    .{ .cmd = "/style", .values = &.{ "default", "explanatory", "learning", "off" } },
    .{ .cmd = "/hunk", .values = &.{ "next", "prev" } },
    .{ .cmd = "/file", .values = &.{ "list", "show", "next", "prev", "copy", "open" } },
    .{ .cmd = "/inspect", .values = &.{ "overview", "context", "git", "session" } },
    .{ .cmd = "/plugin", .values = &.{ "list", "search", "install", "remove", "info", "enable", "disable" } },
    .{ .cmd = "/remote", .values = &.{ "status", "list", "pull", "push", "sync" } },
    .{ .cmd = "/bg", .values = &.{ "list", "kill", "killall" } },
    .{ .cmd = "/keybinds", .values = &.{ "list", "set", "reset" } },
    .{ .cmd = "/memory", .values = &.{ "list", "pending", "approve" } },
    .{ .cmd = "/listening", .values = &.{ "view", "clear" } },
    .{ .cmd = "/diff", .values = &.{ "view", "next", "prev" } },
    .{ .cmd = "/diff-color", .values = &.{ "default", "daltonized" } },
    .{ .cmd = "/dots", .values = &.{ "on", "off" } },
    .{ .cmd = "/ask", .values = &.{ "on", "off" } },
};

/// The argument token under the cursor, when the input is `/cmd <token>` with
/// the cursor at the very end. Completion in the middle of a token would
/// replace a prefix and glue the value to the rest of the word; the end is
/// where typing happens.
fn argumentQuery(self: *Model) ?ArgQuery {
    const text = self.ed.text();
    const cursor = @min(self.ed.cursor, text.len);
    if (cursor != text.len) return null;
    if (text.len == 0 or text[0] != '/') return null;
    if (std.mem.indexOfScalar(u8, text, '\n') != null) return null;
    const sp = std.mem.indexOfScalar(u8, text, ' ') orelse return null;
    const cmd = text[0..sp];
    if (cmd.len < 2) return null;
    var start = sp + 1;
    var i = sp + 1;
    while (i < cursor) : (i += 1) {
        if (text[i] == ' ') start = i + 1;
    }
    var index: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text[sp + 1 .. start], ' ');
    while (it.next()) |_| index += 1;
    return .{ .cmd = cmd, .index = index, .start = start, .prefix = text[start..cursor] };
}

fn collectArgumentCandidates(self: *Model, cmd: []const u8, index: usize) void {
    if (index == 0) {
        for (arg_sources) |src| {
            if (!std.mem.eql(u8, src.cmd, cmd)) continue;
            for (src.values) |v| {
                self.ac.arg_values.append(self.allocator, v) catch return;
                self.ac.arg_descs.append(self.allocator, "") catch return;
            }
            return;
        }
        return;
    }
    // Second argument: the keybind command takes a key and then a command.
    if (index == 1 and std.mem.eql(u8, cmd, "/keybinds")) {
        var i: usize = 0;
        while (agent.commandAt(i)) |c| : (i += 1) {
            self.ac.arg_values.append(self.allocator, c.key) catch return;
            self.ac.arg_descs.append(self.allocator, c.desc) catch return;
        }
    }
}

/// Keeps the candidates matching `prefix`; returns how many survived. The
/// tables are small, so the filter is in place with a write index.
fn filterArgumentMatches(self: *Model, prefix: []const u8, substring: bool) bool {
    var w: usize = 0;
    var i: usize = 0;
    while (i < self.ac.arg_values.items.len) : (i += 1) {
        const v = self.ac.arg_values.items[i];
        const hit = if (substring) containsIgnoreCase(v, prefix) else startsWithIgnoreCase(v, prefix);
        if (!hit) continue;
        self.ac.arg_values.items[w] = v;
        self.ac.arg_descs.items[w] = self.ac.arg_descs.items[i];
        w += 1;
    }
    self.ac.arg_values.shrinkRetainingCapacity(w);
    self.ac.arg_descs.shrinkRetainingCapacity(w);
    return w > 0;
}

fn refreshArgumentMatches(self: *Model, q: ArgQuery) void {
    self.ac.arg_values.clearRetainingCapacity();
    self.ac.arg_descs.clearRetainingCapacity();
    collectArgumentCandidates(self, q.cmd, q.index);
    if (filterArgumentMatches(self, q.prefix, false)) return;
    // No value STARTS with the prefix: fall back to a substring, the same
    // ladder the command popup uses.
    self.ac.arg_values.clearRetainingCapacity();
    self.ac.arg_descs.clearRetainingCapacity();
    collectArgumentCandidates(self, q.cmd, q.index);
    _ = filterArgumentMatches(self, q.prefix, true);
}

/// Esc on the popup: remember the text so the next keystroke does not
/// immediately re-open it.
pub fn dismissAutocomplete(self: *Model) void {
    if (self.ac_suppressed_token) |old| self.allocator.free(old);
    self.ac_suppressed_token = self.allocator.dupe(u8, self.ed.text()) catch null;
    setAcMode(self, .none, 0);
}

/// Minimal vim normal-mode handling for the input editor (35.13).
/// Clears every transient bit of vim state. Esc and mode changes must not
/// leave a half-entered count, operator or visual selection behind.
fn vimReset(self: *Model) void {
    self.vim_pending = 0;
    self.vim_pending2 = 0;
    self.vim_count = 0;
    self.vim_visual = false;
}

fn vimYankRange(self: *Model, start: usize, end: usize) void {
    const text = self.ed.text();
    if (start >= end or end > text.len) return;
    const n = @min(end - start, self.vim_register.len);
    @memcpy(self.vim_register[0..n], text[start..end][0..n]);
    self.vim_register_len = n;
    // A named register gets the same text: `"a` applies to THIS op only.
    if (self.vim_reg_name >= 'a' and self.vim_reg_name <= 'z') {
        const r = self.vim_reg_name - 'a';
        const nn = @min(n, self.vim_named[r].len);
        @memcpy(self.vim_named[r][0..nn], text[start..end][0..nn]);
        self.vim_named_len[r] = nn;
        self.vim_reg_name = 0;
    }
    // A yank is a COPY: it goes to the system clipboard too (OSC 52), not
    // only to the in-process register. `d`/`x` yank before deleting, so a
    // deleted line is recoverable outside zode as well.
    self.setCopyPending(text[start..end]);
}

fn vimDeleteRange(self: *Model, start: usize, end: usize, dot: u8, count: usize) void {
    vimYankRange(self, start, end);
    self.ed.deleteRange(start, end) catch return;
    self.vim_dot = dot;
    self.vim_dot_count = count;
}

/// The range a vim text object covers at the cursor, or null. `modifier` is
/// 'i' (inner) or 'a' (around); `obj` is the object key (`w`, `"`, `(`, …).
fn vimObjectRange(self: *Model, modifier: u8, obj: u8) ?struct { start: usize, end: usize } {
    const text = self.ed.text();
    const cur = self.ed.cursor;

    if (obj == 'w') {
        // The editor already knows words (and graphemes): reuse it, then put
        // the cursor back where it was.
        self.ed.selectWordAt(cur);
        const sel = self.ed.selectionRange();
        self.ed.setCursor(cur);
        const r = sel orelse return null;
        var start = r.start;
        var end = r.end;
        if (modifier == 'a') {
            // `aw` takes the trailing blanks, or the leading ones at the end
            // of the line.
            while (end < text.len and (text[end] == ' ' or text[end] == '\t')) end += 1;
            if (end == r.end) {
                while (start > 0 and (text[start - 1] == ' ' or text[start - 1] == '\t')) start -= 1;
            }
        }
        return .{ .start = start, .end = end };
    }

    if (obj == '"' or obj == '\'' or obj == '`') {
        // Quotes pair within the LINE, like vim.
        var line_start = cur;
        while (line_start > 0 and text[line_start - 1] != '\n') line_start -= 1;
        var line_end = cur;
        while (line_end < text.len and text[line_end] != '\n') line_end += 1;
        var open: ?usize = null;
        var i = line_start;
        while (i < line_end) : (i += 1) {
            if (text[i] != obj) continue;
            if (open == null) {
                open = i;
            } else {
                if (open.? <= cur and cur <= i) {
                    return .{
                        .start = if (modifier == 'i') open.? + 1 else open.?,
                        .end = if (modifier == 'i') i else i + 1,
                    };
                }
                open = null;
            }
        }
        return null;
    }

    const pair: ?struct { open: u8, close: u8 } = switch (obj) {
        '(', ')', 'b' => .{ .open = '(', .close = ')' },
        '[', ']' => .{ .open = '[', .close = ']' },
        '{', '}', 'B' => .{ .open = '{', .close = '}' },
        '<', '>' => .{ .open = '<', .close = '>' },
        else => null,
    };
    const pr = pair orelse return null;
    // Nearest enclosing pair, counting nesting. The scan starts one past the
    // cursor so a cursor ON the bracket still finds it.
    var depth: isize = 0;
    var i: usize = @min(cur + 1, text.len);
    var open_pos: ?usize = null;
    while (i > 0) {
        i -= 1;
        if (text[i] == pr.close) depth += 1;
        if (text[i] == pr.open) {
            if (depth == 0) {
                open_pos = i;
                break;
            }
            depth -= 1;
        }
    }
    const op = open_pos orelse return null;
    depth = 0;
    var j = op + 1;
    while (j < text.len) : (j += 1) {
        if (text[j] == pr.open) depth += 1;
        if (text[j] == pr.close) {
            if (depth == 0) {
                if (modifier == 'i') return .{ .start = op + 1, .end = j };
                return .{ .start = op, .end = j + 1 };
            }
            depth -= 1;
        }
    }
    return null;
}

/// Runs an operator (`d`, `y`, `c`) over a text object. `c` leaves the editor
/// in insert mode, like vim.
fn vimApplyObject(self: *Model, ctx: *vxfw.EventContext, op: u8, modifier: u8, obj: u8) !bool {
    const r = vimObjectRange(self, modifier, obj) orelse return false;
    vimYankRange(self, r.start, r.end);
    if (op == 'd' or op == 'c') {
        self.ed.deleteRange(r.start, r.end) catch {};
        // Repeat with the SAME object: `.` after `diw` deletes the next word,
        // not a whole line.
        self.vim_dot = 'o';
        self.vim_dot_op = op;
        self.vim_dot_mod = modifier;
        self.vim_dot_obj = obj;
        self.vim_dot_count = 1;
    }
    if (op == 'c') self.vim_normal = false;
    syncAutocomplete(self);
    ctx.redraw = true;
    return true;
}

/// Repeats a motion `count` times. `vim_count` is a prefix, not a mode: a 0
/// prefix means "once", exactly like every other vim.
fn vimRepeatMotion(self: *Model, key: u8, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        switch (key) {
            'h' => self.ed.moveLeft(),
            'l' => self.ed.moveRight(),
            'j' => self.ed.moveDown(),
            'k' => self.ed.moveUp(),
            'w' => self.ed.moveWordRight(),
            'b' => self.ed.moveWordLeft(),
            else => return,
        }
    }
}

fn vimNormalKey(self: *Model, ctx: *vxfw.EventContext, k: vaxis.Key) !bool {
    // Allow Ctrl combos to fall through to normal handling when not a vim command.
    if (k.mods.ctrl) {
        vimReset(self);
        return false;
    }
    // Special keys
    if (k.matches(vaxis.Key.escape, .{})) {
        vimReset(self);
        ctx.redraw = true;
        return true;
    }
    if (k.codepoint == vaxis.Key.enter) {
        if (self.vim_pending == 0) {
            try submitInput(self, ctx);
            return true;
        }
        vimReset(self);
        return false;
    }
    if (k.matches(vaxis.Key.backspace, .{}) or k.matches(vaxis.Key.left, .{})) {
        self.ed.moveLeft();
        vimReset(self);
        ctx.redraw = true;
        return true;
    }
    if (k.matches(vaxis.Key.right, .{})) {
        self.ed.moveRight();
        vimReset(self);
        ctx.redraw = true;
        return true;
    }
    if (k.matches(vaxis.Key.up, .{})) {
        self.ed.moveUp();
        vimReset(self);
        ctx.redraw = true;
        return true;
    }
    if (k.matches(vaxis.Key.down, .{})) {
        self.ed.moveDown();
        vimReset(self);
        ctx.redraw = true;
        return true;
    }

    const txt = k.text orelse {
        vimReset(self);
        return false;
    };
    if (txt.len != 1) return false;
    const c = txt[0];

    // A count prefix. Digits never form a command on their own.
    if (c >= '0' and c <= '9') {
        self.vim_count = self.vim_count * 10 + (c - '0');
        ctx.redraw = true;
        return true;
    }
    const count: usize = if (self.vim_count == 0) 1 else self.vim_count;

    // Visual mode: motions extend the selection from the anchor; d/x/y act on
    // the whole range and p is not meaningful here.
    if (self.vim_visual) {
        switch (c) {
            'h', 'l', 'j', 'k', 'w', 'b' => {
                vimRepeatMotion(self, c, count);
                self.vim_count = 0;
                ctx.redraw = true;
                return true;
            },
            '0' => self.ed.moveHome(),
            '$' => self.ed.moveEnd(),
            'G' => self.ed.moveToEnd(),
            'd', 'x', 'y' => {
                const a = @min(self.vim_visual_anchor, self.ed.cursor);
                const b = @max(self.vim_visual_anchor, self.ed.cursor);
                vimYankRange(self, a, b);
                if (c != 'y' and b > a) {
                    self.ed.deleteRange(a, b) catch {};
                    self.vim_dot = 'x';
                    self.vim_dot_count = 1;
                }
                vimReset(self);
                syncAutocomplete(self);
                ctx.redraw = true;
                return true;
            },
            else => {
                vimReset(self);
                return false;
            },
        }
        self.vim_count = 0;
        ctx.redraw = true;
        return true;
    }

    // Register prefix: `"a` applies to the next yank/delete/paste.
    if (self.vim_pending == '"') {
        self.vim_pending = 0;
        if (c >= 'a' and c <= 'z') {
            self.vim_reg_name = c;
            ctx.redraw = true;
            return true;
        }
        return false;
    }

    // Pending 'y' (yy, yiw, yi"): yank the whole line INCLUDING its newline,
    // so `p` pastes a real new line rather than gluing text to the current one.
    if (self.vim_pending == 'y') {
        if (self.vim_pending2 == 0 and (c == 'i' or c == 'a')) {
            self.vim_pending2 = c;
            return true;
        }
        if (self.vim_pending2 != 0) {
            const mod = self.vim_pending2;
            vimReset(self);
            return try vimApplyObject(self, ctx, 'y', mod, c);
        }
        vimReset(self);
        if (c != 'y') return false;
        const s = self.ed.text();
        var ls = self.ed.cursor;
        while (ls > 0 and s[ls - 1] != '\n') ls -= 1;
        var le = ls;
        while (le < s.len and s[le] != '\n') le += 1;
        if (le < s.len) le += 1;
        vimYankRange(self, ls, le);
        self.vim_dot = 'y';
        self.vim_dot_count = 1;
        return true;
    }
    // Pending 'g' (gg)
    if (self.vim_pending == 'g') {
        vimReset(self);
        if (c == 'g') {
            self.ed.moveToStart();
            ctx.redraw = true;
            return true;
        }
        return false;
    }
    // Pending 'd' (dd, dw, db, d$, diw, di")
    if (self.vim_pending == 'd') {
        if (self.vim_pending2 == 0 and (c == 'i' or c == 'a')) {
            self.vim_pending2 = c;
            return true;
        }
        if (self.vim_pending2 != 0) {
            const mod = self.vim_pending2;
            vimReset(self);
            return try vimApplyObject(self, ctx, 'd', mod, c);
        }
        vimReset(self);
        if (c == 'd') {
            // delete current logical line
            const s = self.ed.text();
            var ls = self.ed.cursor;
            while (ls > 0 and s[ls - 1] != '\n') ls -= 1;
            var le = self.ed.cursor;
            while (le < s.len and s[le] != '\n') le += 1;
            if (le < s.len and s[le] == '\n') le += 1; // include newline
            vimYankRange(self, ls, le);
            self.vim_dot = 'd';
            self.vim_dot_count = 1;
            if (le > ls) self.ed.deleteRange(ls, le) catch {};
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        } else if (c == 'w') {
            const start = self.ed.cursor;
            self.ed.moveWordRight();
            const end = self.ed.cursor;
            self.ed.cursor = start;
            if (end > start) self.ed.deleteRange(start, end) catch {};
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        } else if (c == 'b') {
            self.ed.deleteWordBefore();
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        } else if (c == '$') {
            self.ed.deleteToEnd();
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        }
        return false;
    }

    // Pending 'c' (change): `cc`, `cw`, `ciw`, `ci"`, `ci(` … Delete the
    // range, then leave the editor in insert mode so you type the replacement.
    if (self.vim_pending == 'c') {
        if (self.vim_pending2 == 0 and (c == 'i' or c == 'a')) {
            self.vim_pending2 = c;
            return true;
        }
        if (self.vim_pending2 != 0) {
            const mod = self.vim_pending2;
            vimReset(self);
            return try vimApplyObject(self, ctx, 'c', mod, c);
        }
        vimReset(self);
        if (c == 'c') {
            const s = self.ed.text();
            var ls = self.ed.cursor;
            while (ls > 0 and s[ls - 1] != '\n') ls -= 1;
            var le = self.ed.cursor;
            while (le < s.len and s[le] != '\n') le += 1;
            vimYankRange(self, ls, le);
            if (le > ls) self.ed.deleteRange(ls, le) catch {};
        } else if (c == 'w') {
            const start = self.ed.cursor;
            self.ed.moveWordRight();
            const end = self.ed.cursor;
            self.ed.cursor = start;
            vimYankRange(self, start, end);
            if (end > start) self.ed.deleteRange(start, end) catch {};
        } else {
            return false;
        }
        self.vim_normal = false; // insert mode
        syncAutocomplete(self);
        ctx.redraw = true;
        return true;
    }

    switch (c) {
        'h', 'l', 'j', 'k', 'w', 'b' => {
            vimRepeatMotion(self, c, count);
            self.vim_count = 0;
            ctx.redraw = true;
            return true;
        },
        '0' => {
            self.ed.moveHome();
            ctx.redraw = true;
            return true;
        },
        '$' => {
            self.ed.moveEnd();
            ctx.redraw = true;
            return true;
        },
        'G' => {
            self.ed.moveToEnd();
            ctx.redraw = true;
            return true;
        },
        'g' => {
            self.vim_pending = 'g';
            ctx.redraw = true;
            return true;
        },
        'd' => {
            self.vim_pending = 'd';
            ctx.redraw = true;
            return true;
        },
        'y' => {
            self.vim_pending = 'y';
            ctx.redraw = true;
            return true;
        },
        '"' => {
            self.vim_pending = '"';
            ctx.redraw = true;
            return true;
        },
        'x' => {
            var i: usize = 0;
            while (i < count) : (i += 1) {
                const pos = self.ed.cursor;
                const end = if (pos < self.ed.text().len) self.ed.graphemeEndAt(pos) else pos;
                vimDeleteRange(self, pos, end, 'x', count);
            }
            self.vim_count = 0;
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        },
        'D' => {
            const pos = self.ed.cursor;
            vimDeleteRange(self, pos, self.ed.text().len, 'D', count);
            self.vim_count = 0;
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        },
        'v' => {
            // Enter visual mode with the cursor as the anchor.
            self.vim_visual = true;
            self.vim_visual_anchor = self.ed.cursor;
            self.vim_count = 0;
            ctx.redraw = true;
            return true;
        },
        'p' => {
            // `"ap` pastes register a and makes it the unnamed one (vim's
            // behaviour), so `.` repeats what was actually pasted.
            if (self.vim_reg_name >= 'a' and self.vim_reg_name <= 'z') {
                const r = self.vim_reg_name - 'a';
                if (self.vim_named_len[r] > 0) {
                    const named = self.vim_named[r][0..self.vim_named_len[r]];
                    @memcpy(self.vim_register[0..named.len], named);
                    self.vim_register_len = named.len;
                }
                self.vim_reg_name = 0;
            }
            if (self.vim_register_len > 0) {
                vimRepeatMotion(self, 'l', 1);
                self.ed.insert(self.vim_register[0..self.vim_register_len]) catch {};
                self.vim_dot = 'p';
                self.vim_dot_count = 1;
            }
            self.vim_count = 0;
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        },
        '.' => {
            const dot = self.vim_dot;
            const n = self.vim_dot_count;
            if (dot == 'x') {
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    const pos = self.ed.cursor;
                    const end = if (pos < self.ed.text().len) self.ed.graphemeEndAt(pos) else pos;
                    vimDeleteRange(self, pos, end, 'x', n);
                }
            } else if (dot == 'D') {
                const pos = self.ed.cursor;
                vimDeleteRange(self, pos, self.ed.text().len, 'D', n);
            } else if (dot == 'p' and self.vim_register_len > 0) {
                vimRepeatMotion(self, 'l', 1);
                self.ed.insert(self.vim_register[0..self.vim_register_len]) catch {};
            } else if (dot == 'o' and self.vim_dot_obj != 0) {
                _ = try vimApplyObject(self, ctx, self.vim_dot_op, self.vim_dot_mod, self.vim_dot_obj);
            } else if (dot == 'd') {
                var i: usize = 0;
                while (i < n) : (i += 1) self.ed.deleteLine();
            }
            self.vim_count = 0;
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        },
        '/' => {
            self.openTranscriptSearch();
            ctx.redraw = true;
            return true;
        },
        'n' => {
            if (self.search_has_query or self.search_matches.items.len > 0) {
                _ = self.transcriptSearchNext(true);
                ctx.redraw = true;
                return true;
            }
        },
        'N' => {
            if (self.search_has_query or self.search_matches.items.len > 0) {
                _ = self.transcriptSearchNext(false);
                ctx.redraw = true;
                return true;
            }
        },
        'c' => {
            if (self.message_target_para) |_| {
                if (self.targetedMessageText()) |text| {
                    commands.copyTargetedText(self, text);
                } else {
                    self.pushInfo("Nothing to copy");
                }
                self.clearMessageTarget();
                ctx.redraw = true;
                return true;
            }
            // No message targeted: `c` is vim's change operator (`cc`, `ciw`,
            // `ci"`…).
            self.vim_pending = 'c';
            ctx.redraw = true;
            return true;
        },
        'i' => {
            self.vim_normal = false;
            vimReset(self);
            ctx.redraw = true;
            return true;
        },
        'I' => {
            self.ed.moveHome();
            self.vim_normal = false;
            vimReset(self);
            ctx.redraw = true;
            return true;
        },
        'a' => {
            self.ed.moveRight();
            self.vim_normal = false;
            vimReset(self);
            ctx.redraw = true;
            return true;
        },
        'A' => {
            self.ed.moveEnd();
            self.vim_normal = false;
            vimReset(self);
            ctx.redraw = true;
            return true;
        },
        'o' => {
            self.ed.moveEnd();
            if (self.ed.insertChar('\n')) |_| {} else |_| {}
            self.vim_normal = false;
            vimReset(self);
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        },
        'O' => {
            const s = self.ed.text();
            var ls = self.ed.cursor;
            while (ls > 0 and s[ls - 1] != '\n') ls -= 1;
            self.ed.setCursor(ls);
            if (self.ed.insertChar('\n')) |_| {} else |_| {}
            self.ed.setCursor(ls);
            self.vim_normal = false;
            vimReset(self);
            syncAutocomplete(self);
            ctx.redraw = true;
            return true;
        },
        else => {},
    }
    vimReset(self);
    return false;
}

/// Switches the popup's mode, freeing the previous mode's data. Every field
/// change goes through here so no mode leaves state behind.
pub fn setAcMode(self: *Model, mode: Autocomplete.Mode, prefix_len: usize) void {
    if (self.ac.mode == .file and mode != .file) freeFileMatches(self);
    self.ac.active = mode != .none;
    self.ac.mode = mode;
    self.ac.prefix_len = prefix_len;
    self.ac.cmd_cache_valid = false;
    if (!self.ac.active) {
        self.ac.sel = 0;
        self.ac.first = 0;
    }
}

fn freeFileMatches(self: *Model) void {
    for (self.ac.file_matches.items) |f| self.allocator.free(f);
    self.ac.file_matches.clearRetainingCapacity();
}

fn freeFilePool(self: *Model) void {
    for (self.ac.file_pool.items) |p| self.allocator.free(p);
    self.ac.file_pool.clearRetainingCapacity();
    self.ac.file_pool_ready = false;
}

/// Reset autocomplete without leaking file_matches / file_pool. The old
/// `self.ac = .{}` discarded owned strings without freeing them.
pub fn resetAutocomplete(self: *Model) void {
    if (self.ac_suppressed_token) |t| {
        self.allocator.free(t);
        self.ac_suppressed_token = null;
    }
    freeFileMatches(self);
    freeFilePool(self);
    self.ac.active = false;
    self.ac.mode = .none;
    self.ac.prefix_len = 0;
    self.ac.cmd_cache_valid = false;
    self.ac.sel = 0;
    self.ac.first = 0;
    self.ac.snippet_matches.clearRetainingCapacity();
}

/// How long the project file pool is trusted before it is walked again.
///
/// Long enough that typing a path never costs a walk, short enough that a file
/// the agent just created shows up while you are still in the same session.
const file_pool_ttl_s: i64 = 10;

/// How many scored matches the popup keeps. More than the rows it can show, so
/// scrolling within the list still works, and few enough that the per-keystroke
/// refilter stays in the microseconds.
const file_matches_max: usize = 40;

/// Walks the project ONCE per `file_pool_ttl_s` and keeps every path.
///
/// This is what makes `@` a project-wide search instead of a directory listing:
/// the old version read one directory per keystroke, so `@tui` said "nothing"
/// unless you happened to be in `src/`, and `@src/lib/fuzzy` was four
/// keystrokes of drilling. One walk and one fuzzy pass answer both.
fn ensureFilePool(self: *Model) void {
    if (!self.io_ready) return;
    const now = std.Io.Timestamp.now(self.io, .real).toSeconds();
    if (self.ac.file_pool_ready and now - self.ac.file_pool_at <= file_pool_ttl_s) return;
    freeFilePool(self);
    filesearch.collect(self.allocator, self.io, ".", &self.ac.file_pool, filesearch.default_cap);
    // Shallow first, so a bare `@` opens on the files you are most likely to
    // mean instead of whatever `readdir` returned.
    filesearch.sortShallowFirst(self.ac.file_pool.items);
    self.ac.file_pool_ready = true;
    self.ac.file_pool_at = now;
}

/// Refills the matches for the `@token` being typed: fuzzy over the whole
/// project, best score first.
///
/// The query is the token as typed, `/` included, so `src/edi` and `edi` both
/// reach `src/lib/editor.zig`: the separator is a word boundary to `fuzzy`, and
/// nothing has to be split into "directory" and "name" here.
fn refreshFileMatches(self: *Model, token: []const u8) void {
    freeFileMatches(self);
    if (!self.io_ready) return;
    ensureFilePool(self);
    if (self.ac.file_pool.items.len == 0) return;

    const pool = self.ac.file_pool.items;
    if (token.len == 0) {
        // A bare `@`: the first `file_matches_max` of the pool, already shallow
        // first. Ranked would mean scoring 20 000 paths for a query of nothing.
        for (pool[0..@min(pool.len, file_matches_max)]) |p| {
            const copy = self.allocator.dupe(u8, p) catch continue;
            self.ac.file_matches.append(self.allocator, copy) catch self.allocator.free(copy);
        }
        return;
    }

    const scored = fuzzy.rank(self.allocator, token, pool) catch return;
    defer self.allocator.free(scored);
    for (scored[0..@min(scored.len, file_matches_max)]) |s| {
        const copy = self.allocator.dupe(u8, pool[s.index]) catch continue;
        self.ac.file_matches.append(self.allocator, copy) catch self.allocator.free(copy);
    }
}

/// Recomputes how many items match and where the selection is.
pub fn recomputeMatches(self: *Model) void {
    if (self.ac.mode == .command) rebuildCommandMatches(self);
    const n = matchCount(self);
    if (n == 0) {
        self.ac.active = false;
        return;
    }
    if (self.ac.sel >= n) self.ac.sel = n - 1;
    if (self.ac.sel < self.ac.first) self.ac.first = self.ac.sel;
    if (self.ac.sel >= self.ac.first + self.ac.max_visible) {
        self.ac.first = self.ac.sel - self.ac.max_visible + 1;
    }
}

/// The prefix being completed, depending on the mode. COMMANDS: what follows
/// the `/`. FILES: the token after the `@` (empty when just typed).
pub fn acPrefix(self: *const Model) ?[]const u8 {
    const text = self.ed.text();
    return switch (self.ac.mode) {
        // `prefix_len == 0` means a bare `/`, which is a real query (every
        // command matches it); for FILES it means the `@` is the FIRST character
        // of the input, which is the normal way to mention a file. The guard used
        // to be shared and it made `@needle` at the start of a line query "" —
        // every candidate matched, and the popup highlighted nothing.
        .command => if (self.ac.prefix_len == 0 or self.ac.prefix_len > text.len)
            null
        else
            text[1..self.ac.prefix_len],
        .file => blk: {
            // The token runs to the cursor, like `fileQueryAt` saw it.
            const end = @min(self.ed.cursor, text.len);
            if (end <= self.ac.prefix_len) break :blk "";
            break :blk text[self.ac.prefix_len + 1 .. end];
        },
        .argument => blk: {
            const end = @min(self.ed.cursor, text.len);
            if (end <= self.ac.prefix_len) break :blk "";
            break :blk text[self.ac.prefix_len..end];
        },
        // The name, without the ':'.
        .snippet => blk: {
            const end = @min(self.ed.cursor, text.len);
            if (end <= self.ac.prefix_len + 1) break :blk "";
            break :blk text[self.ac.prefix_len + 1 .. end];
        },
        .none => null,
    };
}

/// How well a command answers the query, as a rank the list is built from.
///
///   0  the NAME starts with it                    (`/mo` → `/model`)
///   1  the name contains it                       (`del` → `/submodel`)
///   2  the name holds it as a SUBSEQUENCE         (`cp` → `/copy`)
///   3  only the DESCRIPTION contains it           (`always` → `/allowlist`)
///   4  no match
///
/// Rank 3 exists because the popup said it was a search and behaved like a
/// completion: a word the user remembers from a description matched nothing.
/// It is a FALLBACK, and that detail is the whole design: with descriptions in
/// the same pass as names, `/mod` returned thirteen commands — the three
/// `/mod*` ones buried in ten that merely mention "model" — and a filter that
/// returns half the table is a filter that does not filter.
///
/// Rank 2 is the same subsequence matcher the palettes use (`lib/fuzzy.zig`,
/// window and all), so the popup answers the abbreviations the modal answers.
fn commandTier(c: anytype, q: []const u8) u8 {
    const token = commandToken(c.key);
    if (startsWithIgnoreCase(token, q)) return 0;
    if (containsIgnoreCase(token, q)) return 1;
    var buf: [64]u32 = undefined;
    if (fuzzy.matchPositions(token, q, &buf) != null) return 2;
    if (containsIgnoreCase(c.desc, q)) return 3;
    return 4;
}

/// Is the description tier the only one with hits? Then — and only then — it is
/// shown: "always" finds `/allowlist`, "mod" stays the three names it names.
fn commandDescTierOn(q: []const u8) bool {
    var i: usize = 0;
    while (agent.commandAt(i)) |c| : (i += 1) {
        if (commandTier(c, q) < 3) return false;
    }
    return true;
}

/// Materialize the command matches once for the current query. Four ranks,
/// one pass over the command table per rank; the old draw did this several
/// TIMES per frame (once for the count, once per visible row's label, and once
/// more for `desc_on` inside each of those calls).
fn rebuildCommandMatches(self: *Model) void {
    self.ac.cmd_keys.clearRetainingCapacity();
    self.ac.cmd_cache_valid = true;
    const prefix = acPrefix(self) orelse return;
    const desc_on = commandDescTierOn(prefix);
    var rank: u8 = 0;
    while (rank < 4) : (rank += 1) {
        if (rank == 3 and !desc_on) break;
        var i: usize = 0;
        while (agent.commandAt(i)) |c| : (i += 1) {
            if (commandTier(c, prefix) != rank) continue;
            self.ac.cmd_keys.append(self.allocator, c.key) catch continue;
        }
    }
}

fn ensureCommandMatches(self: *Model) void {
    if (!self.ac.cmd_cache_valid) rebuildCommandMatches(self);
}

/// Number of items matching the current prefix.
pub fn matchCount(self: *Model) usize {
    switch (self.ac.mode) {
        .command => {
            ensureCommandMatches(self);
            return self.ac.cmd_keys.items.len;
        },
        .file => return self.ac.file_matches.items.len,
        .argument => return self.ac.arg_values.items.len,
        .snippet => return self.ac.snippet_matches.items.len,
        .none => return 0,
    }
}

/// The label of match number `n` (in list order). COMMANDS: the full command
/// line. FILES: the path, with a leading `@` so the row shows the mention as
/// the user will read it.
pub fn matchLabel(self: *Model, n: usize) ?[]const u8 {
    return switch (self.ac.mode) {
        .command => blk: {
            ensureCommandMatches(self);
            if (n >= self.ac.cmd_keys.items.len) break :blk null;
            break :blk self.ac.cmd_keys.items[n];
        },
        .file => blk: {
            if (n >= self.ac.file_matches.items.len) break :blk null;
            break :blk self.ac.file_matches.items[n];
        },
        .argument => blk: {
            if (n >= self.ac.arg_values.items.len) break :blk null;
            break :blk self.ac.arg_values.items[n];
        },
        .snippet => blk: {
            if (n >= self.ac.snippet_matches.items.len) break :blk null;
            break :blk self.snippet_cache.items[self.ac.snippet_matches.items[n]].name;
        },
        .none => null,
    };
}

/// The replacement text for accepting match `n`: commands keep their full
/// `key`, files come back as `@path` (the mention form, which is what the
/// scanner understands).
/// Accepts the highlighted command: replaces the prefix with the full command.
/// Is what is typed in the input exactly the highlighted command?
///
/// This is the "nothing to complete" case: then Enter must submit, not rewrite
/// the same thing with a trailing space.
pub fn isExactMatch(self: *Model) bool {
    if (!self.ac.active) return false;
    // ARGUMENT: the token typed is already one of the accepted values, so
    // Enter should send it instead of rewriting it with a trailing space.
    if (self.ac.mode == .argument) {
        const text = self.ed.text();
        const start = @min(self.ac.prefix_len, text.len);
        const tok = std.mem.trim(u8, text[start..], " \t\r\n");
        for (self.ac.arg_values.items) |v| {
            if (std.mem.eql(u8, tok, v)) return true;
        }
        return false;
    }
    if (self.ac.mode != .command) return false;
    const typed = std.mem.trim(u8, self.ed.text(), " \t\r\n");
    if (typed.len == 0) return false;
    // Compared against ALL the commands, not just the highlighted one —
    // builtins AND the user's own (`commandAt` walks both), so Enter on a
    // completed `/review` submits instead of re-completing.
    //
    // Comparing only with the highlighted one broke "/model": another command
    // sorted first in the popup, so it was not an exact match and Enter
    // completed to THAT one. Now: if what is typed IS a command it is sent as-is; if it is
    // partial ("mod"), it is completed.
    var ac_i: usize = 0;
    while (agent.commandAt(ac_i)) |c| : (ac_i += 1) {
        if (std.mem.eql(u8, typed, c.key)) return true;
    }
    return false;
}

pub fn acceptAutocomplete(self: *Model) bool {
    if (!self.ac.active) return false;
    // The replacement covers ONLY the token being completed (the whole input
    // for commands, the `@token` for files), so accepting mid-sentence keeps
    // the sentence.
    const repl = switch (self.ac.mode) {
        // Commands replace the WHOLE input (the popup is only open while the
        // input is exactly a bare `/token`).
        .command => {
            const cmd = matchLabel(self, self.ac.sel) orelse return false;
            const full = std.fmt.allocPrint(self.allocator, "{s} ", .{cmd}) catch return false;
            defer self.allocator.free(full);
            self.ed.replaceRange(0, self.ed.text().len, full, full.len) catch return false;
            resetAutocomplete(self);
            return true;
        },
        .file => blk: {
            const path = matchLabel(self, self.ac.sel) orelse return false;
            // The trailing space ends the mention. Without it the next word
            // glued itself to the path (`@src/a.zigy` was one token to
            // `mentions.scan`, and the file looked missing).
            break :blk std.fmt.allocPrint(self.allocator, "@{s} ", .{path}) catch return false;
        },
        .argument => blk: {
            const value = matchLabel(self, self.ac.sel) orelse return false;
            break :blk std.fmt.allocPrint(self.allocator, "{s} ", .{value}) catch return false;
        },
        .snippet => blk: {
            if (self.ac.sel >= self.ac.snippet_matches.items.len) return false;
            const e = self.snippet_cache.items[self.ac.snippet_matches.items[self.ac.sel]];
            break :blk std.fmt.allocPrint(self.allocator, "{s}", .{e.text}) catch return false;
        },
        .none => return false,
    };
    // Free the composed `@path` either way: `insert` copies into the editor.
    defer self.allocator.free(repl);
    const text = self.ed.text();
    const start = self.ac.prefix_len;
    const end = @min(self.ed.cursor, text.len);
    if (start > end or start > text.len) return false;
    self.ed.replaceRange(start, end, repl, start + repl.len) catch return false;
    // A file mention ends the token: close the popup (it reopens on the next
    // keystroke if the text still qualifies).
    resetAutocomplete(self);
    return true;
}

/// Names the byte cap in a clear message: what the limit is, how many bytes
/// are already typed, and what to do. The buffer was not modified by the
/// rejected edit, so the message is accurate at paint time.
fn inputTooLongRejected(self: *Model) void {
    const text_len = self.ed.text().len;
    const msg = std.mem.print(&self.input_err_buf, "Input too long: {d}-byte cap, {d} bytes already typed. Shorten the text and resend.", .{ ed.max_bytes, text_len }) catch {
        self.input_err = "Input too long: shorten the text.";
        self.input_too_long = true;
        return;
    };
    self.input_err = msg;
    self.input_too_long = true;
}

/// One insert path for every bulk text that lands in the input: an OSC-52
/// `.paste` event and an aggregated bracketed paste both come through here, so
/// the modals keep their guard and the cap keeps its message.
///
/// A paste big enough to drown the composer is stored aside and only its pill
/// goes into the editor (see `PasteBlock`); the full bytes are put back at
/// submit time.
pub fn insertIntoInput(self: *Model, data: []const u8) void {
    if (data.len == 0) return;
    if (self.pickerActive() or self.permActive() or self.pill_view_active) return;
    // A paste during a search belongs to the draft, not to the query: keep
    // the previewed text and leave the search first.
    if (self.ed.searchActive()) self.ed.searchAccept();
    if (self.ed.draftSearchActive()) self.ed.draftSearchCancel();
    var pill_buf: [48]u8 = undefined;
    const shown: []const u8 = if (storePasteBlock(self, data)) |b|
        pastePill(&pill_buf, b.id, b.lines)
    else
        data;
    if (self.ed.insert(shown)) |_| {
        self.input_too_long = false;
        self.input_err = "";
    } else |err| {
        if (std.mem.eql(u8, @errorName(err), "InputTooLong")) inputTooLongRejected(self);
    }
    syncAutocomplete(self);
}

/// Stores a large paste and returns the pill that stands for it. `null` (the
/// paste went inline) when it is small, short, or memory ran out.
fn storePasteBlock(self: *Model, data: []const u8) ?struct { id: u32, lines: usize } {
    if (data.len < paste_pill_min_bytes) return null;
    // A pill is an EDITING aid, not a way around the send cap. A body that
    // alone could never be sent goes inline instead, so the editor rejects it
    // NOW with the honest "input too long" note rather than a pill that fails
    // at submit with no way back.
    if (data.len + 64 > ed.max_bytes) return null;
    var lines: usize = 1;
    for (data) |c| {
        if (c == '\n') lines += 1;
    }
    if (lines < paste_pill_min_lines) return null;
    // The draft's pills together cannot exceed what one message could send.
    var held: usize = 0;
    for (self.paste_blocks.items) |b| held += b.text.len;
    if (held + data.len > paste_blocks_max_bytes) return null;
    const copy = self.allocator.dupe(u8, data) catch return null;
    const id = self.paste_next_id;
    self.paste_blocks.append(self.allocator, .{ .id = id, .text = copy, .lines = lines }) catch {
        self.allocator.free(copy);
        return null;
    };
    self.paste_next_id +%= 1;
    if (self.paste_next_id == 0) self.paste_next_id = 1;
    return .{ .id = id, .lines = lines };
}

/// Frees the pill bodies. The draft they belonged to is gone (sent, cleared or
/// discarded), so keeping them would only leak.
pub fn clearPasteBlocks(self: *Model) void {
    for (self.paste_blocks.items) |b| self.allocator.free(b.text);
    self.paste_blocks.clearRetainingCapacity();
}

/// Has any pill body been stored?
fn hasPasteBlocks(self: *const Model) bool {
    return self.paste_blocks.items.len > 0;
}

/// Replaces every pill found in `text` with its body. Returns `null` when
/// there is nothing to expand, so the caller keeps using the zero-copy slice.
/// The caller owns (and frees with `alloc`) a non-null result.
///
/// The expanded length is checked against the editor cap: a pill makes a big
/// paste cheap to EDIT, not unbounded to SEND.
pub fn expandPastePills(self: *Model, alloc: std.mem.Allocator, text: []const u8) !?[]u8 {
    if (!hasPasteBlocks(self)) return null;
    // First pass: does any pill actually appear? A stale block list must not
    // allocate a copy of every submitted prompt.
    var any = false;
    outer: for (self.paste_blocks.items) |b| {
        var pb: [48]u8 = undefined;
        const pill = pastePill(&pb, b.id, b.lines);
        if (pill.len > 0 and std.mem.indexOf(u8, text, pill) != null) {
            any = true;
            break :outer;
        }
    }
    if (!any) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        var matched = false;
        for (self.paste_blocks.items) |b| {
            var pb: [48]u8 = undefined;
            const pill = pastePill(&pb, b.id, b.lines);
            if (pill.len == 0 or !std.mem.startsWith(u8, text[i..], pill)) continue;
            if (out.items.len + b.text.len > ed.max_bytes) return error.InputTooLong;
            try out.appendSlice(alloc, b.text);
            i += pill.len;
            matched = true;
            break;
        }
        if (!matched) {
            try out.append(alloc, text[i]);
            i += 1;
        }
    }
    // The pill check above bounds each block, but the text around it adds up:
    // the final size is what the rest of the app assumes is capped.
    if (out.items.len > ed.max_bytes) return error.InputTooLong;
    return try out.toOwnedSlice(alloc);
}

/// What happened when the caret asked to expand a pill.
pub const PillExpand = enum { expanded, no_pill, too_large };

/// The pill the caret is in, if any: byte range in the editor and the index of
/// its block. One scan shared by the Alt+E action and the hint that advertises
/// it, so the hint can never point at something Alt+E would not expand.
pub fn pillAtCursor(self: *Model) ?struct { start: usize, end: usize, block: usize } {
    const text = self.ed.text();
    const cur = @min(self.ed.cursor, text.len);
    var start: ?usize = null;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "[Pasted #")) |s| {
        if (s > cur) break;
        const close = std.mem.indexOfScalarPos(u8, text, s, ']') orelse break;
        if (cur <= close + 1) start = s;
        i = close + 1;
    }
    const s = start orelse return null;
    const close = std.mem.indexOfScalarPos(u8, text, s, ']') orelse return null;
    const pill = text[s .. close + 1];
    for (self.paste_blocks.items, 0..) |b, idx| {
        var pb: [48]u8 = undefined;
        if (!std.mem.eql(u8, pastePill(&pb, b.id, b.lines), pill)) continue;
        return .{ .start = s, .end = close + 1, .block = idx };
    }
    return null;
}

/// Expands the paste pill under the caret into its body, as ONE undo step, so
/// Ctrl+Z puts the pill back. The block stays stored: expanding is a peek you
/// can edit, not a commit.
pub fn expandPillAtCursor(self: *Model) PillExpand {
    const hit = pillAtCursor(self) orelse return .no_pill;
    const b = self.paste_blocks.items[hit.block];
    self.ed.replaceRange(hit.start, hit.end, b.text, hit.start + b.text.len) catch return .too_large;
    return .expanded;
}

/// Column-tracking emitter for one composer row: every `emit` continues where
/// the previous one stopped and never paints past `max_w`.
const RowPaint = struct {
    p: *Painter,
    row: u16,
    x: u16,
    left: u16,

    fn emit(self: *RowPaint, bytes: []const u8, style: vaxis.Style) void {
        if (self.left == 0 or bytes.len == 0) return;
        const nx = self.p.putClipped(self.x, self.row, bytes, self.left, style);
        self.left -|= nx - self.x;
        self.x = nx;
    }
};

/// Case-insensitive `needle` in `hay` starting at `from`. The editor's own
/// helper is private to that module; this one keeps the same ASCII rule.
fn indexOfIgnoreCase(hay: []const u8, needle: []const u8, from: usize) ?usize {
    if (needle.len == 0 or needle.len > hay.len) return null;
    var i = from;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Paints one composer row while the in-draft find is open: every occurrence
/// of the query is highlighted. Matches are searched in the WHOLE editor text
/// and clipped to the row, so a match that wraps across rows is highlighted in
/// each row it touches instead of vanishing at the wrap.
fn paintComposerRowFind(
    p: *Painter,
    col: u16,
    row: u16,
    bytes: []const u8,
    row_off: usize,
    max_w: u16,
    base: vaxis.Style,
    hit: vaxis.Style,
    ed_text: []const u8,
    text_off: usize,
    q: []const u8,
) void {
    var rp = RowPaint{ .p = p, .row = row, .x = col, .left = max_w };
    if (bytes.len == 0) return;
    const row_end = row_off + bytes.len;
    // Where the editor text sits inside this row (staged image tags may come
    // before it).
    const ed_begin = @max(row_off, text_off);
    const ed_end = @min(row_end, text_off + ed_text.len);
    if (ed_begin > row_off) rp.emit(bytes[0 .. ed_begin - row_off], base);
    if (ed_end <= ed_begin) {
        if (row_end > ed_begin) rp.emit(bytes[ed_begin - row_off ..], base);
        return;
    }
    const lo = ed_begin - text_off;
    const hi = ed_end - text_off;
    var at: usize = ed_begin - row_off;
    // Start one query-length early so a match beginning in the previous row
    // is still found and clipped here.
    var pos: usize = lo -| (q.len - 1);
    while (pos < hi) {
        const m = indexOfIgnoreCase(ed_text, q, pos) orelse break;
        if (m >= hi) break;
        const me = m + q.len;
        const vs = @max(m, lo);
        const ve = @min(me, hi);
        if (ve > vs) {
            const rel: usize = vs + text_off - row_off;
            if (rel > at) rp.emit(bytes[at..rel], base);
            const rend: usize = ve + text_off - row_off;
            rp.emit(bytes[rel..rend], hit);
            at = rend;
        }
        pos = if (me > pos) me else pos + 1;
    }
    if (at < bytes.len) rp.emit(bytes[at..], base);
}

fn hardLineCount(text: []const u8) usize {
    var n: usize = 1;
    for (text) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}

/// Fades whatever is under a modal: the dialog is the only thing at full
/// strength. Every painted cell keeps its content and loses emphasis.
fn dimBackdrop(p: *Painter) void {
    var r: u16 = 0;
    while (r < p.height) : (r += 1) {
        var c: u16 = 0;
        while (c < p.width) : (c += 1) {
            var cell = p.surface.readCell(c, r);
            if (cell.char.grapheme.len == 0) continue;
            cell.style.dim = true;
            p.surface.writeCell(c, r, cell);
        }
    }
}

/// Paints one composer row with the selected range emphasized. `row_off` and
/// the selection are in the same composed-text coordinates.
/// Column of byte offset `pos` inside the row `piece`, measured with the same
/// `Measurer` the wrap used.
fn columnWithin(text: []const u8, piece: ed.Row, pos: usize, meas: ed.Measurer) u16 {
    var col: u16 = 0;
    var i = piece.offset;
    const stop = @min(pos, piece.offset + piece.bytes.len);
    while (i < stop) {
        const st = meas.s(text, i);
        col += st.cols;
        i = st.end;
    }
    return col;
}

fn paintComposerRowSel(
    p: *Painter,
    col: u16,
    row: u16,
    bytes: []const u8,
    row_off: usize,
    max_w: u16,
    base: vaxis.Style,
    sel_style: vaxis.Style,
    sel_start: usize,
    sel_end: usize,
) void {
    var rp = RowPaint{ .p = p, .row = row, .x = col, .left = max_w };
    if (bytes.len == 0) return;
    const from = @max(row_off, sel_start);
    const to = @min(row_off + bytes.len, sel_end);
    if (from >= to) {
        rp.emit(bytes, base);
        return;
    }
    const a = from - row_off;
    const b = to - row_off;
    rp.emit(bytes[0..a], base);
    rp.emit(bytes[a..b], sel_style);
    rp.emit(bytes[b..], base);
}

/// Paints one composer row, giving paste pills their own colour. The token is
/// generated by the app, so a lexical match is exact enough: `[Pasted #…]`
/// typed by hand gets the same paint, which is honest because it is the same
/// text (and expands to nothing, since no block is behind it).
fn paintComposerRow(
    p: *Painter,
    col: u16,
    row: u16,
    bytes: []const u8,
    max_w: u16,
    base: vaxis.Style,
    pill: vaxis.Style,
) void {
    var x = col;
    var left = max_w;
    var i: usize = 0;
    while (i < bytes.len and left > 0) {
        const pill_at = std.mem.indexOfPos(u8, bytes, i, "[Pasted #");
        const plain_end = pill_at orelse bytes.len;
        if (plain_end > i) {
            const nx = p.putClipped(x, row, bytes[i..plain_end], left, base);
            left -|= nx - x;
            x = nx;
            i = plain_end;
            continue;
        }
        // At a pill: paint it whole (or as much as fits) in its own style.
        const close = std.mem.indexOfScalarPos(u8, bytes, i, ']') orelse bytes.len;
        const end = @min(close + 1, bytes.len);
        const nx = p.putClipped(x, row, bytes[i..end], left, pill);
        left -|= nx - x;
        x = nx;
        i = end;
    }
}

/// Accumulates one key event that arrived between `paste_start` and
/// `paste_end`. The bytes of a paste reach us as ordinary keys, so the only
/// thing to decide per key is which text it carries: `key.text` when the
/// terminal reports it, the codepoint otherwise, and Enter as a newline.
pub fn capturePasteKey(self: *Model, k: vaxis.Key) void {
    // A newline inside a paste reaches us twice over: terminals that report
    // Enter send the enter codepoint, and the raw 0x0A byte of a multi-line
    // selection is parsed as Ctrl+J (vaxis Parser: `0x0A => 'j' + ctrl`).
    // Both mean a line break HERE — during a paste there is no hand to press
    // the key.
    if (k.codepoint == vaxis.Key.enter or
        (k.codepoint == 'j' and k.mods.ctrl and (k.text == null or k.text.?.len == 0)))
    {
        self.paste_buf.append(self.allocator, '\n') catch {};
        return;
    }
    // A raw 0x09 arrives from vaxis as Ctrl+I with no `text`, so the printable
    // branch below dropped it: pasting indented code silently removed every
    // leading tab. Inside a paste Ctrl+I is a TAB, never a keybinding.
    if (k.codepoint == 'i' and k.mods.ctrl) {
        self.paste_buf.append(self.allocator, '\t') catch {};
        return;
    }
    if (k.text) |txt| {
        // Same rule as the composer and the palette: a terminal reply that
        // arrives as key text carries control bytes, and a paste is not the
        // place to let them in either. Tabs are handled above.
        if (txt.len > 0 and !k.mods.ctrl and palette.isPrintableText(txt)) {
            self.paste_buf.appendSlice(self.allocator, txt) catch {};
        }
        return;
    }
    if (!k.mods.ctrl and !k.mods.alt and k.codepoint >= 32) {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(k.codepoint), &buf) catch return;
        self.paste_buf.appendSlice(self.allocator, buf[0..n]) catch {};
    }
}

// ── root widget handlers ─────────────────────────────────


// ── drawing helpers ────────────────────────────────────────
/// Called on the FIRST frame only, from `tui`, when `ZODE_DBG_BOOT` is set.
///
/// The first `drawFn` IS the first paint: it is the first thing of ours that runs
/// after vaxis has queried the terminal, so it is the moment the user sees a window
/// with something in it. Measuring after `app.run` instead — which is where this
/// mark started — measures when the user QUIT, and it printed "first paint" on a
/// line whose number was the length of the session.
pub fn firstPaintMark() void {
    const env = agent.environ_global orelse return;
    const on = env.get("ZODE_DBG_BOOT") orelse return;
    if (on.len == 0 or std.mem.eql(u8, on, "0")) return;
    agent.bootMark("first frame drawn");
}



/// Copy toast: small rounded box in the top-right corner that appears for
/// ~2 seconds after the user copies selected text to the clipboard.
pub fn drawCopyToast(p: *Painter, width: u16, height: u16, text: []const u8) void {
    if (width < 10 or height < 4) return;
    const pad: u16 = 2;
    const text_w: u16 = if (text.len > 40) 40 else @intCast(text.len);
    const toast_w: u16 = @min(@max(text_w + 4, 20), width - 2 * pad);
    const toast_h: u16 = 3;
    const toast_x: u16 = width - toast_w - pad;
    const toast_y: u16 = pad;

    drawRoundedBox(p, toast_x, toast_y, toast_w, toast_h, theme.code_bg, theme.line_bright);

    // Text, centered.
    const text_x: u16 = toast_x + (toast_w - text_w) / 2;
    _ = p.putText(text_x, toast_y + 1, text, theme.ink);
}

/// Wrap-to-lines shared by the toast painter and its height measure:
/// by COLUMNS and graphemes, breaking at spaces when there is one.
/// Returns the line count (≤3, the toast's cap).
fn wrapToastLines(p: *Painter, text: []const u8, inner_w: u16, lines: *[3][]const u8) usize {
    var line_count: usize = 0;
    var rest = text;
    while (rest.len > 0 and line_count < lines.len) {
        var cols: u16 = 0;
        var cut: usize = 0;
        var last_space: ?usize = null;
        var it = vaxis.unicode.graphemeIterator(rest);
        while (it.next()) |g| {
            const b = g.bytes(rest);
            const gw = p.measure(b);
            if (cols + gw > inner_w) break;
            cols += gw;
            cut += b.len;
            if (b.len == 1 and b[0] == ' ') last_space = cut;
        }
        if (cut == 0) break;
        var take = cut;
        if (cut < rest.len) {
            if (last_space) |sp| take = sp;
        }
        lines[line_count] = rest[0..take];
        line_count += 1;
        rest = rest[take..];
        while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
    }
    return line_count;
}

/// Rows a toast for `text` would consume (0 = nothing would be drawn).
/// The bottom-anchored stack measures first, then paints.
pub fn notificationToastHeight(p: *Painter, width: u16, text: []const u8) u16 {
    if (width < 10) return 0;
    const avail: u16 = width -| 4;
    const toast_w: u16 = @min(avail, 66);
    if (toast_w < 12) return 0;
    var lines: [3][]const u8 = undefined;
    const n = wrapToastLines(p, text, toast_w - 6, &lines);
    if (n == 0) return 0;
    return @intCast(n + 2);
}

/// 33.9: transient notification toast, absolutely positioned at (top-right, y).
///
/// The text is WRAPPED (up to three lines) instead of cut at a fixed column,
/// and every toast is the same width: a message clipped mid-sentence ("That
/// model was from another provider; /model picks one from") reads as a
/// rendering bug, and a stack of differently-sized boxes reads as debris
/// instead of a stack. Returns the rows consumed (0 = nothing was drawn).
pub fn drawNotificationToast(p: *Painter, width: u16, height: u16, text: []const u8, tone: Notification.Tone, y: u16) u16 {
    if (width < 10 or height < 4) return 0;
    const pad: u16 = 2;
    const avail: u16 = width -| 2 * pad;
    const toast_w: u16 = @min(avail, 66);
    if (toast_w < 12) return 0;
    const inner_w: u16 = toast_w - 6;

    var lines: [3][]const u8 = undefined;
    const line_count = wrapToastLines(p, text, inner_w, &lines);
    if (line_count == 0) return 0;
    const rest_nonempty = blk: {
        // Ellipsis rule: more text remains past the third wrapped line.
        // Recompute the remainder the same way the wrap consumed it.
        var rest = text;
        for (lines[0..line_count]) |ln| {
            rest = rest[ln.len..];
            while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
        }
        break :blk rest.len > 0;
    };
    // There is more text than the three lines can hold: say so on the last one
    // instead of silently dropping it.
    var last_line_buf: [96]u8 = undefined;
    if (rest_nonempty) {
        const last = lines[line_count - 1];
        const n = @min(last.len, last_line_buf.len - 3);
        @memcpy(last_line_buf[0..n], last[0..n]);
        @memcpy(last_line_buf[n .. n + 3], "\u{2026}");
        lines[line_count - 1] = last_line_buf[0 .. n + 3];
    }

    const toast_h: u16 = @intCast(line_count + 2);
    if (y + toast_h > height) return 0;
    const toast_x: u16 = width -| toast_w -| pad;

    drawRoundedBox(p, toast_x, y, toast_w, toast_h, theme.code_bg, theme.line_bright);

    // A structured tone glyph, then left-aligned text. No severity is sniffed
    // out of the rendered string.
    const glyph: []const u8 = switch (tone) {
        .info => "·",
        .ok => "✓",
        .warn => "!",
        .err => "✗",
    };
    const glyph_style: vaxis.Style = switch (tone) {
        .info => theme.hint,
        .ok => theme.ok,
        .warn => theme.warn,
        .err => theme.err,
    };
    _ = p.putClipped(toast_x + 2, y + 1, glyph, 2, glyph_style);
    for (lines[0..line_count], 0..) |line, i| {
        _ = p.putClipped(toast_x + 4, y + 1 + @as(u16, @intCast(i)), line, inner_w, theme.ink);
    }
    return toast_h;
}

/// The prompt. No box, no borders, no top rule of its own: the hairline above
/// already separates the conversation from what you type, and a box around the
/// input was three rows for a statement the rule makes in one.
///
/// What the box DID carry — a visual anchor for "you are here" — is now a
/// single accent bar in the left margin, one cell tall per input row. It is
/// the only green in the bottom third of the screen and it is always where the
/// caret is, which is the entire job.
///
/// The terminal cursor is anchored at the real editor position.
/// The ghost completion for the current draft: the newest history entry
/// that starts with exactly what is typed, or null. Only at the very end of
/// the buffer with nothing selected — anywhere else a suggestion would be
/// painted over text the user is about to edit. `ZODE_GHOST=0` disables it.
pub fn ghostSuffix(self: *Model) ?[]const u8 {
    if (self.environ) |env| {
        if (env.get("ZODE_GHOST")) |v| if (std.mem.eql(u8, v, "0")) return null;
    }
    const text = self.ed.text();
    if (text.len == 0 or self.ed.cursor != text.len) return null;
    if (self.ed.selectionRange() != null) return null;
    var i: usize = self.ed.history.items.len;
    while (i > 0) {
        i -= 1;
        const h = self.ed.history.items[i];
        if (h.len > text.len and std.mem.startsWith(u8, h, text)) return h[text.len..];
    }
    return null;
}

pub fn drawInput(
    p: *Painter,
    surface: *vxfw.Surface,
    self: *Model,
    top: u16,
    width: u16,
    input_h: u16,
    hint_row: u16,
    bar_style: vaxis.Style,
) void {
    if (top >= p.height or width < 6) return;

    // The well is the TEXT rows only.
    //
    // It used to be the text rows PLUS the footer's row, with the mascot
    // inside the same sunken surface and under the same accent bar. On screen
    // that read as one block: the `▌›` of the prompt and the `▌( o o )` of the
    // mascot looked like the input had two parts, and the mascot looked like
    // something you could type into.
    //
    // The mascot is the STATE, and the state is not the input. It now lives on
    // its own row BELOW the well, on the terminal's background: the input
    // block ends, and under it there is the line that says what the app is
    // doing.
    const well_h: u16 = input_h;

    // The input rows are CLEARED every frame, on the terminal's own background.
    //
    // They used to be filled with `well_bg` so the composer read as a sunken
    // surface. On a black terminal that fill is a second black that does not
    // match the first: the composer, the transcript and the empty rows between
    // them came out as three shades of almost-black, which is what the user
    // meant by "the background changed color, it is not the terminal's black".
    // The accent bar and the prompt glyph already say "this is the input"; a
    // panel colour under them was saying it twice and wrong.
    // Zero extra rows: the clear lives inside the rows the input already owns.
    {
        var i: u16 = 0;
        while (i < well_h and top + i < p.height) : (i += 1) {
            p.fillRange(1, width, top + i, " ", .{});
        }
    }

    // The accent bar: one cell per well row, in the left margin. `▌` and NOT
    // `│`: a half-block is the "here" mark in every editor and a pipe reads as
    // a border. Color changes with state: normal=input_bar, busy=brand, ask=warn.
    // The caret is dimmed when the window does not have focus: typing here does
    // nothing until the window is focused again, and the reader should see that.
    {
        var bs = bar_style;
        // Shell mode recolors the bar too, not only the glyph: the whole
        // composer says "Enter runs a command", at a glance, before a word
        // is read.
        if (self.ed.text().len > 0 and self.ed.text()[0] == '!') bs = theme.warn;
        if (!self.focused) bs.dim = true;
        var i: u16 = 0;
        while (i < well_h and top + i < p.height) : (i += 1) {
            p.putStable(0, top + i, "▌", 1, bs);
        }
    }

    // Prompt and text start at columns 1 and 3 respectively; keeping the same
    // width in layout and paint prevents clipping a final grapheme.
    // In ask-answer mode (question open, input is the answer field), show a
    // distinct prompt glyph to distinguish from normal prompt.
    // When the input starts with `!` (shell-out mode), the prompt is colored
    // differently so the user can see at a glance that Enter will run a shell
    // command rather than start a turn.
    const in_ask_answer = self.askActive();
    const bang_cmd = self.ed.text().len > 0 and self.ed.text()[0] == '!';
    const prompt_glyph = if (in_ask_answer) "? " else if (bang_cmd) "! " else "› ";
    const prompt_fg = if (in_ask_answer)
        theme.warn.fg
    else if (bang_cmd)
        theme.warn.fg
    else
        theme.input_prompt.fg;
    const prompt_style: vaxis.Style = .{
        .bold = true,
        .fg = prompt_fg,
    };
    _ = p.putText(1, top, prompt_glyph, prompt_style);
    const ed_w: u16 = if (width > 4) width - 4 else 1;
    const meas = editorMeasurer(p);

    // Rows, not lines: the text is wrapped HERE, with the same wrap the box was
    // sized with. It used to be split on `\n` only and each line handed to
    // `putText`, which clips at the TERMINAL edge: a 200-character prompt made an
    // eight-row box with all the text in one row running off the right, and
    // everything past the border was dropped without a word.
    //
    // The text is painted WHOLE. It used to be elided with `… +N more` once it
    // passed 400 bytes — a guard meant for huge pastes that also caught anyone
    // typing a normal paragraph. The box grew from the full text while the row
    // was wrapped from the ELIDED copy, so the composer ended up taller than
    // its text and the caret was hidden outright: from the user's side the
    // input "broke" mid-sentence and cut itself like a paste. The wrap already
    // knows how to scroll (bottom-anchored, `↑ N more` on the rule), so there
    // is nothing to elide.
    const disp_text = self.ed.text();

    // The staged images announce themselves HERE, as `[name]` tags on a row of
    // their own above the text: an image that lives only in the outgoing
    // message and nowhere on your screen is an image you forget you attached,
    // and then you wonder what the model is looking at.
    var tags: std.ArrayList(u8) = .empty;
    var tag_count: usize = 0;
    {
        self.appendImageTags(&tags, p.arena);
        tag_count = self.draft_images.len;
    }
    const tag_text: []const u8 = if (tag_count == 0) "" else tags.items;
    var disp_all: []const u8 = disp_text;
    if (tag_count > 0) {
        const sep: []const u8 = if (disp_text.len > 0) "\n" else "";
        disp_all = std.mem.concat(p.arena, u8, &.{ tag_text, sep, disp_text }) catch disp_text;
    }
    // Wrap the text into rows, counting them FIRST so the window can be
    // bottom-anchored: the cursor is at the end of what you are typing, and
    // that is the row that has to stay on screen. Only the visible rows are
    // kept — a 256 KB paste is thousands of rows and the box shows at most
    // `input_h` of them.
    var total_rows: usize = 0;
    {
        var rit = ed.RowIter.init(disp_all, ed_w, meas);
        while (rit.next() != null) total_rows += 1;
    }
    const first = if (total_rows > input_h) total_rows - input_h else 0;
    // Publish the row map for click-to-caret. `disp_all` includes the staged
    // image tags, so `input_text_start` says where the typed text begins and a
    // click on a tag row never moves the caret into the middle of a tag.
    self.input_top_row = top;
    self.input_rows = 0;
    self.input_text_start = disp_all.len - disp_text.len;
    // An open in-draft find paints every match; the caret is the second half
    // of the indicator.
    const find_q: ?[]const u8 = if (self.ed.draftSearchActive() and self.ed.draftSearchQuery().len > 0)
        self.ed.draftSearchQuery()
    else if (self.ed.searchActive() and self.ed.searchQuery().len > 0)
        self.ed.searchQuery()
    else
        null;
    // A selection wins over the pill and find paints: it is the range the next
    // key will replace.
    const sel_now = self.ed.selectionRange();
    // The caret in DISPLAY coordinates (tags included) and the row/col it
    // lands on. It is resolved during the paint walk below instead of with a
    // second full `cursorRowCol` pass: the window is bottom-anchored, so every
    // row up to the caret is visited before the walk can stop.
    const cursor_disp = self.input_text_start + self.ed.cursor;
    var caret: ?ed.CursorPos = null;
    var caret_boundary: ?ed.CursorPos = null;
    {
        var rit = ed.RowIter.init(disp_all, ed_w, meas);
        var idx: usize = 0;
        while (rit.next()) |piece| : (idx += 1) {
            const piece_end = piece.offset + piece.bytes.len;
            if (caret == null) {
                if (cursor_disp < piece_end) {
                    caret = .{ .row = idx, .col = columnWithin(disp_all, piece, cursor_disp, meas) };
                } else if (cursor_disp == piece_end) {
                    // A wrap point belongs to the END of this row unless a
                    // later row actually contains the caret (same rule as
                    // `cursorRowCol`).
                    caret_boundary = .{ .row = idx, .col = columnWithin(disp_all, piece, piece_end, meas) };
                }
            }
            if (idx < first) continue;
            const i = idx - first;
            if (i >= input_h) break;
            if (i < self.input_row_starts.len) {
                self.input_row_starts[i] = piece.offset;
                self.input_row_ends[i] = piece.offset + piece.bytes.len;
                self.input_rows = @max(self.input_rows, i + 1);
            }
            if (piece.bytes.len == 0) continue;
            const row = top + @as(u16, @intCast(i));
            const text_style: vaxis.Style = .{ .fg = theme.input_text.fg };
            if (sel_now) |r| {
                // A selection is a BAND, not just brighter text: it is the
                // range the next key replaces, and it has to be obvious at a
                // glance. Same faint brand fill as the selected rows.
                var sel_style = theme.selected;
                sel_style.bg = theme.brand_faint.fg;
                paintComposerRowSel(p, 3, row, piece.bytes, piece.offset, ed_w, text_style, sel_style, r.start + self.input_text_start, r.end + self.input_text_start);
            } else if (find_q) |q| {
                paintComposerRowFind(p, 3, row, piece.bytes, piece.offset, ed_w, text_style, theme.search_match_current, disp_text, self.input_text_start, q);
            } else {
                paintComposerRow(p, 3, row, piece.bytes, ed_w, text_style, theme.accent);
            }
        }
    }

    // The edit was rejected because it would exceed the byte cap: paint the
    // note inside the composer zone itself (the affected zone), so the
    // transcript above does not move and nothing else on screen changes.
    // The well rows are refilled every frame, so a cleared note disappears
    // on the next draw; the note is cleared on the next keystroke.
    if (self.input_too_long) {
        const err_row = if (total_rows <= input_h)
            top + @as(u16, @intCast(total_rows))
        else
            top + input_h - 1;
        if (err_row < p.height) {
            const est = theme.warn_bold;
            _ = p.putClipped(3, err_row, self.input_err, ed_w, est);
        }
    }

    // The terminal cursor, at its VISUAL row and column. It is always shown:
    // the text is no longer elided, so there is no "truncated" case where the
    // caret would point at the wrong place. When the caret is outside the
    // visible window (the user moved it above the scrolled rows) there is no
    // cell to anchor it to, and the accent bar already marks the composer.
    {
        // An empty draft with tags: the caret sits on the row AFTER the tags,
        // because the first typed character opens a new row (the separator is
        // only added once there is text).
        const after_tags = tag_count > 0 and disp_text.len == 0;
        const cc = if (caret) |c|
            c
        else if (after_tags)
            ed.CursorPos{ .row = total_rows, .col = 0 }
        else
            caret_boundary orelse ed.CursorPos{ .row = total_rows, .col = 0 };
        if (cc.row >= first and cc.row < first + input_h) {
            const col = 3 + @min(cc.col, ed_w - 1);
            surface.cursor = .{
                .row = top + @as(u16, @intCast(cc.row - first)),
                .col = col,
            };
            // Ghost text: the suggested continuation in placeholder tone,
            // right where the caret is. It is paint only; accepting it is
            // the Right arrow at the end (see the editor key path).
            if (ghostSuffix(self)) |suffix| {
                var ghost_buf: [textcap.scratchFor(256)]u8 = undefined;
                const room: u16 = 3 + ed_w -| col;
                if (room > 2) {
                    const first_line = suffix[0..(std.mem.indexOfScalar(u8, suffix, '\n') orelse suffix.len)];
                    const shown = textcap.clipInto(first_line, room, &ghost_buf);
                    _ = p.putClipped(col, top + @as(u16, @intCast(cc.row - first)), shown, room, theme.placeholder);
                }
            }
        }
    }

    // The workspace rule carries the transient state hints, not the prompt
    // text: the reverse-search query first (it is modal), then how many rows
    // of the prompt are scrolled away.
    if (self.ed.searchActive() and hint_row != top and width > 24) {
        var sb: [192]u8 = undefined;
        const lab = std.mem.print(&sb, "{s} '{s}'", .{
            if (self.ed.searchFailed()) "(no matching prompt)" else "(reverse-i-search)",
            self.ed.searchQuery(),
        }) catch "";
        if (lab.len > 0 and lab.len + 2 < width) {
            _ = p.putClipped(width - 2 - @as(u16, @intCast(lab.len)), hint_row, lab, @as(u16, @intCast(lab.len)), theme.key_hint);
        }
    } else if (self.ed.draftSearchActive() and hint_row != top and width > 24) {
        var sb: [192]u8 = undefined;
        const lab = std.mem.print(&sb, "(find) '{s}' \u{00b7} Enter next \u{00b7} Esc close", .{self.ed.draftSearchQuery()}) catch "";
        if (lab.len > 0 and lab.len + 2 < width) {
            _ = p.putClipped(width - 2 - @as(u16, @intCast(lab.len)), hint_row, lab, @as(u16, @intCast(lab.len)), theme.key_hint);
        }
    } else if (self.stashed_text != null and hint_row != top and width > 24) {
        const lab = "draft parked \u{00b7} ctrl+s restore";
        _ = p.putClipped(width - 2 - @as(u16, @intCast(lab.len)), hint_row, lab, @as(u16, @intCast(lab.len)), theme.key_hint);
    } else if (self.isBusy() and hint_row != top and width > 24) {
        const lab = "enter queues \u{00b7} esc stops";
        _ = p.putClipped(width - 2 - @as(u16, @intCast(lab.len)), hint_row, lab, @as(u16, @intCast(lab.len)), theme.key_hint);
    } else if (pillAtCursor(self) != null and hint_row != top and width > 20) {
        const lab = "alt+e expand";
        _ = p.putClipped(width - 2 - @as(u16, @intCast(lab.len)), hint_row, lab, @as(u16, @intCast(lab.len)), theme.key_hint);
    } else if (first > 0 and width > 16 and hint_row != top and !self.ac.active) {
        var ib: [32]u8 = undefined;
        const lab = std.mem.print(&ib, "\u{2191} {d} more", .{first}) catch "";
        if (lab.len > 0 and lab.len + 4 < width) {
            _ = p.putClipped(width - 2 - @as(u16, @intCast(lab.len)), hint_row, lab, @as(u16, @intCast(lab.len)), theme.key_hint);
        }
    }

    if (self.ed.isEmpty() and tag_count == 0 and !self.ed.searchActive() and !self.ed.draftSearchActive()) {
        // The placeholder is the only hint of what Enter will do RIGHT NOW,
        // and Enter does three different things: answers a question, queues
        // behind a running turn, or sends. Saying "Ask anything" while a turn
        // runs hides that the message is queued, not sent.
        //
        // Two tones: what to type dim, the keys that act on it brighter, so
        // the eye lands on the verb first ("Ask anything") and the shortcuts
        // second without re-reading the line.
        const parts = if (self.askActive())
            .{ "Type your answer\u{2026}  ", "Enter to send \u{00b7} Esc to choose" }
        else if (self.isBusy())
            .{ "Type to queue a message\u{2026}  ", "Enter queues it \u{00b7} Esc interrupts" }
        else
            .{ "Ask anything\u{2026}  ", "/ commands \u{00b7} @ files \u{00b7} ! shell" };
        const ph_style: vaxis.Style = .{ .fg = theme.placeholder.fg };
        const col = p.putClipped(3, top, parts[0], ed_w, ph_style);
        if (col < 3 + ed_w) {
            _ = p.putClipped(col, top, parts[1], 3 + ed_w -| col, theme.key_hint);
        }
    }
}

/// Paints `text` with the fuzzy-matched characters BOLD, and — when `accent` is
/// given — everything from `accent_from` on in the accent color.
///
/// Three axes in one pass: the directories dim, the file name in the accent, the
/// characters the query reached in bold. That is how a file palette reads in an
/// editor: the eye lands on the name, and the bold says WHY this row is here.
///
/// One `putText` per run of equal style, and runs are cut at GRAPHEME
/// boundaries: `positions` are byte offsets (fuzzy's contract), so a match that
/// lands inside a multi-byte character paints that whole character. You cannot
/// half-highlight a glyph.
///
/// Returns the next free column.
fn putStyled(
    p: *Painter,
    col: u16,
    row: u16,
    text: []const u8,
    positions: []const u32,
    base: vaxis.Style,
    accent: ?vaxis.Style,
    accent_from: usize,
) u16 {
    if (text.len == 0) return col;
    var x = col;
    var run_start: usize = 0;
    var run_style: vaxis.Style = base;
    var off: usize = 0;
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const len = g.bytes(text).len;
        if (len == 0) continue;
        var is_hit = false;
        for (positions) |p32| {
            const at: usize = p32;
            if (at >= off and at < off + len) {
                is_hit = true;
                break;
            }
        }
        const plain: vaxis.Style = if (accent) |a| (if (off < accent_from) base else a) else base;
        const want: vaxis.Style = if (is_hit)
            .{ .bold = true, .fg = theme.brand_hi.fg, .bg = plain.bg }
        else
            plain;
        if (!std.meta.eql(want, run_style)) {
            x = p.putText(x, row, text[run_start..off], run_style);
            run_start = off;
            run_style = want;
        }
        off += len;
    }
    if (off > run_start) x = p.putText(x, row, text[run_start..off], run_style);
    return x;
}

/// A file path: directories dim, file name in the accent, matches bold. `bg`
/// is the band of the selected row (`.default` when the row is not selected),
/// carried into every run so the highlight has no holes.
fn putMatchPath(p: *Painter, col: u16, row: u16, path: []const u8, positions: []const u32, selected: bool, bg: vaxis.Color) u16 {
    const name_start: usize = if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| s + 1 else 0;
    var base = if (selected) theme.selected else theme.dim;
    var name = if (selected) theme.selected else theme.accent;
    base.bg = bg;
    name.bg = bg;
    return putStyled(p, col, row, path, positions, base, name, name_start);
}

/// List of commands matching what was typed after the `/`.
pub fn drawAutocomplete(
    p: *Painter,
    self: *Model,
    top: u16,
    width: u16,
    rows: u16,
    total: usize,
) void {
    if (width < 10 or rows < 3) return;
    self.ac_top = top;
    // The popup is a framed box: a top border row, side rails on the item
    // rows, and the footer row as the bottom border. One extra row buys a
    // menu the eye can find as ONE object instead of loose lines above the
    // rule. (The composer itself stays borderless by design; this frame is
    // around a transient menu, never around the input.)
    p.fillRange(0, width, top, "─", theme.rule);
    _ = p.putStable(0, top, "┌", 1, theme.rule);
    _ = p.putStable(width - 1, top, "┐", 1, theme.rule);
    // The bottom row is the FOOTER, not a bare rule: it carries the count. The
    // rule is kept underneath the text of that same row so the popup still has a
    // visible edge without spending a whole row on it.
    const foot_row = top + rows - 1;
    p.fillRange(0, width, foot_row, "─", theme.rule);
    _ = p.putStable(0, foot_row, "└", 1, theme.rule);
    _ = p.putStable(width - 1, foot_row, "┘", 1, theme.rule);

    const first = self.ac.first;
    // The LAST row is not another item: it is the footer, and it says how many
    // are hidden.
    //
    // Without it the popup silently truncates: 10 files in the directory,
    // `max_visible` rows on screen, and no sign that the other four exist. From
    // the user's side that is not a truncated list, it is a directory that
    // apparently has six entries — exactly the "it does not show me the list
    // of files" report. A picker that lies about its size is worse than none.
    const item_rows = rows - 2; // minus the top border and the footer
    const hidden = if (total > item_rows) total - item_rows else 0;
    // The band of a selected row: the same faint brand fill the file editor
    // uses for its selection. It is a BACKGROUND here (not only a brighter
    // foreground) because a list of buttons has to show which button is
    // pressed, and the terminal's own background is not a highlight.
    const sel_bg = theme.brand_faint.fg;
    for (0..item_rows) |i| {
        const label = matchLabel(self, first + i) orelse break;
        const y = top + 1 + @as(u16, @intCast(i));
        const is_sel = first + i == self.ac.sel;
        // The marker has its own column: `▸ label`, and every row's label
        // starts at the same place.
        const label_col: u16 = 2;
        // Every run on the selected row carries the SAME background: the row is
        // filled first and each style below keeps that bg, so no segment
        // punches a hole in the highlight.
        var st_marker = theme.brand_bold;
        var st_label = if (is_sel) theme.selected else theme.accent;
        var st_desc = theme.dim;
        if (is_sel) {
            p.fillRange(0, width, y, " ", .{ .bg = sel_bg });
            st_marker.bg = sel_bg;
            st_label.bg = sel_bg;
            st_desc.bg = sel_bg;
            _ = p.putText(0, y, "▸", st_marker);
        }
        // Side rails of the frame (the selected row keeps its marker at the
        // left rail; its band runs between the rails).
        if (!is_sel) _ = p.putStable(0, y, "│", 1, theme.rule);
        _ = p.putStable(width - 1, y, "│", 1, if (is_sel) st_marker else theme.rule);
        // `@` paths are already prefixed in the label? No: the label is the raw
        // path, the `@` is drawn dim so the mention form is visible. The path is
        // painted run by run so that the characters the query matched are bold:
        // with 40 candidates, "this row is here because of `edt`" is the thing
        // that lets you pick without reading every one.
        if (self.ac.mode == .file) {
            _ = p.putText(label_col, y, "@", if (is_sel) st_label else theme.dim);
            var hbuf: [128]u32 = undefined;
            const q = acPrefix(self) orelse "";
            const hn = fuzzy.highlightPositions(label, q, &hbuf) orelse 0;
            _ = putMatchPath(p, label_col + 1, y, label, hbuf[0..hn], is_sel, if (is_sel) sel_bg else .default);
        } else {
            _ = p.putText(label_col, y, label, st_label);
        }
        const desc: []const u8 = switch (self.ac.mode) {
            .command => agentCommandDesc(label),
            .argument => blk: {
                const idx = first + i;
                break :blk if (idx < self.ac.arg_descs.items.len) self.ac.arg_descs.items[idx] else "";
            },
            .snippet => blk: {
                const idx = first + i;
                if (idx >= self.ac.snippet_matches.items.len) break :blk "";
                const e = self.snippet_cache.items[self.ac.snippet_matches.items[idx]];
                break :blk snippetFirstLine(e.text);
            },
            else => "",
        };
        if (desc.len > 0) {
            // The description gets what is left of the row, ellipsized: a
            // hard cut at the terminal edge reads as a broken row.
            const start: u16 = label_col + @as(u16, @intCast(columnsOf(p, label))) + 2;
            if (start + 4 < width) {
                const avail: u16 = width - start - 1;
                var db: [textcap.scratchFor(160)]u8 = undefined;
                const d = textcap.clipInto(desc, avail, &db);
                _ = p.putClipped(start, y, d, avail, st_desc);
            }
        }
    }

    // Footer: how many matches there are, and how many are off screen. Both
    // numbers, because "6 matches" with 6 rows shown looks complete and is not.
    var fb: [64]u8 = undefined;
    const foot = if (hidden > 0)
        std.mem.print(&fb, "{d} matches · +{d} more · ↑↓ · tab", .{ total, hidden }) catch ""
    else
        std.mem.print(&fb, "{d} {s} · ↑↓ · tab", .{
            total,
            if (total == 1) @as([]const u8, "match") else "matches",
        }) catch "";
    // Columns, not bytes: `↑↓` and `·` are multibyte and the count was placed
    // too far left (and could be painted over the edge).
    const foot_cols: u16 = @intCast(columnsOf(p, foot));
    if (foot_cols + 3 < width) {
        _ = p.putText(width - 2 - foot_cols, foot_row, foot, theme.dim);
    }
}

/// The description of a command by its full key (`/model` → "switch model").
/// One lookup, shared by the draw: `commandAt` is a tiny walk over two static
/// lists, a linear scan is cheaper than threading `agent.Cmd` through the
/// match functions.
fn agentCommandDesc(key: []const u8) []const u8 {
    var i: usize = 0;
    while (agent.commandAt(i)) |c| : (i += 1) {
        if (std.mem.eql(u8, c.key, key)) return c.desc;
    }
    return "";
}

/// Splits the text into logical lines. Frame arena: the slice lives one frame.
fn splitLines(arena: std.mem.Allocator, text: []const u8) [][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| out.append(arena, l) catch break;
    return out.items;
}


/// Paints a paragraph's lines, clipped to the visible window
/// [first_visible, last_visible) mapped to rows [0, history_h).
/// Side margin of the history, in columns.
///
/// Layout reserves it on both sides; painting uses it as the left edge.
pub fn historyMargin(width: u16) u16 {
    return if (width > 8) 2 else 0;
}

/// The size and travel of a scrollbar's thumb.
///
/// Public because the palette has a scrollbar too (the models list is cut at
/// 19 rows and there are 464 of them), and two implementations of "how big is
/// the thumb" is two answers to the same question.
pub fn scrollbarThumb(track_rows: usize, max_offset: usize) struct { size: usize, travel: usize } {
    if (track_rows == 0 or max_offset == 0) return .{ .size = track_rows, .travel = 0 };
    const total = track_rows + max_offset;
    const size = @max(1, track_rows * track_rows / total);
    return .{ .size = @min(size, track_rows), .travel = track_rows -| size };
}

pub fn scrollbarOffset(row: usize, track_rows: usize, max_offset: usize) usize {
    const thumb = scrollbarThumb(track_rows, max_offset);
    if (thumb.travel == 0 or max_offset == 0) return 0;
    const centered = row -| (thumb.size / 2);
    const track_pos = @min(centered, thumb.travel);
    const scaled = @as(u128, @intCast(track_pos)) * @as(u128, @intCast(max_offset));
    return @intCast(scaled / thumb.travel);
}

/// The prompt of the turn you are reading, pinned over the top of the
/// transcript.
///
/// It is the reference implementation's "the sticky prompt header", and it
/// answers a question the transcript alone cannot: **"which request is
/// this?"** — the answer when you are reading the middle of a long session,
/// where the request is ten screens up.
///
/// **It goes OVER the transcript and not in a row of its own.** A row
/// reserved for it would move the text under the reader's eyes every time it
/// appeared, and the transcript is what they are reading; the editor's own
/// sticky line covers the content under it for the same reason.
///
/// **It only appears when the reader is away from the bottom.** At the bottom
/// the prompt is right there in the transcript, and covering the answer while
/// the model is writing would be a cost with no benefit.
pub fn drawStickyHeader(
    p: *Painter,
    self: *const Model,
    width: u16,
    arena: std.mem.Allocator,
) void {
    if (self.follow_bottom) return;
    if (width < 12) return;
    const text = stickyPrompt(self) orelse return;

    // Only the FIRST line of the prompt: a prompt with three lines is a
    // paragraph, and a header is a line.
    var first_line = text;
    if (std.mem.indexOfScalar(u8, first_line, '\n')) |nl| first_line = first_line[0..nl];

    const avail = width -| 3;
    if (avail == 0) return;

    // The row is cleared first: the header goes over the transcript, and a
    // header over half a line of text is two half-legible things.
    p.fillRange(0, width, 0, " ", .{});
    var col: u16 = 1;
    col = p.putText(col, 0, "›", theme.brand_soft);
    // The text is copied into the frame's arena: `putText` does not copy, and
    // the renderer reads the bytes after this frame is over. Whitespace runs
    // collapse to one space (a pasted prompt's indentation says nothing at
    // header width) and the result is capped, so a long first line cannot
    // allocate without bound for a one-row overlay.
    var norm: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (first_line) |c| {
        if (c == ' ' or c == '\t' or c == '\r') {
            if (norm.items.len > 0) pending_space = true;
            continue;
        }
        if (pending_space) {
            norm.append(arena, ' ') catch return;
            pending_space = false;
        }
        norm.append(arena, c) catch return;
        if (norm.items.len >= 500) break;
    }
    // A cap inside a multi-byte character would paint replacement glyphs:
    // walk back to a valid UTF-8 boundary.
    while (norm.items.len > 0 and !std.unicode.utf8ValidateSlice(norm.items)) {
        norm.shrinkRetainingCapacity(norm.items.len - 1);
    }
    if (norm.items.len == 0) return;
    _ = p.putClipped(col + 1, 0, norm.items, avail, theme.hint);
}

/// The user prompt of the turn being read, as a paragraph index.
///
/// It is the SAME answer the sticky header writes, and it is indexed rather
/// than copied because the prompt rail needs to mark WHICH dot it is: the
/// header names the prompt, the filled dot says where it is on the rail.
pub fn stickyPromptPara(self: *const Model) ?usize {
    if (self.paras.items.len == 0) return null;
    // The anchor is the paragraph the reader is looking at. While the reader
    // is at the bottom, the anchor is the last paragraph anyway, so the same
    // search answers both cases.
    const upto = @min(self.anchor_para + 1, self.paras.items.len);
    var i = upto;
    while (i > 0) {
        i -= 1;
        const para = self.paras.items[i];
        if (para.kind == .user and para.text.len > 0) return i;
    }
    return null;
}

/// The text of the user prompt of the turn being read.
fn stickyPrompt(self: *const Model) ?[]const u8 {
    const i = stickyPromptPara(self) orelse return null;
    return self.paras.items[i].text;
}

/// The "3 new messages" pill, floating over the transcript.
///
/// It is the reference implementation's pill, and the COUNT is the point:
/// "↓ latest" in the footer says where you can go, "3 new" says what you are
/// missing.
///
/// It floats OVER the last row of the transcript, and that is a deliberate
/// cost: a control that is on its own row moves the transcript every time it
/// appears, and the transcript is what the reader is reading. The footer
/// keeps the clickable "↓ N new", so nothing is lost by covering a line.
pub fn drawNewMessagesPill(
    p: *Painter,
    self: *const Model,
    width: u16,
    history_h: u16,
) void {
    if (self.follow_bottom) return;
    const unseen = self.unseenTurns();
    if (unseen == 0) return;
    if (history_h < 2 or width < 20) return;
    // When the inline divider itself is on screen, the pill has nothing
    // left to say — two counters for one fact read as a bug.
    if (self.was_away and self.unseen_base_para < self.paras.items.len and
        self.unseen_base_para < self.para_heights.items.len)
    {
        const base_row = self.heightPrefix(self.unseen_base_para);
        if (base_row >= self.first_visible and base_row < self.first_visible + history_h) return;
    }

    var buf: [32]u8 = undefined;
    const label = if (unseen == 1)
        std.mem.print(&buf, "1 new message", .{}) catch "new"
    else
        std.mem.print(&buf, "{d} new messages", .{unseen}) catch "new";
    if (label.len == 0) return;

    const w: u16 = @intCast(label.len + 2);
    if (w > width) return;
    const x: u16 = (width - w) / 2;
    const y: u16 = history_h - 1;

    // A pill needs a BACKGROUND: without it the text floats over the
    // transcript and both are readable, which is not readable.
    var st = theme.brand_bold;
    st.bg = theme.brand.bg;
    st.fg = theme.code_bg.fg;
    p.fillRange(x, x + w, y, " ", st);
    _ = p.putText(x + 1, y, label, st);
}

pub fn drawHistoryScrollbar(
    p: *Painter,
    width: u16,
    track_rows: u16,
    first_visible: usize,
    max_offset: usize,
) void {
    if (width == 0 or track_rows == 0 or max_offset == 0) return;
    const metrics = scrollbarThumb(@intCast(track_rows), max_offset);
    const thumb_top = if (metrics.travel == 0)
        0
    else
        metrics.travel * first_visible / max_offset;
    const col = width - 1;
    var row: usize = 0;
    while (row < track_rows) : (row += 1) {
        const in_thumb = row >= thumb_top and row < thumb_top + metrics.size;
        p.putStable(col, @intCast(row), if (in_thumb) "█" else "│", 1, if (in_thumb) theme.brand else theme.rule);
    }
}

/// The rail of recent prompts, on the right margin, one column left of the
/// scrollbar.
///
/// It is a CONTROL and not decoration: a click on a dot scrolls to that prompt.
/// That is why it is painted AFTER the selectable snapshot — a dot is not
/// something anyone wants on the clipboard — and why the dot under the pointer
/// is filled: a dim circle does not say "clickable".
///
/// The filled dot with no pointer on it is the prompt of the turn being read,
/// the one the sticky header names. The two together answer "where am I"
/// without covering a line of the transcript.
pub fn drawPromptTimeline(p: *Painter, self: *const Model) void {
    if (!self.show_prompt_dots) return;
    if (self.prompt_dot_len == 0 or self.prompt_dot_col == 0) return;
    const active = stickyPromptPara(self);
    for (self.prompt_dots[0..self.prompt_dot_len]) |d| {
        const on = active != null and d.para == active.?;
        const hot = self.prompt_dot_hover != null and d.para == self.prompt_dot_hover.?;
        p.putStable(
            self.prompt_dot_col,
            d.row,
            if (on or hot) "●" else "○",
            1,
            if (on) theme.brand_bold else if (hot) theme.brand else theme.brand_soft,
        );
    }
}

/// Splits the WIDE cells of a row into one cell per column.
///
/// A cell can be wider than one column: the rule under the hero is ONE cell
/// that carries ninety-five "─" and claims ninety-five columns, and vaxis's
/// renderer SKIPS the cells a wide cell covers — it writes the wide cell and
/// jumps `width - 1` columns ahead. So a modal painted over a row that has
/// one of those cells is NOT painted: the rule eats the modal's border and its
/// whole interior, and the modal looks like it has a hole in it.
///
/// The split writes the wide cell's graphemes one per column, so the row is
/// made of ordinary cells and anything can be painted over it. It has to
/// happen BEFORE the overlay paints: the expansion writes the rule's own
/// graphemes into the columns the wide cell covered, and the overlay's cells
/// have to come after them to win.
///
/// This is called by every overlay (the palette, the picker, the permission
/// dialog, the ask panel) on the rows it is about to paint.
pub fn expandWideCells(surface: *vxfw.Surface, row: u16, width: u16) void {
    var col: u16 = 0;
    while (col < width) : (col += 1) {
        const cell = surface.readCell(col, row);
        const cell_w = cell.char.width;
        if (cell_w <= 1) continue;
        const g = cell.char.grapheme;
        var it = vaxis.unicode.graphemeIterator(g);
        var c = col;
        while (it.next()) |gr| {
            if (c >= width) break;
            surface.writeCell(c, row, .{
                .char = .{ .grapheme = gr.bytes(g), .width = 1 },
                .style = cell.style,
            });
            c += 1;
        }
        // The wide cell covered `cell_w` columns and the graphemes are one
        // per column now: the loop continues after the last one.
        col = if (c > 0) c - 1 else col;
    }
}

pub fn drawLines(
    p: *Painter,
    lines: []const PLine,
    line_offset: usize,
    first_visible: usize,
    history_h: u16,
    pad: u16,
    x_off: u16,
    current_match: bool,
) void {
    const hh: usize = history_h;
    // The history has matching air on both sides, like the input box.
    const margin: u16 = historyMargin(p.width) + x_off;
    for (lines, 0..) |ln, li| {
        const abs = line_offset + li;
        if (abs >= first_visible + hh) break;
        if (abs < first_visible) continue;
        // `pad` is blank rows above the first line. It is how the opening hero
        // ends up in the middle of an otherwise empty screen instead of glued
        // to the top of it with thirty rows of nothing underneath.
        //
        // It is a PARAMETER and not an offset baked into `first_visible` for
        // one reason: `first_visible` is a scroll position and it feeds the
        // height tree, the key handlers and the scrollbar. Faking a negative
        // scroll to get some air would put all three out by the same amount, and
        // the first PageUp would jump.
        const row_raw: usize = abs - first_visible + @as(usize, pad);
        const row: u16 = if (row_raw > std.math.maxInt(u16)) std.math.maxInt(u16) else @intCast(row_raw);
        if (row >= hh) break;
        var col: u16 = margin;
        for (ln.cells) |cell| {
            // Matches were resolved when the paragraph was laid out; the paint
            // loop just swaps in a background style and keeps the grapheme's
            // own foreground so the text stays readable under NO_COLOR.
            var st = cell.style;
            if (cell.match) {
                // `search_match_current` existed in the theme but was never
                // used: with 20 hits on screen nobody could tell which one
                // Enter would jump to next.
                st.bg = if (current_match) theme.search_match_current.bg else theme.search_match.bg;
                if (current_match) st.bold = true;
            }
            p.putStableLinked(col, row, cell.text, cell.w, st, cell.link);
            const new_col: usize = @as(usize, col) + @as(usize, cell.w);
            col = if (new_col > std.math.maxInt(u16)) std.math.maxInt(u16) else @intCast(new_col);
            if (col >= p.width) break;
        }
    }
}

/// Blank rows above the transcript, and blank columns to its left: the ONE rule
/// that decides both.
///
/// Only the opening screen gets them, and only when the whole thing fits. A
/// conversation is bottom-anchored (that is what a terminal does, and that is
/// what you expect when text is arriving), but a hero glued to the top-left of
/// a thirty-row screen reads as a page that failed to load. Centering it is the
/// difference between "empty" and "waiting".
///
/// One function and one condition, so it is testable: the air exists iff the
/// transcript is nothing but the hero AND it fits.
///
/// The width is `hero_content_w` and not "however wide this line happens to
/// be", because a block whose left edge moves when one of its strings is one
/// character wider is not a block — it is text that happens to be near a rule.
pub fn heroFrame(m: *const Model, width: u16, history_h: u16, content_lines: usize) struct { pad: u16, x_off: u16 } {
    if (!onlyHero(m)) return .{ .pad = 0, .x_off = 0 };
    if (content_lines >= history_h) return .{ .pad = 0, .x_off = 0 };
    const avail = @as(u16, width) -| 2 * historyMargin(width);
    if (avail <= hero_content_w) return .{ .pad = 0, .x_off = 0 };
    return .{
        .pad = @intCast((@as(usize, history_h) - content_lines) / 2),
        .x_off = (avail - hero_content_w) / 2,
    };
}

/// Columns the hero's block occupies: the wordmark plus the widest grid row.
pub const hero_content_w: u16 = 18 + 44;

/// Resolves `status_model_buf` from the provider's CACHED catalogue.
///
/// The cache is on disk because it is the only place a model list exists before
/// the network has answered: the worker fetches the catalogue in the background
/// Resolves the model name for the STATUS ROW, from the cache on disk.
///
/// It runs in `draw` rather than in `loadUserConfig` because the resolve is
/// LAZY and a file read at startup would block the first frame on a file the
/// user may never look at. `modelcache.read` locates, opens and parses the file
/// itself, and it validates the version and the URL — so a stale or foreign
/// cache is "no cache at all", which is the only safe answer to give a status
/// row, and the draw cannot wait for it.
///
/// It takes the FIRST free model, which is the same rule `resolveModelHeadless`
/// uses — the status bar is showing what the first turn would pick, not
/// advertising the whole list.
pub fn resolveStatusModel(self: *Model) void {
    self.lock();
    defer self.unlock();
    if (self.status_model_len > 0) return;
    // The clock's own guard, `io_ready`, and not `io == undefined`: `Io` is not
    // comparable and reading an uninitialised one is a jump through a garbage
    // vtable, which is the `attachIo` trap this repo has already paid for.
    if (!self.io_ready) return;
    self.status_model_tried = true;
    const io = self.io;
    const def = agent.activeProviderDef(self.environ orelse agent.environ_global);
    if (def.id.len == 0) return;

    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // `modelcache.read` locates, opens and parses the file itself, and it
    // validates the version and the URL — a stale or foreign cache is "no
    // cache", which is the only safe answer to give a status row.
    const entry = modelcache.read(io, self.environ orelse agent.environ_global, a, def.id, def.models_url) orelse return;
    for (entry.models) |m| {
        if (!m.is_free) continue;
        const n = @min(m.id.len, self.status_model_buf.len);
        @memcpy(self.status_model_buf[0..n], m.id[0..n]);
        self.status_model_len = n;
        return;
    }
}

/// Sets the model name the footer shows.
///
/// It COPIES into the model's own buffer, and that is the whole point of this
/// function existing: the name comes from a catalogue, a config or a test, and
/// a slice pointing at one of those dies with it. The footer is painted with
/// `putStable`, which does not copy, so a name that outlived its buffer would
/// be read by the renderer after the frame was over.
pub fn setStatusModel(m: *Model, name: []const u8) void {
    m.lock();
    defer m.unlock();
    const n = @min(name.len, m.status_model_buf.len);
    @memcpy(m.status_model_buf[0..n], name[0..n]);
    m.status_model_len = n;
    m.status_model_tried = true;
    m.dirty = true;
}

/// Public seam for `/vim`: clears every transient bit of vim state so a
/// toggled-off mode cannot be re-entered mid-count or mid-operator.
pub fn resetVim(self: *Model) void {
    vimReset(self);
}

/// Publishes the compact cost string shown in the footer. Copies into the
/// Model's own buffer for the same reason `setStatusModel` does: `putStable`
/// never copies the bytes it is handed, and the renderer reads them after the
/// draw function returns.
/// Publishes this turn's budget segment (see `status_budget_buf`). Same
/// contract as `setStatusCost`: worker writes, paint only copies.
pub fn setStatusBudget(m: *Model, text: []const u8) void {
    m.lock();
    defer m.unlock();
    const n = @min(text.len, m.status_budget_buf.len);
    @memcpy(m.status_budget_buf[0..n], text[0..n]);
    m.status_budget_len = n;
    m.dirty = true;
}

pub fn setStatusCost(m: *Model, text: []const u8) void {
    m.lock();
    defer m.unlock();
    const n = @min(text.len, m.status_cost_buf.len);
    @memcpy(m.status_cost_buf[0..n], text[0..n]);
    m.status_cost_len = n;
    m.dirty = true;
}

/// Tells the draw that the status model may be resolved again.
///
/// The warmup worker calls it once the catalogue is on disk. It exists as a
/// function and not as a bare assignment because the field is read on every
/// frame from the UI thread and written from a worker: `warmupWorker` used to
/// write it directly with no lock, which is a data race on a `bool` the draw
/// compares 60 times a second. A setter is also the only way the caller can
/// take the lock for it, since `std.atomic.Mutex` is not reentrant and
/// `setStatusModel` takes it too.
/// `resolveStatusModel` holds the same one.
pub fn allowStatusModelRetry(self: *Model) void {
    self.lock();
    defer self.unlock();
    self.status_model_tried = false;
    self.dirty = true;
    self.redraw_requested.store(true, .seq_cst);
}

/// Is the transcript nothing but the opening hero?
///
/// Every paragraph's `kind == .banner`, and there is at least one. The first
/// prompt flips it and never flips back, which is the point: this is the
/// EMPTY STATE, and it is the only state where the content should float.
fn onlyHero(m: *const Model) bool {
    if (m.paras.items.len == 0) return false;
    for (m.paras.items) |p| {
        if (p.kind != .banner) return false;
    }
    return true;
}

/// Footer with the keyboard shortcuts. Dimmed while the user is typing.
/// The permission dialog, as a centered modal.
///
/// It is what blocks the turn, so it has to be IMPOSSIBLE to miss: clean
/// background (otherwise the history shows through), yellow border, the tool's
/// name in large type and the four options with their key highlighted.
/// Paints a rounded rectangular box: top/bottom `─`, sides `│`, corners `╭╮╰╯`.
/// Fills the interior with `fill_style`. Used for modal, picker, toast, input.
fn drawRoundedBox(
    p: *Painter,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    fill_style: vaxis.Style,
    border_style: vaxis.Style,
) void {
    // Fill interior first so wide cells are split before border paint.
    var r: u16 = 0;
    while (r < h) : (r += 1) {
        expandWideCells(p.surface, y + r, p.width);
        p.fillRange(x, x + w, y + r, " ", fill_style);
    }
    // Top / bottom borders.
    p.fillRange(x + 1, x + w - 1, y, "─", border_style);
    p.fillRange(x + 1, x + w - 1, y + h - 1, "─", border_style);
    // Side borders.
    var c: u16 = 1;
    while (c < h - 1) : (c += 1) {
        p.putStable(x, y + c, "│", 1, border_style);
        p.putStable(x + w - 1, y + c, "│", 1, border_style);
    }
    // Corners.
    p.putStable(x, y, "╭", 1, border_style);
    p.putStable(x + w - 1, y, "╮", 1, border_style);
    p.putStable(x, y + h - 1, "╰", 1, border_style);
    p.putStable(x + w - 1, y + h - 1, "╯", 1, border_style);
}

/// The selectable answers of the permission dialog, in display order. Shared
/// by the painter and the arrow-key handler so a hidden option can never be
/// focused (sandbox and always-allow are conditional). `ESC` is deliberately
/// excluded: it is its own key, with extra cancel semantics.
pub fn permissionAnswers(allow_always: bool, allow_sandbox: bool, out: *[4]Model.PermAnswer) usize {
    const all = [_]Model.PermAnswer{ .allow, .allow_sandbox, .allow_always, .deny };
    var n: usize = 0;
    for (all) |a| {
        if (a == .allow_sandbox and !allow_sandbox) continue;
        if (a == .allow_always and !allow_always) continue;
        out[n] = a;
        n += 1;
    }
    return n;
}

pub fn drawPermissionModal(
    p: *Painter,
    width: u16,
    height: u16,
    tool: []const u8,
    detail: []const u8,
    rule: []const u8,
    allow_always: bool,
    allow_sandbox: bool,
    suggestion: []const u8,
    detail_scroll: usize,
    focus: Model.PermAnswer,
    hit: ?*Model.PermHit,
) void {
    // The click map is rebuilt every frame: a stale span would answer an
    // option that is no longer painted there.
    if (hit) |h| h.* = .{};
    // Backdrop: everything under the dialog fades. Without it the hero text
    // peeks around the box at the same strength as the question, and two text
    // layers on one row read as a rendering bug.
    dimBackdrop(p);
    // Responsive width: fit the terminal, keep readable margins, and adapt
    // cleanly to zoom/resize (vaxis redraws on winsize).
    const margin: u16 = if (width > 16) 4 else 2;
    const w: u16 = @min(width -| (margin * 2), 110);
    const inner_x_pad: u16 = 3;
    const inner_w: u16 = w -| (inner_x_pad * 2 + 2);
    const dangerous_suggestion = allow_always and suggestion.len > 0 and permrules.isDangerousRuleText(suggestion);
    const sandbox_note = allow_sandbox and std.ascii.eqlIgnoreCase(tool, "bash");

    // Wrap the detail (bash command / args) so long commands stay inside the
    // modal borders instead of overflowing. Cap lines so the dialog remains
    // usable on small terminals.
    const max_detail_lines: usize = blk: {
        if (height <= 14) break :blk 2;
        if (height <= 22) break :blk 4;
        break :blk 6;
    };
    const detail_rows_all: []const []const u8 = if (detail.len > 0 and inner_w > 0)
        wrapTextToRows(p, detail, inner_w, p.arena)
    else
        &.{};
    const detail_lines: usize = @min(detail_rows_all.len, max_detail_lines);
    const detail_truncated = detail_rows_all.len > max_detail_lines;

    // Rule text can be long (paths/patterns). Wrap it so the dialog explains why
    // without overflowing; cap lines to keep the modal compact.
    var rbuf: [160]u8 = undefined;
    const rtext: []const u8 = if (rule.len > 0)
        (std.mem.print(&rbuf, "Asked by rule: {s}", .{rule}) catch rule)
    else
        "";
    const rule_rows_all: []const []const u8 = if (rtext.len > 0 and inner_w > 0)
        wrapTextToRows(p, rtext, inner_w, p.arena)
    else
        &.{};
    const max_rule_lines: usize = 2;
    const rule_lines: usize = @min(rule_rows_all.len, max_rule_lines);

    // Height: title+label(4) + tool(1) + detail + optional rows + options(1) + padding.
    var h: u16 = 7;
    if (detail.len > 0) h +|= @intCast(@max(detail_lines, 1));
    if (detail_truncated) h +|= 1;
    if (rule_lines > 0) h +|= @intCast(rule_lines);
    if (sandbox_note) h +|= 1;
    if (dangerous_suggestion) h +|= 1;
    h = @min(h, height -| 2);

    // Too small for a readable box: compact form keeps the turn answerable.
    //
    // The width bound is set by the OPTIONS row, which the full form paints on
    // one line and the loop abandons when it runs out of columns: below ~72 the
    // `N Deny` and `ESC Cancel` answers disappeared from a dialog that was
    // still asking. The compact form packs whole labels across rows instead.
    if (w < 72 or height < 8 or h < 7) {
        drawPermissionModalCompact(p, width, height, tool, detail, rule, allow_always, sandbox_note);
        return;
    }
    if (h > height -| 2) {
        drawPermissionModalCompact(p, width, height, tool, detail, rule, allow_always, sandbox_note);
        return;
    }
    const x: u16 = (width -| w) / 2;
    const y: u16 = (height -| h) / 2;

    drawRoundedBox(p, x, y, w, h, theme.panel_bg, theme.warn_bold);

    // Title
    _ = p.putClipped(x + inner_x_pad, y + 1, "⚠  Permission required", inner_w, theme.warn_bold);

    // Tool
    _ = p.putClipped(x + inner_x_pad, y + 3, "This tool wants to run:", inner_w, theme.brand_soft);
    var nb: [64]u8 = undefined;
    const tname = std.mem.print(&nb, "{s}", .{tool}) catch tool;
    _ = p.putClipped(x + inner_x_pad, y + 4, tname, inner_w, theme.brand_bold);

    var dy: u16 = y + 5;
    const bottom_limit: u16 = y + h -| 2; // leave room for options row

    // Detail, wrapped and clipped so it never crosses the modal border. A long
    // bash command used to be cut here with no way to read the rest, which meant
    // approving text the user had never seen. PgUp/PgDn move a WINDOW over the
    // wrapped rows; the decision itself is still made only by answerPermission.
    if (detail.len > 0 and dy < bottom_limit) {
        const start = @min(detail_scroll, detail_rows_all.len -| detail_lines);
        const end = @min(start + detail_lines, detail_rows_all.len);
        const visible = detail_rows_all[start..end];
        var di: usize = 0;
        while (di < visible.len and dy < bottom_limit) : (di += 1) {
            _ = p.putClipped(x + inner_x_pad, dy, visible[di], inner_w, theme.dim);
            dy += 1;
        }
        if (detail_truncated and dy < bottom_limit) {
            var hb: [96]u8 = undefined;
            const hint = std.mem.print(&hb, "… {d} more line(s) · PgUp/PgDn to read", .{detail_rows_all.len - visible.len}) catch "… (command truncated in dialog)";
            _ = p.putClipped(x + inner_x_pad, dy, hint, inner_w, theme.hint_faint);
            dy += 1;
        }
    }

    // Rule that matched / asked: explain WHY this dialog appeared, wrapped to
    // stay inside the modal on narrow terminals.
    if (rule_lines > 0 and dy < bottom_limit) {
        var ri: usize = 0;
        while (ri < rule_lines and dy < bottom_limit) : (ri += 1) {
            _ = p.putClipped(x + inner_x_pad, dy, rule_rows_all[ri], inner_w, theme.warn);
            dy += 1;
        }
    }

    // Sandbox note (Phase 25)
    if (sandbox_note and dy < bottom_limit) {
        const note = "Sandbox: S runs isolated (project writable, rest read-only)";
        _ = p.putClipped(x + inner_x_pad, dy, note, inner_w, theme.ok);
        dy += 1;
    }

    // Dangerous broad-allow warning
    if (dangerous_suggestion and dy < bottom_limit) {
        const warn = "Warning: broad allow can run arbitrary commands";
        _ = p.putClipped(x + inner_x_pad, dy, warn, inner_w, theme.err);
        dy += 1;
    }

    // Arrow navigation hint. The options are also letters, but a first-time
    // user should not have to guess that ↑/↓/Enter work here (they do in the
    // ask dialog, so this is the same contract).
    _ = p.putClipped(x + inner_x_pad, y + 2, "↑↓ choose · Enter confirm · PgUp/PgDn read", inner_w, theme.hint_faint);

    // Options row — always on the last content row, clipped to the border.
    const opts_y: u16 = y + h -| 2;
    const Opt = struct { key: []const u8, label: []const u8, answer: Model.PermAnswer, is_always: bool, is_cancel: bool };
    var opts_buf: [5]Opt = undefined;
    var opts_n: usize = 0;
    var answers_buf: [4]Model.PermAnswer = undefined;
    const answers_n = permissionAnswers(allow_always, sandbox_note, &answers_buf);
    for (answers_buf[0..answers_n]) |a| {
        const o: Opt = switch (a) {
            .allow => .{ .key = "Y", .label = "Allow once", .answer = .allow, .is_always = false, .is_cancel = false },
            .allow_sandbox => .{ .key = "S", .label = "Run sandboxed", .answer = .allow_sandbox, .is_always = false, .is_cancel = false },
            .allow_always => .{ .key = "A", .label = "Always allow", .answer = .allow_always, .is_always = true, .is_cancel = false },
            .deny => .{ .key = "N", .label = "Deny", .answer = .deny, .is_always = false, .is_cancel = false },
            else => continue,
        };
        opts_buf[opts_n] = o;
        opts_n += 1;
    }
    // ESC is displayed but not in the arrow cycle: it also kills the
    // foreground command and cancels the stream, so Enter must not impersonate
    // it. The letters keep working exactly as before.
    opts_buf[opts_n] = .{ .key = "ESC", .label = "Cancel", .answer = .none, .is_always = false, .is_cancel = true };
    opts_n += 1;
    const opts = opts_buf[0..opts_n];
    var suggestion_buf: [128]u8 = undefined;
    const suggestion_label_text = if (allow_always) suggestion_label(suggestion, &suggestion_buf) else "";
    var ox: u16 = x + inner_x_pad;
    const right_edge: u16 = x + w -| 2;
    // The options row is ONE toolbar band: the answers are buttons, and a
    // row of buttons on the terminal's own background reads as prose. Every
    // run painted on it below keeps this background.
    const opts_band = theme.brand_faint.fg;
    p.fillRange(x + inner_x_pad, right_edge, opts_y, " ", .{ .bg = opts_band });
    for (opts, 0..) |o, i| {
        if (ox >= right_edge) break;
        const seg_start = ox;
        const focused = !o.is_cancel and o.answer == focus;
        var key_x = ox;
        if (focused and ox + 2 < right_edge) {
            var marker_style = theme.brand;
            marker_style.bg = opts_band;
            _ = p.putClipped(ox, opts_y, "▸ ", 2, marker_style);
            key_x += 2;
        }
        const key_w = p.measure(o.key);
        if (key_x +| key_w > right_edge) break;
        var key_style = if (focused) theme.brand_hi else theme.brand_bold;
        key_style.bg = opts_band;
        _ = p.putClipped(key_x, opts_y, o.key, right_edge -| key_x, key_style);
        ox = key_x +| key_w +| 1;
        if (ox >= right_edge) break;
        var label: []const u8 = if (o.is_always and suggestion_label_text.len > 0) suggestion_label_text else o.label;
        // A suggestion is a LABEL, and the row still owes space to the answers
        // that come after it. A long rule text used to eat the rest of the row
        // and push `N Deny` / `ESC Cancel` off the dialog: hide a key and the
        // user cannot answer. Reserve the tail, then shorten the label.
        if (o.is_always) {
            const tail_w: u16 = 22; // " N Deny  ESC Cancel" roughly
            const room: u16 = right_edge -| ox;
            if (label.len + tail_w > room) label = "Always allow";
            if (label.len + tail_w > room) label = "allow";
        }
        var label_style = if (focused)
            theme.brand
        else if (o.answer == .allow_sandbox)
            theme.ok
        else if (o.is_always and dangerous_suggestion)
            theme.err
        else
            theme.brand_soft;
        label_style.bg = opts_band;
        const label_room: u16 = right_edge -| ox;
        ox = p.putClipped(ox, opts_y, label, label_room, label_style);
        // Record what this segment decides, for the mouse. Cancel is not a row
        // the pointer can take: ESC cancels the turn and that path is not
        // `answerPermission`.
        if (!o.is_cancel) {
            if (hit) |cmap| {
                if (cmap.n < cmap.rows.len and ox > seg_start) {
                    cmap.rows[cmap.n] = opts_y;
                    cmap.x0[cmap.n] = seg_start;
                    cmap.x1[cmap.n] = ox;
                    cmap.answers[cmap.n] = o.answer;
                    cmap.n += 1;
                }
            }
        }
        if (i + 1 < opts.len and ox + 4 < right_edge) {
            var sep_style = theme.brand_faint;
            sep_style.bg = opts_band;
            ox = p.putClipped(ox, opts_y, "   ", 3, sep_style);
        }
    }
}

/// The label of the "Always allow" option: the rule it would remember.
///
/// It is the SUGGESTION and not the word "Always allow", because the user is
/// answering a question about the future ("from now on?") and the answer has
/// to name what "from now on" means.
fn suggestion_label(suggestion: []const u8, buf: []u8) []const u8 {
    if (suggestion.len == 0) return "";
    return std.mem.print(buf, "Always allow {s}", .{suggestion}) catch "";
}

/// The permission question in TWO ROWS, for a terminal that has no room for the
/// box.
///
/// The box needs 36 columns and 11 rows. A 30-column terminal (a split pane, a
/// phone over SSH) does not have them, and the question is still asked: the
/// worker is waiting for an answer that the user cannot give. So the question
/// is asked in the smallest form that still says WHAT and HOW to answer it:
///
///     ⚠ Permission: bash
///     Y allow · A always · N deny · ESC cancel
///
/// Two rows, 24 columns, and it is painted at the BOTTOM of the screen, over
/// the history: the bottom is where the eye is, and the bottom is where the
/// input box is, so the question and the thing that is blocked are together.
/// Packs option labels into rows of at most `width` columns, never splitting
/// one label. A copy of this walks the same sequence twice (once to know how
/// many rows are needed, once to paint), so the layout decision and the paint
/// cannot disagree.
const OptionPacker = struct {
    items: []const []const u8,
    width: u16,
    idx: usize = 0,

    /// The labels of the next row, or null when every label was placed.
    fn next(self: *OptionPacker) ?[]const []const u8 {
        if (self.idx >= self.items.len) return null;
        const start = self.idx;
        var col: usize = 0;
        while (self.idx < self.items.len) {
            const it = self.items[self.idx];
            const sep: usize = if (col == 0) 0 else 3; // " · "
            // A single label wider than the row still gets its own row: it is
            // clipped when painted, never dropped.
            if (col > 0 and col + sep + it.len > self.width) break;
            col += sep + it.len;
            self.idx += 1;
        }
        return self.items[start..self.idx];
    }
};

fn paintOptionRow(p: *Painter, row: u16, width: u16, items: []const []const u8, style: vaxis.Style) void {
    var buf: [192]u8 = undefined;
    var n: usize = 0;
    for (items, 0..) |it, i| {
        if (i > 0) {
            // " · " is three COLUMNS but four BYTES (`·` is 2 bytes).
            @memcpy(buf[n..][0..4], " · ");
            n += 4;
        }
        @memcpy(buf[n..][0..it.len], it);
        n += it.len;
    }
    _ = p.putClipped(1, row, buf[0..n], width -| 2, style);
}

fn drawPermissionModalCompact(
    p: *Painter,
    width: u16,
    height: u16,
    tool: []const u8,
    detail: []const u8,
    rule: ?[]const u8,
    allow_always: bool,
    allow_sandbox: bool,
) void {
    if (height == 0 or width == 0) return;
    const has_s = allow_sandbox and std.ascii.eqlIgnoreCase(tool, "bash");
    // Show only the actions the runtime actually accepts; the normal modal
    // already filters "Always allow", and the compact fallback must not
    // advertise a key that will be ignored.
    var items_buf: [5][]const u8 = undefined;
    var in: usize = 0;
    items_buf[in] = "Y Allow";
    in += 1;
    if (has_s) {
        items_buf[in] = "S Sandbox";
        in += 1;
    }
    if (allow_always) {
        items_buf[in] = "A Always";
        in += 1;
    }
    items_buf[in] = "N Deny";
    in += 1;
    items_buf[in] = "ESC Cancel";
    in += 1;
    const items = items_buf[0..in];

    // The OPTIONS are the one thing that can never be hidden, so they get the
    // rows first, one label at a time: at 12 columns the old single row showed
    // "Y Allow ·" and the user could not see that N and ESC were answers. The
    // context (why the dialog appeared) explains itself only with what is left.
    const inner_w: u16 = width -| 2;
    var counter = OptionPacker{ .items = items, .width = inner_w };
    var need: u16 = 0;
    while (counter.next() != null) need += 1;
    const opt_h: u16 = @min(need, height);
    const head_h: u16 = if (height > opt_h) 1 else 0;
    const ctx_h: u16 = if (height > opt_h + head_h) 1 else 0;
    const rows: u16 = opt_h + head_h + ctx_h;
    const y: u16 = height - rows;

    // The whole row is cleared first: the history would show through the
    // question, and a question you cannot read is a question you cannot answer.
    var r: u16 = 0;
    while (r < rows) : (r += 1) {
        expandWideCells(p.surface, y + r, width);
        p.fillRange(0, width, y + r, " ", .{});
    }

    var row: u16 = y;
    if (head_h > 0) {
        var nb: [96]u8 = undefined;
        const head = if (width >= 24)
            (std.mem.print(&nb, "⚠ Permission: {s}", .{tool}) catch "⚠ Permission")
        else if (width >= 14)
            "⚠ Permission"
        else
            "⚠ Perm";
        _ = p.putClipped(1, row, head, inner_w, theme.warn_bold);
        row += 1;
    }
    if (ctx_h > 0) {
        // Critical context (clipped). The full modal explains why/effects; the
        // compact form preserves the most important cue when there is room.
        if (has_s) {
            _ = p.putClipped(1, row, "Sandbox available (S)", inner_w, theme.hint);
        } else if (rule) |rname| {
            var rb: [160]u8 = undefined;
            const why = std.mem.print(&rb, "Asked by rule: {s}", .{rname}) catch "Asked by permission rule";
            _ = p.putClipped(1, row, why, inner_w, theme.hint);
        } else {
            const d = std.mem.trim(u8, detail, " \t\r\n");
            if (d.len > 0) _ = p.putClipped(1, row, d, inner_w, theme.ink3);
        }
        row += 1;
    }
    var painter = OptionPacker{ .items = items, .width = inner_w };
    var oi: u16 = 0;
    while (oi < opt_h) : (oi += 1) {
        const row_items = painter.next() orelse break;
        paintOptionRow(p, row, width, row_items, theme.brand_soft);
        row += 1;
    }
}

/// The "it is working" strip, right above the input box.
///
/// It answers "is it stuck or is it thinking?": Zo's face animated with the
/// state, the elapsed seconds and what is in the queue.
///
/// The LABEL is the phase, not a generic "working". "Working" for 40 seconds
/// does not say whether the model is thinking, is already writing or whether
/// there is a hung `bash`: three very different waits that the user lives as
/// one. With the phase named, the clock reads differently ("the server has been
/// waiting 3s" and "this command has been running 30s" are not the same).
///
/// When there is a queue the queued prompts are shown too, so you know what is
/// coming next instead of having to remember it.
/// A compact plan summary; the complete checklist is kept in the history.
pub fn drawPlanBlock(p: *Painter, top: u16, width: u16, pl: plan_mod.Plan, rows: u16) void {
    p.fillRow(top, " ", .{});
    // Frame the plan as a distinct block above the input, so it is easy to
    // spot that there is a todo list and to see which step is active.
    const frame = if (pl.allDone()) "┌─" else "├─";
    _ = p.putStable(0, top, frame, 2, theme.rule);
    const done = pl.doneCount();
    const pct: usize = if (pl.len == 0) 0 else @as(usize, done) * 100 / pl.len;
    if (pl.allDone()) {
        var buf: [64]u8 = undefined;
        const txt = std.mem.print(&buf, "☑ Plan {d}/{d} ", .{ pl.len, pl.len }) catch "☑ Plan";
        var col = p.putText(1, top, txt, theme.ok);
        if (width >= 56) {
            col = paintPlanBar(p, col, top, pl.len, pl.len);
            _ = p.putClipped(col, top, " 100% \u{00b7} Complete", width -| col, theme.ok);
        } else {
            _ = p.putClipped(col, top, " \u{00b7} Complete", width -| col, theme.ok);
        }
        return;
    }

    const i = pl.currentIndex() orelse return;
    const item = pl.items[i];
    const style: vaxis.Style = if (item.status == .in_progress) theme.brand_bold else theme.brand_soft;
    var hb: [64]u8 = undefined;
    const head = std.mem.print(&hb, "{s} Plan {d}/{d}", .{ item.status.glyph(), done, pl.len }) catch return;
    var col = p.putText(1, top, head, style);
    // The bar is the "how far" at a glance; the exact numbers never leave the
    // row. Narrow terminals drop the bar before the counts.
    if (width >= 72) {
        col = p.putText(col, top, " ", style);
        col = paintPlanBar(p, col, top, done, pl.len);
        var mb: [48]u8 = undefined;
        const mid = std.mem.print(&mb, " {d}% \u{00b7} {d} open \u{00b7} ", .{ pct, pl.openCount() }) catch " \u{00b7} ";
        col = p.putText(col, top, mid, style);
    } else if (width >= 40) {
        var mb: [32]u8 = undefined;
        const mid = std.mem.print(&mb, " \u{00b7} {d} open \u{00b7} ", .{pl.openCount()}) catch " \u{00b7} ";
        col = p.putText(col, top, mid, style);
    } else {
        col = p.putText(col, top, " \u{00b7} ", style);
    }
    _ = p.putClipped(col, top, item.textOf(), width -| col, style);

    // Row two (only when the layout reserved it): the whole shape of the
    // plan as glyphs, then the NEXT pending step by name. Done steps are
    // glyphs only — their text is history, and repeating it here is what
    // the one-row summary exists to avoid.
    if (rows >= 2 and top + 1 < p.height) {
        const y = top + 1;
        p.fillRow(y, " ", .{});
        _ = p.putStable(0, y, "└─", 2, theme.rule);
        var gcol: u16 = 2;
        for (pl.items[0..pl.len], 0..) |it, idx| {
            const glyph: []const u8 = switch (it.status) {
                .done => "✓",
                .in_progress => "▸",
                .pending => "○",
            };
            const gst: vaxis.Style = switch (it.status) {
                .done => theme.ok,
                .in_progress => theme.brand_bold,
                .pending => theme.dim,
            };
            _ = idx;
            if (gcol + 2 > width) break;
            gcol = p.putText(gcol, y, glyph, gst);
            if (gcol + 1 < width) gcol = p.putText(gcol, y, " ", gst);
        }
        // The next pending step, named: "what comes after this" is the
        // second question a plan summary answers.
        var ni: usize = 0;
        while (ni < pl.len) : (ni += 1) {
            if (pl.items[ni].status == .pending) {
                var nb: [64]u8 = undefined;
                const label = std.mem.print(&nb, " next: {s}", .{pl.items[ni].textOf()}) catch break;
                _ = p.putClipped(gcol, y, label, width -| gcol, theme.dim);
                break;
            }
        }
    }
}

/// Eight cells of plan progress: filled = done. The exact count stays in the
/// `d/N` next to it; the bar is what makes "almost there" visible at a glance.
fn paintPlanBar(p: *Painter, col: u16, row: u16, done: usize, total: usize) u16 {
    const cells: usize = 8;
    const filled = if (total == 0) 0 else @min(cells, done * cells / total);
    var x = col;
    var i: usize = 0;
    while (i < cells) : (i += 1) {
        const on = i < filled;
        x = p.putText(x, row, if (on) "\u{2588}" else "\u{2591}", if (on) theme.ok else theme.line);
    }
    return x;
}

/// Picker callback for an `ask` menu.
///
/// `label` is OWNED by the picker and freed right after this returns, so an
/// answer that is kept has to be copied: `answerAskOwned` TAKES OWNERSHIP and the
/// worker frees it after the session has it. Passing `label` itself would be the
/// `gpa.free(literal)` crash, in a shape where it only shows up when the user
/// picks the first option.
/// The question panel of `ask`, for the free-text path and as the anchor of the
/// whole interaction.
///
/// It is drawn even when the picker is on top of it (the picker is centred and
/// narrower): the question has to be visible at the moment the user chooses, or
/// the menu is a list of options with no question attached, which is how you pick
/// the wrong one.
///
/// Without options this panel IS the interface: the question, a hint line, and
/// the input box right below the screen edge already in answer mode. Drawing a
/// box around "type your answer" as well would be two boxes saying the same thing.
pub fn drawAskPanel(
    p: *Painter,
    width: u16,
    height: u16,
    snap: AskSnapshot,
    waited_ms: u64,
    hit: ?*AskHit,
) void {
    if (width < 6 or height == 0) return;
    // The click map is rebuilt every frame: a stale row would answer an
    // option that is no longer painted there.
    if (hit) |h| h.* = .{};

    // The panel is ONE widget: the question and the options are in the same box,
    // which is what makes it impossible for one to erase the other. It used to be
    // two (a centred modal picker plus this box, the picker narrower), painted one
    // after the other with the box on top, and the geometry guaranteed the
    // overlap: `top = (height - box_h) / 2` here against `y0 = (height - box_h) / 4`
    // there, and this box is the WIDER one for any question over ~56 columns.
    const text_col_off: u16 = 2; // inside the borders
    const box_w: u16 = @min(@as(u16, 110), width - 4);
    const inner_w: u16 = if (box_w > 6) box_w - 4 else box_w - 2;
    const left: u16 = (width - box_w) / 2;

    // Question: hard breaks first, then wrapped. A `\n` the model wrote (its
    // "recommendation and its reason up front" is routinely two sentences on two
    // lines) used to be written into a CELL as a literal newline byte, and vaxis
    // writes those bytes raw to the terminal: the rest of the frame came out
    // interleaved with the panel text.
    const q_all = wrapTextToRows(p, snap.question, inner_w, p.arena);
    const q_cap: usize = 8;

    // Rows: border + header + question + one blank + options + blank + hint + clock
    const has_header = snap.header.len > 0;
    const opts = snap.options.len;
    const choice_rows: usize = if (opts > 0 and !snap.typing) opts + 1 else 0;
    const hdr_rows: usize = if (has_header) 1 else 0;
    const menu_rows: usize = if (choice_rows > 0) choice_rows + 1 else 0;
    const fixed_rows = hdr_rows + menu_rows + 2;
    const wanted_q = @min(q_all.len, q_cap);
    const wanted_more: usize = if (q_all.len > wanted_q) 1 else 0;
    const want_h: u16 = @intCast(fixed_rows + wanted_q + wanted_more + 2);
    // `height` is the history area, not the terminal: the answer editor and
    // status bar remain visible below the panel while the user types.
    const box_h: u16 = @min(want_h, height);
    if (height < 8 or width < 24) {
        const compact_rows = @min(height, 7);
        var fill_row: u16 = 0;
        while (fill_row < compact_rows) : (fill_row += 1) {
            expandWideCells(p.surface, fill_row, width);
            p.fillRange(0, width, fill_row, " ", theme.code_bg);
        }
        var compact_row: u16 = 0;
        const compact_w = width - 2;
        if (has_header and compact_row < compact_rows) {
            _ = p.putClipped(1, compact_row, askLineForWidth(p, snap.header, compact_w, p.arena), compact_w, theme.hint);
            compact_row += 1;
        }

        const compact_question = wrapTextToRows(p, snap.question, compact_w, p.arena);
        const reserved: u16 = if (compact_rows > 1) (if (choice_rows > 0) 2 else 1) else 0;
        const question_room = compact_rows -| compact_row -| reserved;
        const needs_more = compact_question.len > question_room;
        const q_count = if (needs_more and question_room > 0)
            @min(compact_question.len, question_room - 1)
        else
            @min(compact_question.len, question_room);
        var q_i: usize = 0;
        while (q_i < q_count and compact_row < compact_rows) : (q_i += 1) {
            _ = p.putClipped(1, compact_row, compact_question[q_i], compact_w, theme.warn_bold);
            compact_row += 1;
        }
        if (needs_more and compact_row < compact_rows and question_room > 0) {
            _ = p.putClipped(1, compact_row, "…", compact_w, theme.hint);
            compact_row += 1;
        }
        if (choice_rows > 0 and compact_row < compact_rows) {
            const idx = @min(snap.sel, snap.options.len);
            const raw_label = if (idx == snap.options.len) ask_other_label else snap.options[idx];
            const option = normalizeAskOption(p.arena, raw_label);
            var marker: [16]u8 = undefined;
            const prefix = std.mem.print(&marker, "▸ {d} ", .{idx + 1}) catch "▸ ";
            // The one visible option is the selected button: a band under it.
            const band = theme.brand_faint.fg;
            p.fillRange(1, width -| 1, compact_row, " ", .{ .bg = band });
            var st = theme.selected;
            st.bg = band;
            const used = p.putClipped(1, compact_row, prefix, compact_w, st);
            const marker_cols = used - 1;
            const label = askLineForWidth(p, option, compact_w -| marker_cols, p.arena);
            _ = p.putClipped(used, compact_row, label, compact_w -| marker_cols, st);
            if (hit) |h| {
                if (idx < h.rows.len) {
                    h.rows[idx] = compact_row;
                    h.valid[idx] = true;
                    h.left = 1;
                    h.right = width -| 1;
                }
            }
            compact_row += 1;
        }
        if (compact_row < compact_rows) {
            const hint: []const u8 = if (choice_rows > 0)
                "↑↓ choose · Enter · Esc"
            else if (snap.typing)
                "Enter sends · Esc: decide"
            else
                "Type answer below · Esc: decide";
            _ = p.putClipped(1, compact_row, askLineForWidth(p, hint, compact_w, p.arena), compact_w, theme.hint);
        }
        return;
    }
    const top: u16 = (height - box_h) / 2;
    // Keep the answer choices and help visible before spending rows on a long
    // question. If it is shortened, reserve one row to say so.
    const q_room = @as(usize, box_h - 2) -| fixed_rows;
    var q_n = @min(wanted_q, q_room);
    var q_more: usize = 0;
    if (q_n < q_all.len and q_room > 1) {
        q_n -= 1;
        q_more = q_all.len - q_n;
    }

    { // opaque background: the history behind is dense text and a box with the
        // history showing through reads as a rendering bug.
        //
        // And the wide cells are split first: a cell that claims many columns
        // makes the renderer skip the ones it covers, and the history's rule
        // would eat the panel's border.
        var br: u16 = 0;
        while (br < box_h) : (br += 1) {
            expandWideCells(p.surface, top + br, width);
            p.fillRange(left, left + box_w, top + br, " ", theme.code_bg);
        }
    }

    p.putStable(left, top, "╭", 1, theme.warn_bold);
    p.fillRange(left + 1, left + box_w - 1, top, "─", theme.warn);
    p.putStable(left + box_w - 1, top, "╮", 1, theme.warn_bold);
    p.putStable(left, top + box_h - 1, "╰", 1, theme.warn_bold);
    p.fillRange(left + 1, left + box_w - 1, top + box_h - 1, "─", theme.warn);
    p.putStable(left + box_w - 1, top + box_h - 1, "╯", 1, theme.warn_bold);
    var rr: u16 = 1;
    while (rr < box_h - 1) : (rr += 1) {
        p.putStable(left, top + rr, "│", 1, theme.warn);
        p.putStable(left + box_w - 1, top + rr, "│", 1, theme.warn);
    }

    const inner_col = left + text_col_off;
    const last_row = top + box_h - 1;
    var row: u16 = top + 1;

    if (has_header) {
        // The header is a LABEL, not the answer: `hint` instead of `warn_bold`,
        // and clipped to the box (it is up to 40 bytes and the inner width can be
        // less than that on a narrow terminal, where it used to cross the border).
        _ = p.putClipped(inner_col, row, snap.header, inner_w, theme.hint_faint);
        row += 1;
    }

    // The question: the one thing in bright bold yellow, wrapped, clipped.
    for (q_all[0..q_n]) |ln| {
        if (row >= last_row) break;
        _ = p.putClipped(inner_col, row, ln, inner_w, theme.warn_bold);
        row += 1;
    }
    if (q_more > 0 and row < last_row) {
        var mb: [48]u8 = undefined;
        const m = std.mem.print(&mb, "… {d} more lines of the question", .{q_more}) catch "…";
        _ = p.putClipped(inner_col, row, m, inner_w, theme.hint_faint);
        row += 1;
    }

    // ── the options, in this same box ──
    //
    // Before they were items of the modal picker, printed as `label  desc` with no
    // marker: `recommended` came out in the same style as the option text (it just
    // looked like the label got longer) and the highlighted row was bold blue on
    // no background, which is not a highlight. A row here is a numbered choice
    // with a real background, so "these are the options" needs no explaining.
    if (choice_rows > 0 and row < last_row) {
        row += 1; // blank line between the question and the menu
        const sel = snap.sel;
        var i: usize = 0;
        while (i < choice_rows) : (i += 1) {
            if (row >= last_row) break;
            const is_sel = (i == sel);
            const is_other = (i == opts);
            // The highlighted option is a BUTTON: a band across the panel's
            // inner width, and every run on it keeps that background.
            const band = theme.brand_faint.fg;
            var style: vaxis.Style = if (is_sel) theme.selected else if (is_other) theme.hint else vaxis.Style{};
            if (is_sel) {
                p.fillRange(left + 1, left + box_w - 1, row, " ", .{ .bg = band });
                style.bg = band;
            }
            var marker: [8]u8 = undefined;
            // Every row is NUMBERED, including the way out of the menu: an
            // unnumbered last row is the one that reads as chrome ("type your own
            // answer…" looks like a button, not a choice), and a menu whose rows
            // are not all the same shape is hard to scan.
            const mk = if (is_sel)
                std.mem.print(&marker, "▸ {d} ", .{i + 1}) catch "  "
            else
                std.mem.print(&marker, "  {d} ", .{i + 1}) catch "  ";
            const used = p.putClipped(inner_col, row, mk, inner_w, style);
            const marker_cols = used - inner_col;
            const tag_text = if (i == 0 and !is_other) " · Recommended" else "";
            const tag_cols: u16 = @intCast(columnsOf(p, tag_text));
            const keep_tag = tag_text.len > 0 and inner_w > marker_cols + tag_cols + 8;
            const label_cols = inner_w - marker_cols - (if (keep_tag) tag_cols else 0);
            const raw_label = if (is_other) ask_other_label else snap.options[i];
            const label = askLineForWidth(p, normalizeAskOption(p.arena, raw_label), label_cols, p.arena);
            const after = p.putClipped(used, row, label, label_cols, style);
            // The recommendation is STATED, not implied by being first: the
            // guidance tells the model to put its own pick first, so row 1 is
            // what Enter takes. It used to be printed INSTEAD of the option (as
            // the picker's `desc`, which also made it read like a longer label).
            if (keep_tag) {
                var tag_style = if (is_sel) theme.ok else theme.hint;
                if (is_sel) tag_style.bg = band;
                _ = p.putClipped(after, row, tag_text, tag_cols, tag_style);
            }
            if (hit) |h| {
                if (i < h.rows.len) {
                    h.rows[i] = row;
                    h.valid[i] = true;
                    h.left = inner_col;
                    h.right = left + box_w - 1;
                }
            }
            row += 1;
        }
        // The recommendation is stated, not implied: the guidance tells the model
        // to put its own pick first, so row 1 IS the answer the panel expects
        // Enter to take.
    }

    // ── hint + clock ──
    //
    // These two rows were `brand_faint` (#3b4261) on #1a1b26, about 1.9:1: the
    // only text in the panel telling the user that the arrow keys do something,
    // drawn in the one tone of the palette that cannot be read.
    // The full hint when it FITS, the key-only form otherwise: at 40 columns
    // the long one was cut at "Esc:", which is the half that matters lost.
    const hint_long: []const u8 = if (snap.typing)
        "Enter sends · Esc: You decide"
    else if (choice_rows > 0)
        "↑↓ choose · Enter answers · Esc: You decide"
    else
        "Type your answer below · Enter sends · Esc: You decide";
    const hint_short: []const u8 = if (snap.typing)
        "Enter · Esc"
    else if (choice_rows > 0)
        "↑↓ · Enter · Esc"
    else
        "Type · Enter · Esc";
    const hint_txt: []const u8 = if (columnsOf(p, hint_long) <= inner_w) hint_long else hint_short;
    if (hint_txt.len > 0 and row < last_row) {
        _ = p.putClipped(inner_col, row, hint_txt, inner_w, theme.hint);
    }
    row += 1;

    if (row < last_row) {
        var wb: [32]u8 = undefined;
        const w = std.mem.print(&wb, "Waiting {d}s", .{waited_ms / 1000}) catch "";
        if (w.len > 0) {
            _ = p.putClipped(inner_col, row, w, inner_w, theme.hint_faint);
        }
    }
}

/// Columns a text occupies, grapheme by grapheme.
///
/// `p.measure` and NOT `.len`: the question can contain `…`, `—` or a `◆` from a
/// tool name, and measuring in bytes gives a box three columns too wide (or two
/// too narrow), which is the `rowText` trap AGENTS.md documents.
fn columnsOf(p: *const Painter, text: []const u8) usize {
    var n: usize = 0;
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| n += p.measure(g.bytes(text));
    return n;
}

fn normalizeAskOption(arena: std.mem.Allocator, text: []const u8) []const u8 {
    const out = arena.alloc(u8, text.len) catch return text;
    var n: usize = 0;
    var pending_space = false;
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) {
            pending_space = n > 0;
            continue;
        }
        if (pending_space) {
            out[n] = ' ';
            n += 1;
            pending_space = false;
        }
        out[n] = byte;
        n += 1;
    }
    return out[0..n];
}

/// Keeps a menu choice on one visual row and makes truncation explicit.
fn askLineForWidth(p: *const Painter, text: []const u8, width: u16, arena: std.mem.Allocator) []const u8 {
    if (columnsOf(p, text) <= width or width == 0) return text;
    const ellipsis = "…";
    const ellipsis_width = p.measure(ellipsis);
    if (ellipsis_width > width) return "";
    const max_text_width = width - ellipsis_width;
    var out: std.ArrayList(u8) = .empty;
    var used: u16 = 0;
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const bytes = g.bytes(text);
        const w = p.measure(bytes);
        if (w > max_text_width -| used) break;
        out.appendSlice(arena, bytes) catch return text;
        used += w;
    }
    out.appendSlice(arena, ellipsis) catch return text;
    return out.items;
}

/// Rows a text takes at `width` columns, as slices into `text`.
///
/// A `[]const []const u8` of ROWS rather than a count: the draw needs both the
/// height (to size the box) and the pieces (to paint them), and counting first
/// then walking again is two implementations of the same wrap that will disagree.
fn wrapTextToRows(p: *const Painter, text: []const u8, width: u16, arena: std.mem.Allocator) []const []const u8 {
    if (width == 0) return &.{};
    var rows: std.ArrayList([]const u8) = .empty;
    // HARD BREAKS FIRST, then wrap each line. This used to be one pass over the
    // graphemes with no notion of `\n`: a newline was measured as a 1-column
    // grapheme (`gwidth` returns -1 for a control and the measure clamps to 1),
    // so it ended up INSIDE a row, and `putStable` wrote that byte into a cell.
    // vaxis writes cell bytes raw, so the raw `\n` went to the terminal and the
    // rest of the frame came out interleaved with the text. The model's own
    // schema asks for "your recommendation and its reason up front", i.e. two
    // lines, so this was the normal case and not an edge case.
    var hard = std.mem.splitScalar(u8, text, '\n');
    while (hard.next()) |line| {
        wrapOneLine(p, line, width, arena, &rows);
    }
    return rows.items;
}

/// One hard line into `rows`, wrapped at `width` columns.
fn wrapOneLine(
    p: *const Painter,
    line: []const u8,
    width: u16,
    arena: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
) void {
    if (line.len == 0) {
        // An empty hard line is an empty ROW, and it has to survive: dropping it
        // would glue the paragraph above to the one below.
        rows.append(arena, "") catch return;
        return;
    }
    var start: usize = 0;
    var col: u16 = 0;
    var pos: usize = 0;
    var break_pos: usize = 0;
    var break_col: u16 = 0;
    var it = vaxis.unicode.graphemeIterator(line);
    while (it.next()) |g| {
        const gb = g.bytes(line);
        const before = pos;
        pos += gb.len;
        const w: u16 = p.measure(gb);
        if (col + w > width and col > 0) {
            if (break_pos > start) {
                rows.append(arena, line[start..break_pos]) catch return;
                start = break_pos;
                col -= break_col;
            } else {
                rows.append(arena, line[start..before]) catch return;
                start = before;
                col = 0;
            }
            break_pos = 0;
            break_col = 0;
            if (col + w > width and col > 0) {
                rows.append(arena, line[start..before]) catch return;
                start = before;
                col = 0;
            }
        }
        col += w;
        if (std.mem.eql(u8, gb, " ") or std.mem.eql(u8, gb, "\t")) {
            break_pos = pos;
            break_col = col;
        }
    }
    if (start < line.len) rows.append(arena, line[start..]) catch {};
}

/// The Editor's `Measurer`, bound to this frame's Painter.
///
/// It is the bridge that makes the input's wrap and the input's paint the SAME
/// wrap: `vaxis.unicode` for what a grapheme is and `p.measure` (which is
/// `ctx.stringWidth`) for how wide it is on THIS terminal.
/// The chips of what the prompt carries, for the manifest row above the
/// input: file mentions (with their ranges), staged images, pasted blocks,
/// snippets and a leading command. Empty when there is nothing structured to
/// show. Everything comes from the text plus the side state, never from
/// parsing a rendered string.
pub fn promptManifest(self: *Model, arena: std.mem.Allocator) []const promptseg.Item {
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < self.draft_images.len) : (i += 1) {
        const img = self.draft_images.images[i];
        const base = if (img.path.len > 0) std.fs.path.basename(img.path) else "image";
        names.append(arena, base) catch {};
    }
    const s = promptseg.summarize(arena, self.ed.text(), names.items) catch return &.{};
    return s.items;
}

/// Paints the manifest row: the chips on the left, and what Enter will do on
/// the right (the one thing the user needs to know before pressing it).
pub fn drawPromptManifest(p: *Painter, row: u16, width: u16, items: []const promptseg.Item, enter_label: []const u8) void {
    if (row >= p.height or width < 10) return;
    p.fillRange(0, width, row, " ", .{});
    var col: u16 = 1;
    for (items) |it| {
        if (col + 4 >= width) break;
        const style: vaxis.Style = switch (it.kind) {
            .command => theme.brand_bold,
            .file => theme.accent,
            .image => theme.ok,
            .paste => theme.hint,
            .snippet => theme.code_kw,
        };
        col = p.putClipped(col, row, it.label, width -| col -| 2, style);
        if (col + 3 < width) col = p.putClipped(col, row, " · ", 3, theme.line_bright);
    }
    const elen: u16 = @intCast(@min(enter_label.len, @as(usize, std.math.maxInt(u16))));
    if (elen > 0 and col + elen + 2 < width) {
        _ = p.putClipped(width -| (elen + 2), row, enter_label, width, theme.key_hint);
    }
}

/// The label of the Enter action, in the order the key handler decides it.
pub fn enterActionLabel(self: *Model) []const u8 {
    if (self.askActive()) return "enter: answer";
    if (self.isBusy()) return "enter: queue";
    if (self.ed.text().len > 0 and self.ed.text()[0] == '!') return "enter: run";
    return "enter: send";
}

pub fn editorMeasurer(p: *const Painter) ed.Measurer {
    return .{ .ctx = @ptrCast(p), .step = graphemeStep };
}

fn graphemeStep(ctx: *const anyopaque, text: []const u8, i: usize) ed.Step {
    const p: *const Painter = @ptrCast(@alignCast(ctx));
    const rest = text[i..];
    var it = vaxis.unicode.graphemeIterator(rest);
    const g = it.next() orelse return .{ .cols = 1, .end = text.len };
    const b = g.bytes(rest);
    return .{ .cols = p.measure(b), .end = i + b.len };
}

/// The composer's footer: the ONE place where the state is shown.
///
/// It replaced two widgets that said the same thing in two places:
///
///  * the ACTIVITY STRIP, a row above the hairline that said "thinking",
///    "streaming", "running Bash · 1.2s";
///  * the STATUS ROW, a row under the input that held a face and the model's
///    name with nothing in between — which on screen read as a stray emoticon
///    in the corner of an otherwise empty row.
///
/// Now there is one surface, and it is the last row of the composer's own
/// sunken well: the mascot on the left with its legend, the session's numbers
/// on the right. The state is in ONE place, and it is in the same object as
/// the thing the user is looking at.
///
/// ## What the mascot is and what the words are
///
/// The face says the STATE (in its mood's colour) and the words say the
/// DETAIL ("running Bash · 1.2s"). They are one widget, not two: a mascot with
/// no legend is a doodle, and a legend with no mascot is what this row was
/// before.
/// The composer's footer: the ONE place where the state is shown.
///
/// It replaced two widgets that said the same thing in two places:
///
///  * the ACTIVITY STRIP, a row above the hairline that said "thinking",
///    "streaming", "running Bash · 1.2s";
///  * the STATUS ROW, a row under the input that held a face and the model's
///    name with nothing in between — which on screen read as a stray emoticon
///    in the corner of an otherwise empty row.
///
/// Now there is one surface, and it is the last row of the composer's own
/// sunken well: the mascot on the left with its legend, the session's numbers
/// on the right. The state is in ONE place, and it is in the same object as
/// the thing the user is looking at.
///
/// ## What the mascot is and what the words are
///
/// The face says the STATE (in its mood's colour) and the words say the
/// DETAIL ("running Bash · 1.2s"). They are one widget, not two: a mascot with
/// no legend is a doodle, and a legend with no mascot is what this row was
/// before.
///
/// ## Who wins the space
///
/// The STATE wins. The face is seven columns and it is never clipped: on a
/// narrow terminal the numbers on the right go first (the scroll hint, then
/// the throughput, then the context gauge, and the model last), because a
/// half-drawn face is a drawing bug and a missing model is a command away
/// (`/model`).
/// A full-surface code-review view. It deliberately covers the transcript:
/// opening a file is a focus mode, not another box floating over the chat.
/// Every colour comes from `theme`; every number comes from structured state.
fn paintEditorColumn(
    p: *Painter,
    text: []const u8,
    marks: []const fileview.Mark,
    lang: []const u8,
    win: filerange.Range,
    x: u16,
    y: u16,
    rows: usize,
    width: u16,
    sel: ?filerange.Range,
    cursor_line: usize,
    label: ?[]const u8,
    search: []const u8,
    search_icase: bool,
    geom: ?*FileEdGeom,
    hover_line: ?usize,
) void {
    if (width < 8 or rows == 0) return;
    const gutter_digits = @max(diffview.digits(win.last), 1);
    const text_x: u16 = x + 1 + @as(u16, @intCast(gutter_digits)) + 1;
    const text_w: u16 = width -| (text_x - x);
    const row_bg = theme.code_bg.bg;
    const select_bg = theme.brand_faint.fg;
    const change_bg = theme.diff_add_line_bg.bg;

    var start_y = y;
    var body_rows = rows;
    if (label) |name| {
        // The caption owns its own row; painting the body over it would hide
        // the one line that says what the view means.
        p.fillRange(x, x + width, y, " ", .{ .bg = theme.brand_faint.fg });
        _ = p.putClipped(x + 1, y, name, width -| 2, theme.code_lang);
        start_y = y + 1;
        body_rows = rows -| 1;
    }
    // Publish the click-to-line map: same geometry the rows below are painted
    // with, so a click can never land on a line that is not there.
    if (geom) |g| {
        g.* = .{
            .active = body_rows > 0,
            .top_row = start_y,
            .rows = body_rows,
            .first_line = win.first,
        };
    }

    var state = hl.State{};
    var hits: std.ArrayList(SearchHit) = .empty;
    defer hits.deinit(p.arena);
    // Rows past the end of the file are empty, not line 10, 11… with a
    // one-digit gutter (which painted them all as "1").
    const total_lines = filerange.lineCount(text);
    var i: usize = 0;
    while (i < body_rows) : (i += 1) {
        const ln = win.first + i;
        const row = start_y + @as(u16, @intCast(i));
        if (row >= p.height) break;
        if (ln > total_lines) continue;
        const line = filerange.lineAt(text, ln);
        const changed = ln - 1 < marks.len and marks[ln - 1] == .changed;
        const selected = if (sel) |r| r.contains(ln) else false;
        const is_cursor = ln == cursor_line;

        var bg = row_bg;
        if (changed) bg = change_bg;
        if (selected) bg = select_bg;
        if (is_cursor and !selected) bg = theme.line_bright.fg;
        // Hover is the lightest band of the three (selection > cursor line >
        // hover), so pointing at a line never hides which line is selected.
        const is_hover = !selected and !is_cursor and hover_line != null and hover_line.? == ln;
        if (is_hover) bg = theme.line.fg;
        p.fillRange(x, x + width, row, " ", .{ .bg = bg });

        // Sign column: a real change marker, never a decoration on unchanged
        // lines. Without colour the `+` still says what happened.
        var sign_style = if (changed) theme.diff_add else theme.code_gutter;
        if (is_hover) sign_style.bg = bg;
        const sign: []const u8 = if (changed) "+" else " ";
        _ = p.putClipped(x, row, sign, 1, sign_style);

        // Right-aligned line number. Manual padding keeps this independent of
        // how many digits the longest line in THIS window has.
        var num_buf: [24]u8 = undefined;
        const num = std.fmt.bufPrint(&num_buf, "{d}", .{ln}) catch "";
        const pad = gutter_digits -| num.len;
        var gx = x + 1;
        var pad_style = theme.code_gutter;
        if (is_hover) pad_style.bg = bg;
        var k: usize = 0;
        while (k < pad) : (k += 1) {
            _ = p.putClipped(gx, row, " ", 1, pad_style);
            gx += 1;
        }
        var num_style: vaxis.Style = if (is_cursor or selected) theme.selected else theme.code_gutter;
        if (is_hover) num_style.bg = bg;
        _ = p.putClipped(gx, row, num, @intCast(gutter_digits - pad), num_style);

        // One highlighter state walks the visible window, so a block comment
        // opened above the viewport still colours the lines inside it.
        const segs = hl.highlightLineState(p.arena, line, lang, &state) catch &.{};
        if (segs.len == 0) {
            _ = p.putClipped(text_x, row, line, text_w, theme.code_text);
        } else {
            var col = text_x;
            for (segs) |seg| {
                if (col >= text_x + text_w) break;
                var st = seg.style;
                st.bg = bg;
                col = p.putClipped(col, row, seg.text, text_x + text_w - col, st);
            }
        }
        // Search hits are painted last, from the SAME byte ranges n/N uses —
        // a regex hit has its own width, so the query string is not enough.
        if (search.len > 0) {
            hits.clearRetainingCapacity();
            searchHits(p.arena, line, search, search_icase, &hits);
            for (hits.items) |hit| {
                const prefix = line[0..hit.start];
                var col: u16 = 0;
                var pit = vaxis.unicode.graphemeIterator(prefix);
                while (pit.next()) |g| col += p.measure(g.bytes(prefix));
                var hit_style = theme.selected;
                hit_style.bg = theme.brand_faint.fg;
                const shown = line[hit.start..@min(hit.end, line.len)];
                _ = p.putClipped(text_x + col, row, shown, text_w -| col, hit_style);
            }
        }
    }
}

/// One-column scrollbar for the picker when the list does not fit.
///
/// The footer says HOW MANY there are; the bar says WHERE you are in them.
/// Without it a picker showing 9 of 21 rows looks complete.
fn drawPickerScrollbar(p: *Painter, box_w: u16, content_top: u16, item_rows: usize, first: usize, total: usize, visible: usize) void {
    if (item_rows == 0 or visible == 0 or total <= visible) return;
    const x = box_w - 1;
    var i: usize = 0;
    while (i < item_rows) : (i += 1) {
        _ = p.putStable(x, content_top + @as(u16, @intCast(i)), "│", 1, theme.rule);
    }
    const h = item_rows;
    const thumb_len: usize = @max(1, visible * h / total);
    const max_first: usize = total - visible;
    const thumb_start: usize = @min(h - thumb_len, first * (h - thumb_len) / @max(max_first, 1));
    var t: usize = 0;
    while (t < thumb_len) : (t += 1) {
        _ = p.putStable(x, content_top + @as(u16, @intCast(thumb_start + t)), "█", 1, theme.brand);
    }
}

/// Text with an OSC-8 `file:` target, one grapheme at a time. The TUI reads
/// these links back from the painted surface to implement click-to-open.
fn putLinkedText(p: *Painter, col: u16, row: u16, text: []const u8, style: vaxis.Style, uri: []const u8) void {
    if (text.len == 0 or row >= p.height) return;
    const stable = p.arena.dupe(u8, text) catch return;
    const resolved = theme.resolve(style);
    var it = vaxis.unicode.graphemeIterator(stable);
    var c = col;
    while (it.next()) |g| {
        const b = g.bytes(stable);
        const w = p.measure(b);
        if (c + w > p.width) break;
        p.putStableLinkedResolved(c, row, b, w, resolved, .{ .uri = uri });
        c += w;
    }
}

/// A card board for the files the agent touched. It is the review queue:
/// every row is a real `FileIntelEntry`, with honest +/− stats and a path that
/// is a clickable link to the editor.
pub fn drawFileBoard(p: *Painter, width: u16, height: u16, self: *const Model) void {
    if (!self.file_board_active) return;
    if (width < 30 or height < 10) {
        if (width > 0 and height > 0) {
            p.fillRange(0, width, 0, " ", theme.code_bg);
            _ = p.putClipped(0, 0, "board needs 30x10", width, theme.hint);
        }
        return;
    }
    var r: u16 = 0;
    while (r < height) : (r += 1) p.fillRange(0, width, r, " ", theme.code_bg);

    const n = @min(self.file_intel_len, max_file_intel);
    p.fillRange(0, width, 0, " ", .{ .bg = theme.brand_faint.fg });
    _ = p.putText(1, 0, "FILE INTELLIGENCE", theme.brand_hi);
    var head_buf: [64]u8 = undefined;
    const head = std.mem.print(&head_buf, "{d} file{s} touched", .{ n, if (n == 1) "" else "s" }) catch "";
    _ = p.putClipped(width -| (@as(u16, @intCast(head.len)) + 1), 0, head, width, theme.ink2);
    {
        var hb: [textcap.scratchFor(180)]u8 = undefined;
        const gh = textcap.clipInto("↑↓/j k select · g/G ends · Enter open · Ctrl+Enter mention in prompt · Ctrl+D diff · Esc close", width -| 2, &hb);
        _ = p.putClipped(1, 1, gh, width -| 2, theme.key_hint);
    }

    var max_change: usize = 1;
    for (self.file_intel[0..n]) |e| max_change = @max(max_change, e.added + e.removed);

    const body_h: usize = height - 3;
    const first: usize = if (self.file_board_sel >= body_h / 3) self.file_board_sel - body_h / 3 else 0;
    var shown: usize = 0;
    var i: usize = first;
    while (i < n and shown + 2 < body_h) : (i += 1) {
        const e = &self.file_intel[i];
        const path = e.pathOf();
        const chip = self.fileIntelLabel(path);
        const op = Model.fileIntelOpWord(e);
        const selected = i == self.file_board_sel;
        const y = 2 + @as(u16, @intCast(shown * 3));
        // The selected card is a BAND: the two rows are filled first and every
        // run painted on them keeps that background, so no text punches a hole.
        const band = theme.brand_faint.fg;
        const card_bg: vaxis.Style = if (selected) .{ .bg = band } else .{ .bg = theme.code_bg.bg };
        p.fillRange(1, width -| 1, y, " ", card_bg);
        p.fillRange(1, width -| 1, y + 1, " ", card_bg);
        var st_marker = if (selected) theme.brand else theme.gutter;
        var st_text = theme.ink;
        var st_chip = theme.code_lang;
        var st_path = if (selected) theme.selected else theme.ink;
        var st_stat = theme.diff_stat_add;
        var st_hint = theme.hint;
        if (selected) {
            st_marker.bg = band;
            st_text.bg = band;
            st_chip.bg = band;
            st_path.bg = band;
            st_stat.bg = band;
            st_hint.bg = band;
        }

        _ = p.putClipped(2, y, if (selected) "▸" else " ", 1, st_marker);
        _ = p.putClipped(4, y, op, 9, st_text);
        var col: u16 = 14;
        if (chip.has) {
            col = p.putClipped(col, y, "[", 1, st_chip);
            col = p.putClipped(col, y, chip.label, @intCast(@min(chip.label.len, 12)), st_chip);
            col = p.putClipped(col, y, "]", 1, st_chip) + 1;
        }
        // The stats are placed first and the path gets only what is left:
        // shortening to a guessed reserve let the name run INTO the numbers
        // on a narrow board ("mentions.zig+61 -9").
        var stat_buf: [128]u8 = undefined;
        const stat = std.mem.print(&stat_buf, "+{d} -{d}", .{ e.added, e.removed }) catch "";
        const stat_x: u16 = width -| (@as(u16, @intCast(stat.len)) + 2);
        const path_room: u16 = if (stat_x > col + 1) stat_x - col - 1 else 0;
        if (path_room >= 4) {
            var path_buf: [200]u8 = undefined;
            const shown_path = filechange.shortenPathInto(&path_buf, path, @intCast(path_room));
            const uri = if (std.mem.startsWith(u8, path, "/"))
                std.fmt.allocPrint(p.arena, "file://{s}", .{path}) catch ""
            else
                std.fmt.allocPrint(p.arena, "file:{s}", .{path}) catch "";
            // Hard guarantee: whatever the shortener returns never crosses
            // into the stats column.
            var clip_buf: [200]u8 = undefined;
            const clipped = textcap.clipInto(shown_path, path_room, &clip_buf);
            putLinkedText(p, col, y, clipped, st_path, uri);
        }
        _ = p.putClipped(stat_x, y, stat, width, st_stat);

        // Magnitude bar: proportional to the largest change in THIS board,
        // never an invented number or a fake percentage.
        const total_change = @as(usize, e.added) + @as(usize, e.removed);
        const cells: usize = @min(16, @max(1, total_change * 16 / max_change));
        var bar: std.ArrayList(u8) = .empty;
        for (0..16) |k| bar.appendSlice(p.arena, if (k < cells) "█" else "░") catch {};
        var st_bar = if (total_change == 0) theme.gutter else theme.diff_stat_add;
        if (selected) st_bar.bg = band;
        _ = p.putClipped(5, y + 1, bar.items, 16, st_bar);
        const add_bar: []const u8 = if (e.added > 0) "added" else "unchanged";
        _ = p.putClipped(24, y + 1, add_bar, 16, st_hint);
        shown += 1;
    }
    const foot = height - 1;
    p.fillRange(0, width, foot, " ", .{ .bg = theme.brand_faint.fg });
    var total_add: usize = 0;
    var total_rem: usize = 0;
    for (self.file_intel[0..n]) |e| {
        total_add += e.added;
        total_rem += e.removed;
    }
    var foot_buf: [128]u8 = undefined;
    const foot_text = std.mem.print(&foot_buf, "review queue · {d}/{d} · +{d} −{d}", .{
        if (n == 0) 0 else self.file_board_sel + 1, n, total_add, total_rem,
    }) catch "";
    _ = p.putClipped(1, foot, foot_text, width -| 2, theme.key_hint);
}

/// Full-surface view of the tasks the agent decided to wait for. This is a
/// reading surface, not a control panel: presenting a watch must never cancel
/// it or claim knowledge the background registry does not have.
/// The one-line "this surface needs more room" notice. It shortens itself to
/// fit: "queue needs 30x8" clipped to twelve columns used to read
/// "queue needs ", a sentence with no numbers in it.
fn paintNeedsSize(p: *Painter, width: u16, name: []const u8, w: u16, h: u16) void {
    if (width == 0) return;
    var buf: [48]u8 = undefined;
    const msg = if (@as(usize, width) >= name.len + 10)
        std.mem.print(&buf, "{s} needs {d}x{d}", .{ name, w, h }) catch name
    else
        std.mem.print(&buf, "min {d}x{d}", .{ w, h }) catch "";
    _ = p.putClipped(0, 0, msg, width, theme.hint);
}

pub fn drawListening(p: *Painter, width: u16, height: u16, self: *const Model) void {
    if (!self.listening_active) return;
    var r: u16 = 0;
    while (r < height) : (r += 1) p.fillRange(0, width, r, " ", theme.code_bg);
    if (width < 30 or height < 8) {
        paintNeedsSize(p, width, "listening", 30, 8);
        return;
    }

    const n = self.listening.count();
    p.fillRange(0, width, 0, " ", .{ .bg = theme.brand_faint.fg });
    _ = p.putText(1, 0, "LISTENING", theme.brand_hi);
    var head: [64]u8 = undefined;
    const title = std.mem.print(&head, "{d} task{s} watched", .{ n, if (n == 1) "" else "s" }) catch "";
    _ = p.putClipped(width -| (@as(u16, @intCast(title.len)) + 1), 0, title, width, theme.ink2);
    {
        var hb: [textcap.scratchFor(160)]u8 = undefined;
        const gh = textcap.clipInto("The agent is waiting for these to finish, then continues automatically · q/Esc close", width -| 2, &hb);
        _ = p.putClipped(1, 1, gh, width -| 2, theme.key_hint);
    }

    const now_ms = @constCast(self).nowMs();
    var shown: usize = 0;
    for (self.listening.items.items) |*w| {
        if (shown + 2 >= height) break;
        const y = 2 + @as(u16, @intCast(shown * 2));
        // The watched-task row is a band, and every run on it keeps the band
        // background: a fill with foreground-only text punches holes in it.
        const band = theme.brand_faint.fg;
        p.fillRange(1, width -| 1, y, " ", .{ .bg = band });
        var st_icon = theme.brand;
        var st_text = theme.ink;
        var st_age = theme.hint;
        st_icon.bg = band;
        st_text.bg = band;
        st_age.bg = band;
        _ = p.putClipped(2, y, "◉", 1, st_icon);
        var label: [160]u8 = undefined;
        const text = std.mem.print(&label, "{s} {d} · {s}", .{ w.kind.word(), w.id, w.labelOf() }) catch "";
        var dur_buf: [24]u8 = undefined;
        const age: []const u8 = if (w.started_ms == 0)
            ""
        else
            duration.format(&dur_buf, now_ms -| w.started_ms);
        // Reserve columns for the age ONLY when there is one: a fixed 26 made
        // the label 14 columns wide at width 40 for nothing.
        const age_w: u16 = @intCast(columnsOf(p, age));
        const right_pad: u16 = if (age.len > 0) age_w + 2 else 1;
        const label_x: u16 = 4;
        const avail: u16 = if (width > label_x + right_pad) width - label_x - right_pad else 1;
        var cbuf: [textcap.scratchFor(200)]u8 = undefined;
        const clipped = textcap.clipInto(text, avail, &cbuf);
        _ = p.putClipped(label_x, y, clipped, avail, st_text);
        if (age.len > 0) {
            _ = p.putClipped(width -| (age_w + 2), y, age, width, st_age);
        }
        shown += 1;
    }
    const foot = height - 1;
    p.fillRange(0, width, foot, " ", .{ .bg = theme.brand_faint.fg });
    {
        var fb: [textcap.scratchFor(120)]u8 = undefined;
        const gf = textcap.clipInto("No polling needed: each completion is injected when it happens.", width -| 2, &fb);
        _ = p.putClipped(1, foot, gf, width -| 2, theme.key_hint);
    }
}

/// Full-surface queue editor. Rows come from the owned snapshot, never from
/// the live queue: the draw must not take the queue lock.
pub fn drawQueueView(p: *Painter, width: u16, height: u16, self: *const Model) void {
    if (!self.queue_view_active) return;
    var r: u16 = 0;
    while (r < height) : (r += 1) p.fillRange(0, width, r, " ", theme.code_bg);
    if (width < 30 or height < 8) {
        paintNeedsSize(p, width, "queue", 30, 8);
        return;
    }

    const n = self.queue_view_items.items.len;
    p.fillRange(0, width, 0, " ", .{ .bg = theme.brand_faint.fg });
    _ = p.putText(1, 0, "QUEUE", theme.brand_hi);
    var head: [64]u8 = undefined;
    const title = std.mem.print(&head, "{d} prompt{s} waiting", .{ n, if (n == 1) "" else "s" }) catch "";
    _ = p.putClipped(width -| (@as(u16, @intCast(title.len)) + 1), 0, title, width, theme.ink2);
    _ = p.putClipped(1, 1, "\u{2191}\u{2193}/jk select \u{00b7} g/G ends \u{00b7} Enter edit \u{00b7} d drop \u{00b7} J/K reorder \u{00b7} q/Esc close", width -| 2, theme.key_hint);

    const rows: usize = height - 3;
    const first: usize = if (rows == 0) 0 else if (self.queue_view_sel >= rows) self.queue_view_sel - rows + 1 else 0;
    var i: usize = 0;
    while (i < rows and first + i < n) : (i += 1) {
        const idx = first + i;
        const it = self.queue_view_items.items[idx];
        const y = 2 + @as(u16, @intCast(i));
        const sel = idx == self.queue_view_sel;
        const band = theme.brand_faint.fg;
        var st_marker = theme.brand;
        var st_num = theme.hint;
        var st_mode = theme.dim;
        var st_text = if (sel) theme.selected else theme.ink;
        var st_more = theme.hint;
        if (sel) {
            p.fillRange(1, width -| 1, y, " ", .{ .bg = band });
            st_marker.bg = band;
            st_num.bg = band;
            st_mode.bg = band;
            st_text.bg = band;
            st_more.bg = band;
        }
        _ = p.putClipped(2, y, if (sel) "\u{25b8}" else " ", 1, st_marker);
        var nb: [16]u8 = undefined;
        const num = std.mem.print(&nb, "{d}", .{idx + 1}) catch "";
        _ = p.putClipped(4, y, num, 4, st_num);
        const mode: []const u8 = switch (it.mode) {
            .normal => "turn",
            .pipeline => "pipe",
            .review => "review",
            .resumed => "retry",
        };
        _ = p.putClipped(8, y, mode, 7, st_mode);
        // One line per row: the first one. The full text is what Enter edits.
        const end = std.mem.indexOfScalar(u8, it.text, '\n') orelse it.text.len;
        const x = p.putClipped(16, y, it.text[0..end], width -| 18, st_text);
        if (end < it.text.len and x + 1 < width) _ = p.putText(x, y, "\u{2026}", st_more);
    }

    const foot = height - 1;
    p.fillRange(0, width, foot, " ", .{ .bg = theme.brand_faint.fg });
    _ = p.putClipped(1, foot, "The queue runs oldest first \u{00b7} an edited prompt keeps its turn's mode and scoped rules.", width -| 2, theme.key_hint);
}

/// Read-only viewer for a paste pill body. Only the visible hard lines are
/// painted, so a big paste costs a window, not a re-wrap of the whole body
/// every frame.
pub fn drawPillView(p: *Painter, width: u16, height: u16, self: *const Model) void {
    if (!self.pill_view_active) return;
    if (self.pill_view_idx >= self.paste_blocks.items.len) return;
    const b = self.paste_blocks.items[self.pill_view_idx];
    var r: u16 = 0;
    while (r < height) : (r += 1) p.fillRange(0, width, r, " ", theme.code_bg);
    if (width < 20 or height < 6) {
        paintNeedsSize(p, width, "preview", 20, 6);
        return;
    }

    p.fillRange(0, width, 0, " ", .{ .bg = theme.brand_faint.fg });
    var hb: [96]u8 = undefined;
    const title = std.mem.print(&hb, "PASTED #{d} \u{00b7} {d} lines \u{00b7} {d} bytes", .{ b.id, b.lines, b.text.len }) catch "PASTED";
    _ = p.putText(1, 0, title, theme.brand_hi);
    if (self.pill_view_copied) {
        // OSC 52 is invisible: say it happened until the next key.
        const done = "copied";
        _ = p.putClipped(width -| (@as(u16, @intCast(done.len)) + 1), 0, done, width, theme.ok);
    } else {
        var pb: [40]u8 = undefined;
        const pos = std.mem.print(&pb, "{d}/{d}", .{ self.pill_view_top + 1, self.pill_view_lines }) catch "";
        if (pos.len + 2 < width) {
            _ = p.putClipped(width -| (@as(u16, @intCast(pos.len)) + 1), 0, pos, width, theme.ink2);
        }
    }
    if (self.pill_view_search) {
        var qb: [192]u8 = undefined;
        const hint = std.mem.print(&qb, "(find) '{s}' \u{00b7} {d} matches \u{00b7} Enter/N next \u{00b7} Esc close", .{ self.pillQuery(), self.pill_view_matches }) catch "";
        _ = p.putClipped(1, 1, hint, width -| 2, theme.key_hint);
    } else {
        // The full list does not fit in a narrow terminal; the short one keeps
        // the two keys that change the pill (copy, expand) and the way out.
        const full = "\u{2191}\u{2193}/jk \u{00b7} PgUp/PgDn \u{00b7} g/G \u{00b7} / find \u{00b7} y copy \u{00b7} e expand \u{00b7} q/Esc close";
        const short = "\u{2191}\u{2193} \u{00b7} / find \u{00b7} y copy \u{00b7} e expand \u{00b7} q/Esc close";
        _ = p.putClipped(1, 1, if (width >= 70) full else short, width -| 2, theme.key_hint);
    }

    const rows: u16 = height - 2;
    // The page size for PgUp/PgDn is decided by the frame that just painted.
    @constCast(self).pill_view_rows = rows;
    var it = std.mem.splitScalar(u8, b.text, '\n');
    var line: usize = 0;
    var painted: u16 = 0;
    while (it.next()) |ln| : (line += 1) {
        if (line < self.pill_view_top) continue;
        if (painted >= rows) break;
        const style: vaxis.Style = if (self.pillViewLineMatches(ln))
            (if (line == self.pill_view_top) theme.search_match_current else theme.search_match)
        else
            theme.ink;
        _ = p.putClipped(1, 2 + painted, ln, width -| 2, style);
        painted += 1;
    }
}

/// One column of the dashboard: a cursor that stops at `bottom` instead of
/// painting past the panel.
const DashCol = struct {
    p: *Painter,
    x: u16,
    y: u16,
    w: u16,
    bottom: u16,
    /// Rows to drop before painting (the single-column scroll). They are still
    /// counted, so the key handler knows how far it can scroll.
    skip: usize = 0,
    /// Logical rows this column produced, painted or skipped.
    count: usize = 0,

    fn section(self: *DashCol, title: []const u8) void {
        self.count += 1;
        if (self.skip > 0) {
            self.skip -= 1;
            return;
        }
        if (self.y + 1 >= self.bottom) return;
        _ = self.p.putClipped(self.x, self.y, title, self.w, theme.brand_hi);
        self.y += 1;
    }

    fn kv(self: *DashCol, label: []const u8, value: []const u8) void {
        if (value.len == 0) return;
        self.count += 1;
        if (self.skip > 0) {
            self.skip -= 1;
            return;
        }
        if (self.y >= self.bottom) return;
        var lb: [64]u8 = undefined;
        const lab = std.mem.print(&lb, "{s: <12}", .{label}) catch label;
        const x = self.p.putClipped(self.x, self.y, lab, self.w, theme.ink3);
        _ = self.p.putClipped(x, self.y, value, self.w -| (x - self.x), theme.ink);
        self.y += 1;
    }
};

/// The model name the footer shows: the answering one, else the last
/// resolved catalogue name, else the provider default.
pub fn shownModelName(m: *Model) []const u8 {
    if (m.status_model_len == 0 and !m.status_model_tried) resolveStatusModel(m);
    const model = agent.curAnswering();
    if (model.len > 0) return model;
    if (m.status_model_len > 0) return m.status_model_buf[0..m.status_model_len];
    return agent.activeProviderDef(m.environ orelse agent.environ_global).default_model;
}

/// The permission mode as a word, for the statusline and the dashboard.
pub fn permModeWord() []const u8 {
    return switch (agent.currentPermMode()) {
        .default => "build",
        .accept_edits => "accept-edits",
        .read_only => "plan",
        .bypass => "bypass",
    };
}

fn dashTurn(m: *Model, c: *DashCol) void {
    c.section("TURN");
    const act = m.activity();
    const phase: []const u8 = if (act.perm) "permission" else if (act.ask) "question" else if (act.busy) "working" else "idle";
    c.kv("phase", phase);
    var db: [24]u8 = undefined;
    c.kv("elapsed", duration.format(&db, m.busyMillis()));
    c.kv("model", shownModelName(m));
    c.kv("mode", permModeWord());
    c.kv("effort", agent.effectiveEffort().label());
    c.kv("view", m.view_mode.name());
}

fn dashContext(m: *Model, c: *DashCol) void {
    c.section("CONTEXT");
    var ub: [16]u8 = undefined;
    var lb: [16]u8 = undefined;
    var b: [64]u8 = undefined;
    const limit = compaction.contextLimit(m.environ orelse agent.environ_global);
    const used: u64 = if (agent.ctx_used > 0) @intCast(agent.ctx_used) else 0;
    const lim: u64 = if (limit > 0) @intCast(limit) else 0;
    c.kv("used", std.mem.print(&b, "{s} / {s} ({d}%{s})", .{
        shortCount(&ub, used),
        shortCount(&lb, lim),
        agent.ctx_pct,
        if (agent.ctx_real) @as([]const u8, "") else " est",
    }) catch "");
    const cs = cacheStats();
    if (cs.requests >= 2) {
        var cb: [32]u8 = undefined;
        c.kv("cache", std.mem.print(&cb, "{d:.0}% of {d} requests", .{ cs.hitRatePct(), cs.requests }) catch "");
    }
    c.kv("compaction", @tagName(compaction.mode(m.environ orelse agent.environ_global)));
}

fn dashPlan(m: *Model, c: *DashCol) void {
    c.section("PLAN");
    const pl = m.planCopy();
    if (pl.isEmpty()) {
        c.kv("status", "none");
        return;
    }
    const done = pl.doneCount();
    const pct: usize = if (pl.len == 0) 0 else @as(usize, done) * 100 / pl.len;
    var b: [48]u8 = undefined;
    c.kv("progress", std.mem.print(&b, "{d}/{d} ({d}%)", .{ done, pl.len, pct }) catch "");
    if (pl.currentIndex()) |i| c.kv("current", pl.items[@as(usize, i)].textOf());
    var ob: [16]u8 = undefined;
    c.kv("open", std.mem.print(&ob, "{d}", .{pl.openCount()}) catch "");
}

fn dashQueue(m: *Model, c: *DashCol) void {
    c.section("QUEUE");
    var b: [16]u8 = undefined;
    c.kv("waiting", std.mem.print(&b, "{d}", .{m.queuedCount()}) catch "");
    if (m.queuedNext()) |next| {
        // The slice belongs to the queue: clip it into our own buffer now.
        var cap: [72]u8 = undefined;
        const one = textcap.clipInto(std.mem.trim(u8, next, " \t\r\n"), 60, &cap);
        c.kv("next", one);
    }
}

fn dashBackground(m: *Model, c: *DashCol) void {
    c.section("BACKGROUND");
    var b: [48]u8 = undefined;
    c.kv("listening", std.mem.print(&b, "{d}", .{m.listening.count()}) catch "");
    var bb: [32]u8 = undefined;
    c.kv("jobs", m.bg.statusLine(&bb));
    {
        var wb: [48]u8 = undefined;
        const wtxt = std.mem.print(&wb, "{s} · {d} tracked", .{
            if (agent.watch_enabled) "on" else "paused",
            agent.watchTrackedCount(m),
        }) catch "";
        c.kv("watch", wtxt);
    }
    const act = m.activity();
    if (act.subagent_total > 0) {
        var sb: [32]u8 = undefined;
        c.kv("subagents", std.mem.print(&sb, "{d}/{d}", .{ act.subagent_completed, act.subagent_total }) catch "");
    }
}

/// A trend as block glyphs, oldest at the left: the shape is what matters,
/// the exact number is on the row above.
fn sparkline(buf: []u8, values: []const usize) []const u8 {
    if (values.len == 0 or buf.len < 3) return "";
    var lo = values[0];
    var hi = values[0];
    for (values[1..]) |v| {
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    const glyphs = [_][]const u8{ "\u{2581}", "\u{2582}", "\u{2583}", "\u{2584}", "\u{2585}", "\u{2586}", "\u{2587}", "\u{2588}" };
    const n = @min(values.len, buf.len / 3);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const level: usize = if (hi == lo) 0 else (values[i] - lo) * 7 / (hi - lo);
        @memcpy(buf[i * 3 ..][0..3], glyphs[@min(level, 7)]);
    }
    return buf[0 .. n * 3];
}

fn dashMemory(m: *Model, c: *DashCol) void {
    c.section("MEMORY");
    var b: [48]u8 = undefined;
    if (m.diag_monitor.last()) |smp| {
        c.kv("rss", std.mem.print(&b, "{d:.0} MiB", .{@as(f64, @floatFromInt(smp.vm_rss_kb)) / 1024.0}) catch "");
    }
    // The trend comes from the same samples /diag reads: no second source.
    const mon = &m.diag_monitor;
    if (mon.len > 0) {
        var vals: [16]usize = undefined;
        const take = @min(mon.len, vals.len);
        for (0..take) |i| {
            const smp = mon.at(mon.len - take + i) orelse continue;
            vals[i] = smp.vm_rss_kb;
        }
        var sbuf: [16 * 3]u8 = undefined;
        c.kv("trend", sparkline(&sbuf, vals[0..take]));
    }
    c.kv("transcript", std.mem.print(&b, "{d} paragraphs \u{00b7} {d} cached", .{ m.paras.items.len, m.seg_cache.items.len }) catch "");
    c.kv("workers", std.mem.print(&b, "{d}", .{m.workers.load(.seq_cst)}) catch "");
}

fn dashSession(m: *Model, c: *DashCol) void {
    c.section("SESSION");
    if (m.session) |s| c.kv("id", &s.id);
    if (m.status_cost_len > 0) c.kv("cost", m.status_cost_buf[0..m.status_cost_len]);
    const om: []const u8 = switch (m.outputMode()) {
        .compact => "compact",
        .clean => "clean",
        .verbose => "verbose",
    };
    c.kv("output", om);
    if (agent.freeAutoOn()) c.kv("free-auto", agent.freeAutoLabel(c.p.arena));
}

/// The command center: every piece of structured state on one live screen.
/// Two columns when there is width, one otherwise; nothing here invents a
/// number, and nothing is parsed back out of rendered text.
pub fn drawDashboard(p: *Painter, width: u16, height: u16, self: *Model) void {
    if (!self.dash_active) return;
    var r: u16 = 0;
    while (r < height) : (r += 1) p.fillRange(0, width, r, " ", theme.code_bg);
    if (width < 30 or height < 10) {
        paintNeedsSize(p, width, "dashboard", 30, 10);
        return;
    }

    p.fillRange(0, width, 0, " ", .{ .bg = theme.brand_faint.fg });
    _ = p.putText(1, 0, "DASHBOARD", theme.brand_hi);
    _ = p.putClipped(1, 1, "live structured state \u{00b7} q/Esc close", width -| 2, theme.key_hint);

    if (width >= 80) {
        const col_w: u16 = (width - 4) / 2;
        var left = DashCol{ .p = p, .x = 1, .y = 3, .w = col_w, .bottom = height - 1 };
        var right = DashCol{ .p = p, .x = col_w + 3, .y = 3, .w = col_w, .bottom = height - 1 };
        dashTurn(self, &left);
        dashContext(self, &left);
        dashPlan(self, &left);
        dashQueue(self, &right);
        dashBackground(self, &right);
        dashMemory(self, &right);
        dashSession(self, &right);
    } else {
        // One column: the sections do not fit, so the column scrolls.
        var one = DashCol{ .p = p, .x = 1, .y = 3, .w = width -| 2, .bottom = height - 1, .skip = self.dash_scroll };
        dashTurn(self, &one);
        dashContext(self, &one);
        dashPlan(self, &one);
        dashQueue(self, &one);
        dashBackground(self, &one);
        dashMemory(self, &one);
        dashSession(self, &one);
        self.dash_rows_total = one.count;
        self.dash_rows_visible = height -| 4;
    }

    p.fillRange(0, width, height - 1, " ", .{ .bg = theme.brand_faint.fg });
    const scrollable = width < 80 and self.dash_rows_total > self.dash_rows_visible;
    {
        const hint: []const u8 = if (scrollable)
            "↑↓/jk scroll \u{00b7} PgUp/PgDn \u{00b7} g/G ends \u{00b7} q/Esc close \u{00b7} structured runtime state"
        else
            "Every value is structured runtime state \u{00b7} the same numbers /context, /diag and the footer read";
        var hb: [textcap.scratchFor(140)]u8 = undefined;
        const gh = textcap.clipInto(hint, width -| 2, &hb);
        _ = p.putClipped(1, height - 1, gh, width -| 2, theme.key_hint);
    }
}

/// Where the file editor's text pane landed on screen: the click-to-line map.
/// The draw owns the layout, so it is the one that publishes it.
pub const FileEdGeom = struct {
    active: bool = false,
    top_row: u16 = 0,
    rows: usize = 0,
    first_line: usize = 0,
};

pub fn drawFileEditor(p: *Painter, width: u16, height: u16, self: *Model) void {
    if (!self.file_ed_active) return;
    // The click map is rebuilt every frame: a stale row would jump the caret
    // to a line that is no longer painted there.
    self.file_ed_geom = .{};
    if (width < 30 or height < 10) {
        // Never make an interactive surface vanish silently. A full-surface
        // review view needs room for a gutter, a code row and two bars, and
        // the notice names the size the guard actually requires.
        p.fillRange(0, width, 0, " ", theme.code_bg);
        paintNeedsSize(p, width, "editor", 30, 10);
        return;
    }

    var r: u16 = 0;
    while (r < height) : (r += 1) {
        p.fillRange(0, width, r, " ", theme.code_bg);
    }

    const text = self.file_ed.text();
    const total = filerange.lineCount(text);
    // `Editor.cursorLine()` is 0-based (it was written as a row index for the
    // old viewer); the gutter and the Ln counter are 1-based.
    const cursor_line = fileview.clampLine(text, self.file_ed.cursorLine() + 1);
    const sel = self.fileEditorSelection();
    const status_bg = theme.brand_faint.fg;

    // ── title bar ────────────────────────────────────────────────
    p.fillRange(0, width, 0, " ", .{ .bg = theme.code_border.bg });
    const title: []const u8 = if (self.file_ed_dirty) "FILE · UNSAVED" else "FILE";
    _ = p.putText(1, 0, title, if (self.file_ed_dirty) theme.warn else theme.brand);
    if (self.file_ed_path) |path| {
        _ = p.putClipped(18, 0, path, width -| 48, theme.ink);
    }
    var stats_buf: [96]u8 = undefined;
    const stats = std.mem.print(&stats_buf, "Ln {d}/{d}  +{d} -{d}", .{
        cursor_line, total, self.file_ed_added, self.file_ed_removed,
    }) catch "";
    const stats_x = width -| (@as(u16, @intCast(stats.len)) + 1);
    _ = p.putClipped(stats_x, 0, stats, width -| stats_x, theme.diff_stat_add);

    // ── always-visible shortcuts: discoverability is the UX ──────
    p.fillRange(0, width, 1, " ", .{ .bg = status_bg });
    {
        // Contextual, not a wall: the keys that matter in the mode you are
        // in. The old single line was longer than most terminals and got
        // clipped, so the tail (the ones you needed) was the part lost.
        const hint: []const u8 = if (self.file_ed_visual)
            "visual: y stage in prompt · d delete · Ctrl+C copy · Shift+click extends · Esc cancel"
        else if (self.file_ed_search_active or self.file_ed_search_len > 0)
            "search: n/N next/prev · Ctrl+F new search · Ctrl+I case · Esc close"
        else switch (self.file_ed_pane) {
            .code => "Ctrl+S save · Ctrl+F find · v select · Ctrl+G line · Ctrl+D del line · Alt+↑↓ move · Ctrl+Enter prompt · Esc close",
            .diff => "diff vs opened · Ctrl+R split · v select · Ctrl+Enter prompt · Esc close",
            .split => "opened | current · Ctrl+R code · v select · Ctrl+Enter prompt · Esc close",
        };
        // Ellipsis, not a half word: the hint is the discoverability.
        var hbuf: [textcap.scratchFor(200)]u8 = undefined;
        const shown = textcap.clipInto(hint, width -| 2, &hbuf);
        _ = p.putClipped(1, 1, shown, width -| 2, theme.key_hint);
    }

    const rows: usize = height - 3;
    const win = fileview.windowFor(text, cursor_line, rows);
    const lang = if (self.file_ed_path) |path| lang_icons.forPath(path, false).label else "text";
    const search_text: []const u8 = self.file_ed_search_buf[0..self.file_ed_search_len];
    const pane: []const u8 = switch (self.file_ed_pane) {
        .code => "CODE",
        .diff => "DIFF",
        .split => "SPLIT",
    };

    if (self.file_ed_pane == .split) {
        const half: u16 = (width -| 3) / 2;
        const baseline = self.file_ed_baseline orelse "";
        const no_marks: []const fileview.Mark = &.{};
        p.fillRange(0, width, 2, " ", theme.code_bg);
        _ = p.putClipped(1, 2, "OPENED", half -| 2, theme.code_lang);
        _ = p.putClipped(half + 2, 2, "CURRENT", width -| (half + 2), theme.code_lang);
        const body_y: u16 = 3;
        const body_rows: usize = if (height > 4) height - 4 else 1;
        const left_win = fileview.windowFor(baseline, cursor_line, body_rows);
        paintEditorColumn(p, baseline, no_marks, lang, left_win, 0, body_y, body_rows, half, null, 0, null, "", false, null, null);
        paintEditorColumn(p, text, self.file_ed_marks, lang, win, half + 1, body_y, body_rows, width -| (half + 1), sel, cursor_line, null, search_text, self.file_ed_search_icase, &self.file_ed_geom, self.file_ed_hover_line);
    } else {
        paintEditorColumn(p, text, self.file_ed_marks, lang, win, 0, 2, rows, width, sel, cursor_line,
            if (self.file_ed_pane == .diff) "DIFF · changed lines vs the file as opened" else null, search_text, self.file_ed_search_icase, &self.file_ed_geom, self.file_ed_hover_line);
    }

    // ── status bar: notice + selection + mode ────────────────────
    const foot = height - 1;
    p.fillRange(0, width, foot, " ", .{ .bg = status_bg });
    if (self.file_ed_search_active) {
        var sb: [128]u8 = undefined;
        const label = if (searchIsRegex(search_text))
            std.mem.print(&sb, " {s}_  Enter find · regex · Ctrl+I case · Esc", .{search_text}) catch " /_"
        else
            std.mem.print(&sb, " /{s}_  Enter find · /regex · Ctrl+I case · Esc", .{search_text}) catch " /_";
        _ = p.putClipped(1, foot, label, width -| 30, theme.brand);
    } else if (self.file_ed_notice_len > 0) {
        _ = p.putClipped(1, foot, self.file_ed_notice[0..self.file_ed_notice_len], width -| 30, theme.hint);
    }
    var sel_buf: [64]u8 = undefined;
    const sel_text: []const u8 = if (sel) |rr|
        std.mem.print(&sel_buf, "L{d}-{d}", .{ rr.first, rr.last }) catch ""
    else
        "";
    const sel_x = width -| (@as(u16, @intCast(sel_text.len + pane.len + 4)));
    _ = p.putClipped(sel_x, foot, sel_text, width -| sel_x, theme.selected);
    const pane_x = width -| (@as(u16, @intCast(pane.len)) + 1);
    _ = p.putClipped(pane_x, foot, pane, width -| pane_x, theme.brand_soft);
}

pub fn drawStateFooter(
    p: *Painter,
    row: u16,
    width: u16,
    self: *Model,
    act: Model.Activity,
    queued: usize,
    arena: std.mem.Allocator,
) void {
    const right_edge: u16 = if (width > 2) width - 2 else width;

    // The row is the app's own background, not the input's well: the mascot
    // is UNDER the input, and it says so by being on a different surface.
    // The fill is here because nothing else paints this row any more (the
    // well stopped covering it), and a row that keeps the previous frame's
    // pixels is a row with ghosts in it.
    p.fillRange(0, width, row, " ", .{});

    // ── the LEFT group: the mascot and its legend ──
    var tr_name_buf: [64]u8 = undefined;
    const running_tool_name = self.toolRunName(&tr_name_buf);
    const running_tool = running_tool_name != null;

    // The mood: the activity wins over what the agent last said, because the
    // activity is what is TRUE right now. A tool running is `.tooling`, and a
    // question or a permission is `.warn` — the two states where the app has
    // stopped and is waiting on the human.
    // The face reports the HARNESS — thinking, writing, running a tool, done,
    // waiting on a human — and nothing else.
    //
    // An active pipeline stage is harness work even when activity flags are
    // between internal waits (e.g. the test suite runs outside the model loop),
    // so the stage/status keeps the mascot and legend in sync.
    const mood: StatusKind = if (act.ask or act.perm)
        .warn
    else if (running_tool or act.subagent_completed < act.subagent_total)
        .tooling
    else if (act.streaming or act.busy)
        .thinking
    else if (self.cancelled)
        // The turn was stopped by ESC: it did not finish, and the face says so
        // until the next turn starts.
        .warn
    else if (self.pipeline_stage) |stage| blk: {
        if (self.status_kind_set and (self.status_kind == .warn or self.status_kind == .err))
            break :blk self.status_kind;
        break :blk if (std.mem.eql(u8, stage, "verify"))
            .tooling
        else if (std.mem.eql(u8, stage, "done"))
            .done
        else
            .thinking;
    } else if (self.busy_started_ns != 0)
        // A turn has run and nothing is running now: `done` until the next one
        // starts, whatever else the status says in between.
        .done
    else
        .idle;

    // Convert tui.StatusKind -> mascot.StatusKind (same variant order, safe cast).
    const m_kind: mascot.StatusKind = switch (mood) {
        .idle => .idle,
        .thinking => .thinking,
        .tooling => .tooling,
        .done => .done,
        .warn => .warn,
        .err => .err,
    };
    // Phase 4 (Zode Motion): reduced/no animation renders a stable pose
    // (representative face, no lean/jump hint) immediately. Continuous motion
    // is only sampled when motion is allowed.
    const now_ms = self.nowMs();
    if (self.motionAllowed()) self.mascot_animator.setKind(m_kind, now_ms);
    const pose = self.mascotPose(m_kind, now_ms);
    const face_text = pose.text;

    var legend: []const u8 = "";
    var detail: []const u8 = "";
    var detail_buf: [96]u8 = undefined;

    // ── pipeline stage: Zo tells you WHAT the harness is doing ──
    //
    // When a pipeline stage is active, the face says THAT stage, not the
    // generic activity. The user never has to guess whether zode is
    // investigating, writing code, running tests or reviewing.
    if (self.verify_counts.hasData()) {
        // Phase 32.1: the pill reads the three-way count. No data never lands
        // here (it reads "setting up" via the pipeline stage / idle branch), so
        // this is always real evidence, never "0 findings" pretending to be one.
        legend = self.verify_phase.label();
        detail = verifycountsCountdown(self, &detail_buf);
    } else if (self.pipeline_stage) |stage| {
        const stage_en = if (std.mem.eql(u8, stage, "explorer")) "exploring" else if (std.mem.eql(u8, stage, "investigator")) "investigating" else if (std.mem.eql(u8, stage, "implementer")) "implementing" else if (std.mem.eql(u8, stage, "tester")) "testing" else if (std.mem.eql(u8, stage, "verify")) "verifying" else if (std.mem.eql(u8, stage, "reviewer")) "reviewing" else if (std.mem.eql(u8, stage, "done")) "done" else stage;
        legend = stage_en;
        // No detail for pipeline stages: the stage name IS the message.
    } else if (act.ask) {
        legend = "Waiting for your answer";
        const ms = self.askMillis();
        detail = std.mem.print(&detail_buf, "· {d}s to answer", .{ms / 1000}) catch "";
    } else if (act.perm) {
        legend = "Waiting for your permission";
    } else if (act.subagent_total > 0) {
        legend = std.mem.print(&detail_buf, "Subagents {d}/{d}", .{
            act.subagent_completed,
            act.subagent_total,
        }) catch "Subagents";
        // Running subagents are a tool detail too: append the tool name so the
        // row never collapses to a bare count while work is in flight.
        if (act.subagent_running > 0 and act.subagent_completed < act.subagent_total and running_tool) {
            var both: [64]u8 = undefined;
            const joined = std.mem.print(&both, " · {s}", .{running_tool_name.?}) catch "";
            if (joined.len > 0 and legend.len + joined.len <= detail_buf.len) {
                @memcpy(detail_buf[legend.len..][0..joined.len], joined);
                legend = detail_buf[0 .. legend.len + joined.len];
            }
        }
    } else if (running_tool) {
        legend = "Running";
        const ms = self.toolRunMillis();
        var d_buf: [24]u8 = undefined;
        detail = if (act.tool_running > 1)
            std.mem.print(&detail_buf, "{d}/{d} · {s} · {s}", .{
                act.tool_running, act.tool_total, running_tool_name.?, duration.format(&d_buf, ms),
            }) catch ""
        else
            std.mem.print(&detail_buf, "{s} · {s}", .{
                running_tool_name.?,
                duration.format(&d_buf, ms),
            }) catch "";
    } else if (act.streaming) {
        legend = "Streaming";
        const ms = self.busyMillis();
        var d_buf: [24]u8 = undefined;
        detail = duration.format(&d_buf, ms);
    } else if (act.busy) {
        legend = "Thinking";
        const ms = self.busyMillis();
        var d_buf: [24]u8 = undefined;
        // A reasoning model used to be indistinguishable from a hung one: only
        // the clock moved. The atomic char count grows as deltas arrive, which
        // answers "is it alive?" without adding a row to the viewport.
        const reasoning = self.reason_live_chars.load(.seq_cst);
        const dur = duration.format(&d_buf, ms);
        detail = if (reasoning > 0)
            std.mem.print(&detail_buf, "{s} · ◇ {d} chars", .{ dur, reasoning }) catch ""
        else
            dur;
    } else {
        // Idle: the agent's own last word, if it said one ("done", "ready").
        legend = self.status();
        if (legend.len == 0) legend = "Ready";
        // Phase 5 Review mode (presentation-only): subtle review affordance when
        // idle and there is file/diff context. Never shown during critical states.
        if (self.view_mode == .review and detail.len == 0 and self.lastChangedFile() != null) {
            detail = "Review: /diff /hunk /file";
        }
    }
    if (queued > 0) {
        var qbuf: [32]u8 = undefined;
        const q = std.mem.print(&qbuf, "{d} queued", .{queued}) catch "";
        if (q.len > 0) {
            if (detail.len > 0) {
                var both: [128]u8 = undefined;
                detail = std.mem.print(&both, "{s} · {s}", .{ detail, q }) catch detail;
            } else {
                detail = q;
            }
        }
    }
    // Elapsed-threshold tips, once each per turn: at 30s the side-question
    // shortcut (`/btw` keeps the turn running), at 30min the context-clear
    // one. A pending plan step outranks the 30s tip (the next task is the
    // more useful thing to say), so it is suppressed while one is open.
    if (act.busy) {
        const ms = self.busyMillis();
        const tip: ?[]const u8 = if (ms > 30 * 60 * 1000 and !self.tip30m_shown)
            "/compact frees context for the next stretch"
        else if (ms > 30_000 and !self.tip30_shown and self.plan.openCount() == 0)
            "/btw asks a side question; the turn keeps running"
        else
            null;
        if (tip) |tp| {
            if (ms > 30 * 60 * 1000) {
                self.tip30m_shown = true;
            } else {
                self.tip30_shown = true;
            }
            var tbuf: [160]u8 = undefined;
            detail = if (detail.len > 0)
                std.mem.print(&tbuf, "{s} · {s}", .{ detail, tp }) catch detail
            else
                tp;
        }
    }
    // Background work gets its own suffix, appended LAST so it survives the
    // queue text: `bg #7 zig build test · 42s` answers "is something still
    // running, and what" without opening the dashboard.
    if (act.bg_running > 0 and act.bg_first_id > 0) {
        const job: bgproc.RunningJob = .{ .id = act.bg_first_id, .started_ns = act.bg_first_started_ns, .cmd_len = act.bg_first_cmd_len };
        var cmd_buf: [160]u8 = undefined;
        const cmd = self.bg.runningJobLabel(job, &cmd_buf);
        var age_buf: [24]u8 = undefined;
        const age: []const u8 = blk: {
            if (!self.io_ready or job.started_ns == 0) break :blk "";
            const now = std.Io.Timestamp.now(self.io, .real).nanoseconds;
            if (now <= job.started_ns) break :blk "";
            const ms: u64 = @intCast(@divTrunc(now - job.started_ns, std.time.ns_per_ms));
            break :blk duration.format(&age_buf, ms);
        };
        var bb: [192]u8 = undefined;
        // No dangling separator when the age is unknown (a fixture job, or a
        // clock that has not started): omit the segment instead of painting
        // `bg #7 zig build test ·  · …`.
        const tail = blk: {
            var more_buf: [24]u8 = undefined;
            const more: []const u8 = if (act.bg_running > 1)
                std.mem.print(&more_buf, " (+{d} more)", .{act.bg_running - 1}) catch ""
            else
                "";
            var full: [192]u8 = undefined;
            const head = if (age.len > 0)
                std.mem.print(&full, "bg #{d} {s} · {s}", .{ job.id, cmd, age }) catch ""
            else if (cmd.len > 0)
                std.mem.print(&full, "bg #{d} {s}", .{ job.id, cmd }) catch ""
            else
                std.mem.print(&full, "bg #{d}", .{job.id}) catch "";
            if (head.len == 0) break :blk "";
            break :blk std.mem.print(&bb, "{s}{s}", .{ head, more }) catch head;
        };
        if (tail.len > 0) {
            var both: [256]u8 = undefined;
            if (detail.len > 0) {
                detail = std.mem.print(&both, "{s} · {s}", .{ detail, tail }) catch detail;
            } else {
                // Nothing else to say (idle with a job alive): the tail IS the
                // detail, but it has to ride in its own buffer, not `bb`.
                detail = std.mem.print(&both, "{s}", .{tail}) catch detail;
            }
        }
    }
    if (queued > 0) {
        // THE TEXT OF THE NEXT ONE, not only the count.
        //
        // "2 queued" says there is a queue; "2 queued · fix the tests" says
        // what is coming, and the user does not have to open their memory to
        // find out. The reference implementation shows the queued commands
        // above the prompt for the same reason.
        //
        // It is truncated, and the ellipsis says so: a half-line that looks
        // complete is a lie about what is queued.
        if (self.queuedNext()) |next| {
            const trimmed = std.mem.trim(u8, next, " \t\r\n");
            if (trimmed.len > 0) {
                var cap_buf: [64]u8 = undefined;
                var shown_buf: [68]u8 = undefined;
                // A raw `trimmed[0..39]` cut a multibyte codepoint in half and
                // the footer painted a replacement glyph. Clip by COLUMNS with
                // the same helper the rest of the composer uses.
                const shown = if (trimmed.len <= 40)
                    trimmed
                else blk: {
                    const clipped = textcap.clipInto(trimmed, 40, &cap_buf);
                    break :blk std.mem.print(&shown_buf, "{s}…", .{clipped}) catch clipped;
                };
                if (shown.len > 0) {
                    var both: [192]u8 = undefined;
                    const joined = std.mem.print(&both, "{s} · {s}", .{ detail, shown }) catch "";
                    if (joined.len > 0) detail = joined;
                }
            }
        }
    }

    // How much room the left group's CORE needs, in columns: the face ONLY.
    //
    // It used to include the whole legend, and the legend is whatever the last
    // status said. `/yolo` writes a sentence, so turning it on made `room` zero
    // and the right group — the model, the context gauge — was dropped from the
    // row: the status bar "disappeared". The face and the right group are what
    // the row cannot do without; the legend is text, and `putClipped` truncates
    // it to whatever is left.
    const left_core: u16 = face_width + 2;

    // ── the RIGHT group: the session's own numbers ──
    //
    // The model (and the permission mode and the free-auto pool, which are
    // deviations and only show when they are not the default), the context
    // gauge, the throughput while it streams, and the scroll hint.
    var right: [12]InfoSeg = undefined;
    var rn: usize = 0;
    // Index where the context gauge starts, so we can tell AFTER the tail-drop
    // whether it survived. No parsing of rendered strings: it is a segment ID.
    var ctx_start: ?usize = null;

    if (sessionInfo(self, arena)) |segs| {
        for (segs) |s| {
            if (rn < right.len) {
                right[rn] = s;
                rn += 1;
            }
        }
    }
    if (contextInfo(arena)) |segs| {
        ctx_start = rn;
        if (rn > 0 and rn < right.len) {
            right[rn] = .{ .text = " · ", .style = theme.line };
            rn += 1;
        }
        for (segs) |s| {
            if (rn < right.len) {
                right[rn] = s;
                rn += 1;
            }
        }
    }
    if (act.streaming and agent.tps_live > 1) {
        var tb: [32]u8 = undefined;
        const speed = std.mem.print(&tb, "⚡ {d:.0} tok/s", .{agent.tps_live}) catch "";
        // The segment's text is painted with `putStable`, which does NOT copy:
        // the bytes have to live in the frame's arena, not in this frame's
        // stack. This is the `&[_]u8{c}` family, and a right-aligned group is
        // exactly where a dead pointer shows up as a stray glyph.
        const owned = arena.dupe(u8, speed) catch "";
        if (owned.len > 0 and rn + 1 < right.len) {
            if (rn > 0) {
                right[rn] = .{ .text = " · ", .style = theme.line };
                rn += 1;
            }
            right[rn] = .{ .text = owned, .style = theme.tool };
            rn += 1;
        }
    }
    // Cumulative output estimate, only once the stream has run a while
    // (the rate alone says nothing about how much has been produced).
    // Placed right after the rate so tail-drop sheds it before the rate.
    if (act.streaming and self.busyMillis() > 30_000 and agent.turn_output_chars > 0) {
        var nb: [32]u8 = undefined;
        var eb: [24]u8 = undefined;
        const est = agent.turnOutputTokenEstimate();
        const txt = std.mem.print(&nb, "~{s} tok", .{shortCount(&eb, est)}) catch "";
        const owned = arena.dupe(u8, txt) catch "";
        if (owned.len > 0 and rn + 1 < right.len) {
            if (rn > 0) {
                right[rn] = .{ .text = " · ", .style = theme.line };
                rn += 1;
            }
            right[rn] = .{ .text = owned, .style = theme.tool };
            rn += 1;
        }
    }
    const scrolled = !self.follow_bottom;
    var latest_idx: ?usize = null;
    if (scrolled and rn + 1 < right.len) {
        // "↓ 3 new" instead of "↓ latest", when the reader is away and
        // something arrived.
        //
        // The reference implementation floats a centred "N new messages" pill
        // over the transcript, and the count is the point: "latest" says where
        // you can go, "3 new" says what you are missing. The pill is the
        // fancier half of it and it is a separate piece of chrome; the NUMBER
        // is what changes the day.
        //
        // The count is of ASSISTANT TURNS, not of paragraphs: a tool line is
        // not something the reader is missing an answer to.
        const unseen = self.unseenTurns();
        const label: []const u8 = if (unseen > 0) "↓ new" else "↓ latest";
        if (unseen > 0) {
            if (rn > 0) {
                right[rn] = .{ .text = "  ", .style = theme.line };
                rn += 1;
            }
            var nb2: [24]u8 = undefined;
            const txt = std.mem.print(&nb2, "↓ {d} new", .{unseen}) catch label;
            const owned = arena.dupe(u8, txt) catch "";
            right[rn] = .{ .text = owned, .style = theme.brand };
            latest_idx = rn;
            rn += 1;
        } else {
            if (rn > 0) {
                right[rn] = .{ .text = "  ", .style = theme.line };
                rn += 1;
            }
            right[rn] = .{ .text = label, .style = theme.brand };
            latest_idx = rn;
            rn += 1;
        }
    }

    // Vim's unnamed register and current mode, when vim keys are enabled.
    // It is dim and dropped on narrow rows: not worth pushing the model off screen.
    var vim_buf: [48]u8 = undefined;
    if (self.vimStatus(&vim_buf)) |v| {
        const owned = arena.dupe(u8, v) catch "";
        if (owned.len > 0 and rn + 2 < right.len) {
            if (rn > 0) {
                right[rn] = .{ .text = " · ", .style = theme.line };
                rn += 1;
            }
            right[rn] = .{ .text = owned, .style = theme.line };
            rn += 1;
        }
    }

    // The turn's declared ceiling, just before the session cost: what this
    // turn may still spend (and for how long) matters more, right now, than
    // what the session has spent in total. Tail-first degradation drops it
    // before the cost, which drops before the scroll hint/throughput/ctx.
    if (self.status_budget_len > 0 and rn + 1 < right.len) {
        const owned = arena.dupe(u8, self.status_budget_buf[0..self.status_budget_len]) catch "";
        if (owned.len > 0) {
            if (rn > 0) {
                right[rn] = .{ .text = " · ", .style = theme.line };
                rn += 1;
            }
            right[rn] = .{ .text = owned, .style = theme.warn };
            rn += 1;
        }
    }

    // Session cost, LAST in the right group: the tail-first degradation below
    // drops it before the scroll hint, the throughput and the context gauge.
    // The string is a copy published by the worker, never a live read of the
    // cost tracker from the paint thread.
    if (self.status_cost_len > 0 and rn + 1 < right.len) {
        const owned = arena.dupe(u8, self.status_cost_buf[0..self.status_cost_len]) catch "";
        if (owned.len > 0) {
            if (rn > 0) {
                right[rn] = .{ .text = " · ", .style = theme.line };
                rn += 1;
            }
            right[rn] = .{ .text = owned, .style = theme.tool };
            rn += 1;
        }
    }

    // Presentation mode is a fact about what the user is seeing: a tiny chip
    // at the TAIL of the right group, so it is the first thing dropped on a
    // narrow row — the model and the context gauge keep their space.
    const listening_count = self.listening.count();
    if (listening_count > 0 and rn + 2 < right.len) {
        right[rn] = .{ .text = " · ", .style = theme.line };
        rn += 1;
        var lb: [48]u8 = undefined;
        var oldest_ms: u64 = 0;
        for (self.listening.items.items) |w| {
            if (w.started_ms > 0) oldest_ms = @max(oldest_ms, now_ms -| w.started_ms);
        }
        var age_buf: [40]u8 = undefined;
        var dur_buf: [24]u8 = undefined;
        const age: []const u8 = if (oldest_ms > 0)
            std.mem.print(&age_buf, " {s}", .{duration.format(&dur_buf, oldest_ms)}) catch ""
        else
            "";
        const lt = std.mem.print(&lb, "◉ {d} waiting{s}", .{ listening_count, age }) catch "◉";
        const owned = arena.dupe(u8, lt) catch "";
        right[rn] = .{ .text = owned, .style = theme.brand };
        rn += 1;
    }
    // Full words, not `cmp`/`verb`: the chip is the only place the mode is
    // named, and an abbreviation nobody can expand is not a label.
    const mode_label: []const u8 = switch (self.outputMode()) {
        .compact => "compact",
        .clean => "clean",
        .verbose => "verbose",
    };
    if (rn + 2 < right.len) {
        right[rn] = .{ .text = " · ", .style = theme.line };
        rn += 1;
        right[rn] = .{ .text = mode_label, .style = theme.brand_soft };
        rn += 1;
    }

    // The user's own statusline, when configured, IS the right group. It is
    // pre-clipped to the room so the tail-drop loop cannot remove it whole,
    // and the built-in context fallback below stays off: the template decides
    // what is shown.
    const custom_line = renderStatusline(self, arena);
    if (custom_line) |custom| {
        const room: u16 = if (right_edge > left_core + 2) right_edge - left_core - 2 else 0;
        var cbuf: [textcap.scratchFor(512)]u8 = undefined;
        const shown = textcap.clipInto(custom, room, &cbuf);
        right[0] = .{ .text = arena.dupe(u8, shown) catch "", .style = theme.ink2 };
        rn = 1;
        ctx_start = null;
        latest_idx = null;
    }

    // The right group gives up pieces, from the tail, until the state fits.
    //
    // The tail is the cost first, then the scroll hint, the throughput and the
    // context gauge: the model is the last thing to go, because it is the one
    // that says which model is answering.
    const room: u16 = if (right_edge > left_core + 2) right_edge - left_core - 2 else 0;
    while (rn > 0 and segsWidth(right[0..rn]) > room) {
        // The last segment goes, and with it the separator that came before
        // it (otherwise the row ends with a dangling "·").
        rn -= 1;
        if (rn > 0 and std.mem.eql(u8, right[rn - 1].text, " · ")) rn -= 1;
        if (latest_idx) |idx| {
            if (idx >= rn) latest_idx = null;
        }
    }

    const right_segs = right[0..rn];
    const ctx_visible = if (ctx_start) |start| start < rn else false;
    const right_width = segsWidth(right_segs);
    const right_start: u16 = if (right_edge > right_width) right_edge - right_width else 0;

    // ── the left group ──
    //
    // NO background here: the footer's row is UNDER the input's well, on the
    // terminal's own background. The styles used to carry `well_bg` because
    // the mascot was inside the well, and keeping it painted the row in the
    // input's surface — which is exactly what made the two look like one
    // block.
    const left_limit: u16 = if (right_start > 2) right_start - 2 else right_edge;
    //
    // The face has a SLOT one cell wider than itself, and the legend starts
    // after the slot. The lean of the motion layer moves the face inside it and
    // the words stay where they are: a shaking face followed by words that also
    // shake is a row the reader has to wait for, and the shake is supposed to
    // say "look here", not "read this while it moves".
    var face_style = moodStyle(mood);
    // The airborne beat of `done`. A cell is a cell, so the reference's hop is
    // painted as a FLASH on the same beat its eyes go wide — the hint is timed
    // by the track, not by a timer here.
    if (pose.hint == .jump) face_style.bold = true;
    const face_col: u16 = 1 + pose.dx;
    _ = p.putClipped(face_col, row, face_text, left_limit -| face_col, face_style);
    // What the tick compares against: the cells and the lean, which is
    // everything that changes the drawing.
    self.face_painted = true;
    self.face_painted_dx = pose.dx;
    if (face_text.len == self.face_painted_text.len) @memcpy(&self.face_painted_text, face_text);
    var col: u16 = 1 + face_width + 2;
    // `YOLO` in the accent colour, next to the face: the mode is a state of the
    // harness and two words say it, without spending the row. The old /yolo
    // sentence went into the legend and pushed the status bar off the right
    // end; the bar stays and this is the mark.
    if (agent.currentPermMode() == .bypass and col + 5 <= left_limit) {
        _ = p.putClipped(col, row, "YOLO", left_limit -| col, theme.brand_bold);
        col += 5;
    }
    if (legend.len > 0) {
        // The legend is WHITE and the face is COLOURED, on purpose: with both
        // in the theme's teal the face and its own label read as one smudge
        // (they were the same colour, and the same pixels, for the "tooling"
        // mood). The face carries the mood; the word carries the phase.
        var legend_style = theme.ink;
        legend_style.bold = true;
        // Clipped WITH an ellipsis: the legend is whatever the last status said,
        // it can outgrow the room left after the right group, and a word cut in
        // half reads as a typo. The budget is inside the columns, so the row
        // never grows and the status bar keeps its space.
        const avail = left_limit -| col;
        var lbuf: [textcap.scratchFor(192)]u8 = undefined;
        const shown = textcap.clipInto(legend, avail, &lbuf);
        col = p.putClipped(col, row, shown, avail, legend_style);
    }
    if (detail.len > 0) {
        // Painted whole when it fits; when it does not, clipped WITH an
        // ellipsis instead of vanishing: at 80 columns the queue + bg tail
        // is exactly the detail a reader needs, and "nothing" taught them
        // to open the dashboard. Below ~12 columns it still goes entirely —
        // a two-word stub helps nobody.
        const avail = left_limit -| (col + 1);
        if (avail >= 12) {
            var dbuf: [textcap.scratchFor(256)]u8 = undefined;
            const shown = textcap.clipInto(detail, avail, &dbuf);
            const detail_style = theme.ink2;
            col = p.putClipped(col + 1, row, shown, avail, detail_style);
        }
    }

    // The context budget is the one number you need at a glance near a compact
    // threshold. It lives in the right group when there is room, but that group
    // drops from the TAIL — so on a narrow terminal the gauge vanished exactly
    // when a long session made it most useful. Fall back to a compact form in
    // the left group, which is never reordered by the tail-drop loop.
    if (custom_line == null and !ctx_visible and (agent.ctx_used != 0 or agent.ctx_real)) {
        var cb: [16]u8 = undefined;
        const txt = std.mem.print(&cb, "ctx {d}%", .{agent.ctx_pct}) catch "";
        var ctx_style = theme.status;
        if (agent.ctx_pct >= 95) {
            ctx_style = theme.err;
        } else if (agent.ctx_pct >= 80) {
            ctx_style = theme.warn;
        }
        const ctx_cols: u16 = @intCast(columnsOf(p, txt));
        if (txt.len > 0 and col + 1 + ctx_cols <= left_limit) {
            col = p.putClipped(col + 1, row, txt, left_limit -| col, ctx_style);
        }
    }

    // The `?` hint: the discoverability of the shortcut list.
    //
    // It is the reference implementation's footer hint, and it is here for the
    // same reason: a binding nobody knows about is a binding nobody presses.
    // It goes at the END of the left group and it only appears when there is
    // room, because the STATE is what the left group is for and a hint that
    // squeezes the state out is a hint that costs more than it gives.
    if (!self.pal.active and !self.pickerActive() and self.ed.text().len == 0) {
        const hint = "? for shortcuts";
        const hint_cols: u16 = @intCast(columnsOf(p, hint));
        if (col + 2 + hint_cols <= left_limit) {
            _ = p.putClipped(col + 2, row, hint, left_limit -| col, theme.hint_faint);
        }
    }

    // ── the right group, right-aligned ──
    //
    // The scroll hint's own columns are published so the click on it can jump
    // to the bottom: it is the only part of the footer that is a control.
    self.scroll_bottom_row = row;
    self.scroll_bottom_start = 0;
    self.scroll_bottom_end = 0;
    if (latest_idx) |idx| {
        const start = right_start + segsWidth(right[0..idx]);
        self.scroll_bottom_start = start;
        self.scroll_bottom_end = start + segsWidth(right[idx .. idx + 1]);
    }
    var rcol: u16 = right_start;
    for (right_segs) |sg| {
        // The segment's own style, and NOT the well's background: the footer's
        // row sits on the terminal's background (like the face on its left),
        // and forcing a panel colour here painted the right half of the row as
        // a strip of a different black.
        const st = sg.style;
        var it = vaxis.unicode.graphemeIterator(sg.text);
        while (it.next()) |g| {
            const b = g.bytes(sg.text);
            const w = theme.graphemeWidth(p.ctx, b);
            if (rcol + w <= p.width) _ = p.putStable(rcol, row, b, w, st);
            rcol += w;
        }
    }
    // Bottom corners of the composer box. They land in the row's margins
    // (the face slot and the right edge already keep one cell clear), so no
    // segment loses a glyph to the frame.
    if (width > 2) {
        _ = p.putStable(0, row, "╰", 1, theme.rule);
        _ = p.putStable(width - 1, row, "╯", 1, theme.rule);
    }
}

pub fn drawTranscriptSearchBar(p: *Painter, m: *const Model, width: u16, height: u16) void {
    if (!m.search_bar_active) return;
    const box_w: u16 = @min(width -| 4, 80);
    if (box_w < 20 or height < 3) return;
    const x0 = (width - box_w) / 2;
    const y0 = if (height > 6) height - 4 else 0;
    p.fillRange(x0, x0 + box_w, y0, " ", theme.selected);
    var buf: [192]u8 = undefined;
    const q = m.search_query_buf[0..m.search_query_len];
    const mode: []const u8 = if (searchIsRegex(q)) "re " else "";
    // The keys first, the sentence only when there is room for it: at 40
    // columns "(Enter search, Esc clos" lost the word that explains Esc.
    const hint: []const u8 = if (box_w >= 60) "(Enter search, Esc close)" else "(Enter · Esc)";
    const label = if (m.search_has_query and m.search_matches.items.len > 0)
        std.mem.print(&buf, " /{s}{s}_  {d}/{d}  {s}", .{
            mode, q,
            @min(m.search_current + 1, m.search_matches.items.len),
            m.search_matches.items.len,
            hint,
        }) catch " / "
    else
        std.mem.print(&buf, " /{s}{s}_  {s}", .{ mode, q, hint }) catch " / ";
    var lbuf: [textcap.scratchFor(200)]u8 = undefined;
    const shown = textcap.clipInto(label, box_w -| 2, &lbuf);
    _ = p.putClipped(x0 + 1, y0, shown, box_w -| 2, theme.selected);
}

pub fn drawTranscriptView(p: *Painter, m: *Model, width: u16, height: u16) void {
    if (!m.transcript_view_active) return;
    const box_w: u16 = if (width > 8) width - 4 else width;
    // End ABOVE the composer (its rule, prompt and footer own the last rows):
    // anchored to the screen bottom, the view's own hint row was painted
    // under the input and never read.
    const bottom: u16 = if (height > 4) height - 4 else height;
    const box_h: u16 = if (bottom > 2) bottom - 2 else bottom;
    if (box_w < 20 or box_h < 6) return;
    const x0 = (width - box_w) / 2;
    const y0: u16 = if (bottom > box_h + 1) 1 else 0;

    var wr: u16 = 0;
    while (wr < box_h) : (wr += 1) {
        expandWideCells(p.surface, y0 + wr, width);
        p.fillRange(x0, x0 + box_w, y0 + wr, " ", .{});
    }
    drawRoundedBox(p, x0, y0, box_w, box_h, .{}, theme.line_bright);

    // The title is painted after the lines exist: it carries the position.
    const mode: []const u8 = if (m.transcript_view_show_all) "show all" else "compact";
    {
        // Keys first and the sentence only when it fits, ellipsized either way.
        const hint_long = " ↑↓/j k scroll · PgUp/PgDn · g/G · Ctrl+E show all · Ctrl+O/Esc close ";
        const hint_short = " ↑↓ · PgUp/PgDn · Ctrl+E · Esc ";
        const hint: []const u8 = if (columnsOf(p, hint_long) <= box_w -| 4) hint_long else hint_short;
        var hbuf: [textcap.scratchFor(120)]u8 = undefined;
        const shown = textcap.clipInto(hint, box_w -| 4, &hbuf);
        _ = p.putClipped(x0 + 2, y0 + box_h - 1, shown, box_w -| 4, theme.hint);
    }

    const content_y = y0 + 1;
    const content_h: usize = @intCast(box_h -| 2);
    if (content_h == 0) return;

    // Collect visible lines from paragraph texts (view of existing history, no new content).
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(p.ctx.arena);
    for (m.paras.items, 0..) |*para, pi| {
        const kind_label: []const u8 = switch (para.kind) {
            .user => "user",
            .assistant => "assistant",
            .tool => "tool",
            .diff => "diff",
            .info => "info",
            .error_msg => "error",
            .banner => "banner",
            else => "text",
        };
        var hdr: [96]u8 = undefined;
        const header = std.mem.print(&hdr, "[{d}] {s}", .{ pi + 1, kind_label }) catch kind_label;
        lines.append(p.ctx.arena, p.ctx.arena.dupe(u8, header) catch header) catch {};

        const text = para.textLive(m.allocator);
        if (text.len == 0) {
            lines.append(p.ctx.arena, "") catch {};
            lines.append(p.ctx.arena, "") catch {};
            continue;
        }
        if (!m.transcript_view_show_all and text.len > 1200) {
            // Compact mode: show a bounded preview of very long content.
            var it = std.mem.splitScalar(u8, text[0..@min(text.len, 1200)], '\n');
            var shown: usize = 0;
            while (it.next()) |ln| {
                if (shown >= 12) break;
                lines.append(p.ctx.arena, ln) catch {};
                shown += 1;
            }
            if (shown >= 12) lines.append(p.ctx.arena, "… (Ctrl+E to show all)") catch {};
        } else {
            var it = std.mem.splitScalar(u8, text, '\n');
            var shown: usize = 0;
            const max_lines: usize = if (m.transcript_view_show_all) 400 else 80;
            while (it.next()) |ln| {
                if (shown >= max_lines) {
                    lines.append(p.ctx.arena, "… (content truncated in transcript view)") catch {};
                    break;
                }
                lines.append(p.ctx.arena, ln) catch {};
                shown += 1;
            }
        }
        lines.append(p.ctx.arena, "") catch {};
    }

    if (lines.items.len == 0) {
        _ = p.putClipped(x0 + 2, content_y, "(no transcript history)", box_w -| 4, theme.hint);
        return;
    }

    const max_scroll = if (lines.items.len > content_h) lines.items.len - content_h else 0;
    const scroll = @min(m.transcript_view_scroll, max_scroll);
    m.transcript_view_scroll = scroll;

    // Now the title: mode plus "where am I", which the keys alone do not say.
    {
        var title_buf: [96]u8 = undefined;
        const title = std.mem.print(&title_buf, " Transcript ({s}) \u{00b7} {d}/{d} ", .{
            mode,
            @min(scroll + content_h, lines.items.len),
            lines.items.len,
        }) catch " Transcript ";
        _ = p.putClipped(x0 + 2, y0, title, box_w -| 4, theme.accent_bold);
    }

    var i: usize = 0;
    while (i < content_h and scroll + i < lines.items.len) : (i += 1) {
        const row = content_y + @as(u16, @intCast(i));
        const line = lines.items[scroll + i];
        const style = if (line.len > 0 and line[0] == '[') theme.accent else theme.ink;
        var lbuf: [textcap.scratchFor(200)]u8 = undefined;
        const shown = textcap.clipInto(line, box_w -| 4, &lbuf);
        _ = p.putClipped(x0 + 2, row, shown, box_w -| 4, style);
    }
}

pub fn drawDiffViewer(p: *Painter, m: *Model, width: u16, height: u16) void {
    const n = m.file_intel_len;
    if (n == 0) return;

    const box_w: u16 = @min(width -| 4, 120);
    const box_h: u16 = @min(height -| 4, 32);
    if (box_w < 40 or box_h < 10) return;
    const x0 = (width - box_w) / 2;
    const y0 = (height - box_h) / 6;

    var wr: u16 = 0;
    while (wr < box_h) : (wr += 1) {
        expandWideCells(p.surface, y0 + wr, width);
        p.fillRange(x0, x0 + box_w, y0 + wr, " ", .{});
    }
    drawRoundedBox(p, x0, y0, box_w, box_h, .{}, theme.line_bright);

    const sel = @min(m.diff_viewer_sel, n - 1);
    // The title names the FILE, not just its position: with a dozen touched
    // files, "(3/12)" is a number you cannot act on.
    var title_buf: [192]u8 = undefined;
    const sel_path = m.file_intel[sel].pathOf();
    const title = std.mem.print(&title_buf, " Diff  {s}  ({d}/{d}) ", .{ sel_path, sel + 1, n }) catch " Diff viewer ";
    _ = p.putText(x0 + 2, y0, title, theme.accent_bold);
    const hint: []const u8 = if (m.diff_search_active)
        " /query_  Enter find · n/N move · Esc close search "
    else if (m.diff_search_len > 0)
        " n/N next/prev hit · / new search · y copy line · Y copy file · f fold · s split · Esc "
    else
        " ↑↓ file · click line · PgUp/PgDn · f fold · s split · y copy · Y all · / find · Enter jump · Esc ";
    _ = p.putClipped(x0 + 2, y0 + box_h - 1, hint, box_w -| 4, theme.hint);

    // File list area
    const list_rows: u16 = @min(@as(u16, @intCast(@min(n, 6))), box_h -| 8);
    var i: usize = 0;
    while (i < n and i < list_rows) : (i += 1) {
        const e = &m.file_intel[i];
        const path = e.pathOf();
        const row = y0 + 1 + @as(u16, @intCast(i));
        const selected = i == sel;
        var style = if (selected) theme.selected else theme.ink;
        if (selected) {
            // One continuous band, like every other selected row.
            const band = theme.brand_faint.fg;
            p.fillRange(x0 + 1, x0 + box_w - 1, row, " ", .{ .bg = band });
            style.bg = band;
        }
        var line_buf: [256]u8 = undefined;
        const marker: []const u8 = if (selected) "▸ " else "  ";
        const info = m.fileIntelLabel(path);
        const op_word = Model.fileIntelOpWord(e);
        const text = if (e.added == 0 and e.removed == 0)
            if (info.has)
                (std.mem.print(&line_buf, "{s}{s} [{s}] {s}  (unchanged)", .{ marker, op_word, info.label, path }) catch path)
            else
                (std.mem.print(&line_buf, "{s}{s} {s}  (unchanged)", .{ marker, op_word, path }) catch path)
        else if (info.has)
            (std.mem.print(&line_buf, "{s}{s} [{s}] {s}  +{d} -{d}", .{ marker, op_word, info.label, path, e.added, e.removed }) catch path)
        else
            (std.mem.print(&line_buf, "{s}{s} {s}  +{d} -{d}", .{ marker, op_word, path, e.added, e.removed }) catch path);
        _ = p.putClipped(x0 + 2, row, text, box_w -| 4, style);
    }
    // More files than rows: a thumb says the list goes on (the title has the
    // count, this says where you are in it).
    if (n > list_rows and list_rows > 0) {
        const track: usize = list_rows;
        const thumb_len: usize = @max(1, track * list_rows / n);
        const max_sel: usize = n - list_rows;
        const thumb_top: usize = @min(track - thumb_len, sel * (track - thumb_len) / @max(max_sel, 1));
        var rr: usize = 0;
        while (rr < track) : (rr += 1) {
            const in_thumb = rr >= thumb_top and rr < thumb_top + thumb_len;
            p.putStable(x0 + box_w - 2, y0 + 1 + @as(u16, @intCast(rr)), if (in_thumb) "█" else "│", 1, if (in_thumb) theme.brand else theme.rule);
        }
    }

    const sep_y = y0 + 1 + list_rows;
    if (sep_y + 2 < y0 + box_h - 1) {
        p.fillRange(x0 + 1, x0 + box_w - 1, sep_y, "─", theme.rule);
    }

    // Diff content area
    const diff_top = sep_y + 1;
    const diff_bottom = y0 + box_h - 2;
    if (diff_bottom <= diff_top) return;
    const diff_rows: usize = diff_bottom - diff_top + 1;

    const para_idx_opt = m.diffViewerSelectedPara();
    if (para_idx_opt == null or para_idx_opt.? >= m.paras.items.len) {
        _ = p.putClipped(x0 + 2, diff_top, "(no diff content available for this file)", box_w -| 4, theme.hint);
        return;
    }
    const para = m.paras.items[para_idx_opt.?];
    if (para.kind != .diff) {
        _ = p.putClipped(x0 + 2, diff_top, "(selected entry is not a diff)", box_w -| 4, theme.hint);
        return;
    }

    if (m.diff_side_by_side) {
        // Two columns from the pure pairing layer, each with its own gutter
        // number and its own diff tint; a `@@` header spans both columns.
        const sides = diffview.sideBySide(p.arena, para.text) catch &.{};
        const total_lines = sides.len;
        const max_scroll = if (total_lines > diff_rows) total_lines - diff_rows else 0;
        const scroll = @min(m.diff_viewer_scroll, max_scroll);
        const half: u16 = (box_w -| 6) / 2;
        const divider = x0 + 2 + half;
        // Gutter widths over the whole file: one hunk can be thousands of
        // lines away and its digits must not shift the column.
        var max_l: usize = 0;
        var max_r: usize = 0;
        for (sides) |r| {
            if (r.left_no) |num| max_l = @max(max_l, num);
            if (r.right_no) |num| max_r = @max(max_r, num);
        }
        const lw: u16 = @intCast(diffrows.digits(max_l));
        const rw: u16 = @intCast(diffrows.digits(max_r));
        // The divider is a column of its own for EVERY content row (it used
        // to be painted on the first one only).
        var dv: u16 = 0;
        while (dv < diff_rows) : (dv += 1) {
            _ = p.putStable(divider, diff_top + dv, "│", 1, theme.rule);
        }
        var drawn: usize = 0;
        for (sides, 0..) |r, line_idx| {
            if (line_idx < scroll) continue;
            if (drawn >= diff_rows) break;
            const y = diff_top + @as(u16, @intCast(drawn));
            if (r.header) {
                _ = putTextExpanded(p, x0 + 2, y, x0 + 2 + (box_w -| 4), r.left, theme.diff_hunk, x0 + 2);
            } else {
                var ls: vaxis.Style = switch (r.left_kind) {
                    .del => theme.diff_del,
                    .add => theme.diff_add,
                    .hunk => theme.diff_hunk,
                    else => theme.diff_ctx,
                };
                var rs: vaxis.Style = switch (r.right_kind) {
                    .del => theme.diff_del,
                    .add => theme.diff_add,
                    .hunk => theme.diff_hunk,
                    else => theme.diff_ctx,
                };
                if (r.left_kind == .del) {
                    p.fillRange(x0 + 2, x0 + 2 + half, y, " ", theme.diff_del_line_bg);
                    ls.bg = theme.diff_del_line_bg.bg;
                }
                if (r.right_kind == .add) {
                    p.fillRange(divider + 2, divider + 2 + (half -| 1), y, " ", theme.diff_add_line_bg);
                    rs.bg = theme.diff_add_line_bg.bg;
                }
                const lx = paintGutter(p, x0 + 2, y, x0 + 2 + half, r.left_no, lw, ls.bg);
                _ = putTextExpanded(p, lx, y, x0 + 2 + half, r.left, ls, lx);
                const rx = paintGutter(p, divider + 2, y, divider + 2 + (half -| 1), r.right_no, rw, rs.bg);
                _ = putTextExpanded(p, rx, y, divider + 2 + (half -| 1), r.right, rs, rx);
            }
            drawn += 1;
        }
        if (max_scroll > 0) {
            const track: usize = diff_rows;
            const thumb_len: usize = @max(1, track * diff_rows / total_lines);
            const thumb_top: usize = scroll * (track - thumb_len) / max_scroll;
            var rr: usize = 0;
            while (rr < track) : (rr += 1) {
                const row = diff_top + @as(u16, @intCast(rr));
                const in_thumb = rr >= thumb_top and rr < thumb_top + thumb_len;
                p.putStable(x0 + box_w - 2, row, if (in_thumb) "█" else "│", 1, if (in_thumb) theme.brand else theme.rule);
            }
        }
        return;
    }

    // Unified view: the ANALYZED rows, cached in the model's own arena so a
    // multi-thousand-line diff is parsed when the file changes and not on
    // every frame. Folding is a presentation walk over that copy.
    const pi = para_idx_opt.?;
    if (m.diff_view_para != pi or m.diff_view_len != para.text.len or m.diff_view.rows.len == 0) {
        _ = m.diff_arena.reset(.retain_capacity);
        m.diff_view = diffrows.parse(m.diff_arena.allocator(), para.text) catch .{};
        m.diff_view_para = pi;
        m.diff_view_len = para.text.len;
    }
    const view = m.diff_view;
    if (view.rows.len == 0) {
        _ = p.putClipped(x0 + 2, diff_top, "(no diff content available for this file)", box_w -| 4, theme.hint);
        return;
    }

    // Total painted rows (fold applied), then the window.
    var total_rows: usize = 0;
    {
        var it = diffrows.visibleIter(view, m.folded_hunks.items);
        while (it.next() != null) total_rows += 1;
    }
    const max_scroll = if (total_rows > diff_rows) total_rows - diff_rows else 0;
    // The cursor is a RAW row index (so folding and copying stay simple).
    const cursor = @min(m.diff_line_sel, view.rows.len - 1);
    const scroll = @min(m.diff_viewer_scroll, max_scroll);
    m.diff_view_top = diff_top;
    m.diff_view_rows = diff_rows;
    m.diff_view_scroll = scroll;
    m.diff_view_total = total_rows;

    const query = m.diff_search[0..m.diff_search_len];
    var drawn: usize = 0;
    {
        var it = diffrows.visibleIter(view, m.folded_hunks.items);
        var vi: usize = 0;
        while (it.next()) |vr| : (vi += 1) {
            if (vi < scroll) continue;
            if (drawn >= diff_rows) break;
            const y = diff_top + @as(u16, @intCast(drawn));
            switch (vr.item) {
                .row => |r| paintDiffRow(p, x0 + 2, y, box_w -| 5, r, vr.src == cursor, query),
                .folded => |fm| {
                    var mb: [128]u8 = undefined;
                    const msg = std.mem.print(&mb, "  … {d} line{s} folded · +{d} −{d} · f unfolds", .{ fm.lines, if (fm.lines == 1) "" else "s", fm.added, fm.removed }) catch "  … folded";
                    _ = p.putClipped(x0 + 2, y, msg, box_w -| 5, theme.hint);
                },
            }
            drawn += 1;
        }
    }
    // The list is cut: the bar says where you are (the footer says how many).
    if (max_scroll > 0) {
        const track: usize = diff_rows;
        const thumb_len: usize = @max(1, track * diff_rows / total_rows);
        const thumb_top: usize = scroll * (track - thumb_len) / max_scroll;
        var rr: usize = 0;
        while (rr < track) : (rr += 1) {
            const row = diff_top + @as(u16, @intCast(rr));
            const in_thumb = rr >= thumb_top and rr < thumb_top + thumb_len;
            p.putStable(x0 + box_w - 2, row, if (in_thumb) "█" else "│", 1, if (in_thumb) theme.brand else theme.rule);
        }
    }
}

/// One analyzed diff row: the hunk gutter, the prefix and the body, with the
/// changed words on their own background.
/// One analyzed diff row: the two gutter numbers, the prefix and the body,
/// with the word-level changes and the search hits on their own background.
fn paintDiffRow(p: *Painter, x: u16, y: u16, max_w: u16, r: diffrows.Row, is_cursor: bool, query: []const u8) void {
    if (max_w < 4) return;
    const right = x + max_w;
    const fg: vaxis.Style = switch (r.kind) {
        .add => theme.diff_add,
        .del => theme.diff_del,
        .hunk => theme.diff_hunk,
        .ctx => theme.diff_ctx,
        .header, .note => theme.hint,
    };
    // Row tint first: "this line was added/removed" is a different statement
    // from "this is what changed in it" (the word range below). The cursor
    // band goes on top of the tint.
    switch (r.kind) {
        .add => p.fillRange(x, right, y, " ", theme.diff_add_line_bg),
        .del => p.fillRange(x, right, y, " ", theme.diff_del_line_bg),
        else => {},
    }
    if (is_cursor) p.fillRange(x, right, y, " ", .{ .bg = theme.line_bright.fg });

    var base = fg;
    if (is_cursor) base.bg = theme.line_bright.fg;
    var col = x;
    if (r.old_no != null or r.new_no != null or r.kind == .ctx) {
        const band: vaxis.Color = if (is_cursor) theme.line_bright.fg else .default;
        col = paintGutter(p, col, y, right, r.old_no, r.old_w, band);
        col = paintGutter(p, col, y, right, r.new_no, r.new_w, band);
    }
    const text = r.text;
    if (text.len == 0 or col >= right) return;
    // The +/-/space prefix is part of the text; the word ranges index the BODY.
    var body_at: usize = 0;
    if (text[0] == '+' or text[0] == '-' or text[0] == ' ') {
        col = p.putClipped(col, y, text[0..1], right -| col, base);
        body_at = 1;
    }
    const word_bg: vaxis.Color = switch (r.kind) {
        .del => theme.diff_del_bg.bg,
        .add => theme.diff_add_bg.bg,
        else => .default,
    };
    paintMarkedBody(p, col, y, right, text[body_at..], base, r.ranges, word_bg, query);
}

/// One gutter column: the number right-aligned to `width`, or blanks when the
/// row has none on this side. `band` is the row background (default when none).
fn paintGutter(p: *Painter, col: u16, y: u16, right: u16, number: ?usize, width: usize, band: vaxis.Color) u16 {
    var c = col;
    var style = theme.diff_gutter;
    style.bg = band;
    var pad = width;
    if (number) |n| {
        var nb: [24]u8 = undefined;
        const num = std.mem.print(&nb, "{d}", .{n}) catch "";
        pad = width -| num.len;
        while (pad > 0 and c < right) : (pad -= 1) c = p.putClipped(c, y, " ", right -| c, style);
        c = p.putClipped(c, y, num, right -| c, style);
    } else {
        while (pad > 0 and c < right) : (pad -= 1) c = p.putClipped(c, y, " ", right -| c, style);
    }
    // One separator column after every gutter, so old and new never touch.
    return p.putClipped(c, y, " ", right -| c, style);
}

const SearchHitRange = struct { start: usize, end: usize };

fn styleAt(off: usize, base: vaxis.Style, hits: []const SearchHitRange, words: []const diffrows.Range, word_bg: vaxis.Color) vaxis.Style {
    for (hits) |h| {
        if (off >= h.start and off < h.end) {
            var st = base;
            st.bg = theme.search_match.bg;
            return st;
        }
    }
    for (words) |w| {
        if (off >= w.start and off < w.end) {
            var st = base;
            if (word_bg != .default) st.bg = word_bg;
            st.bold = true;
            return st;
        }
    }
    return base;
}

/// Paints `text` at (col, y), expanding TABs to 8-column stops measured from
/// `origin` (a raw tab is a control byte: the painter would draw U+FFFD).
fn putTextExpanded(p: *Painter, col: u16, y: u16, right: u16, text: []const u8, style: vaxis.Style, origin: u16) u16 {
    var c = col;
    if (std.mem.indexOfScalar(u8, text, '\t') == null) return p.putClipped(c, y, text, right -| c, style);
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        if (c >= right) break;
        const b = g.bytes(text);
        if (b.len == 1 and b[0] == '\t') {
            const stop: u16 = 8 - ((c -| origin) % 8);
            var k: u16 = 0;
            while (k < stop and c < right) : (k += 1) c = p.putClipped(c, y, " ", right -| c, style);
        } else {
            c = p.putClipped(c, y, b, right -| c, style);
        }
    }
    return c;
}

/// Paints `body` grapheme by grapheme, giving each one the style of the
/// search hit or word range it falls in (search wins over the word diff).
fn paintMarkedBody(p: *Painter, col: u16, y: u16, right: u16, body: []const u8, base: vaxis.Style, words: []const diffrows.Range, word_bg: vaxis.Color, query: []const u8) void {
    if (body.len == 0) return;
    var hits: [16]SearchHitRange = undefined;
    var nh: usize = 0;
    if (query.len > 0) {
        var i: usize = 0;
        while (i + query.len <= body.len and nh < hits.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(body[i .. i + query.len], query)) {
                hits[nh] = .{ .start = i, .end = i + query.len };
                nh += 1;
                i += query.len - 1;
            }
        }
    }
    var c = col;
    var it = vaxis.unicode.graphemeIterator(body);
    var gstart: usize = 0;
    var run_start: usize = 0;
    var run_style: vaxis.Style = styleAt(0, base, hits[0..nh], words, word_bg);
    while (it.next()) |g| {
        const b = g.bytes(body);
        const st = styleAt(gstart, base, hits[0..nh], words, word_bg);
        if (!std.meta.eql(st, run_style)) {
            c = putTextExpanded(p, c, y, right, body[run_start..gstart], run_style, col);
            run_start = gstart;
            run_style = st;
        }
        gstart += b.len;
    }
    if (run_start < body.len) _ = putTextExpanded(p, c, y, right, body[run_start..], run_style, col);
}

/// A piece of the footer's right-hand group, with its style.
pub const InfoSeg = struct { text: []const u8, style: vaxis.Style };

/// Expands the user's statusline template. Returns null when none is set.
///
/// Placeholders: `{model}` `{mode}` `{context}` `{tokens}` `{limit}` `{queue}`
/// `{session}` `{cwd}` `{view}` `{effort}` `{cost}`. `{{` and `}}` are literal braces,
/// and an UNKNOWN placeholder stays literal: a typo must be visible, not
/// silently empty.
pub fn renderStatusline(m: *Model, arena: std.mem.Allocator) ?[]const u8 {
    // A command's last good output wins over the template: it is the more
    // personal of the two and the user asked for it explicitly.
    {
        var obuf: [256]u8 = undefined;
        m.lockStatusCmd();
        const olen = m.statusline_cmd_out_len;
        @memcpy(obuf[0..olen], m.statusline_cmd_out[0..olen]);
        m.statusline_cmd_mu.unlock();
        if (olen > 0) return arena.dupe(u8, obuf[0..olen]) catch null;
    }
    const fmt: []const u8 = m.statusline_fmt;
    if (fmt.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] == '{') {
            if (i + 1 < fmt.len and fmt[i + 1] == '{') {
                out.append(arena, '{') catch return null;
                i += 2;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, fmt, i + 1, '}') orelse {
                out.appendSlice(arena, fmt[i..]) catch return null;
                break;
            };
            const key = fmt[i + 1 .. close];
            if (statuslineValue(m, arena, key)) |v| {
                out.appendSlice(arena, v) catch return null;
            } else {
                out.appendSlice(arena, fmt[i .. close + 1]) catch return null;
            }
            i = close + 1;
            continue;
        }
        if (fmt[i] == '}' and i + 1 < fmt.len and fmt[i + 1] == '}') {
            out.append(arena, '}') catch return null;
            i += 2;
            continue;
        }
        out.append(arena, fmt[i]) catch return null;
        i += 1;
    }
    return out.items;
}

/// One placeholder's value, or null when the name is unknown (the caller
/// keeps it literal). A KNOWN placeholder with nothing to say is "".
fn statuslineValue(m: *Model, arena: std.mem.Allocator, key: []const u8) ?[]const u8 {
    var num: [24]u8 = undefined;
    if (std.mem.eql(u8, key, "model")) {
        const name = shownModelName(m);
        return if (name.len > 0) name else null;
    }
    if (std.mem.eql(u8, key, "mode")) return permModeWord();
    if (std.mem.eql(u8, key, "context")) {
        if (agent.ctx_used == 0 and !agent.ctx_real) return "";
        return arena.dupe(u8, std.mem.print(&num, "{d}%", .{agent.ctx_pct}) catch "") catch null;
    }
    if (std.mem.eql(u8, key, "tokens")) {
        const used: u64 = if (agent.ctx_used > 0) @intCast(agent.ctx_used) else 0;
        return arena.dupe(u8, shortCount(&num, used)) catch null;
    }
    if (std.mem.eql(u8, key, "limit")) {
        const lim = compaction.contextLimit(m.environ orelse agent.environ_global);
        return arena.dupe(u8, shortCount(&num, if (lim > 0) @intCast(lim) else 0)) catch null;
    }
    if (std.mem.eql(u8, key, "queue")) {
        return arena.dupe(u8, std.mem.print(&num, "{d}", .{m.queuedCount()}) catch "") catch null;
    }
    if (std.mem.eql(u8, key, "session")) {
        const s = m.session orelse return "";
        return arena.dupe(u8, &s.id) catch null;
    }
    if (std.mem.eql(u8, key, "cwd")) return agent.project_info.cwd();
    if (std.mem.eql(u8, key, "view")) return m.view_mode.name();
    if (std.mem.eql(u8, key, "effort")) return agent.effectiveEffort().label();
    if (std.mem.eql(u8, key, "cost")) return commands.costCompactText(m, arena) orelse "";
    return null;
}

/// `54000` -> `54.0k`, `1300000` -> `1.3M`. One decimal reads a gauge; the
/// exact number is what `/context` is for.
fn shortCount(buf: []u8, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    if (n >= 1_000_000) return std.mem.print(buf, "{d:.1}M", .{f / 1_000_000.0}) catch "";
    if (n >= 1_000) return std.mem.print(buf, "{d:.1}k", .{f / 1_000.0}) catch "";
    return std.mem.print(buf, "{d}", .{n}) catch "";
}

/// The RIGHT zone of the footer: the model name.
///
/// The footer is for the things you read without thinking: what model am I
/// talking to right now. Everything else (provider, ctx%, tokens, cache, mode)
/// has a command: `/context`, `/cache`, `/bench`, `/provider`.
pub fn sessionInfo(m: *Model, arena: std.mem.Allocator) ?[]const InfoSeg {
    var out: std.ArrayList(InfoSeg) = .empty;

    // The provider the turn is talking to, BEFORE the model.
    //
    // The row used to carry the model alone, and the documented reason was
    // "everything else has a command". That is wrong for this one: a key
    // pasted for one provider while the active one is another is invisible,
    // and the user reads the 403 as the model's fault. The name is the
    // provider's own (`OpenRouter`), not the id, because this row is read at a
    // glance and not parsed.
    const pdef = agent.activeProviderDef(m.environ orelse agent.environ_global);
    if (pdef.name.len > 0) {
        out.append(arena, .{ .text = pdef.name, .style = theme.ink3 }) catch return null;
        out.append(arena, .{ .text = " · ", .style = theme.line }) catch return null;
    }

    // The model that will answer.
    const shown_model = shownModelName(m);

    if (shown_model.len > 0) {
        out.append(arena, .{ .text = shown_model, .style = theme.ink2 }) catch return null;
    }

    // Permission mode: only show when NOT default (read-only is a deviation).
    //
    // `accept_edits` is shown as a GLYPH, and that is the point: the mode
    // decides whether the next tool call asks, and the only way to know is to
    // look. A word costs twelve columns in a footer that has to survive an
    // eighty-column terminal; a glyph costs one.
    //
    // The shapes are the ones the reference implementation uses: `◐` for
    // accept-edits and `●` for read-only. The DEFAULT and BYPASS show nothing:
    // the default is the default, and bypass is marked ONCE, by the `YOLO` chip
    // next to the face — two marks for one mode read as two different states.
    switch (agent.currentPermMode()) {
        .read_only, .accept_edits => {
            if (out.items.len > 0) {
                out.append(arena, .{ .text = " · ", .style = theme.line }) catch return null;
            }
            const glyph = switch (agent.currentPermMode()) {
                .accept_edits => "◐",
                .read_only => "●",
                .bypass, .default => "",
            };
            out.append(arena, .{ .text = glyph, .style = theme.warn }) catch return null;
        },
        .bypass, .default => {},
    }

    // The EFFECTIVE effort level: the one that goes on the wire, after the
    // model's own ladder degraded it.
    //
    // The preference is not the same thing and showing it would be a lie: the
    // footer would say `xhigh` while the request carries `high`, and the user
    // would be told the model is thinking harder than it is. AGENTS.md has the
    // whole story (`effortFor` degrades DOWNWARDS, never upwards).
    //
    // It is only shown when the model HAS a knob: a model with no effort
    // control has no level to show, and a footer full of words nobody can act
    // on is a footer nobody reads.
    // Phase 5 Focus mode: reduce secondary chrome (runtime state unchanged).
    if (m.view_mode != .focus and chat.effortSupport(shown_model) != .none) {
        const eff = agent.effectiveEffort();
        if (out.items.len > 0) {
            out.append(arena, .{ .text = " · ", .style = theme.line }) catch return null;
        }
        out.append(arena, .{ .text = eff.label(), .style = theme.ink2 }) catch return null;
    }

    // Free-auto mode indicator.
    if (agent.freeAutoOn()) {
        const lbl = agent.freeAutoLabel(arena);
        if (lbl.len > 0) {
            if (out.items.len > 0) {
                out.append(arena, .{ .text = " · ", .style = theme.line }) catch return null;
            }
            out.append(arena, .{ .text = lbl, .style = theme.brand_bold }) catch return null;
        } else {
            if (out.items.len > 0) {
                out.append(arena, .{ .text = " · ", .style = theme.line }) catch return null;
            }
            out.append(arena, .{ .text = "Free-auto: building pool…", .style = theme.warn }) catch return null;
        }
    }

    // Phase 5 workbench view mode (presentation-only, secondary metadata).
    if (m.view_mode != .normal) {
        if (out.items.len > 0) {
            out.append(arena, .{ .text = " · ", .style = theme.line }) catch return null;
        }
        out.append(arena, .{ .text = m.view_mode.name(), .style = theme.brand }) catch return null;
    }

    if (out.items.len == 0) return null;
    return out.items;
}

/// Context gauge segments for the footer: the context percentage.
fn contextInfo(arena: std.mem.Allocator) ?[]const InfoSeg {
    // Genuinely missing context is not shown at all: no number is an answer
    // ("not tracked yet"), a fake one is a lie the user has to detect.
    if (agent.ctx_used == 0 and !agent.ctx_real) return null;
    var out: std.ArrayList(InfoSeg) = .empty;
    const label = if (agent.ctx_real) "ctx" else "ctx~";
    const pct_suffix = if (agent.ctx_pct > 999) ">" else "";
    out.append(arena, .{ .text = label, .style = theme.status }) catch return null;
    out.append(arena, .{ .text = " ", .style = theme.status }) catch return null;
    var nb: [8]u8 = undefined;
    const pct_txt = std.mem.print(&nb, "{d}{s}%", .{ agent.ctx_pct, pct_suffix }) catch return null;
    // The percentage is printed with `putStable`, which does NOT copy the
    // bytes: `pct_txt` points at THIS frame's stack, and the renderer reads
    // the cells after the frame is over. It has to live in the frame's arena.
    //
    // This was a real bug, and it was invisible: the number usually came out
    // right because the stack still held the bytes, and came out as garbage
    // when it did not.
    const owned = arena.dupe(u8, pct_txt) catch return null;
    // Same thresholds as the compact fallback on the left: a percentage is a
    // warning, so it is the same colour wherever it is painted.
    const pct_style: vaxis.Style = if (agent.ctx_pct >= 95)
        theme.err
    else if (agent.ctx_pct >= 80)
        theme.warn
    else
        theme.status;
    out.append(arena, .{ .text = owned, .style = pct_style }) catch return null;
    // Cache-hit shown only with >=2 requests (first is always 0% cold).
    if (cacheStats().requests >= 2) {
        out.append(arena, .{ .text = " · ", .style = theme.line }) catch return null;
        out.append(arena, .{ .text = "cache", .style = theme.status }) catch return null;
        out.append(arena, .{ .text = " ", .style = theme.status }) catch return null;
        const hit = cacheStats().hitRatePct();
        var hb: [8]u8 = undefined;
        const hit_txt = std.mem.print(&hb, "{d:.0}%", .{hit}) catch return out.items;
        const owned_hit = arena.dupe(u8, hit_txt) catch return out.items;
        out.append(arena, .{ .text = owned_hit, .style = theme.status }) catch return null;
    }
    return out.items;
}

fn cacheStats() cache_stats.CacheStats {
    return cache_stats.session;
}

/// Width in COLUMNS of a group of status segments.
///
/// Measured with the grapheme iterator and not with `.len`: `⚡` is 3 bytes for 1
/// column, so aligning by bytes throws the whole row off center. Both columns
/// use this function, and they have to measure IDENTICALLY or they overlap.
pub fn segsWidth(segs: []const InfoSeg) u16 {
    var total: u16 = 0;
    for (segs) |sg| {
        var it = vaxis.unicode.graphemeIterator(sg.text);
        while (it.next()) |g| {
            _ = g;
            total += 1;
        }
    }
    return total;
}

/// Centered modal in opencode style: title, filter, items with selection and footer.

/// The Settings screen: a full-surface two-column layout, deliberately a
/// DIFFERENT shape from drawPicker so it never reads as "the model picker
/// again". Left column = sections, right column = rows with current values,
/// bottom detail = description and output-style preview.
/// The activity-strip detail for a verify report. Uses the +1 counter so the
/// numbers climb toward the target instead of jumping to the final count.
fn verifycountsCountdown(m: *Model, buf: []u8) []const u8 {
    var c = m.verify_counts;
    // Only show as many findings as the animation has reached.
    const shown = m.verify_counter.shown;
    const total: usize = c.found + c.verified + c.refuted;
    if (shown < total) {
        var left = shown;
        c.refuted = 0;
        c.verified = @min(c.verified, left);
        left -= c.verified;
        c.found = @min(c.found, left);
    }
    const text = c.format(m.allocator) catch return "";
    defer m.allocator.free(text);
    return std.mem.print(buf, "· {s}", .{text}) catch "";
}

pub fn drawSettingsScreen(p: *Painter, m: *Model, width: u16, height: u16) void {
    // Two columns (sections | rows + value + saved) stop being readable below
    // this: labels clip, the value column falls off the edge and `saved`
    // lands on top of the label. An honest "needs" beats a broken screen.
    if (width < 70 or height < 12) {
        // A full-surface view owns the screen: clear it before the notice, or
        // the notice paints on top of the welcome banner.
        var row: u16 = 0;
        while (row < height) : (row += 1) p.fillRow(row, " ", .{});
        paintNeedsSize(p, width, "settings", 70, 12);
        return;
    }
    const secs = configmenu.all_sections;
    const sec = secs[@min(m.settings_section, secs.len - 1)];
    const rows = configmenu.settingsFor(sec);

    // Opaque background: clear every cell so nothing from the transcript
    // shows through the screen.
    var row: u16 = 0;
    while (row < height) : (row += 1) {
        p.fillRow(row, " ", .{});
    }

    const left_w: u16 = @intCast(@min(@as(usize, 34), @as(usize, width) / 3));
    const split: u16 = left_w + 1;
    const top: u16 = 2;
    const bottom: u16 = height - 2;

    // Title and keyboard hints.
    //
    // The hint is placed by its COLUMN width, not its byte length: the arrows
    // are 3 bytes each and the `·` two, so `width - hint.len` put it 11 columns
    // too far left and it painted OVER the title ("configurTab column").
    const title = "Settings · internal configuration";
    _ = p.putText(2, 0, title, theme.brand_hi);
    const title_end: u16 = 2 + @as(u16, @intCast(columnsOf(p, title)));
    const hint = "Tab column · ↑↓ move · ←→ value · Enter cycle · Esc back";
    const hint_cols: u16 = @intCast(columnsOf(p, hint));
    const hint_x: u16 = if (width > hint_cols + 2 and width - hint_cols - 1 > title_end)
        width - hint_cols - 1
    else
        title_end + 2;
    if (hint_x < width) _ = p.putClipped(hint_x, 0, hint, width - hint_x - 1, theme.ink3);
    p.fillRange(0, width, 1, "─", theme.line_bright);

    // Vertical divider between columns.
    row = top;
    while (row <= bottom) : (row += 1) {
        p.putStable(split, row, "│", 1, theme.line);
    }

    // Left column: sections.
    for (secs, 0..) |s, i| {
        const y = top + @as(u16, @intCast(i)) + 1;
        if (y > bottom) break;
        const chosen = i == m.settings_section;
        if (chosen) p.fillRange(1, split, y, " ", theme.sel_bg);
        const mark: []const u8 = if (chosen) "▸ " else "  ";
        _ = p.putText(2, y, mark, if (chosen) theme.brand else theme.ink3);
        _ = p.putClipped(4, y, s.label(), left_w - 4, if (chosen) theme.selected else theme.ink);
        if (chosen and m.settings_col == 0) {
            p.putStable(1, y, "│", 1, theme.brand);
        }
    }

    // A one-line hint under the section list: what this column actually
    // controls, without opening a row.
    const hint_y = top + @as(u16, @intCast(secs.len)) + 2;
    if (hint_y < bottom) {
        // With an ellipsis when it does not fit: a sentence cut mid-word reads
        // as a rendering bug, not as a short column.
        var hbuf: [textcap.scratchFor(160)]u8 = undefined;
        const shown = textcap.clipInto(sec.hint(), left_w -| 2, &hbuf);
        _ = p.putClipped(2, hint_y, shown, left_w -| 2, theme.code_comment);
    }

    // Right column: the selected section's rows and their current values.
    const rx: u16 = split + 2;
    const rw: u16 = width - rx - 2;
    for (rows, 0..) |s, i| {
        const y = top + @as(u16, @intCast(i)) + 1;
        if (y > bottom - 5) break;
        const chosen = i == m.settings_row;
        if (chosen) p.fillRange(rx - 1, width - 1, y, " ", theme.sel_bg);
        const value = commands.settingsValue(m, s);
        defer m.allocator.free(value);
        _ = p.putClipped(rx, y, s.label(), 24, if (chosen) theme.selected else theme.ink);
        var shown = value;
        if (shown.len == 0) shown = "(not set)";
        // Grapheme-safe cut, and NEVER under the `saved` marker on the right.
        var vbuf: [textcap.scratchFor(96)]u8 = undefined;
        const saved_w: u16 = if (s.persisted()) 8 else 0;
        const val_x: u16 = rx + 25;
        const val_cap: u16 = (width -| 1) -| val_x -| saved_w;
        shown = textcap.clipInto(shown, @min(28, val_cap), &vbuf);
        if (s.kind() == .toggle) {
            const on = std.mem.eql(u8, shown, "on");
            var flag_buf: [32]u8 = undefined;
            const flag = std.mem.print(&flag_buf, "{s} {s}", .{
                if (on) "●" else "○", shown,
            }) catch shown;
            _ = p.putClipped(val_x, y, flag, val_cap, if (on) theme.ok else theme.ink3);
        } else {
            _ = p.putClipped(val_x, y, shown, val_cap, if (chosen) theme.brand_hi else theme.ink2);
        }
        if (s.persisted()) {
            _ = p.putText(width - 8, y, "saved", theme.ok);
        }
        if (chosen and m.settings_col == 1) {
            p.putStable(rx - 1, y, "▸", 1, theme.brand);
        }
    }

    // Detail area: description + output-style preview (last 4 rows).
    const dtop: u16 = bottom - 3;
    p.fillRange(rx - 1, width - 1, dtop - 1, "─", theme.line);
    if (m.settings_row < rows.len) {
        const s = rows[@min(m.settings_row, rows.len - 1)];
        var dbuf: [textcap.scratchFor(256)]u8 = undefined;
        const dshown = textcap.clipInto(s.description(), rw, &dbuf);
        _ = p.putClipped(rx, dtop, dshown, rw, theme.ink2);
        if (s == .output_style) {
            const body = agent.stylePreview(m.allocator, m.environ) catch "";
            defer if (body.len > 0) m.allocator.free(body);
            if (body.len > 0) {
                _ = p.putClipped(rx, dtop + 1, body, rw, theme.code_comment);
            }
        }
    }
    _ = p.putText(2, height - 1, "Esc: close · changes apply now and are saved to config.json", theme.ink3);
}

/// Rows available for the picker list, from the same box geometry
/// `drawPicker` uses (divider, title and filter above; footer below).
///
/// It is a function because THREE places have to agree: the draw, the
/// selection/scroll math and the mouse hit test. They were hard-coded to 10
/// while only 9 rows were painted, so the highlighted row could be off screen.
fn pickerRowsFor(height: u16, preview: bool) usize {
    const desired_h: u16 = @as(u16, if (preview) 20 else 13);
    const bottom: u16 = if (height > 4) height - 4 else height;
    var box_h: u16 = @min(desired_h, bottom);
    if (box_h < 7) box_h = @min(@as(u16, 7), bottom);
    if (box_h < 6) return 0;
    return box_h - 4;
}

pub fn drawPicker(p: *Painter, width: u16, height: u16, ps: PickerSnapshot) void {
    const is_sessions = ps.tag == sessions_picker_tag;
    // Bottom-anchored modal pane (33.5): keeps 2 transcript rows visible above a ▔ divider.
    const box_w: u16 = if (width > 2) width else 20;
    const desired_h: u16 = @as(u16, if (ps.preview) 20 else 13);
    // The composer owns the last rows (rule, prompt, footer). The pane ends
    // ABOVE them: bottom-anchored to the screen, its own footer row was
    // painted under the input and never read. Two transcript rows stay
    // visible above the divider when there is room for them.
    const bottom: u16 = if (height > 4) height - 4 else height;
    var box_h: u16 = @min(desired_h, bottom);
    if (box_h < 7) box_h = @min(@as(u16, 7), bottom);
    if (box_w < 20 or box_h < 6 or height < 8) return;

    const y0: u16 = bottom - box_h;
    const x0: u16 = 0;

    var wr: u16 = 0;
    while (wr < box_h) : (wr += 1) {
        const row = y0 + wr;
        if (row >= height) break;
        expandWideCells(p.surface, row, width);
        p.fillRange(0, box_w, row, " ", .{});
    }

    // Top divider (▔) keeps 2 transcript rows visible above the pane.
    var dx: u16 = 0;
    while (dx < box_w) : (dx += 1) {
        _ = p.putStable(x0 + dx, y0, "▔", 1, theme.line_bright);
    }

    // title with dynamic position for session picker (29.3/29.4)
    var tbuf: [128]u8 = undefined;
    const pos = if (ps.total > 0) ps.sel + 1 else 0;
    const t1 = if (is_sessions)
        (std.mem.print(&tbuf, " {s}  ({d} of {d})", .{ ps.title, pos, ps.total }) catch " Resume")
    else
        (std.mem.print(&tbuf, " {s}", .{ps.title}) catch " picker");
    _ = p.putText(x0 + 2, y0 + 1, t1, theme.accent_bold);

    var qbuf: [96]u8 = undefined;
    const q1 = if (ps.query.len > 0)
        std.mem.print(&qbuf, "filter: {s}_", .{ps.query}) catch "filter: _"
    else
        "filter: (type to search)";
    _ = p.putText(x0 + 2, y0 + 2, q1, theme.dim);

    // Layout: divider/title/filter/content/footer
    const content_top = y0 + 3;
    const footer_row = y0 + box_h - 1;
    const item_rows: usize = pickerRowsFor(height, ps.preview);

    if (ps.preview and ps.preview_lines.len > 0) {
        // In-place preview (29.4): same markdown parser/styles, never a summary.
        var pi: usize = 0;
        while (pi < ps.preview_lines.len and pi < item_rows) : (pi += 1) {
            const row = content_top + @as(u16, @intCast(pi));
            if (row >= footer_row) break;
            const raw = ps.preview_lines[pi];
            if (raw.len == 0) continue;
            const kindc = raw[0];
            const text = raw[1..];
            const st: vaxis.Style = switch (kindc) {
                'U' => theme.user,
                'A' => theme.text,
                'T' => theme.tool_res,
                'E' => theme.err,
                'D' => theme.diff_add,
                else => theme.dim,
            };
            p.fillRange(x0, x0 + box_w, row, " ", .{});
            _ = p.putClipped(x0 + 2, row, text, box_w -| 4, st);
        }
    } else {
        for (ps.items, 0..) |it, i| {
            if (i >= item_rows) break;
            const row = content_top + @as(u16, @intCast(i));
            if (row >= footer_row) break;
            const is_sel = ps.first_visible + i == ps.sel;
            // A selected row is ONE band: the row is filled first and every
            // run below keeps that background, so no segment punches a hole.
            const band = theme.brand_faint.fg;
            var st_marker = theme.brand_bold;
            var st_label = if (is_sel) theme.selected else theme.text;
            var st_desc = theme.dim;
            if (is_sel) {
                p.fillRange(x0, x0 + box_w, row, " ", .{ .bg = band });
                st_marker.bg = band;
                st_label.bg = band;
                st_desc.bg = band;
                _ = p.putText(x0 + 1, row, "▸", st_marker);
            } else {
                p.fillRange(x0, x0 + box_w, row, " ", .{});
            }
            var hbuf: [64]u32 = undefined;
            const hn = fuzzy.highlightPositions(it.label, ps.query, &hbuf) orelse 0;
            // One column for the marker ALWAYS, so `▸ label` and `  label`
            // start at the same place.
            var after = putStyled(
                p,
                x0 + 3,
                row,
                it.label,
                hbuf[0..hn],
                st_label,
                null,
                0,
            );
            if (it.desc.len > 0) {
                after = p.putText(after, row, "  ", st_desc);
                const avail: u16 = if (after < box_w - 2) box_w - 2 - after else 0;
                var dbuf: [textcap.scratchFor(256)]u8 = undefined;
                const shown = textcap.clipInto(it.desc, avail, &dbuf);
                _ = p.putClipped(after, row, shown, avail, st_desc);
            }
        }
        drawPickerScrollbar(p, box_w, content_top, item_rows, ps.first_visible, ps.total, ps.items.len);
    }

    // footer (29.4): must say when esc clears filter
    var fbuf: [160]u8 = undefined;
    var f1_text: []const u8 = "";
    if (ps.semantic_searching) {
        f1_text = "Searching…  ·  esc Cancel";
    } else if (is_sessions and ps.query.len > 0) {
        f1_text = std.mem.print(
            &fbuf,
            "\u{2191}\u{2193} nav · enter resume · ctrl+v preview · ctrl+s semantic · esc clears filter ({d}/{d})",
            .{ pos, ps.total },
        ) catch "esc clears filter · esc closes";
    } else if (is_sessions) {
        const sem = if (ps.semantic_mode) " · semantic" else "";
        f1_text = std.mem.print(
            &fbuf,
            "\u{2191}\u{2193} nav · enter resume · ctrl+v preview · ctrl+a/b scope · ctrl+s semantic{s} · esc close ({d}/{d})",
            .{ sem, pos, ps.total },
        ) catch "enter resume · esc close";
    } else if (ps.query.len > 0) {
        f1_text = std.mem.print(
            &fbuf,
            "\u{2191}\u{2193} navigate · enter select · esc clears filter · esc closes  ({d}/{d})",
            .{ pos, ps.total },
        ) catch "esc clears filter · esc closes";
    } else {
        f1_text = std.mem.print(
            &fbuf,
            "\u{2191}\u{2193} navigate · enter select · esc close  ({d}/{d})",
            .{ pos, ps.total },
        ) catch "";
    }
    // Ellipsis, not a hard cut: "esc clo" is a half word that reads as a bug.
    var ebuf: [textcap.scratchFor(220)]u8 = undefined;
    const f1_shown = textcap.clipInto(f1_text, box_w -| 4, &ebuf);
    _ = p.putClipped(x0 + 2, footer_row, f1_shown, box_w -| 4, theme.dim);
}

// ── render tests ──────────────────────────────────────────
//
// Regression test for the bug that left the screen blank: the graphemes were
// written with `&[_]u8{c}` (a pointer to a stack temporary) and vaxis read them
// AFTER drawFn returned → NULs. These tests read the surface's buffer and
// compare the real text, which is what the renderer is going to print.

/// Paints one frame of the model with the given arena (for tests). The surface
/// is only valid while the arena is still alive.
pub fn drawTest(model: *Model, arena: std.mem.Allocator, w: u16, h: u16) !vxfw.Surface {
    const wd = model.widget();
    return wd.drawFn(wd.userdata, .{
        .arena = arena,
        .min = .{ .width = w, .height = h },
        .max = .{ .width = w, .height = h },
        .cell_size = .{ .width = 1, .height = 1 },
    });
}
