/// Scoped "always allow" suggestions: the rule text a permission dialog shows.
///
/// Extracted from `agent.zig`. Pure: it only reads a tool call's arguments and
/// the dangerous-interpreter table, so the same suggestion is produced for the
/// dialog and for what gets persisted.
const std = @import("std");
const tools_mod = @import("../tools/dispatch.zig");
const permrules = @import("../lib/permrules.zig");

/// The rule the "always allow" answer would remember, as TEXT.
///
/// It is what the dialog shows and what the answer learns:
///
/// - a `bash` command becomes `Bash(git *) allow` — the FIRST WORD, and not
///   the whole command: "always allow `git status`" would mean the next
///   `git commit` asks again, and "always allow `git`" is the answer the
///   user actually means when they approve a `git` command;
/// - a tool that writes a file becomes `Write(src/main.zig) allow` — the file
///   itself, because a directory is a bigger promise than the user made;
/// - anything else becomes `<tool>(*) allow`.
///
/// It is a SUGGESTION and not a decision: the user reads it in the dialog
/// before answering, and the answer is what is remembered.
pub fn permSuggestion(call_name: []const u8, args_json: []const u8, arena: std.mem.Allocator) ?[]const u8 {
    if (std.mem.eql(u8, call_name, "bash")) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch return null;
        if (parsed != .object) return null;
        const cmd = parsed.object.get("command") orelse return null;
        if (cmd != .string) return null;
        return bashPermSuggestion(cmd.string, arena);
    }
    // An MCP call remembers the QUALIFIED name of the tool: `Mcp(github.create_issue)`.
    //
    // Not `Mcp(*)`: that would be every server the user ever configures, and
    // the answer the user gives is about ONE tool whose name they just read.
    if (std.mem.eql(u8, call_name, "mcp")) {
        // The subject IS the qualified name, and it is empty when the call is
        // not a call or its arguments do not parse: then there is nothing to
        // suggest, and the dialog falls back to the generic one.
        const q = tools_mod.callSubjects(call_name, args_json, arena);
        if (q.len != 1 or q[0].len == 0) return null;
        return std.fmt.allocPrint(arena, "Mcp({s}) allow", .{q[0]}) catch null;
    }
    // A batch is a composite of steps; a broad `batch(*)` rule is ambiguous and
    // can auto-allow future batches with different contents. Do not suggest a
    // broad rule — let the legacy path handle constituent approvals (or the
    // user allow once). A batch that touches exactly one path can still be
    // scoped safely.
    if (std.mem.eql(u8, call_name, "batch")) {
        const paths = tools_mod.callTouchedPaths(call_name, args_json, arena);
        if (paths.len == 1 and paths[0].len > 0) {
            return std.fmt.allocPrint(arena, "batch({s}) allow", .{paths[0]}) catch null;
        }
        return null;
    }
    const paths = tools_mod.callTouchedPaths(call_name, args_json, arena);
    if (paths.len == 1 and paths[0].len > 0) {
        return std.fmt.allocPrint(arena, "{s}({s}) allow", .{ call_name, paths[0] }) catch null;
    }
    // No single clear subject: do not persist an overly broad `tool(*)` allow
    // rule. The dialog can still offer allow-once; "always allow" falls back to
    // legacy behavior when no safe scoped rule can be suggested.
    return null;
}

fn bashPermSuggestion(command: []const u8, arena: std.mem.Allocator) ?[]const u8 {
    const words = commandWords(command, arena);
    if (words.len == 0) return null;
    const first = words[0];
    // Dangerous interpreters can execute arbitrary code (`python -c`, `sh -c`,
    // `node -e`, piped shells). Never suggest a broad `Bash(interpreter *)`
    // rule for them; scope to the invocation shape when safe, otherwise omit.
    if (isDangerousInterpreter(first)) {
        return scopedInterpreterSuggestion(words, arena);
    }
    return std.fmt.allocPrint(arena, "Bash({s} *) allow", .{first}) catch null;
}

fn isDangerousInterpreter(word: []const u8) bool {
    for (permrules.dangerous_patterns) |dp| {
        if (std.ascii.eqlIgnoreCase(word, dp)) return true;
    }
    return false;
}

fn scopedInterpreterSuggestion(words: []const []const u8, arena: std.mem.Allocator) ?[]const u8 {
    if (words.len == 0) return null;
    const first = words[0];
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (isInlineCodeFlag(w)) return null; // `python -c`, `node -e`, `sh -c` => no safe broad rule
        if (std.mem.eql(u8, w, "-m") and i + 1 < words.len) {
            return std.fmt.allocPrint(arena, "Bash({s} -m {s} *) allow", .{ first, words[i + 1] }) catch null;
        }
        if (w.len > 0 and w[0] == '-') continue;
        break;
    }
    if (i >= words.len) return null;
    // Script/path target: scope to interpreter + target.
    return std.fmt.allocPrint(arena, "Bash({s} {s} *) allow", .{ first, words[i] }) catch null;
}

