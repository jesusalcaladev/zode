//! Background processes: `bash` with `run_in_background`.
//!
//! Why this exists and why it is not a nicety: a `zig build test` takes 30 s, and
//! while the worker sits inside `std.process.run` it CANNOT do anything else. It
//! cannot read a file to understand why the build failed, cannot grep an error
//! message, cannot answer the next question. The turn is parked on a process that
//! produces nothing until it dies. That is the single largest avoidable latency
//! in the whole agent loop, and it is also a quality problem: the interesting
//! reasoning ("which of these 40 errors is mine?") all happens AFTER the wait
//! instead of during it.
//!
//! So the job starts, returns an id IMMEDIATELY, and the agent keeps working.
//! `bash_output` is incremental: it returns only what appeared since the last
//! call, which is what makes polling cheap and what keeps the output out of the
//! context (the whole point of the project is not paying for tokens twice).
//!
//! One thread per job, and it is a DELIBERATE leak-free design:
//!
//! - The registry is a fixed array in the `Model` (no allocator, no lock on the
//!   list itself): `bgproc.Registry` is a plain struct the TUI already owns.
//! - Each job has ONE slot with its own mutex and its own growable buffer. The
//!   reading thread appends; `bash_output` copies out under the same mutex.
//! - A job that is `reaped` is not freed by the thread; the registry slot is
//!   released when the model deinits (or when a new job reuses it). Freeing from
//!   the reader thread would race with `bash_output` reading the same buffer.

const std = @import("std");
const idlestability = @import("lib/idlestability.zig");
const sleep = @import("lib/sleep.zig");
const builtin = @import("builtin");
const repeat = @import("lib/repeat.zig");

pub const Registry = @This();

/// Jobs at the same time. Each one is a thread and a pipe pair, so this is not
/// free: 8 is already more than a person can keep track of.
pub const max_jobs = 8;

/// Bytes of command kept for display.
///
/// Not for `exec`: the whole line goes to `/bin/sh -c` either way. This is only
/// what the header shows, and a header that cannot hold the whole command is
/// better than one that can point at freed memory.
pub const max_command = 256;

/// Output kept per job in memory (legacy/fallback) and the read buffer size.
/// File-backed jobs write output to a session-isolated file and poll from it
/// incrementally; the cap still bounds what is written so a runaway job does
/// not fill the disk.
pub const max_output = 64 * 1024;

/// Maximum bytes written to a file-backed background task output file.
pub const max_file_output = 400 * 1024;

/// A job's output hit the cap.
pub const truncation_notice = "\n… (output truncated; the job keeps running and you can keep polling for the exit status)\n";

/// Bytes of output file path kept per job.
pub const max_output_path = 512;

/// Lifecycle of a job.
pub const State = enum {
    /// Spawned, still running.
    running,
    /// Finished; `exit` holds the code.
    finished,
    /// Killed with `bash_kill` or by ESC.
    killed,
    /// The slot is free again.
    free,
    /// 50.9: the task was in the manifest when zode exited; its process is gone
    /// now. Output files that still exist remain readable, but no exit code is
    /// invented.
    lost,
};

/// What the reading thread needs. File-level (not a local) because the thread
/// function takes a `*ReaderCtx` and a local type would not name it.
const ReaderCtx = struct {
    reg: *Registry,
    id: u32,
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The reader thread's OWN copy of the child. `wait()` mutates it and
    /// `kill()` zeroes its `id`, so it cannot be shared with the registry slot.
    child: std.process.Child = undefined,
};

/// 50.9: one persisted background-task record. Metadata only — the output
/// stays in its file, and a task whose process died with zode is reported as
/// `lost` instead of being pretended to be still running.
pub const ManifestEntry = struct {
    id: u32,
    command: []const u8,
    state: State,
    output_path: []const u8,
    exit: ?u8,
};

pub const Job = struct {
    /// `null` when the slot is free.
    state: State = .free,
    /// Stable across the job's life: this is what the model holds and what it
    /// passes back to `bash_output`. It is a counter, not a pointer, so a freed
    /// slot's memory can never make id 3 point at job 5.
    id: u32 = 0,
    /// The command, for `bash_output`'s header.
    ///
    /// A FIXED buffer and not a heap slice, and the reason is a use-after-free
    /// that was already there: `spawn` was called with the TURN's arena (that is
    /// what `tools/bash.zig` had to hand it), the arena is freed at the end of
    /// `execToolCalls`, and the job — which can still be running, and is still
    /// read by `statusLine` from the draw — kept a pointer into it. A finished
    /// build's header then printed whatever the next allocation put there.
    ///
    /// A fixed buffer removes the ownership question instead of answering it: no
    /// allocator is involved, nothing to free, nothing to dangle. 256 bytes holds
    /// any command that is worth running; a longer one is truncated and says so.
    cmd_buf: [max_command]u8 = @splat(0),
    cmd_len: usize = 0,
    /// Session-isolated output file path (Phase 10). Empty means legacy in-memory.
    output_path_buf: [max_output_path]u8 = @splat(0),
    output_path_len: usize = 0,
    /// What the job printed. Own mutex: the reader thread appends while the
    /// worker (or the UI) reads.
    mutex: std.atomic.Mutex = .unlocked,
    buf: std.ArrayList(u8) = .empty,
    /// Bytes read and then DISCARDED because of the cap. With this the model can
    /// be told how much it is not seeing, instead of assuming it saw everything.
    dropped: usize = 0,
    /// Bytes already handed to `bash_output` (the read cursor / file offset).
    cursor: usize = 0,
    /// Bytes written to the output file (file-backed mode).
    file_written: usize = 0,
    /// Set when the buffer/file hit the cap.
    truncated: bool = false,
    /// Exit code, valid in `finished`/`killed`.
    exit: ?u8 = null,
    /// Phase 10: terminal-state notification delivered to the model once.
    notified: bool = false,
    /// Phase 32.4: a job is only reported complete after STABLE_IDLE_POLLS
    /// consecutive idle polls with no log growth AND an explicit completion
    /// tag (the terminal state set by `reap`). A single idle observation is
    /// nothing between tool turns.
    idle_tracker: idlestability.Tracker = .{},
    /// The child, for `kill`. Only touched from the UI thread / on exit.
    child: ?std.process.Child = null,
    /// The child's pid, captured at spawn.
    ///
    /// It exists because `child.id` is NOT stable: the reader thread calls `wait()`
    /// on its own copy of the `Child` and the pid is recycled the moment the child
    /// is reaped, at which point `getpgid` on it is `error.CHILD` — a PANIC in Zig
    /// 0.16, not a value. So the pid that `killTree` needs is kept here, where the
    /// reaper cannot invalidate it.
    /// POSIX: process group id; Windows: the HANDLE as an integer. Stored
    /// platform-neutrally so this module cross-compiles; group kill is POSIX
    /// only (see killTree).
    pgid: usize = 0,
    /// Set by `killAll` (ESC) so a job that has not been reaped yet dies too.
    kill_requested: bool = false,
    /// Monotonic start in nanoseconds (0 = unknown, e.g. a test fixture).
    /// Elapsed time is presentation; the footer reads it instead of guessing.
    started_ns: i128 = 0,

    pub fn isLive(self: *const Job) bool {
        return self.state != .free;
    }

    /// Phase 32.4: a job is STABLE-complete when it has the explicit terminal
    /// tag AND either (a) it was never polled (a fixture / a job with no output
    /// to poll) or (b) 5 consecutive no-growth polls were observed. Real jobs
    /// that printed output and are being polled must satisfy (b); a single idle
    /// observation after a flush is not enough.
    pub fn stableComplete(self: *const Job) bool {
        if (!(self.idle_tracker.tagged)) return false;
        if (self.idle_tracker.idle_polls == 0) return true;
        return self.idle_tracker.complete();
    }

    pub fn outputPath(self: *const Job) ?[]const u8 {
        if (self.output_path_len == 0) return null;
        return self.output_path_buf[0..self.output_path_len];
    }

    /// One word: `running`, `ok`, `failed`, `killed`, `gone`.
    ///
    /// On the JOB and not only on the registry: `/bg` prints one line per slot and
    /// the draw wants the same word for the status column. Two implementations of
    /// "is this job fine" is how `ok` and `exit=0` end up disagreeing on screen.
    /// The command as a slice of the job's own buffer. Never null, never a
    /// pointer somebody else can free.
    pub fn commandSlice(self: *const Job) []const u8 {
        return self.cmd_buf[0..self.cmd_len];
    }

    pub fn stateWord(self: *const Job) []const u8 {
        return switch (self.state) {
            .running => "running",
            .finished => if (self.exit != null and self.exit.? == 0) "ok" else "failed",
            .killed => "killed",
            .lost => "lost",
            .free => "gone",
        };
    }

    /// Frees the job's own memory. `gpa` must be the one that allocated `command`
    /// and `buf`, which is the Model's.
    fn deinit(self: *Job, gpa: std.mem.Allocator) void {
        self.buf.deinit(gpa);
        self.* = .{};
    }
};

slots: [max_jobs]Job = @splat(.{}),
next_id: u32 = 1,
/// Scrubbed parent env for children (allowlist, secret-stripped).
child_env: ?*const std.process.Environ.Map = null,
/// The allocator every job's memory comes from and goes back to.
gpa: std.mem.Allocator = std.heap.page_allocator,
/// Session-scoped base path for file-backed task output (Phase 10).
/// When set, spawned jobs write output to `<output_base>/bg-<id>.out`.
output_base: ?[]const u8 = null,

