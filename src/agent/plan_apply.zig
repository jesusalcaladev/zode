/// Plan mutation as a plain value: no `Model`, no TUI, no network.
///
/// Extracted from `agent.zig`. The headless runner (`--chat`) and the TUI both
/// call this, which is the reason the plan is a value the caller owns instead
/// of a `Model` field hidden behind a tool handler.
const std = @import("std");
const plan_mod = @import("../lib/plan.zig");
const session_mod = @import("../session.zig");

pub fn replayPlanFromSessionMessages(plan: *plan_mod.Plan, msgs: []const session_mod.Message, arena: std.mem.Allocator) void {
    for (msgs) |sm| {
        if (sm.role != .assistant) continue;
        const tcj = sm.tool_calls_json orelse continue;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, tcj, .{}) catch continue;
        if (parsed != .array) continue;
        for (parsed.array.items) |call| {
            if (call != .object) continue;
            const obj = call.object;
            var name: ?[]const u8 = null;
            if (obj.get("function")) |f| {
                if (f == .object) {
                    if (f.object.get("name")) |n| if (n == .string) {
                        name = n.string;
                    };
                }
            }
            if (name == null) {
                if (obj.get("name")) |n| if (n == .string) {
                    name = n.string;
                };
            }
            if (name == null or !std.mem.eql(u8, name.?, "todo")) continue;

            var args: ?[]const u8 = null;
            if (obj.get("function")) |f| {
                if (f == .object) {
                    if (f.object.get("arguments")) |a| if (a == .string) {
                        args = a.string;
                    };
                }
            }
            if (args == null) {
                if (obj.get("arguments")) |a| if (a == .string) {
                    args = a.string;
                };
            }
            if (args == null) continue;
            _ = applyPlanTo(plan, args.?, arena);
        }
    }
}

/// Step-level patch keys. A full replacement is identified by `items`/`todos`;
/// brief-only updates (objective/approach/guardrails without items) are handled
/// by the patch path.
fn planStepPatchKeysPresent(args_json: []const u8) bool {
    for ([_][]const u8{ "\"update\"", "\"updates\"", "\"remove\"", "\"removed\"", "\"add\"" }) |k| {
        if (std.mem.indexOf(u8, args_json, k) != null) return true;
    }
    return false;
}

/// Does it carry the replacement key?
fn planHasItems(args_json: []const u8) bool {
    return std.mem.indexOf(u8, args_json, "\"items\"") != null or
        std.mem.indexOf(u8, args_json, "\"todos\"") != null;
}

fn planHasBriefKeys(args_json: []const u8) bool {
    for ([_][]const u8{ "\"objective\"", "\"approach\"", "\"guardrails\"", "\"goal\"", "\"constraints\"", "\"rules\"" }) |k| {
        if (std.mem.indexOf(u8, args_json, k) != null) return true;
    }
    return false;
}

/// Applies a `todo` call to a plan, with no `Model` in it, and returns a line to
/// show — or null when nothing changed.
///
/// ## Why it is not `m.applyPlan`
///
/// Because `applyPlanCall` and `applyPlanPatch` lived only in the TUI's
/// `execOneCall`, `zode --chat` answered **"plan recorded"** and recorded nothing:
/// the plan is a `Model` field, and the headless runner has no `Model`. Measured, by
/// asking the model for a plan and watching the tool report success while nothing
/// anywhere changed.
///
/// That is the failure this repository keeps meeting in a new shape: a capability in
/// the schema, reached for by the model, and dropped by one of the two runners. The
/// plan is now a plain value the caller owns — `Model.plan` for the TUI, a stack
/// variable for `--chat` — and both call this.
pub fn applyPlanTo(
    plan: *plan_mod.Plan,
    args_json: []const u8,
    arena: std.mem.Allocator,
) ?[]const u8 {
    // A full replacement is any call that carries `items`/`todos` (optionally with
    // brief fields). Patches are step operations or brief-only updates without items.
    if (!planHasItems(args_json) and (planStepPatchKeysPresent(args_json) or planHasBriefKeys(args_json))) {
        return applyPlanPatchTo(plan, args_json, arena);
    }
    if (!planHasItems(args_json)) {
        return applyPlanPatchTo(plan, args_json, arena);
    }
    var items: [plan_mod.max_items]plan_mod.Item = undefined;
    const parsed = plan_mod.parseItems(arena, args_json, &items) catch |err| {
        return switch (err) {
            error.TooManyItems => "the plan has more than 20 steps: shorten it",
            // The message names BOTH forms, because a model that sent `update` must
            // not be told to send `items`.
            error.BadPlan => "the plan did not parse. Send the whole list as {items:[{content,how,verify,status}],objective,approach,guardrails} " ++
                "or change one step as {update:[{index,status,how,verify}]} / {remove:[3]} / {add:[{content,how,verify}]}. " ++
                "Indexes are 1-based.",
        };
    };
    switch (plan.applyWithBrief(items[0..], parsed.len, parsed.brief)) {
        .same => return null,
        .empty => return "plan cleared",
        .changed => return plan.summary(arena),
    }
}

