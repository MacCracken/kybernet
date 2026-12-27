# Kybernet

**PID 1 helmsman for AGNOS** — the init process that steers the Argo. Written in Cyrius.

## Architecture

```
┌──────────────────────────────────────────────────────┐
│                  kybernet (PID 1)                    │
│                                                      │
│  log.cyr        — klog / klog2 / kmsg / kmsg2 / slog │
│  cmdline.cyr    — /proc/cmdline token scanning       │
│  console.cyr    — stdio redirect + interactive open  │
│  termios.cyr    — console echo suppression           │
│  signals.cyr    — signalfd (SIGCHLD, SIGTERM, …)     │
│  reaper.cyr     — waitpid zombie reaping             │
│  mount.cyr      — /proc, /sys, /dev, /run, cgroup2   │
│  cgroup.cyr     — cgroup v2 controllers + limits     │
│  privdrop.cyr   — capability + privilege dropping    │
│  eventloop.cyr  — epoll + timerfd dispatch           │
│  notify.cyr     — sd_notify socket (READY, etc.)     │
│  seccomp.cyr    — seccomp BPF filter builder         │
│  sandbox.cyr    — Landlock filesystem sandbox        │
│  service_sandbox — per-service pre-exec confinement  │
│  svc_config.cyr — JSON → ServiceDefinition           │
│  boot_stages.cyr— per-stage OK / SKIP / FAIL         │
│  restart_queue  — deferred restarts with backoff     │
│  edge_boot.cyr  — TPM, PCR, dm-verity verification   │
│                                                      │
│  main.cyr — boot sequence + event loop + shutdown    │
│                                                      │
│  argonaut  — service lifecycle, boot stages,         │
│              health checks, audit logging            │
│  agnostik  — shared AGNOS types                      │
│  libro     — cryptographic audit chain               │
│  sigil     — TPM / crypto trust surface (thin)       │
└──────────────────────────────────────────────────────┘
```


## Build

Requires Cyrius 6.7.24 (`cyriusly install 6.7.24 && cyriusly use 6.7.24`).

```sh
cyrius deps                                # Resolve deps from cyrius.cyml into lib/
CYRIUS_DCE=1 cyrius build src/main.cyr build/kybernet   # Build (DCE recommended)
CYRIUS_DCE=1 cyrius build src/agnos_init.cyr build/agnos-init   # agnos-init (see below)
cyrius test src/test.cyr                   # Run 1248 tests
cyrius bench src/bench.cyr                 # Run benchmarks
```

The package ships two programs. `kybernet` is PID 1. `agnos-init` (1.7.6) is a
separate oneshot that kybernet runs as a service to make the directories AGNOS
services expect at boot: `/run` is a fresh tmpfs every boot, so `/run/agnos/agents`,
`/run/agnos/plugins` and `/run/user/1000` cannot ship in an image. Since 1.12.0 it
also owns those paths by the numeric ids the services run as, and gives `/dev/fb0` to
group video (44) and `/dev/input/event*` to group input (104), mode 0660: kybernet runs
no udev, so devtmpfs makes every node root-only. Since 1.13.0 `/dev/console` goes to
group 1000 the same way, so agnoshi, which runs as that user with `/dev/null` on its stdio,
can open a session there. It grants the nodes present when it runs, not devices that
appear later. It is installed at `/usr/lib/agnos/agnos-init` and
is never linked into PID 1.

## Modules

