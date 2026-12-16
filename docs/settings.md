# Settings and token budgets

Everything zode can be told to do lives in one of two places: **environment
variables** (this shell, or a `.env` file) and the **config directory**
(`~/.config/zode/`). Nothing needs a rebuild, and nothing is hidden in the
binary.

Load a `.env` without exporting every line by hand:

```bash
set -a && source .env && set +a
```

---

## Where settings live

| What | Where | Notes |
|---|---|---|
| Per-session switches | environment | Beats `config.json` for the fields they name (see each section) |
| Provider, model, subagents, custom endpoints, LSP, MCP | `~/.config/zode/config.json` | Versionable: it holds no secrets |
| API keys | `~/.config/zode/auth.json` | `0600`, written atomically by `/connect`; never in `config.json` |
| GitHub tokens (for native `github` tool) | `GITHUB_TOKEN` / `GH_TOKEN`, then `~/.config/zode/auth.json` | Precedence: env `GITHUB_TOKEN`, env `GH_TOKEN`, `auth.json` keys `github:<host>`, `github`, `github.com` (values never exposed) |
| Permission allowlist and rules | `~/.config/zode/permissions.json`, `.zode/permissions.json` | User rules + project rules |
| Hooks | `.zode/hooks.json` | Project-level command hooks (`PreToolUse`/`PostToolUse`/`UserPromptSubmit`/`Stop`, with `matcher`/`if`/`timeout_ms`/`once`) |
| Sessions | `./sessions/zode-<id>.jsonl` | Compressed JSONL, `drwx------` / `-rw-------` |
| Skills | `.zode/skills/<name>/SKILL.md`, `.agents/skills/…`, `~/.config/zode/skills/…` | Project first, no merge |
| Slash commands | `.zode/commands`, `~/.config/zode/commands` | Markdown files |
| Prompt snippets | `.zode/snippets.json`, `~/.config/zode/snippets.json` | Flat `{ "name": "text" }`; the project file wins on a name clash; typed as `:name` in the composer |
| Output styles | `.zode/output-styles/<name>.md` (or `<name>/OUTPUT_STYLE.md`), same under `~/.config/zode` | Selected with `/style <name>`; `default`, `explanatory` and `learning` ship built in |

---

## 1. Provider

The provider is picked in this order:

1. `provider` in `~/.config/zode/config.json`
2. `ZODE_PROVIDER`
3. `opencode` (the default, free tier)

Compiled providers and the environment variable that holds each key:

| `ZODE_PROVIDER` | Key variable(s) | Notes |
|---|---|---|
| `opencode` | `ZODE_OPENCODE_KEY`, `ZODE_API_KEY` | Default; free tier |
| `openrouter` | `ZODE_OPENROUTER_KEY` | Big catalogue, context window and prices per model |
| `anthropic` | `ZODE_ANTHROPIC_KEY` | Native Messages API with prompt caching |
| `openai` | `ZODE_OPENAI_KEY`, `ZODE_API_KEY` | `max_completion_tokens` + `reasoning_effort` |
| `groq` | `ZODE_GROQ_KEY` | Very low latency |
| `deepseek` | `ZODE_DEEPSEEK_KEY` | Cheap reasoning |
| `mistral` | `ZODE_MISTRAL_KEY` | |
| `command-code` | `ZODE_COMMAND_CODE_KEY` | |
| `github-copilot` | `ZODE_GITHUB_COPILOT_KEY` | |
| `xai` | `ZODE_XAI_KEY` | Grok models |
| `zai` | `ZODE_ZAI_KEY`, `ZAI_API_KEY` | GLM, no `/models` endpoint (documented ids only) |
| `zai-coding` | `ZODE_ZAI_CODING_KEY` | Subscription key, **not** the API key |
| `nvidia` | `ZODE_NVIDIA_KEY`, `NVIDIA_API_KEY` | Hosted NIM; output capped at 16k |
| `cerebras` | `ZODE_CEREBRAS_KEY` | Fast inference |
| `together` | `ZODE_TOGETHER_KEY` | Hosted open models |
| `fireworks` | `ZODE_FIREWORKS_KEY` | Hosted open models |
| `deepinfra` | `ZODE_DEEPINFRA_KEY` | Hosted open models |
| `sambanova` | `ZODE_SAMBANOVA_KEY` | Hosted open models |
| `local` | *(no key)* | Ollama / LM Studio on `localhost:11434` |

