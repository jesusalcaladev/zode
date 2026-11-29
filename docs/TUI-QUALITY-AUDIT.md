# TUI quality audit

Before = `c16cd14` (the commit before the compact-output work). After = current
HEAD. For each surface the acceptance criteria are stated in terms of the
Claude Code equivalent, and the evidence is the real `ui-frame` output at
100x30 plus `drawTest` assertions. A surface passes only when both the visual
and the test evidence exist.

## 1. Tool calls and results

- Claude Code equivalent: `● Read(file)` with a compact `⎿ Read N lines` rail.
- Acceptance: one header + one result line per call; real duration; full result
  still reachable; header and result adjacent in the transcript.
- Before: raw `{d}ms` (`git show c16cd14:src/tui.zig` → `*{s}* · {d}ms · ^R^`),
  a blank row between every header and result, and no compact mode.
- After: `● Bash(zig build test)` / `│ exit 0 · stdout 3 lines · 12.4s · ^R`,
  dense pair, `Ctrl+R` expands. Evidence: `compact` scene, `render: tool blocks…`
  and `compact output…` tests.

## 2. Errors

- Claude Code equivalent: a distinct, unmissable error block.
- Acceptance: structured verdict → red `✗` rail; visible even in clean mode;
  no severity guessed from text.
- Before: failures were `│ error …` in the same gray as results.
- After: `✗ exit 1 · stderr 1 line · 840ms · ^R` plus `✗ Provider key rejected…`;
  `error_msg` kind and `ok` verdict. Evidence: `errors` scene,
  `tool summary: the failure marker…`, `clean output still shows failed tools…`.

## 3. Parallel tool waves

- Claude Code equivalent: a grouped set of concurrent tool calls.
- Acceptance: one group header; each result directly below its own header;
  real per-call durations.
- Before: all headers first, then all results, so pairing was ambiguous.
- After: `● 3 tools in parallel` → `│ 3 matches · 42ms` → `● Read(…)` →
  `│ Read 104 lines · 9ms · ^R`. Evidence: `batch` scene,
  `parallel timeline…` test (row-order assertions).

## 4. Diffs and long output

- Claude Code equivalent: colored unified diff with line numbers and folding.
- Acceptance: word-level colors, gutter, hunk count, preview + `Ctrl+R` for more.
- Before: `bigwrite` scene already had `diff preview · +86 −86 · 1 hunk`; no
  in-editor diff/split view.
- After: preview box plus editor `Ctrl+R` cycle Code → Diff → side-by-side.
  Evidence: `bigwrite`, `review` scenes, `diff:`/`file editor: split view…` tests.

## 5. Touched-file review

- Claude Code equivalent: a list of changed files at the end of the task.
- Acceptance: real stats, clickable paths, no invented numbers, and a board view.
- Before: plain `· changed [zig] path +N -M` lines in the transcript.
- After: `FILE INTELLIGENCE` cards with `↑↓/j k`, `g/G`, `Enter` editor,
  `Ctrl+Enter` mention, `Ctrl+D` diff, `+A −R` totals in the footer.
  Evidence: `board` scene, `file board:`/`file diff:` tests.

## 6. Code review / editor

- Claude Code equivalent: read, navigate and focus changed code without leaving.
- Acceptance: full-surface reading, gutter, syntax, search, line selection into
  the prompt, save without subprocess.
- Before: a small borderless box, no gutter, no selection, Enter inserted `\r`.
- After: full-surface editor with `Ctrl+F` search (`n/N`, `Ctrl+I`), `Ctrl+G`
  ranges, `v` visual selection, `Ctrl+Enter` → `@path:A-B`, `Ctrl+B` board.
  Evidence: `review`, `find` scenes, `file editor:` tests incl. painted highlight.

## 7. Background work / listening

- Claude Code equivalent: background task notifications that let the agent keep
  working and resume when the task ends.
- Acceptance: explicit `listen` tool, completion prompt with continue instruction,
  same for subagents, visible state in TUI.
- Before: only a generic `[background task finished]` note; no watch state, no
  footer indicator, no panel.