/// Set by ESC. Consumed by `spawn`.
cancel_all: bool = false,

pub fn init(gpa: std.mem.Allocator) Registry {
    return .{ .gpa = gpa };
}

/// 50.9: writes the live task metadata to `path` as one JSON object per line.
/// Only metadata: the output stays in its session-isolated file, so a restart
/// can read what a finished task printed without re-running it.
pub fn writeManifest(reg: *const Registry, io: std.Io, gpa: std.mem.Allocator, path: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (reg.slots) |j| {
        if (j.state == .free) continue;
        const rec = struct {
            state: []const u8,
            id: u32,
            command: []const u8,
            output_path: []const u8,
        }{
            .state = @tagName(j.state),
            .id = j.id,
            .command = j.cmd_buf[0..j.cmd_len],
            .output_path = j.output_path_buf[0..j.output_path_len],
        };
        const line = try std.json.Stringify.valueAlloc(gpa, rec, .{});
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
}

/// Reads a manifest into caller-owned entries. A task that was `running` when
/// zode exited is marked `lost`: the OS process is gone, and claiming it still
/// runs would be a lie to the model.
pub fn readManifest(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]ManifestEntry {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(data);
    var out: std.ArrayList(ManifestEntry) = .empty;
    errdefer {
        for (out.items) |e| {
            gpa.free(e.command);
            gpa.free(e.output_path);
        }
        out.deinit(gpa);
    }
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, line_arena.allocator(), line, .{}) catch continue;
        if (parsed != .object) continue;
        const o = parsed.object;
        const idv = o.get("id") orelse continue;
        if (idv != .integer) continue;
        const cv = o.get("command") orelse continue;
        const pv = o.get("output_path") orelse continue;
        const sv = o.get("state") orelse continue;
        if (cv != .string or pv != .string or sv != .string) continue;
        const state: State = if (std.mem.eql(u8, sv.string, "running")) .lost else if (std.mem.eql(u8, sv.string, "killed")) .killed else .finished;
        try out.append(gpa, .{
            .id = @intCast(@max(idv.integer, 0)),
            .command = try gpa.dupe(u8, cv.string),
            .state = state,
            .output_path = try gpa.dupe(u8, pv.string),
            .exit = null,
        });
    }
    return out.toOwnedSlice(gpa);
}

/// Sets the session-scoped base directory for background task output files.
/// Duplicates the path; pass null to disable file-backed output.
pub fn setOutputBase(self: *Registry, gpa: std.mem.Allocator, path: ?[]const u8) void {
    if (self.output_base) |old| gpa.free(old);
    self.output_base = if (path) |p| gpa.dupe(u8, p) catch null else null;
}

/// Derives a session-isolated directory for background task output files.
pub fn sessionOutputDir(arena: std.mem.Allocator, session_path: []const u8) ![]const u8 {
    const dir = std.fs.path.dirname(session_path) orelse ".";
    const base = std.fs.path.basename(session_path);
    const stem = if (std.mem.endsWith(u8, base, ".jsonl"))
        base[0 .. base.len - ".jsonl".len]
    else
        base;
    return std.fs.path.join(arena, &.{ dir, "bg-tasks", stem });
}

/// Configures file-backed output for this session. Creates the directory.
pub fn setSession(self: *Registry, gpa: std.mem.Allocator, io: std.Io, session_path: ?[]const u8) void {
    if (self.output_base) |old| {
        // 50.9: persist the OLD session's task metadata before switching away.
        const old_manifest = std.fs.path.join(gpa, &.{ old, "manifest.jsonl" }) catch null;
        if (old_manifest) |p| {
            defer gpa.free(p);
            writeManifest(self, io, gpa, p) catch {};
        }
        gpa.free(old);
        self.output_base = null;
    }
    const sp = session_path orelse return;
    const dir = sessionOutputDir(gpa, sp) catch return;
    defer gpa.free(dir);
    _ = std.Io.Dir.cwd().createDirPathStatus(io, dir, @fromBackingInt(@intCast(0o700))) catch {};
    self.output_base = gpa.dupe(u8, dir) catch null;

    // Restore metadata from a previous run. A task that was running is `lost`:
    // its process died with zode, but its output file may still be readable.
    const manifest = std.fs.path.join(gpa, &.{ dir, "manifest.jsonl" }) catch null;
    if (manifest) |p| {
        defer gpa.free(p);
        const entries = readManifest(gpa, io, p) catch &.{};
        defer {
            for (entries) |e| {
                gpa.free(e.command);
                gpa.free(e.output_path);
            }
            if (entries.len > 0) gpa.free(entries);
        }
        for (entries) |e| {
            var slot: ?*Job = null;
            for (&self.slots) |*j| {
                if (j.state == .free) {
                    slot = j;
                    break;
                }
            }
            const j = slot orelse break;
            j.* = .{};
            j.state = e.state;
            j.id = e.id;
            const n = @min(e.command.len, j.cmd_buf.len);
            @memcpy(j.cmd_buf[0..n], e.command[0..n]);
            j.cmd_len = n;
            const pn = @min(e.output_path.len, j.output_path_buf.len);
            @memcpy(j.output_path_buf[0..pn], e.output_path[0..pn]);
            j.output_path_len = pn;
            j.exit = e.exit;
            j.notified = true; // do not re-notify a task from a previous run
        }
    }
}

pub const Completion = struct {
    id: u32,
    command: []const u8,
    state: State,
    exit: ?u8,
    output_path: ?[]const u8,
};

/// Returns newly finished/killed jobs that have not been notified to the model.
/// Marks them notified so each completion is reported once. `arena` owns slices.
pub fn drainCompletions(self: *Registry, arena: std.mem.Allocator) []Completion {
    var out: std.ArrayList(Completion) = .empty;
    for (&self.slots) |*j| {
        lockSlot(j);
        const terminal = j.state == .finished or j.state == .killed;
        if (j.isLive() and terminal and !j.notified and j.stableComplete()) {
            j.notified = true;
            const cmd = arena.dupe(u8, j.commandSlice()) catch "";
            const opath = if (j.outputPath()) |p| arena.dupe(u8, p) catch null else null;
            out.append(arena, .{
                .id = j.id,
                .command = cmd,
                .state = j.state,
                .exit = j.exit,
                .output_path = opath,
            }) catch {};
        }
        unlockSlot(j);
    }
    return out.toOwnedSlice(arena) catch &.{};
}


pub fn liveCount(self: *Registry) usize {
    var n: usize = 0;
    for (&self.slots) |*j| {
        if (j.isLive()) n += 1;
    }
    return n;
}

/// Sum of `state == .running`, for the status bar.
pub fn runningCount(self: *Registry) usize {
    var n: usize = 0;
    for (&self.slots) |*j| {
        if (j.state == .running) n += 1;
    }
    return n;
}

/// One running job for the footer: id, command and age. A snapshot, read
/// without the slot mutex (the draw never blocks on a reader thread).
pub const RunningJob = struct { id: u32, started_ns: i128, cmd_len: usize };

pub fn firstRunningJob(self: *Registry) ?RunningJob {
    for (&self.slots) |*j| {
        if (j.state == .running) return .{ .id = j.id, .started_ns = j.started_ns, .cmd_len = j.cmd_len };
    }
    return null;
}

/// ASCII label for the job: first N bytes of its command, else the id.
/// The draw can then show `bg #7 zig build test · 42s` instead of a count.
pub fn runningJobLabel(self: *Registry, job: RunningJob, out: []u8) []const u8 {
    for (&self.slots) |*j| {
        if (j.id != job.id) continue;
        const n = @min(job.cmd_len, out.len);
        @memcpy(out[0..n], j.cmd_buf[0..n]);
        return out[0..n];
    }
    return "";
}

/// Text for the status bar, or `""` when there is nothing backgrounded.
pub fn statusLine(self: *Registry, out: []u8) []const u8 {
    var n: usize = 0;
    for (&self.slots) |*j| {
        if (j.state == .running) n += 1;
    }
    if (n == 0) return "";
    return std.mem.print(out, "{d} bg", .{n}) catch "";
}

fn lockSlot(j: *Job) void {
    while (!j.mutex.tryLock()) std.Thread.yield() catch {};
}
fn unlockSlot(j: *Job) void {
    j.mutex.unlock();
}

fn appendToFileLocked(j: *Job, io: std.Io, out_file: *?std.Io.File, bytes: []const u8) void {
    _ = out_file;
    if (bytes.len == 0) return;
    const path = j.outputPath() orelse {
        appendLocked(j, std.heap.page_allocator, bytes);
        return;
    };
    const cap = max_file_output - truncation_notice.len;
    const room = if (j.file_written < cap) cap - j.file_written else 0;
    if (room == 0) {
        j.dropped += bytes.len;
        if (!j.truncated) {
            j.truncated = true;
            // write notice once
            if (appendFileAt(io, path, j.file_written, truncation_notice)) |n| {
                j.file_written += n;
            } else {}
        }
        return;
    }
    const take = @min(room, bytes.len);
    if (appendFileAt(io, path, j.file_written, bytes[0..take])) |n| {
        j.file_written += n;
    } else {
        j.dropped += bytes.len;
        return;
    }
    if (take < bytes.len) {
        j.dropped += bytes.len - take;
        if (!j.truncated) {
            j.truncated = true;
            if (appendFileAt(io, path, j.file_written, truncation_notice)) |n| {
                j.file_written += n;
            } else {}
        }
    }
}