/// The patch form of `todo`: change, drop or add ONE step without resending the
/// list.
///
/// It is a separate function and not a branch inside the replacement because the two
/// answer different questions. A replacement says "here is the plan"; a patch says
/// "step 3 is done".
pub fn applyPlanPatchTo(
    plan: *plan_mod.Plan,
    args_json: []const u8,
    arena: std.mem.Allocator,
) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch {
        return "the plan patch did not parse: send {update:[{index,status,how,verify}]} or objective/approach/guardrails";
    };
    if (parsed != .object) return "the plan patch did not parse: send {update:[{index,status,how,verify}]}";

    var updates: [plan_mod.max_items]plan_mod.StepUpdate = undefined;
    const n_upd = plan_mod.parseUpdates(parsed.object, &updates) catch {
        return "the plan patch did not parse. Send {update:[{index,status,text,how,verify}]} with a 1-based index.";
    };
    var remove: [plan_mod.max_items]u8 = undefined;
    const n_rm = plan_mod.parseRemove(parsed.object, &remove) catch {
        return "the plan patch did not parse: send {remove:[3]} with 1-based indexes.";
    };
    var add: [plan_mod.max_items]plan_mod.Item = undefined;
    const n_add = plan_mod.parseAdd(parsed.object, &add) catch {
        return "the plan patch did not parse: send {add:[{content,how,verify}]}";
    };
    const raw_brief = plan_mod.briefFromObject(parsed.object);
    const has_obj = plan_mod.objHasAny(parsed.object, &.{ "objective", "goal", "summary", "purpose" });
    const has_app = plan_mod.objHasAny(parsed.object, &.{ "approach", "how", "strategy", "implementation" });
    const has_grd = plan_mod.objHasAny(parsed.object, &.{ "guardrails", "constraints", "rules", "verification", "checks" });
    var obj_keep: [plan_mod.objective_max]u8 = undefined;
    var app_keep: [plan_mod.approach_max]u8 = undefined;
    var grd_keep: [plan_mod.guardrails_max]u8 = undefined;
    const brief = plan_mod.Brief{
        .objective = if (has_obj) raw_brief.objective else blk: {
            const cur = plan.objectiveOf();
            @memcpy(obj_keep[0..cur.len], cur);
            break :blk obj_keep[0..cur.len];
        },
        .approach = if (has_app) raw_brief.approach else blk: {
            const cur = plan.approachOf();
            @memcpy(app_keep[0..cur.len], cur);
            break :blk app_keep[0..cur.len];
        },
        .guardrails = if (has_grd) raw_brief.guardrails else blk: {
            const cur = plan.guardrailsOf();
            @memcpy(grd_keep[0..cur.len], cur);
            break :blk grd_keep[0..cur.len];
        },
    };
    const brief_changed = if (has_obj or has_app or has_grd) plan.setBrief(brief) else false;
    if (n_upd == 0 and n_rm == 0 and n_add == 0 and !brief_changed) {
        if (!brief.isEmpty()) return null;
        return "the plan patch had nothing in it: send update, remove, add, or objective/approach/guardrails.";
    }
    if (n_upd == 0 and n_rm == 0 and n_add == 0 and brief_changed) {
        return "plan brief updated (objective/approach/guardrails)";
    }

    const before = plan.len;
    const res = plan_mod.applyPatch(plan, updates[0..n_upd], remove[0..n_rm], add[0..n_add], n_add);
    if (!res.anyChange() and plan.len == before) {
        // Nothing happened. Saying so is the point: a silent no-op reads as "the
        // step was marked done" and the model will not send it again.
        if (res.unknown > 0) {
            return std.fmt.allocPrint(
                arena,
                "plan patch did nothing: {d} index/indices do not exist (the plan has {d} steps, indexes are 1-based)",
                .{ res.unknown, before },
            ) catch null;
        }
        if (brief_changed) return "plan brief updated (objective/approach/guardrails)";
        return null;
    }
    if (res.unknown > 0) {
        const suffix: []const u8 = if (brief_changed) "; brief updated" else "";
        return std.fmt.allocPrint(
            arena,
            "plan: {s} · {d} index/indices did not exist and were ignored{s}",
            .{ plan.summary(arena), res.unknown, suffix },
        ) catch null;
    }
    if (brief_changed) {
        return std.fmt.allocPrint(arena, "{s}; brief updated", .{plan.summary(arena)}) catch plan.summary(arena);
    }
    return plan.summary(arena);
}

