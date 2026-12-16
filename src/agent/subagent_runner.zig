/// The subagent loop: a throwaway context, a restricted tool set and a report.
///
/// Extracted from `agent.zig`. Everything that used to reach into agent globals
/// (target selection, submodel policy, permission rules, project cwd, retry
/// policy) arrives as `Ops`; the loop itself owns no shared state.
const std = @import("std");
const tui = @import("app").tui;
const chat = @import("../chat.zig");
const http_client = @import("../lib/http_client.zig");
const compaction = @import("../compaction.zig");
const tools_mod = @import("../tools/dispatch.zig");
const subagent_mod = @import("../lib/subagent.zig");
const submodel_mod = @import("submodel.zig");
const agentroles = @import("../lib/agentroles.zig");
const resultcap = @import("../lib/resultcap.zig");
const error_policy = @import("error_policy.zig");
const model_catalog = @import("model_catalog.zig");
const turn_types = @import("turn_types.zig");
const permrules = @import("../lib/permrules.zig");
const router_mod = @import("../lib/router.zig");
const subagent_policy = @import("subagent_policy.zig");
const tool_exec_policy = @import("tool_exec_policy.zig");

const Call = turn_types.TurnCtx.Call;
const TurnCtx = turn_types.TurnCtx;
const SubPick = submodel_mod.SubPick;
const targetUrl = submodel_mod.targetUrl;
const Target = submodel_mod.Target;

pub const Ops = struct {
    io: std.Io,
    pick_target: *const fn (*tui.Model) Target,
    apply_submodel: *const fn (*tui.Model, *Target, *subagent_mod.Report) bool,
    submodel_fail: *const fn ([]const u8) void,
    submodel_target: *const fn (*tui.Model, submodel_mod.SubPick, []u8) submodel_mod.SubResolve,
    submodel_fallback_note: *const fn ([]u8, []const u8, []const u8, router_mod.Why, []const u8, []const u8) []const u8,
    perm_decision: *const fn ([]const u8, []const []const u8) ?permrules.Decision,
    perm_auto_allowed: *const fn ([]const u8, []const u8, []const u8, std.mem.Allocator) bool,
    cwd: *const fn () []const u8,
    model_context: *const fn () u32,
    read_only: *const fn () bool,
    perm_rules: permrules.Set,
    pipeline_write_gate: *const fn (*tui.Model, std.mem.Allocator, []const u8, []const u8) ?[]const u8,
};

fn openRouterExtraHeaders(
    buf: *[2]http_client.Http.ExtraHeader,
    provider_id: []const u8,
) []const http_client.Http.ExtraHeader {
    if (!std.mem.eql(u8, provider_id, "openrouter")) return &.{};
    buf[0] = .{ .name = "HTTP-Referer", .value = "https://github.com/jesusalcala/zode" };
    buf[1] = .{ .name = "X-OpenRouter-Title", .value = "zode" };
    return buf[0..2];
}

