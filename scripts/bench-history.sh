#!/usr/bin/env bash
# bench-history.sh — run the microbenchmark suite, append per-benchmark
# ns/op to a CSV history, and flag regressions vs the previous run.
#
# Mandatory release gate (see CLAUDE.md "Benchmarks" rule): run on every
# version bump and review the deltas before cutting. Exits non-zero if any
# benchmark regressed by >= REGRESS_PCT vs its previous recorded value.
#
# ⚠ THIS GATE MUST WORK ON A BUSY MACHINE. It compared raw absolute ns/op
# against the previous run until 1.6.1, which made it unusable on a box doing
# anything else: at load average 24, three consecutive runs reported 52, then
# 21, then 51 regressions — on primitives the release had not touched
# (strlen(52 chars) +144%, getpid +70%, memcpy +40%). A gate that only passes
# on an idle machine is not a gate, it is a request to stop working.
#
# Two mechanisms fix that, and neither asks anything of the operator:
#
#   1. BEST OF N RUNS (RUNS, default 3). Contention only ever ADDS time, so
#      the minimum across runs is the closest estimate of the true cost and
#      is far more robust than a mean. A transient spike no longer decides a
#      release.
#
#   2. NORMALISATION against `_calibration (reference loop)`, a fixed integer
#      loop in src/bench.cyr that touches no kybernet code, no allocator and
#      no syscall. The ratio calibration_now / calibration_then estimates how
#      much slower this box is than the one that recorded history. Every
#      comparison is scaled by it, so a uniformly slower machine flags nothing
#      and a genuine regression still does.
#
# ⚠ THAT IS ONLY AN ESTIMATE, SO THE HISTORY COMPARISON FLAGS AND A SAME-MACHINE
# A/B DECIDES. 1.8.2. The history row usually came from another machine, and no
# one figure scales every benchmark across machines: 1.8.2's first CI run had
# syscalls 2x faster than the dev box and ALU work slower. The reference is not
# even stable on one machine. Interleaved on one box, `_calibration` read 117-120
# on the 1.8.1 binary and 133-137 on 1.8.2's, a 14% move from unrelated code
# changing its address (fixed at 1.8.3 for kybernet's own changes; a dep or
# toolchain bump can still move it). That run failed on two benchmarks that a direct comparison
# showed unchanged (timerspec_new 17 vs 17, capability_set 224 vs 225).
#
# So a flag is a question, and `_ab_gate` below answers it: build the previous
# tag, run it and this tree in turn on THIS machine, and compare the two directly.
# No reference, no history row, nothing to scale. If that comparison cannot run,
# the gate FAILS with the reason (standing rule 32): a flag is cleared only by
# evidence. It needs tags in the checkout, so CI fetches them.
#
# Each tree is built by the cyrius IT pins (1.13.0), so a toolchain move is part of
# what is compared: its cost, if it has one, is confirmed like any other. Until then
# two pins were refused and every flag stood, on whatever machine, so a release that
# moved the pin could not pass this gate in CI. A pin that is not installed is
# installed beside the active one.
#
# Raw (unscaled) ns/op is what goes into the CSV — the history stays a record
# of what was actually measured, and the scale is recomputed from the stored
# calibration row on every run.
#
# Usage:
#   ./scripts/bench-history.sh                  # default benches/history.csv
#   ./scripts/bench-history.sh results.csv      # custom output file
#   REGRESS_PCT=20 ./scripts/bench-history.sh   # custom threshold (default 15)
#   RUNS=5 ./scripts/bench-history.sh           # more repetitions (default 3)
#   NO_NORMALISE=1 ./scripts/bench-history.sh   # compare raw ns (old behaviour)
#   AB_ROUNDS=8 ./scripts/bench-history.sh      # A/B rounds on a flag (default 5)
#   BENCH_AB_BASE=1.8.1 ./scripts/bench-history.sh  # A/B base (default: previous tag)

set -euo pipefail

