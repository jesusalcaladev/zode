//! Paragraph layout: code blocks, diff blocks and prose into painted rows.
//! Split out of `tui.zig`; every cell run stays in a caller-owned arena.
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const theme = @import("lib/theme.zig");
const md = @import("lib/markdown.zig");
const ansi = @import("lib/ansi.zig");
const lang_icons = @import("lib/lang_icons.zig");
const tui = @import("app").tui;
const tui_search = @import("tui_search.zig");
const tui_links = @import("tui_links.zig");
const tui_wrap = @import("tui_wrap.zig");

const PLine = tui.PLine;
const CellRun = tui.CellRun;
const Para = tui.Model.Para;
const detectLinks = tui_links.detectLinks;
const linkForOffset = tui_links.linkForOffset;
const searchHitAt = tui_search.searchHitAt;
const bracketStyle = tui_search.bracketStyle;
const wrapCellsGutter = tui_wrap.wrapCellsGutter;
const diffRowIndent = tui_wrap.diffRowIndent;
const code_preview_lines = tui.code_preview_lines;
const code_preview_head = tui.code_preview_head;
const code_preview_tail = tui.code_preview_tail;
const diff_preview_lines = tui.diff_preview_lines;

fn appendTextRun(
    pa: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    cells: *std.ArrayList(CellRun),
    text: []const u8,
    style: vaxis.Style,
    remaining: *u16,
) !void {
    var it = vaxis.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const b = g.bytes(text);
        const gw = theme.graphemeWidth(ctx, b);
        if (remaining.* < gw) return;
        remaining.* -= gw;
        try cells.append(pa, .{ .text = b, .w = gw, .style = style });
    }
}

/// `[zig]` — the chip TEXT, composed from the label and (when enabled) the
/// Nerd Font icon. Bracketed: a tag reads as a tag, not as a sentence.
pub fn langChipText(raw_lang: []const u8, nerd_icons: bool, buf: []u8) []const u8 {
    const chip = lang_icons.lookup(raw_lang, nerd_icons);
    if (chip.label.len == 0) return "";
    var used: usize = 0;
    if (chip.icon) |icon| {
        if (used + icon.len + 1 <= buf.len) {
            @memcpy(buf[used..][0..icon.len], icon);
            used += icon.len;
            buf[used] = ' ';
            used += 1;
        }
    }
    const n = @min(chip.label.len, buf.len -| used);
    @memcpy(buf[used..][0..n], chip.label[0..n]);
    return buf[0 .. used + n];
}

/// A diagnostic line from a `bash` result: `path:line:col: error: message`.
/// Matched strictly, so prose mentioning a file does not become a diagnostic.
pub fn isDiagnosticLine(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len and line[i] != ' ' and line[i] != '\t' and line[i] != ':') : (i += 1) {}
    if (i == 0) return false;
    if (i < line.len and line[i] == ':') {
        var j = i + 1;
        if (j >= line.len or !std.ascii.isDigit(line[j])) return false;
        while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
        if (j < line.len and line[j] == ':') {
            var k = j + 1;
            if (k < line.len and std.ascii.isDigit(line[k])) {
                while (k < line.len and std.ascii.isDigit(line[k])) k += 1;
                if (k < line.len and line[k] == ':') {
                    const rest = std.mem.trimStart(u8, line[k + 1 ..], " ");
                    return std.mem.startsWith(u8, rest, "error") or
                        std.mem.startsWith(u8, rest, "warning") or
                        std.mem.startsWith(u8, rest, "note");
                }
            }
        }
    }
    return false;
}