Anything else is a provider you defined in `config.json` (see §8).

Point zode at an OpenAI-compatible endpoint without touching the config file:

```bash
export ZODE_BASE_URL="https://my-gateway/v1"
export ZODE_MODELS_URL="https://my-gateway/v1/models"
export ZODE_API_KEY="sk-..."
```

`ZODE_BASE_URL` / `ZODE_MODELS_URL` are also overridable per provider in
`config.json` with `base_url` / `models_url`.

## 2. Keys

A key is looked up in this order:

1. **`~/.config/zode/auth.json`** — what you typed in `/connect` (`ctrl+a`, or
   the `+ connect` row of the model palette). It is `0600` and it wins, so
   connecting from the TUI is never silently overruled by an old `.env`.
2. **The provider's own variables**, in the order shown in the table above.
3. **`ZODE_API_KEY`** — the generic fallback.

`auth.json` is a flat map of provider id → key:

```json
{ "openrouter": "sk-or-...", "groq": "gsk_..." }
```

A provider with `key_env: []` (like `local`) needs no key and never asks for
one.

## 3. Model and effort

Model precedence:

1. `ZODE_MODEL`
2. `model` in `config.json`
3. the provider's `default_model` (only when the provider ships one)
4. the first free model in the provider's catalogue — zode asks rather than
   guessing a name that may have been retired

`/model` (or `ctrl+t`) opens the picker. It lists every model of every
connected provider, with its context window and whether it is free; the
keyboard (`↑↓`, `tab`, `enter`), the mouse (move to highlight, click to
choose) and the wheel (scroll) all work. Picking a model also adopts **its**
context window for the token budget (§4), unless `ZODE_CONTEXT_LIMIT` says
otherwise.

`ZODE_EFFORT` = `none | minimal | low | medium | high | xhigh | max`
(default `medium`), also `/effort`. It selects the reasoning rung the model
understands and, with it, the output ceiling (§5).

## 4. The token budget

Four numbers decide when the conversation gets compacted. They are separate on
purpose — "the model has 200k" is not the same statement as "keep the request
under 160k".

| Knob | Default | Meaning |
|---|---|---|
| `ZODE_CONTEXT_LIMIT` | *(unset)* | Overrides the context window. When set it **always** wins, because it exists for the case where the catalogue is wrong (a gateway that truncates, a plan with a smaller window). |
| model's own window | from the catalogue | Used when `ZODE_CONTEXT_LIMIT` is not set. The palette shows it (`free · 200k`), and choosing a model adopts it. |
| fallback window | `128000` | Used when neither of the above says anything. |
| `ZODE_TERSE_TOOLS` | unset | Use short tool schemas at startup (≈15% smaller request); `/style <terse-style>` still wins when set later. |
| `ZODE_VERBOSE_OUTPUT` | `compact` | `compact`: two-line tool timeline with real durations, diffs/reasoning folded (`Ctrl+R`, `/diff`, `alt+t` reveal them). `clean`: answer only. `1`: everything, including end-of-turn stats. |
| `ZODE_COMPACT_PCT` | `80` | The **budget**: this percentage of the window. Clamped to `10..95`. |
| `ZODE_COMPACT` | `elide` | What compaction may do when unset: `off`, `elide` (default), `full` (§ below). |
| `ZODE_COMPACT_BG_PCT` | window-based | "Warm" threshold: start the tier-2 summary in the background at this % of the window. |
| `ZODE_COMPACT_HOT_PCT` | window-based | "Hot" threshold: the request waits for the summary at this %. |
| `ZODE_RECENT_WINDOW` | `8` | Messages kept verbatim. Clamped to `2..200`. Counts **messages**, so one tool round can be several of them. |