HISTORY_FILE="${1:-benches/history.csv}"
REGRESS_PCT="${REGRESS_PCT:-15}"
AB_ROUNDS="${AB_ROUNDS:-5}"
# Minimum absolute ns/op change for a percentage regression to count.
# See the noise-floor note at the comparison below. 1.5.1.
MIN_DELTA_NS="${MIN_DELTA_NS:-3}"
# Below this cost, a percentage threshold is finer than the measurement.
# `cyrius bench` reports WHOLE nanoseconds, so one quantisation step at
# 8 ns/op is 12.5% and at 3 ns/op is 33% — a 15% gate on such a benchmark
# fires on the smallest representable change. Benchmarks under this figure
# are gated on absolute nanoseconds only (TINY_DELTA_NS), never on percent.
TINY_NS="${TINY_NS:-20}"
TINY_DELTA_NS="${TINY_DELTA_NS:-5}"
RUNS="${RUNS:-3}"

# ⚠ LAYOUT-SENSITIVE BENCHMARKS: REPORTED, NOT GATED. 1.6.14.
#
# `strlen(52 chars)` left this list at 1.9.0: a literal sweep showed its cost was
# its input's alignment, period 8 bytes, so src/bench.cyr feeds it an aligned copy.
# Reach for that kind of fix first. What is left here is `is_mounted`.
#
# These measured where the LINKER put things, not what the code does, and
# that was demonstrated rather than assumed. Experiment, on one box, one
# binary, with `cyrius bench` directly rather than through this script:
# inserting a purely INERT BSS pad into src/bench.cyr — an array nothing reads,
# nothing writes and nothing calls — moved `strlen(52 chars)` from 46 to 63
# ns/op at 32 slots and back to 46 at 48 slots. A +37% swing from code that
# does not execute is larger than any "regression" this gate has ever flagged
# on either of them.
#
# Corroborating: 1.6.14 measured 45/50/46 ns against 1.6.13's 31/32/32 on the
# same box, minutes apart, while touching neither `strlen` nor `mount.cyr`; the
# benchmark's string literal had moved 4,740 bytes and changed alignment (mod8
# 5 -> 1). And shrinking one unrelated 16 KiB BSS buffer, with every other
# change in place, made `is_mounted`'s flag vanish on its own.
#
# This is the third intervention on `is_mounted` (1.6.1 host mount table,
# 1.6.8 unexplained +12.6%) and the second on `strlen(52 chars)` (1.6.3, filed
# unexplained). roadmap.md asked for exactly this decision: make them
# layout-insensitive, or accept they are not gateable and exempt them WITH THE
# REASON STATED. Both were exempted here, for the reason above; `strlen` has
# been gated again since 1.9.0, so one name is left.
#
# ⚠ THE EXEMPTION IS NARROW AND MUST STAY NARROW. The raw ns/op still goes to
# the CSV, the benchmark is still COUNTED (so deleting it still fails the
# suite-shrank check), and a rise the gate would flag is printed as `layout`
# instead. This is not a general escape hatch: adding a name here needs the
# same inert-padding experiment, in the commit that adds it.
LAYOUT_SENSITIVE="is_mounted(/proc, 2KiB fixed table)"

_is_layout_sensitive() {
    grep -qxF "$1" <<< "$LAYOUT_SENSITIVE"
}
CALIB_NAME="_calibration (reference loop)"

# ⚠ A SECOND REFERENCE, FOR SYSCALL-BOUND BENCHMARKS.
#
# `_calibration` is fixed integer arithmetic — pure ALU, entirely in L1. A
# syscall benchmark spends most of its time in the kernel, where the cost is
# dominated by entry/exit and the host's mitigation settings (KPTI, retpoline,
# nested virt), none of which the ALU loop feels. So the two scale DIFFERENTLY
# with machine conditions, and normalising one against the other is the "gate
# measures the machine" defect (rule 37) in its subtlest form.
#
# Observed at 1.6.8, and it cost a release cycle: the box quietened between two
# runs, `_calibration` fell 128 -> 114 (-11%), and eleven benchmarks were
# flagged as >= 15% regressions — several with IDENTICAL raw values
# (`alloc(4 sizes burst): 38 -> 38 ns/op (+15%)`). None of them lived in a file
# the release had touched. The ALU loop had simply sped up more than they did,
# so they "should" have been faster and were judged against that.
#
# `getpid` is the reference for the syscall-bound set: it is the cheapest
# possible real syscall, so it tracks entry/exit cost and nothing else. Names
# are matched exactly; a benchmark not in the list keeps the ALU reference.
CALIB_SYS_NAME="getpid"
_is_syscall_bound() {
    case "$1" in
        "getpid"|"getuid"|"is_root"|"drop_caps(non-root err)"|\
        "secure_pre_exec(non-root)"|"set_no_new_privs"|\
        "epoll(new+add+close)"|"epoll_wait(timeout=0)"|"timer_new+close"|\
        "klog_sim(3 writes)"|"klog2_sim(4 writes)") return 0 ;;
        *) return 1 ;;
    esac
}
TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")
BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")