/// Optional language chip row: `│ ` + [icon + space] + label + padding + ` │`.
/// The icon comes from Nerd Fonts when enabled; the label is always shown.
fn appendLangChipLine(
    pa: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    lines: *std.ArrayList(PLine),
    raw_lang: []const u8,
    box_w: u16,
    nerd_icons: bool,
) !void {
    var probe: [32]u8 = undefined;
    if (langChipText(raw_lang, nerd_icons, &probe).len == 0) return;

    _ = ctx;
    var cells: std.ArrayList(CellRun) = .empty;
    try cells.append(pa, .{ .text = "\u{2502} ", .w = 2, .style = theme.code_border }); // │

    // Budget inside the box: left `│ ` (2) + content + right ` │` (2).
    // Bracketed, quiet ink: a tag a reader scans past, never a second topic.
    var remaining: u16 = box_w -| 4;
    try cells.append(pa, .{ .text = "[", .w = 1, .style = theme.chip_rail });
    remaining -|= 1;
    {
        var buf: [32]u8 = undefined;
        const text = langChipText(raw_lang, nerd_icons, &buf);
        for (text) |c| {
            if (remaining == 0) break;
            const one = try pa.alloc(u8, 1);
            one[0] = c;
            try cells.append(pa, .{ .text = one, .w = 1, .style = theme.chip_text });
            remaining -= 1;
        }
    }
    try cells.append(pa, .{ .text = "]", .w = 1, .style = theme.chip_rail });
    remaining -|= 1;

    // Pad to align the closing border with code rows: `│ ` + content + pad + ` │` = box_w.
    while (remaining > 0) : (remaining -= 1) {
        try cells.append(pa, .{ .text = " ", .w = 1, .style = theme.code_bg });
    }
    try cells.append(pa, .{ .text = " \u{2502}", .w = 2, .style = theme.code_border }); //  │
    try lines.append(pa, .{ .cells = cells.items, .w = box_w });
}