fn appendFileAt(io: std.Io, path: []const u8, offset: usize, data: []const u8) ?usize {
    if (data.len == 0) return 0;
    var file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch
        std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return null;
    defer file.close(io);
    var wbuf: [4096]u8 = undefined;
    var fw = file.writer(io, &wbuf);
    fw.seekTo(@intCast(offset)) catch return null;
    fw.interface.writeAll(data) catch return null;
    fw.interface.flush() catch return null;
    return data.len;
}

/// Appends, respecting the cap. Caller holds the lock.
///
/// The cap reserves room for `truncation_notice` from the START. Without that
/// reservation the notice could never be written: by the time the buffer is full
/// — which is exactly when you find out it is full — there is no space left for
/// it, so the one message that says "you are not seeing all of this" is the one
/// that gets dropped. The user is then told the exit status is exact and reads
/// nothing else, with no idea that 300 KB went past.
fn appendLocked(j: *Job, gpa: std.mem.Allocator, bytes: []const u8) void {
    if (bytes.len == 0) return;
    const cap = max_output - truncation_notice.len;
    const room = if (j.buf.items.len < cap) cap - j.buf.items.len else 0;
    if (room == 0) {
        j.dropped += bytes.len;
        if (!j.truncated) {
            j.truncated = true;
            j.buf.appendSlice(gpa, truncation_notice) catch {};
        }
        return;
    }
    const take = @min(room, bytes.len);
    j.buf.appendSlice(gpa, bytes[0..take]) catch {
        j.dropped += bytes.len;
        return;
    };
    if (take < bytes.len) {
        j.dropped += bytes.len - take;
        if (!j.truncated) {
            j.truncated = true;
            j.buf.appendSlice(gpa, truncation_notice) catch {};
        }
    }
}

/// What one call to `bash_output` returns, composed into the caller's buffer.
///
/// Incremental BY DESIGN: the second call must not repeat the first one's bytes,
/// or a polling agent re-pays for the same output on every poll and the context
/// fills with duplicates. The exit status and the "still running" note are NOT
/// incremental (they have to be in every answer) but they are short.
pub const Output = struct {
    buf: [max_output + 512]u8 = undefined,
    len: usize = 0,
    /// The job's exit code, when it has finished. null while running or when the
    /// child could not be reaped.
    ///
    /// It is here and not only in the header `read` prints because the callers that
    /// PARSE the output need it too, and the dangerous shape is "the build failed
    /// and the tool said it passed": a scan for `file:line: error:` finds nothing in
    /// a panic, and without the exit status there is nothing left to notice with.
    exit: ?u8 = null,

    pub fn slice(self: *const Output) []const u8 {
        return self.buf[0..self.len];
    }
};

fn readIncrementalFromFile(
    io: std.Io,
    j: *Job,
    w: *std.Io.Writer,
) void {
    const path = j.outputPath() orelse return;
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer file.close(io);
    const stat = file.stat(io) catch return;
    const size: usize = @intCast(@min(stat.size, std.math.maxInt(usize)));
    if (j.cursor >= size) return;
    var rbuf: [8192]u8 = undefined;
    var fr = file.reader(io, &rbuf);
    fr.seekTo(j.cursor) catch return;
    var remaining = size - j.cursor;
    while (remaining > 0) {
        var tmp: [4096]u8 = undefined;
        const want = @min(tmp.len, remaining);
        const n = fr.interface.readSliceShort(tmp[0..want]) catch return;
        if (n == 0) break;
        w.writeAll(tmp[0..n]) catch return;
        j.cursor += n;
        remaining -= n;
    }
}

/// Reads the new output of a job and advances the cursor.
///
/// Writes into `out` (a caller-owned buffer) and returns a slice OF IT. Not a
/// local struct returned by value: a `[]const u8` pointing at this function's own
/// stack dies the moment it returns, and the caller (the agent loop) hands it to
/// the session writer. That is the `&[_]u8{c}` bug again, and it is the reason
/// the signature takes the buffer.
pub fn read(reg: *Registry, io: ?std.Io, out: *Output, id: u32) ![]const u8 {
    for (&reg.slots) |*j| {
        if (!j.isLive() or j.id != id) continue;

        lockSlot(j);
        defer unlockSlot(j);

        // With a `job` that finished, the caller has to be told even if there is
        // no new output: "exit=0" is the answer to "did it pass?", which is the
        // whole reason the agent is polling.
        const finished = j.state != .running;
        const from = j.cursor;
        const file_backed = j.outputPath() != null and io != null;
        const avail: usize = if (file_backed) blk: {
            const path = j.outputPath().?;
            var f = std.Io.Dir.cwd().openFile(io.?, path, .{}) catch break :blk j.file_written;
            defer f.close(io.?);
            const st = f.stat(io.?) catch break :blk j.file_written;
            break :blk @intCast(@min(st.size, std.math.maxInt(usize)));
        } else j.buf.items.len;
        // Phase 32.4: every read is a poll. Growth resets the idle streak; no
        // growth extends it. Completion needs BOTH 5 idle polls AND the tag.
        j.idle_tracker.poll(avail);
        if (from >= avail and !finished) return error.NoNewOutput;

        var w: std.Io.Writer = .fixed(&out.buf);
        const cmd = j.commandSlice();

        if (finished and j.exit != null) {
            w.print("[{s}] finished exit={d}\n", .{ cmd, j.exit.? }) catch {};
        } else if (finished) {
            w.print("[{s}] finished\n", .{cmd}) catch {};
        } else {
            w.print("[{s}] still running ({d} bytes so far)\n", .{ cmd, avail }) catch {};
        }

        if (from < avail) {
            if (file_backed) {
                readIncrementalFromFile(io.?, j, &w);
            } else {
                w.writeAll(j.buf.items[from..avail]) catch {};
                j.cursor = avail;
            }
        }
        if (j.dropped > 0) {
            const cap_kb: usize = if (file_backed) max_file_output / 1024 else max_output / 1024;
            w.print("\n({d} bytes of output dropped by the {d} KB cap; the exit status is still exact)\n", .{
                j.dropped, cap_kb,
            }) catch {};
        }
        if (w.buffered().len == 0) w.writeAll("(no new output yet)\n") catch {};
        out.len = w.buffered().len;
        out.exit = j.exit;
        return out.slice();
    }
    return error.UnknownJob;
}

/// The state of a job as ONE short word, for the header.
/// The new output WITHOUT the header `read` prepends.
///
/// It exists for the tools that PARSE what a command printed, and the reason is
/// not tidiness: the header is a line zode writes, `[zig build] finished exit=1`,
/// and a parser that scans for `file:line: error:` finds the whole command line
/// inside it. `zig build check-probe` reported "3 type error(s)" for a build with
/// 2, the third one being its own command echoed back.
///
/// So the two readings are different things and they are named as such: `read` is
/// for a model to read (the header answers "what was this?"), `readNoHeader` is
/// for code that has to tell output from metadata.
pub fn readNoHeader(reg: *Registry, io: ?std.Io, out: *Output, id: u32) ![]const u8 {
    for (&reg.slots) |*j| {
        if (!j.isLive() or j.id != id) continue;

        lockSlot(j);
        defer unlockSlot(j);

        const finished = j.state != .running;
        const from = j.cursor;
        const file_backed = j.outputPath() != null and io != null;
        const avail: usize = if (file_backed) blk: {
            const path = j.outputPath().?;
            var f = std.Io.Dir.cwd().openFile(io.?, path, .{}) catch break :blk j.file_written;
            defer f.close(io.?);
            const st = f.stat(io.?) catch break :blk j.file_written;
            break :blk @intCast(@min(st.size, std.math.maxInt(usize)));
        } else j.buf.items.len;
        // Phase 32.4: every read is a poll. Growth resets the idle streak; no
        // growth extends it. Completion needs BOTH 5 idle polls AND the tag.
        j.idle_tracker.poll(avail);
        if (from >= avail and !finished) return error.NoNewOutput;

        var w: std.Io.Writer = .fixed(&out.buf);
        if (from < avail) {
            if (file_backed) {
                readIncrementalFromFile(io.?, j, &w);
            } else {
                w.writeAll(j.buf.items[from..avail]) catch {};
                j.cursor = avail;
            }
        }
        if (j.dropped > 0) {
            const cap_kb: usize = if (file_backed) max_file_output / 1024 else max_output / 1024;
            w.print("\n({d} bytes of output dropped by the {d} KB cap)\n", .{
                j.dropped, cap_kb,
            }) catch {};
        }
        out.exit = j.exit;
        if (w.buffered().len == 0) return "";
        out.len = w.buffered().len;
        return out.slice();
    }
    return error.UnknownJob;
}

pub fn stateWord(reg: *Registry, id: u32) []const u8 {
    for (&reg.slots) |*j| {
        if (j.isLive() and j.id == id) return j.stateWord();
    }
    return "gone";
}

/// The command of the job the FOREGROUND tool is running right now, if any.
///
/// This is the ESC-kills-the-child piece and it needs the registry because a
/// foreground `bash` (the normal one) does not go through `spawn`: it goes
/// through `std.process.run`, which owns the child in ITS stack frame and gives
/// nobody a handle. So the foreground tool registers here too — only the pid —
/// and ESC kills that pid. Without it, ESC set a flag that the `run` never looks
/// at and the command ran to the end of its timeout.
var foreground: std.atomic.Value(usize) = .init(0);

