/// `/command` dispatch from the TUI input line.
///
/// Extracted from `agent.zig`. Built-in commands are resolved through
/// `commands_mod` (which the module imports directly); the handful of actions
/// that belong to the agent's own state arrive as `Ctx`.
const std = @import("std");
const tui = @import("app").tui;
const commands_mod = @import("app").commands;
const free_auto = @import("app").free_auto;
const usercmds_cache = @import("cmd_usercmds.zig");

pub const Ctx = struct {
    start_chat: *const fn (*tui.Model, []const u8) anyerror!void,
    open_provider_picker: *const fn (*tui.Model) void,
    open_model_palette_async: *const fn (*tui.Model) void,
    open_connect_palette: *const fn (*tui.Model) void,
    start_pipeline: *const fn (*tui.Model, []const u8) anyerror!void,
    start_code_review: *const fn (*tui.Model, []const u8) anyerror!void,
    new_session: *const fn (*tui.Model) void,
    branch_session: *const fn (*tui.Model, ?[]const u8) void,
    resume_term: *const fn (*tui.Model, []const u8) void,
    run_user_command: *const fn (*tui.Model, usize, ?[]const u8) anyerror!void,
};

/// Entry point of the TUI input: free text or a `/…` command.
///
/// A chat starts a WORKER (thread) that talks to the API; a command is resolved
/// here, in the UI thread, because they are local operations.
pub fn submit(m: *tui.Model, input: []const u8, ctx: Ctx) !void {
    if (input.len == 0) return;
    if (input[0] != '/') return ctx.start_chat(m, input);

    var it = std.mem.tokenizeScalar(u8, input[1..], ' ');
    const cmd = it.next() orelse return;
    // Without arguments it is a real `null`, not an empty slice. `it.rest()`
    // returns `""` for "/effort", and with an empty non-null slice the `else` of
    // "low|medium|high" swallowed the case: `/effort` on its own answered
    // "unknown effort:  (low|medium|high)" instead of opening the picker.
    const rest = it.rest();
    const arg: ?[]const u8 = if (rest.len == 0) null else rest;

    // Harness reports go to one read-only picker instead of a burst of
    // transcript paragraphs. A `defer` guarantees the picker opens even when
    // the command returns early on an error.
    const chrome = commands_mod.chromeCaptureTitle(cmd);
    if (chrome != null) m.beginChromeCapture();
    defer if (chrome) |title| m.endChromeCapture(title);

    if (std.mem.eql(u8, cmd, "help")) {
        commands_mod.cmdHelp(m);
    } else if (std.mem.eql(u8, cmd, "memory")) {
        commands_mod.cmdMemory(m, arg);
    } else if (std.mem.eql(u8, cmd, "history")) {
        m.openHistoryPicker();
    } else if (std.mem.eql(u8, cmd, "focus")) {
        const next: tui.ViewMode = if (m.view_mode == .focus) .normal else .focus;
        commands_mod.cmdView(m, if (next == .focus) "focus" else "normal");
    } else if (std.mem.eql(u8, cmd, "quit")) {
        // the TUI handles it
    } else if (std.mem.eql(u8, cmd, "exit")) {
        // alias of /quit — the TUI handles it
    } else if (std.mem.eql(u8, cmd, "clear")) {
        commands_mod.cmdClear(m);
    } else if (std.mem.eql(u8, cmd, "providers")) {
        commands_mod.cmdProviders(m);
    } else if (std.mem.eql(u8, cmd, "integrations")) {
        commands_mod.cmdIntegrations(m, arg);
    } else if (std.mem.eql(u8, cmd, "watch")) {
        commands_mod.cmdWatch(m, arg);
    } else if (std.mem.eql(u8, cmd, "retry")) {
        commands_mod.cmdRetry(m);
    } else if (std.mem.eql(u8, cmd, "provider")) {
        commands_mod.cmdProvider(m, arg);
    } else if (std.mem.eql(u8, cmd, "model")) {
        // It opens RIGHT AWAY (the providers column is local) and the models are
        // painted when they arrive. Before, nothing opened until the network
        // answered, and with a slow provider it looked like the command did
        // nothing.
        ctx.open_model_palette_async(m);
    } else if (std.mem.eql(u8, cmd, "effort")) {
        commands_mod.cmdEffort(m, arg);
    } else if (std.mem.eql(u8, cmd, "diff-color") or std.mem.eql(u8, cmd, "color")) {
        commands_mod.cmdColor(m, arg);
    } else if (std.mem.eql(u8, cmd, "submodel")) {
        commands_mod.cmdSubmodel(m, arg);
    } else if (std.mem.eql(u8, cmd, "task-parallel")) {
        commands_mod.cmdTaskParallel(m, arg);
    } else if (std.mem.eql(u8, cmd, "undo")) {
        commands_mod.cmdUndo(m, arg);
    } else if (std.mem.eql(u8, cmd, "rewind")) {
        commands_mod.cmdRewind(m, arg);
    } else if (std.mem.eql(u8, cmd, "clean")) {
        commands_mod.cmdClean(m, commands_mod.cleanWanted(m.environ, arg));
    } else if (std.mem.eql(u8, cmd, "free-auto") or std.mem.eql(u8, cmd, "free")) {
        free_auto.cmdFreeAuto(m, arg);
    } else if (std.mem.eql(u8, cmd, "bg")) {
        commands_mod.cmdBg(m, arg);
    } else if (std.mem.eql(u8, cmd, "yolo")) {
        commands_mod.cmdYolo(m);
    } else if (std.mem.eql(u8, cmd, "mode")) {
        commands_mod.cmdMode(m, arg);
    } else if (std.mem.eql(u8, cmd, "allowlist")) {
        commands_mod.cmdAllowlist(m);
    } else if (std.mem.eql(u8, cmd, "permissions")) {
        commands_mod.cmdPermissions(m, arg);
    } else if (std.mem.eql(u8, cmd, "hooks")) {
        commands_mod.cmdHooks(m, arg);
    } else if (std.mem.eql(u8, cmd, "agents")) {
        commands_mod.cmdAgents(m);
    } else if (std.mem.eql(u8, cmd, "mcp")) {
        commands_mod.cmdMcp(m);
    } else if (std.mem.eql(u8, cmd, "sandbox")) {
        commands_mod.cmdSandbox(m);
    } else if (std.mem.eql(u8, cmd, "add-dir") or std.mem.eql(u8, cmd, "add_dir")) {
        commands_mod.cmdAddDir(m, arg);
    } else if (std.mem.eql(u8, cmd, "keybinds")) {
        commands_mod.cmdKeybinds(m, arg);
    } else if (std.mem.eql(u8, cmd, "plugin")) {
        commands_mod.cmdPlugin(m, arg);
    } else if (std.mem.eql(u8, cmd, "remote")) {
        commands_mod.cmdRemote(m, arg);
    } else if (std.mem.eql(u8, cmd, "vim")) {
        commands_mod.cmdVim(m);
    } else if (std.mem.eql(u8, cmd, "ticks")) {
        m.tick_state.enabled = !m.tick_state.enabled;
        m.tick_state.reset();
        m.pushInfoFmt("· periodic check-ins {s}", .{if (m.tick_state.enabled) "on" else "off"});
    } else if (std.mem.eql(u8, cmd, "context")) {
        commands_mod.cmdContext(m);
    } else if (std.mem.eql(u8, cmd, "prune")) {
        commands_mod.cmdPrune(m);
    } else if (std.mem.eql(u8, cmd, "dashboard")) {
        m.openDashboard();
    } else if (std.mem.eql(u8, cmd, "statusline")) {
        commands_mod.cmdStatusline(m, arg);
    } else if (std.mem.eql(u8, cmd, "inspect")) {
        commands_mod.cmdInspect(m, arg);
    } else if (std.mem.eql(u8, cmd, "tasks")) {
        commands_mod.cmdTasks(m);
    } else if (std.mem.eql(u8, cmd, "view") or std.mem.eql(u8, cmd, "workbench")) {
        commands_mod.cmdView(m, arg);
    } else if (std.mem.eql(u8, cmd, "usage")) {
        commands_mod.cmdUsage(m);
    } else if (std.mem.eql(u8, cmd, "doctor")) {
        commands_mod.cmdDoctor(m);
    } else if (std.mem.eql(u8, cmd, "cost")) {
        commands_mod.cmdCost(m);
    } else if (std.mem.eql(u8, cmd, "export")) {
        commands_mod.cmdExport(m, arg);
    } else if (std.mem.eql(u8, cmd, "stats")) {
        commands_mod.cmdStats(m);
    } else if (std.mem.eql(u8, cmd, "config")) {
        commands_mod.cmdConfig(m, rest);
    } else if (std.mem.eql(u8, cmd, "status")) {
        commands_mod.cmdStatus(m);
    } else if (std.mem.eql(u8, cmd, "update")) {
        commands_mod.cmdUpdate(m);
    } else if (std.mem.eql(u8, cmd, "compact")) {
        commands_mod.cmdCompact(m, rest);
    } else if (std.mem.eql(u8, cmd, "version")) {
        commands_mod.cmdVersion(m);
    } else if (std.mem.eql(u8, cmd, "release-notes") or std.mem.eql(u8, cmd, "releasenotes")) {
        commands_mod.cmdReleaseNotes(m);
    } else if (std.mem.eql(u8, cmd, "goal")) {
        commands_mod.cmdGoal(m, rest);
    } else if (std.mem.eql(u8, cmd, "init")) {
        commands_mod.cmdInit(m);
    } else if (std.mem.eql(u8, cmd, "commit")) {
        commands_mod.cmdCommit(m, arg);
    } else if (std.mem.eql(u8, cmd, "pr")) {
        commands_mod.cmdPr(m, arg);
    } else if (std.mem.eql(u8, cmd, "commit-push-pr") or std.mem.eql(u8, cmd, "commit_push_pr")) {
        commands_mod.cmdCommitPushPr(m, arg);
    } else if (std.mem.eql(u8, cmd, "review")) {
        commands_mod.cmdReview(m, arg);
    } else if (std.mem.eql(u8, cmd, "security-review") or std.mem.eql(u8, cmd, "security_review")) {
        commands_mod.cmdSecurityReview(m, arg);
    } else if (std.mem.eql(u8, cmd, "session")) {
        commands_mod.cmdSession(m);
    } else if (std.mem.eql(u8, cmd, "files")) {
        commands_mod.cmdFiles(m);
    } else if (std.mem.eql(u8, cmd, "file")) {
        commands_mod.cmdFile(m, arg);
    } else if (std.mem.eql(u8, cmd, "hunk")) {
        commands_mod.cmdHunk(m, arg);
    } else if (std.mem.eql(u8, cmd, "diff")) {
        commands_mod.cmdDiff(m, arg);
    } else if (std.mem.eql(u8, cmd, "output")) {
        commands_mod.cmdOutput(m, arg);
    } else if (std.mem.eql(u8, cmd, "listening")) {
        commands_mod.cmdListening(m, arg);
    } else if (std.mem.eql(u8, cmd, "queue")) {
        commands_mod.cmdQueue(m, arg);
    } else if (std.mem.eql(u8, cmd, "git")) {
        commands_mod.cmdGit(m, arg);
    } else if (std.mem.eql(u8, cmd, "github")) {
        commands_mod.cmdGithub(m, arg);
    } else if (std.mem.eql(u8, cmd, "cache")) {
        commands_mod.cmdCache(m);
    } else if (std.mem.eql(u8, cmd, "bench")) {
        commands_mod.cmdBench(m);
    } else if (std.mem.eql(u8, cmd, "diag")) {
        commands_mod.cmdDiag(m);
    } else if (std.mem.eql(u8, cmd, "iter")) {
        commands_mod.cmdIter(m, rest);
    } else if (std.mem.eql(u8, cmd, "pipeline")) {
        const task = std.mem.trim(u8, rest, " \t\r\n");
        if (task.len == 0) {
            m.pushInfo("usage: /pipeline <task> — the staged pipeline: evidence → implement → tester → verify → review");
        } else {
            ctx.start_pipeline(m, task) catch |err| {
                m.pushInfoFmt("Pipeline: {t}", .{err});
            };
        }
    } else if (std.mem.eql(u8, cmd, "code-review")) {
        const paths = std.mem.trim(u8, rest, " \t\r\n");
        ctx.start_code_review(m, paths) catch |err| {
            m.pushInfoFmt("Code-review: {t}", .{err});
        };
    } else if (std.mem.eql(u8, cmd, "ask")) {
        commands_mod.cmdAskMode(m, arg);
    } else if (std.mem.eql(u8, cmd, "dots")) {
        commands_mod.cmdDots(m, arg);
    } else if (std.mem.eql(u8, cmd, "skills")) {
        commands_mod.cmdSkills(m);
    } else if (std.mem.eql(u8, cmd, "style")) {
        commands_mod.cmdStyle(m, arg);
    } else if (std.mem.eql(u8, cmd, "copy")) {
        commands_mod.cmdCopy(m, arg);
    } else if (std.mem.eql(u8, cmd, "btw")) {
        commands_mod.cmdBtw(m, arg);
    } else if (std.mem.eql(u8, cmd, "reload-cmds") or std.mem.eql(u8, cmd, "reloadcmds") or std.mem.eql(u8, cmd, "reloadcmd")) {
        if (m.io_ready) {
            usercmds_cache.refreshUserCommandsForce(m.allocator, m.io, m.environ, true);
            const uc = usercmds_cache.userCommands();
            m.pushInfoFmt("reloaded user commands: {d} found (.zode/commands + ~/.config/zode/commands)", .{uc.len});
        } else {
            m.pushInfo("cannot reload: io not ready");
        }
    } else if (std.mem.eql(u8, cmd, "which-cmd") or std.mem.eql(u8, cmd, "whichcmd")) {
        if (arg) |a| {
            var token = std.mem.trim(u8, a, " \t\r\n");
            // "which-cmd /hola" has to work like "which-cmd hola": the dispatch
            // token arrives WITHOUT the slash, and a user who just typed the
            // command's name in full should not get "not found" for it.
            if (token.len > 0 and token[0] == '/') token = token[1..];
            // Refresh first: "not found" has to mean "there is no such file",
            // not "there was no such file at startup". The mtime cache makes
            // this two stats when nothing moved.
            usercmds_cache.refreshUserCommands(m.allocator, m.io, m.environ);
            if (usercmds_cache.findUserCmd(token)) |idx| {
                if (usercmds_cache.userCommandInfo(idx)) |info| {
                    const origin = if (info.root == 0) ".zode/commands" else "~/.config/zode/commands";
                    const name = if (info.key.len > 0) info.key[1..] else info.key;
                    m.pushInfoFmt("{s} -> {s}/{s}.md", .{ info.key, origin, name });
                    return;
                }
            }
            // The token may name a BUILTIN: saying "not found" about /help
            // would be a lie, and this command's whole job is to say where a
            // name comes from.
            var is_builtin = false;
            for (commands_mod.commands) |c| {
                if (c.key.len == token.len + 1 and c.key[0] == '/' and
                    std.mem.eql(u8, c.key[1..], token))
                {
                    is_builtin = true;
                    break;
                }
            }
            if (is_builtin) {
                m.pushInfoFmt("/{s} is a builtin, not a file (.zode/commands holds only the user's)", .{token});
            } else {
                m.pushInfoFmt("not found: /{s} (no builtin and no file)", .{token});
            }
        } else {
            m.pushInfo("usage: /which-cmd <name>");
        }
    } else if (std.mem.eql(u8, cmd, "new-session") or std.mem.eql(u8, cmd, "new")) {
        ctx.new_session(m);
    } else if (std.mem.eql(u8, cmd, "reset")) {
        commands_mod.cmdClear(m);
    } else if (std.mem.eql(u8, cmd, "connect")) {
        ctx.open_connect_palette(m);
    } else if (std.mem.eql(u8, cmd, "branch")) {
        ctx.branch_session(m, arg);
    } else if (std.mem.eql(u8, cmd, "resume")) {
        const resume_arg = std.mem.trim(u8, arg orelse "", " \t");
        if (resume_arg.len == 0) {
            commands_mod.cmdSession(m);
        } else {
            ctx.resume_term(m, resume_arg);
        }
    } else if (std.mem.eql(u8, cmd, "rename")) {
        commands_mod.cmdRename(m, arg);
    } else {
        // An unknown token is where a USER command lives: refresh first, so a
        // file created while zode was open runs without a restart.
        usercmds_cache.refreshUserCommands(m.allocator, m.io, m.environ);
        if (usercmds_cache.findUserCmd(cmd)) |idx| {
            try ctx.run_user_command(m, idx, arg);
        } else {
            // `pushInfoFmt` and not `allocPrint … catch "literal"`: on OOM that
            // pattern hands a .rodata pointer to `pushInfoOwned` and the process
            // dies on exit with an Invalid free (the documented trap).
            m.pushInfoFmt("unknown command: {s} (/help)", .{cmd});
        }
    }
}

