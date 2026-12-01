/// Reporting what the automatic typecheck found at the end of a turn.
///
/// Extracted from `agent.zig`. IO and session creation arrive through `Ctx`;
/// the verdict itself is owned by the Model's AutoCheck state.
const std = @import("std");
const tui = @import("app").tui;
const session_mod = @import("../session.zig");
const bgproc = @import("../bgproc.zig");
const sleep_mod = @import("../lib/sleep.zig");
const autochk = @import("../autochk.zig");

pub const Ctx = struct {
    io: std.Io,
    ensure_session: *const fn (*tui.Model, std.mem.Allocator) *session_mod.Session,
    push_info_owned: *const fn (*tui.Model, []const u8) void,
};

pub fn finishAutoCheck(m: *tui.Model, ctx: Ctx) void {
    const gpa = m.allocator;
    if (m.auto_check.job != 0) {
        var waited_ms: u32 = 0;
        while (waited_ms < autochk.auto_check_wait_ms) {
            if (!std.mem.eql(u8, bgproc.stateWord(&m.bg, m.auto_check.job), "running")) break;
            sleep_mod.nap(50);
            waited_ms += 50;
        }
        if (m.auto_check.collect(&m.bg, ctx.io)) |note| {
            const owned = gpa.dupe(u8, note) catch return;
            // Into the history, owned: the session keeps it and this is not the turn's
            // arena. And to the screen, because a compile error nobody was shown is the
            // thing this whole feature exists to prevent.
            const sess = ctx.ensure_session(m, gpa);
            sess.append(.user, owned) catch gpa.free(owned);
            sess.flush();
            const line = std.fmt.allocPrint(gpa, "· {s} reported problems in the code you just wrote — see the history", .{m.auto_check.labelSlice()}) catch return;
            ctx.push_info_owned(m, line);
            return;
        }
    }

    // Nothing red. Is that because everything passed, or because nothing was ever
    // checked? The harness does not lecture the user about a missing typecheck on
    // every turn; that is what the proof line (below) is for, and only when there
    // is something to report.
    // And what WAS proved, in the word that is true of it. This is the last line of the
    // turn and it is the one a user reads before deciding whether to open the diff.
    if (m.auto_check.gate.wroteCode()) {
        if (m.auto_check.proofLine(gpa)) |line| {
            defer gpa.free(line);
            // The same proof, durably: "the compiler accepted the code" only
            // until the project changes, which is why this is a sourceless
            // fact — `pollTouchedFiles` drops it on the next change, instead
            // of it answering for code it never saw.
            _ = m.addFact(.fact, line, "", 0);
            // The verdict word is a fact from `proofWord`, and the colour comes
            // from that same enum — no sniffing of the rendered sentence.
            m.pushProof(line, m.auto_check.proof);
        }
    }
}



fn testSession(m: *tui.Model, _: std.mem.Allocator) *session_mod.Session {
    return m.session.?;
}
fn noInfo(_: *tui.Model, _: []const u8) void {}

test "finishAutoCheck: a turn with no check and no code stays silent" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    m.session = &s;
    finishAutoCheck(&m, .{ .io = std.testing.io, .ensure_session = testSession, .push_info_owned = noInfo });
    try std.testing.expectEqual(@as(usize, 0), m.pending.items.len);
}
