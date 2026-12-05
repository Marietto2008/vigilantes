# vigilantes-exec: the probe executor (2026-12-01)

`host/vigilantes-exec` is the only program that runs what the jail proposes (brief v5, §7.1, §8, R6). It
re-validates every probe spec on the host with `sh` and `awk`, against `host/policy/allowlist` and
`host/policy/denylist`, and runs the valid ones as `vgprobe` (or as root after `vigilantes approve`).

## What a spec must be

- A flat JSON object, at most 8 KiB, with exactly the keys `id`, `purpose`, `question`, `argv`, `interval_s`,
  `privilege`, `max_runtime_s`, `max_output_bytes` and the optional `parser`. Unknown or duplicate keys,
  nested values, control characters in strings, escapes other than `\"` `\\` `\/`, numbers with a leading
  zero: refused by the parser, before any value is looked at.
- `id` `p-YYYYMMDD-NNNN`, equal to the file name; `question` starts with `c-NNNN: ` (every proposal states
  the question it answers); `interval_s` 15..86400, `max_runtime_s` 1..60, `max_output_bytes` 1..262144.
- `argv[0]` exactly a path of the allowlist, a regular file owned by root, not a symlink; the privilege of
  the allowlist line; at most its number of arguments; the first argument one of its subcommands when it
  has some (this is where `zfs set`, `zpool scrub`, `bectl activate` are refused); every other argument
  matching its regular expression as a whole; no `=` in `sysctl` arguments.
- No argument named by the denylist: a path under a denied prefix, canonicalized twice (lexically, which
  catches `..` through directories that do not exist, and with `realpath(1)`, which catches symlinks); a
  path hidden after the first `/` of an argument (`zroot2/../../mnt/ada2p2`) or after `=`; a token (the
  VM `h2prova`, its console and tap, `ada2` and its partitions, `noble`); the disk with ident
  `EXAMPLE0SERIAL`, found through `kern.disks` and `diskinfo -s` at validation time.

## Lifecycle and running

`intake` moves the outbox: refused specs to `rejected/` with a `.reason`, root probes to `pending/`, the
others to `active/` (at most 64). `approve` pins the exact argv of a root probe; a root probe whose argv
differs from the approved one by a byte does not run. Every run validates the spec again, so a policy
change takes effect at once: a probe that is no longer valid moves to `rejected/`. A run is

    env -i PATH=<base> xargs -0 -x -n 64 timeout -s KILL <s> limits -t <s> -v 256m chroot -n -u vgprobe / argv

and its output, cut at `max_output_bytes` (stderr at 4 KiB), goes to `<spool>/probes/<id>/<epoch>.json` via a
temporary file and `rename`. All commands but `list` run under one `lockf`; a second executor waits, then
gives up with 75. Nothing is ever deleted: the work files are rewritten in one directory.

## VERIFY items of the brief, settled

- `chroot -n` exists on this host (16.0-CURRENT): `PROC_NO_NEW_PRIVS_CTL` before the chroot, no SUID/SGID.
- `xargs -0 -x` **fails** on FreeBSD (`usage: ... [-n number [-x]]`): `-x` needs `-n`. The executor uses
  `-n 64`, more than any allowed argv, so a longer one stops xargs instead of being split.
- Unprivileged runs (as `collaudo`, uid 1003, no other group; `tests/allowlist-unprivileged.sh`): every
  `none` command of the allowlist works (rc 0) except `bectl list` (`libbe_init("") failed.`), now a root
  probe. `security.bsd.unprivileged_read_msgbuf=1`, `see_other_uids=1`.

## Still to verify

- The same runs as `vgprobe` through the real chain (`chroot -n -u vgprobe`, `limits`, `timeout`), once the
  user exists: that needs root and the install (R3), in a window the owner chooses.
- `smartctl` IS installed on the host (`/usr/local/sbin/smartctl`, root:wheel, since 7/11/2026; the brief
  called it optional): the allowlist entry is usable as a root probe.

## Tests

- `tests/vigilantes-exec-sim.sh`: 66 checks, 66 passed (2026-12-01, as `collaudo`): 9 good specs, 39 bad
  ones (16 of them on the R2 and R11 paths: the Phase 5 gate corpus), intake, approval, the pinned argv,
  truncation, intervals, policy change, cap, lock.
- `tests/vigilantes-exec-mutants.sh`: 12 mutants, each with one safeguard out, all killed.
