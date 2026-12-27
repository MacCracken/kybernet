#!/usr/bin/env bash
# scripts/ci-gate.sh — run a boot gate in CI and print what failed as annotations. (1.13.0)
#
#   bash scripts/ci-gate.sh qemu/boot-test.sh "$KERNEL" 60
#
# A step's log needs a GitHub login to read, and an annotation does not. So the gate's FAIL
# and ERROR lines are printed again as annotations. A gate that ended before its last line,
# killed or stopped by an error of its own, gets one that says so, with the end of its log.
#
# ⚠ GitHub keeps the first ten of a step and drops the rest. So a boot that did not end
# comes first, then a gate that did not, and when there are more than ten lines, one
# annotation holds several (%0A is a line break in it). It reads one at the start of a line
# only, so each begins with a line break: a gate can be cut off in the middle of a line. The
# exit status is the gate's.
set -uo pipefail
log="$(mktemp "${RUNNER_TEMP:-/tmp}/kybernet-gate.XXXXXX")"
bash "$@" 2>&1 | tee "$log"
rc=${PIPESTATUS[0]}
{
    grep -aE '^ *(FAIL|ERROR):' "$log"
    if ! grep -aqE '^=== [A-Z0-9 -]+: (OK|FAIL) ' "$log"; then
        echo "the gate ended before its last line, with exit status $rc. Its log ends:"
        tail -n 12 "$log" | sed 's/^/\x01/'
    fi
} | tr -d '\r' | sed -e 's/%/%25/g' -e 's/^ *//' | awk '
    /^\001/ { sub(/^\001/, "%0A"); stop = stop $0; next }
    /the boot did not end within/ { line[n++] = $0; next }
    /^the gate ended before its last line/ { stop = $0; next }
    { rest[m++] = $0 }
    END {
        if (stop != "") line[n++] = stop
        for (i = 0; i < m; i++) line[n++] = rest[i]
        each = int((n + 9) / 10)
        for (i = 0; i < n; i++)
            printf "%s%s", i % each ? "%0A" : "\n::error::", line[i]
        if (n) print ""
    }'
rm -f "$log"
exit "$rc"
