const std = @import("std");

/// Multiline input editor for the TUI.
///
/// `vxfw.TextField` is single-line, and the input is exactly where the
/// difference shows most: pasting a stack trace, writing a long
/// prompt, or reviewing before sending. This editor covers the essentials:
///
///  - buffer with a cursor (byte offset), insertion and deletion per grapheme
///  - Shift+Enter / Alt+Enter insert a line break
///  - history with ↑/↓ (walks back through previous prompts)
///  - Ctrl+A/E, Ctrl+←/→ and Alt+B/F for word-wise movement
///  - `/` command autocompletion handled by the owner (here we only
///    expose the text for it to consult)
///
/// All the text is UTF-8 and word-wise jumps respect graphemes, not
/// bytes: `wörd` never gets split in the middle of the `ö`.
pub const max_history: usize = 100;
/// Buffer cap so that a huge paste doesn't bring down the TUI.
pub const max_bytes: usize = 256 * 1024;
/// Text undo is a bounded ring of whole-buffer snapshots. A prompt is capped at
/// 256 KB, so an inverse-operation stack would save memory but cost a dozen
/// mutation sites and a cursor-recovery algorithm; snapshots are one code path
/// and fit the "radical simplicity" rule.
pub const max_undo: usize = 64;
/// The count alone is not a bound: a snapshot is the WHOLE buffer, so 64 of
/// them on a 256 KB draft is 16 MB held forever. The oldest snapshots go
/// first, which is what a bounded undo is expected to forget.
pub const max_undo_bytes: usize = 4 * 1024 * 1024;
/// Prompt history is persisted to disk; 100 entries of a 256 KB prompt would
/// be 25 MB of memory and file. Oldest entries go first.
pub const max_history_bytes: usize = 1024 * 1024;

const UndoEntry = struct {
    text: []u8,
    cursor: usize,
    /// Cursor after the edit that created this snapshot. Consecutive
    /// single-grapheme edits that end where the previous one ended are grouped
    /// (typing a word, holding Backspace), but a cursor move breaks the run.
    end_cursor: usize,
    single: bool,
};

