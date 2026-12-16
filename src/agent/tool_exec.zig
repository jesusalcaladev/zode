const std = @import("std");
const builtin = @import("builtin");
const tui = @import("app").tui;
const chat = @import("../chat.zig");
const analytics = @import("../lib/analytics.zig");
const session_mod = @import("../session.zig");
const tools_mod = @import("../tools/dispatch.zig");
const permrules = @import("../lib/permrules.zig");
const duration = @import("../lib/duration.zig");
const turn_types = @import("turn_types.zig");
const tool_summaries = @import("tool_summaries.zig");

pub const TurnCtx = turn_types.TurnCtx;
pub const ResultBudget = turn_types.ResultBudget;

pub const ParallelResult = struct { ok: usize, denied: usize };

pub fn elapsedMs(io: std.Io, t0: i128) u64 {
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    const dt = now - t0;
    if (dt <= 0) return 0;
    return @intCast(@divTrunc(dt, std.time.ns_per_ms));
}

/// Plain nanosleep, NOT `Io.sleep` (AGENTS.md detached-worker trap).
pub fn napMs(ms: u64) void {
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

/// Waits for every worker of a batch.
///
/// JOIN, never a deadline: a detached worker that outlives the batch keeps
/// writing its result into memory the caller is about to free. The old
/// `waitForBatch` gave up after 120 s and read the results anyway, so a slow
/// parallel tool (a `web_fetch` under a large `ZODE_HTTP_TIMEOUT_MS`) could
/// write into a freed arena. Tools are already bounded by their own timeouts,
/// so the join is bounded too.
pub fn joinAll(threads: []const ?std.Thread) void {
    for (threads) |maybe| if (maybe) |th| th.join();
}

pub const ParallelOps = struct {
    ctx: *anyopaque,
    toolArgSummary: *const fn (ctx: *anyopaque, name: []const u8, args_json: []const u8, arena: std.mem.Allocator) []const u8,
    toolResultSummary: *const fn (ctx: *anyopaque, name: []const u8, res: []const u8, arena: std.mem.Allocator) []const u8,
    setStatusTooling: *const fn (ctx: *anyopaque, text: []const u8) void,
    execOneCallSerial: *const fn (ctx: *anyopaque, call: TurnCtx.Call, arena: std.mem.Allocator, denied: *usize, budget: *ResultBudget) usize,
    capStoreAppendToolResult: *const fn (ctx: *anyopaque, call_id: []const u8, tool_name: []const u8, result: []const u8, arena: std.mem.Allocator, budget: *ResultBudget) void,
    noteTool: *const fn (ctx: *anyopaque) void,
};

pub fn runParallelBatch(
    m: *tui.Model,
    s: *session_mod.Session,
    t: *TurnCtx,
    from: usize,
    to: usize,
    arena: std.mem.Allocator,
    budget: *ResultBudget,
    io: std.Io,
    perm_rules: permrules.Set,
    ops: ParallelOps,
) ParallelResult {
    const n = to - from;
    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;

    // ONE group header while the wave runs: putting all the per-call headers
    // up front and all the results afterwards makes a 3-tool batch unreadable
    // (you cannot tell which result came from which call). Each worker now
    // paints its own header/result pair as it finishes, so the wave ARRIVES
    // in completion order; the session still appends in call order below
    // (the wire's order is the model's, the painting's is time's).
    var batch_buf: [128]u8 = undefined;
    // A wave can hold reads, greps and edits at once. Calling all of them
    // "searches" was a lie the strip told about work it was not doing.
    const batch_label = std.mem.print(&batch_buf, "{d} tools in parallel", .{n}) catch "working";
    var group_buf: [160]u8 = undefined;
    const group_label = std.mem.print(&group_buf, "*{s}*", .{batch_label}) catch "*Batch*";
    m.pushKindEx(.tool_run, group_label, m.quiet_output and !m.tool_lines_visible);
    ops.setStatusTooling(ops.ctx, batch_label);
    m.toolRunEnd();

    const Job = struct {
        name: []const u8,
        args: []const u8,
        id: []const u8,
        text: []const u8,
        ms: u64,
        err: bool,
        /// The worker already painted this call's header/result pair (live,
        /// in completion order). The join loop then only appends to the
        /// session — painting again would duplicate the pair.
        painted: bool = false,
        /// `text` came from a stream-time pre-execution and is gpa-owned by
        /// this Job (transferred at take): the join loop frees it even on
        /// the error branch, where the static error name must NOT be freed.
        owned: bool = false,
    };
    var results = arena.alloc(Job, n) catch {
        var ok: usize = 0;
        var denied: usize = 0;
        for (t.calls.items[from..to]) |call| {
            ok += ops.execOneCallSerial(ops.ctx, call, arena, &denied, budget);
        }
        return .{ .ok = ok, .denied = denied };
    };
    @memset(results, .{ .name = "", .args = "", .id = "", .text = "", .ms = 0, .err = false, .painted = false, .owned = false });
    for (t.calls.items[from..to], 0..) |call, k| {
        results[k].args = ops.toolArgSummary(ops.ctx, call.name, call.args_json, arena);
    }

    const Ctx = struct {
        call: TurnCtx.Call,
        out: *Job,
        m: *tui.Model,
        io: std.Io,
        perm_rules: permrules.Set,
        parallel: ParallelOps,
        t: *TurnCtx,
    };
    const threads = arena.alloc(?std.Thread, n) catch {
        var ok: usize = 0;
        var denied: usize = 0;
        for (t.calls.items[from..to]) |call| {
            ok += ops.execOneCallSerial(ops.ctx, call, arena, &denied, budget);
        }
        return .{ .ok = ok, .denied = denied };
    };
    @memset(threads, null);
    var ctxs = arena.alloc(Ctx, n) catch return .{ .ok = 0, .denied = 0 };
    m.beginToolBatch(n);
    defer m.endToolBatch();
    for (t.calls.items[from..to], 0..) |call, k| {
        ctxs[k] = .{ .call = call, .out = &results[k], .m = m, .io = io, .perm_rules = perm_rules, .parallel = ops, .t = t };
    }
    const Runner = struct {
        fn run(ctx: *Ctx) void {
            ctx.m.beginWorker();
            defer ctx.m.endWorker();
            ctx.m.toolBatchStarted();
            defer ctx.m.toolBatchFinished();
            const call_t0 = std.Io.Timestamp.now(ctx.io, .real).nanoseconds;
            var astate = std.heap.ArenaAllocator.init(ctx.m.allocator);
            defer astate.deinit();
            const a = astate.allocator();
            // Already executed during the stream: take the result (this
            // joins its thread) instead of running the call a second time.
            // The text changes owner here (TurnCtx → this Job).
            if (ctx.t.takePre(ctx.call.id)) |taken| {
                ctx.out.err = taken.err;
                ctx.out.text = taken.text;
                ctx.out.owned = true;
                ctx.out.ms = taken.ms;
                paint(ctx, a, null);
                return;
            }
            const text = tools_mod.executeTeam(ctx.io, ctx.call.name, ctx.call.args_json, a, &ctx.m.bg, &ctx.m.reads, &ctx.m.tasks, ctx.perm_rules, &ctx.m.team, "lead") catch |err| {
                ctx.out.err = true;
                // The same described error the serial path sends the model
                // (what failed + the remedy), not the raw error name: in a
                // parallel batch the model acts on this text alone.
                if (ctx.m.allocator.dupe(u8, tools_mod.describeError(a, err, ctx.call.name, ctx.call.args_json))) |described| {
                    ctx.out.text = described;
                    ctx.out.owned = true;
                } else |_| {
                    ctx.out.text = @constCast(@errorName(err));
                }
                ctx.out.ms = elapsedMs(ctx.io, call_t0);
                paint(ctx, a, null);
                return;
            };
            ctx.out.text = ctx.m.allocator.dupe(u8, text) catch "";
            ctx.out.ms = elapsedMs(ctx.io, call_t0);
            paint(ctx, a, text);
        }

        /// Paints this call's pair NOW, in completion order, instead of
        /// waiting for the join: a wave of three reads visibly ARRIVES one
        /// by one. `pushToolStart`/`pushToolDone` enqueue under the Model
        /// lock (the same queue subagents paint from), so this is safe from
        /// a worker; the shared `tool_run`/`last_tool` slots can swap the
        /// language chip between two file tools finishing at the same
        /// instant — cosmetic only, every string is owned by the callee.
        /// Session appends stay on the joining thread, in call order.
        fn paint(ctx: *Ctx, a: std.mem.Allocator, text: ?[]const u8) void {
            ctx.out.painted = true;
            // Mirror of the join loop's branches below, so painting here vs
            // there is indistinguishable in the transcript.
            if (ctx.out.err and text == null and ctx.out.text.len == 0) {
                ctx.m.pushToolStart(ctx.call.name, ctx.out.args);
                ctx.m.pushToolDone(ctx.call.name, "failed", ctx.out.ms, "the parallel call failed", false);
                return;
            }
            const body = text orelse ctx.out.text;
            const summary = ctx.parallel.toolResultSummary(ctx.parallel.ctx, ctx.call.name, body, a);
            ctx.m.pushToolStart(ctx.call.name, ctx.out.args);
            ctx.m.pushToolDone(ctx.call.name, summary, ctx.out.ms, body, !ctx.out.err and !tool_summaries.resultIsFailure(ctx.call.name, body));
        }
    };
    for (ctxs, 0..) |*c, k| {
        threads[k] = std.Thread.spawn(.{}, Runner.run, .{c}) catch {
            Runner.run(c);
            continue;
        };
    }
    joinAll(threads);

    var ok: usize = 0;
    for (results, 0..) |r, k| {
        const call = t.calls.items[from + k];
        if (r.text.len == 0 and r.err) {
            // Already painted in completion order by the worker when it ran.
            if (!r.painted) {
                m.pushToolStart(call.name, r.args);
                m.pushToolDone(call.name, "failed", r.ms, "the parallel call failed", false);
            }
            s.appendToolResult(call.id, call.name, "the parallel call failed") catch {};
            if (r.owned and r.text.len > 0) m.allocator.free(r.text);
            continue;
        }
        ok += 1;
        ops.noteTool(ops.ctx);
        if (!r.painted) {
            const summary = ops.toolResultSummary(ops.ctx, call.name, r.text, arena);
            m.pushToolStart(call.name, r.args);
            m.pushToolDone(call.name, summary, r.ms, r.text, !r.err and !tool_summaries.resultIsFailure(call.name, r.text));
        }
        ops.capStoreAppendToolResult(ops.ctx, call.id, call.name, r.text, arena, budget);
        // Success text is a fresh dupe (free always); error text is a
        // static name UNLESS the worker described it (owned) — free
        // exactly the owned ones, never the static name.
        if (!r.err or r.owned) m.allocator.free(r.text);
    }

    const total_ms = elapsedMs(io, t0);
    var sum_buf: [128]u8 = undefined;
    var dur_buf: [24]u8 = undefined;
    const sum = std.mem.print(&sum_buf, "{d} tools in parallel · {s}", .{
        n,
        duration.format(&dur_buf, total_ms),
    }) catch "tools in parallel";
    ops.setStatusTooling(ops.ctx, sum);
    return .{ .ok = ok, .denied = 0 };
}

const taskstore = @import("../lib/taskstore.zig");

pub fn taskBatchEnd(calls: []const TurnCtx.Call, from: usize) usize {
    var jt = from + 1;
    while (jt < calls.len and std.mem.eql(u8, calls[jt].name, "task")) jt += 1;
    return jt;
}

pub fn bindTasks(io: std.Io, m: *tui.Model, s: *session_mod.Session) void {
    const sp = s.path orelse return;
    var buf: [512]u8 = undefined;
    const path = taskstore.pathForSession(&buf, sp) catch return;
    m.tasks.bind(io, path);
}

pub const ToolCallsOps = struct {
    ctx: *anyopaque,
    askCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    skillCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    reviewCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    advisorCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    configCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    sendUserMessageCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    worktreeCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    scheduleCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    memoryCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    taskCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *ResultBudget) usize,
    runTaskBatch: *const fn (*anyopaque, *tui.Model, *session_mod.Session, *TurnCtx, usize, usize, std.mem.Allocator, *ResultBudget) ParallelResult,
    execOneCall: *const fn (*anyopaque, *tui.Model, *session_mod.Session, TurnCtx.Call, std.mem.Allocator, *usize, *ResultBudget) usize,
    parallel: ParallelOps,
    perm_rules: permrules.Set,
    /// Any user hooks loaded: parallel workers cannot run hooks, so a
    /// loaded hook set forces the serial path (which fires them).
    hooks_loaded: bool = false,
};

