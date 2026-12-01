/// Process teardown: children, workers, terminal restore, then exit.
///
/// Extracted from `agent.zig`. The global state it must sweep is passed as
/// `Ctx`; this module owns the ORDER, which is the whole reason it exists.
const std = @import("std");
const tui = @import("app").tui;
const posix = std.posix;
const builtin = @import("builtin");
const bgproc = @import("../bgproc.zig");
const termseq = @import("../lib/termseq.zig");

pub const Ctx = struct {
    kill_foreground: *const fn () usize,
    sweep_team: *const fn (*tui.Model) usize,
    cancel: *const fn () void,
    flush_session: *const fn () void,
    shutdown_lsp: *const fn () void,
    shutdown_mcp: *const fn () void,
};

pub fn quitFast(m: *tui.Model, io: std.Io, ctx: Ctx) noreturn {
    // 1. Children first, so nothing is orphaned even if the rest is cut short.
    //
    // The FOREGROUND one is the easy half to forget, and forgetting it orphans a
    // process: a `bash` that did not get `run_in_background` has its pid in the
    // foreground slot, not in the job registry, so `killAll` walks past it. ESC kills
    // that slot (see `bgproc.killForeground`) and quitting did not, which is only
    // visible when you quit while a foreground command is still running.
    //
    // Measured: a `sleep 331` started by a `bash` that the model ran in the
    // foreground survived ctrl+c with `killAll` alone, 0.05 s after the exit.
    _ = ctx.kill_foreground();
    _ = bgproc.requestKillAll(&m.bg);
    bgproc.killAll(&m.bg, io, 120);

    // Phase 20: acknowledge any remaining teammates so no live team state
    // outlives the app. Teammates run on the turn thread (no detached threads),
    // so this is bookkeeping closure rather than a process kill — but it is the
    // same "sweep on exit" invariant as bgproc.killAll.
    _ = ctx.sweep_team(m);

    // 2. Workers: ask, then a SHORT wait. 60 ms is not arbitrary either — it is
    // long enough for a worker that is between operations to notice and leave, and
    // short enough that the common case (idle, nothing running) costs nothing at all.
    ctx.cancel();
    m.waitWorkers(60);

    // 3. The language servers. They are children too, and they are NOT in the
    // job registry: a `zls` that outlived the app would keep indexing a
    // project nobody is looking at any more.
    //
    // AFTER the workers are asked to stop, and not before: a worker in the
    // middle of a question holds the client, and the manager does not free a
    // client somebody is inside (it kills the server instead, which is what
    // matters at this point).
    ctx.shutdown_lsp();

    // 3b. The MCP servers. They are children too, and they are NOT in the job
    // registry either: an MCP server that outlived the app would keep running
    // for nobody.
    ctx.shutdown_mcp();

    // 4. The session. One write, and it is the only reason any of this exists.
    ctx.flush_session();

    // 5. The terminal. `std.process.exit` runs NO defer, and vaxis leaves the
    // screen in the alternate buffer (`CSI ? 1049 h`) with the mouse captured
    // and the cursor hidden. So the defers that would undo it never run, and
    // ctrl+c left the app ON SCREEN: the last frame still there, the cursor
    // hidden, the shell prompt nowhere. The user's "it closed but zode is still
    // visible" is exactly this, and not a leaked process.
    //
    // We must write to /dev/tty (the controlling terminal) NOT stdout, because
    // stdout may be redirected or not connected to the terminal (e.g. in tmux,
    // script, or when piped). vaxis does the same: it opens /dev/tty and writes
    // escape sequences there. We also restore the termios to exit raw mode,
    // which the escape sequences alone cannot do.
    if (builtin.os.tag != .windows) {
        // Open the controlling terminal directly
        const tty_file = std.Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch {
            std.process.exit(0);
        };
        defer tty_file.close(io);
        var tty_buf: [256]u8 = undefined;
        var fw = tty_file.writerStreaming(io, &tty_buf);
        termseq.restoreAll(&fw.interface);

        // Also restore termios (exit raw mode). This is what vaxis does in its
        // deinit via posix.tcsetattr. Without this, the terminal stays in raw
        // mode and the user can't type after exit.
        const fd = tty_file.handle;
        restoreTermios(fd);
    }

    std.process.exit(0);
}

fn restoreTermios(fd: posix.fd_t) void {
    if (builtin.os.tag == .windows) return; // no POSIX termios there
    const termios = posix.tcgetattr(fd) catch return;
    var termios_copy = termios;
    termios_copy.lflag.ECHO = true;
    termios_copy.lflag.ICANON = true;
    termios_copy.lflag.ISIG = true;
    termios_copy.oflag.OPOST = true;
    termios_copy.iflag.ICRNL = true;
    termios_copy.iflag.IXON = true;
    _ = posix.tcsetattr(fd, .FLUSH, termios_copy) catch {};
}

fn noKill() usize {
    return 0;
}
fn noSweep(_: *tui.Model) usize {
    return 0;
}
fn noCancel() void {}
fn noFlush() void {}
fn noShutdown() void {}

test "shutdown: the teardown Ctx can be assembled without globals" {
    const c = Ctx{
        .kill_foreground = noKill,
        .sweep_team = noSweep,
        .cancel = noCancel,
        .flush_session = noFlush,
        .shutdown_lsp = noShutdown,
        .shutdown_mcp = noShutdown,
    };
    try std.testing.expectEqual(@as(usize, 0), c.kill_foreground());
}
