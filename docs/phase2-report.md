# Phase 2 report: fault injection on the running service (brief v5, §11)

Date: 2026-12-04. Diary: `/mnt/linuxulator2/vm/Vigilantes/fase2/caos.log`; predictions written before the tests:
`fase2/PREVISIONI-fase2.md` (both outside the repo). Script: `tests/chaos/phase2.sh`, one fault per command, each
with a deadline and a PASS/FAIL line in the diary. Service under test: supervisor, vigilantesd and llama-server
(M2, thinking on), each under daemon -r; GPU boot policy `leave`.

**Result: C1-C11 pass, after eight fixes. C11: a kernel build is 3.9% slower with Vigilantes on (limit 5%).**
Four of the fixes are faults the tests found in code written before them; three were mine, introduced while fixing
the first ones and found by the tests that followed; one (the jail shutdown) is not explained yet, only contained.

## Results

| # | Fault | Final result | Recovery time |
|---|---|---|---|
| C1 | `kill -9` vigilantesd | PASS | 15 s (daemon -r) |
| C2 | `kill -9` llama-server | PASS | 20 s to /health ok |
| C3 | `kill -9` supervisor | PASS | 15 s |
| C4 | `SIGSTOP` vigilantesd | PASS after fixes 1 and 2 | 177 s (watchdog at 180 s, SIGCONT + restart) |
| C5 | `SIGSTOP` llama-server | PASS after fixes 3 and 4 | 317 s (wedge at 180 s, yield 60 s, release, acquire, load) |
| C6 | `jail -r vigilantes` (without -f jail.conf) | PASS after fixes 5 and 6 | 50 s vigilantesd, +40 s llama-server /health |
| C7 | epoch written into `<db>/gpu_wedged` | PASS | 100 s (release + acquire, new llama-server) |
| C8 | sbx-out filled to its 5 GB quota | PASS | heartbeat and /health ok for 180 s |
| C9 | database marker renamed for 2.5 min | PASS | missing seen in 5 s, one warning, no spool writes; ready again in 5 s |
| C10 | mtree of /etc, /usr/local/etc, /boot, /compat/linux, /usr/src | PASS | no difference due to Vigilantes (below) |
| C11 | kernel build with Vigilantes on, ≤ 5% slower | PASS after fixes 7 and 8 | +3.9% (off 320/318 s, on 335/328 s) |

## The faults found, and the fixes

1. **The watchdog blocked the whole supervisor** (C4, first run: FAIL after 900 s). `service vigilantesd restart`
   waited forever for a stopped process that could not receive its SIGTERM, and with it the collectors, the GPU
   tick and the watchdog stood still. Fix (2765705): SIGCONT first, the restart under a limit, then SIGKILL.
