#!/usr/bin/env bash
# Fast per-surface acceptance gates. `zig-out/bin/ui_frame` is installed by
# `zig build`, so no scene triggers a rebuild.
set -u

fail=0
ui=$(pwd)/zig-out/bin/ui_frame

accept() {
    local scene="$1"
    shift
    if [ ! -x "$ui" ]; then
        echo "ui_frame binary missing: run zig build first"
        exit 1
    fi
    local text
    text="$("$ui" "$scene" 100 30 2>&1 | sed -r 's/\x1B\[[0-9;]*[mK]//g')"
    local missing=""
    for marker in "$@"; do
        printf '%s' "$text" | grep -Fq -- "$marker" || missing="$missing [$marker]"
    done
    if [ -z "$missing" ]; then
        echo "$scene: PASS"
    else
        echo "$scene: FAIL missing:$missing"
        fail=1
    fi
}

accept welcome      "Ask anything" "Ready"
accept turn         "Read(src/lib/theme.zig)" "Ask anything"
accept tools        "Grep" "Read"
accept compact      "12.4s" "Ask anything"
accept listening    "waiting" "Listening to"
accept watch        "LISTENING" "task 7" "subagent 3"
accept errors       "Provider key rejected" "exit 1" "✗"
accept batch        "3 tools in parallel" "3 matches"
accept stream       "Streaming"
accept running      "running"
accept bash         "zig build test"
accept diff         "@@ -1,3 +1,4 @@" "+pub const ink"
accept review       "Ctrl+D del line" "Ln 8/25"
accept find         "parse(" "matches"
accept board        "FILE INTELLIGENCE" "review queue"
accept bigwrite     "diff preview" "+86"
accept ask          "Type your own answer" "Waiting"
accept perm         "Permission required" "Deny"
accept palette      "1/9" "esc close"
accept config       "Esc: close"

exit "$fail"
