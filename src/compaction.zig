const std = @import("std");
const chat = @import("chat.zig");
const repeat = @import("lib/repeat.zig");
const toolstore = @import("lib/toolstore.zig");
const compaction = @This();

/// Context management: keep the wire view under budget so the stable prefix
/// (system + tools + early turns) stays cacheable and requests don't explode.
///
/// Two tiers, applied in order until under budget:
///  1. Elide OLD tool results: replace content with a marker. Free (no LLM)
///     and usually enough — tool dumps are the bulk of the tokens.
///  2. LLM-summarize the oldest turns into one assistant note (caller does
///     the network call; this module computes what to summarize).
///
/// IMPORTANT: this is a VIEW for the wire only. The session JSONL keeps the
/// full history, so resume/replay never loses data.
pub const default_context_limit: i64 = 128_000;
/// Recent MESSAGES kept verbatim (never elided/summarized).
///
/// It counts messages, not turns, and that is worth knowing: one assistant turn
/// with tools is 1 assistant message plus N tool messages, so a window of 8 can
/// be as little as ONE tool round. That is the real ceiling of a long session, and
/// it is why it is configurable: with a 200k window you can afford to keep more
/// verbatim and elide less.
///
/// `ZODE_RECENT_WINDOW` overrides it.
pub const recent_window: usize = 8;

pub fn recentWindow(env: ?*const std.process.Environ.Map) usize {
    const m = env orelse return recent_window;
    const s = m.get("ZODE_RECENT_WINDOW") orelse return recent_window;
    const n = std.fmt.parseInt(usize, s, 10) catch return recent_window;
    return @max(2, @min(n, 200));
}

pub fn contextLimit(env: ?*const std.process.Environ.Map) i64 {
    return contextLimitFor(env, 0);
}

/// Where the limit came from, so `/context` can say it.
///
/// **It has to agree with `contextLimitFor`, in the SAME order**, and it did not
/// the first time: this checked the model first and that checked the env first,
/// so `/context` answered "the model's own context window" while the number on
/// screen was the env var's. The two are twenty lines apart and the only thing
/// that catches that is a test that compares them, which is why there is one.
///
/// A budget the user cannot trace is a budget they cannot trust: with a fixed
/// 128k it was indistinguishable from "the model has 128k" and from "zode is
/// broken", and the three look the same on screen.
pub const LimitSource = enum { model, env, default_ };

pub fn limitSource(env: ?*const std.process.Environ.Map, model_ctx: u32) LimitSource {
    if (env) |m| {
        if (m.get("ZODE_CONTEXT_LIMIT")) |s| {
            if (std.fmt.parseInt(i64, s, 10)) |_| return .env else |_| {}
        }
    }
    if (model_ctx > 0) return .model;
    return .default_;
}

/// The context window: `ZODE_CONTEXT_LIMIT`, then what the MODEL says it has,
/// then 128k.
///
/// `ZODE_CONTEXT_LIMIT` comes FIRST, and that order is the point: somebody who
/// sets it knows something the catalogue does not — a gateway that truncates, a
/// provider whose published window is not what your account gets. That is the
/// entire reason the variable exists, so putting the model's number ahead of it
/// would make the override useless in the only case it is for.
///
/// The model's own number was the missing input. It was parsed all along
/// (`models.zig` fills `context_length`, `roster.zig` already carries it for the
/// free pool) and the budget ignored it in favour of a constant, so a 1M model
/// compacted at 102k: tier 1 eliding and tier 2 asking an LLM to summarize
/// thousands of tokens early, over and over, for nothing.
/// Session-level override set from the interactive `/config` modal. Zero means
/// "not overridden" (use env / model window). A global because the budget is
/// read from several pure call sites in both runners; `mirror_globals` keeps
/// subagents from stomping it.
pub var context_limit_override: i64 = 0;

pub fn contextLimitFor(env: ?*const std.process.Environ.Map, model_ctx: u32) i64 {
    if (context_limit_override > 0) return context_limit_override;
    if (env) |m| {
        if (m.get("ZODE_CONTEXT_LIMIT")) |s| {
            return std.fmt.parseInt(i64, s, 10) catch default_context_limit;
        }
    }
    if (model_ctx > 0) return @intCast(model_ctx);
    return default_context_limit;
}

/// Rough token estimate: ~4 chars/token for code+English mix, plus ~4 tokens
/// of JSON overhead per message. Good enough for budgeting (±15%).
pub fn estimateTokens(msgs: []const chat.ChatMessage) i64 {
    var total: i64 = 0;
    for (msgs) |m| {
        total += messageTokens(m);
    }
    return total;
}

fn messageTokens(m: chat.ChatMessage) i64 {
    var total: i64 = @intCast(m.content.len / 4 + 4);
    if (m.tool_calls_json) |tj| total += @intCast(tj.len / 4 + 8);
    return total;
}

/// How much of the context window compaction aims to stay under, scaled by
/// window size. A model with a 1M window does not need to compact to 80%
/// (800k) — that throws away useful context. With a huge window we keep
/// almost everything verbatim and only elide the oldest, biggest tool dumps.
///
/// The cut points: under 256k we budget 80% (the old behavior); 256k–1M we
/// budget 90%; over 1M we budget 98% — practically "infinite", compaction is
/// almost a no-op and tier-2 summarization never fires.
///
/// `ZODE_COMPACT_PCT` overrides everything when set.
pub fn budgetPctFor(env: ?*const std.process.Environ.Map, model_ctx: u32) i64 {
    // The explicit override always wins.
    if (env) |m| {
        if (m.get("ZODE_COMPACT_PCT")) |s| {
            const n = std.fmt.parseInt(i64, s, 10) catch return 80;
            return @max(min_target_pct, @min(n, max_target_pct));
        }
    }
    // No override: scale by window size.
    if (model_ctx >= 1_000_000) return 98;
    if (model_ctx >= 256_000) return 90;
    return 80;
}

/// The budget: `budgetPctFor`% of the context limit. Replaces the old
/// fixed-80% `targetPct` for the adaptive path. `targetPct` is kept for the
/// `/config` display (it reports the *configured* value, not the effective one).
pub const target_pct: i64 = 80;

/// The "warm" threshold: when the context reaches this %, background
/// compaction is launched so it finishes before the critical point.
/// Scaled by window: big windows launch later (less compaction needed).
/// Overridden by `ZODE_COMPACT_BG_PCT`.
pub const bg_pct_default: i64 = 80;
pub const min_bg_pct: i64 = 10;
pub const max_bg_pct: i64 = 95;

pub fn bgPct(env: ?*const std.process.Environ.Map, model_ctx: u32) i64 {
    const m = env orelse return defaultBgPct(model_ctx);
    const s = m.get("ZODE_COMPACT_BG_PCT") orelse return defaultBgPct(model_ctx);
    const n = std.fmt.parseInt(i64, s, 10) catch return defaultBgPct(model_ctx);
    return @max(min_bg_pct, @min(n, max_bg_pct));
}

/// Default warm threshold by window size.
fn defaultBgPct(model_ctx: u32) i64 {
    if (model_ctx >= 1_000_000) return 90;
    if (model_ctx >= 256_000) return 85;
    return 80;
}

/// The "hot" threshold: when the context reaches this %, compaction should
/// already be done (by the background thread). If not, it runs synchronously
/// (fallback). Scaled by window.
/// Overridden by `ZODE_COMPACT_HOT_PCT`.
pub const hot_pct_default: i64 = 90;
pub const min_hot_pct: i64 = 10;
pub const max_hot_pct: i64 = 99;

pub fn hotPct(env: ?*const std.process.Environ.Map, model_ctx: u32) i64 {
    const m = env orelse return defaultHotPct(model_ctx);
    const s = m.get("ZODE_COMPACT_HOT_PCT") orelse return defaultHotPct(model_ctx);
    const n = std.fmt.parseInt(i64, s, 10) catch return defaultHotPct(model_ctx);
    return @max(min_hot_pct, @min(n, max_hot_pct));
}

/// Default hot threshold by window size.
fn defaultHotPct(model_ctx: u32) i64 {
    if (model_ctx >= 1_000_000) return 95;
    if (model_ctx >= 256_000) return 92;
    return 90;
}

/// A tier-1 compaction result, ready to put on the wire.
pub const CompactBgResult = struct {
    msgs: []chat.ChatMessage,
    elided: usize = 0,
    /// Indices (into `msgs`) of the results that were elided, so the caller can
    /// say WHICH ones the wire lost — same job `Compacted.elided_at` does.
    elided_at: []const usize = &.{},
    needs_summary: bool = false,
    summary_upto: usize = 0,
    estimated: i64 = 0,
};

/// Background compaction state. The background thread writes here; the turn
/// thread reads. The mutex guards both.
pub const CompactBgState = struct {
    mtx: std.atomic.Mutex = .unlocked,
    /// The last background compaction result, if one is ready.
    result: ?CompactBgResult = null,
    /// True while the thread is running, so two are never launched.
    running: bool = false,
    /// The thread itself, so it can be joined on exit.
    thread: ?std.Thread = null,
};

