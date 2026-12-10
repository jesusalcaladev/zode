# Using zode

This guide walks through the normal flow of working with zode: run, pick a model, do a task, manage sessions, and verify the results. For the full list of environment variables and config files, see `docs/settings.md`. For how the pieces work under the hood, see `docs/architecture.md`.

## 1. Run zode

### TUI (interactive)

```bash
./zig-out/bin/zode
```

Type your task at the prompt and use slash commands (`/command`) for everything else. The keyboard shortcuts are listed in §8.

### Headless (no TTY)

Good for scripts, CI, or anything without a terminal:

```bash
./zig-out/bin/zode --chat "refactor the read cache to use a sliding window"
./zig-out/bin/zode --resume             # reopen the most recent session
./zig-out/bin/zode --models             # list available models of the active provider
```

`--chat` takes plain text. Slash commands are TUI-only (the palette dispatches
them); `--chat "/context"` sends the literal text `"/context"` to the model.

## 2. Configure (one line is enough)

Zode works out of the box on the OpenCode free tier. To use a different provider:

```bash
export ZODE_API_KEY="your-key"
export ZODE_PROVIDER="openrouter"   # opencode | openrouter | anthropic | openai | groq | deepseek | …
```

Keys are looked up in this order:
1. `~/.config/zode/auth.json` — what you typed in `/connect` (`0600`, wins over env)
2. the provider's own variable (`ZODE_OPENROUTER_KEY`, `ZODE_ANTHROPIC_KEY`, …)
3. `ZODE_API_KEY` — the generic fallback

See `docs/settings.md` §1–§2 for the full provider table and `config.json` schema.

## 3. Pick a model

`/model` (or `Ctrl+T`) opens the model palette: every model of every connected provider, with context window and whether it is free. Pick one to switch provider and/or model. The last one you used comes back automatically on the next start — `ZODE_MODEL` and `config.json` still win over it.

Effort (reasoning rung) via `/effort`: `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` (default `medium`).

Subagents run on their own model — see `/submodel` (session > `config.json` > env > off).

## 4. Do a task

Just type it:

```
read src/tui.zig and tell me why the scroll does not follow
```

Zode decides which tools to call, runs them on your machine, and streams the answer back. Useful commands while working:

| Command | What it does |
|---|---|
| `/read <path>` | Read a file (multiple paths accepted) |
| `/write <path>` | Write or create a file |
| `/edit <path>` | Edit a file (old_string → new_string) |
| `/glob <pattern>` | Find files by pattern |
| `/grep <pattern>` | Search file contents |
| `/task <description>` | Send a read-only investigation to a subagent |
| `/web_search <query>` | Search the web |
| `/web_fetch <url>` | Fetch a URL and extract text |

### Permissions while you work

Zode asks before destructive actions. The flow:

1. `/yolo` (bypass) — asks nothing (global switch).
2. persisted allowlist (`~/.config/zode/permissions.json`, `0600`) — pre-approved tools/commands.
3. dialog — the model blocks and waits for your answer; a denial feeds back as `tool_result "denied: permission required"`.

`/mode` cycles permission mode: `accept edits on` → `plan` → `read-only` → `bypass` (`/yolo`). `plan` refuses every write. `lsp` asks no permission (spawns from a fixed table, read-only only). `/allowlist` lists the pre-approved entries; `/permissions` shows every rule in force and which file it came from.

See `docs/architecture.md` §permissions for the rule precedence (local > project > user > policy; deny beats any allow).

## 5. Work with GitHub

Local git and remote GitHub are separate concerns in zode:

- **Local git:** use `git_*` tools and `/git` for repository status/history/diff operations on this machine.
- **Remote GitHub:** use the native `github` tool for supported GitHub API operations (repo/PR/issue/actions context and mutations) with structured, actionable results.
- **Auth:** token precedence is `GITHUB_TOKEN`, then `GH_TOKEN`, then `~/.config/zode/auth.json` keys `github:<host>`, `github`, `github.com`. Token values are never shown in output.
- **Context:** repository/host are resolved from git remotes when possible; pass `repo` as `owner/name` to target another repository explicitly.
- **Commands:** `/github` shows local integration status (repo/auth source, no network). `/pr` and `/commit-push-pr` prefer native `github` operations when available and fall back to `gh`/CLI when needed.

