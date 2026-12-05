#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# q3-speed.sh -- Phase 1, Q3 (brief v5, §11): speed. llama-bench pp512 and tg128 at depth 0, 8K and 32K (flash
# attention, all layers on the GPU, 2 threads), in the runtime jail as vigilantesd on the cpuset of Vigilantes.
# The end-to-end latency of a 6K-token digest is measured by q3-digest.sh against a running llama-server.
#
# Usage: q3-speed.sh <model file in /var/db/models> [kv type, default q8_0]      (root)
# Output: llama-bench's CSV on stdout.
set -eu
MODEL=${1:?model}
KV=${2:-q8_0}
JAIL=${VIGILANTES_JAIL:-vigilantes}
CPUS=${VIGILANTES_CPUS:-14-15}
GPULOCK=${VIGILANTES_PHASE1_GPULOCK:-/var/run/vigilantes/phase1-gpu.lock}	# one model on the card at a time
J="jexec -U vigilantesd $JAIL env -i PATH=/usr/bin:/bin:/usr/local/bin HOME=/nonexistent"

[ "$(id -u)" = 0 ] || { echo "q3-speed: root only" >&2; exit 1; }
jid=$(jls -j "$JAIL" jid) || { echo "q3-speed: the jail $JAIL is not running" >&2; exit 1; }
# only the service's llama-server (port 8080) is in the way; the Phase 1 ones take turns through $GPULOCK
if pgrep -j "$jid" -f -- "--port 8080" > /dev/null; then
	echo "q3-speed: a llama-server runs in $JAIL: vigilantes-gpu yield first" >&2; exit 1
fi
lockf -k "$GPULOCK" cpuset -l "$CPUS" $J /usr/local/bin/llama-bench -m "/var/db/models/$MODEL" -ngl 99 -fa 1 -t 2 \
    -ctk "$KV" -ctv "$KV" -p 512 -n 128 -d 0,8192,32768 -r 3 -o csv 2>/dev/null