/// Builds the lines of a code block with a full rounded border.
///
/// The block gets:
///   - a top border `╭─────╮`
///   - an optional language chip with a background
///   - each line wrapped in `│ … │`
///   - optional line numbers (when useful, for multi-line blocks)
///   - a bottom border `╰─────╯`
///
/// All memory comes out of `pa`.
pub fn buildCodeBlockLines(
    pa: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    blk: anytype,
    width: u16,
    nerd_icons: bool,
    query: ?[]const u8,
) ![]const PLine {
    // ── first pass: build every line's cells and find the max width ─────────
    var raw_lines: std.ArrayList([]const CellRun) = .empty;
    var max_w: usize = 0;
    for (blk.lines) |src| {
        var cells: std.ArrayList(CellRun) = .empty;
        // Display COLUMNS, not grapheme count: one full-width glyph used to
        // shift the whole right border a column left of where it is painted.
        var ln_w: usize = 0;
        var leading_ws = true;
        var indent_col: usize = 0;
        for (src) |seg| {
            const spans = detectLinks(pa, seg.text);
            var it = vaxis.unicode.graphemeIterator(seg.text);
            while (it.next()) |g| {
                const b = g.bytes(seg.text);
                const off: usize = @intFromPtr(b.ptr) - @intFromPtr(seg.text.ptr);
                const uri = linkForOffset(spans, off);
                const gw = theme.graphemeWidth(ctx, b);
                var cell_text = b;
                // Brackets share a colour with their pair; only the fg changes.
                var cell_style = bracketStyle(seg.style, if (b.len > 0) b[0] else 0, seg.text, off);
                // A guide every two columns of leading whitespace. The space
                // is still there in the source paragraph; only its painted
                // glyph changes, so copying the message keeps the real code.
                if (leading_ws and b.len == 1 and (b[0] == ' ' or b[0] == '\t')) {
                    if (b[0] == ' ' and indent_col > 0 and indent_col % 2 == 0) {
                        cell_text = "│";
                        cell_style = theme.code_gutter;
                    }
                    indent_col += gw;
                } else {
                    leading_ws = false;
                }
                try cells.append(pa, .{
                    .text = cell_text,
                    .w = gw,
                    .style = cell_style,
                    .link = if (uri) |u| .{ .uri = u } else .{},
                    // Ctrl+F must find symbols where they actually live: code
                    // fences and diffs are the most searched text in a session.
                    .match = searchHitAt(seg.text, off, query),
                });
                ln_w += gw;
            }
        }
        try raw_lines.append(pa, cells.items);
        if (ln_w > max_w) max_w = ln_w;
    }

    // Line numbers: useful for multi-line code blocks. Continuation rows from
    // wrapping keep gutter space without repeating the number.
    const show_line_numbers = blk.lines.len > 1;
    const line_no_width: u16 = if (!show_line_numbers) 0 else blk: {
        var n = blk.lines.len;
        var digits: u16 = 1;
        while (n >= 10) : (n /= 10) digits += 1;
        break :blk digits + 1; // right-aligned number field + trailing space
    };

    // Inner width: code text + left gutter `│ ` + optional line-number gutter
    // + right gutter ` │`. A line wider than that WRAPS inside the box, so
    // `max_w` sizes the box but never pushes it past the terminal.
    const inner_w: u16 = @intCast(@min(max_w, std.math.maxInt(u16)));
    const desired = inner_w + 4 + line_no_width;
    const box_w: u16 = @min(desired, width);
    const text_w: u16 = box_w -| (4 + line_no_width);

    var lines: std.ArrayList(PLine) = .empty;

    // ── top border ──────────────────────────────────────────────────────────
    {
        var cells: std.ArrayList(CellRun) = .empty;
        try cells.append(pa, .{ .text = "╭", .w = 1, .style = theme.code_border });
        var i: u16 = 1;
        while (i < box_w -| 1) : (i += 1) {
            try cells.append(pa, .{ .text = "─", .w = 1, .style = theme.code_border });
        }
        try cells.append(pa, .{ .text = "╮", .w = 1, .style = theme.code_border });
        try lines.append(pa, .{ .cells = cells.items, .w = box_w });
    }

    // ── language chip with background ───────────────────────────────────────
    try appendLangChipLine(pa, ctx, &lines, blk.lang, box_w, nerd_icons);

    // ── code lines, wrapped to `text_w` columns inside the box ──────────────
    // Large blocks show head+tail preview with an honest omission notice; full
    // content remains in the session/message (no data loss).
    const total_lines = raw_lines.items.len;
    const truncated = total_lines > code_preview_lines;
    const head_n: usize = if (truncated) @min(code_preview_head, total_lines) else total_lines;
    const tail_n: usize = if (truncated) @min(code_preview_tail, total_lines - head_n) else 0;
    const hidden_lines: usize = if (truncated) total_lines - head_n - tail_n else 0;

    const RenderCodeLine = struct {
        fn run(
            pa_: std.mem.Allocator,
            out_lines: *std.ArrayList(PLine),
            src: []const CellRun,
            line_no: usize,
            show_nums: bool,
            line_no_w: u16,
            text_w_: u16,
            box_w_: u16,
        ) !void {
            var i: usize = 0;
            var first_chunk = true;
            while (true) {
                var out: std.ArrayList(CellRun) = .empty;
                try out.append(pa_, .{ .text = "│ ", .w = 2, .style = theme.code_border });
                if (show_nums) {
                    if (first_chunk) {
                        var num_buf: [16]u8 = undefined;
                        const num_field_w: u16 = line_no_w -| 1;
                        const num_text = std.mem.print(&num_buf, "{d}", .{line_no}) catch "?";
                        const num_cols: u16 = @intCast(@min(num_text.len, num_field_w));
                        var pad_n: u16 = num_field_w -| num_cols;
                        while (pad_n > 0) : (pad_n -= 1) {
                            try out.append(pa_, .{ .text = " ", .w = 1, .style = theme.diff_gutter });
                        }
                        const num_owned = try pa_.dupe(u8, num_text);
                        var ni: usize = 0;
                        while (ni < num_owned.len and ni < num_cols) : (ni += 1) {
                            try out.append(pa_, .{ .text = num_owned[ni .. ni + 1], .w = 1, .style = theme.diff_gutter });
                        }
                        try out.append(pa_, .{ .text = " ", .w = 1, .style = theme.diff_gutter });
                    } else {
                        var pad_n: u16 = line_no_w;
                        while (pad_n > 0) : (pad_n -= 1) {
                            try out.append(pa_, .{ .text = " ", .w = 1, .style = theme.diff_gutter });
                        }
                    }
                }
                var used: u16 = 0;
                while (i < src.len) : (i += 1) {
                    const c = src[i];
                    if (used + c.w > text_w_) break;
                    var st = c.style;
                    st.bg = theme.code_bg.bg;
                    try out.append(pa_, .{ .text = c.text, .w = c.w, .style = st, .match = c.match });
                    used += c.w;
                }
                if (text_w_ == 0) i = src.len;
                var pad: u16 = text_w_ -| used;
                while (pad > 0) : (pad -= 1) {
                    try out.append(pa_, .{ .text = " ", .w = 1, .style = theme.code_bg });
                }
                try out.append(pa_, .{ .text = " │", .w = 2, .style = theme.code_border });
                try out_lines.append(pa_, .{ .cells = out.items, .w = box_w_ });
                first_chunk = false;
                if (i >= src.len) break;
            }
        }
    };

    for (raw_lines.items[0..head_n], 0..) |src, line_idx| {
        try RenderCodeLine.run(pa, &lines, src, line_idx + 1, show_line_numbers, line_no_width, text_w, box_w);
    }

    if (truncated) {
        var notice_buf: [176]u8 = undefined;
        const notice = if (tail_n > 0)
            (std.mem.print(
                &notice_buf,
                "… {d} lines omitted (preview; full content preserved in session)",
                .{hidden_lines},
            ) catch "… preview omitted (full content preserved in session)")
        else
            (std.mem.print(
                &notice_buf,
                "… +{d} more lines (preview; full content preserved in session)",
                .{hidden_lines},
            ) catch "… preview truncated (full content preserved in session)");
        var out: std.ArrayList(CellRun) = .empty;
        try out.append(pa, .{ .text = "│ ", .w = 2, .style = theme.code_border });
        if (show_line_numbers) {
            var pad_n: u16 = line_no_width;
            while (pad_n > 0) : (pad_n -= 1) {
                try out.append(pa, .{ .text = " ", .w = 1, .style = theme.diff_gutter });
            }
        }
        var used: u16 = 0;
        var itn = vaxis.unicode.graphemeIterator(notice);
        while (itn.next()) |g| {
            const b = g.bytes(notice);
            const gw = theme.graphemeWidth(ctx, b);
            if (used + gw > text_w) break;
            const owned_b = try pa.dupe(u8, b);
            try out.append(pa, .{ .text = owned_b, .w = gw, .style = theme.ink3 });
            used += gw;
        }
        var pad: u16 = text_w -| used;
        while (pad > 0) : (pad -= 1) {
            try out.append(pa, .{ .text = " ", .w = 1, .style = theme.code_bg });
        }
        try out.append(pa, .{ .text = " │", .w = 2, .style = theme.code_border });
        try lines.append(pa, .{ .cells = out.items, .w = box_w });

        if (tail_n > 0) {
            const tail_start = total_lines - tail_n;
            for (raw_lines.items[tail_start..], 0..) |src, j| {
                try RenderCodeLine.run(pa, &lines, src, tail_start + j + 1, show_line_numbers, line_no_width, text_w, box_w);
            }
        }
    }

    // ── bottom border ───────────────────────────────────────────────────────
    {
        var cells: std.ArrayList(CellRun) = .empty;
        try cells.append(pa, .{ .text = "╰", .w = 1, .style = theme.code_border });
        var i: u16 = 1;
        while (i < box_w -| 1) : (i += 1) {
            try cells.append(pa, .{ .text = "─", .w = 1, .style = theme.code_border });
        }
        try cells.append(pa, .{ .text = "╯", .w = 1, .style = theme.code_border });
        try lines.append(pa, .{ .cells = cells.items, .w = box_w });
    }

    return lines.items;
}