pub const cancelled_result = "cancelled by the user (ESC) before the tool ran";

/// Answers every remaining call of the message after a cancel.
///
/// The wire of the next request IS the session: a tool call with no tool result
/// is rejected by providers, and a resumed session would carry the hole
/// forever. Returns how many results were written.
pub fn appendCancelledResults(s: *session_mod.Session, calls: []const TurnCtx.Call, from: usize) usize {
    var n: usize = 0;
    for (calls[from..]) |call| {
        s.appendToolResult(call.id, call.name, cancelled_result) catch {};
        n += 1;
    }
    return n;
}

/// Whether a call may run in a parallel worker batch. Workers call
/// `executeTeam` directly — no dialog, no hooks — so only a call the
/// serial path would run WITHOUT either is clean: no hooks loaded at all,
/// no deny/ask rule on the tool or anywhere in its permission union, and
/// no risky path. Anything else takes the serial path, which asks and
/// fires hooks exactly as it always has.
pub fn parallelClean(hooks_loaded: bool, rules: permrules.Set, call: TurnCtx.Call, arena: std.mem.Allocator) bool {
    if (hooks_loaded) return false;
    const subjects = tools_registry.callSubjects(call.name, call.args_json, arena);
    if (permDecisionWithPolicy(rules, call.name, subjects)) |d| {
        if (d.action != .allow) return false;
    }
    for (tools_registry.callPermissionTools(call.name, call.args_json, arena)) |pt| {
        if (!tools_registry.needsPermission(pt)) continue;
        const d = permDecisionWithPolicy(rules, pt, subjects) orelse return false;
        if (d.action != .allow) return false;
    }
    if (tools_registry.riskyPaths(call.name, call.args_json, arena).len > 0) return false;
    return true;
}

