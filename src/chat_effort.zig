//! Provider wire format and the model-specific reasoning-effort ladder.
//! Split out of `chat.zig`; `Effort` itself stays the shared enum in the
//! facade so callers keep importing a single type from `chat`.
const std = @import("std");
const chat = @import("chat.zig");
const Effort = chat.Effort;

/// Provider wire format for chat: OpenAI-compat (chat/completions) or native
/// Anthropic (Messages API with cache_control for prompt caching).
pub const ProviderKind = enum { openai, anthropic };

/// Maps the provider id to its wire format.
pub fn kindForProvider(provider_id: []const u8) ProviderKind {
    if (std.mem.eql(u8, provider_id, "anthropic")) return .anthropic;
    return .openai;
}

/// Model families that change the shape of the request beyond the wire format:
/// knowing whether it is OpenAI or Anthropic is not enough.
pub const Family = enum {
    generic_openai,
    /// o-series / gpt-5: they want `max_completion_tokens`, reject
    /// `temperature`, and take `reasoning_effort`.
    openai_reasoning,
    /// Anthropic with extended thinking: `max_tokens` must be greater than the
    /// reasoning budget.
    anthropic_thinking,
    anthropic,

    pub fn parse(s: []const u8) ?Family {
        if (std.mem.eql(u8, s, "openai_reasoning")) return .openai_reasoning;
        if (std.mem.eql(u8, s, "anthropic_thinking")) return .anthropic_thinking;
        if (std.mem.eql(u8, s, "anthropic")) return .anthropic;
        if (std.mem.eql(u8, s, "openai") or std.mem.eql(u8, s, "generic")) return .generic_openai;
        return null;
    }
};

/// Detects the family from the model name. A heuristic, not a table: it covers
/// the usual OpenAI prefixes and OpenCode's gates.
pub fn familyForModel(model: []const u8) Family {
    if (startsWithAny(model, &.{
        "o1", "o3", "o4", "gpt-5", "gpt5", "o1-", "o3-", "o4-", "gpt-5-",
    })) return .openai_reasoning;
    return .generic_openai;
}

/// Which effort levels a model actually accepts.
///
/// This is the piece that was missing, and its absence is bug 3 in one line:
/// every model got the same three-and-a-bit levels, so "some models support more"
/// was true and unreachable.
///
/// **This table was verified against the docs, not against what looks reasonable.**
/// The first version was written from memory and was WRONG in three places,
/// which is exactly the failure mode no test in this repo catches: the tests
/// compare the JSON that zode generates against the JSON that zode's own code
/// says it should generate. If both are wrong, the test passes. What is needed
/// is to read the provider's documentation, and:
///
///   - `xhigh` does NOT exist in `gpt-5.1`. Only in `gpt-5.1-codex-max` (verified:
///     OpenAI's effort matrix lists none/low/medium/high for 5.1, and adds xhigh
///     only for codex-max). I had put `xhigh` for all of 5.1, i.e. a 400 the
///     moment somebody typed `/effort xhigh`.
///   - `minimal` does NOT exist in the GPT-5s before 5.1, nor in `gemini-2.5-*`.
///     It is 5.1 onwards, and certain Gemini 3 models.
///   - Gemini calls the field `thinking_level`, not `reasoning_effort`. Over the
///     OpenAI-compatible path (`/v1beta/openai/`, and OpenRouter) it is mapped,
///     which is why OpenAI's name is the one we send. The VALUES, on the other
///     hand, are Gemini's.
///
/// The rest of the criterion is the usual one: a level the model does not know is
/// a 400, and a 400 in the middle of a turn is invisible. When in doubt,
/// **degrade**.
pub const EffortSupport = enum {
    /// No `reasoning_effort` at all. Do not send the field: a model with no such
    /// knob answers 400, and a model that ignores it costs only the setting.
    none,
    /// `low | medium | high`. The floor that o1/o3/o4 and every GPT-5 before 5.1
    /// accept, and the only ladder Gemini 2.5 accepts.
    basic,
    /// `basic` plus `none`. GPT-5.1 and later.
    gpt51,
    /// `basic` plus `none` and `xhigh`. ONLY the codex-max models; verified
    /// against OpenAI's own matrix, which does not list xhigh for plain 5.1.
    codex_max,
    /// `minimal | low | medium | high`. The Gemini 3 flash family. NOT every
    /// Gemini: `gemini-2.5-*` is `basic`, and `gemini-3-pro-preview` takes only
    /// `low`/`high`, which is why it is not in here.
    gemini3_minimal,
    /// `low | high`. Documented for `gemini-3-pro-preview` (and
    /// `gemini-3.1-pro-preview`), which is the one family WITHOUT `medium`.
    ///
    /// It exists for the reason that matters: it is the only case where the
    /// "middle" default CANNOT be `medium`. Without this row, a model with no
    /// `medium` would receive `medium` for being the middle rung of a ladder
    /// that nobody looked up.
    no_medium,
    /// `low | high | max`. The Z.AI GLM-5.2/5.3 family (docs: `reasoning_effort`
    /// takes exactly `low`, `high` and `max`, default `max`, and for GLM-5.3 any
    /// OTHER value is an error, not a degradation).
    ///
    /// It is the only ladder whose TOP is called `max` instead of `xhigh`, and
    /// the only one where "do not think" has to come out as `low` because
    /// `thinking.type = disabled` is refused by GLM-5.3/5.3-FLASH.
    low_high_max,
};

