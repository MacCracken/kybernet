#!/usr/bin/env bash
# boot-test.sh — boot kybernet in QEMU as real PID 1 with
# `kybernet.harness=1`, assert the full boot phase 0..8 markers
# fire, and gate on the kernel-to-services boot time.
#
# Shape adapted from argonaut/qemu/boot-test.sh (the patterns
# round-tripped between repos; kybernet's 1.0.x variant of this
# script was the original seed). 1.1.4 rewrite swaps the
# implicit "grep and hope" pass criterion for explicit marker
# assertions + a boot-time budget.
#
# Asserts (greps qemu serial output — klog markers, not the kmsg
# phase prefixes which only land in dmesg). klog goes to stderr →
# /dev/console → qemu's serial out at loglevel=3.
#
#   "kybernet: starting"                  — phase 0 entered
#   "kybernet: filesystems mounted"       — required mounts up
#   "kybernet: argonaut initialized"      — config loaded, init built
#   "kybernet: services started"          — service wave done
#   "kybernet: harness done"              — harness mode self-shutdown
#   "kybernet: shutdown"                  — final marker; clean exit
#
# 1.5.3 cgroup-lifecycle markers:
#   "started: kyb-live"              — a LIVE service, so a cgroup is really
#                                      created and the pid moved into it
#                                      (a completed oneshot correctly gets none)
#   "removed service cgroups: 40"    — the shutdown sweep killed and rmdir'd them
#
#     ⚠ NINE of NINE. This said EIGHT from 1.5.3 to 1.6.1, with a comment
#     arguing the shortfall was correct: kyb-orphan backgrounds a child, this
#     pass never enters the reactor, so nothing reaps it and "its cgroup is
#     still populated when the teardown sweep rmdirs".
#
#     That reasoning is wrong, and the gate was encoding a bug as an
#     expectation. An unreaped zombie does NOT hold a cgroup populated —
#     the kernel drops a task from the populated count in cgroup_exit(),
#     which runs during do_exit(), long before anyone calls wait(). What
#     actually produced an occasional 8 was a race: `cgroup.kill` is
#     asynchronous, and the rmdir on the next line could beat SIGKILL
#     delivery to a still-RUNNING `sleep`. Measured across kernels the
#     literal 8 was not even stable — a faster kernel, a slower kernel, or a
#     loaded host each yield 9, which meant this gate failed on correct
#     behaviour depending on the weather.
#
#     1.6.1 made it deterministic instead of blessing the flake: the sweep
#     now retries EBUSY under a whole-sweep budget (see
#     _remove_cgroup_settled in src/main.cyr), so every cgroup is torn down
#     and the answer is 9 every time. Keeping it exact rather than ">= 8" is
#     now meaningful — the count is a property, not a coin flip, so a real
#     teardown regression still moves it.
# Before 1.5.3 create_service_cgroup and move_to_cgroup were the only cgroup
# calls with production call sites, so directories accumulated for the life of
# the system and CRASH_GIVE_UP left a populated one behind.
#
# 1.5.0 service markers — these are the gate for "services actually come
# from config". build-initramfs.sh stages /etc/kybernet/config.json with a
# set of oneshots in which kyb-svc depends_on kyb-dep. The count has grown
# with each fixture (2 at 1.5.0, 7 at 1.6.0 with kyb-seccomp); the assertion
# below carries the live number, so adding a fixture means updating it:
#   "config: services parsed: N"          — the JSON services array is read
#   "completed (oneshot): kyb-dep"        — a config service really forked+exec'd
#   "completed (oneshot): kyb-svc"        — and its DEPENDENT ran after it,
#                                           proving wave ordering + that a
#                                           completed oneshot satisfies a
#                                           dependency (argonaut 1.10.0)
# Before 1.5.0 none of this executed: config_services() was always empty and
# start_services()'s wave-loop body had never run in a real boot.
#
# Exits 0 on full marker hit + boot under budget; non-zero otherwise.
#
# Usage:
#   qemu/boot-test.sh                            # default kernel, 15s
#   qemu/boot-test.sh /boot/vmlinuz-linux-lts    # explicit kernel
#   qemu/boot-test.sh "" 20                      # 20s timeout
#   BUDGET_MS=5000 qemu/boot-test.sh             # override boot budget

set -euo pipefail

# ⚠ EVERY PROPERTY BELOW IS `grep -q ... <<< "$OUT"`, NEVER `echo "$OUT" | grep -q`. With
# `pipefail`, grep -q exits at its first match, a descheduled echo then takes SIGPIPE, and
# the pipeline fails on a line that is there: a false FAIL at random on a busy machine,
# for any match that is not the log's last (1.10.0, measured at 1.5-3.5% per check).
#
# ⚠ EVERY DIAGNOSTIC `... | grep ... | head -N` BELOW ENDS IN `|| true`, AND IT
# IS NOT DECORATION. With `pipefail` set, a grep that matches NOTHING makes the
# whole pipeline exit 1, and with `set -e` that ABORTS THE SCRIPT. Those
# pipelines run only inside failure branches — so the first failing assertion
# whose diagnostic found nothing to print would kill the run then and there,
# skipping every remaining assertion, the reactor pass, the edge pass and the
# auth passes, and reporting a single failure as though it were the only one.
# That fired for real in 1.6.3 while adding the sd_notify assertions: five
# failures printed, then the run stopped before the reactor gate.
#
# This is standing rule 38 wearing a different hat — a gate must not be able to
# suppress a different gate. A diagnostic must never be able to end the run.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
KERNEL="${1:-}"
TIMEOUT="${2:-15}"
BUDGET_MS="${BUDGET_MS:-950}"
WALL_CEILING_MS="${WALL_CEILING_MS:-20000}"
# Reactor-gate ceiling: a sleeping reactor wakes ~20-30 times in the 5s
# window; the unfixed spin measured ~340,000/sec. 500 separates them by
# three orders of magnitude without being flaky on a loaded runner.
WAKEUP_CEILING="${WAKEUP_CEILING:-500}"
# The timed boot runs on QEMU's software engine, several times slower than the others.
TIMED_TIMEOUT_S="${TIMED_TIMEOUT_S:-240}"
INITRAMFS="${SCRIPT_DIR}/initramfs.cpio.gz"
. "${SCRIPT_DIR}/console.sh"

if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
    echo "ERROR: qemu-system-x86_64 not on PATH."
    echo "  Arch:    sudo pacman -S qemu-system-x86"
    echo "  Debian:  sudo apt install qemu-system-x86"
    echo "  Fedora:  sudo dnf install qemu-system-x86"
    exit 1
fi

if [ -z "$KERNEL" ]; then
    for cand in /boot/vmlinuz-linux-lts /boot/vmlinuz-linux /boot/vmlinuz-$(uname -r) /boot/vmlinuz; do
        if [ -f "$cand" ]; then KERNEL="$cand"; break; fi
    done
fi
[ -f "$KERNEL" ] || { echo "ERROR: kernel not found. Pass an explicit path as \$1."; exit 1; }

# ⚠ THE BINARY MUST BE NEWER THAN THE SOURCE, AND UNTIL 1.6.12 NOTHING CHECKED.
# This script has never built build/kybernet — it stages whatever is already
# there. So the sequence "edit src/, run bash qemu/boot-test.sh" tested the
# PREVIOUS binary and reported a confident green for code that was never
# compiled. It bit this repo for real while adding the orphan assertion below:
# a deliberately injected defect produced 62 OK / 0 FAIL, which is precisely the
# failure the inject-the-defect discipline exists to rule out, arriving through
# the one channel that discipline does not cover.
#
# CI cannot see it — the workflow builds immediately before running this — so it
# is a dev-box-only false green, which is worse rather than better: the dev box
# is where iteration happens and where a wrong green costs the most.
#
# It FAILS rather than rebuilding, per standing rule 32. Rebuilding here would
# fork a second build path that could silently drift from the documented
# CYRIUS_DCE=1 one, and a gate whose job is to notice staleness should not be
# the thing papering over it.
_newest_src=$(find "${PROJECT_DIR}/src" -name '*.cyr' -newer "${PROJECT_DIR}/build/kybernet" -print -quit 2>/dev/null || true)
if [ ! -f "${PROJECT_DIR}/build/kybernet" ]; then
    echo "ERROR: build/kybernet does not exist. This script does not build it."
    echo "       run: CYRIUS_DCE=1 cyrius build src/main.cyr build/kybernet"
    exit 1
fi
if [ -n "$_newest_src" ] || [ "${PROJECT_DIR}/cyrius.cyml" -nt "${PROJECT_DIR}/build/kybernet" ]; then
    echo "ERROR: build/kybernet is STALE — source has changed since it was built."
    echo "       newer: ${_newest_src:-cyrius.cyml}"
    echo "       this script does not build; it would have tested the OLD binary"
    echo "       and reported a green for code that was never compiled."
    echo "       run: CYRIUS_DCE=1 cyrius build src/main.cyr build/kybernet"
    exit 1
fi
# The same rule for agnos-init (1.7.6), the oneshot the kybernet package also ships.
# The image stages it at /usr/lib/agnos/agnos-init and the gate runs it as a service.
_ai_newest=$(find "${PROJECT_DIR}/src" -name '*.cyr' -newer "${PROJECT_DIR}/build/agnos-init" -print -quit 2>/dev/null || true)
if [ ! -f "${PROJECT_DIR}/build/agnos-init" ] || [ -n "$_ai_newest" ] \
    || [ "${PROJECT_DIR}/cyrius.cyml" -nt "${PROJECT_DIR}/build/agnos-init" ]; then
    echo "ERROR: build/agnos-init is missing or STALE${_ai_newest:+ (newer: ${_ai_newest})}."
    echo "       run: CYRIUS_DCE=1 cyrius build src/agnos_init.cyr build/agnos-init"
    exit 1
fi