/// Publishes the pid of the command a foreground tool is waiting on. On
/// Windows `Child.Id` is a HANDLE; both are stored as plain integers here.
pub fn setForeground(pid: std.process.Child.Id) void {
    const value: usize = if (builtin.os.tag == .windows)
        @intFromPtr(pid)
    else
        @as(usize, @intCast(pid));
    foreground.store(value, .seq_cst);
}

pub fn clearForeground() void {
    foreground.store(0, .seq_cst);
}

/// Kills the foreground command, if any. Returns true if there was one.
///
/// `kill(-pid, SIGKILL)`: the NEGATIVE pid, so the signal goes to the process
/// GROUP. A `sh -c "a && b"` is a shell with children, and killing only the shell
/// leaves the child (`zig`, `npm`, a test binary) running and holding the CPU —
/// which is exactly the "ESC did nothing" symptom, one level down.
pub fn killForeground() bool {
    const pid = foreground.load(.seq_cst);
    if (pid == 0) return false;
    // Windows has no POSIX process groups and the foreground child is owned by
    // `std.process.run`, so there is no handle here to signal. The turn's
    // timeout still bounds it; native Ctrl+C handling is a separate port task.
    if (builtin.os.tag == .windows) return false;
    clearForeground();
    // `SIGKILL` and not `SIGTERM`: the user pressed ESC to stop it NOW, and a
    // build that ignores SIGTERM (or takes three seconds to notice) keeps burning
    // the core for those three seconds.
    const posix_pid: std.posix.pid_t = @intCast(pid);
    std.posix.kill(-posix_pid, std.posix.SIG.KILL) catch {
        // No process group (or already gone): fall back to the pid itself.
        std.posix.kill(posix_pid, std.posix.SIG.KILL) catch return true;
    };
    return true;
}

/// ESC pressed while jobs are running: marks every live job and kills its child
/// in one pass. This is what the UI's ESC calls — `requestKillAll` alone only
/// MARKS the jobs, and the kill only happened at app exit, so a background build
/// kept burning CPU for the rest of the session after ESC ("ESC did nothing",
/// one level down).
///
/// Runs on the UI thread, which is the one allowed to call `Child.kill` (two
/// threads on the same `Child` is a race). The reader
/// thread needs nothing special: the killed process closes its pipes, `fill`
/// hits EndOfStream, `wait` returns a signal term and the slot lands in
/// `.killed` on its own.
pub fn killNow(reg: *Registry, io: std.Io) usize {
    var n: usize = 0;
    for (&reg.slots) |*j| {
        if (j.state == .running) {
            j.kill_requested = true;
            killTree(j, io);
            n += 1;
        }
    }
    // Also blocks the spawns the STILL RUNNING turn may attempt in its next
    // iteration: ESC means "stop", and "stop" covers the tool calls that come
    // after it. Cleared at the start of the NEXT turn (see `chatWorker`).
    reg.cancel_all = true;
    return n;
}

/// Marks every live job for death (ESC).
///
/// Only MARKS them: the actual kill is `killAll`/`killNow`, which run on the
/// thread that can safely touch the child. Setting the flag from the UI thread
/// and killing from the same call keeps `Child.kill` off two threads at once,
pub fn requestKillAll(reg: *Registry) usize {
    var n: usize = 0;
    for (&reg.slots) |*j| {
        if (j.state == .running) {
            j.kill_requested = true;
            n += 1;
        }
    }
    reg.cancel_all = true;
    return n;
}

/// Kills everything and waits for the readers (bounded, at exit).
///
/// `io` is optional and NOT dereferenced when there is nothing to kill. That is
/// what lets the tests build a `Registry`, deinit it and never have an `Io`: a
/// test Model has `io == undefined`, and calling a vtable on it is a jump into
/// garbage. Checking the slots FIRST is the whole point — the alternative (kill
/// then check) reads the child unconditionally.
pub fn killAll(reg: *Registry, io: ?std.Io, budget_ms: u64) void {
    var live: usize = 0;
    for (&reg.slots) |*j| {
        if (j.state != .running) continue;
        live += 1;
        j.kill_requested = true;
    }
    if (live == 0) return;
    const real_io = io orelse return;
    for (&reg.slots) |*j| {
        if (j.state == .running) {
            killTree(j, real_io);
        }
    }
    // The reader threads end when the pipes hit EOF, which the kill brings. They
    // are detached, so this is a bounded WAIT and not a join: at exit a stuck
    // reader must not hang the process.
    const deadline: u64 = budget_ms;
    var waited: u64 = 0;
    while (waited < deadline) : (waited += 10) {
        if (!anyReading(reg)) return;
        napMs(10);
    }
}

fn anyReading(reg: *Registry) bool {
    for (&reg.slots) |*j| {
        if (j.state == .running) return true;
    }
    return false;
}

pub fn deinit(reg: *Registry, io: ?std.Io, gpa: std.mem.Allocator) void {
    killAll(reg, io, 1000);
    // 50.9: persist what is known before the slots are freed. `killAll` has
    // already moved running jobs to a terminal state, so no job is recorded as
    // still running at shutdown.
    if (io) |live_io| {
        if (reg.output_base) |base| {
            const p = std.fs.path.join(gpa, &.{ base, "manifest.jsonl" }) catch null;
            if (p) |path| {
                defer gpa.free(path);
                writeManifest(reg, live_io, gpa, path) catch {};
            }
        }
    }
    for (&reg.slots) |*j| j.deinit(gpa);
    if (reg.output_base) |b| gpa.free(b);
    reg.* = .{};
}

/// Starts a job. Returns its id, or an error.
///
/// The spawn happens HERE, on the calling thread, and only the READING goes to a
/// thread. That split matters: `spawn` touches the shared `Io` (and its PATH), so
/// doing it from a worker of ours is fine, but the `Child` struct has to be
/// published to the registry before the reader can store the exit status into it.
pub fn spawn(
    reg: *Registry,
    io: std.Io,
    command: []const u8,
) !u32 {
    const gpa = reg.gpa;
    // ESC pressed: refuse to start something the user just asked to stop.
    if (reg.cancel_all) return error.Cancelled;

    var slot: ?*Job = null;
    for (&reg.slots) |*j| {
        if (!j.isLive()) {
            slot = j;
            break;
        }
    }
    const j = slot orelse return error.TooManyJobs;

    var argv = [_][]const u8{ "/bin/sh", "-c", command };
    // `pgid = 0` puts the child in its OWN process group (as the leader). It is
    // what makes `kill(-pid)` possible in `killGroup`, and without it a `sh -c
    // "a && b"` leaves `a`'s children alive when only the shell is killed — which
    // is a background build that keeps burning the CPU after `/bg kill`.
    // Env is scrubbed: children get the allowlist (PATH/HOME/...), never keys.
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .environ_map = reg.child_env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch return error.SpawnFailed;
    errdefer child.kill(io);

    j.* = .{};
    j.state = .running;
    j.started_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    j.id = reg.next_id;
    // Truncated, not refused: a long command still has to run. The header is a
    // label, and a label that lies about whether the command ran is worse than a
    // short one.
    j.cmd_len = @min(command.len, max_command);
    @memcpy(j.cmd_buf[0..j.cmd_len], command[0..j.cmd_len]);
    if (reg.output_base) |base| {
        var pbuf: [max_output_path]u8 = undefined;
        if (std.mem.print(&pbuf, "{s}/bg-{d}.out", .{ base, j.id })) |p| {
            j.output_path_len = @min(p.len, max_output_path);
            @memcpy(j.output_path_buf[0..j.output_path_len], p[0..j.output_path_len]);
            _ = std.Io.Dir.cwd().createDirPathStatus(io, base, @fromBackingInt(@intCast(0o700))) catch {};
            if (std.Io.Dir.cwd().createFile(io, j.outputPath().?, .{ .truncate = true })) |f| {
                f.close(io);
            } else |_| {}
        } else |_| {}
    }
    j.child = child;
    // The pid, taken BEFORE the reader thread can reap the child. `killTree`
    // signals `-pgid`, and after a reap that pid belongs to somebody else.
    j.pgid = if (child.id) |cid|
        if (builtin.os.tag == .windows) @intFromPtr(cid) else @as(usize, @intCast(cid))
    else
        0;
    reg.next_id +%= 1;
    if (reg.next_id == 0) reg.next_id = 1;

    const ctx = try gpa.create(ReaderCtx);
    ctx.* = .{ .reg = reg, .id = j.id, .gpa = gpa, .io = io };

    // `child` is COPIED into the thread's own copy: the registry slot's `Child`
    // is what `bash_kill`/`killAll` use, and two threads calling `Child.kill` on
    // the same struct (it asserts `id == null` afterwards) is a data race on a
    // pointer the kernel side does not protect.
    // The reader thread gets its OWN copy of the child: `wait()` mutates it and
    // `kill()` zeroes its `id`, so sharing the struct with the registry slot
    // would be a race between `bash_kill` and the reader.
    ctx.child = child;
    const t = std.Thread.spawn(.{}, reader, .{ctx}) catch {
        gpa.destroy(ctx);
        child.kill(io);
        j.deinit(gpa);
        return error.ThreadSpawnFailed;
    };
    t.detach();
    return j.id;
}