pub fn execToolCalls(
    m: *tui.Model,
    s: *session_mod.Session,
    t: *TurnCtx,
    io: std.Io,
    ops: ToolCallsOps,
) !void {
    const gpa = m.allocator;
    bindTasks(io, m, s);
    var astate = std.heap.ArenaAllocator.init(gpa);
    defer astate.deinit();
    const arena = astate.allocator();
    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;
    var ran: usize = 0;
    var denied: usize = 0;
    var budget: ResultBudget = .{};

    var i: usize = 0;
    while (i < t.calls.items.len) {
        // ESC may arrive between two calls of the same assistant message. Stop
        // the queue, but answer every remaining call first: the next wire is
        // the session, and an assistant message whose tool calls have no
        // matching tool results is a malformed conversation (resume included).
        if (chat.cancel_current.load(.seq_cst)) {
            for (t.calls.items[i..]) |rest| {
                m.pushToolStart(rest.name, ops.parallel.toolArgSummary(ops.ctx, rest.name, rest.args_json, arena));
                m.pushToolDone(rest.name, "cancelled", 0, cancelled_result, false);
            }
            _ = appendCancelledResults(s, t.calls.items, i);
            break;
        }
        const call = t.calls.items[i];

        // A todo/task-graph write restarts the open-work reminder clock
        // (loop_iter re-injects the list after 10 quiet iterations).
        if (std.mem.eql(u8, call.name, "todo") or
            std.mem.eql(u8, call.name, "task_create") or
            std.mem.eql(u8, call.name, "task_update") or
            std.mem.eql(u8, call.name, "task_stop"))
        {
            m.iters_since_task_write = 0;
        }

        if (std.mem.eql(u8, call.name, "ask")) {
            i += 1;
            ran += ops.askCall(ops.ctx, m, s, call, arena, &budget);
            continue;
        }
        if (std.mem.eql(u8, call.name, "skill")) {
            i += 1;
            ran += ops.skillCall(ops.ctx, m, s, call, arena, &budget);
            continue;
        }
        if (std.mem.eql(u8, call.name, "review")) {
            i += 1;
            ran += ops.reviewCall(ops.ctx, m, s, call, arena, &budget);
            continue;
        }
        if (std.mem.eql(u8, call.name, "advisor")) {
            i += 1;
            ran += ops.advisorCall(ops.ctx, m, s, call, arena, &budget);
            continue;
        }
        if (std.mem.eql(u8, call.name, "config")) {
            i += 1;
            ran += ops.configCall(ops.ctx, m, s, call, arena, &budget);
            continue;
        }
        if (std.mem.eql(u8, call.name, "send_user_message")) {
            i += 1;
            ran += ops.sendUserMessageCall(ops.ctx, m, s, call, arena, &budget);
            continue;
        }
        if (std.mem.eql(u8, call.name, "worktree")) {
            i += 1;
            ran += ops.worktreeCall(ops.ctx, m, s, call, arena, &budget);
            continue;
        }
        if (std.mem.eql(u8, call.name, "schedule")) {
            i += 1;
            ran += ops.scheduleCall(ops.ctx, m, s, call, arena, &budget);
            continue;
        }
        if (std.mem.eql(u8, call.name, "memory")) {
            i += 1;
            ran += ops.memoryCall(ops.ctx, m, s, call, arena, &budget);
            continue;
        }
        if (std.mem.eql(u8, call.name, "task")) {
            const jt = taskBatchEnd(t.calls.items, i);
            if (jt - i == 1) {
                i += 1;
                ran += ops.taskCall(ops.ctx, m, s, call, arena, &budget);
            } else {
                const r = ops.runTaskBatch(ops.ctx, m, s, t, i, jt, arena, &budget);
                ran += r.ok + r.denied;
                i = jt;
            }
            continue;
        }

        var batch: usize = i;
        while (batch < t.calls.items.len and tools_mod.isParallelSafe(t.calls.items[batch].name)) batch += 1;

        // A parallel-safe RUN only goes parallel when every call in it is
        // preflight-clean (no dialog would be skipped, no hook bypassed).
        // One unclean call sends the whole run through the serial path,
        // one call at a time, results still in order.
        var run_clean = batch - i > 1;
        if (run_clean) {
            for (t.calls.items[i..batch]) |c| {
                if (!parallelClean(ops.hooks_loaded, ops.perm_rules, c, arena)) {
                    run_clean = false;
                    break;
                }
            }
        }

        if (run_clean) {
            const n = runParallelBatch(m, s, t, i, batch, arena, &budget, io, ops.perm_rules, ops.parallel);
            ran += n.ok;
            denied += n.denied;
            i = batch;
            continue;
        }

        i += 1;
        ran += ops.execOneCall(ops.ctx, m, s, call, arena, &denied, &budget);
    }

    // Repetition/no-progress guards (operates on model state). One call at a
    // time: the guard's state is in `m.repeats`, so the pass is the same and
    // there is nothing to allocate.
    for (t.calls.items) |c| {
        if (m.repeats.noteMessage(&.{.{ .name = c.name, .args_json = c.args_json }}).hit) |which| {
            if (m.loop_repeated == null) m.loop_repeated = which;
        }
    }

    s.flush();
    const total_ms = elapsedMs(io, t0);
    const tools_status = std.fmt.allocPrint(
        gpa,
        "{d} tool{s} · {d}.{d}s{s}",
        .{
            ran,
            if (ran == 1) "" else "s",
            total_ms / 1000,
            (total_ms % 1000) / 100,
            if (denied > 0) " · denied" else "",
        },
    ) catch "tools done";
    ops.parallel.setStatusTooling(ops.ctx, tools_status);
}

