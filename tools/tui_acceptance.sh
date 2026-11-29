#!/usr/bin/env bash
# Per-surface acceptance gates. A scene passes only when its REQUIRED markers
# are present in the REAL drawFn output, not merely when it renders without an
# error. This is the measurable counterpart of docs/TUI-QUALITY-AUDIT.md.
set -u

fail=0
scene_text() {
    zig build ui-frame -Drun-args="$1 100 30" 2>&1 | sed -r 's/\x1B\[[0-9;]*[mK]//g'
}

accept() {
    local scene="$1"
    shift
    local text
    text="$(scene_text "$scene")"
    local missing=""
    for marker in "$@"; do
        if ! printf '%s' "$text" | grep -Fq -- "$marker"; then
            missing="$missing [$marker]"
        fi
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
accept review       "Ctrl+F find" "Ln 8/25"
accept find         "parse(" "matches"
accept board        "FILE INTELLIGENCE" "review queue"
accept bigwrite     "diff preview" "+86"
accept ask          "Type your own answer" "Waiting"
accept perm         "Permission required" "Deny"
accept palette      "1/9" "esc close"
accept config       "Esc: close"

exit "$fail"