# Locate the cyrius toolchain
CYRB="${CYRB:-}"
if [ -z "$CYRB" ]; then
    if command -v cyrius >/dev/null 2>&1; then CYRB=cyrius
    elif [ -x "$HOME/.cyrius/bin/cyrius" ]; then CYRB="$HOME/.cyrius/bin/cyrius"
    else echo "ERROR: cyrius not found"; exit 1; fi
fi

mkdir -p "$(dirname "$HISTORY_FILE")"
if [ ! -f "$HISTORY_FILE" ]; then
    echo "timestamp,commit,branch,benchmark,ns_per_op" > "$HISTORY_FILE"
fi

echo "kybernet benchmarks — commit ${COMMIT} (${BRANCH}) @ ${TIMESTAMP}"
echo "regression threshold: +${REGRESS_PCT}% vs previous run"

# Reduce contention where the tools exist. Both are best-effort: `nice` needs
# no privilege to LOWER priority but this raises it, and `taskset` pins to one
# CPU so the scheduler stops migrating us between cores mid-measurement.
#
# ⚠ PROBE, don't just check for the binary. `nice -n -5` is a NEGATIVE nice
# value: it needs CAP_SYS_NICE, and an unprivileged user gets EPERM. `command
# -v nice` succeeds anyway, so the runner was built as `nice -n -5 taskset -c 0
# cyrius`, the whole invocation failed on a CI runner, and _bench_once's `||`
# fell back to bare "$CYRB" — silently dropping TASKSET as well. So on exactly
# the machine that needed CPU pinning most, the benchmarks ran unpinned and
# nothing said so. Probe each wrapper for real, and report what was applied.
RUNNER=("$CYRB")
NICE_APPLIED=no
PIN_APPLIED=no
if command -v taskset >/dev/null 2>&1 && taskset -c 0 true 2>/dev/null; then
    RUNNER=(taskset -c 0 "${RUNNER[@]}"); PIN_APPLIED=yes
fi
if command -v nice >/dev/null 2>&1 && nice -n -5 true 2>/dev/null; then
    RUNNER=(nice -n -5 "${RUNNER[@]}"); NICE_APPLIED=yes
fi
echo "runner: cpu-pinned=${PIN_APPLIED} elevated-priority=${NICE_APPLIED}"
_bench_once() {
    "${RUNNER[@]}" bench src/bench.cyr 2>/dev/null || "$CYRB" bench src/bench.cyr 2>&1
}

# Best of RUNS: contention only adds time, so the minimum is the closest
# estimate of the true cost. Accumulate per-benchmark minima in a temp file.
AB_DIR=""
MINS=$(mktemp); trap 'rm -rf "$MINS" ${AB_DIR:+"$AB_DIR"}' EXIT
echo "taking the best of ${RUNS} run(s) — contention only ever adds time"
BENCH_OUTPUT=""
for _r in $(seq 1 "$RUNS"); do
    RUN_OUT=$(_bench_once)
    [ -z "$BENCH_OUTPUT" ] && BENCH_OUTPUT="$RUN_OUT"
    printf '%s\n' "$RUN_OUT" | while IFS= read -r l; do
        case "$l" in
            *" ns/op"*)
                nm=$(printf '%s' "$l" | sed -E 's/^[[:space:]]*//; s/:[[:space:]]*[0-9]+ ns\/op.*$//')
                v=$(printf '%s' "$l" | sed -E 's/.*:[[:space:]]*([0-9]+) ns\/op.*$/\1/')
                [ -z "$nm" ] && continue
                printf '%s\t%s\n' "$v" "$nm" >> "$MINS"
                ;;
        esac
    done
done
# Collapse to the minimum per benchmark name.
BEST=$(sort -t"$(printf '\t')" -k2,2 -k1,1n "$MINS" | awk -F"\t" '!seen[$2]++ {print $1 "\t" $2}')