const pathsafe = @import("../lib/pathsafe.zig");
const hooks_mod = @import("../lib/hooks.zig");
const cmdsafety = @import("../lib/cmdsafety.zig");
const sandbox_mod = @import("../lib/sandbox.zig");
const toolstore = @import("../lib/toolstore.zig");
const resultcap = @import("../lib/resultcap.zig");
const tools_registry = @import("../tools/registry.zig");
const tool_exec_policy = @import("tool_exec_policy.zig");
const tool_exec_perm = @import("tool_exec_perm.zig");
const tool_exec_preflight = @import("tool_exec_preflight.zig");

pub const ExecState = struct {
    io: std.Io,
    yolo: bool,
    read_only: bool,
    environ: ?*const std.process.Environ.Map,
    perm_rules: permrules.Set,
    hooks_set: *hooks_mod.Set,
    accept_edits: bool,
    // sandbox detection is IO; caller may provide result or we detect via callback
    /// Result of executing this very call during the stream (see
    /// `TurnCtx.PreResult`). When set, the execution below is skipped and
    /// this text/ms are used verbatim — permissions, hooks and painting
    /// still run here, in the usual order, because the pre-execution gate
    /// only admitted calls that need none of them to decide.
    pre_text: ?[]const u8 = null,
    pre_ms: u64 = 0,
    pre_err: bool = false,
};

pub fn capStoreAppendToolResult(
    s: *session_mod.Session,
    io: std.Io,
    call_id: []const u8,
    tool_name: []const u8,
    result: []const u8,
    arena: std.mem.Allocator,
    budget: *ResultBudget,
) void {
    const tool_cap = tools_registry.resultCap(tool_name);
    var result_text: []const u8 = result;
    // Spill only capped tools. cap==0 (`read`) is unbounded by design and
    // is never persisted: spilling it recreated the read→spill→read loop
    // the unbounded cap exists to avoid. The aggregate budget below still
    // bounds what reaches the wire. Files are named by call id, so a
    // resumed session can never overwrite an earlier stored result.
    if (tool_cap != 0 and result.len > tool_cap) {
        if (s.path) |spath| {
            const stored = toolstore.storeResult(arena, io, spath, call_id, result);
            if (stored.stored) result_text = stored.text;
        }
    }
    const budget_cap = budget.capFor(tool_cap);
    var final_text = result_text;
    if (toolstore.extractStoredPath(result_text)) |_| {
        if (s.result_caps.find(call_id)) |rec| {
            if (!rec.cut) {
                final_text = result_text;
            } else {
                const capped = resultcap.frozenCapResult(&s.result_caps, s.allocator, arena, call_id, result_text, @max(budget_cap, rec.bytes_kept)) catch resultcap.Capped{ .text = result_text, .cut = false };
                final_text = capped.text;
            }
        } else {
            s.result_caps.record(s.allocator, call_id, result_text.len, false) catch {};
            final_text = result_text;
        }
    } else {
        const capped = resultcap.frozenCapResult(&s.result_caps, s.allocator, arena, call_id, result_text, budget_cap) catch resultcap.Capped{ .text = result_text, .cut = false };
        final_text = capped.text;
    }
    budget.charge(final_text.len);
    s.saveCapsSidecar();
    s.appendToolResult(call_id, tool_name, final_text) catch {};
}

pub const PermAnswer = enum { allow, allow_always, allow_sandbox, deny, none };