pub const Editor = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    /// Cursor offset in bytes inside `buf`.
    cursor: usize = 0,
    /// Selection anchor: the selection is [min(anchor, cursor), max(...)).
    /// null = no selection. An anchor equal to the cursor is an EMPTY
    /// selection and reads as none (`selectionRange`).
    sel_anchor: ?usize = null,
    /// Cursor of the current line when the text has multiple lines.
    history: std.ArrayList([]u8) = .empty,
    /// Index in `history` of the prompt being edited (-1 = none recovered).
    hist_idx: isize = -1,
    /// Draft of what was there before browsing the history.
    draft: std.ArrayList(u8) = .empty,
    /// Inline reverse search (Ctrl+/): the query, the text to restore on
    /// cancel, and the history entry being previewed (-1 = none).
    hist_search: bool = false,
    hist_query: std.ArrayList(u8) = .empty,
    hist_search_saved: std.ArrayList(u8) = .empty,
    hist_search_idx: isize = -1,
    /// The query matches no history entry: the preview is stale, and the
    /// rule label says so instead of silently keeping the last match.
    hist_search_failed: bool = false,
    /// In-draft search (Ctrl+F while writing): the query; Enter moves to the
    /// next match, Shift+Enter to the previous one, Esc closes.
    draft_search: bool = false,
    draft_query: std.ArrayList(u8) = .empty,
    /// Number of logical lines in the current text.
    visual_lines: usize = 1,
    undo_stack: std.ArrayList(UndoEntry) = .empty,
    redo_stack: std.ArrayList(UndoEntry) = .empty,
    /// Bytes held by the two stacks, kept so the byte cap costs nothing per
    /// keystroke (summing the snapshots on every edit would scan 16 MB).
    undo_bytes: usize = 0,
    redo_bytes: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Editor) void {
        self.buf.deinit(self.gpa);
        for (self.history.items) |h| self.gpa.free(h);
        self.history.deinit(self.gpa);
        self.draft.deinit(self.gpa);
        self.hist_query.deinit(self.gpa);
        self.hist_search_saved.deinit(self.gpa);
        self.draft_query.deinit(self.gpa);
        self.clearUndoStacks();
        self.undo_stack.deinit(self.gpa);
        self.redo_stack.deinit(self.gpa);
    }

    fn clearUndoStacks(self: *Editor) void {
        for (self.undo_stack.items) |e| self.gpa.free(e.text);
        self.undo_stack.clearRetainingCapacity();
        for (self.redo_stack.items) |e| self.gpa.free(e.text);
        self.redo_stack.clearRetainingCapacity();
        self.undo_bytes = 0;
        self.redo_bytes = 0;
    }

    /// Public face of the above, for `/prune`: the snapshots are rebuildable
    /// (they only make undo possible), so releasing them is safe.
    pub fn dropUndo(self: *Editor) void {
        self.clearUndoStacks();
    }

    pub fn undoDepth(self: *const Editor) usize {
        return self.undo_stack.items.len;
    }

    /// Snapshot the text BEFORE a mutation. `single` marks a one-grapheme edit
    /// so consecutive typing (or Backspace) is one undo step, not one per key.
    fn recordUndo(self: *Editor, single: bool, end_cursor: usize) void {
        if (single and self.undo_stack.items.len > 0) {
            const last = &self.undo_stack.items[self.undo_stack.items.len - 1];
            if (last.single and last.end_cursor == self.cursor) {
                // Continue the same run: the stored TEXT is still the state
                // before the first keystroke, which is exactly what undo needs.
                last.end_cursor = end_cursor;
                self.clearRedo();
                return;
            }
        }
        const copy = self.gpa.dupe(u8, self.buf.items) catch return;
        while (self.undo_stack.items.len >= max_undo) {
            const old = self.undo_stack.orderedRemove(0);
            self.gpa.free(old.text);
        }
        self.undo_stack.append(self.gpa, .{
            .text = copy,
            .cursor = self.cursor,
            .end_cursor = end_cursor,
            .single = single,
        }) catch {
            self.gpa.free(copy);
            return;
        };
        self.undo_bytes += copy.len;
        // Byte cap: the OLDEST snapshot is the farthest undo, so it goes first.
        while (self.undo_stack.items.len > 1 and self.undo_bytes > max_undo_bytes) {
            const old = self.undo_stack.orderedRemove(0);
            self.undo_bytes -= old.text.len;
            self.gpa.free(old.text);
        }
        self.clearRedo();
    }

    fn clearRedo(self: *Editor) void {
        for (self.redo_stack.items) |e| self.gpa.free(e.text);
        self.redo_stack.clearRetainingCapacity();
        self.redo_bytes = 0;
    }

    fn pushRedo(self: *Editor) void {
        const copy = self.gpa.dupe(u8, self.buf.items) catch return;
        self.redo_stack.append(self.gpa, .{
            .text = copy,
            .cursor = self.cursor,
            .end_cursor = self.cursor,
            .single = false,
        }) catch {
            self.gpa.free(copy);
            return;
        };
        self.redo_bytes += copy.len;
        while (self.redo_stack.items.len > 1 and self.redo_bytes > max_undo_bytes) {
            const old = self.redo_stack.orderedRemove(0);
            self.redo_bytes -= old.text.len;
            self.gpa.free(old.text);
        }
    }

    fn restoreEntry(self: *Editor, e: UndoEntry) void {
        self.buf.clearRetainingCapacity();
        self.buf.appendSlice(self.gpa, e.text) catch {};
        self.cursor = @min(e.cursor, self.buf.items.len);
        self.sel_anchor = null;
        self.gpa.free(e.text);
        self.hist_idx = -1;
        self.draft.clearRetainingCapacity();
        self.recountLines();
    }

    /// Ctrl+Z. Returns false when there is nothing left to undo.
    pub fn undo(self: *Editor) bool {
        if (self.undo_stack.items.len == 0) return false;
        const snap = self.undo_stack.orderedRemove(self.undo_stack.items.len - 1);
        self.undo_bytes -= snap.text.len;
        self.pushRedo();
        self.restoreEntry(snap);
        return true;
    }

    /// Ctrl+Shift+Z. Returns false when there is nothing to redo.
    pub fn redo(self: *Editor) bool {
        if (self.redo_stack.items.len == 0) return false;
        const snap = self.redo_stack.orderedRemove(self.redo_stack.items.len - 1);
        self.redo_bytes -= snap.text.len;
        // The inverse of an undo goes back on the undo stack. It is not an
        // independent edit, so it must never be grouped with typing.
        const copy = self.gpa.dupe(u8, self.buf.items) catch return false;
        self.undo_stack.append(self.gpa, .{
            .text = copy,
            .cursor = self.cursor,
            .end_cursor = self.cursor,
            .single = false,
        }) catch {
            self.gpa.free(copy);
            return false;
        };
        // No trim here: the undo we just consumed freed at least this much.
        self.undo_bytes += copy.len;
        self.restoreEntry(snap);
        return true;
    }

    pub fn text(self: *const Editor) []const u8 {
        return self.buf.items;
    }

    pub fn isEmpty(self: *const Editor) bool {
        return self.buf.items.len == 0;
    }

    /// Inserts UTF-8 text at the cursor.
    ///
    /// The whole text is inserted or nothing: if it would exceed `max_bytes`
    /// the edit is rejected with `error.InputTooLong` and the buffer is left
    /// untouched. Truncating a prefix could cut a UTF-8 character in half, so
    /// there is no truncation at all — the caller shows a message naming the
    /// limit and repaints only the input zone.
    pub fn insert(self: *Editor, s: []const u8) !void {
        if (s.len == 0) return;
        // Typing over a selection REPLACES it, in one undo step.
        if (self.selectionRange()) |r| {
            try self.replaceRange(r.start, r.end, s, r.start + s.len);
            return;
        }
        if (self.buf.items.len + s.len > max_bytes) return error.InputTooLong;
        self.recordUndo(s.len == 1, self.cursor + s.len);
        try self.buf.insertSlice(self.gpa, self.cursor, s);
        self.cursor += s.len;
        self.hist_idx = -1;
        self.draft.clearRetainingCapacity();
        self.recountLines();
    }

    /// Replaces the whole buffer with `s`, leaving the caret at the start.
    /// Used by the in-TUI file editor: loading a file must not append to the
    /// previous draft, and a too-large file must not half-load.
    pub fn load(self: *Editor, s: []const u8) !void {
        self.clear();
        try self.insert(s);
        self.cursor = 0;
        self.clearUndoStacks();
    }

    pub fn insertChar(self: *Editor, c: u8) !void {
        var one = [_]u8{c};
        try self.insert(&one);
    }

    /// Deletes bytes [start, end) and leaves the cursor at `start`.
    ///
    /// Used by the `@` autocomplete to replace the token being typed with the
    /// completed path: the replacement must cover ONLY the token, so that
    /// accepting mid-sentence keeps the rest of the sentence.
    pub fn deleteRange(self: *Editor, start: usize, end: usize) !void {
        if (start >= end or end > self.buf.items.len) return error.BadRange;
        self.recordUndo(false, start);
        try self.buf.replaceRange(self.gpa, start, end - start, &.{});
        self.cursor = start;
        self.sel_anchor = null;
        self.hist_idx = -1;
        self.draft.clearRetainingCapacity();
        self.recountLines();
    }

    /// Replaces [start, end) with `s` in ONE undo step. Autocomplete used to
    /// call `deleteRange` + `insert`, which left two snapshots: Ctrl+Z removed
    /// the inserted text and a second Ctrl+Z was needed to get the token back.
    pub fn replaceRange(self: *Editor, start: usize, end: usize, s: []const u8, cursor_after: usize) !void {
        if (start > end or end > self.buf.items.len) return error.BadRange;
        const final_len = self.buf.items.len - (end - start) + s.len;
        if (final_len > max_bytes) return error.InputTooLong;
        self.recordUndo(false, cursor_after);
        try self.buf.replaceRange(self.gpa, start, end - start, s);
        self.cursor = @min(cursor_after, self.buf.items.len);
        self.sel_anchor = null;
        self.hist_idx = -1;
        self.draft.clearRetainingCapacity();
        self.recountLines();
    }

    /// Moves the cursor to a byte offset (clamped to the buffer).
    /// End offset of the grapheme starting at `from`. Exposed for vim's `x`,
    /// which deletes one grapheme, not one byte.
    pub fn graphemeEndAt(self: *const Editor, from: usize) usize {
        return self.nextGraphemeEnd(from);
    }

    /// Loads a saved prompt into the buffer without going through the ↑/↓
    /// cursor (used by the history picker). The entry stays owned by history.
    pub fn loadHistoryEntry(self: *Editor, index: usize) bool {
        if (index >= self.history.items.len) return false;
        self.setText(self.history.items[index]);
        self.hist_idx = -1;
        return true;
    }

    pub fn setCursor(self: *Editor, pos: usize) void {
        self.cursor = @min(pos, self.buf.items.len);
        self.sel_anchor = null;
    }

    pub fn clear(self: *Editor) void {
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
        self.sel_anchor = null;
        self.hist_idx = -1;
        self.draft.clearRetainingCapacity();
        self.visual_lines = 1;
        self.hist_search = false;
        self.hist_query.clearRetainingCapacity();
        self.hist_search_saved.clearRetainingCapacity();
        self.hist_search_idx = -1;
        self.hist_search_failed = false;
        self.draft_search = false;
        self.draft_query.clearRetainingCapacity();
    }

    // ── movement ─────────────────────────────────────────────

    /// Start of the previous grapheme. `from` is a valid byte offset, so the
    /// byte just before it is the LAST byte of the previous grapheme: walk
    /// backwards skipping continuation bytes until the leader.
    fn prevGraphemeStart(self: *const Editor, from: usize) usize {
        return prevGraphemeStartIn(self.buf.items, from);
    }

    /// End of the grapheme that starts at `from` (UTF-8 leader).
    fn nextGraphemeEnd(self: *const Editor, from: usize) usize {
        return nextGraphemeEndIn(self.buf.items, from);
    }

    /// The one place a caret move lands. `extend` keeps (or starts) a
    /// selection anchored where the caret was; a plain move drops it.
    ///
    /// Every movement below goes through here, so "does this key clear my
    /// selection?" has exactly one answer and no motion can forget it.
    pub fn moveTo(self: *Editor, pos: usize, extend: bool) void {
        const target = @min(pos, self.buf.items.len);
        if (extend) {
            if (self.sel_anchor == null) self.sel_anchor = self.cursor;
        } else {
            self.sel_anchor = null;
        }
        self.cursor = target;
    }

    pub fn moveLeft(self: *Editor) void {
        self.moveTo(self.prevGraphemeStart(self.cursor), false);
    }

    pub fn moveLeftExtend(self: *Editor) void {
        self.moveTo(self.prevGraphemeStart(self.cursor), true);
    }

    pub fn moveRight(self: *Editor) void {
        self.moveTo(self.nextGraphemeEnd(self.cursor), false);
    }

    pub fn moveRightExtend(self: *Editor) void {
        self.moveTo(self.nextGraphemeEnd(self.cursor), true);
    }

    pub fn moveHome(self: *Editor) void {
        self.moveTo(lineStart(self.buf.items, self.cursor), false);
    }

    pub fn moveHomeExtend(self: *Editor) void {
        self.moveTo(lineStart(self.buf.items, self.cursor), true);
    }

    pub fn moveEnd(self: *Editor) void {
        self.moveTo(lineEnd(self.buf.items, self.cursor), false);
    }

    pub fn moveEndExtend(self: *Editor) void {
        self.moveTo(lineEnd(self.buf.items, self.cursor), true);
    }

    pub fn moveToStart(self: *Editor) void {
        self.moveTo(0, false);
    }

    pub fn moveToStartExtend(self: *Editor) void {
        self.moveTo(0, true);
    }

    pub fn moveToEnd(self: *Editor) void {
        self.moveTo(self.buf.items.len, false);
    }

    pub fn moveToEndExtend(self: *Editor) void {
        self.moveTo(self.buf.items.len, true);
    }

    /// Target of one logical line up, keeping the column when possible.
    fn upTarget(self: *const Editor) usize {
        const s = self.buf.items;
        const ls = lineStart(s, self.cursor);
        if (ls == 0) return self.cursor; // already on the first line
        const col = self.cursor - ls;
        const prev_end = ls - 1; // '\n' before the current line
        const prev_start = lineStart(s, prev_end);
        const prev_len = prev_end - prev_start;
        return prev_start + @min(col, prev_len);
    }

    /// Target of one logical line down, keeping the column when possible.
    fn downTarget(self: *const Editor) usize {
        const s = self.buf.items;
        const ls = lineStart(s, self.cursor);
        const le = lineEnd(s, self.cursor);
        if (le >= s.len) return self.cursor; // already on the last line
        const col = self.cursor - ls;
        const next_start = le + 1;
        const next_end = lineEnd(s, next_start);
        const next_len = next_end - next_start;
        return next_start + @min(col, next_len);
    }

    pub fn moveUp(self: *Editor) void {
        self.moveTo(self.upTarget(), false);
    }

    pub fn moveUpExtend(self: *Editor) void {
        self.moveTo(self.upTarget(), true);
    }

    pub fn moveDown(self: *Editor) void {
        self.moveTo(self.downTarget(), false);
    }

    pub fn moveDownExtend(self: *Editor) void {
        self.moveTo(self.downTarget(), true);
    }

    /// Moves the caret `n` logical lines up (PgUp in a multiline draft).
    /// The view is bottom-anchored to the caret, so moving it IS scrolling
    /// the composer; no separate composer viewport offset is needed.
    pub fn movePageUp(self: *Editor, n: usize) void {
        var i: usize = 0;
        while (i < n) : (i += 1) self.moveUp();
    }

    pub fn movePageUpExtend(self: *Editor, n: usize) void {
        var i: usize = 0;
        while (i < n) : (i += 1) self.moveUpExtend();
    }

    /// Moves the caret `n` logical lines down (PgDn).
    pub fn movePageDown(self: *Editor, n: usize) void {
        var i: usize = 0;
        while (i < n) : (i += 1) self.moveDown();
    }

    pub fn movePageDownExtend(self: *Editor, n: usize) void {
        var i: usize = 0;
        while (i < n) : (i += 1) self.moveDownExtend();
    }

    // ── whole-line operations (compose mode, Claude-Code-like) ────

    fn lineRange(self: *const Editor, line: usize) struct { start: usize, end: usize } {
        var start: usize = 0;
        var n: usize = 0;
        while (n < line and start < self.buf.items.len) : (n += 1) {
            start = (std.mem.indexOfScalarPos(u8, self.buf.items, start, '\n') orelse self.buf.items.len) + 1;
        }
        if (start > self.buf.items.len) start = self.buf.items.len;
        const end = std.mem.indexOfScalarPos(u8, self.buf.items, start, '\n') orelse self.buf.items.len;
        return .{ .start = start, .end = end };
    }

    /// Delete the line under the caret, keeping the caret on the same index.
    pub fn deleteLine(self: *Editor) void {
        self.sel_anchor = null;
        const line = self.cursorLine();
        const r = self.lineRange(line);
        const after = @min(r.end + 1, self.buf.items.len);
        var cut_start = r.start;
        // Deleting the last line must also remove the '\n' that introduced it,
        // otherwise the buffer keeps a dangling empty line.
        if (after >= self.buf.items.len and cut_start > 0 and self.buf.items[cut_start - 1] == '\n') cut_start -= 1;
        self.recordUndo(false, cut_start);
        self.buf.replaceRange(self.gpa, cut_start, after - cut_start, &.{}) catch return;
        self.cursor = @min(cut_start, self.buf.items.len);
        self.recountLines();
    }

    /// Duplicate the line under the caret below it; caret follows the copy.
    pub fn duplicateLine(self: *Editor) void {
        self.sel_anchor = null;
        const line = self.cursorLine();
        const r = self.lineRange(line);
        const body = self.buf.items[r.start..r.end];
        self.recordUndo(false, r.end + 1 + body.len);
        var piece: std.ArrayList(u8) = .empty;
        defer piece.deinit(self.gpa);
        piece.append(self.gpa, '\n') catch return;
        piece.appendSlice(self.gpa, body) catch return;
        self.buf.insertSlice(self.gpa, r.end, piece.items) catch return;
        self.cursor = r.end + 1 + body.len;
        self.recountLines();
    }

    /// Swap the current line with the one above (or below with `down = true`).
    pub fn moveLine(self: *Editor, down: bool) void {
        self.sel_anchor = null;
        const line = self.cursorLine();
        const here = self.lineRange(line);
        const other_line = if (down) line + 1 else if (line == 0) return else line - 1;
        const other = self.lineRange(other_line);
        if (down and here.end >= self.buf.items.len) return;
        const a = self.buf.items[here.start..here.end];
        const b = self.buf.items[other.start..other.end];
        const na = self.gpa.dupe(u8, a) catch return;
        defer self.gpa.free(na);
        const nb = self.gpa.dupe(u8, b) catch return;
        defer self.gpa.free(nb);
        self.recordUndo(false, if (down) other.end else other.start);
        const first = @min(here.start, other.start);
        const last = @max(here.end, other.end);
        const joined = if (down)
            std.mem.concat(self.gpa, u8, &.{ b, "\n", a }) catch return
        else
            std.mem.concat(self.gpa, u8, &.{ a, "\n", b }) catch return;
        defer self.gpa.free(joined);
        self.buf.replaceRange(self.gpa, first, last - first, joined) catch return;
        self.cursor = if (down) other.end + 1 + b.len else other.start + a.len;
        self.recountLines();
    }

    // ── selection ───────────────────────────────────────────

    pub const Range = struct { start: usize, end: usize };

    /// The selected range, or null when there is none. An anchor equal to the
    /// caret is an EMPTY selection and reads as none.
    pub fn selectionRange(self: *const Editor) ?Range {
        const a = self.sel_anchor orelse return null;
        if (a == self.cursor) return null;
        return .{ .start = @min(a, self.cursor), .end = @max(a, self.cursor) };
    }

    pub fn hasSelection(self: *const Editor) bool {
        return self.selectionRange() != null;
    }

    pub fn clearSelection(self: *Editor) void {
        self.sel_anchor = null;
    }

    /// The text the current selection covers ("" when there is none).
    pub fn selectedText(self: *const Editor) []const u8 {
        const r = self.selectionRange() orelse return "";
        return self.buf.items[r.start..r.end];
    }

    /// Double click: selects the word around `pos` (or the run of separators
    /// around it, so a double click on spaces is predictable). The anchor is
    /// the start, the caret the end.
    pub fn selectWordAt(self: *Editor, pos: usize) void {
        const len = self.buf.items.len;
        if (len == 0) return;
        var at = @min(pos, len);
        if (at == len) at = prevGraphemeStartIn(self.buf.items, at);
        const cls = isWordByte(self.buf.items[at]);
        var start = at;
        while (start > 0) {
            const prev = prevGraphemeStartIn(self.buf.items, start);
            if (isWordByte(self.buf.items[prev]) != cls) break;
            start = prev;
        }
        var end = nextGraphemeEndIn(self.buf.items, at);
        while (end < len and isWordByte(self.buf.items[end]) == cls) {
            end = nextGraphemeEndIn(self.buf.items, end);
        }
        self.sel_anchor = start;
        self.cursor = end;
    }

    /// Triple click: selects the logical line under `pos`.
    pub fn selectLineAt(self: *Editor, pos: usize) void {
        const at = @min(pos, self.buf.items.len);
        self.sel_anchor = lineStart(self.buf.items, at);
        self.cursor = lineEnd(self.buf.items, at);
    }

    fn wordLeftTarget(self: *const Editor) usize {
        var i = self.cursor;
        // Skip spaces backwards, then the word.
        while (i > 0 and isSpace(self.buf.items[i - 1])) i -= 1;
        while (i > 0 and !isSpace(self.buf.items[i - 1])) {
            i = prevGraphemeStartIn(self.buf.items, i);
            if (i == 0) break;
        }
        return i;
    }

    /// Start of the next word. Equivalent to pressing Ctrl+→ twice in a
    /// single-line editor: from inside a word it jumps to the start of the
    /// next one, it doesn't stop on the space in between.
    fn wordRightTarget(self: *const Editor) usize {
        const len = self.buf.items.len;
        var i = @min(self.cursor, len);
        // 1. skip the current word and its separators
        while (i < len and !isSpace(self.buf.items[i])) i = nextGraphemeEndIn(self.buf.items, i);
        // 2. then the separators up to the next word
        while (i < len and isSpace(self.buf.items[i])) i += 1;
        return i;
    }

    pub fn moveWordLeft(self: *Editor) void {
        self.moveTo(self.wordLeftTarget(), false);
    }

    pub fn moveWordLeftExtend(self: *Editor) void {
        self.moveTo(self.wordLeftTarget(), true);
    }

    pub fn moveWordRight(self: *Editor) void {
        self.moveTo(self.wordRightTarget(), false);
    }

    pub fn moveWordRightExtend(self: *Editor) void {
        self.moveTo(self.wordRightTarget(), true);
    }

    // ── deletion ─────────────────────────────────────────────
    //
    // With a selection, every deletion deletes THE SELECTION (one undo step)
    // and nothing else: that is what makes Shift+arrows a way to edit rather
    // than a way to look.

    pub fn deleteBefore(self: *Editor) void {
        if (self.selectionRange()) |r| {
            self.deleteRange(r.start, r.end) catch {};
            return;
        }
        if (self.cursor == 0) return;
        const start = self.prevGraphemeStart(self.cursor);
        self.recordUndo(self.cursor - start == 1, start);
        self.buf.replaceRange(self.gpa, start, self.cursor - start, &.{}) catch return;
        self.cursor = start;
        self.recountLines();
    }

    pub fn deleteAfter(self: *Editor) void {
        if (self.selectionRange()) |r| {
            self.deleteRange(r.start, r.end) catch {};
            return;
        }
        if (self.cursor >= self.buf.items.len) return;
        const end = self.nextGraphemeEnd(self.cursor);
        self.recordUndo(end - self.cursor == 1, self.cursor);
        self.buf.replaceRange(self.gpa, self.cursor, end - self.cursor, &.{}) catch return;
        self.recountLines();
    }

    pub fn deleteToEnd(self: *Editor) void {
        if (self.selectionRange()) |r| {
            self.deleteRange(r.start, r.end) catch {};
            return;
        }
        if (self.cursor >= self.buf.items.len) return;
        self.recordUndo(false, self.cursor);
        self.buf.shrinkRetainingCapacity(self.cursor);
        self.recountLines();
    }

    pub fn deleteToStart(self: *Editor) void {
        if (self.selectionRange()) |r| {
            self.deleteRange(r.start, r.end) catch {};
            return;
        }
        if (self.cursor == 0) return;
        self.recordUndo(false, 0);
        // The old version took `rest` AFTER shrinking the buffer to `cursor`,
        // so it was always empty; then `clearRetainingCapacity` memset the
        // whole buffer to undefined and the line became garbage bytes. Use the
        // same in-place shift as the other deletions.
        self.buf.replaceRange(self.gpa, 0, self.cursor, &.{}) catch return;
        self.cursor = 0;
        self.recountLines();
    }

    pub fn deleteWordBefore(self: *Editor) void {
        if (self.selectionRange()) |r| {
            self.deleteRange(r.start, r.end) catch {};
            return;
        }
        const start = self.wordLeftTarget();
        if (start == self.cursor) return;
        self.recordUndo(false, start);
        self.buf.replaceRange(self.gpa, start, self.cursor - start, &.{}) catch return;
        self.cursor = start;
        self.recountLines();
    }

    /// Ctrl+Delete / Alt+D: deletes up to the start of the next word (the
    /// trailing separators included, like every other editor).
    pub fn deleteWordAfter(self: *Editor) void {
        if (self.selectionRange()) |r| {
            self.deleteRange(r.start, r.end) catch {};
            return;
        }
        const end = self.wordRightTarget();
        if (end == self.cursor) return;
        self.recordUndo(false, self.cursor);
        self.buf.replaceRange(self.gpa, self.cursor, end - self.cursor, &.{}) catch return;
        self.recountLines();
    }

    // ── history ──────────────────────────────────────────────

    /// Saves the current prompt and clears the buffer (called on send).
    pub fn commit(self: *Editor) void {
        self.commitAs(self.buf.items);
    }

    /// Saves `sent` to history and clears the buffer. The composer uses it when
    /// what was SENT is not what the buffer shows: a large paste lives outside
    /// the buffer as a pill, and history must keep the expanded text, because a
    /// placeholder restored later has no body behind it.
    pub fn commitAs(self: *Editor, sent: []const u8) void {
        const t = std.mem.trim(u8, sent, " \t\r\n");
        if (t.len > 0) {
            const copy = self.gpa.dupe(u8, t) catch {
                self.clear();
                return;
            };
            // Don't store consecutive duplicates.
            if (self.history.items.len == 0 or
                !std.mem.eql(u8, self.history.items[self.history.items.len - 1], copy))
            {
                self.history.append(self.gpa, copy) catch {};
                if (self.history.items.len > max_history) {
                    const old = self.history.orderedRemove(0);
                    self.gpa.free(old);
                }
            } else {
                self.gpa.free(copy);
            }
        }
        self.trimHistory();
        self.clear();
    }

    /// Drops the oldest history entries until the byte cap holds. Cheap
    /// enough to run on every commit (the history is short) and from
    /// `/prune`.
    pub fn trimHistory(self: *Editor) void {
        var total: usize = 0;
        for (self.history.items) |h| total += h.len;
        while (self.history.items.len > 1 and total > max_history_bytes) {
            const old = self.history.orderedRemove(0);
            total -= old.len;
            self.gpa.free(old);
        }
    }

    /// ↑: previous prompt. Returns false if there is no more.
    pub fn historyPrev(self: *Editor) bool {
        if (self.history.items.len == 0) return false;
        // The first time, save what was in the buffer as the draft.
        if (self.hist_idx == -1) {
            self.draft.clearRetainingCapacity();
            self.draft.appendSlice(self.gpa, self.buf.items) catch {};
            self.hist_idx = @intCast(self.history.items.len);
        }
        if (self.hist_idx == 0) return false;
        self.hist_idx -= 1;
        self.setText(self.history.items[@intCast(self.hist_idx)]);
        return true;
    }

    /// ↓: next prompt (or back to the draft).
    pub fn historyNext(self: *Editor) bool {
        if (self.hist_idx < 0) return false;
        if (@as(usize, @intCast(self.hist_idx)) >= self.history.items.len) return false;
        self.hist_idx += 1;
        if (@as(usize, @intCast(self.hist_idx)) >= self.history.items.len) {
            // Past the end: go back to what was being typed.
            self.setText(self.draft.items);
            self.hist_idx = -1;
            return true;
        }
        self.setText(self.history.items[@intCast(self.hist_idx)]);
        return true;
    }

    fn setText(self: *Editor, s: []const u8) void {
        self.buf.clearRetainingCapacity();
        self.buf.appendSlice(self.gpa, s) catch {};
        self.cursor = self.buf.items.len;
        self.sel_anchor = null;
        self.recountLines();
    }

    // ── inline reverse search (Ctrl+/) ──────────────────────
    //
    // Fish-style: the query is typed separately from the text, the newest
    // matching prompt is PREVIEWED in the buffer, and Esc puts the draft back.
    // The full picker still exists (`/history`); this is the fast path that
    // does not take over the screen.

    pub fn searchActive(self: *const Editor) bool {
        return self.hist_search;
    }

    pub fn searchQuery(self: *const Editor) []const u8 {
        return self.hist_query.items;
    }

    /// True while the query matches nothing (the preview is the previous
    /// match, kept so backspacing back to a match has somewhere to land).
    pub fn searchFailed(self: *const Editor) bool {
        return self.hist_search and self.hist_search_failed;
    }

    /// Enters the search, saving the current draft. False when there is no
    /// history to search.
    pub fn searchStart(self: *Editor) bool {
        if (self.history.items.len == 0) return false;
        self.hist_search = true;
        self.hist_query.clearRetainingCapacity();
        self.hist_search_saved.clearRetainingCapacity();
        self.hist_search_saved.appendSlice(self.gpa, self.buf.items) catch {};
        self.hist_search_idx = -1;
        self.hist_search_failed = false;
        self.searchFindFrom(-1);
        return true;
    }

    /// Newest entry (at or before `from`) whose text contains the query.
    fn searchFindFrom(self: *Editor, from: isize) void {
        if (self.history.items.len == 0) {
            self.hist_search_failed = self.hist_query.items.len > 0;
            return;
        }
        var i: isize = if (from < 0) @as(isize, @intCast(self.history.items.len)) - 1 else from;
        while (i >= 0) : (i -= 1) {
            if (containsIgnoreCase(self.history.items[@intCast(i)], self.hist_query.items)) {
                self.hist_search_idx = i;
                self.hist_search_failed = false;
                self.setText(self.history.items[@intCast(i)]);
                return;
            }
        }
        self.hist_search_failed = self.hist_query.items.len > 0;
    }

    /// Appends to the query and restarts from the newest match.
    pub fn searchPush(self: *Editor, s: []const u8) void {
        if (!self.hist_search or s.len == 0) return;
        // A query longer than any prompt can match nothing; cap it so a paste
        // while searching cannot grow it without bound.
        if (self.hist_query.items.len + s.len > 256) return;
        self.hist_query.appendSlice(self.gpa, s) catch return;
        self.searchFindFrom(-1);
    }

    pub fn searchBackspace(self: *Editor) void {
        if (!self.hist_search or self.hist_query.items.len == 0) return;
        const start = prevGraphemeStartIn(self.hist_query.items, self.hist_query.items.len);
        self.hist_query.shrinkRetainingCapacity(start);
        self.searchFindFrom(-1);
    }

    /// Moves to the next OLDER match.
    pub fn searchCycle(self: *Editor) void {
        if (!self.hist_search or self.hist_search_idx <= 0) return;
        self.searchFindFrom(self.hist_search_idx - 1);
    }

    /// Keeps the previewed text and leaves the search.
    pub fn searchAccept(self: *Editor) void {
        if (!self.hist_search) return;
        self.hist_search = false;
        self.hist_query.clearRetainingCapacity();
        self.hist_search_saved.clearRetainingCapacity();
        self.hist_search_idx = -1;
        self.hist_search_failed = false;
        self.hist_idx = -1;
    }

    /// Puts the draft back and leaves the search.
    pub fn searchCancel(self: *Editor) void {
        if (!self.hist_search) return;
        const saved = self.hist_search_saved.items;
        self.setText(saved);
        self.hist_search = false;
        self.hist_query.clearRetainingCapacity();
        self.hist_search_saved.clearRetainingCapacity();
        self.hist_search_idx = -1;
        self.hist_search_failed = false;
        self.hist_idx = -1;
    }

    // ── in-draft search (Ctrl+F while writing) ──────────────
    //
    // Different from the history search: the text does not change, the CARET
    // moves to the match. The editor owns the query and the caret; the TUI
    // paints the matches (it is the one that knows the wrap, so it can
    // highlight a match that spans rows).

    pub fn draftSearchActive(self: *const Editor) bool {
        return self.draft_search;
    }

    pub fn draftSearchQuery(self: *const Editor) []const u8 {
        return self.draft_query.items;
    }

    pub fn draftSearchStart(self: *Editor) void {
        self.draft_search = true;
        self.draft_query.clearRetainingCapacity();
    }

    pub fn draftSearchCancel(self: *Editor) void {
        self.draft_search = false;
        self.draft_query.clearRetainingCapacity();
    }

    pub fn draftSearchPush(self: *Editor, s: []const u8) void {
        if (!self.draft_search or s.len == 0) return;
        if (self.draft_query.items.len + s.len > 128) return;
        self.draft_query.appendSlice(self.gpa, s) catch return;
        self.draftJump(0, true);
    }

    pub fn draftSearchBackspace(self: *Editor) void {
        if (!self.draft_search or self.draft_query.items.len == 0) return;
        self.draft_query.shrinkRetainingCapacity(prevGraphemeStartIn(self.draft_query.items, self.draft_query.items.len));
        self.draftJump(0, true);
    }

    pub fn draftSearchNext(self: *Editor) void {
        self.draftJump(self.cursor + 1, true);
    }

    pub fn draftSearchPrev(self: *Editor) void {
        self.draftJump(self.cursor, false);
    }

    fn draftJump(self: *Editor, from: usize, forward: bool) void {
        const q = self.draft_query.items;
        if (q.len == 0 or q.len > self.buf.items.len) return;
        const buf = self.buf.items;
        const hit = if (forward)
            findIgnoreCase(buf, q, from, buf.len) orelse findIgnoreCase(buf, q, 0, from)
        else
            findIgnoreCaseBack(buf, q, 0, from) orelse findIgnoreCaseBack(buf, q, from, buf.len);
        if (hit) |pos| self.cursor = pos;
    }

    // ── layout ───────────────────────────────────────────────

    fn recountLines(self: *Editor) void {
        var n: usize = 1;
        for (self.buf.items) |c| {
            if (c == '\n') n += 1;
        }
        self.visual_lines = n;
    }

    /// Number of visual rows the text occupies at `width` columns.
    ///
    /// A COUNT, computed with the same `RowIter` the painter walks, so the height
    /// of the box and the rows painted in it cannot disagree. That is not a
    /// detail: this used to be a second, independent wrap (`count('\n') + extra
    /// per wrap_w bytes`, wide chars guessed as `cp >= 0x1100`) while the draw
    /// split on `\n` and let `putText` clip at the terminal edge. The box grew to
    /// eight rows, the text stayed in one and ran off the right, and the tail was
    /// dropped silently.
    pub fn displayLines(self: *const Editor, width: u16, m: Measurer) usize {
        var it = RowIter.init(self.buf.items, width, m);
        var n: usize = 0;
        while (it.next() != null) n += 1;
        return @max(n, 1);
    }

    /// The `want` rows starting at row `first`, into `arena`.
    ///
    /// A window rather than "all the rows": a 256 KB paste at 40 columns is 6500
    /// rows, and the draw only has room for eight. Counting all of them and
    /// keeping eight would allocate the other 6492 for nothing, every frame.
    pub fn rowsInWindow(
        self: *const Editor,
        first: usize,
        want: usize,
        width: u16,
        m: Measurer,
        arena: std.mem.Allocator,
    ) []Row {
        var out: std.ArrayList(Row) = .empty;
        var it = RowIter.init(self.buf.items, width, m);
        var idx: usize = 0;
        while (it.next()) |row| {
            if (idx >= first and out.items.len < want) out.append(arena, row) catch break;
            idx += 1;
        }
        return out.items;
    }

    /// Where the cursor is, in VISUAL terms: the row it is on and the column
    /// inside it.
    ///
    /// `cursorLine` could not do this: it counted `\n` and returned a LOGICAL
    /// line, which `drawInput` then used as a ROW index. On a wrapped line that
    /// put the caret on the first row of the box with a column of
    /// `2 + width_of_everything_before_the_cursor`, i.e. outside the terminal.
    pub fn cursorRowCol(self: *const Editor, width: u16, m: Measurer) CursorPos {
        var it = RowIter.init(self.buf.items, width, m);
        var idx: usize = 0;
        var boundary: ?CursorPos = null;
        while (it.next()) |row| {
            const end = row.offset + row.bytes.len;
            if (self.cursor < end) {
                var col: u16 = 0;
                var i = row.offset;
                while (i < self.cursor) {
                    const st = m.s(self.buf.items, i);
                    col += st.cols;
                    i = st.end;
                }
                return .{ .row = idx, .col = col };
            }
            if (self.cursor == end) {
                // Exactly on a wrap point. The cursor goes at the END of this row
                // rather than at column 0 of the next one: the next row may not
                // exist at all (the text ends here), and a caret off the box is
                // worse than one column of slack.
                var col: u16 = 0;
                var i = row.offset;
                while (i < end) {
                    const st = m.s(self.buf.items, i);
                    col += st.cols;
                    i = st.end;
                }
                boundary = .{ .row = idx, .col = col };
            }
            idx += 1;
        }
        return boundary orelse .{ .row = idx, .col = 0 };
    }

    /// Logical line (0-based) of the cursor, for the editor's own logic.
    pub fn cursorLine(self: *const Editor) usize {
        var line: usize = 0;
        var i: usize = 0;
        while (i < self.cursor) : (i += 1) {
            if (self.buf.items[i] == '\n') line += 1;
        }
        return line;
    }
};