fn isInlineCodeFlag(w: []const u8) bool {
    return std.mem.eql(u8, w, "-c") or std.mem.eql(u8, w, "-e") or
        std.mem.eql(u8, w, "--eval") or std.mem.eql(u8, w, "--execute") or
        std.mem.eql(u8, w, "-command") or std.mem.eql(u8, w, "/c") or std.mem.eql(u8, w, "/C");
}

fn commandWords(command: []const u8, arena: std.mem.Allocator) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < command.len) {
        while (i < command.len and (command[i] == ' ' or command[i] == '\t')) i += 1;
        if (i >= command.len) break;
        const start = i;
        var quote: u8 = 0;
        while (i < command.len) : (i += 1) {
            const c = command[i];
            if (quote != 0) {
                if (c == quote) quote = 0;
                continue;
            }
            if (c == '"' or c == '\'') {
                quote = c;
                continue;
            }
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == ' ' or c == '\t') break;
        }
        var word = command[start..i];
        if (word.len >= 2 and (word[0] == '"' or word[0] == '\'') and word[word.len - 1] == word[0]) {
            word = word[1 .. word.len - 1];
        }
        if (word.len > 0) out.append(arena, word) catch return out.items;
    }
    return out.items;
}

/// The first word of a command, without the quotes.
fn firstWord(command: []const u8) []const u8 {
    var i: usize = 0;
    while (i < command.len and (command[i] == ' ' or command[i] == '\t')) i += 1;
    const start = i;
    while (i < command.len and command[i] != ' ' and command[i] != '\t') i += 1;
    return command[start..i];
}

test "the 'always allow' suggestion names the rule it would remember" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // A command becomes its FIRST WORD: "always allow `git status`" would
    // mean the next `git commit` asks again.
    const bash = permSuggestion("bash", "{\"command\":\"git status --short\"}", a).?;
    try std.testing.expectEqualStrings("Bash(git *) allow", bash);

    // A file becomes the file: a directory is a bigger promise than the user
    // made.
    const write = permSuggestion("write", "{\"path\":\"src/main.zig\"}", a).?;
    try std.testing.expectEqualStrings("write(src/main.zig) allow", write);

    // A tool with nothing to narrow safely gets no broad `tool(*)` rule
    // suggestion (avoids persisting an overly broad grant). The dialog can
    // still allow once, and "always allow" uses legacy fallback behavior.
    try std.testing.expect(permSuggestion("task", "{\"prompt\":\"look around\"}", a) == null);

    // An MCP call names the QUALIFIED tool: `Mcp(github.create_issue)`.
    //
    // Not `Mcp(*)`: that would be every server the user ever configures, and
    // the answer the user gives is about ONE tool whose name they just read.
    const mcp = permSuggestion(
        "mcp",
        "{\"operation\":\"call\",\"server\":\"github\",\"tool\":\"create_issue\"}",
        a,
    ).?;
    try std.testing.expectEqualStrings("Mcp(github.create_issue) allow", mcp);

    // And the rule it names is one the parser understands, with the tool
    // name in the spelling the matcher uses (case-insensitively).
    const rule = permrules.parseRule(mcp, .local, a).?;
    try std.testing.expectEqualStrings("Mcp", rule.tool);
    try std.testing.expectEqualStrings("github.create_issue", rule.pattern);
    try std.testing.expect(permrules.matches(rule, "mcp", "github.create_issue"));
    // And it does NOT cover another tool of the same server.
    try std.testing.expect(!permrules.matches(rule, "mcp", "github.list_issues"));
}

test "the suggestion is a rule the parser understands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const text = permSuggestion("bash", "{\"command\":\"npm test\"}", a).?;
    const rule = permrules.parseRule(text, .local, a).?;
    try std.testing.expectEqualStrings("Bash", rule.tool);
    try std.testing.expectEqualStrings("npm *", rule.pattern);
    try std.testing.expectEqual(permrules.Action.allow, rule.action);
}

test "an always-allow suggestion scopes to the tool and pattern, not a flat name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // "always allow write(src/main.zig)" must not become "always allow write"
    // (which would cover every file the tool ever touches).
    const text = permSuggestion("write", "{\"path\":\"src/main.zig\"}", a).?;
    try std.testing.expectEqualStrings("write(src/main.zig) allow", text);
    const rule = permrules.parseRule(text, .local, a).?;
    try std.testing.expectEqualStrings("write", rule.tool);
    try std.testing.expectEqualStrings("src/main.zig", rule.pattern);
    try std.testing.expectEqual(permrules.Action.allow, rule.action);
    try std.testing.expect(permrules.matches(rule, "write", "src/main.zig"));
    // The same tool on a different path is NOT covered.
    try std.testing.expect(!permrules.matches(rule, "write", "src/other.zig"));
    // A different tool is NOT covered either.
    try std.testing.expect(!permrules.matches(rule, "edit", "src/main.zig"));
}
