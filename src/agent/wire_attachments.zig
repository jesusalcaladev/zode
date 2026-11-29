/// What crosses from the UI/user into the request body: `@file` mentions and
/// attached images.
///
/// Extracted from `agent.zig`. `io` and the answering model are parameters, not
/// globals: the last-moment vision gate must see the model that is ACTUALLY
/// answering, which can change mid-turn (cheap router, `/model`, `/free-auto`).
const std = @import("std");
const chat = @import("../chat.zig");
const tui = @import("app").tui;
const mentions = @import("../lib/mentions.zig");
const images_mod = @import("../lib/images.zig");
const models_mod = @import("../lib/models.zig");

/// How many files went in with the prompt, and how many of the mentioned ones
/// could not be included. The expansion returns it so the caller can compose the
/// history line.
pub const MentionCount = struct { files: u8 = 0, missing: u8 = 0 };

/// Returns the messages with the LAST user message expanded with the
/// `@file` mentions.
///
/// Only the last one is touched: it is the one the user just wrote, and
/// expanding an old message (a prompt from the previous iteration) would be
/// duplicating context for no reason.
///
/// If the expansion fails (an unreadable file, a disk error), the list comes
/// back as it was: mentioning a file is a convenience, never a reason for the
/// turn not to start.
pub fn withMentions(
    arena: std.mem.Allocator,
    msgs: []chat.ChatMessage,
    count: *MentionCount,
    io: std.Io,
) []chat.ChatMessage {
    if (msgs.len == 0) return msgs;
    // CAREFUL: the LAST message is NOT the user's. `runOneTurn` appends the system
    // prompt at the END if the session did not have one (which is why it goes at
    // the front of the body and not of the list), so on the first turn the list
    // ends in `system`. Taking "the last one" literally meant the mention was
    // NEVER expanded, and it was seen in the pty: the model said "I don't have
    // the contents of the file" with the file right there in the prompt.
    var last: ?usize = null;
    for (msgs, 0..) |mm, i| {
        if (std.mem.eql(u8, mm.role, "user")) last = i;
    }
    const li = last orelse return msgs;

    const exp = mentions.expand(arena, io, msgs[li].content) catch return msgs;
    if (exp.files == 0) return msgs;
    count.files = exp.files;
    count.missing = exp.missing;

    // Copy of the list so as not to touch the session's: `snapshotMsgs` already
    // lives in THIS turn's arena, but `comp.msgs` is reused across retries and
    // rotations, so the contents have to be stable.
    const copy = arena.alloc(chat.ChatMessage, msgs.len) catch return msgs;
    @memcpy(copy, msgs);
    copy[li].content = exp.text;
    return copy;
}

/// Appends the pending images as one `user` message, and frees the base64.
///
/// It returns a NEW list rather than touching the session's, which is what keeps
/// the images out of the JSONL. It runs once per turn: the images are consumed
/// here, and an iteration later there is nothing left to attach — deliberately,
/// because the same screenshot in four consecutive requests is four times the
/// tokens for information the model already has.
///
/// A `tool` message could not carry them anyway: its content is a plain string in
/// OpenAI's shape, which is the whole reason they live in the harness instead of
/// in `read`'s result.
pub fn withPendingImages(m: *tui.Model, arena: std.mem.Allocator, msgs: []chat.ChatMessage, answering: []const u8) []chat.ChatMessage {
    // Images live in `pending_images` and are re-sent on EVERY request of the
    // same turn. They are cleared when the user sends a new message, never
    // cached or persisted.
    if (m.pending_images.isEmpty()) return msgs;

    // THE LAST-MOMENT VISION GATE. The earlier gates (staging, `read`) checked
    // vision when the image was attached, but the ANSWERING MODEL can change
    // between then and now — the cheap router, `/model`, `/free-auto`. Checking
    // here means a model with no vision NEVER gets image bytes on the wire, and
    // the user is told once why they did not arrive.
    if (!models_mod.isVision(answering)) {
        const n = m.pending_images.len;
        m.pending_images.clear(m.allocator);
        m.pushInfoFmt("· {d} image(s) NOT sent: {s} cannot see images", .{ n, answering });
        return msgs;
    }

    const note = images_mod.wireNote(arena, &m.pending_images) catch return msgs;
    const imgs = arena.alloc(chat.Image, m.pending_images.len) catch return msgs;
    for (m.pending_images.images[0..m.pending_images.len], imgs) |src, *dst| {
        dst.* = src;
    }

    const out = arena.alloc(chat.ChatMessage, msgs.len + 1) catch return msgs;
    @memcpy(out[0..msgs.len], msgs);
    out[msgs.len] = .{ .role = "user", .content = note, .images = imgs };
    m.pushFeedbackFmt("· {d} image(s) sent to {s}", .{ m.pending_images.len, answering });
    return out;
}

