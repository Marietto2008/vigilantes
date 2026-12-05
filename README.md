# Vigilantes

Always-on local LLM sentinel for the owner's FreeBSD 16-CURRENT host: monitor and advisor, never an actor.
Specification: `../vigilantes-host-brief-v5-for-claude-code.md`.

State (2026-12-01): host-side code written and tested offline; nothing installed on the host. The steps that
need root, datasets, builds or the GPU wait for windows without HAMMER2 tests and for the owner's decisions.
- `host/inventory.sh` (G0.1, read-only; its report holds host data and is not published);
- `host/check-kmod-source.sh` (G0.2, read-only): checks the kernel source against the running kernel before
  nvidia-kmod is built (its report holds host data and is not published);
- `host/cattura-gpu-v1.sh`: the owner's v1, verbatim (sha256 a79bc67b...), notes in
  `docs/NOTE_cattura-gpu-v1.md`; `host/cattura-gpu.sh` v2 with `docs/cattura-gpu-v2-changelog.md`;
- `host/vigilantes-gpu`: GPU tenancy (§4.3);
- `host/collect.sh`: the collectors of §7.1;
- `host/vigilantes-exec` with `host/policy/{allowlist,denylist}`: the probe executor (§7.1, §8), notes in
  `docs/vigilantes-exec.md`;
- `host/vigilantes-supervisor`, `host/rc.d/vigilantes`, `host/rc.conf.d/vigilantes`: the service, its loop
  and its watchdog (§7.1);
- `host/vigilantes`: the command line; `docs/db-layout.md`: who writes what in the database;
- `install.sh`, `uninstall.sh`, `host/manifest`, `host/cloud-config/vigilantes.yaml`: the footprint (§3, R3),
  prepared and NOT run; steps in `docs/install.md`.
- `host/jail.conf`, `host/devfs.rules`, `host/vigilantes-jailprep`: the three jails of §5.1;
- `jail/vigilantesd/`, `jail/prompts/`, `jail/rc.d/{vigilantesd,vigilantes_llm}`: the jail side: the
  deterministic core (ingest, rules, notices, heartbeat), the verifier of §9, and the LLM side (client,
  scheduler, tools, triage into verified suggestions, questions, reviews, probe proposals); notes and the
  llama.cpp b12181 checks in `docs/vigilantesd.md`.

Tests (simulations, no host state touched; run as the `collaudo` user): `tests/*-sim.sh` with their
`tests/*-mutants.sh`, and `tests/allowlist-unprivileged.sh` (read-only commands as an unprivileged user).
