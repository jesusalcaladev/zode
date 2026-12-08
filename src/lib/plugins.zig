//! Plugins and the bundled marketplace (Phase 13.1). Pure layer: manifest
//! parsing/validation, catalog search and prompt rendering. Discovery and file
//! IO live in the `plugin` tool; the rules here are testable without a disk.
//!
//! A plugin is an on-disk JSON manifest under `.zode/plugins/<name>/plugin.json`
//! (project) or `~/.config/zode/plugins/<name>/plugin.json` (user). It is
//! DECLARATIVE: it contributes an instruction block to the system prompt and
//! declares a tool allowlist hint. It never executes code — that keeps the
//! marketplace safe to install and cheap to load. Project shadows user by name.

const std = @import("std");
const textcase = @import("textcase.zig");
const fuzzy = @import("fuzzy.zig");

pub const Manifest = struct {
    name: []const u8 = "",
    description: []const u8 = "",
    version: []const u8 = "1.0.0",
    /// Text appended to the system prompt when the plugin is enabled.
    instructions: []const u8 = "",
    /// Tool names the plugin says it needs (a hint for routing, not a grant).
    tools: []const []const u8 = &.{},
    /// Search keywords, from the manifest.
    tags: []const []const u8 = &.{},
    enabled: bool = true,

    /// Frees what `parse` owns. A manifest built from static literals (the
    /// catalog) must not be deinit'd: freeing a literal is invalid. The
    /// default fields are zero-length slices, and freeing those is a no-op.
    pub fn deinit(self: *Manifest, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
        gpa.free(self.version);
        gpa.free(self.instructions);
        for (self.tools) |t| gpa.free(t);
        gpa.free(self.tools);
        for (self.tags) |t| gpa.free(t);
        gpa.free(self.tags);
        self.* = .{};
    }
};

pub const CatalogEntry = struct {
    name: []const u8,
    description: []const u8,
    version: []const u8,
    instructions: []const u8,
    tools: []const []const u8 = &.{},
    /// Search keywords. They are what makes `/plugin search security` find a
    /// plugin whose description happens to say "review".
    tags: []const []const u8 = &.{},
};

/// The bundled marketplace. Small, real, declarative instruction bundles —
/// installing one copies its manifest into the project, no network required.
pub const catalog = [_]CatalogEntry{
    .{
        .name = "zig-idioms",
        .description = "Zig 0.17 idioms: explicit allocators, error unions, no C deps",
        .version = "1.0.0",
        .instructions = "When writing Zig, use explicit allocators, prefer error unions over exceptions, and never add a C dependency. Keep modules pure and testable.",
        .tools = &.{"bash"},
        .tags = &.{ "zig", "language", "style", "idioms" },
    },
    .{
        .name = "review-checklist",
        .description = "Structured code review with severity lines and evidence",
        .version = "1.0.0",
        .instructions = "When reviewing code, report findings as SEVERITY: high|medium|low with a file:line and the concrete risk. Never invent a result you did not check.",
        .tools = &.{ "read", "grep", "bash" },
        .tags = &.{ "review", "security", "quality", "checklist" },
    },
    .{
        .name = "commit-hygiene",
        .description = "Conventional commits and small, test-backed changes",
        .version = "1.0.0",
        .instructions = "Write conventional commit messages (feat|fix|docs|test|refactor|chore). Keep each change small and back it with a passing test.",
        .tools = &.{ "bash", "read" },
        .tags = &.{ "git", "commit", "workflow", "conventions" },
    },
    .{
        .name = "test-first",
        .description = "Add a failing test before implementing a behavior",
        .version = "1.0.0",
        .instructions = "For every new behavior, write a test that fails first, then implement until it passes. Name tests for the behavior they pin.",
        .tools = &.{ "read", "bash" },
        .tags = &.{ "test", "tdd", "quality", "workflow" },
    },
};

pub const Match = struct { index: usize, score: u32 };