| Module | Lines | What |
|--------|-------|------|
| main | 2183 | Boot sequence, argonaut init, event loop, emergency shell, shutdown |
| svc_config | 1568 | JSON → ServiceDefinition; security, limits and edge blocks; config-read classification |
| edge_boot | 1280 | Verified-boot pre-flight: TPM PCR, dm-verity verify and open, the PCR 15 measure, LUKS2 unlock and cap, the volume's cipher |
| emergency_auth | 687 | Argon2id credential: record format, parameter bounds, legacy migration, file-vs-key source |
| cgroup | 757 | Cgroup v2 controllers, paths, limits, move, kill, wait, teardown |
| notify | 520 | sd_notify socket (READY, STOPPING, WATCHDOG, STATUS, RELOADING) |
| seccomp | 512 | Seccomp BPF filter builder + loader |
| privdrop | 437 | Capability dropping + no_new_privs + agnostik bridge |
| sandbox | 351 | Landlock filesystem sandboxing (builder pattern) |
| eventloop | 294 | epoll, timerfds, arch-gated `struct epoll_event` ABI |
| service_sandbox | 277 | Per-service pre-exec: cgroup join → no_new_privs → caps → Landlock → seccomp |
| log | 235 | klog / klog2 / kmsg / kmsg2 / slog |
| boot_stages | 218 | Per-stage work with OK / SKIP / FAIL status |
| mount | 202 | Data-driven essential mount table; the mount-table cache |
| termios | 111 | Console echo suppression (hand-rolled ioctl/termios) |
| console | 113 | stdio redirect; interactive `/dev/console` open |
| reaper | 186 | Non-blocking waitpid; whose exit it was, and the record of it |
| restart_queue | 101 | Deferred restarts, static storage |
| signals | 106 | Block 5 signals, create signalfd, read all that are pending, classify |
| console_io | 116 | The password prompt, bounded line read, integer formatting — testable helpers moved out of main |
| cmdline | 56 | `/proc/cmdline` token scanning |
| loopback | 46 | Raises the loopback interface at boot |

**10,356 lines of Cyrius** across `main.cyr` + 21 modules.

## Features

- **Full argonaut integration** — boot stages, wave-based service startup, health checks, watchdog, crash recovery, coordinated shutdown
- **cgroup v2 isolation and limits** — per-service slice with `memory.max`,
  `memory.high`, `cpu.weight`, `pids.max` and `cpu.max` from a per-service `limits` config
  block, written to the cgroup *before* the service is forked. The child joins
  its own cgroup in the pre-exec window, so even a oneshot is contained before
  it runs. Controllers are enabled in `cgroup.subtree_control` at boot —
  without that the limit files do not exist at all. Teardown at give-up and
  shutdown.
- **Per-service sandbox** — seccomp BPF filters, Landlock filesystem sandbox,
  capability dropping and no_new_privs, applied in the child between fork and
  exec via argonaut's pre-exec hook (added 1.9.0). Order is cgroup join →
  no_new_privs → capabilities → Landlock → seccomp, and it **fails closed**: a policy that cannot be applied
  aborts the child rather than launching the service unconfined. Policy is
  **opt-in per service**, written as config data — a `security` block naming a
  capabilities keep-list, Landlock rules and a seccomp profile. A service
  without one behaves exactly as before. The QEMU harness boots a confined
  service that reports its own `/proc/self/status` and asserts `CapEff=0`.
- **Non-root default services (1.12.0)** — a service's uid, gid, supplementary
  groups and cgroup delegation (`security.uid`, `gid`, `groups`, `delegate`) live on
  argonaut's definition, so argonaut's own defaults carry them too. daimon runs as
  agnos 900:900 with its cgroup delegated (it contains each agent in a cgroup below
  its own), llm-gateway as agnos-llm 901:901, aethersafha as agnos with groups video
  and input, and agnoshi as the interactive user 1000. Both harnesses check each
  property from inside a non-root service, against a control arm that lacks it.
- **A console session on a minimal board (1.13.0)** — kybernet raises the loopback
  interface, so daimon's ready check on 127.0.0.1 passes, and agnos-init's grant lets
  agnoshi prompt on `/dev/console` as uid 1000. If the boot falls back to the emergency
  shell, every running service in that user's group is stopped first, dependents before
  what they need, and started again in the opposite order when the recovery shell exits.
