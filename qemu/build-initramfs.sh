#!/usr/bin/env bash
# build-initramfs.sh — stage a minimal initramfs with kybernet as
# /sbin/init for the QEMU PID-1 boot harness.
#
# Builds kybernet via `cyrius build` (1.1.0 removed scripts/build.sh —
# do not reintroduce a wrapper, the manifest pin is the contract).
# Bundles busybox because the harness services exec its applets
# that use shell-init wrappers still work; the primary harness path
# (boot-test.sh with kybernet.harness=1) doesn't need busybox.
#
# Output: qemu/initramfs.cpio.gz + qemu/initramfs/ staging tree.
#
# Usage:
#   qemu/build-initramfs.sh             # default — kybernet binary
#   qemu/build-initramfs.sh BINARY      # override the init binary

set -euo pipefail

# ⚠ BOTH AUTH FIXTURES ARE BUILT INSIDE THE EDGE BLOCK, so any path that
# abandons the edge staging must drop them too. It used to drop only
# initramfs-edge.cpio.gz — so losing veritysetup between runs left the two auth
# cpios behind carrying the PREVIOUS run's /sbin/init, and boot-test.sh keys
# those gates on file existence alone. The auth passes would then report OK for
# a binary that is not the one being cut, which is the worst kind of green.
_drop_stale_fixtures() {
    rm -f "${SCRIPT_DIR}/initramfs-edge.cpio.gz" \
          "${SCRIPT_DIR}/initramfs-auth.cpio.gz" \
          "${SCRIPT_DIR}/initramfs-auth-kdf.cpio.gz" \
          "${SCRIPT_DIR}/initramfs-auth-refused.cpio.gz"
    echo "  dropped stale edge/auth fixtures (${1:-reason unstated}) — those passes will SKIP"
}


SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
INITRAMFS_DIR="${SCRIPT_DIR}/initramfs"
BINARY="${1:-${PROJECT_DIR}/build/kybernet}"

# Build kybernet if the binary is missing or older than the manifest.
if [ ! -f "$BINARY" ] || [ "${PROJECT_DIR}/cyrius.cyml" -nt "$BINARY" ]; then
    echo "Building kybernet (CYRIUS_DCE=1)..."
    (cd "$PROJECT_DIR" && CYRIUS_DCE=1 cyrius build src/main.cyr "$BINARY" >/dev/null)
fi

[ -f "$BINARY" ] || { echo "ERROR: $BINARY not found after build"; exit 1; }

echo "Staging initramfs at ${INITRAMFS_DIR}..."

rm -rf "${INITRAMFS_DIR}"
# /lib64 is created unconditionally so the dev box and CI build the SAME image
# shape. It used to appear only when the host's busybox was DYNAMIC, because
# the libc-staging branch made it — so Arch (dynamic busybox) produced an image
# with /lib64 and Ubuntu's `busybox-static` produced one without. Same script,
# two shapes, which is the divergence class the bsdcpio/cpio split caused at
# 1.6.1. An empty directory costs nothing.
#
# ⚠ Nothing should DEPEND on that difference. The 1.6.6 Landlock fixture
# briefly did — its rule set named /lib64, and since `_landlock_add_path`
# (sandbox.cyr) opens every rule path O_PATH and fails the whole ruleset if it
# cannot, the fixture passed here and failed closed on the runner. The fix was
# not to paper the shape over but to remove the dependency: that fixture is now
# a cyrius binary, which links no libc and needs no loader (rule 39).
mkdir -p "${INITRAMFS_DIR}"/{bin,sbin,dev,proc,sys,run,tmp,etc,usr/bin,var/log,lib64}

# Install kybernet as /sbin/init — kernel rdinit hands off here.
cp "$BINARY" "${INITRAMFS_DIR}/sbin/init"
chmod +x "${INITRAMFS_DIR}/sbin/init"

# ⚠ busybox is NOT optional and the reason changed. It was once bundled only
# for the auxiliary boot-shutdown/boot-crash variants (both deleted); today the
# harness services themselves exec its applets, and a missing busybox is fatal
# below rather than a skipped extra. Bundle it for the services that
# use shell-init wrappers. Harness mode (kybernet.harness=1) doesn't
# need busybox — kybernet runs PID 1 directly and self-shuts.
BUSYBOX=""
for cand in /usr/lib/initcpio/busybox /usr/bin/busybox /bin/busybox; do
    if [ -x "$cand" ]; then BUSYBOX="$cand"; break; fi
done
if [ -n "$BUSYBOX" ]; then
    cp "$BUSYBOX" "${INITRAMFS_DIR}/bin/busybox"
    chmod +x "${INITRAMFS_DIR}/bin/busybox"
    for cmd in sh ls cat mount ps kill sleep echo dmesg true false awk cut grep printf; do
        ln -sf busybox "${INITRAMFS_DIR}/bin/${cmd}"
    done
    # agnoshi alias for kybernet's emergency-shell drop path.
    ln -sf /bin/sh "${INITRAMFS_DIR}/usr/bin/agnoshi"
    echo "  bundled busybox from $BUSYBOX"

    # Arch ships busybox dynamically linked; Ubuntu's busybox-static does not.
    # If dynamic, copy /lib64/ld-linux + the libc family into the initramfs so
    # shell-init wrappers can exec it. argonaut hit this same wall at 1.6.2 and
    # ships the same workaround — pattern lifted.
    #
    # ⚠ TWO PORTABILITY TRAPS, both of which fail SILENTLY and both of which
    # produce the identical symptom: an initramfs whose /bin/sh ENOENTs at exec,
    # i.e. seven of nine services dying with no diagnostic anywhere.
    #
    #   1. This used to branch on `file ... | grep dynamically linked`. `file` is
    #      not in ci.yml's apt list — it is base-image only. No `file` -> empty
    #      pipe -> `if` false -> libc never staged, no warning. `ldd` is in
    #      libc-bin (always present) and exits non-zero on a static binary, which
    #      is exactly the question being asked. One fewer dependency.
    #   2. The lib harvest used `awk '/^\s*\//'`. `\s` is a GNU extension, NOT
    #      POSIX ERE. Ubuntu's /usr/bin/awk is mawk: same input, gawk emits the
    #      loader line and mawk emits nothing, exit 0, no warning. Match the
    #      absolute path with grep and pick the loader by name instead — the
    #      shape already used for veritysetup below.
    if ldd "$BUSYBOX" >/dev/null 2>&1; then
        LIBS=$(ldd "$BUSYBOX" 2>/dev/null | awk '{print $3}' | grep '^/' || true)
        LOADER=$(ldd "$BUSYBOX" 2>/dev/null | awk '/ld-linux|ld64|ld-musl/{print $1}' || true)
        for lib in $LIBS $LOADER; do
            [ -n "$lib" ] || continue
            [ -f "$lib" ] || continue
            tgt_dir="${INITRAMFS_DIR}$(dirname "$lib")"
            mkdir -p "$tgt_dir"
            cp -L "$lib" "$tgt_dir/"
        done
        echo "  bundled dynamic-loader + libc (busybox is dynamically linked)"
    fi
else
    # ⚠ NOT "harness mode unaffected" — that comment was written in 1.1.4 when
    # busybox really was only for the boot-shutdown/boot-crash variants. Since
    # 1.5.0 the primary harness stages nine services and every one of them execs
    # a busybox applet (/bin/true, /bin/sleep, /bin/sh). Worse, the whole
    # config.json heredoc below sits inside a second `[ -n "$BUSYBOX" ]` guard,
    # so no busybox meant no /etc/kybernet at all — and the next unguarded write
    # into that directory aborted under `set -e` complaining about a config file,
    # 200 lines from the actual cause. Fail here, where the reason is legible.
    echo "ERROR: busybox not found — searched /usr/lib/initcpio/busybox," >&2
    echo "       /usr/bin/busybox, /bin/busybox. Install busybox-static." >&2
    echo "       Every harness service execs a busybox applet; there is no" >&2
    echo "       degraded mode that still proves anything." >&2
    exit 1
fi

