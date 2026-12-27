# Security Policy

## Reporting Vulnerabilities

Kybernet runs as PID 1 with root privileges. Security vulnerabilities are critical.

Report vulnerabilities privately to **security@agnos.dev**. Do not open public issues for security bugs.

We will acknowledge receipt within 48 hours and provide a timeline for a fix.

## Supported Versions

> **Proposed, not yet ratified.** This table reflects current practice rather than a
> published commitment — confirm or change it before treating it as policy.

| Version | Supported |
|---------|-----------|
| 1.13.x   | ✅ Fixes land on the latest patch |
| ≤ 1.12.x | ❌ Upgrade to 1.13.x |

Kybernet has no long-term-support branch. Fixes go to the tip and ship as a new patch
release; there is no backporting.

## Scope

In scope — kybernet is PID 1, so anything here is a root-privilege issue by definition:

- **The boot path** — mount handling, the config parser (`/etc/kybernet/config.json`),
  boot stages, and the service-start path
- **Per-service confinement** (`src/lib/service_sandbox.cyr`) — the pre-exec hook that
  applies cgroup placement, `no_new_privs`, capability drops, Landlock and seccomp
  between fork and exec. It **fails closed**: a policy that cannot be applied aborts the
  child rather than launching the service unconfined
- **Verified boot** (`src/lib/edge_boot.cyr`) — TPM detection, PCR reads, dm-verity
  integrity verification against an operator-pinned root hash, and the unlock of the
  encrypted data volume. After the unlock kybernet reads the volume's active table from
  the kernel and goes on only if all of the volume is encrypted with `aes-xts-plain64` or
  `xchacha20,aes-adiantum-plain64`. Another cipher that is let through is a vulnerability.
  So is any part of the table in a log, except the one name that a refusal gives: the
  refused cipher or target type
- **The emergency shell** — the authentication gate, the console handling, and the
  conditions under which a shell is opened at all
- **Privilege dropping** (`src/lib/privdrop.cyr`) — capability set manipulation reaching
  `capset(2)`
- **Cgroup handling** — service isolation, resource limits, and teardown
- **The signal and reaper paths** — anything that can wedge or crash PID 1, since the
  kernel panics if init exits

Out of scope, or handled elsewhere:

- **Dependency vulnerabilities** — report to the owning repo (argonaut, agnostik, libro,
  sigil). Cross-post here if kybernet's use of the dep is what makes it exploitable.
- **The Cyrius toolchain** — report to the cyrius repo.
- **Physical-access attacks that verified boot does not claim to stop.** The emergency
  password's record lives on the rootfs, in `/etc/kybernet/emergency.cred` (0600) or in the
  world-readable `config.json`. On a non-edge board neither file is integrity-protected, and
  an attacker who can write them can disable the gate. The record is Argon2id since 1.5.9,
  but the older **unsalted SHA-256** digest still verifies, and anyone who can read one can
  brute-force it offline. Neither is a vulnerability report; both are known and documented.
- **A data volume that is not the board's own.** The look at the cipher does **not
  authenticate the volume's LUKS2 header**. The header lies on the disk, nothing measures
  or signs it, and whoever can write to the disk can change it. What the check says is that
  the open volume is encrypted, all of it, with a cipher from the list. It does not say
  that it is the volume the board was set up with, or that nobody else has its key.
  Keeping the header on the verified root would, and is on the
  [roadmap](docs/development/roadmap.md#gated).
- **PCR baseline mismatches**, which are reported and deliberately not enforced — a
  firmware or kernel update legitimately changes PCR 7/14, and enforcement would turn a
  routine signed upgrade into a fleet-wide refusal to boot. What enforces is the sealing: a
  LUKS2 volume enrolled to PCR 7 + 15 gives no key to another boot chain or another root.

## What a good report looks like

The QEMU harness (`bash qemu/boot-test.sh`) boots kybernet as real PID 1. If a finding
can be demonstrated there — or as a failing assertion in `src/test.cyr` — it is far
faster to confirm and fix. Several defects in this project's history were invisible to
every gate except a real boot.