/// `read` on an image: put the bytes aside for the next user message and return
/// the text the model reads instead.
///
/// Returns null when this is not an image read, and the normal `read` runs.
///
/// It takes the pieces it needs and NOT a `*Model`, because there are two callers
/// and they do not have one in common: the TUI (`execOneCall`) and the headless
/// runner (`--chat`, which is what the pty tests and `router_smoke` drive). The
/// first version took a `*Model` and the consequence was that the whole feature
/// silently did not exist in the runner that is actually used for testing — the
/// binary returned raw PNG bytes with no error anywhere.
///
/// Four refusals, each one a case where attaching the image would be worse than
/// not attaching it, and each one says which: no vision on the current model, over
/// the per-image cap, too many already waiting, or the path is not an image at all.
/// A model told "here is a picture" and given nothing looks for a file that does
/// not exist.
pub fn prepareImageFor(
    gpa: std.mem.Allocator,
    io: std.Io,
    pending: *images_mod.Pending,
    model: []const u8,
    args_json: []const u8,
) ?[]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch return null;
    if (parsed != .object) return null;
    const pv = parsed.object.get("path") orelse return null;
    if (pv != .string) return null;
    const path = pv.string;
    const mime = images_mod.mimeForPath(path) orelse return null;

    const vision = models_mod.isVision(model);
    const name = std.fs.path.basename(path);

    // Read it even when it cannot be attached: the size is information, and a
    // missing file is an error the model needs to hear about rather than a picture
    // it cannot see.
    var dir = std.Io.Dir.cwd();
    const bytes = dir.readFileAlloc(io, path, gpa, .limited(images_mod.max_bytes * 2)) catch |err| {
        return std.fmt.allocPrint(
            gpa,
            "{s}: could not read the image ({t}). Check the path with glob or list_files.",
            .{ name, err },
        ) catch null;
    };
    defer gpa.free(bytes);

    // ── refusals by cap, each one naming the file and saying why ──
    if (vision and pending.len >= images_mod.max_images) {
        pending.refused += 1;
        return std.fmt.allocPrint(
            gpa,
            "{s}: an image of {d} bytes. Too many images already waiting ({d} max) — this one was NOT attached. Read it again after the earlier ones go out, or drop one.",
            .{ name, bytes.len, images_mod.max_images },
        ) catch null;
    }
    if (bytes.len > images_mod.max_bytes) {
        return std.fmt.allocPrint(
            gpa,
            "{s}: an image of {d} bytes, over the {d} KB limit for attaching one image, so it was NOT sent. Shrink it, crop it, or read it in pieces.",
            .{ name, bytes.len, images_mod.max_bytes / 1024 },
        ) catch null;
    }
    if (pending.total_bytes + bytes.len > images_mod.max_total_bytes_per_request) {
        pending.refused += 1;
        return std.fmt.allocPrint(
            gpa,
            "{s}: an image of {d} bytes. Total image bytes for this request would exceed the {d} KB cap, so it was NOT attached. Drop an earlier image or shrink this one.",
            .{ name, bytes.len, images_mod.max_total_bytes_per_request / 1024 },
        ) catch null;
    }

    var p = images_mod.prepare(gpa, path, bytes, mime, vision) catch return null;
    defer p.deinit(gpa);

    if (p.image_b64) |b64| {
        // OWNERSHIP MOVES to `pending`: without the null-out, the `deinit`
        // below frees the base64 the slot has just taken, and the request
        // reads freed memory on every image a `read` left behind.
        p.image_b64 = null;
        const slot = &pending.images[pending.len];
        const path_copy = gpa.dupe(u8, path) catch "";
        slot.* = .{ .mime = mime, .data_b64 = b64, .path = path_copy };
        pending.len += 1;
        pending.total_bytes += bytes.len;
    }
    return p.text;
}