fn noChat(_: *tui.Model, _: []const u8) !void {}
fn noPicker(_: *tui.Model) void {}
fn noPipeline(_: *tui.Model, _: []const u8) !void {}
fn noSession(_: *tui.Model) void {}
fn noBranch(_: *tui.Model, _: ?[]const u8) void {}
fn noResume(_: *tui.Model, _: []const u8) void {}
fn noUserCmd(_: *tui.Model, _: usize, _: ?[]const u8) !void {}

fn stubCtx() Ctx {
    return .{
        .start_chat = noChat,
        .open_provider_picker = noPicker,
        .open_model_palette_async = noPicker,
        .open_connect_palette = noPicker,
        .start_pipeline = noPipeline,
        .start_code_review = noPipeline,
        .new_session = noSession,
        .branch_session = noBranch,
        .resume_term = noResume,
        .run_user_command = noUserCmd,
    };
}

test "submit: an unknown command says so instead of starting a turn" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    m.io = std.testing.io;
    m.io_ready = true;
    m.environ = null;

    try submit(&m, "/definitely-not-a-command", stubCtx());
    m.drainPending();
    var found = false;
    for (m.paras.items) |p| {
        if (std.mem.indexOf(u8, p.text, "unknown command: definitely-not-a-command") != null) found = true;
    }
    try std.testing.expect(found);
}
