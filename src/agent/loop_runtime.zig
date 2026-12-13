const std = @import("std");
const tui = @import("app").tui;
const pipeline_mod = @import("../lib/pipeline.zig");

/// Per-turn harness budget reset (shared by normal and pipeline turns).
pub fn resetTurnBudget(m: *tui.Model, io: std.Io) void {
    m.user_wait_ns.store(0, .seq_cst);
    m.auto_check.resetTurn(&m.bg, io);
    m.asks_this_turn = 0;
    m.plan_touched_this_turn = false;
    m.plan_write_blocked_this_turn = false;
    m.plan_missing_nudges_this_turn = 0;
    m.bg.cancel_all = false;
}

/// Whether the staged pipeline should run for this prompt.
pub fn pipelineApplies(pipeline_env: ?[]const u8, user_text: []const u8) bool {
    const mode = pipeline_mod.modeFrom(pipeline_env);
    return switch (mode) {
        .off => false,
        .always => true,
        .auto => pipeline_mod.classify(user_text).wants_pipeline,
    };
}

pub const SubagentDone = struct {
    id: u32,
    description: []const u8,
    report: []const u8,
};

/// Same contract as background completions: the watch is resolved here, and
/// the caller only decides how the prompt and toast are delivered. Keeping it
/// here makes the "listening" path testable without a live session.
pub fn drainSubagentNotifications(
    comptime Model: type,
    m: *Model,
    arena: std.mem.Allocator,
    done: []const SubagentDone,
    appendHarnessPrompt: *const fn (*Model, []const u8) void,
    pushInfo: *const fn (*Model, u32, []const u8, ?[]const u8) void,
) void {
    for (done) |c| {
        const watched = m.listening.take(m.allocator, .subagent, c.id);
        defer if (watched) |label| m.allocator.free(label);
        const listen_part = if (watched) |label|
            std.fmt.allocPrint(arena, "\n[listening complete] You were waiting for {s} (subagent {d}): continue the task now.", .{ label, c.id }) catch ""
        else
            "";
        const msg = std.fmt.allocPrint(
            m.allocator,
            "[background subagent finished] subagent {d} ({s})\n{s}{s}",
            .{ c.id, c.description, c.report, listen_part },
        ) catch continue;
        defer m.allocator.free(msg);
        appendHarnessPrompt(m, msg);
        pushInfo(m, c.id, "finished", watched);
    }
}

/// Drains finished/killed background task notifications and emits harness/UI
/// notifications through callbacks.
pub fn drainBackgroundTaskNotifications(
    comptime Model: type,
    m: *Model,
    arena: std.mem.Allocator,
    appendHarnessPrompt: *const fn (*Model, []const u8) void,
    pushInfo: *const fn (*Model, u32, []const u8, ?[]const u8) void, // (m, id, status_word, watched label)
) void {
    const done = m.bg.drainCompletions(arena);
    // Phase 1: every completion still gets its own harness prompt on the
    // wire (the model reads them one by one). What batches is only the
    // PAINTED row: a run of plain successful finishes becomes one summary
    // line instead of N near-identical rows. Watched (listened-for),
    // killed and failed completions always paint individually.
    const Record = struct { id: u32, plain: bool, killed: bool, watched: ?[]const u8 };
    var records: std.ArrayList(Record) = .empty;
    defer records.deinit(arena);
    defer for (records.items) |r| {
        if (r.watched) |label| m.allocator.free(label);
    };
    for (done) |c| {
        const status = switch (c.state) {
            .killed => "killed",
            .finished => if (c.exit != null and c.exit.? == 0) "finished (exit 0)" else "finished (failed)",
            else => "finished",
        };
        const exit_part = if (c.exit) |e|
            std.fmt.allocPrint(arena, " exit={d}", .{e}) catch ""
        else
            "";
        const path_part = if (c.output_path) |p|
            std.fmt.allocPrint(arena, " Output file: {s}. Use `bash_output` with id {d} to read any unread output (incremental).", .{ p, c.id }) catch
                std.fmt.allocPrint(arena, " Use `bash_output` with id {d} to read output.", .{c.id}) catch ""
        else
            std.fmt.allocPrint(arena, " Use `bash_output` with id {d} to read output.", .{c.id}) catch "";
        const watched = m.listening.take(m.allocator, .background, c.id);
        const listen_part = if (watched) |label|
            std.fmt.allocPrint(arena, " [listening complete] You were waiting for {s} ({s}): continue the task now.", .{ label, c.command }) catch ""
        else
            "";
        const msg = std.fmt.allocPrint(
            m.allocator,
            "[background task finished] job {d} ({s}) {s}{s}.{s}{s}",
            .{ c.id, c.command, status, exit_part, path_part, listen_part },
        ) catch {
            if (watched) |label| m.allocator.free(label);
            continue;
        };
        defer m.allocator.free(msg);
        appendHarnessPrompt(m, msg);
        const plain = c.state == .finished and c.exit != null and c.exit.? == 0 and watched == null;
        records.append(arena, .{ .id = c.id, .plain = plain, .killed = c.state == .killed, .watched = watched }) catch {
            if (watched) |label| m.allocator.free(label);
        };
    }
    // Phase 2: paint, batching consecutive plain finishes.
    var i: usize = 0;
    while (i < records.items.len) {
        const r = records.items[i];
        if (!r.plain) {
            pushInfo(m, r.id, if (r.killed) "killed" else "finished", r.watched);
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < records.items.len and records.items[j].plain) j += 1;
        const run = records.items[i..j];
        if (run.len == 1) {
            pushInfo(m, r.id, "finished", null);
        } else {
            var ids: std.ArrayList(u8) = .empty;
            defer ids.deinit(arena);
            for (run, 0..) |rec, k| {
                if (k > 0) ids.appendSlice(arena, ", ") catch {};
                ids.print(arena, "{d}", .{rec.id}) catch {};
            }
            const status = std.fmt.allocPrint(arena, "finished \u{b7} batch of {d} ({s})", .{ run.len, ids.items }) catch "finished";
            pushInfo(m, run[0].id, status, null);
        }
        i = j;
    }
}