/// Same box as `buildCodeBlockLines` (rounded borders, language chip,
/// `│ … │` cell padding) but for **diff** paragraphs. The diff's own per-line
/// styles (added / removed / context / hunk) are preserved — nothing is
/// overwritten with `code_bg` — so the colours the user already sees inside
/// the diff now live inside the same rounded box that code blocks get.
pub fn buildDiffBlockLines(
    pa: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    blk: anytype,
    width: u16,
    nerd_icons: bool,
    query: ?[]const u8,
    bare: bool,
) ![]const PLine {
    // ── first pass: build every line's cells and find the max width ─────────
    var raw_lines: std.ArrayList([]const CellRun) = .empty;
    var max_w: usize = 0;
    for (blk.lines) |src| {
        var cells: std.ArrayList(CellRun) = .empty;
        var ln_w: usize = 0;
        for (src) |seg| {
            const spans = detectLinks(pa, seg.text);
            var it = vaxis.unicode.graphemeIterator(seg.text);
            while (it.next()) |g| {
                const b = g.bytes(seg.text);
                const off: usize = @intFromPtr(b.ptr) - @intFromPtr(seg.text.ptr);
                const uri = linkForOffset(spans, off);
                const gw = theme.graphemeWidth(ctx, b);
                try cells.append(pa, .{
                    .text = b,
                    .w = gw,
                    .style = seg.style,
                    .link = if (uri) |u| .{ .uri = u } else .{},
                    // Ctrl+F must find symbols where they actually live: code
                    // fences and diffs are the most searched text in a session.
                    .match = searchHitAt(seg.text, off, query),
                });
                ln_w += gw;
            }
        }
        try raw_lines.append(pa, cells.items);
        if (ln_w > max_w) max_w = ln_w;
    }

    var lines: std.ArrayList(PLine) = .empty;
    if (bare) {
        // Short diffs read like Claude Code's output: bare coloured lines, no
        // box or chip. Long diffs keep the framed preview with its hunk count.
        for (raw_lines.items) |src| {
            var out: std.ArrayList(CellRun) = .empty;
            var used: u16 = 0;
            for (src) |c| {
                if (used + c.w > width) break;
                try out.append(pa, c);
                used += c.w;
            }
            try lines.append(pa, .{ .cells = out.items, .w = used });
        }
        return lines.items;
    }

    const inner_w: u16 = @intCast(@min(max_w, std.math.maxInt(u16)));
    const box_w: u16 = @min(inner_w + 4, width);
    const text_w: u16 = box_w -| 4;


    // ── top border ──────────────────────────────────────────────────────────
    {
        var cells: std.ArrayList(CellRun) = .empty;
        try cells.append(pa, .{ .text = "╭", .w = 1, .style = theme.code_border });
        var i: u16 = 1;
        while (i < box_w -| 1) : (i += 1) {
            try cells.append(pa, .{ .text = "─", .w = 1, .style = theme.code_border });
        }
        try cells.append(pa, .{ .text = "╮", .w = 1, .style = theme.code_border });
        try lines.append(pa, .{ .cells = cells.items, .w = box_w });
    }

    // ── language chip with background ───────────────────────────────────────
    try appendLangChipLine(pa, ctx, &lines, blk.lang, box_w, nerd_icons);

    // ── diff lines, wrapped to `text_w` columns inside the box ──────────────
    for (raw_lines.items) |src| {
        var i: usize = 0;
        while (true) {
            var out: std.ArrayList(CellRun) = .empty;
            try out.append(pa, .{ .text = "│ ", .w = 2, .style = theme.code_border });
            var used: u16 = 0;
            while (i < src.len) : (i += 1) {
                const c = src[i];
                if (used + c.w > text_w) break;
                // Preserve the diff's own style (fg/bg). Do NOT overwrite with
                // code_bg — an added line keeps its green band, a removed line
                // its red band, context stays untinted.
                try out.append(pa, .{ .text = c.text, .w = c.w, .style = c.style, .match = c.match });
                used += c.w;
            }
            if (text_w == 0) i = src.len;
            var pad: u16 = text_w -| used;
            while (pad > 0) : (pad -= 1) {
                try out.append(pa, .{ .text = " ", .w = 1, .style = theme.code_bg });
            }
            try out.append(pa, .{ .text = " │", .w = 2, .style = theme.code_border });
            try lines.append(pa, .{ .cells = out.items, .w = box_w });
            if (i >= src.len) break;
        }
    }

    // ── bottom border ───────────────────────────────────────────────────────
    {
        var cells: std.ArrayList(CellRun) = .empty;
        try cells.append(pa, .{ .text = "╰", .w = 1, .style = theme.code_border });
        var i: u16 = 1;
        while (i < box_w -| 1) : (i += 1) {
            try cells.append(pa, .{ .text = "─", .w = 1, .style = theme.code_border });
        }
        try cells.append(pa, .{ .text = "╯", .w = 1, .style = theme.code_border });
        try lines.append(pa, .{ .cells = cells.items, .w = box_w });
    }

    return lines.items;
}