## 6. Manage sessions

Sessions are append-only JSONL in `./sessions/zode-<id>.jsonl`; long lines are compressed and the file is never touched by compaction.

| Command | What it does |
|---|---|
| `/new` | Fresh session (new id, new file) |
| `/resume` | Reopen the most recent session (also `ZODE_RESUME=1` or `--resume`) |
| `/resume <term>` | Resolve UUID → file → exact title; ambiguity errors with the count |
| `/session` | Session picker: newest first, filter by title, `F2` renames, `Enter` resumes |
| `/rename <name>` | Custom title (wins over AI titles) |
| `/clear` (alias `/reset`) | Wipe the conversation |

### Session picker (`/session`) — three-tier search

1. **Title** — instant, case-insensitive substring. Always runs.
2. **Transcript** — fuzzy match over user + assistant prose (cropped at both ends). Debounced 1 s.
3. **Semantic** — optional stateful search via the `task` subagent (effort `low`, depth 1, 24k budget). Toggle with `s`; `Esc` cancels. Requires network/LLM.

Ranking: more than 60 s apart → recency wins; within a minute → relevance tiebreak.

Title resolution order: `custom_title` > `ai_title` (AI-generated at turn 3) > `name` > session id.

## 6. Watch the context budget

Four numbers decide compaction:

| Knob | Default | Meaning |
|---|---|---|
| `ZODE_CONTEXT_LIMIT` | unset | Overrides the model's window; always wins when set |
| model's window | from catalogue | Adopted when you pick a model in `/model` |
| fallback window | 128000 | When nothing above says anything |
| `ZODE_COMPACT_PCT` | `80` | Budget = this % of the window (clamped 10–95) |
| `ZODE_COMPACT` | `elide` | `off`, `elide` (default when unset), or `full` |
| `ZODE_RECENT_WINDOW` | `8` | Messages kept verbatim |

Two tiers, applied until the request is under budget:
1. **Elide** (`elide`, `full`): old tool results >256 B outside the recent window become a marker. No request, no tokens; the session file keeps the original.
2. **Summarize** (`full` only): oldest turns replaced by one summary from a single extra model call capped at 16 KB.

`off` does neither — the provider will eventually reject an over-long request. `elide` is the safe default; `full` is opt-in (extra request, lossy summary, never at 256k+ model windows).

`/compact now [instructions]` compacts right away. The instructions are handed to the tier-2 summary ("keep the API decisions, drop the logs"), so what matters to you survives the compression; they are one-shot and shared with the summary's own 16 KB bound.

Check where you stand with `/context` (window, budget, source of the limit, compaction mode, elided count, verified facts).

For the memory side of a long session: `/prune` releases what can be rebuilt (render cache, undo snapshots, old prompt history) without touching the transcript, the session file or your draft. It also runs by itself, shallow, when the process passes 1 GiB of RSS (at most once a minute). Undo snapshots and prompt history are also capped by bytes, so a huge draft cannot pin tens of megabytes. With `ZODE_TUI_HISTORY_MAX=<bytes>` the view also drops its oldest paragraphs (the session file keeps them).

### Facts and files

Two things keep a long session honest that compaction alone cannot:

- **Verified facts.** A check that failed becomes a `blocker`; a check that passed becomes a `fact` ("compiles, not tested"). They are attached to the request as a `[Facts]` block after the cached prefix, so eliding old tool results does not take them away. The model never invents them: only the harness or a tool can add one.
- **Files that changed under you.** At the start of each turn zode polls the files it already read. If one really changed (a moved timestamp is confirmed by hashing the bytes, so a `touch` does not count), the cached read and every fact sourced from that file are dropped, and the model is told before it acts on the old content. Writing a file has the same effect immediately.

