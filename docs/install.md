# Installing Vigilantes on the host (2026-12-01: prepared, NOT run)

Nothing of this has been run on the host. Every step below needs root and the owner's go-ahead; the
datasets also need the G0.0 scrub. The kernel, `/boot` and the packages are not touched by any of them.

## The footprint, from one manifest

`host/manifest` lists every item of §3 that `install.sh` puts in place, with its mode, owner and scope
(`comune` or `macchina`). `install.sh`, `uninstall.sh` and the cloud-config fragment all read it, so they
cannot disagree. Today: the `vgprobe` user, 4 directories, 9 host scripts, 4 files in
`/usr/local/etc/vigilantes` (allowlist, denylist, `jail.conf`, `devfs.rules`), the rc.d script,
`rc.conf.d/vigilantes` (the only file with this machine's values: cpuset, pool, dataset root, kernel obj
directory), the newsyslog file.

## The jails (§5.1)

`host/jail.conf` describes `vigilantes`, `vgsbx` and `vgbuild`; this machine's paths come from a file the
service writes at each start (`vigilantes-jailprep`: `$vg_root`, `$vg_kernobj` from `rc.conf.d`), and the
devfs rulesets 61, 62, 63 of `host/devfs.rules` are applied at runtime with devfs(8) (4, 7 and 10 are taken
on this host; devfs does not resolve nested includes, so the standard rulesets 1, 2, 3 are named). In the
runtime jail the database is read-write but the parts the host writes (spool, probes, decisions, applied,
facts, questions, state) are mounted again read-only over it. `jail -e` reads the file as it is
(`tests/jailconf-check.sh`). The jail roots are populated in Phase 0 (`jail/setup-runtime.sh`, after the
builds); until then the service runs in blind mode, collectors and probes only.

The CLI stays in `/usr/local/vigilantes/host/vigilantes` (§3 lists no `/usr/local/bin`).

## Steps, in order

1. `sh install.sh --prova`, then `sh install.sh` (root). Idempotent; `rc.conf.d/vigilantes` is installed only
   if absent and is the owner's afterwards. The only system directory it may create is
   `/usr/local/etc/rc.conf.d` (missing on this host today); `uninstall.sh` leaves it.
2. G0.0: `zpool scrub zroot2` in a window without HAMMER2 tests (today `zpool status zroot2` shows no scrub
   at all). `install.sh --datasets` refuses until the last scrub repaired 0B with 0 errors.
3. `sh install.sh --datasets --prova`, then `sh install.sh --datasets`: `zroot2/vigilantes` with
   `mountpoint=/vigilantes` (under the altroot: `/mnt/zroot2/vigilantes`, as `vigilantes_db` says) and the
   children of §3 with their quotas and reservation; the mark `db/.vigilantes-db`.
4. Enable the service only when the jails exist (Phase 0, after the builds):
   `sysrc -f /usr/local/etc/rc.conf.d/vigilantes vigilantes_enable=YES`. Without the database the service does
   not start, and says why.

## Declarative install (R3)

- `sh install.sh --cloud-config` prints the `#cloud-config` fragment: the `vgprobe` user, a `write_files`
  entry per file with the repository's bytes in base64 (`encoding: b64`), and `runcmd: install -d` for the
  directories. A copy is kept in `host/cloud-config/vigilantes.yaml`; the tests fail if it is stale.
  `rc.conf.d/vigilantes` is marked `macchina`: it belongs in the cloud-config of this machine only.
- `sh install.sh --inventario` prints the rows for `nested-work/installazione/INVENTARIO-host.md` (date,
  path, owner, mode, scope, cloud-config entry, sha256). They go into the inventory **when** the install is
  run, not before.
- The datasets are a `runcmd` of the machine's cloud-config, after the pool is imported: not generated yet.

## Removing it

`sh uninstall.sh --prova`, then `sh uninstall.sh` (root): stops the service and its jails, prints the
configuration file and removes the items of the manifest, last first; the logs only with `--logs`; the
datasets (models, database, builds) only with `--datasets --destroy-data` together.

## Tests

`tests/jailprep-sim.sh` (10 checks: the variables file, the rulesets emptied then filled, `nvidia*` passed as
one word unexpanded), `tests/jailconf-check.sh` (9), `tests/install-sim.sh` (26 checks, into a temporary root, with fake `pw`, `zfs`, `zpool`, `service`; the
fake `rm` moves into a trash directory, so nothing is deleted while testing) and `tests/install-mutants.sh`
(11 mutants, all killed). Both run as `collaudo`.