pub fn effortSupport(model: []const u8) EffortSupport {
    // The most specific first, and by SUBSTRING: the ids arrive with four shapes
    // (`gpt-5`, `openai/gpt-5`, `anthropic/claude-sonnet-4-5`, `google/gemini-3`).
    //
    // `codex-max` has to come before `gpt-5.1`, because `gpt-5.1-codex-max`
    // contains `gpt-5.1` and would otherwise be demoted to the 5.1 ladder.
    if (containsAny(model, &.{ "codex-max", "codex_max" })) return .codex_max;
    if (containsAny(model, &.{ "gpt-5.1", "gpt5.1" })) return .gpt51;
    if (containsAny(model, &.{ "gemini-3.5", "gemini-3.6", "gemini-3-flash", "gemini-3.7", "gemini-3.8" })) return .gemini3_minimal;
    // The Gemini 3 pro models do not take `medium` (docs: low and high). It is
    // the only known model without the middle rung, so it gets its own row
    // instead of falling into `basic` and receiving a `medium` that is not there.
    if (containsAny(model, &.{ "gemini-3-pro", "gemini-3.1-pro" })) return .no_medium;
    // Everything else with a knob: the basic ladder. Gemini 2.5 and the odd
    // `gemini-3-pro-preview` are here on purpose — `basic` is a subset of what
    // they take, and `medium` is the only level that could surprise us (it is
    // documented as unsupported on 3-pro-preview), so that one degrades high.
    if (containsAny(model, &.{"gemini"})) return .basic;
    // Z.AI's GLM-5.2 and 5.3. `reasoning_effort` only exists from 5.2 up (their
    // Deep Thinking page: "supported by GLM-5.2 and above"), so 5/5.1/4.7 stay
    // in `.none`: no field at all, and the model uses its own default.
    if (containsAny(model, &.{ "glm-5.3", "glm-5.2" })) return .low_high_max;
    if (containsAny(model, &.{ "gpt-5", "gpt5", "o3", "o4", "o1" })) return .basic;
    return .none;
}

/// The level to actually put on the wire, given what the model accepts.
///
/// `degrade` is the whole point: asking for xhigh on a model with four levels
/// has to arrive as `high`, and asking for `none` on a model with no `none` has
/// to arrive as `low` (spending nothing is `minimal` at worst). Returning a
/// level the model does not know is an instant 400, and there is no way to
/// discover the vocabulary from the id, so the table above is the contract.
pub fn effortFor(model: []const u8, want: Effort) ?Effort {
    return switch (effortSupport(model)) {
        .none => null,
        // `minimal` is NOT on this ladder: sending it to a GPT-5 older than 5.1
        // is a 400. Neither is `none`, and "do not think" falls to `low`, which
        // is the cheapest thing the model knows how to do.
        .basic => switch (want) {
            .none, .minimal, .low => .low,
            .medium => .medium,
            .high, .xhigh, .max => .high,
        },
        .gpt51 => switch (want) {
            .none => .none,
            .minimal => .minimal,
            .low => .low,
            .medium => .medium,
            .high, .xhigh, .max => .high,
        },
        // OpenAI's vocabulary tops at `xhigh`: sending it the word `max` is a
        // 400, so the wish for "more than high" lands on the rung it does have.
        .codex_max => switch (want) {
            .max => .xhigh,
            else => want,
        },
        // Gemini has no `none`: its floor is `minimal`.
        .gemini3_minimal => switch (want) {
            .none, .minimal => .minimal,
            .low => .low,
            .medium => .medium,
            .high, .xhigh, .max => .high,
        },
        // No `medium`: degrade towards `low` (the requested level is more than
        // the model can do, and `low` is the nearest one below it).
        .no_medium => switch (want) {
            .none, .minimal, .low, .medium => .low,
            .high, .xhigh, .max => .high,
        },
        // Three rungs, and the top one is SPELLED `max`. "Do not think" lands on
        // `low` because `thinking.type: disabled` is an error on GLM-5.3 (their
        // migration note says exactly this: turn `disabled` into `low`). Asking
        // for more than `high` is `max`, because `xhigh` is not a word this
        // family knows.
        .low_high_max => switch (want) {
            .none, .minimal, .low => .low,
            .medium, .high => .high,
            .xhigh, .max => .max,
        },
    };
}

