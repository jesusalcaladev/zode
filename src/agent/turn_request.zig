/// Building and validating one request to the provider.
///
/// Extracted from `agent.zig`. The tool schema knobs, env, target selection and
/// status bar arrive as `Ops`; the request body itself is built by `chat`.
const std = @import("std");
const tui = @import("app").tui;
const chat = @import("../chat.zig");
const http_client = @import("../lib/http_client.zig");
const tools_registry = @import("../tools/registry.zig");
const submodel_mod = @import("submodel.zig");
const model_catalog = @import("model_catalog.zig");
const Target = submodel_mod.Target;

pub const Ops = struct {
    env: *const fn () ?*const std.process.Environ.Map,
    read_only: *const fn () bool,
    terse_tools: *const fn () bool,
    current_effort: *const fn () chat.Effort,
    extra_headers: *const fn (*[2]http_client.Http.ExtraHeader, []const u8) []const http_client.Http.ExtraHeader,
    resolve_model: *const fn (*tui.Model, *http_client.Http) ?[]const u8,
    pick_target: *const fn (*tui.Model) submodel_mod.Target,
    update_model_ctx: *const fn (submodel_mod.Target) void,
    set_status: *const fn (*tui.Model, tui.StatusKind, []const u8) void,
    router_warn: *const fn (*tui.Model, []const u8) void,
    /// Capability preflight (cached catalog vs the pick). False ends the
    /// turn before anything is sent; the implementation says why on screen.
    preflight: *const fn (*tui.Model, *Target) bool,
};

pub const TurnRequest = struct {
    body: []const u8,
    url: []const u8,
    bearer: ?[]const u8,
    extra_headers: []const http_client.Http.ExtraHeader,
};

pub fn prepareTurnRequest(
    m: *tui.Model,
    pick: Target,
    msgs_wire: []chat.ChatMessage,
    denied: []const []const u8,
    schema_arena: std.mem.Allocator,
    body_buf: []u8,
    url_buf: []u8,
    extra_hdrs_buf: *[2]http_client.Http.ExtraHeader,
    ops: Ops,
) !TurnRequest {
    const schema = if (m.deny_all_tools)
        ""
    else if (ops.read_only())
        tools_registry.toolsJsonReadOnly()
    else
        try tools_registry.toolsJsonFilteredFor(schema_arena, denied, ops.terse_tools());

    // One message breakpoint, on the LAST message: it is written to cache
    // once and read from there by every later iteration, instead of the
    // newest messages being re-sent fresh until they turn interior.
    chat.markCachePrefix(msgs_wire, 0);
    // Truncation escalation: once per turn, a cut-off reply raises the cap
    // for the continuation instead of spending a resume retry at the same
    // limit that just failed.
    const cap_default = model_catalog.outputCapFor(pick.def, ops.env());
    const cap = if (m.output_cap_override > 0) @max(cap_default, m.output_cap_override) else cap_default;
    const body = try chat.buildBodyMessagesCapped(
        body_buf,
        pick.model,
        msgs_wire,
        chat.effectiveEffort(pick.model, ops.current_effort()),
        schema,
        pick.kind,
        cap,
    );

    return .{
        .body = body,
        .url = submodel_mod.targetUrl(url_buf, pick),
        .bearer = pick.key,
        .extra_headers = ops.extra_headers(extra_hdrs_buf, pick.def.id),
    };
}


pub fn ensureTurnModelReady(m: *tui.Model, http: *http_client.Http, pick: *Target, ops: Ops) bool {
    if (pick.model.len == 0) {
        _ = ops.resolve_model(m, http);
        pick.* = ops.pick_target(m);
        ops.update_model_ctx(pick.*);
    }
    if (pick.model.len == 0) {
        m.streamEnd();
        m.pushInfo("no model to talk to: pick one with /model (ctrl+t). Nothing was sent.");
        ops.set_status(m, .warn, "No model");
        return false;
    }
    if (!ops.preflight(m, pick)) {
        m.streamEnd();
        return false;
    }
    ops.router_warn(m, pick.model);
    return true;
}



fn noEnv() ?*const std.process.Environ.Map {
    return null;
}
fn noBool() bool {
    return false;
}
fn noEffort() chat.Effort {
    return .medium;
}
fn noHeaders(_: *[2]http_client.Http.ExtraHeader, _: []const u8) []const http_client.Http.ExtraHeader {
    return &.{};
}
fn noResolve(_: *tui.Model, _: *http_client.Http) ?[]const u8 {
    return null;
}
fn noPick(_: *tui.Model) Target {
    return .{ .def = undefined, .model = "", .kind = .openai, .base_url = "", .key = null };
}
fn noCtx(_: Target) void {}
fn noStatus(_: *tui.Model, _: tui.StatusKind, _: []const u8) void {}
fn noWarn(_: *tui.Model, _: []const u8) void {}
fn noPreflight(_: *tui.Model, _: *Target) bool {
    return true;
}

test "ensureTurnModelReady: a pick that already has a model is ready" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var http = http_client.Http.init(std.testing.allocator, std.testing.io);
    defer http.deinit();
    var pick = Target{ .def = undefined, .model = "already-picked", .kind = .openai, .base_url = "", .key = null };
    try std.testing.expect(ensureTurnModelReady(&m, &http, &pick, .{
        .env = noEnv,
        .read_only = noBool,
        .terse_tools = noBool,
        .current_effort = noEffort,
        .extra_headers = noHeaders,
        .resolve_model = noResolve,
        .pick_target = noPick,
        .update_model_ctx = noCtx,
        .set_status = noStatus,
        .router_warn = noWarn,
        .preflight = noPreflight,
    }));
}