/// Background thread context (allocated in gpa so it survives the spawn).
/// `msgs` is a gpa-owned deep copy kept on the ctx until the result lands,
/// so a turn-arena that dies when `runOneTurn` returns cannot dangle the
/// thread. Freed in compactBgFn after elideForBudget.
const CompactBgCtx = struct {
    state: *CompactBgState,
    gpa: std.mem.Allocator,
    msgs: []chat.ChatMessage,
    env: ?*const std.process.Environ.Map,
    model_ctx: u32,
};

/// Runs tier 1 (elide) over `msgs` with the given budget and returns a
/// CompactBgResult. Used by both the background thread and the sync fallback.
pub fn elideForBudget(
    arena: std.mem.Allocator,
    msgs: []const chat.ChatMessage,
    budget: i64,
    env: ?*const std.process.Environ.Map,
    model_ctx: u32,
    cmode: Mode,
) CompactBgResult {
    const comp = elideTier(arena, msgs, budget, env, model_ctx, cmode) catch {
        return .{
            // The fallback returns the input untouched. `Compacted.msgs` is
            // mutable only because `elideTier` allocates a new slice; nothing
            // downstream ever writes through it.
            .msgs = @constCast(msgs.ptr)[0..msgs.len],
            .elided = 0,
            .elided_at = &.{},
            .needs_summary = false,
            .summary_upto = 0,
            .estimated = estimateTokens(msgs),
        };
    };
    return .{
        .msgs = comp.msgs,
        .elided = comp.elided,
        .elided_at = comp.elided_at,
        .needs_summary = comp.needs_summary,
        .summary_upto = comp.summary_upto,
        .estimated = estimateTokens(comp.msgs),
    };
}

/// The function the background thread runs: `elideForBudget` at the bg
/// threshold's budget, with the result stored into `state`.
///
/// The result buffers live in `c.gpa` and the caller of `tryCollectBg` takes
/// ownership of them — so nothing here may free them, and the ctx itself is
/// destroyed only after the result has been handed to `state`.
pub fn compactBgFn(c: *CompactBgCtx) void {
    const gpa = c.gpa;
    defer gpa.destroy(c);
    // Do NOT free c.msgs here: elideTier shallow-copies the structs, so the
    // result still points at these bytes. The deep copy stays alive for the
    // process (bounded by compaction count) and the result owns it until
    // tryCollectBg hands it over. Freeing it here was the deep-copy UAF.
    _ = &c.msgs;
    const budget = budgetFor(c.env, c.model_ctx);
    const cmode = effectiveMode(c.env, null);
    const res = elideForBudget(gpa, c.msgs, budget, c.env, c.model_ctx, cmode);

    while (!c.state.mtx.tryLock()) std.Thread.yield() catch {};
    c.state.result = res;
    c.state.running = false;
    c.state.mtx.unlock();
}

/// Tries to launch background compaction. True if it launched; false when one
/// is already running or a result is already waiting.
pub fn tryLaunchBg(
    state: *CompactBgState,
    gpa: std.mem.Allocator,
    msgs: []const chat.ChatMessage,
    env: ?*const std.process.Environ.Map,
    model_ctx: u32,
) bool {
    while (!state.mtx.tryLock()) std.Thread.yield() catch {};
    if (state.running or state.result != null) {
        state.mtx.unlock();
        return false;
    }
    state.running = true;
    state.mtx.unlock();

    const ctx_ptr = gpa.create(CompactBgCtx) catch {
        while (!state.mtx.tryLock()) std.Thread.yield() catch {};
        state.running = false;
        state.mtx.unlock();
        return false;
    };
    // Deep copy the messages into gpa: the caller arena dies when the turn
    // function returns while this thread is still running.
    const msgs_owned = gpa.alloc(chat.ChatMessage, msgs.len) catch {
        gpa.destroy(ctx_ptr);
        while (!state.mtx.tryLock()) std.Thread.yield() catch {};
        state.running = false;
        state.mtx.unlock();
        return false;
    };
    for (msgs, 0..) |m, i| {
        const content = gpa.dupe(u8, m.content) catch m.content;
        const tj = if (m.tool_calls_json) |j| gpa.dupe(u8, j) catch m.tool_calls_json else null;
        const id = if (m.tool_call_id) |v| gpa.dupe(u8, v) catch m.tool_call_id else null;
        const nm = if (m.tool_name) |v| gpa.dupe(u8, v) catch m.tool_name else null;
        msgs_owned[i] = .{
            .role = m.role,
            .content = content,
            .tool_calls_json = tj,
            .tool_call_id = id,
            .tool_name = nm,
        };
    }
    ctx_ptr.* = .{
        .state = state,
        .gpa = gpa,
        .msgs = msgs_owned,
        .env = env,
        .model_ctx = model_ctx,
    };
    const t = std.Thread.spawn(.{}, compactBgFn, .{ctx_ptr}) catch {
        // The thread never ran, so compactBgFn's deferred cleanup will not
        // happen: free the deep copy here or every failed spawn leaks a turn's
        // messages (43.6).
        for (msgs_owned) |m| {
            gpa.free(m.content);
            if (m.tool_calls_json) |j| gpa.free(j);
            if (m.tool_call_id) |v| gpa.free(v);
            if (m.tool_name) |v| gpa.free(v);
        }
        gpa.free(msgs_owned);
        gpa.destroy(ctx_ptr);
        while (!state.mtx.tryLock()) std.Thread.yield() catch {};
        state.running = false;
        state.mtx.unlock();
        return false;
    };
    while (!state.mtx.tryLock()) std.Thread.yield() catch {};
    state.thread = t;
    state.mtx.unlock();
    return true;
}

/// Tries to collect the background result. Null when it is not ready.
/// The caller takes ownership of the result buffers (they live in the thread's gpa).
pub fn tryCollectBg(state: *CompactBgState) ?CompactBgResult {
    while (!state.mtx.tryLock()) std.Thread.yield() catch {};
    const running = state.running;
    const result = state.result;
    if (!running and result != null) {
        if (state.thread) |t| {
            state.mtx.unlock();
            _ = t.join();
            while (!state.mtx.tryLock()) std.Thread.yield() catch {};
            state.thread = null;
        }
        if (result) |r| {
            state.result = null;
            state.mtx.unlock();
            return r;
        }
        state.mtx.unlock();
        return null;
    }
    state.mtx.unlock();
    return null;
}

pub const boundary_marker = "[zode-compaction-boundary]";
pub const summary_note_prefix = "[the earlier part of this conversation was summarized to fit the context budget]";

pub fn isBoundaryMessage(m: chat.ChatMessage) bool {
    return std.mem.indexOf(u8, m.content, boundary_marker) != null;
}

/// True when a message is "critical": it must not be elided or summarized
/// because it carries goal/plan state, invoked skills, read-file context, or
/// compaction summaries/boundaries the model needs to keep.
pub fn isCriticalMessage(m: chat.ChatMessage) bool {
    const c = m.content;
    if (std.mem.indexOf(u8, c, "\u{1}ZODE-GOAL\u{1}") != null) return true;
    if (std.mem.indexOf(u8, c, "[Plan]") != null) return true;
    if (std.mem.indexOf(u8, c, "[earlier conversation summarized") != null) return true;
    if (std.mem.indexOf(u8, c, summary_note_prefix) != null) return true;
    if (std.mem.indexOf(u8, c, boundary_marker) != null) return true;
    // Phase 7: preserve invoked skills across compaction.
    if (m.tool_name) |tn| {
        if (std.mem.eql(u8, tn, "skill")) return true;
        // Phase 7: preserve read files across compaction (file context the
        // model explicitly loaded). Skip already-elided placeholders.
        if (std.mem.eql(u8, tn, "read") and std.mem.indexOf(u8, c, "[tool result elided:") == null) return true;
    }
    if (std.mem.indexOf(u8, c, "<skill_content") != null) return true;
    return false;
}

/// Finds the index of the last compaction boundary in `msgs`, or null.
/// The boundary itself is a marker; callers usually keep messages after it
/// (plus system/critical context as needed).
pub fn lastBoundaryIndex(msgs: []const chat.ChatMessage) ?usize {
    var i: usize = msgs.len;
    while (i > 0) {
        i -= 1;
        if (isBoundaryMessage(msgs[i])) return i;
    }
    return null;
}

/// Returns a wire view trimmed to the last compaction boundary.
/// Keeps the leading system message(s) before the boundary's summary context
/// and everything from the boundary onward. If no boundary exists, returns
/// `msgs` unchanged.
pub fn trimToBoundary(arena: std.mem.Allocator, msgs: []const chat.ChatMessage) ![]chat.ChatMessage {
    const bidx = lastBoundaryIndex(msgs) orelse return @constCast(msgs);
    var out: std.ArrayList(chat.ChatMessage) = .empty;
    // Preserve initial system message(s) (stable prefix).
    var i: usize = 0;
    while (i < msgs.len and i < bidx and std.mem.eql(u8, msgs[i].role, "system")) : (i += 1) {
        try out.append(arena, msgs[i]);
    }
    // Keep boundary marker and everything after it (boundary+summary note+recent).
    var j: usize = bidx;
    while (j < msgs.len) : (j += 1) {
        try out.append(arena, msgs[j]);
    }
    return out.toOwnedSlice(arena);
}

