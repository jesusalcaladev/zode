#!/usr/bin/env bash
# Fast reproducible TUI quality gate. Compiles once, then uses the installed
# ui_frame binary for every scene instead of rebuilding 27 times.
set -u

fail=0
check() {
    local name="$1"
    shift
    if "$@" >/tmp/zode-audit-last.log 2>&1; then
        echo "$name: PASS"
    else
        echo "$name: FAIL"
        tail -20 /tmp/zode-audit-last.log
        fail=1
    fi
}

check "zig build" zig build
check "zig build test" zig build test
check "zig build memaudit" zig build memaudit
check "tools/pty_smoke.py" python3 tools/pty_smoke.py

ui=$(pwd)/zig-out/bin/ui_frame
scenes="welcome turn reasoning tools compact listening watch errors batch stream running bash diff review find board bigwrite ask perm palette models config config-style config-agents plan long scroll"
scene_fail=0
count=0
if [ -x "$ui" ]; then
    for scene in $scenes; do
        count=$((count + 1))
        if ! "$ui" "$scene" 100 30 >/tmp/zode-audit-last.log 2>&1; then
            echo "scene $scene: FAIL"
            scene_fail=1
        fi
    done
else
    echo "ui_frame binary missing"
    scene_fail=1
fi
if [ "$scene_fail" -eq 0 ]; then
    echo "ui-frame scenes ($count): PASS"
else
    fail=1
fi

size=$(stat -c %s zig-out/bin/zode 2>/dev/null || echo 0)
if [ "$size" -le 3400000 ]; then
    echo "binary size ($((size / 1024 / 1024))M): PASS"
else
    echo "binary size: FAIL ($size bytes)"
    fail=1
fi

exit "$fail"