pub fn toolCallsJsonFromCalls(gpa: std.mem.Allocator, calls: []const TurnCtx.Call) ?[]const u8 {
    if (calls.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    out.append(gpa, '[') catch return null;
    for (calls, 0..) |c, i| {
        if (i > 0) out.append(gpa, ',') catch return null;
        out.appendSlice(gpa, "{\"id\":\"") catch return null;
        out.appendSlice(gpa, c.id) catch return null;
        out.appendSlice(gpa, "\",\"type\":\"function\",\"function\":{\"name\":\"") catch return null;
        out.appendSlice(gpa, c.name) catch return null;
        out.appendSlice(gpa, "\",\"arguments\":\"") catch return null;
        for (c.args_json) |ch| {
            switch (ch) {
                '"' => out.appendSlice(gpa, "\\\"") catch return null,
                '\\' => out.appendSlice(gpa, "\\\\") catch return null,
                '\n' => out.appendSlice(gpa, "\\n") catch return null,
                '\r' => out.appendSlice(gpa, "\\r") catch return null,
                '\t' => out.appendSlice(gpa, "\\t") catch return null,
                else => out.append(gpa, ch) catch return null,
            }
        }
        out.appendSlice(gpa, "\"}}") catch return null;
    }
    out.append(gpa, ']') catch return null;
    return out.items;
}


pub fn runSubagent(m: *tui.Model, task: subagent_mod.Task, rep: *subagent_mod.Report, ops: Ops) []const u8 {
    // `gpa` is the MODEL's allocator and it is only for the things that outlive this
    // call — the `Report` belongs to the caller. Everything that belongs to the subagent
    // and nobody else goes through `sarena` below, which is why that arena exists.
    const gpa = m.allocator;
    // The subagent's throwaway arena: its history, the validated tool list and
    // any notes all die here when the run ends.
    var sstate = std.heap.ArenaAllocator.init(gpa);
    defer sstate.deinit();
    const sarena = sstate.allocator();

    // Permission: a subagent spends the user's tokens and reads the whole repo.
    // `task` IS in `needsPermission`, so the dialog has already been shown by
    // `execToolCalls`'s gate before this is reached.
    var pick = ops.pick_target(m);
    // The developer's pick for subagents, if they made one. The NOTE — what it
    // will run on, or why the pick was not usable — goes into the Report HERE,
    // because this is the last moment that knows before the first request.
    var on_submodel = ops.apply_submodel(m, &pick, rep);
    // A forked skill's declared model: run the subagent on it. When the
    // developer overrode the subagent model with /submodel, that override wins.
    if (task.model.len > 0 and !on_submodel) {
        var reason_buf: [400]u8 = undefined;
        const sp: SubPick = .{ .provider = "", .model = task.model, .source = "skill" };
        switch (ops.submodel_target(m, sp, &reason_buf)) {
            .ok => |t| pick = t,
            .why => |why_not| {
                var nbuf: [440]u8 = undefined;
                const note = std.mem.print(
                    &nbuf,
                    "[subagent note: the skill's model {s} was not used ({s}). Running on the default target.]",
                    .{ task.model, why_not },
                ) catch "[subagent note: the skill's model was not used.]";
                rep.setNote(note);
            },
        }
    }

    // Phase 26: built-in role selection (unknown role falls back to default).
    const role = agentroles.Role.fromName(task.role);
    const role_prompt = agentroles.promptFor(role);

    var http = http_client.Http.init(gpa, ops.io);
    defer http.deinit();

    var json_buf: [64 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&json_buf);
    w.writeByte('[') catch return subagent_mod.refused("no memory for the tool list", rep);
    var kept: usize = 0;
    var tool_list: []const []const u8 = undefined;
    if (task.allowed_tools.len > 0) {
        // A forked skill's declared `allowed_tools`: every named tool must be
        // read-only — a skill cannot escalate to `write`/`edit`/`bash`. The
        // validation note (and any refusal) goes into the Report.
        const allowed = subagent_mod.skillAllowedTools(sarena, task.allowed_tools) catch |err| {
            var nbuf: [440]u8 = undefined;
            var note_text: []const u8 = "[subagent note: the skill's allowed_tools was not valid.]";
            if (err == subagent_mod.ParseError.ToolNotReadOnly) {
                const n = std.mem.print(&nbuf, "[subagent note: the skill asked for tools outside the read-only set, so it cannot run.]", .{}) catch "[subagent note: the skill's tools were not accepted.]";
                note_text = n;
            }
            rep.setNote(note_text);
            return subagent_mod.refused("the skill's tools were not accepted", rep);
        };
        tool_list = allowed.items;
    } else if (task.is_teammate) {
        // Phase 20: a teammate gets the task graph reads/writes and the message
        // channel on top of the read-only set. Still no bash/write unless the
        // lead explicitly granted them (`writes: true` on the task call).
        if (m.team.writesGranted(task.name)) {
            var granted: std.ArrayList([]const u8) = .empty;
            defer granted.deinit(sarena);
            granted.appendSlice(sarena, &agentroles.teammate_tool_names) catch {};
            granted.append(sarena, "write") catch {};
            granted.append(sarena, "edit") catch {};
            tool_list = granted.toOwnedSlice(sarena) catch &agentroles.teammate_tool_names;
        } else {
            tool_list = &agentroles.teammate_tool_names;
        }
    } else if (task.allow_writes) {
        // The Tester: the read-only set plus exactly write and edit. Nothing
        // else — no bash, no ask, no task recursion.
        tool_list = &subagent_mod.tester_tool_names;
    } else if (role) |r| {
        // Built-in role: use the role's base tool set (subset of read-only tools;
        // roles cannot escalate).
        tool_list = agentroles.baseToolsFor(r);
    } else {
        tool_list = &subagent_mod.tool_names;
    }
    for (tool_list) |tn| {
        // Reuse the MAIN schemas verbatim: a second hand-written copy of `read`'s
        // schema is a second thing to keep correct, and the day they diverge the
        // subagent calls a tool with arguments the main loop would not accept.
        if (findToolJson(tools_mod.toolsJson(), tn)) |obj| {
            if (kept > 0) w.writeByte(',') catch {};
            w.writeAll(obj) catch {};
            kept += 1;
        }
    }
    w.writeByte(']') catch {};
    const tools_json = w.buffered();
    if (kept == 0) return subagent_mod.refused("the tool list could not be built", rep);

    // The subagent's OWN history. It does not inherit anything from the main
    // conversation: inheriting it would inherit the tokens, which is the thing
    // this whole feature exists to avoid.
    //
    // ## The ARENA, and the leak that made it necessary
    //
    // `msgs` was allocated from `gpa` — the MODEL's allocator — and never freed. Not
    // the ArrayList, which is a few bytes on the stack: every message's `content`, the
    // prompt, and the tool results, which is a `grep` dump of up to 4 KB per call over
    // eight iterations. One subagent leaked tens of KB and the leak was in the process
    // allocator's hands, so it showed up as RSS that never came down and a DebugAllocator
    // complaint nobody could attribute.
    //
    // An arena is the right shape here and not only because it frees: the subagent's
    // history is a THROWAWAY window by definition, so having one owner whose death
    // reclaims all of it is the same argument that keeps the subagent out of the main
    // context. What crosses the boundary is the REPORT, and `formatReport` already
    // copies it into the caller's fixed buffer.

    var msgs: std.ArrayList(chat.ChatMessage) = .empty;
    var tstate = SubTurn{ .m = m };
    defer tstate.deinit(gpa);

    // Base prompt, then the built-in role text, then the agent definition's
    // own body — the job description the definition author wrote is part of
    // the system prompt, not discarded after parsing.
    const system_prompt: []const u8 = blk: {
        var pb: std.ArrayList(u8) = .empty;
        defer pb.deinit(sarena);
        pb.appendSlice(sarena, subagent_mod.system_prompt) catch break :blk subagent_mod.system_prompt;
        if (role_prompt.len > 0) {
            pb.appendSlice(sarena, "\n\n") catch break :blk subagent_mod.system_prompt;
            pb.appendSlice(sarena, role_prompt) catch break :blk subagent_mod.system_prompt;
        }
        if (task.definition_body.len > 0) {
            pb.appendSlice(sarena, "\n\n") catch break :blk subagent_mod.system_prompt;
            pb.appendSlice(sarena, task.definition_body) catch break :blk subagent_mod.system_prompt;
        }
        break :blk pb.toOwnedSlice(sarena) catch subagent_mod.system_prompt;
    };

    // Phase 26: agent memory is consulted, not inlined into the prompt. For a
    // role run we point the subagent at the per-project, per-role lessons file
    // (if any) so it can read/consult it; memory content is not embedded here.
    var memory_note: []const u8 = "";
    if (role) |r| {
        var lbuf: [std.fs.max_path_bytes]u8 = undefined;
        if (agentroles.lessonsPath(&lbuf, ops.cwd(), r)) |lp| {
            if (std.Io.Dir.cwd().statFile(ops.io, lp, .{})) |_| {
                memory_note = std.fmt.allocPrint(
                    sarena,
                    "[agent memory for this role is available at {s}; consult it with `read` if relevant (not inlined). Append lessons there if you have write access.]\n\n",
                    .{lp},
                ) catch "";
            } else |_| {}
        }
    }

    const session_path: ?[]const u8 = if (m.session) |sess| sess.path else null;
    // Determine subagent window id: resume keeps the same id; fork/new gets a new id.
    var sa_id_buf: [32]u8 = undefined;
    var subagent_id: []const u8 = "";
    if (task.resume_id.len > 0) {
        subagent_id = sarena.dupe(u8, task.resume_id) catch "";
    } else {
        const ctr = m.bench.subagents.load(.seq_cst);
        subagent_id = sarena.dupe(u8, agentroles.newId(&sa_id_buf, ctr + 1)) catch "sa-0";
    }

    const user_msg = if (task.prompt.len > 0)
        std.fmt.allocPrint(
            sarena,
            "{s}{s}\n\n{s}",
            .{ memory_note, task.description, task.prompt },
        ) catch return subagent_mod.refused("no memory for the prompt", rep)
    else
        std.fmt.allocPrint(
            sarena,
            "{s}{s}",
            .{ memory_note, task.description },
        ) catch return subagent_mod.refused("no memory for the prompt", rep);

    var resumed = false;
    if (task.resume_id.len > 0 or task.fork_id.len > 0) {
        const src_id = if (task.resume_id.len > 0) task.resume_id else task.fork_id;
        if (session_path == null) {
            return subagent_mod.refused("cannot resume/fork subagent: no session file", rep);
        }
        if (!agentroles.isValidId(src_id)) {
            return subagent_mod.refused("invalid subagent id", rep);
        }
        if (agentroles.loadWindow(ops.io, sarena, session_path.?, src_id)) |data| {
            const saved = agentroles.parseWindow(sarena, data) catch &.{};
            if (task.resume_id.len > 0) {
                // Resume: keep the window intact (continue from it).
                for (saved) |sm| {
                    msgs.append(sarena, .{ .role = sm.role, .content = sm.content }) catch {};
                }
                resumed = msgs.items.len > 0;
            } else {
                // Fork: copy context into an independent window (do not share/mutate original).
                for (saved) |sm| {
                    msgs.append(sarena, .{ .role = sm.role, .content = sm.content }) catch {};
                }
            }
        } else {
            return subagent_mod.refused("subagent window not found", rep);
        }
    }

    if (!resumed) {
        msgs.append(sarena, .{ .role = "system", .content = system_prompt }) catch
            return subagent_mod.refused("no memory for the system prompt", rep);
    } else {
        // Ensure resumed window has a system prompt at the front.
        if (msgs.items.len == 0 or !std.mem.eql(u8, msgs.items[0].role, "system")) {
            msgs.insert(sarena, 0, .{ .role = "system", .content = system_prompt }) catch {};
        }
    }
    msgs.append(sarena, .{ .role = "user", .content = user_msg }) catch
        return subagent_mod.refused("no memory for the prompt", rep);

    var url_buf: [1024]u8 = undefined;
    var url = targetUrl(&url_buf, pick);

    // The server's OWN error text for the last failed request. The model
    // fallback in the error path reads it (`router.disqualifies` needs the body
    // for a 400: OpenRouter answers a bad model id with a 400, and the status
    // alone does not say whether the MODEL or the REQUEST was rejected). It is a
    // local buffer and not `lastErrorBody()` on purpose: three subagents run in
    // parallel and the globals belong to the turn the user is watching — each
    // one failing would overwrite the others' reason, which is the exact hazard
    // `mirror_globals` exists for.
    var err_detail: chat.ErrBuf = .{};

    var body_buf: [256 * 1024]u8 = undefined;
    var iteration: usize = 0;
    // Retry bookkeeping, LOCAL to this subagent and not a global: three run at once and
    // a shared counter would be one subagent's 429 resetting another's budget.
    var sub_attempt: usize = 0;
    var sub_retries: usize = 0;
    // The skill's declared effort, clamped to what the model actually accepts
    // on each request (the model fallback can swap the target mid-subagent).
    var effort_pref: chat.Effort = .low;
    if (task.effort.len > 0) effort_pref = chat.Effort.parse(task.effort) orelse .low;
    while (iteration < subagent_mod.max_iterations) : (iteration += 1) {
        // Budget enforcement on the SUBCOMPACTED view: the subagent's window is
        // small by design, and letting it grow past `budget_tokens` would mean
        // paying for a grep dump it does not need.
        var cstate = std.heap.ArenaAllocator.init(gpa);
        const carena = cstate.allocator();
        // The same `off` as the turn above: a policy the user set has to mean the
        // same thing in the subagent, or `/context` describes a budget nothing obeys.
        const cmode = compaction.effectiveMode(m.environ, m.compact_mode);
        const comp = if (cmode == .off)
            compaction.nothingElided(msgs.items)
        else
            compaction.elideTier(carena, msgs.items, subagent_mod.budget_tokens, m.environ, ops.model_context(), cmode) catch
                compaction.nothingElided(msgs.items);

        const body = chat.buildBodyMessagesCapped(
            &body_buf,
            pick.model,
            comp.msgs,
            // The skill's declared effort, clamped to the model's ladder:
            // `low` by default, honoured only where the model offers it.
            chat.effectiveEffort(pick.model, effort_pref),
            tools_json,
            pick.kind,
            model_catalog.outputCapFor(pick.def, m.environ),
        ) catch {
            cstate.deinit();
            return subagent_mod.refused("the request was too large", rep);
        };

        // The cancel flag is NOT cleared here. It used to be, and with subagents
        // running in parallel that is worse than a no-op: one subagent starting
        // would erase the ESC the user pressed while another was mid-flight, so
        // the turn they were watching carried on. ESC is the user's signal, it
        // stays set, and every request obeys it (see `streamRaw`).
        // The key FOLLOWS `pick`, computed here and not before the loop: the
        // model fallback can swap the target mid-subagent, and a `key` captured
        // once would send the dead provider's credential to the new endpoint —
        // the `ZODE_PROVIDER` bug with the provider already rotated under it.
        //
        // `key_env.len == 0` is a provider that needs NO key (ollama and
        // friends): null there is a configuration, not a missing credential.
        // For everyone else a null key would go out with no Authorization at
        // all, which is the Anthropic bug caught one step earlier.
        if (pick.key == null and pick.def.key_env.len > 0)
            return subagent_mod.refused("no api key for this provider", rep);
        const bearer: ?[]const u8 = pick.key;

        var extra_hdrs_buf: [2]http_client.Http.ExtraHeader = undefined;
        const extra_headers = openRouterExtraHeaders(&extra_hdrs_buf, pick.def.id);

        // `streamChatDetail` returns `void`: it owns the StreamCtx and destroys
        // it, and hands back the server's error text in `err_detail` on the way
        // out (the model fallback below needs the body, not just the status).
        // (`streamChatCtx` is the other one, and it hands the ctx over — mixing
        // them up is how a subagent leaks 8 KB per iteration.)
        chat.streamChatDetail(
            gpa,
            &http,
            url,
            bearer,
            @constCast(body),
            .{
                .userdata = &tstate,
                .onDelta = SubTurn.subOnDelta,
                .onToolCall = SubTurn.subOnToolCall,
                .onFinish = SubTurn.subOnFinish,
            },
            pick.kind,
            // ISOLATED: several subagents run at once and none of them is the
            // turn the user is watching. Sharing the globals would mean each one
            // resets `/cache`, and a subagent starting would clear the cancel flag
            // the user set with ESC.
            false,
            &err_detail,
            extra_headers,
        ) catch |err| {
            cstate.deinit();
            // A cancelled subagent returns what it found, if anything. Treating
            // ESC as "refused" would throw away a report the user paid for.
            if (err == error.Cancelled and tstate.text.items.len > 0) {
                const owned = sarena.dupe(u8, tstate.text.items) catch "";
                msgs.append(sarena, .{ .role = "assistant", .content = owned }) catch {};
                if (session_path) |sp| {
                    var wm: std.ArrayList(agentroles.WindowMsg) = .empty;
                    for (msgs.items) |mm| wm.append(sarena, .{ .role = mm.role, .content = mm.content }) catch {};
                    const wdata = agentroles.serializeWindow(sarena, wm.items) catch "";
                    if (wdata.len > 0) agentroles.saveWindow(ops.io, sp, subagent_id, wdata);
                }
                if (subagent_id.len > 0) {
                    var idnote: [96]u8 = undefined;
                    const n = std.mem.print(&idnote, "[subagent id: {s} — pass resume=\"{s}\" to continue, or fork=\"{s}\" to copy]", .{ subagent_id, subagent_id, subagent_id }) catch "";
                    if (n.len > 0) rep.setNote(n);
                }
                rep.tool_calls = tstate.tool_calls_count;
                rep.output_chars = tstate.output_chars;
                const partial = subagent_mod.formatReport(tstate.text.items, rep);
                return partial;
            }
            // THE MODEL FALLBACK, and it comes BEFORE the retry on purpose: an
            // error that says this MODEL will not answer must not be retried
            // twice more with backoff — the backoff would only slow down the
            // admission. Same order as the main turn's cheap router: disqualify
            // first, retry after.
            if (on_submodel and router_mod.disqualifies(err, err_detail.slice())) {
                const why_now = router_mod.why(err, err_detail.slice());
                // Session-long, like `router.State.given_up`: the next `task`
                // must not pay a failed request to learn what this one just
                // found out.
                var fbuf: [256]u8 = undefined;
                ops.submodel_fail(submodel_mod.reasonFmt(&fbuf, "{s}/{s} {s} ({t})", .{
                    pick.def.id, pick.model, router_mod.phraseHead(why_now), err,
                }));
                const doomed = ops.pick_target(m);
                const nowhere = std.mem.eql(u8, doomed.model, pick.model) and
                    std.mem.eql(u8, doomed.def.id, pick.def.id);
                if (!nowhere) {
                    // The note rides in FRONT of the report: the model that was
                    // configured was not the one that answered, and that is the
                    // developer's first question when they read it.
                    var nbuf: [440]u8 = undefined;
                    rep.setNote(ops.submodel_fallback_note(
                        &nbuf,
                        pick.def.id,
                        pick.model,
                        why_now,
                        doomed.def.id,
                        doomed.model,
                    ));
                    pick = doomed;
                    url = targetUrl(&url_buf, pick);
                    tstate.clearCalls(gpa);
                    tstate.text.clearRetainingCapacity();
                    sub_attempt = 0;
                    on_submodel = false;
                    continue;
                }
                // The pick IS the normal target: there is nowhere to fall back
                // to. The give-up above stops the next `task` from paying this
                // again, and the refusal below reports it.
            }
            // THE RETRY, and it is the whole difference between a subagent that works
            // and one that does not.
            //
            // The main turn retries a 429 three times with backoff. The subagent used
            // to give up on the first one, and that is worse here than in the main turn
            // for one specific reason: **three subagents run in parallel by default**,
            // which is three requests inside a second, which is exactly what gets a 429
            // in the first place. The parallelism was building the rate limit that then
            // killed the very searches it had started, and the model was told "refused"
            // for something that was a number in a header.
            //
            // It retries SILENTLY: a subagent's intermediate steps must not appear in
            // the user's history, and three "rate limited, retrying" lines from three
            // threads is a history full of noise about something invisible. The attempts
            // are counted and reported in the result if they all fail.
            if (error_policy.isRetryable(err) and sub_attempt < subagent_policy.subagent_retry_attempts) {
                sub_attempt += 1;
                error_policy.Retry.wait(sub_attempt) catch {
                    // ESC cut the wait short: that is the user stopping it, so it is a
                    // cancellation and not a failure.
                    return subagent_mod.refused("cancelled while waiting to retry", rep);
                };
                sub_retries += 1;
                continue;
            }
            if (sub_retries > 0) {
                return std.fmt.allocPrint(
                    sarena,
                    "This search failed after {d} attempt(s): {t}. It was a rate limit, not the task. The main agent can run the search itself, or try again in a moment.",
                    .{ sub_attempt + 1, err },
                ) catch return subagent_mod.refused(@errorName(err), rep);
            }
            return subagent_mod.refused(@errorName(err), rep);
        };
        cstate.deinit();
        // The request worked, so the next one's retry budget is whole again.
        sub_attempt = 0;

        if (tstate.calls.items.len == 0) {
            // Done: the text IS the report.
            const owned = sarena.dupe(u8, tstate.text.items) catch "";
            msgs.append(sarena, .{ .role = "assistant", .content = owned }) catch {};
            if (session_path) |sp| {
                var wm: std.ArrayList(agentroles.WindowMsg) = .empty;
                for (msgs.items) |mm| wm.append(sarena, .{ .role = mm.role, .content = mm.content }) catch {};
                const wdata = agentroles.serializeWindow(sarena, wm.items) catch "";
                if (wdata.len > 0) agentroles.saveWindow(ops.io, sp, subagent_id, wdata);
            }
            if (subagent_id.len > 0) {
                var idnote: [96]u8 = undefined;
                const n = std.mem.print(&idnote, "[subagent id: {s} — pass resume=\"{s}\" to continue, or fork=\"{s}\" to copy]", .{ subagent_id, subagent_id, subagent_id }) catch "";
                if (n.len > 0 and rep.note().len == 0) rep.setNote(n);
            }
            rep.tool_calls = tstate.tool_calls_count;
            rep.output_chars = tstate.output_chars;
            const out = subagent_mod.formatReport(tstate.text.items, rep);
            return out;
        }

        // Tool round. The assistant message carries its `tool_calls` or the next
        // request is a 400 (the bug the TUI agent loop had).
        const tc_json = if (tstate.calls.items.len > 0)
            toolCallsJsonFromCalls(sarena, tstate.calls.items)
        else
            null;
        const owned_text = sarena.dupe(u8, tstate.text.items) catch
            return subagent_mod.refused("out of memory during the subagent loop", rep);
        msgs.append(sarena, .{ .role = "assistant", .content = owned_text, .tool_calls_json = tc_json }) catch
            return subagent_mod.refused("out of memory during the subagent loop", rep);

        for (tstate.calls.items) |call| {
            // A tool the subagent is not allowed to use comes back as a tool
            // result, NOT as a crash: the model asked for something out of scope
            // and it should find out by being told, in the same turn.
            var role_memory_write = false;
            if (role) |r| {
                if (std.mem.eql(u8, call.name, "write") or std.mem.eql(u8, call.name, "edit")) {
                    var lp_buf: [std.fs.max_path_bytes]u8 = undefined;
                    if (agentroles.lessonsPath(&lp_buf, ops.cwd(), r)) |lp| {
                        var pth: ?[]const u8 = null;
                        if (std.json.parseFromSliceLeaky(std.json.Value, sarena, call.args_json, .{})) |pv| {
                            if (pv == .object) {
                                if (pv.object.get("path")) |v| {
                                    if (v == .string) pth = v.string;
                                }
                                if (pth == null) if (pv.object.get("file_path")) |v| {
                                    if (v == .string) pth = v.string;
                                };
                            }
                        } else |_| {}
                        if (pth) |pp| {
                            if (std.mem.eql(u8, pp, lp)) role_memory_write = true;
                        }
                    }
                }
            }

            const tool_allowed = if (task.is_teammate)
                agentroles.teammateAllowsTool(call.name, m.team.writesGranted(task.name))
            else if (task.allow_writes)
                std.mem.eql(u8, call.name, "write") or std.mem.eql(u8, call.name, "edit") or
                    subagent_mod.allowsTool(call.name)
            else if (role) |r|
                agentroles.roleAllowsTool(r, call.name) or role_memory_write
            else
                subagent_mod.allowsTool(call.name);

            // Phase 26: NO ESCALATION — a role subagent may never use a tool the
            // caller itself is not allowed to use. Two gates, both from the
            // caller's own policy:
            //  1. plan/read-only mode: writes and mutating bash are blocked;
            //  2. an explicit deny permission rule on the caller.
            // (An `ask` rule is not a denial: the subagent cannot show a dialog,
            //  but a rule that only asks does not forbid the tool.)
            var caller_denied = false;
            if (tool_allowed and role != null) {
                if (tool_exec_policy.shouldBlockReadOnly(ops.read_only(), call.name, call.args_json, sarena)) {
                    caller_denied = true;
                } else {
                    const subjects = tools_mod.callSubjects(call.name, call.args_json, sarena);
                    if (ops.perm_decision(call.name, subjects)) |d| {
                        if (d.action == .deny) caller_denied = true;
                    }
                }
            }
            if (caller_denied) {
                const reason = if (ops.read_only())
                    "PLAN MODE is on for the caller; the subagent cannot escalate to this tool."
                else
                    "a permission rule denies this tool for the caller; the subagent cannot escalate to it.";
                msgs.append(sarena, .{ .role = "tool", .content = reason, .tool_call_id = call.id }) catch break;
                continue;
            }
            if (!tool_allowed) {
                const denied = blk: {
                    if (task.allow_writes) {
                        break :blk std.fmt.allocPrint(sarena, "the tester may read, search and write/edit files — `{s}` is not available to it.", .{call.name}) catch "not allowed";
                    }
                    if (role) |r| {
                        if (std.mem.eql(u8, call.name, "write") or std.mem.eql(u8, call.name, "edit")) {
                            break :blk std.fmt.allocPrint(sarena, "the {s} subagent may only write its own lessons memory file.", .{r.name()}) catch "not allowed";
                        }
                        break :blk std.fmt.allocPrint(sarena, "the {s} subagent may not use `{s}`.", .{ r.name(), call.name }) catch "not allowed";
                    }
                    break :blk std.fmt.allocPrint(sarena, "the subagent may not use `{s}`. It can only search and read.", .{call.name}) catch "not allowed";
                };
                msgs.append(sarena, .{ .role = "tool", .content = denied, .tool_call_id = call.id }) catch break;
                continue;
            }
            // The permission gate for the tester's writes, with the same
            // rules as the main turn: deny rules are absolute, sensitive
            // paths ask once, and the user keeps the final word everywhere
            // else. The tester does not get to write silently.
            if (task.allow_writes and
                (std.mem.eql(u8, call.name, "write") or std.mem.eql(u8, call.name, "edit")))
            {
                if (ops.pipeline_write_gate(m, sarena, call.name, call.args_json)) |refusal| {
                    msgs.append(sarena, .{ .role = "tool", .content = refusal, .tool_call_id = call.id }) catch break;
                    continue;
                }
            }
            // The verify role's bash gets the same mediation when the
            // command actually mutates: read-only bash (the suite's
            // evidence gathering) flows freely, a mutating command goes
            // through the caller's write gate like a tester write.
            if (role) |r| {
                if (r == .verify and std.mem.eql(u8, call.name, "bash") and
                    !tool_exec_policy.callReadsOnly(call.name, call.args_json, sarena))
                {
                    if (ops.pipeline_write_gate(m, sarena, call.name, call.args_json)) |refusal| {
                        msgs.append(sarena, .{ .role = "tool", .content = refusal, .tool_call_id = call.id }) catch break;
                        continue;
                    }
                }
            }
            if (role_memory_write) {
                if (role) |r| {
                    var md_buf: [std.fs.max_path_bytes]u8 = undefined;
                    if (agentroles.memoryDir(&md_buf, ops.cwd(), r)) |memdir| {
                        std.Io.Dir.cwd().createDirPath(ops.io, memdir) catch {};
                    }
                }
            }
            // A teammate uses the SHARED task graph and team store so it can
            // claim work (`task_update` with claim+owner) and send messages back
            // to the lead. These calls are serialized on the turn thread (the
            // harness runs one teammate turn at a time, at the top of an
            // iteration), so `taskstore.Store` needs no mutex here. A plain
            // subagent keeps the isolated `execute` path with null stores.
            const res = if (task.is_teammate)
                tools_mod.executeTeam(
                    ops.io,
                    call.name,
                    call.args_json,
                    sarena,
                    null,
                    null,
                    &m.tasks,
                    ops.perm_rules,
                    &m.team,
                    task.name,
                )
            else
                tools_mod.execute(
                    ops.io,
                    call.name,
                    call.args_json,
                    // The subagent's throwaway arena, NOT the model allocator: a `grep`
                    // result here is up to 4 KB of memory nobody will ever read again, and
                    // one owner that dies with the subagent is the only way to be sure it
                    // goes back.
                    sarena,
                    // NO background registry: a subagent must not leave processes
                    // behind that nobody is tracking, and `run_in_background` on a
                    // read-only tool is not a thing.
                    null,
                    // NO read cache either, and that is a real decision rather than an
                    // omission: the subagent has its own throwaway window, so nothing
                    // it reads is ever "already in the context" of the main one. A
                    // shared cache would answer "unchanged, it is in your context" to a
                    // window that is thrown away a second later.
                    null,
                );
            const res_text: []const u8 = res catch |err| {
                const emsg = sarena.dupe(u8, @errorName(err)) catch continue;
                msgs.append(sarena, .{ .role = "tool", .content = emsg, .tool_call_id = call.id }) catch break;
                continue;
            };
            // The per-result cap is the subagent's own, tighter one: 4 KB of grep
            // in a 24k budget is a sixth of the window in a single call.
            // `resultcap.capResult` cuts at a UTF-8 boundary and appends its
            // notice inside the budget, so a fragment cannot be mistaken for
            // the whole output. One place caps every result: `resultcap`.
            const capped = resultcap.capResult(sarena, res_text, subagent_mod.max_tool_output) catch resultcap.Capped{
                .text = res_text,
                .cut = false,
            };
            msgs.append(sarena, .{ .role = "tool", .content = capped.text, .tool_call_id = call.id }) catch break;
        }
        tstate.clearCalls(gpa);
        tstate.text.clearRetainingCapacity();
    }

    // Out of steps. The report it managed to write is usually good enough, and
    // throwing it away because the search did not FINISH is the worst of both.
    if (tstate.text.items.len > 0) {
        const owned = sarena.dupe(u8, tstate.text.items) catch "";
        msgs.append(sarena, .{ .role = "assistant", .content = owned }) catch {};
        if (session_path) |sp| {
            var wm: std.ArrayList(agentroles.WindowMsg) = .empty;
            for (msgs.items) |mm| wm.append(sarena, .{ .role = mm.role, .content = mm.content }) catch {};
            const wdata = agentroles.serializeWindow(sarena, wm.items) catch "";
            if (wdata.len > 0) agentroles.saveWindow(ops.io, sp, subagent_id, wdata);
        }
        if (subagent_id.len > 0) {
            var idnote: [96]u8 = undefined;
            const n = std.mem.print(&idnote, "[subagent id: {s} — pass resume=\"{s}\" to continue, or fork=\"{s}\" to copy]", .{ subagent_id, subagent_id, subagent_id }) catch "";
            if (n.len > 0 and rep.note().len == 0) rep.setNote(n);
        }
        rep.tool_calls = tstate.tool_calls_count;
        rep.output_chars = tstate.output_chars;
        const out = subagent_mod.formatReport(tstate.text.items, rep);
        return out;
    }
    if (session_path) |sp| {
        var wm: std.ArrayList(agentroles.WindowMsg) = .empty;
        for (msgs.items) |mm| wm.append(sarena, .{ .role = mm.role, .content = mm.content }) catch {};
        const wdata = agentroles.serializeWindow(sarena, wm.items) catch "";
        if (wdata.len > 0) agentroles.saveWindow(ops.io, sp, subagent_id, wdata);
    }
    if (subagent_id.len > 0) {
        var idnote: [96]u8 = undefined;
        const n = std.mem.print(&idnote, "[subagent id: {s} — pass resume=\"{s}\" to continue, or fork=\"{s}\" to copy]", .{ subagent_id, subagent_id, subagent_id }) catch "";
        if (n.len > 0 and rep.note().len == 0) rep.setNote(n);
    }
    rep.tool_calls = tstate.tool_calls_count;
    rep.output_chars = tstate.output_chars;
    return subagent_mod.refused("it ran out of steps without reporting anything", rep);
}


/// The subagent's own turn state.
///
/// It is NOT `TurnCtx`: that one paints into the history and counts the turn's
/// stats, and a subagent's intermediate steps must not appear in the user's
/// history at all. The only thing the user sees is `task(description)` and the
/// report.
const SubTurn = struct {
    m: *tui.Model,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(TurnCtx.Call) = .empty,
    /// Run counts for the timeline's done-word (see Report.countsSummary).
    tool_calls_count: usize = 0,
    output_chars: usize = 0,

    fn deinit(self: *SubTurn, gpa: std.mem.Allocator) void {
        self.clearCalls(gpa);
        self.text.deinit(gpa);
    }

    fn clearCalls(self: *SubTurn, gpa: std.mem.Allocator) void {
        for (self.calls.items) |c| {
            gpa.free(c.id);
            gpa.free(c.name);
            gpa.free(c.args_json);
        }
        self.calls.clearRetainingCapacity();
    }

    fn subOnDelta(ud: ?*anyopaque, delta: []const u8) void {
        const t: *SubTurn = @ptrCast(@alignCast(ud.?));
        // The report is accumulated silently. Painting it would put the
        // subagent's half-formed sentences in the middle of the user's history.
        t.output_chars += delta.len;
        t.text.appendSlice(t.m.allocator, delta) catch {};
    }

    fn subOnToolCall(ud: ?*anyopaque, id: []const u8, name: []const u8, args_json: []const u8) void {
        const t: *SubTurn = @ptrCast(@alignCast(ud.?));
        t.tool_calls_count += 1;
        const gpa = t.m.allocator;
        // One copy each, and `clearCalls` frees exactly those lengths: the rule
        // that `gpa.free(list.items)` is an "Invalid free" in 0.16 because `items`
        // is the length slice and the capacity is elsewhere.
        const id_c = gpa.dupe(u8, id) catch return;
        errdefer gpa.free(id_c);
        const name_c = gpa.dupe(u8, name) catch return;
        errdefer gpa.free(name_c);
        const args_c = gpa.dupe(u8, args_json) catch return;
        t.calls.append(gpa, .{ .id = id_c, .name = name_c, .args_json = args_c }) catch {
            gpa.free(id_c);
            gpa.free(name_c);
            gpa.free(args_c);
        };
    }

    fn subOnFinish(_: ?*anyopaque, _: []const u8) void {}
};

/// The `{"type":"function",...}` object for one tool, inside the full list.
///
/// `null` when not found. A scan rather than a parse because this runs once per
/// subagent and the input is our own constant; a parse+reserialize would be 8 KB
/// of garbage per call for nothing.
fn findToolJson(all: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < all.len) {
        if (all[i] != '{') {
            i += 1;
            continue;
        }
        const end = bgproc_matchObject(all, i) orelse return null;
        const span = all[i..end];
        var key_buf: [80]u8 = undefined;
        const key = std.mem.print(&key_buf, "\"name\":\"{s}\"", .{name}) catch return null;
        if (std.mem.indexOf(u8, span, key) != null) return span;
        i = end;
    }
    return null;
}

fn bgproc_matchObject(s: []const u8, start: usize) ?usize {
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    var i = start;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (esc) {
            esc = false;
            continue;
        }
        if (in_str) {
            if (c == '\\') esc = true else if (c == '"') in_str = false;
            continue;
        }
        if (c == '"') in_str = true else if (c == '{') depth += 1 else if (c == '}') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return null;
}


