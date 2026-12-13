/// One streaming request with retry/rotation, then handoff to finalization.
///
/// Extracted from `agent.zig`. The runtime decisions (target, cheap router,
/// retry policy, callbacks and finalizer) arrive as `Ops`; this module owns
/// only the retry loop itself.
const std = @import("std");
const tui = @import("app").tui;
const chat = @import("../chat.zig");
const http_client = @import("../lib/http_client.zig");
const session_mod = @import("../session.zig");
const turn_types = @import("turn_types.zig");
const submodel_mod = @import("submodel.zig");
const turn_request = @import("turn_request.zig");
const stream_retry = @import("stream_retry.zig");

const Call = turn_types.TurnCtx.Call;
const Target = submodel_mod.Target;
const TurnCtx = turn_types.TurnCtx;

pub const Ops = struct {
    io: std.Io,
    pick_target: *const fn (*tui.Model) Target,
    ensure_model_ready: *const fn (*tui.Model, *http_client.Http, *Target) bool,
    maybe_cheap: *const fn (*tui.Model, *Target) bool,
    set_answering: *const fn ([]const u8) void,
    loop_hard_limit: *const fn (*const tui.Model) usize,
    set_status: *const fn (*tui.Model, tui.StatusKind, []const u8) void,
    build_denied: *const fn (std.mem.Allocator) anyerror![]const []const u8,
    body_buf: *const fn (std.mem.Allocator) anyerror![]u8,
    prepare_request: *const fn (*tui.Model, Target, []chat.ChatMessage, []const []const u8, std.mem.Allocator, []u8, []u8, *[2]http_client.Http.ExtraHeader) anyerror!turn_request.TurnRequest,
    on_delta: *const fn (?*anyopaque, []const u8) void,
    on_reasoning: *const fn (?*anyopaque, []const u8) void,
    on_tool_call: *const fn (?*anyopaque, []const u8, []const u8, []const u8) void,
    on_finish: *const fn (?*anyopaque, []const u8) void,
    handle_stream_error: *const fn (std.mem.Allocator, *tui.Model, anyerror, usize, Target, *Target, *bool, *u8) stream_retry.Action,
    finalize: *const fn (*tui.Model, std.mem.Allocator, *session_mod.Session, *TurnCtx, Target, []const u8, usize, i128) anyerror!bool,
};

pub fn executeTurnRequest(
    m: *tui.Model,
    gpa: std.mem.Allocator,
    s: *session_mod.Session,
    tstate: *TurnCtx,
    user_text: []const u8,
    iteration: usize,
    turn_t0: i128,
    msgs_wire: []chat.ChatMessage,
    ops: Ops,
) !bool {
    var pick = ops.pick_target(m);

    var http = http_client.Http.init(gpa, ops.io);
    defer http.deinit();

    if (!ops.ensure_model_ready(m, &http, &pick)) return false;

    const active_pick = pick;
    var used_cheap = false;
    if (ops.maybe_cheap(m, &pick)) used_cheap = true;
    defer ops.set_answering("");

    chat.cancel_current.store(false, .seq_cst);
    if (iteration > 0) {
        // Show the same wall the loop actually uses. Reporting 12 here while
        // the loop runs to 60 made the status line lie about the work left.
        const limit = ops.loop_hard_limit(m);
        const it = std.fmt.allocPrint(
            gpa,
            "thinking · iteration {d}/{d}",
            .{ iteration + 1, limit },
        ) catch "Thinking";
        ops.set_status(m, .thinking, it);
    } else {
        ops.set_status(m, .thinking, "Thinking");
    }

    var attempt: usize = 0;
    var rotations: u8 = 0;
    const denied = try ops.build_denied(gpa);
    while (true) : (attempt += 1) {
        const body_buf = try ops.body_buf(gpa);
        var sarena = std.heap.ArenaAllocator.init(gpa);
        defer sarena.deinit();
        var url_buf: [1024]u8 = undefined;
        var extra_hdrs_buf: [2]http_client.Http.ExtraHeader = undefined;
        const req = try ops.prepare_request(
            m,
            pick,
            msgs_wire,
            denied,
            sarena.allocator(),
            body_buf,
            &url_buf,
            &extra_hdrs_buf,
        );

        chat.streamChat(
            gpa,
            &http,
            req.url,
            req.bearer,
            @constCast(req.body),
            .{
                .userdata = tstate,
                .onDelta = ops.on_delta,
                .onReasoning = ops.on_reasoning,
                .onToolCall = ops.on_tool_call,
                .onFinish = ops.on_finish,
            },
            pick.kind,
            true,
            req.extra_headers,
        ) catch |err| {
            switch (ops.handle_stream_error(gpa, m, err, attempt, active_pick, &pick, &used_cheap, &rotations)) {
                .retry_request => {
                    // Tombstone the failed attempt on BOTH stores: what it
                    // streamed into the screen buffer and what it accumulated
                    // for the wire. Without this the retry appends its answer
                    // to the failed fragment's text and tool calls.
                    tstate.discardAttempt();
                    m.discardStream();
                    continue;
                },
                .cancelled => return false,
                .fail => |e| return e,
            }
        };
        break;
    }

    return ops.finalize(m, gpa, s, tstate, pick, user_text, iteration, turn_t0);
}