# Build / rebuild the initramfs when anything it is BUILT FROM is newer.
#
# ⚠ THIS ONLY CHECKED build/kybernet AND cyrius.cyml UNTIL 1.6.13 (MEDIUM-13).
# Every fixture INPUT was exempt: edit a service definition, a security block,
# a credential or the generator script itself, re-run the harness, and it
# booted the PREVIOUS initramfs and reported a confident pass for a fixture
# that was never staged. That is rule 43's defect — the gate grading something
# other than what you just changed — surviving in the half of the pipeline
# rule 43 did not cover, and it bites hardest during exactly the fixture work
# rule 27 demands for every new config key.
#
# Rebuilding (rather than failing as rule 43 does for the binary) is correct
# here: the initramfs is a derived artifact this script owns and builds itself,
# whereas build/kybernet is built by a documented command this script must not
# duplicate.
# ⚠ GLOB THE FIXTURES, DO NOT LIST THEM. 1.6.19.
#
# This was a hand-maintained list of four `.cyr` fixtures, and adding a fifth
# (`seccomp-fixture.cyr`) did not add it here — so editing the new fixture
# rebuilt nothing and the harness graded the PREVIOUSLY staged copy. That is
# standing rule 43 exactly, reintroduced by the release that cites it: a stale
# artifact does not merely hide a defect, it forges the evidence that no defect
# exists. The list could not fail to go stale, because nothing tied it to the
# directory it was describing. `${SCRIPT_DIR}/*.cyr` cannot forget the next one, nor
# `*.json` a board's config.
_initramfs_stale() {
    [ ! -f "$INITRAMFS" ] && return 0
    local f
    for f in "${PROJECT_DIR}/build/kybernet" "${PROJECT_DIR}/build/agnos-init" "${PROJECT_DIR}/cyrius.cyml" \
             "${SCRIPT_DIR}/build-initramfs.sh" "${SCRIPT_DIR}"/*.cyr "${SCRIPT_DIR}"/*.json; do
        [ -e "$f" ] && [ "$f" -nt "$INITRAMFS" ] && return 0
    done
    # The TPM board stages the booted kernel's own modules (1.11.0).
    [ "$(cat "${SCRIPT_DIR}/.harness-kernel" 2>/dev/null)" = "$KERNEL" ] || return 0
    return 1
}
if _initramfs_stale; then
    KYB_KERNEL="$KERNEL" bash "${SCRIPT_DIR}/build-initramfs.sh"
    echo "$KERNEL" > "${SCRIPT_DIR}/.harness-kernel"
fi

# Every boot runs under KVM but the timed one, on a real CPU and within $TIMEOUT. Until
# 1.13.0 a CPU without an invariant TSC, which is every TCG guest and any VM that does
# not pass the bit through, ended PID 1 at sakshi's first event. sakshi 2.6 reads its
# reference clock there instead. Every KVM pass but the minimal board's asks for the
# bit, as real hardware has it; that one boots without it and checks that it did.
ACCEL_FLAGS="-cpu host,+invtsc -enable-kvm"
NO_INVTSC_FLAGS="-cpu host,invtsc=off -enable-kvm"
if [ ! -r /dev/kvm ]; then
    echo "WARNING: /dev/kvm not readable — running under TCG, which is several times slower."
    echo "  Boots will run into the timeout (\$2) unless it is raised. The boot budget holds."
    echo "  Add yourself to the 'kvm' group (Arch: usermod -aG kvm \$USER + relog)"
    echo "  or run as root."
    ACCEL_FLAGS="-cpu max"
    NO_INVTSC_FLAGS="-cpu max"
fi

INIT_SIZE=$(wc -c < "${PROJECT_DIR}/build/kybernet")
echo "=== kybernet PID-1 HARNESS BOOT TEST ==="
echo "  kernel:    $KERNEL"
echo "  initramfs: ${INITRAMFS} ($(du -h "$INITRAMFS" | cut -f1))"
echo "  init:      ${INIT_SIZE}B (kybernet)"
echo "  cmdline:   kybernet.harness=1"
echo "  timeout:   ${TIMEOUT}s"
echo "  budget:    ${BUDGET_MS}ms (kybernet span, counted in instructions, kernel boot excluded)"
echo ""

LOG=$(mktemp /tmp/kybernet-harness.XXXXXX.log)
# The log of the boot that is timed, which is another one: see the boot-time budget.
TIMED_LOG="${LOG}.timed"
# The TPM pass's folder in /tmp, which holds a whole board: a run that is stopped there
# must not leave it.
TW=""
# KEEP_LOG=1 preserves the raw serial capture. The display pipeline below
# only shows `kybernet:` lines, so anything a SERVICE writes to the console
# (see the confinement gate) is in the log but not on screen.
trap '[ -z "$TW" ] || rm -rf "$TW"; [ -n "${KEEP_LOG:-}" ] || rm -f "$LOG" "$TIMED_LOG"' EXIT

START_NS=$(date +%s%N)
BOOT_RC=0

# `kybernet.harness=1` → kybernet_harness_requested() → shutdown after
# phase 8. `panic=5` is the safety net if kybernet ever returns from
# main while PID 1 — kernel triggers reboot 5s after the panic, qemu's
# `-no-reboot` then terminates the VM cleanly.
#
# `-m 512M`: the cyrius 6.1.19+ allocator reserves a single 256 MB mmap
# chunk at alloc_init() (the brk-era incremental growth this replaced is
# gone — see lib/alloc.cyr). The mapping is virtual/overcommitted (real
# AGNOS hardware has GBs and faults pages lazily), but a 256 MB VM left no
# headroom over kernel+initramfs+page-tables, so the overcommit heuristic
# rejected the mmap → alloc_init exit(1) → "Attempted to kill init". 512 M
# gives the 256 MB heap chunk room to map. Bumped at kybernet 1.3.4 with
# the 6.0.56 → 6.2.11 toolchain jump (brk-era → chunk-era allocator).
timeout "$TIMEOUT" qemu-system-x86_64 \
    -kernel "$KERNEL" \
    -initrd "$INITRAMFS" \
    -append "console=ttyS0 panic=5 rdinit=/sbin/init kybernet.harness=1 loglevel=3" \
    $ACCEL_FLAGS \
    -m 512M \
    -nographic \
    -no-reboot \
    -serial mon:stdio 2>&1 \
    | tee "$LOG" \
    | grep -E "kybernet:|phase [0-9]|kernel panic|Attempted to kill init" || BOOT_RC="${PIPESTATUS[0]}"

END_NS=$(date +%s%N)
WALL_MS=$(( (END_NS - START_NS) / 1000000 ))

# ⚠ WALL_MS IS MOSTLY NOT ABOUT KYBERNET. Measured on a runner-faithful
# rebuild (Ubuntu's azure kernel, the one ubuntu-24.04 images pin): qemu spin-up
# plus kernel boot to the `kybernet: starting` line is 2333 ms of a 2827 ms
# wall, i.e. 82%. On the Arch dev kernel the same split is 630 of 749 ms. So
# the same tree "takes" 750 ms here and 2830 ms in CI while executing an
# identical amount of kybernet, and the budget comment used to tell whoever hit
# it to go hunting for a slowdown in kybernet. There isn't one — it is the
# distro kernel's mitigations and module set, and it gets worse under the
# nested virtualisation GitHub actually runs.
#
# This is the same defect the benchmark gate had at 1.6.1 (is_mounted measured
# the host's mount table, +641% on a runner) and it gets the same treatment:
# measure the code, not the machine it happens to be on. WALL_MS stays as a loose
# liveness ceiling; KYB_MS, from a boot of its own further down, is the real gate.

echo ""
echo "=== marker check ==="

fail=0
boot_ended "$BOOT_RC" "boot to shutdown" "$TIMEOUT" "$LOG" || fail=1

# ⚠ DEFINED HERE, ABOVE EVERY PASS THAT USES THEM. These lived below the boot
# and reactor passes until 1.6.4, which meant the veritysetup skip could not
# reach _skip_or_fail and silently ignored HARNESS_STRICT — and adding the
# quiet pass put a third caller above the definitions. A shell function used
# before its definition is not a syntax error; it is an unbound command at
# runtime, inside a failure branch, under `set -e`. Keep these first.
# ⚠ THIS LINE READ `ARNESS_STRICT=` UNTIL 1.6.13 (MEDIUM-12) — a dropped H, in
# the assignment whose entire purpose is to give HARNESS_STRICT a default
# before the first caller. `_skip_or_fail` reads `$HARNESS_STRICT`, so on any
# box that did not already export it the first SKIP hit an UNBOUND VARIABLE
# under `set -u` and killed the harness inside a failure branch. It stayed
# invisible because a machine with every tool installed never skips, and CI
# exports HARNESS_STRICT=1 — so the only configuration that could hit it was a
# developer box missing cryptsetup or busybox, which is also the configuration
# least likely to be believed over "works in CI".
HARNESS_STRICT="${HARNESS_STRICT:-0}"

# Assert a captured boot did not panic PID 1.
#
# ⚠ THE EDGE AND AUTH PASSES NEVER CHECKED THIS. Pass 1 and the reactor gate
# both grep for "Attempted to kill init|Kernel panic"; the other EIGHT boots
# grepped only for the verity/password string they cared about. A PID-1 panic
# in any of them was therefore invisible unless it also happened to suppress
# that one string. This is not hypothetical — 1.6.1 found a SIGSEGV in
# argonaut's watchdog that panicked PID 1, and it was found by a fixture, not
# by the passes that were already booting through the same code.
_assert_no_panic() {
    # $1 = captured output, $2 = label
    if grep -aqE "Attempted to kill init|Kernel panic" <<< "$1"; then
        echo "  FAIL: [$2] PID 1 panicked"
        echo "$1" | grep -aE "Attempted to kill init|Kernel panic" | head -2 || true
        fail=1
    fi
}

_skip_or_fail() {
    if [ "$HARNESS_STRICT" = "1" ]; then
        echo "  FAIL: $1 (HARNESS_STRICT=1 — a skip is a failure here)"
        fail=1
    else
        echo "  SKIP: $1"
    fi
}

# ⚠ QEMU DOES NOT FAIL ON A CPU FEATURE IT CANNOT PROVIDE — IT WARNS AND BOOTS.
# `-cpu host,+invtsc` with invtsc unavailable prints
#   qemu-system-x86_64: warning: host doesn't support requested feature: ...
# on stderr and continues, and the display pipeline above drops the line. The run is
# then not the one asked for, so it fails here, before the markers. Until 1.13.0 PID 1
# also died on such a CPU, and the markers below all went missing with it.
if grep -aq "doesn't support requested feature" "$LOG" 2>/dev/null; then
    echo "  FAIL: qemu could not provide a requested CPU feature:"
    grep -a "doesn't support requested feature" "$LOG" | head -3 || true
    fail=1
fi

# Qemu serial uses CRLF — strip \r so grep doesn't trip on terminators.
RUNTIME_OUT=$(cat -v "$LOG" | tr '\r' '\n')

for marker in \
    "kybernet: starting" \
    "kybernet: filesystems mounted" \
    "kybernet: argonaut initialized" \
    "kybernet: services started" \
    "kybernet: harness done" \
    "kybernet: shutdown" \
    "kybernet: config: services parsed: 41" \
    "kybernet:   completed (oneshot): kyb-dep" \
    "kybernet:   completed (oneshot): kyb-svc" \
    "kybernet: boot: skipped (not applicable): Start udev device manager" \
    "kybernet:   started: kyb-live" \
    "kybernet:   completed (oneshot): kyb-id-relay" \
    "kybernet: removed service cgroups: 40"; do
    if grep -aqF "$marker" <<< "$RUNTIME_OUT"; then
        echo "  OK: $marker"
    else
        echo "  FAIL: missing marker — \"$marker\""
        fail=1
    fi
done

# 1.7.8: this image's config.json is padded past the old 16 KiB limit, so the boot
# above proves a larger config loads. Check the size kybernet itself reports, so a
# fixture that shrank back under 16 KiB fails here rather than proving nothing.
_cfg_bytes="$(echo "$RUNTIME_OUT" | grep -aoE 'loaded config: /etc/kybernet/config.json, bytes: [0-9]+' | head -1 | grep -oE '[0-9]+$' || true)"
if [ -n "$_cfg_bytes" ] && [ "$_cfg_bytes" -gt 16384 ]; then
    echo "  OK: loaded a ${_cfg_bytes}-byte config.json, over the old 16,384-byte limit"
else
    echo "  FAIL: config.json loaded at '${_cfg_bytes:-?}' bytes; this pass needs one over 16,384"
    echo "$RUNTIME_OUT" | grep -aE 'config' | head -4 || true
    fail=1
fi

if grep -aqE "Attempted to kill init|Kernel panic" "$LOG"; then
    echo "  FAIL: kernel panicked — kybernet returned from main while PID 1"
    fail=1
fi

# --- environment, env_files and ready_check (1.7.5) --------------------------
# kyb-env's report is written from INSIDE the child by svc-fixture, so it shows
# what the service actually received (standing rule 27). KYB_OVERRIDDEN is set by
# both its `environment` block and its env file, and the file must win.
for want in \
    'ST[kyb-env]-ENV-KYB_FROM_CONFIG=config value' \
    'ST[kyb-env]-ENV-KYB_FROM_FILE=file value' \
    'ST[kyb-env]-ENV-KYB_OVERRIDDEN=from file'; do
    if grep -aqF "$want" <<< "$RUNTIME_OUT"; then
        echo "  OK: $want"
    else
        echo "  FAIL: kyb-env did not report $want"
        echo "$RUNTIME_OUT" | grep -aF 'ST[kyb-env]' | head -6 || true
        fail=1
    fi
done
# env_files are argonaut's to read, at each start (1.10.0). kyb-envgen writes
# kyb-env-late's file at boot, so it did not exist when config.json was read: reading it
# at load refused that service. The other two are what moved with the read: a file that
# never appears, and a bad variable name, each fail the start and not the load.
if grep -aqF 'ST[kyb-env-late]-ENV-KYB_LATE=written at boot' <<< "$RUNTIME_OUT"; then
    echo "  OK: an env file written after config load reached the service that needed it"
else
    echo "  FAIL: kyb-env-late did not report the variable from the file kyb-envgen wrote"
    echo "$RUNTIME_OUT" | grep -aE 'kyb-env-late|kyb-envgen' | head -6 || true
    fail=1
fi
for _svc in kyb-env-gone kyb-env-bad; do
    if grep -aqF "FAILED to start: ${_svc}" <<< "$RUNTIME_OUT"; then
        echo "  OK: ${_svc} failed its start"
    else
        echo "  FAIL: ${_svc} should fail its start, and the load should accept it"
        echo "$RUNTIME_OUT" | grep -aF "$_svc" | head -4 || true
        fail=1
    fi
    if grep -aqF "ST[${_svc}]" <<< "$RUNTIME_OUT"; then
        echo "  FAIL: ${_svc} reported from inside, so it ran without its configured environment"
        fail=1
    else
        echo "  OK: ${_svc} never ran"
    fi
done
# required_for_modes (1.10.0): this board is `recovery`, and argonaut reads the field
# nowhere that decides a start, so the filter in kybernet's config load is the whole of it.
if grep -aqF 'ST[kyb-mode-in]-DONE=1' <<< "$RUNTIME_OUT"; then
    echo "  OK: a service naming this boot's mode ran"
else
    echo "  FAIL: kyb-mode-in names recovery and did not run"
    fail=1
fi
if grep -aqF 'not required for this boot mode, not registered: kyb-mode-out' <<< "$RUNTIME_OUT"; then
    echo "  OK: a service naming another mode was left out, and said so"
else
    echo "  FAIL: nothing says kyb-mode-out was left out of this boot"
    echo "$RUNTIME_OUT" | grep -aF 'kyb-mode-out' | head -4 || true
    fail=1
fi
if grep -aqE 'starting: kyb-mode-out|ST\[kyb-mode-out\]' <<< "$RUNTIME_OUT"; then
    echo "  FAIL: kyb-mode-out names edge and was started on a recovery board"
    fail=1
else
    echo "  OK: a service naming another mode never started"
fi
# The two ready_check services run the same /bin/sleep; only the check differs, so
# kyb-ready-ok is the control that kyb-ready-fail's failure is the check's.
if grep -aqF "started: kyb-ready-ok" <<< "$RUNTIME_OUT"; then
    echo "  OK: a service whose ready_check passes is started"
else
    echo "  FAIL: kyb-ready-ok did not start (its process-alive ready_check should pass)"
    fail=1
fi
# --- agnos-init (1.7.6) --------------------------------------------------------
# The real /usr/lib/agnos/agnos-init runs as a oneshot, and kyb-agnos-dirs, which
# depends on it, lstat()s the result from inside the guest: an observer, not the
# program's own report. The image's /etc/passwd maps agnos 900, agnos-llm 901 and
# user 1000 with primary gid 1001, so each owner below comes from that lookup.
if grep -aqF "completed (oneshot): agnos-init" <<< "$RUNTIME_OUT"; then
    echo "  OK: agnos-init ran as a oneshot and exited 0"
else
    echo "  FAIL: agnos-init did not complete"
    echo "$RUNTIME_OUT" | grep -aF 'agnos-init' | head -4 || true
    fail=1
fi
# Since 1.12.0 the socket directories are aethersafha's (uid 900), agent-memory is
# daimon's, the two device nodes are granted to video (44) and input (104), and the
# slice is 0711 so a delegated service can walk to its own cgroup.
for want in \
    'STAT-/run/agnos/agents=dir 0755 900:900' \
    'STAT-/run/agnos/plugins=dir 0755 900:900' \
    'STAT-/run/user/1000=dir 0700 1000:1001' \
    'STAT-/var/lib/agnos/agents=dir 0755 900:900' \
    'STAT-/var/lib/agnos/agent-memory=dir 0755 900:900' \
    'STAT-/var/lib/agnos/models=dir 0755 901:901' \
    'STAT-/var/log/agnos=dir 0750 0:0' \
    'STAT-/dev/input/event90=other 0660 0:104' \
    'STAT-/dev/fb0=other 0660 0:44' \
    'STAT-/dev/console=other 0660 0:1000' \
    'STAT-/sys/fs/cgroup/kybernet.slice=dir 0711 0:0'; do
    if grep -aqF "ST[kyb-agnos-dirs]-$want" <<< "$RUNTIME_OUT"; then
        echo "  OK: agnos-init layout: $want"
    else
        echo "  FAIL: agnos-init layout: no $want"
        echo "$RUNTIME_OUT" | grep -aF 'ST[kyb-agnos-dirs]' | head -12 || true
        fail=1
    fi
done

# --- identity: groups, device grants and cgroup delegation (1.12.0) -----------
# Every property is read from inside a non-root service and relayed by a root one.
# kyb-grant has aethersafha's identity (900:900 with video and input); kyb-nogrant is
# the same uid with no groups, the control arm, so a pass cannot come from nodes that
# anybody could open. event90 has no driver behind it, so a permitted open fails
# after the permission check, ENXIO (6); a refused one is EACCES (13). kyb-grant-user
# has agnoshi's identity (1000:1000, no groups) and opens the console agnos-init grants
# group 1000; kyb-nogrant is refused it.
for want in \
    'ST[kyb-grant]-Uid=900 900 900 900' \
    'ST[kyb-grant]-Gid=900 900 900 900' \
    'ST[kyb-grant]-Groups=44 104' \
    'ST[kyb-grant]-NoNewPrivs=1' \
    'ST[kyb-grant]-OPEN-/dev/input/event90=ERRNO=6' \
    'ST[kyb-grant]-OPEN-/dev/fb0=' \
    'ST[kyb-nogrant]-Uid=900 900 900 900' \
    'ST[kyb-nogrant]-OPEN-/dev/input/event90=ERRNO=13' \
    'ST[kyb-nogrant]-OPEN-/dev/fb0=ERRNO=13' \
    'ST[kyb-nogrant]-OPEN-/dev/console=ERRNO=13' \
    'ST[kyb-grant-user]-Uid=1000 1000 1000 1000' \
    'ST[kyb-grant-user]-Gid=1000 1000 1000 1000' \
    'ST[kyb-grant-user]-OPEN-/dev/console=OK' \
    'kybernet:   cgroup delegated: kyb-deleg' \
    'ST[kyb-deleg]-CGD-MKDIR=OK' \
    'ST[kyb-deleg]-CGD-MOVE=OK' \
    'ST[kyb-deleg]-CGD-NOW=/kybernet.slice/kyb-deleg/kyb-sub' \
    'ST[kyb-nodeleg]-CGD-MKDIR=ERRNO=13' \
    'ST[kyb-nodeleg]-CGD-MOVE=ERRNO=13'; do
    if grep -aqF "$want" <<< "$RUNTIME_OUT"; then
        echo "  OK: identity: $want"
    else
        echo "  FAIL: identity: no $want"
        echo "$RUNTIME_OUT" | grep -aE 'ST\[kyb-(grant|grant-user|nogrant|deleg|nodeleg)\]|delegat|MKNOD' | head -14 || true
        fail=1
    fi
done
for unwanted in 'ST[kyb-grant]-OPEN-/dev/fb0=ERRNO=13'; do
    if grep -aqF "$unwanted" <<< "$RUNTIME_OUT"; then
        echo "  FAIL: identity: present: $unwanted"
        fail=1
    else
        echo "  OK: identity: absent: $unwanted"
    fi
done
if grep -aqF "FAILED to start: kyb-ready-fail" <<< "$RUNTIME_OUT"; then
    echo "  OK: a service whose ready_check cannot pass is reported as failing to start"
else
    echo "  FAIL: kyb-ready-fail was not failed by its ready_check"
    echo "$RUNTIME_OUT" | grep -aF 'kyb-ready' | head -4 || true
    fail=1
fi

# ---------------------------------------------------------------------
# Confinement gate (1.5.2). The `kyb-confined` service in the staged config
# carries a real security policy — drop every capability, set no_new_privs
# — and reports its OWN /proc/self/status to /dev/console. So this asserts
# the policy actually took effect in the child, rather than trusting that
# kyb_pre_exec was invoked.
#
# It is also the only privileged validation of drop_cap_sets() available:
# the unit suite runs unprivileged, where every capability path
# short-circuits on the euid check, so capset(2) never actually executes
# there. Under QEMU kybernet is genuinely PID 1 as root and it does.
# No end-anchor: RUNTIME_OUT is built with `cat -v`, which renders the
# serial CR as a literal two-character "^M" BEFORE the tr, so every line
# ends in that text rather than in a real \r. Match the 16 hex zeros
# exactly instead.
if grep -qE '^CapEff:[[:space:]]*0{16}' <<< "$RUNTIME_OUT"; then
    echo "  OK: kyb-confined dropped all capabilities (CapEff=0)"
else
    echo "  FAIL: kyb-confined did not drop capabilities"
    echo "$RUNTIME_OUT" | grep -aE '^CapEff:' | head -2 || true
    fail=1
fi
if grep -qE '^NoNewPrivs:[[:space:]]*1' <<< "$RUNTIME_OUT"; then
    echo "  OK: kyb-confined has no_new_privs set"
else
    echo "  FAIL: kyb-confined missing no_new_privs"
    fail=1
fi

# 1.6.0: `"seccomp": "basic"` is applied AND is survivable.
#
# This is a regression test for a fatal defect, not a feature test. From 1.4.3
# to 1.6.0 the basic profile had no `execve` on its 37-syscall allowlist and
# denied with SECCOMP_RET_KILL_PROCESS, so the documented config key killed
# every service it was applied to — with SIGSYS, before the binary ran an
# instruction. Nothing caught it because no fixture had ever set the key, so
# `seccomp_apply` had never run in a gate on either arch.
#
# kyb-seccomp reports its own /proc/self/status, so both halves are asserted
# from inside the confined child: that it LIVED (there is output at all), and
# that the filter was really loaded (Seccomp: 2 = SECCOMP_MODE_FILTER).
if grep -qE '^Seccomp:[[:space:]]*2' <<< "$RUNTIME_OUT"; then
    echo "  OK: kyb-seccomp runs under a loaded filter (Seccomp=2, mode filter)"
else
    echo "  FAIL: kyb-seccomp produced no Seccomp line — the profile killed it, or was never applied"
    echo "$RUNTIME_OUT" | grep -aiE 'seccomp' | head -3 || true
    fail=1
fi
# --- health poll interval (1.6.7) --------------------------------------------
#
# `health_check.interval_ms` was parsed onto the HealthCheck struct and then
# ignored: the reactor polled on a hardcoded 30 s timer. That is not merely a
# slow poll — argonaut sizes the runtime watchdog as `interval * retries +
# timeout` from the service's OWN configured interval, so a service asking for
# 5 s and polled at 30 s carried a watchdog sized for a cadence it never got.
#
# kyb-health asks for interval_ms: 1000, so a correct kybernet re-arms the
# timer to 1 s and says so. The assertion is the LOG LINE rather than observed
# tick spacing: timing an interval inside a 5 s VM window would be asserting
# the outcome of a race (rule 36), whereas the line proves the config value
# reached timerfd_settime, which is the property that was missing.
if grep -aqF "health poll interval (s): 1" <<< "$RUNTIME_OUT"; then
    echo "  OK: health_check.interval_ms drove the poll timer (1s, from kyb-health)"
else
    echo "  FAIL: the health timer was not re-armed from config — interval_ms is ignored again"
    echo "$RUNTIME_OUT" | grep -aiE 'health poll interval' | head -2 || true
    fail=1
fi

# --- non-root services (1.6.9) -----------------------------------------------
#
# The whole uid/gid half of privdrop.cyr was unreachable: `drop_privileges` had
# no caller anywhere, there was no config key, and every service therefore ran
# as root. That is why the 1.6.3 sd_notify forgery analysis concluded the real
# exposure was one compromised service forging notifications ABOUT ANOTHER —
# with no uid separation, SO_PASSCRED's uid check excludes nobody.
#
# ⚠ THE ASSERTION IS THE UID, NOT THE SURVIVAL. A service that merely starts
# proves nothing; a root service starts too. kyb-nonroot reads its OWN
# /proc/self/status and records the Uid/Gid lines, so the value is observed
# from inside the dropped child.
#
# It cannot report directly: /dev/console is root's, and since 1.13.0 group 1000's,
# which is exactly the point — this uid has genuinely lost that access. It writes to
# /dev/shm (tmpfs mode=1777) and a root reader with an explicit depends_on
# surfaces it. The dependency is load-bearing, not decoration: without it the
# wave order is whatever the resolver produces and the reader can run first
# (standing rule 36 — the same trap that made kyb-limited pass on luck).
if grep -aqE '^NONROOT-Uid:[[:space:]]*65534' <<< "$RUNTIME_OUT"; then
    echo "  OK: service ran as uid 65534 — privilege drop reached the child"
elif grep -aqE '^NONROOT-Uid:[[:space:]]*0' <<< "$RUNTIME_OUT"; then
    echo "  FAIL: service ran as ROOT despite security.uid — the drop did not happen"
    fail=1
else
    echo "  FAIL: no NONROOT-Uid line — the service died, or the reader ran first"
    echo "$RUNTIME_OUT" | grep -aiE 'nonroot' | head -3 || true
    fail=1
fi

if grep -aqE '^NONROOT-Gid:[[:space:]]*65534' <<< "$RUNTIME_OUT"; then
    echo "  OK: gid dropped to 65534 as well"
else
    echo "  FAIL: gid was not dropped — setgid must precede setuid or it cannot happen"
    fail=1
fi

# --- capabilities AND a uid, together (1.6.14 HIGH-3) ------------------------
#
# ⚠ THE INTERSECTION OF THE TWO MOST IMPORTANT SECURITY KEYS, WHICH NO FIXTURE
# HAD EVER COMBINED. kyb-confined sets `capabilities` and no uid; kyb-nonroot
# sets a uid and no `capabilities`. Both passed, and the combination could not
# work at all: the capability step surrendered CAP_SETGID/CAP_SETUID before the
# privilege drop needed them, so `{"capabilities": [...], "uid": N}` — the
# canonical "bind a low port as an unprivileged user" policy — was accepted by
# the parser and made the service exit 126 every time. Two green fixtures, one
# on each axis, and the axis nobody crossed was broken.
#
# ⚠ THE TRAILING ANCHOR IS A NON-HEX BOUNDARY, NOT `[[:space:]]*$`. The serial
# capture carries a trailing carriage-return artefact that `$` will not see
# past, so an anchored match silently never fires — a green-looking assertion
# that can only ever FAIL, which is the mirror of the usual defect and just as
# useless. `([^0-9a-fA-F]|$)` still rejects a longer mask: 0x4004 does not
# match, 0x400 followed by anything non-hex does.
#
# CapAmb is the assertion that matters. Permitted alone would not survive
# execve of a plain binary, so a service can hold a capability in Prm and still
# reach main() with nothing: the AMBIENT set is what actually delivers it.
if grep -aqE '^CAPUID-Uid:[[:space:]]*65534' <<< "$RUNTIME_OUT"; then
    echo "  OK: capabilities+uid service ran as uid 65534"
elif grep -aqE '^CAPUID-Uid:[[:space:]]*0' <<< "$RUNTIME_OUT"; then
    echo "  FAIL: capabilities+uid service ran as ROOT — the drop did not happen"
    fail=1
else
    echo "  FAIL: no CAPUID-Uid line — the service never started (exit 126 = the 1.6.13 shape)"
    echo "$RUNTIME_OUT" | grep -aiE 'capuid' | head -3 || true
    fail=1
fi

# 0x400 = 1 << 10 = CAP_NET_BIND_SERVICE, and nothing else.
if grep -aqE '^CAPUID-CapAmb:[[:space:]]*0*400([^0-9a-fA-F]|$)' <<< "$RUNTIME_OUT"; then
    echo "  OK: CAP_NET_BIND_SERVICE is AMBIENT — it survives execve to the service"
else
    echo "  FAIL: the kept capability is not in the ambient set — a non-root service gets nothing"
    echo "$RUNTIME_OUT" | grep -aE '^CAPUID-Cap' | head -3 || true
    fail=1
fi

if grep -aqE '^CAPUID-CapBnd:[[:space:]]*0*400([^0-9a-fA-F]|$)' <<< "$RUNTIME_OUT"; then
    echo "  OK: the bounding set is exactly the keep-list — nothing can be regained"
else
    echo "  FAIL: the bounding set is not the keep-list"
    echo "$RUNTIME_OUT" | grep -aE '^CAPUID-CapBnd' | head -2 || true
    fail=1
fi

# --- Landlock (1.6.6) --------------------------------------------------------
#
# ⚠ THE THIRD CONFINEMENT MECHANISM, AND THE LAST ONE WITHOUT A FIXTURE.
# kyb-confined covers capabilities and no_new_privs; kyb-seccomp covers the
# filter; `"landlock"` reached landlock_restrict_self through kyb_pre_exec with
# NOTHING asserting it did anything. That is precisely the shape in which
# `"seccomp": "basic"` shipped for three releases killing every service it was
# applied to (standing rule 27).
#
# ⚠ THE ASSERTION IS THE DENIAL, NOT THE SURVIVAL. kyb-landlock is granted
# read-exec on /bin ONLY. It then reads a path inside the rule set and a path
# outside it, reporting both from INSIDE the confined child. "The service ran"
# proves nothing — an unconfined service also runs. Requiring BOTH outcomes is
# what makes this falsifiable: if Landlock silently did nothing, the outside
# read would succeed and this fails; if the ruleset were wrong in the other
# direction, the inside read would fail and this also fails.
#
# Note rule 29: sandbox_apply returns Ok(1) when the kernel has no Landlock
# (pre-5.13). The fixture sets "landlock_optional": false, so on such a kernel
# kyb_pre_exec fails the service closed rather than starting it unconfined —
# which surfaces here as the INSIDE read being absent, not as a false pass.
if grep -aqF "LL-OUTSIDE=DENIED" <<< "$RUNTIME_OUT"; then
    echo "  OK: landlock denied a path outside the rule set"
elif grep -aqF "LL-OUTSIDE=ALLOWED" <<< "$RUNTIME_OUT"; then
    echo "  FAIL: landlock did NOT deny a path outside its rule set — the sandbox is inert"
    fail=1
else
    echo "  FAIL: kyb-landlock produced no LL-OUTSIDE line — it never ran, or died"
    echo "$RUNTIME_OUT" | grep -aiE 'landlock|LL-' | head -3 || true
    fail=1
fi

if grep -aqF "LL-INSIDE=ALLOWED" <<< "$RUNTIME_OUT"; then
    echo "  OK: landlock still permitted a path inside the rule set"
else
    echo "  FAIL: landlock denied a path it was told to allow (or the child never ran)"
    echo "$RUNTIME_OUT" | grep -aiE 'LL-' | head -3 || true
    fail=1
fi

# ⚠ A DENIED `open` SAYS NOTHING ABOUT `truncate`. 1.6.14 HIGH-2.
#
# A Landlock ruleset governs only the operations named in `handled_access_fs`,
# and kybernet's mask was frozen at ABI v1 — which has no
# LANDLOCK_ACCESS_FS_TRUNCATE (1 << 14, ABI v3 / Linux 6.2). So every confined
# service could `truncate("/boot/vmlinuz", 0)` while `sandbox_from_config`
# returned Ok(0) "applied", and this pass could not see it because the fixture
# only ever called `sys_open(O_RDONLY)`. Measured on the dev box: open denied,
# truncate allowed, a 16-byte file reduced to 0.
#
# Since the uid drop is opt-in, the common shape is a ROOT service under
# Landlock, for which DAC imposes nothing either — so this reached every file
# on the filesystem.
if grep -aqF "LL-TRUNCATE=DENIED" <<< "$RUNTIME_OUT"; then
    echo "  OK: landlock denied truncate() on a path outside the rule set"
elif grep -aqF "LL-TRUNCATE=ALLOWED" <<< "$RUNTIME_OUT"; then
    echo "  FAIL: landlock allowed truncate() outside its rule set — file destruction is unconfined"
    fail=1
else
    echo "  FAIL: kyb-landlock produced no LL-TRUNCATE line — the fixture is stale or died"
    echo "$RUNTIME_OUT" | grep -aiE 'LL-' | head -3 || true
    fail=1
fi

# ⚠ THE PROBE THAT ASSERTS THE DENIAL RATHER THAN THE SURVIVAL. 1.6.19.
#
# Everything above proves a filter was LOADED. None of it proves the filter
# denies anything — an allowlist containing every syscall would pass all of it.
# kyb-seccomp-fixture runs as two services from ONE binary: kyb-seccomp-on
# under "seccomp": "basic", kyb-seccomp-off with no security block. It probes
# an off-list syscall (mkdirat) and an on-list one (getpid) and reports both,
# labelling each line with the seccomp mode it read from its own
# /proc/self/status rather than with an argv it was handed.
#
# ⚠ THE CONTROL ARM IS NOT DECORATION. A denial-only assertion cannot tell a
# working filter from a broken environment — if /dev/shm were read-only, the
# confined mkdirat would fail and a denial-only gate would call that a pass.
# The SC[0] assertions turn that into a failure. Both arms must be present.
if grep -aqF "SC[2]-MODE=2" <<< "$RUNTIME_OUT"; then
    echo "  OK: the seccomp probe ran under a loaded filter and could report (mode 2)"
else
    echo "  FAIL: no SC[2]-MODE=2 — the confined probe could not open /proc/self/status or /dev/console"
    echo "$RUNTIME_OUT" | grep -aF "SC[" | head -6 || true
    fail=1
fi

if grep -aqF "SC[2]-MKDIRAT=DENIED" <<< "$RUNTIME_OUT"; then
    echo "  OK: seccomp basic DENIED an off-list syscall (mkdirat) inside the child"
elif grep -aqF "SC[2]-MKDIRAT=ALLOWED" <<< "$RUNTIME_OUT"; then
    echo "  FAIL: seccomp basic PERMITTED mkdirat — the filter is inert"
    fail=1
else
    echo "  FAIL: kyb-seccomp-on produced no SC[2] line — it never ran, or the profile killed it"
    echo "$RUNTIME_OUT" | grep -aF "SC[" | head -6 || true
    fail=1
fi

# Standing rule 28: the default action is ERRNO(EPERM), not KILL_PROCESS, so a
# denied call is a normal failed call the program can report. Asserting the
# errno is what distinguishes that from a kill, from ENOENT (a missing
# /dev/shm) and from EACCES (an ordinary permission failure).
# ⚠ BOUNDED, NOT ANCHORED — AND `$` IS THE WRONG TOOL HERE.
#
# `grep -F "…ERRNO=1"` is a SUBSTRING match, so EACCES (13) and EEXIST (17)
# both satisfied it: the two errnos this assertion exists to rule out.
#
# ⚠ But `...=1$` does not work either, and the reason is a real trap in this
# script. RUNTIME_OUT is built as `cat -v "$LOG" | tr '\r' '\n'` (line 358).
# `cat -v` runs FIRST and renders the serial console's CR as the two literal
# characters `^M`, so by the time `tr` looks for a carriage return there is
# none left to translate — the `tr` is a no-op and **every line in RUNTIME_OUT
# ends in `^M`, not where its content ends.** An end-of-line anchor therefore
# fails on correct output. Verified: the harness went red on a passing board.
#
# `([^0-9]|$)` is what is actually wanted — it rejects a longer number while
# accepting the `^M` that really follows it.
if grep -aqE 'SC\[2\]-MKDIRAT_ERRNO=1([^0-9]|$)' <<< "$RUNTIME_OUT"; then
    echo "  OK: the denial is EPERM (rule 28's ERRNO default), not a kill and not ENOENT"
else
    echo "  FAIL: seccomp denial did not report EPERM — check which errno came back"
    echo "$RUNTIME_OUT" | grep -aF "MKDIRAT_ERRNO" | head -3 || true
    fail=1
fi

# ⚠ THE ASSERTION THAT A CONFINED DAEMON CAN STILL WAIT. 1.6.19.
#
# `chrono.sleep_ms` discards its syscall result, so when `basic` denied
# poll/ppoll the call was a SILENT no-op and a confined daemon's main loop
# busy-spun at 100% of a core — nothing errored, nothing crashed, and no
# survival-based assertion could have seen it. The only observable is elapsed
# time, so the fixture measures it and this asserts the measurement. Both arms:
# the control proves 50 ms of sleep is achievable in this environment at all.
for _sc_arm in 2 0; do
    if grep -aqF "SC[${_sc_arm}]-SLEEP=OK" <<< "$RUNTIME_OUT"; then
        echo "  OK: SC[${_sc_arm}] slept for the full 50 ms (poll/ppoll reaches the kernel)"
    elif grep -aqF "SC[${_sc_arm}]-SLEEP=NOSLEEP" <<< "$RUNTIME_OUT"; then
        echo "  FAIL: SC[${_sc_arm}] returned from a 50 ms sleep immediately — it would busy-spin"
        echo "$RUNTIME_OUT" | grep -aF "SLEEP_MS" | head -3 || true
        fail=1
    else
        echo "  FAIL: no SC[${_sc_arm}]-SLEEP line — that arm never ran"
        echo "$RUNTIME_OUT" | grep -aF "SC[" | head -8 || true
        fail=1
    fi
done

if grep -aqF "SC[2]-GETPID=ALLOWED" <<< "$RUNTIME_OUT"; then
    echo "  OK: seccomp basic still PERMITS an on-list syscall (getpid)"
else
    echo "  FAIL: seccomp basic denied getpid, which is on its own allowlist"
    echo "$RUNTIME_OUT" | grep -aF "SC[" | head -6 || true
    fail=1
fi

# The control arm. Same binary, same probe, no security block.
if grep -aqF "SC[0]-MKDIRAT=ALLOWED" <<< "$RUNTIME_OUT"; then
    echo "  OK: control arm (no seccomp) performed the SAME mkdirat successfully"
elif grep -aqF "SC[0]-MKDIRAT=DENIED" <<< "$RUNTIME_OUT"; then
    echo "  FAIL: mkdirat failed with NO filter applied — the confined denial above proves nothing"
    echo "$RUNTIME_OUT" | grep -aF "SC[0]" | head -4 || true
    fail=1
else
    echo "  FAIL: kyb-seccomp-off produced no SC[0] line — the control arm never ran"
    echo "$RUNTIME_OUT" | grep -aF "SC[" | head -6 || true
    fail=1
fi

if grep -qE '^Seccomp_filters:[[:space:]]*[1-9]' <<< "$RUNTIME_OUT"; then
    echo "  OK: kyb-seccomp has at least one filter installed"
else
    echo "  FAIL: kyb-seccomp reports no installed seccomp filter"
    fail=1
fi

# 1.5.5: cgroup limits are really in effect.
#
# kyb-limited reads its OWN cgroup back from inside the service, so these
# assert what the KERNEL accepted, not what kybernet logged. Each one is
# separately load-bearing:
#
#  - cgroup=/kybernet.slice/kyb-limited on a ONESHOT is the placement proof.
#    argonaut waits for a oneshot inside init_start_service and returns 0,
#    so under the pre-1.5.5 post-start create->move there was no surviving
#    pid and a oneshot got no cgroup at all. This can only pass because the
#    child joins itself in kyb_pre_exec, before exec.
#  - memory.max/pids.max echo the configured values exactly.
#  - subtree_control proves the controllers were enabled; without it the
#    limit files would not EXIST and every write would have been ENOENT.
#  - kyb-live carries no limits block, so its memory.max must read "max".
#    That control is what separates "kybernet wrote the value" from "the
#    file happened to already contain it".
if grep -aqF "LIMIT-cgroup=/kybernet.slice/kyb-limited" <<< "$RUNTIME_OUT"; then
    echo "  OK: oneshot was in its own cgroup before exec"
else
    echo "  FAIL: kyb-limited not placed in its cgroup"
    echo "$RUNTIME_OUT" | grep -aE '^LIMIT-cgroup' | head -1 || true
    fail=1
fi
if grep -aqF "LIMIT-memmax=67108864" <<< "$RUNTIME_OUT"; then
    echo "  OK: memory.max applied (64 MiB, read back from kernel)"
else
    echo "  FAIL: memory.max not applied"
    echo "$RUNTIME_OUT" | grep -aE '^LIMIT-memmax' | head -1 || true
    fail=1
fi
# ⚠ THE HARD CPU CAP. 1.6.17.
#
# kybernet could express `cpu.weight` — a RELATIVE share, meaning "this service
# matters less than its neighbours when they compete" — and could not express a
# ceiling, so no service could be told it may never exceed half a core. The
# blocker was mechanical: every other limit file takes one integer and `cpu.max`
# takes "<quota> <period>".
#
# 50000 against the kernel's default 100000 us period is 0.5 CPU, so the file
# must read back exactly "50000 100000" — the period proves kybernet wrote both
# halves rather than the kernel defaulting one.
# ⚠ A FAILED PREREQUISITE MUST BLOCK ITS DEPENDENTS. 1.6.17.
#
# `resolve_service_waves` only ORDERS the waves — a wave-N failure incremented
# `failed` and wave N+1 started regardless. So a service whose prerequisite did
# not come up was launched into a world without the thing it requires, and
# either exited nonzero immediately (an exit the operator has to trace back by
# hand) or ran degraded against missing state.
#
# kyb-prereq-fail cannot start: its binary does not exist. kyb-prereq-dep
# depends on it and prints PREREQ-DEP-RAN if it runs. The assertion that matters
# is the ABSENCE of that line — a service that merely started proves nothing,
# since it would have started before this change too.
#
# Note the cgroup count is 16, not 17, for 17 services: the FAILED service is
# prepared before argonaut is asked to start it and so owns a cgroup, while the
# SKIPPED one is caught before `_prepare_service_cgroup` and owns none. That
# asymmetry is deliberate and is what the count is pinning.
if grep -aqF "FAILED to start: kyb-prereq-fail" <<< "$RUNTIME_OUT"; then
    echo "  OK: a service with a missing binary fails to start"
else
    echo "  FAIL: kyb-prereq-fail did not fail — the fixture no longer proves anything"
    fail=1
fi

if grep -aqF "SKIPPED (prerequisite failed): kyb-prereq-dep" <<< "$RUNTIME_OUT"; then
    echo "  OK: a dependent of a failed service is SKIPPED, with the blocker named"
else
    echo "  FAIL: kyb-prereq-dep was not skipped — a failed prerequisite did not block it"
    echo "$RUNTIME_OUT" | grep -aiE 'prereq' | head -3 || true
    fail=1
fi

if grep -aqF "PREREQ-DEP-RAN" <<< "$RUNTIME_OUT"; then
    echo "  FAIL: kyb-prereq-dep RAN despite its prerequisite failing"
    fail=1
else
    echo "  OK: the dependent never executed — the skip is real, not just logged"
fi

if grep -aqE '^LIMIT-cpumax=50000 100000' <<< "$RUNTIME_OUT"; then
    echo "  OK: cpu.max applied (0.5 CPU, read back from kernel)"
else
    echo "  FAIL: cpu.max not applied — the hard CPU cap did not reach the kernel"
    echo "$RUNTIME_OUT" | grep -aE '^LIMIT-cpumax' | head -1 || true
    fail=1
fi

if grep -aqF "LIMIT-pidsmax=32" <<< "$RUNTIME_OUT"; then
    echo "  OK: pids.max applied (32, read back from kernel)"
else
    echo "  FAIL: pids.max not applied"
    echo "$RUNTIME_OUT" | grep -aE '^LIMIT-pidsmax' | head -1 || true
    fail=1
fi
# cpu.weight and memory.high exercise the OTHER controllers, and together
# they are the regression test for cgroup_apply_limits' fail-fast bug: the
# write order is memory.max -> memory.high -> cpu.weight -> pids.max, and
# before 1.5.5 the first Err abandoned every later file. pids.max asserting
# above while cpu.weight asserts here means all four were attempted.
if grep -aqF "LIMIT-cpuweight=250" <<< "$RUNTIME_OUT"; then
    echo "  OK: cpu.weight applied (250, read back from kernel)"
else
    echo "  FAIL: cpu.weight not applied"
    echo "$RUNTIME_OUT" | grep -aE '^LIMIT-cpuweight' | head -1 || true
    fail=1
fi
if grep -aqF "LIMIT-memhigh=50331648" <<< "$RUNTIME_OUT"; then
    echo "  OK: memory.high applied (48 MiB, read back from kernel)"
else
    echo "  FAIL: memory.high not applied"
    echo "$RUNTIME_OUT" | grep -aE '^LIMIT-memhigh' | head -1 || true
    fail=1
fi
if grep -aqE '^LIMIT-ctrl=.*memory.*pids' <<< "$RUNTIME_OUT"; then
    echo "  OK: cgroup subtree_control enables memory + pids"
else
    echo "  FAIL: cgroup controllers not enabled on the slice"
    echo "$RUNTIME_OUT" | grep -aE '^LIMIT-ctrl' | head -1 || true
    fail=1
fi
if grep -aqF "LIMIT-unlimited=max" <<< "$RUNTIME_OUT"; then
    echo "  OK: unlimited service reads memory.max=max (control case)"
else
    echo "  FAIL: control case wrong — kyb-live should be unlimited"
    echo "$RUNTIME_OUT" | grep -aE '^LIMIT-unlimited' | head -1 || true
    fail=1
fi

# 1.5.1: no boot stage may fail in the harness. Before 1.5.1 this could not
# have fired — execute_boot_stage returned 1 for all eleven stages, so
# init_mark_step_failed was unreachable and a stage failure was structurally
# impossible to observe. Now that stages do real work, a FATAL here means a
# stage genuinely did not do its job.
if grep -aqF "FATAL: required boot stage failed" <<< "$RUNTIME_OUT"; then
    echo "  FAIL: a required boot stage failed"
    echo "$RUNTIME_OUT" | grep -aF "FATAL: required boot stage failed" | head -3 || true
    fail=1
else
    echo "  OK: no boot stage failed"
fi

# Boot-time budget. The gate is KYB_MS, kybernet's own span, NOT wall time.
#
# History worth keeping: 1.5.0 raised this to 6000 because the harness
# booted BOOT_MINIMAL, whose default set includes `daimon` — and daimon's
# ready check is 10 x 200 ms of TCP connects against port 8090, which
# nothing in the initramfs listens on because its binary is not staged.
# That 2000 ms was argonaut correctly waiting on a service that could never
# come up, not kybernet being slow.
#
# 1.5.1 moved the harness to BOOT_RECOVERY, whose sequence is the four
# early stages plus boot-complete and whose default service set is empty.
# The retry disappears with it and boots land at ~650 ms again. If this ever
# needs raising, find out what is actually slow first — do not just move the
# number. (1.6.1 did exactly that and found 82% of the old number was the
# runner's kernel, which is why the gate moved to KYB_MS.)
#
# ⚠ THE BUDGET HAS A BOOT OF ITS OWN, WHOSE CLOCK COUNTS THE GUEST'S INSTRUCTIONS AND NOT
# THE HOST'S TIME (1.13.0). Until then each serial line of the KVM boot above was stamped
# on the host, so the span held whatever else the host was doing. One tree read about 800
# ms at best and 1008 to 1314 on a host at load 30, against a budget of 1200. The best of three
# boots counted (1.10.1), and on a host that stayed busy all three went over it with nothing
# wrong in kybernet. Under -icount this boot gets 2 ns of guest time per instruction, and a
# sleep is skipped over. Standing rule 37.
#
# The stamps are the guest kernel's own, from its `Run /sbin/init` to its `reboot: Power
# down`: all of PID 1 and none of the kernel's boot. loglevel=7 is what shows them.
#
# 950 ms against 543 to 630 over 144 images, on Ubuntu 26.04's azure kernel and on Arch's,
# at load 1 to 47. That is the room 1200 ms left the 800: a boot that takes 0.32 to 0.4 s
# longer fails.
ICOUNT="shift=1,sleep=off"
timeout "$TIMED_TIMEOUT_S" qemu-system-x86_64 \
    -kernel "$KERNEL" -initrd "$INITRAMFS" \
    -append "console=ttyS0 panic=5 rdinit=/sbin/init kybernet.harness=1 loglevel=7" \
    -accel tcg -cpu max -icount "$ICOUNT" -m 512M -nographic -no-reboot \
    -serial mon:stdio > "$TIMED_LOG" 2>&1 \
    || boot_ended "$?" "timed boot" "$TIMED_TIMEOUT_S" "$TIMED_LOG" || fail=1
_assert_no_panic "$(cat -v "$TIMED_LOG")" "timed boot"

# When the guest printed the kernel line $1, in ms of its own clock, or nothing. Some
# kernels put the task between the stamp and the text. ⚠ `|| true` IS LOAD-BEARING
# (standing rule 40): a boot that never printed the line is what this has to report, and
# without it `set -e` ends the script there (1.6.13 MEDIUM-11).
_guest_ms() {
    { grep -aoE "\[ *[0-9]+\.[0-9]+\](\[ *[A-Z][0-9]+\])? $1" "$TIMED_LOG" || true; } \
        | awk -F'[][ ]+' 'NR == 1 { printf "%d", $2 * 1000 }'
}
T_START=$(_guest_ms 'Run /sbin/init as init process')
T_END=$(_guest_ms 'reboot: Power down')
echo ""
if [ -z "$T_START" ] || [ -z "$T_END" ] || ! grep -aqF "phase 9: harness done" "$TIMED_LOG"; then
    # A boot that gave up early powers off early, and would be a fast one.
    echo "  FAIL: could not time kybernet's span: the timed boot did not go from its start through"
    echo "        phase 9 to its power-down"
    tail -n 8 "$TIMED_LOG" | cat -v | sed 's/^/        | /' || true
    fail=1
else
    KYB_MS=$((T_END - T_START))
    echo "  kybernet span: ${KYB_MS} ms (budget: ${BUDGET_MS} ms, counted in instructions)"
    if [ "$KYB_MS" -gt "$BUDGET_MS" ]; then
        echo "  FAIL: kybernet exceeded its boot budget: ${KYB_MS} ms of ${BUDGET_MS}"
        echo "        ⚠ a busy host does not explain it: kybernet, or a service it waits for,"
        echo "        does more."
        fail=1
    fi
fi

# Wall time is retained as a LOOSE liveness ceiling only — it catches a hang
# that never reaches the shutdown marker at all. It is deliberately far above
# anything a real runner produces (measured tail: 4269 ms under contention on
# direct KVM; nested is slower) because its job is "did this board die", not
# "is kybernet fast".
echo "  boot wall time: ${WALL_MS} ms (ceiling: ${WALL_CEILING_MS} ms, includes qemu + kernel)"
if [ "$WALL_MS" -gt "$WALL_CEILING_MS" ]; then
    echo "  FAIL: wall time exceeded the liveness ceiling — the VM is not just slow"
    fail=1
fi

# ---------------------------------------------------------------------
# Reactor gate (1.4.2) — the pass above NEVER enters the event loop.
#
# `kybernet.harness=1` shuts down at phase 9 before the reactor starts, so
# for four audits no release gate executed a single loop iteration. That is
# exactly how CRITICAL-1 shipped: health/watchdog timerfds were registered
# level-triggered and never drained, so ~10 s after every real boot PID 1
# span at 100% CPU forever — invisible to a gate that stops at phase 9.
#
# This second pass boots with `kybernet.harness=loop`, which runs the real
# loop for 5 s with short timer intervals and prints its wakeup count. A
# reactor that sleeps between ticks wakes a handful of times; a spinning
# one reported ~340,000/sec when measured against the unfixed tree.
# ⚠ NOT GUARDED ON `$fail`. Until 1.6.1 this whole block sat inside
# `if [ $fail -eq 0 ]`, so ANY pass-1 marker failure silently skipped it —
# and pass 1 has ~25 assertions, several of which have been flaky. Standing
# rule 23 exists because this was then the ONLY gate that executed a reactor
# iteration; making it conditional on everything else passing meant the
# rule was one unrelated failure away from not being enforced, with no
# line in the output saying so. It is a separate boot with its own log and
# its own assertions: it costs one qemu invocation and it always runs.
# `fail` keeps accumulating across both passes.
echo ""
echo "=== reactor gate (kybernet.harness=loop) ==="
LOOP_LOG=$(mktemp /tmp/kybernet-reactor.XXXXXX.log)
timeout "$TIMEOUT" qemu-system-x86_64 \
    -kernel "$KERNEL" \
    -initrd "$INITRAMFS" \
    -append "console=ttyS0 panic=5 rdinit=/sbin/init kybernet.harness=loop loglevel=3" \
    $ACCEL_FLAGS \
    -m 512M \
    -nographic \
    -no-reboot \
    -serial mon:stdio 2>&1 | tee "$LOOP_LOG" | grep -E "reactor|kybernet: shutdown|Attempted to kill init" \
    || boot_ended "${PIPESTATUS[0]}" "reactor" "$TIMEOUT" "$LOOP_LOG" || fail=1

LOOP_OUT=$(cat -v "$LOOP_LOG" | tr '\r' '\n')
WAKEUPS=$(echo "$LOOP_OUT" | sed -n 's/.*reactor wakeups=\([0-9][0-9]*\).*/\1/p' | tail -1)

if [ -z "$WAKEUPS" ]; then
    echo "  FAIL: reactor gate produced no wakeup count"
    fail=1
else
    # 5s window, 250ms epoll timeout, 1s watchdog + 2s health ticks.
    # Correct behaviour is ~20-30 wakeups. Anything in the thousands
    # means the reactor is spinning instead of sleeping.
    echo "  reactor wakeups: ${WAKEUPS} (ceiling: ${WAKEUP_CEILING})"
    if [ "$WAKEUPS" -gt "$WAKEUP_CEILING" ]; then
        echo "  FAIL: reactor is spinning — a timerfd is not being drained"
        fail=1
    else
        echo "  OK: reactor sleeps between ticks"
    fi
fi
if grep -aqE "Attempted to kill init|Kernel panic" "$LOOP_LOG"; then
    echo "  FAIL: kernel panicked in reactor mode"
    fail=1
fi

# 1.5.4 deferred-restart gate. `kyb-crash` is /bin/false, so argonaut
# raises CRASH_RESTART with an exponential backoff on every exit. The
# SIGCHLD handler must only SCHEDULE; the reactor's restart tick performs
# the relaunch once the delay elapses. Only observable here — the
# boot-only pass shuts down before the reactor starts.
#
# Pre-1.5.4 the backoff was passed as init_restart_service's
# stop_timeout_ms and discarded, so a crash-looping service was
# relaunched as fast as it could die.
if grep -aqF "restart scheduled: kyb-crash" <<< "$LOOP_OUT"; then
    echo "  OK: crash restart scheduled (not run inline)"
else
    echo "  FAIL: no deferred restart scheduled for kyb-crash"
    fail=1
fi
if grep -aqF "restarted: kyb-crash" <<< "$LOOP_OUT"; then
    echo "  OK: restart tick performed the relaunch"
else
    echo "  FAIL: restart tick never relaunched kyb-crash"
    fail=1
fi
# And no sooner than the delay argonaut asked for: 1 s, then twice the one before (1.13.0).
# PID 1 stamps both ends, [WARN] at the exit and [ENTER] at the relaunch. A slow boot can
# only make a pause longer, so the least it may be is no race (standing rule 36). The 10 ms
# are for the stamp and the queue, which read different clocks.
_PAUSES=$(awk '
match($0, /\[[0-9]+\] \[(WARN|ENTER)\] kyb-crash/) {
    ms = substr($0, RSTART + 1) / 1000000
    if (index($0, "WARN")) { ended = ms; next }
    if (!ended) next
    n++; due = due ? due * 2 : 1000
    said = said (said ? ", " : "") sprintf("%d ms of %d", ms - ended, due)
    if (ms - ended < due - 10) soon++
    ended = 0
}
END { print n + 0, soon + 0, said }' <<< "$LOOP_OUT")
read -r _NP _SOON _SAID <<< "$_PAUSES"
if [ "$_NP" -ge 1 ] && [ "$_SOON" -eq 0 ]; then
    echo "  OK: kyb-crash waited out its delay before each restart: ${_SAID}"
else
    echo "  FAIL: kyb-crash did not wait out its delay before each restart: ${_SAID:-no restart}"
    fail=1
fi

# 1.6.1 — the health-check and watchdog tick BODIES actually execute.
#
# Before this fixture, `grep -rn health_check qemu/` returned nothing, so
# init_poll_health recorded nothing for any service and both tick handlers
# drained empty vecs on every reactor tick. The reactor gate proved the
# DRAINS happen (audit rule 13) and nothing more — every
# restart-on-threshold and watchdog path from 1.5.4 was dead code in
# practice. Worth stating plainly: with no health_check configured there
# is NO WATCHDOG AT ALL, because init_check_watchdog's only non-startup
# arm is health-check-driven.
#
# kyb-health fails deterministically: a TCP connect to 127.0.0.1:9
# (discard), which nothing in the initramfs listens on.
#
# ⚠ TWO SERVICES, BECAUSE ONE SERVICE MADE THE TWO ASSERTIONS A RACE. 1.7.2.
# Until 1.7.2 kyb-health (retries 1) carried both. argonaut's watchdog deadline
# is interval * retries + timeout = 1.2 s, the loop-mode watchdog ticks every
# 1 s and the health tick every 2 s, so the first probe and the kill both fell
# around the 2 s mark. When the watchdog tick was handled first, the service was
# killed before any probe ran, and "health check failed" never appeared. KVM
# always ordered them the same way. The aarch64 gate under TCG did not, and
# standing rule 36 says a gate must not assert the outcome of a race. Now
# kyb-health has retries 10 (deadline 10.2 s, outside the window), so its probe
# is always what acts first, and kyb-wdog has retries 1, so its kill is always
# observed. Each assertion now has one service and no ordering to depend on.
# ⚠ THE DEADLINE RUNS FROM THE SERVICE'S START, NOT THE REACTOR'S. On a slow boot the two
# were ten seconds apart until 1.13.0, and kyb-health was killed inside the window after
# one probe. It starts in the last wave now, right before the reactor.
#
# 1.6.1 — PID 1 reaps a child it did not start.
#
# kyb-orphan backgrounds `sleep 0.2` and exits, so the sleep is reparented
# to init and must be collected by reap_child (src/lib/reaper.cyr) on
# SIGCHLD, as a child that is no service's. This is the property
# qemu/boot-crash-test.sh was written for; that script booted with
# -m 256M, which audit rule 8 says fails alloc_init outright, so it has
# been retired in favour of asserting it here where it actually runs.
# ⚠ ASSERTED AT LAST, IN THE REACTOR PASS, AFTER ELEVEN RELEASES OF
# "NOT ASSERTED". The fixture exercised the orphan path from 1.6.1 but
# nothing observable came out of it, because the count was thrown away.
# Since 1.6.12 handle_sigchld logs "reaped orphans: N".
#
# ⚠ IT IS ASSERTED IN THE REACTOR PASS AND NOT THE BOOT PASS, WHICH IS
# STANDING RULE 41. handle_sigchld is reachable from exactly one place:
# the event loop's TOKEN_SIGNAL arm. kybernet.harness=1 shuts down at
# phase 9 BEFORE the reactor starts, so under that mode the orphan's
# SIGCHLD sits queued in the signalfd and is never handled. Asserting it
# there would fail confidently for a feature that works.

if grep -aqE "reaped orphans: [1-9]" <<< "$LOOP_OUT"; then
    echo "  OK: PID 1 reaped a child it did not start (orphan count surfaced)"
else
    echo "  FAIL: no orphan reap observed: kyb-orphan's child was not collected"
    echo "$LOOP_OUT" | grep -aiE 'orphan|reaped' | head -5 || true
    fail=1
fi

# ⚠ A COMMAND CHECK RUNS UNDER ITS SERVICE'S CONFINEMENT (argonaut 1.18.0), through
# kyb_pre_exec, which argonaut's own suite never runs: it tests a hook of its own. The
# service only sleeps, so these lines can come only from its check, and the ST label is
# the check's own cgroup: a check that was not placed reports under another name. A
# check the policy broke would fail, so kyb-hc-conf must also stay healthy (standing
# rules 27 and 41: reactor-driven, so this pass).
for _want in "ST[kyb-hc-conf]-Seccomp=2" "ST[kyb-hc-conf]-NoNewPrivs=1" \
    "ST[kyb-hc-conf]-CapEff=0000000000000000" "ST[kyb-hc-conf]-DONE=1"; do
    if grep -aqF "$_want" <<< "$LOOP_OUT"; then
        echo "  OK: the command check reported from inside its service: $_want"
    else
        echo "  FAIL: no confined report from the command check: $_want"
        echo "$LOOP_OUT" | grep -aE 'kyb-hc-conf|pre-exec' | head -5 || true
        fail=1
    fi
done
if grep -aqF "health check failed: kyb-hc-conf" <<< "$LOOP_OUT"; then
    echo "  FAIL: the confined command check failed, so the policy broke the check"
    fail=1
else
    echo "  OK: the confined command check passed"
fi

# ⚠ THE RELOAD PATH. Until 1.9.0 no gate had ever run reload_config, on either arch.
# kyb-hup sends SIGHUP twelve times, swapping between two configs that differ only in
# their credential. The tree of each reload now lives in a generation that gets reset,
# so a pointer left behind is a use-after-free in PID 1, and the credential is the
# pointer reload_config reads after the load. The floors sit well under 12 because
# signals sent before the reactor starts coalesce, which depends on the machine (rule 36).
# The arena figure is the leak itself: a reload used to add 54,580 bytes on this config.
# Since 1.10.0 the configs also carry an edge block with baselines, so every pointer a
# load can keep is exercised.
_RELOADS=$(echo "$LOOP_OUT" | grep -acF "config reload successful" || true)
if [ "$_RELOADS" -ge 5 ]; then
    echo "  OK: PID 1 reloaded its config ${_RELOADS} times"
else
    echo "  FAIL: expected at least 5 reloads, saw ${_RELOADS}"
    echo "$LOOP_OUT" | grep -aE 'SIGHUP|reload' | head -6 || true
    fail=1
fi
_COMMITS=$(echo "$LOOP_OUT" | sed -n 's/.*config reload: generations committed: \([0-9][0-9]*\).*/\1/p' | tail -1)
if [ "${_COMMITS:-0}" = "$_RELOADS" ]; then
    echo "  OK: every reload moved to its new generation (${_COMMITS})"
else
    echo "  FAIL: ${_RELOADS} reloads but ${_COMMITS:-0} generation commits; the next one resets a tree in use"
    fail=1
fi
_ROTATED=$(echo "$LOOP_OUT" | grep -acF "config reload: emergency credential CHANGED" || true)
if [ "$_ROTATED" -ge 4 ]; then
    echo "  OK: reloads saw the credential change ${_ROTATED} times, the old one read from the previous tree"
else
    echo "  FAIL: the credential changed on ${_ROTATED} reloads; a tree reset too early reads the new record as the old one"
    fail=1
fi
_ARENA=$(echo "$LOOP_OUT" | sed -n 's/.*config reload: arena bytes in use: \([0-9][0-9]*\).*/\1/p')
_A2=$(echo "$_ARENA" | sed -n 2p)
_AN=$(echo "$_ARENA" | tail -1)
_AC=$(echo "$_ARENA" | grep -c . || true)
if [ -n "$_A2" ] && [ "$_AC" -ge 3 ]; then
    _PER=$(( (_AN - _A2) / (_AC - 2) ))
    if [ "$_PER" -le 8192 ]; then
        echo "  OK: a reload adds ${_PER} bytes to PID 1's arena (ceiling 8192)"
    else
        echo "  FAIL: a reload adds ${_PER} bytes to PID 1's arena, the parse is leaking again"
        fail=1
    fi
else
    echo "  FAIL: no arena figures from the reloads (${_AC} lines)"
    fail=1
fi
# ⚠ ZERO, NOT A CEILING (1.10.0). The figure above spans whatever else the reactor did
# between two reloads. This one is reload_config's own, read on its way in and out, and
# past the two reloads that build the generations nothing it does may touch this arena,
# because the arena is never reset and a SIGHUP has no limit.
_SPENT=$(echo "$LOOP_OUT" | sed -n 's/.*config reload: arena bytes spent: \([0-9][0-9]*\).*/\1/p')
_SN=$(echo "$_SPENT" | grep -c . || true)
_SMAX=$(echo "$_SPENT" | tail -n +3 | sort -n | tail -1)
if [ "$_SN" -ge 4 ] && [ "${_SMAX:-1}" = "0" ]; then
    echo "  OK: past the first two, $(( _SN - 2 )) reloads spent no arena at all"
else
    echo "  FAIL: a reload spent arena after the generations were built (${_SN} figures, most ${_SMAX:-none}):"
    echo "$_SPENT" | tr '\n' ' ' || true
    echo ""
    fail=1
fi
# A reload reaches argonaut's start timeout, and b's 90 is rejected without disturbing
# what a set: once 120000 is in force no other value may appear (standing rule 25).
_TMOS=$(echo "$LOOP_OUT" | sed -n 's/.*config: oneshot and forking start timeout (ms): \([0-9][0-9]*\).*/\1/p')
_TAFTER=$(echo "$_TMOS" | sed -n '/^120000$/,$p' | sort -u)
if [ "$_TAFTER" = "120000" ]; then
    echo "  OK: a reload set the start timeout, and a rejected value left it standing"
else
    echo "  FAIL: start timeouts across the reloads: $(echo "$_TMOS" | tr '\n' ' ')"
    fail=1
fi
if grep -aqF "start_timeout_ms must be an integer in 1000..3600000 - REJECTED" <<< "$LOOP_OUT"; then
    echo "  OK: the out-of-range start timeout was rejected with its reason"
else
    echo "  FAIL: no reload rejected reload-b's start_timeout_ms"
    fail=1
fi

# ⚠ THE LAST EVENT OF EACH KIND SPENDS NOTHING (1.10.1). This arena is never reset and
# these handlers run for the life of the system. A leak spends on every event, so it
# spends on the last one, and lazy setup spends early, so it cannot. Which early event
# pays for it depends on timing: under TCG the first health tick saw no failure, and the
# second paid for the first failure's strings. So nothing here asks when (standing rule
# 36). Each event zeroes its kind's figure, and only the spend reported after the last
# event survives. 16 bytes of it may be an audit action box, new for that event type.
_LASTS=$(echo "$LOOP_OUT" | awk '
/service exited: / { last["sigchld"] = 0; n["sigchld"] = n["sigchld"] + 1 }
/health check failed: / { last["health tick"] = 0; n["health tick"] = n["health tick"] + 1 }
/restarted: / { last["restart tick"] = 0; n["restart tick"] = n["restart tick"] + 1 }
/reactor: [a-z ]* spent: / { h = $0; sub(/.*reactor: /, "", h); sub(/ spent: .*/, "", h)
    v = $0; sub(/.* spent: /, "", v); last[h] = v + 0 }
END { printf "%d %d %d %d %d %d\n", n["sigchld"], last["sigchld"], n["health tick"], last["health tick"], n["restart tick"], last["restart tick"] }
')
read -r _NEX _LEX _NHF _LHF _NRS _LRS <<< "$_LASTS"
if [ "$_NEX" -ge 3 ] && [ "$_NHF" -ge 2 ] && [ "$_NRS" -ge 2 ]; then
    echo "  OK: those handlers had work: ${_NEX} exits, ${_NHF} failed probes, ${_NRS} restarts"
else
    echo "  FAIL: too few events to judge the handlers: ${_NEX} exits, ${_NHF} failed probes, ${_NRS} restarts"
    fail=1
fi
for _p in "exit:$_LEX" "failed probe:$_LHF" "restart:$_LRS"; do
    if [ "${_p##*:}" -le 16 ]; then
        echo "  OK: the last ${_p%%:*} spent ${_p##*:} bytes of PID 1's arena"
    else
        echo "  FAIL: the last ${_p%%:*} spent ${_p##*:} bytes of PID 1's arena, so every one does"
        echo "$LOOP_OUT" | grep -aE 'reactor: .* spent' | head -10 || true
        fail=1
    fi
done

if grep -aqF "health check failed: kyb-health" <<< "$LOOP_OUT"; then
    echo "  OK: health tick body executed and reported a failing check"
else
    echo "  FAIL: no health-check failure observed — the tick body never ran"
    echo "$LOOP_OUT" | grep -aiE 'health' | head -3 || true
    fail=1
fi

# ⚠ THE WATCHDOG KILL RAN ON EVERY REACTOR PASS AND NOTHING ASSERTED IT.
# 1.6.16 LOW-5.
#
# `init_poll_health` and `init_check_watchdog` are INDEPENDENT paths: the
# assertion above covers the probe, and nothing covered the kill. So a
# regression that stopped the watchdog killing while leaving the probe intact
# left all 66 properties green with PID 1 having no runtime watchdog at all — a
# wedged service never killed, never restarted, which is the exact failure the
# watchdog exists to prevent.
#
# The concrete regression this guards is the one CLAUDE.md already warns about:
# writing `managed_svc_set_last_hc` on a FAILED probe would silence the watchdog,
# and that is a plausible edit while touching argonaut's `_hc_is_due` scheduling.
#
# Same shape as `"seccomp": "basic"` (rule 27) except HARDER to notice — there
# the fixture was missing, here the fixture exists and drives the path, and only
# the assertion was absent. Verified present in a real loop boot before being
# asserted, and verified to go red by stubbing argonaut's `init_enforce_watchdog`.
#
# Deliberately NOT asserting "watchdog restart scheduled": measured absent under
# this fixture and correctly so — the restart half is already covered by the
# `restarting:` / `restarted:` assertions above.
if grep -aqF "watchdog killed: kyb-wdog" <<< "$LOOP_OUT"; then
    echo "  OK: the watchdog actually KILLED the unhealthy service (kyb-wdog)"
else
    echo "  FAIL: the watchdog never killed kyb-wdog — its 1.2 s deadline passed and the kill path did not run"
    echo "$LOOP_OUT" | grep -aiE 'watchdog|kyb-wdog' | head -5 || true
    fail=1
fi

# ⚠ THESE LIVE IN THE REACTOR PASS, NOT THE BOOT PASS, AND THAT IS THE WHOLE
# POINT OF STANDING RULE 23. `handle_notify_msg` is only ever called from the
# event loop (main.cyr's TOKEN_NOTIFY arm). `kybernet.harness=1` shuts down at
# phase 9 BEFORE the reactor starts, so under that mode the fixture's datagrams
# sit unread in the socket queue and are discarded at shutdown. I put them in
# the boot pass first and got five failures for a feature that works: the gate
# was asserting the outcome of code it had arranged never to run.
# --- sd_notify (1.6.3) — REACTOR PASS -----------------------------------------------------
#
# ⚠ THIS IS THE PASS THAT DID NOT EXIST. Before 1.6.3 `grep -rn notify qemu/`
# returned nothing: kybernet bound the socket, registered it with epoll and
# wrote a handler, and no release gate had ever delivered a datagram to it.
# Same shape as `"seccomp": "basic"`, which shipped for three releases killing
# every service it was applied to (standing rule 27).
#
# kyb-notify sends four datagrams as a real supervised service, so the kernel
# stamps SCM_CREDENTIALS with a pid kybernet knows. Each assertion below proves
# a different half of the path.

# 1. The datagram was ACCEPTED and ATTRIBUTED to the sending service. This is
#    the whole authentication story: before 1.6.3 nothing set SO_PASSCRED and
#    the receive passed a NULL src_addr, so kybernet could not have named the
#    sender even in principle.
# ⚠ THE STRING CHANGED AT 1.6.8 AND THAT IS THE ASSERTION. Before argonaut
# 1.13.6 a READY could only be logged as an observation ("notify: ready: X")
# because no service was ever awaiting one — every type went STATE_RUNNING the
# instant fork+exec returned. kyb-notify is now `"type": "notify"`, so it is
# left STATE_STARTING and its own authenticated READY=1 is what promotes it.
# Matching the PROMOTION line rather than the observation line is what makes
# this prove a state transition instead of a log statement.
if grep -aqF "notify: READY - service is now running: kyb-notify" <<< "$LOOP_OUT"; then
    echo "  OK: READY promoted a type=notify service from STARTING to RUNNING"
elif grep -aqF "notify: ready: kyb-notify" <<< "$LOOP_OUT"; then
    echo "  FAIL: READY was logged but did NOT promote the service — is the type notify?"
    fail=1
else
    echo "  FAIL: no attributed READY — SO_PASSCRED, the drain, or attribution is broken"
    echo "$LOOP_OUT" | grep -aiE 'notify' | head -5 || true
    fail=1
fi

# 2. STATUS= first, READY= second. The pre-1.6.3 classifier compared at offset
#    0 and returned the FIRST match, so this ordering — the one systemd's own
#    docs show — silently LOST the readiness notification. The fixture sends
#    both a plain READY and a STATUS-then-READY datagram; two accepted READY
#    lines proves the multiline scan works.
# ⚠ COUNT BOTH FORMS. The fixture sends two READY datagrams: a plain one and a
# STATUS-then-READY one. The FIRST promotes the service and logs the promotion
# line; the second finds it already RUNNING and logs the observation line,
# because init_notify_ready is idempotent. Counting only the observation string
# therefore sees 1, not 2 — and would fail on correct behaviour.
_ready_n=$(echo "$LOOP_OUT" | grep -acE "notify: (READY - service is now running|ready): kyb-notify" || true)
if [ "$_ready_n" -ge 2 ]; then
    echo "  OK: READY found after a STATUS line (multiline scan)"
else
    echo "  FAIL: only one READY seen — the STATUS-then-READY datagram lost its READY"
    fail=1
fi

# 3. WATCHDOG is accepted and attributed but explicitly NOT honoured. The only
#    refreshable deadline is managed_svc_last_hc, which already means "the last
#    health check PASSED" — refreshing it on a self-reported ping would let a
#    wedged service silence a probe kybernet actually ran and saw fail.
if grep -aqF "notify: watchdog ping: kyb-notify" <<< "$LOOP_OUT"; then
    echo "  OK: WATCHDOG ping accepted and refreshed the notify deadline"
else
    echo "  FAIL: watchdog ping was not accepted"
    fail=1
fi

# 4. The status text reached the log SANITISED. The fixture sends an ESC
#    sequence; a raw ESC byte on the console means attacker-controlled text is
#    reaching dmesg unfiltered.
if grep -aqF "notify: status: kyb-notify" <<< "$LOOP_OUT"; then
    if grep -aq 'esc\.\[31mred' <<< "$LOOP_OUT"; then
        echo "  OK: status text sanitised (ESC replaced)"
    else
        echo "  FAIL: status line present but the ESC byte was not sanitised"
        echo "$LOOP_OUT" | grep -aiE 'notify: status' | head -3 || true
        fail=1
    fi
else
    echo "  FAIL: no attributed status line"
    fail=1
fi

# 4b. ⚠ A FORGED MAINPID IS REFUSED. This is the assertion that distinguishes
#     authentication from authorisation. kyb-notify is authenticated, attributed
#     and entirely legitimate — and it claims MAINPID=1, which is kybernet
#     itself and is emphatically not in its cgroup. Honouring it would point
#     kybernet's supervision, and eventually its kill path, at PID 1.
#
#     It also sends MAINPID=-1, which `str_to_int` would have read as -1: from
#     PID 1 that value handed to kill(2) is every process on the machine.
#
#     Both must be refused, and the counter proves it rather than the absence
#     of a crash.
if grep -aqF "notify: MAINPID not in this service's cgroup - REFUSED" <<< "$LOOP_OUT"; then
    echo "  OK: a forged MAINPID (pid 1) was refused on cgroup membership"
else
    echo "  FAIL: forged MAINPID was not refused — authorisation check missing"
    echo "$LOOP_OUT" | grep -aiE 'mainpid' | head -3 || true
    fail=1
fi

if grep -aqF "notify: MAINPID malformed - ignored" <<< "$LOOP_OUT"; then
    echo "  OK: a malformed MAINPID (-1) was rejected by the bounded parse"
else
    echo "  FAIL: malformed MAINPID was not rejected — str_to_int would read it as -1"
    fail=1
fi

if grep -aqE "notify: refused-mainpid: [1-9]" <<< "$LOOP_OUT"; then
    echo "  OK: refused-MAINPID counter recorded the attempts"
else
    echo "  FAIL: refused-mainpid counter is zero — were the claims even seen?"
    fail=1
fi

# 5. Nothing was rejected. Every datagram came from a live service pid, so a
#    non-zero reject count means authentication is refusing legitimate traffic
#    — the failure mode where SO_PASSCRED is set but the cmsg parse is wrong.
if grep -aqF "notify: rejected: 0" <<< "$LOOP_OUT"; then
    echo "  OK: no legitimate datagram was rejected"
else
    echo "  FAIL: some datagrams were rejected — cmsg parsing or attribution is wrong"
    echo "$LOOP_OUT" | grep -aiE 'notify: (accepted|rejected)' | head -3 || true
    fail=1
fi

rm -f "$LOOP_LOG"

# ============================================================
# Quiet gate (1.6.4) — `log_to_console: false` actually suppresses.
#
# From 1.5.0 to 1.6.3 this key was parsed, stored and copied on reload, and
# `config_log_console` had exactly TWO readers in the tree: its own definition
# and that reload copy. `klog`/`klog2` wrote to STDERR_FD unconditionally, so
# setting it false did nothing whatsoever. Rule 27: the key reaches a syscall
# (sys_write), so it needs a fixture.
#
# ⚠ THE FALSIFIABILITY GUARD IS THE WHOLE DESIGN HERE. "kybernet printed
# nothing" is exactly what a board that died before phase 1 also looks like, so
# an assertion that only counts absent lines cannot fail correctly. This pass
# therefore requires BOTH: kybernet's own lines collapse, AND a line a SERVICE
# wrote to /dev/console is still present — proving the boot got all the way
# through phase 8 while kybernet itself stayed quiet.
# ============================================================
QUIET_INITRD="${SCRIPT_DIR}/initramfs-quiet.cpio.gz"
echo ""
echo "=== quiet gate (log_to_console=false) ==="
if [ ! -f "$QUIET_INITRD" ]; then
    _skip_or_fail "no quiet fixture (log_to_console is ungated)"
else
    QUIET_LOG=$(mktemp /tmp/kybernet-quiet.XXXXXX.log)
    timeout "$TIMEOUT" qemu-system-x86_64 \
        -kernel "$KERNEL" -initrd "$QUIET_INITRD" \
        -append "console=ttyS0 panic=5 rdinit=/sbin/init kybernet.harness=1 loglevel=3" \
        $ACCEL_FLAGS -m 512M -nographic -no-reboot \
        -serial mon:stdio > "$QUIET_LOG" 2>&1 || boot_ended "$?" "quiet" "$TIMEOUT" "$QUIET_LOG" || fail=1
    QUIET_OUT=$(cat -v "$QUIET_LOG" | tr '\r' '\n')
    rm -f "$QUIET_LOG"
    _assert_no_panic "$QUIET_OUT" "quiet"

    QN=$(echo "$QUIET_OUT" | grep -acF "kybernet: " || true)
    # Only the pre-config-load lines may survive: everything up to and including
    # the announcement that console logging is going off. Measured at 6; the
    # ceiling of 10 leaves room for a phase marker without letting a regression
    # that disables the gate entirely slip through.
    if [ "$QN" -le 10 ]; then
        echo "  OK: log_to_console=false suppressed kybernet's console output ($QN lines)"
    else
        echo "  FAIL: log_to_console=false did not suppress ($QN kybernet lines)"
        echo "$QUIET_OUT" | grep -aF "kybernet: " | head -5 || true
        fail=1
    fi

    # The guard: a SERVICE-written console line proves the boot progressed.
    if grep -aqE '^LIMIT-memmax=67108864' <<< "$QUIET_OUT"; then
        echo "  OK: services still reached the console (the boot was quiet, not dead)"
    else
        echo "  FAIL: no service output — the quiet boot did not progress, so the"
        echo "        line count above proves nothing"
        fail=1
    fi

    # And the last thing said before the silence must explain it.
    if grep -aqF "console logging OFF" <<< "$QUIET_OUT"; then
        echo "  OK: the transition to quiet is announced on the console"
    else
        echo "  FAIL: console went quiet with no line explaining why"
        fail=1
    fi
fi

# ============================================================
# Start-timeout gate (1.10.0) — `start_timeout_ms` reaches argonaut's wait.
#
# Rule 27: the key reaches a kill. A oneshot that sleeps for ten minutes either fails at
# two seconds, or the key did nothing, and then this boot never reaches `FAILED to start`
# before qemu's own timeout. kyb-start-fast is the control: the same binary under the
# same timeout finishes. kyb-start-after shows the failure is a real one, because a
# dependent of a failed service is not started.
# ============================================================
SLOW_INITRD="${SCRIPT_DIR}/initramfs-slow.cpio.gz"
echo ""
echo "=== start-timeout gate (start_timeout_ms) ==="
if [ ! -f "$SLOW_INITRD" ]; then
    _skip_or_fail "no start-timeout fixture (start_timeout_ms is ungated)"
else
    SLOW_LOG=$(mktemp /tmp/kybernet-slow.XXXXXX.log)
    timeout "$TIMEOUT" qemu-system-x86_64 \
        -kernel "$KERNEL" -initrd "$SLOW_INITRD" \
        -append "console=ttyS0 panic=5 rdinit=/sbin/init kybernet.harness=1 loglevel=3" \
        $ACCEL_FLAGS -m 512M -nographic -no-reboot \
        -serial mon:stdio > "$SLOW_LOG" 2>&1 || boot_ended "$?" "start timeout" "$TIMEOUT" "$SLOW_LOG" || fail=1
    SLOW_OUT=$(cat -v "$SLOW_LOG" | tr '\r' '\n')
    rm -f "$SLOW_LOG"
    _assert_no_panic "$SLOW_OUT" "start timeout"
    for want in \
        'config: oneshot and forking start timeout (ms): 2000' \
        'completed (oneshot): kyb-start-fast' \
        'FAILED to start: kyb-start-slow' \
        'SKIPPED (prerequisite failed): kyb-start-after'; do
        if grep -aqF "$want" <<< "$SLOW_OUT"; then
            echo "  OK: $want"
        else
            echo "  FAIL: start-timeout pass did not show: $want"
            echo "$SLOW_OUT" | grep -aE 'kyb-start|start timeout' | head -6 || true
            fail=1
        fi
    done
fi

# ============================================================
# Reap gate (1.13.0) — PID 1 loses no exit, and SIGHUPs do not keep it from one.
#
# A service of this board traces PID 1 and makes others end exactly where an exit can be
# lost: qemu/svc-fixture.cyr says which three moments, at do_reaprace. Before 1.13.0 the
# killed service stayed down for good, with no line in the log, and no exit was reaped
# while SIGHUPs kept coming. Two orphans end with the first two services, and one sweep has
# to take all four.
#
# ⚠ IT BOOTS WITH NO `kybernet.harness`, THE ONLY PASS THAT DOES. So the reactor is the one
# a board has: it blocks until something happens, and SIGTERM ends it. Nothing here depends
# on how much fits into a window.
# ============================================================
REAP_INITRD="${SCRIPT_DIR}/initramfs-reap.cpio.gz"
echo ""
echo "=== reap gate (exits at the moments where one can be lost) ==="
if [ ! -f "$REAP_INITRD" ]; then
    _skip_or_fail "no reap fixture (whether PID 1 loses an exit is ungated)"
else
    REAP_LOG=$(mktemp /tmp/kybernet-reap.XXXXXX.log)
    timeout "$TIMEOUT" qemu-system-x86_64 \
        -kernel "$KERNEL" -initrd "$REAP_INITRD" \
        -append "console=ttyS0 panic=5 rdinit=/sbin/init loglevel=3" \
        $ACCEL_FLAGS -m 512M -nographic -no-reboot \
        -serial mon:stdio > "$REAP_LOG" 2>&1 || boot_ended "$?" "reap" "$TIMEOUT" "$REAP_LOG" || fail=1
    REAP_OUT=$(cat -v "$REAP_LOG" | tr '\r' '\n')
    rm -f "$REAP_LOG"
    _assert_no_panic "$REAP_OUT" "reap"
    for want in \
        'ST[kyb-tracer]-SIGNAL-READS=1' \
        'reaped orphans: 2' \
        'ST[kyb-tracer]-KILLED-IS-BACK=1' \
        'ignoring exit: kyb-follower' \
        'ignoring exit: kyb-last' \
        'ST[kyb-tracer]-DONE=1' \
        'received SIGTERM' \
        'kybernet: shutdown'; do
        if grep -aqF "$want" <<< "$REAP_OUT"; then
            echo "  OK: reap: $want"
        else
            echo "  FAIL: reap: no $want"
            echo "$REAP_OUT" | grep -aE 'kyb-(tracer|killed|follower|held|last)|reaped' | tail -14 || true
            fail=1
        fi
    done
    got=$(grep -aoE 'service exited: [a-z-]+' <<< "$REAP_OUT" | sort | tr '\n' ',' || true)
    want='service exited: kyb-follower,service exited: kyb-held,service exited: kyb-killed,service exited: kyb-last,'
    if [ "$got" = "$want" ]; then
        echo "  OK: reap: each of the four exits was reported once"
    else
        echo "  FAIL: reap: the exits reported were: ${got:-none}"
        fail=1
    fi
fi

# ============================================================
# Minimal-board gate (1.13.0) — argonaut's own BOOT_MINIMAL services, and a console
# shell that somebody types into.
#
# The config names a boot mode and no service, so what runs is the built-in set: daimon,
# agnos-init, then agnoshi. ⚠ THE ORDER IS THE PROPERTY. agnoshi
# runs as 1000:1000 with /dev/null on its stdio and opens /dev/console itself, and only
# agnos-init's grant lets it: without agnos-init in the set (argonaut 1.20.0), or before
# it has run, the open is EACCES and there is no prompt. The stand-in does what agnoshi
# does and nothing more (qemu/svc-fixture.cyr); a prompt and the typed line coming back
# say that the console works both ways for that uid.
#
# daimon's ready_check connects to 127.0.0.1:8090, and its boot stage is required. With
# the loopback interface down, as the kernel leaves it, it cannot pass, and the board
# opened the emergency shell on the console agnoshi was using.
#
# The line is typed when the prompt has been printed, not after a fixed wait.
#
# Its CPU has no invariant TSC, checked from inside the guest, as on a VM that does not
# pass the bit through. sakshi before 2.6 ended PID 1 there.
# ============================================================
# A boot whose console is typed on (console.sh). $1 = the initrd, $2 = CPU flags, $3 = the
# log, $4 = its name, then STRING LINE pairs.
_console_boot() {
    local img="$1" cpu="$2" log="$3" label="$4"
    shift 4
    console_boot "$label" "$log" "$TIMEOUT" "$@" -- qemu-system-x86_64 \
        -kernel "$KERNEL" -initrd "$img" \
        -append "console=ttyS0 panic=5 rdinit=/sbin/init kybernet.harness=loop loglevel=3" \
        $cpu -m 512M -nographic -no-reboot -monitor none -serial stdio || fail=1
}
MIN_INITRD="${SCRIPT_DIR}/initramfs-minimal.cpio.gz"
echo ""
echo "=== minimal-board gate (built-in services, console shell) ==="
if [ ! -f "$MIN_INITRD" ]; then
    _skip_or_fail "no minimal-board fixture (argonaut's built-in services are ungated)"
else
    MIN_LOG=$(mktemp /tmp/kybernet-minimal.XXXXXX.log)
    _console_boot "$MIN_INITRD" "$NO_INVTSC_FLAGS" "$MIN_LOG" "minimal board" 'kyb-session> ' 'typed-at-the-console'
    MIN_OUT=$(cat -v "$MIN_LOG" | tr '\r' '\n')
    _assert_no_panic "$MIN_OUT" "minimal board"
    for want in \
        'kybernet: loopback interface up' \
        'completed (oneshot): agnos-init' \
        'started: daimon' \
        'started: agnoshi' \
        'ST[agnoshi]-NONSTOP-TSC=0' \
        'ST[agnoshi]-FD0=/dev/null' \
        'ST[agnoshi]-Uid=1000 1000 1000 1000' \
        'ST[agnoshi]-Gid=1000 1000 1000 1000' \
        'kyb-session> ' \
        'ST[agnoshi]-TYPED=typed-at-the-console' \
        'kybernet: shutdown'; do
        if grep -aqF "$want" <<< "$MIN_OUT"; then
            echo "  OK: minimal board: $want"
        else
            echo "  FAIL: minimal board: no $want"
            echo "$MIN_OUT" | grep -aE 'loopback|agnos-init|daimon|agnoshi|emergency' | head -8 || true
            fail=1
        fi
    done
    for unwanted in 'FAILED to start' 'ENTERING EMERGENCY MODE'; do
        if grep -aqF "$unwanted" <<< "$MIN_OUT"; then
            echo "  FAIL: minimal board: present: $unwanted"
            echo "$MIN_OUT" | grep -aF "$unwanted" | head -4 || true
            fail=1
        else
            echo "  OK: minimal board: absent: $unwanted"
        fi
    done
    rm -f "$MIN_LOG"
fi

# ============================================================
# Session gate (1.13.0) — the emergency shell, on a board whose console shell is
# already running.
#
# The minimal board with no daimon. Its stage is required and is judged after the
# service waves, so agnoshi, uid 1000, is running by then and reads the console. ⚠ A LINE
# GOES TO WHOEVER HAS WAITED LONGER, and that was the session: it read the password.
# kybernet stops it before it prompts, and starts it again when the recovery shell has
# exited and the boot goes on.
#
# The image holds the stage back until four processes are blocked in a read of the
# console (qemu/build-initramfs.sh says who), and the gate requires that report and the
# session's prompt before the stop. Without them the stop came before agnoshi had opened
# the console, and the gate said nothing about a read. One of the four is kept from
# dying after its kill, for half a second, and the recovery shell reports that it was gone
# all the same: a process killed in its read still takes the line if it has not run yet.
#
# Four services of that group are running and each needs the one before it. The gate
# requires the whole order: dependents stop first, and come back last. argonaut refuses a
# start whose dependency is down, and nothing tries it again. A fifth has exited, which
# only the kernel knows yet. It must be in neither list, and the reactor must reap it
# once the boot goes on.
#
# Two boards. One asks for a password: it must reach the prompt. The other does not, and
# there kybernet stops the session on another path. On both a line typed at the recovery
# shell must reach that shell. Whoever is left over reads either line first and prints
# it, or takes it and leaves the shell waiting.
#
# The password is typed the moment the prompt is complete: kybernet turns echo off first,
# so neither the line nor its secrecy depends on how soon it comes.
# ============================================================
_session_gate() {
    local label="$1" initrd="$2" log out before want unwanted got
    shift 2
    if [ ! -f "$initrd" ]; then
        _skip_or_fail "no failed-daimon fixture [$label] (who reads the console beside the emergency shell is ungated)"
        return 0
    fi
    log=$(mktemp /tmp/kybernet-session.XXXXXX.log)
    _console_boot "$initrd" "$ACCEL_FLAGS" "$log" "session, $label" "$@"
    out=$(cat -v "$log" | tr '\r' '\n')
    _assert_no_panic "$out" "session, $label"
    local wants=(
        'FAILED to start: daimon'
        'started: agnoshi'
        'completed (oneshot): kyb-once'
        'started: kyb-short'
        'started: kyb-con-a'
        'console session stopped: agnoshi'
        'ST[kyb-watch]-KILLED-NOT-GONE=kyb-once'
        'emergency shell started'
        'ST[emergency-shell]-HELD-LEFT=0'
        'ST[emergency-shell]-TYPED=typed-in-recovery'
        'ST[emergency-shell]-DONE=1'
        'console session started again: agnoshi'
        'kybernet: shutdown')
    # TYPED= is the session itself, CHILD-TYPED= what it or a finished service left behind.
    local unwanteds=('ST[agnoshi]-TYPED=' '-CHILD-TYPED=')
    if [ "$label" = "password" ]; then
        wants+=('emergency shell: authenticated')
        unwanteds+=('hunter2')
    fi
    for want in "${wants[@]}"; do
        if grep -aqF "$want" <<< "$out"; then
            echo "  OK: session [$label]: $want"
        else
            echo "  FAIL: session [$label]: no $want"
            echo "$out" | grep -aE 'daimon|agnoshi|emergency|Password|kyb-' | head -12 || true
            fail=1
        fi
    done
    before="${out%%console session stopped*}"
    for want in 'kyb-session> ' 'ST[kyb-watch]-CONSOLE-READERS=4'; do
        if grep -aqF "$want" <<< "$before"; then
            echo "  OK: session [$label]: before the stop: $want"
        else
            echo "  FAIL: session [$label]: not before the stop: $want (nothing was reading the console)"
            fail=1
        fi
    done
    for unwanted in "${unwanteds[@]}"; do
        if grep -aqF -e "$unwanted" <<< "$out"; then
            echo "  FAIL: session [$label]: present: $unwanted (another reader took the line, or it echoed)"
            echo "$out" | grep -aF -e "$unwanted" | head -3 || true
            fail=1
        else
            echo "  OK: session [$label]: absent: $unwanted"
        fi
    done
    # Nobody else either: not the root service outside the group, nor the two that had
    # finished.
    want='stopped: kyb-con-a, stopped: kyb-con-b, stopped: kyb-con-c, stopped: agnoshi, '
    want+='started again: agnoshi, started again: kyb-con-c, started again: kyb-con-b, started again: kyb-con-a, '
    got=$(grep -aoE 'console session (stopped|started again): [a-z-]+' <<< "$out" \
        | sed 's/^console session //' | tr '\n' ',' | sed 's/,/, /g' || true)
    if [ "$got" = "$want" ]; then
        echo "  OK: session [$label]: the running ones stop dependents first and start again dependencies first"
    else
        echo "  FAIL: session [$label]: the wrong services were stopped and started again, or in the wrong order"
        echo "        want: $want"
        echo "        got:  $got"
        echo "$out" | grep -aF 'FAILED to start again' | head -4 || true
        fail=1
    fi
    got=$(grep -aoE 'service exited: [a-z-]+' <<< "${out##*emergency shell exited}" | tr '\n' ',' || true)
    if [ "$got" = "service exited: kyb-short," ]; then
        echo "  OK: session [$label]: the reactor reaps the one that had exited, and no other"
    else
        echo "  FAIL: session [$label]: after the recovery shell the reactor reaped: ${got:-nothing}"
        fail=1
    fi
    if grep -aqF 'kyb-session> ' <<< "${out##*emergency shell exited}"; then
        echo "  OK: session [$label]: it prompts again after the recovery shell"
    else
        echo "  FAIL: session [$label]: no prompt after the recovery shell"
        fail=1
    fi
    rm -f "$log"
}
echo ""
echo "=== session gate (an emergency shell beside a console session) ==="
_session_gate "password" "${SCRIPT_DIR}/initramfs-session.cpio.gz" \
    'Password: ' 'hunter2' 'kyb-recovery> ' 'typed-in-recovery'
_session_gate "no password" "${SCRIPT_DIR}/initramfs-session-open.cpio.gz" \
    'kyb-recovery> ' 'typed-in-recovery'

# ============================================================
# TPM board gate (1.11.0) — swtpm: attestation, PCR 15, a sealed LUKS2 token, and
# dm-verity open.
#
# No pass had ever run any of these. The board is a real TPM 2.0 (swtpm, the same
# emulator libvirt uses), a real LUKS2 token (systemd-cryptenroll's), and the booted
# kernel's own dm-crypt and dm-verity, loaded by the pre-init before kybernet starts.
#
# The token is enrolled to PCR 7 + PCR 15 (argonaut architecture note 005). PCR 7 is
# whatever this machine's firmware measures, so a first boot reads it. PCR 15 is what
# kybernet's measurement of THIS root produces, which the gate computes independently:
# SHA-256(32 zero bytes || SHA-256(the root hash's 32 bytes)). Then:
#   - the board's own root must attest, open, mount read-only, measure, unlock and cap,
#     and after the cap a second unseal must be refused, from inside, as an attacker's
#     shell would try it;
#   - the same board with its data volume made with another cipher, aes-cbc-essiv:sha256,
#     and its token enrolled the same way, must be refused by that cipher's name. Its
#     emergency shell must find no mapping, and PCR 15 capped;
#   - a cryptsetup that fails once it has opened the volume must leave no volume open, and
#     a cap and a close that fail in the same boot must be reported beside that refusal;
#   - a cap that fails after a good unlock must be refused for that alone;
#   - what kybernet says about these must be in dmesg too, which on a headless board is all
#     that an operator still has;
#   - a swapped root, valid against its own hash, must get no key;
#   - the board's own hash over a corrupted root must get no key either, because
#     what is measured is the pinned hash, so only refusing an unverified root stops it;
#   - a corrupted root, allowed on, must read EIO from the bad block and still read
#     the good one: dm-verity checks at read time, which `verify` alone cannot show.
# ============================================================
TPM_INITRD="${SCRIPT_DIR}/initramfs-tpm.cpio.gz"
TB="${SCRIPT_DIR}/tpm-board"
echo ""
echo "=== TPM board gate (swtpm: attestation, PCR 15, a sealed LUKS2 token, dm-verity open) ==="
if [ ! -f "$TPM_INITRD" ]; then
    _skip_or_fail "no TPM board: $(cat "${TB}/why" 2>/dev/null || echo 'it was not built')"
else
    TW=$(mktemp -d /tmp/kybernet-tpm.XXXXXX)
    _hexbin() { printf "$(printf '%s' "$1" | sed 's/../\\x&/g')"; }
    # SHA-256 of the bytes a hex string encodes, and a PCR extend: SHA-256(old || digest).
    _sha_hex() { _hexbin "$1" | sha256sum | cut -c1-64; }
    _extend() { { _hexbin "$1"; _hexbin "$2"; } | sha256sum | cut -c1-64; }
    _lower() { tr 'A-F' 'a-f'; }
    _tpm_unpacked() {
        if grep -aqF "Initramfs unpacking failed" <<< "$2"; then
            echo "  FAIL: [$1] the kernel could not unpack the board's initrd, so its config never landed"
            fail=1
        fi
    }
    _tpm_has() {
        if grep -aqF "$2" <<< "$3"; then
            echo "  OK: [$1] $2"
        else
            echo "  FAIL: [$1] missing: $2"
            echo "$3" | grep -aE 'edge boot|PREINIT|READ-|FAILED|REFUSED|ST\[' | head -12 | sed 's/^/        /' || true
            fail=1
        fi
    }
    _tpm_lacks() {
        if grep -aqF "$2" <<< "$3"; then
            echo "  FAIL: [$1] present: $2"
            fail=1
        else
            echo "  OK: [$1] absent: $2"
        fi
    }
    # A boot's initrd: the staged board with this boot's config, as one archive.
    #
    # ⚠ NOT AN OVERLAY APPENDED TO THE IMAGE. A cpio appended after the gzip'd board,
    # compressed or not, made the kernel log "Initramfs unpacking failed: write error"
    # on some boots and not others, depending on the config, and the board then ran on
    # its image's own config. A whole archive per boot costs seconds and has no such
    # case, and _tpm_unpacked still checks every boot.
    #
    # ⚠ IT IS PACKED FROM THIS RUN'S OWN COPY. Every boot changes the config in it, and two
    # of them the tools. A run that is stopped before it has put them back would leave a
    # board with the wrong tools to every later run, and nothing would build it again.
    TPM_STAGE_DIR="${TW}/stage"
    cp -a "${SCRIPT_DIR}/initramfs-tpm" "$TPM_STAGE_DIR"
    _tpm_initrd() {
        cp "$1" "${TPM_STAGE_DIR}/etc/kybernet/config.json"
        ( cd "$TPM_STAGE_DIR" && find . | cpio -o -H newc 2>/dev/null | gzip -1 ) > "${TW}/boot.cpio.gz"
    }
    # The probe in the place of the board's tools $@, each with the real one beside it
    # (qemu/svc-fixture.cyr), and the real ones back.
    _tpm_standin() {
        local t
        for t in "$@"; do
            mv "${TPM_STAGE_DIR}${t}" "${TPM_STAGE_DIR}${t}.real"
            cp "${TPM_STAGE_DIR}${FX}" "${TPM_STAGE_DIR}${t}"
        done
    }
    _tpm_real() {
        local t
        for t in "$@"; do mv -f "${TPM_STAGE_DIR}${t}.real" "${TPM_STAGE_DIR}${t}"; done
    }
    # One boot on the swtpm. $1 data image, $2 hash image, $3 extra cmdline, $4 its name,
    # then STRING LINE pairs to type (console.sh). TPM_VOL is the data volume's image.
    # Prints the console; returns 1 when the boot ran into its ceiling.
    #
    # ⚠ 1 GiB, NOT THE 512 MiB EVERY OTHER PASS BOOTS. This board unpacks to 48 MB
    # (libsystemd-shared, libcrypto, gnutls), and at 512 MiB under Ubuntu's kernel 5 of 6
    # boots logged "Initramfs unpacking failed: write error" and ran on a partial tree.
    # 1 GiB failed 0 of 6. _tpm_unpacked checks every boot in case the image outgrows it.
    _tpm_boot() {
        rm -f "${TW}/q.ctrl"
        swtpm socket --tpm2 --tpmstate "dir=${TW}/state" --ctrl "type=unixio,path=${TW}/q.ctrl" \
            --terminate > "${TW}/swtpm.log" 2>&1 &
        local tpm=$! i=0 hung=0
        while [ ! -S "${TW}/q.ctrl" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
        # On stderr, so it reaches the log rather than the captured boot: without it a
        # swtpm that never started reads as a wall of missing kybernet markers (rule 50).
        if [ ! -S "${TW}/q.ctrl" ]; then
            echo "  FAIL: [env] swtpm did not start, so this boot has no TPM:" >&2
            tail -3 "${TW}/swtpm.log" 2>/dev/null | sed 's/^/        /' >&2 || true
        fi
        console_boot "$4" "${TW}/boot.log" "$TIMEOUT" "${@:5}" -- \
            qemu-system-x86_64 -kernel "$KERNEL" -initrd "${TW}/boot.cpio.gz" \
            -append "console=ttyS0 panic=5 rdinit=/kyb-preinit kybernet.harness=1 loglevel=3 $3" \
            -chardev "socket,id=chrtpm,path=${TW}/q.ctrl" -tpmdev emulator,id=tpm0,chardev=chrtpm \
            -device tpm-tis,tpmdev=tpm0 \
            -drive "file=$1,if=virtio,format=raw" -drive "file=$2,if=virtio,format=raw" \
            -drive "file=${TPM_VOL},if=virtio,format=raw" \
            $ACCEL_FLAGS -m 1024M -nographic -no-reboot -monitor none -serial stdio || hung=1
        cat -v "${TW}/boot.log" | tr '\r' '\n'
        # Waited for, not only killed: it holds a lock on the state directory, and one that
        # starts there before it has gone ends at once with "Could not lock access" (1.13.0).
        kill "$tpm" 2>/dev/null || true
        wait "$tpm" 2>/dev/null || true
        return "$hung"
    }
    # $1 file, $2 root hash, $3 readonly, $4 luks, $5 extra edge keys, $6 services, $7
    # further keys beside `edge`
    _tpm_cfg() {
        cat > "$1" << TPMCFG
{
  "boot_mode": "edge",
  "verify_boot": true,
  "shutdown_timeout_ms": 400,${7:-}
  "edge": {
    "readonly_rootfs": $3,
    "luks_enabled": $4,
    "max_boot_ms": 60000,
    "root_device": "/dev/vda",
    "hash_device": "/dev/vdb",
    "luks_device": "/dev/vdc",
    "root_hash": "$2"$5
  },
  "services": [$6
  ]
}
TPMCFG
    }
    _svc() { printf '\n    { "name": "%s", "binary": "%s", "args": [%s], "type": "oneshot", "restart": "never" }%s' "$1" "$2" "$3" "$4"; }
    FX=/usr/bin/kyb-svc-fixture
    CS=$(command -v cryptsetup)
    RH=$(cat "${TB}/root_hash.txt")
    RH2=$(cat "${TB}/root_hash2.txt")
    _tpm_ok=1
    mkdir -p "${TW}/state"
    swtpm_setup --tpm2 --tpmstate "${TW}/state" > "${TW}/setup.log" 2>&1 || _tpm_ok=0
    printf 'kyb-bootstrap' > "${TW}/pw"; chmod 600 "${TW}/pw"
    # A data volume. $1 its image, then any further luksFormat arguments.
    _tpm_volume() {
        truncate -s 32M "$1"
        cryptsetup luksFormat --type luks2 --batch-mode --key-file "${TW}/pw" --pbkdf pbkdf2 \
            --pbkdf-force-iterations 1000 "${@:2}" "$1" >> "${TW}/luks.log" 2>&1 || _tpm_ok=0
    }
    TPM_VOL="${TW}/luks.img"
    _tpm_volume "$TPM_VOL"
    _tpm_volume "${TW}/luks-cbc.img" --cipher aes-cbc-essiv:sha256
    if [ "$_tpm_ok" != 1 ]; then
        echo "  FAIL: the TPM board could not be prepared: swtpm_setup or luksFormat failed"
        cat "${TW}/setup.log" "${TW}/luks.log" 2>/dev/null | tail -4 | sed 's/^/        /' || true
        fail=1
    else
        # 1. Read the firmware's PCR 7, which the token is sealed to.
        _tpm_cfg "${TW}/c.json" "$RH" true false "" "$(_svc kyb-pcr7 "$FX" '"read", "/sys/class/tpm/tpm0/pcr-sha256/7"' '')"
        _tpm_initrd "${TW}/c.json"
        T1=$(_tpm_boot "${TB}/data.img" "${TB}/hash.img" "" "tpm measure") || fail=1
        _assert_no_panic "$T1" "tpm measure"
        _tpm_unpacked "tpm measure" "$T1"
        _tpm_has "tpm measure" "PREINIT-OK" "$T1"
        _tpm_has "tpm measure" "edge boot: TPM detected" "$T1"
        P7=$(sed -n 's/.*READ-\/sys\/class\/tpm\/tpm0\/pcr-sha256\/7=\([0-9A-Fa-f]\{64\}\).*/\1/p' <<< "$T1" | head -1 | _lower)
        if [ -z "$P7" ]; then
            echo "  FAIL: [tpm measure] no PCR 7 from the board, so nothing can be enrolled"
            fail=1
        else
            echo "  OK: [tpm measure] the firmware's PCR 7: ${P7}"
            Z=$(printf '0%.0s' $(seq 1 64))
            MEAS=$(_sha_hex "$RH")
            P15=$(_extend "$Z" "$MEAS")
            CAP=$(printf '%s' "kybernet: data volume unlocked" | sha256sum | cut -c1-64)
            P15CAP=$(_extend "$P15" "$CAP")
            # 2. Enrol a token on the host, to PCR 7 + the PCR 15 this root measures, in the
            # volume image $1. $2 is the check's name.
            _tpm_enrol() {
                rm -f "${TW}/e.sock" "${TW}/e.sock.ctrl"
                swtpm socket --tpm2 --tpmstate "dir=${TW}/state" --server "type=unixio,path=${TW}/e.sock" \
                    --ctrl "type=unixio,path=${TW}/e.sock.ctrl" --flags startup-clear > "${TW}/swtpm-e.log" 2>&1 &
                tpm=$!
                i=0; while [ ! -S "${TW}/e.sock" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
                ENR=$(systemd-cryptenroll "--tpm2-device=swtpm:path=${TW}/e.sock" "--unlock-key-file=${TW}/pw" \
                    "--tpm2-pcrs=7:sha256=${P7}+15:sha256=${P15}" "$1" 2>&1 || true)
                kill "$tpm" 2>/dev/null || true
                wait "$tpm" 2>/dev/null || true
                if grep -aqF "New TPM2 token enrolled" <<< "$ENR"; then
                    echo "  OK: [$2] New TPM2 token enrolled"
                else
                    echo "  FAIL: [$2] systemd-cryptenroll enrolled no token (the host side, not kybernet):"
                    { echo "$ENR"; cat "${TW}/swtpm-e.log" 2>/dev/null; } | tail -4 | sed 's/^/        /' || true
                    fail=1
                fi
            }
            _tpm_enrol "$TPM_VOL" "tpm enrol"
            _tpm_enrol "${TW}/luks-cbc.img" "tpm enrol, cbc"
            # PCR 15 as the boot $1 read it, in the console $2, has to be $3, which is $4.
            _tpm_pcr15() {
                local got
                got=$(sed -n 's/.*READ-\/sys\/class\/tpm\/tpm0\/pcr-sha256\/15=\([0-9A-Fa-f]\{64\}\).*/\1/p' <<< "$2" | head -1 | _lower)
                if [ "$got" = "$3" ]; then
                    echo "  OK: [$1] PCR 15 is $4: ${got}"
                else
                    echo "  FAIL: [$1] PCR 15 is '${got}', expected $4: $3"
                    fail=1
                fi
            }

            # 3. The board's own root.
            SV="$(_svc kyb-read-root "$FX" '"read", "/verified/hello.txt"' ',')"
            SV="${SV}$(_svc kyb-ro-write "$FX" '"write", "/verified/kyb-write", "x"' ',')"
            SV="${SV}$(_svc kyb-pcr15 "$FX" '"read", "/sys/class/tpm/tpm0/pcr-sha256/15"' ',')"
            SV="${SV}$(_svc kyb-mapper "$FX" '"stat", "/dev/mapper/agnos-data", "/dev/mapper/verified-root", "/sys/block/dm-1"' ',')"
            SV="${SV}$(_svc kyb-cap-check "$CS" '"open", "--test-passphrase", "--type", "luks2", "--token-only", "--token-id", "0", "--tries", "1", "--", "/dev/vdc"' '')"
            _tpm_cfg "${TW}/c.json" "$RH" true true ", \"tpm_attestation\": true, \"pcr_bindings\": \"7\", \"expected_pcrs\": [\"${P7}\"], \"root_mount\": \"/verified\"" "$SV"
            _tpm_initrd "${TW}/c.json"
            T2=$(_tpm_boot "${TB}/data.img" "${TB}/hash.img" "" "tpm board") || fail=1
            _assert_no_panic "$T2" "tpm board"
            _tpm_unpacked "tpm board" "$T2"
            _tpm_has "tpm board" "PREINIT-OK" "$T2"
            _tpm_has "tpm board" "all configured PCR baselines MATCH" "$T2"
            _tpm_has "tpm board" "dm-verity integrity VERIFIED" "$T2"
            _tpm_has "tpm board" "verified root mounted read-only at /verified" "$T2"
            _tpm_has "tpm board" "verified root measured into PCR 15" "$T2"
            _tpm_has "tpm board" "edge boot: data volume unlocked: /dev/mapper/agnos-data" "$T2"
            _tpm_has "tpm board" "edge boot: PCR 15 capped" "$T2"
            _tpm_has "tpm board" "READ-/verified/hello.txt=KYB-VERIFIED-ROOT" "$T2"
            _tpm_has "tpm board" "FAILED to start: kyb-ro-write" "$T2"
            _tpm_has "tpm board" "ST[kyb-mapper]-STAT-/dev/mapper/agnos-data=other" "$T2"
            _tpm_has "tpm board" "ST[kyb-mapper]-STAT-/sys/block/dm-1=link" "$T2"
            _tpm_pcr15 "tpm board" "$T2" "$P15CAP" "the enrolled value extended by the cap"
            _tpm_has "tpm board" "FAILED to start: kyb-cap-check" "$T2"
            _tpm_lacks "tpm board" "completed (oneshot): kyb-cap-check" "$T2"

            # 4. The same board, but its volume was made with a cipher kybernet does not
            # accept. The TPM releases the key and cryptsetup opens the volume, so only the
            # look at its table can refuse it. The board has an emergency credential: its
            # shell reports what the refusal left, and with no root mounted the volume
            # would be the first device-mapper device.
            _tpm_cfg "${TW}/c.json" "$RH" true true "" "" "
  \"emergency_password_hash\": \"$(printf 'hunter2' | sha256sum | cut -c1-64)\","
            _tpm_initrd "${TW}/c.json"
            TC=$(TPM_VOL="${TW}/luks-cbc.img"
                _tpm_boot "${TB}/data.img" "${TB}/hash.img" "" "tpm cipher" 'Password: ' 'hunter2') || fail=1
            _assert_no_panic "$TC" "tpm cipher"
            _tpm_unpacked "tpm cipher" "$TC"
            _tpm_has "tpm cipher" "PREINIT-OK" "$TC"
            _tpm_has "tpm cipher" "verified root measured into PCR 15" "$TC"
            _tpm_has "tpm cipher" "kybernet: edge boot: data volume refused, its cipher is not accepted: aes-cbc-essiv:sha256" "$TC"
            _tpm_lacks "tpm cipher" ":logon:" "$TC"
            _tpm_has "tpm cipher" "FATAL: LUKS unlock FAILED - the data volume's encryption was not accepted" "$TC"
            _tpm_has "tpm cipher" "ST[emergency-shell]-DMESG=edge boot: data volume refused, its cipher is not accepted: aes-cbc-essiv:sha256" "$TC"
            _tpm_has "tpm cipher" "ST[emergency-shell]-DMESG=edge-boot REFUSED: the data volume's encryption was not accepted" "$TC"
            _tpm_lacks "tpm cipher" "could NOT be closed" "$TC"
            _tpm_lacks "tpm cipher" "data volume unlocked" "$TC"
            _tpm_has "tpm cipher" "ST[emergency-shell]-STAT-/dev/mapper/agnos-data=absent" "$TC"
            _tpm_has "tpm cipher" "ST[emergency-shell]-STAT-/sys/block/dm-0=absent" "$TC"
            _tpm_pcr15 "tpm cipher" "$TC" "$P15CAP" "the enrolled value extended by the cap"
            _tpm_has "tpm cipher" "ST[emergency-shell]-DONE=1" "$TC"
            _tpm_has "tpm cipher" "refusing to continue boot without edge prerequisites" "$TC"

            # 5. The same board with two tools that fail (qemu/svc-fixture.cyr): cryptsetup,
            # which opens the volume and closes it again but exits 1 each time, and the cap.
            # The volume's cipher is an accepted one, so only the failed unlock closes it. The
            # boot is permissive, so it goes on, and its services see what was left.
            _tpm_standin "$CS" /usr/bin/tpm2_pcrextend
            SV="$(_svc kyb-pcr15 "$FX" '"read", "/sys/class/tpm/tpm0/pcr-sha256/15"' ',')"
            SV="${SV}$(_svc kyb-mapper "$FX" '"stat", "/dev/mapper/agnos-data", "/sys/block/dm-0"' ',')"
            SV="${SV}$(_svc kyb-dmesg "$FX" '"dmesg", "edge"' '')"
            _tpm_cfg "${TW}/c.json" "$RH" true true "" "$SV"
            _tpm_initrd "${TW}/c.json"
            TF=$(_tpm_boot "${TB}/data.img" "${TB}/hash.img" "kybernet.edge=permissive" "tpm faults") || fail=1
            _tpm_real "$CS"
            _assert_no_panic "$TF" "tpm faults"
            _tpm_unpacked "tpm faults" "$TF"
            _tpm_has "tpm faults" "PREINIT-OK" "$TF"
            _tpm_has "tpm faults" "PCR 15 could NOT be capped, the key could be unsealed again, exit 1" "$TF"
            _tpm_has "tpm faults" "edge boot: the data volume could NOT be closed, exit 1" "$TF"
            _tpm_has "tpm faults" "FATAL: LUKS unlock FAILED - cryptsetup opened the data volume, then failed or ran out of time" "$TF"
            _tpm_has "tpm faults" "ST[kyb-dmesg]-DMESG=kybernet: edge boot: PCR 15 could NOT be capped, the key could be unsealed again" "$TF"
            _tpm_has "tpm faults" "ST[kyb-dmesg]-DMESG=kybernet: edge boot: the data volume could NOT be closed" "$TF"
            _tpm_has "tpm faults" "ST[kyb-dmesg]-DMESG=edge-boot REFUSED: cryptsetup opened the data volume, then failed or ran out of time" "$TF"
            _tpm_has "tpm faults" "ST[kyb-mapper]-STAT-/dev/mapper/agnos-data=absent" "$TF"
            _tpm_has "tpm faults" "ST[kyb-mapper]-STAT-/sys/block/dm-0=absent" "$TF"
            _tpm_pcr15 "tpm faults" "$TF" "$P15" "the enrolled value, not capped"

            # 6. Only the cap fails, by its stand-in from boot 5. The TPM releases the key and
            # the volume is an accepted one, so nothing else can refuse this boot, which is
            # not permissive.
            _tpm_cfg "${TW}/c.json" "$RH" true true "" ""
            _tpm_initrd "${TW}/c.json"
            TU=$(_tpm_boot "${TB}/data.img" "${TB}/hash.img" "" "tpm uncapped") || fail=1
            _tpm_real /usr/bin/tpm2_pcrextend
            _assert_no_panic "$TU" "tpm uncapped"
            _tpm_unpacked "tpm uncapped" "$TU"
            _tpm_has "tpm uncapped" "PREINIT-OK" "$TU"
            _tpm_has "tpm uncapped" "verified root measured into PCR 15" "$TU"
            _tpm_has "tpm uncapped" "FATAL: PCR 15 could not be capped after the unlock" "$TU"
            _tpm_has "tpm uncapped" "refusing to continue boot without edge prerequisites" "$TU"
            _tpm_lacks "tpm uncapped" "data volume unlocked" "$TU"

            # 7. A swapped root, valid against its own hash: no key.
            _tpm_cfg "${TW}/c.json" "$RH2" true true "" ""
            _tpm_initrd "${TW}/c.json"
            T3=$(_tpm_boot "${TB}/data2.img" "${TB}/hash2.img" "" "tpm swap") || fail=1
            _assert_no_panic "$T3" "tpm swap"
            _tpm_unpacked "tpm swap" "$T3"
            _tpm_has "tpm swap" "dm-verity integrity VERIFIED" "$T3"
            _tpm_has "tpm swap" "verified root measured into PCR 15" "$T3"
            _tpm_has "tpm swap" "LUKS unlock FAILED" "$T3"
            _tpm_has "tpm swap" "FATAL: LUKS unlock FAILED - the TPM released no key for this root" "$T3"
            _tpm_has "tpm swap" "refusing to continue boot without edge prerequisites" "$T3"
            _tpm_lacks "tpm swap" "data volume unlocked" "$T3"

            # 8. The board's own hash over a corrupted root. kybernet measures the hash
            # the config pins, not the disk, so this root would measure to the enrolled
            # PCR 15 and get the key: only the refusal of an unverified root stops it.
            _tpm_cfg "${TW}/c.json" "$RH" false true "" ""
            _tpm_initrd "${TW}/c.json"
            T5=$(_tpm_boot "${TB}/data-corrupt.img" "${TB}/hash.img" "" "tpm unverified") || fail=1
            _assert_no_panic "$T5" "tpm unverified"
            _tpm_unpacked "tpm unverified" "$T5"
            _tpm_has "tpm unverified" "dm-verity verification FAILED" "$T5"
            _tpm_has "tpm unverified" "FATAL: LUKS unlock needs a verified root" "$T5"
            _tpm_lacks "tpm unverified" "verified root measured into PCR 15" "$T5"
            _tpm_lacks "tpm unverified" "data volume unlocked" "$T5"
        fi

        # 9. A corrupted root, allowed on: EIO from the bad block only.
        SV="$(_svc kyb-read-root "$FX" '"read", "/verified/hello.txt"' ',')"
        SV="${SV}$(_svc kyb-read-other "$FX" '"read", "/verified/other.txt"' '')"
        _tpm_cfg "${TW}/c.json" "$RH" false false ", \"root_mount\": \"/verified\"" "$SV"
        _tpm_initrd "${TW}/c.json"
        T4=$(_tpm_boot "${TB}/data-corrupt.img" "${TB}/hash.img" "" "tpm corrupt") || fail=1
        _assert_no_panic "$T4" "tpm corrupt"
        _tpm_unpacked "tpm corrupt" "$T4"
        _tpm_has "tpm corrupt" "dm-verity verification FAILED" "$T4"
        _tpm_has "tpm corrupt" "verified root mounted read-only at /verified" "$T4"
        _tpm_has "tpm corrupt" "READ-/verified/hello.txt-ERRNO=5" "$T4"
        _tpm_has "tpm corrupt" "READ-/verified/other.txt=KYB-SECOND-BLOCK" "$T4"
    fi
    rm -rf "$TW"
fi

# ============================================================
# Edge-boot gate (1.5.7)
#
# Runs against a SEPARATE initramfs (initramfs-edge.cpio.gz) staged by
# build-initramfs.sh, so every gate above stays byte-for-byte unchanged.
# SKIPS cleanly when the fixture is absent — it needs veritysetup on the
# build host, and a missing tool must never read as a pass.
#
# WHAT THIS PROVES: kybernet verifies a real 4 MiB image against a real
# dm-verity root hash, in a real PID-1 boot, and refuses when it does not
# match. `veritysetup verify` walks the hash tree in PURE USERSPACE, which
# is why this works in an initramfs where device-mapper is a module nothing
# can load — and is exactly why kybernet verifies with `verify` rather than
# `open`.
#
# WHAT IT DOES NOT PROVE: `veritysetup open`, the read-only mount of the
# verified target, LUKS unlock, and PCR baseline comparison. Those need a
# real device-mapper stack and a real TPM, and the TPM board gate above has
# both (1.11.0). Do not read this pass's green as covering them.
# ⚠ STRICT MODE — the answer to "a skip and a pass look the same".
#
# Three of this harness's four passes are guarded on a fixture existing, and
# a missing fixture printed SKIP and moved on. That is right on a developer
# box without veritysetup, and useless as a gate: a change that BREAKS
# fixture generation produces exactly the same SKIP as a machine that never
# had the tool, so the regression class the pass exists to catch is the one
# it cannot see. CI sets HARNESS_STRICT=1 (it installs the tools, so a
# missing fixture there means something broke). The strict flag and the two
# helpers it drives are defined near the top of this script, above every pass
# that calls them.

EDGE_INITRD="${SCRIPT_DIR}/initramfs-edge.cpio.gz"
EDGE_DIR="${SCRIPT_DIR}/edge"
if [ ! -f "$EDGE_INITRD" ]; then
    echo ""
    echo "=== edge gate ==="
    _skip_or_fail "no edge fixture — veritysetup absent on the build host"
else
    echo ""
    echo "=== edge-boot gate (dm-verity integrity verification) ==="

    # $1 = data image, $2 = extra cmdline, $3 = its name. Prints the console; returns 1
    # when the boot ran into its ceiling.
    _edge_boot() {
        local log hung=0
        log=$(mktemp /tmp/kybernet-edge.XXXXXX.log)
        timeout "$TIMEOUT" qemu-system-x86_64 \
            -kernel "$KERNEL" \
            -initrd "$EDGE_INITRD" \
            -append "console=ttyS0 panic=5 rdinit=/sbin/init kybernet.harness=1 loglevel=3 $2" \
            -drive "file=$1,if=virtio,format=raw" \
            -drive "file=${EDGE_DIR}/hash.img,if=virtio,format=raw" \
            $ACCEL_FLAGS -m 512M -nographic -no-reboot \
            -serial mon:stdio > "$log" 2>&1 || boot_ended "$?" "$3" "$TIMEOUT" "$log" || hung=1
        cat -v "$log" | tr '\r' '\n'
        rm -f "$log"
        return "$hung"
    }

    CORRUPT_IMG="${EDGE_DIR}/data-corrupt.img"
    SKIP_EDGE=0

    # 1. GOOD image must verify.
    GOOD_OUT=$(_edge_boot "${EDGE_DIR}/data.img" "" "edge good") || fail=1
    _assert_no_panic "$GOOD_OUT" "edge good"

    # Distinguish a BROKEN FIXTURE from a real failure. kybernet reports
    # "veritysetup missing or unrunnable" (rc 127 / spawn failure) as a
    # distinct outcome from a verification verdict, precisely so this gate
    # can tell them apart. An incomplete shared-library closure in the
    # staged initramfs is an environment problem, not a kybernet defect —
    # skip loudly rather than fail, and never silently pass.
    # Match the klog line, not the kmsg one: kmsg goes to /dev/kmsg and the
    # harness boots with loglevel=3, which keeps it off the serial console.
    if grep -aqF "veritysetup could not run" <<< "$GOOD_OUT"; then
        # ⚠ ROUTED THROUGH STRICT MODE, with its OWN message. This used to be a
        # bare `echo SKIPPED` that set SKIP_EDGE=1 and nothing else — the one
        # edge path that ignored HARNESS_STRICT. The run still went red, but
        # indirectly and much later, because SKIP_EDGE=1 makes the auth block
        # report "no auth fixture". So a broken shared-library closure inside
        # the VM — precisely the multiarch failure the staging loop in
        # build-initramfs.sh exists to prevent, i.e. the Ubuntu-specific one —
        # was reported to the operator as a missing credential fixture. That is
        # a full CI round trip spent diagnosing the wrong subsystem.
        _skip_or_fail "staged veritysetup could not run in the VM (incomplete library closure — fixture problem, not a kybernet defect)"
        SKIP_EDGE=1
    fi

    if [ "$SKIP_EDGE" != "1" ] && grep -aqF "dm-verity integrity VERIFIED" <<< "$GOOD_OUT"; then
        echo "  OK: intact image verifies against its root hash"
    elif [ "$SKIP_EDGE" != "1" ]; then
        echo "  FAIL: intact image did not verify"
        echo "$GOOD_OUT" | grep -aiE 'edge boot|verit' | head -5 || true
        fail=1
    fi

    if [ "$SKIP_EDGE" = "1" ]; then
        echo "  (remaining edge assertions skipped)"
    else

    # 1b. 1.7.4: a failed boot stage on an edge board must not open an
    #     unauthenticated shell. This image configures no credential, and
    #     argonaut's edge sequence requires a daimon stage the fixture lacks, so
    #     phase 7 drops to the emergency path on every intact boot. Until 1.7.4
    #     that path skipped authentication; it was invisible only because busybox
    #     refuses to run as agnoshi. Entering the path is asserted first, so a
    #     boot that never reached it cannot pass the rest by saying nothing.
    if grep -aqF "=== ENTERING EMERGENCY MODE ===" <<< "$GOOD_OUT"; then
        echo "  OK: [intact] the failed daimon stage reached the emergency path"
    else
        echo "  FAIL: [intact] phase 7 never reached the emergency path, so the checks below prove nothing"
        fail=1
    fi
    if grep -aqF "edge board - authentication required regardless of config" <<< "$GOOD_OUT"; then
        echo "  OK: [intact] the edge board required authentication with emergency_require_auth unset"
    else
        echo "  FAIL: [intact] the edge board did not require authentication"
        fail=1
    fi
    if grep -aqF "NO credential configured - shell suppressed" <<< "$GOOD_OUT"; then
        echo "  OK: [intact] with no credential, the shell was suppressed"
    else
        echo "  FAIL: [intact] the shell was not suppressed"
        fail=1
    fi
    if grep -aqF "emergency shell started" <<< "$GOOD_OUT"; then
        echo "  FAIL: [intact] an emergency shell was started with no authentication"
        fail=1
    else
        echo "  OK: [intact] no unauthenticated shell was started"
    fi

    # 2. CORRUPTED image must be REFUSED. This is the assertion that
    #    matters: a verified-boot path that cannot say no is decoration.
    cp "${EDGE_DIR}/data.img" "$CORRUPT_IMG"
    printf 'CORRUPTED' | dd of="$CORRUPT_IMG" bs=1 seek=2000 conv=notrunc status=none
    BAD_OUT=$(_edge_boot "$CORRUPT_IMG" "" "edge corrupt") || fail=1
    _assert_no_panic "$BAD_OUT" "edge corrupt"
    if grep -aqF "dm-verity verification FAILED" <<< "$BAD_OUT"; then
        echo "  OK: corrupted image fails verification"
    else
        echo "  FAIL: corrupted image was not detected"
        echo "$BAD_OUT" | grep -aiE 'edge boot|verit' | head -5 || true
        fail=1
    fi
    if grep -aqF "refusing to continue boot without edge prerequisites" <<< "$BAD_OUT"; then
        echo "  OK: failed verification refuses the boot"
    else
        echo "  FAIL: failed verification did not refuse the boot"
        fail=1
    fi

    # 3. The escape hatches. An operator locked out by a hardware change
    #    cannot edit a config file on a rootfs that is itself what failed
    #    to verify, so these are the only way back in — and an escape hatch
    #    that has never been executed is not an escape hatch.
    PERM_OUT=$(_edge_boot "$CORRUPT_IMG" "kybernet.edge=permissive" "edge permissive") || fail=1
    _assert_no_panic "$PERM_OUT" "edge permissive"
    # ASCII-only needle: these logs are rendered through `cat -v`, which
    # escapes the em-dash in the source string into M-BM- byte sequences.
    if grep -aqF "continuing despite the above" <<< "$PERM_OUT"; then
        echo "  OK: kybernet.edge=permissive continues past a failed verification"
    else
        echo "  FAIL: permissive mode did not suppress the refusal"
        fail=1
    fi
    # `off` on a board that PINNED a root_hash must NOT silently skip the
    # check — /proc/cmdline is only as trustworthy as the bootloader, which
    # is the surface verified boot exists to protect. It downgrades to
    # permissive: the board still boots, but the verification still runs and
    # its result still reaches dmesg. The audit trail is the point.
    OFF_OUT=$(_edge_boot "$CORRUPT_IMG" "kybernet.edge=off" "edge off") || fail=1
    _assert_no_panic "$OFF_OUT" "edge off"
    if grep -aqF "DOWNGRADED to permissive" <<< "$OFF_OUT"; then
        echo "  OK: kybernet.edge=off downgrades on a root_hash-pinned board"
    else
        echo "  FAIL: kybernet.edge=off was honoured as a silent total bypass"
        fail=1
    fi
    if grep -aqF "dm-verity verification FAILED" <<< "$OFF_OUT"; then
        echo "  OK: downgraded off still runs and reports the verification"
    else
        echo "  FAIL: downgraded off skipped the verification"
        fail=1
    fi

    rm -f "$CORRUPT_IMG"
    fi
fi

# ============================================================
# Emergency-auth gate (1.5.8)
#
# This is a REGRESSION TEST FOR A BRICK, not a feature test.
#
# From 1.5.4 until 1.5.8 the password prompt read fd 0 — which setup_console
# deliberately points at /dev/null, so services never block on a console. The
# read returned EOF instantly, authentication always failed, and the failure
# path rebooted. Once 1.5.7 began forcing require_auth on an edge refusal, a
# board with a hash configured refused, rebooted, refused, rebooted, forever.
# The pre-fix serial log shows the whole story on one line:
#
#     Password: kybernet: emergency shell: AUTHENTICATION FAILED — rebooting
#
# Feeding stdin is what makes this assertable: `-serial stdio` (not
# `mon:stdio`, which multiplexes the monitor onto the same stream) takes the
# password from a pipe, as soon as the prompt has been printed.
AUTH_INITRD="${SCRIPT_DIR}/initramfs-auth.cpio.gz"
if [ ! -f "$AUTH_INITRD" ] || [ "${SKIP_EDGE:-0}" = "1" ]; then
    echo ""
    echo "=== emergency-auth gate ==="
    _skip_or_fail "no auth fixture (both credential formats ungated — CLAUDE.md rule 26)"
else
    echo ""
    echo "=== emergency-auth gate (console prompt + echo suppression) ==="

    AUTH_BAD="${EDGE_DIR}/auth-corrupt.img"
    cp "${EDGE_DIR}/data.img" "$AUTH_BAD"
    printf 'CORRUPTED' | dd of="$AUTH_BAD" bs=1 seek=2000 conv=notrunc status=none

    # A floor of its own: a slow host needs longer than the caller's default (15 s) to
    # reach the prompt, verify an Argon2id record and run the shell.
    AUTH_TIMEOUT="$TIMEOUT"
    [ "$AUTH_TIMEOUT" -lt 45 ] && AUTH_TIMEOUT=45
    AUTH_LOG=$(mktemp /tmp/kybernet-auth.XXXXXX.log)

    # $1 = the password to type, $2 = the initrd to boot, $3 = its name. Leaves the
    # console in AUTH_OUT. A rejection halts the board, so the boot is watched for that,
    # and then stopped (console.sh sets CONSOLE_HALTED).
    _auth_boot() {
        CONSOLE_HALT_ON='AUTHENTICATION FAILED' \
            console_boot "$3" "$AUTH_LOG" "$AUTH_TIMEOUT" 'Password: ' "$1" -- qemu-system-x86_64 \
            -kernel "$KERNEL" -initrd "$2" \
            -append "console=ttyS0 panic=5 rdinit=/sbin/init kybernet.harness=1 loglevel=3" \
            -drive "file=${AUTH_BAD},if=virtio,format=raw" \
            -drive "file=${EDGE_DIR}/hash.img,if=virtio,format=raw" \
            $ACCEL_FLAGS -m 512M -nographic -no-reboot -monitor none -serial stdio || fail=1
        AUTH_OUT=$(cat -v "$AUTH_LOG" | tr '\r' '\n')
    }

    # The four properties, run against whichever credential format is staged.
    # $1 = initrd, $2 = a label for the log lines.
    _auth_assert() {
        local initrd="$1" label="$2"
        local ok_out bad_out

        _auth_boot "hunter2" "$initrd" "$label, correct password"
        ok_out="$AUTH_OUT"
        _assert_no_panic "$ok_out" "$label correct-password"
        if grep -aqF "emergency shell: authenticated" <<< "$ok_out"; then
            echo "  OK: [$label] correct password authenticates"
        else
            # Discriminate the real regression from a slow VM. Both produce the
            # same missing "authenticated" line, but they mean opposite things:
            # no prompt at all = the boot died earlier, or did not get there before
            # its ceiling, which has its own FAIL line above; a prompt with no
            # verdict = the 1.5.4-1.5.7 brick, where the read hit EOF on fd 0 and
            # treated it as a failed auth. Saying "brick" for the former sends the
            # next person into emergency_auth for a boot that never came to it.
            if grep -aqF "Password:" <<< "$ok_out"; then
                echo "  FAIL: [$label] prompt appeared but correct password did not authenticate"
                echo "        (this is the 1.5.4-1.5.7 brick shape — see CLAUDE.md rule 20)"
            else
                echo "  FAIL: [$label] the password prompt never appeared at all"
                echo "        NOT the brick: the boot did not reach phase 6c's prompt."
            fi
            echo "$ok_out" | grep -aiE 'password|authent|credential' | head -3 || true
            fail=1
        fi

        # The password must not appear anywhere in the serial log.
        if grep -aqF "hunter2" <<< "$ok_out"; then
            echo "  FAIL: [$label] password echoed to the console"
            fail=1
        else
            echo "  OK: [$label] password did not echo (termios ECHO suppressed)"
        fi

        # ⚠ THE SHELL ITSELF. 1.7.3. Until this release /usr/bin/agnoshi was busybox,
        # which refuses to run under that name, so no auth pass had ever run the
        # shell it authenticated for. The auth images now carry qemu/svc-fixture.cyr
        # as agnoshi; it reports what kybernet handed it. Each property below was
        # once wrong: fd 0 was /dev/null until 1.5.8, the blocked-signal mask was
        # inherited until 1.4.2, and the environment was empty until 1.5.8.
        local want
        for want in \
            'FD0=/dev/console' \
            'FD1=/dev/console' \
            'FD2=/dev/console' \
            'SigBlk=0000000000000000' \
            'Uid=0 0 0 0' \
            'ENV-PATH=/usr/sbin:/usr/bin:/sbin:/bin' \
            'ENV-TERM=linux' \
            'ENV-PS1=kybernet-emergency#' \
            'DONE=1'; do
            if grep -aqF "ST[emergency-shell]-$want" <<< "$ok_out"; then
                echo "  OK: [$label] emergency shell: $want"
            else
                echo "  FAIL: [$label] emergency shell: no ST[emergency-shell]-$want"
                echo "$ok_out" | grep -aE 'ST\[emergency-shell\]|emergency shell' | head -4 || true
                fail=1
            fi
        done
        # 1.4.2 HIGH-2: when the shell exits, the refused board powers off rather
        # than going on to boot the system that failed verification.
        if grep -aqF "refusing to continue boot without edge prerequisites" <<< "$ok_out"; then
            echo "  OK: [$label] when the shell exits, the edge refusal stands"
        else
            echo "  FAIL: [$label] the edge refusal did not stand after the shell exited"
            fail=1
        fi

        _auth_boot "wrongpass" "$initrd" "$label, wrong password"
        bad_out="$AUTH_OUT"
        _assert_no_panic "$bad_out" "$label wrong-password"
        if grep -aqF "AUTHENTICATION FAILED" <<< "$bad_out"; then
            echo "  OK: [$label] wrong password is rejected"
        else
            echo "  FAIL: [$label] wrong password was not rejected"
            fail=1
        fi

        # The brick itself: a rejection must HALT, never reboot into the same
        # refusal. "rebooting" in the log is the loop coming back.
        if grep -aqiF "rebooting" <<< "$bad_out"; then
            echo "  FAIL: [$label] rejection reboots — the reboot loop 1.5.8 fixed"
            fail=1
        else
            echo "  OK: [$label] rejection halts instead of reboot-looping"
        fi
        # And positively: with -no-reboot, a reboot or a power-off ends the VM, so one
        # that is still up CONSOLE_HALT_S seconds after the verdict is a halted board.
        if [ "$CONSOLE_HALTED" = "1" ]; then
            echo "  OK: [$label] the VM was still up ${CONSOLE_HALT_S}s after the rejection"
        else
            echo "  FAIL: [$label] the VM did not stay up after the rejection"
            fail=1
        fi

        AUTH_LAST_OK_OUT="$ok_out"
    }

    # Pass 4a — the LEGACY unsalted SHA-256 credential. 1.5.9 promises it
    # keeps working for one release; this is what makes that a claim rather
    # than an intention.
    _auth_assert "$AUTH_INITRD" "legacy sha256"
    if grep -aqF "legacy unsalted SHA-256" <<< "$AUTH_LAST_OK_OUT"; then
        echo "  OK: [legacy sha256] boot log names the format as deprecated"
    else
        echo "  FAIL: [legacy sha256] deprecation not surfaced in the boot log"
        fail=1
    fi

    # Pass 4b — the argon2id v1 credential, generated by scripts/mkcred.sh.
    # This is the end-to-end proof that the tool this release ships produces
    # something PID 1 can actually verify.
    KDF_INITRD="${SCRIPT_DIR}/initramfs-auth-kdf.cpio.gz"
    if [ ! -f "$KDF_INITRD" ]; then
        _skip_or_fail "argon2id fixture absent (needs openssl 3.2+ with ARGON2ID)"
    else
        _auth_assert "$KDF_INITRD" "argon2id v1"

        # ⚠ THE CREDENTIAL FILE WON OVER THE CONFIG KEY. 1.6.18.
        #
        # This fixture stages the REAL record in /etc/kybernet/emergency.cred
        # (0600) and a deliberately wrong one — same parameters and salt, an
        # all-zero tag — in config.json. `_auth_assert` above has just proved the
        # correct password authenticates, which can ONLY happen if the file won:
        # had the config key won, or had the file been ignored for any reason,
        # the decoy would have been used and no password could have matched.
        #
        # The decoy is a structurally valid v1 record on purpose. A malformed one
        # would be rejected at load and dropped, so the file would win for the
        # wrong reason and this would still pass.
        #
        # This line is the direct evidence, asserted separately so a failure says
        # which half broke: authentication, or the precedence announcement.
        if grep -aqF "emergency.cred present - the emergency_password_hash key is IGNORED" <<< "$AUTH_LAST_OK_OUT"; then
            echo "  OK: [argon2id v1] emergency.cred took precedence over the config key"
        else
            echo "  FAIL: [argon2id v1] the credential file did not take precedence"
            echo "$AUTH_LAST_OK_OUT" | grep -aiE 'emergency.cred|password_hash' | head -3 || true
            fail=1
        fi

        # The parameters must reach the boot log. That is what turns a typo
        # into something an operator sees months before they need the shell,
        # and it is the only externally visible evidence that the KDF path —
        # not the legacy path — is the one that ran.
        if grep -aqE "argon2id t=[0-9]+ m=[0-9]+KiB p=[0-9]+" <<< "$AUTH_LAST_OK_OUT"; then
            echo "  OK: [argon2id v1] boot log reports the KDF parameters"
        else
            echo "  FAIL: [argon2id v1] KDF parameters not reported at load"
            echo "$AUTH_LAST_OK_OUT" | grep -aiE 'credential|argon' | head -3 || true
            fail=1
        fi

        # Neither the salt nor the tag may reach the log. Both are in the
        # record; describe() is supposed to print parameters only.
        KDF_REC=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['emergency_password_hash'])" \
            "${SCRIPT_DIR}/initramfs-auth-kdf/etc/kybernet/config.json" 2>/dev/null || echo "")
        KDF_SALT=$(echo "$KDF_REC" | cut -d'$' -f5)
        KDF_TAG=$(echo "$KDF_REC" | cut -d'$' -f6)
        # ⚠ A LEAK ASSERTION WITH NOTHING TO GREP FOR PASSES VACUOUSLY. If the
        # staging config is missing or python3 is not installed, both fields
        # come back empty, both guards below are false, and the else-arm prints
        # OK having compared nothing. Fail loudly instead — an untestable
        # secret-leak check is worse than an absent one, because it reads as
        # evidence.
        if [ -z "$KDF_SALT" ] || [ -z "$KDF_TAG" ]; then
            echo "  FAIL: [argon2id v1] could not read the staged credential — leak check did not run"
            fail=1
        elif grep -aqF "$KDF_SALT" <<< "$AUTH_LAST_OK_OUT"; then
            echo "  FAIL: [argon2id v1] the salt was printed to the console"
            fail=1
        elif grep -aqF "$KDF_TAG" <<< "$AUTH_LAST_OK_OUT"; then
            echo "  FAIL: [argon2id v1] the stored tag was printed to the console"
            fail=1
        else
            echo "  OK: [argon2id v1] neither salt nor tag reaches the log"
        fi

        # Pass 4c — a REFUSED emergency.cred must not fall back to the config key.
        # 1.7.1.
        #
        # The fixture holds the SAME real record in a 0644 emergency.cred and in
        # config.json's emergency_password_hash. The loader refuses the file, and
        # the key must then NOT answer: there is no credential, so the edge refusal
        # suppresses the shell and the board powers off. From 1.6.18 to 1.7.0 the
        # key answered, and the correct password authenticated against it.
        #
        # ⚠ "Did not authenticate" alone would also pass on a boot that died before
        # phase 6c, so the suppression line is asserted as positive evidence that
        # phase 6c ran and made the decision.
        REF_INITRD="${SCRIPT_DIR}/initramfs-auth-refused.cpio.gz"
        if [ ! -f "$REF_INITRD" ]; then
            _skip_or_fail "refused-credential fixture absent (the no-fallback rule is ungated)"
        else
            _auth_boot "hunter2" "$REF_INITRD" "refused cred"
            ref_out="$AUTH_OUT"
            _assert_no_panic "$ref_out" "refused cred"
            if grep -aqF "emergency.cred is group/world readable - REFUSED" <<< "$ref_out"; then
                echo "  OK: [refused cred] the 0644 credential file is refused"
            else
                echo "  FAIL: [refused cred] the 0644 credential file was not refused (is the fixture 0644?)"
                echo "$ref_out" | grep -aiE 'emergency.cred|credential' | head -3 || true
                fail=1
            fi
            if grep -aqF "the emergency_password_hash key is NOT used as a fallback" <<< "$ref_out"; then
                echo "  OK: [refused cred] the boot log says the config key is not a fallback"
            else
                echo "  FAIL: [refused cred] nothing says the config key was passed over"
                echo "$ref_out" | grep -aiE 'emergency.cred|password_hash' | head -3 || true
                fail=1
            fi
            if grep -aqF "emergency credential read from config.json" <<< "$ref_out"; then
                echo "  FAIL: [refused cred] the config key became the credential after the file was refused"
                fail=1
            else
                echo "  OK: [refused cred] the config key did not become the credential"
            fi
            if grep -aqF "NOT opening a root shell" <<< "$ref_out"; then
                echo "  OK: [refused cred] phase 6c ran and suppressed the shell"
            else
                echo "  FAIL: [refused cred] phase 6c did not report the shell suppressed"
                echo "$ref_out" | grep -aiE 'edge refusal|emergency|phase 6c' | head -3 || true
                fail=1
            fi
            if grep -aqF "emergency shell: authenticated" <<< "$ref_out"; then
                echo "  FAIL: [refused cred] the password authenticated via the config key (the 1.6.18-1.7.0 fallback)"
                fail=1
            else
                echo "  OK: [refused cred] the correct password did not authenticate via the config key"
            fi
        fi
    fi

    rm -f "$AUTH_BAD" "$AUTH_LOG"
fi

if [ $fail -eq 0 ]; then
    echo ""
    echo "=== HARNESS TEST: OK (markers, budget, reactor, edge verification) ==="
    exit 0
else
    echo ""
    echo "=== HARNESS TEST: FAIL ==="
    echo "  full log: $LOG (preserved for inspection)"
    echo "  timed boot: $TIMED_LOG"
    trap - EXIT
    exit 1
fi
