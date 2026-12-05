#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# run-gpu.sh -- Phase 1, the GPU chain: for each model Q3 (speed), Q4 (tools, thinking as in production), Q5 with
# thinking off and on (Q6), each through serve.sh (its own llama-server, 32K context, q8_0 KV: the production
# settings) and so under the GPU lock, released between tests. On VIGILANTES_CPUS (default 12-13: the owner's choice,
# beside the CPU half of Q2 on 14-15). Results into the output directory (they hold host data: outside the repo).
#
# Usage: run-gpu.sh <output directory with q5-tasks.json> <model ...>      (root)
set -u
R=$(cd "$(dirname "$0")/.." && pwd)
F=${1:?output directory}; shift
JT=${VIGILANTES_JAILTMP:-/mnt/zroot2/vigilantes/jail/vigilantes/tmp}
export VIGILANTES_CPUS=${VIGILANTES_CPUS:-12-13}
say() { echo "$(date '+%F %T') $*"; }
for m in "$@"; do
	k=${m%.gguf}
	say "== $m"
	sh "$R/phase1/q3-speed.sh" "$m" > "$F/q3-$k.csv" 2>&1; say "Q3 rc=$?"
	sh "$R/phase1/serve.sh" "$m" 32768 q8_0 "$R/phase1/q4-tools.py" "$R/phase1/q4-scenarios.json" -- \
	    python3 /tmp/q4-tools.py --scenarios /tmp/q4-scenarios.json --out "/tmp/q4-$k.json" > "$F/q4-$k.out" 2>&1
	say "Q4 rc=$? $(tail -1 "$F/q4-$k.out" | cut -c1-200)"
	for th in off on; do
		sh "$R/phase1/serve.sh" "$m" 32768 q8_0 "$R/phase1/q5-run.py" "$F/q5-tasks.json" -- \
		    python3 /tmp/q5-run.py --tasks /tmp/q5-tasks.json --thinking "$th" --out "/tmp/q5-$k-$th.json" \
		    > "$F/q5-$k-$th.out" 2>&1
		say "Q5 thinking $th rc=$? $(tail -1 "$F/q5-$k-$th.out" | cut -c1-250)"
	done
	cp "$JT/q4-$k.json" "$JT/q5-$k-off.json" "$JT/q5-$k-on.json" "$F/" 2>/dev/null || say "copy of the JSON results failed"
done
say "fine"