- After: `listen` (ids / single id / `all`), `[listening complete]` prompts,
  `✓ Listening complete: …` toast, `◉ N waiting <age>` footer chip, `/listening
  view|clear`, `Ctrl+K`, `listening` and `watch` scenes. Evidence: end-to-end
  drain tests for tasks and subagents.

## 8. Output modes and discoverability

- Claude Code equivalent: compact vs verbose transcript control.
- Acceptance: runtime switch, scripted command, visible current mode, all keys in
  help/picker.
- Before: one fixed transcript density; `Ctrl+R` hint only.
- After: `compact/clean/verbose`, `Ctrl+Y`, `/output`, `cmp|clean|verb` chip,
  `Ctrl+Y`/`Ctrl+B`/`Ctrl+K` in `/help`. Evidence: `footer shows…`, `/output…`,
  `help:…` tests.

## 9. Ask / question dialog

- Claude Code equivalent: a question with numbered choices and free text.
- Acceptance: question, numbered options, one free-text option, `Esc` = "you decide".
- Before: the `ask` design scene used Spanish text and added its own free-text
  choice, so the dialog showed the same option twice.
- After: English sample, three options plus the dialog's own `4 Type your own
  answer…`, `Waiting 0s`. Evidence: `ask` scene, `ask:` tests.

## 10. Permission dialog

- Claude Code equivalent: a centered, unmissable approval box with the rule.
- Acceptance: centered box, rule visible, 4 explicit choices, compact fallback.
- Before: the `perm` scene never set `perm_active`, so it exercised only the tool
  timeline and the dialog was invisible in the design harness.
- After: `⚠ Permission required`, `Asked by rule: project
  .zode/permissions.json`, `Y Allow once   A Always allow   N Deny   ESC Cancel`.
  Evidence: `perm` scene, `permissions:` tests.

## 11. Palette / pickers

- Claude Code equivalent: command palette plus model/provider pickers.
- Acceptance: two columns where relevant, shortcut hints, keyboard-only flow.
- Before: scenes `palette`, `models`, `Session`, `Providers`, `Connect`,
  `Suggested`, `Model` already existed.
- After: same scenes still pass, now with `Ctrl+Y`/`Ctrl+B`/`Ctrl+K` discoverable
  in `/help`. Evidence: `palette`/`models` scenes, `src/palette.zig` tests.

## 12. Settings

- Claude Code equivalent: a settings list with current values and a picker.
- Acceptance: sections, hints, value editor, honest tiny-terminal fallback.
- Before: `config`, `config-style`, `config-agents` scenes existed.
- After: unchanged and still green; the new output-mode chip is presentation
  only. Evidence: config scenes, `settings: the screen shows sections…` test.

## 13. Search

- Claude Code equivalent: transcript search plus in-buffer find.
- Acceptance: regex flag, match count, byte-accurate highlight, `n/N` navigation.
- Before: only transcript search (`/regex`, `search_matches`).
- After: adds in-file literal + `Ctrl+I` case-insensitive search with painted
  hit backgrounds. Evidence: `scroll` and `find` scenes, `search:` and
  `file editor: Ctrl+F/Ctrl+I` tests.

## 14. Notifications / toasts

- Claude Code equivalent: short, tone-aware transient feedback.
- Acceptance: info/ok/warn/err glyphs, bounded queue, no broken UTF-8.
- Before: one flat toast style, byte clipping that could split a grapheme.
- After: `·`, `✓`, `!`, `✗` with theme roles and grapheme clipping. Evidence:
  `errors` scene toast, `toast: a clipped UTF-8…` test.

## 15. Shell (`!cmd`)

- Claude Code equivalent: a command line with its result beneath it.
- Acceptance: command + duration header, full untruncated output, always visible.
- Before: `m.pushInfoFmt("$ {s}\n{s}", …)` — one gray paragraph, no duration.
- After: `*$ cmd* · 12.4s` followed by the full output lines. Evidence:
  `shell output: a !cmd…` test, `compact`-style presentation.

## 16. Footer / mascot

- Claude Code equivalent: a compact status strip that never hides the truth.
- Acceptance: real phase, real clock, model, context gauge, compact degradation.
- Before: status line without output-mode or listening indicators.
- After: adds `cmp|clean|verb` and `◉ N waiting <age>`; the model and context
  gauge are still the last things dropped on narrow rows. Evidence: footer
  tests, all 27 scenes.

## Visual evidence appendix (current HEAD, 100x30)

```
compact: │ exit 0 · stdout 3 lines · 12.4s · ^R
errors:  │ ✗ exit 1 · stderr 1 line · 840ms · ^R
         ✗ Provider key rejected · check ZODE_API_KEY
