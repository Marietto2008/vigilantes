#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# q1-fit.sh -- Phase 1, Q1 (brief v5, §11): for each context size and KV cache type, a llama-server of its own in
# the runtime jail (as vigilantesd, on the cpuset of Vigilantes, port 8091), waited until /health answers or the
# process ends; then VRAM used and total (nvidia-smi), the headroom, and the host RSS of llama-server.
# A configuration passes with at least 300 MB of VRAM headroom. One CSV line per configuration on stdout.
# The service's llama-server must be stopped first (vigilantes-gpu yield): the card is measured alone.
#
# Usage: q1-fit.sh <model file in /var/db/models> [ctx list] [kv list]      (root)
#        defaults: ctx "16384 32768 65536 102400", kv "f16 q8_0 q4_0"
set -eu
MODEL=${1:?model}
CTXS=${2:-16384 32768 65536 102400}
KVS=${3:-f16 q8_0 q4_0}
JAIL=${VIGILANTES_JAIL:-vigilantes}
CPUS=${VIGILANTES_CPUS:-14-15}
GPULOCK=${VIGILANTES_PHASE1_GPULOCK:-/var/run/vigilantes/phase1-gpu.lock}	# one model on the card at a time
PORT=${Q1_PORT:-8091}
WAIT_S=${Q1_WAIT_S:-600}
HEADROOM_MB=300
J="jexec -U vigilantesd $JAIL env -i PATH=/usr/bin:/bin:/usr/local/bin HOME=/nonexistent"

[ "$(id -u)" = 0 ] || { echo "q1-fit: root only" >&2; exit 1; }
jid=$(jls -j "$JAIL" jid) || { echo "q1-fit: the jail $JAIL is not running" >&2; exit 1; }
# only the service's llama-server (port 8080) is in the way; the Phase 1 ones take turns through $GPULOCK
if pgrep -j "$jid" -f -- "--port 8080" > /dev/null; then
	echo "q1-fit: a llama-server already runs in $JAIL: vigilantes-gpu yield first" >&2; exit 1
fi
smi() { $J nvidia-smi --query-gpu="$1" --format=csv,noheader,nounits | tr -d ' '; }
total=$(smi memory.total)
base=$(smi memory.used)
echo "model,ctx,kv,result,vram_used_mib,vram_total_mib,headroom_mib,model_vram_mib,host_rss_mib,load_s"
for ctx in $CTXS; do
	for kv in $KVS; do
		log=/tmp/q1-$ctx-$kv.log
		t0=$(date +%s)
		cpuset -l "$CPUS" $J /bin/sh -c "exec /usr/local/bin/llama-server -m /var/db/models/$MODEL -ngl 99 -c $ctx -fa on \
		    -ctk $kv -ctv $kv -np 1 -t 2 -tb 2 --no-webui --no-mmproj --host 127.0.0.1 --port $PORT > $log 2>&1" &
		result=fail
		while [ $(( $(date +%s) - t0 )) -lt "$WAIT_S" ]; do
			if jexec "$JAIL" fetch -q -o - "http://127.0.0.1:$PORT/health" 2>/dev/null | grep -q '"ok"'; then
				result=loaded; break
			fi
			pgrep -j "$jid" -x llama-server > /dev/null || break
			sleep 2
		done
		load_s=$(( $(date +%s) - t0 ))
		used=$(smi memory.used)
		pid=$(pgrep -j "$jid" -x llama-server | head -1 || true)
		rss=0
		[ -n "$pid" ] && rss=$(( $(ps -o rss= -p "$pid" | tr -d ' ') / 1024 ))
		head=$(( total - used ))
		if [ "$result" = loaded ] && [ "$head" -lt "$HEADROOM_MB" ]; then result=tight; fi
		[ "$result" = loaded ] && result=pass
		echo "$MODEL,$ctx,$kv,$result,$used,$total,$head,$(( used - base )),$rss,$load_s"
		[ -n "$pid" ] && kill "$pid" 2>/dev/null || true
		n=0
		while pgrep -j "$jid" -x llama-server > /dev/null && [ $n -lt 60 ]; do sleep 1; n=$((n + 1)); done
		wait 2>/dev/null || true
	done
done