# Stage a real kybernet config with real services (1.5.0).
#
# This is what makes the harness prove the v1.5.0 property end to end:
# before 1.5.0 `load_config` never parsed the services array, so
# config_services() was always empty, resolve_service_waves short-circuited
# and start_services()'s wave-loop body had never once executed in a real
# boot. With this file present the harness boots, parses two services out
# of JSON, resolves them into dependency waves, and actually forks+execs
# them as PID 1 — and boot-test.sh asserts on the per-service markers.
#
# Both services are /bin/true oneshots so they start, exit 0 immediately,
# and get reaped through the normal SIGCHLD path. kyb-dep is a dependency
# of kyb-svc, so a correct wave resolution must start kyb-dep first.
#
# kyb-confined is the 1.5.2 proof. It carries a real security policy —
# drop every capability, set no_new_privs — and then reports its OWN
# /proc/self/status to the console, so the harness can assert the policy
# actually took effect in the child rather than trusting that kyb_pre_exec
# was called. It writes to /dev/console explicitly because argonaut
# redirects a service's stdout/stderr to /dev/null.
#
# This is also the privileged validation of drop_cap_sets() that the unit
# suite cannot do: under QEMU kybernet is genuinely PID 1 running as root,
# so capset(2) really executes instead of short-circuiting on the euid
# check.
#
# kyb-orphan covers the one property qemu/boot-crash-test.sh existed for:
# reaping a child kybernet did NOT start. `sh -c 'sleep 0.2 & exit 0'` exits
# immediately, so the backgrounded sleep is reparented to PID 1 and, 200 ms
# later, PID 1 must collect it with waitpid(-1): argonaut knows only services.
#
# ⚠ The delay is 0.2 s and not 1 s deliberately: it has to outlive the boot
# pass's ~600 ms shutdown so there is genuinely an orphan to reap, without
# being so long that it dominates the run.
#
# It used to also be the thing that made `removed service cgroups` report one
# fewer than were created — a child still alive inside kyb-orphan's cgroup at
# teardown makes rmdir return EBUSY, because kill_cgroup does not wait for
# SIGKILL to land before remove_service_cgroup runs. That teardown race was
# fixed at 1.6.1 (bounded EBUSY retry in _remove_cgroup_settled), so the count
# is now 9 of 9 regardless of how this fixture is timed. That script has been retired: it booted
# with `-m 256M`, which audit rule 8 says fails alloc_init's mmap outright,
# so it would have panicked before testing anything, and its header still
# described a kybernet without service management.
#
# kyb-health is the 1.6.1 proof, and like kyb-seccomp it exists because a
# whole subsystem had never been executed by any gate. `grep -rn health_check
# qemu/` returned NOTHING before this: no fixture carried a health_check
# block, so `init_poll_health` recorded nothing for any service, both
# handle_health_tick and handle_watchdog_tick drained empty vecs on every
# reactor tick, and every one of 1.5.4's restart-on-threshold and
# watchdog-kill paths was dead code in practice. Worth stating plainly:
# **with no health_check configured there is no watchdog at all**, because
# init_check_watchdog's only non-startup arm is health-check-driven.
#
# It fails deterministically: a TCP connect to 127.0.0.1:9 (discard), which
# nothing in the initramfs listens on. `retries: 1` means the first failed
# poll crosses the threshold, and the reactor's health tick — 2 s under
# `kybernet.harness=loop` — then has to act on it rather than log forever.
#
# ⚠ kyb-health AND kyb-hc-conf START LAST (1.13.0), after kyb-id-relay, the end of the
# longest chain of dependencies here. argonaut's watchdog kills a service that has passed
# no check for interval * retries + timeout since its start, 10.2 s for kyb-health and
# 10.8 s for kyb-hc-conf, and nothing is checked before the reactor starts. On a slow
# boot that was ten seconds after these two had started, so the watchdog killed them
# after one check or before the first.
#
# kyb-seccomp is the 1.6.0 proof, and it is the fixture whose absence let a
# fatal defect ship for three releases. `"seccomp": "basic"` did not merely
# fail to confine — it KILLED every service it was applied to, because the
# 37-syscall allowlist had no `execve` and the filter's default action was
# SECCOMP_RET_KILL_PROCESS. seccomp_apply's only production call site is
# kyb_pre_exec, and argonaut execs on the very next line, so the service died
# with SIGSYS before running one instruction. No harness service had ever set
# the key, so `seccomp_apply` had never executed in a release gate on either
# arch.
#
# This service reports its OWN /proc/self/status Seccomp fields to the
# console, so the gate asserts the filter was really loaded IN THE CHILD
# (Seccomp: 2 = filter mode, Seccomp_filters: 1) rather than trusting that
# kyb_pre_exec was reached — the same shape as kyb-confined above. That it
# produces output at all is the other half: it proves the profile no longer
# kills what it confines.
#
# It works without any fork because `sh -c '<simple command>'` execs the
# command directly. Process creation is deliberately NOT on the basic
# allowlist, so a fixture with two commands or a pipeline would be denied.
#
# kyb-crash is the 1.5.4 proof. /bin/false exits 1 immediately, so argonaut
# raises a CRASH_RESTART with an exponential backoff and kybernet ENQUEUES it
# rather than relaunching inline; the reactor's 1 s restart tick performs the
# relaunch once the delay elapses. Only observable under
# `kybernet.harness=loop`, since the boot-only pass shuts down before the
# reactor starts. Pre-1.5.4 the backoff was passed as a stop timeout and
# discarded, so a crash-looping service was relaunched as fast as it could
# die until max_restarts tripped.
#
# ⚠ IT KEEPS THE DEFAULT POLICY, a delay of 1 s that doubles, because the reactor pass
# measures each of its pauses against that. kyb-flap fails the same way with a delay of
# 100 ms, so that every restart tick has something to do (1.13.0): the pass also asks what
# the last exit and the last restart spent, and needs a few of each in its five seconds.
# From kyb-crash alone there were three or four.
#
# kyb-limited is the 1.5.5 proof, and it proves three things at once that
# the pre-1.5.5 tree could not have produced:
#   1. cgroup.subtree_control is enabled, so memory.max EXISTS at all.
#      Before 1.5.5 a service cgroup held only the core cgroup.* files and
#      every limit write would have returned ENOENT.
#   2. The values kybernet wrote are the values the KERNEL accepted —
#      read back from inside the service, not trusted from a kybernet log.
#   3. The service is in its cgroup BEFORE it runs. It is a ONESHOT
#      deliberately: argonaut waits for a oneshot inside init_start_service
#      and returns 0, so under the old post-start create->move there was no
#      surviving pid and a oneshot never got a cgroup at all. Its
#      /proc/self/cgroup resolving to kybernet.slice/kyb-limited is only
#      possible because the child joins itself in kyb_pre_exec.
# It also prints kyb-live's memory.max as a control: kyb-live carries no
# limits block, so that must read "max" while kyb-limited reads 67108864 —
# which distinguishes "kybernet wrote the value" from "the file happens to
# contain a default".
#
# kyb-live is the 1.5.3 proof: at shutdown the sweep must kill and rmdir
# every service cgroup, which boot-test.sh asserts via the "removed service
# cgroups:" marker. Before 1.5.3 create_service_cgroup and move_to_cgroup
# were the only cgroup calls with production call sites, so the directories
# just accumulated.
#
# NOTE the count changed at 1.5.5. It used to be 2 — only the services that
# stayed RUNNING got a cgroup, because creation happened after
# init_start_service returned a live pid and a completed oneshot had no
# surviving process to move. Now the cgroup is created BEFORE the fork and
# the child joins itself, so every service gets one and the sweep removes
# all 6.
#
# kyb-live doubles as the 1.5.5 control case: it carries no limits block, so
# its memory.max must read "max" while kyb-limited's reads 67108864.
#
# shutdown_timeout_ms is deliberately short. Now that services actually
# run, shutdown really does SIGTERM them and poll in 50 ms steps up to the
# timeout — the mode defaults include a long-lived shell (agnoshi -> busybox
# sh) that does not exit instantly. The pre-1.5.0 boot started nothing, so
# the 3000 ms budget was calibrated against a shutdown with no work to do.
# 400 ms keeps the graceful-stop path exercised without spending the budget
# waiting for it.
# The `[ -n "$BUSYBOX" ]` guard that used to wrap this block is gone: a
# missing busybox is now fatal above, so the guard was provably always
# true — and while it stood, no busybox meant no /etc/kybernet directory
# and an abort 200 lines later blaming the edge config.
# ⚠ Rule 27's fixture for sd_notify. Before 1.6.3 `grep -rn notify qemu/`
# returned NOTHING: kybernet bound the socket, registered it with epoll and
# wrote a handler, and no gate had ever delivered a single datagram to it.
# That is the identical shape to `"seccomp": "basic"`, which shipped for three
# releases killing every service it touched. Built here rather than shipped as
# a shell one-liner because sending to a unix DGRAM socket needs `nc -u -U`,
# which Ubuntu's busybox-static does not provide (rule 39).
NOTIFY_FIX_BIN="${PROJECT_DIR}/build/notify-fixture"
if ! (cd "$PROJECT_DIR" && cyrius build qemu/notify-fixture.cyr "$NOTIFY_FIX_BIN" >/dev/null); then
    echo "  ERROR: could not build qemu/notify-fixture.cyr (compiler output above)"
    exit 1
fi
cp "$NOTIFY_FIX_BIN" "${INITRAMFS_DIR}/usr/bin/kyb-notify-fixture"

# Landlock probe — a cyrius binary for the same reason as the notify one: it
# links no libc, so its rule set does not depend on the build host's busybox
# linkage. See qemu/landlock-fixture.cyr's header.
LL_FIX_BIN="${PROJECT_DIR}/build/landlock-fixture"
if ! (cd "$PROJECT_DIR" && cyrius build qemu/landlock-fixture.cyr "$LL_FIX_BIN" >/dev/null); then
    echo "  ERROR: could not build qemu/landlock-fixture.cyr (compiler output above)"
    exit 1
fi
cp "$LL_FIX_BIN" "${INITRAMFS_DIR}/usr/bin/kyb-landlock-fixture"
chmod +x "${INITRAMFS_DIR}/usr/bin/kyb-landlock-fixture"
echo "  staged kyb-landlock-fixture (Landlock probe)"

# Seccomp probe — a cyrius binary for the same reason as the notify and
# Landlock ones, and see its header for the decision it encodes: `basic` is
# measured against libc-free static binaries, which is what every AGNOS service
# is. The busybox `kyb-seccomp` fixture stays as an additional shape, but it can
# no longer be the only evidence, because its syscall set is a property of the
# build host's busybox linkage rather than of this repo.
SC_FIX_BIN="${PROJECT_DIR}/build/seccomp-fixture"
if ! (cd "$PROJECT_DIR" && cyrius build qemu/seccomp-fixture.cyr "$SC_FIX_BIN" >/dev/null); then
    echo "  ERROR: could not build qemu/seccomp-fixture.cyr (compiler output above)"
    exit 1
fi
cp "$SC_FIX_BIN" "${INITRAMFS_DIR}/usr/bin/kyb-seccomp-fixture"
chmod +x "${INITRAMFS_DIR}/usr/bin/kyb-seccomp-fixture"
echo "  staged kyb-seccomp-fixture (seccomp basic probe)"

# qemu/svc-fixture.cyr (1.7.5 in this image): `kyb-env` runs its `status` mode, which
# reports every KYB_* variable in its environment. The same binary is the aarch64
# gate's service fixture and the auth images' emergency shell (below).
SVC_BIN="${PROJECT_DIR}/build/svc-fixture"
if ! (cd "$PROJECT_DIR" && cyrius build qemu/svc-fixture.cyr "$SVC_BIN" >/dev/null); then
    echo "  ERROR: could not build qemu/svc-fixture.cyr (compiler output above)"
    exit 1
fi
cp "$SVC_BIN" "${INITRAMFS_DIR}/usr/bin/kyb-svc-fixture"
chmod +x "${INITRAMFS_DIR}/usr/bin/kyb-svc-fixture"
echo "  staged kyb-svc-fixture (status / environment probe)"