The two tiers, applied until the request is under budget:

1. **Elide** (`elide`, `full`): old tool results over 256 bytes, outside the
   recent window, are replaced by a marker. No request, no tokens, and the
   session file keeps the original.
2. **Summarize** (`full` only): the oldest turns are replaced by one summary,
   produced by a single extra model call capped at 16 KB.

`off` does neither, and the provider will eventually reject the request for
being too long. Use it only when you explicitly want verbatim history and accept
the risk; the default `elide` keeps long sessions working without extra requests.

`/context` prints the numbers and **where each one came from**:

```
context [████████░░░░░░░░░░░░] ~41100 / 200000 tokens (20.6% of limit)
  system ~9800 · history ~31300 · 14 turns · budget 160000 (26% used)
  limit from: the model's own context window · elided this session: 3 tool results
  compaction: elide at 80% of the limit (ZODE_COMPACT)
```

`/compact [off|elide|full]` overrides `ZODE_COMPACT` for the session;
`/compact default` returns to the environment.

## 5. Output tokens

The provider is asked for a hard ceiling per request, never a length target:

| `ZODE_EFFORT` | Ceiling | Thinking budget (Anthropic) |
|---|---|---|
| `none`, `minimal` | 16 384 | 0 / 1 024 |
| `low`, `medium` | 32 768 | 4 096 / 8 192 |
| `high`, `xhigh`, `max` | 65 536 | 16 384 / 24 576 |

Two things can lower it, and neither can raise it:

- the provider's own `max_output_tokens` (NVIDIA NIM documents per-model
  maxima as low as 4 096);
- `ZODE_MAX_OUTPUT_TOKENS` — your ceiling, for an account with a tighter
  limit than the provider publishes.

The smallest of the three wins.

## 6. Tool output and stored results

| Variable | Default | Meaning |
|---|---|---|
| `ZODE_MAX_TOOL_OUTPUT` | `1M` | Byte cap for one tool's output. Bare numbers and `K` / `M` / `G`. Hard-capped at `10M`. |
| `ZODE_MAX_TOOL_OUTPUT` (see above) drives the runtime caps in `src/lib/resultcap.zig`: a single result over 50,000 chars is spilled to a recoverable file, with a 200,000-char per-message budget. Those four limits are compile-time constants — the old env names below did not exist and were removed from this table. |

Lowering `ZODE_MAX_TOOL_OUTPUT` is the cheapest way to cut tokens on a noisy
project: a `grep` that dumps 4 MB is the bulk of the next request.

## 7. Iterations and subagents

| Variable | Default | Meaning |
|---|---|---|
| `ZODE_MAX_ITER` | `12` | Tool/answer iterations per turn. Clamped to `4..200`. `/bench` reports the percentage of turns that hit it — 0% means it could be lowered, 30% means real tasks are being cut. |
| `ZODE_GOAL_MAX` | `max(ZODE_MAX_ITER * 3, 60)` | The hard ceiling a `/goal` turn may reach. |
| `ZODE_TASK_PARALLEL` | `3` | Subagent requests in flight at once. `/task-parallel [1..8|auto]` overrides it for the session. |
| `ZODE_PIPELINE` | `auto` | `auto` runs the staged task pipeline on code/install tasks (evidence → implement → tester → verify → review). `off` never auto-starts it (`/pipeline <task>` still works). `always` runs it for every top-level turn. Artifacts land in `.zode/pipeline/<id>/`. The harness runs the test suite itself (see the `testplan` table: zig/npm/cargo/go/pytest/mix/bundler) and the Tester/Implementer can never delete or weaken an existing test — the harness re-hashes them and stops the run. Say "omit tests" / "omit review" in the task to skip those stages. |

Subagents run at effort `low` on a throwaway 24k window. Where they run is set
by `/submodel`, then `subagent_provider` / `subagent_model` in `config.json`,
then `ZODE_SUBAGENT_PROVIDER` / `ZODE_SUBAGENT_MODEL`. Nothing set means they
follow the main turn.