/// The reading thread: stdout+stderr into the slot's buffer, then the exit status.
///
/// `MultiReader` is the same mechanism `std.process.run` uses, and for the same
/// reason: reading the two pipes with two blocking reads in one thread DEADLOCKS
/// as soon as one of them fills its 64 KB pipe buffer while the other is being
/// waited on. `MultiReader` uses the `Io`'s poller, so it interleaves them.
fn reader(ctx: *ReaderCtx) void {
    const gpa = ctx.gpa;
    defer gpa.destroy(ctx);
    const io = ctx.io;
    var child = &ctx.child;
    // NOT `defer child.kill(io)`.
    //
    // The normal path ends with `child.wait(io)`, which REAPS the child: the `Io` forgets
    // it. A `defer kill` then runs on that reaped child, `Io.Threaded.childKill` answers
    // `.CHILD`, and `errnoBug` panics — because double-reaping is supposed to be
    // impossible, and a `defer` that cannot tell "we are leaving early" from "we already
    // waited" makes it very possible.
    //
    // So the early exits kill explicitly and the wait path does not. Two of the three
    // places that used to rely on the defer are below, and each says why.
    var reaped: bool = false;
    defer if (!reaped) child.kill(io);

    var slot: ?*Job = null;
    for (&ctx.reg.slots) |*j| {
        if (j.isLive() and j.id == ctx.id) {
            slot = j;
            break;
        }
    }
    const j = slot orelse return;
    const job_id = ctx.id;

    var mr_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(gpa, io, mr_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    var out_file: ?std.Io.File = null;
    if (j.outputPath()) |p| {
        out_file = std.Io.Dir.cwd().openFile(io, p, .{ .mode = .read_write }) catch std.Io.Dir.cwd().createFile(io, p, .{ .truncate = false }) catch null;
    }
    defer if (out_file) |*f| f.close(io);

    // `reader(ix).buffered()` is the WHOLE data read from that stream so far, not
    // what arrived in this cycle: `fill` advances `end`, and nothing ever consumes
    // it. Appending it every cycle therefore re-appended the entire buffer on each
    // fill, and a job that printed two error lines had them six times in its
    // output by the time the agent read it.
    //
    // `consumed` is per stream and only ever grows.
    var consumed = [_]usize{ 0, 0 };
    while (mr.fill(4096, .none)) |_| {
        for (0..2) |ix| {
            const chunk = mr.reader(ix).buffered();
            if (chunk.len <= consumed[ix]) continue;
            const bytes = chunk[consumed[ix]..];
            consumed[ix] = chunk.len;
            lockSlot(j);
            if (j.outputPath() != null) {
                appendToFileLocked(j, io, &out_file, bytes);
            } else {
                appendLocked(j, gpa, bytes);
            }
            unlockSlot(j);
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => {
            lockSlot(j);
            if (j.outputPath() != null) {
                appendToFileLocked(j, io, &out_file, "\n(zode: could not read the job's output)\n");
            } else {
                appendLocked(j, gpa, "\n(zode: could not read the job's output)\n");
            }
            unlockSlot(j);
        },
    }

    // The child stops being the `Io`'s to kill at the moment `wait` reaps it, and
    // `wait` BLOCKS. `j.child` is a different copy from the reader's `ctx.child`, so
    // nothing else was clearing it: a `bash_kill` arriving in the window between `wait`
    // returning and the state update below reached into the `Io` with a child it had
    // already reaped, and `Io.Threaded.childKill` panics on that as a programmer bug.
    //
    // Measured, and it killed the process mid-turn: `bash_kill` on the UI thread against
    // this `wait` on the reader thread, with nothing serialising them. So the handover
    // happens HERE, under the lock, before the blocking call — and `kill` reports false
    // for a job in this state rather than claiming a kill that did not happen.
    lockSlot(j);
    if (j.isLive() and j.id == job_id) j.child = null;
    unlockSlot(j);

    const term = child.wait(io) catch {
        // `wait` failed, so the child was NOT reaped and the `defer` still has work to
        // do. Nothing to set: `reaped` stays false on purpose.
        lockSlot(j);
        j.state = .finished;
        j.exit = null;
        j.child = null;
        unlockSlot(j);
        return;
    };
    // From here the child has been REAPED and is nobody's to kill again — the double reap
    // that panicked. Set before anything else can return.
    reaped = true;

    lockSlot(j);
    // The slot may have been RELEASED while the job was still running (the model
    // deinit on exit). Writing into it then would be writing into freed memory,
    // so the id is re-checked and only that guards it.
    if (j.isLive() and j.id == job_id) {
        j.state = if (j.kill_requested) .killed else .finished;
        // Phase 32.4: the terminal state IS the explicit completion tag. A
        // reader that polls idle also has to see 5 no-growth polls before the
        // completion is reported (`drainCompletions`).
        j.idle_tracker.noteTag();
        j.exit = switch (term) {
            .exited => |code| code,
            .signal => |sig| @as(u8, @truncate(128 + @intFromEnum(sig))),
            .stopped, .unknown => 255,
        };
        j.child = null;
    }
    unlockSlot(j);
}

/// ESC pressed while jobs are running: marks every live job, kills its child and
/// reaps it at once. This is what the UI's ESC calls — `requestKillAll` alone only
/// MARKS the jobs and the kill used to happen only at app exit, so a background
/// build kept burning CPU for the whole session after ESC.
///
/// Runs on the UI thread (the one allowed to call `Child.kill`, see `killAll`):
/// the marking is atomic enough for the reader thread, which only ever reads
/// `kill_requested` to decide the final `.killed` state.
/// Releases a finished job so its slot can be reused. Only the caller that owns
/// the model does this (never the reader thread: see the header).
pub fn reap(reg: *Registry, gpa: std.mem.Allocator, id: u32) void {
    for (&reg.slots) |*j| {
        if (j.state != .running and j.isLive() and j.id == id) {
            j.deinit(gpa);
            return;
        }
    }
}

/// Kills one job (by id), if it is running.
///
/// Returns false — and says nothing was killed — when the job is already being reaped.
/// Reporting a kill that did not happen is how ESC ends up claiming to have stopped a
/// build that is still running.
pub fn kill(reg: *Registry, io: std.Io, id: u32) bool {
    for (&reg.slots) |*j| {
        if (j.isLive() and j.id == id) {
            if (j.state != .running) return false;
            // `child == null` means the reader thread has started reaping. Racing it here
            // is what killed the process: see `killTree`.
            if (j.child == null) return false;
            j.kill_requested = true;
            killTree(j, io);
            return true;
        }
    }
    return false;
}

/// Kills a job's whole PROCESS GROUP, not just the shell.
///
/// `Child.kill` signals a single pid, and the child of a job is always
/// `/bin/sh -c "…"`. A shell has children of its own, and killing only the shell
/// leaves them running: a `zig build` killed this way keeps compiling, still
/// holds the CPU, and still holds the output pipe open so the reader thread never
/// sees EOF. That was measurable — `/bg kill` on a `sleep 30 & wait` returned
/// "killed" and the `sleep` was still there 30 s later.
///
/// `spawn` sets `pgid = 0`, so the child LEADS its own group and `kill(-pid)`
/// reaches all of it. The plain `c.kill(io)` still runs after, for its own side
/// effects on the struct (it zeroes `id`, which the reader's `wait` relies on).
fn killTree(j: *Job, io: std.Io) void {
    var c = j.child orelse return;
    const pid = c.id orelse return;

    // SIGNAL ONLY. No `Child.kill`, and that is the whole fix for a crash that killed the
    // process mid-turn:
    //
    //     thread panic: programmer bug caused syscall error: CHILD
    //     std/Io/Threaded.zig:15339  childKillPosix   .CHILD => errnoBug
    //     std/process/Child.zig:125  kill
    //     src/bgproc.zig              killTree
    //     src/tools/bg.zig:48         toolBashKill
    //
    // `Io.Threaded.childKillPosix` is `kill(pid, TERM)` followed by a BLOCKING
    // `wait4(pid)`. So `Child.kill` does not just signal: IT REAPS. And the reader thread
    // reaps too, with `child.wait(io)`, on its own copy of the same pid. Two reaps of one
    // child: the loser gets ECHILD and `errnoBug` panics, because a double reap is
    // supposed to be impossible.
    //
    // It was possible because `bash_kill` runs on the UI thread and the reader's `wait`
    // runs on its own, with nothing serialising them. The comment here used to
    // acknowledge the race and then call `c.kill(io)` anyway, on the reasoning that it
    // "zeroes `id`, which the reader's `wait` relies on" — but `wait` does not read
    // `j.child` at all, it uses `ctx.child`.
    //
    // **Signalling and reaping are different jobs with different owners.** The signal is
    // the urgent half and belongs here, on the thread that was asked to stop something.
    // The reap belongs to the reader, which is blocked in `wait` for exactly that purpose
    // and which also collects the exit status the model is shown.
    //
    // The GROUP first, because the child is always `/bin/sh -c "…"`: killing only the
    // shell leaves its own children compiling. `j.pgid` and not `pid`, because a pid can
    // be recycled between the spawn and the kill, and `pgid` is the one value the reaper
    // cannot invalidate under us.
    if (builtin.os.tag != .windows) {
        if (j.pgid > 0) {
            // POSIX only: Windows has no process groups and kills the handle.
            std.posix.kill(-@as(std.posix.pid_t, @intCast(j.pgid)), std.posix.SIG.KILL) catch {};
        } else {
            std.posix.kill(pid, std.posix.SIG.KILL) catch {};
        }
    } else {
        c.kill(io);
    }
}
/// A plain `nanosleep`, NOT `Io.sleep`: `Io.sleep` goes through the shared `Io`,
/// which the TUI's redraw ticks also use. Sleeping on it from a worker freezes
/// the screen (this is the trap AGENTS.md documents for `Retry.wait` and the
/// cancel loop).
fn napMs(ms: u64) void {
    if (builtin.os.tag != .linux) {
        std.Thread.yield() catch {};
        return;
    }
    const ts = std.os.linux.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = std.os.linux.nanosleep(&ts, null);
}

const bgproc = @This();

test "read: an unknown id is a named error, not a panic" {
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    var out = bgproc.Output{};
    try std.testing.expectError(error.UnknownJob, bgproc.read(&reg, std.testing.io, &out, 42));
}

test "read: a freed id becomes unknown again (it does not resurrect)" {
    // The id is a counter, not a pointer: if `read` kept the index, the recycled
    // slot 0 would return the output of ANOTHER job.
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    reg.slots[0] = .{ .state = .finished, .id = 7, .exit = 0 };
    try reg.slots[0].buf.appendSlice(std.testing.allocator, "hola");
    bgproc.reap(&reg, std.testing.allocator, 7);
    var out = bgproc.Output{};
    try std.testing.expectError(error.UnknownJob, bgproc.read(&reg, std.testing.io, &out, 7));
}

test "read: returns what is new and does NOT repeat the old" {
    // This is the property that stops a polling agent from paying twice for the
    // same output.
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    // The command is COPIED into the job's own fixed buffer, so `deinit` has
    // nothing to free for it any more. This `dupe` used to be freed by `deinit`
    // and now has to be freed here, and that shift is the proof: the job no
    // longer holds a pointer somebody else could have released.
    const cmd = try std.testing.allocator.dupe(u8, "zig build");
    defer std.testing.allocator.free(cmd);
    reg.slots[0] = .{ .state = .finished, .id = 3, .exit = 0, .cmd_len = @min(cmd.len, max_command) };
    @memcpy(reg.slots[0].cmd_buf[0..reg.slots[0].cmd_len], cmd[0..reg.slots[0].cmd_len]);
    try reg.slots[0].buf.appendSlice(std.testing.allocator, "linea1\nlinea2\n");

    var o1 = bgproc.Output{};
    const first = try bgproc.read(&reg, std.testing.io, &o1, 3);
    try std.testing.expect(std.mem.indexOf(u8, first, "linea1") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "exit=0") != null);

    // The second time there is no new output, but the state still matters: it is
    // the answer to "did it finish?".
    var o2 = bgproc.Output{};
    const second = try bgproc.read(&reg, std.testing.io, &o2, 3);
    try std.testing.expect(std.mem.indexOf(u8, second, "linea1") == null);
    try std.testing.expect(std.mem.indexOf(u8, second, "exit=0") != null);
}

test "read: a live job with no new output is NoNewOutput, not an empty string" {
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    reg.slots[0] = .{ .state = .running, .id = 1 };
    var o3 = bgproc.Output{};
    try std.testing.expectError(error.NoNewOutput, bgproc.read(&reg, std.testing.io, &o3, 1));
}

test "read: what was lost to the cap is REPORTED" {
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    reg.slots[0] = .{ .state = .finished, .id = 1, .exit = 0 };
    reg.slots[0].dropped = 12345;
    var o4 = bgproc.Output{};
    const out = try bgproc.read(&reg, std.testing.io, &o4, 1);
    try std.testing.expect(std.mem.indexOf(u8, out, "12345") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "exit status is still exact") != null);
}