/// Where the cursor is, in visual terms.
pub const CursorPos = struct { row: usize, col: u16 };

/// One visual row: a slice of the text and the byte offset it starts at.
///
/// The offset is what makes the cursor work: mapping a byte offset to a row needs
/// to know where each row began, and a `[]const []const u8` of pieces cannot say
/// it without walking the text again.
pub const Row = struct {
    bytes: []const u8,
    offset: usize,
};

/// How to measure one grapheme, provided by the caller.
///
/// The Editor deliberately knows neither of the two things this needs: what a
/// grapheme is (that is `vaxis.unicode`) and how wide the user's terminal says
/// one is (`ctx.stringWidth`, which depends on what vaxis negotiated at startup).
/// Guessing either one is how the wrap and the paint drift apart.
pub const Step = struct {
    /// Columns the grapheme advances the cursor.
    cols: u16,
    /// Byte offset just past it.
    end: usize,
};

pub const StepFn = *const fn (ctx: *const anyopaque, text: []const u8, i: usize) Step;

pub const Measurer = struct {
    ctx: *const anyopaque = undefined,
    step: StepFn,

    pub fn s(self: Measurer, text: []const u8, i: usize) Step {
        // Fast path: printable ASCII is one byte and one column in every
        // terminal. The wrap walks the whole draft on every frame, so the
        // common case (an English prompt) must not pay for grapheme
        // segmentation and a width lookup per character.
        if (i < text.len and text[i] >= 0x20 and text[i] < 0x7f) return .{ .cols = 1, .end = i + 1 };
        const st = self.step(self.ctx, text, i);
        return .{ .cols = @max(1, st.cols), .end = if (st.end > i) st.end else i + 1 };
    }
};