/// The most aggressive setting that still makes sense, and why it is a clamp.
///
/// At 0% every request is over budget, so tier 2 fires on EVERY turn: one extra
/// request per turn, forever, to summarize a conversation that is not long. That
/// is the exact waste the "summarize once per session" rule exists to avoid, and a
/// knob that can reach it is not a knob. At 100% nothing is compacted until the
/// provider answers 400 for a too-long request, which is the failure the budget
/// exists to prevent — and the failure you cannot see coming.
pub const min_target_pct: i64 = 10;
pub const max_target_pct: i64 = 95;

pub fn targetPct(env: ?*const std.process.Environ.Map) i64 {
    const m = env orelse return target_pct;
    const s = m.get("ZODE_COMPACT_PCT") orelse return target_pct;
    const n = std.fmt.parseInt(i64, s, 10) catch return target_pct;
    return @max(min_target_pct, @min(n, max_target_pct));
}

/// What automatic compaction is allowed to do.
///
/// The two tiers are not interchangeable and the difference is invisible on screen:
/// tier 1 replaces OLD tool results with a marker (no network, no tokens, and the
/// session file still has everything), while tier 2 asks a model to summarize the
/// old turns (a request, tokens, and a summary that can quietly drop the one detail
/// the model needed). Between "never" and "always, fully" there are three
/// defensible positions, and which one is right depends on what the user is doing:
/// a long read-only session wants `elide`, a coding session wants `full`, and
/// someone who would rather see the provider complain wants `off`.
///
/// `ZODE_COMPACT` = `off` | `elide` | `full`.
///
/// Default: `elide` (Tier 1 only, free, no extra request) when unset/empty or
/// unrecognized — this keeps long sessions from overflowing the model's context
/// without spending tokens on summaries. Set `ZODE_COMPACT=off` to keep history
/// verbatim, or `ZODE_COMPACT=full` to also summarize old turns (one extra
/// request; lossy; never used at 256k+ model windows).
pub const Mode = enum { off, elide, full };

pub fn mode(env: ?*const std.process.Environ.Map) Mode {
    const m = env orelse return .elide;
    const s = m.get("ZODE_COMPACT") orelse return .elide;
    if (s.len == 0) return .elide;
    if (std.ascii.eqlIgnoreCase(s, "off") or std.ascii.eqlIgnoreCase(s, "never") or
        std.ascii.eqlIgnoreCase(s, "false") or std.ascii.eqlIgnoreCase(s, "0")) return .off;
    if (std.ascii.eqlIgnoreCase(s, "elide") or std.ascii.eqlIgnoreCase(s, "tier1") or
        std.ascii.eqlIgnoreCase(s, "free")) return .elide;
    if (std.ascii.eqlIgnoreCase(s, "full") or std.ascii.eqlIgnoreCase(s, "on") or
        std.ascii.eqlIgnoreCase(s, "yes")) return .full;
    return .elide;
}

/// The mode that is actually in force: what `/compact` set, else `ZODE_COMPACT`.
///
/// The override is a parameter instead of a module global so the decision is
/// testable with no Model and no environment, and so there is exactly ONE place
/// that answers "what will compaction do" — with three definitions of it (the env,
/// the override and the caller's assumption) every one of them drifts.
pub fn effectiveMode(env: ?*const std.process.Environ.Map, override: ?Mode) Mode {
    return override orelse mode(env);
}

/// One line for `/context` and `/help`: what a given mode actually does.
///
/// It takes the mode and NOT the environment, because the caller knows which mode
/// is in force (it may be a `/compact` override) and reading the env again here is
/// how `/compact off` came to answer "elide, then summarize": the two disagreed and
/// the more reassuring of the two won. The string is about the MODE.
pub fn describe(m: Mode) []const u8 {
    return switch (m) {
        .off => "never: nothing is elided and nothing is summarized, and the request may be rejected for being too long",
        .elide => "elide old tool results only: free, no request, no summary",
        .full => "elide old tool results, then summarize the old turns (one extra request)",
    };
}


pub fn budgetFor(env: ?*const std.process.Environ.Map, model_ctx: u32) i64 {
    return @divTrunc(contextLimitFor(env, model_ctx) * budgetPctFor(env, model_ctx), 100);
}

pub const Compacted = struct {
    msgs: []chat.ChatMessage,
    /// How many tool results were elided (tier 1).
    elided: usize = 0,
    /// How many tool results were snipped (tier 0): middle removed, head
    /// and tail kept. Their indices ride in `elided_at` too — the read
    /// cache must not claim the model still holds the full content.
    snipped: usize = 0,
    /// Indices (into the ORIGINAL `msgs`) of the tool results tier 1 replaced with
    /// a marker.
    ///
    /// The read cache NEEDS this: it remembers which message each file's content
    /// went into, and if that message is replaced by "tool result elided" the model
    /// no longer has the file. Without this handover it would answer "unchanged,
    /// it is in your context" about content that is not there, which is the worst
    /// thing a cache can do to an agent.
    elided_at: []const usize = &.{},
    /// True if tier 2 (LLM summary) is still needed to reach budget.
    needs_summary: bool = false,
    /// Slice of msgs[0..summary_upto] that tier 2 should summarize
    /// (excluding the system message at index 0).
    summary_upto: usize = 0,
};

/// Tier 1: elide old tool results until under budget (or nothing left to
/// elide). Newest `recent_window` messages are never touched.
pub fn elideTier(
    arena: std.mem.Allocator,
    msgs: []const chat.ChatMessage,
    budget: i64,
    env: ?*const std.process.Environ.Map,
    model_ctx: u32,
    compaction_mode: Mode,
) !Compacted {
    const out = try arena.alloc(chat.ChatMessage, msgs.len);
    @memcpy(out, msgs);

    var elided: usize = 0;
    var elided_at: std.ArrayList(usize) = .empty;
    // Elide from oldest to newest, skipping system (0) and the recent window.
    // The SAME number decides both what is protected and what gets summarized:
    // with two different numbers the summary could cover messages tier 1 had just
    // protected, and the summary would be built from already-elided text.
    const window = recentWindow(env);
    const protect_from: usize = if (out.len > window) out.len - window else 0;

    var estimated = estimateTokens(out);

    // Tier 0 (snip): before throwing whole results away, take the middle
    // out of the oldest big ones and keep head + tail. Most tool dumps are
    // front-loaded (the answer) with a long uniform middle, so this buys
    // most of an elision for a fraction of the information loss — and when
    // it is enough, no result is elided whole and no summary is needed.
    // Same protected region as elision: the recent window stays verbatim.
    var snipped: usize = 0;
    if (estimated > budget) {
        var si: usize = 1;
        while (si < protect_from and estimated > budget) : (si += 1) {
            const m = &out[si];
            if (!std.mem.eql(u8, m.role, "tool")) continue;
            if (m.content.len < 1024) continue;
            if (isCriticalMessage(m.*)) continue;
            if (std.mem.indexOf(u8, m.content, "[tool result snipped:") != null) continue;
            const before = messageTokens(m.*);
            const head_len = safePrefixLen(m.content, 512);
            var tail_start = m.content.len - @min(m.content.len - head_len, 512);
            while (tail_start < m.content.len and (m.content[tail_start] & 0xC0) == 0x80) tail_start += 1;
            const removed = tail_start - head_len;
            if (removed < 256) continue;
            const marker = if (toolstore.extractStoredPath(m.content)) |stored_path|
                try std.fmt.allocPrint(arena, "{s}\n[tool result snipped: {d} bytes from the middle — recoverable via read path={s}]\n{s}", .{
                    m.content[0..head_len], removed, stored_path, m.content[tail_start..],
                })
            else
                try std.fmt.allocPrint(arena, "{s}\n[tool result snipped: {d} bytes from the middle — re-run the tool if you need it]\n{s}", .{
                    m.content[0..head_len], removed, m.content[tail_start..],
                });
            m.content = marker;
            estimated -= before - messageTokens(m.*);
            snipped += 1;
            try elided_at.append(arena, si);
        }
    }

    var i: usize = 1; // skip system
    while (i < protect_from) : (i += 1) {
        if (estimated <= budget) break;
        const m = &out[i];
        if (!std.mem.eql(u8, m.role, "tool")) continue;
        if (m.content.len < 256) continue; // not worth it
        // Protect critical messages (goal, plan, prior summary): the model
        // needs them verbatim even when compacting.
        if (isCriticalMessage(m.*)) continue;
        const before = messageTokens(m.*);
        const marker = if (toolstore.extractStoredPath(m.content)) |stored_path|
            try std.fmt.allocPrint(
                arena,
                "[tool result elided: {d} bytes — recoverable via read path={s}]",
                .{ m.content.len, stored_path },
            )
        else
            try std.fmt.allocPrint(
                arena,
                "[tool result elided: {d} bytes — re-run the tool if you need it]",
                .{m.content.len},
            );
        m.content = marker;
        estimated -= before - messageTokens(m.*);
        elided += 1;
        try elided_at.append(arena, i);
    }

    var res = Compacted{ .msgs = out, .elided = elided, .snipped = snipped, .elided_at = elided_at.items };
    // Tier 2 fires at ANY window size when snip+elision could not reach the
    // budget (the `estimated > budget` check below runs after both): a
    // 256k+ window with prose-heavy history has nothing else that can bring
    // the wire under budget, and a hard size gate turned that into a dead
    // end instead. The summary policy's gap+breaker bound how often a
    // summarizer is paid for.
    _ = model_ctx;
    if (estimated > budget and compaction_mode == .full) {
        res.needs_summary = true;
        // Suggest summarizing everything after system and before the window,
        // but never include a critical message (goal, plan, prior summary) in
        // the stretch the model is asked to summarize — those stay verbatim.
        res.summary_upto = protect_from;
        while (res.summary_upto > 1 and isCriticalMessage(out[res.summary_upto - 1])) {
            res.summary_upto -= 1;
        }
    }
    return res;
}

