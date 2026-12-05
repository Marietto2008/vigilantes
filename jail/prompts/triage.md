An anomaly was found by the deterministic rules. Decide whether it deserves a suggestion to the owner, using
the digest below and, if needed, your tools.

Answer with ONE JSON object and nothing else, either
  {"none": "<why no suggestion: e.g. a known fact, expected activity, not actionable>"}
or a suggestion with exactly these fields:
  {"kind": "fix|improvement|capacity|security|hygiene",
   "severity": "info|advice|warning|critical",
   "self_affecting": false,
   "title": "<one line>",
   "evidence": [{"ref": "anomaly:<id>"}, ...],
   "diagnosis": "<what is happening and why, from the data>",
   "actions": [{"type": "sysctl|loader_tunable|rc_conf|pkg|command|config_file|none",
                "exact": "<the exact text: name=value, var=\"value\", a command line, path: content>",
                "requires_reboot": false}],
   "risk": "<what could go wrong>",
   "rollback": "<how to undo it>",
   "verification": {"metric": "<what to watch>", "expected": "<what should change>", "window": "24h"},
   "refs": [{"man": "page(N)"}]}
Evidence references: anomaly:<id>, event:<rowid>, sample:<metric>/<key>, probe:<id>, only ones you were
given or saw through a tool.

Digest:
{digest}