/// Ranks the bundled catalog for a query.
///
/// Tokens are ANDed: every one must match somewhere. Each token scores the
/// BEST tier it reaches and an entry's score is the sum (lower is better):
///   0 name starts with it      1 name contains it
///   2 tag is exactly it        3 tag contains it
///   4 description contains it  5 fuzzy match in the name
/// `out` must have room for `catalog.len`. The result is sorted best-first
/// (ties by name) and allocates nothing: it runs on every keystroke.
pub fn rank(query: []const u8, out: []Match) []Match {
    var tokens: [16][]const u8 = undefined;
    var nt: usize = 0;
    var it = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (it.next()) |tok| {
        if (nt >= tokens.len) break;
        tokens[nt] = tok;
        nt += 1;
    }
    var n: usize = 0;
    for (catalog, 0..) |e, i| {
        var total: u32 = 0;
        var ok = true;
        for (tokens[0..nt]) |tok| {
            const tier = tokenTier(e, tok) orelse {
                ok = false;
                break;
            };
            total += tier;
        }
        if (!ok) continue;
        out[n] = .{ .index = i, .score = total };
        n += 1;
    }
    std.mem.sort(Match, out[0..n], {}, matchLess);
    return out[0..n];
}

fn matchLess(_: void, a: Match, b: Match) bool {
    if (a.score != b.score) return a.score < b.score;
    return std.mem.lessThan(u8, catalog[a.index].name, catalog[b.index].name);
}

fn tokenTier(e: CatalogEntry, tok: []const u8) ?u32 {
    if (startsWithIgnoreCase(e.name, tok)) return 0;
    if (containsIgnoreCase(e.name, tok)) return 1;
    for (e.tags) |tag| {
        if (std.ascii.eqlIgnoreCase(tag, tok)) return 2;
    }
    for (e.tags) |tag| {
        if (containsIgnoreCase(tag, tok)) return 3;
    }
    if (containsIgnoreCase(e.description, tok)) return 4;
    var buf: [64]u32 = undefined;
    if (fuzzy.matchPositions(e.name, tok, &buf) != null) return 5;
    return null;
}

fn startsWithIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (hay.len < needle.len) return false;
    return std.ascii.eqlIgnoreCase(hay[0..needle.len], needle);
}

/// The catalog name closest to a typo, when one is within three edits.
/// `/plugin install zig-idiom` should say "did you mean zig-idioms?", not
/// just "unknown".
pub fn suggestName(name: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = 4; // accept at most 3 edits
    for (catalog) |e| {
        const d = editDistance(name, e.name, 3);
        if (d < best_d) {
            best_d = d;
            best = e.name;
        }
    }
    return best;
}

/// Levenshtein distance, bounded: returns `cap + 1` as soon as the answer
/// cannot be better than `cap`. Two rows on the stack, no allocation.
fn editDistance(a: []const u8, b: []const u8, cap: usize) usize {
    if (a.len + cap < b.len or b.len + cap < a.len) return cap + 1;
    var prev: [128]usize = undefined;
    var cur: [128]usize = undefined;
    const n = @min(b.len, 127);
    for (0..n + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        var row_min = cur[0];
        for (b[0..n], 0..) |cb, j| {
            const cost: usize = if (ca == cb) 0 else 1;
            cur[j + 1] = @min(@min(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost);
            row_min = @min(row_min, cur[j + 1]);
        }
        if (row_min > cap) return cap + 1;
        @memcpy(prev[0 .. n + 1], cur[0 .. n + 1]);
    }
    return prev[n];
}

pub fn findInCatalog(name: []const u8) ?CatalogEntry {
    for (catalog) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

/// Case-insensitive substring search over name + description. Returns indices
/// into `catalog`. An empty query matches everything (the catalog is tiny).
pub fn search(gpa: std.mem.Allocator, query: []const u8) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(gpa);
    var needle_buf: [128]u8 = undefined;
    if (query.len > needle_buf.len) return try out.toOwnedSlice(gpa);
    for (query, 0..) |c, i| needle_buf[i] = std.ascii.toLower(c);
    const needle = needle_buf[0..query.len];
    for (catalog, 0..) |entry, i| {
        if (needle.len == 0 or containsIgnoreCase(entry.name, needle) or containsIgnoreCase(entry.description, needle)) {
            try out.append(gpa, i);
        }
    }
    return try out.toOwnedSlice(gpa);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return textcase.contains(haystack, needle);
}

/// A JSON array of strings, each duplicated into `gpa`. The caller owns the
/// array and every element.
fn parseStringArray(gpa: std.mem.Allocator, v: std.json.Value) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }
    for (v.array.items) |item| {
        if (item != .string) continue;
        try out.append(gpa, try gpa.dupe(u8, item.string));
    }
    return out.toOwnedSlice(gpa);
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    }
    return name[0] != '-' and name[name.len - 1] != '-';
}

