# TUI surface checklist

A surface is "done" when it has structured state, a compact fallback, a
`drawTest` assertion and a `ui-frame` scene. This is an audit, not a roadmap:
it records the evidence that exists for each surface so a missing one is
visible instead of assumed.

| Surface | Structured state | `drawTest` evidence | `ui-frame` scene | Status |
| --- | --- | --- | --- | --- |
| Composer / input | `Editor`, draft images, vim mode | `input:` family (wrap, cap, cursor, accent) | `welcome`, `turn`, `running` | done |
| Paste pills | `paste_blocks`, expansion at submit | `paste:` family (pill, undo, cap) | `pill` | done |
| Pill viewer | `pill_view_*`, `pill_view_copied`, find state | `paste: … opens the read-only viewer`, `paste: the viewer copies … expands …`, `paste: the viewer finds lines …` | `pillview`, `pillcopy`, `pillfind` | done |
| Composer selection | `Editor.sel_anchor`, `selectionRange`, `input_selecting` | `selection:` editor tests, `input: … painted selection …`, `input: a mouse drag …` | `select`, `dragsel` | done |
| Queue editor | `queue_view_items`, `queue_edit_ctx` | `queue editor:` test | `queue` | done |
| Transcript | `paras`, `PLine`, scroll anchor | `history:`, `scroll:` family | `turn`, `long`, `scroll` | done |
| Tool timeline | `ToolRun`, `ToolMemo`, result verdict | `render: tool blocks…`, `per-call collapse…`, `compact output…` | `tools`, `compact`, `batch`, `running` | done |
| Tool errors | `ok` verdict → `error_msg` | `tool summary: the failure marker…`, `clean output still shows failed tools…` | `errors` | done |
| Reasoning | `reasoning_expanded`, atomic char count | `reasoning:` family | `reasoning` | done |
| Diffs (timeline + preview) | `pushDiffLang`, fold state | `diff:`, `file diff:`, `diff viewer:` family | `diff`, `bigwrite` | done |
| File cards | `file_intel`, `FileIntelEntry` | `file diff: emits a compact file change card…`, `file board:` family | `board`, `review` | done |
| File editor / board | `file_ed_*`, `file_board_*` | `file editor:` + `file board:` family, incl. hit-offsets and painted highlight | `review`, `find`, `board` | done |
| Ask / question dialog | ask state, options | `ask:` family in `tui_tests.zig` | `ask` | done (English sample text, no duplicate option) |
| Permission dialog | runtime verdict + rule | `permissions:` family | `perm` (sets `perm_active`, shows rule + 4 options) | done |
| Palette / pickers | `Palette`, `PickerItem` | palette and picker tests in `src/palette.zig` | `palette`, `models`, `Session`, `Providers`, `Connect`, `Suggested`, `Model` | done |
| Settings | `configmenu` sections | `settings: the screen shows sections…` | `config`, `config-style`, `config-agents` | done |
| Search | transcript `search_matches`, editor `file_ed_search_hits` | `search:` family, `file editor: Ctrl+F…`, `Ctrl+I…` | `scroll`, `find` | done |
| Notifications / toasts | `Notification.tone`, bounded queue | `toast:`, `chrome:`, `notification` tests | visible in `compact`, `errors` | done |
| Shell (`!cmd`) | `ShellOut`, session writer | `shell output: a !cmd…` | covered by `compact` timeline | done |
| Listening (bg tasks / subagents) | `listening.Registry` on `Model` | pure tests, `listen:` tool, end-to-end bg/subagent drains, `/listening view\|clear`, `Ctrl+K`, footer chip with age | `listening`, `watch` | done |
| Footer / mascot | `Activity`, animator | `footer:`, mascot family | all scenes | done |

## Validation commands

```
zig build test
zig build memaudit
python3 tools/pty_smoke.py
zig build ui-frame -Drun-args='<scene> 100 30'
```