echo "------------------------------------------------------------"
echo "$BENCH_OUTPUT"
echo "------------------------------------------------------------"

# Parse lines like:
#   "  memeq (2 calls): 24 ns/op (1000000 iters, 24 ms total)"
# capturing the benchmark label (before the colon) and the ns/op integer.
REGRESSIONS=0
FLAGGED=()
RECORDED=0

# Historical value for a benchmark name. Rejoins fields 4..NF-1 because two
# benchmark labels contain a comma ("cgroup_file (best case, same pair)"),
# which used to split into $4/$5 so `$4==n` never matched and those two were
# silently exempt from the gate. 1.4.2 audit LOW-6.
_prev_for() {
    awk -F, -v n="$1" '{ nm=$4; for (i=5; i<NF; i++) nm=nm "," $i; if (nm==n) v=$NF } END {print v}' "$HISTORY_FILE"
}

# --- the scale factor -------------------------------------------------------
# How much slower is THIS box than the one that recorded history? Measured by
# the calibration loop, which no kybernet change can affect. Expressed in
# parts per thousand so the comparison stays integer arithmetic.
CALIB_NOW=$(printf '%s\n' "$BEST" | awk -F"\t" -v n="$CALIB_NAME" '$2==n {print $1}')
CALIB_PREV=$(_prev_for "$CALIB_NAME")
SCALE_PPK=1000
if [ "${NO_NORMALISE:-0}" = "1" ]; then
    echo "normalisation: DISABLED (NO_NORMALISE=1) — comparing raw ns/op"
elif [ -n "$CALIB_NOW" ] && [ -n "$CALIB_PREV" ] && [ "$CALIB_PREV" -gt 0 ] 2>/dev/null; then
    SCALE_PPK=$(( CALIB_NOW * 1000 / CALIB_PREV ))
    [ "$SCALE_PPK" -lt 1 ] && SCALE_PPK=1
    # ⚠ THE SCALE MAY ONLY FORGIVE SLOWNESS, NEVER DEMAND SPEEDUP.
    #
    # Normalisation exists (rule 6) so the gate stays usable on a BUSY machine:
    # when the box is slower, every benchmark is slower, and comparing raw ns
    # would flag dozens of untouched primitives. It was never meant to work in
    # the other direction — yet an unclamped ratio does exactly that. When the
    # box gets FASTER the expectation drops below the previous figure, and any
    # benchmark that did not speed up by the same proportion is reported as a
    # regression.
    #
    # That is not a hypothetical rounding artefact. At 1.6.8 the box quietened,
    # `_calibration` fell 128 -> 113, and the gate flagged nine benchmarks
    # including several with IDENTICAL raw values:
    #     alloc(4 sizes burst): 38 -> 38 ns/op (expected ~33, +15%)
    # Unchanged code, unchanged measurement, reported as a 15% regression. None
    # of them lived in a file the release had touched.
    #
    # The deeper reason a single reference cannot fix this: `_calibration` is
    # pure ALU in L1, and benchmarks bottleneck on different things — syscall
    # entry, cache, memory. They do not all speed up together when the machine
    # quietens, so no one reference predicts the others. Clamping at 1000 means
    # a faster box is simply held to the previous absolute figure, which is the
    # honest floor: code that did not get slower in real time did not regress.
    [ "$SCALE_PPK" -lt 1000 ] && SCALE_PPK=1000
    echo "calibration: ${CALIB_PREV} -> ${CALIB_NOW} ns/op — this box is running at ${SCALE_PPK}/1000 of the recorded pace"
    if [ "$SCALE_PPK" -gt 1500 ]; then
        echo "  (machine is heavily loaded; every comparison below is scaled to match, so this is fine)"
    fi
else
    echo "calibration: no prior reference in history — comparing raw ns/op this run only"
fi