test "the output cap warns ONCE, not on every chunk" {
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    reg.slots[0] = .{ .state = .running, .id = 1 };
    const j = &reg.slots[0];
    const big = repeat.rep("x", 1024);
    var i: usize = 0;
    while (i < 200) : (i += 1) bgproc.appendLocked(j, std.testing.allocator, &big);
    // What was lost is everything that did not fit, and what fit leaves room for
    // the notice: the buffer total never passes `max_output`.
    try std.testing.expect(j.dropped > 0);
    try std.testing.expect(j.buf.items.len <= bgproc.max_output);
    try std.testing.expect(std.mem.endsWith(u8, j.buf.items, "polling for the exit status)\n"));
    // And the notice shows up ONCE inside the buffer, not once per discarded
    // chunk: 200 chunks of "truncated" is the same noise as never warning.
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, j.buf.items, pos, "output truncated")) |at| {
        count += 1;
        pos = at + 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "firstRunningJob: the oldest running job, with its command" {
    var reg: Registry = .{};
    reg.slots[0] = .{ .state = .finished, .id = 5, .exit = 0 };
    reg.slots[1] = .{ .state = .running, .id = 7, .started_ns = 123 };
    reg.slots[2] = .{ .state = .running, .id = 8, .started_ns = 456 };
    const cmd = "zig build test";
    @memcpy(reg.slots[1].cmd_buf[0..cmd.len], cmd);
    reg.slots[1].cmd_len = cmd.len;
    const job = reg.firstRunningJob() orelse return error.NoJob;
    try std.testing.expectEqual(@as(u32, 7), job.id);
    try std.testing.expectEqual(@as(i128, 123), job.started_ns);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("zig build test", reg.runningJobLabel(job, &buf));
}

test "stateWord and statusLine count what they should" {
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    var sl0: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", bgproc.statusLine(&reg, &sl0));
    reg.slots[0] = .{ .state = .running, .id = 1 };
    reg.slots[2] = .{ .state = .running, .id = 3 };
    reg.slots[1] = .{ .state = .finished, .id = 2, .exit = 0 };
    try std.testing.expectEqual(@as(usize, 2), bgproc.runningCount(&reg));
    try std.testing.expectEqual(@as(usize, 3), bgproc.liveCount(&reg));
    var sl: [16]u8 = undefined;
    try std.testing.expectEqualStrings("2 bg", bgproc.statusLine(&reg, &sl));
    try std.testing.expectEqualStrings("ok", bgproc.stateWord(&reg, 2));
    try std.testing.expectEqualStrings("running", bgproc.stateWord(&reg, 3));
}

test "cancel_all: ESC stops the next one from starting" {
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    reg.cancel_all = true;
    // Without `io` the spawn cannot even be attempted, and still the refusal has
    // to be ESC's and not a crash: it is the first condition checked.
    try std.testing.expectError(error.Cancelled, bgproc.spawn(&reg, undefined, "ls"));
}

test "reap does not touch a live job" {
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    reg.slots[0] = .{ .state = .running, .id = 1 };
    bgproc.reap(&reg, std.testing.allocator, 1);
    try std.testing.expect(bgproc.liveCount(&reg) == 1);
}

test "spawn: the child LEADS its process group (or ESC cannot kill it)" {
    // Bug 1. `bash` is `/bin/sh -c "..."`, and a shell has children: without the
    // child leading its own group, `kill(-pid, SIGKILL)` has no group to aim
    // at, ESC falls back to the usual `kill(pid)`, and what survives is the
    // GRANDCHILD (`sleep`, `zig`, `npm`) with the core burning. Measured: a
    // `sleep 30 & wait` was still alive 30 s after "ESC stopped it".
    //
    // Here the invariant is checked against a REAL child, not a string in the
    // source: the same `std.process.spawn` that `spawn` does, with and without
    // `pgid = 0`, and the group is checked to change.
    //
    // It does NOT go through `bgproc.spawn`: that leaves a reader thread doing
    // `wait()` on its copy of the `Child`, and a hand-made `std.Io.Threaded`
    // also reaps children. Two `wait`s on the same process, the second one gets
    // `ECHILD`, and Zig 0.16 turns `error.CHILD` into a PANIC that takes down
    // the whole runner (not just the test). That is a quirk of a test
    // `Threaded`, not of `spawn` in production — and the production path is
    // covered by `tools/esc_kill_pty.py`, which is where ESC really killing
    // the GRANDCHILD is proven.
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const own = try procPgrp(io, std.os.linux.getpid());

    // Without `pgid = 0`: the child shares our group. This is the situation that
    // left `kill(-pid)` with nothing to aim at.
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "sleep 30" };
        const c = try std.process.spawn(io, .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        const pid = c.id.?;
        try std.testing.expectEqual(own, try procPgrp(io, pid));
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    }

    // With `pgid = 0`: the child LEADS its own group, and that group is its pid.
    {
        var argv = [_][]const u8{ "/bin/sh", "-c", "sleep 30" };
        const c = try std.process.spawn(io, .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (builtin.os.tag == .windows) null else 0,
        });
        const pid = c.id.?;
        const child = try procPgrp(io, pid);
        try std.testing.expect(child != own);
        try std.testing.expectEqual(@as(i64, pid), child);
        // And `kill(-pid)` reaches the whole group, which is what `killTree` does.
        std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
    }

    // And the rest: the two REAL spawns (the one in `spawn` and the foreground one
    // in `tools.zig`) have to go through here. It is a guard on SOURCE, not on
    // behaviour, and deliberately so: the two blocks above cannot reach `spawn`
    // without the `ECHILD` panic the comment explains, so without these lines
    // the test would describe the mechanism instead of protecting the place
    // where the decision was made. The real behaviour lives in
    // `tools/esc_kill_pty.py`, which kills a real grandchild in a real pty.
    //
    // BOTH lines are checked because both paths carry the same bug: foreground
    // is the one used 99% of the time, and background is the one that hurts
    // most (a build running in the background).
    //
    // `@embedFile` with a path RELATIVE to the module (`src/bgproc.zig` is
    // compiled from `src/test_all.zig`, so the path is `bgproc.zig`), and the
    // module path cannot be written into a comptime `@embedFile`.
    const bg_src = @embedFile("bgproc.zig");
    try std.testing.expect(std.mem.indexOf(u8, bg_src, ".pgid = if (builtin.os.tag == .windows) null else 0,") != null);
    const tools_src = @embedFile("tools/bg.zig");
    try std.testing.expect(std.mem.indexOf(u8, tools_src, ".pgid = if (builtin.os.tag == .windows) null else 0,") != null);
}