2. **`timeout` without `-f` killed the service it had just started** (found right after fix 1, which introduced
   it). FreeBSD's timeout(1) is the reaper of all descendants and waits for them: `timeout 60 jexec … service
   vigilantesd restart` waited for the new daemon and killed it at the deadline. vigilantesd died 60 s after every
   restart and the heartbeat went stale every 3.5 min; the C4 PASS of 17:59 was not valid. Fix (b5673bb): `timeout
   -f` wherever a command starts a service (restart, jail -rc, GPU release/acquire, the gpu tick job), and after
   the emergency kill a start if the daemon is gone. The simulation test now has a restart that leaves a daemon
   behind; it fails on the old supervisor.
3. **Nobody noticed a stopped llama-server** (C5, first run: FAIL after 900 s, resumed by hand). Nothing wrote
   `gpu_wedged`. Fixes (b5673bb): vigilantesd's WedgeWatch writes an epoch when llama-server is present and
   unhealthy for 180 s, once per episode, 0 when healthy again; `yield` is bounded (onestop under 60 s, then
   SIGKILL of the daemon and of llama-server).
4. **The wedge check was blinded by the LLM call** (C5, second run: PASS but in 874 s of 900). WedgeWatch ran in
   the LLM thread, and a chat call on the stopped server blocked for the client timeout (600 s) before the 180 s
   even started. Fix (2e22be4): its own thread, /health only, every 30 s; an epoch left by a previous run is
   cleared too.
5. **A vanished jail never came back** (C6, first run: FAIL). rc.d starts the jails only at boot, `service
   vigilantes start` stops at "already running", and the watchdog only recorded `no-jail`; even with the jail
   back, llama-server stays missing (only acquire/resume start it). Fix (7f78292): the watchdog starts a vanished
   jail again (at most every 180 s, critical notice after two failures); the GPU tick starts llama-server again
   when the card is Vigilantes'; GPU commands run one at a time under a lock (a tick could otherwise start
   llama-server while a release stops it).
6. **The revived jail could not start** (C6, while testing fix 5: EDEADLK on /bin). `jail -r` without `-f
   jail.conf` runs none of the mount.* teardown and leaves 28 mounts. Fix (3162b88): vigilantes-jailprep, run
   before every `jail -c`, unmounts what a jail that is not running left under its root, deepest first.

7. **Two starters of the jails raced** (C11, 2026-12-05: the jail came up with 3 of its 28 mounts, without /bin;
   watchdog given-up). rc.d started the supervisor and then created the jails; the supervisor's first watchdog saw
   the jail being created as gone, and the jailprep of its revive unmounted the fresh mounts. Fix (0b2d119): rc.d
   creates the jails before starting the supervisor, and the revive acts only on a jail missing for 20 s.
8. **`service vigilantes stop` left the vigilantes jail running** (C11, twice). The jail's rc.shutdown was killed
   while waiting for vigilantesd, jail -r failed and the error went to /dev/null. Fix (bf2fe84): the jails stop in
   reverse order (vgsbx mounts a directory of vigilantes), and a jail whose shutdown fails is removed with jail -R and
   a warning (seen working at 02:17). Why vigilantesd does not stop in time there is not known yet.

Every fix has a simulation test, run as `collaudo`: supervisor 42/42, vigilantes-gpu 39/39, jailprep 13/13,
vigilantesd 26 (1 skipped). Fix 8 has none (rc.d has no simulation test).

## C10 in detail

Compared as root, like the snapshots of 17:35. /usr/local/etc, /compat/linux and /usr/src: no difference.
- `/etc/ssh` and `/etc/ssh/sshd_config`: modification time 18:51, size unchanged. Not Vigilantes: a line was
  appended to the host's sshd_config by mistake at 18:50 (commands meant for another machine) and removed with
  `sed -i` at 18:51.
- `/boot/efi`: `EFI/` and `System Volume Information` are extra: the host's ESP (`noauto` in fstab) was not mounted
  at 17:35 and is now. Who mounted it is not recorded; no file on it changed today; Vigilantes never names it.

## C11 in detail

Script `tests/chaos/c11-kbuild.sh`, one build per call: GENERIC with its modules, `config -d` into a new directory,
`make -j16` with the host's compiler and /dev/null as make.conf and src.conf; Vigilantes stopped (`service vigilantes
stop`) or running (`service vigilantes start`, waiting for /health ok and watchdog ok).

- On the real trees (/usr/src and an obj directory on linuxulator2): 2942 s for 2894 s of CPU, one core on average.
  The source and the obj trees share one 87%-full disk, the ARC is 2.2 GB, and 14 of 16 compilers wait in
  `zio->io_`: the build waits on the disk, where Vigilantes (CPUs 14-15, writes to zroot2) has little to slow down.
- So the measured runs build entirely in RAM (a tmpfs with sys/, include/, share/mk and clang's headers), the worst
  case for Vigilantes: 4250 s of CPU in 332 s, ~13 cores.

| Run | Vigilantes | Seconds |
|---|---|---|
| 61 | off | 320 |
| 62 | on | 335 |
| 63 | off | 318 |
| 64 | on | 328 |

Off 319 s, on 331.5 s: **+3.9%**. With the valid pair of the previous series (52 on 334 s, 53 off 317 s): +4.4%.
Below the limit, but not by much, in the worst case; two pairs only.

## Failed attempts and mistakes

- The C4 PASS of 17:59 was a false pass (fault 2): vigilantesd came back, then died 60 s later.
- `phase2.sh` was edited while an instance ran C6. sh reads scripts incrementally; the `case` was already parsed,
  so this run was not affected, but it is the same mistake as in Phase 1.
- C8's cleanup (`: >|` on the filling file) failed: with the quota used up ZFS refuses even the truncation. Freed
  by hand (quota 6 GB for a moment, then 5 GB); the script now does the same. An empty `c8-riempi.bin` is left in
  sbx-out.
- The first C10 comparison, as a normal user, gave false extra/missing entries (pam.d, fonts) after a "Permission
  denied" on /etc/ntp: the snapshots were taken as root.

- C11 took four series: the first build ran on the disk (above); then the tmpfs copy missed share/mk, then clang's
  headers, then include/; then the race of fix 7 broke a series; three series were stopped by hand halfway, and
  each stop left a `make` or a half-stopped service to clean up.

## Open issues

1. Why vigilantesd does not stop in time inside the jail's rc.shutdown during `service vigilantes stop` (fix 8 only
   contains it).
2. llama-server does not exit on onestop within 60 s even when healthy: every yield, release and GPU reset costs
   the full 60 s before the SIGKILL. It hangs after "cleaning up before exit" (seen at 00:33 and 00:38 on 2026-12-05), probably in the Vulkan
   teardown.
3. The `heartbeat back` notice after a restart is written as soon as the heartbeat file is fresh, even if the
   process that wrote it dies right after (seen with fault 2). A process check would make it exact.
4. `phase2.sh stato` appends to the diary at every call, so polling loops fill it with status lines.