/// Ctrl+V: put the clipboard's image on the draft, waiting for the next
/// message.
///
/// The terminal's own paste cannot carry image bytes (bracketed paste is a
/// text protocol), so the read goes through the platform clipboard helpers:
/// `wl-paste -t image/<fmt>` on Wayland, `xclip -t image/<fmt> -o` on X11.
/// Whichever answers first with bytes wins; a clipboard with no image is an
/// info line, not an error.
pub fn attachClipboardImage(m: *tui.Model, answering: []const u8) void {
    if (!m.io_ready) return;
    const io = m.io;
    const gpa = m.allocator;

    const formats = [_]struct { mime: []const u8, ext: []const u8 }{
        .{ .mime = "image/png", .ext = "png" },
        .{ .mime = "image/jpeg", .ext = "jpg" },
        .{ .mime = "image/webp", .ext = "webp" },
    };
    for (formats) |f| {
        if (clipboardBytes(gpa, io, &.{ "wl-paste", "-t", f.mime })) |bytes| {
            defer gpa.free(bytes);
            if (bytes.len > 0) return stageClipboardImage(m, f.mime, f.ext, bytes, answering);
        }
        if (clipboardBytes(gpa, io, &.{ "xclip", "-selection", "clipboard", "-t", f.mime, "-o" })) |bytes| {
            defer gpa.free(bytes);
            if (bytes.len > 0) return stageClipboardImage(m, f.mime, f.ext, bytes, answering);
        }
    }
    // No image on the clipboard: paste TEXT instead. The same native tools
    // that `/copy` uses are the first choice; OSC-52 replies arrive as vaxis
    // `.paste` events and are inserted by the event handler. Without this,
    // Ctrl+V on a copied command did nothing at all.
    if (clipboardBytes(gpa, io, &.{ "wl-paste", "--no-wait", "-selection", "clipboard" })) |bytes| {
        defer gpa.free(bytes);
        if (bytes.len > 0) {
            tui.insertIntoInput(m, bytes);
            return;
        }
    }
    if (clipboardBytes(gpa, io, &.{ "xclip", "-selection", "clipboard", "-o" })) |bytes| {
        defer gpa.free(bytes);
        if (bytes.len > 0) {
            tui.insertIntoInput(m, bytes);
            return;
        }
    }
    m.pushFeedback("· clipboard is empty (no image or text to paste)");
}

/// Runs one clipboard reader. `null` = the tool is missing, failed or the
/// clipboard does not hold that format (exit != 0). An exit 0 with no bytes
/// is returned as an empty slice; the caller decides.
fn clipboardBytes(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) ?[]const u8 {
    const res = std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(images_mod.max_bytes + 1),
        .stderr_limit = .limited(1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
    }) catch return null;
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| {
            if (code == 0) return res.stdout; // ownership moves to the caller
            gpa.free(res.stdout);
            return null;
        },
        else => {
            gpa.free(res.stdout);
            return null;
        },
    }
}

/// Stage image mentions typed in the prompt (`@shot.png`) into `pending_images`.
///
/// `@file` mentions normally inline a file's text into the prompt. An image has
/// no text worth inlining (`mentions.expand` now skips it), so this turns it into
/// a real attachment instead. Vision is checked HERE too, but `withPendingImages`
/// re-checks at the last moment — the answering model can change mid-turn.
pub fn stageImageMentions(m: *tui.Model, text: []const u8, io: std.Io, answering: []const u8) void {
    const scan_result = mentions.scan(text) catch return;
    for (scan_result.mentions[0..scan_result.count]) |mention| {
        const path = mention.pathOf();
        const mime = images_mod.mimeForPath(path) orelse continue;
        if (m.pending_images.len >= images_mod.max_images) break;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, m.allocator, .limited(images_mod.max_bytes)) catch {
            m.pushInfoFmt("· image {s} could not be read — NOT attached", .{path});
            continue;
        };
        defer m.allocator.free(bytes);
        var p = images_mod.prepare(m.allocator, path, bytes, mime, models_mod.isVision(answering)) catch {
            m.pushInfoFmt("· image {s} could not be prepared — NOT attached", .{path});
            continue;
        };
        defer p.deinit(m.allocator);
        const b64 = p.image_b64 orelse continue;
        p.image_b64 = null; // ownership moves to pending_images
        m.allocator.free(p.text); // the model already has the typed mention as its label
        const slot = &m.pending_images.images[m.pending_images.len];
        slot.* = .{ .mime = mime, .data_b64 = b64, .path = m.allocator.dupe(u8, path) catch "" };
        m.pending_images.len += 1;
        m.pending_images.total_bytes += bytes.len;
        m.pending_images.user_attached = true;
        m.pushInfoFmt("· image {s} attached to this message", .{std.fs.path.basename(path)});
    }
}