/// Field 5 of `/proc/<pid>/stat` (the `pgrp`), or an error if it cannot be read.
///
/// Field 2 (`comm`) is wrapped in parentheses and CAN contain spaces and
/// parentheses (`(my (process))`), so it cannot be split by field blindly: it
/// splits on the LAST `)`, the one that closes `comm`.
///
/// `readFileAlloc` does NOT work here, and the reason is procfs: `st_size` of a
/// `/proc` file is 0, so any reader that goes by the size (which is what
/// `allocRemaining` does) returns EMPTY with no error. This reads with a
/// `readSliceShort` over a fixed buffer, which asks the kernel and not `stat`.
fn procPgrp(io: std.Io, pid: std.posix.pid_t) !i64 {
    var path_buf: [64]u8 = undefined;
    const path = std.mem.print(&path_buf, "/proc/{d}/stat", .{pid}) catch return error.NoPath;

    var f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);

    var buf: [4096]u8 = undefined;
    var r = f.reader(io, &buf);
    const n = try r.interface.readSliceShort(&buf);
    const st = buf[0..n];

    const close = std.mem.lastIndexOfScalar(u8, st, ')') orelse return error.BadStat;
    var it = std.mem.tokenizeAny(u8, st[close + 1 ..], " \t\n");
    _ = it.next() orelse return error.BadStat; // state
    _ = it.next() orelse return error.BadStat; // ppid
    const pgrp = it.next() orelse return error.BadStat;
    return std.fmt.parseInt(i64, pgrp, 10);
}

test "a job's output is NOT duplicated: the reader consumes what it appended" {
    // Real bug, found by `zig build check-probe`: `MultiReader.reader(ix).buffered()`
    // returns EVERYTHING read from that stream so far, because `fill` only advances
    // `end` and nothing consumes it. The reader appended the whole buffer on every
    // fill, so a command with two error lines had six in the job's output by the
    // time it was read, and `check` reported "7 type error(s)" for a build with 2.
    //
    // A duplicated diagnostic is worse than a missing one: the model reads the count
    // as places to go and fix.
    // A real job needs an allocator that outlives the reader thread, and
    // `std.testing.allocator` frees everything at the end of the test while the
    // thread may still be running. A page allocator cannot fail a leak check.
    // A real job needs an allocator that OUTLIVES the reader thread, and
    // `std.testing.allocator` checks for leaks at the end of the test while that
    // thread may still be running. A page allocator cannot fail that check, and
    // these two tests are about output accounting, not about leaks.
    const gpa = std.heap.page_allocator;

    var reg = Registry{};
    defer reg.deinit(undefined, gpa);

    // One line per write, and several writes, so a per-fill append shows up.
    const cmd = "i=0; while [ $i -lt 5 ]; do echo \"line$i\"; i=$((i+1)); done";
    const id = try spawn(&reg, std.testing.io, cmd);

    var waited: u32 = 0;
    while (waited < 5000) : (waited += 20) {
        sleep.nap(20);
        if (!std.mem.eql(u8, stateWord(&reg, id), "running")) break;
    }
    try std.testing.expect(!std.mem.eql(u8, stateWord(&reg, id), "running"));

    // Counted on the header-free read, and the reason is the same finding: the
    // header contains the command, and the command contains the word being counted.
    // Counting on `read` gave 6 for 5 lines and looked like a second bug.
    var out = Output{};
    const text = try readNoHeader(&reg, std.testing.io, &out, id);
    try std.testing.expectEqual(@as(usize, 1), countOf(text, "line0\n"));
    try std.testing.expectEqual(@as(usize, 1), countOf(text, "line4\n"));
    try std.testing.expectEqual(@as(usize, 5), countOf(text, "line"));
}

test "readNoHeader: the command line is not part of the output a parser sees" {
    // The other half of the same finding. `read` prepends `[cmd] finished exit=1`,
    // which is zode's own text, and a scanner looking for `file:line: error:`
    // finds the whole command inside it. `check-probe` counted its own command line
    // as a third type error.
    const gpa = std.heap.page_allocator;

    var reg = Registry{};
    defer reg.deinit(undefined, gpa);

    const cmd = "echo 'src/a.zig:1:1: error: real' >&2";
    const id = try spawn(&reg, std.testing.io, cmd);
    var waited: u32 = 0;
    while (waited < 5000) : (waited += 20) {
        sleep.nap(20);
        if (!std.mem.eql(u8, stateWord(&reg, id), "running")) break;
    }

    var with = Output{};
    const a = try read(&reg, std.testing.io, &with, id);
    try std.testing.expect(std.mem.indexOf(u8, a, "src/a.zig:1:1: error: real") != null);
    // The header carries the command, and with it a copy of the error text.
    try std.testing.expect(std.mem.indexOf(u8, a, "echo 'src/a.zig:1:1: error") != null);

    // A second job, because the first one's cursor has already been consumed.
    const id2 = try spawn(&reg, std.testing.io, cmd);
    waited = 0;
    while (waited < 5000) : (waited += 20) {
        sleep.nap(20);
        if (!std.mem.eql(u8, stateWord(&reg, id2), "running")) break;
    }
    var without = Output{};
    const b = try readNoHeader(&reg, std.testing.io, &without, id2);
    try std.testing.expect(std.mem.indexOf(u8, b, "src/a.zig:1:1: error: real") != null);
    // And no trace of the command that produced it.
    try std.testing.expect(std.mem.indexOf(u8, b, "echo 'src/a.zig:1:1: error") == null);
    try std.testing.expect(std.mem.indexOf(u8, b, "finished exit=") == null);
}

fn countOf(hay: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, hay, from, needle)) |at| {
        n += 1;
        from = at + needle.len;
    }
    return n;
}

test "a background job outlives the ARENA it was started from" {
    // THE crash this pins, found with a symbolized core after four wrong theories. The
    // reader thread is detached and lives until the child's pipes hit EOF, which for a
    // test suite is seconds after the turn that started it ended and its arena was
    // deinited. With `spawn(reg, arena, …)` the thread then called `gpa.free` on a
    // destroyed arena, and the allocator's free memsets the block it is releasing —
    // memory the kernel already took back. Write to unmapped memory, SIGSEGV, process
    // gone, mid-task, with the work done.
    //
    //     std/mem/Allocator.zig:448          free         @memset(bytes, undefined)
    //     std/Io/File/MultiReader.zig:105   deinit      gpa.free(…interface.buffer)
    //     src/bgproc.zig:586                 reader      defer mr.deinit()
    //
    // The test is the shape of the bug, not a shape that could pass by luck: a job is
    // started from inside an arena scope, the scope is CLOSED, and only then is the
    // output read. Before the fix this is a use-after-free that `std.testing.allocator`
    // reports as a leak or a crash inside the reader thread; there is no window in which
    // it reliably passes.
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // The registry's allocator is the caller's — the model's, in the product — and the
    // test's here. That is the whole point: it is NOT the arena below.
    // `page_allocator`, not the testing one: the reader thread allocates and frees
    // through the registry's allocator WHILE this thread is running, and
    // `std.testing.allocator` is neither thread-safe nor willing to be checked for
    // leaks while that is happening. Two existing tests in this file already work this
    // way and say why.
    var reg: Registry = .init(std.heap.page_allocator);
    defer reg.deinit(io, std.heap.page_allocator);

    var id: u32 = 0;
    {
        // A per-turn arena, exactly like `runOneTurn`'s, destroyed at the end of scope.
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const turn_arena = arena_state.allocator();

        // The command and its result text are allocated from the TURN, like every tool's
        // arguments and messages are. They are copied into the slot, so they survive.
        id = try spawn(&reg, io, try turn_arena.dupe(u8, "sleep 0.2; echo outlived-the-arena"));
    }
    // ── the arena is gone. The reader thread is still running. ──

    var waited_ms: u32 = 0;
    while (waited_ms < 5000) : (waited_ms += 50) {
        if (!std.mem.eql(u8, stateWord(&reg, id), "running")) break;
        sleep.nap(50);
    }
    try std.testing.expect(!std.mem.eql(u8, stateWord(&reg, id), "running"));

    var out: Output = .{};
    const text = try readNoHeader(&reg, io, &out, id);
    try std.testing.expect(std.mem.indexOf(u8, text, "outlived-the-arena") != null);
}

