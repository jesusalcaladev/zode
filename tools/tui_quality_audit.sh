#!/usr/bin/env bash
# Reproducible TUI quality gate. Prints PASS/FAIL per check; never claims a
# quality level that is not backed by a command.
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

scenes="welcome turn reasoning tools compact listening watch errors batch stream running bash diff review find board bigwrite ask perm palette models config config-style config-agents plan long scroll"
scene_fail=0
for scene in $scenes; do
    if ! zig build ui-frame -Drun-args="$scene 100 30" >/tmp/zode-audit-last.log 2>&1; then
        echo "scene $scene: FAIL"
        scene_fail=1
    fi
done
if [ "$scene_fail" -eq 0 ]; then
    echo "ui-frame scenes ($(echo $scenes | wc -w)): PASS"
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