pub const ExecOneOps = struct {
    ctx: *anyopaque,
    toolArgSummary: *const fn (*anyopaque, []const u8, []const u8, std.mem.Allocator) []const u8,
    toolTimelineLabel: *const fn (*anyopaque, []const u8, []const u8, []const u8, std.mem.Allocator) []const u8,
    toolResultSummary: *const fn (*anyopaque, []const u8, []const u8, std.mem.Allocator) []const u8,
    setStatusTooling: *const fn (*anyopaque, *tui.Model, []const u8) void,
    pushToolStart: *const fn (*anyopaque, *tui.Model, []const u8, []const u8) void,
    pushToolDone: *const fn (*anyopaque, *tui.Model, []const u8, []const u8, u64, []const u8, ?bool) void,
    permAutoAllowed: *const fn (*anyopaque, []const u8, []const u8, []const u8, std.mem.Allocator) bool,
    permNeedsDialog: *const fn (*anyopaque, []const []const u8) bool,
    rememberAlwaysAllow: *const fn (*anyopaque, *tui.Model, []const u8, []const u8, []const u8, []const []const u8, std.mem.Allocator) void,
    requestPermission: *const fn (*anyopaque, *tui.Model, []const u8, []const u8) PermAnswer,
    requestPermissionOnce: *const fn (*anyopaque, *tui.Model, []const u8, []const u8) PermAnswer,
    setPermSuggestion: *const fn (*anyopaque, *tui.Model, []const u8) void,
    setPermRule: *const fn (*anyopaque, *tui.Model, []const u8) void,
    setPermSandboxAvailable: *const fn (*anyopaque, *tui.Model, bool) void,
    permSuggestion: *const fn (*anyopaque, []const u8, []const u8, std.mem.Allocator) ?[]const u8,
    sandboxAvailable: *const fn (*anyopaque, []const u8, std.mem.Allocator) bool,
    bashCommandOf: *const fn (*anyopaque, []const u8, std.mem.Allocator) []const u8,
    filePathOf: *const fn (*anyopaque, []const u8, std.mem.Allocator) ?[]const u8,
    snapshotForUndo: *const fn (*anyopaque, *tui.Model, []const u8, std.mem.Allocator) void,
    prepareImage: *const fn (*anyopaque, *tui.Model, []const u8) ?[]const u8,
    applyPlanCall: *const fn (*anyopaque, *tui.Model, []const u8, std.mem.Allocator) void,
    applyGoalCall: *const fn (*anyopaque, *tui.Model, []const u8, std.mem.Allocator) void,
    noteTool: *const fn (*anyopaque) void,
    noteDenied: *const fn (*anyopaque) void,
    noteRead: *const fn (*anyopaque) void,
    pushFileDiffAndNote: *const fn (*anyopaque, *tui.Model, []const u8, []const u8, []const u8) void,
};

pub fn permDecisionWithPolicy(perm_rules: permrules.Set, tool: []const u8, subjects: []const []const u8) ?permrules.Decision {
    if (permrules.decide(perm_rules.rules, tool, subjects)) |d| return d;
    for (subjects) |sub| {
        const v = pathsafe.checkWrite(sub);
        if (v == .ok) continue;
        return .{
            .action = .ask,
            .rule = .{
                .tool = tool,
                .pattern = sub,
                .action = .ask,
                .source = .policy,
                .text = switch (v) {
                    .dangerous => |d| d.what,
                    else => "a protected path",
                },
            },
        };
    }
    return null;
}

/// Fires PostToolUseFailure for a failed call and returns the result text
/// with any hook notes appended (the model sees them; the painted body is
/// the same text). The subject is the failure text, UTF-8-safely clipped —
/// hook matchers read it, command hooks do not need the whole result.
fn firePostToolUseFailure(
    m: *tui.Model,
    state: ExecState,
    call: TurnCtx.Call,
    text: []const u8,
    arena: std.mem.Allocator,
) []const u8 {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    const subject = trimmed[0..resultcap.validPrefixBytes(trimmed, 2000)];
    const hook_res = hooks_mod.fire(m.allocator, state.hooks_set, .{
        .event = .PostToolUseFailure,
        .tool = call.name,
        .subject = subject,
        .args_json = call.args_json,
        .tool_use_id = call.id,
        .result_text = text,
    }, state.io) catch return text;
    defer if (hook_res.len > 0) hooks_mod.freeResults(m.allocator, hook_res);
    if (hooks_mod.notesText(m.allocator, hook_res) catch null) |note| {
        defer m.allocator.free(note);
        return std.fmt.allocPrint(arena, "{s}\n\n[hook note]\n{s}", .{ text, note }) catch text;
    }
    return text;
}