board:   FILE INTELLIGENCE                          4 files touched
         ↑↓/j k select · g/G ends · Enter open · Ctrl+Enter mention in prompt …
review:  FILE  src/lib/filerange.zig   Ln 8/25  +2 -1
         Ctrl+S save · Ctrl+R code/diff/split · Ctrl+F find · v select …
find:    1 const a = parse("40-120") orelse return;   (2 matches, n/N to move)
watch:   LISTENING                                  3 tasks watched
         ◉ task 7 · full test suite
bigwrite: ● Write(src/lib/taskstore.zig), diff preview · +86 −86 · 1 hunk
```

Additional current captures:

```
ask:    ▌? Type your answer…  Enter to send · Esc to choose
        ( ! ! )  Waiting for your answer · 0s to answer
perm:   ( ! ! )  Waiting for your permission
palette: 1/9  ↑↓ move · enter or click run · esc close
config: Esc: close · changes apply now and are saved to config.json
stream: ( o o )  Streaming 3ms
footer: ( o o )  Ready  ? for shortcuts   kimi-k2.6 · verb
```

The `watch` scene originally printed a nonsense age for watches with no clock
(`29932071m 27s`); the painter now omits the age when `started_ms == 0`.

## Side-by-side comparison

Claude Code itself is not installed or authenticated in this workspace, so its
column is the canonical output shape documented by its UI (not a live capture).
Zode's column is a real `ui-frame` render at 100x30. The comparison is about
layout and information density, not about byte-identical glyphs.

| Surface | Claude Code reference shape | Zode actual render | Gap |
| --- | --- | --- | --- |
| Tool call | `● Read(theme.zig)` + `⎿ Read 60 lines` | `● Read(src/lib/theme.zig)` + `│ Read 60 lines · 3ms · ^R` | none: adjacent pair, richer real timing; glyph is a rail, not an elbow, by deliberate design |
| Failure | `⏺ Bash(...) ⎿ Error: exit 1` | `│ ✗ exit 1 · stderr 1 line · 840ms · ^R` + red harness error | none: failure is a distinct rail, stays visible in clean mode |
| Parallel wave | several `●` calls with per-call results | `● 3 tools in parallel` then each pair | none: group header plus exact pairing |
| Diff | `@@ -1 +1 @@` with `+`/`-` colors | short diff: bare `@@ -1,3 +1,4 @@` + numbered `+/-` lines; long diff: framed preview with `+86 −86 · 1 hunk` | closed: `diff presentation: short diffs…` asserts bare/no box, framed preview for long diffs |
| Changed files | `M src/a.ts`, `?? src/b.ts` at turn end | cards with op, chip, path, `+A −R`, bar, click | none: superset with real stats and navigation |
| Question | numbered options + free text | `▸ 1 …`, `4 Type your own answer…`, `Waiting 0s` | none |
| Permission | centered approval with choices | `⚠ Permission required`, rule, `Y/A/N/ESC` | none: rule is shown, not guessed |
| Background work | notification when a task ends | `◉ 1 waiting` chip, `✓ Listening complete`, `[listening complete]` prompt | none: adds explicit `listen` decision and panel |
| Prompt | `>` glyph, single line, history | `▌› Ask anything…`, accent bar, wrap, history | none: caret anchored, cap named on overflow |

## Validation matrix

```
zig build
zig build test
zig build memaudit
python3 tools/pty_smoke.py
zig build ui-frame -Drun-args='<scene> 100 30'   # 27 scenes
ls -lh zig-out/bin/zode                          # must stay 3.1M (ReleaseSmall)
```