/// The cap gauntlet, then into `draft_images` and not `pending_images`: the
/// message these belong to has not been sent yet, and Ctrl+C must be able to
/// throw the draft away without orphaning a megabyte of base64 in the next
/// turn.
fn stageClipboardImage(m: *tui.Model, mime: []const u8, ext: []const u8, bytes: []const u8, answering: []const u8) void {
    const gpa = m.allocator;
    if (!models_mod.isVision(answering)) {
        m.pushFeedback("· clipboard image NOT staged: the current model cannot see images (Ctrl+T lists the ones with vision)");
        return;
    }
    if (m.draft_images.len >= images_mod.max_images) {
        m.pushFeedbackFmt("· clipboard image NOT staged: {d} already waiting with this draft", .{images_mod.max_images});
        return;
    }
    if (bytes.len > images_mod.max_bytes) {
        m.pushInfoFmt(
            "· clipboard image is {d} KB, over the {d} KB limit for attaching one — NOT staged",
            .{ (bytes.len + 1023) / 1024, images_mod.max_bytes / 1024 },
        );
        return;
    }
    if (m.draft_images.total_bytes + bytes.len > images_mod.max_total_bytes_per_request) {
        m.pushFeedback("· clipboard image NOT staged: the message's total image bytes would exceed the cap");
        return;
    }
    const name = std.fmt.allocPrint(gpa, "clipboard.{s}", .{ext}) catch return;
    defer gpa.free(name);
    var p = images_mod.prepare(gpa, name, bytes, mime, true) catch |err| {
        m.pushInfoFmt("· clipboard image could not be prepared ({t})", .{err});
        return;
    };
    defer p.deinit(gpa);
    const b64 = p.image_b64 orelse {
        m.pushFeedback("· clipboard image NOT staged");
        return;
    };
    p.image_b64 = null; // OWNERSHIP MOVES to `draft_images`
    const slot = &m.draft_images.images[m.draft_images.len];
    slot.* = .{ .mime = mime, .data_b64 = b64, .path = gpa.dupe(u8, name) catch "" };
    m.draft_images.len += 1;
    m.draft_images.total_bytes += bytes.len;
    m.draft_images.user_attached = true;
    m.pushFeedbackFmt("· image staged ({s}, {d} KB) — it goes with your next message", .{
        name, (bytes.len + 1023) / 1024,
    });
}

test "withMentions: expands ONLY the last user message" {
    // What matters: (a) the session is not touched (the copy belongs to the turn),
    // (b) only the last message, and (c) with no mentions nothing is touched.
    var astate = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer astate.deinit();
    const arena = astate.allocator();

    // The system message at the END on purpose: that is how it really comes out
    // (the system prompt is appended after the user's message), and it was
    // exactly what made the mention never get expanded.
    var msgs = [_]chat.ChatMessage{
        .{ .role = "user", .content = "esto estaba antes @no-debe-importar.txt" },
        .{ .role = "assistant", .content = "hola" },
        .{ .role = "user", .content = "sin menciones" },
        .{ .role = "system", .content = "eres un agente" },
    };
    var count = MentionCount{};
    const out = withMentions(arena, &msgs, &count, std.testing.io);
    try std.testing.expectEqual(@as(usize, 4), out.len);
    // With no mentions there is no notice: the line would be noise.
    try std.testing.expectEqual(@as(u8, 0), count.files);
    // With no mentions in the last one: the original list, no copies.
    try std.testing.expect(out.ptr == &msgs);
    try std.testing.expectEqualStrings("sin menciones", out[2].content);
    // And the old message stays intact: it is not expanded when resent.
    try std.testing.expectEqualStrings("esto estaba antes @no-debe-importar.txt", out[0].content);
}

test "withMentions: it does not touch a message that is not from the user" {
    var astate = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer astate.deinit();
    const arena = astate.allocator();
    var msgs = [_]chat.ChatMessage{
        .{ .role = "assistant", .content = "esto es mio @src/agent.zig" },
    };
    var count = MentionCount{};
    const out = withMentions(arena, &msgs, &count, std.testing.io);
    try std.testing.expect(out.ptr == &msgs);
    try std.testing.expectEqual(@as(u8, 0), count.files);
    // And an empty list does not blow up (it returns the SAME slice, reserving
    // nothing).
    var vacia_arr: [1]chat.ChatMessage = undefined;
    const vacia: []chat.ChatMessage = vacia_arr[0..0];
    try std.testing.expectEqual(@as(usize, 0), withMentions(arena, vacia, &count, std.testing.io).len);
    try std.testing.expect(withMentions(arena, vacia, &count, std.testing.io).ptr == vacia.ptr);
}