# The syscall-side scale.
#
# ⚠ IT IS THE MEDIAN OF THREE EQUIVALENT PROBES, NOT `getpid` ALONE. `getpid`,
# `getuid` and `is_root` are all a bare register-return syscall and track within
# ~3% of each other across every row in history.csv. Using one of them as the
# reference makes the whole syscall-bound set hostage to that one benchmark's
# luckiest sample.
#
# That is not theoretical. On a CI runner at 1.6.20 the best-of-5 came back
# `getpid`=325 while the very same run printed 443 and `getuid`'s own best was
# 449 — two interchangeable syscalls 38% apart, because BEST is a per-benchmark
# minimum taken independently across runs (see the `!seen[$2]++` collapse
# above). "Contention only ever adds time" holds within a run; it does NOT hold
# across runs on a box whose floor drifts (frequency scaling, steal time), so
# different benchmarks reach their minimum in different runs and the reference
# stops describing the sample it is normalising. The scale collapsed to 1128
# against an ALU scale of 1414 and reported FIVE untouched syscall benchmarks
# as +35% regressions. Taking the median of the three survives one bad sample.
_median3() {
    printf '%s\n%s\n%s\n' "$1" "$2" "$3" | sort -n | sed -n '2p'
}
_best_of() { printf '%s\n' "$BEST" | awk -F"\t" -v n="$1" '$2==n {print $1}'; }
SYS_PPK="$SCALE_PPK"
_sn1=$(_best_of "getpid"); _sn2=$(_best_of "getuid"); _sn3=$(_best_of "is_root")
_sp1=$(_prev_for "getpid"); _sp2=$(_prev_for "getuid"); _sp3=$(_prev_for "is_root")
if [ -n "$_sn1" ] && [ -n "$_sn2" ] && [ -n "$_sn3" ] && [ -n "$_sp1" ] && [ -n "$_sp2" ] && [ -n "$_sp3" ]; then
    SYS_NOW=$(_median3 "$_sn1" "$_sn2" "$_sn3")
    SYS_PREV=$(_median3 "$_sp1" "$_sp2" "$_sp3")
else
    # Fall back to the historical single-probe behaviour if any row is absent.
    SYS_NOW="$_sn1"
    SYS_PREV="$_sp1"
fi
if [ -n "${NO_NORMALISE:-}" ]; then
    SYS_PPK=1000
elif [ -n "$SYS_NOW" ] && [ -n "$SYS_PREV" ] && [ "$SYS_PREV" -gt 0 ] 2>/dev/null; then
    SYS_PPK=$(( SYS_NOW * 1000 / SYS_PREV ))
    [ "$SYS_PPK" -lt 1 ] && SYS_PPK=1
    # Same one-way clamp as the ALU scale above, for the same reason.
    [ "$SYS_PPK" -lt 1000 ] && SYS_PPK=1000
    # ⚠ AND NEVER BELOW THE ALU SCALE. A syscall costs everything the ALU loop
    # costs plus kernel entry/exit, KPTI and mitigation overhead, so on a box
    # that has slowed down the syscall set degrades AT LEAST as much as pure
    # register arithmetic — never less. A syscall scale under the ALU scale is
    # therefore not a measurement, it is a bad sample, and believing it holds
    # every syscall benchmark to a target the box cannot hit. Measured at
    # 1.6.20: SYS=1128 against ALU=1414 turned five untouched benchmarks into
    # +35% regressions.
    [ "$SYS_PPK" -lt "$SCALE_PPK" ] && SYS_PPK="$SCALE_PPK"
    echo "syscall scale: ${SYS_PREV} -> ${SYS_NOW} ns/op (median of getpid/getuid/is_root) — ${SYS_PPK}/1000"
fi

