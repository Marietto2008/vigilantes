#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# q2-parity.sh -- Phase 1, Q2 (brief v5, §11): backend parity. llama-perplexity on about 4K tokens of this host's
# man pages, -ngl 99 (Vulkan) against -ngl 0 (CPU), both in the runtime jail as vigilantesd on the cpuset of
# Vigilantes (the CPU run on CPUs 14-15 only: the owner's choice, 2026-12-03). A relative difference above 1%,
# or an absurd perplexity (not finite, or above 1000), is a fail. The corpus is made here from man(1) output and
# copied into the jail's /tmp (tmpfs).
#
# Usage: q2-parity.sh <model file in /var/db/models> [corpus file]      (root)
# Output: one CSV line on stdout; the two llama-perplexity logs in the jail's /tmp.
set -eu
MODEL=${1:?model}
CORPUS=${2:-}
JAIL=${VIGILANTES_JAIL:-vigilantes}
CPUS=${VIGILANTES_CPUS:-14-15}
GPULOCK=${VIGILANTES_PHASE1_GPULOCK:-/var/run/vigilantes/phase1-gpu.lock}	# one model on the card at a time
# 4 chunks of 512 tokens (~2000 tokens): one pass of 4 sequences. On CPUs 14-15 a pass of a 27B model takes ~3.8 h,
# so the whole ~4.6K corpus (3 passes) took ~11.5 h per model; the owner chose the shorter corpus (2026-12-03).
# The GPU and the CPU runs use the same chunks. Q2_CHUNKS=-1: the whole corpus.
CHUNKS=${Q2_CHUNKS:-4}
J="jexec -U vigilantesd $JAIL env -i PATH=/usr/bin:/bin:/usr/local/bin HOME=/nonexistent"

[ "$(id -u)" = 0 ] || { echo "q2-parity: root only" >&2; exit 1; }
jid=$(jls -j "$JAIL" jid) || { echo "q2-parity: the jail $JAIL is not running" >&2; exit 1; }
# only the service's llama-server (port 8080) is in the way; the Phase 1 ones take turns through $GPULOCK
if pgrep -j "$jid" -f -- "--port 8080" > /dev/null; then
	echo "q2-parity: a llama-server runs in $JAIL: vigilantes-gpu yield first" >&2; exit 1
fi
if [ -z "$CORPUS" ]; then
	CORPUS=$(mktemp -t q2corpus)
	for p in zpool.8 zfs.8 vmstat.8 netstat.1 jail.8 bhyve.8 devfs.8 pkg.8 sysctl.8 top.1; do
		MANWIDTH=100 man "${p%.*}" 2>/dev/null | col -b || true
	done | head -c 17000 > "$CORPUS"
fi
jexec "$JAIL" /bin/sh -c 'cat > /tmp/q2-corpus.txt' < "$CORPUS"
ppl() {	# ppl <log> <options...>: the final estimate
	log=$1; shift
	$LOCKCMD cpuset -l "$CPUS" $J /usr/local/bin/llama-perplexity -m "/var/db/models/$MODEL" -f /tmp/q2-corpus.txt \
	    -c 512 -t 2 -fa on --chunks "$CHUNKS" "$@" > /dev/null 2> "$log.host" || true
	jexec "$JAIL" /bin/sh -c "cat > /tmp/$(basename "$log")" < "$log.host"
	sed -n 's/.*Final estimate: PPL = \([0-9.]*\).*/\1/p' "$log.host" | tail -1
}
# the CPU run with no device at all: -ngl 0 alone still offloads the big matrix products to the GPU
# (--op-offload is on by default), and the first run of this script compared the GPU with itself (2026-12-03)
t0=$(date +%s); g=$(LOCKCMD="lockf -k $GPULOCK" ppl /tmp/q2-$MODEL-gpu.log -ngl 99); tg=$(( $(date +%s) - t0 ))
t0=$(date +%s); c=$(LOCKCMD= ppl /tmp/q2-$MODEL-cpu.log -ngl 0 -dev none --no-op-offload); tc=$(( $(date +%s) - t0 ))
verdict=$(awk -v g="$g" -v c="$c" 'BEGIN {
	if (g == "" || c == "" || g + 0 <= 0 || c + 0 <= 0 || g + 0 > 1000 || c + 0 > 1000) { print "fail,absurd"; exit }
	d = (g - c) / c * 100; if (d < 0) d = -d
	printf "%s,%.3f%%\n", (d > 1 ? "fail" : "pass"), d }')
echo "model,ppl_gpu,ppl_cpu,result,diff,gpu_s,cpu_s,corpus_bytes,chunks"
echo "$MODEL,$g,$c,$verdict,$tg,$tc,$(wc -c < "$CORPUS" | tr -d ' '),$CHUNKS"