## 8. `config.json`

Everything is optional; an empty `{}` is valid.

The `settings` object also accepts `mode`: `interactive` (default) or `auto`.

`settings.statusline` replaces the footer's right group with your own line:

```json
{ "settings": { "statusline": "{model} · ctx {context} · {queue}q · {cwd}" } }
```

Placeholders: `{model}` `{mode}` `{context}` `{tokens}` `{limit}` `{queue}`
`{session}` `{cwd}` `{view}` `{effort}` `{cost}`. `{{` and `}}` are literal braces, and
an unknown placeholder stays literal so a typo is visible. `/statusline
<template>` sets it for the session and `/statusline off` restores the
built-in segments.

It can also be a COMMAND, whose first stdout line wins over the template (a
`template` field is the fallback while it has not run yet):

```json
{ "settings": { "statusline": { "command": "git -C \"$ZODE_CWD\" branch --show-current" } } }
```

The command runs through `sh -c` on a detached thread, at most every 2 s and
bounded to 1 s, so a slow script can never freeze the UI. It gets the process
environment plus `ZODE_MODEL`, `ZODE_MODE`, `ZODE_CTX_TOKENS`, `ZODE_CTX_PCT`,
`ZODE_QUEUE`, `ZODE_CWD` and `ZODE_SESSION`. Control bytes are stripped and the
line is capped at 256 bytes. `/statusline cmd <shell>` sets it live.

```json
{
  "provider": "my-vllm",
  "model": "qwen3-coder",
  "subagent_provider": "groq",
  "subagent_model": "llama-3.3-70b-versatile",

  "providers": [
    {
      "id": "my-vllm",
      "name": "vLLM local",
      "base_url": "http://localhost:8000/v1",
      "models_url": "http://localhost:8000/v1/models",
      "key_env": "MY_VLLM_KEY",
      "default_model": "qwen3-coder",
      "max_output_tokens": 16384,
      "preferred_models": ["qwen3-coder", "qwen3-32b"],
      "kind": "openai"
    }
  ],

  "lsp_servers": [
    {
      "name": "my-zls",
      "language_id": "zig",
      "command": ["my-lsp", "--stdio"],
      "extensions": [".zig", ".zon"]
    }
  ],

  "mcp_servers": [
    {
      "name": "github",
      "command": ["npx", "-y", "server-github"],
      "env": { "GITHUB_TOKEN": "..." }
    }
  ]
}
```

Notes that save an afternoon:

- `id` must not collide with a compiled provider — those win.
- `base_url` is mandatory; a provider without it is skipped, not fatal.
- `kind: "anthropic"` switches that provider to the Messages API (and to the
  `x-api-key` header for its catalogue).
- `key_env` accepts a string or an array of strings, tried in order.
- `mcp_servers` is **user-level only**. A stdio server is a program: a project
  that could choose one would be remote code execution with your credentials.
  An **HTTP server** is configured with `"url": "https://…/mcp"` instead of
  `command`; zode POSTs JSON-RPC to it and reads plain JSON or SSE `data:` lines.
  The MCP tool exposes `resources`, `read_resource`, `prompts` and `get_prompt`
  alongside `search`/`list`/`call`.
- A malformed entry is skipped, never fatal: one bad row must not take the
  working provider down with it.

## 9. Permissions

Two files, same rule format:

- `.zode/permissions.json` — project rules (travels with the repo)
- `~/.config/zode/permissions.json` — your rules

```json
{
  "rules": [
    "Write(.vscode/**) deny",
    "Bash(npm test) allow",
    { "tool": "Bash", "pattern": "git push*", "action": "ask" }
  ]
}
```

Grammar: `Tool(pattern) action`, where the pattern is a glob over the path (file
tools) or the command (`bash`), `*` also matches `/`, and the action is
`allow` (the default), `deny` or `ask`.

Precedence: `local` (this session) > `project` > `user` > `policy` (built-in).
A `deny` beats any `allow` from any source; within one file the last match
wins. Permission modes (`shift+tab`, `/mode`) sit above all of it: `bypass`
(`/yolo`) asks nothing, `plan` refuses every write.