/// Walks the text as the input box paints it: hard `\n` first, then a word wrap
/// at `width` columns.
///
/// WORD wrap, not the greedy per-grapheme break the history uses. In the history a
/// break inside a word is a minor blemish; in the input box it means the user
/// cannot see what they typed, and the box is three rows tall showing one. A token
/// longer than the row (a path, a URL, a long identifier) still breaks hard: there
/// is nowhere else to put it.
pub const RowIter = struct {
    text: []const u8,
    width: u16,
    m: Measurer,
    pos: usize = 0,
    done: bool = false,

    pub fn init(text: []const u8, width: u16, m: Measurer) RowIter {
        return .{ .text = text, .width = @max(width, 1), .m = m };
    }

    pub fn next(self: *RowIter) ?Row {
        if (self.done) return null;
        if (self.pos >= self.text.len) {
            // The text always ends in a row, even an empty one: an empty editor
            // is one row, and the cursor needs somewhere to be.
            self.done = true;
            return .{ .bytes = self.text[self.pos..], .offset = self.pos };
        }
        if (self.text[self.pos] == '\n') {
            const off = self.pos;
            self.pos += 1;
            return .{ .bytes = self.text[off..off], .offset = off };
        }

        const start = self.pos;
        var col: u16 = 0;
        // Byte offset (relative to `start`) of the run of spaces where this row
        // MAY be broken, or null when the row has no break opportunity yet.
        var brk: ?usize = null;
        var i = start;
        while (i < self.text.len) {
            if (self.text[i] == '\n') break;
            const st = self.m.s(self.text, i);
            if (col + st.cols > self.width and col > 0) {
                if (brk != null and brk.? > 0) {
                    const b = brk.?;
                    // Word break: the row ends before the space run and the next
                    // row starts at the first non-space.
                    const row_end = start + b;
                    var j = row_end;
                    while (j < self.text.len and self.text[j] == ' ') j += 1;
                    self.pos = j;
                    if (self.pos >= self.text.len) self.done = true;
                    return .{ .bytes = self.text[start..row_end], .offset = start };
                }
                // No word boundary in this row (a long path, a URL): break it
                // hard, which is the only way it fits at all.
                self.pos = st.end;
                if (self.pos >= self.text.len) self.done = true;
                return .{ .bytes = self.text[start..st.end], .offset = start };
            }
            // The LAST run of spaces is where this row may break. It is not
            // cleared when the word after it arrives: the word might not fit
            // either, and clearing it turned every wrap into a hard break in the
            // middle of a word ("hola mundo cr" / "uel").
            if (self.text[i] == ' ') brk = i - start;
            col += st.cols;
            i = st.end;
        }
        // The newline belongs to the row that just ended: consuming it here is
        // what keeps `"uno\ndos"` at two rows instead of three (the `\n` was
        // otherwise seen again at the start of the next call and emitted as an
        // empty row of its own).
        self.pos = if (i < self.text.len and self.text[i] == '\n') i + 1 else i;
        // A row that reached the end IS the last row: without this the iterator
        // emitted one more empty row after it, so every non-empty text was one
        // row taller than it is painted.
        if (self.pos >= self.text.len) self.done = true;
        return .{ .bytes = self.text[start..i], .offset = start };
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// A byte that belongs to a word for double-click selection: letters, digits,
/// `_` and any non-ASCII byte (a multibyte grapheme's leader).
fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// End of the grapheme starting at `from` (UTF-8 leader).
fn nextGraphemeEndIn(s: []const u8, from: usize) usize {
    if (from >= s.len) return s.len;
    var i = from + 1;
    while (i < s.len and isContinuation(s[i])) i += 1;
    return i;
}

/// Start of the grapheme ending at `from` (UTF-8, no combining-mark tables:
/// the same walk the cursor uses).
fn prevGraphemeStartIn(s: []const u8, from: usize) usize {
    if (from == 0) return 0;
    var i = @min(from, s.len) - 1;
    while (i > 0 and isContinuation(s[i])) i -= 1;
    return i;
}

/// First index in [lo, hi) where `needle` starts (case-insensitive).
fn findIgnoreCase(text: []const u8, needle: []const u8, lo: usize, hi: usize) ?usize {
    if (needle.len == 0 or needle.len > text.len) return null;
    const max_start = text.len - needle.len;
    var i = lo;
    const end = @min(hi, max_start + 1);
    while (i < end) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(text[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Last index in [lo, hi) where `needle` starts (case-insensitive).
fn findIgnoreCaseBack(text: []const u8, needle: []const u8, lo: usize, hi: usize) ?usize {
    if (needle.len == 0 or needle.len > text.len) return null;
    const max_start = text.len - needle.len;
    var i = @min(hi, max_start + 1);
    while (i > lo) {
        i -= 1;
        if (std.ascii.eqlIgnoreCase(text[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Case-insensitive substring, ASCII-wise (std.ascii.indexOfIgnoreCase is
/// gone in 0.17). Multibyte bytes compare as themselves.
fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Is it a UTF-8 continuation byte (10xxxxxx)?
fn isContinuation(c: u8) bool {
    return (c & 0xC0) == 0x80;
}

fn lineStart(s: []const u8, from: usize) usize {
    var i = from;
    while (i > 0 and s[i - 1] != '\n') i -= 1;
    return i;
}

fn lineEnd(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and s[i] != '\n') i += 1;
    return i;
}

// ── tests ─────────────────────────────────────────────────────

test "insert and cursor" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    try e.insert("hola");
    try std.testing.expectEqualStrings("hola", e.text());
    try std.testing.expectEqual(@as(usize, 4), e.cursor);

    e.moveLeft();
    try std.testing.expectEqual(@as(usize, 3), e.cursor);
    try e.insertChar('!');
    try std.testing.expectEqualStrings("hol!a", e.text());
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
}

test "insert does not split multibyte graphemes when deleting" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    // "añb" = 4 bytes: a(1) + ñ(2) + b(1)
    try e.insert("a\u{00f1}b");
    try std.testing.expectEqual(@as(usize, 4), e.cursor);

    // The cursor is after the 'b' (1 byte), so that is what gets deleted.
    e.deleteBefore();
    try std.testing.expectEqualStrings("a\u{00f1}", e.text());
    try std.testing.expectEqual(@as(usize, 3), e.cursor);

    // Now the ñ: both bytes at once, never a lone byte.
    e.deleteBefore();
    try std.testing.expectEqualStrings("a", e.text());
    try std.testing.expectEqual(@as(usize, 1), e.cursor);

    // And back again, by inserting in the middle.
    e.deleteAfter();
    try std.testing.expectEqualStrings("a", e.text());
}

test "insert beyond max_bytes is rejected and the buffer is untouched" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    // Filling exactly up to the cap is fine.
    var buf: [1024]u8 = undefined;
    @memset(&buf, 'a');
    var filled: usize = 0;
    while (filled < max_bytes) : (filled += buf.len) {
        const chunk = buf[0..@min(buf.len, max_bytes - filled)];
        try e.insert(chunk);
    }
    try std.testing.expectEqual(@as(usize, max_bytes), e.text().len);
    try std.testing.expectEqual(@as(usize, max_bytes), e.cursor);

    // One byte past the cap: the edit is rejected, nothing changes.
    if (e.insert("x")) |_| {
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.InputTooLong, err);
    }
    try std.testing.expectEqual(@as(usize, max_bytes), e.text().len);
    try std.testing.expectEqual(@as(usize, max_bytes), e.cursor);
}

test "insert beyond max_bytes never splits a UTF-8 grapheme" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    // Leave exactly one byte of room, then try a 2-byte grapheme (ñ = 0xc3 0xb1).
    var buf: [1024]u8 = undefined;
    @memset(&buf, 'a');
    var filled: usize = 0;
    const target = max_bytes - 1;
    while (filled < target) : (filled += buf.len) {
        const chunk = buf[0..@min(buf.len, target - filled)];
        try e.insert(chunk);
    }
    try std.testing.expectEqual(@as(usize, target), e.text().len);

    if (e.insert("ñ")) |_| {
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.InputTooLong, err);
    }
    // Buffer unchanged: all 'a', valid UTF-8, no dangling continuation byte.
    try std.testing.expectEqual(@as(usize, target), e.text().len);
    for (e.text()) |c| try std.testing.expect(c == 'a');
    try std.testing.expect(e.text()[e.text().len - 1] != 0x80);

    // A single byte still fits exactly at the cap.
    try e.insertChar('b');
    try std.testing.expectEqual(@as(usize, max_bytes), e.text().len);
}

test "insert in the middle beyond max_bytes is rejected and untouched" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    var buf: [1024]u8 = undefined;
    @memset(&buf, 'a');
    var filled: usize = 0;
    const target = max_bytes - 1;
    while (filled < target) : (filled += buf.len) {
        const chunk = buf[0..@min(buf.len, target - filled)];
        try e.insert(chunk);
    }
    e.moveToStart();

    if (e.insert("xx")) |_| {
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.InputTooLong, err);
    }
    try std.testing.expectEqual(@as(usize, target), e.text().len);
    try std.testing.expectEqual(@as(usize, 0), e.cursor);
}

test "word movement" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    // "alpha beta gamma": g=11, b=6, len=16
    try e.insert("alpha beta gamma");
    e.moveToEnd();

    e.moveWordLeft();
    try std.testing.expectEqual(@as(usize, 11), e.cursor); // start of "gamma"
    e.moveWordLeft();
    try std.testing.expectEqual(@as(usize, 6), e.cursor); // start of "beta"

    e.moveWordRight();
    try std.testing.expectEqual(@as(usize, 11), e.cursor);
    e.moveWordRight();
    try std.testing.expectEqual(@as(usize, 16), e.cursor); // end

    // From the start, one word-jump forward lands on the start of "beta".
    e.moveToStart();
    e.moveWordRight();
    try std.testing.expectEqual(@as(usize, 6), e.cursor);
    // And from there, on "gamma".
    e.moveWordRight();
    try std.testing.expectEqual(@as(usize, 11), e.cursor);
}

test "deleteWordAfter: deletes the rest of the word and its separators" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    try e.load("alpha beta gamma");
    e.setCursor(0);
    e.deleteWordAfter();
    try std.testing.expectEqualStrings("beta gamma", e.text());
    try std.testing.expectEqual(@as(usize, 0), e.cursor);

    // From the start of a word: the word goes, the space before it stays.
    e.setCursor(5); // "gamma"
    e.deleteWordAfter();
    try std.testing.expectEqualStrings("beta ", e.text());

    // At the end it is a no-op (and records no undo step).
    e.moveToEnd();
    const depth = e.undoDepth();
    e.deleteWordAfter();
    try std.testing.expectEqual(depth, e.undoDepth());
}