/// Idle-gap threshold in minutes (`ZODE_IDLE_CLEAR_MIN`): after this long
/// since the last turn ended, old tool results are cleared before the next
/// request. Unset means 60; `0` or a malformed value disables it.
pub fn idleClearMinutes(env: ?*const std.process.Environ.Map) i64 {
    const raw = (env orelse return 60).get("ZODE_IDLE_CLEAR_MIN") orelse return 60;
    return std.fmt.parseInt(i64, raw, 10) catch return 0;
}

/// Time-based idle clearing: keep the most recent `keep_last` tool results
/// verbatim and elide older non-critical ones (stored ones keep a
/// recoverable path in the marker). After a long idle gap the provider
/// cache is cold regardless, so the rewrite costs nothing it was not
/// already paying, and the dumps stop riding every later request. Returns
/// how many were elided. Mutates contents in the caller's slice, like
/// `elideTier`.
pub fn idleElide(arena: std.mem.Allocator, msgs: []chat.ChatMessage, keep_last: usize) !usize {
    var tool_idx: std.ArrayList(usize) = .empty;
    defer tool_idx.deinit(arena);
    for (msgs, 0..) |mm, i| {
        if (std.mem.eql(u8, mm.role, "tool")) try tool_idx.append(arena, i);
    }
    if (tool_idx.items.len <= keep_last) return 0;
    const cut = tool_idx.items.len - keep_last;
    var n: usize = 0;
    for (tool_idx.items[0..cut]) |idx| {
        const mm = &msgs[idx];
        if (isCriticalMessage(mm.*)) continue;
        if (mm.content.len < 256) continue;
        if (std.mem.indexOf(u8, mm.content, "[tool result elided:") != null) continue;
        mm.content = if (toolstore.extractStoredPath(mm.content)) |stored_path|
            try std.fmt.allocPrint(arena, "[tool result elided: {d} bytes — recoverable via read path={s}]", .{ mm.content.len, stored_path })
        else
            try std.fmt.allocPrint(arena, "[tool result elided: {d} bytes — re-run the tool if you need it]", .{mm.content.len});
        n += 1;
    }
    return n;
}

test "idleElide: keeps the most recent tool results, elides older non-critical ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var msgs = try arena.alloc(chat.ChatMessage, 8);
    msgs[0] = .{ .role = "system", .content = "sys" };
    msgs[1] = .{ .role = "user", .content = "go" };
    var i: usize = 2;
    while (i < 8) : (i += 1) {
        msgs[i] = .{ .role = "tool", .content = &repeat.rep("x", 400), .tool_call_id = "c" };
    }
    // 6 tool results, keep last 2 → 4 elided; system/user untouched.
    try std.testing.expectEqual(@as(usize, 4), try idleElide(arena, msgs, 2));
    try std.testing.expectEqualStrings("sys", msgs[0].content);
    try std.testing.expect(std.mem.indexOf(u8, msgs[2].content, "[tool result elided:") != null);
    try std.testing.expect(std.mem.indexOf(u8, msgs[7].content, "[tool result elided:") == null);
    // Idempotent: a second pass elides nothing new.
    try std.testing.expectEqual(@as(usize, 0), try idleElide(arena, msgs, 2));
}

test "idleClearMinutes: unset is 60, zero and malformed disable" {
    try std.testing.expectEqual(@as(i64, 60), idleClearMinutes(null));
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(i64, 60), idleClearMinutes(&env));
    try env.put("ZODE_IDLE_CLEAR_MIN", "30");
    try std.testing.expectEqual(@as(i64, 30), idleClearMinutes(&env));
    try env.put("ZODE_IDLE_CLEAR_MIN", "0");
    try std.testing.expectEqual(@as(i64, 0), idleClearMinutes(&env));
    try env.put("ZODE_IDLE_CLEAR_MIN", "soon");
    try std.testing.expectEqual(@as(i64, 0), idleClearMinutes(&env));
}

/// Tier 1 as a no-op, for `ZODE_COMPACT=off`.
///
/// A separate function rather than a branch at the call site because there are two
/// call sites (the turn and the subagent) and "off" has to mean the same thing in
/// both: no eliding, no summary, and `needs_summary` false so nothing downstream
/// asks for one.
pub fn nothingElided(msgs: []const chat.ChatMessage) Compacted {
    return .{ .msgs = @constCast(msgs) };
}

const summary_input_limit: usize = 16 * 1024;
const summary_message_limit: usize = 2 * 1024;
const summary_header =
    \\Summarize this portion of a coding session for a future agent in compact bullets (under 250 words).
    \\Preserve the user's goal, decisions, exact file paths, useful tool findings, and unfinished work.
    \\Separate confirmed facts from uncertainty. Do not invent missing details.
    \\Assistant tool calls may be included as JSON.
    \\
    \\CONVERSATION:
    \\
;
const summary_omitted = "\n[older middle messages omitted to fit the summary budget]\n";

const SummaryPart = struct {
    content_len: usize,
    calls_len: usize,
};

fn safePrefixLen(text: []const u8, limit: usize) usize {
    var end = @min(text.len, limit);
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

fn summaryPart(m: chat.ChatMessage) SummaryPart {
    const calls = m.tool_calls_json orelse return .{
        .content_len = safePrefixLen(m.content, summary_message_limit),
        .calls_len = 0,
    };
    const calls_reserve = @min(calls.len, 512);
    const content_len = safePrefixLen(m.content, summary_message_limit - calls_reserve);
    const calls_len = safePrefixLen(calls, summary_message_limit - content_len);
    return .{ .content_len = content_len, .calls_len = calls_len };
}

fn summaryRecordBytes(m: chat.ChatMessage) usize {
    const part = summaryPart(m);
    return "[".len + m.role.len + "] ".len + part.content_len + "\n".len +
        (if (m.tool_calls_json != null) "tool_calls: ".len + part.calls_len + "\n".len else 0) +
        (if (part.content_len < m.content.len) " [content clipped]".len else 0) +
        (if (m.tool_calls_json) |calls| if (part.calls_len < calls.len) " [tool calls clipped]".len else 0 else 0);
}

fn appendSummaryRecord(out: *std.ArrayList(u8), arena: std.mem.Allocator, m: chat.ChatMessage) !void {
    const part = summaryPart(m);
    try out.appendSlice(arena, "[");
    try out.appendSlice(arena, m.role);
    try out.appendSlice(arena, "] ");
    try out.appendSlice(arena, m.content[0..part.content_len]);
    if (part.content_len < m.content.len) try out.appendSlice(arena, " [content clipped]");
    try out.append(arena, '\n');
    if (m.tool_calls_json) |calls| {
        try out.appendSlice(arena, "tool_calls: ");
        try out.appendSlice(arena, calls[0..part.calls_len]);
        if (part.calls_len < calls.len) try out.appendSlice(arena, " [tool calls clipped]");
        try out.append(arena, '\n');
    }
}

/// Builds a bounded summary prompt, preserving the start and newest messages.
pub fn summaryPrompt(arena: std.mem.Allocator, msgs: []const chat.ChatMessage) ![]const u8 {
    return summaryPromptWith(arena, msgs, "");
}

/// Same, plus the user's own instructions for what the summary must keep
/// (`/compact now <instructions>`). The hint shares the GLOBAL bound: its
/// bytes are reserved before the newest messages are chosen, so the prompt
/// never grows past `summary_input_limit`.
pub fn summaryPromptWith(
    arena: std.mem.Allocator,
    msgs: []const chat.ChatMessage,
    hint: []const u8,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, summary_header);

    // Reserved up front and appended at the end: the last instruction is the
    // one a model follows, and the reservation is what keeps it honest.
    var hint_block: []const u8 = "";
    if (hint.len > 0) {
        var hb: std.ArrayList(u8) = .empty;
        try hb.appendSlice(arena, "\nThe user asked the summary to keep, above all: ");
        try hb.appendSlice(arena, clipUtf8(hint, max_hint_bytes));
        try hb.append(arena, '\n');
        hint_block = hb.items;
    }

    const prefix_end = @min(msgs.len, 2);
    var used = summary_header.len + hint_block.len;
    for (msgs[0..prefix_end]) |m| used += summaryRecordBytes(m);

    var suffix_start = msgs.len;
    if (msgs.len > prefix_end) {
        used += summary_omitted.len;
        while (suffix_start > prefix_end) {
            const record_bytes = summaryRecordBytes(msgs[suffix_start - 1]);
            if (record_bytes > summary_input_limit - used) break;
            used += record_bytes;
            suffix_start -= 1;
        }
    }

    for (msgs[0..prefix_end]) |m| try appendSummaryRecord(&out, arena, m);
    if (suffix_start > prefix_end) {
        try out.appendSlice(arena, summary_omitted);
        for (msgs[suffix_start..]) |m| try appendSummaryRecord(&out, arena, m);
    }
    try out.appendSlice(arena, hint_block);

    return out.items;
}