/// `buildLines` with an imposed base style (see `md.parseBase`).
/// A query beginning with `/` is a regex; `/foo|bar` matches either branch.
/// The leading slash is the mode marker, not part of the pattern.


pub fn buildLinesBase(
    pa: std.mem.Allocator,
    ctx: vxfw.DrawContext,
    para: *Para,
    width: u16,
    nerd_icons: bool,
    search: ?[]const u8,
) ![]const PLine {
    // The width goes to the parser so a TABLE knows how much room it has: a
    // table that does not fit is degraded into `name: value` rows, and that
    // decision can only be made with the width in hand.
    //
    // The two columns are the paragraph's prefix ("› "), which lands on the
    // first line: a table that OPENS a paragraph would otherwise be two
    // columns wider than the terminal and the TUI would wrap the box.
    //
    // The text is sanitized ONCE, here, before the parser ever sees it: every
    // paragraph (streamed model output, tool output, diffs, shell lines) goes
    // through this function, and an ANSI sequence in it used to paint as
    // literal `[31m` next to a control glyph — the "caracteres raros" and the
    // broken layout. `ansi.strip` is the only thing that removes a WHOLE
    // sequence (parameters and tail), which the painter's control-byte
    // backstop cannot do.
    const clean_text = ansi.strip(pa, para.text) catch para.text;
    // Collapsed reasoning paints ONLY its header line. The paragraph still
    // holds the full text, so alt+t can reveal it without touching the session
    // or re-parsing a compressed cold paragraph.
    const shown_text = if (para.reasoning and !para.reasoning_expanded)
        clean_text[0 .. std.mem.indexOfScalar(u8, clean_text, '\n') orelse clean_text.len]
    else
        clean_text;
    // An expanded tool result that knows its language is a code block in
    // disguise: fencing it reuses the highlighter, the language chip and the
    // box instead of growing a second code path. Only when it holds no fence
    // of its own: the parser understands exactly three backticks, so a longer
    // fence would not close and the whole result would become one code block.
    var parse_text: []const u8 = shown_text;
    if (para.kind == .tool_res and para.lang.len > 0 and
        std.mem.indexOf(u8, shown_text, "```") == null and
        std.mem.indexOf(u8, shown_text, "~~~") == null)
    {
        parse_text = std.mem.concat(pa, u8, &.{ "```", para.lang, "\n", shown_text, "\n```" }) catch shown_text;
    }
    const blocks = try md.parseLang(pa, para.kind, parse_text, para.base, para.mood, para.lang, .{
        .word_diff = para.word_diff,
        .width = width -| 2,
    });
    var lines: std.ArrayList(PLine) = .empty;
    var first_line = true;

    for (blocks) |blk| {
        const is_code = blk.kind == .code;
        if (is_code) {
            // A code block gets a full rounded border: top border, optional
            // language chip, lines wrapped in │ … │, bottom border. The box is
            // self-contained (its own borders), so it needs no blank separator
            // rows around it — the border IS the separation.
            const code_lines = try buildCodeBlockLines(pa, ctx, blk, width, nerd_icons, search);
            for (code_lines) |ln| try lines.append(pa, ln);
            continue;
        }

        if (blk.kind == .diff) {
            // A diff block gets the SAME rounded box as a code block: top /
            // bottom borders, optional language chip, `│ … │` padding. The
            // diff's own per-line colours (green add / red del / grey context)
            // are preserved inside the box.
            const bare_diff = blk.lines.len <= 12 and width >= 40;
            const diff_lines = try buildDiffBlockLines(pa, ctx, blk, width, nerd_icons, search, bare_diff);
            for (diff_lines) |ln| try lines.append(pa, ln);
            continue;
        }

        // ── prose / table ───────────────────────────────────────────────────
        for (blk.lines) |src| {
            var cells: std.ArrayList(CellRun) = .empty;
            if (first_line) {
                if (para.kind == .user) {
                    // The user's rail: `▌›` in the accent, and the wrap below
                    // continues it with `▌` in brand on every row. A short
                    // user message ("done!") can no longer be misread as a
                    // tool result sitting under the assistant's prose.
                    try cells.append(pa, .{ .text = "\u{258c}", .w = 1, .style = theme.brand });
                    try cells.append(pa, .{ .text = "\u{203a}", .w = 1, .style = theme.user });
                    try cells.append(pa, .{ .text = " ", .w = 1, .style = .{} });
                } else {
                    const pre = md.prefix(para.kind);
                    var pit = vaxis.unicode.graphemeIterator(pre.text);
                    while (pit.next()) |pg| {
                        const pb = pg.bytes(pre.text);
                        try cells.append(pa, .{
                            .text = pb,
                            .w = theme.graphemeWidth(ctx, pb),
                            .style = pre.style,
                        });
                    }
                }
                first_line = false;
            }
            // A build diagnostic INSIDE a tool result paints as a diagnostic,
            // not as prose: the severity word carries the error (styled by the
            // parser), and the location travels as a hyperlink the user can
            // open. The match is strict (`isDiagnosticLine`), so prose stays
            // prose.
            var row_text_buf: std.ArrayList(u8) = .empty;
            defer row_text_buf.deinit(pa);
            for (src) |seg| row_text_buf.appendSlice(pa, seg.text) catch {};
            const diagnostic = para.kind == .tool_res and isDiagnosticLine(row_text_buf.items);
            for (src) |seg| {
                const spans = detectLinks(pa, seg.text);
                var it = vaxis.unicode.graphemeIterator(seg.text);
                while (it.next()) |g| {
                    const b = g.bytes(seg.text);
                    const off: usize = @intFromPtr(b.ptr) - @intFromPtr(seg.text.ptr);
                    // A markdown `[label](url)` carries its target on the
                    // segment; bare URLs are still found by detectLinks.
                    const uri = seg.link orelse linkForOffset(spans, off);
                    var st = seg.style;
                    if (diagnostic) st = theme.diag;
                    try cells.append(pa, .{
                        .text = b,
                        .w = theme.graphemeWidth(ctx, b),
                        .style = st,
                        .link = if (uri) |u| .{ .uri = u } else .{},
                        .match = searchHitAt(seg.text, off, search),
                    });
                }
            }
            const avail = width;
            const gutter: ?vaxis.Style = if (blk.kind == .diff) null else if (para.kind == .user) theme.brand else theme.gutter;
            const gutter_glyph: []const u8 = if (para.kind == .user) "\u{258c}" else "\u{2502}";
            const indent: u16 = if (blk.kind == .diff) diffRowIndent(cells.items) else if (para.kind == .user) 3 else 2;
            try wrapCellsGutter(pa, &lines, cells.items, avail, indent, gutter, gutter_glyph, blk.kind != .diff);
        }
    }

    if (para.unseen_divider) {
        // The inline unseen divider: a full-width rule naming how many
        // turns arrived since the reader scrolled away, painted as this
        // paragraph's first row (its height is part of the paragraph's,
        // measured by layoutOne like any other line).
        var label_buf: [48]u8 = undefined;
        const label = std.mem.print(&label_buf, " {d} new message{s} ", .{
            para.unseen_count,
            if (para.unseen_count == 1) "" else "s",
        }) catch " new ";
        const total_w: usize = width;
        var full: std.ArrayList(u8) = .empty;
        if (total_w > label.len) {
            const left = (total_w - label.len) / 2;
            const right = total_w - label.len - left;
            for (0..left) |_| try full.appendSlice(pa, "\u{2500}");
            try full.appendSlice(pa, label);
            for (0..right) |_| try full.appendSlice(pa, "\u{2500}");
        } else {
            try full.appendSlice(pa, label);
        }
        const cells = try pa.alloc(CellRun, 1);
        cells[0] = .{ .text = full.items, .w = @intCast(@min(total_w, 65535)), .style = theme.line };
        try lines.insertSlice(pa, 0, &.{.{ .cells = cells, .w = @intCast(@min(total_w, 65535)) }});
    }

    if (lines.items.len == 0) {
        const one = try pa.alloc(PLine, 1);
        one[0] = .{ .cells = &.{}, .w = 0 };
        return one;
    }
    return lines.items;
}

