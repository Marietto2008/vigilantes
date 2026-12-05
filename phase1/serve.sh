#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# serve.sh -- Phase 1: run one command against a llama-server of its own for a model, in the runtime jail (as
# vigilantesd, on the cpuset of Vigilantes, port 8091, the production flags), then stop it. The files named after
# -- are copied into the jail's /tmp first; the command runs in the jail as vigilantesd.
#
# Usage: serve.sh <model> <ctx> <kv> <file ...> -- <command ...>      (root)
#   e.g. serve.sh Bonsai-27B-Q1_0.gguf 32768 q8_0 phase1/q4-tools.py phase1/q4-scenarios.json -- \
#        python3 /tmp/q4-tools.py --scenarios /tmp/q4-scenarios.json --thinking off
set -eu
MODEL=${1:?model}; CTX=${2:?ctx}; KV=${3:?kv}; shift 3
JAIL=${VIGILANTES_JAIL:-vigilantes}
CPUS=${VIGILANTES_CPUS:-14-15}
GPULOCK=${VIGILANTES_PHASE1_GPULOCK:-/var/run/vigilantes/phase1-gpu.lock}	# one model on the card at a time
PORT=${SERVE_PORT:-8091}
J="jexec -U vigilantesd $JAIL env -i PATH=/usr/bin:/bin:/usr/local/bin HOME=/nonexistent"
[ "$(id -u)" = 0 ] || { echo "serve: root only" >&2; exit 1; }
if [ -z "${SERVE_LOCKED:-}" ]; then
	mkdir -p "$(dirname "$GPULOCK")"
	SERVE_LOCKED=1 exec lockf -k "$GPULOCK" /bin/sh "$0" "$MODEL" "$CTX" "$KV" "$@"
fi
jid=$(jls -j "$JAIL" jid) || { echo "serve: the jail $JAIL is not running" >&2; exit 1; }
# only the service's llama-server (port 8080) is in the way; the Phase 1 ones take turns through $GPULOCK
if pgrep -j "$jid" -f -- "--port 8080" > /dev/null; then
	echo "serve: a llama-server runs in $JAIL: vigilantes-gpu yield first" >&2; exit 1
fi
while [ $# -gt 0 ] && [ "$1" != -- ]; do
	jexec "$JAIL" /bin/sh -c "cat > /tmp/$(basename "$1")" < "$1"
	shift
done
[ "${1:-}" = -- ] && shift
cpuset -l "$CPUS" $J /bin/sh -c "exec /usr/local/bin/llama-server -m /var/db/models/$MODEL -ngl 99 -c $CTX -fa on \
    -ctk $KV -ctv $KV -np 1 -t 2 -tb 2 --jinja --metrics --no-webui --no-mmproj --host 127.0.0.1 --port $PORT \
    > /tmp/serve-$PORT.log 2>&1" &
n=0
until jexec "$JAIL" fetch -q -o - "http://127.0.0.1:$PORT/health" 2>/dev/null | grep -q '"ok"'; do
	n=$((n + 1)); [ $n -lt 300 ] || { echo "serve: llama-server did not come up" >&2; exit 1; }
	pgrep -j "$jid" -f -- "--port $PORT" > /dev/null || { echo "serve: llama-server ended" >&2; exit 1; }
	sleep 2
done
rc=0
cpuset -l "$CPUS" $J "$@" || rc=$?
pkill -j "$jid" -f -- "--port $PORT" || true
n=0
while pgrep -j "$jid" -f -- "--port $PORT" > /dev/null && [ $n -lt 60 ]; do sleep 1; n=$((n + 1)); done
exit $rc