# agnos-init (1.7.6) at its production path. It is a PRODUCT binary, built by the
# documented `CYRIUS_DCE=1 cyrius build src/agnos_init.cyr build/agnos-init`, which
# boot-test.sh checks is not stale; this script only stages it, as it does kybernet.
AI_BIN="${PROJECT_DIR}/build/agnos-init"
[ -f "$AI_BIN" ] || { echo "  ERROR: $AI_BIN not found (build it first; see boot-test.sh)"; exit 1; }
mkdir -p "${INITRAMFS_DIR}/usr/lib/agnos"
cp "$AI_BIN" "${INITRAMFS_DIR}/usr/lib/agnos/agnos-init"
chmod 755 "${INITRAMFS_DIR}/usr/lib/agnos/agnos-init"
# The users agnos-init looks up. user 1000's primary gid is 1001 on purpose, so the
# gate can tell a gid read from here from one assumed equal to the uid.
cat > "${INITRAMFS_DIR}/etc/passwd" << 'PWEOF'
root:x:0:0:root:/root:/bin/sh
agnos:x:900:900:AGNOS Agent Runtime:/var/lib/agnos:/usr/sbin/nologin
agnos-llm:x:901:901:AGNOS LLM Gateway:/var/lib/agnos/models:/usr/sbin/nologin
user:x:1000:1001:AGNOS User:/home/user:/bin/sh
PWEOF
echo "  staged /usr/lib/agnos/agnos-init and /etc/passwd"

# The truncate probe's victim: outside the fixture's Landlock rule set, with
# 16 known bytes. If the sandbox governs TRUNCATE this file is untouched; if
# it does not, the fixture zeroes it and says so. Staged as its own file so a
# broken sandbox does not corrupt config.json mid-boot. 1.6.14 HIGH-2.
printf '0123456789abcdef' > "${INITRAMFS_DIR}/etc/kyb-landlock-victim"
echo "  staged kyb-landlock-victim (16 bytes, truncate probe target)"
chmod +x "${INITRAMFS_DIR}/usr/bin/kyb-notify-fixture"
echo "  staged kyb-notify-fixture (sd_notify client)"