while IFS="$(printf '\t')" read -r NS NAME; do
            [ -z "$NAME" ] && continue
            [ "$NAME" = "$CALIB_NAME" ] && { echo "${TIMESTAMP},${COMMIT},${BRANCH},${NAME},${NS}" >> "$HISTORY_FILE"; RECORDED=$((RECORDED + 1)); continue; }
            # Previous value for this benchmark = last matching row already
            # in the file (rows from this run are appended below, after the
            # lookup, so we always compare against the prior run).
            # Reconstruct the label across commas: two benchmark names
            # contain one ("cgroup_file (best case, same pair)"), which
            # split into $4/$5 and made `$4==n` never match — so those two
            # were silently exempt from the regression gate. Rejoin fields
            # 4..NF-1 and read ns/op from $NF. Comma-free rows (NF=5) hit
            # the loop zero times and behave exactly as before.
            # 1.4.2 audit LOW-6.
            PREV=$(_prev_for "$NAME")
            # RAW ns goes to the CSV. History is a record of what was really
            # measured; the scale is recomputed from the stored calibration
            # row on every future run.
            echo "${TIMESTAMP},${COMMIT},${BRANCH},${NAME},${NS}" >> "$HISTORY_FILE"
            RECORDED=$((RECORDED + 1))
            if [ -n "$PREV" ] && [ "$PREV" -gt 0 ] 2>/dev/null; then
                # What the previous figure would cost on THIS box today,
                # against whichever reference actually tracks this benchmark.
                _ppk="$SCALE_PPK"
                if _is_syscall_bound "$NAME"; then _ppk="$SYS_PPK"; fi
                EXPECT=$(( PREV * _ppk / 1000 ))
                [ "$EXPECT" -lt 1 ] && EXPECT=1
                DELTA=$(( (NS - EXPECT) * 100 / EXPECT ))
                ABS=$(( NS - EXPECT ))
                # Noise floor. `cyrius bench` reports whole nanoseconds, so
                # a benchmark at 2-5 ns/op moves >=15% whenever it moves AT
                # ALL — one ns on a 3 ns measurement is 33%. Three releases
                # running, the only flagged "regressions" were 1-2 ns wobbles
                # on sub-10 ns benchmarks in code the release never touched
                # (classify_signal, cgroup_file, Ok+is_ok), each of which
                # came back as an "improvement" the following release. A
                # gate that cries wolf every time gets ignored, which is
                # worse than no gate.
                #
                # So a regression must be BOTH >= REGRESS_PCT and at least
                # MIN_DELTA_NS in absolute terms. That leaves real
                # regressions on meaningful benchmarks fully covered — a
                # 15% regression on anything above ~20 ns/op still trips —
                # while sub-nanosecond quantisation noise no longer does.
                if [ "$EXPECT" -lt "$TINY_NS" ] && [ "$ABS" -lt "$TINY_DELTA_NS" ]; then
                    # Sub-resolution benchmark: percent is meaningless here.
                    # Normalisation can even AMPLIFY the noise by shifting the
                    # expectation a nanosecond down (8 -> expected 7, measured
                    # 10 reads as +42% on a 2 ns wobble), so this arm comes
                    # first and is judged purely on absolute movement.
                    if [ "$DELTA" -ge "$REGRESS_PCT" ]; then
                        echo "  noise       ${NAME}: ${PREV} -> ${NS} ns/op (+${DELTA}%, ${ABS}ns on a sub-${TINY_NS}ns benchmark)"
                    fi
                elif [ "$DELTA" -ge "$REGRESS_PCT" ] && [ "$ABS" -lt "$MIN_DELTA_NS" ]; then
                    echo "  noise       ${NAME}: ${PREV} -> ${NS} ns/op (expected ~${EXPECT}, +${DELTA}%, ${ABS}ns < ${MIN_DELTA_NS}ns floor)"
                elif [ "$DELTA" -ge "$REGRESS_PCT" ] && _is_layout_sensitive "$NAME"; then
                    # Reported, never gated — see the LAYOUT_SENSITIVE note at
                    # the top. Printing it keeps the figure visible instead of
                    # silently dropping it.
                    echo "  layout      ${NAME}: ${PREV} -> ${NS} ns/op (expected ~${EXPECT}, +${DELTA}%) — layout-sensitive, NOT gated"
                elif [ "$DELTA" -ge "$REGRESS_PCT" ]; then
                    echo "  REGRESSION  ${NAME}: ${PREV} -> ${NS} ns/op (expected ~${EXPECT} on this box, +${DELTA}%)"
                    REGRESSIONS=$((REGRESSIONS + 1))
                    FLAGGED+=("$NAME")
                elif [ "$DELTA" -le -5 ]; then
                    echo "  improved    ${NAME}: ${PREV} -> ${NS} ns/op (expected ~${EXPECT}, ${DELTA}%)"
                fi
            fi
done <<< "$BEST"

echo "------------------------------------------------------------"
echo "${RECORDED} benchmarks recorded to ${HISTORY_FILE}"