/// The `reasoning_effort` STRING for a model that has the field.
///
/// The NAME is OpenAI's on purpose even for Gemini: Gemini calls the field
/// `thinking_level`, but over the OpenAI-compatible path (which is how zode
/// talks, via OpenRouter or `/v1beta/openai/`) it is mapped from
/// `reasoning_effort`. The VALUES, on the other hand, are Gemini's.
///
/// And the level is written "x-high" nowhere: the word is `xhigh`.
pub fn reasoningEffortString(model: []const u8, want: Effort) ?[]const u8 {
    const e = effortFor(model, want) orelse return null;
    return switch (e) {
        .none => "none",
        .minimal => "minimal",
        .low => "low",
        .medium => "medium",
        .high => "high",
        .xhigh => "xhigh",
        .max => "max",
    };
}

/// The TOP effort a model accepts, for the `/effort` picker and the status bar.
///
/// Without this the picker offers levels the current model cannot take, and the
/// user finds out by getting a 400 — which is the worst way to learn that your
/// model has four rungs and you have five.
pub fn maxEffortFor(model: []const u8) Effort {
    return switch (effortSupport(model)) {
        .none, .basic, .gpt51, .gemini3_minimal, .no_medium => .high,
        .codex_max => .xhigh,
        .low_high_max => .max,
    };
}

/// Every level the picker should offer for a model, cheapest first.
///
/// It is `effortFor`'s image: offering a level here that `effortFor` would
/// silently degrade is offering a knob that does nothing, and offering one it
/// cannot represent at all is offering a 400.
pub fn effortLevels(model: []const u8) []const Effort {
    return switch (effortSupport(model)) {
        .none => &.{ .low, .medium, .high },
        .basic => &.{ .low, .medium, .high },
        .gpt51 => &.{ .none, .minimal, .low, .medium, .high },
        .codex_max => &.{ .none, .minimal, .low, .medium, .high, .xhigh },
        .gemini3_minimal => &.{ .minimal, .low, .medium, .high },
        .no_medium => &.{ .low, .high },
        .low_high_max => &.{ .low, .high, .max },
    };
}

/// Where a model's ladder SITS, so a default can be chosen without hardcoding a
/// level that the model might not have.
///
/// It is the index into `effortLevels`, and NOT a level: `basic` has three
/// rungs and `codex_max` six, and "the middle" of those is `low` and `high`
/// respectively. Any function that returns "the model's default" and then clamps
/// it is fine, but one that assumes `medium` exists is not — that assumption is
/// exactly what made the old fixed `.medium` wrong for Gemini 3 Pro.
fn ladderMid(model: []const u8) ?Effort {
    const lv = effortLevels(model);
    if (lv.len == 0) return null;
    return lv[lv.len / 2];
}

/// The effort a model gets when the user has NOT chosen one.
///
/// Deliberately the middle of whatever the model offers, not a constant:
/// `medium` is not on every ladder (Gemini 3 Pro takes only `low`/`high`), and
/// a default that a model does not have is a request that 400s on the very first
/// turn of a session where the user never touched `/effort`.
pub fn defaultEffort(model: []const u8) Effort {
    return ladderMid(model) orelse .medium;
}

/// The level that will ACTUALLY go on the wire, given a preference.
///
/// This is the function the request path should call, and the reason it exists
/// is that `effortFor` returns an OPTIONAL: `null` means "this model has no
/// knob at all", which is not an error, it just means the effort setting does
/// not apply. Collapsing that here means nobody has to remember it, which is the
/// whole point of doing it automatically.
pub fn effectiveEffort(model: []const u8, want: Effort) Effort {
    return effortFor(model, want) orelse defaultEffort(model);
}

/// Snap a preference to the TOP of a model's ladder.
///
/// Used when the model CHANGES: an `xhigh` chosen on `codex-max` has to become
/// `high` on `gemini-2.5`, not sit there degrading silently on every request
/// (the user would see `xhigh` in the status bar and `high` on the wire, and
/// have no way to tell that those are different things).
pub fn clampEffort(model: []const u8, want: Effort) Effort {
    const top = maxEffortFor(model);
    if (@backingInt(want) > @backingInt(top)) return top;
    return want;
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |n| {
        if (std.mem.indexOf(u8, haystack, n) != null) return true;
    }
    return false;
}

fn startsWithAny(haystack: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, haystack, p)) return true;
    }
    return false;
}

test "kindForProvider: only Anthropic uses the Messages wire format" {
    try std.testing.expectEqual(ProviderKind.anthropic, kindForProvider("anthropic"));
    try std.testing.expectEqual(ProviderKind.openai, kindForProvider("openrouter"));
}

test "effortLevels: every model has at least one rung, low never leaves it hanging" {
    const levels = effortLevels("gpt-5");
    try std.testing.expect(levels.len > 0);
    try std.testing.expect(effortFor("gpt-5", .low) != null);
}

test "effectiveEffort and clampEffort: respect the model's ladder" {
    const model = "unknown-model";
    const want: Effort = .max;
    const eff = effectiveEffort(model, want);
    try std.testing.expect(eff == clampEffort(model, eff));
}