Neither needs configuration: the block is attached only when it changed, and the poll covers the files in context (at most 512).

## 7. Verify what zode wrote

| Command | What it does |
|---|---|
| `/context` | Tokens vs budget, gauge, breakdown |
| `/usage` | Input/output tokens, cache reads/writes, request totals |
| `/cache` | Prompt-cache hit rate, with evidence |
| `/cost` | Session cost, per model |
| `/bench` | Iterations, TTFT, tokens/s, limit hits |
| `/verify` | Run automatic verification (typecheck / test) after edits |
| `/check` | Force a typecheck / syntax check on changed files |

The exit gate (`AutoCheck.exitGate`) runs at the top of each iteration and refuses to end on red (`refused_failed`), stale green (`refused_unverified`), or unverified writes.

Project-level `zig build test` is the primary gate (the full test suite); `tools/pty_smoke.py` is the real-pty smoke test.

## 8. Keyboard shortcuts

| Key | Action |
|---|---|
| `Ctrl+C` | With a selection: copy it (the draft stays). Otherwise: clear input; press again on empty input to quit (Esc interrupts the turn) |
| `Shift+←/→/↑/↓`, `Shift+Home/End` | Extend the selection in the input (`Ctrl+←/→` moves by word) |
| `Ctrl+X` | Cut the selection |
| `Ctrl+D` | Scroll half a page down |
| `Ctrl+A` | Connect a provider |
| `Ctrl+V` | Attach a clipboard image |
| Mouse drag in history | Select text; holding at the top/bottom edge scrolls while the selection grows, and the release copies cleaned text (CRLF normalized, trailing spaces trimmed, indentation kept) |
| Mouse click on a tool result | Expand / collapse it (the same as `Ctrl+R`) |
| Mouse drag in the input | Select a range of the draft; the release copies it (OSC 52) and keeps it selected. Double click selects a word, triple click a line (the same works in the transcript) |
| Prompt rail (right margin) | One dot per recent prompt (up to 6), filled for the turn you are reading; click one to jump. It appears from the second prompt on; `/dots off` hides it |
| `Ctrl+,` | Settings screen |
| `?` | Shortcut list |
| `Ctrl+L` | Redraw screen |
| `Ctrl+T` | Model palette (providers \| models) |
| `Ctrl+P` | Command palette |
| `Ctrl+R` | Expand/collapse last tool result (or refresh history) |
| `Ctrl+Y` | Cycle output: compact → clean → verbose → compact |
| `Ctrl+B` | File-intelligence board (cards of the files the agent touched) |
| `Ctrl+K` | Listening panel (background tasks / subagents being waited on) |
| `Ctrl+D` / `Ctrl+Shift+D` | Delete / duplicate the current input line |
| `Alt+↑` / `Alt+↓` | Move the current input line up / down |
| `Shift+Enter` / `Alt+Enter` | New line in the input |
| `\` + `Enter` | Continue on a new line (for terminals that cannot send `Shift+Enter`) |
| `Ctrl+Z` / `Ctrl+Shift+Z` | Undo / redo in the input |
| `Ctrl+Home` / `Ctrl+End` | Start / end of the whole draft |
| `PgUp` / `PgDn` | In a multiline draft: move the caret a page (and the view with it). Otherwise: scroll the transcript |
| `Ctrl+/` | Inline reverse search of past prompts: type to filter, `Ctrl+/` again cycles older, `Enter` keeps it, `Esc` restores the draft (`/history` opens the full picker) |
| `Ctrl+F` | With text in the input: find inside the draft (`Enter` next, `Shift+Enter` previous). Empty input: search the transcript |
| `Ctrl+Q` | Queue editor: `↑↓` select, `Enter` edit, `d` drop, `J/K` reorder (`/queue` opens it too) |
| `:name` | Expand a personal snippet (from `~/.config/zode/snippets.json` or `.zode/snippets.json`) with its autocomplete |
| `#note` | Propose a durable memory instead of sending a prompt: review with `/memory pending`, keep with `/memory approve <id>` |
| `Alt+E` | Expand the pasted pill at the caret (`Ctrl+Z` puts it back). When it cannot expand, a read-only viewer opens: `/` finds inside it, `y` copies the body, `e` expands it if it fits |
| `Ctrl+S` | Stash the draft (text, images, queued-turn context); press again on an empty input to restore |
| `Ctrl+O` | Transcript / history |
| `↑` / `↓` | Navigate picker rows |
| `Enter` | Select / submit |
| `Esc` | Cancel / close picker / dismiss filter |
| `F2` | Rename focused session (in picker) |
| `s` | Toggle semantic search (in session picker) |
| `Shift+Tab` | Cycle permission mode |