# ⚠ A SUITE THAT SHRINKS MUST NOT PASS. The loop above only iterates
# benchmarks that ARE present, so deleting one — or having it self-skip, as
# the two non-root privilege benches do under root — removed it from the gate
# silently and still reported "no regressions". Compare the count against the
# previous run's. Growth is fine and expected; a drop is a benchmark that
# stopped being measured, which is indistinguishable from one that stopped
# existing. 1.6.1.
PREV_TS=$(awk -F, 'NR>1 && $1 != "'"$TIMESTAMP"'" {t=$1} END {print t}' "$HISTORY_FILE")
if [ -n "$PREV_TS" ]; then
    PREV_COUNT=$(awk -F, -v t="$PREV_TS" '$1==t' "$HISTORY_FILE" | wc -l)
    if [ "$RECORDED" -lt "$PREV_COUNT" ]; then
        # ⚠ A DELIBERATE REMOVAL IS DECLARED, NOT ASSUMED. `BENCH_REMOVED=<n>`
        # says "I removed exactly n benchmarks in this change, on purpose" —
        # and it must MATCH the shortfall exactly, so it cannot absorb an
        # unrelated disappearance that happens to land in the same run. The
        # gate exists because deleting a benchmark removes it from regression
        # coverage silently; an explicit count keeps that deliberate without
        # making it impossible.
        SHORTFALL=$(( PREV_COUNT - RECORDED ))
        if [ -n "${BENCH_REMOVED:-}" ] && [ "$BENCH_REMOVED" = "$SHORTFALL" ]; then
            echo "note: suite shrank ${PREV_COUNT} -> ${RECORDED}, declared via BENCH_REMOVED=${BENCH_REMOVED}"
        else
        echo "ERROR: the benchmark suite SHRANK — ${RECORDED} < ${PREV_COUNT} recorded on ${PREV_TS}."
        echo "A benchmark was deleted, renamed, or self-skipped. Every one of those removes"
        echo "it from the regression gate without any regression being reported."
        if [ "$(id -u)" -eq 0 ]; then
            echo ""
            echo "You are running as ROOT, which is almost certainly the cause and is NOT"
            echo "a deleted benchmark: bench_drop_caps_nonroot and bench_secure_pre_exec_nonroot"
            echo "(src/bench.cyr) both open with \`if (is_root() == 1) { return 0; }\` and report"
            echo "nothing under root, so the count drops by exactly 2. Re-run unprivileged."
        fi
        if [ -n "${BENCH_REMOVED:-}" ]; then
            echo ""
            echo "BENCH_REMOVED=${BENCH_REMOVED} was set but the shortfall is ${SHORTFALL}."
            echo "The declared count must match exactly, or a genuine disappearance could"
            echo "hide behind a deliberate one."
        fi
        exit 1
        fi
    fi
    if [ "$RECORDED" -gt "$PREV_COUNT" ]; then
        echo "note: suite grew ${PREV_COUNT} -> ${RECORDED} benchmarks"
    fi
fi

# --- the same-machine A/B ---------------------------------------------------
# See the header. Every failure below returns non-zero with its reason, so a flag
# stands unless both trees really ran here and agreed.
_pin_of() { sed -nE 's/^cyrius = "([^"]+)".*/\1/p' "$1" | head -1 || true; }

# Does the cyrius on PATH run the version the tree $1 pins? The wrapper picks it by the
# manifest, and falls back to the active one when it is not installed.
_runs_its_pin() {
    local pin; pin=$(_pin_of "$1/cyrius.cyml")
    [ -n "$pin" ] && [ "$(cd "$1" && "$CYRB" --version 2>/dev/null | head -1 || true)" = "cyrius $pin" ]
}

# Install cyrius $1 beside the active version, with the installer CI uses.
_install_beside() {
    echo "A/B: installing cyrius $1 beside the active version"
    curl -sSf --retry 5 --retry-all-errors -o "$AB_DIR/.install.sh" \
        https://raw.githubusercontent.com/MacCracken/cyrius/main/scripts/install.sh || return 1
    CYRIUS_NO_ACTIVATE=1 CYRIUS_VERSION="$1" sh "$AB_DIR/.install.sh" > "$AB_DIR/.install.log" 2>&1 && return 0
    tail -5 "$AB_DIR/.install.log" || true
    return 1
}

# Per-benchmark minimum across every run in a log, as "<ns><TAB><name>".
_mins_of() {
    sed -nE 's/^[[:space:]]*(.+):[[:space:]]*([0-9]+) ns\/op.*$/\2\t\1/p' "$1" \
        | sort -t"$(printf '\t')" -k2,2 -k1,1n \
        | awk -F"\t" '!seen[$2]++ {print $1 "\t" $2}'
}
_fig() { printf '%s\n' "$1" | awk -F"\t" -v n="$2" '$2==n {print $1}'; }