- **Verified boot (edge mode)** — TPM detection and PCR read, plus dm-verity
  **integrity verification** against an operator-pinned root hash via
  `veritysetup verify`, which walks the hash tree in pure userspace and so needs
  no device-mapper. With `root_mount` set (1.11.0) the verified root is then
  opened as a dm-verity target and mounted read-only, so a corrupted block reads
  as EIO for the life of the system. With `luks_enabled` the root hash is
  measured into PCR 15 before the LUKS2 token unlock and a fixed marker is
  extended after it, so the data volume's key, enrolled to PCR 7 + 15, is
  released only to this root and only once per boot (argonaut's architecture
  note 005). The opened volume is then looked at: kybernet reads its table from the
  kernel, and unless all of it is encrypted with `aes-xts-plain64` or
  `xchacha20,aes-adiantum-plain64` the volume is closed and the boot refused.
  PCR baselines are compared and reported, deliberately not enforced: the
  sealing is what enforces. `kybernet.edge=permissive` / `=off` are the cmdline
  escape hatches. An absent `edge` config block means detection-only.
- **Deferred restarts** — a crash-looping service is re-launched on argonaut's
  exponential backoff from a reactor tick, not synchronously from the SIGCHLD
  handler.
- **Authenticated emergency shell** — optional, opt-in via config. Reads from a
  real `/dev/console` with terminal echo suppressed, on a bounded wait; a
  rejection halts rather than rebooting into the condition that caused it. The
  credential is **Argon2id** in a self-describing record that carries its own
  cost parameters (1.5.9), kept in `/etc/kybernet/emergency.cred` at mode **0600**
  (1.6.18), with `"emergency_require_auth": true` in `config.json`:

  ```
  v1$2$19456$1$<salt-hex>$<tag-hex>
  ```

  A group- or world-readable `emergency.cred` is **refused**, and a refused file
  leaves **no** credential: it never falls back to `config.json` (1.7.1). The
  `emergency_password_hash` config key is still read when the file is absent, but
  `config.json` is world-readable, so a record there can be copied and attacked
  offline. Generate one with `./scripts/mkcred.sh` (needs OpenSSL 3.2+, whose
  Argon2id is byte-identical to sigil's); it prints the command that installs it.
  Parameters are validated at config-load time and out-of-range values are
  **rejected, never clamped** — clamping a verification parameter derives a
  different tag and would lock the board out permanently. The pre-1.5.9 unsalted
  64-hex SHA-256 digest still verifies, with a warning at boot; the two formats are
  provably disjoint, so a new record can never be downgraded onto the old path.
- **Audit logging** — a SHA-256 hash-linked chain via libro, maintained by
  argonaut. Note it is **in-memory only**: kybernet makes no direct `audit_*`
  call and never enables `audit_persist`, so the chain does not survive a
  reboot. Durable audit is an argonaut-side configuration this consumer does
  not turn on.
- **Result/Option everywhere** — proper error handling via tagged unions
- **Data-driven mount table** — not hardcoded per-mount calls
- **sd_notify compatible** — READY, STOPPING, WATCHDOG, STATUS, RELOADING messages via epoll
- **String builder** for path construction and logging
- **1248 tests** (1243 on aarch64 — the seccomp allowlist is arch-specific), 56 benchmarks

## Dependencies

Resolved via `cyrius.cyml` (locked in `cyrius.lock`):

| Dep | Version | What |
|-----|---------|------|
| sigil | 3.14.8 | TPM / crypto trust surface + Argon2id (thin sub-bundles only) |
| agnostik | 2.0.1 | Shared AGNOS types (security, agent, error) |
| libro | 2.15.0 | Cryptographic audit chain |
| argonaut | 1.21.0 | Service lifecycle, boot stages, health, audit, pre-exec + extra-env hooks |

`patra` and `sakshi` are **not** declared as git deps — cyrius 6.5.20+ ships
them in the stdlib snapshot, and a git pin would silently downgrade the
folded copy. They are listed in `[deps].stdlib` alongside 31 other stdlib
modules from `~/.cyrius/lib/`.

sigil is pulled as a **thin** set of capability sub-bundles rather than the
monolithic `dist/sigil.cyr`, whose x509/RSA bignum banks add static `.bss`
that dead-code elimination cannot strip. The same reasoning drove sigil
**3.12.10** (the release that fixed it, not the pin above): its Argon2 profile carried a 352 KB banked static that DCE also could
not strip, so linking it cost +377 KB for a function called at most once per
boot. With the working lane moved onto the caller's arena it costs +25 KB.

## Documentation

| Doc | What |
|-----|------|
| [CHANGELOG.md](CHANGELOG.md) | What each release actually did, and why |
| [docs/architecture/overview.md](docs/architecture/overview.md) | Two-layer model, boot phases, modules, event-loop tokens |
| [docs/development/roadmap.md](docs/development/roadmap.md) | The release plan: every open item has a target release |
| [docs/audit/](docs/audit/) | P(-1) audit reports (2026-05-11, 2026-08-24) |
| [docs/benchmarks-rust-v-cyrius.md](docs/benchmarks-rust-v-cyrius.md) | Historical v1.0.0 port comparison — not maintained |
| [CLAUDE.md](CLAUDE.md) | Build/release gates and the standing audit rules |

## Testing

```sh
cyrius test src/test.cyr            # 1248 assertions (1243 on aarch64)
bash scripts/bench-history.sh       # 56 benchmarks, load-tolerant regression gate
bash qemu/boot-test.sh              # PID-1 boot harness, x86_64 (needs KVM)
bash qemu/boot-test-aarch64.sh      # PID-1 boot harness, aarch64 (TCG, no KVM)
```

The QEMU harness is the gate that matters: it boots kybernet as real PID 1 and
asserts 304 properties across ten passes — the boot sequence, the reactor
(that it sleeps rather than spins, and that a SIGHUP spends no arena), services that exit
at the moments where PID 1 could lose an exit, dm-verity
verification against a real image pair on virtio disks, the emergency-auth prompt
with a password fed over the serial line, the start timeout killing a oneshot
that overruns it, a minimal board whose console shell must read a typed line as uid 1000,
the same board without daimon, where that shell must not read what is typed at the emergency
prompt or the recovery shell, and a TPM board. That last one boots on swtpm, a real TPM 2.0. It
attests PCR 7, opens and mounts its verified root read-only, and unlocks a LUKS2
volume whose token is sealed to PCR 7 + 15. From inside, after the cap, a second
unseal must fail. The same board with a volume made with another cipher must be refused,
with that cipher named, the volume closed and PCR 15 capped. When cryptsetup fails after it
has opened the volume, the volume must be closed too, and a cap and a close that fail in the
same boot must be reported. A cap that fails after a good unlock must refuse the boot by
itself. What kybernet says about these must be in dmesg as well as on the console.
A swapped root that is valid against its own hash must get no key.
A corrupted root must read EIO from the bad block and still read the good one. The
emergency-auth pass runs against **both** credential formats: the deprecated unsalted SHA-256 digest, and an Argon2id `v1` record. It also boots a
group-readable `emergency.cred` with the right record in `config.json` as well,
and asserts that the correct password does **not** get in: a refused credential
file leaves no credential, and the config key is never its fallback. After a
correct password, the shell kybernet execs is a probe that reports its own
descriptors, signal mask and environment, and the gate checks each one.

The aarch64 harness asserts 365 properties and exists because **a cross-build
exiting 0 is not evidence**. It boots `kybernet-aarch64` as PID 1 under TCG —
an x86 host cannot accelerate aarch64 — against a pinned, sha256-checked kernel.
Besides the boot sequence, cgroup controllers, a real reactor iteration and a
clean power down, it runs 40 services built only from this repo's Cyrius fixtures,
and asserts on aarch64 what the x86 harness asserts about services: cgroup
placement and limits, dropped and kept capabilities, the uid drop, seccomp
`basic` with its control arm, Landlock, prerequisite blocking, restart backoff,
the health check and watchdog, orphan reaping and sd_notify. It boots with no
entropy seed (`dtb-randomness=off`), the way a board without a hardware RNG does,
and checks that the boot really was starved and that nothing waited for the pool. Its
budget is kybernet's own serial-timestamp span, on a guest clock that counts
instructions (`-icount`), because under emulation any other clock measures the host.
It also runs the x86 harness's edge,
emergency-auth, quiet, minimal-board, console-session and lost-exit passes. There is no aarch64 veritysetup to put in the image, so a
Cyrius stand-in verifies it, and before any edge boot the stand-in must agree with the
host's real veritysetup, exit code for exit code, on five cases. The pinned kernel has
no virtio-blk, so a pre-init copies the image into a RAM disk before kybernet starts.
The edge pass therefore proves kybernet's half on aarch64 (the config, the exec, the
verdict, the refusal), not the real veritysetup on aarch64.