test "whole-line operations: delete, duplicate and move" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.load("one\ntwo\nthree");

    e.setCursor(5); // inside "two"
    e.deleteLine();
    try std.testing.expectEqualStrings("one\nthree", e.text());

    e.setCursor(0);
    e.duplicateLine();
    try std.testing.expectEqualStrings("one\none\nthree", e.text());
    try std.testing.expectEqual(@as(usize, 7), e.cursor);

    e.setCursor(0);
    e.moveLine(true);
    try std.testing.expectEqualStrings("one\none\nthree", e.text());

    try e.load("a\nb\nc");
    e.setCursor(2); // end of "b"
    e.moveLine(false);
    try std.testing.expectEqualStrings("b\na\nc", e.text());

    try e.load("a\nb\nc");
    e.setCursor(2);
    e.moveLine(true);
    try std.testing.expectEqualStrings("a\nc\nb", e.text());
}

test "home/end per line with multiline content" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    try e.insert("uno\ndos\ntres");
    e.moveToEnd();
    try std.testing.expectEqual(@as(usize, 12), e.cursor);

    e.moveHome();
    try std.testing.expectEqual(@as(usize, 8), e.cursor); // "tres"
    e.moveEnd();
    try std.testing.expectEqual(@as(usize, 12), e.cursor);
}

