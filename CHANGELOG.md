# Changelog

All notable changes to this project will be documented in this file.

Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
This project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [1.13.1] — 2026-12-27

**An edge board goes on only when its data volume is encrypted with a cipher that kybernet accepts.** With
`luks_enabled`, kybernet opens the volume with `cryptsetup open` and took its exit status 0 as success. That
status says that the volume is open. It does not say how it is encrypted: cryptsetup uses whatever cipher the
volume's header names. kybernet now reads the open volume's table from the kernel, closes a volume it does
not accept, and refuses the boot.

Suite 1179 → 1248 (aarch64 1174 → 1243). Harness 273 → 304, aarch64 boot gate 331 → 365.

### ⚠ Check before you upgrade

Only boards with `luks_enabled` are concerned.

- **Two ciphers are accepted:** `aes-xts-plain64`, which is what `cryptsetup luksFormat` makes unless it is told
  otherwise, and `xchacha20,aes-adiantum-plain64`, made for CPUs without AES instructions. No key in config.json
  adds another.
- **Look before you upgrade a board.** On the running board, run `cryptsetup status agnos-data` (or its
  `luks_name`). The board can be upgraded when all three of these hold:
  - the line `cipher:` names one of the two;
  - there is no line `integrity:`;
  - there is no line `reencryption:`.

  ⚠ `cipher:` alone is not enough. For a volume made with `--integrity` it names an accepted cipher all the same,
  and for one whose re-encryption is not finished it names the new cipher only.
- **A board with another cipher does not boot any more.** It names the cipher, closes the volume and refuses the
  boot in the way it does when the TPM releases no key: with the emergency shell if the board has a credential,
  and without one by powering off.

  ```
  kybernet: edge boot: data volume refused, its cipher is not accepted: aes-cbc-essiv:sha256
  kybernet: FATAL: LUKS unlock FAILED - the data volume's encryption was not accepted
  ```

  `kybernet.edge=permissive` on the kernel command line boots it, without the data volume.
- **Re-encrypt such a volume first**, while it is closed, with one of its passphrases:

  ```sh
  cryptsetup reencrypt --key-slot <the passphrase's slot> --cipher aes-xts-plain64 --key-size 512 <device>
  cryptsetup token remove --token-id 0 <device>
  ```

  The first keeps that one key slot and drops the others, the TPM's among them, so the TPM has to be enrolled
  again as before. The second removes the old token: kybernet uses token 0, and with the old one still there
  the new one is token 1.
- **A volume made with `--integrity` is refused**, because the kernel's table gives its cipher another name.
  `cryptsetup reencrypt` does not take such a volume. Copy the data off it, make the volume again without
  `--integrity`, and enrol the TPM as before.
- **Finish a re-encryption that has been started**, with `cryptsetup reencrypt --resume-only <device>`. Until then a
  part of the volume still has its old cipher, or none, and that part is judged as well.

### Added — the look at the data volume's cipher

- **Every target of the volume's table has to be dm-crypt with an accepted cipher, and together they have to
  cover the device.** Anything else closes the volume with `cryptsetup close` and one line on the console and in
  dmesg: another cipher and another target type by name, a table with a gap, an empty one, one that is too long
  and one that cannot be read. A volume that will not close is reported, and the boot is refused all the same.
- **kybernet asks the kernel**, with device-mapper's own ioctl, and not `dmsetup` or `cryptsetup status`. A board
  needs no further tool, and there is no output format that could change.
- **The volume's key cannot reach a log.** dm-crypt's table holds the key itself when cryptsetup did not load it
  through the kernel's keyring. kybernet clears its copy before it logs anything, has the kernel wipe its own, and
  keeps only the name it refuses.
- **PCR 15 is capped as before, and first.** The cap follows the unlock at once, whatever the volume turns out
  to be. The volume is judged before the cap's result is, so a cap that failed does not leave an unaccepted volume
  open.
- ⚠ **It does not authenticate the volume's header.** The check says that the open volume is encrypted with an
  accepted cipher. It does not say that it is the volume the board was set up with. The header still lies on the
  disk, where whoever can write to the disk can change it. Keeping it on the verified root is on the roadmap.

### Changed

- **`edge boot: PCR 15 capped` is logged whenever the cap has landed**, after a failed unlock too. Until now it
  showed only when everything had succeeded.
- **A cap that failed is always reported**, on the console and in dmesg, whatever became of the unlock:
  `edge boot: PCR 15 could NOT be capped, the key could be unsealed again`. Until now a refused unlock hid it.
- **A failed unlock leaves no volume open.** A cryptsetup that is killed at its time limit can have opened the volume
  by then. That volume stayed open, for the emergency shell or for the services of a board booted with
  `kybernet.edge=permissive`. kybernet closes it now, whatever its cipher, and the refusal says that cryptsetup had
  opened it. A mapping of that name that was there before the unlock is left alone, as before.

### Tests and gates

- **The TPM board of both boot gates makes three more boots**, eight now. The normal board must still open its volume.
  - One has a volume made with `--cipher aes-cbc-essiv:sha256` and its token enrolled like the other's, so the TPM
    releases the key and cryptsetup opens the volume. The boot must be refused with that cipher's name, and nothing
    else of the table may show in the log. The board has an emergency credential. The gate types the password, and a
    probe that runs as the emergency shell must find no mapping, neither in `/dev/mapper` nor in the kernel's list,
    and PCR 15 capped.
  - In the next, `cryptsetup open` opens the volume and fails, the close closes it and fails, and the cap fails. The
    log must say all three. The boot is permissive, so its services run: they must find no mapping, and PCR 15 not
    capped.
  - In the last, only the cap fails, after a good unlock. That alone must refuse the boot.
  - The first two also read the kernel's log. The refused volume with its reason, the failed cap, the volume that could
    not be closed and the refusal itself must be in dmesg, and not only on the console.
  - Seventeen changes to the code, each built on its own, turn that pass red on both arches: (1) no look at the table,
    (2) the refused volume left open, (3) the look before the cap, with no cap after a refusal, (4) a refusal that is
    logged and not enforced, (5) more of the table logged, (6) every cipher accepted, (7) none accepted, (8) the
    device's size read wrong, (9) a failed cap not reported, (10) the volume of a failed unlock left open, (11) a
    failed cap that the decision overlooks, (12) one that its caller overlooks, (13) the refused volume, (14) the
    failed cap and (15) the volume that could not be closed missing from dmesg, (16) the first and (17) the last of
    these missing from the console.
  - The pass ran 20 times on x86_64 and 10 times on aarch64 without a failure.
  - The x86_64 pass works on its own copy of the board that `build-initramfs.sh` stages, so a run that is stopped in the
    middle leaves that board as it was.
- **69 unit assertions.** Five of the tables they use were printed by Linux for volumes that cryptsetup had made: both
  accepted ciphers, 4096-byte sectors, `aes-cbc-essiv:sha256` and `--integrity`. A sixth, half of it linear, was loaded
  with dmsetup, and for that one the test also holds the targets as the kernel answered them, byte for byte. The test
  makes up the others: a second target with another cipher, gaps, an empty table, one that did not fit the buffer,
  answers that contradict themselves, names that are nearly an accepted one, and names with unprintable bytes. The rest
  hold what the kernel is asked for, that the answer is cleared, and the order of the decisions.
- **The code that reads the kernel's answer was given 3,000,000 damaged answers on x86_64 and 200,000 on aarch64**, laid
  so that a read past the end faults. None did. In a virtual machine it gave the right verdict on ten kinds of real
  mapping, a volume with adiantum among them. No gate boots a board with adiantum: their normal one has an
  `aes-xts-plain64` volume.

### Binary

| | 1.13.0 | 1.13.1 |
|---|---:|---:|
| kybernet x86_64 | 565,816 | **570,944** |
| kybernet aarch64 | 1,802,792 | **1,803,824** |

`agnos-init` is byte for byte 1.13.0's on both. The buffer for the kernel's answer is 4,096 B of memory, not of file.

## [1.13.0] — 2026-12-26

**A minimal board gives you a shell.** argonaut's own BOOT_MINIMAL services, daimon and the console
agnoshi, had never been booted by any gate. Booted on 1.12.0, that board opens the emergency shell:
nothing raised the loopback interface, so daimon's ready check could not reach `127.0.0.1`, and
daimon's boot stage is required. With that repaired there was still no prompt: the console belongs to
root while agnoshi runs as 1000:1000, so agnoshi exited and was restarted, over and over. Both are
repaired, and both boot gates boot that board now and type into its shell.

**cyrius 6.7.18 → 6.7.24, argonaut 1.20.0 → 1.21.0, libro 2.11.3 → 2.15.0, sigil 3.13.15 → 3.14.8 and
agnostik 2.0.0 → 2.0.1.** With them kybernet boots on a CPU without an invariant TSC, PID 1 waits for
no random bytes, and the x86_64 binary is half its size: 1,143,360 → 565,816 B.

**The emergency password can be typed the moment its prompt shows.** Until now a line typed at once was shown
on the console and then thrown away.

**PID 1 loses no service's exit.** One that ended at the wrong moment was never reported and never started
again, whatever its restart policy.

Suite 1096 → 1179 (aarch64 1091 → 1174). Harness 200 → 273, aarch64 boot gate 258 → 331.

### ⚠ Check before you upgrade

- **More documents are refused as config.json.** bayan 1.11.7 refuses a raw control byte inside a string
  (a tab or a line break, for example), text that is not UTF-8, and a number too large for a
  floating-point value, such as `1e400`. It took all three before. A refused config.json is "present
  but unusable" (standing rule 30): defaults at boot, loudly, and the running config kept on SIGHUP.
  The log line says `not valid JSON`.
- **An integer past 64 bits no longer refuses the whole document.** It is a value of the wrong type
  now. As a limit it refuses the service, as any limit of the wrong type does.
- **A minimal board runs agnos-init, and its agnoshi depends on it.** If the directory layout cannot be
  made, agnoshi is not started. A device that cannot be granted is reported and stops nothing.
- **Group 1000 can open `/dev/console`** once agnos-init has run (below).

### Added — the loopback interface

- **kybernet raises `lo` at boot**, as phase 3c, before any service starts (`src/lib/loopback.cyr`). The
  kernel makes the interface and leaves it down, and nothing else on an AGNOS board raised it, so
  `127.0.0.1` answered ENETUNREACH. Every health check and ready check of a service that listens there
  failed. daimon's is one: it connects to port 8090, its boot stage is required, and so the board
  opened the emergency shell. systemd's PID 1 does the same job.
- A failure is a warning with its errno, on the console and in dmesg, and the boot goes on: a kernel
  without IPv4 has no loopback. An interface that is up already is left alone.

### Added — agnos-init grants /dev/console

Nothing owns the terminal. agnoshi 2.1.2 runs a session started with `/dev/null` on stdin and stdout
(standing rule 20) on `/dev/console`, which it opens itself with `O_NOCTTY`, as a plain process with no
controlling terminal. As 1000:1000 (argonaut 1.20.0) it needs a console that uid can open, and devtmpfs
makes it `root:root 0600`.

- **`agnos_devices_grant` gives `/dev/console` to group 1000, mode 0660**, owner left root. This is
  the same `_ad_grant_node` path as `/dev/fb0` and `/dev/input/event*`: the node must be a
  character device itself, and a missing one is reported, not a failure.
- `AD_GID_USER = 1000` is agnoshi's gid in argonaut's default services.
  `test_agnos_identity_contract` fails if the two disagree.
- **argonaut 1.21.0 runs agnos-init on a minimal board too**, before agnoshi. 1.20.0 ran it on a desktop
  only, so nothing granted a minimal board's console.
- **kybernet stops a console session before the emergency prompt, and starts it again after.** With the
  grant alone, the session could read the emergency password: the service waves run before the required
  service stages are judged, so when daimon's stage fails, agnoshi has been started and reads the
  terminal the prompt is about to use, and the line typed at `Password: ` goes to it. `drop_to_emergency`
  now stops every running service that has group 1000, as its primary or a supplementary group, and what
  it forked, before the prompt and before a recovery shell that asks for no password. When the recovery
  shell exits and the boot goes on, they are started again. A board with no credential opens no shell
  and keeps its session. Without a session to stop (an edge refusal, phase 6c) nothing changes.
  - They stop in the reverse of the order they were started in, and start again in that order. argonaut
    refuses a start whose dependency is not running and nothing tries it again, so a service that needs
    another of them would otherwise stay down until the next boot.
  - A service of that group that has already exited is not stopped and not run a second time. Its exit is
    left for the reactor, which applies its restart policy when the boot goes on. What it left running,
    or a finished oneshot did, is killed.
  - A root service in that group is stopped like the rest. One outside it can open the console too, as
    root always could, and is not stopped.
  - kybernet prompts when everything it killed is gone, not when it has been killed. A process killed in its
    read still takes a line that arrives before it has run again, and dies with it. The wait is bounded, and a
    process that will not go is named on the console.

### Fixed

- **A service that ends while PID 1 is reaping is reported and started again.** argonaut asks about each service's
  pid and then takes every other child that has exited, and it drops the exit status of those. A service that
  ended in between was taken there: it stayed down for good, whatever its restart policy, and the log said no more
  than `reaped orphans: 1`. Of 422 boots with a service that fails over and over, two lost it that way. With PID 1
  held for 60 ms in that gap it was 30 of 110, and none of 110 as it is now. kybernet's own sweep behind
  argonaut's dropped the status of one that ended later still. That one was reported at the next exit, as failed:
  a service that had exited 0 was started again. kybernet takes the remaining children itself now, one at a time,
  and gives each exit and its code to the service it belongs to.
- **SIGHUPs do not keep PID 1 from reaping.** The kernel hands out the lowest-numbered signal first, SIGHUP is 1
  and SIGCHLD 17, and the reactor took one signal per wake. While SIGHUPs came in faster than the config reloaded,
  no exit was seen: on a slow serial console, with one every 300 ms, for five seconds. It takes every pending
  signal at once now.
- **A password typed as soon as the emergency prompt shows is no longer thrown away.** kybernet wrote `Password: `
  and turned echo off after it, with the call that also discards what the terminal has already received. A
  line that came in between was echoed in clear and discarded. kybernet went on waiting, gave up after 120 s with
  `AUTHENTICATION FAILED` and halted, so the board had to be reset. A person rarely types that fast. A script on a
  serial line does, and so can anyone while the machine is busy between the two steps. Echo goes off first now,
  and the prompt comes last. What is typed before the prompt is still discarded, as it was.

### Fixed, by the new pins

- **kybernet boots without an invariant TSC.** sakshi before 2.6 ended the process at its first event on
  such a CPU, which in PID 1 is a kernel panic. That is every guest under QEMU's software engine and
  any virtual machine that does not pass the bit through. 1.12.0 panics on both; this release boots.
  The x86_64 minimal-board pass runs without the bit and checks from inside the guest that it is missing.
- **PID 1 waits for no random bytes.** libro's `uuid_v4` names every audit record, and it drew with
  `getrandom(…, 0)`, which waits until the kernel's random pool is seeded. On a board with no hardware
  RNG and no firmware seed the first service start paid for that. It draws with `GRND_INSECURE` since
  libro 2.11.4. On the seed-starved aarch64 boot, under emulation, the first service start takes
  150 ms where it took 1,053, and the kernel never has to seed the pool at all. libro no longer
  exits 74 when the draw fails, which in PID 1 was a panic. This closes the roadmap's item.
- **bayan's Unicode tables are out of the binary.** They cost PID 1 about 284 KB it never read. sigil 3.14.0
  stopped its bundles requiring bayan, and cyrius drops globals that only dead code names since 6.7.21.
  This closes the roadmap's item too.
- **What argonaut keeps between calls, the table of processes it signals among it, no longer lives on the
  caller's heap** (1.21.0). kybernet never took that heap back, so it was not affected.
- **For `audit_persist` boards (off by default):** a refused disk write no longer costs the log at the next
  boot (argonaut 1.21.0). A new audit database is created 0600 (patra 1.17).

### Changed

- **Pins:**

  | | 1.12.0 | 1.13.0 | via |
  |---|---|---|---|
  | cyrius | 6.7.18 | **6.7.24** | `[package].cyrius` |
  | argonaut | 1.20.0 | **1.21.0** | `[deps.argonaut]` |
  | libro | 2.11.3 | **2.15.0** | `[deps.libro]` |
  | sigil | 3.13.15 | **3.14.8** | `[deps.sigil]` |
  | agnostik | 2.0.0 | **2.0.1** | `[deps.agnostik]` |
  | patra | 1.16.6 | **1.17.3** | stdlib fold, and libro's pin |
  | sakshi | 2.5.10 | **2.7.1** | stdlib fold |
  | bayan | 1.11.1 | **1.11.7** | stdlib fold |

  `cyrius.lock` is resolved from scratch: 80 files (84 before) and 5 commit pins, each the commit its tag
  names on GitHub.
- ⚠ **sigil stays at 3.14.8 on purpose.** From 3.14.9 on, `dist/sigil-mldsa.cyr` and `dist/sigil-tpm.cyr` both
  declare the constant `_SIGIL_LOG_MAX`, and cyrius refuses a program that includes both, as kybernet does.
  sigil 3.16.2 has repaired it and needs cyrius 6.8, so it comes with that move. libro pins 3.14.9 and
  argonaut 3.14.10; the resolve prints a note for each.
- **Module-scope buffers have the size they say.** A global `var X[N]` holds N eight-byte slots, not N bytes
  (standing rule 2), and eleven in `eventloop.cyr`, `log.cyr`, `mount.cyr`, `notify.cyr` and
  `restart_queue.cyr` were sized in bytes, so each took eight times what it used. They are typed now
  (`u8[…]`, `i64[…]`). None was too small, and no behaviour changes.
- **The `LICENSE` notice says "version 3 of the License only"**, as the manifest always did. It said "or (at your
  option) any later version".

### Tests and gates

- **A pass of its own for the minimal board, on both arches.** The config names a boot mode and no service, so
  argonaut's built-in set runs: daimon, agnos-init, then agnoshi. A fixture stands in for daimon and one
  for agnoshi. The second does what agnoshi does: started as 1000:1000 with `/dev/null` on its stdio, it opens
  the console, prompts and reads a line. The gate types the line when it sees the prompt and requires
  the shell to have read it. With loopback down it fails at `started: daimon`.
  - Booted once by hand on x86_64 with the released daimon 2.5.6 and agnoshi 2.2.0 in their place: daimon was
    ready in 0.2 s, agnoshi came up with its prompt on the console and answered the lines typed there, and the
    board shut down cleanly.
- **`kyb-grant-user` and the console's owner and mode, on both arches.** The probe has agnoshi's identity, 1000:1000
  with no groups, and opens the console. The control arm, 900:900 with no groups, is refused with EACCES.
- **A pass for the emergency shell beside a console session, on both arches.** Two minimal boards with no
  daimon, one that asks for a password and one that does not. Each holds daimon's stage back until four
  processes are blocked in a read of the console: agnoshi, a child it left in a session of its own, and
  one each left behind by a oneshot and by a `simple` service that have finished. The gate requires that,
  then the stop. The oneshot's reader is traced, and held for half a second between its kill and its death.
  The recovery shell must find it gone. The password must reach the prompt, and a line typed at the recovery
  shell must reach that shell. Four running services, agnoshi and three that need it one after the other,
  must stop last to first and start again first to last. No other service may be stopped or started, the
  reactor must reap the `simple` one that had exited and nothing else, and the session must prompt again.
  - Eighteen changes to the stop and the start, each built on its own, turn the x86_64 pass red: (1) no
    stop before the prompt, (2) no stop before a shell without a password, (3) no kill of what was left
    behind, (4) a kill only where the service still ran, (5) no stop of the service's own process, (6) no
    check of the group, (7) no look at supplementary groups, (8) root services left out, (9) no check for
    a pid, (10) a pid taken for a running service, (11) every service taken for an exited one, (12) that
    question asked between the stops and not before the first, (13) a stop in the first order, (14) a
    start in the last order, (15) both in the order of the hash, which one board of two got right by
    chance, (16) no start afterwards, (17) only running services remembered, (18) no wait for what was
    killed. With 1, 3 and 4 a process that is not the prompt reads the password and prints it. On aarch64, 3,
    9, 10, 14 and 18 were built too, and turn that pass red.
  - Booted once by hand on x86_64 with the released agnoshi 2.2.0 as the session, blocked in its read:
    it was stopped, the password opened the recovery shell, and it prompted again and answered a line
    after that.
- **A pass where services exit at the moments where an exit can be lost, on both arches.** One service of the board
  traces PID 1 and stops it at its system calls. A SIGHUP arrives before each read of the signals. One service is
  killed, another exits 0 and two orphans are killed when PID 1 has asked about every pid and is about to take the
  rest. One more service is killed and one more exits 0 when it has found no more to take. The gate requires SIGCHLD
  from the first read, both orphans from one sweep, the killed service running again, the exit code of the two that
  exited 0, and one report of each of the four services' exits. It boots without `kybernet.harness`, which no other
  pass does, so the reactor is the one a board has.
  - Ten changes to the reaping, each built on its own, turn the pass red on both arches: (1) argonaut's sweep
    back in its place, (2) a second sweep behind kybernet's, (3) no look at whose pid it was, (4) its exit code
    lost, (5) its exit code taken for 0, (6) the exit recorded and its restart policy not asked, (7) the process
    table's record kept, (8) one signal per read, (9) only the first signal of a read handled, (10) one child
    taken per SIGCHLD.
- **The reactor pass has more to judge, on a slow boot too.** It asks what the last exit, failed probe and
  restart spent, and wants three, two and two of them in its five seconds. Its failing service is started again
  after 1 s, 2 s and so on, which left three or four exits. A second one, with a delay of 100 ms, is started again
  at every restart tick, about once a second, which makes eight to ten exits on a normal boot. The two services
  with ten tries at a health check start last. argonaut's watchdog counts from a service's start and nothing is
  probed before the reactor runs, so when a boot took ten seconds it killed them after one probe, or before the
  first.
- **The failing service must wait out its delay before each restart, on both arches.** The gate measures each
  pause between PID 1's own stamps: at least 1 s, then at least 2 s.
- **The next swtpm starts when the last one is gone.** It locks its state directory, and one that starts before the
  killed one has let go ends at once with `Could not lock access`: 3 of 400 right after the kill. Both gates wait
  for the process now, where they waited 0.3 s or not at all. When the killed one takes 0.4 s to go, 40 of 40 of
  the next failed, and none of 40 does now.
- **CI turns io_uring off for QEMU.** From 10.2 on, QEMU can lose a TPM command while io_uring runs its main loop
  ([QEMU issue 4581](https://gitlab.com/qemu-project/qemu/-/work_items/4581), open), and the boot stands still.
  With Ubuntu 26.04's QEMU 10.2.1, 9 of 345 boots of the aarch64 TPM board did so for 30 s or more, and none of 330
  with io_uring off.
- **A loopback interface that cannot be raised, on aarch64.** The intact edge board's PID 1 boots without
  CAP_NET_ADMIN. The warning must carry its errno on the console and in dmesg, and the boot must go on.
- **Both gates type a line when its prompt is there** (`qemu/console.sh`, new). They read the guest's output as it
  comes and answer the moment the string is complete. The x86_64 gate typed the password 8 s into the boot,
  whatever the screen showed. The aarch64 gate looked once a second and then waited 2 s more, which hid the
  fault above. With the prompt written first again the unit suite fails every time, and the password is lost in
  19 of 20 aarch64 boots and 7 of 20 on x86_64. As it is now, 480 boots lost no line with QEMU held for 4 s right
  after it had printed the prompt, forty boots of each kind on each arch.
- **A boot that does not end is named.** Every boot of both gates has a name. When one runs into its time limit,
  the gate fails with that name, what it was waiting for and where the log ends, and goes on with the rest.
  Such a boot was cut off without a word, and only what was missing from its log showed.
- **A refused password must leave the board halted, on x86_64 too.** The gate watches for 5 s after the refusal, once
  per credential format, and fails if the board powers off or restarts.
- **Both boot budgets count the guest's instructions** (`-icount`), **not the host's time.** A busy host failed them
  with nothing wrong in kybernet. The new clock reads less than the old one, so each budget is lower than it was, and
  as strict.
  - On aarch64 one binary took 2,515 ms on an idle host and 5,603 ms on a busy one, against a budget of 4,000. One
    image now gives one span, busy host or not. The gate archives its image anew on every run, and over 112 images the
    span was 1,785 to 1,918 ms. The budget is 3,300 ms.
  - On x86_64 one tree took about 800 ms at best and 1,008 to 1,314 ms on a busy host, against 1,200. The best of
    three boots counted, and it could be over too. The timed boot is one of its own now, on QEMU's software engine.
    It adds 11 s to the gate on an idle host and reads 543 to 630 ms over 144 images on two kernels. The budget is
    950 ms.
- **The aarch64 gate's downloads have a time limit** and are tried again. A server that stalled held the gate until
  CI's own limit of six hours.
- **CI shows the failed lines of both boot gates as annotations** (`scripts/ci-gate.sh`), which can be read without a
  GitHub login. GitHub keeps ten for a step. A boot that did not end comes first, and when more than ten lines
  failed, one annotation holds several. A gate that ended before its last line gets one that says so, with the end
  of its log.
- **Suite +83:** 34 on the exit of a service, seven on reading several signals at once, ten on the password
  prompt, five on waiting for a killed service, nine on who is in the console's group, eight on what config.json
  may hold, five on telling that a service has exited, three on the loopback interface, one on the group id and one
  on the console grant.
- **The aarch64 boot must never seed the kernel's random pool.** The gate asserted that the pool was seeded after
  phase 1, so it held the wait in place. The boot is still starved, and a pool seeded at any time now
  means that something waited.
- **`kyb-hup` waits until PID 1 has taken a SIGHUP before it sends the next.** It paced them by a timer, and on a
  loaded host several merged into one, so the reload gate could fail with nothing wrong.
- **The bench gate can compare across a toolchain move.** Its same-machine A/B builds each tree with the cyrius
  that tree pins, and installs a missing one beside the active version. It refused two pins before, so a
  release that moved the pin and drew a flag could not pass in CI.
- **"10 failed" no longer counts as passed.** CI, `release.yml` and `scripts/aarch64-exec-gate.sh` looked for
  `0 failed` in the summary line, which ten failures hold as well.
- **`scripts/aarch64-exec-gate.sh` reports the suite's real exit status.** It said "exited 0" for every crash.
- **CI's scan for buffers of 64 KB or more reads every array declaration in `src/`.** It read
  `var X[digits]` alone, so a typed array such as `u8[100000]`, or a size with a name, went by without a
  word, and it took a module-scope slot for one byte, not eight. It counts bytes now, resolves the
  constants `src/` declares, and fails on a size it cannot work out and on a scan that reads nothing. One
  buffer in the tree is that large, and it is named in the step: agnos-init's 64 KiB for `/etc/passwd`.
- **CI and the release download the cyrius installer first and then run it**, so a failed download stops the
  step. Piped into `sh`, an empty script exits 0.
- **`release.yml` cannot drop the aarch64 binaries on a passing blip.** One failed run followed by one that
  passed would have published a release without them, blaming a compiler defect fixed in cyrius 6.5.36.
- `src/test.cyr`, `src/bench.cyr` and a fixture end in `SYS_EXIT`, not a literal 60.

### Binary

| | 1.12.0 | 1.13.0 | |
|---|---:|---:|---:|
| kybernet x86_64 | 1,143,360 | **565,816** | −51% |
| kybernet aarch64 | 2,736,272 | **1,802,792** | −34% |
| agnos-init x86_64 | 570,288 | **71,672** | −87% |
| agnos-init aarch64 | 2,593,408 | **1,640,432** | −37% |

On x86_64 the data segment of kybernet falls from 508,128 to 32,912 B in the file and the code from 633,600 to
529,120.

### Performance

The 56 benchmarks, 1.12.0's code on its own pins against this release, 14 alternating rounds on one machine,
the smallest of each:

| Bench (ns) | 1.12.0 | 1.13.0 |
|---|---:|---:|
| `memset(128 bytes)` | 372 | 41 |
| `memcpy(128 bytes)` | 417 | 52 |
| `hashmap(3 set+4 get/has)` | 2,231 | 666 |
| `cgroup_file (5-file burst, per call)` | 257 | 89 |
| `str_builder(3 segments)` | 637 | 289 |
| `seccomp_basic_service+build` | 4,871 | 2,418 |
| `is_mounted(/proc, 2KiB fixed table)` | 8,593 | 4,835 |
| `emerg_cred_parse (v1 record)` | 3,044 | 2,089 |
| `drop_caps(non-root err)` | 544 | 561 |

53 of the 56 are faster. The other three are system calls and are within 3.1% (the last row is the worst).

## [1.12.0] — 2026-11-02

**Non-root default services.** argonaut 1.20.0 gives a service definition an identity, and the four
AGNOS services it starts by default use one, so on an AGNOS board they no longer run as root:

| Service | uid:gid | groups | cgroup |
|---|---|---|---|
| daimon | 900:900 (agnos) | none | delegated |
| llm-gateway | 901:901 (agnos-llm) | none | |
| aethersafha | 900:900 | 44 (video), 104 (input) | |
| agnoshi | 1000:1000 (the interactive user) | none | |

What each needs as a non-root uid came with it: supplementary groups in the drop, cgroup delegation,
agnos-init owning their runtime paths by number and granting their device nodes, and a fixed-id
account setup in agnosticos. Suite 1096 / 1091. Harness 200, aarch64 boot gate 258.

### Changed — the identity is argonaut's

- **uid and gid moved onto argonaut's `ServiceDefinition`** (`svc_def_uid`, `svc_def_gid`). They
  rode on kybernet's own policy struct from 1.6.9 to 1.11.1, because argonaut had no field for
  them, and a built-in service could not carry one. `kyb_pre_exec` now reads one source for a
  config service and a built-in alike. `KybSeccompPolicy` keeps kind, `no_new_privs` and
  `landlock_optional`.
- **The hook owns the identity.** argonaut applies it itself only when no hook is registered, so a
  hook that skipped it would run a service declared non-root as root. A service with an identity
  is confined, `no_new_privs` included, even with no policy, which is what a built-in is. A uid with
  no gid is refused in the hook too, because a built-in never passes through the config parser
  that refuses it.
- **A `security` block that names only identity keys stores no policy.** Its policy would hold the
  defaults the hook already applies, so such a service takes exactly a built-in's path, and the
  harness's identity fixtures now run the one path every default service takes. An empty
  `"security": {}` still stores its policy and gets `no_new_privs`, as before.

### Added — supplementary groups and cgroup delegation

- **`security.groups`**: an array of numeric gids, at most 32, each bounded like a gid. It needs
  `uid` and `gid`. The drop **replaces** the supplementary list (setgroups with exactly these),
  where it used to clear it, so a service holds these and never PID 1's.
- **`security.delegate`**: `true` hands the service its cgroup, as systemd's `Delegate=yes` does.
  Before the start, kybernet chowns the cgroup directory and its `cgroup.procs`,
  `cgroup.threads` and `cgroup.subtree_control` to the service's uid and gid, and logs
  `cgroup delegated: <name>`. The limit files stay root's, so the service cannot lift its own
  `memory.max`, and everything it makes below inherits them. It needs a `uid`. daimon needs this:
  it contains each agent in a cgroup below its own, and without it daimon runs the agents
  uncontained and says so.
- **`kybernet.slice` is 0711, where it was 0700**, so a delegated uid can walk to its own cgroup.
  Other services' cgroups stay 0700, so it cannot list or enter them.
- **A delegated service's child cgroups are removed before its own.** rmdir refuses a cgroup that
  has children, so the shutdown sweep would have spent its whole budget retrying one. The walk is
  depth first, bounded (8 levels, 256 removals a level), and allocates nothing, because the
  reactor's give-up path runs it too (standing rule 23).

### Added — agnos-init owns by number and grants devices

- **The runtime paths are owned by the ids the services run as**, not by whoever `/etc/passwd`
  names: `/run/agnos/agents` and `/run/agnos/plugins` by 900 (aethersafha binds its sockets there,
  and they were root's), the new `/var/lib/agnos/agent-memory` (daimon's memory store) by 900, and
  `/var/lib/agnos/agents` and `/var/lib/agnos/models` by 900 and 901, where they were owned by name.
  The gid still comes from passwd.
- **`/dev/fb0` goes to group video (44) and each `/dev/input/event*` to group input (104), mode
  0660.** kybernet runs no udev, so devtmpfs makes every node `root:root 0600`, and aethersafha's
  Linux backend opens exactly those. A node must be a character device itself: a symlink or a file
  in its place is left alone and reported. A missing one is reported, not a failure.
- ⚠ **Only the nodes present when agnos-init runs.** It is a oneshot, so a keyboard plugged in later
  stays root-only. Following hotplug is udev's job (roadmap, Gated).
- **`test_agnos_identity_contract`**: agnos-init does not link argonaut, so it repeats the numbers,
  and the suite fails if argonaut's defaults and agnos-init's owners and grants disagree.

### Found on the way

- **agnoshi has no terminal as a service.** Every service's stdio is `/dev/null` (standing rule 20),
  and agnoshi reads its commands from fd 0, so the default agnoshi reads EOF and exits, as root or
  as 1000. It now has its identity, and the console is a design of its own (roadmap, Gated).
- **postgres, redis and ifran stay root**: agnosticos defines no account for them yet, and postgres
  refuses to run as root at all (roadmap, Gated).
- **CI caches the aarch64 TPM board's 60 pinned packages**, keyed on the pins file. Two replays of
  CI failed pass 7 fetching them: one lost its resolver for longer than three retries' backoff, and
  one got HTTP 503 from snapshot.debian.org, which throttles a burst, on seven straight tries of
  one file. Each was reported as an environment failure, as it should be, and either would have
  turned CI red. With the cache, a CI run fetches only when a pin changes. When it does, each fetch
  waits a second after the one before and retries 8 times, about four minutes, only while failing.
  Every file is still checked against its sha256, so neither a cache nor a retry can let a wrong
  one in.
- **The aarch64 stand-in check's corrupted-hash case is fixed**, the roadmap's 1.11.2 item, merged
  here. It wrote `X` over byte 4100 of a tree over random data, so about 1 run in 256 changed
  nothing and failed the check. It flips the byte now. Shown on the failing case itself: formatting
  random images until byte 4100 was already `X` took 432 tries; on that tree the old overwrite left
  veritysetup exiting 0, the flip exits 2.

### Gates

Both harnesses read each property from inside a non-root service, and a root one relays it. Each has
a control arm that lacks the property, so a pass cannot come from something anybody could do:

| Service | Identity | What it must show |
|---|---|---|
| kyb-grant | 900:900, groups 44 104 | `Groups=44 104`, `NoNewPrivs=1`, and opening the granted input node fails past the permission check (ENXIO, 6: no driver behind it), as does `/dev/fb0` |
| kyb-nogrant | 900:900 | the same two opens refused, EACCES (13) |
| kyb-deleg | 900:900, delegated | makes a cgroup below its own and moves into it |
| kyb-nodeleg | 900:900 | refused, EACCES, on both |

Two root oneshots make the device nodes first (`/dev/input/event90`, and `/dev/fb0` unless a real
one exists), so the grants have something to act on on any board. agnos-init's observer checks the
new owners, the two grants (`0660 0:104`, `0660 0:44`) and the slice's 0711. The shutdown sweep
removes 38 cgroups on x86 and 37 on aarch64, the delegated one's child first. The service fixture
gained `mknod`, `open`, `cgdelegate`, a multi-file `relay` and the `Groups` line.

Ten defects injected, each in its own tree, through the unit suite and both harnesses (pass 7 aside,
which this host cannot run), after a no-defect control that was clean on all three:

| Defect injected | Unit | x86 | aarch64 | What went red |
|---|---:|---:|---:|---|
| The hook ignores the definition's uid and gid | 0 | 9 | 8 | every non-root fixture ran as root, the 1.6.9 ones too |
| The supplementary groups never applied | 0 | 3 | 3 | `Groups=` empty, and the granted nodes refused |
| No `no_new_privs` on the built-in path | 0 | 1 | 1 | `NoNewPrivs=0` |
| agnos-init grants no devices | 0 | 4 | 4 | both nodes `0600 0:0`, and kyb-grant refused |
| The cgroup never delegated | 0 | 4 | 4 | no `cgroup delegated`, mkdir and move refused |
| A delegated cgroup's children not removed | 0 | 1 | 1 | one cgroup fewer removed at shutdown |
| The slice back to 0700 | 0 | 4 | 4 | the mode, and the delegated service cannot reach its cgroup |
| The socket directories left root's | 1 | 1 | 1 | the owner, and the contract |
| agnos-init and argonaut disagree on agnos (901) | 5 | 4 | 4 | the contract, and every 900-owned path |
| `security.groups` accepted without a uid | 1 | 0 | 0 | the unit suite; no fixture writes that config |

Each column counts failed assertions. The last defect is visible only to the suite, as a config the
parser refuses should be.

The x86 boot span grew with the pass's workload: 572 to 587 ms for 1.11.1 and 687 to 696 ms for this
tree, measured one after the other on this machine. That is seven more services, about 16 ms
each, and the budget stays 1,200 ms. At load 20 from other work on the box this tree read 1,320 ms
on all three boots, and 1.11.1 had read 1,002 ms at that load earlier the same day: contention
multiplies whatever the pass does, so more services cost more there (standing rule 37).

Every release gate passed on the pinned tree. The lock was re-resolved against argonaut 1.20.0's tag
(`1a93265`, checked against the remote), and the binaries built from it are byte-identical to those
built against the local argonaut tree, so every run before the pin tested these bytes. The suite
passed 1,096, the exec gate 1,091, and the bench gate found no regression on a quiet host. In the
container, strict x86 passed 200 of 200 and the aarch64 gate 258 of 258, both TPM passes in full.
The sibling-free reproduction gave a byte-identical lock and binaries. `verify-lock.sh` reads the
committed lock, so it stays red until this lock is committed; on a commit of this tree it passes.
Replaying every `ci.yml` step in `ubuntu:26.04` passed 23 of 23 on a cold package cache, and the
retries absorbed 11 HTTP 503s from snapshot.debian.org on the way.

### Binary

| Binary | 1.11.1 | 1.12.0 |
|---|---:|---:|
| x86_64 | 1,129,392 | 1,143,360 |
| aarch64 | 2,730,520 | 2,736,272 |
| agnos-init x86_64 | 565,608 | 570,288 |
| agnos-init aarch64 | 2,592,832 | 2,593,408 |

The x86 binary gained 13,968 bytes. 4,400 of them are argonaut 1.20.0 alone: the 1.11.1 source built
against it already read 1,133,792, mostly the identity drop the spawn child now carries. The rest is
the hook's identity path, the group list, delegation, the allocation-free child walk and the new keys.
agnos-init's +4,680 is the device grants. The builds against the local argonaut tree and against the
1.20.0 tag are byte-identical, so every gate run before the pin tested these bytes.

---

## [1.11.1] — 2026-11-02

**The TPM board on aarch64.** 1.11.0's edge paths now run on aarch64 too: attestation, `veritysetup
open` and the read-only mount, PCR 15 measured, the LUKS2 token unsealed and the PCR capped. They run in
a seventh pass of the aarch64 boot gate, which makes the x86 TPM board's five boots and checks the same
properties. kybernet's code needed nothing for aarch64, and no kybernet source changed: all four
binaries are 1.11.0's byte for byte. Suite 1056 / 1051. Harness 180, aarch64 boot gate 241.

### Added — pass 7 of the aarch64 boot gate: the TPM board

| Boot | What it must show |
|---|---|
| measure | the firmware's PCR 7, nonzero, from sysfs. The token is enrolled to it and to the PCR 15 the gate computes on its own |
| the board | baselines MATCH; verified, mounted read-only (a write fails), measured, unlocked and capped; PCR 15 exactly the enrolled value extended by the cap; and from inside, after the cap, a second unseal fails |
| a swapped root | valid against its own hash: verified and measured, then no key, and the boot refused |
| an unverified root | the board's own hash over a corrupted root: refused before anything is measured |
| a corrupted root, allowed on | EIO from the corrupted block, and the other block still reads |

Between the first two boots the gate enrols the token on the host, with systemd-cryptenroll
against the same swtpm state. The pass passed on its first run with every host tool present.

### Changed — the route the roadmap named did not exist

The roadmap planned to boot the gate's pinned Alpine kernel with QEMU's `tpm-tis-device` and the dm
modules from Alpine's modloop. **Neither Alpine aarch64 kernel builds a TPM TIS driver**:
`CONFIG_TCG_TIS` is unset in both the lts and virt configs Alpine publishes beside them. Only the SPI
variant is built, and QEMU has no SPI TPM on `virt`, so no QEMU TPM could ever appear on that board.
Pass 7 boots its own kernel and firmware instead. The other six passes keep the Alpine kernel.

- **Kernel: Debian trixie's cloud-arm64 6.12.107.** It builds tpm_tis, dm-crypt, dm-verity,
  virtio-blk and xts as modules, and ext4 and virtio-pci in.
- **Firmware: Debian's AAVMF.** Booted straight into the kernel, the board's PCR 7 reads all-zero,
  because nothing measures it, and kybernet correctly treats an all-zero PCR as unread, never a match.
  Firmware is what measures PCR 7. ⚠ **Only AAVMF's secure-boot build has TPM2 support.** Debian's
  `debian/rules` gives `-DTPM2_ENABLE` to `AAVMF_COMMON_FLAGS`, which the no-secboot build does not
  use. Booting that build showed it: the kernel had to start the TPM itself ("starting up the TPM
  manually"), and PCRs 0 and 7 read zero. The secboot build with its empty variable store measures
  both, and leaves secure boot in setup mode, so nothing is enforced.
- **Tools: Debian's arm64 builds** of veritysetup and cryptsetup (2.7.5), tpm2-tools (5.7) and
  systemd's LUKS2 TPM2 token plugin (257), all from trixie.

All 60 inputs are pinned in `qemu/tpm-board-aarch64.pins`, one `<sha256> <path>` per line: the kernel,
the firmware, and 58 packages. Every path is under one snapshot.debian.org timestamp, where a file
never changes (standing rules 50 and 52), and the harness refuses a base URL that is not a snapshot
timestamp. The download is about 46 MB, cached in `qemu/.cache/tpm-a64/`, and a file that does not
match its sum is a failure, never a retry. Only the files the pins name are unpacked, so an older
snapshot left in the cache cannot be booted by mistake. A first draft unpacked the whole cache
directory, and a planted stale kernel whose name sorted first would have been the one booted. Moving
the snapshot means changing every line.

**The library closure is computed on every run.** An x86 host cannot run aarch64 `ldd`, so a
short Python walker reads `PT_INTERP`, `DT_NEEDED` and `RUNPATH` out of the binaries and stages each
library at the path the loader takes it from: 66 files. It refuses any file that is not an aarch64
ELF (`e_machine` 183), and a soname the pinned packages cannot supply fails the staging with its name.
The 58 packages are exactly those that ship a file the board loads, worked out the same way. The token
plugin `dlopen()`s tpm2-tss and glibc `dlopen()`s libgcc_s, so those are roots of the walk.

**The pre-init loads nine modules**: tpm_tis_core, tpm_tis, virtio_blk, xts, dm-mod, dm-crypt,
dm-bufio, reed_solomon and dm-verity. Debian ships no `modules.dep`, so `depmod` writes one on every
run; kmod reads either arch's modules. xts is loaded by name, because dm-crypt asks the crypto API for
`xts(aes)`, which needs a modprobe, and `modules.dep` does not list it. The disks are virtio-blk, so
this board needs no RAM disks.

**`qemu/preinit-fixture.cyr` loads modules on aarch64.** `finit_module` is 273 there and the stdlib has
no wrapper, and x86 273 is `set_robust_list`, which the syscall ladder could claim (standing rule 1).
`qemu-aarch64 -strace` at cyrius 6.7.18 shows 273 issuing `finit_module`, as a literal and as a
variable, and 313 as an unknown syscall. Rule 1 now lists 273 among the native numbers to re-check at
every toolchain bump.

**A missing host tool fails pass 7 with its name**, and `ALLOW_A64_TPM_SKIP=1` acknowledges that it
did not run. The other six passes run either way (standing rule 38). It fired on its first container
run, which had no `curl`. CI's aarch64 step now installs swtpm, swtpm-tools, tpm2-tools,
systemd-cryptsetup, e2fsprogs, kmod and python3. curl and dpkg-deb are already on the runner.
⚠ tpm2-tools is there for its tpm2-tss libraries, which systemd-cryptenroll `dlopen()`s. The first
CI replay of this job in `ubuntu:26.04` ran without it, and the enrolment failed with `TPM device
not usable as it does not support the required functionality (AES-128-CFB missing?)`. That names
the TPM, not the missing libraries. The x86 job had always installed tpm2-tools, so it never saw
this.

### Gates

The aarch64 boot gate takes about 2.5 minutes under TCG, of which pass 7 is about 45 s, and the
TPM board's boots take 5 to 10 s each. This host has no swtpm, so pass 7 ran in an Ubuntu 26.04
container. The other passes ran both there and on the host.

Defects injected on aarch64, each in its own tree, through the whole aarch64 gate. The first nine are
1.11.0's, built into `kybernet-aarch64`:

| Defect injected | What went red |
|---|---|
| No cap after the unlock | PCR 15 was not the cap's value, and the second unseal from inside succeeded |
| No measurement before the unlock | the TPM released no key, so the board refused |
| The root hash's 64 hex characters measured, not its 32 bytes | the same: no key, and refused |
| A refused unlock not refused | the swapped root booted on and logged `data volume unlocked` |
| An unverified root allowed to unlock | the board's own hash over a corrupted root was measured and got the key |
| Opened with argonaut's `--restart-on-corruption` | the corrupted read rebooted the board, so `hello.txt` never read EIO |
| Baselines compared by case again | `all configured PCR baselines MATCH` |
| Mounted without `MS_RDONLY` | the kernel refused, as on x86, so the board refused |
| The raw root device mounted instead of the target | the kernel refused, as on x86, so the board refused |
| The pre-init issuing x86's `finit_module` (313) on aarch64 | no module loaded: no `PREINIT-OK`, no TPM, no PCR 7, nothing to enrol |

Passes 1 to 6 stayed green through every one of them: none of those passes loads modules or reaches
the measured unlock.

⚠ **One mutation run also hit a flake in the existing stand-in check**, which is not this release's
code. The check corrupts its hash tree by writing `X` over one byte of a tree built from random data,
so about 1 run in 256 changes nothing and the check fails. It is roadmap 1.11.2. Separately, the first
batch of runs ran out of tmpfs: one tree copy got an empty `edge_boot.cyr` and could not build. Those
runs were repeated with smaller copies and builds done one at a time.

The x86 harness, strict in the container, passed 180 of 180, its TPM pass on the changed pre-init
included. The sibling-free reproduction cloned every tag into an empty dep cache and produced a
byte-identical lock and four byte-identical binaries. The bench gate ran at load 23, again mostly
another project's work, and flagged nothing.
Replaying every `ci.yml` step in `ubuntu:26.04` passed 23 of 23 steps once tpm2-tools was in the
aarch64 step: the aarch64 gate 241 of 241 (pass 7 36), and the x86 harness 180 of 180 (its TPM pass
31). The pass's swtpm runs in an owner-held `/tmp` directory, as the x86 pass's does, and 1.11.0's
first CI run showed Ubuntu's AppArmor profile for swtpm allows that.

### Binary

Unchanged from 1.11.0. No source the binaries are built from changed, and every build was checked
byte for byte against 1.11.0's.

---

## [1.11.0] — 2026-11-02

**Edge boot under emulation.** The edge paths no gate had ever run now boot on a real TPM 2.0
(swtpm): attestation, the root measured into PCR 15 before the LUKS2 token unlock and capped after it
(argonaut architecture note 005), and `veritysetup open` with a read-only mount of the verified root.
The board's first attestation found that a lowercase PCR baseline had never matched. Suite 1056 /
1051. Harness 180, aarch64 boot gate 205.

### Added — the data volume's key goes to this root, once per boot

argonaut's note 005 (the CVE-2026-32606 class) leaves this to kybernet. A key sealed to PCR 7 + 11
alone is released to any root that boots under the same signed kernel. With `luks_enabled`, phase 6c
now does three things in order:

1. It extends PCR 15 with SHA-256 of the verified root hash's 32 bytes.
2. It opens the volume with its token only: `cryptsetup open --type luks2 --token-only --token-id 0
   --tries 1`, with no passphrase fallback.
3. It extends PCR 15 with SHA-256 of `kybernet: data volume unlocked`, whatever the unlock did.

A token enrolled to PCR 7 + 15 is then released only to the root whose hash the config pins, and only
before the cap, so nothing started later in the same boot can unseal it again. To enrol one, compute
PCR 15 as SHA-256(32 zero bytes ‖ measurement) and give it to `systemd-cryptenroll
--tpm2-pcrs=7+15:sha256=<that>`. `test_edge_measure_and_mount_keys` carries a worked vector.

Each refusal names its reason, because each has a different fix: no `luks_device`, a root that did not
verify, no TPM, a measurement that failed, a TPM that released no key, or a cap that did not land.

⚠ **`luks_enabled: true` now refuses a boot.** Until 1.10.1 it logged "unlock deferred to hardware" and
booted on, so a board that demanded LUKS ran without it. It still defaults to 0 (standing rule 19).

⚠ **What is measured is the hash the config pins, not the disk.** So the key is only as safe as the
refusal of a root that failed `verify`, and the TPM board boots the board's own hash over a corrupted
root to hold that refusal.

### Added — the verified root, opened and mounted read-only

With `root_mount`, after `veritysetup verify`, phase 6c opens the root as the dm-verity target
`verified-root` and mounts it read-only at that path. From then on dm-verity checks every block on
every read, which a verify at boot cannot. It opens with the kernel's default, where a corrupted block
reads as EIO, and not with argonaut's `--restart-on-corruption`, which reboots on one bad block and
boots back into it. A root that failed `verify` and was allowed on (`readonly_rootfs: false`) is still
mounted through the target, because a read that checks every block is strictly safer than one that
checks none. With `readonly_rootfs: true` a failed open or mount refuses.

Three new edge keys, each validated at load (standing rule 19):

| Key | Default | Accepts |
|---|---|---|
| `root_mount` | unset, which is verify only | an absolute path of 2..255 bytes of `[A-Za-z0-9/_.-]`, no `..`, with the verity triple |
| `root_fstype` | `ext4` | 1..16 bytes of `[a-z0-9]` |
| `luks_name` | `agnos-data` | argonaut's `validate_mapper_name`: 1..32 bytes of `[A-Za-z0-9_-]`, not starting `-` |

Every command runs under argonaut's `run_safe_cmd_timeout` (standing rule 17), bounded by its own limit
and by what `max_boot_ms` leaves: 10 s for a PCR extend, 30 s for an open. kybernet loads no modules,
so dm-verity and dm-crypt must be built in or loaded before it starts.

Newly live in PID 1, by the DCE list: sigil's `sha256` and `sha256_hex`, and argonaut's
`validate_mapper_name`. None of them can exit. `sha256` takes a lane through `cbank()`, whose exit-70
refusal was already in the link, and single-threaded PID 1 cannot reach it.

### Fixed — a lowercase PCR baseline never matched

`_eb_compare_pcrs` compared with `str_eq`. tpm2_pcrread prints uppercase hex and sigil keeps it as
printed, while a baseline is usually written the way sha256sum prints it, lowercase. So from 1.5.7 to
1.10.1 the right baseline reported MISMATCH. The compare is report-only, so no board refused, but every
board configured that way reported drift it did not have. `edge_hex_eq` ignores case. The unit test had
fed lowercase on both sides (standing rule 46).

### Gates

**The TPM board**, a new pass in `qemu/boot-test.sh`, x86 only. swtpm, the TPM 2.0 emulator libvirt
uses, sits behind QEMU's `tpm-tis` device. The LUKS2 volume is real, with a token systemd-cryptenroll
enrolls, and dm-crypt and dm-verity are the booted kernel's own modules. The pre-init fixture loads
them with `finit_module` before kybernet starts. Five boots:

| Boot | What it must show |
|---|---|
| measure | the firmware's PCR 7, from sysfs. The token is enrolled to it and to the PCR 15 the gate computes on its own |
| the board | baselines MATCH; verified, mounted read-only (a write fails), measured, unlocked and capped; PCR 15 exactly the enrolled value extended by the cap; and from inside, after the cap, a second unseal fails |
| a swapped root | valid against its own hash: verified and measured, then no key, and the boot refused |
| an unverified root | the board's own hash over a corrupted root: refused before anything is measured |
| a corrupted root, allowed on | EIO from the corrupted block, and the other block still reads |

⚠ **It boots with 1 GiB.** The board's initrd unpacks to 48 MB (libsystemd-shared, libcrypto, gnutls).
At the harness's usual 512 MB, 5 of 6 boots logged `Initramfs unpacking failed: write error` and ran on
a partial tree with the image's own config. That first looked like a config overlay that did not apply.
At 1 GiB, 0 of 6 failed, and every TPM boot checks for the line.

CI installs swtpm, swtpm-tools, tpm2-tools, systemd-cryptsetup, e2fsprogs and kmod, and `HARNESS_STRICT=1`
fails the run without them. The runner's azure kernel, 7.0.0-1019, was checked from its package:
dm-crypt and dm-verity are zstd modules under `CONFIG_MODULE_DECOMPRESS=y`, and tpm_tis is built in.
Ubuntu confines swtpm with AppArmor. The profile's `user-tmp` abstraction covers the owner-held `/tmp`
directory the pass works in, but a docker replay cannot run AppArmor, so CI's run is the first check of
that. A swtpm that does not start is reported as an environment failure, not as missing markers
(standing rule 50). Replaying every `ci.yml` step in `ubuntu:26.04`, booting the azure kernel with its
modules package and `depmod` run as a runner has them, passed 23 of 23 steps, the TPM pass 31 of 31.

Defects injected, each in its own tree, through the whole harness:

| Defect injected | What went red |
|---|---|
| No cap after the unlock | PCR 15 was not the cap's value, and the second unseal from inside succeeded |
| No measurement before the unlock | the TPM released no key, so the board refused |
| The root hash's 64 hex characters measured, not its 32 bytes | the same: no key, and refused |
| A refused unlock not refused | the swapped root booted on and logged `data volume unlocked` |
| An unverified root allowed to unlock | the board's own hash over a corrupted root got the key |
| Opened with argonaut's `--restart-on-corruption` | the corrupted read rebooted the board, so `hello.txt` never read EIO |
| Baselines compared by case again | `all configured PCR baselines MATCH` |
| Mounted without `MS_RDONLY` | the kernel refuses a read-write mount of a verity target, so the board refused |
| The raw root device mounted instead of the target | the mount failed while dm-verity held the device, so the board refused |

The last two went red because the kernel refused before kybernet's own check could. `kyb-ro-write`,
which writes into the mounted root, never got a chance to fail: it holds the property itself, whatever
the mechanism, and no defect tried here got past the kernel to reach it.

The aarch64 boot gate passes all 205 properties with the changed pre-init and service fixtures, but it
boots no TPM, so the new code runs there ungated (roadmap 1.11.1). `kyb-svc-fixture read <path>`
prints a file's first line, which is how the board reads its PCRs from sysfs and its root from inside.

The bench gate ran at load 13, mostly another project's work on the box, and flagged nothing:
`_calibration` read 117 ns against the 264 of 1.10.1's row, which was recorded at load 16. No
benchmark touches the edge path.

### Binary

| Arch | 1.10.1 | 1.11.0 |
|---|---:|---:|
| x86_64 | 1,123,576 | 1,129,392 |
| aarch64 | 2,663,264 | 2,730,520 |
| agnos-init x86_64 | 565,608 | 565,608 |
| agnos-init aarch64 | 2,592,832 | 2,592,832 |

Both arches gained the same 7,440 bytes of code and 1,720 of data. On aarch64 that moved the data
segment across a 64 KiB boundary (`0x210000` → `0x220000`), which is the rest of its +67,256.

---

## [1.10.1] — 2026-11-02

**The reactor spends nothing.** Reloads stopped costing PID 1's arena at 1.10.0, which is what made the
rest visible: every other event still took from an arena that is never reset. argonaut 1.19.0 ends
that on its side and kybernet on its own, and both boot gates now require it. The x86 boot budget no
longer fails on host contention. Suite 1021 / 1016. Harness 149, aarch64 boot gate 205.

### Corrected — 1.10.0's figures

⚠ 1.10.0 said a failed health probe cost 344 bytes and a restart about 850. Those were totals for a
tick and for an event's whole run of handlers, read off one log, and the first was wrong in the way
that mattered: **a passing probe paid too.** Measured per handler, on a real reactor pass:

| Event | Cost | Whose |
|---|---:|---|
| A health probe, pass or fail | 48 B | argonaut |
| A service exit | 384 B | argonaut |
| A watchdog kill | 168 B | argonaut |
| A state change | a builder | argonaut |
| A restart | 136 B, plus those | kybernet |

A healthy service probed every 5 s cost 830 KB a day, for the life of the system.

### Changed — argonaut 1.18.0 → 1.19.0

Moved on the user's tag, `12bf004`, read against every call site. libro, sigil and agnostik do not move.

- **A health tick, an exit, a watchdog kill, a stop and a restart allocate nothing** past their first
  event, and `argonaut_init_new` sizes everything they reuse from the service count, so nothing in
  the reactor grows with timing.
- ⚠ **Breaking for a consumer that keeps a result.** `init_poll_health`, `init_reap_services` and
  `init_enforce_watchdog` now reuse what they return until the next call. kybernet consumes each at
  once. What it keeps across calls is `_rq_name`, a name cstr, and that lives in the service definition.
- **A NUL in an env file value is refused** (exit 126), which closes the one refusal 1.10.0 lost when
  it moved `env_files` onto argonaut's loader. `test_svc_config_env_files` asserts it.

### Fixed — a restart rebuilt a string it already had

`create_service_cgroup` built the slice path with a `str_builder` on every call, 136 bytes per restart.
It is kept with the other cgroup paths now, and a cache reset forgets it (standing rule 8).

### Fixed — the x86 boot budget read the host

One tree spanned 561 to 1,333 ms at load 20 from other work on the box, and failed a budget kybernet was
not near: 531 ms against 1.9.0's 526 on one image. The stamps are the host's, and contention only adds
time, so a boot over budget now takes up to two more and the best one counts, which is what the bench
gate does. A boot under budget still costs one boot, and the budget stays at 1,200 ms. A real 800 ms
slowdown read 1,367, 1,363 and 1,363 and stayed red. A first boot forced over budget recovered on the
second, at 561 ms.

### Gates

Both boot gates now require that **the last exit, failed probe and restart each spend nothing**, with
16 bytes allowed for an audit action box new to that event. In loop mode only, each reactor handler
reports what it took from the arena.

⚠ **The first version of this gate was wrong, and aarch64 found it twice.** It let a handler's first line
stand for all its lazy setup, which held on x86. Under TCG the first health tick saw no failure, so the
second tick paid for the first failure's strings, and the gate read 344 bytes as a leak. So it became
"the last event": a leak spends on every event, so it spends on the last one, and lazy setup spends
early, so it cannot. That then read 48 bytes on a last failed probe, one pool slot, because TCG's last
tick happened to have the most probes due. That was the code's defect and not the gate's: a pool that
grows with timing cannot be told from a leak. argonaut now sizes them at init.

| Defect injected | What went red |
|---|---|
| The slice path rebuilt per restart | the last restart: 136 bytes |
| A probe result fresh per tick (argonaut) | the last failed probe: 96 bytes, on x86 and on aarch64 |
| A reap pair fresh per exit (argonaut) | the last exit: 32 bytes |

The bench gate ran at load 16 from other work on the box, twice the recorded pace, and history flagged
11 benchmarks. The same-machine A/B against 1.10.0 cleared all 11, at -1 % to +7 %, including
`emerg_cred_parse`, the one whose code changed at 1.10.0 (+4 %). The row this records is a loaded one.

### Binary

| Arch | 1.10.0 | 1.10.1 |
|---|---:|---:|
| x86_64 | 1,118,744 | 1,123,576 |
| aarch64 | 2,662,560 | 2,663,264 |
| agnos-init x86_64 | 565,032 | 565,608 |
| agnos-init aarch64 | 2,526,736 | 2,592,832 |

⚠ The x86 kybernet (+4,832) and aarch64 agnos-init (+66,096) are mostly alignment. Their code grew about
3 KB, enough to cross a boundary, so the data segment moved up a whole 4 KiB or 64 KiB. agnos-init is
not linked into PID 1: it moved because the deps it compiles did.

---

## [1.10.0] — 2026-11-01

**The service config surface, and a reload that spends nothing.** A SIGHUP now costs PID 1's arena
exactly zero bytes once its two generations exist. `env_files` moved onto argonaut's loader, read at
each start. `start_timeout_ms` and `required_for_modes` are new keys. `socket_activation` and
`log_config` did not get keys, because nothing would read them. Suite 1015 / 1010. Harness 145, aarch64
boot gate 201.

### Fixed — a reload spends nothing

1.9.0 moved the parse out of the arena PID 1 never resets and left 574 to 1,476 bytes a SIGHUP around
it. Past the two reloads that build the generations, `reload_config` now spends none: the reactor pass
of both harnesses requires exactly 0 of it, read on the way into and out of the function, on ten
reloads out of twelve, and the configs it reloads now carry an edge block with baselines. The roadmap's
figures came from a config with no edge block, so they understated an edge board.

Everything a reload keeps has the parse tree's lifetime, so it goes where the tree goes, through
`cfg_keep()`:

| What it was | Now |
|---|---|
| A new `ArgonautConfig` and edge block per reload | `cfg_reload_config`, in the generation, filled from one default built once |
| A new default config per SIGHUP with no config file | `cfg_reload_defaults`, the same one |
| `emergency.cred`'s copy and its view | `str_new_a` / `str_clone_a` into the generation |
| `expected_pcrs` and the `pcr_bindings` check, a vec each | `vec_new_a` / `vec_push_a` into the generation |
| `_emerg_field`, 16 bytes per field, several parses per reload | A view in the caller's buffer |
| `emerg_cred_describe`, a builder and a Str per call | A cstr in one fixed buffer |
| `_u64_str`, 24 bytes per call | One fixed buffer, also on the reap and shutdown paths |

⚠ **The last one was found by the test, not by reading.** `test_reload_spends_nothing` walks the whole
keep list forty times and came back 48 bytes a reload short of zero with every listed site fixed. It
was `str_starts_with(p, "/dev/")` in `edge_device_path_ok`: a literal handed to a `Str` parameter is
boxed in the arena, 16 bytes per device path, and the call site shows nothing. It is `memeq` now.

⚠ **`_u64_str` and `emerg_cred_describe` now return storage that lasts until the next call.** Every
caller hands the result straight to `klog2`, and no two calls share an expression.

Between reloads the arena still moves, by a failed health probe and by a restart. Idle ticks add
nothing, which is what made that visible (roadmap, 1.10.1).

### Changed — `env_files` are read at each start, by argonaut

From 1.7.5 kybernet read them at config load and merged them into `environment`, because argonaut did
not read them at all. argonaut 1.17.0 does, at spawn, and that is the right time:

- A file a oneshot writes for a later service exists at its start and not at config load, and so does
  anything on a filesystem mounted after phase 6. Read at load, that service was refused.
- An edit reaches the next restart. The roadmap said the next reload, but a reload never re-reads
  services, so it was the next boot.
- The bytes are parsed in the forked child, so a malformed file cannot fault PID 1, and a value a
  service keeps secret no longer stays in an arena that is never reset.
- The parent opens and fstats each file on every start, which allocates nothing, and refuses a FIFO
  without blocking.

⚠ **What moved with it.** A missing, oversized or non-regular file now fails that service's start, not
the load, so the service stays registered. A bad variable name exits the child 126 before exec. A
command health check is a spawn too, so it reads the files on every probe, and one it cannot read
fails the check. The load still refuses what cannot depend on a file: a non-array, a non-string, a
relative path, a path over 4,095 bytes, a NUL.

⚠ **One refusal did not survive.** kybernet refused a NUL in a value and argonaut's loader does not, so
execve stops at it and the service gets part of the value (roadmap, Gated). A value of that shape in a
text file is unusual, and fixing it takes an argonaut tag, so it did not hold this release.

### Added — `start_timeout_ms`

A top-level key for argonaut's oneshot and forking start timeout. Wanted, because argonaut 1.16.1's
90 s kills a oneshot that legitimately runs longer, and nothing could say so. It is 1,000..3,600,000
ms, refused, never clamped, and strict about type: a quoted number is rejected, not read as absent. 0
or no key is the 90 s default, and removing the key on a reload restores it.

A rejected value leaves what is in force standing: the default at boot, the running value on a reload.
The floor catches a value written in seconds, which would kill every oneshot in milliseconds.

⚠ **It is one value for the whole board, and the wait blocks PID 1.** argonaut holds it in a global,
because `ServiceDefinition` has no slot for it. At phase 8 nothing else starts until the wait ends, and
on a restart inside the reactor nothing is reaped and no signal is handled, shutdown included. So
raising it for one slow oneshot raises every oneshot's and forking service's worst case. `type:
notify` waits without blocking.

### Added — `required_for_modes`

`"required_for_modes": ["server", "desktop"]` names the boot modes a service runs in, so one config can
serve boards of different modes. No key means every mode, as before. argonaut stores the field and
reads it nowhere that decides a start, so `cfg_services_for_mode` is the reader. A service left out is
not registered, so it owns no cgroup, probe or restart, and the log says so. A `depends_on` naming it
takes the existing path for a name this boot does not have: a warning, and an ordering edge that goes
nowhere. An unknown mode and an empty list refuse the service, since each would otherwise be a service
that silently never starts.

### Not done — `socket_activation` and `log_config`

The roadmap asked for keys. Neither has a setter or a reader in argonaut, so a key would be the
"parsed and never consulted" defect this repo has found three times. Nothing creates or passes a
socket, no AGNOS service reads `LISTEN_FDS` (daimon's fd-3 note is a comment), and `LISTEN_PID` needs
the child's pid in an envp that is built before `kyb_pre_exec` runs. A service's stdout and stderr go
to `/dev/null`, so there is nothing to rotate. Both moved to Gated, each with what would open it,
matching argonaut's own roadmap.

### Gates

Six services in both harnesses. `kyb-envgen` writes the env file `kyb-env-late` starts with, which is
the property a read at load could not have. `kyb-env-gone` and `kyb-env-bad` fail their starts and
report nothing from inside. `kyb-mode-in` and `kyb-mode-out` name this boot's mode and another. A sixth
pass boots a config of its own with `start_timeout_ms: 2000`, because the floor is a second and in pass
1's config it would cut slow fixtures short and spend the boot budget: a ten-minute oneshot must fail,
its control must finish, and its dependent must be skipped. `kyb-hup` now rotates a valid timeout
against a rejected one and asserts the valid one stands.

Each new check was shown to fail. In the unit suite, 39 defects: 36 went red at once; two survived
because of the test, and do not now (a vec that never outgrew its first allocation, and an order that
hid a stale tail in a reused buffer); and one was equivalent, which showed a line was redundant, so the
line is gone. On a real boot:

| Defect injected | What went red |
|---|---|
| `start_timeout_ms` not applied | the start-timeout pass: the ten-minute oneshot never fails; and the reactor's timeout check |
| A rejected value replaces the running one | the reactor pass: 90000 120000 90000 120000 |
| A reload's config back in the arena | the zero: 464 bytes a reload |
| `_u64_str` back in the arena | the zero: 48 bytes a reload |
| The boot-mode filter removed | `services parsed`, `removed service cgroups`, and `kyb-mode-out` started on a recovery board |
| An env file checked at load again | `kyb-env-late` refused, and `kyb-env-gone` never reaches its start |

A PID 1 built with `CYRIUS_POISON` passed the full x86 harness, 145 of 145. With the commit removed on
that build, ten of eleven reloads read the fill through the old config and reported a `boot_mode`
change nobody made, so the poison does reach the config that now lives in a generation.

The x86 boot span did not move for code. Interleaved on one box with one image, 1.9.0 and 1.10.0 read
526 and 531 ms at the median. The five new services take it to about 640 ms against the 1,200 ms
budget. ⚠ One run of the final tree read 1,333 ms and failed that budget, at load 20 from other work on
the box, and the next read 738. The budget stays (roadmap, 1.10.1).

The bench gate found no regression of 15% or more, on a quiet box, so this row also replaces the loaded
one 1.9.0 recorded (`_calibration` 266 → 129 ns).

### Fixed — two ways the harness could report the wrong thing

⚠ **`qemu/boot-test.sh` could fail on a line that was present.** Every property was `echo "$OUT" |
grep -q`, and under `pipefail` a `grep -q` that exits at its first match leaves an `echo` still writing
to take SIGPIPE, so the pipeline fails. Idle it never showed: 0 misses in 600 on the reactor log.
Under CPU contention it missed 7 and 3 in 200, and never for a match at the log's very end. The boot
mutations are what caught it: three of the six runs also failed unrelated notify and restart
properties, and one failed text on a line another check had just matched, which no race in the guest
can do. All 99 sites are `grep -q ... <<< "$OUT"`, which missed 0 in 600 under the same load. This has
been able to fail on any busy machine, CI included, since a capture passed one stdio buffer.

A `timeout` capture also ended the run. Pass 6's hang, which is its failure mode, exited 124 through
`set -e`, so a key that did nothing printed no failure of its own and skipped the edge and auth
passes. Pass 6 and the quiet pass now survive it (standing rule 40).

### Binary

| Arch | 1.9.0 | 1.10.0 |
|---|---|---|
| x86_64 | 1,114,200 | 1,118,744 |
| aarch64 | 2,662,120 | 2,662,560 |

agnos-init is byte-identical on both arches.

---

## [1.9.0] — 2026-11-01

**What PID 1 pays.** A SIGHUP stops leaking its parse tree, an emergency login stops leaving
its KDF memory resident, and `strlen` loses its benchmark exemption. Two of the roadmap's five
items turned out to belong to deps and moved to Gated. Suite 932 / 927. Harness 130, aarch64 boot
gate 184.

### Fixed — a reload no longer costs its config

Every SIGHUP parsed the config into the arena PID 1 never resets, for the life of the system:
54,580 bytes per reload on the x86 harness's 23,076-byte config. It now adds 1,476 bytes, measured
across twelve reloads, and 1,474 on aarch64. What remains is allocated around the parse, not by it:
574 bytes with no credential configured (roadmap, 1.10.0).

The roadmap's plan was to parse into a region and reset it once the scalars and credential were
copied out. That plan had a hole: the tree does not end with the load. `g_emerg_hash` can point
straight into it, and so can the edge device globals, the baselines and `pcr_bindings`, and
`reload_config` compares the old credential with the new one after loading. A reset there is a
use-after-free in PID 1, and copying means listing every such pointer now and remembering every
new one.

So there are two generations (`cfg_reload_parse`, `svc_config.cyr`). A reload resets the one that
is not live and parses into it, and it goes live at `cfg_reload_commit`, once the load has replaced
every pointer. The previous tree survives for the compare, a refused reload touches nothing, and
nothing is copied. Memory is bounded by two trees, about 2 MiB at the 256 KiB config limit. Every
path through the load that replaces a pointer reaches the commit, and an absent file, which replaces
none, does not.

⚠ **The new constraint is in standing rule 30.** A global pointing into a tree must be replaced on
every load, even when the key is absent. One set only when the key is present dangles two reloads
later. Every current one is replaced; 1.10.0's new keys have to be.

### Fixed — an emergency login no longer keeps its memory

`kyb_verify_emergency_auth`'s Argon2id arm took its working memory from `alloc()`, so a
verification left up to 64 MiB of touched pages resident for the life of the system. argonaut 1.16.2
already verifies the same record on a private mapping it unmaps before the verdict. kybernet now
delegates, and `_emerg_verify_argon2id` is gone. A verification moves PID 1's arena by nothing, and
the suite asserts that, with the mapping gone and at least 19 MiB of peak.

⚠ **That makes two classifiers one contract.** kybernet decides a record is usable at load and
argonaut decides again at the prompt, so a record only kybernet accepts is a correct password denied,
and a failed authentication halts. They were written apart and look alike, which proves nothing, so
`test_emerg_classifiers_agree` compares them on 8,064 records at and around every bound, plus legacy
digests and malformed shapes. No disagreement was found. Moving any one of ten bounds on kybernet's
side turns it red.

### Changed — `strlen(52 chars)` is gated again

Sweeping a literal through 16 byte offsets, run interleaved on one core, the old bench read 24-39 ns
with a period of 8 bytes, 62% apart, and one fed `_bench_aligned` reads 24-26. So it left
`LAYOUT_SENSITIVE`, and `is_mounted` is the only exempt benchmark.

⚠ A first sweep read 60 ns at three offsets, which looked like a second cause. It was contention on
that core: the same layouts read 27-28 when re-measured one process at a time, and the buffer's
cache-line offset, which changes per process, makes no difference. A min of 36 samples did not rule
that out, because one contended run covers them all. Repeat a surprising row before explaining it.

The gate held up at the cut: the box ran at twice its recorded pace, history flagged 15 benchmarks,
`strlen` among them, and the same-machine A/B against 1.8.3 cleared all 15.

### Added — the first gate that runs a reload

⚠ **Nothing had ever executed `reload_config`, on either arch, in any release.** `grep -rn SIGHUP
qemu/` found one comment. A change that makes a reset in this path a use-after-free could not ship on
that, so `kyb-hup` is a new service in the reactor pass of both harnesses: it sends PID 1 twelve
SIGHUPs, 300 ms apart.

⚠ **Its first version was not enough.** The config had no credential, so the one read the two
generations exist to protect had never run, and with identical configs a stale pointer reads the
same bytes as a fresh one. `kyb-hup` now swaps between two configs that differ only in the
credential's tag. The gate asserts at least 5 reloads, one commit per reload, the credential seen to
change, and no more than 8 KiB of arena per reload. Each was shown to fail:

| Defect injected | What went red |
|---|---|
| The reload parses into PID 1's arena again | the arena ceiling: 54,580 bytes per reload |
| `cfg_reload_commit` removed from the load | 0 commits for 12 reloads, and the credential seen to change once, because the next parse overwrote the "old" record with the new one |

The suite's half, `test_config_reload_generations`, goes red on a commit that does not flip, on no
reset, and on a parse into the default arena. A PID 1 built with `CYRIUS_POISON`, which checks a reset
arena's blocks for overruns and fills them, ran all 130 properties green. With the commit removed as
well, the credential read as changed on all 12 reloads instead of 1, which shows the fill was real.

The floors sit well under twelve because SIGHUPs sent before the reactor starts coalesce, and when
that happens depends on the machine (standing rule 36). Both arches run all twelve here.

### Dependencies

Nothing moved. Two items are now gated on a dep and were filed there, uncommitted:

- **bayan's Unicode tables**, in sigil's `docs/development/issues/`. sigil's fix is necessary and not
  sufficient: `lib/bayan.cyr` also arrives through `dist/agnostik.cyr` and kybernet's own JSON use.
- **The entropy wait**, in libro's `docs/development/issues/`. `uuid_v4`'s comment says a predictable
  id makes the chain forgeable, and whether that is so is libro's call, not kybernet's.

### Binary

| | 1.8.3 | 1.9.0 | |
|---|---:|---:|---:|
| `kybernet` x86_64 | 1,114,096 | 1,114,200 | +104 |
| `kybernet-aarch64` | 2,662,000 | 2,662,120 | +120 |

---

## [1.8.3] — 2026-11-01

**The gates measure the code.** The roadmap's four 1.8.3 items. Three benchmarks that looked
alike turned out to have three different causes, and one roadmap diagnosis was wrong. Suite
910 / 905. Harness 126, aarch64 boot gate 180. The production binaries are the same size.

### Fixed — what moved the benchmarks

Each was measured by sweeping placement and by running one binary repeatedly, on one machine.

| Benchmark | Cause, as measured | Fix | Spread before → after |
|---|---|---|---:|
| `_calibration` | Its code address. The same instructions, shifted only by NOPs, read about 114 or about 130 ns by the loop's offset in its cache line. 1.8.1's binary had it at offset 52 (116 ns) and 1.8.2's at 16 (130 ns) | Moved above `src/bench.cyr`'s module includes. Code is laid out in source order, so kybernet's changes can no longer shift it | moved between bands → one address across 8 padded builds |
| `agent_config(new+get+set)` | Its name literal's alignment: 120-122 or 132-137 ns, period 8 bytes | `_bench_aligned` feeds it an 8-byte-aligned copy | 14% → 3% |
| `hashmap(3 set+4 get/has)` | **Not layout.** The stdlib draws a hash seed per process, which decides which keys collide: 16 runs of one binary spanned 1,066-1,367 ns | The bench fixes `_hm_seed` before anything hashes | 28% → 2% across processes, 26% → 3% across literal placement |

⚠ **The roadmap's diagnosis of `hashmap` was wrong.** The 1.7.7 experiment saw it move when an
unused literal changed the build, and read that as layout; each run had simply drawn a new seed. Had
it been exempted as the roadmap offered, the exemption would have rested on a false reason.

The history comparison stays. On CI it is the cheap trigger for the same-machine A/B, and on the
dev box it is a same-machine check. A dep or toolchain bump can still move `_calibration`.

### Changed

- **`test_boot_stage_results` no longer reads the host's `/dev/console`.** The stage is
  `_stage_device_mgr_at(path)`, and the suite drives it with a path it controls, which also covers
  its failure arm for the first time. The suite passes in a container started without a TTY, and the
  harnesses still run the real path.
- **The built-in collision check and the `depends_on` check moved from `load_config` to
  `src/lib/svc_config.cyr`** as `cfg_merge_services` and `cfg_warn_missing_depends`, comments and log
  strings verbatim. No gate reached the collision check: the harnesses boot `recovery`, which has no
  built-ins, and `src/test.cyr` cannot reach `load_config` (standing rule 34). The new
  `test_config_merge_services` runs both, and the embedded-NUL `depends_on` case 1.8.2 described.
- **Tests:** +8 assertions.

| Mutation | Result |
|---|---|
| The name check compares by cstr again | 1 assertion red: the embedded-NUL target |
| Collisions ignored | 3 red |
| `depends_on` stops checking built-ins | 1 red |
| The stage ignores the console path | 1 red |

### Roadmapped

`strlen(52 chars)` has `agent_config`'s cause, as the sweep shows, so it can likely lose its
`LAYOUT_SENSITIVE` exemption. That is under 1.9.0.

### Release gates

| Gate | Result |
|---|---|
| `scripts/verify-lock.sh` | **OK on a scratch commit of this tree** |
| `rm -rf lib cyrius.lock && cyrius deps && cyrius deps --verify` | 84 verified, 0 failed, 5 commit pins |
| builds, `CYRIUS_DCE=1` | kybernet x86_64 **1,114,096 B**, aarch64 **2,662,000 B**; agnos-init **565,032 B** and **2,526,736 B**, all unchanged in size |
| `cyrius fmt --check` / `cyrius lint` / `cyrius vet` | clean / 0 warnings, 0 untracked deferrals / 0 untrusted, 0 missing |
| `cyrius test src/test.cyr` | **910 passed, 0 failed**, and the same in `ubuntu:26.04` with no TTY and no `/dev/console` |
| `scripts/aarch64-exec-gate.sh` | **905** assertions, 0 failed (floor 905); 5 syscall probes ok; declared-broken list empty |
| `scripts/bench-history.sh` | 56 benchmarks, **no regression ≥ 15%**, nothing flagged. Calibration 134 → 126 ns/op, the one-time move to its new address |
| `qemu/boot-test.sh` (KVM, `HARNESS_STRICT=1`) | **OK**, 126 properties; kybernet span 518 ms |
| `qemu/boot-test-aarch64.sh` (TCG, `HARNESS_STRICT=1`) | **OK**, 180 properties; CRNG seeded at 2.16 s, after phase 1 at 1.21 s |
| sibling-free reproduction | a copy with no siblings and an **empty dep cache** clones every tag and reproduces a byte-identical lock and byte-identical binaries on both arches, agnos-init included |
| `ci.yml` replayed in `ubuntu:26.04` | **23 of 23 steps green**, with tags in the checkout: x86 harness 126 on the 7.0 azure kernel, aarch64 180 on QEMU 10.2, suite 910 / 905 |

## [1.8.2] — 2026-11-01

**The build's known warnings are gone, and no behaviour was meant to change.** The roadmap's four
1.8.2 items. Suite 902 / 897. Harness 126, aarch64 boot gate 180. kybernet is the same size on
x86_64 and 8 bytes smaller on aarch64.

### Changed

- **`json_v_obj_get` → `bayan_json_v_obj_get_by_cstr`,** 21 call sites. The alias was a one-line
  forward to that function, and all 54 calls of the `_cfg_*` helpers that take a key pass a
  literal, so it is the same lookup. The deprecation warnings go with it.
- **Four `streq(str_data(…))` sites in `src/main.cyr` compare as `Str`,** and the four in
  `src/test.cyr` use `str_eq_cstr`. ⚠ **This was not a live bug.** bayan stores a NUL at every
  value's length, argonaut's default names are literals, and `failed_names` holds the same boxed
  `Str`s. The fix still stands: `str_eq` checks the length first, so these no longer rest on the
  terminator. The one input that behaves differently is a `depends_on` entry with an embedded
  NUL (`"a\u0000b"`), which used to match a service named `a` and is now an unknown dependency.
- **`src/lib/termios.cyr` calls the stdlib's `sys_ioctl`** instead of its own `kyb_ioctl` wrapper,
  which issued the same call. The request numbers and the struct layout stay here: the stdlib has
  `sys_ioctl` but no termios constants. Standing rule 21 now says so.
- **One log line:** `edge boot: reading PCRs` said a baseline compare needs real hardware. That
  compare has run at every edge boot with a TPM since 1.5.7, and it now says a mismatch is
  reported, not enforced.

### Added

- **`test_config_strings_are_cstrs`:** a parsed value is NUL-terminated at its length, plain,
  escaped and empty, and so is every default service name. Every `str_data()` kybernet hands to a
  cstr consumer rests on this: `klog2`, cgroup paths, argonaut's service map. Handed a
  non-terminated view in a scratch copy, it fails. +7 assertions.

### Fixed — comments that said false things

Each was checked against the code before it was rewritten, and history that is true as history
stayed.

- **`handle_notify_msg`'s policy block** said `WATCHDOG=1` and `MAINPID=` are refused. Both have
  been honoured since 1.6.8 and 1.6.10. It also said `READY=1` cannot change state and that there
  is no notify service type; `init_notify_ready` promotes a `notify` service.
- **`src/lib/edge_boot.cyr`** still said one unbounded exec remains. The PCR read has gone through
  `tpm_read_pcr_timeout` since 1.6.16, bounded and status-checked. Its pointers at "Blocked on
  hardware" and "Blocked upstream", sections that no longer exist, name release 1.11.0.
- **`src/lib/seccomp.cyr`** said the aarch64 numbers have never been executed. The aarch64 boot
  gate executes them under TCG.
- **`src/lib/console_io.cyr`** said the stdlib has no poll wrapper; `sys_ppoll` shipped at 6.7.9.
  **`src/lib/emergency_auth.cyr`** pointed at a roadmap item the bounds below it had closed.

### Fixed — the bench gate

1.8.2's first CI run failed the bench gate, so it did not ship, and this is part of 1.8.2. It
flagged `timerspec_new` and `capability_set(new+3push)`, and **neither had changed**: interleaved
against the 1.8.1 tag on one machine they read 17 vs 17 ns and 224 vs 225 ns. Two defects produced
that, and re-recording a baseline fixes neither. Against 1.8.1's rows `timerspec_new` still flags.

- **The history comparison crosses machines.** The rows come from the dev box and the gate ran on
  a GitHub runner, where syscalls were twice as fast and ALU work slower. One scale cannot fit both.
- **`_calibration` moves with binary layout.** The gate's reference was documented as moving only
  with machine conditions. Interleaved on one machine it read 117-120 on 1.8.1's binary and 133-137
  on 1.8.2's. The calibration of 134 in 1.8.2's history rows was mostly that, not the load on the
  host when they were recorded.

**`scripts/bench-history.sh`:** a flag against history is now a question. The gate unpacks the
previous tag, runs both trees in turn on this machine (`AB_ROUNDS`, default 5), and compares them
directly, under the same percent and absolute floors. That needs no reference and no history
row, and a release with no flags pays nothing for it. If it cannot run, the flag stands and the
reason is printed: no tags in the checkout, a base on another cyrius pin, or unresolvable deps.
`ci.yml`'s build job now fetches tags (`fetch-depth: 0`). ⚠ **The A/B cannot span a pin change**, so
a flag on a toolchain bump stays red until someone explains it (standing rule 6).

| Case, in a clone with real tags | Result |
|---|---|
| A baseline row forced low, at CI-sized numbers | flagged, then cleared (229 → 230 ns), exit 0 |
| A real slowdown injected, on a loaded host | history flagged 15; the A/B cleared 14 and confirmed `timerspec_new` at +205%, exit 1 |
| No tags in the checkout | the flag stands, with the reason, exit 1 |
| The base pins another cyrius | the flag stands, with the reason, exit 1 |
| An unknown base tag | the flag stands, with the reason, exit 1 |
| Forced both ways in `ubuntu:26.04`, unprivileged, under `mawk` | a false flag cleared, exit 0; a real slowdown confirmed at +200%, exit 1 |

The history rows stay as recorded: they are a record of what was measured.

### Release gates

| Gate | Result |
|---|---|
| `scripts/verify-lock.sh` | **OK on a scratch commit of this tree** |
| `rm -rf lib cyrius.lock && cyrius deps && cyrius deps --verify` | 84 verified, 0 failed, 5 commit pins |
| builds, `CYRIUS_DCE=1` | kybernet x86_64 **1,114,096 B**, aarch64 **2,662,000 B**; agnos-init **565,032 B** and **2,526,736 B** |
| build warnings | **21 deprecations and 4 `streq` warnings gone.** Left: sigil's 24 byte-identical duplicate fns, the `ResourceLimits` struct twin, the `patra` fold notice |
| `cyrius fmt --check` / `cyrius lint` / `cyrius vet` | clean / 0 warnings, 0 untracked deferrals / 0 untrusted, 0 missing |
| `cyrius test src/test.cyr` | **902 passed, 0 failed** |
| `scripts/aarch64-exec-gate.sh` | **897** assertions, 0 failed (floor 897); 5 syscall probes ok; declared-broken list empty |
| `scripts/bench-history.sh` | 56 benchmarks, **no regression ≥ 15%** on the dev box. On CI it flagged two benchmarks, which is what the section above fixes |
| `qemu/boot-test.sh` (KVM, `HARNESS_STRICT=1`) | **OK**, 126 properties; kybernet span 525 ms, reactor wakeups 24 |
| `qemu/boot-test-aarch64.sh` (TCG, `HARNESS_STRICT=1`) | **OK**, 180 properties; kybernet span 1,738 ms; CRNG seeded at 2.19 s, after phase 1 at 1.24 s |
| sibling-free reproduction | a copy with no siblings and an **empty dep cache** clones every tag and reproduces a byte-identical lock and byte-identical binaries on both arches, agnos-init included |
| `ci.yml` replayed in `ubuntu:26.04` | **23 of 23 steps green**, with tags in the checkout: x86 harness 126 on the 7.0 azure kernel, aarch64 180 on QEMU 10.2, suite 902 / 897. Nothing flagged in that run, so the A/B was forced separately, above |

**Not reached by any gate:** the `str_eq` check for a config service colliding with a built-in. The
harnesses boot `recovery`, which has no built-ins, and `src/test.cyr` cannot reach `load_config`
(standing rule 34). The roadmap has it under 1.8.3.

## [1.8.1] — 2026-11-01

**cyrius 6.7.9 → 6.7.18, and argonaut 1.18.0 / libro 2.11.3 / agnostik 2.0.0 / sigil 3.13.15,
every dep at its latest tag.** The toolchain needed no source change. agnostik 2.0.0's accessor
renames touched seven files. argonaut 1.18.0 now runs `kyb_pre_exec` for command health and
ready checks, and `kyb-hc-conf` is the first fixture to exercise that path. Suite 895 / 890.
Harness 126, aarch64 boot gate 180. ⚠ kybernet is +326,760 B on x86_64, 308 KB of it read-only
Unicode data that DCE cannot remove (roadmap). agnos-init is −1,098,648 B: compaction is back.

### Pins

The user asked for cyrius 6.7.18 and the deps at their latest versions. Unlike 1.8.0 nothing
needed a judgement call: argonaut 1.18.0, libro 2.11.3 and agnostik 2.0.0 all pin 6.7.18, and
libro, argonaut and the fold all carry sigil 3.13.15, the latest tag (which itself pins 6.7.9).
The fold's patra 1.16.6 is libro's pin, byte-identical, and sakshi is 2.5.10.

### Changed

- **`cyrius.cyml`:** `cyrius` `6.7.9` → **`6.7.18`**; `[deps.sigil]` `3.13.12` → **`3.13.15`**,
  `[deps.agnostik]` `1.12.0` → **`2.0.0`**, `[deps.libro]` `2.11.0` → **`2.11.3`**,
  `[deps.argonaut]` `1.16.2` → **`1.18.0`**. The module lists are unchanged.
- **`cyrius.lock`:** regenerated from scratch: 84 entries, 5 commit pins, each matching the
  remote through the GitHub API. `lib/math.cyr` and the seven `lib/unicode/` files are new,
  through bayan's `# Requires`.
- **Accessor renames:** 39 agnostik names at 102 sites in seven `src/` files, by agnostik's
  `scripts/migrate-2.0.0.sh`. Before running it, every old name was checked to be defined only
  by agnostik, and every new name to clash with nothing. Four comments used wildcards the
  whole-word script cannot match (`rlim_*`, `cglim_*`) and were fixed by hand. Both binaries are
  byte-identical across the comment edits.
- **`kyb-hc-conf` (both harnesses):** a sleeping service under `seccomp: basic`, no_new_privs and
  an empty capability set, whose `command` health check is `kyb-svc-fixture status`. Its report
  can come only from the check, and its label is the check's own cgroup, so the gate reads
  confinement and placement from inside the check, and that the check still passes. No fixture
  had used a `command` check before, and argonaut's suite tests a hook of its own, so this is the
  first time `kyb_pre_exec` has run one. With the hook skipping `EXEC_HEALTH_CHECK`, the gate goes
  red on exactly those four assertions.
- **`test_config_json_strictness`:** pins that a duplicate key or a leading-zero number refuses
  the document, with a control. +3 assertions.

### What the toolchain changed underneath

- **⚠ bayan 1.11.1 refuses a duplicate JSON key and a leading-zero number.** Both used to load.
  `/etc/kybernet/config.json` holding either is now "present but unusable" (standing rule 30):
  defaults at boot, loudly, and the running config kept on SIGHUP. **Check a deployed config
  before taking this release.** The log line says `not valid JSON`.
- **⚠ bayan's JSON parser reads through bounds-checked slices.** An index past the input would be
  `exit 134`, a kernel panic in PID 1, where the same input used to fall back to defaults, and the
  compiler emits that call, so no source grep finds it. The real parser was fuzzed on both arches
  with 77,661 documents: every truncation of a config-shaped document, every byte position with 22
  hostile values, 60,000 random corruptions, broken escapes, and nesting at the 256 KiB config
  limit. No trap, no crash, and the same 4,164 accepted on both arches.
- **⚠ The toolchain alone adds 308,488 B.** 1.8.0's source and deps under 6.7.18 measure
  1,095,824 B, the data segment 209 → 493 KB. bayan's markdown parser pulls seven `lib/unicode/`
  table files, bayan reaches this link through sigil-mldsa's `# Requires`, and DCE removes
  functions, not global initializers. libro and argonaut measured the same. The fix is in sigil
  (roadmap).
- **6.7.14 lifted x86 DCE's 4,096-run compaction cap.** agnos-init has 5,124 unreachable fns and
  compacts: 1,663,680 → 565,032 B. That closes the roadmap's last "Waiting on cyrius" item.
- **The changes that alter what already-compiling code computes were audited.** libro and
  argonaut each audited 6.7.10–6.7.18, argonaut against the full migration notes. This tree was
  scanned for every shape they list, with comments and strings stripped, and the 1,554 migration
  bullets were filtered against the 122 stdlib fns kybernet calls directly:

  | Change | Before | kybernet |
  |---|---|---|
  | Narrow fields packed at their width (6.7.10); narrow values narrowed (6.7.13, 6.7.16) | Every value a word | no narrow annotation |
  | `Str` methods on a literal (6.7.14) | Read garbage | no method-call syntax |
  | A constant global no longer re-stored after `var r = f();` (6.7.14) | `f` could overwrite it | `var r = main();` ends each file |
  | Redeclared top-level `var`s warn, then fold (6.7.12, 6.7.16) | Silent | none |
  | A value builtin as a statement is an error (6.7.17) | Compiled | none |
  | aarch64 `sys_dup2(fd, fd)` returns `fd` (6.7.15) | `-EINVAL` | `console.cyr` tests `< 0` |

  Every 1.8.0 shape is still absent too: a lone `!`, typed pointers, slices, `f32`, the exec family.
- Standing rule 1 was re-run under `qemu-aarch64 -strace`: 113, 26 and 7 as a literal and as a
  variable, variable 90/91, 444–446, 1, 60, `SYS_PRCTL`, `sys_setsid`, `SYS_FCNTL` and `SYS_IOCTL`
  each land on the intended call. Rule 2's sizing is unchanged on both arches, and the
  conflicting-enum probe behind 1,500 globals still warns.

### What the deps changed underneath

- **argonaut 1.16.3–1.18.0**, read against every call site:
  - **`kyb_pre_exec` runs for a service's command checks** (1.18.0). A check joins the service's
    cgroup, so it counts against `pids.max`, and takes its policy. ⚠ **A check the policy forbids
    now fails, reads as unhealthy and can trip the watchdog.** It used to run unconfined as root.
  - **Every signal goes through a pidfd** (1.18.0), opened `O_CLOEXEC` per tracked process, so a pid
    reaped elsewhere is never signalled.
  - **`fork_exec_service` applies `svc_def_rlimits` and loads `env_files`** (1.17.0). Neither
    reaches kybernet: it never sets `svc_def_rlimits` (default 0), and its `env_files` key merges
    into `environment` at config load, leaving argonaut's field empty. Rule 14's twin is still
    safe, because `_apply_rlimits` reads by offset.
  - **`fork_exec_service` no longer closes a service's own std fd** (1.16.3, MEDIUM).
  - `notify_try_recv` and `notify_drain` are gone (1.17.0). kybernet never called them.
- **agnostik 2.0.0:** beyond the renames, `SandboxConfig`, `FilesystemRule`, `SecurityContext` and
  `CgroupLimits` grew; kybernet uses their constructors. `_stik_fill_random` stays dead.
  `_stik_alloc_fail` exits 71 and is live from config load, reached only by exhausting the arena,
  which already crashed PID 1.
- **libro 2.11.1–2.11.3 and patra 1.16.1–1.16.6** change only `audit_persist` paths.
- **sigil 3.13.15** is what 1.8.0 deferred. Its `crypto_lane_*` pool adds nine scaffolding fns to
  the argon2 and mldsa profiles; all 23 duplicates and `_sigil_random_fill` were compared body by
  body and match. `_crypto_lane_refuse` exits 70 when every lane is held. It is linked, no kybernet
  path reaches it, and PID 1 is one thread.
- **The DCE list was diffed against 1.8.0's.** The newly live exits are those above, plus
  `_vec_abort`, a refactor of `vec_get`'s existing abort. `_tls_refuse` (`CYRIUS_TARGET_MACOS`) is
  not compiled here.
- **The entropy wait did not move.** The first `init_start_service` on the starved aarch64 boot
  waits about 870 ms (standing rule 51).

### Not changed, roadmapped

`json_v_obj_get` (21) and `streq(str_data(…))` (4) still warn, under their existing items. Two new
items: bayan's Unicode tables, and whether `env_files` should move onto argonaut's loader.

### Release gates

| Gate | Result |
|---|---|
| `scripts/verify-lock.sh` | **OK on a scratch commit of this tree**; it reads HEAD's lock, so it fails in the working tree until this release is committed |
| `rm -rf lib cyrius.lock && cyrius deps && cyrius deps --verify` | 84 verified, 0 failed, 5 commit pins, all matching the remote |
| builds, `CYRIUS_DCE=1` | kybernet x86_64 **1,114,096 B**, aarch64 **2,662,008 B**; agnos-init **565,032 B** and **2,526,736 B** |
| build warnings | sigil's 24 byte-identical duplicate fns; the `ResourceLimits` struct twin; the `patra` fold notice; the 21 deprecations and 4 `streq` warnings. Nothing else new against 6.7.9 |
| `cyrius fmt --check` / `cyrius lint` / `cyrius vet` | clean / 0 warnings, 0 untracked deferrals / 0 untrusted, 0 missing |
| `cyrius test src/test.cyr` | **895 passed, 0 failed** |
| `scripts/aarch64-exec-gate.sh` | **890** assertions, 0 failed (floor 890); 5 syscall probes ok; declared-broken list empty |
| `scripts/bench-history.sh` | 56 benchmarks, **1 flagged, explained**: `cgroup_limits(new+2set+2get)` 41 → 48 ns (+17%). Interleaved over 5 rounds, 37-39 ns on 1.8.0 and on 1.8.0's deps under 6.7.18, 49-52 ns here, so it is agnostik 2.0.0's presence bit and 8 larger bytes, not the toolchain. It runs at config load |
| `qemu/boot-test.sh` (KVM, `HARNESS_STRICT=1`) | **OK**, 126 properties, 26 services; kybernet span 537 ms, reactor wakeups 24 |
| `qemu/boot-test-aarch64.sh` (TCG, `HARNESS_STRICT=1`) | **OK**, 180 properties, 25 services; kybernet span 1,700 ms; CRNG seeded at 2.17 s, after phase 1 at 1.22 s |
| sibling-free reproduction | a copy with no siblings and an **empty dep cache** clones every tag over HTTPS and reproduces a byte-identical lock and byte-identical binaries on both arches, agnos-init included |
| `ci.yml` replayed in `ubuntu:26.04` | **23 of 23 steps green**: x86 harness 126 on the 7.0 azure kernel (span 543 ms), aarch64 180 on QEMU 10.2, suite 895 / 890, bench no regression |

## [1.8.0] — 2026-11-01

**cyrius 6.6.20 → 6.7.9, and argonaut 1.16.2 / libro 2.11.0 / agnostik 1.12.0 / sigil 3.13.12.**
The toolchain bump needed no source change. argonaut 1.16.x changes behaviour on kybernet's
start, restart, health and shutdown paths, each read against the new semantics below, and
the two assertions that pinned its old open emergency-shell default are rewritten. Suite
892 / 887. Harness 121, aarch64 boot gate 175. kybernet is +35,792 B on x86_64 and +134,040 B
on aarch64, nearly all of it the deps.

### Pins

The user asked for cyrius 6.7.9 and for the deps at the versions that pin it. argonaut 1.16.2,
libro 2.11.0 and agnostik 1.12.0 are the latest tags that do. Four sigil tags pin 6.7.9
(3.13.12 to 3.13.15), and sigil moves to **3.13.12**, not the newest of them:

- It is libro 2.11.0's pin and argonaut 1.16.2's, and cyrius dedups both blocks onto
  kybernet's, so 3.13.12 is the sigil both were verified against. argonaut compared its 14
  duplicated `crypto_scratch` functions body by body at that tag.
- 3.13.13 to 3.13.15 fix ChaCha20-Poly1305 and ECDSA on a shared crypto lane and X.509
  nameConstraints, none of which is in kybernet's thin surface, and a subprocess redirect
  when the caller has a std fd closed, which `setup_console` rules out in PID 1.
- 3.13.14 also rewrites `cbank()` into a lane pool, inside the Argon2 path, and nothing here
  has been verified against that.

The folded patra is 1.16.0, libro 2.11.0's pin, and the two files are byte-identical. The
folded sakshi is 2.5.8. agnostik pins nothing kybernet shares.

### Changed

- **`cyrius.cyml`:** `cyrius` `6.6.20` → **`6.7.9`**; `[deps.sigil]` `3.13.10` → **`3.13.12`**,
  `[deps.agnostik]` `1.7.1` → **`1.12.0`**, `[deps.libro]` `2.10.8` → **`2.11.0`**,
  `[deps.argonaut]` `1.15.6` → **`1.16.2`**. The module lists are unchanged.
- **`cyrius.lock`:** regenerated from scratch, because 6.6.20's resolver keeps an old tag's
  `commit` row: 76 entries, 5 commit pins, a `cyrius	6.7.9` trailer. Local `git fetch` could not
  reach the remotes (SSH), so every commit in the lock was compared with the tag's commit
  through the GitHub API, and the reproduction below cloned each tag over HTTPS from an empty
  dep cache.
- **`test_emergency_auth`:** two assertions pinned `emergency_shell_default()` as open, and
  argonaut 1.16.2 closed it, as its release notes said would happen. They now assert the closed
  default (require_auth 1, no credential, every password denied), and the explicit
  `require_auth = 0` arm, which argonaut still grants, keeps its coverage. +2 assertions.
- **`drop_to_emergency`'s header comment** said the default hard-codes `require_auth = 0`. The
  code needed no change: it overwrites both fields from kybernet's own policy.

### What the toolchain changed underneath

- **The 6.7.x language minor compiled kybernet unchanged.** It reserves `trait`, `const`, `true`,
  `false`, `do` and `dyn`, checks every write into a `bool`, type-checks struct arguments,
  arity-checks forward calls, refuses a `: stack` pair stored into one slot, an unmatched `}` at
  module scope and a `for` step assigning an undeclared name. The build prints exactly the
  warnings it printed under 6.6.20, with only the counts and the patra path moved.
- **The changes that alter what already-compiling code computes were audited, because a green
  suite proves nothing about them.** `src/` and `qemu/` were scanned with comments and strings
  stripped:

  | Change | Before | kybernet |
  |---|---|---|
  | A lone `!` (6.7.3) | Silently dropped: `if (!ok)` ran as `if (ok)` | none |
  | Unary `-` / `~` on a constant before an operator and a literal (6.7.9) | `-K + 10` was 15, from 6.6.10 | none. The two `~` sites are `(~TERMIOS_ECHO)`, closed by the parenthesis |
  | `*p` through a narrow `*T` reads and writes the element (6.7.8); a pointer step dies with its operator (6.7.9) | A word, or a leaked step | no typed pointers |
  | A signed slice element reads negative (6.7.8) | Read unsigned | no slices |
  | Writes into `f32` round (6.7.6) | Stored the f64 bits | no `f32` |
  | `println(n)` on an integer name (6.7.6) | Crashed | no `println` of a name |
  | By-value struct arguments are copied where written (6.7.7, 6.7.9) | A later argument's write reached the callee | no struct-typed parameters |
  | The exec family starts children with default signals and an empty mask (6.7.9) | Inherited them | no exec-family call; rule 17 forbids them |

  The deps made the same audit at their own 6.7.9 bumps (libro 2.11.0, argonaut 1.16.0).
- Standing rule 1 was re-run under `qemu-aarch64 -strace`: 113, 26 and 7 as a literal and as a
  variable, variable 90/91, 444–446, 1 and 60 each land on the intended call. Rule 2's sizing
  (global `[4]`/`[16]` 32/128 B apart, local 8/16) is unchanged on both arches, and the
  conflicting-enum probe behind 1,500 globals still warns.
- **x86 DCE compaction is still capped at 4,096 dead-code runs.** kybernet has 3,561 unreachable
  fns (3,346 at 1.7.11) and compacts. agnos-init has 4,484 and does not.
- The toolchain alone moves kybernet +3,568 B on x86_64 and −552 B on aarch64, measured by
  building 1.7.11's source and deps under 6.7.9.

### What the deps changed underneath

- **argonaut 1.16.x**, whose Breaking list was read against every call site:
  - **`init_stop_all` is now an ordered stop**: dependents first, wave by wave, one shared
    budget, worst case `timeout_ms` + 500 ms per wave that needed SIGKILL. `do_shutdown` gets it
    with no code change.
  - **`init_start_service` refuses a STARTING, RUNNING or STOPPING service** instead of forking a
    second copy. Phase 8 starts each service once, and restarts go through
    `init_restart_service`, which stops a live service first.
  - **Oneshot and forking starts time out after 90 s**, which bounds what was an unbounded wait
    in PID 1. A oneshot that needs longer now fails, and kybernet has no key for the override
    (roadmap). No harness fixture reaches the timeout; argonaut's own suite covers it.
  - **Restart counts reset after a 10 s stable run**, so a monthly crash no longer spends a
    lifetime budget.
  - **`last_hc`, `last_notify` and `started_at` are monotonic ms.** kybernet neither reads nor
    writes them: `WATCHDOG=1` goes through argonaut, which stamps its own clock.
  - **`init_poll_health`'s vec is reused until the next call**, and `handle_health_tick` consumes
    it at once.
  - **`run_safe_cmd_timeout` children lead their own process group**, so a timed-out
    `veritysetup` takes its children with it. A key a service defines now suppresses argonaut's
    default or extra-env entry for that key, `NOTIFY_SOCKET` included.
  - **`verify_emergency_auth` gained a v1 Argon2id arm and a strict classifier**: its legacy arm
    takes exactly 64 lowercase hex digits. `_emerg_hex_lower` normalises before the call, so
    kybernet's accepted uppercase digest still verifies. The two verifiers now duplicate each
    other (roadmap).
  - The order around `kyb_pre_exec` in `fork_exec_service` is unchanged.
- **agnostik 1.12.0** is additive here: telemetry and OTLP encoders, +229 dead functions in
  PID 1's link, which is the whole rise in the unreachable count. Two sort comparators went
  live because their address is taken. Its exit-70 `_stik_fill_random` stays dead. 1.9.0 adds
  the bare `restart_policy_parse`, and `svc_config.cyr` already calls
  `argonaut_restart_policy_parse`; the build shows no duplicate. `test_restart_and_seccomp_values_agree`
  and `test_capability_numbers_are_kernel` pass against the values the link uses.
- **libro 2.11.0** changes no libro source. **patra 1.16.0** adds a WAL probe per statement,
  reached only under `audit_persist`.
- **sigil 3.13.12:** the 14 argon2 duplicates of `crypto_scratch` and `_sigil_random_fill` were
  compared body by body in this link and all match, which matters because every call binds to
  the last definition.
- The DCE list was diffed against 1.7.11's. Of 100 newly live functions, none can exit, panic or
  wait on entropy. The only new signal paths are `_sd_stop_wave` and `_init_kill_start_child`,
  the ordered stop and the start timeout. `mldsa65_verify` and `ed25519_verify` stay dead. The
  17 patra functions are link-time reachability from argonaut's persist-aware audit path.
- **The entropy wait did not move.** On the starved aarch64 boot the first
  `init_start_service` still waits about 870 ms: `starting: agnos-init` at about 1.27 s,
  `crng init done` at 2.14 s, then that service's first audit record (standing rule 51).

### Not changed, roadmapped

The 21 `json_v_obj_get` deprecations and four `streq(str_data(…))` warnings stay, under their
existing roadmap items. Three new items: a config key for the 90 s start timeout, the duplicated
Argon2id verifier, and argonaut's architecture note 005, which leaves measuring the verified
root hash into PCR 15 before the LUKS unlock, and capping it after, to kybernet.

### CI: `ubuntu-latest` moved to Ubuntu 26.04

1.8.0's first CI run failed installing `qemu-user-static`, so it did not ship, and these fixes
are part of 1.8.0. The move is what changed: this release touched no install line.

- **`ci.yml`, `release.yml` and the exec gate's hint install `qemu-user`.** 26.04 has no
  `qemu-user-static` package, only a virtual name, and `qemu-user` there is itself the static
  binary, at the `qemu-aarch64` path the gate looks for first. The name exists on 24.04 too, so
  the line no longer depends on what `ubuntu-latest` points at. `release.yml` had the same line
  and would have failed at the tag.
- **`qemu/boot-test.sh` stamps the serial stream with `$EPOCHREALTIME`.** Replaying CI on the new
  image showed the boot budget measuring its own stamper: awk forked `date` once per line, so
  over 203 lines it fell behind the stream. On the same boots the true span was 480-534 ms and the
  gate read 753-863 ms, and on a loaded host up to 1,297 ms, over the 1,200 ms budget with kybernet
  at under half of it. The 7.0 azure kernel is not the cause (821-832 ms against 826-838 ms on
  the Arch kernel in the same container). With a stamp that does not fork, the gate equals the true
  span to the millisecond on 8 of 8 boots. The budget is unchanged, so this is stricter in effect
  (standing rule 37).
- **`ci.yml` was replayed in `ubuntu:26.04`**, every `run:` step verbatim: as an unprivileged user
  with sudo, from a fresh toolchain install and an empty kernel cache, with `/dev/kvm`, booting
  Ubuntu's 7.0 azure kernel. That also exercised what no local gate can: QEMU 10.2, `mawk`, the
  harness's `sudo mknod` staging, and `mkcred.sh`'s generator on OpenSSL 3.5, which the old image's
  OpenSSL 3.0 had always skipped.

### Release gates

| Gate | Result |
|---|---|
| `scripts/verify-lock.sh` | **OK on a scratch commit of this tree**, and a fresh resolve is byte-identical (82 lines). It reads HEAD's lock, so it fails in the working tree until this release is committed: that is the gate working |
| `rm -rf lib cyrius.lock && cyrius deps && cyrius deps --verify` | 76 verified, 0 failed, 5 commit pins, all five matching the remote |
| builds, `CYRIUS_DCE=1` | kybernet x86_64 **787,336 B**, aarch64 **2,109,960 B**; agnos-init **1,663,680 B** and **1,974,688 B**; `e_machine` `0x3e` / `0xb7` |
| build warnings | sigil's 15 byte-identical duplicate fns; the `ResourceLimits` struct twin; the `patra` fold notice; the 21 deprecations and 4 `streq` warnings. Nothing new against 6.6.20 |
| `cyrius fmt --check` / `cyrius lint` / `cyrius vet` | clean / 0 warnings, 0 untracked deferrals / 0 untrusted, 0 missing |
| `cyrius test src/test.cyr` | **892 passed, 0 failed** |
| `scripts/aarch64-exec-gate.sh` | **887** assertions, 0 failed (floor 887); 5 syscall probes ok; declared-broken list empty |
| `scripts/bench-history.sh` | 56 benchmarks, **no regression ≥ 15%**. Calibration 117 → 119 ns/op. `strlen(52 chars)` moved +42%; it is declared layout-sensitive and not gated |
| `qemu/boot-test.sh` (KVM, `HARNESS_STRICT=1`) | **OK**, 121 properties across the five passes; kybernet span 508 ms under the old stamper, reactor wakeups 24, 24 service cgroups removed. The `/dev` node staging step reported SKIPPED locally (no `CAP_MKNOD` without sudo) |
| `qemu/boot-test-aarch64.sh` (TCG, `HARNESS_STRICT=1`) | **OK**, 175 properties, all five passes; kybernet span 1,694 ms; CRNG seeded at 2.14 s, after phase 1 at 1.20 s |
| sibling-free reproduction | a copy with no siblings and an **empty dep cache** clones every tag over HTTPS and reproduces a byte-identical lock and byte-identical binaries on both arches, agnos-init included |
| `ci.yml` replayed in `ubuntu:26.04` | **22 of 23 steps green** on the fixed tree: x86 harness 121 on the 7.0 azure kernel (true span 578 ms), aarch64 175 on QEMU 10.2, suite 892 / 887. **The bench step flapped with the host, not the code:** the same tree flagged 0, 36, 0 and 28 benchmarks across four runs beside another workload (calibration 119 → 274 ns/op). That is the roadmap's saturated-host item. A hosted runner is not shared this way, so this replay says nothing about that step there |

## [1.7.11] — 2026-10-15

**`src/lib/read_whole.cyr` is retired. config.json and the mount table are read with the
stdlib's `file_read_whole_into`.** cyrius 6.6.7 fixed what the 1.7.8 stopgap was for, and
1.7.10 pinned past it. Suite 890 / 885. Harness 121, aarch64 boot gate 175.
The binaries are the same size as 1.7.10, with different bytes; agnos-init is byte-identical.

### Why it could go

1.7.8 kept the stdlib's `file_read_whole` out of PID 1 for two measured defects: a new
64 KiB buffer on every call, in an arena PID 1 never resets, and no ceiling, so /dev/zero
under a memory limit ended in a write through NULL. Both were filed
(`2026-09-23-kybernet-file-read-whole-no-ceiling-unchecked-growth-alloc.md`), and 6.6.7
resolved them. Every allocation is checked, growth clamps to a ceiling, and
`file_read_whole_into(rb, path, max)` reads into a `{ptr, cap}` buffer the caller keeps.
That is the stopgap's own contract.

Measured against the stdlib's code, not its comments (standing rule 46):

- A read that fits the kept buffer allocates nothing.
- A file over the ceiling is refused, never returned as a prefix.
- /dev/zero is refused at the ceiling, having allocated at most twice it.

The suite asserts all three, plus a control: the /dev/zero read must show up in
`_heap_used`, so "allocates nothing" cannot pass by measuring nothing.

### Changed

- **`src/lib/read_whole.cyr` deleted**, with its includes in `main.cyr`, `test.cyr` and
  `bench.cyr`.
- **`load_config`** reads through `file_read_whole_into(&_cfg_rb, path, CFG_MAX_BYTES)`. The
  256 KiB limit is unchanged. The buffer now starts at the stdlib's 4 KiB rather than 16 KiB
  (`CFG_FIRST_CAP` is gone). Once per process, a config over 8 KiB costs about 12 KB more
  arena on the way up (61,444 bytes against 49,154 for the harness's 22,200-byte config),
  and one under 4 KiB costs less (4,097 against 16,385).
- **`cfg_read_class`** maps `-EFBIG`, the stdlib's answer for a file over the ceiling, to
  TOO_BIG. The stopgap answered `ceiling + 1`, and `n > cap` stays TOO_BIG as well, since a
  count past the ceiling can never be a whole read. The stdlib's Errno enum has no EFBIG
  (`io.cyr` writes `0 - 27`), so `mount.cyr` defines `KYB_EFBIG = 27`. That value comes from
  asm-generic and is the same on both arches, and the prefix keeps a later stdlib `EFBIG`
  from colliding.
- **The mount cache** reads through the stdlib too, from `_mount_cache_load_path(path)`,
  which `_mount_cache_load` calls with `/proc/self/mounts`. The path became a parameter so
  the suite can hand it a table over the 1 MiB ceiling (standing rule 34).
  - A table that large is still scanned to the ceiling, with the same log line. The stdlib
    fills the buffer before it reads the byte that proves the file is larger, so the first
    1 MiB is there; a test pins that, since it is behaviour, not contract.
  - The stdlib writes no NUL on that path, and `is_mounted` reads one byte past the data,
    so `mount.cyr` writes the NUL itself.
- One property did not carry over: the stopgap opened with `O_CLOEXEC`, and the stdlib's
  `file_open` passes 0. In PID 1 that changes nothing. The open, the read and the close are
  one synchronous call, in a single-threaded process with no signal handlers, so no fork
  can run while the descriptor exists.

### Tests

The suite goes from 882 / 877 to **890 / 885**. All eight new assertions are
arch-neutral, so both floors rise together (standing rule 49).

- **`test_read_whole`** runs on the stdlib reader (+3). Its ceilings moved to 16 KiB so that
  growth from the 4 KiB start is exercised: 4,096 → 8,192 → 16,384, every byte kept.
  - On `-EFBIG` the buffer holds the first `ceiling` bytes, with `cap` at the ceiling.
  - The /dev/zero cost has a lower bound now (the control) as well as an upper one.
- **`test_cfg_read_class`** (+1): `-EFBIG` classifies TOO_BIG, and its three real-reader
  assertions go through `file_read_whole_into`.
- **`test_mount_table`** (+4):
  - a 1 MiB+ table is scanned to the ceiling;
  - an entry inside it is found;
  - the byte past the data is a NUL that kybernet wrote;
  - the real table is read again afterwards.
  The table is loaded twice, with that byte dirtied in between. A first load grows the
  buffer from zeroed memory, so the byte is 0 whoever writes it; without the second load,
  that assertion could not fail.

Checked by putting each defect back, each in its own copy of the tree:

| Defect | Unit suite |
|---|---|
| the mount reload allocates a new buffer every time | red, 1 failure (4,104 bytes per reload) |
| `cfg_read_class` loses the `-EFBIG` arm | red, 3 |
| `mount.cyr` loses the `-EFBIG` arm (an oversized table scans as empty) | red, 3 |
| `mount.cyr` keeps the prefix but writes no NUL | red, 1 |
| the config limit drops back to 16 KiB | red, 3 |

### Bench

The gate flagged twice, and an A/B showed the code is not the cause. Another workload was
holding all 16 cores (load 9 to 20) throughout.

- **First run:** 15 benchmarks, mostly the allocation-heavy ones at about twice their
  1.7.10 cost (`alloc(4 sizes burst)` 38 → 81 ns, `hashmap` 1,085 → 2,333). Calibration did
  not move (131 → 130), because it measures CPU speed and this was memory contention.
- **Second run:** those 15 came back to within noise of 1.7.10, and a disjoint 5 flagged
  (`memcpy(128 bytes)`, `restart_queue_has_miss8`, `sandbox_basic_service`,
  `seccomp_basic_service+build`, `str_builder(3 segments)`). None of them touches code this
  release changed.
- **The A/B:** the 1.7.10 tree's bench and this one's, run alternately, best of three. Every
  flagged benchmark agreed within 5%: `alloc(4 sizes burst)` 42 / 40, `hashmap` 1,138 /
  1,109, `memcpy` 233 / 232, `seccomp_basic_service+build` 2,722 / 2,743,
  `str_builder(3 segments)` 311 / 319. The largest difference across all 56 was
  `is_mounted` at +3.3%.
- A second A/B, run while the load climbed to 20, swung its own calibration from 181 to
  550 ns inside one side, and is discarded.
- **Third run, once the load fell to about 7:** the gate passed, with no regression of 15%
  or more against the previous run. Against 1.7.10's release run, the calibration-scaled
  deltas have a median of +13% across all 41 comparable benchmarks, uniformly, including
  `memcpy`, which runs stdlib code identical in both releases. That is the calibration loop
  running 11% faster relative to everything else on a host still near load 7 to 17. The
  raw numbers barely moved: `memcpy` 210 → 245, `sandbox_basic_service` 216 → 226,
  `str_builder(3 segments)` 282 → 294.
- **A last interleaved A/B at that load**, best of three, settles it: the median difference
  across 42 benchmarks is **0.0%**, none is 15% slower, and the worst is `is_root` at +9%,
  a bare syscall.

That the gate cannot hold on a saturated host is one roadmap line.

### Release gates

| Gate | Result |
|---|---|
| `scripts/verify-lock.sh` | lock verified against HEAD (`df93cbe`): four manifest tags match, and a fresh resolve is byte-identical (82 lines). This release does not touch the lock |
| `rm -rf lib && cyrius deps && cyrius deps --verify` | 76 verified, 0 failed, 5 commit pins |
| builds, `CYRIUS_DCE=1` | kybernet x86_64 **751,544 B**, aarch64 **1,975,920 B** (both the 1.7.10 sizes, different bytes); agnos-init 1,574,640 B and 1,840,648 B, byte-identical to 1.7.10 |
| `cyrius fmt --check` / `cyrius lint` / `cyrius vet` | clean / 0 warnings, 0 untracked deferrals / 21 deps, 0 untrusted, 0 missing |
| `cyrius test src/test.cyr` | **890 passed, 0 failed** |
| `scripts/aarch64-exec-gate.sh` | **885** assertions, 0 failed (floor 885); 5 syscall probes ok; declared-broken list empty |
| `scripts/bench-history.sh` | flagged on two runs on a saturated host, then **no regression ≥ 15%** on the third. Interleaved A/B against the 1.7.10 tree: median 0.0%, none ≥ 15% (Bench, above). All three runs are recorded in `benches/history.csv` |
| `qemu/boot-test.sh` (KVM, `HARNESS_STRICT=1`) | **OK**, 121 properties across the five passes. kybernet span 888 ms against the 1,200 ms budget at load 20 to 25 (478 ms on a quiet host at 1.7.10); reactor wakeups 24. The `/dev` node staging step reported SKIPPED locally (no `CAP_MKNOD` without sudo) |
| `qemu/boot-test-aarch64.sh` (TCG, `HARNESS_STRICT=1`) | **OK**, 175 properties, all five passes; the 18,290-byte config loads through the stdlib reader; kybernet span 2,277 ms against the 4,000 ms budget at load 20 (1,636 ms at 1.7.10); CRNG seeded at 3.93 s, after phase 1 at 2.90 s |
| sibling-free reproduction | from an archive of the tagged commit plus this entry, with no `../<dep>` siblings: a byte-identical lock, byte-identical binaries on both arches (agnos-init included), and 890 passed |

## [1.7.10] — 2026-10-15

**cyrius 6.6.6 → 6.6.20, and argonaut 1.15.6 / libro 2.10.8 / agnostik 1.7.1 / sigil 3.13.10.**
`privdrop.cyr` moves onto the stdlib's new capability wrappers, and `verify-lock.sh` learns the
lock shape 6.6.20 leaves behind after a tag bump. Suite 882 / 877. Harness 121, aarch64 boot
gate 175. kybernet is +31,792 B on x86_64 and −193,504 B on aarch64.

### Pins

The user asked for cyrius 6.6.20 and for every dep that also pins it. argonaut 1.15.6, libro
2.10.8 and agnostik 1.7.1 are the latest tags that do. No sigil tag pins 6.6.20 (3.13.10 pins
6.6.18, 3.13.11 pins 6.7.5), so sigil moves to **3.13.10, libro 2.10.8's own sigil pin**, the
one deviation the pin policy allows. It is also forced: sigil 3.13.0 changed the arity of
private `_mldsa_sv_*` helpers, cyrius dedups libro's sigil block onto kybernet's, and two 3.x
minors of the mldsa profile cannot share one unit. The folded patra is 1.15.2, the same tag
libro 2.10.8 pins, and the two files are byte-identical.

### Changed

- **`cyrius.cyml`:** `cyrius` `6.6.6` → **`6.6.20`**; `[deps.sigil]` `3.12.18` → **`3.13.10`**,
  `[deps.agnostik]` `1.6.3` → **`1.7.1`**, `[deps.libro]` `2.10.3` → **`2.10.8`**,
  `[deps.argonaut]` `1.15.4` → **`1.15.6`**. Every tag's commit matches the remote.
- **`cyrius.lock`:** regenerated from scratch. ⚠ 6.6.20's resolver **keeps an old tag's
  `commit` row** beside the new one after a tag bump (its CVE-83 fix; cyrius already tracks it
  as `2026-10-12-deps-keeps-a-stale-commit-row-after-a-tag-change.md`). The first resolve of
  this bump left 10 commit rows for 5 deps, and `deps --verify` still said 76 of 76. Deleting
  the lock and resolving again gives 5 rows, 76 verified, with a `cyrius	6.6.20` trailer.
- **`src/lib/privdrop.cyr`:** capget/capset go through **`sys_capget` / `sys_capset`**, which
  6.6.8 added to the stdlib. The same release defined `SYS_CAPGET`/`SYS_CAPSET` as the x86
  125/126 on aarch64 too, routed by two new ladder rows to 90/91, so kybernet's own aarch64
  enum (native 90/91) became a `conflicting value` redefinition of an arch-aware stdlib name
  and set off the compiler's "raw syscall 91 is x86_64 `fchmod`" warning twice. Both forms
  were checked under `qemu-aarch64 -strace` before the switch, as literals and as variables:
  each lands on `capget`/`capset`, so this is not a behaviour fix. It takes one native literal
  off standing rule 1's re-verify list.
- **`scripts/verify-lock.sh`:** half 1 counts commit rows per dep. More than one fails with the
  tags named and the fix that works under 6.6.20 (`rm -rf lib cyrius.lock && cyrius deps`);
  the stale-tag message gives the same fix. Before, two rows printed as a two-line tag and the
  suggested re-resolve could not clear them. Checked on a scratch commit of this tree: clean,
  OK; with a stale agnostik row appended and committed, FAIL, exit 1.

### What the toolchain changed underneath

- **The hash seed stopped blocking, and the wait moved.** 6.6.7 resolved kybernet's filing
  (`2026-09-23-kybernet-hashseed-getrandom-blocks-pid1-before-crng-seeds.md`): the stdlib hash
  seed draws with `GRND_INSECURE`. On the entropy-starved aarch64 boot, phase 4 → 6 fell from
  about 870 ms to **35 ms**. The first `init_start_service` now takes **914 ms** instead, with
  `random: crng init done` landing inside it before the fork: argonaut's `audit_log_record`
  calls libro's `uuid_v4`, which is `getrandom(…, 0)`. So the board boots no sooner. Standing
  rule 51 is rewritten around that, and deciding libro's draw is a roadmap item.
- **The aarch64 ladder is folded at compile time** (6.6.18): a literal syscall number becomes
  one `movz`, a variable one calls a shared stub. That is the aarch64 size drop. Every
  remaining raw or gated number in `src/` and `qemu/` was re-run under `qemu-aarch64 -strace`.
  The list is 113 as a literal and as a variable, 26, 7, 1, 60, 444–446, and variable 90/91,
  plus `sys_setsid` and `SYS_PRCTL`. Each lands on the intended call.
- **Duplicate structs warn** (6.6.9): `struct 'ResourceLimits' redefined with a different layout
  — the FIRST definition is the one used`. That is standing rule 14's known hazard, now
  visible. A two-definition probe gives the first definition's size on both arches, so
  agnostik's 48 B still wins.
- **A reachable undefined call refuses to emit the binary** (6.6.9), on every target, which is
  what standing rule 7 asked of every reader of the build log.
- **The conflicting-enum warning works past 1,024 globals again** (6.6.8). 1.7.0's probe, a
  conflicting `CAPX` behind 1,500 globals, warns on 6.6.20.
  `test_capability_numbers_are_kernel` stays the guard.
- **x86 DCE compaction is capped at 4,096 dead-code runs**, and 6.6.18 says so in the DCE note.
  kybernet has 3,351 unreachable fns and compacts. **agnos-init has 4,180 and does not**: its
  dead code is NOP-filled and kept, and the x86_64 binary is **1,574,640 B** (248,440 at 1.7.9).
  The toolchain alone does it: 1.7.9's source and deps under 6.6.20 give 4,170, against 4,012
  under 6.6.6. The binary is correct. Filed as
  `2026-10-15-kybernet-dce-compaction-cap-agnos-init.md`; the cap is the "WPNR 4,096-run merge"
  on cyrius's roadmap.
- Standing rule 2's sizing was re-measured on both arches (global `[4]`/`[16]` 32/128 B apart,
  local 8/16): unchanged.
- The other three 2026-09-23 filings are resolved too: `file_read_whole` (6.6.7, which adds
  `file_read_whole_into`), `fl_alloc`'s -12 fault (6.6.7) and the `None()` mixed-return
  misfire (6.6.9). None needs a change here. Moving onto `file_read_whole_into` is a roadmap
  item.

### What the deps changed underneath

- **argonaut 1.15.6** starts the services inside a wave in bytewise name order. Before, the
  per-process hashmap seed reordered them on every boot. It also sends sd_notify through the
  stdlib's `sys_sendto`. Of the twelve imported modules only `syscall_compat`, `services` and
  `notify` changed.
- **agnostik 1.7.1** renamed its private helpers `_stik_*`, so its `_hex_nibble` no longer
  duplicates sigil's. That closes the roadmap item, and every duplicate-fn warning left is
  sigil's own byte-identical `crypto_scratch` family. Its exit-70 `_stik_fill_random` stays
  dead in PID 1.
- **libro 2.10.8** changed only `patra_store.cyr`, reached only with `audit_persist`. Its
  sidecar shrank to `hashmap`, so it no longer lands `lib/sys.cyr`; kybernet declares `sys`
  itself.
- **sigil 3.13.10:** `argon2id_into`, `argon2_mem_bytes`, `TPM_SHA256` and the raw-cstr PCR
  digest are unchanged. 3.13.6 made `cbank()` read the thread pointer with inline asm on the
  first crypto call, which in PID 1 is the first Argon2 call at phase 6c. The unit suites on
  both arches and pass 4 of both harnesses run it. 3.13.4 makes the TPM child `setsid()` and
  kill its process group on a deadline. No fixture sets `tpm_attestation`, so that is covered
  only by the strace check above.
- The DCE list was diffed against 1.7.9's. Of 23 newly live functions, the one exit is
  `sys_exit_group(86)` in the stdlib's poison core, armed only under `CYRIUS_POISON`.
  `mldsa65_sign`/`_verify` and `ed25519_verify` are dead.

### Not changed, roadmapped

The bump leaves new warnings in the build, each with one roadmap line. There are 21 calls of
`json_v_obj_get`, which bayan has deprecated in favour of `bayan_json_v_obj_get_by_cstr`, its
forward. And 6.6.20 flags four `streq(str_data(…))` sites in `src/main.cyr`, plus four in
`src/test.cyr`, because a `Str` is not NUL-terminated at its length.

### Release gates

| Gate | Result |
|---|---|
| `scripts/verify-lock.sh` | lock verified on a scratch commit of this tree: four manifest tags match, and a fresh resolve is byte-identical (82 lines) |
| `rm -rf lib cyrius.lock && cyrius deps && cyrius deps --verify` | 76 verified, 0 failed, 5 commit pins |
| builds, `CYRIUS_DCE=1` | kybernet x86_64 **751,544 B**, aarch64 **1,975,920 B**; agnos-init **1,574,640 B** and **1,840,648 B** |
| build warnings | sigil's 15 byte-identical duplicate fns; the `ResourceLimits` struct twin; the `patra` fold notice; the 21 deprecations and 4 `streq` warnings above. Nothing undefined, nothing for `SYS_CAP*` |
| `cyrius fmt --check` / `cyrius lint` / `cyrius vet` | clean / 0 warnings, 0 untracked deferrals / 0 untrusted, 0 missing |
| `cyrius test src/test.cyr` | **882 passed, 0 failed** |
| `scripts/aarch64-exec-gate.sh` | **877** assertions, 0 failed (floor 877); 5 syscall probes ok; declared-broken list empty |
| `scripts/bench-history.sh` | 56 benchmarks, **no regression ≥ 15%**. Calibration 120 → 131 ns/op (the host about 9% slow, normalised) |
| `qemu/boot-test.sh` (KVM, `HARNESS_STRICT=1`) | **OK**, 121 properties across the five passes; kybernet span 478 ms, reactor wakeups 24. The `/dev` node staging step reported SKIPPED locally (no `CAP_MKNOD` without sudo) |
| `qemu/boot-test-aarch64.sh` (TCG, `HARNESS_STRICT=1`) | **OK**, 175 properties, all five passes; CRNG seeded at 2.14 s, after phase 1 at 1.20 s |
| sibling-free reproduction | a copy with no `../<dep>` siblings resolves a byte-identical lock and byte-identical binaries on both arches, agnos-init included |

## [1.7.9] — 2026-10-14

**argonaut 1.15.3 → 1.15.4: `RestartPolicy` and `SeccompAction` now have the same values in
argonaut and agnostik, and kybernet calls argonaut's config parser by its new name.** Suite
882 / 877. Harness 121, aarch64 boot gate 175. The binaries are the same size on both arches.

### Why

kybernet links agnostik and argonaut into one unit, and both define `enum RestartPolicy` and
`enum SeccompAction` with the same member names but different values:

| Constant | argonaut ≤ 1.15.3 | agnostik |
|---|---:|---:|
| `RESTART_ALWAYS` / `_ON_FAILURE` / `_NEVER` | 0 / 1 / 2 | 1 / 2 / 0 |
| `SECCOMP_KILL` / `_TRAP` / `_LOG` | 0 / 1 / 2 | 1 / 3 / 4 |

One value per constant won, with no warning; CLAUDE.md already notes that the
conflicting-value diagnostic cannot be counted on, as with `LinuxCapability`. kybernet behaved
only because it compares these constants by name. The collision that forced the fix is a
function: agnostik is adding `restart_policy_parse` for its own PascalCase spelling
(`"OnFailure"`), and argonaut already had a one-argument `restart_policy_parse` for the
systemd-style spelling kybernet's `config.json` uses (`"on-failure"`). In this unit, whichever
definition came last would have parsed every service's `restart` key. agnostik's consumer sweep
flagged it here, and agnostik held its pair back until this release.

argonaut 1.15.4 makes both enums explicit and value-identical to agnostik's, and renames its
parser **`argonaut_restart_policy_parse`**. That is the same lockstep as `LinuxCapability` at
agnostik 1.5.0 / argonaut 1.11.0.

### Changed

- **`cyrius.cyml`:** `[deps.argonaut]` tag `1.15.3` → **`1.15.4`**. `cyrius.lock` re-resolved:
  argonaut is commit-pinned at `d362a1c`, the 1.15.4 tag, and `deps --verify` gives 76 of 76
  with 5 commit pins.
- **`src/lib/svc_config.cyr`:** the service `restart` key is parsed with
  `argonaut_restart_policy_parse`. A comment says why the bare name must not come back: once
  agnostik ships its pair, `restart_policy_parse` still **compiles** here and binds to the
  PascalCase parser, so every `"on-failure"` in a config would be refused. Against agnostik
  1.6.3, which kybernet still pins, the old name fails the build loudly instead.

### Tests

**`test_restart_and_seccomp_values_agree`** asserts the values the link actually uses:
`RESTART_NEVER` = 0, `RESTART_ALWAYS` = 1, `RESTART_ON_FAILURE` = 2, `SECCOMP_KILL` = 1,
`SECCOMP_TRAP` = 3, `SECCOMP_LOG` = 4. It is `test_capability_numbers_are_kernel`'s guard,
applied to the two enums that had diverged. The six assertions are arch-neutral, so both floors
rise by six: **882** on x86_64 and **877** on aarch64, bumped together in CLAUDE.md (standing
rule 49). The existing config tests (`cfg: restart parsed`, and a bad `restart` value refusing
its service) now exercise the renamed parser.

### Release gates

| Gate | Result |
|---|---|
| `scripts/verify-lock.sh` | lock verified: manifest tags match, and a fresh resolve reproduces the commit pins. Run on a commit of this tree, because the gate reads the committed lock |
| `rm -rf lib && cyrius deps && cyrius deps --verify` | 76 verified, 0 failed, 5 commit pins |
| builds, `CYRIUS_DCE=1` | kybernet x86_64 **719,752 B**, aarch64 **2,169,424 B**; agnos-init 248,440 B and 2,034,080 B. All four are the same sizes as 1.7.8, since an enum value and a fn name take the same bytes |
| build warnings | the documented benign set only: agnostik 1.6.3's `_hex_nibble` vs sigil, and sigil-argon2's byte-identical scratch fns. Nothing for `RESTART_*`, `SECCOMP_*` or `restart_policy_*` |
| `cyrius test src/test.cyr` | **882 passed, 0 failed** |
| `scripts/aarch64-exec-gate.sh` | **877** assertions, 0 failed (floor 877); 5 syscall probes ok; declared-broken list empty |
| `scripts/bench-history.sh` | 56 benchmarks, **no regression ≥ 15%**. Calibration 120 → 120 ns/op (the host at its recorded pace) |
| `qemu/boot-test.sh` (KVM) | **OK**, 121 properties across the five passes. Locally the `/dev` node staging step reported SKIPPED (no `CAP_MKNOD` without sudo); CI's `HARNESS_STRICT=1` run covers it |
| `qemu/boot-test-aarch64.sh` (TCG) | **OK**, 175 properties, all five passes |
| sibling-free reproduction | a copy with no `../<dep>` siblings resolves a byte-identical lock and byte-identical x86_64 and aarch64 binaries |

## [1.7.8] — 2026-09-23

**config.json may be up to 256 KiB. Over 16 KiB it was refused.** The roadmap named
the stdlib's `file_read_whole` for this. Measured, it has two defects that matter in
PID 1, now filed with cyrius. Until cyrius fixes them, kybernet reads through a bounded
reader of its own, `src/lib/read_whole.cyr`. The mount-table read moves onto the same
reader, 8 KiB → 1 MiB. Suite 855 → **876** assertions
(850 → **871** on aarch64); harness 120 → **121**, aarch64 boot gate 174 → **175**.

### Changed — the config limit is 256 KiB

`_load_config_inner` read into a 16,385-byte buffer and refused any larger config. The
harness's own 25 fixtures took 8,983 bytes, more than half of that.

It now reads with `read_whole_into` into a buffer kept for the life of the process. The
buffer starts at 16 KiB, doubles only for a larger file, and stops at 256 KiB
(`CFG_MAX_BYTES`, in `svc_config.cyr`, so the unit suite tests the same number). A
larger file is refused as before, and the message now gives the limit:
`config: /etc/kybernet/config.json is over the size limit - REFUSING it. Limit in
bytes: 262144`. The load line gives the size (`loaded config:
/etc/kybernet/config.json, bytes: N`), which both harnesses read.

The limit stays because the parse costs arena on every load. bayan's value tree takes
about 4 bytes per config byte (35,904 bytes for the 8,983-byte config, measured), a
SIGHUP is a load, and PID 1's arena is never reset. At 256 KiB one reload costs at
most about 1 MiB. At the harness's density 256 KiB is about 700 services.

One behaviour changes beyond the limit. A buffer that cannot be allocated used to
take the defaults path, as if there were no file. It now reads as `-ENOMEM`, which
classifies as UNREADABLE: boot takes the defaults loudly, as for any unusable file,
and a SIGHUP keeps the running config rather than applying default timeouts to it.

### Why not `file_read_whole` yet — filed with cyrius

- **It allocates a new buffer on every call**: 65,544 bytes, measured, even for a
  2-byte file. The arena is never reset, so on the SIGHUP path that is a 64 KiB leak
  per reload, four times the one 1.6.14 HIGH-5 removed.
- **It has no ceiling.** Pointed at `/dev/zero` under `ulimit -v 2000000`, it doubled
  its buffer to 512 MiB and could not map the next 1 GiB. `alloc()` returned 0, and the
  growth copy wrote through it: `SIGSEGV {si_addr=NULL}`, traced under
  `qemu-x86_64 -strace`. In PID 1 that is a kernel panic, from a config.json that is a
  symlink to `/dev/zero` or any runaway file. The old fixed buffer refused the same file
  with a readable error.

Both are filed with cyrius as
`docs/development/issues/2026-09-23-kybernet-file-read-whole-no-ceiling-unchecked-growth-alloc.md`,
with the reproduction, the trace, and a proposed fix: check both allocations, and give
callers a ceiling. When that lands, both call sites move onto `file_read_whole` and
`read_whole.cyr` goes (roadmap).

`read_whole_into` keeps one buffer per call site, as a two-slot global `{ ptr, cap }`.
It opens before it allocates, so a missing file costs nothing, and it checks every
allocation. It grows by doubling up to the ceiling, so a call site allocates at most
about twice its ceiling over the life of the process and nothing on a read that fits.
At the ceiling it reads one more byte into a local, so a file of exactly the ceiling is
accepted and a larger one comes back as `ceiling + 1`, never as a prefix.
`cfg_read_class(n, ceiling)` classifies that as TOO_BIG.

### Changed — the mount table is not cut at 8 KiB

`_mount_cache_load` allocated 8,192 bytes on every load after an invalidation, and
every successful mount invalidates. It read `/proc/self/mounts` with `file_read_all`
capped at 8,192, so a longer table was scanned as far as 8 KiB and a mount past that
reported "not mounted", with nothing said. At phase 7 that fails the `/proc`, `/sys`
or `/dev` stage; at phase 2 it tries to mount again. This machine's table is 27 lines in
2,481 bytes, so 8 KiB is about 90 mounts. The table now goes through the same reader,
into a kept buffer that grows to 1 MiB, and a table past that is logged.
`_mount_cache_forget()` clears the kept pointer for the bench's arena reset (standing
rule 8).

### Tests

- `test_read_whole` (19): absent, a directory, empty, exactly the ceiling, one byte
  over, far over, and `/dev/zero`; that growth kept every byte in place and stopped at
  the ceiling; that a read which fits allocates nothing; and at the production numbers,
  that a 20,000-byte config is accepted, a config of exactly 256 KiB is too, and one
  byte more is refused.
- `test_cfg_read_class`: its three real-producer assertions now go through
  `read_whole_into`, load_config's reader (standing rule 46).
- `test_mount_table` (+2): after an invalidation the table is read again and
  allocates nothing.

Checked by putting each defect back in a copy of the tree: a new buffer on every call
(2 failures), a silent prefix at the ceiling (4), the old 16 KiB limit (3), the old
mount-cache load (1), and a growth that drops the copy (2).

### Harness

Both harness configs are padded past 16 KiB with a top-level `"comment"` key, which
kybernet ignores: 22,200 bytes on x86 and 18,290 on aarch64. The quiet images are
built from them and inherit it. Pass 1 on each arch checks that the size kybernet
reports is over 16,384, so a fixture that shrank back under the old limit would fail
there rather than prove nothing.

With the old limit put back, both go red. The x86 harness exits 1 with 56 properties
passing: the config is refused, the boot runs on defaults, and every service property
fails with it. The aarch64 gate fails 63.

### Bench

56 benchmarks, no regression of 15% or more. `hashmap(3 set+4 get/has)` went
1,254 → 971 and `agent_config(new+get+set)` 131 → 118: the two benchmarks 1.7.7
found to measure string-literal layout moved back down with no change to their code,
in a release that adds string literals.

### Found, not fixed

- Every config load costs the value tree, on SIGHUP too (roadmap v1.6.x, with the
  fix: parse into an arena of its own).
- `file_read_whole`: filed with cyrius (above). Adopting it once fixed is on the roadmap.

### Verification

| check | result |
|---|---|
| `cyrius test src/test.cyr` | **876 passed, 0 failed** |
| `bash scripts/aarch64-exec-gate.sh` | **871** assertions, 0 failed; 5/5 syscall probes |
| `bash qemu/boot-test.sh` (`HARNESS_STRICT=1`, KVM) | **121/121**, 0 failed; config loaded at 22,200 bytes |
| `bash qemu/boot-test-aarch64.sh` (TCG) | **175/175**, 0 failed; config loaded at 18,290 bytes |
| both harnesses with the 16 KiB limit put back | red: x86 exit 1 (56 OK), aarch64 63 failed |
| `bash scripts/bench-history.sh` | 56 benchmarks, no regression ≥15% |
| `bash scripts/verify-lock.sh` | OK: HEAD's lock matches a fresh resolve |
| `rm -rf lib && cyrius deps && cyrius deps --verify` | 76 verified, 0 failed; 5 commit pins |
| `cyrius lint` / `fmt --check` over `src/`, `cyrius vet` | clean |
| rebuild after the clean resolve | all four binaries byte-identical to the ones the gates ran |
| sibling-free reproduction | lock and all four binaries byte-identical |

kybernet grows 32 bytes on each arch (719,752 / 2,169,424). agnos-init does not link
the reader and is unchanged.

---

## [1.7.7] — 2026-09-23

**argonaut 1.15.2 → 1.15.3: on a desktop, the compositor now waits for its
directories.** argonaut's `default_services(BOOT_DESKTOP)` adds the `agnos-init`
oneshot and makes aethersafha depend on it. The program has shipped in the kybernet
package since 1.7.6, so this closes the roadmap item that replaces agnosticos's
`agnos-init.sh` `setup_directories()`. Suite 849 → **855** assertions (844 → **850**
on aarch64).

### Changed — argonaut 1.15.3

`[deps.argonaut]` `1.15.2` → `1.15.3`, commit `9bae8e2`, confirmed on the remote
through the GitHub API. Of the twelve imported modules only `src/services.cyr`
changed, and `cyrius.lock` moves by exactly that file's hash and the commit pin.

On a `boot_mode: desktop` board, kybernet now starts `agnos-init`
(`/usr/lib/agnos/agnos-init`, `type: oneshot`) before aethersafha. If it cannot make
the layout it exits 1, and the compositor is skipped (as a failed prerequisite's
dependents have been since 1.6.18) rather than started without its sockets'
directories. The built-in wins over a config service of the same name, as for every
built-in. No other boot mode changes, and the harnesses boot `recovery`, where there
are no built-ins at all.

### Tests

`test_desktop_agnos_init_contract` (6 assertions) checks the contract between the two
repos from kybernet's side. argonaut's built-in `agnos-init` must exist, name
`/usr/lib/agnos/agnos-init` (the path kybernet's package installs and both harnesses
run), and be a oneshot, and aethersafha must depend on it. Recovery mode must have no
built-ins, so the harness's own `agnos-init` service is never ignored as a collision.
Resolved against argonaut 1.15.2, the test fails 2 of those (no `agnos-init`, no
dependency). A pin that slid back would therefore fail the suite.

### Bench — two flags, explained as layout and accepted

The regression gate flagged `hashmap(3 set+4 get/has)` (1,013 → 1,254 ns/op, +24%
raw) and `agent_config(new+get+set)` (103 → 131, +27% raw). Neither executes anything
this release changed. Standing rule 6 says a flag blocks the cut until explained, so:

- **Code or machine?** The bench binary built against argonaut 1.15.2 and against
  1.15.3, run alternately four times each on one idle machine: `hashmap` 997–1,100
  against 1,192–1,230, and `agent_config` 110 against 121–129. So the change causes
  it; the machine does not. The two binaries differ by 64 bytes, all of it in
  `default_services`, which no benchmark calls.
- **Layout?** The method `scripts/bench-history.sh` documents for this: inert padding
  in `src/bench.cyr` of the 1.15.2 build, which no code reads. An unused BSS array
  of 8 to 48 slots moved them only about 5%. An unused **string literal** of 1 to 60
  bytes moved `hashmap` anywhere from 1,002 to 1,199. It moved `agent_config` from
  110 to 131–134 **reproducibly per pad length**: a 3-byte pad gives 131 and 132.
  That is the flagged +19% with no change to any code, so these two benchmarks
  measure where the string literals landed, the same effect the gate already
  records for `strlen(52 chars)`.

This run is the baseline going forward. Both stay gated. Whether to make them
layout-insensitive, or exempt them the way `strlen` and `is_mounted` are, is a
roadmap item rather than something done in passing.

### Verification

| check | result |
|---|---|
| `cyrius test src/test.cyr` | **855 passed, 0 failed** |
| `bash scripts/aarch64-exec-gate.sh` | **850** assertions, 0 failed; 5/5 syscall probes |
| `bash qemu/boot-test.sh` (`HARNESS_STRICT=1`, KVM) | **120/120**, 0 failed, 0 skipped |
| `bash qemu/boot-test-aarch64.sh` (TCG) | **174/174**, 0 failed |
| the contract test against argonaut 1.15.2 | red, 851 / 2 |
| `bash scripts/bench-history.sh` | 56 benchmarks; 2 flags, explained above as layout |
| `rm -rf lib && cyrius deps && cyrius deps --verify` | 76 verified, 0 failed; 5 commit pins, argonaut `9bae8e2` |
| `cyrius lint` / `fmt --check` over `src/`, `cyrius vet` | clean |
| sibling-free reproduction | lock and all four binaries byte-identical; argonaut resolves to `9bae8e2` from the remote |
| `bash scripts/verify-lock.sh` | fails **before commit, as designed**: HEAD's lock still pins 1.15.2. It passes once `cyrius.cyml` and `cyrius.lock` are committed together, which is what CI checks out |

Binary: kybernet x86_64 715,560 → **719,720** B, aarch64 2,169,336 → **2,169,392** B;
agnos-init x86_64 248,384 → **248,440** B, aarch64 2,034,024 → **2,034,080** B (all
`CYRIUS_DCE=1`).

---

## [1.7.6] — 2026-09-23

**`agnos-init`: the AGNOS directory layout, as a oneshot the kybernet package ships.**
The first half of the roadmap item that replaces agnosticos's `agnos-init.sh`
`setup_directories()`. The binary ships now; the argonaut change that makes the
desktop compositor depend on it comes next (below). kybernet's own binaries are
byte-identical to 1.7.5's. Suite 831 → **849** assertions (826 → **844** on aarch64).
Harness 113 → **120** properties, aarch64 boot gate 167 → **174**.

### Added — `agnos-init` (`src/agnos_init.cyr`, `src/lib/agnos_dirs.cyr`)

`/run` is a fresh tmpfs on every boot, so nothing under it can ship in an image.
aethersafha, which argonaut starts by default in `BOOT_DESKTOP`, binds sockets in
`/run/agnos/agents` and `/run/agnos/plugins` and creates neither. Under systemd,
`agnos-init.sh` made the AGNOS directories, and even it never made those two:
`/run/agnos/plugins` was created nowhere in the tree.

`agnos-init` makes this layout, sets each mode, and sets the owners it names:

| directory | mode | owner |
|---|---|---|
| `/run/agnos`, `/run/agnos/agents`, `/run/agnos/plugins`, `/run/user` | 0755 | root |
| `/run/user/1000` | 0700 | uid 1000, with its primary gid from `/etc/passwd` |
| `/var/lib/agnos`, `…/cache`, `…/audit` | 0755 | root |
| `/var/lib/agnos/agents` | 0755 | user `agnos` |
| `/var/lib/agnos/models` | 0755 | user `agnos-llm` |
| `/var/log/agnos` | 0750 | root |
| `/var/log/agnos/audit`, `/etc/agnos` | 0755 | root |

- **It is a separate program, run as a `type: oneshot` service.** It is never linked
  into PID 1, and `main.cyr` does not include the module. It ships in the kybernet
  package, which agnova already maps as the replacement for the old `agnos-init`
  package. That also means the binary and argonaut's coming dependency on it always
  arrive in the same package: a desktop cannot get the dependency without the
  binary. It is installed at `/usr/lib/agnos/agnos-init`.
- **Symlink-safe, and not recursive.** Every path component that exists must be a
  real directory (`lstat`, never `stat`). An owner is set on the listed directory
  only, with `AT_SYMLINK_NOFOLLOW`. The script's `chown -R` is deliberately not
  reproduced: every boot it would walk trees that services own, following whatever
  they had placed there.
- **Fails closed on the layout, tolerant on owners.** A directory it cannot make, or
  a file or symlink where a directory belongs, makes it exit 1, so kybernet skips
  every service that depends on it. An owner it cannot set, because the user does
  not exist yet, is reported and tolerated, as the script's `|| true` was.
- **Reports to dmesg.** Under kybernet a service's stdout and stderr are `/dev/null`,
  so each problem is written to `/dev/kmsg` as `agnos-init: …`.

`CYRIUS_DCE=1 cyrius build src/agnos_init.cyr build/agnos-init` (x86_64 248,384 B;
aarch64 2,034,024 B). CI builds both arches and checks each `e_machine`. `release.yml`
publishes `agnos-init-<tag>-<arch>-linux` beside kybernet's binaries, under the same
rule as kybernet's: both arches, and the aarch64 one dropped only with kybernet's.

### Tests

- **Unit, 18 assertions** (`test_agnos_dirs`), under a scratch root with its own
  `/etc/passwd`. They cover:
  - the name and uid lookups, including a malformed line;
  - every directory's exact mode, and a drifted mode being put back;
  - a second run as a no-op success;
  - a symlink where a directory belongs, refused with its target left untouched;
  - a regular file where a directory belongs, refused, then recovery once it is gone.
- **Both harnesses, 7 properties each.** The image stages the real binary at
  `/usr/lib/agnos/agnos-init` and an `/etc/passwd` mapping agnos 900, agnos-llm 901,
  and user 1000 with **primary gid 1001**, so a gid read from passwd is
  distinguishable from one assumed. `agnos-init` runs as a oneshot, and `kyb-agnos-dirs`,
  which depends on it, `lstat`s the result from inside the guest with a new
  `svc-fixture stat` mode: an observer, not the program's own report. The unit suite
  runs unprivileged, so it cannot chown to another uid. That is proven here, as
  root. Service counts: x86 23 → 25, aarch64 22 → 24.

### Next — the dependency, in argonaut

argonaut's `default_services(BOOT_DESKTOP)` hardcodes aethersafha's `depends_on`, and
kybernet ignores a config service that collides with a built-in, so the dependency
has to be added in argonaut. The argonaut change adds `agnos-init` to the desktop
defaults and makes aethersafha depend on it. kybernet consumes it in the release after
this one. zugot's `kybernet` recipe (still at 1.3.4) must install
`/usr/lib/agnos/agnos-init` when it moves to 1.7.6 or later, or images will not have
the binary the dependency names.

### Verification

| check | result |
|---|---|
| `cyrius test src/test.cyr` | **849 passed, 0 failed** |
| `bash scripts/aarch64-exec-gate.sh` | **844** assertions, 0 failed; 5/5 syscall probes |
| `bash qemu/boot-test.sh` (`HARNESS_STRICT=1`, KVM) | **120/120**, 0 failed, 0 skipped |
| `bash qemu/boot-test-aarch64.sh` (TCG) | **174/174**, 0 failed |
| inject into the unit suite: the walk follows symlinks (`stat`, not `lstat`) | red, 847 / 2: the symlink is not refused, and its target is chmod'd |
| inject into both harnesses: owners never set | red on both arches, exactly the three owner properties (x86 117 OK / 3 FAIL, aarch64 171 / 3) |
| `cyrius lint` / `fmt --check` over `src/`, now including `src/agnos_init.cyr`; `cyrius vet` on both programs | clean |
| `bash scripts/verify-lock.sh`, `cyrius deps --verify` | OK; 76 verified, 0 failed; no dependency or lock change |
| kybernet binaries | byte-identical to 1.7.5's (`main.cyr` does not include the new module) |
| sibling-free reproduction | lock and all four binaries byte-identical |

The bench gate was not run: kybernet's binaries are byte-identical to 1.7.5's.

---

## [1.7.5] — 2026-09-23

**Three service keys: `environment`, `env_files` and `ready_check`.** Each sets a
`ServiceDefinition` field that something downstream actually reads, which is the
condition 1.6.19 withheld them on. Suite 793 → **831** assertions (788 → **826** on
aarch64). Harness 108 → **113** properties, aarch64 boot gate 162 → **167**.

### Added — `environment`

```json
"environment": { "RUST_LOG": "info", "DAIMON_PORT": "8090" }
```

Merged into the service's own environment map, which argonaut 1.15.0's
`fork_exec_service` appends to the child's envp after the default `PATH`, so an entry
may deliberately override `PATH`. Names must match `[A-Za-z_][A-Za-z0-9_]*` and
values must be strings with no NUL. Anything else **refuses the service**, because a
name holding `=` would reach the child as a different variable and a NUL would be cut
short at `execve`.

### Added — `env_files`

```json
"env_files": ["/etc/daimon/daimon.env"]
```

`KEY=VALUE` files in argonaut's `load_env_file` format: `#` comments, optional
quotes, 8 KiB at most per file.

⚠ **kybernet reads these files itself.** argonaut's `env_files` field is read by
nothing on the spawn path, still, so a key that only set it would have done nothing.
That is the reason 1.6.19 withheld it, and the roadmap's claim that only "the kybernet
side" remained was half right. The files are read at config load and merged into
the same map as `environment`, **after** it. A file overrides an `environment` entry
of the same name, and a later file overrides an earlier one: systemd's
`EnvironmentFile=` order.

- **Read once, at boot.** Service definitions already need a reboot to change, and so
  does an edited env file.
- **Refused, not skipped:** a missing, unreadable or oversized file, a relative path,
  a bad variable name or a NUL in a value. A service started without part of its
  configured environment is one nobody configured. An empty file is an empty
  environment, not an error. `load_env_file` itself reports an empty file as
  unreadable, so kybernet checks the size first.

### Added — `ready_check`

```json
"ready_check": { "type": "tcp", "target": "127.0.0.1", "port": 8090,
                 "timeout_ms": 10000, "retries": 10, "retry_delay_ms": 500 }
```

The types `health_check` takes: `http`, `tcp`, `command`, `process-alive`. argonaut
runs the check right after the fork. If it does not pass, the service is killed and
reported as failing to start, and its dependents are skipped. For a `type: notify`
service, argonaut also uses `timeout_ms` as the deadline for READY.

⚠ **The check blocks PID 1**, so its bounds are refusals, not clamps (standing rule
25). argonaut runs it synchronously inside `init_start_service`: at phase 8, before
the reactor exists, and inside the reactor on every restart, where nothing else is
serviced until it returns. It stops once `timeout_ms` has passed, so the stall is
`timeout_ms` plus at most one `retry_delay_ms`. The bounds:

| field | accepted | default |
|---|---|---|
| `timeout_ms` | 100 to 60,000 | 10,000 |
| `retries` | 0 to 1,000 | 10 |
| `retry_delay_ms` | 10 to `timeout_ms` | 500 |
| `port` | 0 to 65,535 | 0 |

A service that needs longer than a minute to come up belongs in `type: notify`,
which waits for READY without blocking.

### Tests

- **Unit, 38 assertions.** `test_svc_config_environment`, `test_svc_config_env_files`
  and `test_svc_config_ready_check` check what each key **sets**: the values in the
  service's map, the file-over-environment order across two files, the quote
  stripping, every ReadyCheck field, and every refusal including the 8 KiB file.
- **Both harnesses, 5 properties each, from three new services.** `kyb-env` runs
  `svc-fixture status`, which now reports every `KYB_*` variable from **inside** the
  child (standing rule 27). It carries both an `environment` block and an env file,
  so the gate sees a config value, a file value with its quotes stripped, and the
  file winning over `environment`. `kyb-ready-ok` and `kyb-ready-fail` run the same
  sleep: the first has a `process-alive` check and must start, the second a `tcp`
  check against a port nothing listens on and must be failed. The first is the
  control, so the second's failure can only be its check. The x86 image now runs
  `svc-fixture` for `kyb-env`, the same binary the aarch64 gate uses. Service counts:
  x86 20 → 23 (22 cgroups torn down), aarch64 19 → 22 (21).

### Verification

| check | result |
|---|---|
| `cyrius test src/test.cyr` | **831 passed, 0 failed** |
| `bash scripts/aarch64-exec-gate.sh` | **826** assertions, 0 failed; 5/5 syscall probes |
| `bash qemu/boot-test.sh` (`HARNESS_STRICT=1`, KVM) | **113/113**, 0 failed, 0 skipped; kybernet span 437 ms (budget 1200) |
| `bash qemu/boot-test-aarch64.sh` (TCG) | **167/167**, 0 failed; kybernet span 1612 ms (budget 4000) |
| inject into the unit suite: files merged before `environment`; the ready check never attached; the 60 s ceiling removed | each red on the assertion for it (830 / 1 each; the second 825 / 1, since its field reads are guarded) |
| inject into both harnesses: `env_files` never read, and the ready check never attached | red on both arches, exactly the three properties they break (x86 110 OK / 3 FAIL, aarch64 164 / 3): the file's value and the override are missing, and `kyb-ready-fail` starts |
| `cyrius lint` / `fmt --check` over `src/`, `cyrius vet` | clean |
| `bash scripts/verify-lock.sh`, `cyrius deps --verify` | OK; 76 verified, 0 failed; no dependency or lock change |
| `bash scripts/bench-history.sh` | 56 benchmarks, no regression ≥15% (`strlen(52 chars)` +24% is layout-sensitive and declared ungated) |

Binary: x86_64 710,008 → **715,560** B; aarch64 2,167,872 → **2,169,336** B (both `CYRIUS_DCE=1`).
The sibling-free reproduction gave a byte-identical lock and binaries.

---

## [1.7.4] — 2026-09-23

**An edge board no longer opens an unauthenticated emergency shell when a boot stage
fails.** Found by 1.7.3's harness work and fixed here. Suite 787 → **793** assertions
(782 → **788** on aarch64). Harness 104 → **108** properties, aarch64 boot gate
158 → **162**.

### Fixed — the phase-7 and service-wave paths skipped authentication on edge boards

1.5.7 required authentication for the phase-6c edge **refusal**, by setting the flag at
that one call site, and suppressed the shell there when no credential existed.
`drop_to_emergency()` has two other callers: a **required boot stage failing at phase
7**, and **every service failing** in the service wave. Both followed
`emergency_require_auth` as configured, which defaults to false. So on an edge board a
failed required stage opened a root shell on the console with no password. On a device
whose purpose is verified boot, that is 1.5.7's own defect by another route: anyone
who can make a required stage fail gets root, and a daimon that cannot start is enough.

The rule now lives in `drop_to_emergency()`, which every caller passes through: **on
an edge board (`boot_mode: edge`) authentication is required whatever the config says.**
With no usable credential, the existing 1.6.15 arm suppresses the shell and returns.
Phase 7 then continues the boot, which is its deliberate availability choice, and the
phase-6c refusal still powers off as before. The decision is
`emerg_shell_needs_auth()` in `emergency_auth.cyr`, where the unit suite can reach it
(standing rule 34). The boot log says when the edge rule applied:
`emergency shell: edge board - authentication required regardless of config`.

⚠ **Behaviour change, deliberate.** An edge board with no emergency credential that
fails a required boot stage no longer gets a shell at all. It logs the suppression and
continues. To have a recovery shell on an edge board, provision a credential
(`/etc/kybernet/emergency.cred`, see `scripts/mkcred.sh`). Boards not in edge mode are
unaffected.

### Tests

- `test_emerg_shell_needs_auth` (6 assertions). The edge input is built from a real
  config's boot mode, the way `drop_to_emergency()` builds it (standing rule 46), and
  the defect's case is the edge board with the key unset.
- Both harnesses' intact-image edge boots, 4 properties each. Every one of those boots
  fails the edge sequence's required daimon stage, because the fixture has no daimon, so
  it reaches phase 7's emergency path with no credential configured. The gate first
  asserts the path was entered, so a boot that never got there cannot pass. Then it
  asserts that the edge rule applied, that the shell was suppressed, and that no shell
  started.

### Verification

| check | result |
|---|---|
| `cyrius test src/test.cyr` | **793 passed, 0 failed** |
| `bash scripts/aarch64-exec-gate.sh` | **788** assertions, 0 failed; 5/5 syscall probes |
| `bash qemu/boot-test.sh` (`HARNESS_STRICT=1`, KVM) | **108/108**, 0 failed, 0 skipped |
| `bash qemu/boot-test-aarch64.sh` (TCG) | **162/162**, 0 failed |
| inject: the 1.7.3 policy (no edge clause), unit suite | red, 792 passed / 1 failed: the edge board with the key unset |
| the same, both harnesses | red on both arches, the three outcome assertions each (x86 105 OK / 3 FAIL, aarch64 159 / 3). The log shows `emergency shell started` with no authentication, the defect reproduced |
| `bash scripts/verify-lock.sh`, `cyrius deps --verify` | OK; 76 verified, 0 failed; no dependency or lock change |
| `bash scripts/bench-history.sh` | 56 benchmarks, no regression ≥15% |

Binary: x86_64 709,928 → **710,008** B; aarch64 2,167,800 → **2,167,872** B (both `CYRIUS_DCE=1`).
The sibling-free reproduction gave a byte-identical lock and binaries.

---

## [1.7.3] — 2026-09-22

**The aarch64 edge, emergency-auth and quiet passes.** These were the last three
x86-only passes. The aarch64 boot gate now runs all five, **66 → 158** properties. The
x86 harness also gains a probe for the emergency shell itself, **84 → 104**. No `src/`
change; the kybernet binaries are byte-identical to 1.7.2's.

⭐ **Every new property held on aarch64 on the first run.** That covers dm-verity
verification of an intact image, refusal of a corrupted one, and both escape hatches.
It covers the password prompt with echo off, both credential formats, `emergency.cred`
winning over a decoy in `config.json`, and the 1.7.1 no-fallback rule. It also covers
a rejection that halts, and the quiet boot. So the new passes found no aarch64 defect.
What they found instead is below. No auth pass on either arch had ever run the shell it
authenticated for. And once a shell could run, the logs showed an edge board that opens
it with no password at all.

### Added — `qemu/verity-fixture.cyr`, a stand-in for `veritysetup verify`

The x86 edge pass copies the build host's veritysetup, with its whole shared-library
closure, into the image. There is no aarch64 veritysetup to copy: both build hosts
have only an x86 one, and a foreign-arch package is a host capability standing rule 33
forbids assuming. Alpine's aarch64 package is not an option either, because its mirror
deletes a version when the package is rebuilt, so a pinned URL would stop resolving at
the next openssl update.

The fixture implements `verify <data> <hash> <root_hash>` for the format
`veritysetup format` writes by default (a superblock at offset 0, hash type 1,
sha256), walking the tree the way cryptsetup's `verity_hash.c` does. It uses sigil's
SHA-256 and exits with cryptsetup's own codes: 0 verified, 1 no usable superblock or a
root-hash mismatch, 2 a block mismatch, 4 a device that cannot be opened. It reports
what it was handed and why it decided, on stderr, which is PID 1's console.

⚠ **A stand-in is checked against the real tool on every run.** The images are
written by the host's real `veritysetup format`. Before any edge boot, the gate runs
the fixture's host build and the host's `veritysetup verify` over five cases (intact,
corrupted data, corrupted hash tree, wrong root hash, no superblock) and requires every
exit code to match. It also requires veritysetup's own answers to be the expected ones,
because agreement alone proves little: a fixture that fails every input agrees with
veritysetup on every corrupted case. A one-off check before this was written went
wider: 14 shapes (0 to 3 tree levels, 512-byte blocks, no salt), where exit codes
*and* reported failure positions matched veritysetup 2.8.8 on every one.

So the aarch64 edge pass proves kybernet's half on aarch64: the edge config, the exec
through argonaut's `run_safe_cmd_timeout`, the verdict drawn from the exit code, the
refusal and the escape hatches. It does not prove the real veritysetup runs on
aarch64, and the gate's header says so.

### Added — `qemu/preinit-fixture.cyr`: the board's disks

The roadmap planned to attach the image pair as virtio drives, as x86 does. That plan
was wrong. The pinned aarch64 kernel builds every disk driver a `virt` board could use
as a **module**: virtio, virtio-blk, virtio-pci, virtio-mmio, nvme, scsi and mtd,
according to the config Alpine publishes beside it. Nothing in the initramfs loads
modules, so the drives never appear. It does build the RAM disk driver in (16 ×
4 MiB `/dev/ramN`), and `/dev/ram0` passes `edge_device_path_ok` as `/dev/vda` does.

The pre-init runs as `rdinit`. It mounts devtmpfs on a private directory, copies the
image into `/dev/ram0` and the hash tree into `/dev/ram1`, detaches the mount, and
execs `/sbin/init` with the argv and environment the kernel gives init. kybernet is
still PID 1. Every descriptor it opens is `O_CLOEXEC`, and `O_NOCTTY` keeps the console
from becoming a controlling terminal that kybernet would inherit.

⚠ **An unprepared board must not read as a verdict.** An empty RAM disk fails
verification, so a copy that failed quietly would make every corrupted-image assertion
pass for the wrong reason. Every edge and auth boot must print `PREINIT-OK`. The
corrupted-image boot must also show the verifier failing on the first data block, at
the byte the gate overwrote, not on a missing superblock.

### Added — passes 3, 4 and 5 on aarch64

- **Pass 3, edge (26 properties):** the x86 pass's four boots, plus the verifier's own
  report. The verifier must be handed exactly the configured `/dev/ram0 /dev/ram1
  <root_hash>`, exit 0 on the intact image, and fail the corrupted one at position 0.
- **Pass 4, emergency auth (56):** 4a the legacy SHA-256 digest, 4b an Argon2id record
  in `emergency.cred` with a decoy in `config.json`, and 4c the same record in a 0644
  file that must not fall back to the config key. ⚠ **Typing is driven by the prompt,
  not a clock.** The x86 pass types after a fixed 8 s, which is safe under KVM. Here
  the gate waits until `Password: ` is in the log and types 2 s later. kybernet
  switches echo off after writing the prompt, and the 2 s cover that step. ⚠ **A
  rejection's halt is asserted positively.** The x86 pass can only check that no
  `rebooting` line appeared. Here the VM must still be running 5 s after the verdict,
  since under `-no-reboot` a reboot or a power-off ends it.
- **Pass 5, quiet (5):** pass 1's image with `log_to_console: false`. 6 kybernet lines
  survive, against 64 with logging on (the x86 pass also measures 6). A line a service
  wrote to the console proves the boot got through phase 8.

**Measured:** Argon2id verification as aarch64 PID 1 under TCG adds **~2.7 s** to phase
6c (5.15 s against 2.44 s for the same span with the legacy digest). That answers the
roadmap's liveness question with a large margin: the prompt's own deadline is 120 s.
It is not a measurement of ARM hardware, and that roadmap item stays open.

### Found — no auth pass had ever run the shell it authenticated for (both arches)

After a correct password kybernet execs `/usr/bin/agnoshi`. In the x86 image that was
a symlink to busybox, and busybox chooses its applet by argv[0], so the log said
`agnoshi: applet not found` and the shell exited. From 1.5.8 to 1.7.2 the auth passes
proved the password was accepted and nothing after that. Three properties fixed
earlier in that shell's setup had never been gated: fd 0 on the console, not
`/dev/null` (1.5.8); an empty blocked-signal mask, where PID 1 blocks five signals for
its signalfd (1.4.2 MEDIUM-4); and a real environment (1.5.8).

`qemu/svc-fixture.cyr` gains an emergency-shell personality: started as `agnoshi`, it
reports its descriptors, its `SigBlk`, its uid and its `PATH`/`TERM`/`HOME`/`SHELL`/`PS1`,
then exits. The auth images on **both** arches now carry it as `/usr/bin/agnoshi`.
Each correct-password boot asserts all nine properties and asserts that, once the shell
exits, the edge refusal still stands and the board powers off (1.4.2 HIGH-2). On x86
that is the 20 new properties, 10 per credential format; on aarch64 they are part of
pass 4.

### ⚠ Found, not fixed — an edge board can open an UNAUTHENTICATED emergency shell

1.5.7 made an edge **refusal** at phase 6c require authentication, and suppress the
shell when no credential exists. Its CHANGELOG scoped the fix to "an edge refusal". But
phase 6c is one of three callers of `drop_to_emergency()`. The other two are a
**required boot stage failing at phase 7** and **every service failing** in the service
wave. Those two follow `emergency_require_auth` as configured, and it defaults to
false. So on an edge board without that key, a failed required stage opens a root shell
on the console with no password.

Every edge boot in both harnesses that gets past phase 6c (the intact image, and both
escape hatches) has been taking that path. argonaut's edge boot sequence includes a
required stage, `Start daimon (agent-runtime) in edge mode on port 8090`, and the
fixture images contain no daimon. So on the intact, **verified** image the log reads
`FATAL: required boot stage failed`, `=== ENTERING EMERGENCY MODE ===`,
`emergency shell started`, with no authentication step. A shell never actually opened,
only because there was none to run: busybox refused the `agnoshi` name, and the
aarch64 edge images carry no shell. On a real AGNOS board `/usr/bin/agnoshi` is the
shell.

1.5.7's reasoning applies unchanged: on a device whose purpose is verified boot, anyone
who can make a required stage fail gets root, and a daimon that cannot start is enough.
The recommended fix: `drop_to_emergency()` requires authentication on an
edge board whatever the config says, and with no usable credential it suppresses the
shell and returns, which is 1.6.15's existing path. Phase 7 then continues the boot,
which is its deliberate availability choice. The decision belongs in
`emergency_auth.cyr`, where the unit suite can test it (standing rule 34, and 1.7.1's
"test the decision"), and both harnesses' intact-image boots can then assert it.

This release changes no `src/` file, and this is a change to what PID 1 does when a
stage fails. So it is on the roadmap as the next item rather than folded in.

### Changed

- **CI:** the aarch64 boot step installs `cryptsetup-bin` alongside `qemu-system-arm`
  and `cpio`. The gate fails with the reason if veritysetup is missing;
  `ALLOW_A64_EDGE_SKIP=1` is the deliberate override, and CI does not set it. The step's
  comment also said `cpio` came from "a later step". It comes from the x86 harness
  **job**, which is a different runner.
- **The documented aarch64 build now matches the shipped one.** CLAUDE.md's release
  gates, its build section and CONTRIBUTING.md cross-built aarch64 without
  `CYRIUS_DCE=1`, while `ci.yml` and `release.yml` build with it. On aarch64 DCE
  NOP-fills dead code rather than removing it, so the two builds are the same size
  (2,167,800 B) with different bytes, and a local gate run could grade a binary nothing
  ships. Found when this release's rebuild failed to `cmp` equal to 1.7.2's; the DCE
  build is byte-identical to it. The gate script's rebuild hints say `CYRIUS_DCE=1` too.
- **The aarch64 gate's header** said the busybox `kyb-seccomp` shape was "on the
  roadmap", and it was not. It is omitted on purpose: the `kyb-seccomp-on`/`-off` pair
  already asserts the filter loads, on the binary shape AGNOS services have (standing
  rule 48). The header now says that.

### Verification

| check | result |
|---|---|
| `bash qemu/boot-test-aarch64.sh` | **158/158**, 0 failed, in 1 min 26 s |
| `bash qemu/boot-test.sh` (`HARNESS_STRICT=1`, KVM) | **104/104**, 0 failed, 0 skipped |
| aarch64, inject: kybernet treats verify exit 2 as verified | red, 11 FAIL: every corrupted-image refusal, and "the refusal stands" in pass 4 |
| aarch64, inject: the 1.7.0 fallback in `emerg_resolve_cred_at` | red, 4 FAIL, all in pass 4c: the same four x86 showed at 1.7.1 |
| aarch64, inject: no `reset_child_signal_mask()` for the shell | red: `SigBlk=0000000020014003`, i.e. HUP, INT, TERM, CHLD and PWR, PID 1's own mask |
| aarch64, inject: no console `dup2` for the shell | red: the shell's fd 0 is not the console |
| aarch64, inject: echo left on at the prompt | red, 4 FAIL: both passwords reach the log, in both formats |
| aarch64, inject: a wrong password reboots instead of halting | red, 4 FAIL: the VM did not stay up, and `reboot: Restarting system` |
| aarch64, inject: `klog` ignores `log_to_console` | red: 12 kybernet lines against a ceiling of 10 |
| aarch64, inject: the stand-in hashes the salt last | red at the stand-in check (intact: 2 vs veritysetup's 0), and passes 3 and 4 refuse to run |
| aarch64, inject: the pre-init cannot read the hash image | red, 13 FAIL: no `PREINIT-OK`, and the verifier reports no superblock instead of position 0 |
| x86, inject: no `reset_child_signal_mask()` for the shell | red, 102 OK / 2 FAIL: `SigBlk` in both credential formats, the same two aarch64 shows |
| `cyrius test` / `aarch64-exec-gate.sh` | 787 / 782, unchanged (no `src/` change) |
| new and changed fixtures, `cyrius lint` and `fmt --check` | clean (CI lints only `src/`; held to the same bar anyway) |
| `bash scripts/verify-lock.sh` | OK; no dependency, lock or toolchain change |
| `rm -rf lib && cyrius deps && cyrius deps --verify` | 76 verified, 0 failed; lock unchanged |
| both binaries, rebuilt with `CYRIUS_DCE=1` | byte-identical to 1.7.2's: x86_64 709,928 B, aarch64 2,167,800 B |
| sibling-free reproduction | lock and both binaries byte-identical |
| every `scripts/*.sh` and `qemu/*.sh` under `bash -n` | parse |

The bench gate was not run: the kybernet binaries are byte-identical to 1.7.2's and
`src/bench.cyr` is unchanged, so there is no codegen delta to measure.

---

## [1.7.2] — 2026-09-22

**aarch64 fixture parity.** From 1.6.19 to 1.7.1 the aarch64 boot gate booted
`kybernet-aarch64` as PID 1 with **no services**, because the x86 harness's fixtures
are busybox applets and an aarch64 busybox is a build-host capability standing rule
33 forbids assuming. It now stages 19 services built only from this repo's Cyrius
fixtures and asserts on aarch64 what the x86 harness asserts about services: **18 →
66** properties. No `src/` change; the kybernet binaries are byte-identical to
1.7.1's.

⭐ **Every property held on the first aarch64 run.** That includes cgroup placement
and all five limits, `CapEff`/`CapBnd` dropped to zero, `no_new_privs`, the uid drop,
`CAP_NET_BIND_SERVICE` kept across a uid drop as an ambient capability (`0x400`), and
seccomp `basic` denying `mkdirat` with EPERM while its control arm succeeds. The
aarch64 allowlist is its own list (standing rule 47) and had never been exercised by a
real service. Also: Landlock inside/outside/truncate, prerequisite blocking, deferred
restart, orphan reaping, the health probe, the watchdog kill, and all eight sd_notify
properties (SO_PASSCRED, the cmsg parse, pid attribution, both refused MAINPIDs, the
sanitised status). So the parity work found no kybernet defect on aarch64. It found
three things elsewhere, below.

### Added — `qemu/svc-fixture.cyr`, and 19 services on aarch64

The busybox one-liners the x86 harness uses, in Cyrius: `true`, `false`,
`sleep N`, `orphan` (forks a child that outlives it, for PID 1 to reap), `status` and
`relay FILE`. The mode comes from `/proc/self/cmdline`, because `args` is not a
kybernet dependency.

⚠ **`status` labels its report with the leaf of its OWN cgroup path**, read from
`/proc/self/cgroup`, not with an argument. kybernet moves a service into its cgroup
from inside the child (standing rule 16), so a service whose join failed reports under
the wrong name and every assertion keyed on it fails. The label *is* the placement
check. A report ends with `ST[<leaf>]-DONE=1`, so a report that stopped half way is
visible. A uid-dropped service cannot open `/dev/console` (root 0600), so it writes
to `/dev/shm` and a root `relay` service surfaces it: the x86 `kyb-nonroot` /
`kyb-nonroot-read` pair in one binary. Like the other fixtures it exits non-zero if it
cannot report (standing rule 48).

`qemu/boot-test-aarch64.sh` cross-builds the four Cyrius fixtures on every run. It
checks each one's `e_machine`, because an x86 fixture in an aarch64 image would fail
`execve` and read as a kybernet defect. The 19 services mirror the x86 fixtures of the
same names. One deliberate difference: `kyb-limited`'s control case is
`kyb-confined`'s own unlimited `memory.max`, rather than a read of another service's
cgroup. Pass 1 gains 35 assertions and the reactor pass 13.

Two observations worth keeping from the uid-dropped reports: their cgroup files read
`ABSENT`, because kybernet creates `kybernet.slice` as 0700, so an unprivileged service
cannot see its own limits (which is right); and `kyb-capuid`'s `CapPrm` and `CapEff` are
both `0x400` on aarch64, which is what an ambient capability should produce.

### Fixed — the aarch64 gate's "kybernet span" was measuring kernel boot

It took the first kernel timestamp in the whole log, which is `Booting Linux` at
0.000000, so since 1.6.19 the gate had measured kernel boot plus kybernet. The file's
own header said it measured kybernet's span, which is standing rule 37's whole point.
It read ~1 s only because a lone ~500 KB PID 1 unpacked quickly. With the fixtures the
initramfs is ~9 MB, the kernel spent 3 s unpacking it under TCG, and the first run of
this release failed the budget at **4559 ms**. kybernet's own share of that run was
~1.15 s. The span now starts at kybernet's `phase 1:` kmsg, its first kernel-stamped
line (klog lines carry no stamp).

### Fixed — the health-probe and watchdog-kill assertions were a race (both harnesses)

One service, `kyb-health` (`interval_ms: 1000`, `retries: 1`), carried both
properties. argonaut's runtime watchdog deadline is `interval * retries + timeout` =
**1.2 s**, the loop-mode watchdog tick is 1 s and the health tick 2 s, so the first
probe and the kill both land near the 2 s mark, and whichever timerfd epoll reports
first decides the outcome. If the watchdog fired first, the service was dead before any
probe ran and `health check failed` never appeared. KVM always ordered the two the same
way; TCG did not, and one aarch64 run went red on exactly that. Standing rule 36: a gate
must not assert the outcome of a race. Each property now has its own service:
`kyb-health` (`retries: 10`, a deadline outside the 5 s window, so its probe is always
what acts) and `kyb-wdog` (`retries: 1`, so its kill is always observed). The x86
harness goes to 20 services and 19 torn-down cgroups; the aarch64 gate has 19 and 18.
Four consecutive aarch64 runs since have been green.

### Found — PID 1 waits for entropy at phase 6, in the stdlib (standing rule 51)

The roadmap said adding services to the aarch64 gate would exercise an entropy-starved
first audit record "for free". Both halves of that were wrong, and finding out how is
the most useful result of this release.

- **QEMU's `virt` machine seeds the guest RNG through the device tree**, so the kernel
  logged `random: crng init done` at 0.000000 and nothing ever waited.
- **With the seed off (`-M virt,dtb-randomness=off`), PID 1 does wait, but at phase 6,
  not at the first audit record.** argonaut's `init_new` span took **870 ms**, and the
  kernel's `crng init done` landed inside it. The call is the stdlib's per-process
  hashmap seed, `lib/hashseed.cyr`, which is `getrandom(buf, 8, 0)` on the first map
  operation. That has been in kybernet's link since cyrius 6.5.39, i.e. since 1.6.20.
  Flags 0 blocks until the CRNG is seeded, and PID 1's first map operation is in
  `argonaut_init_new`, before the reactor exists. By the time libro's `uuid_v4` draws
  for the first audit record, the CRNG is already seeded.

On 5.4+ kernels the kernel's jitter entropy bounds the wait (here, 870 ms under TCG),
and kybernet needs 5.13 for Landlock, so it is a delay rather than a hang. The aarch64
gate now boots **every** run with `dtb-randomness=off`, the way a board without a
hardware RNG does. It asserts that the CRNG really was seeded **after** kybernet's
phase 1, because an entropy test that cannot tell a seeded boot from a starved one
tests nothing, and it asserts that the span budget still held (~1.4 s). The
non-blocking fix belongs in cyrius: a hash seed is the documented use of
`GRND_INSECURE`, with the existing time-mix fallback kept for pre-5.6 kernels. That is
on the roadmap for the user to file; the cyrius repo is off-limits from here.

### Verification

| check | result |
|---|---|
| `bash qemu/boot-test-aarch64.sh` | **66/66**, four consecutive runs; span 1408–1427 ms (budget 4000) |
| `bash qemu/boot-test.sh` (`HARNESS_STRICT=1`) | **84/84**, 0 skipped; 20 services parsed, 19 cgroups removed |
| inject: drop `ppoll` from the **aarch64** `basic` allowlist | aarch64 gate red: `SC[2]-SLEEP_MS=3` against the control arm's 51 ms. The x86 harness cannot see this; the allow sits under `#ifdef CYRIUS_ARCH_AARCH64` |
| inject: boot with the device-tree seed back on | red: "the boot was not entropy-starved (crng init at 0.000000)", and the span fell from ~1.4 s to 548 ms, showing how much of it was the wait |
| inject: `cyrius` off `PATH` | refused as an environment failure, before any boot |
| `cyrius test` / `aarch64-exec-gate.sh` | 787 / 782, unchanged (no `src/` change) |
| `qemu/svc-fixture.cyr` under `cyrius lint` and `fmt --check` | clean (CI lints only `src/`; held to the same bar anyway) |
| `bash scripts/verify-lock.sh` | OK; no dependency, lock or toolchain change |

The bench gate was not run: the kybernet binaries are byte-identical to 1.7.1's and
`src/bench.cyr` is unchanged, so there is no codegen delta to measure.

---

## [1.7.1] — 2026-09-22

**A refused `emergency.cred` no longer falls back to the config key.** 1.6.18
promised this and did not deliver it. This release also restores the log line
for a credential rotated over SIGHUP. Suite 758 → **787** assertions
(753 → **782** on aarch64). Harness 79 → **84** properties.

### Fixed — a refused credential file handed the prompt to config.json (since 1.6.18)

1.6.18 moved the emergency credential into `/etc/kybernet/emergency.cred` at 0600,
because `config.json` is world-readable by design. Its entry, the loader's own
header and `test_emerg_cred_file` all said the same thing: a group- or
world-readable credential file "is REFUSED, **not fallen back from**". An operator
who created the file meant it to be the credential.

The code fell back. `emerg_load_cred_file_at` returned **0** for an absent file
and 0 for a refused one, and `load_config` set
`g_emerg_hash = emergency_password_hash` whenever it saw 0. So a 0644 file was
logged `REFUSED, chmod 600 it`, and then the world-readable config key's record
answered the prompt. The same thing happened, with no log line at all, for an
empty file, a whitespace-only file, an unreadable one, and (since cyrius 6.6.6's
`file_read_all` change) one whose read fails part way.

⚠ **Why nothing caught it.** The decision lived in `main.cyr`, which the unit
suite cannot include (standing rule 34). The test beside the loader asserted that
a refused file returns 0, and 0 is exactly the value that triggered the fallback,
so the assertion could not fail on this defect. The harness fixture staged only a
0600 file. This is `test_reload_config_is_narrow`'s shape again: a test that
reads like coverage of a promise and cannot observe the promise being broken.

**The fix:**

- The loader records what it found: `emerg_cred_file_state()` returns
  ABSENT, LOADED or UNUSABLE. **Only ENOENT is absent**, the same rule 1.7.0
  applied to `config.json`. Every other outcome is UNUSABLE, and that is the
  default the function starts from, so an exit added later fails closed. Every
  UNUSABLE exit now logs why, on console and dmesg.
- `emerg_resolve_cred_at(path, cfg_cred)` makes the decision in one place, in
  `emergency_auth.cyr`, where the suite can reach it. LOADED uses the file.
  ABSENT uses the config key, or nothing. Anything else, including any state
  added later, yields **no credential** and never consults the key.
- `load_config` calls it and says what happened. The three log lines that blamed
  `emergency_password_hash` when the file was the source now name the actual
  source.
- `emerg_load_cred_file()`, which now had no caller, is deleted. Nothing can
  consult the loader directly and rebuild the old `== 0` fallback.

⚠ **Behaviour change, deliberate.** A board with a refused or unusable
`emergency.cred` **and** a credential in `config.json` no longer authenticates
with the config key. It has no credential, so an edge refusal suppresses the
shell and the board powers off, which is the closed outcome 1.5.9 chose for "no
usable credential". The boot log says so:

```
config: emergency.cred is group/world readable - REFUSED, chmod 600 it
config: emergency.cred refused - there is NO emergency credential this boot
config: emergency.cred refused - the emergency_password_hash key is NOT used as a fallback
```

The fix is the one the first line already names: `chmod 600` the file. A board
with **no** `emergency.cred` is unaffected. The config key remains a deprecated
fallback for exactly that case, as 1.6.18 intended.

### Fixed — a credential rotated over SIGHUP was not announced (since 1.6.18)

`str_new` **borrows** its buffer. The loader returned
`str_new(&_cred_buf, n)`, so every credential it produced was a view of one
static buffer. `reload_config` keeps the old credential and compares it with the
new one, to log `config reload: emergency credential CHANGED`. By the time it
compared, the reload had overwritten the bytes both values pointed at. A rotated
record of the **same length** compared equal to itself and was never announced.
Same parameters with a new salt and tag, which is what `scripts/mkcred.sh`
produces, is the normal rotation, so the common case was the silent one.

The loader now returns an owned copy (`str_clone`). If the copy cannot be
allocated, the file is refused and the refusal is logged. The cost is about 300
bytes of arena per load, once at boot and once per SIGHUP, in the arena PID 1
never resets (standing rule 8). That is bounded by operator-initiated reloads,
and it is the price of the comparison meaning anything.

### Added — harness pass 4c: a refused credential file does not fall back

A fourth auth image, `initramfs-auth-refused.cpio.gz`, holds **the same real
record** in a **0644** `emergency.cred` and in `config.json`. The right record goes
in the key on purpose: with a decoy there, a fallback would also fail to
authenticate, and the pass could not tell the bug from the fix. The pass types
the correct password and asserts that:

- the file is refused (which confirms the fixture really is 0644);
- the boot log says the config key is not a fallback;
- the config key did not become the credential;
- phase 6c ran and suppressed the shell. This is positive evidence, because "did
  not authenticate" alone would also pass on a boot that died early;
- the correct password did **not** authenticate;
- and init did not panic.

It is dropped with the other auth images when edge staging is abandoned, so a
stale copy carrying an old `/sbin/init` cannot be graded (the 1.6.1 lesson in
`_drop_stale_fixtures`).

⚠ **Verified by injection at both levels.** In the unit suite, restoring the
1.7.0 fallback in `emerg_resolve_cred_at` fails 7 assertions, and restoring the
borrowed buffer fails 2. In the harness, a binary built with the 1.7.0 fallback
fails the four pass-4c properties that depend on the fix (80 OK, 4 FAIL, exit 1).
On that boot the log shows the file refused, then
`emergency credential read from config.json`, then the correct password
authenticating through the config key. That is the defect reproduced end to end.

### Changed — the suite's `_write_file` sets the mode it is given

`O_CREAT` applies a mode only when it creates the file, and only after the umask.
A copy left behind by an interrupted run, or a runner with umask 077, would have
handed the credential tests a mode they did not ask for, and those tests are
about modes. It now unlinks, creates and then `chmod`s.

### Tests — 29 new assertions

`test_emerg_cred_file` asserts the state on every path, and adds four more
unusable shapes (empty, whitespace-only, oversized, a directory) and the
same-length rotation. The new `test_emerg_cred_resolve` covers the decision
itself: absent with and without a key, a 0600 file against a decoy key, and a
0644 file, an empty file and a directory against the **right** key. The config
value is produced by `_cfg_str` over a parsed JSON document, the way
`load_config` produces it (standing rule 46).

### Changed — `scripts/mkcred.sh` tells operators to use the file

It still told operators to paste the record into `config.json`, the world-readable
location 1.6.18 deprecated. Its instructions now write
`/etc/kybernet/emergency.cred` under `umask 077`, and say that a group- or
world-readable file is refused and **not** fallen back from. Only stderr changed:
stdout is still the bare record, which is what CI's self-test and any operator
script consume. The printed command was run, and it produced a mode-0600 file.

### Verification

| gate | result |
|---|---|
| `cyrius test src/test.cyr` | **787 passed, 0 failed** |
| `bash scripts/aarch64-exec-gate.sh` | **782** assertions, 0 failed; 5/5 syscall probes |
| `bash qemu/boot-test.sh` (`HARNESS_STRICT=1`, KVM) | **84/84**, 0 skipped |
| the same harness, binary built with the 1.7.0 fallback | **80 OK / 4 FAIL**, exit 1; all four failures in pass 4c |
| `bash qemu/boot-test-aarch64.sh` (TCG) | **18/18**; kybernet span 1056 ms (budget 4000) |
| `bash scripts/bench-history.sh` | 56 benchmarks, **0 regressions ≥15%**, 4 improvements |
| `bash scripts/verify-lock.sh` | both halves OK against HEAD (no dependency or lock change) |
| fmt `--check` / lint / vet over CI's globs; shell parse; security scan | clean |
| CI's credential-generator self-test, replayed from `ci.yml` | passes (`mkcred.sh`'s instructions changed; see above) |

Binary: x86_64 704,776 → **709,928** B; aarch64 2,166,736 → **2,167,800** B. x86_64
DCE actually removes dead code, so `str_clone` and the new logging paths, which were
dead before, now count; aarch64 DCE NOP-fills them either way.

---

## [1.7.0] — 2026-09-22

**Toolchain 6.6.2 → 6.6.6, and every dependency at its latest tag.** The bump
compiled clean. Reading what the new toolchain changed, and what it now warns
about, found one regression it introduced into the config-reload path, one
aarch64 fixture it silently broke, and a compiler warning on the PID-1 signal
path that 1.6.20 shipped without explaining. Suite 747 → **758** assertions
(742 → **753** on aarch64). The x86_64 harness passed **79/79** under
`HARNESS_STRICT=1` and the aarch64 boot gate **18/18**.

⚠ **The first CI run of this release FAILED the aarch64 boot gate**, on a kernel
checksum mismatch that had nothing to do with the code. It is fixed in place below,
under the same version, because a release whose CI is red did not ship.

### Changed — toolchain pin 6.6.2 → **6.6.6**

`cyrius.cyml`'s pin, re-resolved from an empty `lib/`. `cyrius.lock` grows from 73
to **76** hashed files and keeps 5 commit pins. The new leaves are `lib/sys.cyr`,
from libro 2.10.2's sidecar and now also declared by kybernet (see below), and
`lib/alloc_cx.cyr` / `lib/args_agnos.cyr`, which are 6.6.x stdlib peers. The lock
is now sorted and ends with a `cyrius	6.6.6` record, both formats from 6.6.3/6.6.4.
`scripts/verify-lock.sh` keys on `commit` lines and compares sorted, so it
needed no change.

Binary size, with the toolchain's share measured by building the **unchanged
1.6.20 source** under 6.6.6:

| | 1.6.20 on 6.6.2 | 1.6.20 on 6.6.6 | 1.7.0 on 6.6.6 |
|---|---:|---:|---:|
| x86_64 (`CYRIUS_DCE=1`) | 704,008 | 704,520 (+512) | **704,776** (+256) |
| aarch64 | 2,100,424 | 2,166,472 (+66,048) | **2,166,736** (+264) |

The aarch64 growth is the toolchain's. 6.6.5 extended the x86-compat syscall
translation ladder, which is emitted at every syscall site, and aarch64 DCE
still NOP-fills rather than removing code. The dep bumps and this release's
source changes cost 256 and 264 bytes.

### Changed — dependency pins

| dep | from | to |
|---|---|---|
| `sigil` | 3.12.16 | **3.12.18** |
| `agnostik` | 1.6.1 | **1.6.3** |
| `libro` | 2.10.0 | **2.10.3** |
| `argonaut` | 1.15.0 | **1.15.2** |
| `patra` (stdlib fold; libro's pin) | 1.14.1 (libro pinned 1.13.10) | **1.14.3** (both) |
| `sakshi` (stdlib fold) | 2.5.1 | **2.5.2** |

Every tag was confirmed on the remote before it was pinned, and each remote
tag's commit matches the local one.

⚠ **What reaches PID 1 was checked against the DCE list, not assumed.**
`CYRIUS_DCE_VERBOSE=1` names every function the production build eliminates, so
"kybernet calls this" is a lookup rather than a reading of the call graph:

- **agnostik 1.6.2 / 1.6.3.** `_fill_random` now calls only `sys_getrandom`, and
  1.6.3 removed its `/dev/urandom` fallback, so a failed `getrandom` **exits 70**.
  In PID 1 that would be a panic. It cannot happen: `_fill_random` and
  `agent_id_new` are both **dead** in the production binary.
- **libro 2.10.3.** `uuid_v4` now takes its bytes from `random_bytes`, which is
  `getrandom(buf, 16, 0)`, where it used to open and read `/dev/urandom`. This one
  **is live**: argonaut writes an audit record on every service start, stop and
  readiness change, and each record calls `uuid_v4`. For PID 1 it is a net gain.
  2.10.0 exits 74 when the device cannot be opened, which in init is a panic,
  and `getrandom` needs no device node. The cost is inherited: `getrandom(…, 0)`
  **waits for the kernel CRNG to be seeded**. kybernet's own
  `emergency_auth.cyr` already refuses to draw entropy at phase 6c for exactly
  that reason. The first audit record is written in phase 8. A modern kernel has
  seeded by then, or seeds within about a second once something waits. **No gate
  exercises an entropy-starved first record**, because the x86_64 guest has
  RDRAND through `-cpu host` and the aarch64 boot runs no services. That is
  recorded on the roadmap under aarch64 fixture parity.
- **sigil 3.12.17 / 3.12.18.** The two fixes, `agnosys_uname` on aarch64 and
  `luks_write_keyfile`'s per-arch `O_NOFOLLOW`, are in code kybernet's thin
  surface does not link.
- **argonaut 1.15.1 / 1.15.2.** No change to any of the twelve imported modules
  beyond comments in `src/audit.cyr`. The head hash `audit_log_record` returns
  now has a lifetime (it lives in libro's two-slot scratch), but kybernet makes
  no direct `audit_*` call.
- **patra 1.14.3.** Its aarch64 `O_NOFOLLOW` fix is reachable only with
  `audit_persist`, which kybernet never enables. **sakshi 2.5.2** has no source
  change.
- **cyrius 6.6.6's `lib/process.cyr` fork guard** (`PR_SET_PDEATHSIG` and a ppid
  check in every child it forks) does not touch PID 1: `_proc_child_guard` is
  dead. Services are forked by argonaut's `fork_exec_service`, and the PCR read by
  sigil's `agnosys_run_capture_timeout`. Neither forks through `lib/process.cyr`.

### Fixed — a SIGHUP could apply the DEFAULT timeouts after a read error

cyrius 6.6.6 changed `file_read_all` so that a read which fails part way returns
a negative errno. It used to return the bytes read so far. `load_config` tested
`n <= 0` for "no config found, using defaults".

Under 6.6.2 a read that died half way handed back a prefix. The prefix failed to
parse and took standing rule 30's "present but unusable" path: `load_config`
returns 0, boot says so loudly and uses defaults, and a reload **keeps the
running config**. Under 6.6.6 the same failure is negative and took the "absent"
path. On a reload that path applies the default `boot_timeout_ms`,
`shutdown_timeout_ms` and `log_to_console` over the live values. That is rule
30's failure in a smaller form.

⚠ **The `n <= 0` test was already wrong before the bump.** An open that failed
for any reason other than ENOENT (EACCES, ELOOP, ENOTDIR), a first read that
failed (EISDIR, EIO), and an empty file all read as "no config found". Only
**ENOENT** means absent now. Any other errno, and an empty file, is "present but
unusable". An empty file is not valid JSON, and a truncated file is what an edit
in progress looks like to a SIGHUP. Boot is unaffected in substance, since it
takes defaults either way, but now it says why.

The classification moved out of `main.cyr` into `cfg_read_class`
(`src/lib/svc_config.cyr`), because the unit suite cannot reach `main.cyr`
(standing rule 34). Ten new assertions cover it. Three of them feed the
classifier what `file_read_all` **actually returns** (standing rule 46): a
missing path, `/tmp` (a directory, so EISDIR), and an empty file. If the stdlib
ever goes back to reporting a failed read as end-of-file, the directory case
fails in the suite rather than on a board.

### Fixed — the Landlock fixture's truncate probe ran `recvfrom` on aarch64

`qemu/landlock-fixture.cyr` issued `syscall(SYS_TRUNCATE_NR)` with 76 on x86_64
and **45** on aarch64. cyrius 6.6.5 added a `45 → 207` row to the aarch64
x86-compat translation ladder, because x86 45 is `recvfrom`. So the aarch64 arm
stopped issuing `truncate` at all. Measured under `qemu-aarch64 -strace`:

```
recvfrom(6293972,NULL,5,MSG_DONTROUTE|MSG_EOR|MSG_TRUNC|MSG_WAITALL,NULL,NULL) = -1 errno=9 (Bad file descriptor)
truncate("/tmp/claude-1000/kyb-trunc-probe.txt",0) = 0
```

The first line is the fixture's literal, the second is the stdlib's
`sys_truncate`. `LL-TRUNCATE=DENIED` would have printed on aarch64 whether
Landlock denied the call or not. It is latent today, since the aarch64 boot gate
runs no services, and it would have made the first aarch64 fixture-parity run
report Landlock's truncate denial as proven when it was not. The probe now calls
`sys_truncate`, which spells `SYS_TRUNCATE` per peer: 76 on both arches, routed to
45 on aarch64. Confirmed by the same strace.

⚠ **This is standing rule 1 arriving from the other side.** The literal was
correct under 6.6.2 and wrong under 6.6.5, and not one character of it changed.
The ladder grows between releases, and it can claim an aarch64-native number as
an x86 source. Every other native literal in `src/` and `qemu/` was re-checked by
execution under 6.6.6: capget 90, capset 91 and clock_gettime 113 still pass
through untranslated, `syscall(26, 0x30)` in `main()` still lands on
`inotify_init1`, and `syscall(60)` is routed to `exit`.

⚠ **qemu-user is not a faithful oracle for flag validation.**
`inotify_init1(0x30)` returned **fd 3** under `qemu-aarch64`, which would mean
`main()`'s checkpoint leaks an inotify fd on every aarch64 boot. It does not.
qemu-user maps the flags through a table and silently drops the bits it does not
know. The kernel's own check, run natively on the x86_64 host (the same generic
code and the same flag values), returns **-22**. The comment in `main()` is
right. Treat a qemu-user success on an argument the kernel is meant to refuse as
a question, not an answer.

### Fixed — `read_signal` returned a warning on every build, including 1.6.20's

```
warning:src/lib/signals.cyr:55:5: `read_signal` returns a `: stack` pair on another path
but a SINGLE value here — the tag is dropped, so the caller reads this error as its TAG.
```

1.6.20 shipped with this warning and did not explain it. The function returned
`Some(signum)` on one path and `None()` on the other. That is legal: a nullary
variant returns its tag alone, as `lib/tagged.cyr` and the language guide both
state. A probe returning `Some(x)` / `None()` from one function read tag 0 on the
None path and the right payload on the Some paths, on x86_64 and under
`qemu-aarch64`. So the diagnostic was a **false positive**. It cannot tell a
nullary constructor from a dropped error tag.

A warning that fires on every build is a warning nobody reads, though, and this
one sits on the PID-1 signal path and names exactly the defect the 1.6.20
migration was about. `read_signal` now returns `Ok(signum)` or `Err(errno)`.
Both variants carry a payload, so the function is uniformly pair-returning, and a
failed signalfd read now says why (EAGAIN, EBADF) instead of looking like "no
signal". It has two call sites, the reactor's signalfd arm (token 1) and one test,
and both changed from `is_some` to `is_ok`. A new assertion pins that
`read_signal(-1)` carries EBADF. The misfire belongs to cyrius's diagnostic, not
to kybernet, and is noted on the roadmap for upstream.

### Changed — two duplicate-symbol warnings removed

- **`is_root`** collided with the stdlib's new `lib/sys.cyr`, which reaches the
  link through libro 2.10.2's sidecar. The two bodies are equivalent on Linux
  (effective uid == 0), and kybernet's copy had no production caller, only the
  suite and the bench. kybernet's copy is deleted and `sys` is declared in its
  own stdlib list, so the definition no longer depends on another package's
  sidecar. The lock is unchanged by the declaration.
- **`_reap_empty_vec`** is now `_kyb_reap_empty_vec`. kybernet's reaper had
  borrowed the exact name, and global, that argonaut's `process_mgmt` uses for
  the same memoised empty vec. The two bodies were identical, so "last
  definition wins" did no harm.

**Still reported, and benign:** seven `crypto_scratch` functions duplicated
byte-for-byte between sigil's mldsa and argon2 profiles, as before; `_hex_nibble`,
duplicated between agnostik and sigil's `hex.cyr`, with identical semantics (0-9,
a-f and A-F to their values, anything else to -1) and agnostik's to rename; and
`refusing to overwrite stdlib leaf 'patra'`. ⚠ **1.6.20 explained that last one
wrongly**, as libro pinning a stale patra. The warning is structural. kybernet
declares `patra` as a stdlib fold leaf and libro depends on the package, and
cyrius keeps the fold, which is what CLAUDE.md asks for. At 6.6.6 libro's pin and
the fold are both 1.14.3 and `cmp` finds the two files **byte-identical**, and
the warning still fires.

### Fixed — two comments the 6.6.6 linter flagged

cyrlint now folds case and reads a deferral phrase across a whole comment
paragraph, so two lines went red on the CI hard gate:

- `src/lib/cgroup.cyr`: "cglim_cpu_max is consequently never read. Deferred with
  the config key". This was **false**. `cgroup_apply_limits` has read
  `cglim_cpu_max` and written `cpu.max` since 1.6.17. The two lines are gone, and
  the write-order list in the same comment now ends with `cpu.max`.
- `src/test.cyr`: "Not yet started" was test prose, not a deferral. It was reworded
  rather than suppressed with `#skip-lint`.

The lint step's own comment in `ci.yml` said "the matcher is per-line". It now
says the phrase is matched across a comment paragraph and the pointer must sit on
a line the phrase touches.

### Known — found during this bump, NOT fixed here

⚠ **A refused `emergency.cred` falls back to the config key, and 1.6.18 promised
it would not.** The 1.6.18 entry states that a group- or world-readable
credential file "is REFUSED, **not fallen back from**". The loader's header and
`test_emerg_cred_file` say the same. But `emerg_load_cred_file_at` returns 0 both
for "absent" and for "refused", and `load_config` falls back to
`emergency_password_hash` whenever it sees 0. So a 0644 credential file, which
is logged as refused, hands the prompt to whatever record `config.json` holds.
The unit test asserts only the loader's 0, which is exactly the value that
triggers the fallback. It is structurally unable to see this, the same shape
standing rule 34 records for `test_reload_config_is_narrow`. 6.6.6's
`file_read_all` change adds one more route in, since an unreadable credential
file also returns 0. Not fixed in this release, because the fix changes
authentication behaviour and needs its own harness fixture (standing rule 27).
It is the first item on the roadmap.

### Fixed — the first CI run failed the aarch64 boot gate: a pin on a moving URL

```
ERROR: kernel checksum mismatch.
       expected 330dd0a88d18930dac4e425fad50f2947901a1c2bf782e72f58fef25ada4902a
       got      412539fbb64fad73c32b3d11c80f7e6fc28828421ea156212ce03d26470aada5
```

`qemu/boot-test-aarch64.sh` pinned the sha256 of
`dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/netboot/vmlinuz-lts`, and
Alpine **overwrites the unversioned `netboot/` directory on every point release**.
3.21.8 landed on 2026-09-17, a week after 1.6.20's last green run. So every commit
since then would have failed this gate on CI, whatever it changed. The gate did
exactly what it was written to do. Refusing a kernel that changed under the pin is
its purpose, and a silent re-download would have been worse. The defect was the pin.
A checksum on a mutable URL is a tripwire, not a pin.

⚠ **Why every local run was green: the cache.** `qemu/.cache/vmlinuz-aarch64` still
held the 3.21.7 bytes, fetched 2026-08-28, and the script only downloads when the
cached copy fails its checksum. A warm dev box therefore cannot see upstream drift at
all. That is standing rule 39's dev-box-only green, arriving through a cache instead
of an installed package. This release's gate run passed for the same reason, and
that pass did not show CI would pass.

Fixed by pointing at the versioned, immutable
`netboot-3.21.7/vmlinuz-lts`. It serves the **exact bytes** the gate has always
booted: its sha256 is the pinned `330dd0a8…`, and `cmp` against the cached kernel is
clean. `KERNEL_SHA256` is unchanged, so the gate still tests the same kernel, which
was the point of pinning it. `netboot/vmlinuz-lts` now hashes to CI's `412539fb…`,
which confirms the diagnosis. A `case` guard now **refuses** any `KERNEL_URL` under an
unversioned `netboot/` path, so a comment is not the only thing keeping it out.
Verified by injection: substituting the old URL into a copy of the script exits 1
with that message. Moving to a newer kernel is a deliberate edit of both lines.

Verified the way CI runs it, with the cached kernel **moved aside**. The script
fetched from the versioned URL, the checksum matched, and the gate passed **18/18**
(kybernet span 1007 ms, 22 reactor wakeups).

### Verification

| gate | result |
|---|---|
| `rm -rf lib && cyrius deps && cyrius deps --verify` | 76 verified, 0 failed; 5 commit pins |
| `CYRIUS_DCE=1 cyrius build` (x86_64) | 704,776 B, `e_machine` 0x3e |
| `cyrius build --aarch64` | 2,166,736 B, `e_machine` 0xb7 |
| `cyrius test src/test.cyr` | **758 passed, 0 failed** |
| `bash scripts/aarch64-exec-gate.sh` | **753** assertions, 0 failed; 5/5 syscall probes; declared-broken `[]` |
| `bash qemu/boot-test.sh` (`HARNESS_STRICT=1`, KVM) | **79/79**; kybernet span 333 ms (budget 1200); reactor 24 wakeups |
| `bash qemu/boot-test-aarch64.sh` (TCG) | **18/18** warm cache, and **18/18 with the cached kernel removed** (fetched from the versioned URL, as CI does) |
| `bash scripts/bench-history.sh` | 56 benchmarks, **0 regressions ≥15%**, 7 improvements |
| fmt `--check` / lint / vet over CI's globs | clean; 0 warnings, 0 untracked deferrals |
| CI security scan, replayed verbatim | clean |
| `bash scripts/verify-lock.sh`, run against a committed snapshot of this tree | both halves OK; 4 declared deps, 5 commit pins |
| sibling-free reproduction (no `../<dep>` checkouts, fresh `lib/`) | lock and **both binaries byte-identical** |
| stdlib hashes in `cyrius.lock` vs the `6.6.6` tag on GitHub | **56/56** match |
| inject the old `n <= 0` classification into `cfg_read_class` | suite red: **753 passed, 5 failed**, exit 5 |

### Performance

`scripts/bench-history.sh`: **56 benchmarks, 0 regressions ≥15%, 7 improvements**.
Calibration 128 → 122 ns/op, syscall scale 288 → 288. The box ran at its
recorded pace.

| benchmark | 1.6.20 | 1.7.0 | delta |
|---|---:|---:|---:|
| `agent_config(new+get+set)` | 127 | **110** | −13% |
| `restart_queue_has_miss8` | 176 | **153** | −13% |
| `is_mounted(/proc, 2KiB fixed table)` ⚠ layout | 4,336 | **3,775** | −12% |
| `str_builder(cstr+int mix)` | 279 | **256** | −8% |
| `set_no_new_privs` | 430 | **398** | −7% |
| `emerg_cred_parse (v1 record)` | 1,435 | **1,355** | −5% |
| `alloc(4 sizes burst)` | 37 | **35** | −5% |
| `strlen(52 chars)` ⚠ layout | 26 | **36** | +38%, **not gated** |

⭐ `agent_config` is the benchmark 1.6.20 accepted as a +19% growth tax (101 →
127), bisected to the 6.6.0 value-form flip. Under 6.6.6 it recovers most of
that, to 110. `strlen(52 chars)` is one of the two benchmarks declared
layout-sensitive at 1.6.14, where inert BSS padding alone was shown to swing it
by 37%. The binary's layout moved at this bump, and so did the number. It is
reported, not gated, as that declaration says. `Err+is_err_result` read 3 → 4
ns, a single quantisation step below the 20 ns floor.

---

## [1.6.20] — 2026-09-10

**Ecosystem migration onto cyrius 6.6.2, plus a name collision that had been
mis-binding silently since agnostik 1.3.5.** Suite unchanged at **747 assertions,
0 failures**.

### Changed — toolchain pin 6.5.36 → **6.6.2**

cyrius 6.6.0 flipped `Result` / `Option` / `Either` declared `: stack` to a **value
form**: a payload variant now returns a `(tag, payload)` REGISTER PAIR and allocates
nothing. 6.6.2 is the repair release — 6.6.0 had also deleted `tagged_new()` on a
survey scoped to twelve stdlibs but written up as "the ecosystem", and deleted
`payload()` outright.

**65 first-party call sites migrated** across `src/main.cyr`, `src/test.cyr` and nine
`src/lib/` modules. The compiler enumerated every one of them — a single-variable bind
of a pair and a 1-argument `result_unwrap` are both hard errors now, so the migration
surface was measured, not estimated.

⚠ **The dangerous half is `return r`, not the accessors.** The naive migration of

```
var r = f();
if (is_err_result(r) == 1) { return r; }
```

returns the **payload alone**, so `Err(77)` reaches the caller as `tag=77`,
`is_err_result == 0` — an error that reads as SUCCESS. The same shape cost yukti 19
silent defects. Every propagation site here re-wraps: `return Err(rv);`. Sites fixed
that way: `_capset3` (×2), `drop_cap`, `drop_cap_sets`, `drop_capabilities`,
`set_no_new_privs` (×2), `drop_caps_from_set`, `epoll_new`, `epoll_add_read`,
`seccomp_build_action`, and the **required-mount** path in `mount_all` — where
returning a bare payload would have let a failed required mount read as a successful
one and the boot continue.

⚠ **`_remove_cgroup_settled` needed restructuring, not renaming.** Its retry loop
re-polled `r = remove_service_cgroup(nm)` inside a `while`. There is no `t, v = f();`
reassignment form — only `var t, v = f();` binds a pair — so the loop now binds a fresh
pair each iteration and copies it into the carried one. Written the obvious way
(`rt = remove_service_cgroup(nm)`) it would have compiled and silently kept only the
tag. The comment above that function, which warned about `err_code` vs `err_code_of`
and described a "tagged Result box", was rewritten: it no longer describes the runtime.

### Fixed — the bench gate reported 7 regressions in code the release never touched

On a CI runner (~1.5x slower than the box that recorded every row in
`benches/history.csv`) the gate flagged **7 regressions at +17% to +38%**, all of them in the
syscall-bound set — `getuid`, `is_root`, `drop_caps`, `secure_pre_exec`, `epoll_wait`,
`klog_sim`, `klog2_sim` — none of which this release modified. Three real defects, each fixed:

1. ⛔ **The syscall scale could fall BELOW the ALU scale.** Measured: `SYS_PPK`=1128 against
   `SCALE_PPK`=1414. A syscall costs everything the ALU loop costs *plus* kernel entry/exit and
   mitigation overhead, so on a box that has slowed down it degrades **at least** as much as pure
   register arithmetic — never less. A syscall scale under the ALU scale is not a measurement, it
   is a bad sample, and believing it holds every syscall benchmark to a target the box cannot hit.
   Now clamped, in the same one-way idiom the ALU scale already used.

2. ⛔ **The syscall reference was one benchmark's best-of-N, sampled independently of what it
   normalises.** `BEST` is a per-benchmark minimum collapsed across runs (`!seen[$2]++`), so
   `getpid` returned **325** while the same invocation printed **443** and `getuid`'s own best was
   **449** — two interchangeable register-return syscalls **38% apart**. "Contention only ever adds
   time" holds *within* a run; it does not hold *across* runs on a box whose floor drifts
   (frequency scaling, steal time), so different benchmarks reach their minimum in different runs
   and the reference stops describing the sample it normalises. The reference is now the **median
   of `getpid` / `getuid` / `is_root`** — three probes that track within ~3% of each other across
   all 12 recorded runs — so one lucky sample can no longer skew the whole set.

3. `klog_sim(3 writes)` / `klog2_sim(4 writes)` do **write syscalls** but were classified
   ALU-bound, so they were normalised against the wrong reference. Added to `_is_syscall_bound`.

With the corrected reference all seven land between **-3% and +6%** — flat, which is what
unmodified code should look like. ⭐ **Verified non-vacuous by injection**, the same way the gate
was originally validated: a planted regression on the ALU path (`hashmap` +98%) and on the clamped
syscall path (`getuid` +88%) both still turn it RED. A gate change that can only go green is worse
than the bug it fixes.

### Performance — one regression, accepted as growth tax

`scripts/bench-history.sh`: **56 benchmarks, 1 regression ≥15%, 5 improvements.**

| benchmark | before | after | delta |
|---|---|---|---|
| `agent_config(new+get+set)` | 101 | **127** ns/op | **+19%** (vs box-calibrated ~106) |
| `Some+is_some+unwrap` | 24 | **12** ns/op | −52% |
| `knotify_classify(READY)` | 75 | **68** ns/op | −13% |
| `notify_status_value(2)` | 160 | **152** ns/op | −10% |
| `knotify_classify+value` | 195 | **188** ns/op | −8% |
| `seccomp_build(5 syscalls)` | 363 | **356** ns/op | −7% |

⭐ `Some+is_some+unwrap` **halving** is the value form doing exactly what it was built for:
construction now allocates zero bytes.

⚠ **The regression is not from this release.** Bisected against the three installed 6.6.x
toolchains, holding the source constant:

| toolchain | `agent_config` |
|---|---|
| 6.5.36 (old pin, recorded baseline) | 101 |
| 6.6.0 | 131 |
| 6.6.1 | 127 |
| 6.6.2 | 130 |

Flat across all of 6.6.x, so it landed **at or before 6.6.0** — the value-form flip — and neither
6.6.1, 6.6.2, nor kybernet's migration caused or worsened it. Two further checks ruled out the
obvious suspects: all eight agnostik functions the benchmark calls are **byte-identical** between
1.5.1 and 1.6.1, and `lib/alloc.cyr` / `lib/str.cyr` / `lib/string.cyr` have **zero** commits
between 6.5.36 and 6.6.2. The benchmark itself is unchanged.

Triaged per the ecosystem rule — growth tax by default, bisect only if a single patch dominates.
None does. Accepted and recorded; `benches/history.csv` carries 127 as the new reference.

### Fixed — `src/bench.cyr` was left out of the value-form migration

The bench entry is a separate compilation unit from `src/main.cyr` and `src/test.cyr`, and it did
not compile: 17 errors across 10 sites (`Ok`/`Err`/`Some` single-variable binds, 1-argument
`result_unwrap` / `unwrap`). The bench gate's first failure was therefore **not** a perf
regression at all — the benchmark did not build. Migrated; it is now in the release checklist
alongside build and test.

### Fixed — `health_check_new` mis-bound between agnostik and argonaut

kybernet vendors **both** agnostik and argonaut, and both exported `health_check_new`
at different arities for different types — agnostik's a zero-argument default probe
descriptor, argonaut's `health_check_new(check_type, target, port, interval_ms,
timeout_ms, retries)`. "Last definition wins": argonaut's loaded second and took the
name, so agnostik's own zero-argument call read six garbage registers and stored them
as a probe descriptor.

Live and undiagnosed since agnostik 1.3.5 (2026-08-24), through every kybernet release
since. Nothing reported it — cyrius before 6.6.2 treated a same-name different-arity
duplicate as a `last definition wins` **warning**. 6.6.2 makes it a hard error, which
is the only reason it surfaced.

Fixed upstream in **agnostik 1.6.1**, which renames its side to
`agnostik_health_check_new` (one caller, no external consumers). kybernet's own seven
call sites use argonaut's six-argument form and are unchanged.

### Changed — dependency pins

| dep | from | to |
|---|---|---|
| `sigil` | 3.12.13 | **3.12.16** |
| `agnostik` | 1.5.1 | **1.6.1** |
| `libro` | 2.9.0 | **2.10.0** |
| `argonaut` | 1.14.0 | **1.15.0** |

### Known — libro pins a stale patra

`cyrius build` reports `refusing to overwrite stdlib leaf 'patra'`: libro 2.10.0 pins
`patra` **1.13.10** while the current release is **1.14.1**. This is benign here — cyrius
keeps the newer stdlib snapshot and skips the dep artifact — and the resolution is
correct, but the pin is stale on libro's side and is not kybernet's to bump.

---

## [1.6.19] — 2026-08-28

**`seccomp: basic` could not open a file on x86_64, and had not been able to
since 1.6.0 — and a confined daemon could not sleep on either arch.** Suite 739 →
**747** assertions (742 on aarch64 — six are x86-only, one aarch64-only).
Harness 72 → **79** properties, plus a new **18-property aarch64 boot gate**.
No dep bumps — sigil 3.12.13 / agnostik 1.5.1 / libro 2.9.0 / argonaut 1.14.0
are unchanged. **cyrius 6.5.35 → 6.5.36**, which closes 1.6.13's CRITICAL-1.

### Fixed — the profile was broken for every binary AGNOS actually ships

⚠ **THE DEFECT.** aarch64 is an `*at`-only architecture, so the stdlib's
`sys_open()` compiles to `openat` there — on the allowlist since 1.6.0. On
x86_64 the *same wrapper* compiles to the legacy `open` (nr 2), which was not.
A confined service on x86_64 therefore could not open a single file.

⚠ **AND IT FAILED SILENTLY.** Standing rule 28 makes the default action
`ERRNO(EPERM)` rather than `KILL_PROCESS`, deliberately — a denied call should
degrade a service, not vanish it. The cost here is that `sys_open` just returned
EPERM: no signal, no diagnostic, no non-zero exit. On its first boot the new
fixture ran to completion, printed nothing, and kybernet logged
`completed (oneshot): kyb-seccomp-on` — a successful service that had done
nothing at all.

⚠ **WHY IT SURVIVED SIX RELEASES.** The only fixture was `kyb-seccomp`, a
busybox `/bin/sh` one-liner — and glibc uses `openat`. The profile was measured
exclusively against a binary shape that **does not exist in production**: every
AGNOS service (aethersafha, daimon, agnoshi) is a static, libc-free Cyrius
binary. This is standing rule 39 with an architecture axis added, and it is the
same defect the notify and Landlock fixtures were already moved off busybox to
avoid — the reasoning was written down in those two files and simply not
carried across to the third.

The fix adds four syscalls, x86_64-only, under a rule narrow enough to apply
mechanically: **add a syscall only when its aarch64 equivalent is ALREADY on the
allowlist.** Each addition is then a parity fix — the same operation reached by
the other arch's number — and grants no new capability.

| x86_64      | aarch64 equivalent | already allowed |
|-------------|--------------------|-----------------|
| `open` (2)  | `openat`           | yes             |
| `stat` (4)  | `newfstatat`       | yes             |
| `lstat` (6) | `newfstatat`       | yes             |
| `pipe` (22) | `pipe2`            | yes             |

`BS_ACCESS` was the same idea applied once in 1.6.0 and then not carried
through. ⚠ What stays out falls out of the rule rather than a judgement call:
`mkdir`, `rmdir`, `unlink`, `symlink`, `link`, `rename`, `chmod`, `fchownat`
and `readlink` all have x86_64 wrappers too, and their aarch64 `*at` forms are
**not** on the list. Filesystem mutation is the confinement this profile sells.

### Added — `qemu/seccomp-fixture.cyr`, and the decision the roadmap asked for

The roadmap asked whether `basic` covers static linkage, and to measure whichever
answer was chosen. **The answer: `basic` targets libc-free static binaries,
because that is what AGNOS runs.** glibc's start-up sequence is not a workload
this profile is measured against in either linkage, and the allowlist is
deliberately not widened to cover it — the `readlinkat`/`prctl` denials the
1.6.0 note describes stay exactly where they were, now for a mechanical reason
rather than a judgement one.

So the primary evidence is a Cyrius binary, whose syscall set is a property of
this repo rather than of the machine that built the image — identical on a dev
box and on CI by construction. `kyb-seccomp` stays as an additional shape.

⚠ **THE FIXTURE ASSERTS THE DENIAL, NOT THE SURVIVAL.** Everything the harness
had before proved a filter was *loaded*; an allowlist containing every syscall
would have passed all of it. The fixture runs as **two services from one
binary** — `kyb-seccomp-on` under `basic`, `kyb-seccomp-off` with no security
block — and probes an off-list syscall (`mkdirat`) and an on-list one
(`getpid`).

⚠ **The control arm is not decoration.** A denial-only assertion cannot tell a
working filter from a broken environment: if `/dev/shm` were read-only the
confined `mkdirat` would fail and a denial-only gate would call that a pass. It
is the two-service form of the inside/outside pairing `landlock-fixture.cyr`
uses within one service. The harness also asserts the denial is specifically
**EPERM**, which is what distinguishes rule 28's ERRNO default from a kill, from
`ENOENT` and from an ordinary permission failure.

The fixture labels every line with the seccomp mode it reads from its own
`/proc/self/status`, not with an argv it was handed — a fixture told which arm
it is can be told wrong, and then the gate grades the label instead of the
state. And it **exits non-zero if it cannot report**, so the silent-success
shape that hid this defect for six releases now surfaces as
`FAILED to start: kyb-seccomp-on` next to the service that caused it.

Verified by injection: commenting out the single `seccomp_allow(b, BS_OPEN)`
line turns the harness red with four failures and exit 1.

### Fixed — `verify-lock.sh` was verifying the working tree, not the commit

⚠ **The gate written at 1.6.13 to break rule 45's tautology reproduced it one
level up.** It read `cyrius.lock` from the **working tree**. Both `cyrius build`
and `cyrius deps` rewrite that file from disk as a side effect, and every release
gate list runs a build before this script — so by the time it ran, the file it
called "the committed lock" had already been regenerated by the same resolver it
was about to be compared against. Half 2 could not fail. Half 1 was no better
off: a build that rewrites a stale pin **corrects** it in the working tree, so
the offline check passed while the committed file was still wrong — which is
exactly the 1.6.12 case the script's own header describes.

It now reads `git show HEAD:cyrius.lock`, because the question is "if CI checks
out this commit and resolves, does it get this lock?" A dirty working tree is
reported as a NOTICE rather than a failure (it is normal mid-release), and the
restore path still puts back the **working tree** bytes — restoring HEAD would
make a deliberately non-mutating gate discard an uncommitted lock change.

⚠ **It also now tells a toolchain difference from a dependency difference**,
because the two want opposite responses. `cyrius deps` writes a hash for every
stdlib file it lands, so a locally modified `~/.cyrius/lib` — an in-flight
compiler fix — moves those hashes while every `commit` pin stays put. CI
installs the pinned cyrius release and reproduces HEAD's hashes, so in that case
the committed lock is the correct one and regenerating it would **red CI**. The
gate now says so explicitly and names the files, instead of reporting a stale
lock and recommending the fix that breaks the build.

Verified both ways: bumping a manifest tag without re-resolving still fails half
1 offline, and the toolchain-drift arm was exercised against a real in-flight
`~/.cyrius/lib` (5 stdlib files moved, 4 commit pins identical).

### cyrius 6.5.35 → 6.5.36 — the aarch64 boot blocker is gone

⚠ **1.6.13 CRITICAL-1 is closed, upstream, with the fix this repo proposed.**
The aarch64 backend emitted an x86-compat translation ladder in which
`SYS_SIGNALFD4 = 74` collided with the `74 → 82` fsync row and `SYS_PPOLL = 73`
with the `73 → 32` flock row — two constants, one value, opposite expectations.
`sys_signalfd()` therefore issued `fsync(-1)`, `setup_signals` returned
`Err(EBADF)`, phase 4 took its FATAL arm, and the board powered itself off
before loading config. **The aarch64 binary could not boot at all**, and was
published for ten releases on the strength of a cross-build exiting 0.

6.5.36 moves both into the ≥1000 private-alias band (`SYS_PPOLL = 1073`,
`SYS_SIGNALFD4 = 1074`) — proposed fix (A) in the filing.

⚠ **Verified against the RELEASED tarballs, not a local install**, and that
distinction is load-bearing: this box carries patched copies of *both* 6.5.35
and 6.5.36 under `~/.cyrius/versions/`, so `cyrius --version` says nothing about
the stdlib behind it and neither tree is a reference. Fetched from the tags:
6.5.35 has 73/74, 6.5.36 has 1073/1074.

`AARCH64_KNOWN_BROKEN` is now **empty**. That is stricter than before, not
looser — the gate fails if either primitive regresses, where previously it was
required to stay broken.

⚠ **This is not a claim that the aarch64 binary boots.** It is the removal of
the thing that guaranteed it could not. Nothing has yet run `kybernet-aarch64`
as PID 1; the exec gate runs the unit suite and a syscall probe under
`qemu-user`, which is a process, not a boot. That gap is now the roadmap's
top open item — standing rule 44's unfinished half.

### Fixed — `verify-lock.sh` could not tell a pin bump from toolchain drift

Found by running it *on this bump*. Both move every stdlib hash while leaving
all commit pins identical, and the gate reported the drift case: *"Do NOT commit
the regenerated lock — it would red CI."* Exactly backwards here — the manifest
pin changed, so CI installs 6.5.36 and reproduces those hashes, making HEAD's
lock the stale one. The gate now compares the manifest's `cyrius` pin against
`git show HEAD:cyrius.cyml` and says **"COMMIT the regenerated lock together
with cyrius.cyml"** instead. Both branches verified by exercising them.

### Added — `qemu/boot-test-aarch64.sh`: the aarch64 binary BOOTS

⚠ **A syscall probe is not a boot, and `qemu-user` is not PID 1.** Standing rule
44 got kybernet as far as *executing* aarch64 in 1.6.13 — `aarch64-exec-gate.sh`
runs the unit suite and probes boot-critical primitives — and then stopped there
for six releases. ⚠ **That stopping point looked principled and was actually
blocked**: while CRITICAL-1 stood, the boot could not happen at all. The
distinction only became visible once 6.5.36 removed the blocker, and nothing
announces when a deferral's justification expires.

`kybernet-aarch64` now runs as PID 1, and it worked on the first attempt:

```
phase 2: console ready          cgroup controllers enabled: 6
phase 3: filesystems mounted    loaded config: /etc/kybernet/config.json
phase 4: signals ready          argonaut initialized
phase 6: argonaut ready         reactor wakeups=21
phase 8: services started       reboot: Power down
phase 9: harness done           (no panic)
```

**21 wakeups is the identical count x86_64 reports** — epoll, timerfd and
signalfd all behave in the real event loop, which is precisely where the
ESYSXLAT collision would have bitten hardest.

⚠ **`phase 4: signals ready` is the gate's CRITICAL-1 sentinel** — the one
marker whose absence has a known, specific, catastrophic cause, and one no
syscall probe would catch, because the probe tests signalfd in isolation rather
than inside init's real startup. Verified by injection: forcing `setup_signals`
to return `Err(EBADF)` — exactly what `signalfd → fsync(-1)` returned — fails
the gate with that named message and exit 1.

The kernel is a **pinned, sha256-checked** Alpine netboot image cached under
`qemu/.cache/`: an amd64 runner has no arm64 kernel package, so it is a declared
dependency rather than an assumed host capability (rule 33), and a checksum
mismatch is a failure, not a silent re-download. TCG, not KVM — an x86 host
cannot accelerate aarch64 — so the budget is `KYB_MS`, kybernet's own
serial-timestamp span (1014 ms), never wall time (rule 37). The staleness guard
(rule 43) and the no-panic assertion (rule 38) are both carried over, and both
fired during development.

⚠ **It took two CI round-trips, both standing rule 39.** `-M virt` creates a
default virtio NIC whose option ROM ships in Ubuntu's `ipxe-qemu` — a
*Recommended* package `--no-install-recommends` drops — so QEMU 8.2 refused to
start with `failed to find romfile "efi-virtio.rom"` while QEMU 11 on the dev box
started fine, because it never creates that NIC. The fix is `-nic none`, **not**
installing the ROM package: this boots a kernel and initramfs directly and
touches no network, so the right move is to never create the device — rule 39's
"prefer the input that cannot be absent". A gate needing no ROM cannot fail for a
missing ROM. Two hardening changes came out of the same failure: QEMU refusing to
start now reports itself **as an environment failure by name** rather than as
eight missing-marker "kybernet regressions", and the initramfs build no longer
discards `cpio`'s stderr or assumes `cpio` exists (a later CI step installs it),
because an empty archive would boot a kernel with no `/init` and read exactly
like a code defect. Both verified by injection.

⚠ **Scope, stated in the file rather than glossed:** it boots with **no
services**. Most x86 fixtures exec busybox applets and an aarch64 busybox is a
build-host capability rule 33 forbids assuming — so everything the x86 harness
proves *about services* remains x86-only. Fixture parity is the roadmap's next
increment; the three Cyrius fixtures already cross-build, which is the path.

### Fixed — a confined daemon could not sleep, on either architecture

Found by an adversarial review of the fix above, and **measured, not reasoned**.
This one is a WIDENING rather than a parity fix, so it carries its own rule:
*add a syscall when the capability it provides is already reachable through a
syscall on the list.* Here `epoll_wait` has been allowed since 1.6.0 and is a
strictly more capable wait than either addition — an epoll set with no fds and a
timeout **is** a sleep — so denying these removed no ability. It only forced
callers off the path the stdlib actually takes.

Two live consumers were silently degraded:

- **`chrono.sleep_ms` is `syscall(7, 0, 0, ms)` on both arches** and **discards
  the result**. On x86_64 that is `poll(NULL,0,ms)`; on aarch64 the ESYSXLAT
  ladder rewrites source-7 to **ppoll, kernel nr 73** (verified by execution
  under `qemu-aarch64`; argonaut's own `ag_sys_poll` documents the same
  translation). Neither number was allowed, so the call was a silent no-op and
  **every confined daemon's main loop busy-spun at 100% of a core.**
- **sakshi's TSC calibration** opens a 10 ms window with `syscall(35, …)` =
  `nanosleep`, x86_64 only. Denied, the window collapses: `_sk_tsc_freq_hz` came
  back **2.5x–4.3x low and different every run** — 3.193e9 unconfined against
  0.70e9–1.27e9 confined, with the correct value restored by allowing nr 35
  alone. Every log timestamp and span duration in a confined service was
  fiction, and plausible-looking fiction, which is worse than an obvious one.

⚠ aarch64 `nanosleep` (101) is **deliberately not added**: no Cyrius code can
issue it, because a literal `syscall(35)` is not in the translation ladder and
lands on aarch64 `unlinkat` — the first row of argonaut's `syscall_compat.cyr`
table. An allowlist entry with no possible caller is what this release spent its
time removing the justification for.

The harness asserts it by **elapsed time**, because a discarded return value
leaves no other observable: the fixture sleeps 50 ms and reports how long it
took, in both arms. Verified by injection — denying `BS_POLL` gives
`SC[2]-SLEEP_MS=0` against the control arm's `SC[0]-SLEEP_MS=50`, which is the
whole point of running a control.

### Fixed — three defects the review found in this release's own gate

⚠ **The initramfs staleness guard did not list `seccomp-fixture.cyr`** — so
editing the new fixture rebuilt nothing and the harness graded the previously
staged copy. That is **standing rule 43 reintroduced by the release that cites
it**: a stale artifact does not merely hide a defect, it forges the evidence
that none exists. The hand-maintained list could not fail to go stale, because
nothing tied it to the directory it described; it is now `${SCRIPT_DIR}/*.cyr`.

⚠ **The EPERM assertion was an unanchored `grep -F "…ERRNO=1"`**, which EACCES
(13) and EEXIST (17) both satisfy — the two errnos it exists to rule out. The
obvious fix, `…=1$`, is also wrong and the reason is a trap worth recording:
`RUNTIME_OUT` is `cat -v "$LOG" | tr '\r' '\n'`, and **`cat -v` runs first**,
rendering the CR as the literal characters `^M` so the `tr` finds nothing to
translate. Every line ends in `^M`, not where its content ends, so an
end-of-line anchor fails on correct output — which it promptly did. It is now
`…=1([^0-9]|$)`.

⚠ **Comments in the fixture said `openat` where the binary issues `open`** — in
the file whose entire subject is that distinction. Corrected, along with
`seccomp.cyr`'s claim that the harness asserts the denial "on both arches": no
gate has ever loaded a seccomp filter on aarch64, so that was a claim about a
table rather than about behaviour (standing rule 44's shape).

Also: `stat`, `lstat` and `pipe` shipped in the parity set with **nothing
asserting them** — not the suite, not the harness, not the fixture. The suite
now asserts all four, plus their aarch64 counterparts on both arches, which
turns the parity rule into something enforced rather than claimed.

### Added — the `restart_config` config key

One of the seven `ServiceDefinition` fields with no config key. `max_restarts`,
`base_delay_ms` and `max_delay_ms` are now settable per service, validated at
load time and **refused rather than clamped** (standing rule 25): bounds are
`max_restarts <= 1000`, `base_delay_ms` in 1..3600000, `max_delay_ms` in
`base_delay_ms..3600000`.

⚠ `environment` and `env_files` were implemented and then **withheld**, because
they would have parsed correctly and done nothing: `fork_exec_service` builds
the child envp from `build_default_envp()` and never reads `svc_def_env`, and
`svc_def_env_files` is read by nothing at all. Shipping a config key that is
silently inert is worse than not shipping it. The missing seam is added in
argonaut 1.15.0 (`_append_service_env`); the keys land here once that is tagged.

## [1.6.18] — 2026-08-27

**Consumed the three dep releases, and moved the emergency credential out of the
world-readable config.** Suite 733 → 739 assertions. Harness 71 → **72**
properties. sigil 3.12.11 → **3.12.13**, libro 2.8.12 → **2.9.0**, argonaut
1.13.10 → **1.14.0**.

### Closed by consuming the deps

- **`check_command`'s 232 bytes per health check** (argonaut 1.14.0) — now **0**,
  and an over-long command is refused rather than silently truncated.
- **sigil's `exec_capture` / `exec_vec`** (sigil 3.12.13) — no module outside
  `sys_util.cyr` calls either any more. The worst site was `dmverity_verify`,
  which returned **Ok(true)** for a `veritysetup verify` that never ran.

### Added — `/etc/kybernet/emergency.cred`, mode 0600

`config.json` is world-readable **by design** — it is a service manifest, and the
boot path, the operator and anything reading service definitions all want it.
Putting an Argon2id record in it means every local unprivileged process can read
the salt and tag and grind the KDF offline at its leisure.

A 0600 sidecar costs essentially nothing and closes that. It does **not** defeat
an image-holder adversary — anyone with the disk reads the file regardless —
which is precisely why it complements the 1.5.9 KDF rather than replacing it: the
KDF makes the record expensive to attack once read, the file mode stops it being
read by every process on the box in the first place.

The config key remains as a deprecated fallback so no board loses its credential
on upgrade. **The file wins**, and when both are present the config key is
announced as ignored — silently preferring one is how an operator ends up locked
out by a record they thought they had replaced.

⚠ **The mode is checked, and a group- or world-readable file is REFUSED, not
fallen back from.** A credential file that anyone can read buys nothing over the
config key it replaced. Refusing rather than quietly using the config key is the
same reasoning: an operator who created this file meant it to be the credential.

`st_mode` is read with `load32` through the stdlib's arch-dispatched `STAT_MODE`
— it is a 32-bit `mode_t`, and the offset is **+24 on x86_64 and +16 on aarch64**,
so neither the width nor the offset may be hardcoded.

The loader lives in `src/lib/emergency_auth.cyr`, not `main.cyr`, so the unit
suite can reach it — standing rule 34. Six new assertions cover absent, 0600,
a trailing newline, and refusal at 0644 and 0640.

⚠ **The harness fixture is falsifiable.** It stages the REAL record in
`emergency.cred` and a deliberately **wrong** one — same parameters and salt, an
all-zero tag — in `config.json`. The correct password authenticating can only
happen if the file won; had precedence been inverted, or the file ignored for any
reason, the decoy would have been used and nothing could have matched. The decoy
is a structurally *valid* v1 record on purpose: a malformed one would be dropped
at load, so the file would win for the wrong reason and the test would still pass.

### Written in a dep, awaiting a tag

**argonaut 1.15.0** — `audit_log_record` adopts libro 2.9.0's
`chain_append_nokeep`, MEDIUM-10's consumer half. Per audit record on a streaming
chain: 224 arena + 88 `fl_alloc` at 1.13.9 → **176 + 0** now, a 44% cut in real
memory, asserted as a ceiling so it cannot climb back.

⚠ **MEDIUM-10 remains open**, and the reason is measured rather than assumed: the
remaining 176 bytes are Strs inherent to producing a link — the RFC3339 timestamp
(40 bytes), the superseded head-hash Str, the hasher's output. Closing it needs a
fixed-buffer hash in libro, which touches `entry_compute_hash` and therefore
byte-identical linkage for every consumer.

---

## [1.6.17] — 2026-08-27

**Working the 1.5.9 sweep survivors.** Suite 725 → 733 assertions. Harness 67 →
**71** properties, two new fixtures. No dep bump: libro 2.9.0, argonaut 1.14.0 and
sigil 3.12.13 are written and tested but **not yet tagged**.

### Added — a hard CPU cap (`limits.cpu_max_us`)

kybernet could express `cpu.weight` — a RELATIVE share, meaning "this service
matters less than its neighbours when they compete" — and could not express a
ceiling. No service could be told it may never exceed half a core.

The blocker was mechanical and is why this sat open: every other limit file takes
a single integer and `cpu.max` takes `"<quota_us> <period_us>"`, so
`_cgroup_write_u64` could not emit it. New `_cgroup_write_cpu_max` writes both
halves against the kernel's default 100000 us period, making the config value
hundredths of a core — 50000 is 0.5 CPU, 200000 is two.

Bounds are rejections at load, never clamps: `1000 <= cpu_max_us <= 10000000`.
The floor is the kernel's, below which a cgroup is throttled too hard to make
progress; the ceiling exists so a typo'd extra digit is refused rather than
becoming an effectively-unlimited cap that reads like a limit.

Verified end to end rather than from a log: `kyb-limited` now reads `cpu.max`
back **from the kernel** inside a real PID-1 QEMU boot and the harness asserts
`50000 100000` exactly — the period proves kybernet wrote both halves rather than
the kernel defaulting one.

### Fixed — a failed prerequisite did not block its dependents

`resolve_service_waves` only ORDERS the waves. A wave-N failure incremented
`failed` and wave N+1 started anyway, so a service whose prerequisite did not come
up was launched into a world without the thing it requires — exiting nonzero
immediately (an exit the operator has to trace back by hand), or worse, running
degraded against missing state.

A dependent of a failed service is now skipped, with the blocker named, and is
itself recorded as failed so ITS dependents are skipped too — one broken
prerequisite does not launch a whole subtree. Checked **before**
`_prepare_service_cgroup`, so a service that will not run does not own a cgroup
the shutdown sweep then has to account for.

⚠ A skipped dependent is **not** counted in `failed`. It did not fail, it was
never attempted, and conflating the two would make the emergency-shell heuristic
fire on a single root cause multiplied by its fan-out.

This is also the item that makes the planned "port `agnos-init`'s
`setup_directories()` to a oneshot" design trustworthy: that puts directory
creation in a oneshot the compositor depends on, which is only safe if a broken
oneshot actually stops the compositor.

New fixtures `kyb-prereq-fail` (a binary that does not exist) and
`kyb-prereq-dep`. The assertion that matters is the **absence** of the
dependent's output line — a service that merely started would prove nothing,
since it started before this change too. `services parsed` 15 → 17;
`removed service cgroups` 15 → **16**, not 17, because the FAILED service is
prepared before argonaut is asked to start it and owns a cgroup, while the
SKIPPED one is caught earlier and owns none. That asymmetry is what the count
pins.

### Closed — Landlock ABI pinning

The roadmap still carried "Landlock is pinned to ABI 1 … wants a version probe".
It was closed at **1.6.14** by HIGH-2: `_landlock_abi()` negotiates,
`TRUNCATE` is handled from ABI 3 and `IOCTL_DEV` from 5. Verified in the source
before ticking it rather than taken on the roadmap's word. `REFER` remains
deliberately unhandled — unhandled it is fail-CLOSED, and adding it would loosen
the sandbox unless every rule also granted it.

### Written in deps, awaiting tags

- **libro 2.9.0** — `chain_append_nokeep`, MEDIUM-10's real fix. See below.
- **argonaut 1.14.0** — `check_command` allocated **232 bytes per health check**
  on PID 1's reactor path; now **0**, asserted. Also fixed an over-long command
  being silently truncated rather than refused — found by writing the test for
  the new argv bound.
- **sigil 3.12.13** — no module outside `sys_util.cyr` calls the stdlib's
  `exec_vec` or `exec_capture` any more. The worst site was `dmverity_verify`,
  which returned **Ok(true)** for a `veritysetup verify` that never ran.

### ⚠ MEDIUM-10: the API landed, the bytes mostly did not

libro 2.9.0 adds the opt-in append the 1.6.15 analysis called for, and it works.
The honest measurement: a streaming append was **224 bytes of arena plus an
88-byte `fl_alloc`**; with `chain_append_nokeep` it is **208 and no `fl_alloc`**.
So about a third of the real cost, and the freelist half goes to zero — but the
arena figure barely moves, because the entry struct was never the dominant cost.

What dominates is Strs inherent to producing a new link with the current
representation: the RFC3339 timestamp (measured 40 bytes), the superseded
head-hash Str, and the hasher's output. Removing those means changing what a hash
IS in libro — a fixed buffer on the chain rather than a fresh `Str` per record —
which touches `entry_compute_hash` and therefore byte-identical linkage for every
consumer.

**MEDIUM-10 stays open.** The first analysis assumed the entry struct was the
cost; it was not, and saying so is more useful than a third close.

---

## [1.6.16] — 2026-08-27

**The last of the P(-1) audit: both remaining MEDIUMs consumed from their deps, and
all six LOWs.** Suite 718 → 725 assertions. Harness 66 → **67** properties.
argonaut 1.13.9 → **1.13.10**, sigil 3.12.10 → **3.12.11**.

With this the 2026-08-26 audit's 31 findings are closed except MEDIUM-10, which
stays open by design — see [1.6.15].

### Closed by consuming the deps — MEDIUM-4 and MEDIUM-8

- **MEDIUM-4** (argonaut 1.13.10) — the HTTP health check's `connect(2)` was
  blocking and unbounded while its sibling was not, freezing PID 1's reactor for
  the kernel's full SYN-retry window (~127 s) per tick against a blackholed
  target. Both arms now share one `connect_bounded`.
- **MEDIUM-8** (sigil 3.12.11) — `tpm2_pcrread` ran through the stdlib's
  `exec_capture`: unbounded, and it discarded the child's exit status. A wedged
  TPM hung PID 1 at phase 6c forever; a missing tool returned `Ok(0)`, which
  sigil's parser turns into a zero-filled PCR bank — an attestation pass from a
  tool that never ran.

`edge_boot.cyr` now calls `tpm_read_pcr_timeout` with its own budget, capped by
whatever remains of `max_boot_ms`, exactly as the dm-verity verify already was.

### Fixed — LOW-1: a rejected `edge` block left its device paths committed

`edge_set_devices` fired as soon as the device triple validated, **before** the
`expected_pcrs` block could still reject. So one bad character in one baseline
left `_eb_root_device` / `_eb_hash_device` / `_eb_root_hash` live while the
caller was told the block was malformed — kybernet then announced, twice, that
edge verification was DISABLED and `edge_boot_run` verified against the retained
paths anyway. Two subsystems, opposite verdicts, one config, one boot.

Staged in locals and committed at a single point after all validation. Plus
`edge_reset_devices()`, called on entry, so an absent or rejected block also
CLEARS what a previous load committed — which is what the SIGHUP path and a
removed `edge` block needed and nothing provided.

### Fixed — LOW-2: a typo in `depends_on` became a phantom service

`resolve_service_waves` walks those edges, so an unknown target — a typo, or a
name that only exists in a different boot mode — became an entry in the startup
waves. kybernet created a cgroup for a service that does not exist, tried to
start it, incremented `failed`, and logged `FAILED to start: postgress`, naming a
service the operator never configured, so the diagnostic pointed away from the
typo that caused it.

`start_services` now skips an unresolvable name **before** the cgroup is created
and without touching `failed`; nothing failed to start, there was nothing to
start. `load_config` additionally names the bad target at parse time, where it is
cheap to fix.

⚠ **It warns rather than refusing the service, which departs from what the audit
proposed.** `depends_on` expresses ORDERING: a service whose dependency does not
exist still runs correctly, just without that constraint. Refusing it would take
a working service off a board over a typo in an optional edge — a bigger outage
than the defect, on an upgrade path where nobody may be watching. The harm the
finding describes is closed in `start_services`; what is left is the diagnostic.

### Fixed — LOW-3: a fail-closed guard that passed a binary which cannot run

The `tpm2_pcrread` guard used `F_OK`, which only asks whether the path exists —
`chmod 000` sailed through it. Now `X_OK`, which as uid 0 still fails when no
execute bit is set. The other causes (missing tpm2-tss so `execve` → 127, a busy
resource manager, any non-zero exit) are caught by sigil 3.12.11's status check.

Also: kybernet logged `edge boot: PCR read complete` for a read that produced
nothing, because sigil zero-fills a PCR it could not parse. It now says how many
banks came back all-zero — which means UNREADABLE, never "read as zero".
Deliberately **not** escalated to a refusal: this module commits to PCR
comparison being report-only on purpose, since PCR 7 and 14 legitimately change
on any signed firmware or kernel update and an enforcing comparison turns a
routine upgrade into a fleet-wide refusal to boot.

### Fixed — LOW-4: `mkcred.sh --check` blessed a record kybernet rejects

`_emerg_parse_bounded` bounds DURING decimal accumulation and gives up past 19
digits, so a zero-padded cost field longer than that classifies INVALID. But
`--check` normalised through `$((10#$f))` first, which collapses the padding and
blessed it. The validator said OK and kybernet refused it — the "a generator
whose output its own consumer refuses" class this script's own header warns
about, and with `emergency_require_auth: true` it feeds straight into MEDIUM-7.

Phrased as a LENGTH rule, not a leading-zero rule: the 64-bit wrap variant has no
leading zeros. Asserted on **both** sides now — CI's generator self-test refuses
the record and `src/test.cyr` asserts the parser classifies that same string
INVALID, so the two cannot drift apart silently.

### Fixed — LOW-5: the watchdog kill ran on every gate run and nothing asserted it

`init_poll_health` and `init_check_watchdog` are independent paths. The reactor
pass asserted the probe and nothing asserted the kill, so a regression that
stopped the watchdog killing while leaving the probe intact left every property
green with PID 1 having no runtime watchdog at all.

One assertion added. 66 → 67 properties.

⚠ **The first injection used to verify it was itself broken, which is worth
recording.** Stubbing `init_enforce_watchdog` in `lib/argonaut_init.cyr` changed
nothing — `cyrius build` re-resolves dependencies, so it restored the file
underneath the build, and the gate stayed green for the wrong reason. Injecting
in `src/main.cyr` instead turned it red with exactly the intended message. **A
`lib/` edit is not a valid injection point in this repo.**

### Closed already — LOW-6

`capset(2)` with a non-zero mask had never run in any gate. Closed at 1.6.14 as a
side effect of HIGH-3's fixture: `kyb-capuid` sets
`"capabilities": ["cap_net_bind_service"]` and the harness asserts `CapAmb` and
`CapBnd` are exactly `0x400` from inside the child. Verified rather than assumed
before marking it.

---

## [1.6.15] — 2026-08-27

**All ten deferred MEDIUM findings from the 2026-08-26 P(-1) audit.** Six land in
kybernet, two in deps that are written and tested but **not yet tagged**, one was
closed by filing upstream, and one is **partial and deliberately still open** —
the real fix breaks a contract libro's own suite asserts. Suite 702 → 718
assertions. Harness 66 properties. argonaut 1.13.8 → **1.13.9**, which closes
HIGH-6 from the previous release.

### Fixed — MEDIUM-1: a `landlock` block that grants nothing confined nothing

`"landlock": []`, or a block whose every rule is `"access": "none"`, produced a
service with **no ruleset at all** and `Ok(0)` "applied" — the operator's
filesystem policy was not weaker than intended, it was absent, and `kyb_pre_exec`
reported success. Note the asymmetry that makes it an easy mistake:
`"capabilities": []` means drop **everything**, the most restrictive reading,
while `"landlock": []` was being read as restrict **nothing**.

Refused at load with a readable reason rather than "fixed" by installing an empty
ruleset — a ruleset with zero PATH_BENEATH rules denies FS_EXECUTE beneath every
path, so the service could not even `execve` and the operator would get an
unexplained exit 126 from the one process that cannot tell them why. Rule 19: a
typo must be a config error you can read. `sandbox_from_config` additionally
fails **closed** (`Err`, not `Ok(0)`) if an empty rule set ever reaches it —
checked on the BUILDER as well as the config, because an all-`none` block has a
non-empty config array and still yields an empty builder. Not "install a deny-all
ruleset": `sandbox_apply` restricts the **calling** process irreversibly and is
reachable from `src/test.cyr`, which would confine the test binary mid-run.

### Fixed — MEDIUM-2: a service name colliding with a built-in vanished silently

`argonaut_init_new` registers `default_services(mode)` with an unconditional
`map_set` and only then adds config services, guarded by `map_has == 0`. So a
config entry named `daimon` lost to the built-in and was dropped with **no
diagnostic**: kybernet printed `services parsed: 1`, started a service that was
not the one in the config, and discarded the operator's binary, args, restart
policy, cgroup limits and entire `security` block in silence.

kybernet cannot make the override *work* from here — the precedence is
argonaut's — so it refuses to be silent instead: the collision is logged to
console and dmesg naming the service, and `services parsed: N` now counts only
definitions that actually reach the registry. Inverting the precedence so an
explicit config beats a built-in is filed for argonaut.

### Fixed — MEDIUM-3: unvalidated health-check integers drove a SIGKILL

argonaut sizes the watchdog deadline as `interval_ms * retries + timeout_ms`. So
`"retries": 0` — a plausible spelling of "do not retry" — collapsed the deadline
to `timeout_ms` (2 s by default) against a `last_hc` refreshed at best every
`interval_ms`, and `"retries": -1` produced a **negative** deadline that fires on
the first watchdog tick after STATE_RUNNING, always. Either way PID 1 SIGKILLs a
healthy service, restart-queues it, and kills it again — a permanent flap from a
config integer that reads as reasonable, with the log saying only
`watchdog killed: <name>` and never why. A negative `timeout_ms` additionally
reaches `poll(2)`, which reads it as **infinite**.

Bounded and refused, never clamped: `1000 <= interval_ms <= 3600000`,
`1 <= timeout_ms <= interval_ms`, `1 <= retries <= 10`, `0 <= port <= 65535`, and
the derived deadline itself capped. The shipped `kyb-health` fixture's values
(1000/200/1) are asserted to still parse, so the fixture that found argonaut's
watchdog SIGSEGV at 1.6.1 keeps running.

### Fixed — MEDIUM-5: a quoted number in `security` started the service as root

The lenient `_cfg_*` helpers return the **fallback** on a type mismatch, which is
right elsewhere and wrong inside `security`. `"uid": "65534"` instead of
`"uid": 65534` — the commonest JSON authoring mistake — silently fell back to "no
uid configured", and `"seccomp": true` to no profile. The operator got a service
running as **root** with the full capability set and no filter, and every
observable signal said the config had loaded cleanly.

Worse, the failure was not uniform: `no_new_privs` and `landlock_optional` fall
back to their **restrictive** defaults while uid/gid/seccomp fell back to
permissive ones, so the direction of the mistake depended on which key you
fat-fingered. New strict accessors distinguish absent from wrong-typed and refuse
the service, which is the contract this module already documented and already
honoured for `limits`.

### Fixed — MEDIUM-6: `"uid": 65534` alone left the service as group root

`drop_privileges` gates **both** `setgroups` and `setgid` on `gid > 0`, so a
uid-only drop left real, effective, saved-set and fs GID all 0 — group-class
access to every root-group file retained, files created group-root — while
`kyb_pre_exec` returned 0 and logged nothing. The shipped fixture could not see
it: `kyb-nonroot` sets uid AND gid, so the one uid path with a fixture was the
one that works.

Refused at load (defaulting the gid to the uid would be a guess about identity,
and this parser already refuses to guess about identity). As defence in depth for
the callers that do not go through that parser, `setgroups` is now gated on
**either** id being dropped.

### Fixed — MEDIUM-7: require_auth with no credential was an unrecoverable halt

`emergency_require_auth: true` with the hash omitted — or one `emerg_cred_usable`
rejects — made PID 1 print `Password: `, wait up to 120 s, deny whatever was
typed, and enter `while (1 == 1) { sys_pause(); }` **permanently**, with every
signal blocked and PID 1 unkillable. The board stays dead across reboots until
someone reaches the bootloader, over a config typo, having prompted for a
password nothing could ever have matched.

The guard existed at one of the three `drop_to_emergency` call sites, so which
behaviour you got depended on how you arrived. Hoisted into `drop_to_emergency`
itself: suppress the shell, say why, return — callers that must refuse to
continue power off on their own afterwards. `load_config` cross-checks the pair
and says so on console and dmesg, which is where a typo is still cheap to fix.

### Consumed — argonaut 1.13.9, closing HIGH-6

`health_check.type = "command"` no longer blocks PID 1's reactor in an unbounded
`waitpid`, honours its `timeout_ms`, resolves bare names against `$PATH`, and can
finally run a command **with an argument** at all.

### Fixed in deps, awaiting tags

- **MEDIUM-4 → argonaut 1.13.10.** The HTTP health check's `connect(2)` was
  blocking and unbounded while its sibling `tcp_connect_ip` was not — ~127 s of
  frozen reactor per tick against a blackholed target. Both arms now share one
  `connect_bounded`. Measured: returns at its 200 ms bound.
- **MEDIUM-8 → sigil 3.12.11.** `tpm2_pcrread` ran through the stdlib's
  `exec_capture`, which is unbounded **and** discards the child's exit status —
  so a wedged TPM hung PID 1 at phase 6c forever, and a missing tool returned
  `Ok(0)`, which sigil's parser turns into a zero-filled PCR bank: an attestation
  pass from a tool that never ran. New bounded, status-checked
  `agnosys_run_capture_timeout`. ⚠ The PCR read runs **before** the dm-verity
  verify, so an attacker who has already tampered with the rootfs could plant a
  `tpm2_pcrread` that sleeps and wedge PID 1 before verification ever executes.

⚠ **kybernet still pins argonaut 1.13.9 and sigil 3.12.10** — those tags do not
exist yet and a manifest naming an untagged version fails CI resolution. Bump
after they are tagged; both findings stay open in the roadmap until then.

### Closed by filing — MEDIUM-9

The aarch64 `sys_pause()` → `flock` defect is the same cyrius codegen bug as
CRITICAL-1 and has no consumer-side workaround. cyrius is off-limits to this
repo; filing an issue is the only permitted action, and that was done on
2026-08-27 with a runnable repro. Not fixable here, and now recorded where the
fix has to happen.

### ⚠ Partial and still open — MEDIUM-10

The audit-chain allocation is **not** closed, and this is said plainly because
the finding's own complaint was that it had been recorded as closed in four
documents while still being there.

Measured: a streaming append costs **224 bytes**; argonaut 1.13.10 caches the two
constant Strs and brings it to **192**. The remaining 176 is inside libro's
`entry_new`. The obvious fix — have a streaming chain reuse one scratch entry,
since it retains nothing — was implemented and **reverted**: `chain_append`
returns the entry to its caller, and libro's own suite asserts that two returned
entries are independent, so four tests go red. That is a real contract, not a
test artifact. Closing it needs an opt-in libro API (an append returning the head
hash rather than an entry) and a minor release with consumer review. libro is
therefore **unchanged at 2.8.12**.

---

## [1.6.14] — 2026-08-27

⚠ **This release also carries everything in [1.6.13], which was tagged but never
published.** Its release run went red and the tag was withdrawn, so 1.6.13 does not
exist as a release — CI red means it never shipped. The 1.6.13 section below is kept
as the accurate record of what those changes were; they ship here.

⚠ **The thing that made both runs red was a gate in this repo, not a defect in the
code.** `release.yml`'s aarch64 boot probe ran with an empty declared-broken list and
failed the whole workflow on any breakage, with the only escape being a repo variable
set by hand. So an upstream cyrius bug that kybernet cannot fix, in one architecture,
blocked a fully-gated x86_64 binary from shipping at all. Refusing to publish a dead
aarch64 artifact was right; refusing to publish anything was not proportionate. Fixed
below.

### Fixed — the release could not release

The aarch64 boot probe now has **three** outcomes instead of two:

1. **clean** — publish both architectures;
2. **exactly the declared known breakage** (`sys_signalfd`, `sys_pause` — one cyrius
   codegen defect, filed upstream with a repro and no consumer workaround) — **drop
   the aarch64 artifact, publish x86_64, and say why in the release body**;
3. **anything else** — hard fail, because a new or different breakage is a regression.

The omission is loud, which is what standing rule 32 is actually about: quietly
delivering less than advertised is the defect, not delivering less. The release notes
gain an "⚠ No aarch64 binary in this release" section naming the syscalls, the
upstream filing and the fact that x86_64 is unaffected and fully gated.

All three states were simulated locally against the real gate before this was
committed — state 2 exits 0 and sets the drop flag, state 3 exits 1, state 1 publishes
both — and the Archive step was run with the artifact absent to confirm it still
produces `SHA256SUMS` and satisfies `fail_on_unmatched_files`.

When a fixed cycc is pinned, dropping the two names from `AARCH64_KNOWN_BROKEN` makes
state 1 start publishing both arches again on its own.

**All five HIGH findings from the 2026-08-26 P(-1) audit.** Four land here; the
fifth is argonaut's and is fixed in argonaut 1.13.9, awaiting a tag. Suite
681 → 702 assertions. Harness 62 → 66 properties, two new fixtures.

Every fix below was verified by *running* it — three of the four by reproducing
the defect first and watching it disappear, which is how this repo has learned to
tell a fix from a plausible edit.

### Fixed — HIGH-2: Landlock governed everything except destroying files

`_landlock_handled_mask()` was frozen at the thirteen ABI-v1 access bits, which
omit `LANDLOCK_ACCESS_FS_TRUNCATE` (1 << 14, ABI v3 / Linux 6.2). A Landlock
ruleset is silent about operations it does not name, so **every confined service
could `truncate("/boot/vmlinuz", 0)`** while `sandbox_from_config` returned Ok(0)
"applied". Measured on the dev box against the real `sandbox_apply`:
`open(victim, O_WRONLY)` → EACCES (Landlock *is* enforcing) while
`truncate(victim, 0)` → 0, a 16-byte file reduced to 0. Because the uid drop is
opt-in — and, per HIGH-3, was mutually exclusive with a capability policy — the
common shape is a **root** service under Landlock, for which DAC stops nothing
either, so this reached every file on the filesystem.

⚠ Adding the bits unconditionally is not a fix, it is an outage: an access right
the kernel does not know makes `landlock_create_ruleset` return -EINVAL, so on a
5.13..6.1 kernel every confined service would refuse to start. kybernet now
negotiates — `landlock_create_ruleset(NULL, 0, VERSION)` once, cached — and adds
TRUNCATE at ABI ≥ 3 and IOCTL_DEV at ≥ 5. Grants are intersected with the handled
mask, so the read-write level can name TRUNCATE unconditionally (services must
still be able to truncate their *own* files) and the bit is simply dropped on an
older kernel. REFER (1 << 13) stays deliberately **out**: unhandled, the kernel
denies all cross-directory rename/link, so its absence is fail-*closed*.

Verified both ways: with the ABI pinned to 1 through a test seam the victim file
is truncated to 0 bytes; with negotiation it stays 16 and truncate returns EACCES.
`qemu/landlock-fixture.cyr` now attempts a truncate against a dedicated victim —
it only ever called `sys_open(O_RDONLY)`, which is why the harness could not see
this (rule 27, in the fixture rule 27 already asked for).

### Fixed — HIGH-3: `capabilities` and `uid` could not be used together at all

The two most important security keys had an unusable intersection, and the
failure was total rather than partial. The capability step surrendered everything
outside the keep-list from the EFFECTIVE set; the kernel gates setgid/setgroups
on CAP_SETGID and setuid on CAP_SETUID (`ns_capable_setid`, **not** euid == 0).
So the moment a policy named any keep-list, the privilege drop one step later
failed EPERM, `kyb_pre_exec` returned 1, and argonaut exited the child 126 — the
service never started. `{"capabilities": ["cap_net_bind_service"], "uid": 65534}`,
the canonical "bind a low port as an unprivileged user" policy, was accepted by
the config parser and could never run. `"capabilities": []` — the hardening most
likely to be paired with a uid — failed identically.

Keeping CAP_SETUID/CAP_SETGID on the keep-list is not a fix either: it works, and
leaves the service holding the two capabilities you least want it able to regain,
while **still** delivering zero capabilities to a non-root service.

New `drop_caps_and_privileges()` does the only sequence that works:
PR_SET_KEEPCAPS → raise INHERITABLE while CAP_SETPCAP is still held → bounding-set
drop → setgroups/setgid/setuid → re-raise EFFECTIVE from the preserved PERMITTED →
**PR_CAP_AMBIENT_RAISE** per kept cap → clear KEEPCAPS. The ambient step is the
one that matters: it is the only set that survives execve of an unprivileged
binary, so without it a non-root service reaches `main()` with nothing.

Measured end to end under a user namespace: the old sequence fails
`PRIV_SETGROUPS_FAIL`; the new one gives uid/gid 65534, permitted mask exactly
`1 << 10`, ambient CAP_NET_BIND_SERVICE set and CAP_SYS_ADMIN clear. New
`kyb-capuid` harness fixture asserts Uid, CapAmb and CapBnd **from inside the
child** — `kyb-confined` had capabilities and no uid, `kyb-nonroot` had a uid and
no capabilities, and nothing had ever crossed them.

### Fixed — HIGH-5: every SIGHUP leaked ~38 KB of a never-reset arena

`kill -HUP 1` is deliverable to PID 1 precisely *because* `setup_signals` blocks
it. Each reload allocated a 16 KiB read buffer — before the read, so it leaked
even with **no config file at all** — and then built every `ServiceDefinition`
only for `reload_config` to log "service definitions require a reboot - NOT
applied" and throw them away. Measured against the repo's own staged config:
`svc_defs_from_json` costs **21,680 bytes per reload**, now **0**, and the narrow
path still reports all 15 services so the operator is still told. The read buffer
is static, which also removes an unchecked `alloc()` whose NULL would have been
handed straight to `file_read_all` at real exhaustion.

A config-management agent HUPing once a minute cost ~77 MB/day in a process that
runs for months; a shell loop drives thousands per second.

⚠ The buffer is **allocated once and cached**, not a `var buf[2049]` in BSS. The
BSS version works and was written first — and grew static data by 16,392 bytes,
which shifted binary layout enough to move `is_mounted` by 15-19% on the bench
gate. Isolated deliberately: shrinking only that buffer, with every other 1.6.14
change in place, made the flag vanish. Allocating once costs nothing per reload,
keeps BSS flat (+96 bytes rather than +16,480) and still closes the unchecked
`alloc()` whose NULL would have gone straight to `file_read_all`.

### Changed — two benchmarks are now reported, not gated, and the reason is measured

`bash scripts/bench-history.sh` flagged `strlen(52 chars)` at +51% on a release
that touches neither `strlen` nor any string. Direct measurement, same box,
minutes apart: **1.6.14 45/50/46 ns vs 1.6.13 31/32/32**. Reproducible, so not
noise — and the box was genuinely busy, which the calibration correctly reported
as 1159/1000 while still not explaining it.

The cause was demonstrated rather than assumed. Inserting a purely **inert** BSS
pad into `src/bench.cyr` — an array nothing reads, writes or calls — moved
`strlen(52 chars)` from 46 to **63 ns/op** at 32 slots and back to 46 at 48. A
+37% swing from code that does not execute is larger than the "regression" being
investigated. The benchmark's literal had also moved 4,740 bytes and changed
alignment (mod8 5 → 1).

So `strlen(52 chars)` and `is_mounted(/proc, 2KiB fixed table)` measure where the
linker put things. roadmap.md had asked for exactly this decision — make them
layout-insensitive or accept they are not gateable and exempt them **with the
reason stated** — after three interventions on one and two on the other. They are
exempted, printed as `layout ... NOT gated` on every run so nobody forgets they
are unguarded, still recorded to the CSV, and still counted (so deleting one
still fails the suite-shrank check).

⚠ Verified the gate can still turn red: doubling the work in `memeq (2 calls)`,
which is not exempt, was flagged `+118%` and blocked the cut. Adding a name to
`LAYOUT_SENSITIVE` requires the same inert-padding experiment in the commit that
adds it.

### Fixed — HIGH-8: a correct board with an intact rootfs powered itself off

dm-verity verification borrowed `max_boot_ms`, and when that was unset fell back
to `var vbudget = 10000` — a hardcoded ten seconds, undocumented, with no
independent knob. That directly contradicts the contract `svc_config.cyr` spends
eleven lines establishing and `_eb_over_budget` honours everywhere else ("0 means
no budget configured"). `veritysetup verify` hashes the whole image; ten seconds
buys roughly 200-450 MB off an SD card. Past that, veritysetup was SIGKILLed,
`run_safe_cmd_timeout` returned -1, and that folded into the *tool-missing*
bucket — so a board whose rootfs was intact and whose config was correct powered
off reporting **"veritysetup missing or unrunnable"**, naming a tool that was
present and running, on the one path where the operator has no filesystem to
debug from.

Verification now has its own `edge.verify_timeout_ms`, validated at load
(1000..3600000, rejected not clamped, per rule 19) and defaulting to 300 s —
generous enough for a slow device, still bounded, because rules 17/22 forbid an
unbounded exec in PID 1 and phase 6c runs with nothing reaping. `max_boot_ms`,
when set, still caps it. `_eb_verity_verify` gained a fourth verdict for TIMEOUT,
distinguished by timing the call, so the message says the budget was exceeded
instead of blaming a missing binary. Also added the `_eb_over_budget` checkpoint
before the verify exec that this file's header had claimed for three releases and
did not have.

### Fixed in argonaut 1.13.9 — HIGH-6, awaiting a tag

`health_check.type = "command"` blocked PID 1's reactor in an unbounded
`waitpid`, discarded the configured `timeout_ms`, exec'd with an empty envp so a
bare command name was ENOENT forever, and — found while fixing it — **could never
run a command with an argument at all**, because `str_split` returns views into
the original buffer and `execve`'s argv needs NUL-terminated strings. See
argonaut's CHANGELOG [1.13.9].

⚠ **kybernet still pins argonaut 1.13.8 in this release.** The tag does not exist
yet, and a `cyrius.cyml` naming an untagged version fails CI resolution. Bump
after the dep is tagged; the finding stays open in the roadmap until then.

### Gate counts

681 → 702 assertions; 62 → 66 harness properties; two new fixtures
(`kyb-capuid`, `kyb-capuid-read`) so `services parsed` and
`removed service cgroups` move 13 → 15.

---

## [1.6.13] — 2026-08-26

**The P(-1) audit, ten releases late — and the arch half of the product could not
boot.** Nine independent audit lenses over the full tree with adversarial verification:
84 agents, 37 candidates, **31 findings** (2 CRITICAL, 9 HIGH, 13 MEDIUM, 7 LOW). Ten
were re-verified by hand, including both CRITICALs, each reproduced by execution.
Full report: [`docs/audit/2026-08-26-audit.md`](docs/audit/2026-08-26-audit.md).
Suite 676 → 681 assertions, **and the suite now runs on aarch64 for the first time**.
Harness 62 properties. Two new gates.

⚠ **This audit does NOT close everything it found, unlike 1.1.5 and 1.4.2.** Both
CRITICALs are addressed; 21 findings are deferred with their evidence into
`docs/development/roadmap.md`. Five need a change in a first-party dep this repo may
not tag, one needs a redesign of the privilege drop that must not ship without a
fixture proving it, and the rest are real but bounded. Recorded here so the shortfall
cannot be mistaken for an oversight.

### Fixed — CRITICAL-1: every aarch64 board powers itself off at phase 4

`sys_signalfd()` issues **`fsync(-1)`** on aarch64. The cyrius aarch64 backend emits an
inline syscall-translation ladder, and aarch64's NATIVE `signalfd4` (74) collides with
x86_64's `fsync` (74), so the ladder eats it. `setup_signals()` returns `Err(EBADF)`,
`main.cyr` takes its phase-4 FATAL arm, and the board powers itself off before it loads
config, before argonaut, before any service. The published `kybernet-<tag>-aarch64-linux`
was 100% non-functional, and every gate was green.

Reproduced under `qemu-aarch64 -strace` against a probe compiled from kybernet's own
`src/lib/signals.cyr`. A sweep of all 34 `sys_*` wrappers kybernet reaches found
**exactly two** wrong — `sys_signalfd -> fsync` and `sys_pause -> flock` — with the other
32 correct, including the ones that legitimately rename (`rmdir -> unlinkat`,
`epoll_wait -> epoll_pwait`, `open -> openat`). The x86_64 control is clean on all 34.
`sys_pause -> flock` returns immediately instead of blocking, so every deliberate PID-1
halt is a busy-spin and `return 1` from `kybernet_run` — an init exit, i.e. a kernel
panic — becomes reachable.

The load-bearing fix is upstream in cyrius, which is off-limits to this repo — filing
an issue is the only permitted action there, and that was done on 2026-08-27 as
`2026-08-27-aarch64-esysxlat-eats-native-signalfd4-and-ppoll.md` with a runnable repro. kybernet closed the two things that are its own: the aarch64 execution gate below,
and `release.yml` now **REFUSES to publish** an aarch64 artifact that fails a
boot-critical syscall probe. A binary whose only outcome is poweroff is not a degraded
artifact; it is a non-functional one wearing a name that says otherwise — the same defect
that file's own comment calls "worse than one that never claimed it".

⚠ **As first written that refusal failed the ENTIRE release, and it is what made both
the 1.6.13 and 1.6.14 tags go red.** The `ALLOW_BROKEN_AARCH64` repo variable it
described no longer exists — see [1.6.14] for the three-state replacement, which drops
only the aarch64 artifact and publishes the rest. Recorded here rather than quietly
edited out, because the gate that blocked the release was written in this release.

### Fixed — CRITICAL-2: the PCR comparison dereferences a hex digest as a pointer

`_eb_compare_pcrs` read sigil's PCR digest as a boxed `Str`. sigil does not produce one:
its digest is a RAW NUL-terminated cstr (`alloc` + `memcpy` + NUL,
`lib/sigil-tpm.cyr:676-679`), stored verbatim by `tpm_pcr_value_new`. `str_len(s)` is
`load64(s + 8)` and `str_data(s)` is `load64(s)`, so on a 64-character hex buffer this
read eight ASCII digits **as a pointer** (`0x3434333332323131`, far above the x86_64
canonical user-VA ceiling) and dereferenced it. Measured: **exit 139, SIGSEGV** — in PID 1
at phase 6c that is "Attempted to kill init".

It fired on the **success** path: the crash needs only a configured baseline and a
readable TPM, not a mismatch. The string is present in both DCE'd production binaries.
It survived because no qemu fixture sets `tpm_attestation: true`, so the function had
never executed anywhere — standing rule 27, and the reason rule 46 now exists.

Fixed by wrapping with `str_from()`. While there: baselines were matched **positionally**
and `tpm_pcr_value_index` was never consulted, so `pcr_bindings: "14+7"` compared PCR 14's
digest against PCR 7's baseline; sigil's own comparator matches on index and kybernet was
the outlier. New `test_edge_compare_pcrs_cstr` builds the digest exactly the way sigil's
producer does — **verified to kill the whole test binary with SIGSEGV on the unfixed
source.**

### Added — `scripts/aarch64-exec-gate.sh`: the first gate that EXECUTES aarch64 code

Runs the unit suite under `qemu-user` and asserts `0 failed` **and the count**, then runs
`qemu/aarch64-syscall-probe.cyr`, which checks the boot-critical primitives by observable
result rather than by reading a table — the stdlib's aarch64 numbers are *correct* and the
emitted code is not, so only execution can tell. Its known-broken list is **declared** and
the gate fails on drift in **either** direction, including a declared break that got fixed
and left a stale exception behind. Verified red on both.

`src/test.cyr`'s three x86_64-only assertions are arch-gated, and the epoll one now reads
`EPOLL_EVENT_DATA_OFF` instead of a hardcoded `+4` — so the single test guarding 1.4.2's
CRITICAL-2 now asserts the real property on both arches instead of only on the one where
that bug never existed. **681 passed, 0 failed on aarch64.** The whole thing takes two
seconds and `qemu-aarch64` was installed the entire time.

### Added — `scripts/verify-lock.sh`: `deps --verify` cannot see a stale committed lock

`cyrius deps` rewrites `cyrius.lock` from disk, so verifying afterwards checks the resolve
against the file the resolve just wrote — "70 verified, 0 failed" regardless of what was
committed. 1.6.12 was committed with `cyrius.cyml` at argonaut `1.13.8` and a lock still
pinning 1.13.7's commit, and CI would have gone green on it.

Two halves: an offline check that every declared git dep has a `commit` line whose **tag
field** matches the manifest (this also covers the `path`-override shape that shipped
1.5.4 unpinned), and a resolve-and-compare that is **sorted**, because cyrius does not emit
the hash lines in a stable order and a byte diff is a false positive. Non-mutating — the
committed bytes are restored on every exit path. Verified green twice on the correct lock
and red on all four defect classes: a stale tag, a dropped commit line, a repointed sha,
and a drifted hash line. Wired into both workflows, replacing the tautological ordering.

### Fixed — HIGH-1: PID 1 SIGKILLs healthy services on a default boot

`_health_interval_for_config` read only `config_services(g_config)`. `argonaut_init_new`
also registers `default_services(mode)`, and those defaults **do** carry health checks —
5 s for the compositor, 10 s for daimon and the shells, 15 s for the gateway. None was
counted, so a board running the AGNOS defaults polled at the 30 s fallback while argonaut
sized each watchdog deadline from that service's own interval. A 5 s deadline expires four
times over between two 30 s polls. This is literally the bug 1.5.0 fixed for the START
path one function away; the health path kept the old shape. Now reads
`init_service_defs(g_init)`.

### Fixed — HIGH-4: a service-triggerable OOM primitive against PID 1

`cgroup_has_pid` did `alloc(8193)` on every accepted `MAINPID=` sd_notify datagram, on the
reactor hot path, in the one arena PID 1 never resets. Any service can send those as fast
as it likes; the end state in an unkillable PID 1 is "Out of memory and no killable
processes". Fifth instance of this class here (1.6.3, 1.6.5, 1.6.6, 1.6.12) and **16x
larger than the 1.6.3 leak it was written after**. Now a static `_CG_PROCS_BUF`; `.bss`
grew 132,848 → 141,056 bytes and per-datagram growth is zero.

### Fixed — HIGH-7: `kybernet.edge=permissive` dropped the board to an emergency shell

`_stage_verify_rootfs` re-derived a refusal phase 6c had deliberately declined. Phase 6c
has **three** outcomes, not two: verified; not verified and refused (it powers off, so
phase 7 never runs); and not verified but deliberately continued — because
`readonly_rootfs` was not required, or because permissive mode suppressed the refusal.
Reproduced on live PID-1 QEMU boots of 1.6.12: the serial log reads "PERMISSIVE —
continuing despite the above" and then, three lines later, "required boot stage failed"
and "ENTERING EMERGENCY MODE". The documented recovery path for a board locked out by a
stale root hash did not recover the board — and the operator it strands cannot edit a
config file on the rootfs that failed to verify. The default edge shape hit it too
(`readonly_rootfs` defaults to false), turning "tell me if my rootfs drifted" into "refuse
to boot", the inversion rule 19 exists to close.

Phase 6c now records `_eb_verity_waived`; the stage returns `STAGE_SKIP` there — **not
`STAGE_OK`**, because verification was attempted and did not succeed, and a false COMPLETE
is what `boot_stages.cyr` exists to prevent. The file's own header says 1.5.7 removed this
exact class ("Two gates, opposite verdicts, on one boot"); it came back one predicate down.

### Fixed — three harness gate defects, all of the "cannot fail" family

- **`_ts_of` aborted the entire run when kybernet failed to boot.** It ends in
  `grep | head | awk` under `set -euo pipefail`, so a grep matching nothing exits 1 and
  `set -e` kills the script — and "matches nothing" is exactly the case where PID 1 did
  not start. The harness died before printing one assertion, skipped all five passes and
  deleted its logs, in precisely the scenario it exists to diagnose; the `KYB_MS=-1`
  fallback was unreachable dead code. Standing rule 40, in the place it costs most.
  Verified: `X=$(_ts_of nomatch)` exits 1 without reaching the next line.
- **`ARNESS_STRICT=`** — a dropped `H`, in the assignment whose only job is to give
  `HARNESS_STRICT` a default before the first caller. On any box that had not exported it,
  the first SKIP hit an unbound variable under `set -u`. Invisible because a machine with
  every tool never skips and CI exports it, so the only configuration that could hit it
  was a developer box missing `cryptsetup` or `busybox`.
- **The initramfs staleness check ignored every fixture INPUT**, covering only
  `build/kybernet` and `cyrius.cyml`. Edit a service definition or a credential generator,
  re-run, and it booted the previous initramfs and reported a confident pass for a fixture
  that was never staged — rule 43's defect surviving in the half rule 43 did not cover,
  and it bites hardest during exactly the fixture work rule 27 demands.

### Fixed — LOW-7: standing rule 2 was half wrong, and had been since 1.1.5

`var X[N]` means **different things at local and global scope**. Measured on 6.5.35: two
adjacent globals declared `[4]` are **32** bytes apart and two adjacent locals **8**; at
`[16]`, **128** and **16**. So a local is N BYTES and a **global is N SLOTS (N*8 bytes)**.
No memory-safety defect has come from this because both errors over-allocate — but every
buffer audit since 1.1.5 reasoned from a rule that is false half the time, and the 1.4.2
audit's refutation of the `HANDLED_SIGNALS` finding gave the wrong reason for the right
answer. Rule 2 now states both halves with the measurement.

### Added — standing rules 44, 45, 46

44 (ship an arch, execute that arch), 45 (`deps --verify` is tautological after a
resolve), 46 (build the test input the way the PRODUCER builds it). Also: `release.yml`'s
last `file`-prose grep became an `od` read of `e_machine`, matching `ci.yml` — `file` is
base-image-only and installed by nothing (standing rule 39).

---

## [1.6.12] — 2026-08-26

**argonaut 1.13.8 redep — three things that were unobservable, unschedulable or
unbounded in the long-lived path, plus a gate that could report green for a binary
it never compiled.** Suite 676 assertions. Harness 61 → 62 assertions.
argonaut 1.13.7 → 1.13.8.

### Added — the orphan-reap count is logged, and the fixture is finally ASSERTED

`qemu/build-initramfs.sh` has carried a `kyb-orphan` fixture since 1.6.1 —
`sh -c 'sleep 0.2 & exit 0'`, so the backgrounded child is reparented to PID 1 and
must be collected by init. Reaping a child it did not start is half of what an init
exists to do. The gate's comment said **"NOT ASSERTED"** for eleven releases, and the
reason was real rather than an omission: the count was thrown away **twice**.
argonaut's `init_reap_services` calls `proc_table_reap_orphans_into()` and discarded
the return; and because that runs first and reaps to exhaustion, kybernet's own
`reap_and_log()` found nothing left and stayed silent too. The orphan was reaped
correctly and completely invisibly, so there was nothing for a gate to look at.

argonaut 1.13.8 added `init_last_orphan_count()`. `handle_sigchld` now reads it
immediately after the sweep that fills it and logs `reaped orphans: N`, and the
harness asserts it.

⚠ **The assertion lives in the reactor pass, not the boot pass, which is standing
rule 41.** `handle_sigchld` is reachable from exactly one place — the event loop's
`TOKEN_SIGNAL` arm. `kybernet.harness=1` shuts down at phase 9 *before* the reactor
starts, so under that mode the orphan's SIGCHLD sits queued in the signalfd and is
never handled; asserting it there would fail confidently for a feature that works.

**Verified to go red on the defect it exists to catch:** stubbing
`init_last_orphan_count()` to `return 0` — the pre-1.13.8 discard, exactly — gives
61 OK / 1 FAIL, and the one failure is this assertion.

### Fixed — `qemu/boot-test.sh` could report a green for a binary it never compiled

⚠ **This was found by the injected-defect run above producing 62 OK / 0 FAIL when it
should have failed**, and it is the more useful half of this release. This script has
**never** built `build/kybernet`; it stages whatever is already sitting there. So
"edit source, run `bash qemu/boot-test.sh`" tested the *previous* binary and reported
a confident pass for code that was never compiled.

That is the one channel the inject-the-defect discipline does not cover, because the
discipline's own verification step runs through it. CI cannot see it either — the
workflow builds immediately before invoking the harness — so it is a **dev-box-only**
false green, which is worse rather than better: the dev box is where iteration
happens and where a wrong green costs the most.

The script now fails if any `src/**.cyr` or `cyrius.cyml` is newer than the binary,
naming the offending file and the exact build command. It **fails rather than
rebuilding**, per standing rule 32: rebuilding here would fork a second build path
that could silently drift from the documented `CYRIUS_DCE=1` one, and a gate whose
job is to notice staleness should not also be the thing papering over it.

### Changed — per-service health scheduling is real, so the poll interval means something new

Through argonaut 1.13.7, `init_poll_health` probed **every** service with a health
check on **every** tick: `interval_ms` was parsed from config, stored on the struct
and exposed via `svc_hc_interval`, and read by nothing on the scheduling path. kybernet
could not ask for a subset, which is why 1.6.7 set the poll timer to the *smallest*
configured interval — a service asking for 60 s was probed every 5 s because something
unrelated wanted 5 s.

argonaut 1.13.8's `_hc_is_due` filters per service. `health_interval_from_services` is
unchanged (the minimum is still the right **tick resolution** — a timer slower than the
fastest service's interval would starve it) but what the number *means* changed, and the
comment now says so rather than describing a workaround that is no longer in force.

Why this mattered beyond wasted wakeups: argonaut sizes the watchdog deadline as
`interval * retries + timeout` from the service's **own** configured interval. Under the
old behaviour a service could be probed at a cadence its watchdog was not sized for, and
a mis-sized watchdog in PID 1 kills a healthy service. That is now consistent by
construction.

⚠ A **failing** service is still probed every tick, deliberately: `last_hc` is written
only when a probe passes, because the watchdog measures `now - last_hc` and must fire
when checks stop passing. Writing it on failure would silence the watchdog.

### Changed — the in-memory audit chain no longer grows forever (inherited)

argonaut's `config_audit_retain` now defaults to 0, so `argonaut_init_new` builds a
**streaming** chain. The chain retained a measured **240 bytes per record**, one per
service start/stop/crash and per health probe — ~0.68 MB/day/service of live, reachable
growth in the one arena standing rule 8 says PID 1 never resets. kybernet makes zero
direct `audit_*` calls, so it gets the fix for free and loses nothing it was using.

⚠ Worth recording because it is the trap: **`chain_with_capacity` is not a fix**, and
argonaut checked rather than assumed. `chain_rotate` archives the entries vec into the
chain's `overflow` vec — the entries stay referenced, so memory is *moved*, not freed.
Streaming keeps only the head hash and **linkage is byte-identical**, so `audit_persist`
deployments (default off) verify exactly as before.

### Roadmap

Closes four items: the orphan-reap count (kybernet half), per-service health scheduling,
`audit_log_record` retention, and its `v1.x.x` duplicate. `docs/development/roadmap.md`
carries only what is not done, so they are removed rather than ticked.

---

## [1.6.11] — 2026-08-26

**Deleting a benchmark of dead code, without weakening the gate that forbids it.**
Suite 676 assertions. Benchmarks 57 → 56 (declared). No dep change.

### Removed — `sandbox_from_ruleset` and `_ll_access_to_kernel`

Neither had a production caller. `_ll_access_to_kernel`'s only caller was
`sandbox_from_ruleset`, whose only caller in the entire tree was `src/bench.cyr` — a
chunk of the Landlock surface existing solely to be benchmarked.

What forced the decision rather than leaving it filed: at 1.6.10 that benchmark flagged
a **+20% regression** (2560 → 3075 ns, paired against the 1.6.9 tag) on a release that
never touched `sandbox.cyr`. Pure link-layout movement. **A benchmark of dead code that
fails release gates is worse than no benchmark** — it measures where the linker put
something nothing calls, and it costs a release cycle to prove that each time.

The live per-service path is untouched: `sandbox_from_config` → `_access_to_flags` is
what `kyb_pre_exec` uses, and `kyb-landlock` still proves denial from inside the child.

### Added — `BENCH_REMOVED=<n>`, a declared removal that cannot hide a real one

Deleting a benchmark trips `bench-history.sh`'s shrink check, which exists because a
deleted benchmark leaves the regression gate silently. The fix is not to weaken it.

`BENCH_REMOVED=<n>` declares "I removed exactly n benchmarks on purpose", and **must
match the shortfall exactly** — so a deliberate removal of 1 cannot absorb an unrelated
disappearance that lands in the same run. Verified both directions: undeclared it still
fails (`SHRANK — 56 < 57`), declared it passes with the shrink stated in the log.

### Changed — standing rule 9 rewritten, because its subject no longer exists

The rule kept `_ll_access_to_kernel`'s explicit `if`-ladder and justified it as "the
per-service Landlock path where a miscompile is a PID-1 crash". That was **false**, as
1.6.4 established: the function's only caller chain terminated in `src/bench.cyr`. It
guarded a benchmark while claiming to guard init, for seven releases.

Rule 9 now points at the path that IS live — `sandbox_from_config` → `_access_to_flags`,
a `switch` of `case N: return K` bodies, i.e. the shape the rule itself states was never
affected by the 6.4.62 miscompile — and keeps the actionable part: if a future
`_access_to_flags` ever needs to accumulate flags across cases, write an `if`-ladder
rather than trusting the fix, because that IS the path where a miscompile is a PID-1
crash.

**A rule defended by a false reason survives until someone checks, and then it is worth
less than nothing.**

## [1.6.10] — 2026-08-26

**The last sd_notify verb, and the difference between authentication and authorisation.**
Suite 676 assertions. Harness 58 → 61 properties. No dep change (argonaut 1.13.7).

### Added — `MAINPID=` is honoured, behind two independent checks

The last unhonoured verb, and the one that could not be done by parsing alone. Each
check rejects a different attack.

**1. A bounded parse.** `str_to_int` honours a leading `-` and silently skips
non-digits, so `MAINPID=-1` yields **-1** and `MAINPID=1abc` yields 1. `process_kill`
has no internal `pid > 0` guard — the check is duplicated across its five call sites —
so from PID 1 a claimed pid of -1 handed to `kill(2)` means **every process on the
machine**. `knotify_parse_pid` accepts plain decimal digits only, bounds DURING
accumulation (rule 25 — a long digit run would otherwise wrap onto a small value that
passes a ceiling test), and refuses anything at or above `PID_MAX_LIMIT`.

**2. ⚠ CGROUP MEMBERSHIP — and this is the conceptual half.** `SO_PASSCRED` proves
which process SENT a datagram. It says nothing whatsoever about the pid named INSIDE
it. A service that is authenticated, correctly attributed and entirely legitimate can
still claim `MAINPID=<another service's pid>`, and honouring that would aim kybernet's
supervision — and eventually its kill path — at an unrelated process.

`cgroup_has_pid` consults `cgroup.procs`, the kernel's own membership list for that
service, which the service cannot forge. It answers 0 on EVERY failure — unreadable
file, unsafe name, truncated read — because it gates a privileged action and "could
not tell" must never read as "yes". It compares whole lines, so pid 42 cannot satisfy
a claim for pid 4. The read carries one byte of headroom so a full read is
distinguishable from a truncated one (rule 30).

A refused claim is counted and logged, never fatal: a service naming a pid outside its
own cgroup is misconfigured or hostile, and either way the answer is to ignore the
claim rather than kill anything.

### Added — a fixture that forges a MAINPID from an honest sender

`kyb-notify` now sends `MAINPID=1` — kybernet itself, emphatically not in its cgroup —
and `MAINPID=-1`. It is authenticated and attributed throughout; only the claim is
false. That is precisely the case authentication cannot catch.

Three assertions, because the absence of a crash proves nothing: the cgroup refusal,
the malformed rejection, and a **non-zero `refused-mainpid` counter** confirming the
claims were seen and judged rather than dropped somewhere upstream. That last arm
exists because the first sd_notify harness run at 1.6.3 reported `rejected: 4` with no
way to tell why, and splitting the reasons is what made it diagnosable.

### Known — `sandbox_from_ruleset` is 20% slower, on code this release never touched

⚠ **Real, reproducible, and in a function with no production caller.** Paired samples
from a clean worktree at the 1.6.9 tag versus this tree, same box, back to back:

```
1.6.9:   2597, 2531 ns/op
1.6.10:  3069, 3078 ns/op        (~+20%)
```

`src/lib/sandbox.cyr` is untouched by this release. This is the third benchmark to
behave this way — `strlen(52 chars)` at 1.6.3, `is_mounted` at 1.6.8, now this — all
of them untouched code moving when unrelated code changes size. The likely mechanism is
the same: this release added `cgroup_has_pid` (~50 lines) to `cgroup.cyr` and widened
`NS_SIZE`, shifting layout for everything downstream.

**Zero product impact, by construction rather than by argument:**
`sandbox_from_ruleset`'s only caller in the entire tree is `src/bench.cyr`. Nothing in
production reaches it — that is the roadmap item filed at 1.6.4. Boot span is 182 ms
against a 1200 ms budget.

So a function nothing calls, benchmarked for its own sake, is now failing release
gates. That is a stronger argument for the removal that item already prescribes than
anything written when it was filed: the benchmark is not measuring kybernet, it is
measuring where the linker happened to put dead code. Left in place for this cut
because deleting it must land together with the recorded benchmark COUNT the gate
checks, and that is a separate change made deliberately rather than at the end of
another one.

### Fixed — widening `NS_SIZE` without widening its buffers

⚠ Introduced and caught within the same change, and worth recording because of how it
presented. Adding the MAINPID fields took `NS_SIZE` from 48 to 64 bytes while three
callers still declared `var sc[48]` — so `knotify_scan` wrote 16 bytes past each
buffer. Standing rule 2 exactly: `var X[N]` is N BYTES, not slots.

The test suite did not report a failing assertion. It **stopped**, mid-run, at
`--- notify ---`. A silent halt rather than a red line is what memory corruption looks
like from outside, and it is a far weaker signal than a failure. The buffers now carry
the `NS_SIZE` relationship in a comment rather than a bare number.

## [1.6.9] — 2026-08-26

**Services can finally run as something other than root.**
Suite 676 assertions. Harness 56 → 58 properties. No dep change (argonaut 1.13.7).

### Added — `security.uid` / `security.gid`, and the privilege drop that had no caller

The entire uid/gid half of `privdrop.cyr` was unreachable: `drop_privileges` had **no
caller anywhere in the tree**, there was no config key, and argonaut's
`ServiceDefinition` has no such field — so every service ran as root.

That is not a cosmetic gap. It is precisely why the 1.6.3 sd_notify forgery analysis
concluded the real exposure was **one compromised service forging notifications about
another**: with no uid separation, `SO_PASSCRED`'s uid check excludes nobody. There is
now an actual boundary to check against.

Verified from inside the dropped child, reading its own `/proc/self/status`:

```
NONROOT-Uid:	65534	65534	65534	65534
NONROOT-Gid:	65534	65534	65534	65534
```

All four fields — real, effective, saved-set, filesystem. The **saved-set** value is
the one that matters: had only the effective uid dropped, a compromised service could
`setuid(0)` straight back.

⚠ **THE POSITION IN `kyb_pre_exec` IS REQUIRED, NOT CONVENTIONAL.** The drop is step 4
of six: cgroup → no_new_privs → capabilities → Landlock → **privdrop** → seccomp.

- **After Landlock**, so ruleset construction and `landlock_restrict_self` still run
  as root — no question about whether an unprivileged process can open rule paths
  `O_PATH`, which is exactly how the 1.6.6 fixture failed.
- **Before seccomp**, and this is the constraint that bites: verified that **none** of
  `setuid` / `setgid` / `setgroups` / `setresuid` are in the `basic` allowlist.
  Installing the filter first would make the drop fail `EPERM` — and the service would
  then run as ROOT having been explicitly configured not to. A privilege drop that
  silently does not happen is worse than one never requested, so it also **fails
  closed**: the child exits rather than exec'ing.

**Numeric uids only.** This tree has no `/etc/passwd` reader and PID 1 is the wrong
place to gain one — name resolution at boot means parsing a file that may live on a
filesystem not yet mounted, on the path where failure is unrecoverable.

**`-1` means "not configured", not uid 0.** Conflating them would make an absent key
indistinguishable from an explicit request to stay root. Values are **refused**
outside 0..2^31-1 rather than clamped: a uid is an identity, and silently substituting
a different one is worse than refusing the service (rule 25's principle).

The ids ride on kybernet's own `KybSeccompPolicy`, hung off `svc_def_seccomp`, for the
same reason `landlock_optional` does — no argonaut change, no dep tag.

### Added — a fixture that proves the uid, not the survival

A service that merely starts proves nothing; a root service starts too. `kyb-nonroot`
reads its OWN `/proc/self/status`, so the value is observed from inside the child.

It **cannot** write `/dev/console` — that node is 0600 root, which is itself evidence
the drop worked — so it writes `/dev/shm` (tmpfs `mode=1777`) and a root reader with an
explicit `depends_on` surfaces it. The dependency is load-bearing, not decoration:
without it the wave order is whatever the resolver produces and the reader can run
first, which is the trap that made `kyb-limited` pass on luck from 1.5.5 to 1.6.6
(rule 36).

⚠ The first version of the reader used `sed`, which is **not** among the busybox
applets this initramfs symlinks (`sh ls cat mount ps kill sleep echo dmesg true false
awk cut grep printf`). Fourth fixture this cycle to assume something the environment
does not supply, after `/lib64`, `mawk` vs gawk, and OpenSSL 3.2's ARGON2ID. **When a
fixture shells out, the available command set is part of the environment contract.**

## [1.6.8] — 2026-08-26

**sd_notify READY and WATCHDOG are honoured, not merely observed.**
argonaut 1.13.5 → **1.13.7**.

### Changed — READY=1 now transitions a service, and WATCHDOG=1 refreshes a deadline

1.6.3 built the whole substrate — SO_PASSCRED authentication, pid → service
attribution, a zero-allocation line scanner, five harness assertions — and then had
to log the verbs and discard them, because argonaut had nowhere for them to land.
`init_start_simple` set `STATE_RUNNING` synchronously before returning, so **no
service was ever awaiting a notification.**

argonaut 1.13.6/1.13.7 added `SVC_NOTIFY`, `last_notify` and `watchdog_ms`. So:

- `READY=1` calls `init_notify_ready`, which promotes a `"type": "notify"` service
  from STARTING to RUNNING. It is idempotent and **one-way** — a compromised
  service cannot declare itself un-ready and cascade restarts through everything
  downstream. A `simple` service sending READY gets 0 back, which is normal rather
  than an error: it is just being polite.
- `WATCHDOG=1` calls `init_notify_watchdog`, which refreshes `last_notify` and
  **nothing else**.

⚠ **`last_health_check` remains untouchable by any ping, and that is the point.**
It means "a probe argonaut RAN and OBSERVED passing"; `last_notify` means "the
service SAID it was alive". Letting a self-report satisfy the health deadline would
let a wedged service silence a failure that was actually observed — and
authentication does not cure that, since SCM_CREDENTIALS proves the ping came from
the service, not that the service is honest about its own health.

`MAINPID=` is still parsed, logged and discarded: honouring it needs a bounded parse
(`str_to_int` accepts a leading `-`, so `MAINPID=-1` yields -1, and `process_kill`
has no internal `pid > 0` guard — from PID 1 that is `kill(-1, SIGKILL)`) plus proof
the pid is in the service's own cgroup. Roadmapped rather than half-done.

### Added — `watchdog_ms`, rejected rather than clamped

A per-service sd_notify watchdog deadline, independent of `health_check`. Before
this, the runtime watchdog arm was gated entirely on a health check existing, so
most services had no watchdog at all and `WATCHDOG=1` had nothing to refresh.

Bounded 100 ms … 1 hour and **refused** outside that range, not clamped. A watchdog
is a kill decision: too small and a healthy service is killed for not pinging fast
enough, too large and it is not a watchdog. Silently clamping a typo would hand an
operator a board that kills its own services on a schedule they never wrote — the
same reasoning as the Argon2 parameter bounds at 1.5.9 (rule 25). 0 or absent means
no notify watchdog, preserving pre-1.6.8 behaviour exactly.

`"type": "notify"` needed no parser change: argonaut extended `service_type_parse`,
so kybernet picked it up for free.

### Fixed — the benchmark gate demanded speedups the machine happened to provide

The gate flagged **eleven** regressions on this release, several with IDENTICAL raw
values — `alloc(4 sizes burst): 38 -> 38 ns/op (+15%)`. Not one lived in a file the
release touched. Two separate defects, both in the gate:

**1. Normalisation ran in both directions when it should only run in one.** It exists
(rule 6) so the gate survives a BUSY machine: when the box is slower everything is
slower, and raw comparison would flag dozens of untouched primitives. But an
unclamped ratio also works in reverse — the box quietened, `_calibration` fell
128 → 113, expectations dropped ~12%, and anything that did not speed up
proportionally was called a regression. **The scale may only forgive slowness, never
demand speedup**; it is clamped at 1000 now, so a faster box simply holds code to its
previous absolute figure.

**2. One reference cannot predict benchmarks with different bottlenecks.**
`_calibration` is pure ALU in L1; syscall-bound work is dominated by kernel entry and
the host's mitigations. They do not accelerate together. `getpid` is now a second
reference for the syscall-bound set (`getuid`, `is_root`, `drop_caps`,
`set_no_new_privs`, `secure_pre_exec`, the epoll/timer trio) — the cheapest real
syscall, so it tracks entry/exit cost and nothing else. This closes the roadmap item
filed at 1.6.1.

Together: 11 flagged → 1.

### Known — `is_mounted` really is ~13% slower, and it is layout, not logic

⚠ **Recorded rather than dismissed, because it is real.** Paired samples from a clean
worktree at the 1.6.7 tag versus this tree, same box, back to back:

```
1.6.7:  4302, 4061, 4029 ns/op
1.6.8:  4548, 4547, 4926, 4589 ns/op        (~+12.6%)
```

`mount.cyr` is untouched by this release. The cause is almost certainly layout: this
release added ~50 lines to `notify.cyr`, a helper to `svc_config.cyr`, and — most
relevantly — rewrote **52 log string literals** from UTF-8 em-dashes to ASCII, which
shrinks each by two bytes and shifts `.rodata` for everything after it. `is_mounted`
scans a 2 KiB table and is the most cache-sensitive benchmark in the suite.

**No product impact:** kybernet's own boot span is 166 ms against 167 ms at 1.6.7 —
the `KYB_MS` metric that exists precisely because microbenchmarks report properties of
the binary and the machine rather than of the code (rule 37).

I first leaned toward calling this bimodal noise, because the recorded history does
oscillate (3941 / 4479 / 4479 / 3942 / 4547) on unchanged code. The paired test
refuted that: the baseline tree is consistently ~4130 and this one consistently
~4650. Two modes exist AND the release moved between them. Roadmapped, because a
benchmark that has now needed three interventions — it read the host's real mount
table at 1.6.1 (+641% on a runner), got a fixed 2 KiB table, and is still the one
that moves — is telling us something about its design.

### Changed — the harness now asserts a STATE TRANSITION, not a log line

`kyb-notify` is `"type": "notify"` with `watchdog_ms: 30000`, so it is left
STARTING and its own authenticated READY=1 is what promotes it.

⚠ The assertion matches the PROMOTION string, with an explicit middle arm: if the
old observation line appears WITHOUT the promotion, that is a **failure**. Matching
the old string would have passed against a completely broken feature — which is not
hypothetical. **argonaut 1.13.6 shipped `SVC_NOTIFY` with no dispatcher arm routing
to it, so every notify service was marked STATE_FAILED with "unknown svc type", and
this assertion is what caught it.** argonaut's own test had simulated the start path
by setting the state directly, so 22 green assertions said the feature worked.

## [1.6.7] — 2026-08-26

**A config key that mis-sized a watchdog, and a dep bump that made a test fail correctly.**
Suite 667 → 676 assertions. argonaut 1.13.4 → **1.13.5**.

### Fixed — `health_check.interval_ms` was parsed, stored, and never reached the timer

The reactor polled on a hardcoded 30 s timer, so a service asking for 5 s got 30.
`config_log_console` and `boot_timeout_ms` were the same shape at 1.6.4; this is
the third key in that family.

⚠ **It is not merely a slow poll.** argonaut sizes the runtime watchdog deadline as
`interval * retries + timeout` from the service's OWN configured interval. A service
asking for 5 s and polled at 30 s therefore carried a watchdog sized for a cadence
it never received — **it could be killed for being late when it was the poller that
was late.** The key was silently load-bearing for something other than latency.

The health timerfd is necessarily created at phase 5, before the config is parsed at
phase 6, so `eventloop_rearm_health` re-arms the SAME fd afterwards — keeping the
epoll registration and the level-triggered drain contract (rule 13) untouched.

⚠ **This is a poll FLOOR, not per-service scheduling, and the code says so.**
argonaut's `init_poll_health` checks every service with a health check on each tick
and kybernet cannot ask it for a subset. The timer therefore takes the SMALLEST
interval any service requested:

- no service is polled more slowly than it asked for — the defect being fixed;
- a service that asked for a LONGER interval is polled more often than requested.
  Over-polling a health check is wasteful, not wrong.

True per-service scheduling needs argonaut to accept a due-time filter, and is
roadmapped rather than faked here. Clamped to [1, 30] s: below 1 s the reactor
spends its life polling, and 30 s is the historical default so a config with no
health checks behaves exactly as before. Intervals round UP, so 1500 ms polls at
2 s rather than 1 s.

The computation lives in `src/lib/svc_config.cyr`, not `main.cyr`, so the test
binary can reach it (standing rule 34) — six unit tests cover the min-selection,
both clamps, the rounding, and the two no-health-check paths.

### Changed — argonaut 1.13.5

Four fixes, all of which were argonaut discarding information it already had:

- **`enum SocketType` had no values.** cyrius numbered it from 0 against the
  kernel's 1/2, producing a `duplicate symbol … conflicting value` warning on every
  build of BOTH repos. Now gone.
- **The orphan sweep discarded its reaped pids**, so a service exiting between its
  own probe and the sweep kept a `STATE_RUNNING` entry holding a freed pid forever
  — and any process recycling that pid was then attributed to that service.
- **`notify_try_recv_authenticated` collapsed four outcomes into `0`** and threw
  away the authenticated sender pid. Its drain `break`s on `0`, so one forged
  datagram per tick starved every legitimate message behind it.
- **A zero-length datagram ended the drain early** — legal on `AF_UNIX SOCK_DGRAM`,
  consumed by `recvmsg`, and misread as "queue empty".

### Changed — a 1.6.3 test correctly went red, and that is the point

`test_knotify_socket_constants` asserted `SOCK_DGRAM == 1`, pinning the BROKEN
state: argonaut's unvalued enum made the bare name resolve to `SOCK_STREAM`'s real
value. argonaut 1.13.5 fixed it, so the assertion failed on the dep bump — exactly
what a test that documents a known-wrong value is for.

It now asserts the correct values, with the history in the comment so the change of
meaning is legible. kybernet's local `SOCK_DGRAM_TYPE = 2` is KEPT even though the
collision is gone: it costs nothing, states the intended value at the one call site
that matters, and means a future dep regression cannot silently turn kybernet's
datagram socket into a stream socket.

## [1.6.6] — 2026-08-26

**The last confinement mechanism with no fixture, and a gate that had been passing by luck.**
Suite 667 assertions. Harness 53 → 55 properties. argonaut 1.13.3 → **1.13.4**.

### Changed — argonaut 1.13.4

Picks up two per-tick arena leaks fixed there: `init_check_watchdog` (304 bytes per
10 s watchdog tick — 2.63 MB/day on a completely idle board) and `init_poll_health`
(a vec per 30 s health tick). Both now iterate their map in place and allocate
lazily; measured at 152 bytes total across 2000 calls each, i.e. one memoized vec
and nothing after. Verified present in the resolved lib rather than assumed from
the tag.

1.13.4 also repairs argonaut's test runner, which had been compiling and running
**nothing** since 1.13.0 while reporting success — see that CHANGELOG. Every
argonaut version kybernet has consumed for the last five releases had no test
coverage behind it.

⚠ Contract note carried across: argonaut's idle paths now return a SHARED memoized
empty vec. kybernet only reads it (`vec_len`/`vec_get` in `handle_health_tick` and
`handle_watchdog_tick`), which is safe; do not mutate a returned result vec.

### Added — `kyb-landlock`, the fixture standing rule 27 required

`grep -rn landlock qemu/` returned **nothing**. `kyb-confined` covered capabilities
and `no_new_privs`; `kyb-seccomp` covered the filter; the third confinement
mechanism reached `landlock_restrict_self` through `kyb_pre_exec` with nothing
asserting it did anything — the exact shape in which `"seccomp": "basic"` shipped
for three releases killing every service it was applied to.

⚠ **THE ASSERTION IS THE DENIAL, NOT THE SURVIVAL.** The service is granted
read-exec on `/bin`, `/lib64`, `/usr` and read-write on `/dev`, with `/etc`
deliberately excluded. It then reads one path inside the rule set and one outside,
reporting both from INSIDE the confined child. "The service ran" proves nothing —
an unconfined service also runs. Requiring both outcomes makes it falsifiable in
both directions: an inert sandbox fails the outside check, a wrong ruleset fails
the inside one.

It sets `"landlock_optional": false`, so on a pre-5.13 kernel the service fails
closed rather than starting unconfined — which surfaces as a missing line, not a
false pass. That is rule 29's middle arm, the one that looks like success.

**Getting this wrong twice was instructive, and CI caught what local runs could
not.** The first version granted `/bin` only; Landlock is default-deny, so the
child could not reach its loader or `/dev/console` and failed to start — correctly
and loudly, because `landlock_optional` was false. The second version added
`/lib64` and passed **here** while failing on **the runner**, and the reason is the
whole point of standing rule 39:

`/lib64` existed in the image only when the build host's busybox was DYNAMIC,
because the libc-staging branch created it. Arch (dynamic busybox) produced an
image with it; Ubuntu's `busybox-static`, which CI installs, produced one without.
Same script, two shapes. Since `_landlock_add_path` opens every rule path `O_PATH`
and fails the entire ruleset if it cannot, the fixture's rule set was a function of
the machine that built it.

The fix removes the dependency rather than papering over it: the fixture is now a
**cyrius binary** (`qemu/landlock-fixture.cyr`), which links no libc and needs no
loader, so its rule set collapses to `/usr` + `/dev` and holds on any host.
Verified under CI's shape by emptying `/lib64` and `/usr/lib` locally. `/lib64` is
still created unconditionally so the two images match, but nothing depends on it.

⚠ A wrong turn worth recording: the first attempt to reproduce the CI failure
emptied `/lib64` on an image with a DYNAMIC busybox — which breaks the exec itself,
not Landlock, and so proved nothing about a runner whose busybox is static. A
reproduction that fails for a different reason than the thing being reproduced is
worse than no reproduction.

### Fixed — a confinement failure that said nothing

`kyb_pre_exec` returned `1` on a Landlock failure with no diagnostic at all, so the
operator saw only `FAILED to start: <service>`. That cost a full CI round trip to
diagnose. It now `kmsg`s which mechanism failed and names the overwhelmingly common
cause — a rule path that cannot be opened — and separately reports the pre-5.13
"no Landlock and landlock_optional=false" case. `kmsg` rather than `klog` because
this runs in the pre-exec child, whose stdout belongs to the service.

### Fixed — a cgroup control-case assertion that had been passing by luck

Adding a service to the fixture set broke `LIMIT-unlimited`, and the cause was not
the new service. `kyb-limited` reads **another service's** cgroup
(`/sys/fs/cgroup/kybernet.slice/kyb-live/memory.max`) as its unlimited control case,
and had **no `depends_on`** — so it only ever worked because the wave resolver
happened to order `kyb-live` first. Adding an unrelated service reshuffled the waves
and the file was not there yet.

Standing rule 36 — *a gate must not assert the outcome of a race* — green since
1.5.5 purely on ordering luck. Fixed with an explicit `depends_on: ["kyb-live"]`
and a comment saying why it is load-bearing, rather than by re-ordering the config
so the luck holds.

Worth recording the shape: adding a fixture did not cause a bug, it **revealed**
one. A gate that passes for accidental reasons is indistinguishable from a gate
that passes for real reasons, right up until something perturbs it.

## [1.6.5] — 2026-08-26

**A per-SIGCHLD arena leak that needed no socket, no credentials and no config.**
Suite 667 assertions. Harness 53 properties. No dep bump — argonaut stays 1.13.3
here; its own 1.13.4 (two matching per-tick leaks) needs a tag before kybernet
can consume it.

### Fixed — `reap_zombies` leaked 152 bytes on EVERY SIGCHLD

`var results = vec_new();` sat BEFORE the waitpid loop, so a SIGCHLD that reaped
nothing still cost a full vec — a 24-byte header plus a 128-byte 16-slot backing
array. In the one arena PID 1 never resets (standing rule 8) that is permanent
growth, and `alloc` mmaps a fresh 256 MB chunk on overflow, so the terminal state
on real hardware is host OOM with an unkillable PID 1.

**It is the most reachable leak found so far.** The 1.6.3 notify leaks at least
required reaching a 0700 socket. This one needs no socket, no credentials and no
configuration: any process that forks a child and lets it die delivers a SIGCHLD
to PID 1, and a double-fork reparents grandchildren here forever.

The idle path now returns a memoized empty vec and allocates lazily — the exact
treatment argonaut's `proc_table_reap` already carried, commented "The idle path
now allocates nothing." kybernet's reaper was the same shape without it.

Measured: **152 bytes total across 2000 calls**, down from 304,000. Idle cost is
now zero; 168 bytes only when a process is genuinely reaped.

⚠ The returned empty vec is SHARED. It is never mutated and callers must not
mutate it; `reap_and_log` only reads it.

### How it was found, and why nothing caught it

By measurement, not reading — a probe diffing `alloc_used()` across 2000 calls.
Neither the 667-test suite nor the 53-property harness could see it: fixture-scale
traffic is a handful of SIGCHLDs, and 152 bytes each is invisible there. That is
the same blind spot that hid both 1.6.3 leaks.

Three further per-tick leaks were confirmed in argonaut by the same method and
fixed there (see argonaut 1.13.4): `init_check_watchdog` at 304 B per 10 s tick
and `init_poll_health` per 30 s tick. Combined with this one, roughly **1.7 MB/day
of permanent growth on a completely idle board.**

### Deliberately not fixed — `audit_log_record` retains

240 bytes per crash event, and it **retains** rather than merely leaking arena:
a probe ended with `audit_log_len == 1006`, i.e. live reachable data-structure
growth. Trimming an audit chain is a retention-policy decision with security
implications, not a mechanical fix. Roadmapped rather than decided in passing.

## [1.6.4] — 2026-08-26

**Config keys that were parsed and never consulted, and code with no callers.**
Suite 660 → 667 assertions. Harness 50 → 53 properties. No dep change (argonaut stays 1.13.3).

### Fixed — `log_to_console` was parsed, stored, copied on reload, and ignored

`config_log_console` had exactly **two readers in the whole tree**: its own definition and the
reload copy. `klog`/`klog2` wrote to `STDERR_FD` unconditionally, so `"log_to_console": false`
did nothing at all. The 1.5.0 note said the value "was ignored entirely" — only the *spelling*
was fixed then (a string compare against `"false"`), never the behaviour.

Measured in a real boot: **43 console lines with it on, 6 with it off**, and those six are
precisely the pre-config-load lines plus a final line announcing that logging is going quiet.

Deliberately NOT gated: `kmsg()` (dmesg is a separate channel with its own consumer, and
suppressing console chatter must not erase the record read after the fact), the structured log,
and the emergency password prompt, which opens its own descriptor via `console_open_rw()` and
never goes through `klog` (rule 20). The flag defaults ON because everything before phase 5 runs
before the config is parsed, and a board that fails there must still be able to say so.

### Changed — `boot_timeout_ms` is consulted, and honestly labelled a BUDGET not a timeout

`config_boot_timeout` previously had two readers, the reload copy and one unit test. It is
checked at every boot-stage boundary now, but the code says plainly what it cannot do:

- It **cannot interrupt a hung stage.** Phase 7 runs before the reactor and the signal mask is
  blocked in favour of signalfd, so there is nothing to deliver an alarm to.
- It **can** notice at each boundary that the boot has already overrun — the slow board, the
  retrying dependency, the degrading disk, which are the cases that actually occur.

It logs once and **continues** rather than dropping to the emergency shell: a boot that is
merely slow is still a boot, and turning a slow disk into an unbootable board would be a worse
failure than the one being reported.

### Removed — dead chains, after checking which ones were actually dead

⚠ **The roadmap entry overstated this, and deleting from it blind would have broken the build
twice.** Two named symbols were live:

- `edge_boot_verity_ok` — read by `boot_stages.cyr:89` since 1.5.7.
- `cgroup_apply_limits` (live, `cglim_*`) sits one word from `cgroup_apply_resource_limits`
  (dead, agnostik's `rlim_*`). Deleting by name similarity would have removed the limits path
  the harness asserts.

Actually removed: `cgroup_setup_agent` (zero callers) and the two functions only it reached,
`move_to_cgroup` and `cgroup_apply_resource_limits` — all superseded at 1.5.5 by the child-side
`_kyb_join_cgroup` (rule 16), since a parent-side move is unavoidably late and cgroup v2 charges
memory on first touch without migrating charges. `cgroup_apply_resource_limits` was **standing
rule 14's hazard in person**: it read agnostik's `rlim_*` accessors, while `svc_def_rlimits`
returns a struct argonaut fills to its own incompatible layout — a plausible-looking function
that reads `nofile` as `max_memory`. Also removed `any_failures` and five zero-caller accessors
(`edge_boot_elapsed_ms`, `edge_boot_pcr_mismatches`, `edge_hash_device`, `edge_luks_device`,
`edge_expected_pcrs`), two of which carried comments claiming "main reads these … in the boot
summary". There has never been a boot summary.

### Fixed — standing rule 9 was defended by a false reason

The rule kept the explicit `if`-ladder in `_ll_access_to_kernel` because it was "the per-service
Landlock path where a miscompile is a PID-1 crash". Verified: `_ll_access_to_kernel` has exactly
one caller, inside `sandbox_from_ruleset`, and **`sandbox_from_ruleset`'s only caller in the tree
is `src/bench.cyr`**. The live per-service path is `sandbox_from_config` → `_access_to_flags`,
which is a `switch` of `case N: return K` bodies — the shape rule 9 itself states was never
affected by the 6.4.62 miscompile.

So the rule was protecting a benchmark while describing it as guarding PID 1. The ladder stays
(it is correct and costs nothing) and the rationale is rewritten, because a rule defended by a
false reason is one bad day from being deleted for the right one. That the Landlock surface is
benchmark-only is now its own roadmap item.

### Added — the quiet harness pass, with a falsifiability guard

`log_to_console` reaches a syscall, so rule 27 applies. The pass boots a second image identical
to the first but for that one key.

⚠ **The guard is the whole design.** "kybernet printed nothing" is also exactly what a board
that died before phase 1 looks like, so an assertion that only counts absent lines cannot fail
correctly. The pass requires **both** that kybernet's own output collapses **and** that a line a
*service* wrote to `/dev/console` is still present — proving the boot reached phase 8 while
kybernet stayed quiet — plus that the transition was announced.

### Fixed — two harness helpers were defined below their callers

`_skip_or_fail` and `_assert_no_panic` lived below the boot and reactor passes. That is why the
`veritysetup` skip could not reach `_skip_or_fail` and silently ignored `HARNESS_STRICT` (noted
at 1.6.1), and adding the quiet pass put a third caller above the definitions. A shell function
used before its definition is not a syntax error — it is an unbound command at runtime, inside a
failure branch, under `set -e`. Both are now defined above every pass.

## [1.6.3] — 2026-08-25

**sd_notify was received, classified, logged and discarded — and leaked memory doing it.**
Suite 632 → 660 assertions. Harness 45 → 50 properties. No dep change (argonaut stays 1.13.3).

### Fixed — a root-triggerable memory-exhaustion DoS against PID 1

`notify_read` did `var buf = alloc(512);` on **every datagram**, on the reactor hot path,
in the one arena PID 1 never resets (standing rule 8). Every service runs as root —
argonaut's `ServiceDefinition` has no uid field — so any service could send datagrams in
a loop and permanently consume 512 bytes each until the 256 MB arena was gone, after
which every other allocation in PID 1 begins failing. It also fed an **unchecked** `alloc`
return straight into `store8(buf + n, 0)`; `alloc` returns 0 on exhaustion, so the failure
mode was a write through a null pointer in the one process the kernel will not let die.

One static buffer now, allocated once.

⚠ **The first version of this fix did not fix it, and an adversarial review of this
release caught that before it shipped.** Removing the 512-byte `alloc` from `notify_read`
left a *new* per-datagram allocation on the same path: `kyb_notify_service_for_pid` called
`init_service_names(g_init)` for every message, and that is `map_keys` — a `vec_new()` (24-byte
header + 128-byte backing array) plus a push per service, **every call, nothing freed**.
Measured at **152 bytes per datagram** with 8 services, and 408 above 16 once the vec grows.
Same arena, same root-only actor, same terminal failure; 70% smaller. **A reduction is not a
fix**, and the heading on this section would have been false.

Service names cannot change without a reboot — `reload_config` explicitly refuses service
changes — so the list is now built **once**, after services start, and reused. The
per-datagram path allocates **nothing**: receive buffer, status buffer and scan slot are all
static, and `klog2` does not allocate.

Also guarded `_u64_str` (`src/lib/console_io.cyr`), which did an **unchecked** `alloc(24)` and
then wrote through it — the identical shape this release removed from `notify_read`, one file
over, reached by every `klog2` that formats a number. It degrades to `"?"` instead of faulting.

⚠ **And the obvious fix would have made it worse.** Two of three investigation lanes
recommended routing through argonaut's `notify_parse`. Measured, that allocates **840
bytes per datagram** (a `NotifyMessage`, a str-keyed hashmap, then two `str_clone`s and up
to twelve `str_from`s per line, none freed) — replacing a 512-byte leak with an 840-byte
one while looking like the principled fix. kybernet scans the buffer in place instead,
with zero allocation.

### Fixed — any service could forge notifications about any other service

`notify_read` called `recvfrom` with a NULL `src_addr` and nothing anywhere set
`SO_PASSCRED`, so no datagram carried the sender's identity and every message was believed.
The roadmap described this as "any process on the box can forge any message"; the real
shape is narrower and worse. `/run/kybernet` is mode 0700, so non-root cannot reach the
socket at all — but every service runs as root, so the actual exposure was **one
compromised service forging notifications about a different service**.

Now: `SO_PASSCRED` at bind (failing closed — a socket that cannot authenticate is refused
rather than silently dropping 100% of legitimate traffic), and a `recvmsg` that requires
`SCM_CREDENTIALS`. Attribution is pid → service via the kernel-vouched ucred, never the
`MAINPID=` field inside the message, which is attacker-controlled by definition.

kybernet's receive is deliberately **stricter than argonaut's**: it checks `MSG_CTRUNC`
and `cmsg_len`, neither of which argonaut checks, and returns distinct codes for *empty*
versus *rejected*. That distinction is not cosmetic — argonaut's own drain `break`s on
rejection because it collapses both into `0`, so one forged datagram per tick would starve
every legitimate message queued behind it.

### Fixed — the parser could not see a readiness notification a real service sends

`knotify_classify` compared at offset 0 and returned the first match. An sd_notify datagram
is newline-separated `key=value` lines and carries several at once, so:

```
"STATUS=starting up\nREADY=1\n"  ->  NOTIFY_STATUS   (READY silently lost)
"READY=10"                        ->  NOTIFY_READY    (a prefix, not the value)
```

`STATUS=…\nREADY=1` is the ordering systemd's own documentation shows. Replaced with a
line-oriented, allocation-free scanner comparing whole values, plus
`knotify_status_sanitize` — `STATUS=` text reached `klog` **raw** before this, so a service
could emit terminal escapes or embedded newlines that forge additional log lines on PID 1's
console.

### Changed — WATCHDOG=1 and MAINPID= are refused, deliberately

Both are parsed, attributed and logged; neither changes state.

**WATCHDOG=1** — the only refreshable deadline is `managed_svc_last_hc`, which already
means *"the last health check PASSED"*. Refreshing it on a self-reported ping would let a
wedged service silence a probe kybernet actually ran and observed failing. Authentication
does not cure that: it proves the ping came from the service, not that the service is
honest about its own health. Needs a separate `last_notify` field in argonaut; roadmapped.

**MAINPID=** — verified by execution: `str_to_int` honours a leading `-` and silently skips
non-digits (`MAINPID=-1` parses to `-1`), and `process_kill` has no internal `pid > 0`
guard. From PID 1 that is `kill(-1, SIGKILL)` — every process on the machine.

Also honest about scope: at argonaut 1.13.3 **READY=1 cannot change managed state**.
`init_start_simple` sets `STATE_RUNNING` synchronously before returning and there is no
notify service type, so no service is ever left awaiting a notification. `init_service_ready`
is a read-only predicate that marks nothing — the roadmap entry's framing of it as a
readiness sink was wrong. READY is an authenticated, attributed, audited observation here.

### Removed — a hand-rolled per-arch syscall table whose fold-out trigger fired five releases ago

`enum SockSysNr` promised *"fold these out when sys_socket/sys_bind/sys_recvfrom land in the
stdlib"*. All three had landed, arch-dispatched, with byte-identical numbers — which is why
the duplication never warned. Closes a second roadmap item.

### Added — the harness pass that did not exist (standing rule 27)

`grep -rn notify qemu/` returned **nothing** before this: kybernet bound the socket,
registered it with epoll and wrote a handler, and no release gate had ever delivered a
single datagram to it. Identical shape to `"seccomp": "basic"`, which shipped for three
releases killing every service it was applied to.

`qemu/notify-fixture.cyr` sends four datagrams as a real supervised service so the kernel
stamps credentials kybernet can verify. Five assertions, in the **reactor** pass.

### Benchmarks — three notify microbenchmarks regressed, explained (standing rule 6)

The gate flagged these and they are real. Recorded here with numbers rather than waved off,
because rule 6 permits explaining a regression only if the explanation is evidenced.

```
knotify_classify(READY)    16 ->  71 ns/op
knotify_classify+value     52 -> 196 ns/op
notify_status_value(2)     21 -> 155 ns/op
```

**The old numbers were the cost of being wrong.** The 16 ns classifier was one 7-byte
`memcmp` at offset 0, and it silently lost `READY=1` whenever a `STATUS=` line preceded it
— the ordering systemd's own docs show — and accepted `READY=10` as readiness. Any correct
implementation has to walk lines. These three functions are also compatibility **shims kept
for the existing assertions**: the production path (`handle_notify_msg`) calls `knotify_scan`
once per datagram and never calls `strlen` at all.

⚠ **The first two attempts to close the gap made it worse, both times because I reasoned
instead of measuring.** Recorded so the next person skips the detour:

- Five separate buffer walks (four `knotify_flag` + one `knotify_field`) where the old code
  did one `memcmp`. Replaced with a single pass.
- The single pass came out **slower** (138 ns vs 75). Cause, measured:
  **`memset(48)` costs 67 ns/op; six explicit `store64`s cost 4** — a 16x difference, and
  roughly half the total call cost on a 7-byte datagram. `memset` is a length-generic loop
  with call overhead that loses badly at small fixed sizes. Worth knowing repo-wide.

**On `strlen(52 chars)`, which the same runs flagged at +39% and which this release does not
touch.** Recorded in full because the investigation refuted five plausible explanations and the
sixth is uncontrollable — the next person should not repeat the first five.

Reproducible at calibration parity (131 vs 132), and NOT an artefact of benchmark order: with a
cut-down bench running only the calibration loop and `strlen`, an unmodified worktree measures
**28 ns** and this tree measures **39 ns** on the same box, back to back. Ruled out by direct
experiment:

| hypothesis | test | result |
|---|---|---|
| branch-predictor state | 1M `strlen(7)` calls before `strlen(52)` | 26 vs 26 — refuted |
| code size | 60 dead functions added to the baseline | 28 — refuted |
| string literals / rodata | 5 literals added to the baseline | 27 — refuted |
| a dynamic `strlen` caller | one added to the baseline | 27 — refuted |
| `bench.cyr` layout | dead function inserted before the notify benches | still 39 — refuted |
| benchmark order | strlen-only binary, both trees | 28 vs 39 — **order excluded** |

There is exactly one `strlen` in the link set (`lib/string.cyr:6`), so this is not a duplicate
symbol winning differently. The same machine code runs at 28 in one binary and 39 in another,
and the binary is 14.6 KB larger — leaving **code placement/alignment of strlen's hot loop** as
the remaining class. That is a real microarchitectural effect, not a semantic regression, and it
may flip back on any unrelated future edit.

**No product impact, measured:** kybernet's own boot span is **156 ms against 153 ms at 1.6.1**
(the harness's `KYB_MS`, which exists precisely because microbenchmarks report properties of the
machine and the binary rather than of the code — standing rule 37). Left explained rather than
"fixed", since there is nothing here to fix; if it moves again it should be re-investigated
rather than assumed to be this.

### Fixed — a diagnostic that could abort the entire harness run

`boot-test.sh` runs under `set -euo pipefail`. Its failure-branch diagnostics are
`echo … | grep … | head -N` pipelines, and a grep that matches **nothing** exits 1, which
under `pipefail` + `set -e` **ends the script**. So the first failing assertion whose
diagnostic had nothing to print killed the run then and there — skipping every remaining
assertion, the reactor pass, the edge pass and both auth passes, and reporting one failure
as though it were the only one. That fired for real while adding the assertions above.

Standing rule 38 in a new form: a gate must not be able to suppress a different gate, and a
*diagnostic* must never be able to end the run. 21 of these existed; all are guarded now.

## [1.6.2] — 2026-08-25

**Code that does nothing, and docs that say it does.**
Suite 632 assertions. Harness 45 properties. argonaut import list 13 → 12 modules;
no dep version change (argonaut stays 1.13.3).

### Removed — boot phase 6b was a provable no-op with three defects

`execute_tmpfiles()` and `enum TmpfileType` are gone from `main.cyr`, along with the
phase 6b call site and the `src/tmpfiles.cyr` entry in argonaut's import list.

**It could never have run.** `config_tmpfiles(cfg)` is a getter; there is no
`config_set_tmpfiles` anywhere in argonaut, and the only write to that field in either
tree is `store64(cfg + 56, vec_new())` inside `argonaut_config_default()`
(`argonaut/src/types.cyr:1006`). No `tmpfiles` key was parsed in any kybernet source.
So the loop body had never executed once, in any release.

**And it was wrong three ways if it ever had:**

- `TMP_TOUCH = 2` aliased argonaut's `TMP_DEVICE = 2`. argonaut's enum is *unvalued*, so
  cyrius numbers it 0/1/2, and the only doubly-defined name — `TMP_SYMLINK` — holds the
  same value in both. There was therefore **no `conflicting value` warning to catch it**.
- The touch arm read offset `+16` as `mode`. In argonaut's `TmpfileEntry`
  (`{entry_type@0, path@8, target@16, mode@24, uid@32, gid@40, …}`) that is `target`, a
  `Str` pointer, which was then passed as the mode argument to `sys_open`.
- It passed the boxed `Str` at `+8` straight to `sys_mkdir` as a cstr (standing rule 3).
- A fourth, previously unfiled: the symlink arm discarded `sys_symlink`'s return and
  incremented `created` unconditionally, so a failed symlink counted as a success.

**Why deleted rather than built.** The need is real — `/run` is a fresh tmpfs every
boot, and `aethersafha`, which kybernet starts *by default* in `BOOT_DESKTOP`, binds
sockets under `/run/agnos/{agents,plugins}` and contains no `mkdir`. But kybernet
already ships the mechanism for it: a `"type": "oneshot"` service, wave-ordered,
cgroup-placed, supervised, and covered by six of the nine QEMU fixtures. A service with
no `security` block runs unconfined as root and can `mkdir`/`chown`/`chmod` freely.
Building tmpfiles instead would have put a new root-privileged filesystem-mutation
surface — config-driven, needing a JSON schema, a path validator and a symlink-safe walk
— inside the least recoverable process on the machine, to buy what one config object
already buys. The roadmap item is now "port `agnos-init.sh`'s `setup_directories()` to a
oneshot", with the two real blockers named.

No harness change: phase 6b emitted no `kmsg`, so no marker moves, and standing rule 27
does not apply to a deletion. Its non-applicability is part of why deleting won.

### Fixed — two audit findings that cleared this code for the wrong reason

Both prior audits looked at `execute_tmpfiles` and let it through. Both reached the right
operational verdict — nothing reached a syscall — via reasoning that does not hold, and
both are now retracted in place rather than edited, so the record shows what was believed
and when it was corrected.

- `docs/audit/2026-05-11-audit.md` cleared path injection because "tmpfile paths come
  from `config_tmpfiles()`, also argonaut-validated". Nothing populates that field, and
  the validator argonaut ships (`validate_tmpfile_entries`) has **zero callers in either
  tree** — it describes a function that has never run.
- `docs/audit/2026-08-24-audit.md` listed "tmpfiles Str-as-cstr" among findings "refuted
  against the actual code". The defect was real; what was true is that it was
  unreachable.

**The lesson, recorded because it generalises: "unreachable" and "correct" are not the
same verdict.** Filing the first as the second is what let three defects sit in
`main.cyr` for the lifetime of the function — and "it's validated" is an active
invitation to the next person to wire up the parser.

## [1.6.1] — 2026-08-25

**Gates that could not fail, and the kernel panic the first new one found.**
Suite 608 → 632 assertions. Harness 44 → 45 properties. 55 → 57 benchmarks.
argonaut 1.13.2 → 1.13.3; no other dep change.

⚠ The first cut of this release failed its own new benchmark gate, and the
three benchmark fixes below are the result. They are folded in here rather
than split into a follow-up: a release whose CI went red did not ship, so
there is one 1.6.1 and this is it.

1.6.0 shipped four defects that had survived three releases, and every one of
them survived because a gate could not see it or could not go red. This
release is about that, and it justified itself on the first fixture.

### Fixed — argonaut's watchdog kill path segfaulted PID 1 (argonaut 1.13.3)

Adding a service with a failing health check to the harness produced, on the
very first run:

```
Kernel panic - not syncing: Attempted to kill init! exitcode=0x0000000b
```

`init_enforce_watchdog` took the **cstr** view of the timed-out service name
and passed it to `proc_table_pid(name)` — but every `proc_table_*` entry point
does `str_data(name)` internally, because they take a **boxed Str**. It loaded
the first eight characters of `"kyb-health"` *as a pointer* and handed that to
`map_get`. Standing rule 3, in the dep.

**Why nothing had ever caught it.** `init_check_watchdog`'s only runtime arm
is health-check driven and `init_enforce_watchdog` is reachable from nowhere
else, so with no `health_check` in any argonaut test or any consumer fixture,
the function had **never executed** — not once, in any release of either repo.
The corollary is worth stating on its own: **with no `health_check` configured
there is no watchdog at all.**

argonaut 1.13.3 fixes it and adds `tests/tcyr/watchdog_kill.tcyr`, which
drives the path with a real proc-table entry and is **verified to fail on the
unfixed source with exit 139 (SIGSEGV)** — it cannot fail an assertion there,
because a wild dereference has no other way to present.

### Fixed — six gates that could not turn the build red

- **The QEMU harness could not fail CI.** `continue-on-error: true`, and an
  unreadable `/dev/kvm` set `skip=1` so every later step no-oped and the job
  went green having executed nothing. It is a hard gate now; a genuinely
  unavailable prerequisite **fails** with a reason instead of passing
  silently (`ALLOW_HARNESS_SKIP=1` to override).
- **28 of the harness assertions never ran in CI.** The job installed
  `qemu-system-x86 cpio` only, so `build-initramfs.sh` dropped all three edge
  and auth fixtures and passes 3, 4a and 4b skipped — including both
  credential formats CLAUDE.md rule 26 says are gated. Now installs
  `cryptsetup-bin` and `busybox-static`.
- **A skip and a pass looked the same.** New `HARNESS_STRICT=1`, which CI
  sets: a missing fixture there means fixture *generation* broke, which is
  exactly the regression class a silent SKIP hides.
- **The bench regression gate was never run by CI at all.** `grep -rn
  bench-history .github/` returned nothing. It could not have been a gate
  before 1.6.0 made it load-tolerant; now it runs with `RUNS=5`, advisory on
  pull requests and enforced on the release path.
- **The aarch64 build silently no-oped** on a toolchain without the backend,
  and `release.yml` then published with no aarch64 artifact — while README
  and CLAUDE.md both say both architectures are release-gated. Both now fail,
  and the release additionally checks the artifact really is an aarch64 ELF.
- **`cyrius test` asserted `0 failed` but not the count**, so a suite that
  silently shrank passed trivially. The floor now comes from CLAUDE.md.

### Fixed — CI's security scan was decoration

`scan "raw system()" '\bsystem\s*\('` passed an ERE pattern to BRE `grep`,
where `\(` **opens a group**. grep exited 2 with "Unmatched ( or \(", stderr
was discarded and the status was swallowed into an `awk` pipe, so `hits` was
always empty and the check always reported clean. It was the helper's only
caller. Verified both ways: the old pattern finds nothing in a file containing
a literal `system(` call; the new one finds it.

### Fixed — `is_mounted` benchmarked the machine, not kybernet

CI reported `is_mounted(/proc): 48 -> 445 ns/op, +641%` while **every other
benchmark in the same run improved** — the runner is simply faster at
syscalls than the box that recorded history, and the calibration normalisation
handled that correctly (`getpid` -42%, `set_no_new_privs` -50%). One
benchmark did not fit, and nothing in kybernet had changed.

`is_mounted` scans the cached `/proc/self/mounts` byte by byte and returns at
the first match, so its cost is *how many bytes of the host's mount table sit
before the target*. A dev box with 27 mounts and a CI runner carrying Docker
and overlay mounts are nowhere near each other.

**1.6.0's calibration loop normalises CPU speed. It cannot normalise how much
data the host hands you.** A benchmark over host-shaped input can therefore
never be regression-gated across machines, and that is a property of the
benchmark, not a threshold to tune.

The benchmark now installs a **fixed 2 KiB synthetic mount table** with
`/proc` placed last, so every run scans the same bytes and takes the worst
case rather than a lucky early hit. Renamed to
`is_mounted(/proc, 2KiB fixed table)` so it is obvious the input is
synthetic. Measured spread across three consecutive local runs: 4075 / 4013 /
4004 ns/op — 1.8 %. It also now asserts the lookup actually matched, since a
benchmark of a *miss* would scan the same bytes and report a plausible number
while measuring the wrong path.

### Changed — the Argon2 benchmark was the same defect, not yet fired

`emerg_verify argon2id (m=8192 t=1)` had not failed, but it is the identical
class and would have eventually: Argon2 is memory-**hard**, so at the m=8192
floor it touches 8 MiB and lands in L3/DRAM, while the calibration loop is a
tight dependent-chain integer loop — pure ALU. The ratio between two machines'
ALU speed and their memory subsystems is not the same number, so the
normalisation cannot hold it.

Replaced with `argon2id_into (m=64 cache-resident)`, which stays in cache and
therefore tracks the calibration. It still exercises H0, the fill schedule,
the finalizer and the arena contract — everything except the DRAM traffic.
Spread across three runs: 757118 / 754295 / 759007 ns/op — 0.6 %. The suite
also got 950 ms faster.

**The production cost is a policy number, not a regression signal.** It lives
in CHANGELOG 1.5.9 with its measurements (m=19456/t=2 → 232 ms, and the
`m*t <= 131072` work cap derived from it). Re-measure it deliberately when the
parameters change rather than inferring it from a gate line.

### Fixed — the harness demanded OpenSSL 3.2 and CI has 3.0

The second thing that failed this release's own new gates, and the same shape
as the first: `build-initramfs.sh` minted the argon2id credential fixture with
`scripts/mkcred.sh`, which drives `openssl kdf ... ARGON2ID`. **ARGON2ID
landed in OpenSSL 3.2 and Ubuntu 24.04 runners ship 3.0.x**, so the fixture
was dropped, the whole argon2id credential pass skipped, and `HARNESS_STRICT=1`
correctly failed the build. The gate was demanding a property the environment
could not supply.

`scripts/mkcred.sh` stays exactly as it is — an operator provisioning a board
has openssl, not a Cyrius toolchain, and that is the right tool for them. But
the *gate* now mints its fixture with **`qemu/mkcred-fixture.cyr`**, which uses
sigil's Argon2id — the same implementation `emergency_auth.cyr` verifies with —
so any machine that can build kybernet can produce it. Verified byte-identical
to OpenSSL 3.6 at these parameters.

⚠ That is deliberately **not** a cross-check, and the file says so: generating
and verifying with one implementation proves they agree with each other, not
that either is right. The independent check stays in `src/test.cyr`, which
carries OpenSSL-generated vectors, so a sigil regression fails the unit suite.

A generator failure is now **fatal** rather than a warning — silently dropping
the fixture is precisely what let this pass go unrun.

Also: `build-initramfs.sh` had been reporting `staged /etc/kybernet/config.json
(2 services, 1.5.0 harness)` while staging nine. Counted now, not hardcoded.

### Fixed — the cgroup teardown sweep raced, and the gate asserted the race

`remove_all_service_cgroups` called `kill_cgroup(nm)` and `remove_service_cgroup(nm)`
on adjacent lines. **`cgroup.kill` is asynchronous**: it sets the kill bit and
returns, and the kernel delivers SIGKILL on its own schedule. So the `rmdir`
could beat SIGKILL to a still-running child, fail `EBUSY`, and leak a cgroup —
or not — depending on scheduling.

The harness asserted the racy outcome as an exact literal,
`removed service cgroups: 8`, with a comment arguing the shortfall was correct
because kyb-orphan's unreaped zombie still held its cgroup. **That reasoning
was wrong.** A zombie does not keep a cgroup populated — the kernel drops the
task from the populated count in `cgroup_exit()`, which runs inside `do_exit()`,
long before anyone calls `wait()`. The only thing that ever produced an 8 was
the race against a still-*running* `sleep`.

Measured on a runner-faithful rebuild (Ubuntu's azure kernel + `busybox-static`),
the literal 8 was not even stable: **70% of idle boots and 100% of contended
boots produced 9**, so the gate failed on correct behaviour depending on machine
speed and load. It also fired locally, mid-session, on an unmodified tree.

`_remove_cgroup_settled` now retries **only `EBUSY`** under a whole-sweep
150 ms budget (a whole-sweep bound, not per-cgroup — this runs on the path to
`sys_reboot`, where the one unacceptable outcome is not arriving), and a
shortfall is now logged rather than passing as a success line. The marker is
`9`, verified deterministic across repeated boots.

⚠ While fixing this: the retry initially did nothing, because the first version
called **`err_code(r)`** where `r` is a tagged `Result` box. `err_code(ret)` is
`0 - ret` and takes a **raw** negative syscall return; `err_code_of(res)` reads
the payload out of a box. Both are in scope, neither is a compile error at the
call site, and the only symptom is that the bug you are fixing appears to
persist. Use `err_code_of` for anything that returns `Result`.

### Fixed — the boot budget was 82% a measurement of the runner's kernel

`WALL_MS` spanned qemu spin-up through shutdown, and the budget comment called
it "the conservative proxy" for kybernet's own work with "~200-400 ms" of
overhead. Measured, the split is nothing like that:

| | qemu + kernel boot | kybernet's own span | total |
|---|---|---|---|
| Arch dev kernel | 630 ms (83%) | 119 ms | 749 ms |
| Ubuntu azure kernel (the CI one) | 2333 ms (82%) | 494 ms | 2827 ms |

So the identical tree "took" 750 ms locally and 2830 ms in CI while running the
same amount of kybernet, and CI compensated by raising `BUDGET_MS` to 8000 —
compensating for the *metric* being wrong rather than for anything being slow.
The next time it fired it would have read as "kybernet got slow".

This is the same defect as `is_mounted` benchmarking the host's mount table,
and it gets the same treatment: **measure the code, not the machine.** The
serial stream is now timestamped host-side and the gate is `KYB_MS`, the span
from `kybernet: starting` to `kybernet: shutdown` — 150 ms locally against a
1200 ms budget. `WALL_MS` is retained only as a loose 20 s liveness ceiling,
and the CI override is gone.

### Fixed — the reactor gate was suppressed by any unrelated failure

The entire `kybernet.harness=loop` pass sat inside `if [ $fail -eq 0 ]`. Pass 1
has ~25 assertions, so **any** one of them failing silently skipped the only
gate that executes a reactor iteration — standing rule 23's whole subject — with
no line in the output admitting it. That is exactly what happened this session:
the cgroup marker failed and took the wakeup ceiling, both deferred-restart
assertions and the health-tick assertion with it. It is a separate boot with its
own log; it now always runs.

### Fixed — eight boots never checked whether PID 1 panicked

Pass 1 and the reactor gate grep for `Attempted to kill init|Kernel panic`. The
four edge boots and four auth boots grepped only for the verity or password
string they cared about, so a PID-1 panic in any of them was invisible unless it
also happened to suppress that one string. Given that this very release found a
SIGSEGV in argonaut's watchdog that panicked PID 1, that is not hypothetical.
`_assert_no_panic` now runs on every captured boot.

### Fixed — gates that assumed tools the runner does not install

Found by reproducing the runner rather than modelling it — downloading the
actual azure kernel, `busybox-static`, `cryptsetup-bin` and `mawk` from the
noble pool and running the scripts against them.

- **`awk '/^\s*\//'` is gawk-only.** `\s` is not POSIX ERE. Same `ldd` input:
  gawk emits the dynamic-loader line, **Ubuntu's mawk emits nothing, exit 0, no
  warning**. Dormant today only because `busybox-static` is static — it would go
  live the day CI installed plain `busybox`, and the symptom would be an
  initramfs whose `/bin/sh` ENOENTs at exec, i.e. seven of nine services failing
  with no diagnostic.
- **`file` was never installed.** The static/dynamic probe branched on it, so an
  empty pipe meant "static" and the libc staging was skipped silently — the same
  symptom by a different route. Now branches on `ldd`, which is in `libc-bin`,
  always present, and exits non-zero on a static binary. Removes the dependency
  and the gawk regex in one edit.
- **`xxd` was never installed either**, and Ubuntu 24.04 split it out of
  `vim-common`. The ELF gates now use `od` (coreutils) and check `e_machine`
  (`0x003E` x86_64 / `0x00B7` aarch64) rather than magic alone or `file`'s
  prose — so a cross-built binary can no longer pass as native, which the old
  4-byte magic check could not catch.
- **`python3-minimal` would have broken the fixture staging**: `json` and
  `pathlib` are not in the minimal subset. Installs `python3`.
- **A missing busybox was a `WARNING` claiming "harness mode unaffected."** Not
  true since 1.5.0 — all nine services exec busybox applets, and the config
  heredoc sat inside the same guard, so no busybox meant no `/etc/kybernet` and
  an abort 200 lines later blaming the *edge* config. Now fatal, at the point of
  cause; the always-true second guard is gone.
- **`bsdcpio` vs `cpio`** meant the dev box and CI built their images with
  different archivers, so a local image and a CI image were never comparable.
  GNU `cpio` everywhere now.

### Fixed — failures that reported the wrong subsystem

- `veritysetup could not run` was the one edge path ignoring `HARNESS_STRICT`.
  It set `SKIP_EDGE=1`, which routed the *auth* block to "no auth fixture" — so
  a broken library closure inside the VM (the Ubuntu-specific failure the
  staging loop exists to prevent) was reported as a missing credential fixture.
- `veritysetup format`'s stderr was discarded, so "produced no root hash" never
  said why.
- The `mkcred-fixture.cyr` build discarded the compiler's diagnostic on a path
  that hard-aborts the whole initramfs build.
- The `sudo mknod` block silently produced either a four-device image (CI,
  passwordless sudo) or a zero-device one (a dev box where sudo prompts). It now
  states which.
- "correct password did not authenticate" was reported as the 1.5.4-1.5.7 brick
  even when the prompt never appeared — a slow VM outrunning `_auth_boot`'s
  fixed 8 s wait looks identical. Now discriminated on whether `Password:` was
  seen.
- **qemu warns and boots when it cannot provide a CPU feature.** `+invtsc`
  unavailable → sakshi's clock init panics with exit 75 before phase 1, and the
  operator gets a wall of "missing marker" lines with nothing pointing at the
  flag. The warning was in the log; nothing looked at it. Now checked first.

### Fixed — release.yml could publish an incomplete release

`ci.yml` hard-fails without an aarch64 backend; **release.yml — the path that
actually ships — only warned**, and the publish step's `files:` glob tolerates a
missing artifact. A toolchain without the backend would have published a release
advertising two architectures and delivering one. Also: an absent CHANGELOG
section wrote *"No changelog entry for $TAG."* into the body and published it;
now a hard error. Plus `fail_on_unmatched_files: true` and `--retry` on the
toolchain installer fetch.

### Fixed — the benchmark runner silently unpinned itself on CI

`nice -n -5` is a **negative** nice value and needs `CAP_SYS_NICE`. `command -v
nice` succeeds regardless, so the runner was built as `nice -n -5 taskset -c 0
cyrius`, the whole invocation failed `EPERM` on an unprivileged runner, and
`_bench_once`'s `||` fell back to bare `cyrius` — **dropping `taskset` too**. On
exactly the machine that needed CPU pinning most, the benchmarks ran unpinned
and nothing said so. Both wrappers are now probed for real and the applied state
is printed.

The suite-shrink error also now names `bench_drop_caps_nonroot` and
`bench_secure_pre_exec_nonroot` when running as root — both self-skip under
root, dropping the count by exactly 2 and producing a "the benchmark suite
SHRANK" error that sends you hunting for a deleted benchmark.

### Fixed — the benchmark gate could not see a benchmark disappear

1.6.1 closed this hole for `cyrius test` and left it open for
`bench-history.sh`, which the roadmap had noted. The comparison loop only
iterates benchmarks that ARE present, so deleting one — or having it
self-skip, which the two non-root privilege benchmarks do under root — removed
it from the gate silently and still reported "no regressions".

The recorded count is now compared against the previous run's. Growth is fine
and noted; a drop fails. **Verified by deleting one benchmark: exit 1,
`the benchmark suite SHRANK — 56 < 57`.**

### Changed — `cyrius lint` is a hard gate

It has an untracked-deferral detector, and that is precisely the thing that
would have flagged 1.6.0's defects — every one of them was described in a
comment nobody tracked. It was advisory "once the standing dead-code warnings
are addressed"; there were none. The real blocker was 24 over-length lines,
all of them 1.5.9's credential vectors. Those are now assembled from parts, so
each assertion reads as the property it tests (`_rec("1", "8191", "1")` is
"one KiB below the memory floor") instead of a 140-character literal. **Tree is
at 0 untracked deferrals and 0 warnings**, and CI fails on either.

### Added — coverage for three things that had none

- **`kyb-health`**, the fixture that found the panic above. Also the first
  execution of 1.5.4's restart-on-threshold path in any gate.
- **`kyb-orphan`**, which backgrounds a child and exits so PID 1 must reap
  something it did not start — `reap_and_log`'s path, distinct from
  argonaut's `init_reap_services`.
- **`src/lib/console_io.cyr`** — `_read_line_fd` and `_u64_str` extracted from
  main.cyr, which `src/test.cyr` does not include, so **none of main's 25
  functions had ever been unit tested**. `_read_line_fd`'s overflow answer is
  now a contract rather than a comment: an over-long line is `-2`, never a
  truncated prefix. (1.6.0 fixed the behaviour; this makes it testable.)
- **Structured logging** had zero coverage. `slog`/`slog2` run on every klog,
  write into a static 1 KiB buffer and hand-roll JSON escaping — a service
  name containing a quote or a control byte would otherwise produce a line no
  parser can read. Also: a failed `slog_init` left `g_log_fd` at 0 and said
  nothing, disabling structured logging for the life of the boot with the
  explanation in the log that was not being written. It now reports on console
  and dmesg and returns the verdict.
- **Credential benchmarks**, on x86_64. 1.5.9 chose its work cap from one-off
  measurements never re-run; `emerg_cred_parse` (1,513 ns/op) and
  `emerg_verify argon2id` at the m=8192 floor (54.7 ms/op) are under the
  regression gate now.

### Removed

`qemu/boot-crash-test.sh` and `qemu/boot-shutdown-test.sh`. Both were
referenced by nothing, both booted with `-m 256M` — which audit rule 8 says
fails `alloc_init`'s mmap outright, so they would have panicked before testing
anything — and both headers described a kybernet without service management.
The one property they uniquely covered, reaping an unmanaged child, is now
`kyb-orphan` in the real harness.

---

## [1.6.0] — 2026-08-25

**The confinement path did not confine, and one of the four ways it failed was
fatal.** Suite 567 → 608 assertions, 0 failures. Harness 42 → 44 properties.
Binary 1,482,272 → 1,483,024 B (+752). No dep change.

Everything here came out of a deliberate sweep of the tree after 1.5.9, looking
for work that had been deferred without being tracked. What it found instead
was mostly shipped, documented, README-advertised behaviour that did not work.

### Fixed — `"seccomp": "basic"` killed every service it was applied to

`seccomp_basic_service()` allowlisted 37 syscalls. **`execve` was not one of
them** — `BS_EXECVE` existed in neither `#ifdef` arm — and the default action
was `SECCOMP_RET_KILL_PROCESS`. A seccomp filter takes effect the instant it is
installed, so the very next syscall after `seccomp_apply` in `kyb_pre_exec` is
argonaut's `execve` of the service binary. Verified by execution, through
kybernet's own code in `kyb_pre_exec`'s order:

```
set_no_new_privs() -> seccomp_apply(seccomp_basic_service()) -> execve("/bin/true")
  => killed by SIGSYS (31)
```

From 1.4.3 to 1.6.0, the documented config key guaranteed the service died
before running one instruction, on both architectures. Nothing caught it
because `grep -rn seccomp qemu/` returned **nothing** — no fixture had ever set
the key, so `seccomp_apply` had never executed in a release gate.

Two changes, both measured rather than reasoned:

**The exec + dynamic-loader set.** `execve`, `access`/`faccessat`,
`newfstatat`, `pread64`, `prlimit64`, `rt_sigaction`, `rt_sigprocmask`, and the
identity reads — found by escalating an allowlist against a real dynamically
linked binary until it ran, not by reading glibc. Per-arch: aarch64 has no
`access` at all, so that one is `#ifdef`-guarded.

**The default action is now `ERRNO(EPERM)`, not `KILL_PROCESS`.** The argument
is empirical: this module's own list ran a glibc `/bin/true` after four
additions and still could not run a busybox applet after **ninety-seven**. A
hand-maintained allowlist is never complete, so an omission must degrade the
service rather than execute it — in a supervisor that would otherwise restart
it into the same wall, with SIGSYS and no diagnostic. systemd's
`SystemCallFilter` defaults to EPERM for the same reason. Measured after:

```
busybox true          -> exit 0
busybox mkdir /tmp/x  -> "Operation not permitted", exit 1, no directory created
```

Still denying; now diagnosable. `seccomp_build_action` keeps the harder
behaviour available for a future `strict` profile.

The filter grew 42 → 56 BPF instructions (+33 %), which is the one honest cost.

### Fixed — Landlock failed OPEN inside a hook documented as fail-closed

`sandbox_apply` answers `Ok(0)` for "applied" and `Ok(1)` for "this kernel has
no Landlock". `kyb_pre_exec` tested only `is_err_result`, so on a pre-5.13
kernel a service carrying an explicit rule list started with **no filesystem
confinement** while the hook reported success — the outcome
`service_sandbox.cyr`'s own header calls "the one outcome worse than not
running it", and what README calls failing closed.

Now fails closed, exiting the child 126. `"landlock_optional": true` is the
deliberate opt-out for a board on an old kernel. Inheriting a refusal is rule
19's complaint; inheriting a **silent loss of policy** is worse, so the default
goes the other way here.

### Fixed — a required boot stage keyed on the wrong signal (standing rule 18)

`_stage_verify_rootfs` failed on `edge_boot_dmverity_supp() == 0`. Rule 18
forbids exactly that: the probe answers whether the kernel can instantiate a dm
*target*, which `veritysetup verify` does not need. 1.5.7 removed that refusal
from `edge_boot.cyr` and the boot stage kept it — so a board with no dm module
saw phase 6c look at the facts and continue, then phase 7 fail a *required*
step and drop to the emergency shell. Two gates, opposite verdicts, one boot.

Now keyed on `edge_boot_verity_ok()` — the real `veritysetup verify` result,
which had zero callers until now. No root device configured is a SKIP.

### Fixed — an unconfigured 3-second boot budget could power the board off

`edge_apply_defaults` cleared three of `EdgeBootConfig`'s **five** fields, so
`max_boot_ms` kept argonaut's 3000 and `pcr_bindings` kept `"7+14"` on every
path — absent block, partial block, and the malformed-block reset. An operator
who never configured a budget inherited a 3-second one, and `veritysetup
verify` hashes the entire rootfs image against it; with `readonly_rootfs` set,
expiry is a poweroff. Rule 19's exact sentence, one field over from where 1.5.7
fixed it. All five are cleared now; 0 means unbounded.

The edge fixture sets `"max_boot_ms": 20000` — the one value that hid it.

### Fixed — a broken config could silently replace a running one

`load_config` returned `argonaut_config_default()` for both "no file" and "file
present and unparseable", and `reload_config` installed the result. A SIGHUP
with a truncated or mistyped `/etc/kybernet/config.json` therefore replaced a
live board's services, boot mode, edge policy and timeouts with defaults. A
reload that cannot fail is a reload that can destroy.

`load_config` now returns **0** for present-but-unusable and callers separate
the cases: at boot the board still comes up on defaults but says so on the
console *and* in dmesg (on an edge deployment that is the difference between
booting verified and booting ordinary); on reload the running config is kept.

Also closed the silent **16 KiB cliff** — `file_read_all` stops at `maxlen` and
returns `maxlen` with no error, so a config that outgrew the buffer came back
as invalid JSON. One byte of headroom now distinguishes a full read from a
truncated one, with a readable refusal.

### Fixed — `"enabled": false` was counted as a boot failure

argonaut's `init_start_service` returns `-1` for a disabled service — the same
value it returns for a real failure — so a deliberately disabled service was
logged `FAILED to start`. A config that disables every service therefore hit
`failed > 0 && started == 0` and **dropped the board to the emergency shell**,
which is a remarkable answer to "I turned my services off". Skipped now, before
the cgroup is even created.

### Fixed — unsafe service names reached the teardown paths

1.4.2's MEDIUM-3 added `cgroup_name_is_safe` at `create_service_cgroup` and
`move_to_cgroup` and left the rest open, so a name refused at `mkdir` was
accepted at `rmdir` and at `cgroup.kill` — the latter SIGKILLs every pid it
reads out of whatever cgroup it lands on. The predicate now guards
`remove_service_cgroup`, `kill_cgroup` and `cgroup_apply_limits`, and — the
primary fix — a service whose name is not a safe cgroup component is **refused
at config load**, whole.

### Added — the fixture whose absence let this ship for three releases

`kyb-seccomp` reports its own `/proc/self/status` from under
`"seccomp": "basic"`, so the gate asserts both halves from inside the confined
child: that the filter was really loaded (`Seccomp: 2`, `Seccomp_filters: 1`)
and that it no longer kills what it confines. It needs no fork because
`sh -c '<simple command>'` execs directly — process creation is deliberately
**not** on the basic allowlist.

Harness 42 → 44 properties.

### Notes

- Tests 567 → 608. The seccomp additions are asserted individually so a future
  trim has to argue with a test, and the `execve` assertion names what its
  absence did.
- **One benchmark regressed, and it is the expected one.**
  `seccomp_basic_service+build` 1707 -> 2260 ns/op (**+32 %**), which is the
  42 -> 56 BPF instruction growth (+33 %) landing almost exactly where
  arithmetic said it would. It runs once per confined service at startup, so
  +553 ns is not a number anything can notice. Three benchmarks improved and
  two moved inside the noise floor; nothing else changed.

### Fixed — the benchmark gate did not work on a machine doing other things

This nearly went out as "could not be evaluated". The gate compared **raw
absolute ns/op** against the previous run, so at load average 24 three
consecutive runs reported **52, then 21, then 51** regressions — on primitives
this release never touched (`strlen(52 chars)` +144 %, `getpid` +70 %,
`memcpy` +40 %). A gate that only passes on an idle box is not a gate; it is a
request to stop working, and asking for one is the wrong answer.

Two mechanisms, neither of which asks anything of the operator:

- **Best of N runs** (`RUNS`, default 3). Contention only ever *adds* time, so
  the minimum across runs is the closest estimate of true cost and is far more
  robust than a mean. This alone took the same loaded machine from 52
  regressions to 1.
- **Normalisation against a calibration loop.** `_calibration (reference loop)`
  in `src/bench.cyr` is fixed integer arithmetic that touches no kybernet code,
  no allocator and no syscall, so its cost moves *only* with machine
  conditions. `calibration_now / calibration_then` is how much slower this box
  is than the one that recorded history, and every comparison is scaled by it.
  A uniformly slower machine now flags nothing.

The runner also pins to one CPU (`taskset`) and raises priority (`nice`) where
those exist — best-effort, no privilege required to try.

Raw ns/op still goes into `benches/history.csv`: the history stays a record of
what was actually measured, and the scale is recomputed from the stored
calibration row on each run.

**Verified to still fail on a real regression**, which is the property that
matters — a gate that tolerates noise is worthless if it also tolerates
defects. With `bench_getpid` deliberately slowed, the gate reported
`getpid: 292 -> 339 ns/op (expected ~294 on this box, +15%)` and **exited 1**.

---

## [1.5.9] — 2026-08-25

**The emergency credential is salted and memory-hard.** Suite 491 → 567
assertions, 0 failures. Binary 1,448,600 → 1,482,272 B (+33,672, +2.3 %).
sigil 3.12.9 → 3.12.10; no other dep change.

The stored credential was a bare unsalted single-round SHA-256 hex digest,
provisioned with `printf 'pw' | sha256sum`. That is fine against a
shoulder-surfer and weak against anyone holding the config file: no salt means
one rainbow table covers every AGNOS board at once, and one SHA-256 round means
a commodity GPU tries billions of candidates a second. It is now Argon2id.

### Added — the `v1` credential record

```
v1$<t>$<m>$<p>$<salt-hex>$<tag-hex>
```

The format is agnostic's (`agnostic/src/auth/crypto.cyr`), adopted unchanged so
the pack has one credential shape rather than two. Its central property is that
**the parameters are stored, not assumed** — a bare salt+tag verified against
compile-time constants means the day anyone raises `m`, every existing
credential stops verifying silently, and the operator sees "wrong password" on
a password that is right.

PHC (`$argon2id$v=19$m=…$b64salt$b64tag`) was considered and passed over. Its
B64 is the standard alphabet with padding stripped, and the stdlib has no codec
for that shape: `bayan_base64_decode` refuses input whose length is not a
multiple of 4, and `bayan_base64url_decode` tolerates the missing padding but
uses the `-_` alphabet. Adopting PHC meant hand-rolling a base64 codec inside
PID 1 to interoperate with tools this project does not use. Hex costs nothing
new — `hex_decode_into` is already linked and is alloc-free.

New `src/lib/emergency_auth.cyr`. Verification runs at phase 6c, before the
event loop, and every bound in the file exists because of that.

### Added — a provisioning story, which did not exist

`scripts/mkcred.sh`. Nothing in either repo had ever told an operator how to
produce `emergency_password_hash`; the only generator in the tree was one line
inside `qemu/build-initramfs.sh`.

**OpenSSL 3.2+ implements RFC 9106 Argon2id, and its output is byte-for-byte
identical to sigil's.** Verified at m=19456/t=2/p=1, salt `4142…4f50`,
password `hunter2`:

```
sigil    8c194cb37afbddc6888ab9984059bc26f05fdc9f19c3fd3a201f83590f80d428
openssl  8c194cb37afbddc6888ab9984059bc26f05fdc9f19c3fd3a201f83590f80d428
```

So provisioning needs no compiled tool — which matters, because kybernet is
PID 1 and has no command line at all (`main()` takes no arguments and `args` is
not even a pinned dependency). Adding an argv-parsing path to the one process
that must never crash, so it could also be a password utility, was the wrong
trade.

That equality is not taken on faith. `src/test.cyr` carries two records
generated by the exact `openssl kdf` invocation the script uses and asserts
kybernet verifies them, so generator and verifier are checked against each
other on every test run — and the QEMU gate boots a fixture whose credential
came from `mkcred.sh` itself.

The script also refuses a password under 12 characters unless `ALLOW_WEAK=1`.
At these parameters an offline attacker manages on the order of 1e4 guesses a
second: years against a passphrase, about five minutes against anything in a
10-million-entry wordlist. The KDF moves the line from "instant" to "years"
only for a password that is not already on a list.

### Added — parameter bounds, and they are REJECTIONS, not clamps

The roadmap asked for a ceiling as well as a floor. Both ends turned out to
matter, and the reject-don't-clamp part is structural:

**The parameters live inside the credential, not in a policy knob.** kybernet
only verifies; the tool generates. Clamping a stored `m=1048576` down to 65536
computes Argon2 over different inputs and derives a *different tag* — so a
correct password fails, permanently, with no diagnostic saying why. Clamping a
verification parameter converts a config typo into a brick.

| bound | value | why sigil's own limit is not enough |
|---|---|---|
| `m_cost` floor | 8192 KiB | sigil enforces `m ≥ 8·p` = **8 KiB** at p=1. That fits inside one GPU streaming multiprocessor's shared memory (~100 KB on an RTX 4090), so an attacker never touches DRAM and the memory-hardness argument evaporates entirely |
| `m_cost` ceiling | 65536 KiB | RFC 9106 §4's second recommended option, exactly. sigil has **no** ceiling |
| `t_cost` | 1..8 | sigil enforces `t ≥ 1` and nothing above |
| `parallelism` | **must be 1** | sigil fills lanes serially, so p>1 gives this defender no speedup while cutting the sequential depth an attacker must reproduce by a factor of p. Strictly worse in both directions |
| `m_cost × t_cost` | ≤ 131072 | **the cap that actually bounds the PID-1 stall.** The static ceilings alone still admit m=65536 × t=8 — an extrapolated 16-26 s on an RPi4-class core, at phase 6c where nothing reaps and nothing services a watchdog |
| salt / tag | ≥ 16 / ≥ 32 bytes | sigil's floors are RFC §3.1's structural 8 and 4. A 4-byte tag is guessable in 2³² tries |

Two concrete hazards the ceiling closes, both found by reading rather than
guessed:

- **The dangerous band is 64 MiB … 2 GiB.** `alloc()` refuses `size >
  ALLOC_MAX` (2 GiB) and `argon2_hash_into` checks `mem == 0`, so the very top
  degrades cleanly. In between, the anonymous mmap *succeeds* — Linux
  overcommits — and Argon2 then faults in every page, because it touches all of
  them. In PID 1, which is unkillable, that is not a dead process; it is
  `Out of memory and no killable processes` → kernel panic.
- **`argon2_mem_bytes` has no overflow check.** `m = 2^54 + 1024` wraps its
  byte count down to 1 MiB, `alloc()` succeeds, and the fill then runs far
  outside the buffer — a wild write inside PID 1 from one config integer.
  `_emerg_parse_bounded` refuses during digit accumulation, so no such value is
  ever constructed. Checking the bound *after* accumulating would let the
  overflow land on a small positive number that passes the ceiling, which is
  how a ceiling becomes decoration.

### Added — load-time validation, the last config key without it

`emergency_password_hash` was the one key `load_config` accepted verbatim:
`_cfg_str` returns whatever string is present, so a truncated or mistyped
credential was accepted at load and surfaced months later as an unexplained
`AUTHENTICATION FAILED` on the one night the shell was needed. Every other
block — `edge`, `limits`, `security`, `health_check` — already had a
`→ 1|0` parser with a readable failure. This one now does too (audit rule 19).

An unusable credential is **dropped**, not kept, because phase 6c branches on
`g_emerg_hash != 0`: dropped, an edge refusal suppresses the root shell
entirely; kept, kybernet would prompt for a password nothing could match and
then halt. Both are closed; only one is honest.

The parameters are logged at boot — never the salt, never the tag — so a typo
shows up in dmesg long before it matters.

### Fixed — SIGHUP silently swapped the emergency credential

`g_emerg_require_auth` / `g_emerg_hash` are assigned as a side effect of
`load_config()`, which `reload_config()` calls. They were not in its documented
"live-applicable scalars" list and no log line mentioned them, so a reload
changed the password the recovery shell would accept and said nothing.
Re-reading it is the right behaviour — rotating a credential should not need a
reboot — but `reload_config`'s own header argues that a reload which "appears
total and is not" is the thing to avoid. Both changes are now named in the log.

### Migration — the legacy digest keeps working, and the gate proves it

A stored 64-hex SHA-256 still authenticates for this release. The two formats
are **provably disjoint**: legacy is exactly 64 characters all drawn from
`[0-9a-fA-F]`, and a `v1` record begins `v1$` — `v` is not a hex digit and `$`
is not either. No string satisfies both predicates, so a `v1` record cannot be
coerced onto the unsalted path, and a malformed `v1` record is `INVALID`, never
a fallback to `LEGACY`.

The legacy arm **delegates to argonaut's `verify_emergency_auth` verbatim**
rather than reimplementing SHA-256. That is the strongest migration guarantee
available: the deprecated path is not "compatible with" the 1.5.8 code, it *is*
the 1.5.8 code.

`qemu/boot-test.sh` grew a second auth fixture rather than replacing the first.
Pass 4 now runs the four brick-regression properties against **both** formats,
and adds three: the legacy boot must name its format as deprecated, the KDF
boot must report its parameters, and neither the salt nor the stored tag may
appear anywhere in the serial log. 35 → 42 properties.

### Dependency — sigil 3.12.10, and the 352 KB that made this affordable

sigil was also the last repo in the pack front still pinning **cyrius 6.5.21**
while kybernet, argonaut, libro, agnostik and agnostic are all on **6.5.35**.
A dep that builds and tests on a different compiler from the consumer linking
it is a gate that proves nothing, so 3.12.10 takes the toolchain to 6.5.35 and
re-validates there: deps resolve clean, the smoke build links, **all 14 distlib
bundles regenerated on the new toolchain**, and the 65-file suite passes with
1,681 assertions and 0 failures.


Linking sigil 3.12.9's argon2 profile cost **+377,048 bytes**, of which
**+352,256** was a single `var SCR[352256]` inside `argon2_hash_into` — a
function-local array over the compiler's per-fn stack budget, which cyrius
promotes to a shared global. `.bss` is not code, so DCE cannot strip it; the
build says so itself:

```
hint: 352256 bytes inside 3142 unreachable fn(s) — DCE NOPs code but keeps .bss
```

sigil 3.12.10 takes that working lane off the **tail of the caller's arena**
instead, widening `argon2_mem_bytes` by `_ARGON2_SCR_LANE` (5,504 bytes). The
same link now costs **+24,784**. Measured, all three:

| build | bytes | `.bss` |
|---|---|---|
| 1.5.8 baseline, no argon2 | 1,448,600 | 121,632 |
| argon2 linked but unreachable, sigil 3.12.9 | 1,825,648 | 474,104 |
| argon2 linked but unreachable, sigil 3.12.10 | 1,473,384 | 121,840 |
| **1.5.9 shipped** — argon2 reachable and called | **1,482,272** | **122,000** |

`.bss` is the number that matters, and the middle two rows are why: the profile
was merely *linked* in both, called in neither, and 3.12.9 still charged
**+352,472 bytes** of it. DCE NOPs an unreachable function's code and keeps its
static arrays, so that cost was unavoidable for any binary that touched the
module. Shipped, with the KDF genuinely reachable, `.bss` is **+352 bytes** over
the 1.5.8 baseline (+368 as shipped). That is the difference between a
memory-hard KDF being affordable in PID 1 and not.

sigil's own suite is green across all 65 test files (1,681 assertions), RFC 9106
official vectors and the OpenSSL cross-check included.

### Fixed — nine defects an adversarial review found in this release's own work

Four independent review lenses attacked the change with probes and fuzzing
before it was cut. The parser survived (400,000 guard-paged random records and
300,000 structure-aware mutants, zero crashes; the arena sized exactly by
`argon2_mem_bytes` and backed onto a `PROT_NONE` page, clean — with the same
test 8 bytes short confirmed to SIGSEGV, so the clean runs mean something).
These did not:

- **An UPPERCASE legacy digest was blessed at load and could never
  authenticate.** `edge_is_hex64_str` accepts `A-F`, so a digest from Windows
  `certutil`, PowerShell `Get-FileHash` or most online hashers classified
  LEGACY and passed the new validation — while argonaut recomputes with
  `hex_encode_str`, which is **lowercase**, and compares byte-exact. The
  verdict was 0 for every possible password, and a failed emergency
  authentication halts PID 1 forever. The 1.5.4–1.5.7 brick through a
  different door, waved through by the very check added to prevent it. Hex is
  case-insensitive, so the credential is *correct* — it is now normalised
  rather than refused, because denying a correct password over letter case is
  exactly the failure mode this release exists to remove.
- **A password longer than the prompt buffer was silently truncated**, then
  verified as a *different* password, denied, and halted. `_read_line_fd`
  returned the truncated prefix instead of an error. Overflow is now `-2` with
  its own message, the buffer is 512 bytes, and `mkcred.sh` refuses to mint a
  password longer than 256 — a credential nobody can type is the same brick as
  one nobody can parse.
- **The interactive read was never actually bounded.** `_read_line_fd` polls
  with `sleep_ms` because the stdlib has no `poll`, but `console_open_rw`
  opens without `O_NONBLOCK` — and a poll loop over a blocking descriptor is
  not a poll loop. A canonical-mode tty parks the first `read` until a line
  arrives, so the 120 s deadline audit rule 22 requires never fired. Present
  since 1.5.8, with a comment asserting a property the code did not have.
  `console_set_nonblock` now wraps the read and clears the flag before the fd
  becomes the shell's stdin.
- **The null-password guard was on one arm only.** The legacy arm reached
  argonaut unguarded, which does `str_data(password_input)` — `load64(0)`,
  a kernel panic. Latent rather than triggerable, and the asymmetry was
  accidental.
- **`scripts/mkcred.sh` had floors but no ceilings on salt and tag.**
  `TAG_BYTES=128` produced a record the script emitted, self-checked and
  blessed, and which kybernet then classified INVALID and dropped — leaving an
  operator who chose a *longer* tag "for safety" with no emergency shell and
  no diagnostic.
- **`read -rsp` strips leading and trailing whitespace; `_read_line_fd` does
  not.** A passphrase with an edge space would be hashed trimmed and typed
  untrimmed — permanent lockout, and `Confirm:` could not catch it because
  both reads trim identically. `IFS= read` on both. The pre-1.5.9 recipe
  (`printf 'pw' | sha256sum`) had no trim, so the provisioning tool would have
  introduced this.
- **A leading-zero cost field made `--check` abandon validation and generate a
  key instead.** bash's `$(( ))` honours a base prefix, so `$((08192))` is a
  fatal "value too great for base" — and `set -e` does *not* stop the script,
  because the failure is inside a `[ … ] || die` list where neither command
  runs. Execution simply fell through into the generate path: `--check` on a
  record kybernet accepts perfectly printed a brand-new unrelated credential
  and exited **0**. All arithmetic is `10#`-prefixed now.
- **A trailing `$` passed `--check` and failed on the board.** With `IFS=$`,
  `read`'s last variable absorbs the remainder and a single trailing separator
  leaves `extra` *unset*, so the seventh-field test never fired — while
  kybernet's `_emerg_field(h, 6)` returns a non-null zero-length field and
  rejects. Separators are counted before splitting now.
- **The salt/tag leak assertion passed vacuously**, and **stale fixtures could
  be gated as fresh.** If the staged config could not be read the harness
  grepped for nothing and printed OK; and losing `veritysetup` between runs
  dropped only the edge cpio, leaving both auth fixtures behind booting the
  *previous* run's init. An untestable secret-leak check is worse than an
  absent one, because it reads as evidence.

### Notes

- **`argon2id_into`, never `argon2id`.** The convenience wrapper allocates
  through `fl_alloc`, whose large path does `store64(blk, 0)` on the raw
  `_fl_mmap` return — and that return is a small negative errno on failure, not
  0. It faults at `store64(-12, 0)` *before* `argon2id`'s own `if (mem == 0)`
  guard can fire, which makes that guard dead code. `alloc()` checks its mmap
  and returns 0, which is why the arena comes from there.
- **Nothing on the PID-1 path draws entropy.** The salt is generated once,
  offline, by the provisioning tool and travels inside the record.
  `random_bytes` blocks until the kernel pool is seeded, and a blocking call at
  phase 6c is audit rule 22's exact failure mode.
- The digest compare goes through the stdlib's `ct_eq_bytes`. argonaut's
  `verify_emergency_auth` reaches for `constant_time_eq_str`, which is
  **libro's** — an undeclared cross-repo dependency the new path does not
  inherit.
- **argonaut is untouched.** kybernet is its only consumer, and leaving
  `src/security.cyr` byte-for-byte alone keeps all 11 `verify_emergency_auth`
  call sites green *and* keeps argonaut off this release's critical path — two
  repos to tag instead of three.

---

## [1.5.8] — 2026-08-25

**The emergency-auth gate did not work at all, and on an edge board it was a
reboot loop.** Suite 477 → 491 assertions, 0 failures. No dep change.

Both v1.5.8 roadmap items — a salted KDF, and suppressing console echo —
were aimed past a defect that made the entire gate non-functional. Finding
it changed what this release is.

### Fixed — no password could ever be entered

`setup_console` closes fds 0/1/2 and opens `/dev/null` O_RDWR first, so it
lands on **fd 0**. That is deliberate and correct: a supervised service must
never block reading a console, and its own header says "stdin → /dev/null".

The password prompt added at 1.5.4 read fd 0. It got EOF on the first call,
every time, and `_read_console_line` reported that as a read failure — which
`drop_to_emergency` treated as a failed authentication and rebooted on. **No
password could ever be entered, correct or not.**

Reproduced in a real PID-1 QEMU boot before anything was changed. The serial
log shows the prompt and the rejection on one line, with nothing typed:

```
Password: kybernet: emergency shell: AUTHENTICATION FAILED — rebooting
```

1.5.7 made it destructive rather than merely broken. Forcing
`require_auth = 1` on an edge refusal meant a board with a hash configured
would refuse the boot, reboot, refuse, reboot — indefinitely, recoverable
only from the bootloader. Configuring a password made an edge board *less*
recoverable, which is the opposite of the intent.

Interactive reads now open their own descriptor, `console_open_rw()` →
`/dev/console` with `O_RDWR | O_NOCTTY`, and close it again. fd 0 keeps
pointing at `/dev/null` for everything services inherit.

`O_NOCTTY` is not defined by the cyrius stdlib. Its value is `1 << 8` = 256
from `asm-generic/fcntl.h`, and x86's `asm/fcntl.h` just includes
asm-generic, so it is arch-uniform — consistent with the `O_CREAT=64` /
`O_EXCL=128` / `O_TRUNC=512` values this toolchain already carries. Without
it, an `O_RDWR` open of a tty by a **session leader** — which PID 1 is —
silently acquires `/dev/console` as its controlling terminal.

### Added — console echo suppression (the roadmap item, now meaningful)

`src/lib/termios.cyr`, written from scratch: the cyrius stdlib has **no
ioctl, no termios and no poll**. Filed upstream as cyrius issue
`2026-08-24-sys-ioctl-wrapper-missing.md`.

The arch news is good, and verified against the installed kernel headers
rather than recalled: `/usr/include/asm/ioctls.h` and `asm/termbits.h` on
x86 both simply `#include <asm-generic/...>`, so x86_64 and aarch64 share
identical ioctl values *and* an identical struct layout. Only the syscall
number differs, and `SYS_IOCTL` is already in both tables (16 / 29) — so the
enum dispatches, standing rule 1 is satisfied without an `#ifdef`, and
unlike `struct epoll_event` (1.4.2 CRITICAL-2) this needs no per-arch
treatment at all.

`TCSETSF` rather than `TCSETS`, so anything typed between the prompt
appearing and echo going off is flushed rather than prefixed onto the
password. `ECHONL` is cleared alongside `ECHO`. Attributes are restored on
**every** exit — success, wrong password, empty input, timeout — because
echo left off hands the operator a shell that shows nothing they type.

Failure to suppress echo is logged and **does not block authentication**.
Refusing a password because the terminal could not be reconfigured would be
a self-inflicted lockout on the one path an operator reaches when the
machine is already broken.

### Fixed — the read is bounded, and a rejection halts

The old read was a single `sys_read`. Once the fd is a real terminal in
canonical mode that blocks until Enter, **indefinitely** — at phase 6c,
before the event loop, where nothing is reaping and nothing services a
watchdog. A board with no operator in front of it would look dead. The read
now has a 120 s deadline, polled with `sleep_ms` because there is no
`poll`/`select` wrapper either.

A failed authentication now **halts instead of rebooting**. Rebooting
re-enters whatever refused the boot, which re-enters this prompt — that is
the loop. A stopped machine with a diagnostic on kmsg can be recovered from
the bootloader; one power-cycling every few seconds cannot. It also removes
an attacker's ability to force an endless reboot cycle by typing anything.

### Fixed — the emergency shell was unusable even after a successful login

Two independent defects, both on the far side of the auth gate, so neither
had ever been reachable to observe:

- The forked shell inherited `stdin` = `/dev/null`, read EOF at its first
  prompt and exited immediately. It now gets the console on 0/1/2.
- It was exec'd with **`envp = 0`** — a completely empty environment.
  argonaut's `emergency_shell_default()` builds HOME, TERM, PATH and SHELL,
  and every one was discarded, so the recovery shell had no PATH (no command
  resolves by name) and no TERM (no line editing). `_emerg_envp` now
  flattens that map, plus `PS1=kybernet-emergency# `.

### Harness — a regression test for a brick

A third fixture (`initramfs-auth.cpio.gz`) with a password configured, and a
gate that **feeds the password over the serial line**: `-serial stdio` (not
`mon:stdio`, which multiplexes the monitor onto the same stream) takes it
from a pipe after the prompt appears. Four assertions:

- the correct password authenticates — this alone fails on every tree from
  1.5.4 to 1.5.7
- the password does **not** appear in the serial log (echo suppression)
- a wrong password is rejected
- a rejection does **not** reboot

Skips cleanly when the edge fixture is absent, since it is built from it.

### Deferred — the salted KDF, with reasons

Moved to v1.5.9 rather than dropped. The investigation turned up three
things that must be resolved first, one of them a fault:

- **`argon2id()` cannot be called from PID 1 as sigil ships it.** It
  allocates through `fl_alloc`, whose large path stores to the raw `mmap`
  return without checking it — so on exhaustion it faults instead of
  returning the error its own `if (mem == 0)` guard is written to expect.
  Reproduced: exit 139. `argon2id_into(mem, ...)` over an `alloc()` arena
  avoids it, since `alloc()` returns 0 cleanly.
- **sigil's argon2 profile costs +377 KB, 352 KB of it `.bss`** that DCE
  cannot strip — one `var SCR[352256]`. Fixable in sigil by taking the
  scratch lane off the tail of the caller-supplied arena; **not** by caching
  it in a global, which is audit rule 8 (a bump-arena pointer in a static)
  and was tried and rejected during this work.
- **There is no provisioning story.** Nothing in either repo tells an
  operator how to produce `emergency_password_hash`. Today it happens to be
  `printf 'pw' | sha256sum`; a salted KDF ends that, so a generator has to
  ship alongside the format.

PBKDF2 was evaluated and rejected: sigil's SHA-256 acceleration is
`#ifdef CYRIUS_ARCH_X86` only, so every ARM edge board runs the software
path — around 164x slower than OpenSSL, which buys roughly 6-9k iterations
in a one-second budget against an attacker doing millions. Argon2's BLAKE2b
has no comparable gap.

### Benchmarks

54 benchmarks, no regressions. Nothing added is on a hot path — the
emergency gate runs at most once, and only on a boot that already failed.

---

## [1.5.7] — 2026-08-25

**Edge boot actually verifies, and stops being a poweroff trap.** Suite
440 → 477 assertions, 0 failures. Requires **argonaut 1.13.2**.

The roadmap said this was blocked on argonaut extending `EdgeBootConfig`
with device paths. It never was — `execute_edge_boot(config, root_device,
hash_device, root_hash, luks_device)` has always taken them as
**parameters**. Meanwhile the gap the roadmap did *not* name was a live
foot-gun, and it is the most important thing in this release.

### Fixed — `"boot_mode": "edge"` was an un-overridable poweroff trap

kybernet parsed **no edge config at all**. `config_edge()` therefore always
returned argonaut's `edge_config_default()`:

```
readonly_rootfs = 1   luks_enabled = 1   tpm_attestation = 1
```

with `verify_boot` defaulting to 1 as well. So writing `"boot_mode":
"edge"` was an unconditional demand for a TPM *and* dm-verity that no
config file could soften — and the refusal path at phase 6c drops to the
emergency shell and then **powers the machine off**. On a headless
TPM-less board that is a poweroff loop.

An `edge` block is now parsed, and **an absent block means detection-only.**
Refusing to boot is a policy an operator opts into, never one they inherit
from a struct default they never saw.

Everything is validated at **load** time — device paths (`/dev/` prefix,
traversal-free, conservative charset), 64-hex root hashes, PCR indices
0-23 — with a loud `klog` + `kmsg` and a fallback to detection-only. A typo
is a config error the operator can read, never a mid-boot poweroff.

### Added — dm-verity integrity verification that actually runs

`veritysetup verify <data> <hash> <root_hash>` walks the hash tree in
**pure userspace**: no device-mapper, no kernel module, no `/dev/mapper`
node. That is why kybernet verifies with `verify` rather than `open`, and
it is what makes this testable in an initramfs where dm is a module nothing
can load.

This is the honest half of the 1.2.0 deferral — "the rootfs image matches
the root hash the operator pinned". Mounting it *through* dm-verity so that
later corruption is caught at read time is the other half, and needs a
device-mapper stack this init cannot assume. That is now filed against
hardware (roadmap v1.5.10), not against a version number.

The dm-verity capability probe no longer causes a refusal. It answers "can
the kernel instantiate a dm target", which `verify` does not need — keying
`readonly_rootfs` to it failed boards that verify perfectly well. The
refusal now keys on the verification **result**.

### Added — PCR baseline comparison, deliberately REPORT-ONLY

`expected_pcrs` is compared against the live reading and reported. It does
**not** refuse, and that is a decision rather than an unfinished edge:

- PCR 7/14 legitimately change on any firmware or kernel update, so
  enforcement turns a routine signed upgrade into a fleet-wide refusal.
- The oracle is `/usr/bin/tpm2_pcrread` — a file living on the very rootfs
  under verification, read through sigil's `exec_capture`, which discards
  the child's wait status and **zero-fills** anything it cannot parse. A
  control that is defeated by replacing a file must not be able to
  permanently brick a board.

That zero-fill is also why an all-zero digest is rejected as a configured
baseline and treated as **UNREADABLE, never MATCH** when read back — an
all-zero baseline would otherwise match a PCR that was never read, i.e.
attestation that can never fail.

### Fixed — an edge refusal opened an unauthenticated root shell

`g_emerg_require_auth` defaults to 0, so a pulled TPM, a missing
`veritysetup` or a corrupted rootfs handed a **console root shell** to
whoever caused it — on a device whose entire purpose is verified boot.
An edge refusal now requires authentication when a password hash is
configured, and when none is configured it does not open a shell at all
(`verify_emergency_auth` fails closed, so offering one would loop the
operator through a password nobody has).

### Added — escape hatches, and the reason `off` is narrow

`kybernet.edge=permissive` runs every check and refuses for none.
`kybernet.edge=off` skips the layer — but **only on a board with no
`root_hash` pinned**; where one is configured it downgrades to permissive.
`/proc/cmdline` is exactly as trustworthy as the bootloader, which is the
surface verified boot exists to protect, so a silent total bypass is the
wrong thing to ship. The board still boots; the verification still runs and
still reaches dmesg.

An operator locked out by a hardware change cannot edit a config file on a
rootfs that is itself what failed to verify, which is why the hatch is on
the cmdline at all — and why the harness exercises both. An escape hatch
that has never been executed is not an escape hatch.

### Fixed — two upstream defects found on the way (argonaut 1.13.2)

- argonaut built every SafeCommand with a **bare binary name**, and
  `execve(2)` does not search `$PATH`. Every `mount` / `veritysetup` /
  `cryptsetup` exec died 127; its whole edge-boot execution path could
  never have succeeded. Unnoticed because no consumer imported the module —
  and found *before* kybernet wired it up, which would have refused boot on
  every edge device.
- `exec_vec_str` waits **unbounded** (uninterruptible under PID 1's blocked
  mask) and **fails OPEN**: it discards `waitpid`'s return and reads a
  `var stbuf[4]` that is **static storage in cyrius, not stack** (verified
  on 6.5.35). A wait that does not land decodes status 0 as exit 0 —
  success. On `veritysetup verify` that is a verification which never ran,
  reported as verified.

kybernet's own `_eb_dmverity_supported` had both problems plus a hardcoded
`/usr/sbin/veritysetup` (wrong on split-usr systems); it now goes through
`run_safe_cmd_timeout` too.

### Changed

`_cmdline_has` moved from `main.cyr` to a new `src/lib/cmdline.cyr`.
`edge_boot.cyr` needs it for the escape hatches, and a `src/lib` module
reaching into `main.cyr` links in the real binary while breaking
`cyrius test src/test.cyr`, which includes only `src/lib`.

### Harness — a real cryptographic round trip

A second initramfs (`initramfs-edge.cpio.gz`) with a real 4 MiB
`veritysetup format` image pair attached as virtio disks — `CONFIG_VIRTIO_BLK`
is builtin, so `/dev/vda` and `/dev/vdb` appear with no modules, no udev
and no losetup. Six assertions: an intact image verifies, a corrupted image
fails and **refuses the boot**, and both escape hatches behave. It SKIPS
cleanly when `veritysetup` is absent on the build host — a missing tool must
never read as a pass. Every gate from 1.5.0-1.5.6 is byte-for-byte
unchanged.


**What it does not cover, stated so the green is not misread:**
`veritysetup open`, the read-only mount, LUKS unlock, and PCR enforcement.
Measured, not assumed — the harness kernel has `CONFIG_BLK_DEV_DM=m`, no
`CONFIG_DM_INIT`, and the initramfs busybox has no `insmod`; in-VM
`veritysetup open` returns "Cannot initialize device-mapper". Putting a
module loader inside PID 1 to make a test pass is scaffolding in the one
process that must never crash.

### `cyrius.lock` carries all five commit pins

The first cut of this release had four. The local gates ran under a
temporary `path = "../argonaut"` override because the 1.13.2 tag did not
exist yet, and a `path` override makes cyrius drop that dep's `commit` line
from the lock — while `cyrius deps --verify` still reports "N verified,
0 failed", because it cannot miss what is not there. Same trap as 1.5.4 and
1.5.5. Regenerated against the real remote tag: **70 deps, 5 commit-pinned**,
and the sibling-free reproduction now passes with a byte-identical binary.

### The edge harness fixture builds on CI

The first cut of the edge gate was written and verified on a dev box with
KVM, no passwordless sudo and no multiarch layout. Three things it could not
surface, all of which broke the Ubuntu runner:

- The edge staging tree is copied with `tar --exclude=./dev` rather than
  `cp -a`. Recreating a character device needs CAP_MKNOD, so `cp -a` of the
  `sudo mknod`-created nodes failed EPERM for the unprivileged runner and,
  under `set -e`, killed the whole build. The nodes are re-made in the edge
  tree with the same best-effort `|| true` pattern the main tree uses.
- Shared libraries are staged at their **original absolute paths**, not
  flattened into `/usr/lib`. There is no `ld.so.cache` in an initramfs, so
  the loader falls back to compiled-in defaults — which on a multiarch
  distro are `/lib/x86_64-linux-gnu` and `/usr/lib/x86_64-linux-gnu`, not
  `/usr/lib`. Flattening worked on Arch and would have produced a silently
  unrunnable `veritysetup` on the Ubuntu runner.
- The fixture image is 1 MiB rather than 4: CI has no bare-metal KVM, and a
  smaller Merkle tree keeps the four extra boots cheap while still being a
  real round trip.

A staged `veritysetup` that cannot start is now detected and **skipped**
rather than failed — kybernet reports "tool unrunnable" as an outcome
distinct from a verification verdict precisely so the gate can tell an
environment problem from a defect. Both paths are exercised: breaking the
library closure deliberately produces a SKIP, not a FAIL, and not a pass.

### Benchmarks

54 benchmarks. Nothing added is on a hot path — the edge layer runs once,
at phase 6c.

The gate flagged `strlen(52 chars)` 27 → 40 ns/op (+48%) on the first run
and passed on the second (40 → 39). This is the **same binary-layout
oscillation diagnosed and bisected at 1.5.5**, not new work: nothing here
touches `strlen` or anything it calls, and the series across releases reads

```
26, 27, 38, 38, 27, 27, 40, 39
```

— two stable attractors ~27 ns and ~39 ns that the tree lands on depending
on where the linker puts the loop. At 1.5.5 this was bisected to a code-SIZE
threshold rather than any single change: reverting either of two unrelated
files moved it back. Absolute cost is 13 ns on a function PID 1 calls a few
hundred times per boot, from logging.

---

## [1.5.6] — 2026-08-25

**aarch64 service spawning was broken in a dependency, and the lock was
missing two commit pins.** No kybernet source change. Requires **argonaut
1.13.1**. 440 assertions, 0 failures.

### Fixed — argonaut's hardcoded x86_64 syscall numbers (upstream)

Found while wiring 1.5.5's pre-exec cgroup placement. argonaut called
`syscall(N, ...)` with literal **x86_64** numbers in paths kybernet uses on
every service spawn and every shutdown — and kybernet builds and ships an
aarch64 binary.

```
syscall(112)  # setsid      x86_64 112, aarch64 157   -> not setsid on ARM
syscall(35)   # nanosleep   x86_64  35, aarch64  35 = unlinkat
syscall(0)    # read        syscall(41) # socket      syscall(87) # unlink
```

So on aarch64 no service argonaut forked ever got its own session, and the
service STOP/poll paths called `unlinkat` where they meant to sleep. This is
exactly the class standing rule 1 exists to prevent, sitting in a dep rather
than in kybernet — the cross-build succeeds either way, which is the whole
problem.

argonaut 1.13.1 fixes it with `src/syscall_compat.cyr`: `#ifdef
CYRIUS_ARCH_*` gated `ag_sys_*` wrappers, plus a switch to the dispatching
stdlib `sys_setsid()`. Pairs verified against the kernel tables before
consuming — clock_gettime 228/113, getsid 124/156, sendto 44/206,
getsockopt 55/209, poll 7 / ppoll 73 (aarch64 has no `poll`).

### Changed — the argonaut import list is 13 modules, and the new one is mandatory

kybernet imports argonaut selectively, so a new module is not picked up
automatically. `types.cyr`, `health.cyr` and `notify.cyr` — all three
imported here — now call `ag_sys_*`, so `src/syscall_compat.cyr` is required
and is listed **first**, mirroring argonaut's own include chain. Omitting it
produces `undefined function 'ag_sys_clock_gettime'`, which links and then
**SIGILLs at runtime** (standing rule 7).

### Fixed — `cyrius.lock` was missing the argonaut and agnostik commit pins

Both the 1.5.4 and 1.5.5 cuts shipped a lock with no `commit` line for the
deps whose local gates had run under a temporary `path = "../<dep>"`
override. `path` makes cyrius skip commit-pin verification, and the lock is
written from disk — so the line is simply absent, and
`cyrius deps --verify` still reports "N verified, 0 failed" because it
cannot miss what is not there.

This cut resolves from the real remote tags with no override:
**70 deps locked, 5 commit-pinned** (sigil, agnostik, libro, argonaut,
patra), 70 verified / 0 failed. Recorded as a manifest rule in CLAUDE.md so
the next dep change follows dep-tag → regenerate lock → verify pins →
consumer-tag.

### Benchmarks

No regressions; five improvements, largest `restart_queue_pop_due_empty`
4 → 3 ns/op. Harness green — 767 ms of a 3000 ms budget, reactor wakeups
24 of a 500 ceiling.

---

## [1.5.5] — 2026-08-25

**Per-service cgroup limits are configured, applied, and proven.** Suite
409 → 440 assertions, 0 failures. Requires **argonaut 1.13.0** and
**agnostik 1.5.1**.

`cgroup_apply_limits`, `cgroup_apply_resource_limits` and
`cgroup_setup_agent` had sat with no production call site since the port.
Wiring them up turned out to need two things the roadmap item did not know
about, either of which alone would have made the feature silently do
nothing.

### Fixed — the limit files did not exist

A cgroup v2 controller's interface files appear in a cgroup **only if its
parent lists that controller in `cgroup.subtree_control`.** Nothing in
kybernet ever wrote it. Verified in the QEMU PID-1 boot before any code was
written:

```
cgroup.controllers     = cpuset cpu io memory hugetlb pids rdma misc dmem
cgroup.subtree_control =                      <- empty, at root AND on the slice
kybernet.slice/kyb-live/memory.max -> No such file or directory
```

Every controller was available; nothing enabled them downward. So a freshly
`mkdir`'d service cgroup held only the core `cgroup.*` files, and every
write `cgroup_apply_limits` would have done returned ENOENT. That is why it
could sit unwired for four releases without anything failing.

`cgroup_enable_controllers()` runs at phase 3a — after the cgroup2 mount,
before any service — and enables memory/pids/cpu at **both** levels: root,
so `kybernet.slice` gets the files, and the slice, so each service does.
Controllers are enabled **one per write**: the kernel parses the buffer
atomically and rejects the whole thing on an unrecognised name, so
`+memory +pids` against a kernel without `pids` would lose `memory` too.
Non-fatal throughout — a kernel with no memory controller should run
services uncapped, not refuse to boot.

This also explains why the 1.5.3 teardown gate never noticed: `cgroup.kill`
is a **core** file, present regardless of subtree_control, so
"removed service cgroups: N" proved directories were created and removed
and nothing about controllers.

### Fixed — `ResourceLimits` is a silent struct collision

The roadmap said to call `cgroup_apply_resource_limits` with
`svc_def_rlimits`. **Doing that literally would have OOM-killed services.**

argonaut defines `struct ResourceLimits { nofile, address_space, nproc,
core }` (32 B). agnostik independently defines a *different* struct with the
*same name* — `{ max_memory, max_cpu_time, max_fds, max_procs, max_disk,
net_bw }` (48 B) — and ships the only `rlim_*` accessors. kybernet links
both. cyrius warns about duplicate fns and duplicate symbols; **duplicate
structs are silent.** A probe on 6.5.35 gives `sizeof(ResourceLimits) == 48`
— agnostik's wins — while `svc_def_rlimits` returns a pointer argonaut
filled to its own layout:

```
rlim_max_memory(r) = load64(r + 0)  -> argonaut's nofile
rlim_max_procs(r)  = load64(r + 24) -> argonaut's core (-1 when unset)
```

A service configured for 1024 open files would have had `memory.max` set to
**1024 bytes** and been OOM-killed on its first page fault.

Limits therefore use agnostik's `cgroup_limits`, which has no twin and whose
five fields are all real cgroup v2 control files, stored on argonaut
1.13.0's separate `cgroup_limits` field (+168). Recorded as standing rule 14
in CLAUDE.md.

### Fixed — the process was placed in its cgroup too late, or never

Placement moved into the child, as step 0 of `kyb_pre_exec`. The parent
cannot do it without a race: argonaut owns fork+exec, so kybernet only
learns the pid after `init_start_service` returns — and for a `simple`
service with a ready_check, that is after the entire readiness poll.

Worse than late. cgroup v2 charges memory on **first touch and does not
migrate charges on move**, so every page the service faulted in before the
move stayed charged to the root cgroup for the life of that memory. And a
**oneshot was never placed at all** — argonaut waits for it inside
`init_start_service` and returns 0, so there was no surviving pid to move.

The child writes the literal `"0"` to `cgroup.procs` — the kernel's "move
the writer" form, so no getpid and no integer formatting. It runs **before**
no_new_privs, capabilities, Landlock and seccomp, because every one of those
can take away the ability to write cgroupfs. The parent creates the cgroup
and writes its limits before calling `init_start_service`.

Placement fails closed only when limits were actually configured: a service
that asked to be capped and would instead run uncapped is a policy
violation. A service with no limits gets best-effort placement — losing its
cgroup costs accounting and the shutdown sweep, not containment.

### Fixed — `cgroup_apply_limits` was fail-fast across independent controllers

It returned on the first error, and the write order is
memory.max → memory.high → cpu.weight → pids.max. On a kernel without the
cpu controller, a service configured for both `cpu_weight` and `pids_max`
got **neither** — cpu.weight returned ENOENT and pids.max was never
attempted. These are independent controllers. Every configured limit is now
attempted and the last failure is returned, so the caller still learns
something did not apply.

### Added — the `limits` config block

```json
{ "name": "svc", "binary": "/bin/svc",
  "limits": { "memory_max": 67108864, "memory_high": 50331648,
              "cpu_weight": 250, "pids_max": 32 } }
```

Same contract as the 1.5.2 `security` block: absent is fine, present but
malformed **rejects the service**. Validated at parse time rather than
discovered at write time — a negative would be formatted as `"-1"` and
rejected by the kernel with EINVAL, silently leaving the service unlimited;
`cpu_weight` outside 1..10000 is EINVAL; `memory_high` above `memory_max`
can never take effect. Plain integers only — no `"64M"` suffixes. `cpu_max`
is deliberately not exposed: the file also takes the literal `max`, and
"quota with an implicit period" is a confusing thing to hand an operator.

### Harness

`kyb-limited` reads its own cgroup back from **inside the service** and the
gate asserts what the kernel accepted, not what kybernet logged:

```
LIMIT-cgroup=/kybernet.slice/kyb-limited     <- a ONESHOT, placed before exec
LIMIT-memmax=67108864   LIMIT-memhigh=50331648
LIMIT-cpuweight=250     LIMIT-pidsmax=32
LIMIT-ctrl=memory pids
LIMIT-unlimited=max                          <- kyb-live, no limits block
```

The oneshot line is the placement proof — it is impossible under the old
post-start create→move. The unlimited control separates "kybernet wrote the
value" from "the file already contained it". cpu.weight and memory.high
together are the regression test for the fail-fast bug: pids.max asserting
alongside cpu.weight means all four writes were attempted.

Every service now gets a cgroup rather than only the long-lived ones, so the
teardown marker moves 2 → 6.

### Benchmarks

54 benchmarks; none added — nothing in this release is on a hot path.
**No regressions** against 1.5.4. The only ≥15% movement in the whole suite
is `cgroup_file (best case, same pair)` 3 → 4 ns/op, one nanosecond.

Worth recording, because the gate did flag something mid-development and the
diagnosis is reusable: an intermediate tree measured
`strlen(52 chars)` at **38 ns/op against a 27 ns baseline (+41%)**, and it
reproduced — clean re-run on an idle machine gave 38 again, and stashing the
1.5.5 source gave back 27. Nothing here touches `strlen` or anything it
calls. Bisecting by file, reverting *either* `cgroup.cyr` *or*
`svc_config.cyr` restored 26–27: a code-size threshold, not a culprit. The
final tree, which adds three further hardening changes, measures 27 again.

The series reads `26, 26, 27, 38, 38, 27`. Sub-30 ns microbenchmarks in this
suite are sensitive to binary layout at the 10 ns scale, and movement is
bidirectional — the same intermediate tree showed `cgroup_file` 5 → 3
(−40%) and `restart_queue_pop_due_empty` 6 → 2 (−67%) alongside the strlen
rise. Treat a single flagged sub-30 ns bench as layout until bisection says
otherwise.

---

## [1.5.4] — 2026-08-25

**The Rust port is complete; `rust-old/` is deleted.** Suite 309 → 409
assertions, 0 failures. Requires **argonaut 1.12.0**.

The 1.5.3 review of `rust-old/` asked whether the port was finished and
found it was not: eight behaviours present in the Rust implementation had
been dropped. Two were security fixes taken on the spot at 1.5.3; the other
six are here, plus the one that review recorded as blocked. With the list
closed, the reference tree is removed — it stays in git history.

### Fixed — deferred restart, the highest-value gap

`src/lib/restart_queue.cyr`. The Rust implementation kept a PendingRestart
queue and a dedicated `TOKEN_RESTART` timerfd: SIGCHLD only *enqueued*, and
the reactor relaunched once the exponential backoff elapsed. kybernet
restarted **synchronously inside `handle_sigchld`**, so a crash-looping
service was relaunched as fast as it could die until `max_restarts` tripped.

The backoff was not merely ignored — it was passed to the wrong parameter:
`init_restart_service(g_init, name, delay)` against
`fn init_restart_service(init, name, stop_timeout_ms)`. Inert rather than
harmful (that parameter is only read while the service is RUNNING/STARTING,
and the SIGCHLD path has already set STOPPED/FAILED), but the delay went
nowhere. Nothing in argonaut read `CrashAction.delay_ms` at all — producers
and struct declarations, zero readers. `TOKEN_RESTART = 4` had sat in
`eventloop.cyr`'s enum since the port with no timer creating it and no
`case 4` in the reactor.

Storage is **static**, not a vec. PID 1 never resets the bump arena, so a
per-crash allocation grows for the life of the system. Dedup is by name
*content*, not pointer, and matters more than it did in Rust: the health
path re-evaluates every tick, so an unconditional push would exhaust the
queue within a minute. `restart_queue_pop_due` scans the **whole** queue —
entries carry different delays (crash backoff, flat 1 s health, 2 s
watchdog), so it is not sorted by `restart_at`, and stopping at the head
would let one long-backoff entry block every shorter one behind it.

Verified in the QEMU harness, not just unit tests. `kyb-crash`
(`/bin/false`) now restarts at ≈2.0 s and then ≈3.0 s — the backoff being
waited on and growing. `qemu/boot-test.sh` gates both markers under
`kybernet.harness=loop`; the boot-only pass shuts down before the reactor
starts, so this is invisible there.

### Fixed — health checks and the watchdog now act

- **Health-check failures were logged forever and never acted on**, which
  defeats the point of configuring a health check. `init_poll_health`
  discards argonaut's threshold verdict, so `handle_health_tick`
  reconstructs it from `health_tracker_count` against `svc_hc_retries` and
  schedules a flat 1 s restart — the Rust delay. Not a crash backoff; it is
  "stop waiting and cycle it".
- **A watchdog kill was a one-way door** — the service was killed and
  stayed dead for the life of the system, which is worse than having no
  watchdog. A 2 s restart is queued for every service
  `init_enforce_watchdog` returns.

### Fixed — `$NOTIFY_SOCKET` was never exported

kybernet bound the notify socket, registered it with epoll and had a
handler ready — but a service discovers that socket through
`$NOTIFY_SOCKET`, and nothing ever set it. The **entire readiness and
watchdog-ping path was unreachable from the service side of the fork.**

This needed a new seam upstream: argonaut assembles the child envp inside
`fork_exec_service`, between fork and exec, where a consumer has none.
argonaut 1.12.0 adds `argonaut_set_extra_env()`; kybernet registers
`NOTIFY_SOCKET=…` immediately after the bind succeeds, mirroring the Rust
implementation's `env::set_var` at the same point.

### Fixed — emergency-shell authentication (`require_auth`)

The 1.5.3 review recorded this as blocked, needing "a password-verify
primitive that does not exist on the Cyrius side." **That was wrong.**
argonaut has shipped `verify_emergency_auth` in `src/security.cyr` for
several releases, and 1.8.6 made it fail closed. kybernet had simply never
imported the module — it is now the 12th argonaut module in the manifest
(no symbol collisions; 10 functions).

`emergency_require_auth` and `emergency_password_hash` are read from
`config.json` and overlaid onto `emergency_shell_default()`, which
hard-codes both off — so without the overlay the gate could never engage
regardless of what an operator configured. A failed password reboots; if
`sys_reboot` returns (CAP_SYS_BOOT dropped, say) the path **hangs rather
than falling through to the shell**. The plaintext buffer is wiped on both
verdicts, since the arena is never reset in a process that can be dumped.

⚠ **Two known weaknesses, stated rather than hidden.** `password_hash` is
an unsalted single-pass SHA-256, so the digest is trivially brute-forced
offline by anyone who can read `config.json`; and PID 1 has no termios
layer here, so the typed password **echoes to the console**. Both are
acceptable against the threat this addresses — a drive-by operator at a
physical console — and both are tracked for v1.5.8.

### Fixed — two smaller port gaps

- **`should_drop_to_emergency` was never consulted in the service wave
  loop**, so a boot where every service failed to start still proceeded to
  the event loop. `start_services` now counts started/failed and checks it.
- **`kill_cgroup`'s per-PID SIGKILL fallback was unreachable** when
  `cgroup.kill` was openable but not writable — Rust checked the write
  result, the port checked only the open.
- `SHUTDOWN_HALT` → `RB_HALT_SYSTEM` is mapped (latent: no caller produces
  HALT today).

### Removed

`rust-old/` — 44 files, 7.9 MB. Deliberately **not** salvaged from it,
recorded here so the decision is not re-litigated: the Rust build and
supply-chain scaffolding (Cargo, Makefile, `deny.toml` — which still
allow-listed agnosys, dropped at 1.3.5 — and codecov.yml); the six rust-old
qemu scripts (none assert anything, and three cargo-build sibling Rust
repos by absolute path; the current harness is far ahead); the fd-0 sanity
assertion in console (invariant by the `open(2)` contract given the three
closes above it); and `KYBERNET_LOG` env-var log levels (PID 1 has no
inherited environment).

### Benchmarks

No regression. 51 → **54 benchmarks**; the restart queue adds three, and
they confirm the static-storage design: `restart_queue_push` **9 ns/op**,
`restart_queue_pop_due` on an empty queue **3 ns/op** — the reactor's
steady state, since the restart tick fires every second on a healthy system
— and `restart_queue_has` against 8 entries **158 ns/op**, the linear
content-compare scan that push dedups through.

---

## [1.5.3] — 2026-08-25

**Lifecycle cleanup and observability.** Suite 296 → 309 assertions, 0
failures; both arches; harness green with two new gates. No dep changes.

Five items from the 2026-08-24 audit that each had a real operational
consequence and no owner. One of the five turned out to be misdiagnosed —
see below.

### Fixed — service cgroups were never removed

`create_service_cgroup` and `move_to_cgroup` were the **only** cgroup calls
with a production call site. `kill_cgroup` and `remove_service_cgroup`
existed and were tested, but nothing outside tests and benches ever called
them, so cgroup directories accumulated for the life of the system and a
`CRASH_GIVE_UP` left a **populated** one behind — the main process had
exited, but anything it forked was still in there and still counted against
the slice.

Now torn down in both places it matters:
- **`CRASH_GIVE_UP`** — the service will not be restarted, so its cgroup is
  killed and removed.
- **Shutdown** — a new `remove_all_service_cgroups()` sweeps argonaut's
  registry after `init_stop_all`. `kill_cgroup` first: "stopped" means the
  tracked PID exited, not that the cgroup is empty, and `rmdir` on a
  non-empty cgroup fails `EBUSY`. Best-effort throughout — a failed `rmdir`
  must not stop the shutdown path reaching `sys_reboot`.

### Fixed — `reload_config` claimed more than it did

SIGHUP did `store64(g_init, new_cfg)` under a comment reading "Re-initialize
argonaut with new config". That overwrites field 0 of `ArgonautInit` and
nothing else — but `argonaut_init_new` **derives** two further fields from
the config at construction: the boot sequence and the service map. Neither
was rebuilt, so a reload left new config values sitting on top of derived
state built from the old config, with no way for an operator to tell.

Rebuilding them is not the fix: the service map holds live runtime state —
PIDs, states, restart counts — for processes that are still running.
Replacing it would orphan every one of them: still executing, no longer
tracked, never reaped. In PID 1 that is far worse than a stale timeout.

So the reload now applies the values that are safe to change while the
system is up (boot/shutdown timeouts, console logging) and **says plainly**
that boot-mode and service-definition changes need a reboot, rather than
appearing total and not being.

### Fixed — edge-boot refusals never reached `dmesg`

Both refusal reasons used `klog`, which reaches stderr and slog. On a
headless board with no console and no writable `/var`, neither survives.
The only `kmsg` line on that path was main.cyr's generic `phase 6c: FATAL
edge-boot prerequisite missing` — the operator learned a refusal happened
but never why.

All four refusal paths now also write to `/dev/kmsg` with the specific
reason (`edge-boot REFUSED: tpm_attestation required, no TPM present`, and
so on), which is what `dmesg` still has after the fact.

### Fixed — the edge-boot budget could not bound anything

`max_boot_ms` was measured **once, after every step it was meant to bound**
— a post-mortem, and warn-only. By the time it noticed, both unbounded
operations had already run: `_eb_dmverity_supported`'s `veritysetup` exec
and `tpm_read_pcr`'s `tpm2_pcrread` exec, each a blocking wait on an
external program with no timeout of its own.

It still cannot interrupt a call already blocked — that needs a timeout
inside sigil's exec path, which is not kybernet's to add. What it can do is
**refuse to start the next expensive step** once the budget is spent, so
`_eb_over_budget` is now checked before each exec-backed step. The terminal
check also stops being advisory: on a device that set a boot budget *and*
requires attestation, a verified boot that ran far past its allowance is a
signal, so that combination now refuses rather than warning.

### Corrected — the "cgroup cache has no production hits" finding was wrong

The audit recorded that `kill_cgroup`, `_cgroup_write_u64` and
`remove_service_cgroup` "bypass" the path cache. They do not: all three go
through `cgroup_file` / `cgroup_path`, which *are* the cached accessors.
The real problem was the one above — those functions had no production call
site at all, so the cache had nothing to serve them. Wiring the teardown in
gives them one; no cache change was needed or made.

### Changed — the harness exercises the cgroup lifecycle

The staged config gains `kyb-live` (`/bin/sleep 30`), the only service in it
that stays **running** — so it is the only one that gets a cgroup at all,
which is correct: a completed oneshot has no surviving process to place. The
harness now asserts `started: kyb-live` and `removed service cgroups: 1`,
covering create → move → kill → rmdir end-to-end in a real PID-1 boot.

That path was previously untested end-to-end: every service in the harness
was a oneshot, so no cgroup was ever created and the new sweep would have
had nothing to remove.

### Tests

- `test_cgroup_teardown` — removal goes through the cached path builder,
  an absent cgroup errors rather than reporting success (the shutdown sweep
  counts on the `Result`), and name validation still guards the teardown
  path so it is not the hole in the 1.4.2 traversal fix.
- `test_reload_config_is_narrow` — live scalars apply, and the boot sequence
  and service map are provably **not** swapped.
- `test_edge_budget_predicate` — unset/negative budgets never trip, a
  generous one does not, an elapsed one does.

### Fixed — two mount options dropped in the Rust→Cyrius port

Found by the `rust-old/` port review done alongside this release (see below).
Both verified against both trees:

- **`/run` was mounted without `mode=0755`.** tmpfs with no `mode=` defaults
  to **01777 — world-writable and sticky** — and `/run` holds the notify
  socket and argonaut's PID files. The Rust implementation passed
  `mode=0755,size=20%`; the port kept the size and dropped the mode, so every
  boot since has come up with a world-writable `/run`. This undercuts
  argonaut 1.8.6's PID-file ownership check (CVE-2018-16888 class) among
  other things.
- **`/dev/pts` was mounted without `gid=5`** (the tty group), so allocated
  ptys got the wrong group owner. Rust passed `gid=5,mode=0620`.

### Reviewed — is the Rust port complete? No.

The question was whether `rust-old/` can be deleted. Every Rust module has a
Cyrius counterpart and Cyrius is a superset almost everywhere — but several
behaviours were dropped in the port and are still missing. **`rust-old/`
should stay until they are closed**; it is the reference implementation for
the restart machinery. Full list in the roadmap under **v1.5.4 — complete the
Rust port**. The largest:

- **Deferred restart is gone.** Rust kept a PendingRestart queue and a
  `TOKEN_RESTART` timerfd; SIGCHLD only enqueued. kybernet restarts
  synchronously, so a crash-looping service is relaunched as fast as it can
  die until `max_restarts` trips. The backoff is not just ignored — it is
  passed as `init_restart_service`'s **`stop_timeout_ms`** argument, and
  nothing in argonaut ever reads `CrashAction.delay_ms` at all.
  `TOKEN_RESTART = 4` remains in the enum with no timer and no `case 4`.
- **Health-check failures never act** — logged forever, never restarted.
- **A watchdog kill is a one-way door** — Rust queued a restart; kybernet
  kills and the service stays dead.
- **`NOTIFY_SOCKET` is never exported**, so no service can discover the notify
  socket and the whole sd_notify path is unreachable from the service side —
  even though `notify_socket_path()`'s comment says it exists for exactly that.

One finding is worth recording for its own sake: the Rust `eventloop` had
`drain_timerfd`, called at the top of both `TOKEN_HEALTH` and
`TOKEN_WATCHDOG`. The port dropped it — and that omission *was* 1.4.2's
CRITICAL-1, the level-triggered timerfd spin that pinned PID 1 at 100 % CPU
and eventually panicked the kernel. It was found and fixed independently at
1.4.2; the port review shows the original had it right.

### Performance

Bench gate: 51 recorded, **0 regressions**. Two entries printed as `noise`
(`classify_signal` 2→3 ns, `event_token+flags` 4→5 ns) — 1 ns moves under
the `MIN_DELTA_NS` floor added at 1.5.1, which is exactly the case that
floor exists for. `sandbox_basic_service` improved 230 → 218 ns (−5%).

---

## [1.5.2] — 2026-08-25

**Per-service security profiles, as config data — and the capability
numbers they depend on were wrong.** Requires **argonaut 1.11.0** and
**agnostik 1.5.0**. Suite 255 → 296 assertions, 0 failures.

1.4.3 delivered the mechanism (argonaut's pre-exec hook + `kyb_pre_exec`)
but no service carried a policy, so the hook was a no-op in practice. This
is where profiles become real. Completes audit HIGH-1's follow-through.

### Fixed — capability numbers were not kernel capability numbers

The security fix in this release, and it was live the moment capability
policy stopped being decorative.

**agnostik and argonaut both define `enum LinuxCapability`, with the same
member names.** kybernet links both, so "last definition wins" silently
decided which numbers the privilege drop used — argonaut's, which were a
13-entry list in an arbitrary order: `CAP_NET_BIND_SERVICE` = 0,
`CAP_SYS_ADMIN` = 1, `CAP_SETUID` = 5. The kernel's are 10, 21 and 7.

`drop_caps_from_set` builds a mask with `1 << cap` and feeds it to
`capset(2)`. So **"keep `CAP_SYS_ADMIN`" retained kernel capability 1 —
`CAP_DAC_OVERRIDE` — and dropped `CAP_SYS_ADMIN`.** Every capability name an
operator could write meant a different capability than they wrote.

agnostik's numbering was wrong too, in its own way: `CAP_MAC_OVERRIDE` (32)
and `CAP_MAC_ADMIN` (33) were **absent entirely**, shifting everything above
31 down by two, and `CAP_AUDIT_READ`/`CAP_AUDIT_CONTROL` were transposed.

Both are corrected upstream (argonaut 1.11.0, agnostik 1.5.0) to the kernel
table with explicit values. Because they now agree, the toolchain no longer
reports a conflicting-value collision on any `CAP_*` symbol — previously a
standing wall of `duplicate symbol ... redefined with conflicting value`
warnings that had been treated as noise for releases. Filed in the
2026-08-24 audit as `cap-ordinal-vs-kernel-number`.

### Added — profiles are data, not code

A profile lives in `/etc/kybernet/config.json`, so changing what a service
may do does not mean rebuilding PID 1:

```json
"security": {
  "no_new_privs": true,
  "capabilities": ["cap_net_bind_service"],
  "landlock":     [{"path": "/usr", "access": "read-exec"}],
  "seccomp":      "basic"
}
```

- **`capabilities` is a KEEP-list.** Present-and-empty means drop
  everything; absent means no capability policy at all. Names are the
  lowercase kernel spelling (`cap_sys_admin`) that `capsh(1)` and
  `capability(7)` use, parsed by agnostik's new `capability_parse`.
- **`landlock`** becomes an agnostik `sandbox_config`; `access` is
  `none` / `read` / `read-write` / `read-exec`.
- **`seccomp` names a profile** rather than carrying a raw syscall list — a
  BPF filter is not something to hand-assemble in a config file, and a wrong
  one is a service that dies on its first `read()`.
- **`no_new_privs` defaults on** for anything that asked to be confined:
  both Landlock and seccomp require it, and it is what stops a setuid binary
  handing the privileges straight back on exec.

**Every malformed profile rejects the service.** An unknown capability name,
an unknown access mode, an unknown seccomp profile, a Landlock rule without
a path — all refuse to start it. Running a service whose confinement could
not be parsed is strictly worse than not running it, and silently ignoring a
capability name is how you come to believe a service is confined when it is
not.

### Added — the harness proves confinement, as root

The staged config gains `kyb-confined`, which carries a real policy (drop
every capability, set `no_new_privs`) and then reports its **own**
`/proc/self/status` to `/dev/console`. `boot-test.sh` asserts:

```
OK: kyb-confined dropped all capabilities (CapEff=0)
OK: kyb-confined has no_new_privs set
```

So the gate checks the policy *took effect in the child*, rather than
trusting that `kyb_pre_exec` was called.

This is also **the privileged validation of `drop_cap_sets()`** the roadmap
carried as an open item. The unit suite runs unprivileged, where every
capability path short-circuits on the euid check and `capset(2)` never
executes; under QEMU kybernet is genuinely PID 1 as root and it does.

Verified the gate can fail: with the capability drop disabled the same boot
reports `CapEff: 000001ffffffffff` — the full root set — and the harness
fails. That value is bits 0–40, which independently confirms the kernel's
41 capabilities and the corrected `CAP_LAST_CAP`.

### Tests

- `test_security_profile_parse` — capabilities land as **kernel** numbers
  (10 for `cap_net_bind_service`, 5 for `cap_kill` — the assertion that
  would have caught the collision), Landlock rules and access mapping, and
  the named seccomp profile.
- `test_security_profile_defaults_and_rejection` — absent block is a strict
  no-op, empty capability list means drop-all, `no_new_privs` defaults on,
  and five malformed-profile shapes each reject the service.
- `test_capability_numbers_are_kernel` — 18 values pinned against the kernel
  table, including the tail agnostik had shifted.
- agnostik `test_v141_capability_numbers.tcyr` — 35 assertions, full
  roundtrip over all 41 members.

### Still open from the roadmap item

The aarch64 seccomp syscall table (eight values from asm-generic that the
cyrius stdlib does not export) remains **unvalidated on real aarch64
hardware** — the harness is x86_64/KVM only. Unchanged from 1.4.2; carried
forward.

---

## [1.5.1] — 2026-08-25

**Boot stages that do something.** Requires **argonaut 1.10.1**. Suite
235 → 255 assertions, 0 failures; both arches clean; harness green and back
under the original 3000 ms budget.

`execute_boot_stage(stage)` was a switch whose eleven arms *and* `default`
all returned 1 — semantically `return 1;`. So `run_boot_stages` always took
the success branch, `init_mark_step_failed` was unreachable, and the
caller's `if (boot_r < 0)` emergency-drop path could never fire. Every
`boot: <stage>` line an operator saw was theatre. 1.4.2 audit MEDIUM.

### Added — three honest answers per stage

`src/lib/boot_stages.cyr` (new). Each stage returns one of:

- **`STAGE_OK`** — the work was performed or verified
- **`STAGE_SKIP`** — this deployment does not perform this stage; argonaut
  records `STEP_SKIPPED`, which `init_is_boot_complete` accepts
- **`STAGE_FAIL`** — it should have worked and did not

`SKIP` is the load-bearing addition. Several stages describe work kybernet
genuinely does not do — it never starts udev; devtmpfs covers `/dev`. The
two options before were to claim `COMPLETE` and lie, or `FAIL` and abort a
healthy boot. Neither is honest, so argonaut 1.10.1 grew a third state.

What each stage now actually checks:

| Stage | Behaviour |
|---|---|
| `MOUNT_FS` | verifies `/proc`, `/sys`, `/dev` are really mounted — the first point that turns a failed required mount into a failed stage (phase 3's Err path only logs) |
| `DEVICE_MGR` | verifies `/dev` is usable (`/dev/console` present), then **SKIP** — kybernet does not run udev |
| `VERIFY_ROOTFS` | **OK** when edge verification applied, **SKIP** when the deployment never asked for it |
| `SECURITY` | verifies the per-service sandbox hook is armed **before any service spawns** — a real ordering check, since a hook registered after the first spawn confines nothing. Probes Landlock support and logs if absent |
| service groups | reports whether that group's services came up; a group with no services in this deployment is **SKIP**, not a failure |
| `BOOT_COMPLETE` | reaching it is its completion |

An unknown stage returns `SKIP` rather than silently passing — argonaut can
add stages.

### Changed — services start when a stage needs them

Service-group stages report whether their services came up, so the services
must have been attempted first. `run_boot_stages` now starts them on demand
via an idempotent `ensure_services_started()`; phase 8 calls the same
wrapper, covering modes whose sequence has no service stage. Previously
those stages were evaluated *before* any service existed — part of why they
all returned 1.

### Changed — harness

The QEMU config moves to `boot_mode: recovery`, whose sequence is the four
early stages plus boot-complete and whose default service set is empty.
Two consequences:

- The stage outcomes are now assertable on a clean happy path. Previously
  `BOOT_MINIMAL`'s required `STAGE_AGENT_RUNTIME` failed for real (daimon's
  binary is not staged in the initramfs), so every harness boot routed
  through the emergency shell — which masks whether stages actually succeed.
- **Budget back to 3000 ms from 6000.** The 6000 existed for daimon's
  10 × 200 ms ready-check retry against a port nothing listens on. Recovery
  mode has no daimon, the retry disappears with it, and boots land at
  **~650 ms** again.

New gates: the `skipped (not applicable)` marker must appear, and
`FATAL: required boot stage failed` must **not** — a check that could not
have fired before 1.5.1, since a stage failure was structurally impossible.

### Changed — the bench gate got a noise floor

`MIN_DELTA_NS` (default 3). `cyrius bench` reports whole nanoseconds, so a
benchmark at 2–5 ns/op moves ≥15% whenever it moves *at all* — one ns on a
3 ns measurement is 33%. Three releases running, the only flagged
regressions were 1–2 ns wobbles on sub-10 ns benchmarks in code the release
never touched (`classify_signal`, `cgroup_file`, `Ok+is_ok`), each of which
came back as an "improvement" the following release. A regression must now
be **both** ≥15% and ≥3 ns absolute; sub-threshold percentage hits print as
`noise` instead. A 15% regression on anything above ~20 ns/op still trips.
A gate that cries wolf gets ignored, which is worse than no gate.

### Upstream — argonaut 1.10.1

`init_mark_step_skipped` (the third state), `init_service_ready` (the
"is this service up" predicate, oneshot-aware), `init_boot_sequence`, and
`config_set_boot_mode`.

### Tests

- `test_boot_stage_results` — each stage's honest answer, including that an
  unknown stage does not pass and that `BOOT_COMPLETE` is not gated on
  service state.
- `test_boot_stage_security_requires_hook` — the security stage **fails**
  with no hook registered and passes with one. This is the ordering
  guarantee, asserted rather than assumed.
- `test_boot_stage_service_groups` — a group whose service has not started
  fails; a completed oneshot satisfies it; an absent group skips.
- `test_required_stage_failure_propagates` — a failed required step blocks
  `init_is_boot_complete`, while a **skipped** one does not. That contrast
  is the whole reason for the third state.

---

## [1.5.0] — 2026-08-24

**Services actually come from config.** Requires **argonaut 1.10.0**. Suite
203 → 235 assertions, 0 failures; both arches clean; the QEMU harness now
boots with real services and asserts on them.

This is the largest gap the 1.4.2 audit surfaced. `load_config()` parsed four
scalar fields and never touched the services array — main.cyr said so in a
comment — so `config_services(cfg)` was always the empty vec argonaut's
default returns, `resolve_service_waves` short-circuited on it, and
**`start_services()`'s wave-loop body had never executed in a real boot.**
Everything downstream of it was untested by construction, and three separate
defects were hiding there. Running the code for the first time found all
three.

### Added — JSON service definitions

- **`src/lib/svc_config.cyr`** (new) — `svc_defs_from_json` /
  `svc_def_from_json`, mapping a config document to argonaut
  `ServiceDefinition`s: `name`, `description`, `binary`, `args`,
  `depends_on`, `type`, `restart`, `enabled`, `pid_file`, and a nested
  `health_check`. In its own module so `test.cyr` can drive it with literal
  documents instead of needing a file on disk.
- `load_config` now parses the **value tree** (`json_v_parse_buf`) rather
  than the flat `json_parse` pair list. The array was structurally out of
  reach of the old call — bayan has had `json_v_*` the whole time.
- Enum fields go through argonaut 1.10.0's `*_parse` inverses rather than a
  hand-rolled mapping, and an unrecognised value **rejects the service**
  rather than defaulting it. A typo in `restart` should not silently become
  `RESTART_ALWAYS`.
- Type-strict accessors: `"enabled": "false"` is a *string*, and treating it
  as truthy because the key exists would enable a service the operator
  disabled. Relatedly, `log_to_console` is now read as a real JSON bool —
  the old code compared it against the **string** `"false"`, so `false`, the
  spelling any operator would actually write, was ignored.
- A malformed service entry is skipped with a log line rather than aborting
  the whole config: losing one misconfigured service is recoverable, losing
  every service to one typo is a dead boot.

### Fixed — three defects in the never-executed start path

- **Every `init_start_service` call would have returned -1.**
  `resolve_service_waves` returns waves of boxed `Str`, but argonaut keys its
  service map by cstr (`str_data(svc_def_name(sd))`), so passing the box made
  `map_get` miss silently. kybernet already computed `name_cs` one line
  above and passed `name` anyway. Same fix on the restart path in
  `handle_sigchld`. Filed in the 1.4.2 audit as reachable-only-in-theory;
  1.5.0 is when it became reachable.
- **The boot-mode default services were never started.** `start_services`
  resolved waves over `config_services(config)` — the config half only —
  while `argonaut_init_new` registers the defaults *and* the config
  services. Now resolves over argonaut 1.10.0's `init_service_defs(init)`,
  which returns the full registered set.
- **Every successful oneshot was logged as "FAILED to start".**
  `init_start_service` is tri-state, not a pid: `>0` a live process, `==0` a
  `SVC_ONESHOT` that ran to completion with exit 0 (there is no surviving
  process to place in a cgroup), `<0` failure. The `pid > 0` test collapsed
  the middle case into the failure arm.

### Changed — the QEMU harness starts real services

`build-initramfs.sh` stages an actual `/etc/kybernet/config.json` with two
oneshots where `kyb-svc` depends on `kyb-dep`, and `boot-test.sh` asserts
three new markers: `config: services parsed: 2`, and
`completed (oneshot):` for **both** services. The dependent's marker is the
load-bearing one — it only appears if wave ordering worked *and* a completed
oneshot satisfied a dependency.

**Boot budget raised 3000 → 6000 ms, and it is not a regression.** This is
the first release where the harness forks anything at all. Measured: ~2000 ms
of the new cost is `daimon`, a `BOOT_MINIMAL` default whose ready check is
10 retries × 200 ms of TCP connects against port 8090, which nothing listens
on because its binary is not staged in the initramfs. That is argonaut
behaving correctly for a service that fails to come up. Typical run is now
~2700 ms; a spin or hang still blows well past 6000 ms.

### Upstream — argonaut 1.10.0

Driven entirely by this release; see argonaut's changelog. Headline: a
**completed oneshot could never satisfy a dependency**, because the check
required `STATE_RUNNING` and a oneshot ends `STATE_STOPPED` — so nothing
could depend on a oneshot, which is exactly how you express "run this setup
step before X". Found by this harness on its first boot with a real
dependency. Plus the enum `*_parse` inverses, `init_service_defs`, the
`svc_def_set_*` setters, and `svc_hc_*` HealthCheck accessors (prefixed to
avoid a silent collision with agnostik's same-named `hc_*` for a different
struct layout).

### Tests

- `test_svc_config_parse` — field mapping, arg/dep arrays, `enabled: false`
  honoured, defaults for a minimal entry, malformed entries skipped, and an
  unrecognised enum rejecting the service rather than defaulting it.
- `test_svc_config_health_check` — nested health-check construction, and a
  malformed one rejecting the service rather than starting it unmonitored.
- `test_config_services_reach_argonaut` — the end-to-end property: N services
  in config become N registered with argonaut, the registered set includes
  the defaults, names resolve by cstr, and every wave name resolves via
  `str_data` (the seam that made every start return -1).

---

## [1.4.3] — 2026-08-24

**Closes the one finding 1.4.2 deferred, and turns the rest of the codebase's
deferrals into a roadmap.** Requires **argonaut 1.9.0**. Suite 194 → 203
assertions, 0 failures; both arches clean; harness green including the reactor
gate (21 wakeups of a 500 ceiling).

1.4.2 filed audit **HIGH-1** — 686 lines of seccomp / Landlock / privilege-drop
code, ~26 % of kybernet's source, reachable from no production path — and
deferred it as *"not source-fixable in this repo"*. That was wrong. argonaut is
first-party; the correct fix was to add the missing seam rather than wait for
one. **All 20 findings from the 2026-08-24 audit are now closed.**

### Added — per-service sandbox at pre_exec (audit HIGH-1, closed)

- **argonaut 1.9.0** contributes the seam: `argonaut_set_pre_exec_hook(fp)`,
  invoked in the **child** after the signal-mask reset and immediately before
  `execve`, receiving the `ServiceDefinition`. It **fails closed** — a non-zero
  return aborts the child with **exit 126** (distinct from 127, "exec failed")
  instead of exec'ing the service unconfined. argonaut does not interpret the
  policy; it supplies the window and the definition.
- argonaut also exposes `svc_def_seccomp` / `svc_def_landlock` /
  `svc_def_capabilities` (+ setters). These three fields had been sitting in
  `ServiceDefinition` at offsets 144/152/160, zero-initialised, since the struct
  was written — with no accessors, so no consumer could reach them. Adding them
  is **layout-neutral and additive**.
- **`src/lib/service_sandbox.cyr`** (new) — `kyb_pre_exec`, registered in phase 6
  before any service can spawn. Applies, in this order:
  **no_new_privs → capabilities → Landlock → seccomp.** The order is
  load-bearing: seccomp goes last because an installed filter would otherwise
  kill the prctl/capset/landlock calls above it unless every one were
  allowlisted.

  **Policy is opt-in per service.** All three fields default to 0; a service with
  no policy gets a strict no-op and behaves exactly as it did in 1.4.2. This is
  deliberate — a uniform allowlist applied to every service is an efficient way
  to make a system unbootable, and PID 1 is the wrong place to discover that.
  Authoring profiles for the default AGNOS services is the **v1.5.2** roadmap
  item.

  The hook was factored into its own module rather than left in `main.cyr` so
  `test.cyr` can exercise it directly.

### Fixed — `sandbox_from_config` was fail-open (MEDIUM-1)

Found while making this function load-bearing. It returned a **bare `0`** — not
a `Result` — for `case 0` and `default`, and `return` exits the whole function
rather than the iteration. So a single `FS_NO_ACCESS` rule (0 is a legitimate
agnostik `FsAccess` value) **silently discarded the entire sandbox**: every other
rule in the config went unapplied, `sandbox_apply` was never reached, and the
caller got `0`, which `is_err_result` reports as success.

Now: access 0 skips only its own rule (fail-closed — a path absent from a
Landlock ruleset is denied), 1/2 map as before, 3 (read+exec) is wired to the
handler `_access_to_flags` already supported, and anything unrecognised returns
`Err(EINVAL)`.

### Tests

- `test_pre_exec_hook` — no-policy service is a strict no-op; null `svc_def` is
  safe (this runs in a forked child of PID 1, where a fault is a dead service);
  and a capability policy while unprivileged **fails closed**, so argonaut aborts
  the child rather than exec'ing unconfined.
- `test_sandbox_from_config_fail_closed` — empty config is `Ok`, an
  `FS_NO_ACCESS` rule returns a real `Result`, and an unrecognised access fails
  closed.
- argonaut side: `tests/tcyr/pre_exec_hook.tcyr` (18 assertions) covers field
  defaults, setter round-trips, neighbour fields provably undisturbed, hook
  registration returning the prior value, the hook running with exec still
  happening (child exits 0), the fail-closed path (child exits 126, binary never
  runs), and clearing the hook.

### Added — v1.5.x roadmap arc

A sweep of the source and of the 1.4.2 audit's survived-but-unfixed findings,
organised into an arc. The through-line: kybernet's *mechanisms* are now correct
and gated, but several are wired to nothing.

- **v1.5.0 — services actually come from config.** `load_config()` never
  populates the services array, so `config_services()` is always empty,
  `resolve_service_waves` short-circuits, and **`start_services()` is a no-op on
  every real boot**. Everything downstream is untested-by-construction —
  including a latent `Str`/cstr mismatch where `init_start_service` receives a
  boxed `Str` and treats it as a cstr.
- **v1.5.1 — boot stages that do something.** `execute_boot_stage` is
  `return 1` for all 11 arms plus `default`, so `init_mark_step_failed` is
  unreachable and the emergency path can never fire.
- **v1.5.2 — per-service security profiles.** Completes HIGH-1 by authoring real
  profiles; also the two validations 1.4.2 flagged (`capset` on privileged
  hardware, the eight asm-generic aarch64 seccomp numbers on real hardware).
- **v1.5.3 — lifecycle cleanup and observability.** Service cgroups never
  removed; `reload_config` leaving argonaut half-updated on SIGHUP; edge-boot
  refusal reasons never reaching `/dev/kmsg`; the edge-boot time budget measured
  after the work it is meant to bound; the cgroup path cache having no production
  hits.
- **v1.5.4 — close the remaining edge-boot deferrals.** Folds in the stalled
  v1.2.1 scope — `edge_boot.cyr` still detects TPM and dm-verity but verifies
  neither. Unblocked now that argonaut is in scope for edits.

### Changed

- `[deps.argonaut]` `1.8.6` → **`1.9.0`**.
- README.md and CLAUDE.md no longer describe the security stack as unwired;
  they now state that the mechanism is delivered and the profiles are v1.5.2.
- CLAUDE.md's "do not modify dep repos" rule is corrected: every AGNOS dep is
  first-party and editable — **only the cyrius language repo is off-limits**.
  Deferring a fix as "blocked upstream" when the upstream is first-party is the
  mistake this release exists to correct.

---

## [1.4.2] — 2026-08-24

**P(-1) security / correctness / hardening pass — the fifth, and the first
since 1.1.5.** Full report in
[`docs/audit/2026-08-24-audit.md`](docs/audit/2026-08-24-audit.md).

**2 CRITICAL / 5 HIGH / 7 MEDIUM / 6 LOW — 19 of 20 closed**, one deferred on an
upstream blocker. Eight independent audit lenses swept the full source; every
finding was then handed to a separate pass instructed to **refute** it, and 13 of
39 candidates did not survive (listed in the report so they are not re-filed).
Suite **177 → 194 assertions**, 0 failures, both arches clean, QEMU harness green.

Both CRITICALs were invisible to every existing gate, and that — not the code —
is the real finding. Fixed structurally, not just patched.

### Security / correctness — CRITICAL

- **CRITICAL-1 — the health and watchdog timerfds were never drained, so PID 1
  span at 100 % CPU ~10 seconds after every boot and eventually panicked the
  kernel.** `epoll_add_read` registers with plain `EPOLLIN` (level-triggered) and
  a timerfd stays readable until its 8-byte expiration counter is `read()` — but
  both fds were consumed inline as call arguments (`epoll_add_read(epfd,
  result_unwrap(hfd_r), TOKEN_HEALTH)`) and bound to nothing, so nothing in the
  tree *could* drain them. **Measured** against the real reactor: 1,019,588
  iterations with `epoll_wait` never blocking once, and 269,171,480 bytes of heap
  consumed, in 3 seconds (~90 MB/s of unreclaimable bump-arena growth). PID 1 is
  exempt from the OOM killer, so the kernel kills every other process first; when
  mmap finally fails `alloc()` returns 0 and the next `store64` writes to address
  0 → SIGSEGV in PID 1 → *"Attempted to kill init!"*. Fixed by retaining both fds
  and draining via the stdlib's `timerfd_drain()` as the **first** statement of
  each handler, ahead of the `g_init == 0` early return.
- **CRITICAL-2 — `struct epoll_event` layout was hardcoded to x86_64.** x86_64 is
  the only arch that packs it (stride 12, `data` at +4); aarch64 uses the natural
  layout (stride 16, `data` at +8). The cyrius stdlib already dispatches on this
  when *building* an event, so the read side was provably inconsistent with the
  write side. On aarch64 the kernel filled 128 bytes into a 96-byte buffer — a
  kernel-written heap overflow — and every token decoded from the wrong offset,
  so all events fell through to "unknown epoll token": **SIGCHLD and SIGTERM were
  never processed**, meaning no reaping and no shutdown. Now `#ifdef
  CYRIUS_ARCH_*`-gated, matching the notify.cyr precedent.

### Security — HIGH

- **HIGH-2 — the edge-boot trust gate fell through to a full boot.**
  `edge_boot_run()` is fail-closed internally, but `drop_to_emergency()` *returns*
  when the shell exits, and the caller then continued into phases 7 and 8. On a
  device demanding `tpm_attestation`, removing the TPM produced a FATAL log, a
  root recovery shell, and then a completely normal boot of every service. Now
  powers off after the recovery shell rather than continuing.
- **HIGH-3 — the seccomp filter had no architecture check.** It loaded
  `seccomp_data.nr` as instruction 0 and never examined `seccomp_data.arch`.
  Syscall numbers are per-ABI (x86_64 nr 11 is `munmap`; i386 nr 11 is `execve`),
  so a process switching ABI via `int 0x80` or x32 was matched against an
  allowlist built for different numbering — the textbook seccomp bypass. The
  filter now emits `LD arch` / `JEQ AUDIT_ARCH → else KILL` / `LD nr` ahead of the
  allowlist, and `test_seccomp_builder` asserts each of those three instructions.
- **HIGH-4 — seccomp jump offsets truncated past 254 syscalls.** BPF `jt`/`jf` are
  u8; the only guard was against `BPF_MAXINSNS` (4096), so larger filters had
  offsets silently truncated by `store8` and jumped to arbitrary instructions.
  Capped at `SECCOMP_MAX_ALLOW = 254` with boundary tests both ways.
- **HIGH-5 — `seccomp_basic_service()` hardcoded x86_64 syscall numbers.** On
  aarch64 those numbers name unrelated calls, so the filter denied `read`/`write`/
  `exit` (killing every sandboxed service on its first `read()`) while allowing
  calls nobody intended. Now a per-arch table that also handles the real ABI
  differences — no `dup2`, no `arch_prctl`, `epoll_pwait` not `epoll_wait`.

### Deferred — HIGH-1: the advertised security stack is applied to nothing

`seccomp.cyr` + `sandbox.cyr` + `privdrop.cyr` — **686 lines, ~26 % of kybernet's
source** — are referenced from `test.cyr` and `bench.cyr` only. seccomp and
Landlock must be installed in the child between `fork` and `exec`, and argonaut
(which owns spawning) exposes **no pre_exec hook**, so there is no seam for
kybernet to run code in the child. Not fixable in this repo.

README.md and CLAUDE.md previously advertised this as delivered; both now state
plainly that the modules are built and tested but **not applied**. The defects
found *inside* that code (HIGH-3/4/5, MEDIUM-1) are fixed now so it is correct
whenever the hook lands.

### Security / correctness — MEDIUM

- **MEDIUM-1 — `drop_capabilities()` dropped only the bounding set.**
  `PR_CAPBSET_DROP` bounds what can be *regained* on exec; it takes away nothing
  the process holds. `secure_pre_exec(0, 0, 0)` therefore returned `Ok` while
  leaving the caller fully privileged. Now also issues `capset(2)` to clear
  effective/permitted/inheritable, and stops swallowing drop failures.
- **MEDIUM-2 — TPM PCR read failed open.** sigil's `exec_capture` returns the
  captured byte count and discards the child's wait status, so a missing
  `/usr/bin/tpm2_pcrread` surfaces as `Ok(0)` and PCRs come back zero-filled — an
  attestation "pass" from a tool that never ran. Checked consumer-side.
- **MEDIUM-3 — service names were interpolated raw into the cgroup path**, so
  `/` or `..` walked out of the slice into an arbitrary cgroup directory that
  kybernet then created and wrote `cgroup.procs` into. Same defect argonaut closed
  at 1.8.6; `cgroup_name_is_safe()` now gates both entry points.
- **MEDIUM-4 — the emergency shell inherited PID 1's blocked signal mask**
  (inherited across fork, preserved across execve), so Ctrl-C was inert in the one
  shell where an operator most needs it.
- **MEDIUM-5 — crash-restarted services escaped their cgroup.**
  `init_restart_service()` returns a live PID and it was discarded, so the first
  restart left the service outside its cgroup for the rest of uptime — no limits,
  and `cgroup.kill` misses it at shutdown.
- **MEDIUM-6 — `slog()` did no JSON escaping**, so a service name containing a
  quote or newline produced malformed JSON and could forge log fields.
- **MEDIUM-7 — unbounded arena growth in the reactor and logging hot paths.** The
  allocator is a bump arena with no free; `epoll_wait_events` allocated on every
  wakeup and `klog2` built two `str_builder`s per call *even with slog disabled*.
  Reactor scratch moved to BSS with a `vec_truncate`-reused result vec; the
  structured-log line is now built in a static buffer with zero allocation.

### Fixed — LOW

- `_log_write`'s `copylen = 254 - plen` went **negative** for a prefix longer than
  254 (a negative memcpy length from PID 1). Latent; now clamped. The 1.1.5 audit
  bounded `msg` but not `plen`.
- The literal `syscall(26, 0x30)` boot checkpoint documented only its x86_64
  fallback; on aarch64 it lands on `inotify_init1(0x30)`. Equally inert, now
  equally documented.
- `timer_new` ignored `timerfd_settime`'s result (an armed-looking fd that never
  fires — health/watchdog silently dead), and `eventloop_setup` discarded
  `epoll_add_read`'s Result, leaking the fd. Both checked, closed and logged.
- `do_shutdown` closed `g_log_fd` without zeroing it; since that global doubles as
  slog's open-flag, the following `klog` wrote to a closed, eventually recycled
  descriptor.
- `_mount_table[288]` sat at **exact** capacity — the 1.1.5 audit's deferred LOW-2.
  Grown to `[480]`; the next entry added would have overflowed BSS silently.
- **The benchmark regression gate had a blind spot**: it split CSV rows on comma,
  so the two benchmark labels containing a comma never matched their history row
  and were silently exempt — 2 of 51.

### Added — the reactor gate (`kybernet.harness=loop`)

The root cause behind CRITICAL-1 surviving four audits: **no release gate had ever
executed a single event-loop iteration.** `kybernet.harness=1` shuts down at
phase 9, before the reactor starts, so the entire defect lived past the gate's
last instruction.

`qemu/boot-test.sh` now runs a second QEMU pass with `kybernet.harness=loop`,
which runs the real loop for 5 s with shortened timer intervals and prints its
wakeup count. A reactor that sleeps between ticks wakes ~21 times; the ceiling is
500. **Verified to fail on the unfixed shape** — with the drains commented out the
gate reports `FAIL: reactor gate produced no wakeup count` followed by `FAIL:
kernel panicked in reactor mode`, reproducing the full predicted chain in a real
PID-1 environment.

Also added: `test_timerfd_drain_clears_readiness`, which asserts an undrained
timerfd *stays* ready (proving the test exercises the real condition) and that a
drain clears it.

### Verification

- **194/194 tests pass** (was 177; +17 assertions, all regression coverage for
  findings above).
- x86_64 and aarch64 both build clean under `CYRIUS_DCE=1`.
- `cyrius deps --verify`: 68 verified, 0 failed.
- **QEMU harness OK** — all markers, 682 ms of a 3000 ms budget, **reactor
  wakeups 21** of a 500 ceiling.
- **Benchmarks: 25 improved, 0 real regressions.** `epoll_wait(timeout=0)`
  **365 → 302 ns/op (−17 %)** from removing the per-wakeup allocations;
  `event_token+flags` −20 %; `klog2_sim` −8 %. The gate flagged two items which
  were confirmed as **noise, not regressions**: `cgroup_file (best case, same
  pair)` measured 3/3/4 ns across three re-runs against a flagged 5 (at 3–5 ns/op
  a single nanosecond exceeds the 15 % threshold, and its code path is untouched
  — this was also the first run it was ever compared, the comma bug having
  exempted it), and `is_mounted(/proc)` measured 55/57/56 against a flagged 60,
  dominated by `/proc/self/mounts` read variance.

### Standing rules added to the audit checklist

1. **Kernel struct *layout* is as arch-specific as the syscall number** — rule 1's
   sibling, and the class behind CRITICAL-2.
2. **Every level-triggered epoll registration needs a drain** — register the fd,
   *retain* the fd, drain it before any early return.
3. **A release gate that stops before the event loop does not test the event
   loop** — keep `kybernet.harness=loop` green and in CI.

---

## [1.4.1] — 2026-08-24

**Toolchain bump to cyrius 6.5.35, every dep to its latest tag, and a
manifest that stopped silently downgrading its own dependencies.** The
cyrius pin moves **6.4.62 → 6.5.35** (matching argonaut 1.8.6 / agnostik
1.4.0 / libro 2.8.12), all four git deps advance, and two manifest defects
are closed: kybernet's `[deps.patra]` pin was **overriding the newer
stdlib fold with an older patra**, and `path = "../…"` fields meant local
builds never resolved the pinned tags at all. **No functional source change was
required** — 177/177 tests, both arches, QEMU harness green.

### Fixed — the patra pin was silently downgrading the stdlib fold

cyrius 6.5.20+ **folds** patra, sakshi and sigil into the stdlib snapshot.
`cyrius deps` overlays a git dep's resolution on top of that snapshot on
*every* build, so a `[deps.<name>]` pin that lags the fold **downgrades the
file**, and `deps --verify` cannot catch it (the lock is written from disk,
recording the downgraded hash). The toolchain said so out loud:

```
warning: ./lib/ shadows version-pinned .../lib — 2 bundled lib(s) differ:
      sakshi 2.4.3 (pinned: 2.4.6), patra 1.12.9 (pinned: 1.12.10)
```

- **`[deps.patra]` git block removed; `patra` added to `[deps].stdlib`.**
  `lib/patra.cyr` is now byte-identical to the fold *and* to patra
  1.13.10's `dist/patra.cyr` (`7cdc24d8…`). The transitive sakshi
  downgrade cleared with it (2.4.3 → 2.4.11, byte-identical to the fold),
  helped by sigil 3.12.7+ dropping its own stale `deps.sakshi` block.
  Mirrors **argonaut 1.8.5**, which retired the identical two blocks for
  the identical reason.

### Fixed — `path = "../…"` made the tag pins inert locally

`[deps.agnostik]`, `[deps.libro]` and `[deps.argonaut]` each carried a
`path` alongside `git`/`tag`. When `path` resolves, cyrius makes the
`git`/`tag` fields **fully inert and skips commit-pin verification** — so
local builds compiled against whatever the sibling working tree happened
to contain, and an unreleased tag would pass every local gate then
hard-fail CI. Measured: `cyrius.lock` carried **3** `commit` lines before,
**5** after.

All three `path` fields are dropped. Local resolution now *is* the CI
resolution — verified in a sibling-free tree: identical lock and a
byte-identical 1,354,272-byte binary.

### Changed — dependency pins

| Dep | 1.4.0 | 1.4.1 |
|-----|-------|-------|
| cyrius | 6.4.62 | **6.5.35** |
| sigil | 3.11.1 | **3.12.9** |
| agnostik | 1.3.4 | **1.4.0** |
| libro | 2.8.0 | **2.8.12** |
| argonaut | 1.8.4 | **1.8.6** |
| patra | 1.12.9 (git dep) | **1.13.10** (stdlib fold) |
| sakshi | 2.4.3 (transitive) | **2.4.11** (stdlib fold) |

The thin sigil surface is unchanged in shape (`dist/sigil-mldsa.cyr` +
`src/sha_ni.cyr` + `src/sha256.cyr` + `src/hex.cyr` + `dist/sigil-tpm.cyr`)
and still mirrors libro's own sigil block, which it must: cyrius dedups
both same-named `sigil` deps to kybernet's root list. Verified still thin —
`.bss` **94,568 B** and **zero** x509/RSA/authenticode symbols in the
binary, against the ~13 MB the monolith would add.

### Changed — cyrius.cyml is documentation, not a ledger

Trimmed **6,924 → 2,784 bytes**. Per-entry archaeology moved here, to the
changelog; the manifest keeps short statements of fact and pointers.

- **No `#` comments inside the `[deps].stdlib` array.** The manifest
  parser stops collecting entries at one and silently truncates the list —
  it does not error. The 1.4.0 array carried five such comments.
- Every `[deps.*]` section now sits at bytes **1,746–2,438**, was
  **5,408–6,557**. cyrius ≤ 6.5.27 read only the first **4,095** bytes of a
  manifest and resolved a `[deps]` section past that window to *zero*
  dependencies, silently; 6.5.28 raised the window to 65,535 and made it
  fail-closed. The trimmed file clears it by a wide margin either way.

### Fixed — CI format gate (broken by the toolchain bump)

cyrius 6.5.28 made **`cyrius fmt` rewrite files in place and print
nothing** (flagged BREAKING upstream; `--dry` is the old stdout
behaviour). The existing gate — `diff -q <(cyrius fmt "$f") "$f"` —
therefore diffs an **empty stream** against every file: it reports drift
unconditionally *and* silently reformats the CI checkout underneath the
later build/test steps. Replaced with `cyrius fmt "$f" --check`, which
sets the exit code and is verified non-mutating at 6.5.35. Matches
argonaut CI. Stale `agnosys` references in both workflows removed.

### Upstream breaking changes — both inert for kybernet

- **argonaut** `audit_log_verify_inclusion` / `audit_log_verify_consistency`
  now take the trusted root explicitly. kybernet calls **neither**, and
  cyrius 6.5.1 makes a wrong-arity call a hard compile error, so a stale
  call site could not have survived the build.
- **libro 2.8.11/2.8.12** change the audit-chain **on-disk preimage**;
  chains written by libro ≤ 2.8.10 will not verify. Affects only
  deployments with `config.audit_persist` enabled (default off). kybernet
  makes zero direct `audit_*` calls — it imports argonaut's audit modules
  only to close the compile-time symbol graph.

### Security — argonaut 1.8.6 fixes that do reach PID 1

argonaut's fourth P(-1) pass (0 CRITICAL / 0 HIGH / 9 MEDIUM / 6 LOW).
Two land directly in kybernet's event loop, which calls `init_poll_health`
→ `execute_health_check`:

- **MEDIUM-2 / MEDIUM-7 — two NULL-pointer dereferences in the health
  loop.** `execute_health_check` returned a bare `0` for a non-`http://`
  target and dereferenced `target` with no null check for every type
  except `HC_PROCESS_ALIVE`, while callers immediately do
  `load64(result + 16)`. Both regression tests crashed argonaut's test
  binary outright before the fix. In kybernet that is a PID-1 fault —
  a kernel panic — reachable by configuring a service with an `https://`
  health URL.

argonaut's MEDIUM-1 (`notify_parse` buffer over-read) and MEDIUM-5
(`verify_emergency_auth` failing open) do **not** reach kybernet: it uses
its own `src/lib/notify.cyr` and its own `drop_to_emergency()`.

### Changed — source (comments only)

- `_ll_access_to_kernel` (`src/lib/sandbox.cyr`) keeps its explicit
  `if`-ladder, but the comment no longer describes the `switch` miscompile
  as live: **cyrius 6.5.20 fixed it.** Root cause was the v5.6.27 regalloc
  NOP-harvest compactor, which deleted the register picker's 4-byte NOPs and
  repaired jump displacements but did not know the switch jump table existed
  — shifting every entry **+4 per preceding case body**. That is exactly why
  bodies of `{ return N; }` were never affected (no local store ⇒ no NOP ⇒ no
  shift) and the accumulating form always was. The ladder stays: correct on
  every toolchain, and this is the per-service Landlock path where a
  miscompile is a PID-1 crash.

### Verification

- **177/177 tests pass**; no functional source change.
- x86_64 **1,354,272 B** (was 1,011,264); aarch64 **1,775,984 B** (was
  1,355,160). Growth is `.text` from the newer agnostik/libro/patra;
  `.bss` holds at 94,568 B.
- `cyrius deps --verify`: **68 verified, 0 failed**, 5 commit-pinned.
- **Benchmarks: no regression ≥ 15 %**; 51 recorded, 18 improved
  (`timerspec_new` −37 %, `capability_set(new+3push)` −25 %,
  `epoll_event_new` −27 %).
- **QEMU PID-1 harness: OK**, all markers, **911 ms** and **673 ms** on two
  runs against a 3000 ms budget (1.4.0 recorded 951 ms).
- **Sibling-free reproduction**: identical `cyrius.lock`, identical binary
  size, 177/177 — so CI resolves exactly what was built locally.

---

## [1.4.0] — 2026-07-13

**Toolchain leap to cyrius 6.4.62 + full dependency refresh, and a THIN sigil
surface: the PID-1 binary drops 14.35 MB → 0.96 MB (x86_64) / 1.29 MB (aarch64).**
The cyrius pin jumps **6.2.11 → 6.4.62** (the whole AGNOS boot pack — argonaut
1.8.4 / libro 2.8.0 — moved with it), every sibling dep advances to its latest
tag, and kybernet stops pulling the monolithic `dist/sigil.cyr`. Two consumer-side
source migrations were forced by the new toolchain/dep graph (both below); after
them the binary is 93 % smaller, **177/177 tests pass**, both arches build clean,
and the QEMU PID-1 harness is green (**951 ms** / 3000 ms budget).

### Changed — manifest

- **`[package].cyrius` pin `6.2.11` → `6.4.62`.** Clears the toolchain-drift
  warning; matches argonaut 1.8.4 / libro 2.8.0.
- **Dep tags → latest:** agnostik `1.3.1` → `1.3.4`, libro `2.7.5` → `2.8.0`,
  patra `1.11.2` → `1.12.9`, argonaut `1.8.3` → `1.8.4`, sigil `3.9.0` → `3.11.1`
  (transitive sakshi → 2.4.3). All 11 argonaut source modules kybernet imports
  are unchanged.
- **`[deps] stdlib` — added `atomic`, `sync`, `sakshi`.** patra 1.12.9's dep
  sidecar now requires `atomic`+`sync` (its WAL/object-store locking moved onto
  the stdlib `sync` mutex, built on `atomic`); libro 2.8.0's sidecar lists
  `sakshi` as a stdlib leaf (previously transitive via agnosys, now gone).
  Without these `cyrius deps` aborts resolving patra/libro. `atomic` precedes
  `sync`; `sigil` stays an external git dep (not a stdlib pin).

### Changed — THIN sigil surface (the headline)

- **`[deps.sigil]`: `dist/sigil.cyr` → `dist/sigil-mldsa.cyr` + `src/sha_ni.cyr`
  + `src/sha256.cyr` + `src/hex.cyr` + `dist/sigil-tpm.cyr`.** At 3.11.1 the full
  bundle inlines the x509/RSA/authenticode path, whose bignum tables carry
  **~13 MB of static `.bss` that DCE cannot strip** and kybernet never touches —
  a full-bundle build measured **14.35 MB** (`.bss` 13,057,440 B). kybernet's
  real sigil surface is two disjoint pieces: (1) the crypto set libro's
  merkle/audit path needs transitively via the argonaut audit modules
  (`sigil-mldsa` = ed25519 + ML-DSA + SHA-512 + crypto_scratch, plus `sha_ni` /
  `sha256` / `hex`) — this **mirrors libro 2.8.0's own sigil block**, and is
  mandatory because cyrius dedups the two same-named `sigil` deps to kybernet's
  root list, so it must satisfy libro's `ed25519`/`hex`/`SIG_ALG_ED25519` or
  `lib/libro.cyr` fails to compile; and (2) kybernet's own TPM surface via
  sigil's per-primitive **`tpm` distlib profile** (`dist/sigil-tpm.cyr` =
  `tpm_detect` / `tpm_read_pcr` / `TPM_SHA256`). Result: **0.96 MB** x86_64
  (`.bss` 90,320 B) / **1.29 MB** aarch64, with **zero** duplicate-symbol
  warnings from sigil (the old full-bundle `run_capture`/`_hex_nibble` warnings
  are gone).
- **dm-verity capability probe is now local** (`src/lib/edge_boot.cyr`,
  `_eb_dmverity_supported`). sigil ships **no dm-verity distlib profile**, and
  its raw `src/dmverity.cyr` cannot be pulled cross-repo (unguarded internal
  `include "src/error.cyr"`). The probe is byte-for-byte sigil's
  `dmverity_supported()` (sysfs `/sys/module/dm_verity`, then a `veritysetup
  --version` fallback via `exec_vec`) — no behavior change to the
  `readonly_rootfs` boot gate. When 1.2.1 wires real dm-verity *verify* (needs
  sigil's `dmverity_open`/`verify` with device paths), revisit sourcing a sigil
  dm-verity profile.

### Fixed — consumer-side migrations for the new dep graph

- **`src/test.cyr` agnostik error-kind clash (was 3 failing assertions).** The
  test built errors with bare `ERR_PERMISSION_DENIED` / `ERR_TIMEOUT`. Under the
  1.4.0 graph those bare names no longer resolve to agnostik (which namespaced
  its kinds to `STIK_ERR_*`) — they now bind to **sigil's** `ERR_PERMISSION_DENIED
  = 3` and **sakshi's** `ERR_TIMEOUT = 5`, the wrong kinds for
  `agnostik_err_new`'s kind→code map (PERMISSION_DENIED mapped onto
  `STIK_ERR_TIMEOUT` → code 1004 + inverted retriability). Switched the test to
  agnostik's `STIK_ERR_*`; `CODE_PERMISSION_DENIED` is unique to agnostik and
  unchanged. Test-only; no production code referenced the bare names.
- **`src/lib/sandbox.cyr` `_ll_access_to_kernel` — cyrius 6.4.62 `switch`
  MISCOMPILE (a PID-1 crash risk).** 6.4.62 miscompiles a `switch` of this exact
  shape — many cases whose bodies **accumulate** (`mask = mask | CONST`) inside a
  loop, closed by a `default: return` — into a **SIGSEGV** at the call site.
  (A `switch` of `case N: return K` bodies compiles fine — the boot-stage switch
  at `main.cyr:427` and the others are unaffected; only this accumulate-in-loop
  form breaks. Verified: the switch segfaults on the first call, the if-ladder
  is correct.) Rewrote it as an explicit `if`-ladder. This is the Landlock mask
  kybernet applies to **every sandboxed service**, so the miscompile would have
  crashed init on first service sandbox — not merely a bench failure. Surfaced
  by `bench_sandbox_from_ruleset`, which the 177 tests never exercised (they
  cover ruleset *construction*, not the `sandbox_from_ruleset` syscall path).

### Benchmarks

- `bash scripts/bench-history.sh`: the 6.4.62 codegen + thin binary move nearly
  every microbench **-60 % to -82 %** (e.g. `capability_set` -72 %, `Ok+is_ok`
  -79 %, `alloc(4 sizes burst)` -82 %, `sandbox(new+3 rules+count)` -71 %). One
  flagged **regression: `alloc(3)+reset+init` 202 → 554 ns/op (+174 %)** — a
  6.4.62 allocator-internals change to the `alloc_reset()`+`alloc_init()` pair.
  **Bench/test-only, zero production impact**: PID 1 initialises the arena once
  at boot and never resets it (audit rule #8). Explained, not fixed (the
  allocator is cyrius stdlib; not modified from here).

### Verification

- `cyrius deps` clean (66 deps locked, 3 commit-pinned). x86_64 + aarch64 build
  clean under DCE. `cyrius test src/test.cyr` **177/0**. `qemu/boot-test.sh` all
  markers, **951 ms**. (CI resolution needs the sigil 3.11.1 / libro 2.8.0 /
  patra 1.12.9 / agnostik 1.3.4 / argonaut 1.8.4 tags live — all confirmed.)

## [1.3.5] — 2026-06-19

**Re-sourced the edge-boot trust/storage primitives from sigil; dropped agnosys
(agnosys → agnodrm decomposition).** kybernet's edge-boot path used agnosys's TPM
+ dm-verity + LUKS primitives (`tpm_detect` / `tpm_read_pcr` /
`dmverity_supported`, …). The decomposition moved that trust+storage stack into
**sigil** (promoted to first-class in `dist/sigil.cyr` at 3.9.0).

### Changed
- **Dropped `[deps.agnosys]` / `[deps.agnosys-storage]` / `[deps.agnosys-trust]`.**
  agnosys-core was vestigial — kybernet references no error/syscall/logging symbol
  from it (the old "56 fns" comment was stale; kybernet uses its own
  `src/lib/log.cyr` + argonaut + cyrius stdlib). Storage+trust → a new
  **`[deps.sigil]` 3.9.0**. This also fixes the broken `path = "../agnosys"` (the
  repo folder was renamed to `../agnodrm`).
- **`[deps.libro]` 2.7.4 → 2.7.5** (libro's own agnosys → sigil rewire; keeps the
  transitive sigil aligned at 3.9.0).
- Verified locally: `cyrius deps` clean, `cyrius test src/test.cyr` **177/0**.
  (CI resolution needs the libro 2.7.5 + sigil 3.9.0 tags live.)

## [1.3.4] — 2026-06-15

**Toolchain leap to cyrius 6.2.11 + full dependency refresh.** The cyrius pin
jumps **6.0.56 → 6.2.11** (the 6.0.x / 6.1.x / 6.2.x arc — ~90 minors), every
sibling dep moves to its latest tag, and the stdlib reorganization that landed
in the 6.1.x line (the `json`→`bayan` carve, sigil self-containing bigint, and
the end of implicit stdlib auto-include) is adopted. Four small source changes
were required this cut — the first kybernet `src/` movement since 1.2.0 — all
forced by toolchain behavior changes, not feature work. Both arches build
clean, **177/177 tests pass**, QEMU PID-1 harness green (812 ms / 3000 ms), and
the bench gate flags a broad-but-explained microbenchmark shift (below).

### Changed — manifest

- **`[cyrius]` pin 6.0.56 → 6.2.11.** Matches the rest of the AGNOS boot pack
  (agnosys / agnostik / libro / argonaut all pin 6.2.11).
- **`[deps] stdlib` — `json` → `bayan`, `bigint` removed.** The standalone
  `json` stdlib module was retired in cyrius 6.1.25 and folded into the new
  **`bayan`** serialization bundle (base64 + csv + json). `bayan` ships
  back-compat `json_parse` / `json_get` / `json_get_int` aliases, which is what
  `src/main.cyr`'s `/proc`-cmdline config parser calls — so swapping the pin is
  enough, no caller change. **`bigint`** is gone as a standalone module (sigil
  3.7.x bundles its own); kybernet never referenced `bigint_*` directly — it was
  only pinned to satisfy sigil's old transitive need — so it's dropped. Mirrors
  libro 2.7.x / argonaut 1.8.x stdlib lists.
- **`[deps.agnosys]` / `-storage` / `-trust`: 1.3.2 → 1.4.3.** Bundle module
  names (`agnosys-core` / `-storage` / `-trust`) unchanged; the edge-boot
  surface (TPM/dm-verity/LUKS) and the F-13 IMA-truncation fix carry forward.
- **`[deps.agnostik]`: 1.3.0 → 1.3.1.** Type vocabulary byte-compatible —
  kybernet's security-config use (`security_context`, `capability_set`,
  landlock/seccomp bridges) unaffected.
- **`[deps.libro]`: 2.7.1 → 2.7.4.** Brings **sigil 3.7.14** (was 3.6.0) and
  **patra 1.11.2**; libro's own tpm_seal/unseal surface unchanged.
- **`[deps.patra]`: 1.10.3 → 1.11.2.** Aligns kybernet's explicit pin with the
  1.11.2 libro/argonaut now pull internally.
- **`[deps.argonaut]`: 1.8.2 → 1.8.3.** Same 11-module selective-import list
  (`types`/`boot`/`services`/`process_mgmt`/`resolver`/`health`/`notify`/
  `tmpfiles`/`audit`/`audit_ext`/`init`); `compat.cyr` stays retired (1.8.1).
- **`cyrius.lock`** — regenerated: **62 locked units** (was 60), reflecting the
  6.2.11 stdlib snapshot (`bayan`, `sys`, `ganita`, the split `tls_native_*`,
  the `*_agnos` platform peers) less the retired `json` / `bigint`.

### Changed — source (all toolchain-forced)

- **Explicit `include "lib/thread_local.cyr"` in `src/main.cyr`, `src/test.cyr`,
  `src/bench.cyr`** (ahead of the module chain that pulls sigil). Under cyrius
  6.2.x the manifest `stdlib` pin still resolves `thread_local.cyr` into `lib/`
  but **no longer auto-includes** it into sigil's dependency chain. sigil 3.7.x
  banks per-thread crypto scratch via `thread_local_{init,get,set}`; without the
  explicit include the binary links but the call sites resolve to nothing and it
  **SIGILLs/SIGSEGVs at runtime**. Matches argonaut 1.8.3's `src/main.cyr`
  convention. (The `thread_local` *pin* added at 1.3.2 stays; only the include
  is new.)
- **`src/bench.cyr` — new `arena_reset_clean()` helper; replaces the 24
  in-`main()` `alloc_reset(); alloc_init();` pairs.** The bench reclaims its
  arena between cold-path benchmarks. Two 6.1.x allocator changes made the bare
  reset unsafe: (a) 6.0.64 gave `str_builder` a cached default allocator
  (`_default_allocator`) whose 40-byte vtable lives at the arena base, and
  (b) 6.1.19 switched the allocator from incremental `brk` to a single mmap
  chunk that `alloc_reset()` rewinds to its base. So after a reset the next
  allocation overwrites the still-referenced vtable and the first `str_builder`
  faults (SIGSEGV — surfaced as a bench crash right after `cgroup_path`).
  `arena_reset_clean()` clears `_default_allocator` (forcing a rebuild in the
  fresh arena) and drops the cgroup path cache. **Bench-only**: PID 1 never
  resets the arena, so the live init path was never at risk. Pre-6.2 the
  reclaimed region stayed mapped, so the dangling read hit stale-but-mapped
  bytes and didn't fault — which is why this only surfaced on the jump.
- **`src/lib/cgroup.cyr` — added `_cg_cache_reset_all()`.** Zeroes all cgroup
  path-cache globals (maps + LRU pointers, all arena-resident). Called by the
  bench's `arena_reset_clean()`; documented as a test/bench aid (PID 1 never
  resets the arena). No hot-path change.
- **`qemu/boot-test.sh` — VM RAM `-m 256M` → `512M`.** The 6.1.19+ allocator
  reserves a **256 MB** mmap chunk at `alloc_init()`. In a 256 MB VM that left
  no headroom over kernel + initramfs + page tables, so the kernel's overcommit
  heuristic **rejected the mapping → `alloc_init` `exit(1)` → "Attempted to kill
  init"** before the first boot marker. The mapping is virtual/overcommitted and
  lazily faulted — real AGNOS targets (RPi4/NUC, GBs of RAM) map it trivially;
  only the undersized test VM was affected. 512 M restores a clean boot.

### Performance — bench gate

51 benchmarks recorded; **23 flagged ≥15% "regressions", 5 improvements** vs the
1.3.2-era baseline. **Explained, not a logic regression** (disposition per audit
rule #6, same shape as 1.3.2's `strlen` note — now broader):

- The flagged set is almost entirely **allocate-and-discard microbenchmarks**
  (`epoll_event_new` 15→60, `Ok+is_ok` 16→69, `Some+is_some+unwrap` 27→77,
  `owned_fd_new+raw` 13→64, `alloc(4 sizes burst)` 23→213, `sigset_new+add+has`
  23→66, the agnostik type constructors, `str_builder*`). The 6.0.56 compiler
  dead-code-eliminated these discarded allocations down to near loop-overhead;
  6.2.11 executes them. They **all converge on the real cost of one small
  allocation (~40–77 ns)** — the tell that the prior numbers were folded, not
  fast. The 6.0.64 allocator-vtable indirection (`alloc_via(default_alloc())`
  per allocation) adds the rest.
- Corroborated by the **improvements**: `alloc(3)+reset+init` 1142→202 (−82%,
  idempotent `alloc_init` from 6.1.23), `strlen(52)` 38→27 (−28%), `hashmap`
  1188→1047 (−11%), `is_mounted` 54→46 (−14%).
- **The genuine PID-1 hot paths are unchanged or better**: `classify_signal`
  3 ns, `is_handled_signal` 8 ns, `cgroup_path` 4 ns, `cgroup_file` warm-cache
  best case unchanged, `knotify_classify` 17 ns, syscall baselines ~300 ns. The
  812 ms harness boot (vs 1.3.2's 882 ms) is the real-world confirmation.

### Stats

- x86_64 DCE binary: 1.374 MB → **1.709 MB** (1,709,080 B; +334,872 B, +24%)
- aarch64 DCE binary: 1.511 MB → **1.948 MB** (1,948,208 B; +437,104 B, +29%)
- **Size note:** as at 1.3.2, the bulk is **dead, NOP-retained non-Linux code** —
  the 6.2.11 stdlib snapshot vendors more platform peers (`*_agnos`, `*_win`,
  `*_macos`, the split `tls_native_*`, `bayan`/`sys`/`ganita`) plus the larger
  sigil 3.7.x. They are unreachable on a Linux x86_64/aarch64 PID-1 build; DCE
  NOPs but keeps their bytes. Functionally inert.
- 177 / 177 tests pass (unchanged); 51 benchmarks recorded (23 explained shifts /
  5 improvements vs 1.3.2)
- both arches build clean (DCE); QEMU PID-1 harness OK (all six markers,
  812 ms / 3000 ms budget)

### Verification

- All five pinned sibling tags confirmed real git tags and each the highest in
  its repo (agnosys 1.4.3, agnostik 1.3.1, libro 2.7.4, patra 1.11.2,
  argonaut 1.8.3) — none ahead of the latest tag.
- `cyrius deps` clean (9 deps, 62 locked); fresh-`lib/` resolve.
- `CYRIUS_DCE=1 cyrius build` clean (x86_64 + aarch64).
- `cyrius test src/test.cyr` — **177 passed, 0 failed**.
- `bash scripts/bench-history.sh` — 51 recorded; flagged deltas reviewed +
  explained above.
- `bash qemu/boot-test.sh` (KVM) — **OK**, all six markers, 812 ms.

### Audit-checklist pass

Standing 1.1.5 P(-1) rules re-applied. The source touched this cut is the
`thread_local` includes (no syscalls, no buffers), `cgroup.cyr`'s cache-reset
helper (no syscalls, only global zeroing), and bench/harness scaffolding — none
touch the mount table, PID-1 exit paths, or introduce literal `syscall(N, …)` in
live boot code. `test_mount_required_flag` (mount-table canary) green.

---

## [1.3.3] — 2026-06-03

**Toolchain pin alignment to cyrius 6.0.56.** The cyrius pin moves
6.0.53 → **6.0.56** to stay on the same toolchain as the rest of the
agnos boot pack (agnos 1.41.4 / agnoshi 1.3.5 / argonaut) now that
6.0.55/6.0.56 landed the `CYRIUS_TARGET_AGNOS` stdlib peer that unblocked
boot-to-agnsh. No kybernet `src/` changes and no sibling-dep version
changes — the cut is the pin + the regenerated `lib/` snapshot + lock.
Builds clean, **177/177 tests pass**.

### Changed

- **`[cyrius]` pin 6.0.53 → 6.0.56.** The vendored `lib/` stdlib snapshot
  is regenerated against the 6.0.56 toolchain (`cyrius update`); the only
  `cyrius.lock` movement is the `lib/*.cyr` content hashes (the 6.0.54–56
  arc — Windows args, the agnos `args_agnos`/`process_agnos`/`io` peer,
  chrono/exit normalization). The git-tagged sibling deps (agnosys 1.3.2,
  libro 2.7.1, argonaut 1.8.1, sigil 3.6.0, sakshi 2.2.3, agnostik 1.3.0,
  patra 1.10.3) are unchanged from 1.3.2 — this is a pure toolchain align.

### Validated

- `src/test.cyr` — **177 passed, 0 failed** on the 6.0.56 build.

## [1.3.2] — 2026-06-03

**Toolchain leap to cyrius 6.0.53 + dependency refresh.** The cyrius pin jumps
6.0.26 → **6.0.53** (27 minors), and the three sibling deps with new tags are
pulled: agnosys 1.3.0 → **1.3.2**, libro 2.6.2 → **2.7.1**, argonaut 1.8.0 →
**1.8.1**. agnostik (1.3.0) and patra (1.10.3) are already at their latest tags
and unchanged. No kybernet `src/` changes — the cut is dependency + lock + a
single new stdlib pin + docs. Both arches build clean, 177/177 tests pass, QEMU
PID-1 harness green (882 ms / 3000 ms budget), bench gate broadly improved
(50/51 faster; the one flagged outlier is explained below).

### Changed

- **`[cyrius]` pin 6.0.26 → 6.0.53.** Made true — the wrapper is at 6.0.53 and
  the pack front (kybernet / argonaut / libro) is now 6.0.53. The 6.0.25–6.0.52
  codegen arc is a broad hot-path win (see Performance). The vendored `lib/`
  stdlib snapshot is regenerated against the 6.0.53 toolchain (`cyrius deps`
  from an empty `lib/`), which also pulls the new platform-peer modules below.
- **`[deps] stdlib` — `thread_local` added** (ordered after `thread`, before the
  external sigil bundle). **Required by sigil 3.6.0** (pulled transitively via
  libro 2.7.1): sigil's `crypto_scratch` banks per-thread arrays over cyrius
  6.0.52 thread-local storage and calls `thread_local_init/get/set`. Without the
  module included before sigil the binary **links but SIGILLs at runtime**
  (reads an uninitialised thread pointer) — it does not fail to compile. Tracked
  in libro 2.7.1's CHANGELOG; adopted here because kybernet links sigil.
- **`[deps.agnosys]` / `-storage` / `-trust`: 1.3.0 → 1.3.2.** Pure cyrius
  6.0.24 → 6.0.52 toolchain refresh, **zero agnosys source change**, API
  byte-compatible. Carries forward the 1.3.0 F-13 IMA-truncation fix that backs
  kybernet's edge-boot attestation. Bundle module names unchanged.
- **`[deps.libro]`: 2.6.2 → 2.7.1.** Cyrius 6.0.14 → 6.0.53, sigil 3.5.7 → 3.6.0
  (lock-free `sv_verify_batch`), agnosys → 1.3.2; patra unchanged (1.10.3).
  libro's own surface (tpm_seal/tpm_unseal + syscall wrappers) is unchanged. The
  sigil 3.6.0 bump is the reason for the `thread_local` pin above.
- **`[deps.argonaut]`: 1.8.0 → 1.8.1.** Cyrius 6.0.26 → 6.0.53; the only source
  change is **removing `src/compat.cyr`** (the `ct_eq` shim, now redundant with
  libro 2.7.1). `compat.cyr` is not in kybernet's selective-import list, so the
  11 imported modules (`types`/`boot`/`services`/`process_mgmt`/`resolver`/
  `health`/`notify`/`tmpfiles`/`audit`/`audit_ext`/`init`) are byte-identical to
  1.8.0. argonaut's internal patra (1.10.3) + libro (2.7.1) pins now match
  kybernet's.
- **`cyrius.lock`** — regenerated: **60 locked units** (was 55). The net +5 is
  the 6.0.53 snapshot's platform peers (`alloc_agnos`, `syscalls_x86_64_agnos`,
  `syscalls_macos`, `process_win`, `thread_win`) plus `thread_local`, less the
  retired `argonaut_compat_compat.cyr`. None of the new peers are reachable on
  Linux x86_64/aarch64.

### Unchanged (already at latest tag)

- **agnostik 1.3.0** — VERSION runs ahead but the latest *tag* is 1.3.0 (pins
  cyrius 6.0.26; builds clean under 6.0.53, drift note benign).
- **patra 1.10.3** — latest tag; pulled explicitly + transitively via libro.

### Performance

The 6.0.25–6.0.52 codegen window is a broad hot-path improvement — **50 of 51
benchmarks faster**, mirroring agnosys 1.3.2's report. Representative: `getuid`
316 → 278 ns (−12%), `seccomp_from_profile` 283 → 243 ns (−14%), `vec(push*3…)`
159 → 140 ns (−11%), `security_context(new+4 get)` 221 → 193 ns (−12%),
`capability_set(new+3push)` 600 → 530 ns (−11%), `klog2_sim` 1482 → 1331 ns
(−10%).

- **One flagged regression — `strlen(52 chars)` 29 → 38 ns/op (+31%), explained,
  not fixed.** `lib/string.cyr` is byte-identical stale-vs-6.0.53, so the strlen
  *source* did not change. The benchmark calls `strlen()` on a string **literal
  with the result discarded** in a hot loop; the 6.0.26 compiler elided/folded
  that dead call (artificially fast 29 ns), 6.0.53 actually executes the 52-byte
  scan (~38–42 ns over three raw reruns — stable, not noise). The ~40 ns is the
  honest cost of the scan; every *real* string consumer improved (`str_builder`
  −6%, `klog_sim` −9%, `klog2_sim` −10%). Disposition per audit rule #6:
  explained, no stdlib/toolchain change.

### Stats

- x86_64 DCE binary: 1.154 MB → **1.374 MB** (1,374,208 B; **+219,984 B, +19%**)
- aarch64 DCE binary: 1.266 MB → **1.511 MB** (1,511,104 B; **+245,008 B, +19%**)
- **Size note:** the increase is entirely **dead, NOP-retained non-Linux code.**
  The 6.0.53 stdlib snapshot vendors 5 new platform-peer modules (~34 KB source:
  Windows process/thread, macOS + AGNOS-target syscalls, AGNOS allocator). They
  are unreachable on a Linux x86_64/aarch64 PID-1 build; DCE NOPs them but
  *keeps their bytes* (NOP ≠ strip), so the binary carries them as dead weight.
  Functionally inert — mirrors agnosys 1.3.2's "25 → 29 files, none affect the
  Linux build" snapshot expansion. Flagged for awareness; trimming non-target
  peers is an upstream-toolchain matter, out of scope for this refresh.
- 177 / 177 tests pass (unchanged); 51 benchmarks recorded, 50 improved /
  1 explained regression vs 1.3.1
- both arches build clean (DCE); QEMU PID-1 harness OK (all 6 markers,
  882 ms / 3000 ms budget — faster than 1.3.1's 956 ms)

---

## [1.3.1] — 2026-06-01

**Dependency refresh — agnostik 1.3.0 + argonaut 1.8.0.** The two sibling
deps held back at 1.3.0 (pending their own cuts) are now pulled. Both are
toolchain-refresh + refactor-closeout minors on the dep side (each advanced
its own cyrius pin to **6.0.26**, matching kybernet) with byte-compatible
public API / type vocabulary — no kybernet source changes. The cut is
dependency + lock + doc only. Both arches clean, 177/177 tests pass, bench
gate green (no regression vs 1.3.0).

### Changed

- **`[deps.agnostik]`**: 1.2.3 → **1.3.0**. Cyrius pin 6.0.14 → 6.0.26 plus a
  refactor/optimization closeout (OTLP + audit hot paths, hex-decode
  consolidation, a buffer-safety hardening); `dist/agnostik.cyr` re-bundled.
  Type vocabulary byte-for-byte compatible — kybernet's security-config use
  (`security_context`, `capability_set`, landlock/seccomp bridges) is unaffected.
- **`[deps.argonaut]`**: 1.7.1 → **1.8.0**. Cyrius pin 6.0.14 → 6.0.26 +
  closeout refactor: `src/health.cyr` consolidated its six open-coded
  `HealthCheckResult` allocations onto a new `health_result_new` helper, and a
  leftover `/child.marker` debug write was removed from `fork_exec_service`
  (it touched the root fs on **every** PID-1 service spawn). Same module set as
  1.7.1, so kybernet's selective-import list is unchanged; argonaut's internal
  patra (1.10.3) and libro (2.6.2) pins already match kybernet's.
- **`cyrius.lock`**: regenerated — 55 locked units (count unchanged; content
  hashes refreshed for agnostik/argonaut).

### Notes

- **`[cyrius]` pin held at 6.0.26.** The local wrapper has since advanced to
  6.0.27, but the AGNOS pack front (kybernet / argonaut / agnostik) is at
  6.0.26 and no sibling pins 6.0.27 yet, so the pin stays at 6.0.26 (6.0.27
  builds it cleanly — the drift warning is benign). A 6.0.27 adoption waits on
  the pack.

### Stats

- x86_64 DCE binary: 1.157 MB → **1.154 MB** (1,154,224 B; −3,088 B — argonaut's
  DRY closeout + agnostik trims slightly outweigh the refreshed content)
- aarch64 DCE binary: 1.270 MB → **1.266 MB** (1,266,096 B; −3,872 B)
- 177 / 177 tests pass (unchanged); 51 benchmarks recorded, no regressions vs 1.3.0
- both arches build clean; QEMU PID-1 harness OK (all markers, 956 ms / 3000 ms budget)

---

## [1.3.0] — 2026-06-01

**A real minor — toolchain 6.0.26, agnosys 1.3.0 + patra 1.10.3, and a
refactor/optimization pass.** The cyrius pin is made true (6.0.14 → 6.0.26,
already the active wrapper), the two sibling deps with new tags are pulled,
four internal refactors land (cross-module dedup + a hot-path cleanup,
mirroring agnosys 1.3.0's own pass), and **benchmarks become a mandatory,
regression-checked release gate**. Both arches clean, 177/177 tests pass.

### Security (carried)

- **agnosys F-13 (IMA log truncation)** reaches kybernet via `agnosys-trust`.
  Upstream the IMA measurement log was truncated at 64 KB, silently hiding
  measurements from attestation; 1.3.0 grows it to EOF with a 32 MB ceiling.
  kybernet's edge-boot pre-flight (`src/lib/edge_boot.cyr`) consumes the trust
  bundle, so its PCR/IMA attestation now sees the full log.

### Changed

- **`[cyrius]` toolchain pin**: 6.0.14 → **6.0.26**. The wrapper already ran
  6.0.26 (the manifest pin was in drift); this makes the pin true and silences
  the drift warning. The 6.0.15–6.0.26 window required no kybernet source change.
- **`[deps.agnosys]` / `-storage` / `-trust`**: 1.2.8 → **1.3.0**. Upstream is a
  correctness/security + refactor minor (its own cyrius pin 6.0.14 → 6.0.24);
  API-compatible for kybernet — additive only (+5 `agnosys_*` util helpers now
  in `agnosys-core`, public names retained as thin wrappers). All three profile
  bundles regenerated.
- **`[deps.patra]`**: 1.9.3 → **1.10.3**. Additive (`patra_bind_int` /
  `patra_bind_text`, TEXT/VARLEN columns, rowid/AUTOINCREMENT) plus a SQL
  string-escaping fix. Aligns kybernet's explicit pin with the 1.10.3 that
  argonaut 1.7.1 already used internally (see the 1.2.3 note) — build, tests,
  and benches are clean against patra-1.10.3 + libro-2.6.2.
- libro 2.6.2 / agnostik 1.2.3 / argonaut 1.7.1 **held** — those bumps land in 1.3.1.
- **`cyrius.lock`**: regenerated — 55 locked units (count unchanged; content
  hashes refreshed for agnosys/patra).

### Refactor / optimization

Mirrors agnosys 1.3.0's dedup pass; all behavior-preserving, 177/177 tests
green on both arches.

- **`src/lib/privdrop.cyr`** (188 → 175) — removed dead `priv_error_print`
  (defined, never called), which also held the last bare-integer
  `syscall(1, 2, ...)` in live code (audit-checklist rule #1; SYS_WRITE is 1 on
  x86_64 but 64 on aarch64).
- **`src/lib/sandbox.cyr`** (306 → 289) — the three `sandbox_allow_*` presets
  collapsed onto a private `_sandbox_push` helper; the Landlock plumbing shared
  by `sandbox_apply` and `sandbox_from_ruleset` (the 13-flag handled mask,
  ruleset creation, and the per-rule `O_PATH`-open/add/close) extracted into
  `_landlock_handled_mask` / `_landlock_create_ruleset` / `_landlock_add_path`.
  Each entry point keeps its own access derivation and loop; only the syscall
  sequence is now shared. (Note: Landlock nrs 444/445/446 are arch-identical,
  so no `#ifdef` gating is needed.)
- **`src/lib/reaper.cyr`** — `reap_and_log` builds each line in one stack buffer
  and emits a single `sys_write` per pid (5 → 1), matching log.cyr's `_logbuf`
  style.

### Process

- **Benchmarks are now a mandatory release gate.** `scripts/bench-history.sh`
  was a boot-time placeholder; it now runs `cyrius bench src/bench.cyr`, records
  per-benchmark ns/op to `benches/history.csv`, and exits non-zero on a ≥15%
  regression vs the previous run (mirrors agnosys 1.3.0). Codified in CLAUDE.md
  (audit checklist #6 + Development Process 5b). The prior binary-size CSV was
  archived to `benches/history-binsize-legacy.csv` (different schema, one stale
  cc2-era row).

### Stats

- x86_64 DCE binary: 1.150 MB → **1.157 MB** (1,157,312 B; +7,512 B from the
  agnosys-1.3.0 util additions + patra-1.10.3 content)
- aarch64 DCE binary: 1.262 MB → **1.270 MB** (1,269,968 B; +7,560 B)
- 177 / 177 tests pass (unchanged); 51 benchmarks recorded, no regressions
- both arches build clean; warning catalogue unchanged (pre-existing dep-bundle
  duplicate-fn + `agnosys-core` match-arm notes)

---

## [1.2.3] — 2026-05-28

**Dependency refresh — agnosys 1.2.8, agnostik 1.2.3, argonaut 1.7.1.**
Consumer bump that picks up the sibling pack's own 6.0.14 adoptions (all
three are toolchain-refresh patches on the dep side — no public API, wire
format, or type-vocabulary changes). No kybernet source changes; the cut
is dependency + lock + doc only.

### Changed

- **`[deps.agnosys]` / `-storage` / `-trust`**: 1.2.5 → **1.2.8**. Upstream
  is a cyrius 6.0.1 → 6.0.14 pin bump + workaround audit (hand-rolled JSON
  serializers and the CI fmt diff-gate remain required under 6.0.14 — none
  repairable yet). The 6.0.14 stdlib snapshot adds `syscalls_linux_common.cyr`
  (shared Linux syscall numbers), now pulled transitively.
- **`[deps.agnostik]`**: 1.2.1 → **1.2.3**. Toolchain-refresh patch (5.10.44
  → 6.0.14); type vocabulary and wire formats byte-identical. Note: agnostik
  1.2.3 moved stdlib population from `cyrius deps` to the new `cyrius lib
  sync` command under 6.0.x — verified kybernet is **unaffected** (a clean
  `./lib/` resolve via `cyrius deps` alone still lands the stdlib here, so no
  `cyrius lib sync` CI step is needed).
- **`[deps.argonaut]`**: 1.7.0 → **1.7.1**. Toolchain pin to 6.0.14 +
  aarch64 cross-build restoration on argonaut's side. Argonaut 1.7.1 bumps
  its own patra to 1.10.3 internally; **kybernet holds its explicit patra
  pin at 1.9.3** (the manifest's source-of-truth pin governs) — build, tests,
  and harness are clean against the 1.9.3 + argonaut-1.7.1 combination.
- **`cyrius.lock`**: regenerated — 54 → **55** locked units (the new
  `syscalls_linux_common.cyr` stdlib file).

### Stats

- x86_64 DCE binary: 1.146 MB → **1.150 MB** (1,149,800 B; +2,880 B from
  refreshed dep content)
- aarch64 DCE binary: 1.258 MB → **1.262 MB** (1,262,408 B; +4,296 B)
- 177 / 177 tests pass (unchanged from 1.2.2)
- fmt / vet clean; warning catalogue identical (pre-existing dep-bundle
  duplicates documented since 1.1.0)

### Verification

- All three requested tags confirmed to exist as released git tags
  (`git tag --list`) and to match their repos' VERSION files before pinning
  — none ahead of the latest tag.
- `cyrius deps` clean resolution (10 deps, 55 locked); fresh-`./lib/` resolve
  verified (no `cyrius lib sync` dependency).
- `CYRIUS_DCE=1 cyrius build src/main.cyr build/kybernet` clean; 1.150 MB.
- `cyrius test src/test.cyr` — 177 passed, 0 failed.
- `CYRIUS_DCE=1 cyrius build --aarch64 …` — clean; 1.262 MB.
- QEMU PID-1 harness (`bash qemu/boot-test.sh`, KVM available): **OK** — all
  six boot markers, boot wall time 746 ms within the 3000 ms budget.

### Audit-checklist pass

Standing 1.1.5 P(-1) rules re-applied — no kybernet source changed, so all
five (no literal syscall(N, ...); var X[N] sizing; Str vs cstr; PID-1 exit
paths; mount-table size↔stride) hold by inheritance from 1.2.2.

---

## [1.2.2] — 2026-05-28

**Cyrius toolchain bump to 6.0.14 — both arches clean, aarch64
cross-build restored.** First kybernet cut to leapfrog the sibling AGNOS
pack on the toolchain pin: argonaut + patra still at 5.10.44, agnosys +
libro at 5.11.4, kybernet now at 6.0.14. The "matches argonaut's pin"
rationale carried since 1.1.0 no longer holds — kybernet leads on this
one. The aarch64 `cycc_aarch64` codegen hang that blocked the original
6.0.1 attempt (see below) is resolved upstream; 1.2.2 ships dual-arch.

### Changed

- **`[cyrius]` toolchain pin**: 5.10.44 → **6.0.14**. The cc5→cycc rename
  ceremony in the 6.0.x arc landed alongside new peer binaries (`cybs`,
  `cyaudit`, `ts_test_runner`); cc5 / cc5_aarch64 are retained as
  symlinks to `cycc` / `cycc_aarch64`. No kybernet source changes — the
  bump is toolchain-only.

### Stats

- x86_64 DCE binary: 1.148 MB → **1.146 MB** (−2 KB; codegen wash)
- aarch64 DCE binary: **1.258 MB** (restored; cross-build was broken
  under 6.0.1)
- 177 / 177 tests pass (unchanged from 1.2.1)
- fmt / vet clean
- Compile-time warning catalogue identical to 1.2.1 (all pre-existing
  dep-bundle duplicates documented since 1.1.0)
- New compile-time note from cyrius 6.0.x: `cwd ./lib/ shadows
  version-pinned /home/macro/.cyrius/versions/6.0.14/lib/` — informational
  only; the 6.0.x wrapper ships a bundled stdlib snapshot and notes when
  a project's `lib/` (populated by `cyrius deps`) takes precedence. Set
  `CYRIUS_NO_WARN_SHADOW_LIB=1` to silence. Kybernet's per-dep tag pins
  in `cyrius.cyml` are the source of truth; the note is expected.

### Fixed

- **aarch64 cross-build no longer hangs.** Under `cycc_aarch64` 6.0.1 the
  cross-build pinned at 99.9% CPU after parse/typecheck and never emitted
  output (killed at the 4-minute mark on four consecutive attempts);
  filed upstream as the
  `2026-05-20-kybernet-cycc_aarch64-6.0.1-codegen-hang` issue, adjacent
  to the 2026-05-19 `cycc 6.0.0 emits ud2 at every fncallN site`
  regression — both surfaced in the cc5→cycc rename cycle. As of 6.0.14
  the codegen hang is gone: `cyrius build --aarch64` completes in ~1.2 s
  and emits a 1.258 MB binary. This unblocks the aarch64 release artifact
  that 1.2.2 originally deferred.

### Verification

- `cyrius deps` clean resolution (10 deps).
- `CYRIUS_DCE=1 cyrius build src/main.cyr build/kybernet` clean; binary
  1.146 MB.
- `cyrius test src/test.cyr` — 177 passed, 0 failed.
- `CYRIUS_DCE=1 cyrius build --aarch64 src/main.cyr build/kybernet-aarch64`
  — clean; binary 1.258 MB; ~1.2 s.
- QEMU PID-1 harness (`bash qemu/boot-test.sh`, KVM available this cut):
  **OK** — all six boot markers present, boot wall time 807 ms within the
  3000 ms budget.

### Audit-checklist pass

Standing 1.1.5 P(-1) rules re-applied — no kybernet source changed, so
all five (no literal syscall(N, ...); var X[N] sizing; Str vs cstr;
PID-1 exit paths; mount-table size↔stride) hold by inheritance from
1.2.1. The x86_64 DCE delta (−2 KB) is consistent with a no-source-change
cut.

---

## [1.2.1] — 2026-05-11

**Pin argonaut 1.7.0 — boot-to-shell MVP path lit.** Consumer bump
that picks up argonaut's new `BOOT_MINIMAL` agnoshi registration.
Kybernet in BOOT_MINIMAL mode now launches agnoshi as a console
shell with no `aethersafha` dependency, enabling the AGNOS
closed-beta MVP (kernel + kybernet + shell prompt on real iron
without the desktop compositor stack).

### Changed

- **`[deps.argonaut]` tag**: 1.6.2 → 1.7.0. Picks up argonaut's
  `default_services(BOOT_MINIMAL)` agnoshi addition + the
  `STAGE_SHELL` step in `build_boot_sequence(BOOT_MINIMAL)`.
- Rebuilt against Cyrius 5.10.44 + argonaut 1.7.0. Binary size:
  ~1.15 MB (was ~1.1 MB at 1.2.0; +~50 KB from agnoshi service
  registration + STAGE_SHELL boot step in the argonaut bundle).

### Tests

- **177 passed, 0 failed** — full kybernet test suite clean against
  argonaut 1.7.0. No kybernet-side changes; this is purely a
  consumer pin bump.

### Motivation

The AGNOS closed-beta MVP is **boot-to-shell on real hardware**.
Previously kybernet's BOOT_MINIMAL mode registered only daimon —
no shell — and BOOT_DESKTOP required `aethersafha` (Wayland
compositor, not yet Cyrius-ported). argonaut 1.7.0 unblocks the
minimal-mode-with-shell path; this kybernet release picks it up.

### Verification

- `cyrius deps` clean resolution.
- `CYRIUS_DCE=1 cyrius build src/main.cyr build/kybernet` clean.
- Test suite 177/177.
- Static linkage preserved (no glibc dependency).

---

## [1.2.0] — 2026-05-11

**Edge boot — first 1.2.x minor.** Lifts the verified-and-sealed boot machinery into kybernet via agnosys 1.2.5's `agnosys-storage` and `agnosys-trust` profile bundles, alongside the existing `agnosys-core`. First kybernet release to pull more than one agnosys profile; first to declare a `[deps.agnosys-*]` block per profile. The 1.1.1 CHANGELOG flagged this as the moment fn_table headroom would press back into the warn band — measured this cut: still under, no warning emitted.

This cut is **scaffolding + capability detection + measurement**, not full verification. Real-device dm-verity / LUKS verify needs deployment-specific paths (data device, hash device, root hash, LUKS device) that argonaut's `EdgeBootConfig` doesn't carry yet. Those land in **1.2.1** alongside the argonaut-side struct extension. **1.2.2+** wires the real hardware boot validation (RPi4, NUC).

### Added
- **`[deps.agnosys-storage]` + `[deps.agnosys-trust]`** in `cyrius.cyml`. Both pin agnosys 1.2.5 (matches the existing `[deps.agnosys]` core entry). cyrius's dep resolver de-dupes the underlying git clone (one checkout, three profile-bundle reads). New `lib/agnosys-storage.cyr` + `lib/agnosys-trust.cyr` files in the resolved tree.
- **`src/lib/edge_boot.cyr`** — new module. Provides:
  - `edge_boot_run(config)` — orchestration entry point. Gates on `boot_mode == BOOT_EDGE && verify_on_boot != 0`. Returns 1 to continue boot, 0 to abort to emergency.
  - **Capability detection** via `tpm_detect()` (checks `/dev/tpmrm0` / `/dev/tpm0`) and `dmverity_supported()` (checks `/sys/module/dm_verity` + veritysetup binary). Logs both.
  - **PCR read** per `EdgeBootConfig.pcr_bindings` spec ("7+14" → indices 7, 14; tolerates any non-digit separator). Reads SHA-256 PCRs via agnosys-trust's `tpm_read_pcr`. Measurement-only — baseline comparison via `tpm_verify_measured_boot` lands in 1.2.1.
  - **Hard-prerequisite gating**: when `tpm_attestation == 1` and TPM is unavailable, returns 0 (FATAL → emergency shell). Same for `readonly_rootfs == 1` and dm-verity unavailable.
  - **`max_boot_ms` wall-clock budget** measured via `monotonic_ms()` deltas, warn-only.
  - **LUKS unlock + dm-verity verify stubs** that log "config land in 1.2.1; skipped" — placeholder for real-device wiring.
  - **Status accessors**: `edge_boot_tpm_present()`, `edge_boot_dmverity_supp()`, `edge_boot_pcr_count()`, `edge_boot_elapsed_ms()` for the boot-phase summary.
- **Phase 6c** in `kybernet_run` — wired between `execute_tmpfiles()` and `run_boot_stages()`. Skips when not in EDGE mode. Drops to emergency shell on hard-prerequisite failure (same path as boot-stage failures).
- **`src/lib/log.cyr`** — factored `klog` / `klog2` / `kmsg` / `slog` / `slog_init` / `_logbuf` / `_log_write` out of `src/main.cyr`. The forcing function was edge_boot.cyr's `klog` calls: src/lib/* modules can't take a circular dependency on main.cyr, and test/bench compiles emitted `error: undefined function 'klog' (will crash at runtime)` when edge_boot was included without main. Pure refactor — no behavior change at the boot path. `g_log_fd` stays in main's globals (shutdown still closes it directly).

### Tests
- **`test_edge_boot_pcr_parser`** (6 assertions) — exercises `_eb_parse_pcr_indices` against `"7+14"`, `"0,7,14,23"` (comma), `"  3  "` (space-padded), `""` (empty), and `"23"` (multi-digit boundary; must not split as 2+3).
- **`test_edge_boot_gating`** (6 assertions) — covers the three deterministic skip paths (`config=0`, non-EDGE boot_mode, `verify_on_boot=0`) plus the accessor initial-state invariants. The host-environment-dependent run path (`EDGE + verify_on_boot=1 + tpm_attestation=1`) is intentionally NOT asserted at the unit-test level — its outcome depends on `/dev/tpm0` + `/usr/bin/tpm2_pcrread` + veritysetup presence. End-to-end coverage is the qemu boot harness's job once a future variant carries `kybernet.harness=edge` on the cmdline (1.2.1 task).
- Total: **160 → 177 tests** pass (+17 — 6 parser + 6 gating + 5 from the 1.1.5 audit that I miscounted in the prior release notes).

### Stats
- x86_64 DCE binary: 1.028 MB → **1.148 MB** (+120 KB — `agnosys-storage` + `agnosys-trust` profile surfaces plus the new edge_boot module and the log-factor-out)
- aarch64 cross-build: clean
- fn_table: well under the 90% warn threshold — the 1.1.1 prediction that two new agnosys profiles would tip past was conservative. Upstream cap-raise (`cyrius/docs/development/issues/2026-05-11-kybernet-fn-table-identifier-buffer-caps.md`) tracking on the 5.11.x arc still relevant for the next round of growth.
- Harness end-to-end: 751 ms wall time (within 3000 ms budget); all six markers
- fmt / vet clean

### Deferred to 1.2.1
- argonaut-side: extend `EdgeBootConfig` with `data_device`, `hash_device`, `root_hash`, `luks_device`, `expected_pcrs` (vec of PCR baseline values). Out of kybernet's tree.
- kybernet-side once 1.2.1 lands the config extension:
  - `dmverity_verify(data_device, hash_device, root_hash)` against real devices
  - `luks_open(config, key_ptr, key_len)` + `luks_mount(device, mount_point, fs)` against a configured LUKS volume; key sourced from TPM unseal or initramfs passphrase
  - `tpm_verify_measured_boot(expected)` against the baseline vec from the extended config
  - Edge-mode qemu harness variant (`kybernet.harness=edge`) — boots with synthetic LUKS volume + dm-verity device produced by `qemu/build-initramfs.sh`

### Deferred to 1.2.2
- Real hardware boot validation: RPi4 + NUC. Needs hardware-in-the-loop testing infra that isn't on the CI runner. Will be a dedicated cut with a hardware-validation report attached to the audit-doc folder.

### Notes
- The 1.1.5 audit's "no literal `syscall(N, ...)`" standing rule paid off here. edge_boot.cyr was written from scratch in 1.2.0 and went through the audit checklist before commit — no raw syscalls; all dep calls go through agnosys-trust / agnosys-storage wrappers which are arch-portable.
- The pre-1.2.0 main.cyr → src/lib/ refactor (log.cyr extraction) inverts a class of bug: previously, adding a `klog` call to a src/lib/ module produced a runtime crash under test (warning-only at compile). 1.2.0 onward, every src/lib/ module that needs logging includes `lib/log.cyr` transitively via the inclusion at the top of main / test / bench. The compile-time error path is preserved (cc5 still emits `undefined function 'klog'` if log.cyr is missing); the runtime-crash path is closed.

---

## [1.1.5] — 2026-05-11

**P(-1) audit pass.** Per-roadmap pre-1.2.0 review of `src/main.cyr` + every `src/lib/*.cyr`. Full report at [`docs/audit/2026-05-11-audit.md`](docs/audit/2026-05-11-audit.md). Summary: **7 CRITICAL / 3 HIGH / 1 MEDIUM / 2 LOW** — 12 closed in this cut, 1 LOW deferred with documented mitigation.

The headline finding was a class — **raw `syscall(N, ...)` calls with x86_64-specific N**. These cross-build fine on aarch64 (cc5_aarch64 doesn't validate syscall numbers per arch) but route to completely different syscalls at runtime. The harness test runs only on x86_64 KVM (sakshi invariant-TSC requirement, transitive via libro/patra), so aarch64 production deployments would have been the first to surface the breakage. 7 sites across `src/main.cyr` + `src/lib/privdrop.cyr` + `src/lib/notify.cyr` were affected.

The remaining findings are pattern-recurrences of 0.95.0 audit lessons: undersized stack/BSS buffers (`status_buf[1]`, `_mount_skipped[16]`) and a missed PID-1 exit path (`default: return 0` in the event loop on unknown epoll tokens — kernel panics when reached). The MEDIUM finding is the Str↔cstr type confusion class that 1.1.4 caught point-only — this pass closes the rest of the surface.

### Security
- **CRITICAL × 7 — raw syscall numbers vs aarch64**:
  - `src/main.cyr:224` `syscall(88, target, path)` (TMP_SYMLINK) → `sys_symlink(target, path)`. SYS_SYMLINK is 88 on x86_64, not on aarch64 (uses SYMLINKAT=36).
  - `src/main.cyr:267, 270` `syscall(59, ...)` (emergency shell `execve`) → `sys_execve(...)`. SYS_EXECVE is 59 on x86_64, 221 on aarch64.
  - `src/main.cyr:271` `syscall(60, 1)` (emergency shell child `exit`) + `src/main.cyr:762` `syscall(60, r)` (kybernet final exit) → `sys_exit(...)`. SYS_EXIT is 60 on x86_64, 93 on aarch64. The final-exit case meant **kybernet on aarch64 would never actually exit** — `syscall(60, r)` would invoke an unallocated syscall, return EINVAL, and the program would fall off the end of the runtime epilogue.
  - `src/lib/privdrop.cyr:58` local enum `SYS_PRCTL = 157` shadowed the stdlib's per-arch definition (157 on x86_64, **167 on aarch64**). On aarch64 every `drop_cap` / `set_no_new_privs` call hit `setpriority`+1 instead of `prctl` → silent capability-drop failure. Local enum entry removed; stdlib's per-arch value now wins.
  - `src/lib/notify.cyr:10-12` local enum `SYS_SOCKET=41, SYS_BIND=49, SYS_RECVFROM=45` (x86_64) — sd_notify socket creation/bind/recv on aarch64 routed to `pipe2` / `setsockopt` / `getsockopt`. Wrapped in `#ifdef CYRIUS_ARCH_*` per-arch enum (aarch64: 198/200/207). Upstream issue filed for stdlib wrappers (`cyrius/docs/development/issues/2026-05-11-kybernet-socket-syscall-wrappers.md`); local fix folds out when stdlib catches up.
- **HIGH-1 — `status_buf[1]` stack overflow** in `reap_zombies` (`src/lib/reaper.cyr:14`). `sys_waitpid` writes a 4-byte Linux `int wstatus` into a 1-byte stack array — 3-byte stack overflow that worked in practice only because cyrius's 8-byte stack alignment puts the spill in padding. Same class as 0.95.0's `signalfd_siginfo buf[16]→[128]` fix. Fixed: `var status_buf[8]`.
- **HIGH-2 — `_mount_skipped[16]` BSS overflow** in `mount.cyr:72`. 16-byte global array (capacity 2 i64 ptrs); loop bound-checked at `< 16` and stored up to 16 ptrs at offsets `0..120` for a 128-byte total span — 112-byte BSS overflow. Same class as 0.95.0's `_mount_table[8]→[240]` fix. Fixed: `var _mount_skipped[128]` (16 slots × 8 bytes).
- **HIGH-3 — PID-1 exit path regression** in event loop default case (`main.cyr:741`). On any unexpected epoll event token, `default: return 0` returned from `kybernet_run` → `main` → `sys_exit(0)` while PID 1 — kernel panic ("Attempted to kill init!"). Same class as 0.95.0's "PID 1 exit paths now call do_shutdown() instead of returning" — the case was missed at the time. Fixed: log a warning via `klog` and continue the loop.

### Fixed
- **MEDIUM-1 — `Str` vs `cstr` type confusion** across the logging surface. 12+ `klog2 / slog / cgroup_*` call sites passed argonaut-returned `Str` (boxed) values where `cstr` was expected — the receiver read the Str header bytes as ASCII chars (garbage output) or as path-construction input (cgroup paths derived from header layout). Latent because the default config has no services so none of the sites fire. **1.1.4 fixed one site** (`run_boot_stages` `klog2("boot: ", desc)`) point-only; this pass closes `handle_sigchld` (4 sites), `start_services` (3 sites including `create_service_cgroup(name)` / `move_to_cgroup(name, pid)`), `handle_health_tick`, and `handle_watchdog_tick`. Each loop iteration calls `str_data()` once at the top and reuses the cstr ptr for all downstream operations — preserves the 1.1.3 cgroup cache LRU hit (which keys on cstr pointer identity).

### Documented (not source-patched)
- **LOW-1 — `_logbuf` no `plen` bounds check** in `_log_write` / `klog2`. If a caller passes a prefix longer than 254 bytes, `copylen = 254 - plen` underflows and `memcpy` blows out the 256-byte `_logbuf`. Every current caller passes a short literal (longest is 35 chars) so the bug isn't reachable. Inline comment block documents the `plen ≤ 254` precondition + the current-caller audit table; promote to MEDIUM the moment a non-literal prefix shows up. Defensive bounds-check deferred — would have diluted the audit-doc signal.
- **LOW-2 — `_mount_table[288]` at exact capacity**. 6 entries × 48 bytes per entry = 288 bytes exactly. Adding a 7th mount entry without growing the array overflows. Inline comment documents the size↔count invariant + next-bump target (`[480]` for 10 entries). Same class as the 0.95.0 `[8]→[240]` fix. The `test_mount_required_flag` regression in `src/test.cyr` is the canary — it asserts the per-entry classification at offset +40, so a stride change without re-doing the test offsets fails immediately.

### Standing rules added (per the audit-doc trailer)
- No literal `syscall(N, ...)`. Use a stdlib wrapper or `#ifdef CYRIUS_ARCH_*`-gated enum.
- `var X[N]` is N **bytes**, not N slots. Sites that hold N i64 ptrs need `[N * 8]`. Write the math inline at the declaration.
- `Str` vs `cstr` — argonaut surface is mostly `Str`; kybernet logging + cgroup path helpers are cstr-only. `vec_get`-derived names need `str_data()` before being passed downstream.
- PID-1 exit paths must call `do_shutdown()` or log-and-continue. Never `return 0` from `kybernet_run` directly.
- Mount table size and stride comments must be updated together; `test_mount_required_flag` is the canary.

### Stats
- x86_64 DCE binary: 1.027 MB → **1.028 MB** (+1 KB for the cstr-wrapping plumbing)
- aarch64 cross-build: clean — and now actually correct (the cross-build was compiling but linking to wrong syscall numbers pre-1.1.5)
- Local harness end-to-end: 768 ms wall time (vs. 3000 ms budget); all 6 markers
- 160 / 160 tests; fmt / vet / bench clean
- Files audited: 11 (`src/main.cyr` + 10 × `src/lib/*.cyr`); LOC reviewed: ~1700

### Notes
- One upstream filing landed alongside this audit: `cyrius/docs/development/issues/2026-05-11-kybernet-socket-syscall-wrappers.md`. Pairs with the 2026-05-10 kavach `prctl/seccomp/setresuid/...` post-fork-syscall request — schedule both in the same stdlib-wrapper batch if cyrius scheduling allows.
- Roadmap consequence: 1.1.5 inserted between 1.1.4 (QEMU harness) and 1.2.0 (edge boot). The audit fixes in privdrop / notify make 1.2.0 work safer to start (those modules will gain new call sites for `agnosys-trust` / `agnosys-storage` integration).

---

## [1.1.4] — 2026-05-11

**QEMU PID-1 boot harness.** Closes a 1.0.1-era roadmap item that had been blocked on argonaut shipping a PID-1 harness pattern — argonaut 1.6.x landed it, and kybernet now lifts the pattern to validate that the actual kybernet binary boots clean as real PID 1 under KVM, with marker assertions and a boot-time budget rather than the previous "grep stdout and hope" shape.

### Added
- **`fn kybernet_harness_requested()`** in `src/main.cyr` — reads `/proc/cmdline`, looks for `kybernet.harness=1` with substring + start-/end-boundary checks (so `nokybernet.harness=1` or `kybernet.harness=11` don't trigger). Pattern lifted directly from argonaut 1.6.x's `pid1_harness_requested()`. Includes the same boundary-character set: SOF / SPACE / TAB on the left, EOF / SPACE / TAB / LF on the right.
- **Harness exit path** wired into `kybernet_run()` between phase 8 (services started) and phase 9 (event loop). When the flag is set, kybernet emits a `harness done — shutting down clean` marker and calls `do_shutdown(SHUTDOWN_POWEROFF)`, skipping the event-loop wait. The clean-shutdown sequence (stop services → sync → reboot) still runs.
- **`qemu/build-initramfs.sh`** — rewritten. Replaced the stale `scripts/build.sh` reference (removed in 1.1.0) with a direct `CYRIUS_DCE=1 cyrius build` invocation. Adds the dynamic-loader + libc bundling that argonaut 1.6.2 introduced when busybox is dynamically linked (Arch's `/usr/lib/initcpio/busybox` needs `ld-linux` + libc; without bundling, the auxiliary boot-shutdown/boot-crash tests fail with "exec format error").
- **`qemu/boot-test.sh`** — rewritten. Mounts kybernet as `/sbin/init`, boots qemu with `kybernet.harness=1`, asserts six specific `klog`-emitted markers (`kybernet: starting`, `... filesystems mounted`, `... argonaut initialized`, `... services started`, `... harness done`, `... shutdown`), measures wall-clock boot time, and gates on a configurable `BUDGET_MS` (default 3000 ms — local KVM hits ~800 ms with headroom for slower hardware). KVM detection mirrors argonaut's: warns and falls back to TCG if `/dev/kvm` isn't readable, but documents that sakshi's `clock_init` will panic under TCG (transitive pull-in via libro/patra).
- **CI job `qemu-harness`** in `.github/workflows/ci.yml`. `continue-on-error: true` — GitHub-hosted runners rarely expose `/dev/kvm`, and sakshi panics under TCG; the job runs the harness if all prereqs (`/dev/kvm`, qemu, a kernel image) are present and surfaces a `::warning::` if any are missing. Uses `BUDGET_MS: 5000` on CI (vs. the 3000 ms local default) to absorb the slower runner wall time. Needs `[build]`, so it doesn't fire if x86_64 build fails.

### Fixed
- **`klog2("boot: ", desc)` + `kmsg(desc)`** in `run_boot_stages` were passing a `Str` (boxed) where a `cstr` was expected — they ended up printing the Str header bytes as if they were chars, surfacing as garbage on the boot console (`kybernet: boot: ӆO`). Now passes `str_data(desc)` to extract the underlying cstr ptr. Pre-existing latent bug; surfaced because the harness assertions made the boot stage output a load-bearing signal.
- **`qemu/boot-crash-test.sh` + `qemu/boot-shutdown-test.sh`** referenced `scripts/build.sh` (removed in 1.1.0). Patched to call `cyrius build src/main.cyr build/kybernet` directly. The scripts are auxiliary shell-init-wrapped tests (not real PID-1 tests like `boot-test.sh`), but they're useful for testing service crash recovery and SIGTERM handling so they stay in tree.

### Removed
- **`qemu/initramfs/` and `qemu/initramfs.cpio.gz` untracked** — `.gitignore` adds `/qemu/initramfs/` and `/qemu/initramfs.cpio.gz` so the staging tree and the bundled cpio (build artifacts of `qemu/build-initramfs.sh`) don't churn the git index. The checked-in shape lives in `qemu/build-initramfs.sh` only. Matches argonaut's `qemu/` convention; same rationale as the 1.1.0 `lib/` untrack — `cyrius.lock`-style reproducibility lives in the source script, not the generated bytes.

### Stats
- x86_64 DCE binary: 1.026 MB → **1.027 MB** (+1.3 KB for `kybernet_harness_requested()` + 1024-byte cmdline buffer alloc — only allocated on the harness path)
- aarch64 cross-build: clean
- Local harness validation: **boot wall time 789–860 ms** (kernel hand-off → phase 8 → clean shutdown) on a dev host with KVM, vs. 3000 ms local budget / 5000 ms CI budget — comfortable headroom in both
- 160/160 tests; fmt/vet clean

### Notes
- The roadmap entry called for separate "minimal < 3s" and "desktop < 3s" boot gates. The current harness measures one boot mode (whatever `argonaut_config_default()` selects, which is `BOOT_DESKTOP`); kybernet doesn't yet thread `kybernet.boot_mode=...` from cmdline to the config, so per-mode gates are deferred until that wiring lands. The single-mode 860 ms result already proves boot-time is comfortably under both targets.
- Harness mode does NOT exercise the event loop (signals, health ticks, watchdog, notify), the emergency-shell drop, or the SIGHUP reload path. Those have unit-test coverage in `src/test.cyr` but no PID-1 validation; if a future regression breaks them, the harness will not catch it. Documented; intentional scope choice for 1.1.4 (validate boot reaches services-started; defer steady-state behavior to dedicated harness variants).
- argonaut's L3 (controlling-TTY + setsid) and M3 (orphan reaper) self-tests have no kybernet analogue — kybernet delegates service-lifecycle behavior to argonaut, so those tests live in argonaut's harness and are already validated there. Our harness only needs to prove "kybernet wakes up, mounts, hands off to argonaut, and shuts down clean."

---

## [1.1.3] — 2026-05-11

**Cgroup path precomputation.** `cgroup_file()` was a hot path (every service start writes 4-5 limits + moves the pid into the cgroup; shutdown reads/writes more). 1.0.x bench had it at 911 ns/op; on 5.10.44 stdlib it was already down to 800 ns/op via toolchain improvements alone, but it was still doing 6 `str_builder_*` calls per invocation, all in PID 1's startup hot loop.

The fix is precomputation: cache the path strings by `(service, filename)` after first build. Cgroup paths are deterministic functions of the pair, and the same pairs get hit repeatedly across a service's lifecycle.

### Changed
- **`src/lib/cgroup.cyr`** — added a layered path cache:
  - **Two-key LRU** (1 slot) on `cgroup_file()`. Pointer-compares `(service, filename)` against the last-call pair; hit short-circuits before any hashmap touch. Catches the same-pair-repeat case (read-then-write same control file).
  - **Per-service inner hashmap** keyed on filename, with a 1-slot LRU on the inner-map pointer keyed on service. The realistic burst pattern (apply 4-5 different limits for one service in a row) lands here: the 2-key LRU misses on each filename change, but the 1-slot service LRU skips the outer map lookup so each call is just one filename → fullpath hashmap_get.
  - **`cgroup_path()`** gets the same 1-slot LRU on service → prefix.
  - `_cg_cache_drop(service)` invalidates all three caches for a service; called from `remove_service_cgroup()`. Cached strings stay in memory (cyrius is gc-less); only the cache indices drop their references.

### Stats — bench delta vs. 1.1.2 (cyrius 5.10.44, x86_64)

| | 1.1.2 baseline | 1.1.3 |   |
|---|---:|---:|---:|
| `cgroup_path` (repeat-svc) | 417 ns/op | **3 ns/op** | **139× faster** |
| `cgroup_file` (same pair, best case) | 800 ns/op | **3 ns/op** | **267× faster** |
| `cgroup_file` (5-file burst, realistic) | 800 ns/op | **97 ns/op** | **8.2× faster** |

The realistic-burst number is the one to trust for live PID 1 use — `cgroup_apply_limits` writes memory.max → memory.high → cpu.weight → pids.max → cgroup.procs, exactly the pattern the burst bench measures. Same-pair best-case is only hit by read-modify-write loops, which kybernet does on shutdown but not at start.

The roadmap target was "~10× shrink under load." Realistic 8.2× hits within tolerance; same-pair 267× exceeds it. Cold path (first call for a new pair) is unchanged at ~800 ns — the cache only changes the warm case.

### Added
- **`test_cgroup_path_cache`** (5 assertions): exercises cold call → warm hit → different-filename-same-service → invalidation → re-build. Verifies content correctness across the cache lifecycle (cold and warm produce identical strings; different filenames produce different paths; re-build after invalidation produces the same string the cold call did). Catches future cache-key mismatches that would silently return stale paths.
- **`bench_cgroup_file_burst`** in `src/bench.cyr` — measures the 5-different-files-per-service pattern that mirrors `cgroup_apply_limits`. The pre-existing `bench_cgroup_file` measures the best case (same pair every iter); both numbers stay in the bench output so future changes show drift in either direction.
- Total: **153 → 160 tests** pass.

### Notes
- Two globals × two LRU slots = four extra `var` cells (32 bytes BSS). No allocation on the hot path; the only heap work is the str_builder + str_builder_build on cold-path misses, same as before.
- Cache keys are cstr (default `map_new()` mode), so any caller passing `Str`-shape names would need to drop to `str_data()` first. All current callers pass cstr literals or cstr-from-vec, so no change needed. Documented in the cache block comment.
- Pointer-identity assumption (the 1-slot LRU compares ptrs, not contents) is safe because: (a) string literals in cyrius have stable addresses, and (b) service-name cstrs from argonaut come from a single allocation per service that's stable across the service's lifetime. Misses on pointer-equal-but-different-contents are impossible; misses on pointer-different-but-content-equal degrade to the slow path (correct, just slower) and are caught by the inner hashmap on hit.

---

## [1.1.2] — 2026-05-11

**CLOEXEC sweep + mount graceful degradation.** Two long-standing items on the v1.0.1/v1.1.0 slate that didn't have a forcing function but are necessary hygiene for a PID 1: fd-leak audit across `sys_open` call sites, and mount-table classification so optional filesystems don't wedge boot on minimal hardware.

### Security
- **CLOEXEC audit** across every `sys_open` call site in `src/main.cyr` and `src/lib/*.cyr`. PID 1 inherits no fds — but any fd it opens leaks into every spawned service via `fork+execve` unless `O_CLOEXEC` is set at open time (or `FD_CLOEXEC` is set via `fcntl(F_SETFD)` before exec). The kybernet/argonaut split puts the open-side discipline in kybernet's lap.
  - **`src/main.cyr:105`** — `g_log_fd` (`/var/log/kybernet.log`): **highest-risk** site. The fd is global, open for PID 1's entire lifetime, and absent CLOEXEC would have been inherited by every service argonaut spawned. Adding `O_CLOEXEC` here is the load-bearing fix.
  - **`src/main.cyr:60`** — `kmsg()` on `/dev/kmsg`: short-lived (open → write → close in-frame), but the frame is reentered from signal handlers and pre-fork code paths. Adding `O_CLOEXEC` is defensive against fork-between-open-and-close races.
  - **`src/main.cyr:223`** — tmpfile `TMP_TOUCH` create: same short-lived-but-defensive shape.
  - **`src/lib/cgroup.cyr:57, 71, 115`** — cgroup-control writes (`cgroup.procs`, `cgroup.kill`, generic u64 writes): all called from PID 1's parent side of `fork()`. Without CLOEXEC, an interleaving spawn would have inherited the cgroup-control fd into the child, allowing the child to move processes between cgroups or kill its own peers.
  - **`src/lib/console.cyr:21, 25, 27`** — fds 0/1/2: **intentionally NOT CLOEXEC.** Standard I/O must pass through exec to spawned services. A comment block at the call site documents the reason so a future audit doesn't "fix" it.
  - `src/lib/sandbox.cyr` already had `O_CLOEXEC_FLAG` on its two Landlock path opens (carried over from 0.90.0).
  - `signalfd`, `timerfd`, `socket` (notify), `epoll_create` all already CLOEXEC: the stdlib wrappers wrap `signalfd4`/`timerfd_create`/`socket`/`epoll_create1` with `SFD_CLOEXEC`/`TFD_CLOEXEC`/`SOCK_CLOEXEC`/`EPOLL_CLOEXEC` set, and the call sites pass the right flags. No fix needed; verified in the audit.

### Added
- **Mount graceful degradation** in `src/lib/mount.cyr`. The mount table grew a sixth `required` field per entry; `mount_essential()` now hard-fails only on required-mount errors and records optional-mount failures in a separate accessor-exposed list. `src/main.cyr` boot phase 3 iterates the skipped list after `mount_essential()` returns and emits a `klog2()` line per skipped target, so the operator sees `kybernet: skipped optional mount: /dev/pts` rather than a silent disappearance.
  - Classification: `/proc` `/sys` `/run` `/sys/fs/cgroup` = required (1); `/dev/pts` `/dev/shm` = optional (0).
  - The motivating use case is **minimal embedded boot** — RPi-class boards without a serial console can boot the rest of the AGNOS stack without `/dev/pts`, and POSIX-shm-free service sets don't need `/dev/shm`. Both were previously fatal at boot.
  - Entry stride moved 40 → 48 bytes (5 → 6 i64 slots); backing array `_mount_table[240]` → `[288]`.
  - New API surface (visible to test + future consumers): `mount_skipped_count()` and `mount_skipped_target(idx)`. Out-of-bounds indices return 0 rather than crashing.

### Tests
- **`test_cloexec_fcntl_probe`** (4 assertions): opens `/dev/null` once with `O_CLOEXEC` and once without, calls `syscall(SYS_FCNTL, fd, F_GETFD=1, 0)`, asserts the returned flags' `FD_CLOEXEC` bit (= 1) matches expectations. The without-CLOEXEC control proves the probe distinguishes set from unset — a bogus probe returning 1 for everything would still pass the first assertion. No `sys_fcntl` wrapper in stdlib at 5.10.44; `SYS_FCNTL` constant is defined on both x86_64 (72) and aarch64 (25), so the raw call is portable.
- **`test_mount_required_flag`** (9 assertions): verifies `required` field is stored at offset +40 for each entry, with the per-entry classification matching the design (`/proc` `/sys` `/run` `/sys/fs/cgroup` = 1; `/dev/pts` `/dev/shm` = 0). Catches stride mistakes or re-orderings on future edits. Also exercises `mount_skipped_count()` returning 0 + accessor returning 0 for OOB indices (positive and negative).
- Total: **140 → 153 tests** pass.

### Stats
- x86_64 DCE binary: 1.02 MB → **1.02 MB** (+1.4 KB; new mount-skipped tracking + classification overhead)
- aarch64 cross-build: clean
- fn_table / identifier buffer: still under warn thresholds (1.1.1 headroom holds)
- fmt / vet / bench: clean

### Notes
- Upstream issue filed at `cyrius/docs/development/issues/2026-05-11-kybernet-fn-table-identifier-buffer-caps.md` requesting `fn_table` and `identifier buffer` cap doubling. Rated P2: 1.1.1 trim shipped clean, but the next minor (1.2.0 edge boot) will press back into the warn band. This isn't a 1.1.2 fix, just adjacent diligence.

---

## [1.1.1] — 2026-05-11

**Compiler-headroom cliff + size pass.** 1.1.0 shipped at `fn_table 92% (3779/4096)` and `identifier buffer 85% (112094/131072)` — both ceilings are hard, and the next dep bump (agnosys 1.2.4 → 1.2.5 landed mid-cut) would have tipped past them. Roadmap had this as the 1.1.1 slot with 1.1.2 sequenced afterward for the DCE/size pass; one fix collapsed both.

Audit of `CYRIUS_DCE=1` dead-code reports showed **3116 dead functions** out of ~3779 registered — kybernet was paying compiler-table cost for the full agnosys dist bundle (350 fns) while calling **zero agnosys-prefixed functions from its own source**. The libro / agnostik / argonaut dist bundles also make no agnosys-domain calls (libro's TPM path is gated behind `-D LIBRO_TPM`, off by default). Switching `[deps.agnosys] modules` from `dist/agnosys.cyr` → `dist/agnosys-core.cyr` reclaimed ~290 fn_table slots without breaking any consumer.

### Changed
- **agnosys profile bundle**: `dist/agnosys.cyr` → **`dist/agnosys-core.cyr`** (56 fns vs. 350 — syscall + error + logging only). Mirrors the kavach pattern (`core` + per-domain profile); the storage/trust/security/system profiles aren't needed at the PID-1 layer.

### Dependencies
- agnosys 1.2.4 → **1.2.5** (matches the new agnosys tag landed alongside this cut; cyrius pin already at 5.10.44, no toolchain change)

### Stats
- **fn_table warning gone** (was 92% — now below the 90% warn threshold; cyrius stops emitting the line)
- **identifier buffer warning gone** (was 85%)
- **Dead-fn count**: 3116 → **2430** (down 686 — the difference is the 290 agnosys-non-core fns plus DCE-driven secondary trims)
- **Binary x86_64 (`CYRIUS_DCE=1`)**: 1.29 MB → **1.02 MB** (−21%). Parity with argonaut's 1.0 MB DCE binary.
- **Binary aarch64**: cross-build clean; ELF check passes
- **140 / 140 tests** pass; vet clean; bench runs; fmt OK

### Notes
- The 1.0.x roadmap had "Binary size optimization" as gated on "dead-code elimination pending cc3 4.0" — that gate became moot in 1.1.0 (cc5 has `CYRIUS_DCE`), and the actual win here was upstream of DCE: trimming surface that the compiler had to register at all. DCE just makes the choice cheaper to validate (smaller binary = same correctness signal).
- agnosys-core surface check (regression guard): kybernet calls **only** `sys_*` syscall wrappers from the agnosys/stdlib boundary. If a future change adds a `log_*` / `mac_*` / `audit_*` / `tpm_*` / `luks_*` etc. call, swap `agnosys-core.cyr` for `agnosys.cyr` (or add the specific profile via a second `[deps.agnosys-<profile>]` entry).
- Roadmap consequence: 1.1.2 (DCE + size pass) was folded into this cut. 1.1.3/1.1.4/1.1.5 renumber down by one slot (now 1.1.2/1.1.3/1.1.4).

---

## [1.1.0] — 2026-05-10

**Foundation refresh.** Cyrius toolchain bumped, all four AGNOS deps moved to current tags, manifest modernized to use dist bundles where the dep ships one. The forcing function was upstream renames (agnosys moved `lib/syscalls_linux.cyr` → `src/syscall.cyr`, retiring the path the 1.0.2 manifest pinned) — once the rebase started, several previously-deferred items unblocked, so they're collapsed into this cut and the 1.1.x arc is rewritten around what's now in reach.

### Changed
- **Cyrius language**: 5.7.12 → **5.10.44**. Pinned to match argonaut 1.6.2 — argonaut's `health.cyr`/`process_mgmt.cyr` call `exec_vec_str`/`exec_env_str`, which only exist in the 5.10.44+ stdlib `process.cyr`. The 5.10.x toolchain is also where `cc5` lives (cc3 retired); cc5 lifts the 64-struct compilation ceiling that previously forced selective module imports for the heavy deps.
- **Manifest** (`cyrius.cyml`): stdlib pin order reordered to `argonaut`-style (syscalls early, before `io`/`process`) — the pre-existing layout tripped a cyrius transitive-dedup bug that was silently dropping `syscalls.cyr` from the preprocessed output, segfaulting `cc5` on link.
- **Stdlib pins**: dropped `sakshi` and `sigil` (libro 2.5+ promoted both to external git-pinned deps; patra 1.9+ pulls sakshi as its own dep — they land in `lib/` via transitive resolve and would otherwise duplicate-define against the version-pinned stdlib copy). Added `slice`, `result`, `trait`, `net`, `fs`, `ct`, `keccak`, `thread`, `random` — required by the new dist bundles.
- **`src/main.cyr`**: renamed `fn run()` → `fn kybernet_run()`. The stdlib `process.cyr` now exports its own `run(cmd, arg1, arg2)` and the dist-bundle pull made the collision a duplicate-fn warning under `cc5`.
- **`src/bench.cyr`**: header comment "deps resolved via cyrb.toml" → "stdlib + deps auto-included via cyrius.cyml" (cyrb retired in 1.0.0).

### Added
- **patra 1.9.3** declared explicitly under `[deps.patra]` (rather than inheriting whatever libro's pin transitively pulls). Mirrors argonaut 1.6+'s pattern of surfacing transitively-resolved deps so the version is under direct local control.
- **argonaut imports extended** with `resolver.cyr` / `notify.cyr` / `audit_ext.cyr` / `tmpfiles.cyr` — back the symbols (`resolve_host_ipv4`, `notify_bind`, `audit_log_*persistent`, `pal_chain`) that 1.6.x `init.cyr`/`health.cyr`/`process_mgmt.cyr` reference. `pid1_harness.cyr` intentionally **not** imported — it's argonaut's own QEMU PID-1 graduation harness, not a consumer-facing module.

### Dependencies
- agnosys 1.0.2 → **1.2.4** (now via `dist/agnosys.cyr` bundle — was selective `lib/syscalls_linux.cyr` only)
- agnostik 1.0.0 → **1.2.1** (now via `dist/agnostik.cyr` — was selective error/types/security/agent)
- libro 2.0.5 → **2.6.2** (now via `dist/libro.cyr` — was selective error/hasher/entry/verify/query/retention/chain/export)
- argonaut 1.5.0 → **1.6.2** (selective; argonaut ships no dist bundle. 1.6.x adds PID-1 harness internals, sigmask hardening for spawned services, `PATH` envp default, and the `audit_ext` persistence layer. 1.6.2 is the latest tagged release; argonaut's working tree is at unreleased VERSION 1.6.3.)
- patra newly declared at **1.9.3** (transitive via libro)
- sigil **3.0.1** + sakshi (transitive via libro/patra; pinned in `cyrius.lock`)

### Removed
- `scripts/build.sh`, `scripts/test.sh`, `scripts/bench.sh`, `scripts/bench-compare.sh` — all referenced `${ROOT}/../cyrius/build/cc2` (cc2 retired with 1.0.0). The modern path is `cyrius build`/`test`/`bench` directly. Roadmap had flagged these for removal since 1.0.1; the removal landed here so the test/release surface only points at one toolchain.
- `scripts/version-bump.sh` no longer touches `Cargo.toml` (Rust era; the file hasn't existed since 0.9.0). It now only rewrites `VERSION`; `cyrius.cyml` already pulls `package.version` from `${file:VERSION}`.
- **`lib/` untracked from git** (`.gitignore` adds `/lib/`). `cyrius.lock` already pins every resolved dep file by sha256 — checked-in `lib/*.cyr` was duplicating that contract. Aligns with the AGNOS-wide convention: agnosys / agnostik / libro / argonaut all gitignore `lib/`. `cyrius deps --verify` against the locked hashes is the reproducibility guarantee.

### Notes
- Build green on cyrius 5.10.44; **140 / 140 tests pass**, vet clean, bench runs.
- Binary x86_64 with `CYRIUS_DCE=1`: **1.29 MB** (was 447 KB at 1.0.2). The growth is from full agnosys/agnostik/libro/patra dist bundles vs. the prior selective-import slim cuts; 1.1.2 plans a profile-bundle vs. full-bundle audit to reclaim the headroom.
- `cc5` reports `fn_table at 92% (3773/4096)` and `identifier buffer at 85%` — these are hard ceilings; v1.1.1 is sequenced first in the 1.1.x arc to trim before the next dep bump tips past them.
- Compile-time warning catalogue (all carried up from dep dist bundles, not kybernet-introduced): one `match arms span multiple enums` in `agnosys.cyr`, four `duplicate fn 'err_*'` in `agnostik.cyr` (last-definition-wins is intentional), one `duplicate fn 'health_check_new'` in `argonaut_types.cyr`, one `duplicate fn '_hex_nibble'` in `sigil.cyr`.
- CI/release workflows carried forward unchanged except for a comment update to the lock-verify step (pins now include patra and the transitive sigil/sakshi entries).

---

## [1.0.2] — 2026-04-27

### Changed
- **Cyrius language**: bumped requirement from 4.5.0 → **5.7.12** for consistency with the rest of the AGNOS base OS (daimon and agnostik already pin 5.7.12).
- **Manifest format**: renamed `cyrius.toml` → `cyrius.cyml` to match the current `cyrius deps` resolver. Package version now interpolates from `VERSION` via `${file:VERSION}`.
- **Stdlib**: dropped `sakshi_full` from `[deps]` — it is no longer shipped in the 5.7.x stdlib (functionality folded into `sakshi`).

### Dependencies
- agnosys 0.97.2 → **1.0.2** (still imports `lib/syscalls_linux.cyr` only — the dist bundle would push past the 64-struct compiler limit)
- agnostik 0.97.1 → **1.0.0** (selective: src/error, types, security, agent)
- libro is now declared directly (was previously transitive via argonaut): pinned to **2.0.5** with src/error, hasher, entry, verify, query, retention, chain, export
- argonaut 1.2.0 → **1.5.0** (src/types, audit, services, health, process_mgmt, boot, init)

### Notes
- Build green on cyrius 5.7.12; **140 tests pass**.
- Stayed on selective `src/<module>.cyr` imports for the heavy deps rather than switching to `dist/<dep>.cyr` bundles — full bundles overflow the compiler's 64-struct ceiling for kybernet's combined unit. daimon/argonaut can use dist bundles because their dep graphs are lighter.

---

## [1.0.1] — 2026-04-12

### Fixed
- Release pipeline / CI version handling (versioning fixups, no source-level changes from 1.0.0).

---

## [1.0.0] — 2026-04-12

### Added

#### Config Loading
- **JSON config** — loads /etc/kybernet/config.json at boot (boot_mode, timeouts, log_to_console)
- **SIGHUP reload** — `handle_sighup()` reloads config and updates argonaut instance
- Fallback to `argonaut_config_default()` when config file missing or parse fails

#### Service Lifecycle
- **Exponential backoff restart** — uses argonaut's `backoff_delay()` from `CrashAction` instead of fixed 5s delay
- **Restart limit enforcement** — `restart_limit_exceeded()` triggers `CRASH_GIVE_UP` with reason string
- **Crash action logging** — logs `CRASH_RESTART` (with delay), `CRASH_GIVE_UP` (with reason), `CRASH_IGNORE`
- Shutdown uses `config_shutdown_timeout()` from loaded config

#### Emergency Shell
- **`drop_to_emergency()`** — fork+exec emergency shell on boot failure
- Uses argonaut's `emergency_shell_default()` (agnoshi, with banner and env)
- Fallback to `/bin/sh` if primary shell exec fails
- Waits for shell exit, then continues boot

#### Tmpfile Directives
- **`execute_tmpfiles()`** — walks `config_tmpfiles()` vec before service startup
- Supports `TMP_DIR` (mkdir), `TMP_SYMLINK` (symlink), `TMP_TOUCH` (create empty file)

#### Structured Logging
- **JSON lines** to `/var/log/kybernet.log` via `slog()` function
- `slog_init()` opens log file after filesystems mounted
- All klog/klog2 messages also emitted as structured JSON (`{"level":"...","msg":"..."}`)
- Log fd closed during shutdown

#### P(-1) Hardening (v0.95.0 work)
- signals.cyr: buffer overflow fix (buf[16] → buf[128] for signalfd_siginfo)
- console.cyr: checked sys_dup2 returns
- eventloop.cyr: checked epoll_add_read for signal fd
- main.cyr: PID 1 exit paths now call do_shutdown() instead of returning
- main.cyr: eventloop_add_notify return checked with cleanup
- mount.cyr: array overflow fix (_mount_table[8] → [240])
- mount.cyr: integer underflow guard in is_mounted()
- klog/klog2 batched to single sys_write (~2.7x faster)
- is_mounted() mount cache (145µs → 92ns, 1583x faster)
- 140 tests (was 98), 46 benchmarks (was 22)

### Changed
- Build tool: `cyrius build` with auto-include from `cyrius.toml` (was `cyrb build`)
- Source files contain only project includes — stdlib + deps auto-prepended by build tool
- Compiler: cc3 3.9.6+ required (was 1.9.1)
- Binary size: 447KB (includes argonaut + libro + sigil + sakshi transitive deps)
- CI: `cyrius deps` + `cyrius build` with fallback rebuild if tool binary is stale

### Dependencies
- Declared in `cyrius.toml` `[deps]` section, resolved via `cyrius deps`
- Namespaced: `lib/{depname}_{basename}` (e.g. `agnostik_types.cyr`)
- agnosys 0.97.2 — `lib/syscalls_linux.cyr`
- agnostik 0.97.1 — types, security, agent, error
- argonaut 1.1.0 — libro (error, entry, hasher, chain, query, verify, retention, export), types, audit, services, health, process_mgmt, boot, init
- 22 stdlib modules (string, fmt, alloc, io, vec, str, fnptr, tagged, callback, hashmap, json, freelist, process, sakshi, sakshi_full, sigil, syscalls, mmap, bigint, chrono, bench, assert)

---

## [0.90.0] — 2026-04-07

### Added

#### Security Modules
- **seccomp.cyr** — seccomp BPF filter builder and loader
  - Builder pattern: `seccomp_builder_new()` → `seccomp_allow(nr)` → `seccomp_build()` → `seccomp_load()`
  - Generates raw BPF bytecode with JEQ instructions, default KILL_PROCESS
  - `seccomp_basic_service()` preset with 37 safe syscalls
  - Agnostik integration: `seccomp_from_profile()`, `seccomp_apply_profile()`
- **sandbox.cyr** — Landlock filesystem sandboxing (new, not in Rust version)
  - Builder pattern: `sandbox_builder_new()` → `sandbox_allow_read/write/exec(path)` → `sandbox_apply()`
  - Graceful fallback on kernels < 5.13 (ENOSYS/EOPNOTSUPP → Ok(1))
  - `sandbox_basic_service()` preset: /usr (exec), /lib (read), /etc (read), /tmp+/var+/run (read-write)
  - Agnostik integration: `sandbox_from_ruleset()`, `sandbox_from_config()`
- **privdrop.cyr** — capability dropping and no_new_privs
  - `drop_capabilities(keep_set)` via PR_CAPBSET_DROP prctl
  - `set_no_new_privs()` (required before seccomp/landlock)
  - `secure_pre_exec(uid, gid, keep_caps)` orchestrating full security setup
  - Agnostik integration: `privdrop_from_context()`, `drop_caps_from_set()`, `secure_from_context()`
- **notify.cyr** — sd_notify socket for service readiness
  - Unix datagram socket at /run/kybernet/notify
  - Parses READY=1, STOPPING=1, WATCHDOG=1, RELOADING=1, STATUS=
  - Integrated with epoll event loop via TOKEN_NOTIFY

#### Agnostik Integration
- Consume agnostik security types: `security_context`, `capability_set`, `seccomp_profile`, `landlock_ruleset`, `sandbox_config`, `cgroup_limits`, `resource_limits`, `agent_config`
- **privdrop.cyr** — `secure_from_context(ctx, caps)` accepts agnostik security context
- **seccomp.cyr** — `seccomp_apply_profile(profile)` accepts agnostik seccomp profile
- **sandbox.cyr** — `sandbox_from_ruleset(ruleset)` accepts agnostik landlock ruleset
- **cgroup.cyr** — `cgroup_apply_limits()`, `cgroup_apply_resource_limits()`, `cgroup_setup_agent()` accept agnostik limits and agent config
- 34 new tests covering all agnostik type construction, access, and integration bridges

#### Dependency Management
- **cyrb.toml** — TOML-based dependency resolution via Cyrius 1.9.1
  - `[deps] stdlib = [...]` for stdlib modules
  - `[deps.agnosys] git + tag + modules` for pinned git dependencies
  - `[deps.agnostik] git + tag + modules` for pinned git dependencies
  - `cyrb build` auto-prepends resolved includes before source
- Removed vendored `lib/agnosys/` — resolved from git tag at build time
- Removed manual `include` directives for stdlib and agnosys from all source files

#### Boot & Event Loop
- kmsg logging at each boot phase for QEMU serial console visibility
- Notify socket integrated with epoll event loop (TOKEN_NOTIFY)
- Event loop handles READY, STOPPING, WATCHDOG, STATUS notify messages

#### Benchmarks & Testing
- **src/bench.cyr** — 22 microbenchmarks across 8 categories
- **scripts/bench.sh** — build and run benchmarks with history tracking
- **scripts/bench-compare.sh** — side-by-side Cyrius vs Rust comparison table
- **benches/rust_compare.rs** — standalone Rust benchmark (raw syscalls, no libc)
- QEMU boot tests ported from rust-old: boot-test, boot-crash-test, boot-shutdown-test
- 98 integration tests (was 33)

### Changed
- **Cyrius 1.9.1** language features throughout:
  - `switch/case` with dense jump table optimization (classify_signal, handle_signal, priv_error_print, _access_to_flags)
  - `for` loops with step expressions replacing `while` + manual counter
  - `elif/else` chains replacing nested `if` blocks
  - `&&` and `||` operators replacing nested conditionals
  - `break/continue` in loops replacing flag variables
- Binary size: 93,800 bytes (was 47,888 at 0.9.0, increase from agnostik types)
- Rust comparison: 71x smaller binary, 2x faster boot, 1.06x syscall parity

### Dependencies
- agnosys 0.90.0 (git tag, modules: lib/syscalls_linux.cyr)
- agnostik 0.95.0 (git tag, modules: src/security.cyr, src/agent.cyr, src/error.cyr)
- Cyrius stdlib: string, fmt, alloc, io, vec, str, fnptr, tagged, callback, assert, bench

### Not Yet Ported from Rust
- Service lifecycle management (wave-based startup, restart with backoff)
- Health check enforcement and watchdog timeout handling
- Configuration loading from JSON / SIGHUP reload
- Edge boot (dm-verity, LUKS, PCR binding)
- Emergency shell with authentication
- Coordinated shutdown (service stop ordering)
- Tmpfile directive execution

These features depend on argonaut (service manager) which is being ported to Cyrius separately.

---

## [0.9.0] — 2026-04-05

### Changed
- **Complete rewrite from Rust to Cyrius** — 727 lines (was 1649 Rust)
- All 7 modules + main entry point in Cyrius
- Result/Option error handling throughout (via tagged.cyr)
- String builder for path construction
- Data-driven mount table (not hardcoded calls)
- Callback library for functional patterns (vec_map, vec_filter, fork_with_pre_exec)
- OwnedFd pattern, structured EpollEvent returns
- PrivError enum with specific error codes and verification
- 33 integration tests

### Added
- src/main.cyr — full boot sequence + event loop + signal dispatch + shutdown
- scripts/build.sh, scripts/test.sh — Cyrius build tooling
- rust-old/ — preserved Rust implementation for reference

## [0.51.0] — 2026-04-03

### Fixed
- **console.rs**: Use `into_raw_fd()` instead of `as_raw_fd()` when opening `/dev/console` — prevents the `File` destructor from closing the fd while it's still in use as stdout
- **main.rs**: Corrected boot phase comments (phase 6/7 → phase 8/9) to match actual ordering

### Changed
- **main.rs**: Signal handling now drains all queued signals per epoll wake (`while let` loop instead of single `if let`) — prevents signal loss under burst
- **main.rs**: `process_pending_restarts` uses `retain` + collect instead of front-popping — the queue is not sorted by `restart_at`, so the old approach could skip ready items behind a future one

### Added
- **eventloop.rs**: Test `drain_timerfd_returns_nonzero_after_expiration` — validates timerfd expiration count
- **eventloop.rs**: Test `into_raw_fd_keeps_fd_open` — documents the console.rs fd ownership fix

---

## [0.50.0] — 2026-04-03

### Added

#### Scaffold
- Project scaffold per AGNOS first-party standards
- `console.rs` — /dev/console + /dev/null stdio setup (after devtmpfs mount)
- `mount.rs` — essential filesystem mounting (/proc, /sys, /dev, /run, cgroup2)
- `mount_devtmpfs()` — standalone devtmpfs mount (must run before console setup)
- `signals.rs` — signalfd setup for SIGCHLD, SIGTERM, SIGINT, SIGHUP, SIGPWR
- `reaper.rs` — zombie reaping via waitpid(-1, WNOHANG) loop
- `cgroup.rs` — cgroup v2 per-service isolation (create, move, kill, remove)
- `privdrop.rs` — privilege drop via pre_exec setuid/setgid/setgroups
- `eventloop.rs` — epoll event loop with timerfd, OwnedFd RAII wrapper
- `main.rs` — PID 1 entrypoint: boot flow, service startup, event loop, shutdown

#### Hardening (P(-1) audit)
- Fixed 11 audit findings: fd leaks (OwnedFd), no assert/panic, /proc mount ordering, etc.
- 27 unit tests across all modules
- Delayed restart via timerfd with PendingRestart queue (exponential backoff)
- Config reload on SIGHUP (registers new services from reloaded config)
- Edge boot wired: rootfs lockdown + dm-verity + LUKS via argonaut::execute_edge_boot
- NOTIFY_SOCKET bound and set in environment before service startup
- Cgroup cleanup on service exit (kill_cgroup + remove_service_cgroup)
- Health-driven restart: poll_health results trigger restart when threshold exceeded
- Watchdog-killed services automatically scheduled for restart
- Emergency shell authentication via argonaut::verify_emergency_auth
- Reap ordering: reap_services BEFORE reap_zombies (prevents waitpid race)
- kmsg output for QEMU serial console debugging

#### QEMU Boot Testing
- Minimal mode: 2.98s kernel+init, 140ms init-to-event-loop
- Desktop mode with real daimon binary: 2.9s total, 120ms init-to-event-loop
- Wave-based parallel startup: postgres+redis (Wave 0) → daimon+dependents (Wave 1)
- Crash recovery: service crash → SIGCHLD → reap → delayed restart with backoff → GiveUp after limit
- Clean shutdown: SIGTERM → plan → stop services → sync → reboot(RB_POWER_OFF)
- QEMU test scripts: boot-test.sh, boot-crash-test.sh, boot-shutdown-test.sh, boot-desktop-test.sh
- build-initramfs.sh: creates QEMU-bootable initramfs with kybernet + busybox

#### Infrastructure
- cargo vet initialized (Mozilla, ISRG, Google, Zcash audit imports)
- CI workflow: fmt, clippy, test, audit, deny, msrv
- Release workflow: version verification, multi-arch build, GitHub release
- deny.toml with AGNOS git source allowlist