pub fn execOneCall(
    m: *tui.Model,
    s: *session_mod.Session,
    call: TurnCtx.Call,
    arena: std.mem.Allocator,
    denied: *usize,
    budget: *ResultBudget,
    state: ExecState,
    ops: ExecOneOps,
) usize {
    const arg = ops.toolArgSummary(ops.ctx, call.name, call.args_json, arena);
    const label = ops.toolTimelineLabel(ops.ctx, call.name, call.args_json, arg, arena);
    ops.pushToolStart(ops.ctx, m, call.name, label);
    ops.setStatusTooling(ops.ctx, m, label);

    if (std.mem.eql(u8, call.name, "bash")) {
        switch (tool_exec_policy.checkBashForbidden(call.args_json, arena)) {
            .ok => {},
            .forbidden => |msg| {
                ops.pushToolDone(ops.ctx, m, call.name, "refused: interactive command", 0, msg, false);
                capStoreAppendToolResult(s, state.io, call.id, call.name, msg, arena, budget);
                return 0;
            },
        }
    }

    const reads_only = tool_exec_policy.callReadsOnly(call.name, call.args_json, arena);
    if (tool_exec_policy.shouldBlockReadOnly(state.read_only, call.name, call.args_json, arena)) {
        m.plan_write_blocked_this_turn = true;
        ops.pushToolDone(ops.ctx, m, call.name, "blocked by plan mode", 0, tool_exec_policy.read_only_text, false);
        capStoreAppendToolResult(s, state.io, call.id, call.name, tool_exec_policy.read_only_text, arena, budget);
        return 0;
    }

    // Schema validation BEFORE any dialog: asking permission for a call
    // that cannot run wastes the user's decision and teaches the model
    // that malformed calls get asked about. The message names the field;
    // the model retries with corrected arguments.
    if (tools_registry.validateArgsMessage(arena, call.name, call.args_json)) |vmsg| {
        ops.pushToolDone(ops.ctx, m, call.name, "invalid arguments", 0, vmsg, false);
        capStoreAppendToolResult(s, state.io, call.id, call.name, vmsg, arena, budget);
        return 0;
    }

    const subjects = tools_mod.callSubjects(call.name, call.args_json, arena);
    const rule_decision = permDecisionWithPolicy(state.perm_rules, call.name, subjects);
    const rp = tool_exec_preflight.rulePreflight(rule_decision, arena);
    if (rp.denied_msg) |msg| {
        ops.pushToolDone(ops.ctx, m, call.name, "refused by a rule", 0, msg, false);
        capStoreAppendToolResult(s, state.io, call.id, call.name, msg, arena, budget);
        return 0;
    }
    const rule_allowed = rp.allowed;
    const rule_match_text = rp.ask_text;

    // PreToolUse hooks run BEFORE any dialog (the reference order): a
    // block here spares the user a permission question about a call that
    // will not run; an `allow` still goes through the rule re-check below
    // before it may skip the dialog; `updatedInput` rewrites the args the
    // dialog and the execution both see. The ctx carries the raw args and
    // the tool_use id, so a hook can decide on more than the subject line.
    const call_t0 = std.Io.Timestamp.now(state.io, .real).nanoseconds;
    var exec_args: []const u8 = call.args_json;
    var hook_allow = false;
    {
        const hook_subj = if (subjects.len > 0) subjects[0] else "";
        const hook_res = hooks_mod.fire(m.allocator, state.hooks_set, .{
            .event = .PreToolUse,
            .tool = call.name,
            .subject = hook_subj,
            .args_json = call.args_json,
            .tool_use_id = call.id,
        }, state.io) catch &[_]hooks_mod.RunResult{};
        defer if (hook_res.len > 0) hooks_mod.freeResults(m.allocator, hook_res);
        if (hooks_mod.blockedReason(m.allocator, hook_res, .PreToolUse) catch null) |reason| {
            defer m.allocator.free(reason);
            const ms = elapsedMs(state.io, call_t0);
            ops.pushToolDone(ops.ctx, m, call.name, "blocked by hook", ms, reason, false);
            capStoreAppendToolResult(s, state.io, call.id, call.name, reason, arena, budget);
            return 0;
        }
        if (hooks_mod.updatedInput(hook_res)) |ui| exec_args = arena.dupe(u8, ui) catch exec_args;
        if (hooks_mod.permissionDecision(hook_res)) |pd| {
            if (pd == .allow) hook_allow = true;
        }
    }
    // A hook `allow` earns the dialog skip only if the (possibly rewritten)
    // call still does not ask under the rules: deny rules already returned
    // above; an ask verdict on the new args reinstates the dialog.
    const hook_skip_dialog = hook_allow and blk: {
        const subjects2 = tools_registry.callSubjects(call.name, exec_args, arena);
        const d2 = permDecisionWithPolicy(state.perm_rules, call.name, subjects2);
        break :blk d2 == null or d2.?.action == .allow;
    };

    const risky = tools_mod.riskyPaths(call.name, call.args_json, arena);
    var risky_allowed = false;
    if (risky.len > 0 and !state.yolo and !rule_allowed) {
        var asked = false;
        for (risky) |p| {
            const v = pathsafe.checkWrite(p);
            if (v == .ok) continue;
            if (asked) continue;
            asked = true;
            var dbuf: [384]u8 = undefined;
            const risky_why = switch (v) { .dangerous => |d| d.why, else => "" };
            const detail = tool_exec_perm.formatRiskyPathDetail(p, risky_why, &dbuf);
            switch (ops.requestPermissionOnce(ops.ctx, m, call.name, detail)) {
                .allow, .allow_sandbox, .allow_always => {
                    pathsafe.approve(p);
                    risky_allowed = true;
                },
                .deny, .none => {
                    denied.* += 1;
                    ops.noteDenied(ops.ctx);
                    const msg = pathsafe.refusalText(arena, v);
                    ops.pushToolDone(ops.ctx, m, call.name, "refused: sensitive path", 0, msg, false);
                    capStoreAppendToolResult(s, state.io, call.id, call.name, msg, arena, budget);
                    return 0;
                },
            }
        }
    }

    const perm_tools = tools_mod.callPermissionTools(call.name, call.args_json, arena);
    const auto_allowed = ops.permAutoAllowed(ops.ctx, call.name, arg, call.args_json, arena);
    const no_dialog = reads_only;
    if (!hook_skip_dialog and tool_exec_preflight.needsPermissionDialog(state.yolo, auto_allowed, risky_allowed, rule_allowed, no_dialog, ops.permNeedsDialog(ops.ctx, perm_tools))) {
        var dbuf: [384]u8 = undefined;
        var detail: []const u8 = if (std.mem.eql(u8, call.name, "batch"))
            tools_mod.batchPermissionDetail(call.args_json, arena)
        else
            std.mem.print(&dbuf, "{s} {s}", .{ call.name, arg }) catch call.name;
        if (std.mem.eql(u8, call.name, "bash")) {
            detail = tool_exec_policy.enrichBashPermissionDetail(detail, arg, arena);
        }
        if (ops.permSuggestion(ops.ctx, call.name, call.args_json, arena)) |sugg| {
            ops.setPermSuggestion(ops.ctx, m, sugg);
        } else {
            ops.setPermSuggestion(ops.ctx, m, "");
        }
        if (rule_match_text.len > 0) ops.setPermRule(ops.ctx, m, rule_match_text) else ops.setPermRule(ops.ctx, m, "");
        if (std.mem.eql(u8, call.name, "bash")) {
            const cmdv = ops.bashCommandOf(ops.ctx, call.args_json, arena);
            if (ops.sandboxAvailable(ops.ctx, cmdv, arena)) ops.setPermSandboxAvailable(ops.ctx, m, true);
        }
        // PermissionRequest hooks
        var hook_perm_answer: ?PermAnswer = null;
        const hook_subj = if (subjects.len > 0) subjects[0] else detail;
        const hook_res = hooks_mod.fire(m.allocator, state.hooks_set, .{ .event = .PermissionRequest, .tool = call.name, .subject = hook_subj, .prompt = detail }, state.io) catch &[_]hooks_mod.RunResult{};
        defer if (hook_res.len > 0) hooks_mod.freeResults(m.allocator, hook_res);
        if (hooks_mod.permissionDecision(hook_res)) |pd| {
            hook_perm_answer = switch (pd) { .allow => .allow, .deny => .deny, .ask => null };
        }
        const perm_answer = hook_perm_answer orelse ops.requestPermission(ops.ctx, m, call.name, detail);
        switch (perm_answer) {
            .allow => {},
            .allow_sandbox => {
                if (std.mem.eql(u8, call.name, "bash")) exec_args = tool_exec_perm.withSandboxArg(arena, call.args_json);
            },
            .allow_always => ops.rememberAlwaysAllow(ops.ctx, m, call.name, arg, call.args_json, perm_tools, arena),
            .deny, .none => {
                denied.* += 1;
                ops.noteDenied(ops.ctx);
                ops.pushToolDone(ops.ctx, m, call.name, "denied: permission required", 0, "denied", false);
                capStoreAppendToolResult(s, state.io, call.id, call.name, "denied: permission required", arena, budget);
                return 0;
            },
        }
    }

    var before: ?[]const u8 = null;
    if (std.mem.eql(u8, call.name, "batch")) {
        for (tools_mod.callTouchedPaths(call.name, call.args_json, arena)) |pth| ops.snapshotForUndo(ops.ctx, m, pth, arena);
    } else if (tool_exec_policy.touchesFile(call.name)) {
        if (ops.filePathOf(ops.ctx, call.args_json, arena)) |pth| {
            if (std.Io.Dir.cwd().readFileAlloc(state.io, pth, arena, .limited(4 * 1024 * 1024))) |content| {
                before = content;
                m.snapshotFile(pth, content, true);
            } else |err| {
                switch (err) { error.FileNotFound => m.snapshotFile(pth, "", false), else => {} }
            }
        }
    }

    if (std.mem.eql(u8, call.name, "read")) {
        if (ops.prepareImage(ops.ctx, m, call.args_json)) |res| {
            s.appendToolResult(call.id, call.name, res) catch {};
            ops.noteTool(ops.ctx);
            return 0;
        }
    }
    if (std.mem.eql(u8, call.name, "todo")) ops.applyPlanCall(ops.ctx, m, call.args_json, arena);
    if (std.mem.eql(u8, call.name, "goal")) ops.applyGoalCall(ops.ctx, m, call.args_json, arena);

    // (PreToolUse hooks already ran above, before any dialog.)

    var res: []const u8 = undefined;
    if (state.pre_text) |pt| {
        // Executed during the stream; the error text was already shaped by
        // the pre-execution thread (describeError there), so it paints the
        // same "failed" pair the catch below paints for a live error.
        res = arena.dupe(u8, pt) catch pt;
        if (state.pre_err) {
            res = firePostToolUseFailure(m, state, call, res, arena);
            ops.pushToolDone(ops.ctx, m, call.name, "failed", state.pre_ms, res, false);
            s.appendToolResult(call.id, call.name, res) catch {};
            return 0;
        }
    } else {
        res = tools_mod.executeTeam(state.io, call.name, exec_args, arena, &m.bg, &m.reads, &m.tasks, state.perm_rules, &m.team, "lead") catch |err| {
            const ms = elapsedMs(state.io, call_t0);
            const emsg = tools_mod.describeError(arena, err, call.name, call.args_json);
            const with_notes = firePostToolUseFailure(m, state, call, emsg, arena);
            ops.pushToolDone(ops.ctx, m, call.name, "failed", ms, with_notes, false);
            s.appendToolResult(call.id, call.name, with_notes) catch {};
            return 0;
        };
    }
    // PostToolUse hooks
    {
        const hook_subj = if (subjects.len > 0) subjects[0] else "";
        const hook_res = hooks_mod.fire(m.allocator, state.hooks_set, .{
            .event = .PostToolUse,
            .tool = call.name,
            .subject = hook_subj,
            .args_json = exec_args,
            .tool_use_id = call.id,
            .result_text = res,
        }, state.io) catch &[_]hooks_mod.RunResult{};
        defer if (hook_res.len > 0) hooks_mod.freeResults(m.allocator, hook_res);
        if (hooks_mod.notesText(m.allocator, hook_res) catch null) |note| {
            defer m.allocator.free(note);
            res = std.fmt.allocPrint(arena, "{s}\n\n[hook note]\n{s}", .{ res, note }) catch res;
        }
    }
    const wrote = m.auto_check.noteWrite(call.name, call.args_json);
    m.auto_check.afterTool(&m.bg, state.io, wrote);
    // The suite's evidence: the model runs the project's tests with `bash`
    // (or polls the job with `bash_output`), and the gate records what it proved.
    m.auto_check.noteToolOutcome(state.io, call.name, call.args_json, res, arena);
    const ms = if (state.pre_text != null) state.pre_ms else elapsedMs(state.io, call_t0);
    analytics.record(.{ .kind = .tool, .name = call.name, .value = ms });
    ops.noteTool(ops.ctx);
    if (TurnStats_isReadOnlyTool(call.name)) ops.noteRead(ops.ctx);
    if (std.mem.eql(u8, call.name, "bash") and startedBackground(res)) m.bench.bg_jobs += 1;
    // The diff paints BEFORE the result line, like the reference: header,
    // diff, then a one-word `applied`. The old order (summary, then diff)
    // said the same thing twice, once before the change and once after it.
    var diff_shown = false;
    if (before) |old| {
        if (ops.filePathOf(ops.ctx, call.args_json, arena)) |pth| {
            const after = std.Io.Dir.cwd().readFileAlloc(state.io, pth, arena, .limited(4 * 1024 * 1024)) catch {
                s.appendToolResult(call.id, call.name, res) catch {};
                return 1;
            };
            ops.pushFileDiffAndNote(ops.ctx, m, old, after, pth);
            diff_shown = true;
        }
    }
    // PostToolUseFailure classification is presentation-level (the tool's
    // own result text starts with a failure word), never an invented exit
    // state. Fired BEFORE painting so hook notes land in the same text the
    // model and the transcript both see; results are freed (the old code
    // discarded them unfreed).
    {
        const trimmed_res = std.mem.trimStart(u8, res, " \t\r\n");
        if (std.ascii.startsWithIgnoreCase(trimmed_res, "error") or
            std.ascii.startsWithIgnoreCase(trimmed_res, "failed") or
            std.ascii.startsWithIgnoreCase(trimmed_res, "denied"))
        {
            res = firePostToolUseFailure(m, state, call, res, arena);
        }
    }
    const summary: []const u8 = if (diff_shown) "applied" else ops.toolResultSummary(ops.ctx, call.name, res, arena);
    ops.pushToolDone(ops.ctx, m, call.name, summary, ms, res, !tool_summaries.resultIsFailure(call.name, res));
    if (ops.filePathOf(ops.ctx, call.args_json, arena)) |pth| {
        if (tool_exec_policy.isWriteTool(call.name)) {
            m.reads.invalidate(pth);
            _ = m.invalidateFactSource(pth, 0);
            _ = m.invalidateProjectFacts();
        }
    }
    if (tool_exec_policy.callIsWrite(call.name, call.args_json, arena)) {
        for (tools_mod.callTouchedPaths(call.name, call.args_json, arena)) |pth| m.changed.note(pth);
    }
    if (std.mem.eql(u8, call.name, "bash") and !reads_only) m.bash_may_write = true;
    capStoreAppendToolResult(s, state.io, call.id, call.name, res, arena, budget);
    if (std.mem.eql(u8, call.name, "read")) {
        if (s.messages.items.len > 0) {
            const idx: u32 = @intCast(s.messages.items.len - 1);
            if (ops.filePathOf(ops.ctx, call.args_json, arena)) |pth| m.reads.setMessageIndex(pth, idx);
        }
    }
    return 1;
}