Its seventh pass does: the x86 harness's TPM board, on aarch64, with the same eight boots
and the same properties. It boots a different kernel and firmware from the other passes.
Neither Alpine aarch64 kernel builds a TPM TIS driver, and only firmware measures PCR 7.
So it boots Debian trixie's cloud-arm64 kernel through Debian's AAVMF, on Debian's arm64
veritysetup, cryptsetup, tpm2-tools and systemd token plugin. All 60 packages are pinned
by sha256 to one snapshot.debian.org timestamp in `qemu/tpm-board-aarch64.pins`. The
libraries staged with them are worked out from the binaries on every run, because an x86
host cannot run aarch64 `ldd`.

⚠ That Argon2id record is minted by `qemu/mkcred-fixture.cyr`, using sigil's
Argon2id — the same implementation argonaut verifies with at the prompt. It is
therefore **not** a cross-check, and this paragraph used to claim it was: the
fixture came from `scripts/mkcred.sh` (OpenSSL), which made the pass a genuine
interop test between two implementations. That dependency was removed at 1.6.1
because `openssl kdf ... ARGON2ID` needs OpenSSL 3.2 and CI runners ship 3.0,
so the gate was failing for a property of the runner rather than of kybernet.
The interop check did not disappear with it — it moved to `src/test.cyr`, which
verifies fixed OpenSSL-generated vectors. `scripts/mkcred.sh` remains the
operator tool, and CI still exercises its parameter validation.