## 9. Subagents & skills

- `/task <description>` — read-only investigation on its own context window (depth 1, effort `low`, 24 k budget; parallel capped at `ZODE_TASK_PARALLEL`, default 3).
- `/free-auto` — rotate between free models of providers that have a key; quotas cause rotation.
- `/skills` / `/skill <name>` — list and load skills from `.zode/skills/<name>/SKILL.md` (project) or `~/.config/zode/skills/<name>/SKILL.md` (personal). Only name + description enter the prompt (budget = 1 % of `ZODE_CONTEXT_LIMIT`). Project overrides global; no merge.

## 10. Plugins

Plugins are declarative: a `plugin.json` contributes instructions to the system prompt and a tool allowlist hint. They never execute code.

- `/plugin` (no arguments) opens the marketplace picker: every bundled plugin with its tags, filtered as you type (name AND tags), `Enter` installs.
- `/plugin list | search <q> | info <name>` — the text forms; `install <name>`, `remove <name>`, `enable <name>`, `disable <name>` change the project's copy.
- Headless, for scripts: `zode plugin list | search <keywords> [--json] | info <name> | install <name> | remove <name> | enable <name> | disable <name>`. Search is ANDed: every word must match the name, a tag or the description, ranked name > tag > description > fuzzy.
- The repo is a workspace: each bundled plugin is its own package under `plugins/<name>/`, and `zig build plugin-check` fails if the workspace and the catalog in `src/lib/plugins.zig` disagree. See `plugins/README.md` to add one.

## 11. Make it yours

- `/statusline "<template>"` replaces the footer's right side and saves it to `config.json` (`settings.statusline`). Placeholders: `{model} {mode} {context} {tokens} {limit} {queue} {session} {cwd} {view} {effort}`; `{{`/`}}` are literal braces; `/statusline off` restores the built-in segments.
- `/statusline cmd "<shell>"` (or `settings.statusline.command`) takes over with the first line a command prints, refreshed every couple of seconds on its own thread with `ZODE_MODEL`, `ZODE_MODE`, `ZODE_CTX_PCT`, `ZODE_QUEUE`, `ZODE_CWD` and `ZODE_SESSION` in its environment.
- `/keybinds`, `/style`, `/output`, `/dots`, `/diff-color`, `/vim`: keys, output style, transcript density, prompt rail, diff palette and modal editing.
- `ZODE_NO_ANIMATION=1` / `ZODE_REDUCED_MOTION=1` calm the mascot; `NO_COLOR` drops colour.
- A turn that ends while the window is unfocused notifies you through the terminal (OSC 777 / desktop notification where supported); `ZODE_NOTIFY=off` disables it.

## Where each doc lives

| File | For |
|---|---|
| `README.md` | Install, quick start, command + shortcut cheat sheet |
| `docs/settings.md` | All environment variables, `config.json`, key precedence, token budget |
| `docs/usage.md` | this file — how to use zode, end to end |
| `docs/architecture.md` | how streaming, compaction, permissions, subagents, MCP, self-update work |
| `AGENTS.md` | code conventions for contributors and AI coding agents |