test "multiline: cursorLine and visual_lines" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    try e.insert("uno\ndos");
    try std.testing.expectEqual(@as(usize, 2), e.visual_lines);
    try std.testing.expectEqual(@as(usize, 1), e.cursorLine());

    e.moveToEnd();
    try std.testing.expectEqual(@as(usize, 1), e.cursorLine());
}

test "moveUp/moveDown keep column across logical lines" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    try e.insert("abcd\nef\nghijk");
    e.moveToEnd(); // at end of "ghijk", col 5
    e.moveUp();
    try std.testing.expectEqual(@as(usize, 7), e.cursor); // end of "ef" (clamped)
    e.moveUp();
    try std.testing.expectEqual(@as(usize, 2), e.cursor); // "ab|cd"
    e.moveDown();
    try std.testing.expectEqual(@as(usize, 7), e.cursor);
    e.moveDown();
    try std.testing.expectEqual(@as(usize, 10), e.cursor); // "gh|ijk"
}

test "deleteToStart and deleteToEnd" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    try e.insert("hello world");
    e.moveToEnd();
    e.deleteToStart();
    try std.testing.expectEqualStrings("", e.text());
    try std.testing.expectEqual(@as(usize, 0), e.cursor);

    try e.insert("abc");
    e.moveToStart();
    e.deleteToEnd();
    try std.testing.expectEqualStrings("", e.text());
}

test "history: up/down with a draft" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    try e.insert("primero");
    e.commit();
    try e.insert("segundo");
    e.commit();
    try e.insert("tercero");
    e.commit();

    // The buffer is empty after commit.
    try std.testing.expect(e.isEmpty());

    try std.testing.expect(e.historyPrev());
    try std.testing.expectEqualStrings("tercero", e.text());
    try std.testing.expect(e.historyPrev());
    try std.testing.expectEqualStrings("segundo", e.text());
    try std.testing.expect(e.historyPrev());
    try std.testing.expectEqualStrings("primero", e.text());
    // No more further back.
    try std.testing.expect(!e.historyPrev());

    // Going down advances again and ends on the draft (empty).
    try std.testing.expect(e.historyNext());
    try std.testing.expectEqualStrings("segundo", e.text());
    try std.testing.expect(e.historyNext());
    try std.testing.expectEqualStrings("tercero", e.text());
    try std.testing.expect(e.historyNext());
    try std.testing.expect(e.isEmpty());
}

test "history keeps the draft when it is not sent" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    try e.insert("guardado");
    e.commit();

    try e.insert("borrador a medias");
    try std.testing.expect(e.historyPrev());
    try std.testing.expectEqualStrings("guardado", e.text());
    // Going all the way down returns to the draft, not to empty.
    try std.testing.expect(e.historyNext());
    try std.testing.expectEqualStrings("borrador a medias", e.text());
}