/// How much of the user's hint reaches the prompt: enough for a paragraph of
/// real instructions, small enough to leave the messages room.
pub const max_hint_bytes: usize = 1024;

/// `s` capped at `max` bytes without splitting a UTF-8 sequence.
fn clipUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

test "summaryPrompt includes the roles and truncates long messages" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const msgs = [_]chat.ChatMessage{
        .{ .role = "user", .content = "hola" },
        .{ .role = "tool", .content = &repeat.rep("x", 5000) },
    };
    const p = try summaryPrompt(arena, &msgs);
    try std.testing.expect(std.mem.indexOf(u8, p, "[user] hola") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "[tool] ") != null);
    try std.testing.expect(p.len <= summary_input_limit);
    try std.testing.expect(std.mem.indexOf(u8, p, "[content clipped]") != null);
}

test "summaryPrompt is globally bounded and keeps the task start and latest work" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const msgs = try arena.alloc(chat.ChatMessage, 40);
    msgs[0] = .{ .role = "user", .content = "original task goal" };
    for (1..39) |i| {
        msgs[i] = .{ .role = "tool", .content = &repeat.rep("x", 5000) };
    }
    msgs[39] = .{
        .role = "assistant",
        .content = "pending final verification",
        .tool_calls_json = "{\"name\":\"check\"}",
    };

    const prompt = try summaryPrompt(arena, msgs);
    try std.testing.expect(prompt.len <= summary_input_limit);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "original task goal") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "pending final verification") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "tool_calls: {\"name\":\"check\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "messages omitted") != null);
}

test "summaryPrompt truncates only at UTF-8 boundaries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = try std.mem.concat(arena, u8, &.{ &repeat.rep("a", 2047), "é", "tail" });
    const msgs = [_]chat.ChatMessage{.{ .role = "user", .content = content }};
    const prompt = try summaryPrompt(arena, &msgs);
    try std.testing.expect(std.unicode.utf8ValidateSlice(prompt));
}

test "estimate tokens" {
    const msgs = [_]chat.ChatMessage{
        .{ .role = "system", .content = &repeat.rep("x", 400) }, // 104
        .{ .role = "user", .content = "hello" }, // 5
    };
    const t = estimateTokens(&msgs);
    try std.testing.expect(t > 100 and t < 130);
}

test "elide shrinks the tool dumps but protects the recent ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const big_tool = &repeat.rep("a", 4000);
    var msgs = try arena.alloc(chat.ChatMessage, 12);
    msgs[0] = .{ .role = "system", .content = "sys" };
    for (1..12) |i| {
        if (i % 2 == 1) {
            msgs[i] = .{ .role = "assistant", .content = "thinking" };
        } else {
            msgs[i] = .{ .role = "tool", .content = big_tool, .tool_call_id = "c" };
        }
    }

    const before = estimateTokens(msgs);
    const res = try elideTier(arena, msgs, @divTrunc(before, 4), null, 0, .full); // very low budget
    try std.testing.expect(res.elided > 0);
    try std.testing.expect(estimateTokens(res.msgs) < before);
    try std.testing.expectEqual(estimateTokens(res.msgs) > @divTrunc(before, 4), res.needs_summary);

    // The last ones (recent_window) were NOT elided. With an assistant(odd)/tool(even)
    // alternation, the last even index (len-2) is a tool.
    const last_tool = res.msgs[res.msgs.len - 2];
    try std.testing.expectEqualStrings(big_tool, last_tool.content);
    // and index len-1 (assistant) is never touched.
    try std.testing.expectEqualStrings("thinking", res.msgs[res.msgs.len - 1].content);
}

test "no summary needed when eliding is enough" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const big_tool = &repeat.rep("a", 4000);
    var msgs = try arena.alloc(chat.ChatMessage, 12);
    msgs[0] = .{ .role = "system", .content = "sys" };
    for (1..12) |i| {
        msgs[i] = .{ .role = "tool", .content = big_tool, .tool_call_id = "c" };
    }
    const res = try elideTier(arena, msgs, 9000, null, 0, .full);
    try std.testing.expect(!res.needs_summary);
    try std.testing.expect(estimateTokens(res.msgs) <= 9000);
    // Tier 0 (snip) now does part of this work before whole elision: what
    // matters is that something was cut and no summary was needed.
    try std.testing.expect(res.elided > 0 or res.snipped > 0);
}

test "elideTier says WHICH messages it took, not only how many" {
    // The reason: the read cache remembers WHICH message the content of each file
    // ended up in, and without knowing which messages were elided it would keep
    // saying "you already have that" about text the model no longer has. A count
    // is not enough.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var msgs: std.ArrayList(chat.ChatMessage) = .empty;
    try msgs.append(arena, .{ .role = "system", .content = "system" });
    // assistant/tool alternating like in the rest of the tests, with big
    // results (the ones under 256 bytes are not elided, by design).
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        try msgs.append(arena, .{ .role = "assistant", .content = "a" });
        try msgs.append(arena, .{ .role = "tool", .content = &repeat.rep("x", 4000) });
    }

    const res = try elideTier(arena, msgs.items, 1000, null, 0, .full);
    try std.testing.expect(res.elided > 0);
    // elided_at carries elided AND snipped indices: both mean "the model no
    // longer holds this content whole", which is what the cache handover needs.
    try std.testing.expectEqual(res.elided + res.snipped, res.elided_at.len);

    // The indices are into the ORIGINALS (which is what the message is in the
    // session), not into the trimmed copy, and they all have role "tool".
    for (res.elided_at) |idx| {
        try std.testing.expect(idx < msgs.items.len);
        try std.testing.expectEqualStrings("tool", msgs.items[idx].role);
    }
}

test "elideTier preserves recoverable stored-result path markers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZODE_RECENT_WINDOW", "2");

    const stored = try std.fmt.allocPrint(
        arena,
        "preview\n\u{2026} (result stored at /tmp/zode-test/tool-results/7.txt; read the part you need)\n{s}",
        .{&repeat.rep("x", 4000)},
    );
    var msgs = [_]chat.ChatMessage{
        .{ .role = "system", .content = "system" },
        .{ .role = "user", .content = "u" },
        .{ .role = "assistant", .content = "a" },
        .{ .role = "tool", .content = stored },
        .{ .role = "assistant", .content = "a2" },
        .{ .role = "tool", .content = &repeat.rep("y", 4000) },
        .{ .role = "user", .content = "u2" },
        .{ .role = "assistant", .content = "final" },
    };
    const res = try elideTier(arena, &msgs, 100, &env, 0, .full);
    try std.testing.expect(res.elided > 0);
    // The stored result marker must keep a recoverable path, not force a blind re-run.
    var saw_recoverable = false;
    for (res.msgs) |m| {
        if (!std.mem.eql(u8, m.role, "tool")) continue;
        if (std.mem.indexOf(u8, m.content, "recoverable via read path=") != null) {
            saw_recoverable = true;
            try std.testing.expect(std.mem.indexOf(u8, m.content, "/tmp/zode-test/tool-results/7.txt") != null);
        }
    }
    try std.testing.expect(saw_recoverable);
}

test "elideTier reports nothing when it elides nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const msgs = [_]chat.ChatMessage{
        .{ .role = "system", .content = "system" },
        .{ .role = "user", .content = "hola" },
    };
    const res = try elideTier(arena, &msgs, 1_000_000, null, 0, .full);
    try std.testing.expectEqual(@as(usize, 0), res.elided);
    try std.testing.expectEqual(@as(usize, 0), res.elided_at.len);
}

test "recentWindow is configurable and bounded" {
    // The window counts MESSAGES, and one assistant turn with tools is 1 + N
    // messages, so the default of 8 can be a single tool round. Somebody with a
    // big window wants to keep more verbatim.
    try std.testing.expectEqual(@as(usize, 8), recentWindow(null));

    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    try map.put("ZODE_RECENT_WINDOW", "24");
    try std.testing.expectEqual(@as(usize, 24), recentWindow(&map));

    // Nonsense in, default out: a bad environment variable must not elide the
    // whole history.
    try map.put("ZODE_RECENT_WINDOW", "muchos");
    try std.testing.expectEqual(@as(usize, 8), recentWindow(&map));
    // And it cannot be set to something absurd in either direction.
    try map.put("ZODE_RECENT_WINDOW", "0");
    try std.testing.expect(recentWindow(&map) >= 2);
    try map.put("ZODE_RECENT_WINDOW", "100000");
    try std.testing.expect(recentWindow(&map) <= 200);
}

