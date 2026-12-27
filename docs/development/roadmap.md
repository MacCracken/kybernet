# Kybernet Roadmap

Forward work only. What shipped is in [CHANGELOG.md](../../CHANGELOG.md), and what is true
right now, gate counts included, is in [state.md](state.md).

**Current release: 1.13.1** (cyrius 6.7.24, argonaut 1.21.0, libro 2.15.0, agnostik 2.0.1,
sigil 3.14.8).

**Every open item has a target release.** The order is the dependency order: a later release
may assume everything above it. An item whose start depends on something outside these repos
is in [Gated](#gated), names its gate, and gets a number when the gate opens. A new item goes
under a release or under Gated, never in a list of its own. A finished item is deleted, and
a finished release's section goes with it. A version is for code: docs and roadmap changes
never take one, and a comment-only item ships with a release that has code in it.

**Open: 11** (`grep -c '^- \[ \]'` against this file).

---

## Release plan

| Release | Theme | Items | Waits on |
|---|---|---:|---|
| [Gated](#gated) | Unnumbered until the gate opens | 11 | hardware, a consumer, or a design |

**Every release:** the full release gates in CLAUDE.md, including the benchmark gate, then the
sibling-free reproduction.

**A cyrius pin move** has no number until one is wanted. It ships as its own patch, or with
whatever release is next. The next one is to 6.8, and sigil goes to 3.16.2 or later with it: that
is the tag that has repaired the constant two of its bundles both declare, which holds sigil at
3.14.8 here (CLAUDE.md, Dependencies). Since 1.13.0 the bench gate's A/B spans a pin change
(standing rule 6). Scan for the changes that alter what already-compiling code computes, diff the
DCE list knowing it cannot see a compiler-emitted call, and replay `ci.yml` in the runner's image
(CHANGELOG [1.8.0], [1.8.1]).

---

## Gated

Each takes the next free number when its gate opens.

**Gate: an AGNOS service that reads `LISTEN_FDS`, and then a design in argonaut.**

- [ ] **Socket activation.** `ServiceDefinition.socket_activation` has no setter and no
      reader, and nothing creates or passes a socket, so a config key would do nothing.
      No service reads `LISTEN_FDS`: daimon's fd-3 note is a comment. `LISTEN_PID` also
      needs the child's pid in envp, which is built before `kyb_pre_exec` runs, so kybernet
      cannot supply it through the hook. argonaut gates the same work.

**Gate: argonaut keeping the exit status of a service that its orphan sweep takes.**

- [ ] **Hand reaping back to argonaut.** kybernet does it itself since 1.13.0 (standing rule 54),
      because `init_reap_services` drops the status of a service that ends between its own pid
      probe and the `waitpid(-1)` behind it. When it matches that pid and keeps the status,
      `reap_child` and `record_service_exit` can go. The reap pass of both harnesses decides.

**Gate: a design for where the TPM token is kept.**

- [ ] **Keep the data volume's LUKS2 header on the verified root.** kybernet checks which
      cipher the opened volume uses, and nothing checks the header itself: it lies on the
      disk beside the data, and whoever can write there can change it (SECURITY.md).
      cryptsetup opens a volume with a header from another place (`--header`), and one kept
      on the root is covered by dm-verity, so kybernet would pass it that file. The token is
      what stands in the way. It is part of the header and sealed to PCR 15, which is
      computed from the root's hash, so a root that holds the header would have to be hashed
      before the token it contains can be made.

**Gate: a sink for service output.**

- [ ] **`log_config`.** `LogConfig` has no setter and no reader, and a service's stdout and
      stderr go to `/dev/null`, so there is nothing to rotate and a key would do nothing.
      It needs the design argonaut's roadmap names: where output goes, and who rotates it.

**Gate: agnosticos defining their accounts.**

- [ ] **postgres, redis and ifran still run as root.** 1.12.0 moved the four AGNOS services argonaut
      starts by default off root, with ids agnosticos already defines. These three have no AGNOS
      account, and postgres refuses to run as root at all. Each needs a fixed uid and gid in
      agnosticos, its data directory in agnos-init's layout, and the ids in argonaut's
      `default_services`, checked by `test_agnos_identity_contract`.

**Gate: a device manager, or a decision that kybernet listens for uevents.**

- [ ] **A device that appears after boot stays root-only.** agnos-init grants `/dev/fb0` and
      `/dev/input/event*` to their groups once, as a oneshot, so a keyboard plugged in later is
      `root:root 0600` and aethersafha cannot open it. Following hotplug is udev's job, and
      kybernet runs no udev.

**Gate: real hardware on the bench.**

- [ ] **RPi4 / NUC boot validation.**
- [ ] **Argon2 cost measured on real ARM.** TCG runs it (about 2.7 s at phase 6c), but
      its timings mean nothing, and the work cap is about time.

**Gate: a board under 512 MB.**

- [ ] **A dynamic memory ceiling for the KDF.** `m_cost` is capped statically at
      64 MiB. `system_free_memory()` exists (`lib/sys.cyr`), but a bound
      that depends on free RAM at boot makes a credential valid on one board and invalid
      on another. Revisit if a board under 512 MB appears.

**Gate: an agnoshi consumer that drives the protocol shape.**

- [ ] **Control socket for agnoshi runtime commands.**

**Gate: libro signing and timestamping driven from outside kybernet.**

- [ ] **Binary signing on release.**