fn startedBackground(res: []const u8) bool {
    return tool_exec_policy.startedBackground(res);
}

fn TurnStats_isReadOnlyTool(name: []const u8) bool {
    // mirror TurnStats.isReadOnlyTool used in agent; avoid importing agent.
    return std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "list") or std.mem.eql(u8, name, "webfetch") or std.mem.eql(u8, name, "websearch") or std.mem.eql(u8, name, "lsp");
}

// ── behavioral tests (Phase 43.2) ───────────────────────────────────────────

test "tool_exec: a task batch ends after the consecutive task calls" {
    const Call = TurnCtx.Call;
    const calls = [_]Call{
        .{ .id = "1", .name = "task", .args_json = "{}" },
        .{ .id = "2", .name = "task", .args_json = "{}" },
        .{ .id = "3", .name = "read", .args_json = "{}" },
        .{ .id = "4", .name = "task", .args_json = "{}" },
    };
    try std.testing.expectEqual(@as(usize, 2), taskBatchEnd(&calls, 0));
    try std.testing.expectEqual(@as(usize, 2), taskBatchEnd(&calls, 1));
    try std.testing.expectEqual(@as(usize, 4), taskBatchEnd(&calls, 2));
    try std.testing.expectEqual(@as(usize, 4), taskBatchEnd(&calls, 3));
}