test "a wider window protects more of the tail verbatim" {
    // The point of the knob: the same history with a wider window keeps more
    // recent messages out of the elider.
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var msgs: std.ArrayList(chat.ChatMessage) = .empty;
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        try msgs.append(arena, .{
            .role = "tool",
            .content = &repeat.rep("x", 400),
        });
    }

    const narrow = try elideTier(arena, msgs.items, 1000, null, 0, .full);
    var wide_env = std.process.Environ.Map.init(std.testing.allocator);
    defer wide_env.deinit();
    try wide_env.put("ZODE_RECENT_WINDOW", "30");
    const wide = try elideTier(arena, msgs.items, 1000, &wide_env, 0, .full);

    // A wider window protects more, so FEWER messages are elided.
    try std.testing.expect(wide.elided < narrow.elided);
    try std.testing.expect(narrow.summary_upto > wide.summary_upto);
}

test "the context limit is the model's own window, not the 128k constant" {
    // The bug: `context_length` was parsed in `models.zig` and carried by
    // `roster.zig`, and the budget used a constant. A 1M model compacted at 102k,
    // which means tier 1 eliding and tier 2 asking an LLM to summarize thousands
    // of tokens early, over and over, for nothing.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    // No env var set: the model's number is what there is.
    try std.testing.expectEqual(@as(i64, 128_000), contextLimitFor(&env, 0));
    try std.testing.expectEqual(@as(i64, 200_000), contextLimitFor(&env, 200_000));
    try std.testing.expectEqual(@as(i64, 1_000_000), contextLimitFor(&env, 1_000_000));

    // And the budget follows, scaled by the window: 80% under 256k, 98% at 1M
    // (tier 2 never fires up there — see `may_summarize`).
    try std.testing.expectEqual(@as(i64, 160_000), budgetFor(&env, 200_000));
    try std.testing.expectEqual(@as(i64, 980_000), budgetFor(&env, 1_000_000));
}

test "ZODE_CONTEXT_LIMIT still overrides the model's number" {
    // It is an OVERRIDE and that order is the point: somebody who sets it knows
    // something the catalogue does not — a gateway that truncates, or an account
    // whose real window is not the published one. If the model's number came
    // first, the variable would be useless in the only case it exists for.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZODE_CONTEXT_LIMIT", "6000");

    try std.testing.expectEqual(@as(i64, 6000), contextLimitFor(&env, 0));
    try std.testing.expectEqual(@as(i64, 6000), contextLimitFor(&env, 1_000_000));
    // The budget scales by the MODEL's window even when the limit is overridden:
    // 98% of 6000 for a 1M model.
    try std.testing.expectEqual(@as(i64, 5880), budgetFor(&env, 1_000_000));
    // And `ZODE_COMPACT_PCT` overrides the whole ladder when it is set.
    try env.put("ZODE_COMPACT_PCT", "80");
    try std.testing.expectEqual(@as(i64, 4800), budgetFor(&env, 1_000_000));
}

test "the budget, warm and hot thresholds scale by window; env vars still win" {
    // The ladder: small windows keep the old 80/80/90, big ones compact later
    // and summarize not at all. If a number moves here, `/config` reports a
    // budget nothing obeys — so the table IS the contract and this test holds
    // it to the letter.
    try std.testing.expectEqual(@as(i64, 80), budgetPctFor(null, 128_000));
    try std.testing.expectEqual(@as(i64, 90), budgetPctFor(null, 256_000));
    try std.testing.expectEqual(@as(i64, 98), budgetPctFor(null, 1_000_000));

    try std.testing.expectEqual(@as(i64, 80), bgPct(null, 128_000));
    try std.testing.expectEqual(@as(i64, 85), bgPct(null, 256_000));
    try std.testing.expectEqual(@as(i64, 90), bgPct(null, 1_000_000));

    try std.testing.expectEqual(@as(i64, 90), hotPct(null, 128_000));
    try std.testing.expectEqual(@as(i64, 92), hotPct(null, 256_000));
    try std.testing.expectEqual(@as(i64, 95), hotPct(null, 1_000_000));

    // The explicit env vars override the ladder at every window size.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZODE_COMPACT_PCT", "50");
    try env.put("ZODE_COMPACT_BG_PCT", "60");
    try env.put("ZODE_COMPACT_HOT_PCT", "70");
    try std.testing.expectEqual(@as(i64, 50), budgetPctFor(&env, 1_000_000));
    try std.testing.expectEqual(@as(i64, 60), bgPct(&env, 1_000_000));
    try std.testing.expectEqual(@as(i64, 70), hotPct(&env, 1_000_000));
}

test "tier-2 summarization fires at any window when tier 1 cannot reach the budget" {
    // Summarizing is LOSSY, but once snip+elision have elided everything
    // they may touch and the estimate is STILL over budget, a summary is
    // the only way back under it — at 256k+ exactly as at 128k. The old
    // hard window gate turned that into a dead end (provider rejection).
    // The summary policy's gap+breaker bound how often it is paid for.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // recent_window=2 so there IS a range outside it to elide; with the
    // default 8 a six-message list is entirely protected and tier 1 is a
    // no-op on any window size.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZODE_RECENT_WINDOW", "2");

    var msgs = try arena.alloc(chat.ChatMessage, 6);
    msgs[0] = .{ .role = "system", .content = "sys" };
    var i: usize = 1;
    while (i < 6) : (i += 1) {
        msgs[i] = .{ .role = "tool", .content = &repeat.rep("x", 4000), .tool_call_id = "c" };
    }

    // Budget a tenth of the content: tier 1 alone cannot reach it, so
    // every window size asks for the summary.
    const tiny = try elideTier(arena, msgs, 100, &env, 128_000, .full);
    try std.testing.expect(tiny.needs_summary);

    const big = try elideTier(arena, msgs, 100, &env, 256_000, .full);
    try std.testing.expect(big.needs_summary);
    // Tier 1 still works there: eliding is free and it is what keeps the
    // prefix cacheable.
    try std.testing.expect(big.elided > 0);

    const huge = try elideTier(arena, msgs, 100, &env, 1_000_000, .full);
    try std.testing.expect(huge.needs_summary);
}

test "with no model and no env var the limit is EXACTLY what it was before" {
    // The regression this could have caused: every other path must be the old
    // constant. A change in the budget is invisible until a long turn dies on a
    // writer error, and this is the line that proves nothing moved.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(i64, 128_000), contextLimitFor(&env, 0));
    try std.testing.expectEqual(@as(i64, 102_400), budgetFor(&env, 0));
    // And with no environment at all either.
    try std.testing.expectEqual(@as(i64, 128_000), contextLimitFor(null, 0));
    // A model number with no env to override it is still the model's number:
    // "no env var" is not the same as "nothing to say about the window".
    try std.testing.expectEqual(@as(i64, 200_000), contextLimitFor(null, 200_000));
}

test "limitSource agrees with contextLimitFor, which is the whole point of it" {
    // It did not, the first time: this checked the model before the env var and
    // that checked the env var first, so `/context` named a source that was not
    // the one that produced the number. A test that only checked each function
    // on its own passed both.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    // `Environ.Map` has no `remove`, and it needs a non-const map to be
    // deinit'ed, so "no override" is `null` rather than an emptied map.
    const cases = [_]struct { env: ?*const std.process.Environ.Map, ctx: u32 }{
        .{ .env = null, .ctx = 0 },
        .{ .env = null, .ctx = 200_000 },
        .{ .env = &env, .ctx = 0 },
        .{ .env = &env, .ctx = 200_000 },
    };
    for (cases) |c| {
        try env.put("ZODE_CONTEXT_LIMIT", "6000");
        const limit = contextLimitFor(c.env, c.ctx);
        const src = limitSource(c.env, c.ctx);
        // Each source implies its own limit, and nothing else.
        switch (src) {
            .model => try std.testing.expectEqual(@as(i64, 200_000), limit),
            .env => try std.testing.expectEqual(@as(i64, 6000), limit),
            .default_ => try std.testing.expectEqual(@as(i64, 128_000), limit),
        }
    }
}

test "a provider that publishes a 0 window does not turn the limit into 0" {
    // The catalogue only fills `context_length` when the provider sends it. Zero
    // means "does not say", and taking it literally would make the budget 0 and
    // compact the entire history on the first message.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(i64, 128_000), contextLimitFor(&env, 0));
    try std.testing.expectEqual(@as(i64, 102_400), budgetFor(&env, 0));
}

test "limitSource says which of the three it was, because the number is automatic" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(LimitSource.default_, limitSource(&env, 0));
    try std.testing.expectEqual(LimitSource.model, limitSource(&env, 200_000));

    try env.put("ZODE_CONTEXT_LIMIT", "6000");
    try std.testing.expectEqual(LimitSource.env, limitSource(&env, 0));
    // And the env var wins, so it is what /context must name.
    try std.testing.expectEqual(LimitSource.env, limitSource(&env, 200_000));

    // A var that does not parse is not an override: it falls through to the
    // model, and /context must not claim the env when it ignored it.
    try env.put("ZODE_CONTEXT_LIMIT", "not a number");
    try std.testing.expectEqual(LimitSource.model, limitSource(&env, 200_000));
    try std.testing.expectEqual(LimitSource.default_, limitSource(&env, 0));
}

