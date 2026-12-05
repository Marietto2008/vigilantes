# The database directory: who writes what (2026-12-01)

The `db` dataset (`vigilantes_db` in `rc.conf.d/vigilantes`, today `/mnt/zroot2/vigilantes/db`) is the
only place where the host side and the jail side meet. Every document is written to a temporary name and
renamed, so a reader never sees half of it. Nothing in it is ever deleted by the host scripts: state files
are rewritten in place.

| Path | Written by | Content |
|---|---|---|
| `.vigilantes-db` | `install.sh` | mark: the dataset is mounted (an empty mountpoint has none) |
| `heartbeat` | vigilantesd, every 30 s | epoch |
| `gpu_wedged` | vigilantesd | epoch of the last GPU wedge seen, `0` when none |
| `state/mode` | `vigilantes mode` | `talk` or `silent`; absent until the owner chooses |
| `state/paused` | `vigilantes pause/resume` | `1` or `0` |
| `suggestions/<id>.json` | vigilantesd | a suggestion, schema of brief §9, already verified |
| `suggestions/<id>.md` | vigilantesd | the same for a human; first line `# <severity> <kind>: <title>` |
| `decisions/<id>.json` | `vigilantes accept/reject` | `{"id", "decision": "accept"|"reject", "reason", "epoch"}` |
| `applied/<id>.json` | `vigilantes applied` | `{"id", "epoch"}`: the before/after check starts |
| `facts/<epoch>.<n>.json` | `vigilantes note` | `{"epoch", "fact"}`: an operator fact for the verifier |
| `questions/<qid>.json` | `vigilantes ask` | `{"id", "epoch", "question"}`, `qid` = `q-<epoch>-<n>` |
| `answers/<qid>.md` | vigilantesd | the answer |
| `notices/<epoch>.<n>.json` | supervisor, vigilantesd | `{"epoch", "level", "source", "text"}` |
| `outbox/probes/<id>.json` | vigilantesd | probe proposals for `vigilantes-exec` (§8) |
| `probes/{active,pending,rejected,retired,approved,last}/` | `vigilantes-exec` | the probe lifecycle |
| `spool/<collector>/<epoch>.json`, `spool/probes/<id>/` | `collect.sh`, `vigilantes-exec` | observations |

Levels and severities, from low to high: `info`, `advice`, `warning`, `critical`.