mkdir -p "${INITRAMFS_DIR}/etc/kybernet"
# kyb-env's env_files entry (1.7.5). KYB_OVERRIDDEN is also set by its
# `environment` block, and the file must win: systemd's EnvironmentFile= order.
cat > "${INITRAMFS_DIR}/etc/kybernet/kyb-env.env" << 'ENVEOF'
# kyb-env's environment file
KYB_FROM_FILE="file value"
KYB_OVERRIDDEN=from file
ENVEOF
# kyb-env-bad's env_files entry (1.10.0). `export` makes the name "export KYB_BAD".
cat > "${INITRAMFS_DIR}/etc/kybernet/kyb-env-bad.env" << 'ENVEOF'
export KYB_BAD=1
ENVEOF
cat > "${INITRAMFS_DIR}/etc/kybernet/config.json" << 'CFGEOF'
{
  "boot_mode": "recovery",
  "log_to_console": true,
  "shutdown_timeout_ms": 400,
  "services": [
    {
      "name": "kyb-svc",
      "description": "harness service",
      "binary": "/bin/true",
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["kyb-dep"]
    },
    {
      "name": "kyb-dep",
      "description": "harness dependency",
      "binary": "/bin/true",
      "type": "oneshot",
      "restart": "never"
    },
    {
      "name": "kyb-live",
      "description": "long-lived service: exercises cgroup create/move/teardown",
      "binary": "/bin/sleep",
      "args": ["30"],
      "type": "simple",
      "restart": "never"
    },
    {
      "name": "kyb-crash",
      "description": "always fails: exercises the deferred-restart queue",
      "binary": "/bin/false",
      "type": "simple",
      "restart": "on-failure"
    },
    {
      "name": "kyb-flap",
      "description": "fails like kyb-crash and is started again at every restart tick: exits and restarts to judge",
      "binary": "/bin/false",
      "type": "simple",
      "restart": "on-failure",
      "restart_config": { "max_restarts": 1000, "base_delay_ms": 100, "max_delay_ms": 100 }
    },
    {
      "name": "kyb-limited",
      "description": "reports its own cgroup limits; depends_on kyb-live because its control case reads kyb-live's cgroup",
      "depends_on": ["kyb-live"],
      "binary": "/bin/sh",
      "args": ["-c", "C=$(cut -d: -f3 /proc/self/cgroup); D=/sys/fs/cgroup$C; { echo LIMIT-cgroup=$C; echo LIMIT-memmax=$(cat $D/memory.max 2>&1); echo LIMIT-pidsmax=$(cat $D/pids.max 2>&1); echo LIMIT-cpuweight=$(cat $D/cpu.weight 2>&1); echo LIMIT-memhigh=$(cat $D/memory.high 2>&1); echo LIMIT-cpumax=$(cat $D/cpu.max 2>&1); echo LIMIT-ctrl=$(cat /sys/fs/cgroup/kybernet.slice/cgroup.subtree_control 2>&1); echo LIMIT-unlimited=$(cat /sys/fs/cgroup/kybernet.slice/kyb-live/memory.max 2>&1); } > /dev/console 2>&1"],
      "type": "oneshot",
      "restart": "never",
      "limits": {
        "memory_max": 67108864,
        "memory_high": 50331648,
        "cpu_weight": 250,
        "pids_max": 32,
        "cpu_max_us": 50000
      }
    },
    {
      "name": "kyb-confined",
      "description": "reports its own confinement to the console",
      "binary": "/bin/sh",
      "args": ["-c", "grep -E '^(CapEff|NoNewPrivs)' /proc/self/status > /dev/console 2>&1"],
      "type": "oneshot",
      "restart": "never",
      "security": {
        "no_new_privs": true,
        "capabilities": []
      }
    },
    {
      "name": "kyb-orphan",
      "description": "backgrounds a child then exits, orphaning it to PID 1",
      "binary": "/bin/sh",
      "args": ["-c", "sleep 0.2 & exit 0"],
      "type": "oneshot",
      "restart": "never"
    },
    {
      "name": "kyb-health",
      "description": "fails a TCP health check; retries 10 and a start in the last wave keep its watchdog deadline outside the 5 s window, so the PROBE is always observed",
      "binary": "/bin/sleep",
      "args": ["600"],
      "type": "simple",
      "restart": "on-failure",
      "depends_on": ["kyb-id-relay"],
      "health_check": {
        "type": "tcp",
        "target": "127.0.0.1",
        "port": 9,
        "interval_ms": 1000,
        "timeout_ms": 200,
        "retries": 10
      }
    },
    {
      "name": "kyb-wdog",
      "description": "the same failing check with retries 1: a 1.2 s watchdog deadline, so the watchdog KILL is always observed",
      "binary": "/bin/sleep",
      "args": ["600"],
      "type": "simple",
      "restart": "on-failure",
      "health_check": {
        "type": "tcp",
        "target": "127.0.0.1",
        "port": 9,
        "interval_ms": 1000,
        "timeout_ms": 200,
        "retries": 1
      }
    },
    {
      "name": "kyb-seccomp",
      "description": "reports its own seccomp state from under the basic profile",
      "binary": "/bin/sh",
      "args": ["-c", "grep -E '^(Seccomp|Seccomp_filters)' /proc/self/status > /dev/console 2>&1"],
      "type": "oneshot",
      "restart": "never",
      "security": {
        "seccomp": "basic",
        "no_new_privs": true
      }
    },
    {
      "name": "kyb-nonroot",
      "description": "runs as uid/gid 65534 and records its OWN Uid line",
      "binary": "/bin/sh",
      "args": ["-c", "grep '^Uid:' /proc/self/status > /dev/shm/nonroot.txt 2>&1; grep '^Gid:' /proc/self/status >> /dev/shm/nonroot.txt 2>&1"],
      "type": "oneshot",
      "restart": "never",
      "security": {
        "uid": 65534,
        "gid": 65534,
        "no_new_privs": true
      }
    },
    {
      "name": "kyb-nonroot-read",
      "description": "root reader that surfaces kyb-nonroot's Uid (awk, not sed: sed is not symlinked)",
      "binary": "/bin/sh",
      "args": ["-c", "awk '{print \"NONROOT-\" $0}' /dev/shm/nonroot.txt > /dev/console 2>&1"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["kyb-nonroot"]
    },
    {
      "name": "kyb-prereq-fail",
      "description": "1.6.17: a oneshot that CANNOT start — its binary does not exist",
      "binary": "/usr/bin/kyb-does-not-exist",
      "type": "oneshot",
      "restart": "never"
    },
    {
      "name": "kyb-prereq-dep",
      "description": "1.6.17: depends on a service that fails; must be SKIPPED, never started",
      "binary": "/bin/sh",
      "args": ["-c", "echo PREREQ-DEP-RAN > /dev/console 2>&1"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["kyb-prereq-fail"]
    },
    {
      "name": "kyb-capuid",
      "description": "1.6.14 HIGH-3: BOTH a capability keep-list AND a uid drop",
      "binary": "/bin/sh",
      "args": ["-c", "grep -E '^(Uid|CapPrm|CapAmb|CapBnd):' /proc/self/status > /dev/shm/capuid.txt 2>&1"],
      "type": "oneshot",
      "restart": "never",
      "security": {
        "capabilities": ["cap_net_bind_service"],
        "uid": 65534,
        "gid": 65534,
        "no_new_privs": true
      }
    },
    {
      "name": "kyb-capuid-read",
      "description": "root reader that surfaces kyb-capuid's own status lines",
      "binary": "/bin/sh",
      "args": ["-c", "awk '{print \"CAPUID-\" $0}' /dev/shm/capuid.txt > /dev/console 2>&1"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["kyb-capuid"]
    },
    {
      "name": "kyb-landlock",
      "description": "granted /usr and /dev only; /etc is deliberately NOT granted",
      "binary": "/usr/bin/kyb-landlock-fixture",
      "type": "oneshot",
      "restart": "never",
      "security": {
        "landlock": [ {"path": "/usr", "access": "read-exec"},
                      {"path": "/dev", "access": "read-write"} ],
        "landlock_optional": false,
        "no_new_privs": true
      }
    },
    {
      "name": "kyb-notify",
      "description": "type=notify: stays STARTING until its own READY=1 promotes it",
      "binary": "/usr/bin/kyb-notify-fixture",
      "type": "notify",
      "watchdog_ms": 30000,
      "restart": "never"
    },
    {
      "name": "kyb-seccomp-on",
      "description": "the basic profile, probed from inside the child: off-list mkdirat must be denied",
      "binary": "/usr/bin/kyb-seccomp-fixture",
      "type": "oneshot",
      "restart": "never",
      "security": {
        "seccomp": "basic",
        "no_new_privs": true
      }
    },
    {
      "name": "kyb-seccomp-off",
      "description": "SAME BINARY, NO SECURITY BLOCK — the control arm; mkdirat must SUCCEED here",
      "binary": "/usr/bin/kyb-seccomp-fixture",
      "type": "oneshot",
      "restart": "never"
    },
    {
      "name": "kyb-env",
      "description": "reports what environment and env_files delivered (1.7.5)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["status"],
      "type": "oneshot",
      "restart": "never",
      "environment": { "KYB_FROM_CONFIG": "config value", "KYB_OVERRIDDEN": "from config" },
      "env_files": ["/etc/kybernet/kyb-env.env"]
    },
    {
      "name": "kyb-envgen",
      "description": "writes kyb-env-late's env file, long after config.json was read (1.10.0)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["write", "/run/kyb-late.env", "KYB_LATE=written at boot"],
      "type": "oneshot",
      "restart": "never"
    },
    {
      "name": "kyb-env-late",
      "description": "an env file that did not exist at config load, read at its start (1.10.0)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["status"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["kyb-envgen"],
      "env_files": ["/run/kyb-late.env"]
    },
    {
      "name": "kyb-env-gone",
      "description": "an env file nothing writes: its start fails, the load does not (1.10.0)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["status"],
      "type": "oneshot",
      "restart": "never",
      "env_files": ["/run/kyb-never-written.env"]
    },
    {
      "name": "kyb-env-bad",
      "description": "a bad variable name in an env file fails the child before exec (1.10.0)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["status"],
      "type": "oneshot",
      "restart": "never",
      "env_files": ["/etc/kybernet/kyb-env-bad.env"]
    },
    {
      "name": "kyb-mode-in",
      "description": "required_for_modes names this boot's mode, so it runs (1.10.0)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["status"],
      "type": "oneshot",
      "restart": "never",
      "required_for_modes": ["server", "recovery"]
    },
    {
      "name": "kyb-mode-out",
      "description": "required_for_modes names another mode, so it is not registered (1.10.0)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["status"],
      "type": "oneshot",
      "restart": "never",
      "required_for_modes": ["edge"]
    },
    {
      "name": "kyb-hc-conf",
      "description": "a command health check, which runs under this service's confinement (1.8.1)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["sleep", "600"],
      "type": "simple",
      "restart": "never",
      "depends_on": ["kyb-id-relay"],
      "security": { "seccomp": "basic", "no_new_privs": true, "capabilities": [] },
      "health_check": {
        "type": "command",
        "target": "/usr/bin/kyb-svc-fixture status",
        "interval_ms": 1000,
        "timeout_ms": 800,
        "retries": 10
      }
    },
    {
      "name": "kyb-hup",
      "description": "rotates the credential across twelve SIGHUPs; nothing else runs the reload path (1.9.0)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["hup", "12", "/etc/kybernet/reload-a.json", "/etc/kybernet/reload-b.json"],
      "type": "simple",
      "restart": "never"
    },
    {
      "name": "kyb-ready-ok",
      "description": "a ready_check that passes, the control for kyb-ready-fail (1.7.5)",
      "binary": "/bin/sleep",
      "args": ["30"],
      "type": "simple",
      "restart": "never",
      "ready_check": { "type": "process-alive", "timeout_ms": 2000, "retries": 3, "retry_delay_ms": 100 }
    },
    {
      "name": "kyb-ready-fail",
      "description": "a ready_check that cannot pass: nothing listens on port 9 (1.7.5)",
      "binary": "/bin/sleep",
      "args": ["30"],
      "type": "simple",
      "restart": "never",
      "ready_check": { "type": "tcp", "target": "127.0.0.1", "port": 9,
                       "timeout_ms": 500, "retries": 2, "retry_delay_ms": 50 }
    },
    {
      "name": "kyb-mknod-in",
      "description": "1.12.0: an input node for agnos-init to grant, on any board (no driver behind it)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["mknod", "/dev/input/event90", "13", "154"],
      "type": "oneshot",
      "restart": "never"
    },
    {
      "name": "kyb-mknod-fb",
      "description": "1.12.0: /dev/fb0, or the real one left as it is (EXISTS)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["mknod", "/dev/fb0", "29", "0"],
      "type": "oneshot",
      "restart": "never"
    },
    {
      "name": "agnos-init",
      "description": "the real agnos-init oneshot: the AGNOS directory layout (1.7.6), device grants (1.12.0)",
      "binary": "/usr/lib/agnos/agnos-init",
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["kyb-mknod-in", "kyb-mknod-fb"]
    },
    {
      "name": "kyb-agnos-dirs",
      "description": "observer: lstat()s what agnos-init made, from inside the guest (1.7.6)",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["stat", "/run/agnos/agents", "/run/agnos/plugins", "/run/user/1000",
               "/var/lib/agnos/agents", "/var/lib/agnos/agent-memory", "/var/lib/agnos/models",
               "/var/log/agnos", "/dev/input/event90", "/dev/fb0", "/sys/fs/cgroup/kybernet.slice",
               "/dev/console"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["agnos-init"]
    },
    {
      "name": "kyb-grant",
      "description": "1.12.0: aethersafha's identity (900:900 + video, input) opens the granted nodes",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["open", "/dev/input/event90", "/dev/fb0"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["agnos-init"],
      "security": { "uid": 900, "gid": 900, "groups": [44, 104] }
    },
    {
      "name": "kyb-nogrant",
      "description": "1.12.0: control arm, the same uid with no groups: EACCES on all three",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["open", "/dev/input/event90", "/dev/fb0", "/dev/console"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["agnos-init"],
      "security": { "uid": 900, "gid": 900 }
    },
    {
      "name": "kyb-grant-user",
      "description": "agnoshi's identity (1000:1000, no groups) opens the console agnos-init grants its group",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["open", "/dev/console"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["agnos-init"],
      "security": { "uid": 1000, "gid": 1000 }
    },
    {
      "name": "kyb-deleg",
      "description": "1.12.0: a delegated service makes a cgroup below its own and moves into it",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["cgdelegate"],
      "type": "oneshot",
      "restart": "never",
      "security": { "uid": 900, "gid": 900, "delegate": true }
    },
    {
      "name": "kyb-nodeleg",
      "description": "1.12.0: control arm, the same uid undelegated: EACCES",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["cgdelegate"],
      "type": "oneshot",
      "restart": "never",
      "security": { "uid": 900, "gid": 900 }
    },
    {
      "name": "kyb-id-relay",
      "description": "1.12.0: root relay for the four probes that may not open the console",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["relay", "/dev/shm/kyb-st-kyb-grant.txt", "/dev/shm/kyb-st-kyb-nogrant.txt",
               "/dev/shm/kyb-st-kyb-deleg.txt", "/dev/shm/kyb-st-kyb-nodeleg.txt"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["kyb-grant", "kyb-nogrant", "kyb-deleg", "kyb-nodeleg"]
    }
  ]
}
CFGEOF
# ⚠ PADDED PAST THE OLD 16 KiB LIMIT (1.7.8). kybernet refused any config.json over
# 16,384 bytes until 1.7.8, so every boot of this image (and of the quiet image, built
# from it) proves a larger one loads, and pass 1 checks the size kybernet reports.
# kybernet ignores top-level keys it does not know; "comment" is one.
_PAD="$(printf 'kybernet ignores this key; it makes this file larger than 16 KiB. %.0s' $(seq 1 200))"
sed -i "1a\\  \"comment\": \"${_PAD}\"," "${INITRAMFS_DIR}/etc/kybernet/config.json"
# The two configs kyb-hup rotates between (1.9.0): this one plus a credential, identical
# but for the tag, so both parse to the same shape. No KDF runs at load, and nothing
# here requires the credential. Since 1.10.0 they also carry everything else a reload
# keeps, an edge block with baselines (a recovery board parses it and acts on none of
# it), and b's start_timeout_ms is one a reload must reject, leaving a's in force.
_HUP_REC='v1$1$8192$1$00112233445566778899aabbccddeeff$'
_HUP_D="$(printf 'd%.0s' $(seq 1 64))"
_HUP_E="$(printf 'e%.0s' $(seq 1 64))"
_HUP_F="$(printf 'f%.0s' $(seq 1 64))"
_HUP_EDGE="\"edge\": {\"pcr_bindings\": \"0+7\", \"root_device\": \"/dev/vda\", \"hash_device\": \"/dev/vdb\", \"root_hash\": \"${_HUP_D}\", \"expected_pcrs\": [\"${_HUP_E}\", \"${_HUP_F}\"]}"
for _v in a b; do
    _TAG="$(printf "${_v}%.0s" $(seq 1 64))"
    _TMO=120000
    [ "$_v" = "b" ] && _TMO=90
    sed "1a\\  \"emergency_password_hash\": \"${_HUP_REC}${_TAG}\", \"start_timeout_ms\": ${_TMO}, ${_HUP_EDGE}," \
        "${INITRAMFS_DIR}/etc/kybernet/config.json" > "${INITRAMFS_DIR}/etc/kybernet/reload-${_v}.json"
done
# Counted, not hardcoded — it said "2 services" from 1.5.0 until 1.6.1
# while staging nine, which is the kind of stale number that makes a log
# line worse than no log line.
_SVC_N=$(python3 -c "import json,sys;print(len(json.load(open(sys.argv[1]))['services']))" \
    "${INITRAMFS_DIR}/etc/kybernet/config.json" 2>/dev/null || echo "?")
echo "  staged /etc/kybernet/config.json (${_SVC_N} services)"

# Minimal /etc/hosts so any resolver lookups during boot don't fail
# on missing localhost.
cat > "${INITRAMFS_DIR}/etc/hosts" << 'EOF'
127.0.0.1 localhost
::1       localhost
EOF

# Device nodes. kybernet mounts devtmpfs as phase-1, but the kernel
# needs /dev/console before that to route serial output; pre-create
# the minimum set. mknod requires CAP_MKNOD; skip silently otherwise.
sudo mknod "${INITRAMFS_DIR}/dev/console" c 5 1 2>/dev/null || true
sudo mknod "${INITRAMFS_DIR}/dev/null"    c 1 3 2>/dev/null || true
sudo mknod "${INITRAMFS_DIR}/dev/ttyS0"   c 4 64 2>/dev/null || true
sudo mknod "${INITRAMFS_DIR}/dev/kmsg"    c 1 11 2>/dev/null || true
# Say which of the two image shapes was just built. `|| true` on each mknod
# means this silently produces EITHER an image with four device nodes (CI:
# passwordless sudo) or one with none (a dev box where sudo prompts) — two
# materially different initramfses, previously indistinguishable from the log.
if [ -c "${INITRAMFS_DIR}/dev/console" ]; then
    echo "  /dev nodes: created (console, null, ttyS0, kmsg)"
else
    echo "  /dev nodes: SKIPPED — no CAP_MKNOD (sudo unavailable or prompting)"
    echo "              the kernel mounts devtmpfs, so the boot still works"
fi
sudo chmod 666 "${INITRAMFS_DIR}/dev/console" "${INITRAMFS_DIR}/dev/null" "${INITRAMFS_DIR}/dev/ttyS0" "${INITRAMFS_DIR}/dev/kmsg" 2>/dev/null || true

# ============================================================
# Edge-boot fixture (1.5.7) — a second initramfs for the edge pass.
#
# Built ONLY when veritysetup is available, and its absence is a SKIP, never
# a pass: boot-test.sh keys the edge pass on this file existing.
#
# Why a second image rather than a mode flag: edge boot only runs when
# boot_mode == BOOT_EDGE, and the main harness config is `recovery`. Baking
# a separate config keeps the 1.5.0-1.5.6 gates byte-for-byte unchanged.
#
# What this can and cannot prove. `veritysetup verify` walks the hash tree
# in PURE USERSPACE — no device-mapper, no kernel module, no /dev/mapper —
# so it runs in an initramfs where dm is a module nothing can load. That is
# the whole reason kybernet verifies with `verify` rather than `open`.
# It CANNOT prove `veritysetup open` or a LUKS unlock; those need a real dm
# stack, which the TPM board below has (1.11.0).
#
# Verified unprivileged on the host before this was written: format emits a
# root hash, and verify returns 0 on a good pair, 1 on a wrong root hash,
# and 2 on corrupted data.
EDGE_DIR="${SCRIPT_DIR}/edge"
if command -v veritysetup >/dev/null 2>&1; then
    rm -rf "$EDGE_DIR"; mkdir -p "$EDGE_DIR"
    # 1 MiB, not 4. This used to say "CI runners have no KVM, so the edge
    # passes run under TCG" — which contradicts ci.yml, where the prereq step
    # requires /dev/kvm and skips the job without it. Both comments could not
    # be right and one of them was going to mislead someone. The real reason
    # to keep it at 1 MiB is that it is enough: a genuine Merkle tree over 256
    # blocks exercises the whole format/verify round trip, and growing it buys
    # nothing but wall time — which matters more, not less, under the nested
    # virtualisation CI actually runs on.
    dd if=/dev/urandom of="${EDGE_DIR}/data.img" bs=1M count=1 status=none
    truncate -s 1M "${EDGE_DIR}/hash.img"
    # stderr kept in a file, not discarded: when this produces no root hash the
    # else arm below drops all three fixtures and every dependent pass turns
    # into a SKIP (or, under HARNESS_STRICT, a failure) whose stated reason is
    # "no fixture" — with veritysetup's actual complaint thrown away.
    _VS_ERR="${EDGE_DIR}/.veritysetup-format.err"
    EDGE_ROOT_HASH=$(veritysetup format "${EDGE_DIR}/data.img" "${EDGE_DIR}/hash.img" 2>"$_VS_ERR" \
        | awk '/Root hash/{print $3}')

    if [ -n "$EDGE_ROOT_HASH" ] && [ ${#EDGE_ROOT_HASH} -eq 64 ]; then
        # Stage veritysetup and its whole shared-library closure. Same
        # approach the busybox block above uses for a dynamically linked
        # binary, just with more libraries.
        EDGE_STAGE="${SCRIPT_DIR}/initramfs-edge"
        rm -rf "$EDGE_STAGE"
        mkdir -p "$EDGE_STAGE"
        # Copy everything EXCEPT ./dev. The device nodes were created by the
        # `sudo mknod` block above, and recreating them needs CAP_MKNOD —
        # `cp -a` of a character device fails with EPERM for an unprivileged
        # user, which under `set -e` killed the whole build on CI. They are
        # re-made below with the same best-effort pattern the main tree uses.
        tar -cf - -C "${INITRAMFS_DIR}" --exclude=./dev . | tar -xf - -C "$EDGE_STAGE"
        mkdir -p "${EDGE_STAGE}/dev" "${EDGE_STAGE}/usr/bin" "${EDGE_STAGE}/usr/lib" "${EDGE_STAGE}/lib64"
        sudo mknod "${EDGE_STAGE}/dev/console" c 5 1 2>/dev/null || true
        sudo mknod "${EDGE_STAGE}/dev/null"    c 1 3 2>/dev/null || true
        sudo mknod "${EDGE_STAGE}/dev/ttyS0"   c 4 64 2>/dev/null || true
        sudo mknod "${EDGE_STAGE}/dev/kmsg"    c 1 11 2>/dev/null || true
        sudo chmod 666 "${EDGE_STAGE}/dev/console" "${EDGE_STAGE}/dev/null" \
            "${EDGE_STAGE}/dev/ttyS0" "${EDGE_STAGE}/dev/kmsg" 2>/dev/null || true
        VS=$(command -v veritysetup)
        cp "$VS" "${EDGE_STAGE}/usr/bin/veritysetup"
        # Stage every shared object at its ORIGINAL absolute path, not into
        # a single /usr/lib. There is no ld.so.cache in the initramfs, so the
        # loader falls back to its compiled-in defaults — which on a
        # multiarch distro (Ubuntu, as CI runs) are
        # /lib/x86_64-linux-gnu and /usr/lib/x86_64-linux-gnu, NOT /usr/lib.
        # Flattening them worked on Arch and would have silently produced an
        # unrunnable veritysetup on the runner.
        for lib in $(ldd "$VS" 2>/dev/null | awk '{print $3}' | grep '^/'); do
            mkdir -p "${EDGE_STAGE}$(dirname "$lib")"
            cp -L "$lib" "${EDGE_STAGE}${lib}" 2>/dev/null || true
        done
        LOADER=$(ldd "$VS" 2>/dev/null | awk '/ld-linux/{print $1}')
        if [ -n "$LOADER" ] && [ -f "$LOADER" ]; then
            mkdir -p "${EDGE_STAGE}$(dirname "$LOADER")"
            cp -L "$LOADER" "${EDGE_STAGE}${LOADER}" 2>/dev/null || true
        fi

        # boot_mode edge + a real device-backed dm-verity triple. The images
        # are attached as virtio disks by boot-test.sh; CONFIG_VIRTIO_BLK is
        # builtin on the harness kernel, so /dev/vda and /dev/vdb appear
        # with no modules, no udev and no losetup.
        cat > "${EDGE_STAGE}/etc/kybernet/config.json" << EDGECFG
{
  "boot_mode": "edge",
  "verify_boot": true,
  "shutdown_timeout_ms": 400,
  "edge": {
    "readonly_rootfs": true,
    "tpm_attestation": false,
    "luks_enabled": false,
    "max_boot_ms": 20000,
    "root_device": "/dev/vda",
    "hash_device": "/dev/vdb",
    "root_hash": "${EDGE_ROOT_HASH}"
  },
  "services": []
}
EDGECFG
        echo "$EDGE_ROOT_HASH" > "${EDGE_DIR}/root_hash.txt"

        # Emergency-auth fixture (1.5.8) — the same tree with a password
        # configured. Built as its own cpio so the edge gate above keeps
        # asserting the NO-password refusal path unchanged.
        #
        # Reuses the edge tree because an edge refusal is the cheapest way to
        # reach drop_to_emergency, and 1.5.7 forces require_auth there when a
        # hash is present. The password is sha256("hunter2") — the legacy
        # unsalted digest format the gate accepts today.
        AUTH_STAGE="${SCRIPT_DIR}/initramfs-auth"
        rm -rf "$AUTH_STAGE"
        mkdir -p "$AUTH_STAGE"
        tar -cf - -C "$EDGE_STAGE" --exclude=./dev . | tar -xf - -C "$AUTH_STAGE"
        mkdir -p "${AUTH_STAGE}/dev"
        sudo mknod "${AUTH_STAGE}/dev/console" c 5 1 2>/dev/null || true
        sudo mknod "${AUTH_STAGE}/dev/null"    c 1 3 2>/dev/null || true
        sudo mknod "${AUTH_STAGE}/dev/ttyS0"   c 4 64 2>/dev/null || true
        sudo mknod "${AUTH_STAGE}/dev/kmsg"    c 1 11 2>/dev/null || true
        sudo chmod 666 "${AUTH_STAGE}/dev/console" "${AUTH_STAGE}/dev/null" \
            "${AUTH_STAGE}/dev/ttyS0" "${AUTH_STAGE}/dev/kmsg" 2>/dev/null || true

        # ⚠ THE EMERGENCY SHELL IN THE AUTH IMAGES IS A PROBE, NOT BUSYBOX. 1.7.3.
        #
        # kybernet execs /usr/bin/agnoshi after a correct password. In the main tree
        # that is a symlink to busybox, and busybox dispatches on argv[0], so it
        # printed `agnoshi: applet not found` and exited: from 1.5.8 to 1.7.2 the
        # auth passes proved the password was accepted and never ran a shell. So
        # the properties 1.4.2 and 1.5.8 fixed in that shell (its descriptors, its
        # signal mask, its environment) had no gate. qemu/svc-fixture.cyr, started
        # as agnoshi, reports all of them and exits. The same binary is the shell in
        # the aarch64 auth images. A failure here is fatal for the same reason as
        # the credential below: a missing probe would skip the assertions.
        # $SVC_BIN was built with the main tree's fixtures above.
        rm -f "${AUTH_STAGE}/usr/bin/agnoshi"
        cp "$SVC_BIN" "${AUTH_STAGE}/usr/bin/agnoshi"
        chmod 755 "${AUTH_STAGE}/usr/bin/agnoshi"

        AUTH_HASH=$(printf 'hunter2' | sha256sum | awk '{print $1}')
        python3 - "$AUTH_STAGE" "$AUTH_HASH" << 'AUTHPY'
import sys, json, pathlib
p = pathlib.Path(sys.argv[1]) / 'etc/kybernet/config.json'
c = json.loads(p.read_text())
c['emergency_require_auth'] = True
c['emergency_password_hash'] = sys.argv[2]
p.write_text(json.dumps(c, indent=2))
AUTHPY
        # GNU cpio only — see the note at the final image below.
        ( cd "$AUTH_STAGE"
          find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs-auth.cpio.gz" )
        echo "  staged emergency-auth fixture (legacy SHA-256)"

        # Emergency-auth fixture, KDF format (1.5.9). A THIRD cpio, not a
        # replacement: the legacy fixture above must keep booting green for as
        # long as 1.5.9 promises the deprecated format still works, and a
        # migration claim that is not gated is a claim nobody checked.
        #
        # The credential is generated by scripts/mkcred.sh — the tool this
        # release ships for operators — so the gate proves the generator and
        # the verifier agree under a real PID 1, not merely that two constants
        # in src/test.cyr match each other.
        KDF_STAGE="${SCRIPT_DIR}/initramfs-auth-kdf"
        rm -rf "$KDF_STAGE"
        mkdir -p "$KDF_STAGE"
        tar -cf - -C "$AUTH_STAGE" --exclude=./dev . | tar -xf - -C "$KDF_STAGE"
        mkdir -p "${KDF_STAGE}/dev"
        sudo mknod "${KDF_STAGE}/dev/console" c 5 1 2>/dev/null || true
        sudo mknod "${KDF_STAGE}/dev/null"    c 1 3 2>/dev/null || true
        sudo mknod "${KDF_STAGE}/dev/ttyS0"   c 4 64 2>/dev/null || true
        sudo mknod "${KDF_STAGE}/dev/kmsg"    c 1 11 2>/dev/null || true
        sudo chmod 666 "${KDF_STAGE}/dev/console" "${KDF_STAGE}/dev/null" \
            "${KDF_STAGE}/dev/ttyS0" "${KDF_STAGE}/dev/kmsg" 2>/dev/null || true

        # ⚠ GENERATED WITH KYBERNET'S OWN ARGON2ID, not with openssl.
        #
        # This used to call scripts/mkcred.sh, which drives
        # `openssl kdf ... ARGON2ID`. That is the right tool for an OPERATOR
        # and the wrong dependency for a gate: ARGON2ID landed in OpenSSL 3.2
        # and Ubuntu 24.04 runners ship 3.0.x, so the fixture was dropped, the
        # argon2id pass skipped, and HARNESS_STRICT=1 failed the build — the
        # gate demanding a property the environment could not supply.
        #
        # qemu/mkcred-fixture.cyr uses sigil's Argon2id, the same
        # implementation emergency_auth.cyr verifies with, so any machine that
        # can build kybernet can mint the fixture. Verified byte-identical to
        # OpenSSL 3.6 at these parameters. The independent cross-check stays
        # in src/test.cyr, which carries OpenSSL-generated vectors — see that
        # file's header for why generating and verifying with one
        # implementation is not a check.
        #
        # A failure here is FATAL, not a warning. Silently dropping the
        # fixture is what let this pass go unrun; if the generator cannot
        # build or run, the staging is broken and should say so.
        MKCRED_BIN="${PROJECT_DIR}/build/mkcred-fixture"
        # stdout to /dev/null, stderr KEPT. This arm is a hard `exit 1` that
        # aborts the whole initramfs build; swallowing the compiler diagnostic
        # made its entire output one line that says only that it failed.
        if ! (cd "$PROJECT_DIR" && cyrius build qemu/mkcred-fixture.cyr "$MKCRED_BIN" >/dev/null); then
            echo "  ERROR: could not build qemu/mkcred-fixture.cyr (compiler output above)"
            exit 1
        fi
        if ! KDF_REC=$("$MKCRED_BIN"); then
            echo "  ERROR: mkcred-fixture failed to mint a credential"
            exit 1
        fi
        case "$KDF_REC" in
            'v1$'*) ;;
            *) echo "  ERROR: mkcred-fixture emitted something that is not a v1 record: $KDF_REC"; exit 1 ;;
        esac
        # Cheap belt-and-braces: the shell validator agrees the record is one
        # kybernet will accept, before it is baked into an image.
        bash "${SCRIPT_DIR}/../scripts/mkcred.sh" --check "$KDF_REC" >/dev/null || {
            echo "  ERROR: mkcred-fixture emitted a record mkcred.sh --check rejects"; exit 1; }
        if [ -n "$KDF_REC" ]; then
            # ⚠ THE REAL RECORD GOES IN THE FILE; A DELIBERATELY WRONG ONE GOES
            # IN config.json. 1.6.18.
            #
            # /etc/kybernet/emergency.cred at 0600 is the credential; the
            # config key is a deprecated fallback and the FILE must win. Staging
            # a record in both, with only the file's being correct, makes the
            # precedence rule falsifiable in one boot: if precedence were
            # inverted — or if the file were silently ignored for any reason —
            # the wrong record would be used and the correct password would fail
            # to authenticate. A fixture that put the right record in both
            # places would pass either way and prove nothing.
            #
            # The decoy is a structurally VALID v1 record (so it is not rejected
            # as malformed and quietly dropped, which would also make the file
            # win, for the wrong reason) with a tag that cannot match.
            python3 - "$KDF_STAGE" "$KDF_REC" << 'KDFPY'
import sys, json, pathlib
stage = pathlib.Path(sys.argv[1])
rec = sys.argv[2]
p = stage / 'etc/kybernet/config.json'
c = json.loads(p.read_text())
c['emergency_require_auth'] = True
# Same parameters and salt, an all-zero tag: valid shape, cannot ever match.
parts = rec.split('$')
parts[5] = '0' * len(parts[5])
c['emergency_password_hash'] = '$'.join(parts)
p.write_text(json.dumps(c, indent=2))
cred = stage / 'etc/kybernet/emergency.cred'
cred.write_text(rec + "\n")
cred.chmod(0o600)
KDFPY
            ( cd "$KDF_STAGE"
              find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs-auth-kdf.cpio.gz" )
            echo "  staged emergency-auth fixture (argon2id v1 in emergency.cred 0600; decoy in config.json)"

            # ⚠ A FOURTH IMAGE: A REFUSED emergency.cred MUST NOT FALL BACK. 1.7.1.
            #
            # The same REAL record goes in BOTH places, and emergency.cred is
            # 0644, so the loader refuses it. From 1.6.18 to 1.7.0 load_config
            # then fell back to the config key, and "hunter2" authenticated
            # against config.json's copy. The right record in the key is what
            # makes that visible: with the decoy there, a fallback would fail to
            # authenticate too, and the pass could not tell the bug from the fix.
            REFUSED_STAGE="${SCRIPT_DIR}/initramfs-auth-refused"
            rm -rf "$REFUSED_STAGE"
            mkdir -p "$REFUSED_STAGE"
            tar -cf - -C "$KDF_STAGE" --exclude=./dev . | tar -xf - -C "$REFUSED_STAGE"
            mkdir -p "${REFUSED_STAGE}/dev"
            sudo mknod "${REFUSED_STAGE}/dev/console" c 5 1 2>/dev/null || true
            sudo mknod "${REFUSED_STAGE}/dev/null"    c 1 3 2>/dev/null || true
            sudo mknod "${REFUSED_STAGE}/dev/ttyS0"   c 4 64 2>/dev/null || true
            sudo mknod "${REFUSED_STAGE}/dev/kmsg"    c 1 11 2>/dev/null || true
            sudo chmod 666 "${REFUSED_STAGE}/dev/console" "${REFUSED_STAGE}/dev/null" \
                "${REFUSED_STAGE}/dev/ttyS0" "${REFUSED_STAGE}/dev/kmsg" 2>/dev/null || true
            python3 - "$REFUSED_STAGE" "$KDF_REC" << 'REFPY'
import sys, json, pathlib
stage = pathlib.Path(sys.argv[1])
rec = sys.argv[2]
p = stage / 'etc/kybernet/config.json'
c = json.loads(p.read_text())
c['emergency_require_auth'] = True
c['emergency_password_hash'] = rec
p.write_text(json.dumps(c, indent=2))
cred = stage / 'etc/kybernet/emergency.cred'
cred.write_text(rec + "\n")
cred.chmod(0o644)
REFPY
            ( cd "$REFUSED_STAGE"
              find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs-auth-refused.cpio.gz" )
            echo "  staged refused-credential fixture (the same record in a 0644 emergency.cred and config.json)"
        else
            rm -f "${SCRIPT_DIR}/initramfs-auth-kdf.cpio.gz" "${SCRIPT_DIR}/initramfs-auth-refused.cpio.gz"
        fi

        ( cd "$EDGE_STAGE"
          find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs-edge.cpio.gz" )
        echo "  staged edge fixture (root_hash=${EDGE_ROOT_HASH:0:16}...)"
    else
        echo "  WARNING: veritysetup format produced no root hash — edge pass will SKIP"
        if [ -s "$_VS_ERR" ]; then
            echo "           veritysetup said:"
            sed 's/^/             /' "$_VS_ERR" | head -5
        else
            echo "           (veritysetup printed nothing to stderr)"
        fi
        _drop_stale_fixtures "veritysetup format produced no root hash"
    fi
else
    echo "  veritysetup not found — edge pass will SKIP (not a failure)"
    _drop_stale_fixtures "veritysetup not found"
fi

# ============================================================
# The TPM board (1.11.0): swtpm, a sealed LUKS2 token, and dm-verity open.
#
# What the edge image above cannot prove: `veritysetup open` and a LUKS unlock need a
# device-mapper stack, and dm is a module in every kernel these harnesses boot. This
# board loads dm-crypt and dm-verity BEFORE PID 1: qemu/preinit-fixture.cyr is its
# rdinit, and it finit_module()s the list in /kyb-board/modules, then execs kybernet.
# The modules come from the kernel being booted, matched by the release string in its
# own header, so a host whose installed modules are for another kernel builds nothing.
#
# The token is enrolled by boot-test.sh, not here: it is sealed to the firmware's PCR
# 7, which only a boot can read, and to the PCR 15 kybernet's measurement of this
# root will produce. So this builds the image and the disks, and boot-test.sh adds a
# small cpio with each boot's config after it (a later archive overrides an earlier
# one's files).
#
# Every input is a host tool CI installs (swtpm, swtpm-tools, tpm2-tools,
# systemd-cryptsetup, cryptsetup-bin, e2fsprogs) or a file of the booted kernel's.
# A missing one is a SKIP with its reason in tpm-board/why, never a half-built board
# (standing rules 33, 39).
TPM_BOARD="${SCRIPT_DIR}/tpm-board"
TPM_STAGE="${SCRIPT_DIR}/initramfs-tpm"
rm -rf "$TPM_BOARD" "$TPM_STAGE" "${SCRIPT_DIR}/initramfs-tpm.cpio.gz"
mkdir -p "$TPM_BOARD"

# The release of a bzImage, from its own header: setup_header.kernel_version, a 16-bit
# offset at 0x20E, relative to 0x200. "" when the file is not one.
_bzimage_release() {
    local off
    off=$(od -An -tu2 -j $((0x20E)) -N2 "$1" 2>/dev/null | tr -d ' ')
    [ -n "$off" ] || return 0
    dd if="$1" bs=1 skip=$((off + 0x200)) count=96 status=none 2>/dev/null | tr '\0' '\n' | head -1 | awk '{print $1}'
}

# A binary or library at its own path, with its shared-library closure and loader at
# theirs (the multiarch paths matter, see the edge block above).
_tpm_stage_closure() {
    local f lib
    for f in "$@"; do
        mkdir -p "${TPM_STAGE}$(dirname "$f")"
        cp -L "$f" "${TPM_STAGE}${f}" || return 1
        for lib in $(ldd "$f" 2>/dev/null | awk '/=> \//{print $3} /^[[:space:]]*\//{print $1}'); do
            [ -f "${TPM_STAGE}${lib}" ] && continue
            mkdir -p "${TPM_STAGE}$(dirname "$lib")"
            cp -L "$lib" "${TPM_STAGE}${lib}" || return 1
        done
    done
    return 0
}

# A module and, first, every module modules.dep says it needs. Built-in modules are in
# modules.builtin and need nothing.
_tpm_add_module() {
    local name="$1" line rel dep
    line=$(grep -E "(^|/)${name}\.ko(\.[a-z]+)?:" "${KMOD_DIR}/modules.dep" | head -1)
    if [ -z "$line" ]; then
        grep -qE "(^|/)${name}\.ko" "${KMOD_DIR}/modules.builtin" 2>/dev/null && return 0
        echo "the kernel has no ${name} module" > "${TPM_BOARD}/why"
        return 1
    fi
    rel="${line%%:*}"
    for dep in ${line#*:}; do
        _tpm_add_module "$(basename "$dep" | sed 's/\.ko.*//')" || return 1
    done
    grep -qx "/kyb-board/m/$(basename "$rel")" "${TPM_STAGE}/kyb-board/modules" 2>/dev/null && return 0
    cp "${KMOD_DIR}/${rel}" "${TPM_STAGE}/kyb-board/m/" || return 1
    echo "/kyb-board/m/$(basename "$rel")" >> "${TPM_STAGE}/kyb-board/modules"
    return 0
}

# One ext4 root for dm-verity: two files in two blocks, so a corruption in one leaves
# the other readable, and the gate can see that dm-verity checks per block.
_tpm_make_root() {
    local tree="$1" img="$2" hello="$3"
    rm -rf "$tree"; mkdir -p "$tree"
    echo "$hello" > "${tree}/hello.txt"
    echo "KYB-SECOND-BLOCK" > "${tree}/other.txt"
    mkfs.ext4 -q -F -b 4096 -O ^has_journal -E root_owner=0:0 -d "$tree" "$img" 4M
}

_tpm_board_build() {
    local t
    for t in swtpm swtpm_setup tpm2_pcrextend tpm2_pcrread cryptsetup veritysetup \
             systemd-cryptenroll mkfs.ext4 debugfs sha256sum od; do
        command -v "$t" >/dev/null 2>&1 || { echo "${t} is not installed" > "${TPM_BOARD}/why"; return 1; }
    done
    TPM_PLUGIN=""
    for t in /usr/lib/x86_64-linux-gnu/cryptsetup /usr/lib/cryptsetup /usr/lib64/cryptsetup; do
        [ -f "${t}/libcryptsetup-token-systemd-tpm2.so" ] && { TPM_PLUGIN="${t}/libcryptsetup-token-systemd-tpm2.so"; break; }
    done
    [ -n "$TPM_PLUGIN" ] || { echo "no cryptsetup systemd-tpm2 token plugin" > "${TPM_BOARD}/why"; return 1; }
    TSS_DIR=""
    for t in /usr/lib/x86_64-linux-gnu /usr/lib /usr/lib64; do
        [ -f "${t}/libtss2-esys.so.0" ] && [ -f "${t}/libtss2-tcti-device.so.0" ] && { TSS_DIR="$t"; break; }
    done
    [ -n "$TSS_DIR" ] || { echo "no tpm2-tss libraries (libtss2-esys, libtss2-tcti-device)" > "${TPM_BOARD}/why"; return 1; }
    local krel
    krel=$(_bzimage_release "${KYB_KERNEL:-}")
    [ -n "$krel" ] || { echo "cannot read the kernel release from ${KYB_KERNEL:-no kernel given}" > "${TPM_BOARD}/why"; return 1; }
    KMOD_DIR=""
    for t in "/lib/modules/${krel}" "/usr/lib/modules/${krel}"; do
        [ -f "${t}/modules.dep" ] && { KMOD_DIR="$t"; break; }
    done
    [ -n "$KMOD_DIR" ] || { echo "no modules installed for kernel ${krel}" > "${TPM_BOARD}/why"; return 1; }

    # The main image, plus what the board needs.
    tar -cf - -C "${INITRAMFS_DIR}" --exclude=./dev . | tar -xf - -C "$TPM_STAGE" 2>/dev/null \
        || { mkdir -p "$TPM_STAGE"; tar -cf - -C "${INITRAMFS_DIR}" --exclude=./dev . | tar -xf - -C "$TPM_STAGE"; }
    mkdir -p "${TPM_STAGE}/dev" "${TPM_STAGE}/kyb-board/m" "${TPM_STAGE}/usr/bin"
    : > "${TPM_STAGE}/kyb-board/modules"
    _tpm_stage_closure "$(command -v veritysetup)" "$(command -v cryptsetup)" || { echo "cannot stage veritysetup/cryptsetup" > "${TPM_BOARD}/why"; return 1; }
    # sigil reads PCRs through this exact path.
    cp -L "$(command -v tpm2_pcrread)" "${TPM_STAGE}/usr/bin/tpm2_pcrread"
    cp -L "$(command -v tpm2_pcrextend)" "${TPM_STAGE}/usr/bin/tpm2_pcrextend"
    _tpm_stage_closure "$(command -v tpm2_pcrread)" "$TPM_PLUGIN" || { echo "cannot stage tpm2-tools or the token plugin" > "${TPM_BOARD}/why"; return 1; }
    # dlopen()ed, so no ldd closure finds them.
    for t in libtss2-esys.so.0 libtss2-rc.so.0 libtss2-mu.so.0 libtss2-tctildr.so.0 libtss2-tcti-device.so.0; do
        [ -f "${TSS_DIR}/${t}" ] || { echo "no ${TSS_DIR}/${t}" > "${TPM_BOARD}/why"; return 1; }
        _tpm_stage_closure "${TSS_DIR}/${t}" || return 1
    done
    # tpm_tis is built in on Arch's and Ubuntu's generic kernels, where this adds nothing;
    # a kernel that ships it as a module would otherwise boot a board with no TPM.
    _tpm_add_module tpm_tis || return 1
    _tpm_add_module dm-crypt || return 1
    _tpm_add_module dm-verity || return 1
    # By name, for the volume with a cipher kybernet refuses: dm-crypt asks the crypto API
    # for essiv(cbc(aes),sha256), which would need a modprobe, and modules.dep does not say.
    _tpm_add_module cbc || return 1
    _tpm_add_module essiv || return 1
    local pre="${PROJECT_DIR}/build/preinit-fixture"
    (cd "$PROJECT_DIR" && cyrius build qemu/preinit-fixture.cyr "$pre" >/dev/null) \
        || { echo "qemu/preinit-fixture.cyr does not build" > "${TPM_BOARD}/why"; return 1; }
    cp "$pre" "${TPM_STAGE}/kyb-preinit"; chmod +x "${TPM_STAGE}/kyb-preinit"
    # The emergency shell is the probe the auth images have.
    rm -f "${TPM_STAGE}/usr/bin/agnoshi"
    cp "$SVC_BIN" "${TPM_STAGE}/usr/bin/agnoshi"
    chmod 755 "${TPM_STAGE}/usr/bin/agnoshi"

    # Two roots with valid hash trees: the board's own, and an attacker's.
    _tpm_make_root "${TPM_BOARD}/tree" "${TPM_BOARD}/data.img" "KYB-VERIFIED-ROOT" || return 1
    _tpm_make_root "${TPM_BOARD}/tree2" "${TPM_BOARD}/data2.img" "KYB-SWAPPED-ROOT" || return 1
    local i
    for i in "" 2; do
        truncate -s 1M "${TPM_BOARD}/hash${i}.img"
        veritysetup format "${TPM_BOARD}/data${i}.img" "${TPM_BOARD}/hash${i}.img" 2>/dev/null \
            | awk '/Root hash/{print $3}' > "${TPM_BOARD}/root_hash${i}.txt"
        [ "$(wc -c < "${TPM_BOARD}/root_hash${i}.txt")" -eq 65 ] || { echo "veritysetup format failed" > "${TPM_BOARD}/why"; return 1; }
    done
    # The board's root with hello.txt's block overwritten: verify fails, and once open,
    # that file reads as EIO while other.txt still reads.
    local blk
    blk=$(debugfs -R "blocks /hello.txt" "${TPM_BOARD}/data.img" 2>/dev/null | awk '{print $1}')
    [ -n "$blk" ] || { echo "debugfs found no block for hello.txt" > "${TPM_BOARD}/why"; return 1; }
    cp "${TPM_BOARD}/data.img" "${TPM_BOARD}/data-corrupt.img"
    printf 'KYB-CORRUPTED-BLOCK' | dd of="${TPM_BOARD}/data-corrupt.img" bs=1 seek=$((blk * 4096)) conv=notrunc status=none
    rm -rf "${TPM_BOARD}/tree" "${TPM_BOARD}/tree2"

    echo "$krel" > "${TPM_BOARD}/kernel.txt"
    ( cd "$TPM_STAGE" && find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs-tpm.cpio.gz" )
    echo "  staged TPM board for kernel ${krel}: $(wc -l < "${TPM_STAGE}/kyb-board/modules") modules, root ${blk:+hello.txt in block ${blk}}"
    return 0
}

if ! _tpm_board_build; then
    rm -f "${SCRIPT_DIR}/initramfs-tpm.cpio.gz"
    echo "  TPM board NOT built: $(cat "${TPM_BOARD}/why" 2>/dev/null || echo 'reason unstated') - that pass will SKIP"
fi

# A second image identical to the first except `"log_to_console": false`, for
# the quiet pass in boot-test.sh (1.6.4). Built from the staged tree so the two
# differ in exactly one config key and nothing else — if they diverged in any
# other way, the pass would be comparing two unrelated boots.
QUIET_STAGE="${SCRIPT_DIR}/initramfs-quiet"
rm -rf "$QUIET_STAGE"
cp -a "${INITRAMFS_DIR}" "$QUIET_STAGE" 2>/dev/null || {
    mkdir -p "$QUIET_STAGE"
    ( cd "${INITRAMFS_DIR}" && tar cf - --exclude=./dev . ) | ( cd "$QUIET_STAGE" && tar xf - )
}
python3 - "$QUIET_STAGE" << 'QUIETPY'
import sys, json, pathlib
p = pathlib.Path(sys.argv[1]) / 'etc/kybernet/config.json'
d = json.loads(p.read_text())
d['log_to_console'] = False
p.write_text(json.dumps(d, indent=2))
QUIETPY
( cd "$QUIET_STAGE" && find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs-quiet.cpio.gz" )
echo "  staged quiet fixture (log_to_console=false)"

# The start-timeout pass (1.10.0). Its own image and a config of its own, because the
# timeout is one value for the whole board and its floor is a second: in pass 1's config
# it would cut every slow fixture short and put its own wait on pass 1's boot budget.
SLOW_STAGE="${SCRIPT_DIR}/initramfs-slow"
rm -rf "$SLOW_STAGE"
cp -a "${INITRAMFS_DIR}" "$SLOW_STAGE" 2>/dev/null || {
    mkdir -p "$SLOW_STAGE"
    ( cd "${INITRAMFS_DIR}" && tar cf - --exclude=./dev . ) | ( cd "$SLOW_STAGE" && tar xf - )
}
cat > "${SLOW_STAGE}/etc/kybernet/config.json" << 'SLOWEOF'
{
  "boot_mode": "recovery",
  "start_timeout_ms": 2000,
  "services": [
    { "name": "kyb-start-fast", "binary": "/usr/bin/kyb-svc-fixture", "args": ["true"],
      "type": "oneshot", "restart": "never" },
    { "name": "kyb-start-slow", "binary": "/usr/bin/kyb-svc-fixture", "args": ["sleep", "600"],
      "type": "oneshot", "restart": "never" },
    { "name": "kyb-start-after", "binary": "/usr/bin/kyb-svc-fixture", "args": ["true"],
      "type": "oneshot", "restart": "never", "depends_on": ["kyb-start-slow"] }
  ]
}
SLOWEOF
( cd "$SLOW_STAGE" && find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs-slow.cpio.gz" )
echo "  staged start-timeout fixture (start_timeout_ms=2000)"

# The reap pass (1.13.0): the same tree with a config of its own, which the aarch64 gate
# shares.
REAP_STAGE="${SCRIPT_DIR}/initramfs-reap"
rm -rf "$REAP_STAGE"
cp -a "$SLOW_STAGE" "$REAP_STAGE" 2>/dev/null || {
    mkdir -p "$REAP_STAGE"
    ( cd "$SLOW_STAGE" && tar cf - --exclude=./dev . ) | ( cd "$REAP_STAGE" && tar xf - )
}
cp "${SCRIPT_DIR}/reap-board.json" "${REAP_STAGE}/etc/kybernet/config.json"
( cd "$REAP_STAGE" && find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs-reap.cpio.gz" )

# The minimal board (1.13.0). ⚠ NO `services` KEY: the services are argonaut's own
# BOOT_MINIMAL set, at the paths argonaut runs them from. The main image boots
# `recovery`, which has none. agnos-init is the real one, already staged, and svc-fixture
# stands in for daimon and for the console agnoshi (its header, THE MINIMAL BOARD).
MIN_STAGE="${SCRIPT_DIR}/initramfs-minimal"
rm -rf "$MIN_STAGE"
cp -a "${INITRAMFS_DIR}" "$MIN_STAGE" 2>/dev/null || {
    mkdir -p "$MIN_STAGE"
    ( cd "${INITRAMFS_DIR}" && tar cf - --exclude=./dev . ) | ( cd "$MIN_STAGE" && tar xf - )
}
for _role in agent_runtime agnoshi; do
    cp "$SVC_BIN" "${MIN_STAGE}/usr/lib/agnos/${_role}"
    chmod 755 "${MIN_STAGE}/usr/lib/agnos/${_role}"
done
cat > "${MIN_STAGE}/etc/kybernet/config.json" << 'MINEOF'
{
  "boot_mode": "minimal"
}
MINEOF
( cd "$MIN_STAGE" && find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs-minimal.cpio.gz" )
echo "  staged minimal-board fixture (argonaut's own BOOT_MINIMAL services)"

# The same board with no daimon, whose stage is required, so the boot falls back to the
# emergency shell while a console session is running (1.13.0). Two of them: one asks for
# a password, one does not, and kybernet stops the session on a path of its own in each.
#
# ⚠ THE STAGE IS JUDGED ONLY WHEN THE CONSOLE HAS FOUR READERS. Left alone it fails
# some 30 ms after agnoshi's fork, before agnoshi has opened the console, and the gate
# would then see a process stopped and never a read taken away. So kyb-watch waits until
# all four are blocked in a read: agnoshi, a child agnoshi left in a session of its own,
# and the same from two services of group 1000 that have finished. kyb-once is a oneshot.
# kyb-short is `simple`, and until the reactor sweeps, argonaut's record of it still says
# that it runs: it must not be stopped, nor run a second time.
#
# ⚠ KILLED IS NOT GONE. A process killed in its read still takes a line that arrives
# before it has run again, so kybernet prompts only when every one of them has died. They
# are nearly always gone in time by themselves, so the board holds one back: kyb-watch
# leaves a process behind that traces kyb-once's reader and stops it on its way out, still
# in its cgroup, for half a second. The recovery shell reports whether it was gone.
#
# agnoshi, kyb-con-c, kyb-con-b and kyb-con-a each need the one before, and all have to
# come back. ⚠ THEIR NAMES RUN THE OTHER WAY ON PURPOSE, so an order by name fails like
# an order by hash. Each is in the group in its own way: kyb-con-c as root with that gid,
# kyb-con-b by a supplementary group, kyb-con-a as agnoshi is. kyb-con-c exits when
# kyb-con-b does, which must not make it one that had finished. kyb-rootlive is root
# outside the group and is nobody's session. All of them, and the emergency shell, are
# svc-fixture (its header).
_stage_session() {
    local stage="${SCRIPT_DIR}/$1"
    rm -rf "$stage"
    cp -a "${MIN_STAGE}" "$stage" 2>/dev/null || {
        mkdir -p "$stage"
        ( cd "${MIN_STAGE}" && tar cf - --exclude=./dev . ) | ( cd "$stage" && tar xf - )
    }
    rm -f "${stage}/usr/lib/agnos/agent_runtime" "${stage}/usr/bin/agnoshi"
    cp "$SVC_BIN" "${stage}/usr/bin/agnoshi"
    chmod 755 "${stage}/usr/bin/agnoshi"
    : > "${stage}/etc/kyb-console-readers"
    cat > "${stage}/etc/kybernet/config.json" << SESSEOF
{
  "boot_mode": "minimal",
$2
  "services": [
    {
      "name": "kyb-once",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["conread"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["agnos-init"],
      "security": { "uid": 1000, "gid": 1000 }
    },
    {
      "name": "kyb-short",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["conread"],
      "type": "simple",
      "restart": "never",
      "depends_on": ["agnos-init"],
      "security": { "uid": 1000, "gid": 1000 }
    },
    {
      "name": "kyb-con-c",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["until", "kyb-con-b"],
      "type": "simple",
      "restart": "never",
      "depends_on": ["agnoshi"],
      "security": { "gid": 1000 }
    },
    {
      "name": "kyb-con-b",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["sleep", "600"],
      "type": "simple",
      "restart": "never",
      "depends_on": ["kyb-con-c"],
      "security": { "uid": 1001, "gid": 1001, "groups": [1000] }
    },
    {
      "name": "kyb-con-a",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["sleep", "600"],
      "type": "simple",
      "restart": "never",
      "depends_on": ["kyb-con-b"],
      "security": { "uid": 1000, "gid": 1000 }
    },
    {
      "name": "kyb-rootlive",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["sleep", "600"],
      "type": "simple",
      "restart": "never"
    },
    {
      "name": "kyb-watch",
      "binary": "/usr/bin/kyb-svc-fixture",
      "args": ["conwait", "4", "kyb-once", "agnoshi", "kyb-short"],
      "type": "oneshot",
      "restart": "never",
      "depends_on": ["kyb-con-a", "kyb-once", "kyb-short", "kyb-rootlive"]
    }
  ]
}
SESSEOF
    ( cd "$stage" && find . | cpio -o -H newc 2>/dev/null | gzip > "${stage}.cpio.gz" )
}
_stage_session initramfs-session "  \"emergency_require_auth\": true,
  \"emergency_password_hash\": \"$(printf 'hunter2' | sha256sum | awk '{print $1}')\","
_stage_session initramfs-session-open '  "emergency_require_auth": false,'
echo "  staged failed-daimon fixtures (an emergency shell beside a console session, with a password and without)"

cd "${INITRAMFS_DIR}"
# GNU cpio only. This used to prefer bsdcpio (libarchive) where present and
# fall back to `cpio` — which meant the dev box (libarchive installed) and CI
# (only `cpio`, from the apt list) built their images with DIFFERENT archivers.
# Both emit `newc` and both boot, but the bytes differ, so a local image and a
# CI image were never comparable and a bug in one archiver's output could not
# be reproduced across the two. `cpio` is present on both; pick it and stop
# having two shapes.
find . | cpio -o -H newc 2>/dev/null | gzip > "${SCRIPT_DIR}/initramfs.cpio.gz"

INIT_SIZE=$(wc -c < "${INITRAMFS_DIR}/sbin/init")
TOTAL_SIZE=$(du -h "${SCRIPT_DIR}/initramfs.cpio.gz" | cut -f1)
echo "Done: ${SCRIPT_DIR}/initramfs.cpio.gz (${TOTAL_SIZE}, init=${INIT_SIZE}B)"