test "ZODE_COMPACT_PCT sets the threshold, and the clamps hold" {
    const E = std.process.Environ.Map;
    var e = E.init(std.testing.allocator);
    defer e.deinit();
    try e.put("ZODE_CONTEXT_LIMIT", "100000");

    // The default is the constant, not a literal written twice. With the env in
    // hand, so the 100k above is the limit that is actually read.
    try std.testing.expectEqual(target_pct, targetPct(null));
    try std.testing.expectEqual(@divTrunc(100000 * target_pct, 100), budgetFor(&e, 0));

    // 0% would make tier 2 fire on EVERY turn (one wasted request per turn
    // forever) and 100% would never compact at all: both are clamped, not obeyed.
    try e.put("ZODE_COMPACT_PCT", "50");
    try std.testing.expectEqual(@as(i64, 50), targetPct(&e));
    try std.testing.expectEqual(@as(i64, 50_000), budgetFor(&e, 0));

    try e.put("ZODE_COMPACT_PCT", "0");
    try std.testing.expectEqual(min_target_pct, targetPct(&e));
    try e.put("ZODE_COMPACT_PCT", "100");
    try std.testing.expectEqual(max_target_pct, targetPct(&e));
    try e.put("ZODE_COMPACT_PCT", "-40");
    try std.testing.expectEqual(min_target_pct, targetPct(&e));
    // Junk falls back to the default rather than to 0: a typo must not turn
    // compaction into something that runs every turn.
    try e.put("ZODE_COMPACT_PCT", "banana");
    try std.testing.expectEqual(target_pct, targetPct(&e));
}

test "ZODE_COMPACT picks the mode, and the default is elide" {
    const E = std.process.Environ.Map;
    var e = E.init(std.testing.allocator);
    defer e.deinit();

    // Unset → elide (Tier 1, free): keeps long sessions from overflowing the
    // context window without spending tokens on summaries.
    try std.testing.expectEqual(Mode.elide, mode(null));
    for ([_][]const u8{ "off", "OFF", "never", "false", "0" }) |v| {
        try e.put("ZODE_COMPACT", v);
        try std.testing.expectEqual(Mode.off, mode(&e));
    }
    for ([_][]const u8{ "elide", "tier1", "free" }) |v| {
        try e.put("ZODE_COMPACT", v);
        try std.testing.expectEqual(Mode.elide, mode(&e));
    }
    for ([_][]const u8{ "full", "on", "yes" }) |v| {
        try e.put("ZODE_COMPACT", v);
        try std.testing.expectEqual(Mode.full, mode(&e));
    }
    // Empty/unrecognized fall back to elide (safe default for memory). Explicit
    // `off` is the only way to disable compaction.
    for ([_][]const u8{ "banana", "" }) |v| {
        try e.put("ZODE_COMPACT", v);
        try std.testing.expectEqual(Mode.elide, mode(&e));
    }
}

test "describe talks about the MODE, so an override cannot be described as the env's" {
    // The three strings, one per mode: they have to differ, because a caller that
    // printed the wrong one is what made `/compact off` claim it would still
    // summarize.
    const off = describe(.off);
    const elide = describe(.elide);
    const full = describe(.full);
    try std.testing.expect(!std.mem.eql(u8, off, elide));
    try std.testing.expect(!std.mem.eql(u8, elide, full));
    try std.testing.expect(!std.mem.eql(u8, off, full));
    // What each one PROMISES, not which words it uses: `off` says it will not
    // summarize (it has to say so, so the word is there and the promise is not) and
    // `full` is the only one that admits to spending a request.
    try std.testing.expect(std.mem.indexOf(u8, off, "extra request") == null);
    try std.testing.expect(std.mem.indexOf(u8, elide, "extra request") == null);
    try std.testing.expect(std.mem.indexOf(u8, full, "extra request") != null);
}

test "the /compact override wins over the env, and null goes back to it" {
    const E = std.process.Environ.Map;
    var e = E.init(std.testing.allocator);
    defer e.deinit();
    try e.put("ZODE_COMPACT", "off");

    try std.testing.expectEqual(Mode.off, effectiveMode(&e, null));
    // An override is what `/compact` sets, and it has to win: the whole point is to
    // change the policy of a session whose env said otherwise.
    try std.testing.expectEqual(Mode.elide, effectiveMode(&e, .elide));
    try std.testing.expectEqual(Mode.full, effectiveMode(&e, .full));
    // And clearing it (null) goes back to the env, not to a remembered value.
    try std.testing.expectEqual(Mode.off, effectiveMode(&e, null));
}

test "elide mode still elides (it is free) but never asks for a summary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // MORE than `recent_window` messages, and that is not a detail: `elideTier`
    // protects the newest `recent_window` and never touches them, so with 4 messages
    // and a window of 8 `protect_from` is 0 and the loop below it never runs. A test
    // with a short list does not check that eliding works, it checks that it correctly
    // does nothing.
    const fat = &repeat.rep("x", 4000);
    var list: [12]chat.ChatMessage = undefined;
    list[0] = .{ .role = "system", .content = "sys" };
    for (1..12) |i| {
        list[i] = if (i <= 3)
            .{ .role = "tool", .content = fat }
        else
            .{ .role = "user", .content = "recent turn" };
    }

    // A budget LOW enough that eliding alone is not enough: with a budget the elided
    // markers already fit in, `needs_summary` is false for `full` too and the test
    // would be comparing two identical results and calling it a pass.
    const full = try elideTier(arena, &list, 50, null, 0, .full);
    const elide = try elideTier(arena, &list, 50, null, 0, .elide);

    // Both tiers elide: tier 1 costs no request, so `elide` does not throw it away.
    try std.testing.expect(full.elided > 0);
    try std.testing.expectEqual(full.elided, elide.elided);
    // And the only difference is the request that `elide` refuses to spend.
    try std.testing.expect(full.needs_summary);
    try std.testing.expect(!elide.needs_summary);
}

test "isCriticalMessage: goal note, plan, and prior summary are critical" {
    const goal = chat.ChatMessage{ .role = "user", .content = "\u{1}ZODE-GOAL\u{1}build something" };
    try std.testing.expect(compaction.isCriticalMessage(goal));

    const plan = chat.ChatMessage{ .role = "user", .content = "[Plan] do this then that" };
    try std.testing.expect(compaction.isCriticalMessage(plan));

    const summary = chat.ChatMessage{ .role = "user", .content = "[earlier conversation summarized to fit the context budget]" };
    try std.testing.expect(compaction.isCriticalMessage(summary));

    const ordinary = chat.ChatMessage{ .role = "user", .content = "just a regular message" };
    try std.testing.expect(!compaction.isCriticalMessage(ordinary));

    const empty = chat.ChatMessage{ .role = "user", .content = "" };
    try std.testing.expect(!compaction.isCriticalMessage(empty));
}

test "elideTier: critical messages are never elided even under a tiny budget" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // recent_window=2 so that protect_from > 0 and tier 1 actually runs.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZODE_RECENT_WINDOW", "2");

    const big_tool = &repeat.rep("x", 4000);
    var msgs = try arena.alloc(chat.ChatMessage, 8);
    msgs[0] = .{ .role = "system", .content = "sys" };
    msgs[1] = .{ .role = "tool", .content = big_tool, .tool_call_id = "c1" };
    msgs[2] = .{ .role = "user", .content = "\u{1}ZODE-GOAL\u{1}the goal must survive" };
    msgs[3] = .{ .role = "tool", .content = big_tool, .tool_call_id = "c2" };
    msgs[4] = .{ .role = "user", .content = "[Plan] step one, step two" };
    msgs[5] = .{ .role = "tool", .content = big_tool, .tool_call_id = "c3" };
    msgs[6] = .{ .role = "tool", .content = big_tool, .tool_call_id = "c4" };
    msgs[7] = .{ .role = "tool", .content = big_tool, .tool_call_id = "c5" };

    // Budget so low that everything non-critical should be elided.
    const res = try elideTier(arena, msgs, 100, &env, 0, .full);
    // Tier 1 works on a COPY of the wire view; `msgs` never changes. Assert on
    // `res.msgs`, which is the view the model would actually see.
    // msgs[2] (goal) and msgs[4] (plan) are not tools, never elided by tier 1.
    // msgs[1], [3] and [5] are tools outside the window → all elided.
    // msgs[6] and [7] are in the recent window (last 2) → never elided.
    try std.testing.expectEqual(3, res.elided);
    try std.testing.expect(std.mem.startsWith(u8, res.msgs[1].content, "[tool result elided"));
    try std.testing.expect(std.mem.startsWith(u8, res.msgs[3].content, "[tool result elided"));
    try std.testing.expect(std.mem.startsWith(u8, res.msgs[5].content, "[tool result elided"));
    // The critical messages survive verbatim.
    try std.testing.expect(std.mem.indexOf(u8, res.msgs[2].content, "ZODE-GOAL") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.msgs[4].content, "[Plan]") != null);
    // Recent window ones stay verbatim.
    try std.testing.expect(std.mem.eql(u8, res.msgs[6].content, big_tool));
    try std.testing.expect(std.mem.eql(u8, res.msgs[7].content, big_tool));
    // And the input is untouched: eliding must never mutate the live history.
    try std.testing.expect(std.mem.eql(u8, msgs[1].content, big_tool));
}