_ab_gate() {
    local base self a_log b_log a_mins b_mins name a b abs pct
    local confirmed=0
    base="${BENCH_AB_BASE:-}"
    if [ -z "$base" ]; then
        self=$(tr -d '[:space:]' < VERSION 2>/dev/null || true)
        base=$(git tag --merged HEAD --sort=-v:refname 2>/dev/null | grep -vxF "$self" | head -1 || true)
    fi
    if [ -z "$base" ]; then
        echo "A/B: no previous tag in this checkout, so the flags stand (a shallow clone has none)"
        return 1
    fi
    AB_DIR=$(mktemp -d)
    if ! git archive "$base" 2>/dev/null | tar -x -C "$AB_DIR" 2>/dev/null; then
        echo "A/B: could not unpack '${base}', so the flags stand"
        return 1
    fi
    if ! _runs_its_pin "$AB_DIR"; then
        _install_beside "$(_pin_of "$AB_DIR/cyrius.cyml")" || true
    fi
    # Checked, not assumed: a fall-back to the active version would compare one
    # toolchain with itself and call it the move.
    if ! _runs_its_pin "$AB_DIR" || ! _runs_its_pin .; then
        echo "A/B: cannot run ${base} on cyrius $(_pin_of "$AB_DIR/cyrius.cyml") and this tree on $(_pin_of cyrius.cyml), so the flags stand"
        return 1
    fi
    if ! (cd "$AB_DIR" && "$CYRB" deps >/dev/null 2>&1); then
        echo "A/B: could not resolve ${base}'s deps, so the flags stand"
        return 1
    fi
    echo "A/B: ${#FLAGGED[@]} flag(s), ${AB_ROUNDS} interleaved rounds on this machine:"
    echo "     ${base} (cyrius $(_pin_of "$AB_DIR/cyrius.cyml")) against this tree (cyrius $(_pin_of cyrius.cyml))"
    a_log="$AB_DIR/.ab-base.log"; b_log="$AB_DIR/.ab-head.log"
    : > "$a_log"; : > "$b_log"
    for _r in $(seq 1 "$AB_ROUNDS"); do
        (cd "$AB_DIR" && _bench_once) >> "$a_log" 2>&1 || true
        _bench_once >> "$b_log" 2>&1 || true
    done
    a_mins=$(_mins_of "$a_log"); b_mins=$(_mins_of "$b_log")
    for name in "${FLAGGED[@]}"; do
        a=$(_fig "$a_mins" "$name"); b=$(_fig "$b_mins" "$name")
        if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -le 0 ]; then
            echo "  CONFIRMED   ${name}: no figure from both trees, so it cannot be cleared"
            confirmed=$((confirmed + 1))
            continue
        fi
        abs=$(( b - a ))
        pct=$(( abs * 100 / a ))
        # The same floors as the history comparison, so a flag cannot be
        # confirmed by a wobble that comparison would have called noise.
        if [ "$pct" -ge "$REGRESS_PCT" ] && [ "$abs" -ge "$MIN_DELTA_NS" ] \
            && { [ "$a" -ge "$TINY_NS" ] || [ "$abs" -ge "$TINY_DELTA_NS" ]; }; then
            echo "  CONFIRMED   ${name}: ${base} ${a} -> ${b} ns/op here (+${pct}%)"
            confirmed=$((confirmed + 1))
        else
            echo "  cleared     ${name}: ${base} ${a} -> ${b} ns/op here (${pct}%)"
        fi
    done
    CONFIRMED=$confirmed
    [ "$confirmed" -eq 0 ]
}

if [ "$REGRESSIONS" -gt 0 ]; then
    CONFIRMED=$REGRESSIONS
    if _ab_gate; then
        echo "no regressions: ${REGRESSIONS} flag(s) vs history, all cleared by the same-machine A/B"
        exit 0
    fi
    echo "${CONFIRMED} regression(s) >= ${REGRESS_PCT}% vs previous run — REVIEW before release"
    exit 1
fi
echo "no regressions >= ${REGRESS_PCT}% vs previous run"
