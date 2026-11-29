/// The user's own `!command` line: run it in the harness and put its output in
/// the session, with no model call and no tokens spent.
///
/// Extracted from `agent.zig`. IO, session creation and the clock arrive as
/// `Ops`; the detached-worker protocol stays exactly as it was.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const tools_mod = @import("../tools/dispatch.zig");
const json_string = @import("json_string.zig");

const jsonString = json_string.jsonString;

pub const Ops = struct {
    io: std.Io,
    ensure_session: *const fn (*tui.Model, std.mem.Allocator) *session_mod.Session,
    elapsed_ms: *const fn (i128) u64,
};

// ── `!` shell mode ────────────────────────────────────────────

/// The user's own command, run by the harness.
///
/// `!git status` in the input. The command runs and its output goes into the
/// CONTEXT (the session), and NO turn happens: there is no model call and nothing
/// is spent. That is the whole point — the user already knows how to type a
/// command, and what they do not have is a way to put its output where the model
/// can see it.
///
/// It runs on its own thread. `submitInput` is called from the event handler, so a
/// foreground command there blocks the UI for as long as it runs: typing freezes,
/// the clock stops, and ESC does nothing. This is the same trap as the permission
/// dialog, and the same answer.
pub fn startShell(m: *tui.Model, command: []const u8, ops: Ops) void {
    const cmd_copy = m.allocator.dupe(u8, command) catch return;
    const quoted = jsonString(m.allocator, command) catch {
        m.allocator.free(cmd_copy);
        return;
    };
    defer m.allocator.free(quoted);
    const args = std.fmt.allocPrint(m.allocator, "{{\"command\":{s}}}", .{quoted}) catch {
        m.allocator.free(cmd_copy);
        return;
    };

    const Job = struct {
        m: *tui.Model,
        cmd: []u8,
        args: []u8,
        ops: Ops,

        fn runBody(self: *@This()) void {
            defer self.m.allocator.free(self.args);

            const t0 = std.Io.Timestamp.now(self.ops.io, .real).nanoseconds;
            var astate = std.heap.ArenaAllocator.init(self.m.allocator);
            defer astate.deinit();
            const text = tools_mod.execute(
                self.ops.io,
                "bash",
                self.args,
                astate.allocator(),
                &self.m.bg,
                &self.m.reads,
            ) catch |err| {
                const msg = std.fmt.allocPrint(self.m.allocator, "{t}", .{err}) catch "the command could not be run";
                const ms = self.ops.elapsed_ms(t0);
                const owned = self.m.allocator.dupe(u8, msg) catch return;
                self.m.pushShellOut(self.cmd, owned, ms);
                return;
            };
            const ms = self.ops.elapsed_ms(t0);
            // Both copies are OWNED by the model now: this arena dies with the
            // thread and the strings would be read by the renderer after that.
            const owned_text = self.m.allocator.dupe(u8, text) catch {
                const empty = self.m.allocator.dupe(u8, "") catch return;
                self.m.pushShellOut(self.cmd, empty, ms);
                return;
            };
            self.m.pushShellOut(self.cmd, owned_text, ms);
        }

        fn runThread(self: *@This()) void {
            // The turn is not over until this is, and `app.deinit()` destroys the
            // `Io` and the allocator it is using.
            defer self.m.endWorker();
            self.runBody();
        }

        fn runInline(self: *@This()) void {
            self.runBody();
        }
    };

    const job = m.allocator.create(Job) catch {
        m.allocator.free(cmd_copy);
        return;
    };
    job.* = .{ .m = m, .cmd = cmd_copy, .args = args, .ops = ops };
    // Count the worker before spawn so teardown cannot race a thread that has
    // started but not yet incremented. On spawn failure we run inline on the UI
    // thread (no detached worker), so balance the count and do not call the
    // threaded entry point.
    m.beginWorker();
    const th = std.Thread.spawn(.{}, Job.runThread, .{job}) catch {
        m.endWorker();
        Job.runInline(job);
        return;
    };
    th.detach();
}

/// A finished `!` command: painted in the history AND put in the session.
///
/// The session message is what makes the output part of the context: the model
/// reads the next prompt with it already there, so there is no round trip to
/// "paste me that".
pub fn shellOutputArrived(m: *tui.Model, so: tui.ShellOut, ops: Ops) void {
    // What goes into the session is what the user would have pasted: the command
    // and its output, in that order.
    var astate = std.heap.ArenaAllocator.init(m.allocator);
    defer astate.deinit();
    const a = astate.allocator();
    const body = std.fmt.allocPrint(a, "$ {s}\n{s}", .{ so.cmd, so.text }) catch return;
    // Capped like any tool result: a command that prints a megabyte must not end
    // up in the prompt, and the model is told when it is cut.
    const clipped = if (body.len > 32 * 1024) body[0 .. 32 * 1024] else body;
    const text = if (clipped.len < body.len)
        std.fmt.allocPrint(a, "{s}\n… (output cut at 32 KB; re-run with a narrower command)", .{clipped}) catch clipped
    else
        clipped;

    // Always VISIBLE, not a collapsed tool result: the user ran this to see it,
    // and Ctrl+R to expand what they just asked for would be perverse. The
    // header uses the same compact language as the tool timeline, and the
    // output keeps every line (no 140-column summary clipping).
    m.pushShellTranscript(so.cmd, so.text, so.ms);
    const s = ops.ensure_session(m, m.allocator);
    s.append(.user, text) catch {};
    s.flush();
}


fn testSession(m: *tui.Model, _: std.mem.Allocator) *session_mod.Session {
    return m.session.?;
}
fn noClock(_: i128) u64 { return 0; }

test "shellOutputArrived: the command and its output become one session message" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    m.session = &s;
    const cmd = try std.testing.allocator.dupe(u8, "echo hi");
    defer std.testing.allocator.free(cmd);
    const text = try std.testing.allocator.dupe(u8, "hi\n");
    defer std.testing.allocator.free(text);
    shellOutputArrived(&m, .{ .cmd = cmd, .text = text, .ms = 0 }, .{
        .io = std.testing.io,
        .ensure_session = testSession,
        .elapsed_ms = noClock,
    });
    try std.testing.expectEqual(@as(usize, 1), s.messages.items.len);
    try std.testing.expect(std.mem.indexOf(u8, s.messages.items[0].content, "$ echo hi") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.messages.items[0].content, "hi") != null);
}