test "buildLinesBase: a prose paragraph becomes at least one painted row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx: vxfw.DrawContext = .{ .arena = a, .min = .{}, .max = .{}, .cell_size = .{} };
    var para = Para{ .kind = .user, .text = "hello world" };
    const lines = try buildLinesBase(a, ctx, &para, 40, false, null);
    try @import("std").testing.expect(lines.len >= 1);
    try @import("std").testing.expect(lines[0].w > 0);
}

test "buildLinesBase: preview budgets are shared with the facade" {
    try @import("std").testing.expectEqual(tui.code_preview_lines, code_preview_lines);
    try @import("std").testing.expectEqual(tui.code_preview_head, code_preview_head);
    try @import("std").testing.expectEqual(tui.code_preview_tail, code_preview_tail);
    try @import("std").testing.expectEqual(tui.diff_preview_lines, diff_preview_lines);
}

test "langChipText: bracketed label, blank for an unknown language" {
    var buf: [32]u8 = undefined;
    const got = langChipText("zig", false, &buf);
    try @import("std").testing.expect(got.len > 0);
    try @import("std").testing.expect(std.mem.indexOf(u8, got, "zig") != null);
    try @import("std").testing.expectEqualStrings("", langChipText("", false, &buf));
}

test "isDiagnosticLine: only file:line:col severity lines count" {
    try @import("std").testing.expect(isDiagnosticLine("src/lib/x.zig:12:5: error: expected type 'void'"));
    try @import("std").testing.expect(isDiagnosticLine("build.zig:1:19: warning: unused variable"));
    // Prose that merely mentions a file is not a diagnostic.
    try @import("std").testing.expect(!isDiagnosticLine("Exit: 0 (exit=0)"));
    try @import("std").testing.expect(!isDiagnosticLine("Stdout"));
    try @import("std").testing.expect(!isDiagnosticLine("see src/lib/x.zig:12 for details"));
}