test "Phase 7: invoked skill tool results are preserved across compaction" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZODE_RECENT_WINDOW", "2");

    const skill_body = &repeat.rep("skill-instructions-", 400);
    var msgs = [_]chat.ChatMessage{
        .{ .role = "system", .content = "sys" },
        .{ .role = "user", .content = "use the skill" },
        .{ .role = "assistant", .content = "calling skill", .tool_calls_json = "[{\"id\":\"1\"}]" },
        .{ .role = "tool", .tool_call_id = "1", .tool_name = "skill", .content = skill_body },
        .{ .role = "assistant", .content = "ok" },
        .{ .role = "tool", .tool_name = "bash", .content = &repeat.rep("x", 4000) },
        .{ .role = "user", .content = "continue" },
        .{ .role = "assistant", .content = "done" },
    };
    const res = try elideTier(arena, &msgs, 100, &env, 0, .full);
    // Bash result may be elided, but skill result must remain intact.
    var saw_skill = false;
    for (res.msgs) |m| {
        if (m.tool_name) |tn| {
            if (std.mem.eql(u8, tn, "skill")) {
                saw_skill = true;
                try std.testing.expect(std.mem.eql(u8, m.content, skill_body));
            }
        }
    }
    try std.testing.expect(saw_skill);
}

test "Phase 7: read file tool results are preserved across compaction" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZODE_RECENT_WINDOW", "2");

    const file_body = &repeat.rep("1|const x = 1;\n", 400);
    var msgs = [_]chat.ChatMessage{
        .{ .role = "system", .content = "sys" },
        .{ .role = "assistant", .content = "reading", .tool_calls_json = "[{\"id\":\"r\"}]" },
        .{ .role = "tool", .tool_call_id = "r", .tool_name = "read", .content = file_body },
        .{ .role = "assistant", .content = "ok" },
        .{ .role = "tool", .tool_name = "bash", .content = &repeat.rep("y", 4000) },
        .{ .role = "user", .content = "go" },
        .{ .role = "assistant", .content = "done" },
    };
    const res = try elideTier(arena, &msgs, 100, &env, 0, .full);
    var saw_read = false;
    for (res.msgs) |m| {
        if (m.tool_name) |tn| {
            if (std.mem.eql(u8, tn, "read")) {
                saw_read = true;
                try std.testing.expect(std.mem.eql(u8, m.content, file_body));
            }
        }
    }
    try std.testing.expect(saw_read);
}

test "Phase 7: trimToBoundary keeps system prefix and messages after boundary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const msgs = [_]chat.ChatMessage{
        .{ .role = "system", .content = "system prompt" },
        .{ .role = "user", .content = "old question" },
        .{ .role = "assistant", .content = "old answer" },
        .{ .role = "user", .content = compaction.boundary_marker },
        .{ .role = "user", .content = "[the earlier part of this conversation was summarized to fit the context budget]\nsummary" },
        .{ .role = "user", .content = "new question" },
    };
    const trimmed = try compaction.trimToBoundary(arena, &msgs);
    try std.testing.expectEqual(@as(usize, 4), trimmed.len);
    try std.testing.expectEqualStrings("system", trimmed[0].role);
    try std.testing.expect(std.mem.indexOf(u8, trimmed[1].content, compaction.boundary_marker) != null);
    try std.testing.expectEqualStrings("new question", trimmed[3].content);
}

test "Phase 7: trimToBoundary is a no-op without boundary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const msgs = [_]chat.ChatMessage{
        .{ .role = "system", .content = "s" },
        .{ .role = "user", .content = "u" },
    };
    const trimmed = try compaction.trimToBoundary(arena, &msgs);
    try std.testing.expectEqual(msgs.len, trimmed.len);
}

test "compaction: a background result survives the caller's arena being freed" {
    // The regression behind git 04584f9: tryLaunchBg used to hand the thread a
    // slice into the turn arena. When that arena died the thread read garbage.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    const a = arena_state.allocator();
    const marker = "deep-copy survivor 8f3a";
    var msgs = std.ArrayList(chat.ChatMessage).empty;
    try msgs.append(a, .{ .role = "user", .content = try a.dupe(u8, marker) });

    var state = CompactBgState{};
    const gpa = std.heap.page_allocator; // the worker frees with the same allocator
    try std.testing.expect(tryLaunchBg(&state, gpa, msgs.items, null, 128_000));

    // The source arena is gone while the worker may still be running.
    arena_state.deinit();

    var result: ?CompactBgResult = null;
    // Time-based, not iteration-based: under a loaded test runner 500 yields
    // can pass before the worker thread is even scheduled, and the test then
    // failed with a bare `BackgroundNeverFinished` that looked like a real bug.
    const deadline = std.Io.Timestamp.now(std.testing.io, .boot).nanoseconds + 10 * std.time.ns_per_s;
    while (std.Io.Timestamp.now(std.testing.io, .boot).nanoseconds < deadline) {
        result = tryCollectBg(&state);
        if (result != null) break;
        std.Thread.yield() catch {};
    }
    const r = result orelse return error.BackgroundNeverFinished;
    defer {
        for (r.msgs) |m| gpa.free(m.content);
        gpa.free(r.msgs);
    }
    var found = false;
    for (r.msgs) |m| {
        if (std.mem.indexOf(u8, m.content, marker) != null) found = true;
    }
    try std.testing.expect(found);
}

// A deterministic failing allocator for the launch-error branch (43.6).
const FailFirstAllocator = struct {
    inner: std.mem.Allocator,
    calls: usize = 0,

    fn allocator(self: *FailFirstAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .free = free,
            .remap = remap,
            .resize = resize,
        } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FailFirstAllocator = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.calls == 1) return null;
        return self.inner.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *FailFirstAllocator = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(buf, alignment, new_len, ret_addr);
    }
    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FailFirstAllocator = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(buf, alignment, ret_addr);
    }
    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *FailFirstAllocator = @ptrCast(@alignCast(ctx));
        return self.inner.rawRemap(buf, alignment, new_len, ret_addr);
    }
};

test "compaction: a failed launch leaves state unlocked and reusable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var msgs = std.ArrayList(chat.ChatMessage).empty;
    try msgs.append(a, .{ .role = "user", .content = "x" });

    var failing = FailFirstAllocator{ .inner = std.testing.allocator };
    var state = CompactBgState{};
    try std.testing.expect(!tryLaunchBg(&state, failing.allocator(), msgs.items, null, 128_000));
    try std.testing.expect(!state.running);
    // The mutex was released on the error path. If it were still held this
    // tryLock would fail and the assertion would catch it — no threads needed.
    try std.testing.expect(state.mtx.tryLock());
    state.mtx.unlock();
}

test "summaryPromptWith keeps the user's instructions and stays bounded" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const msgs = [_]chat.ChatMessage{
        .{ .role = "user", .content = "start" },
        .{ .role = "assistant", .content = &repeat.rep("y", 4000) },
        .{ .role = "tool", .content = &repeat.rep("x", 4000) },
    };
    const p = try summaryPromptWith(arena, &msgs, "keep the API decisions");
    try std.testing.expect(std.mem.indexOf(u8, p, "keep the API decisions") != null);
    try std.testing.expect(p.len <= summary_input_limit);

    // A huge multibyte hint is clipped on a boundary, never mid-character.
    const huge = &repeat.rep("\u{00f1}", max_hint_bytes);
    const q = try summaryPromptWith(arena, &msgs, huge);
    try std.testing.expect(std.unicode.utf8ValidateSlice(q));
    try std.testing.expect(q.len <= summary_input_limit);
}

test "snip tier: the middle goes first, head and tail survive, no whole elision needed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // One old dump far outside the recent window, sized so that snipping
    // its middle (4000 -> ~1100 bytes) is enough to fit the budget.
    const big = &repeat.rep("a", 4000);
    var msgs = try arena.alloc(chat.ChatMessage, 12);
    msgs[0] = .{ .role = "system", .content = "sys" };
    for (1..12) |i| {
        if (i == 2) {
            msgs[i] = .{ .role = "tool", .content = big, .tool_call_id = "c" };
        } else if (i % 2 == 1) {
            msgs[i] = .{ .role = "assistant", .content = "thinking" };
        } else {
            msgs[i] = .{ .role = "tool", .content = "small", .tool_call_id = "c" };
        }
    }
    const before = estimateTokens(msgs);
    // Budget between the snipped estimate and the original: snip suffices.
    const res = try elideTier(arena, msgs, before - 500, null, 0, .full);
    try std.testing.expectEqual(@as(usize, 1), res.snipped);
    try std.testing.expectEqual(@as(usize, 0), res.elided);
    try std.testing.expect(!res.needs_summary);
    const snipped_msg = res.msgs[2];
    try std.testing.expect(std.mem.indexOf(u8, snipped_msg.content, "[tool result snipped:") != null);
    try std.testing.expect(snipped_msg.content.len < big.len);
    // Head and tail both survive the middle cut.
    try std.testing.expect(std.mem.startsWith(u8, snipped_msg.content, "aaa"));
    try std.testing.expect(std.mem.endsWith(u8, snipped_msg.content, "aaa"));
    // The read-cache handover knows this content is no longer whole.
    try std.testing.expectEqual(@as(usize, 2), res.elided_at[0]);
    // The recent window is still verbatim.
    try std.testing.expectEqualStrings("small", res.msgs[10].content);
}