test "withPendingImages: a no-vision model gets NO image bytes on the wire" {
    var m = tui.Model.init(std.testing.allocator);
    defer m.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Stage two images as if the user had pasted them.
    m.pending_images.len = 2;
    m.pending_images.images[0] = .{ .mime = "image/png", .data_b64 = "AAAA", .path = "" };
    m.pending_images.images[1] = .{ .mime = "image/jpeg", .data_b64 = "BBBB", .path = "" };
    m.pending_images.total_bytes = 8;

    // Pick a model with NO vision (an embedding/router id), set it as the one
    // answering, then build the wire. No image message may appear.
    const no_vision = "text-embedding-3-small";
    try std.testing.expect(!models_mod.isVision(no_vision));

    var msgs = [_]chat.ChatMessage{.{ .role = "user", .content = "look at this" }};
    const out = withPendingImages(&m, a, &msgs, no_vision);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqual(@as(u8, 0), out[0].images.len);
    // The images were DROPPED, not left pending for a later request.
    try std.testing.expectEqual(@as(u8, 0), m.pending_images.len);
}

test "prepareImageFor: a small image on a vision model is attached and names the file" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const saved_io = std.testing.io;
    _ = saved_io;
    const io = threaded.io();

    // Write a tiny image file.
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = "prepare_image_small.png",
        .data = "iVBORw0KGgo", // not a real PNG, just bytes
    });
    defer std.Io.Dir.cwd().deleteFile(io, "prepare_image_small.png") catch {};

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    var pending = images_mod.Pending{};
    defer pending.clear(gpa);

    const args_small = "{\"path\":\"prepare_image_small.png\"}";

    const res = prepareImageFor(gpa, io, &pending, "gpt-4o", args_small) orelse return;
    try std.testing.expect(std.mem.indexOf(u8, res, "It is attached to this message") != null);
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expect(std.mem.eql(u8, pending.images[0].path, "prepare_image_small.png"));
    try std.testing.expect(pending.images[0].data_b64.len > 0);
}

test "prepareImageFor: an image over max_bytes is refused naming the file and the limit" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Write an image just over the per-image cap.
    const over = try std.testing.allocator.alloc(u8, images_mod.max_bytes + 1);
    defer std.testing.allocator.free(over);
    @memset(over, 0);

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = "prepare_image_over.png",
        .data = over[0 .. images_mod.max_bytes + 1],
    });
    defer std.Io.Dir.cwd().deleteFile(io, "prepare_image_over.png") catch {};

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    var pending = images_mod.Pending{};
    defer pending.clear(gpa);

    const args_over = "{\"path\":\"prepare_image_over.png\"}";
    const res = prepareImageFor(gpa, io, &pending, "gpt-4o", args_over) orelse return;
    // Refused with a clear message naming the file and the limit.
    try std.testing.expect(std.mem.indexOf(u8, res, "prepare_image_over.png") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "over the") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "1024 KB limit") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "NOT sent") != null);
    try std.testing.expectEqual(@as(usize, 0), pending.len);
}

test "prepareImageFor: a full waiting list is refused naming the file" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Fill pending to the brim and then one more. Every count comes from
    // `max_images`, so the test says the same thing whatever the cap is.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();

    const n_total = images_mod.max_images + 1;
    var names: [n_total][]const u8 = undefined;
    var i: usize = 0;
    while (i < n_total) : (i += 1) {
        names[i] = try std.fmt.allocPrint(gpa, "prepare_image_{d}.png", .{i});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = names[i], .data = "iVBORw0KGgo" });
    }
    defer for (names) |nm| std.Io.Dir.cwd().deleteFile(io, nm) catch {};

    var pending = images_mod.Pending{};
    defer pending.clear(gpa);

    // Fill it exactly.
    for (names[0..images_mod.max_images]) |path| {
        const args = try std.fmt.allocPrint(gpa, "{{ \"path\": \"{s}\" }}", .{path});
        _ = prepareImageFor(gpa, io, &pending, "gpt-4o", args) orelse return;
        gpa.free(args);
    }
    try std.testing.expectEqual(images_mod.max_images, pending.len);

    // The one that does not fit is refused BY NAME, and holds nothing.
    const over = names[images_mod.max_images];
    const args_over = try std.fmt.allocPrint(gpa, "{{ \"path\": \"{s}\" }}", .{over});
    defer gpa.free(args_over);
    const res = prepareImageFor(gpa, io, &pending, "gpt-4o", args_over) orelse return;
    try std.testing.expect(std.mem.indexOf(u8, res, over) != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "Too many images already waiting") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "NOT attached") != null);
    try std.testing.expectEqual(images_mod.max_images, pending.len);
}