fn noPick(_: *tui.Model) Target {
    return .{ .def = undefined, .model = "", .kind = .openai, .base_url = "", .key = null };
}
fn notReady(_: *tui.Model, _: *http_client.Http, _: *Target) bool {
    return false;
}
fn noCheap(_: *tui.Model, _: *Target) bool {
    return false;
}
fn noAnswering(_: []const u8) void {}
fn noLimit(_: *const tui.Model) usize {
    return 1;
}
fn noStatus(_: *tui.Model, _: tui.StatusKind, _: []const u8) void {}
fn noDenied(_: std.mem.Allocator) anyerror![]const []const u8 {
    return &.{};
}
fn noBody(_: std.mem.Allocator) anyerror![]u8 {
    return error.OutOfMemory;
}
fn noRequest(_: *tui.Model, _: Target, _: []chat.ChatMessage, _: []const []const u8, _: std.mem.Allocator, _: []u8, _: []u8, _: *[2]http_client.Http.ExtraHeader) anyerror!turn_request.TurnRequest {
    return error.Unreachable;
}
fn noDelta(_: ?*anyopaque, _: []const u8) void {}
fn noTool(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8) void {}
fn noFinish(_: ?*anyopaque, _: []const u8) void {}
fn noError(_: std.mem.Allocator, _: *tui.Model, _: anyerror, _: usize, _: Target, _: *Target, _: *bool, _: *u8) stream_retry.Action {
    return .{ .fail = error.Unreachable };
}
fn noFinalize(_: *tui.Model, _: std.mem.Allocator, _: *session_mod.Session, _: *TurnCtx, _: Target, _: []const u8, _: usize, _: i128) anyerror!bool {
    return error.Unreachable;
}

test "executeTurnRequest: with no model ready the turn ends without a request" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var s = session_mod.Session.init(std.testing.allocator);
    defer s.deinit();
    var tstate = TurnCtx{ .m = &m };
    defer tstate.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expect(!(try executeTurnRequest(&m, arena_state.allocator(), &s, &tstate, "hello", 0, 0, &.{}, .{
        .io = std.testing.io,
        .pick_target = noPick,
        .ensure_model_ready = notReady,
        .maybe_cheap = noCheap,
        .set_answering = noAnswering,
        .loop_hard_limit = noLimit,
        .set_status = noStatus,
        .build_denied = noDenied,
        .body_buf = noBody,
        .prepare_request = noRequest,
        .on_delta = noDelta,
        .on_reasoning = noDelta,
        .on_tool_call = noTool,
        .on_finish = noFinish,
        .handle_stream_error = noError,
        .finalize = noFinalize,
    })));
}