test "plan hydration: replayPlanFromSessionMessages rebuilds todo plan from transcript (30.5)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var plan = plan_mod.Plan.init();
    const msgs = [_]session_mod.Message{
        .{
            .role = .assistant,
            .content = "",
            .tool_calls_json = "[{\"function\":{\"name\":\"todo\",\"arguments\":\"{\\\"items\\\":[{\\\"content\\\":\\\"step one\\\"},{\\\"content\\\":\\\"step two\\\",\\\"status\\\":\\\"done\\\"}]}\"}}]",
        },
        .{
            .role = .assistant,
            .content = "",
            .tool_calls_json = "[{\"function\":{\"name\":\"todo\",\"arguments\":\"{\\\"update\\\":[{\\\"index\\\":1,\\\"status\\\":\\\"in_progress\\\"}]}\"}}]",
        },
    };
    replayPlanFromSessionMessages(&plan, &msgs, a);
    try std.testing.expectEqual(@as(u8, 2), plan.len);
    try std.testing.expectEqualStrings("step one", plan.items[0].textOf());
    try std.testing.expect(plan.items[0].status == .in_progress);
    try std.testing.expect(plan.items[1].status == .done);
}

test "applyPlanTo works with NO Model, which is what --chat has" {
    // The bug this pins: `applyPlanCall` was a method on the TUI's `Model`, so
    // `zode --chat` answered **"plan recorded"** and recorded nothing — the model
    // reached for the tool, the tool reported success, and nothing anywhere changed.
    //
    // A plain value the caller owns: `Model.plan` for the TUI, a stack variable for
    // the headless runner. Same code either way.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var plan = plan_mod.Plan.init();
    try std.testing.expect(plan.isEmpty());

    // The replacement form.
    const line = applyPlanTo(&plan,
        \\{"items":[{"content":"read it"},{"content":"fix it","status":"in_progress"}]}
    , a) orelse {
        std.debug.print("applyPlanTo returned nothing for the replacement form\n", .{});
        return error.NoLine;
    };
    try std.testing.expect(std.mem.indexOf(u8, line, "0/2 done") != null);
    try std.testing.expectEqual(@as(u8, 2), plan.len);
    try std.testing.expectEqual(plan_mod.Status.in_progress, plan.items[1].status);

    // And the patch form, in the same function: the branch is decided inside, so a
    // caller cannot pick the wrong one.
    const patch = applyPlanTo(&plan, "{\"update\":[{\"index\":1,\"status\":\"done\"}]}", a) orelse {
        std.debug.print("patch form returned nothing (len={d})\n", .{plan.len});
        return error.NoPatchLine;
    };
    try std.testing.expect(std.mem.indexOf(u8, patch, "1/2 done") != null);
    try std.testing.expectEqual(plan_mod.Status.done, plan.items[0].status);
    // The other step is untouched, which is the whole point of the patch form.
    try std.testing.expectEqual(plan_mod.Status.in_progress, plan.items[1].status);

    // "Same as before" says nothing, so a repeated call is not noise in the history.
    try std.testing.expect(applyPlanTo(&plan, "{\"update\":[{\"index\":1,\"status\":\"done\"}]}", a) == null);

    // And a patch with a bad index is reported, not swallowed.
    const bad = applyPlanTo(&plan, "{\"update\":[{\"index\":9,\"status\":\"done\"}]}", a) orelse {
        std.debug.print("bad index returned nothing\n", .{});
        return error.NoBadIndexLine;
    };
    try std.testing.expect(std.mem.indexOf(u8, bad, "do not exist") != null);
}