The user file also carries the ANSWERS from the permission dialog, which is a
separate mechanism (`/allowlist` lists them):

```json
{ "tools": ["write", "bash"], "bash": ["git status", "npm test"], "rules": [] }
```

A bare JSON array is read as the old `tools` list. The `bash` entries are
command PREFIXES, so `rm -rf /` never rides on a `git status` allowance.
`/permissions` prints the rules in force and which file each one came from.

## 10. Sessions

Sessions are append-only JSONL in `./sessions/zode-<id>.jsonl`; lines of 512
bytes or more are DEFLATE-compressed (level 9) and base64-encoded. Compaction
never touches them: what the wire drops, the file keeps.

| Variable | Meaning |
|---|---|
| `ZODE_SESSIONS_DIR` | Put sessions somewhere else (absolute path) |
| `ZODE_RESUME=1` | Resume the most recent session at startup (`--resume` does the same) |
| `ZODE_REMOTE_URL` | Base URL of a remote session endpoint for `/remote` (http(s), no embedded credentials) |
| `ZODE_REMOTE_TOKEN` | Optional bearer token sent to the remote endpoint; never printed by `/remote` |

The reference server lives in `tools/remote_server.py` and implements the
minimal `GET /sessions`, `GET /sessions/<id>`, `PUT /sessions/<id>` contract.

## 11. Automation and diagnostics