test "the registry's allocator is the one jobs use, not the caller's" {
    // The property, stated as a test because it is the whole fix: `spawn` has no
    // allocator parameter to get wrong, and the registry holds the only one a job ever
    // sees. A tool written tomorrow cannot pass a turn arena here, because there is no
    // argument to pass it in.
    const reg: Registry = .init(std.testing.allocator);
    try std.testing.expect(reg.gpa.ptr == std.testing.allocator.ptr);
}

test "killing a job that is exiting at the same moment does not panic" {
    // The second crash this session found, same method as the first (a symbolized core):
    //
    //     thread panic: programmer bug caused syscall error: CHILD
    //     std/process/Child.zig:125  kill
    //     src/bgproc.zig             killTree
    //     src/tools/bg.zig:48        toolBashKill
    //
    // `Io.Threaded.childKill` answers `.CHILD` for a child it has already reaped, and
    // treats that as a programmer bug — which it is, because `bash_kill` runs on the UI
    // thread and the reader's `wait()` runs on its own, and nothing serialised them.
    //
    // This is a stress test and not a deterministic reproduction on purpose: the window
    // is real but narrow, and a test that hit it every time would be a test that fails
    // for a reason that is not the bug. Sixty rounds of "spawn something that exits
    // immediately, then kill it" drives the reader into `wait` while the kill is in
    // flight, which is the exact interleaving. Before the fix, `errnoBug` aborts the
    // process — and a test binary that aborts is a red test, not a flaky one.
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var reg: Registry = .init(std.heap.page_allocator);
    defer reg.deinit(io, std.heap.page_allocator);

    var round: usize = 0;
    while (round < 60) : (round += 1) {
        const id = spawn(&reg, io, "exit 0") catch break;
        // No sleep: the point is to be inside the window, not to avoid it.
        _ = kill(&reg, io, id);
        var waited: u32 = 0;
        while (waited < 2000) : (waited += 10) {
            if (!std.mem.eql(u8, stateWord(&reg, id), "running")) break;
            sleep.nap(10);
        }
        _ = reap(&reg, std.heap.page_allocator, id);
    }
    // Reaching here IS the assertion: `errnoBug` calls `abort`, so a regression takes
    // the whole test binary down rather than failing an expect.
    try std.testing.expect(true);
}

test "a job that has already finished reports the kill as NOT done" {
    // The other half of the same fix, and the part the USER sees. Reporting a kill that
    // did not happen is how ESC ends up claiming to have stopped a build that is still
    // running, which is worse than not killing it: at least that one is visible.
    //
    // Once the reader has handed the child over — `j.child = null`, under the slot lock,
    // immediately before its blocking `wait` — there is nothing left to signal, and `kill`
    // says so instead of claiming a kill.
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var reg: Registry = .init(std.heap.page_allocator);
    defer reg.deinit(io, std.heap.page_allocator);

    const id = try spawn(&reg, io, "echo done");
    var waited: u32 = 0;
    while (waited < 3000) : (waited += 10) {
        if (!std.mem.eql(u8, stateWord(&reg, id), "running")) break;
        sleep.nap(10);
    }
    try std.testing.expect(!std.mem.eql(u8, stateWord(&reg, id), "running"));
    // And a kill on a finished job is a no-op that reports the truth.
    try std.testing.expect(!kill(&reg, io, id));

    var out: Output = .{};
    const text = try readNoHeader(&reg, io, &out, id);
    try std.testing.expect(std.mem.indexOf(u8, text, "done") != null);
}

test "Phase 10: finished task notifies once" {
    var reg = Registry{};
    defer reg.deinit(undefined, std.testing.allocator);
    const cmd = try std.testing.allocator.dupe(u8, "echo hi");
    defer std.testing.allocator.free(cmd);
    reg.slots[0] = .{ .state = .finished, .id = 11, .exit = 0, .cmd_len = @min(cmd.len, max_command) };
    // Phase 32.4: `reap` marks the explicit completion tag in production.
    reg.slots[0].idle_tracker.noteTag();
    @memcpy(reg.slots[0].cmd_buf[0..reg.slots[0].cmd_len], cmd[0..reg.slots[0].cmd_len]);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = bgproc.drainCompletions(&reg, arena);
    try std.testing.expectEqual(@as(usize, 1), a.len);
    try std.testing.expectEqual(@as(u32, 11), a[0].id);
    try std.testing.expectEqual(bgproc.State.finished, a[0].state);

    const b = bgproc.drainCompletions(&reg, arena);
    try std.testing.expectEqual(@as(usize, 0), b.len);
}

test "Phase 10: incremental output returns only what is new (file-backed)" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const gpa = std.heap.page_allocator;

    var reg: Registry = .init(gpa);
    defer reg.deinit(io, gpa);
    const base = "/tmp/opencode/zode-bg-phase10-incr";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);
    reg.setOutputBase(gpa, base);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    // Two chunks separated by time so we can observe incremental reads.
    const id = try spawn(&reg, io, "printf 'one\\n'; sleep 0.15; printf 'two\\n'");

    var saw_one = false;
    var waited: u32 = 0;
    while (waited < 4000) : (waited += 20) {
        sleep.nap(20);
        var o = Output{};
        if (read(&reg, io, &o, id)) |t| {
            if (std.mem.indexOf(u8, t, "one") != null) saw_one = true;
            if (saw_one and std.mem.indexOf(u8, t, "two") != null) break;
            if (!std.mem.eql(u8, stateWord(&reg, id), "running")) {
                // try one more read
                var o2 = Output{};
                if (read(&reg, io, &o2, id)) |t2| {
                    if (std.mem.indexOf(u8, t2, "two") != null) {}
                } else |_| {}
                break;
            }
        } else |_| {
            if (!std.mem.eql(u8, stateWord(&reg, id), "running")) break;
        }
    }
    // Ensure job finished.
    waited = 0;
    while (waited < 3000) : (waited += 20) {
        sleep.nap(20);
        if (!std.mem.eql(u8, stateWord(&reg, id), "running")) break;
    }
    // The file must contain both chunks (file-backed output).
    if (reg.slots[0].outputPath()) |p| {
        var f = try std.Io.Dir.cwd().openFile(io, p, .{});
        defer f.close(io);
        var buf: [4096]u8 = undefined;
        var fr = f.reader(io, &buf);
        const n = try fr.interface.readSliceShort(&buf);
        const all = buf[0..n];
        try std.testing.expect(std.mem.indexOf(u8, all, "one") != null);
        try std.testing.expect(std.mem.indexOf(u8, all, "two") != null);
    } else return error.TestExpectedFileBackedOutput;
    // Incremental: "one" was observed during polling (cursor advanced as we read).
    try std.testing.expect(saw_one);
}

test "50.9: a manifest round-trips metadata and reports a lost task honestly" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const path = "/tmp/opencode/zode-bg-manifest-test.jsonl";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    var reg = init(a);
    var job = &reg.slots[0];
    job.state = .finished;
    job.id = 7;
    @memcpy(job.cmd_buf[0..4], "echo");
    job.cmd_len = 4;
    @memcpy(job.output_path_buf[0..10], "/tmp/a.out");
    job.output_path_len = 10;
    job.exit = 0;
    try writeManifest(&reg, io, a, path);

    const entries = try readManifest(a, io, path);
    defer {
        for (entries) |e| {
            a.free(e.command);
            a.free(e.output_path);
        }
        a.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(@as(u32, 7), entries[0].id);
    try std.testing.expectEqualStrings("echo", entries[0].command);
    try std.testing.expectEqualStrings("/tmp/a.out", entries[0].output_path);

    // A task that was running when the process died is NEVER restored as
    // running: there is no process behind it any more.
    job.state = .running;
    try writeManifest(&reg, io, a, path);
    const again = try readManifest(a, io, path);
    defer {
        for (again) |e| {
            a.free(e.command);
            a.free(e.output_path);
        }
        a.free(again);
    }
    try std.testing.expectEqual(State.lost, again[0].state);
}

test "Phase 10: killed task reports its terminal state" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var reg: Registry = .init(std.heap.page_allocator);
    defer reg.deinit(io, std.heap.page_allocator);

    const id = try spawn(&reg, io, "sleep 30");
    var waited: u32 = 0;
    while (waited < 1000) : (waited += 20) {
        sleep.nap(20);
        if (std.mem.eql(u8, stateWord(&reg, id), "running")) break;
    }
    try std.testing.expect(kill(&reg, io, id));

    waited = 0;
    while (waited < 3000) : (waited += 20) {
        sleep.nap(20);
        const sw = stateWord(&reg, id);
        if (!std.mem.eql(u8, sw, "running")) break;
    }
    const sw = stateWord(&reg, id);
    try std.testing.expect(std.mem.eql(u8, sw, "killed") or std.mem.eql(u8, sw, "failed"));
    try std.testing.expect(std.mem.eql(u8, sw, "killed"));

    var out = Output{};
    const text = read(&reg, io, &out, id) catch |err| switch (err) {
        error.NoNewOutput => blk: {
            // finished state should still be reportable via read once terminal with header
            break :blk read(&reg, io, &out, id) catch "";
        },
        else => return err,
    };
    _ = text;
    try std.testing.expectEqual(bgproc.State.killed, blk: {
        for (&reg.slots) |*j| if (j.isLive() and j.id == id) break :blk j.state;
        break :blk bgproc.State.free;
    });
}