test "applyPlanTo: brief and per-step how/verify are recorded and preserved" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var plan = plan_mod.Plan.init();
    const created = applyPlanTo(&plan,
        \\{"objective":"Ship feature X","approach":"Edit src/a.zig and add tests","guardrails":"No API changes; run zig build test",
        \\"items":[{"content":"update logic","how":"change parse() in src/a.zig","verify":"zig build test","status":"in_progress"},
        \\{"content":"add tests","how":"extend test suite","verify":"zig build test -Dtest-filter=a","status":"pending"}]}
    , a) orelse return error.NoLine;
    try std.testing.expect(std.mem.indexOf(u8, created, "next:") != null);
    try std.testing.expectEqualStrings("Ship feature X", plan.objectiveOf());
    try std.testing.expect(std.mem.indexOf(u8, plan.approachOf(), "src/a.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.guardrailsOf(), "zig build test") != null);
    try std.testing.expectEqualStrings("change parse() in src/a.zig", plan.items[0].howOf());
    try std.testing.expectEqualStrings("zig build test", plan.items[0].verifyOf());

    // Ticking a step without resending brief must preserve it.
    const tick = applyPlanTo(&plan, "{\"update\":[{\"index\":1,\"status\":\"done\"}]}", a) orelse return error.NoTick;
    _ = tick;
    try std.testing.expectEqualStrings("Ship feature X", plan.objectiveOf());
    try std.testing.expectEqual(plan_mod.Status.done, plan.items[0].status);
    try std.testing.expectEqualStrings("change parse() in src/a.zig", plan.items[0].howOf());

    // Brief can be updated via patch without touching steps.
    const brief_upd = applyPlanTo(&plan, "{\"guardrails\":\"No API changes; run zig build && zig build test\"}", a) orelse return error.NoBriefUpd;
    try std.testing.expect(std.mem.indexOf(u8, brief_upd, "brief updated") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.guardrailsOf(), "zig build &&") != null);
    try std.testing.expectEqual(@as(u8, 2), plan.len);
    try std.testing.expectEqualStrings("Ship feature X", plan.objectiveOf());

    // Replacing items without brief preserves the existing brief.
    const replaced = applyPlanTo(&plan,
        \\{"items":[{"content":"update logic","status":"done","how":"change parse() in src/a.zig","verify":"zig build test"},
        \\{"content":"add tests","status":"in_progress","how":"extend test suite","verify":"zig build test -Dtest-filter=a"}]}
    , a) orelse return error.NoReplace;
    _ = replaced;
    try std.testing.expectEqualStrings("Ship feature X", plan.objectiveOf());
    try std.testing.expect(std.mem.indexOf(u8, plan.guardrailsOf(), "zig build &&") != null);

    const details = plan.details(a);
    try std.testing.expect(std.mem.indexOf(u8, details, "Objective: Ship feature X") != null);
    try std.testing.expect(std.mem.indexOf(u8, details, "Guardrails:") != null);
    try std.testing.expect(std.mem.indexOf(u8, details, "how:") != null);
}

test "a cleared plan is a change, and an empty one is not" {
    // The model repeats "plan cleared" on every call if an empty list over an empty
    // plan counts as a change, and it looks like noise on the screen.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var plan = plan_mod.Plan.init();
    // An empty list over an EMPTY plan is `.same`, and says nothing: the model
    // would repeat "plan cleared" on every call otherwise.
    try std.testing.expect(applyPlanTo(&plan, "{\"items\":[]}", a) == null);

    // And a list that HAD items, emptied, IS a change: it is the signal it is over.
    _ = applyPlanTo(&plan, "{\"items\":[{\"content\":\"one\"}]}", a);
    try std.testing.expectEqualStrings("plan cleared", applyPlanTo(&plan, "{\"items\":[]}", a).?);
}