/// Parse a plugin manifest from JSON. Unknown fields are ignored, so a newer
/// manifest still loads. Missing required fields are a named error.
///
/// The returned manifest OWNS its strings (duped into `gpa`; free with
/// `Manifest.deinit`). It used to point into `json`, which made every caller
/// that freed the manifest file keep a manifest full of dangling slices: the
/// `/plugin` commands read instructions and versions out of freed memory.
pub fn parse(gpa: std.mem.Allocator, json: []const u8) !Manifest {
    // The parsed Value tree is scratch: an arena frees it whole. Parsing it
    // leaky into `gpa` leaked the whole tree on every call.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), json, .{});
    if (parsed != .object) return error.NotAPlugin;
    const obj = parsed.object;
    // Every string is owned from the start, including the defaults, so
    // `deinit` is always valid on a manifest this function returned or
    // partially built.
    var m: Manifest = .{ .version = try gpa.dupe(u8, "1.0.0") };
    var ok = false;
    defer if (!ok) m.deinit(gpa);
    if (obj.get("name")) |v| {
        if (v != .string) return error.BadName;
        m.name = try gpa.dupe(u8, v.string);
    }
    if (obj.get("description")) |v| {
        if (v != .string) return error.BadDescription;
        m.description = try gpa.dupe(u8, v.string);
    }
    if (obj.get("version")) |v| {
        if (v == .string) {
            const copy = try gpa.dupe(u8, v.string);
            gpa.free(m.version);
            m.version = copy;
        }
    }
    if (obj.get("instructions")) |v| {
        if (v == .string) m.instructions = try gpa.dupe(u8, v.string);
    }
    if (obj.get("enabled")) |v| {
        if (v == .bool) m.enabled = v.bool;
    }
    if (obj.get("tools")) |v| {
        if (v == .array) m.tools = try parseStringArray(gpa, v);
    }
    if (obj.get("tags")) |v| {
        if (v == .array) m.tags = try parseStringArray(gpa, v);
    }
    try validate(m);
    ok = true;
    return m;
}

pub fn validate(m: Manifest) !void {
    if (!validName(m.name)) return error.BadName;
    if (m.description.len == 0) return error.BadDescription;
    if (m.instructions.len > 16 * 1024) return error.InstructionsTooLarge;
}

/// Render the enabled plugins' instruction block for the system prompt,
/// capped at `cap` bytes total. Returns an empty slice when none are enabled.
pub fn renderPromptSection(gpa: std.mem.Allocator, manifests: []const Manifest, cap: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var used: usize = 0;
    for (manifests) |m| {
        if (!m.enabled or m.instructions.len == 0) continue;
        const header = std.fmt.allocPrint(gpa, "\n## Plugin: {s}\n{s}\n", .{ m.name, m.instructions }) catch continue;
        defer gpa.free(header);
        if (used + header.len > cap) break;
        try out.appendSlice(gpa, header);
        used += header.len;
    }
    return try out.toOwnedSlice(gpa);
}

/// Serialize a catalog entry into a manifest file body.
pub fn catalogManifest(gpa: std.mem.Allocator, entry: CatalogEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\n");
    try out.print(gpa, "  \"name\": \"{s}\",\n  \"description\": \"{s}\",\n  \"version\": \"{s}\",\n  \"instructions\": \"{s}\",\n  \"enabled\": true\n", .{
        entry.name, entry.description, entry.version, entry.instructions,
    });
    try out.appendSlice(gpa, "\n}\n");
    return try out.toOwnedSlice(gpa);
}

test "plugins: catalog lookup and case-insensitive search" {
    try std.testing.expect(findInCatalog("zig-idioms") != null);
    try std.testing.expect(findInCatalog("nope") == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try search(a, "");
    try std.testing.expectEqual(catalog.len, all.len);
    const zig = try search(a, "ZIG");
    try std.testing.expectEqual(@as(usize, 1), zig.len);
    try std.testing.expectEqualStrings("zig-idioms", catalog[zig[0]].name);
}

test "plugins: parse and validate a manifest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parse(a,
        \\{"name":"demo","description":"A demo plugin","instructions":"Be brief.","tools":["read"],"extra":1}
    );
    try std.testing.expectEqualStrings("demo", m.name);
    try std.testing.expectEqual(@as(usize, 1), m.tools.len);
    try std.testing.expect(validName("a-good-name"));
    try std.testing.expect(!validName("Bad Name"));
    try std.testing.expectError(error.BadName, parse(a, "{\"name\":\"Bad Name\",\"description\":\"x\"}"));
    try std.testing.expectError(error.BadDescription, parse(a, "{\"name\":\"ok\"}"));
}