test "history does not duplicate a consecutive prompt" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    try e.insert("igual");
    e.commit();
    try e.insert("igual");
    e.commit();

    try std.testing.expectEqual(@as(usize, 1), e.history.items.len);
}

test "Measurer: printable ASCII never calls the step function" {
    // The fast path is what keeps a long ASCII draft cheap to wrap every
    // frame. If it is removed, this measurer panics instead of silently
    // measuring: the test fails where the optimization used to be.
    const boom = struct {
        fn f(_: *const anyopaque, _: []const u8, _: usize) Step {
            @panic("the step function was called for printable ASCII");
        }
    }.f;
    const m = Measurer{ .step = boom };
    const st = m.s("hello", 2);
    try std.testing.expectEqual(@as(u16, 1), st.cols);
    try std.testing.expectEqual(@as(usize, 3), st.end);
}

test "displayLines counts the wrap" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();

    const m = testMeasurer();
    try e.insert("1234567890"); // 10 chars, no spaces: a hard wrap
    try std.testing.expectEqual(@as(usize, 1), e.displayLines(20, m));
    try std.testing.expectEqual(@as(usize, 2), e.displayLines(5, m));

    try e.insert("\nxy");
    try std.testing.expectEqual(@as(usize, 2), e.displayLines(20, m));
}

// ── tests ─────────────────────────────────────────────────────

/// 1 column per codepoint, codepoint per codepoint: good enough for the tests
/// and it keeps this file free of `vaxis` (the real measurer lives in `tui.zig`,
/// because only the terminal layer knows how wide a grapheme is HERE).
fn testStep(ctx: *const anyopaque, text: []const u8, i: usize) Step {
    _ = ctx;
    var it = std.unicode.Utf8Iterator{ .bytes = text, .i = i };
    const cp = it.nextCodepoint() orelse return .{ .cols = 1, .end = text.len };
    const wide: bool = cp >= 0x1100;
    const cols: u16 = if (wide) @as(u16, 2) else 1;
    // `it.i` is the offset just past the codepoint: the iterator already knows
    // the length, so there is no need to ask `utf8ByteSequenceLength` (which
    // takes the first BYTE, not the codepoint).
    return .{ .cols = cols, .end = it.i };
}

fn testMeasurer() Measurer {
    return .{ .step = testStep };
}

fn rows(text: []const u8, width: u16, arena: std.mem.Allocator) []Row {
    var out: std.ArrayList(Row) = .empty;
    var it = RowIter.init(text, width, testMeasurer());
    while (it.next()) |r| out.append(arena, r) catch {};
    return out.items;
}

test "RowIter: a short line is one row and an empty text is one empty row" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();
    const r = rows("hola", 20, gpa);
    try std.testing.expectEqual(@as(usize, 1), r.len);
    try std.testing.expectEqualStrings("hola", r[0].bytes);
    const e = rows("", 20, gpa);
    try std.testing.expectEqual(@as(usize, 1), e.len);
    try std.testing.expectEqualStrings("", e[0].bytes);
}

test "RowIter: a hard break is its own row, and an empty line survives" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();
    const r = rows("uno\ndos", 20, gpa);
    try std.testing.expectEqual(@as(usize, 2), r.len);
    try std.testing.expectEqualStrings("uno", r[0].bytes);
    try std.testing.expectEqualStrings("dos", r[1].bytes);

    // The empty line in the middle is a ROW: dropping it would glue the text
    // above to the text below, which is the paragraph separator the user typed.
    const b = rows("uno\n\ndos", 20, gpa);
    try std.testing.expectEqual(@as(usize, 3), b.len);
    try std.testing.expectEqualStrings("", b[1].bytes);
}

test "RowIter: it wraps at a WORD, not inside one" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();
    const r = rows("hola mundo cruel", 12, gpa);
    try std.testing.expectEqual(@as(usize, 2), r.len);
    try std.testing.expectEqualStrings("hola mundo", r[0].bytes);
    try std.testing.expectEqualStrings("cruel", r[1].bytes);
    // No row starts with a space: the break eats the run.
    for (r) |row| try std.testing.expect(row.bytes.len == 0 or row.bytes[0] != ' ');
}

test "RowIter: a token longer than the row breaks hard (a path has to fit)" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();
    const r = rows("src/tui.zig", 6, gpa);
    try std.testing.expect(r.len >= 2);
    // No character is lost or duplicated: this is the invariant that matters,
    // because the old code dropped everything past the right border.
    var joined: [64]u8 = undefined;
    var n: usize = 0;
    for (r) |row| {
        if (n + row.bytes.len > joined.len) break;
        @memcpy(joined[n .. n + row.bytes.len], row.bytes);
        n += row.bytes.len;
    }
    try std.testing.expectEqualStrings("src/tui.zig", joined[0..n]);
}

test "cursorRowCol: on a wrapped line the cursor is on the row it is really on" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    const m = testMeasurer();
    try e.insert("hola mundo cruel");
    e.cursor = e.buf.items.len;

    const cc = e.cursorRowCol(12, m);
    try std.testing.expectEqual(@as(usize, 1), cc.row);
    try std.testing.expectEqual(@as(u16, 5), cc.col); // "cruel"

    // And with the text NOT wrapped it is row 0 with the whole width.
    const one = e.cursorRowCol(80, m);
    try std.testing.expectEqual(@as(usize, 0), one.row);
    try std.testing.expectEqual(@as(u16, 16), one.col);
}

test "rowsInWindow returns the LAST rows when there are more than fit" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    const m = testMeasurer();
    try e.insert("aaa bbb ccc ddd eee");
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const total = e.displayLines(4, m);
    try std.testing.expect(total > 3);
    const w = e.rowsInWindow(total - 2, 2, 4, m, a.allocator());
    try std.testing.expectEqual(@as(usize, 2), w.len);
    // The window is the tail, which is where the cursor is.
    try std.testing.expectEqualStrings(w[w.len - 1].bytes, w[1].bytes);
}

test "load replaces the buffer and starts with no undo history" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("old draft");
    try e.load("line one\nline two");
    try std.testing.expectEqualStrings("line one\nline two", e.text());
    try std.testing.expectEqual(@as(usize, 0), e.cursor);
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), e.redo_stack.items.len);
}

test "undo/redo: a range replacement is one step (autocomplete case)" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("see @src/a.z");
    const before = e.undo_stack.items.len;
    try e.replaceRange(4, e.text().len, "@src/ab.zig ", 16);
    try std.testing.expectEqual(before + 1, e.undo_stack.items.len);
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("see @src/a.z", e.text());
    try std.testing.expect(e.redo());
    try std.testing.expectEqualStrings("see @src/ab.zig ", e.text());
}

test "undo/redo: a typed word is one step and the cursor returns with the text" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    for ("hello") |c| try e.insertChar(c);
    // Consecutive single-grapheme inserts coalesce into one group.
    try std.testing.expectEqual(@as(usize, 1), e.undo_stack.items.len);

    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("", e.text());
    try std.testing.expectEqual(@as(usize, 0), e.cursor);

    try std.testing.expect(e.redo());
    try std.testing.expectEqualStrings("hello", e.text());
    try std.testing.expectEqual(@as(usize, 5), e.cursor);
}

test "undo/redo: every deletion path leaves a snapshot, and a new edit clears redo" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("one two three");
    const baseline = e.undo_stack.items.len;

    e.setCursor(3);
    e.deleteBefore(); // "otwo three"
    try std.testing.expectEqual(baseline + 1, e.undo_stack.items.len);
    // Backspace followed by Delete at the SAME cursor is one contiguous run,
    // so it shares the snapshot: one undo restores both characters.
    e.deleteAfter();
    try std.testing.expectEqual(baseline + 1, e.undo_stack.items.len);
    e.deleteToEnd(); // multi-char: always its own step
    try std.testing.expectEqual(baseline + 2, e.undo_stack.items.len);
    e.setCursor(0);
    e.deleteWordBefore(); // no-op at 0: no snapshot
    try std.testing.expectEqual(baseline + 2, e.undo_stack.items.len);

    while (e.undo()) {}
    try std.testing.expectEqualStrings("", e.text());
    // A NEW edit after an undo invalidates the redo branch.
    try e.insert("fresh");
    try std.testing.expect(!e.redo());
}

test "undo/redo: a multiline paste is one snapshot and survives a grapheme boundary" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("before ");
    const before = e.undo_stack.items.len;
    try e.insert("line one\nline two\n");
    try std.testing.expectEqual(before + 1, e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 3), e.visual_lines);

    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("before ", e.text());
    try std.testing.expectEqual(@as(usize, 1), e.visual_lines);

    // A cursor move breaks a typing run: the next character is a NEW step.
    try e.insertChar('x');
    e.moveLeft();
    try e.insertChar('y');
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("before x", e.text());
}

test "undo/redo: the bounded ring evicts the oldest snapshot without leaking" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var i: usize = 0;
    while (i < max_undo + 5) : (i += 1) {
        try e.insert("ab "); // multi-byte: never grouped
    }
    try std.testing.expectEqual(@as(usize, max_undo), e.undo_stack.items.len);
    var n: usize = 0;
    while (e.undo()) : (n += 1) {}
    try std.testing.expectEqual(@as(usize, max_undo), n);
    // The 5 oldest snapshots were evicted, so those 5 inserts are permanent.
    try std.testing.expectEqual(@as(usize, 5 * 3), e.text().len);
}

test "commitAs stores the sent text, not the pill in the buffer" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("[Pasted #1 · 40 lines]");
    e.commitAs("real body\nline two");
    try std.testing.expect(e.isEmpty());
    try std.testing.expectEqual(@as(usize, 1), e.history.items.len);
    try std.testing.expectEqualStrings("real body\nline two", e.history.items[0]);
}

