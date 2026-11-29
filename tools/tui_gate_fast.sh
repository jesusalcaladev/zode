#!/usr/bin/env bash
# Fast daily gate: reuses cached binaries, runs only the 2s acceptance matrix
# and the binary-size guard. The full gate (with pty_smoke) is still
# tools/tui_quality_audit.sh for release checks.
set -u
fail=0
if zig build >/tmp/zode-fast-gate.log 2>&1; then
    echo "zig build: PASS"
else
    echo "zig build: FAIL"
    tail -20 /tmp/zode-fast-gate.log
    fail=1
fi
if [ "$fail" -eq 0 ]; then
    ./tools/tui_acceptance.sh || fail=1
fi
size=$(stat -c %s zig-out/bin/zode 2>/dev/null || echo 0)
if [ "$size" -le 3400000 ]; then
    echo "binary size ($((size / 1024 / 1024))M): PASS"
else
    echo "binary size: FAIL ($size bytes)"
    fail=1
fi
exit "$fail"