## Requirements

- Linux, x86_64 or aarch64. ⚠ **Both are release-gated by EXECUTION, not just a
  cross-build**: `qemu/boot-test.sh` boots x86_64 under KVM and
  `qemu/boot-test-aarch64.sh` boots aarch64 under TCG, each as real PID 1. Until
  1.6.19 the aarch64 artifact shipped on a cross-build exiting 0 — and could not
  boot at all, for ten releases, because of an upstream syscall mis-emission.
- Cyrius 6.7.24 (`~/.cyrius/bin/cyrius`)
- No C, no Rust, no libc
- Edge boards only, on the board itself: `veritysetup` to verify the root, and for
  `root_mount` a kernel with dm-verity built in or loaded before kybernet starts
  (kybernet loads no modules). `tpm2_pcrread` for attestation. For `luks_enabled`,
  `tpm2_pcrextend`, `cryptsetup` and systemd's LUKS2 TPM2 token plugin with its
  tpm2-tss libraries, dm-crypt, and a volume with an accepted cipher (above). Both
  harnesses gate all of it on a TPM board.
- OpenSSL 3.2+ — **provisioning only**, for `scripts/mkcred.sh`. Nothing kybernet
  runs at boot depends on it; the verifier is sigil's own Argon2id.

## Legacy

The Rust implementation this was ported from was removed at 1.5.4, once the
last behavioural gap it still held over the Cyrius port was closed. It
remains in git history.

## License

GPL-3.0-only