test "history search: filters, cycles older, and Esc restores the draft" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("fix the parser");
    e.commit();
    try e.insert("fix the tests");
    e.commit();
    try e.insert("write docs");
    e.commit();

    try e.insert("my draft");
    try std.testing.expect(e.searchStart());
    // Empty query matches the newest entry.
    try std.testing.expectEqualStrings("write docs", e.text());
    e.searchPush("fix");
    try std.testing.expectEqualStrings("fix the tests", e.text());
    e.searchCycle();
    try std.testing.expectEqualStrings("fix the parser", e.text());
    e.searchCycle(); // nothing older: stays
    try std.testing.expectEqualStrings("fix the parser", e.text());

    e.searchCancel();
    try std.testing.expectEqualStrings("my draft", e.text());
    try std.testing.expect(!e.searchActive());

    // Accept keeps the preview and leaves the search.
    try std.testing.expect(e.searchStart());
    e.searchPush("docs");
    e.searchAccept();
    try std.testing.expectEqualStrings("write docs", e.text());
    try std.testing.expect(!e.searchActive());
}

test "history search: an unmatched query is failed, and matching again clears it" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("fix the parser");
    e.commit();
    try std.testing.expect(e.searchStart());
    try std.testing.expect(!e.searchFailed());
    e.searchPush("zzz");
    try std.testing.expect(e.searchFailed());
    // The preview keeps the last match while failed: backspacing back to a
    // matching query recovers it.
    try std.testing.expectEqualStrings("fix the parser", e.text());
    e.searchBackspace();
    e.searchBackspace();
    e.searchBackspace();
    try std.testing.expect(!e.searchFailed());
    e.searchCancel();
    try std.testing.expect(!e.searchFailed());
}

test "history search: backspace pops a whole grapheme of the query" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("café");
    e.commit();
    try std.testing.expect(e.searchStart());
    e.searchPush("caf\u{00e9}");
    try std.testing.expectEqualStrings("café", e.text());
    e.searchBackspace(); // removes é (2 bytes), never one of them
    try std.testing.expectEqualStrings("caf", e.searchQuery());
    e.searchBackspace();
    e.searchBackspace();
    e.searchBackspace();
    try std.testing.expectEqual(@as(usize, 0), e.searchQuery().len);
}

test "draft search: next/prev wrap and the caret lands on the match" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("one two one TWO");
    e.draftSearchStart();
    e.draftSearchPush("two");
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    e.draftSearchNext();
    try std.testing.expectEqual(@as(usize, 12), e.cursor);
    e.draftSearchNext(); // wraps to the first
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    e.draftSearchPrev(); // wraps backwards to the last
    try std.testing.expectEqual(@as(usize, 12), e.cursor);
    e.draftSearchBackspace();
    try std.testing.expectEqualStrings("tw", e.draftSearchQuery());
    e.draftSearchCancel();
    try std.testing.expect(!e.draftSearchActive());
}

test "fuzz: random edits keep the text valid UTF-8 and the cursor on a boundary" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    const pool = [_][]const u8{ "a", "ñ", "é", "中", "🙂", "e\u{301}", "\n", " ", "→" };
    var step: usize = 0;
    while (step < 500) : (step += 1) {
        switch (rnd.uintLessThan(u8, 8)) {
            0, 1, 2 => e.insert(pool[rnd.uintLessThan(usize, pool.len)]) catch {},
            3 => e.deleteBefore(),
            4 => e.deleteAfter(),
            5 => e.moveLeft(),
            6 => if (rnd.boolean()) e.moveRight() else e.moveWordLeft(),
            7 => if (rnd.boolean()) {
                _ = e.undo();
            } else {
                _ = e.redo();
            },
            else => {},
        }
        // Invariants: the buffer is always UTF-8 and the caret never sits
        // inside a multibyte sequence (that is the byte-splitting bug class).
        try std.testing.expect(std.unicode.utf8ValidateSlice(e.text()));
        try std.testing.expect(e.cursor <= e.text().len);
        if (e.cursor > 0 and e.cursor < e.text().len) {
            try std.testing.expect((e.text()[e.cursor] & 0xC0) != 0x80);
        }
    }
}

test "page movement walks logical lines and keeps the column" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("l0\nl1\nl2\nl3\nl4");
    e.moveToEnd();
    try std.testing.expectEqual(@as(usize, 4), e.cursorLine());
    e.movePageUp(2);
    try std.testing.expectEqual(@as(usize, 2), e.cursorLine());
    e.movePageDown(2);
    try std.testing.expectEqual(@as(usize, 4), e.cursorLine());
    // More lines than exist: stops at the first, never underflows.
    e.movePageUp(100);
    try std.testing.expectEqual(@as(usize, 0), e.cursorLine());
}

test "selection: shift moves anchor a range and a plain move clears it" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("hello world");
    e.moveToStart();
    e.moveRightExtend();
    e.moveRightExtend();
    try std.testing.expect(e.hasSelection());
    try std.testing.expectEqualStrings("he", e.selectedText());
    // A plain move drops it.
    e.moveLeft();
    try std.testing.expect(!e.hasSelection());
    try std.testing.expectEqual(@as(usize, 1), e.cursor);
}

test "selection: typing replaces it in one undo step" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("hello world");
    e.moveToStart();
    for (0..5) |_| e.moveRightExtend();
    try std.testing.expectEqualStrings("hello", e.selectedText());
    try e.insert("bye");
    try std.testing.expectEqualStrings("bye world", e.text());
    try std.testing.expect(!e.hasSelection());
    // ONE undo brings the whole replaced word back.
    try std.testing.expect(e.undo());
    try std.testing.expectEqualStrings("hello world", e.text());
    try std.testing.expect(e.redo());
    try std.testing.expectEqualStrings("bye world", e.text());
}

test "selection: backspace deletes the range, not one grapheme" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("abcdef");
    for (0..4) |_| e.moveLeft();
    e.moveRightExtend();
    e.moveRightExtend();
    try std.testing.expectEqualStrings("cd", e.selectedText());
    e.deleteBefore();
    try std.testing.expectEqualStrings("abef", e.text());
    try std.testing.expect(!e.hasSelection());
    try std.testing.expectEqual(@as(usize, 2), e.cursor);
}

test "selection: shift up/down keeps the anchor and clamps at the edges" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("abc\ndef");
    e.moveToStart();
    e.moveDownExtend();
    try std.testing.expectEqualStrings("abc\n", e.selectedText());
    // Already on the last line: the caret does not move, the anchor stays.
    e.moveDownExtend();
    try std.testing.expectEqualStrings("abc\n", e.selectedText());
    // Back to the anchor: an empty selection reads as none.
    e.moveUpExtend();
    try std.testing.expect(!e.hasSelection());
}

test "selection: word extension and extend-to-ends" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("alpha beta");
    e.moveToStart();
    e.moveWordRightExtend();
    try std.testing.expectEqualStrings("alpha ", e.selectedText());
    e.moveToEndExtend();
    try std.testing.expectEqualStrings("alpha beta", e.selectedText());
    // Going back to the anchor collapses the selection: it reads as none.
    e.moveToStartExtend();
    try std.testing.expect(!e.hasSelection());
    try std.testing.expectEqual(@as(usize, 0), e.cursor);
    // And extending the other way orders the range by position, not by anchor.
    e.moveToEndExtend();
    try std.testing.expectEqual(@as(usize, 0), e.selectionRange().?.start);
    try std.testing.expectEqual(@as(usize, 10), e.selectionRange().?.end);
}

test "selection: double click selects a word, triple click a line" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.insert("hello world\nsecond");
    e.selectWordAt(7); // inside "world"
    try std.testing.expectEqualStrings("world", e.selectedText());
    e.selectWordAt(5); // on the space: the separator run
    try std.testing.expectEqualStrings(" ", e.selectedText());
    e.selectLineAt(3);
    try std.testing.expectEqualStrings("hello world", e.selectedText());
    e.selectLineAt(e.text().len);
    try std.testing.expectEqualStrings("second", e.selectedText());

    // A multibyte word is never split.
    try e.load("a\u{00f1}b cd");
    e.selectWordAt(1);
    try std.testing.expectEqualStrings("a\u{00f1}b", e.selectedText());
}

test "undo: the byte cap evicts the oldest snapshots" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var chunk: [16 * 1024]u8 = undefined;
    @memset(&chunk, 'a');
    var i: usize = 0;
    while (i < 12) : (i += 1) try e.insert(&chunk); // 192 KB

    // Each pair makes two full-size snapshots (~192 KB): the count stays
    // low while the BYTES would pass 4 MB without the cap.
    i = 0;
    while (i < 20) : (i += 1) {
        e.deleteWordBefore();
        try e.insert(&chunk);
    }
    try std.testing.expect(e.undo_bytes <= max_undo_bytes);
    try std.testing.expect(e.undo_stack.items.len < max_undo);
    try std.testing.expect(e.undo());
}

test "history: the byte cap keeps the newest prompts" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var chunk: [100 * 1024]u8 = undefined;
    @memset(&chunk, 'h');
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        chunk[0] = 'a' + @as(u8, @intCast(i)); // distinct, so no dedupe
        try e.insert(&chunk);
        e.commit();
    }
    var total: usize = 0;
    for (e.history.items) |h| total += h.len;
    try std.testing.expect(total <= max_history_bytes);
    try std.testing.expect(e.history.items.len < 12);
    try std.testing.expect(e.history.items.len > 0);
}