| Variable | Default | Meaning |
|---|---|---|
| `ZODE_AUTO_CHECK` | `1` | Typecheck after edits (`check` tool) |
| `ZODE_WATCH` | `1` | Hot reload between turns: an idle poll notices external edits within ~1s and invalidates cached reads (`/watch` shows and pauses it) |
| `ZODE_ANALYTICS` | `off` | Internal analytics sink: `memory` (counters for `/bench`) or `jsonl` (local event file, see `ZODE_ANALYTICS_FILE`); unset/off collects nothing |
| `ZODE_ANALYTICS_FILE` | cache dir `/zode/analytics.jsonl` | Where the `jsonl` sink writes |
| `ZODE_EXIT_TESTS` | goal/plan turns | Require the project's test suite over the current files before a turn may end (`0` never, `1` always) |
| `ZODE_REVIEW_GATE` | goal/plan turns | Require an independent review subagent's verdict before a turn may end (`0` never, `1` always) |
| `ZODE_MEMORY_EXTRACT` | `1` | Best-effort extraction of durable facts after a turn; `0` disables it |
| `ZODE_LSP_INIT_TIMEOUT_MS` | `30000` | How long to wait for a language server's `initialize` |
| `ZODE_TERM_QUERY_MS` | vaxis default | Terminal capability query timeout; `0` leaves vaxis's own default |
| `ZODE_AUTH_MASTER_KEY` | *(unset)* | Base64 master key for encrypted `auth.json` (advanced) |
| `ZODE_AUTH_PASSPHRASE` | *(unset)* | Passphrase for the protected master key (advanced) |
| `ZODE_AUTO_BG` | `1` | Move known-slow verifications to the background |
| `ZODE_YES` | `0` | Autoconfirm destructive commands (the TUI answer, not `/yolo`) |
| `ZODE_FREE_AUTO` | `0` | Start in free-model rotation (`/free-auto`) |
| `ZODE_CHEAP_TURN` | `0` | Route calm main turns to a small model |
| `ZODE_CHEAP_MODEL` | provider default | Which model that router uses |
| `ZODE_WEB_ALLOW_LOCAL` | `0` | Let `web_fetch` reach loopback and private ranges |
| `ZODE_BRAVE_KEY` | *(unset)* | Real search index for `web_search` instead of the free chain |
| `ZODE_NO_SELF_UPDATE` | `0` | Disable the update check |
| `ZODE_HTTP_TIMEOUT_MS` | `60000` | Bound for each network operation in an HTTP request (provider, models, MCP, remote sessions). `0` disables the bound; max 600000. Update-check traffic always uses 5000 ms. |
| `ZODE_AUTO_UPDATE` | `0` | Install updates without asking |
| `ZODE_UPDATE_CHANNEL` | `stable` | `beta` follows the newest prerelease; `stable` never installs one |
| `ZODE_DALTONIZED` | `0` | Colour-blind-safe theme |
| `ZODE_NOTIFY` | `auto` | Terminal notification when a turn ends while the window is unfocused; `off`/`0` disables it |
| `ZODE_TUI_HISTORY_MAX` | *(unset)* | Byte cap (K/M/G) for the in-memory transcript; the oldest paragraphs leave the VIEW, the session file keeps them |
| `ZODE_NERD_ICONS` | `auto` (on) | Nerd Font language icon in code block chips. The label is always shown; set `0`/`off` if your font lacks Nerd Font glyphs. |
| `ZODE_LSP_TIMEOUT_MS` | built-in | LSP request timeout |
| `ZODE_DBG_ERR` | `0` | Verbose error output |
| `ZODE_CORE_DUMP` | `0` | Opt in to a kernel core dump on crash (see below) |
| `ZODE_LOOP_V2` | `1` | Task-scoped loop (budget ladder + completion contract); `0` restores old wall |
| `ZODE_LOOP_MAX` | `max(3*soft,60)` | Hard wall for ordinary turns (soft..400) |
| `ZODE_LOOP_GRANT` | `soft` | Iterations granted per extension |
| `ZODE_LOOP_EXTENSIONS` | `3` | Max extensions per turn |
| `ZODE_TURN_BUDGET_USD` | *(unset)* | Declared per-turn USD ceiling. The footer shows spent/ceiling while it runs; hitting it ends the turn with a closing summary that names the budget. Only priced tokens count: a model with no published price spends 0 here and the ceiling stays inert |
| `ZODE_TURN_DEADLINE_S` | *(unset)* | Declared per-turn wall-clock limit in seconds. The footer shows the time left; passing it ends the turn like the budget above |
| `ZODE_COST_NOTICE_USD` | `5` | Once per session, when the priced session total first reaches this amount, a notice names the spend and points at `/cost` and `/usage`. `0` or a malformed value disables it. Unpriced models total 0 and never trip it |
| `ZODE_TOKEN_BUDGET` | *(unset)* | Declared per-turn OUTPUT-token budget for the continuation curve (below 90% nudges onward; three bought-nothing continuations stop named as budget). Works for unpriced/free models, where the USD curve is inert. The checkpoint nudge names spend against it |
| `ZODE_IDLE_CLEAR_MIN` | `60` | Minutes idle since the last turn ended before old tool results (all but the most recent five) are elided before the next request — the provider cache is cold anyway. `0` or a malformed value disables it |
| `ZODE_GHOST` | *(unset)* | Set `0` to disable the composer's ghost completion (the dim continuation from prompt history; → accepts it) |

`ZODE_CORE_DUMP` — opt in to a real kernel core dump (`$ coredumpctl list`, `coredumpctl debug <pid>`). Off by default because a core carries the whole heap: `auth.json`, tokens, the palette buffer and whatever the environment holds would land under `/var/lib/systemd/coredump`. When it is `1`, zode leaves the process dumpable (`PR_SET_DUMPABLE` stays at its default) and raises `RLIMIT_CORE` to the hard limit (an `ulimit -c 0` from the launching shell would otherwise swallow it silently). Use it while hunting a specific crash and unset it afterwards; `/tmp/zode-crash.log` (pid/pc + frames, or the panic's frames) is the secret-free alternative and is always written.

To check that what you set is what is being used:

| Command | Answers |
|---|---|
| `/context` | Window, budget, source of the limit, compaction mode |
| `/cache` | Prompt-cache hit rate, with evidence |
| `/cost` | What this session has cost, per model |
| `/bench` | Iterations, TTFT, tokens/s, how often the limit was hit |
| `/providers` | Which providers have a key, which is active |
| `zode --models` | The catalogue of the active provider, headless |
| `zode --version` | The build you are running |