test "plugins: prompt section respects enabled and cap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifests = [_]Manifest{
        .{ .name = "one", .description = "d", .instructions = "FIRST" },
        .{ .name = "two", .description = "d", .instructions = "SECOND", .enabled = false },
    };
    const section = try renderPromptSection(a, &manifests, 4096);
    try std.testing.expect(std.mem.indexOf(u8, section, "FIRST") != null);
    try std.testing.expect(std.mem.indexOf(u8, section, "SECOND") == null);
    const tiny = try renderPromptSection(a, &manifests, 4);
    try std.testing.expectEqual(@as(usize, 0), tiny.len);
}

test "plugins: a parsed manifest owns its strings" {
    const buf = try std.testing.allocator.dupe(u8,
        \\{"name":"demo","description":"A demo plugin","version":"2.0","instructions":"Be brief.","tools":["read"]}
    );
    var m = try parse(std.testing.allocator, buf);
    defer m.deinit(std.testing.allocator);
    // The manifest source is gone; every retained string must still be valid.
    std.testing.allocator.free(buf);
    try std.testing.expectEqualStrings("demo", m.name);
    try std.testing.expectEqualStrings("Be brief.", m.instructions);
    try std.testing.expectEqualStrings("2.0", m.version);
    try std.testing.expectEqualStrings("read", m.tools[0]);
}

test "plugins: the workspace packages match the bundled catalog" {
    // The repo is a workspace: `plugins/<name>/plugin.json` is the package,
    // and the catalog in this file is what ships in the binary. They must not
    // drift: adding a package without its catalog entry (or the reverse) is a
    // plugin that exists in one place only.
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var dir = std.Io.Dir.cwd().openDir(io, "plugins", .{ .iterate = true }) catch
        return error.TestUnexpectedResult;
    defer dir.close(io);
    var it = dir.iterate();
    var seen: [catalog.len]bool = @splat(false);
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const path = try std.fmt.allocPrint(a, "plugins/{s}/plugin.json", .{entry.name});
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024)) catch |err| switch (err) {
            // schema/ and friends are not plugin packages.
            error.FileNotFound => continue,
            else => return err,
        };
        const m = try parse(a, data);
        const cat = findInCatalog(m.name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(entry.name, m.name);
        try std.testing.expectEqualStrings(cat.description, m.description);
        try std.testing.expectEqualStrings(cat.version, m.version);
        try std.testing.expectEqualStrings(cat.instructions, m.instructions);
        try std.testing.expectEqual(cat.tools.len, m.tools.len);
        for (cat.tools, m.tools) |x, y| try std.testing.expectEqualStrings(x, y);
        try std.testing.expectEqual(cat.tags.len, m.tags.len);
        for (cat.tags, m.tags) |x, y| try std.testing.expectEqualStrings(x, y);
        for (catalog, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, m.name)) seen[i] = true;
        }
    }
    // And the other direction: every catalog entry has its package folder.
    for (seen) |s| try std.testing.expect(s);
}

test "plugins: keyword ranking is ANDed and ordered by tier" {
    var out: [catalog.len]Match = undefined;
    try std.testing.expectEqual(catalog.len, rank("", &out).len);
    // Name first, then tag, then description, then fuzzy.
    try std.testing.expectEqualStrings("commit-hygiene", catalog[rank("commit", &out)[0].index].name);
    try std.testing.expectEqualStrings("review-checklist", catalog[rank("security", &out)[0].index].name);
    // Two entries carry "quality": the tie breaks by name.
    try std.testing.expectEqualStrings("review-checklist", catalog[rank("quality", &out)[0].index].name);
    // AND: both words must land on the SAME entry.
    const both = rank("review severity", &out);
    try std.testing.expectEqual(@as(usize, 1), both.len);
    try std.testing.expectEqualStrings("review-checklist", catalog[both[0].index].name);
    // A subsequence typo still reaches the name.
    try std.testing.expectEqualStrings("zig-idioms", catalog[rank("zgd", &out)[0].index].name);
    try std.testing.expectEqual(@as(usize, 0), rank("nonsense-zzz", &out).len);
}

test "plugins: suggestName answers a typo and stays quiet on noise" {
    try std.testing.expectEqualStrings("zig-idioms", suggestName("zig-idiom").?);
    try std.testing.expectEqualStrings("review-checklist", suggestName("review-checklst").?);
    try std.testing.expect(suggestName("completely different") == null);
}