test "parallelClean: hooks, asks and risky paths all force the serial path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const no_rules = permrules.Set{};
    const read_call = TurnCtx.Call{ .id = "1", .name = "read", .args_json = "{\"path\":\"src/main.zig\"}" };
    // Clean: no hooks, no rules, safe path.
    try std.testing.expect(parallelClean(false, no_rules, read_call, a));
    // Loaded hooks: workers cannot fire them, so never clean.
    try std.testing.expect(!parallelClean(true, no_rules, read_call, a));
    // A risky path (git hook file) forces a decision serially.
    const risky = TurnCtx.Call{ .id = "2", .name = "read", .args_json = "{\"path\":\".git/hooks/pre-commit\"}" };
    try std.testing.expect(!parallelClean(false, no_rules, risky, a));
    // A write-needing tool is never clean without an explicit allow.
    const write_call = TurnCtx.Call{ .id = "3", .name = "edit", .args_json = "{\"path\":\"src/main.zig\"}" };
    try std.testing.expect(!parallelClean(false, no_rules, write_call, a));
}

test "tool_exec: protected paths force a decision even with no matching rule" {
    const no_rules = permrules.Set{};
    // A safe subject has no policy opinion.
    try std.testing.expect(permDecisionWithPolicy(no_rules, "read", &.{"src/main.zig"}) == null);
    // A git hook is dangerous, so the harness must ask instead of silently
    // proceeding — the same verdict the main agent path applies.
    if (permDecisionWithPolicy(no_rules, "write", &.{".git/hooks/pre-commit"})) |d| {
        try std.testing.expectEqual(permrules.Action.ask, d.action);
    } else return error.ExpectedDecision;
}

test "tool_exec: a batch is joined before its results are read" {
    // The worker writes AFTER a nap: reading the slots without joining would
    // see the initial zero, which is exactly the 120 s-deadline bug.
    const Slot = struct { value: std.atomic.Value(usize) = .init(0) };
    var slots: [4]Slot = @splat(.{});
    var threads: [4]?std.Thread = @splat(null);
    const Runner = struct {
        fn run(slot: *Slot) void {
            napMs(10);
            slot.value.store(42, .seq_cst);
        }
    };
    for (&slots, 0..) |*slot, k| {
        threads[k] = std.Thread.spawn(.{}, Runner.run, .{slot}) catch null;
    }
    joinAll(&threads);
    for (slots) |slot| try std.testing.expectEqual(@as(usize, 42), slot.value.load(.seq_cst));
}

test "tool_exec: a cancel answers every remaining call" {
    // The wire of the next request is the session: a tool call without a tool
    // result is a malformed conversation, and a resumed session keeps the hole.
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    const Call = TurnCtx.Call;
    const calls = [_]Call{
        .{ .id = "1", .name = "read", .args_json = "{}" },
        .{ .id = "2", .name = "grep", .args_json = "{}" },
        .{ .id = "3", .name = "glob", .args_json = "{}" },
    };
    try std.testing.expectEqual(@as(usize, 2), appendCancelledResults(&s, &calls, 1));
    try std.testing.expectEqual(@as(usize, 2), s.messages.items.len);
    try std.testing.expectEqualStrings("2", s.messages.items[0].tool_call_id.?);
    try std.testing.expectEqualStrings(cancelled_result, s.messages.items[1].content);
}

test "tool_exec: background and read-only classification helpers" {
    try std.testing.expect(startedBackground("started in the background as job 1"));
    try std.testing.expect(!startedBackground("done"));
    try std.testing.expect(TurnStats_isReadOnlyTool("grep"));
    try std.testing.expect(!TurnStats_isReadOnlyTool("bash"));
}
