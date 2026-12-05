# vigilantesd: the deterministic core (2026-12-01)

`jail/vigilantesd/` is the jail side of Vigilantes (brief v5, §7.2), Python 3 standard library only (R7),
running unprivileged under `daemon -r` (`jail/rc.d/vigilantesd`). This first part needs neither the GPU nor
the LLM, so it is what runs in blind mode:

- every 30 s the heartbeat the host watchdog reads (`db/heartbeat`);
- `vg/ingest.py`: the new documents of the spool (from `host/collect.sh`) become samples and events in
  SQLite (WAL); each document once, oldest first, even when it arrives late;
- `vg/analyze.py`: the rules of §7.2, each opening, refreshing or closing an anomaly; thresholds and the
  reasons for them at the top of the file;
- `vg/output.py`: notices by mode: critical always; `talk` also advice and warning, once each, again only
  if more severe; `silent` (and before the owner chooses) critical only.

- `vg/verify.py`: the verifier of §9, deterministic, on the daily dumps (`sysctl -aN`, `-aNW`, `-aNT`,
  `pkg info -a`), the base trees as the jail sees them, `host/policy/operator-facts.json` (the facts of §9
  as text for the LLM plus forbidden patterns) and the probe denylist. What it cannot verify it rejects
  (R5): with no package list (`pkg` needs root), every package action is refused. A binary under
  `/usr/local` (the host's, not mounted in the jail) passes only as the name of an installed package.
  `vigilantesd.py verify <file>` runs it on one suggestion.

## The LLM side

A second thread does the LLM work, so a long call never stops the heartbeat; it waits while llama-server
does not answer (blind mode) or Vigilantes is paused, and the queue keeps everything meanwhile.

- `vg/llm.py`: the client (standard library): `/health`, `/tokenize`, `/v1/chat/completions` with tools,
  `chat_template_kwargs {"enable_thinking"}` (Q6), `response_format json_object`. Any failure is
  "unavailable": the job goes back to the queue, never a retry loop.
- `vg/scheduler.py`: one slot, a durable queue (a job running at a stop is queued again), P0 critical
  triage, P1 triage and the owner's questions, P2 hourly review, P3 daily deep review, P4 probe proposals,
  P5 research (not written yet); a duty cycle of 1200 LLM seconds an hour for P2..P5, which P0 and P1
  bypass. Info anomalies and dev-activity are not triaged; an anomaly that becomes more severe is.
- `vg/tools.py`: the read-only tools of §7.2 for the model (metrics, events, anomalies, man, apropos,
  sysctl_describe, src_grep, crash_summary, probe_output, list_probes): validated arguments, capped output;
  src_grep takes a fixed string, never a regex from the model, only under /usr/src, labelled "may differ
  from the running kernel"; a method that is not a declared tool cannot be called.
- `vg/worker.py`: triage builds a digest within 2000 tokens (counted with `/tokenize`), runs at most 6 tool
  rounds, parses one JSON object, replaces the model's ids, puts the source anomaly first in the evidence,
  and passes the suggestion to the verifier; rejected, one retry with the reasons, then dropped and counted
  (the hallucination KPI). Questions go to `answers/`, reviews to `reports/` (skipped without the LLM when
  nothing is open and nothing changed), at most one probe proposal a day to `outbox/probes/`, which the
  host's vigilantes-exec validates again; only the fields of §8 are copied, with our id.
- `jail/prompts/`: system (rules and the operator facts, filled from the policy), triage, ask, review,
  probes. They contain JSON, so they are filled by plain substitution, not `str.format`.
- `jail/rc.d/vigilantes_llm`: llama-server under daemon -r as `vigilantesd`, on 127.0.0.1 in the vnet.

## llama.cpp b12181, checked (R8)

No llama-server binary exists on the host yet. The flags and endpoints were checked against
`tools/server/README.md` of the exact source of the pinned port (`misc/llama-cpp` b12181, tarball fetched
on 2026-12-01, sha256 `d776f0e93d9a7ee4f2c092e7d5ab4bc0b971a890dc0606c1f6d25f272b4bc25f`, equal to the
port's distinfo). Every flag of the brief exists; the default port is 9931 (we pass 8080); `--jinja` is
already on by default. Found while reading, and applied: llama-server has built-in "server tools"
(`--tools`, file read and write for the model), `--agent` and MCP servers, all off by default; the Web UI is
on by default. The service passes none of the first, adds `--no-webui` and `--no-mmproj`, and runs under
`env -i` because `LLAMA_ARG_*` variables switch the same features on. Still VERIFY against the installed
binary's `--help` once it is built (Phase 0).

## What the real data taught

Documents of this host taken on 2026-12-01 (as an unprivileged user; kept in `../fixture-host`, outside the
repository, because they hold host details) drove the formats and two rules:

- `vmstat -z` reports huge `fail` counts for the per-CPU caches (`128 Bucket` 61 870 919, `256 Bucket`
  550 093 496, `vm pgcache`, `buffer arena-*`): they fail by design. The UMA rule looks at increases and
  leaves those zones out; counting them would raise an alarm forever.
- The bhyve listing of `collect.sh` greps `[b]hyve`, so "bhyve" is not in its command line: the first
  extractor matched on it and would never have run on real data. It now matches `/dev/vmm`.
- The NVIDIA driver logs `NVRM: Xid (PCI:0000:03:00): 79, ...`: the bus address has colons; the rule reads
  that format (a made-up line in the first test had hidden it).
- The pass over the real documents finds today: `zroot-133` 96% full (critical), swap 85% used (warning),
  USB transport errors on `da0` (advice: da0's bridge is a known fact, so later only a rise is news), and
  no ingestion error.
- `h2uefi` runs on the host: the development VMs whose restarts are `dev-activity` are `h2prova`, `h2uefi`,
  `h2radice` (the HAMMER2 bench), overridable with `--dev-vms`.

## Tests

`tests/vigilantesd_test.py` (through `tests/vigilantesd-test.sh`, as `collaudo`): 21 tests, planted faults
(pool degraded, permanent and device errors, capacity levels, fill ETA, swap, UMA, mbufs, Xid, crash dumps
with their baseline, a HAMMER2 crash loop that must stay dev-activity, another VM flapping, a new LOR pair
for a day, USB errors first seen then rising, a late document, modes, garbage documents) and the host smoke
test. `tests/verify_test.py`: 14 tests: a good suggestion, schema, every kind of evidence, sysctls (with this
host's real dumps: `vm.pmap.ept_ipat` is a tunable but not writable at runtime, `kern.ipc.maxsockbuf` the
reverse, `hw.physmem` neither), loader tunables and module lines, rc.conf variables, packages, commands,
each operator fact, R2/R11 paths, repeats with and without new evidence, man pages, missing dumps.
`tests/llm_test.py`: 16 tests against a fake llama-server, one of them the whole daemon (`vigilantesd.py
run` as a process: spool document, anomaly, triage, verified suggestion, heartbeat) (a local HTTP server with scripted replies,
tool calls included): a tool round then a verified suggestion, a hallucination rejected then withdrawn,
rejected twice and dropped, an answer that is not JSON, the model's id replaced, blind mode, the digest
budget, a question, reviews, a probe proposal that the host's vigilantes-exec then validates, the
scheduler's priorities, budget, recovery and feed, the tools.
`tests/vigilantesd-mutants.sh`: 36 mutants (10 of the core, 12 of the verifier, 14 of the LLM side), all
killed; five survived first: two showed a test that passed vacuously (it looked for anomaly keys in job
references made of ids), three needed a test for the second defense of the same rule (one survived first and showed that a new-LOR
anomaly never closed; it now lasts a day).
