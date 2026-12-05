#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# c11-kbuild.sh -- Phase 2, C11 (brief v5, §11): a kernel build with Vigilantes on must be at most 5% slower than
# with Vigilantes off. Run as root on the host; one call = one build in a new directory, so the runs can be
# alternated (off, on, off, on).
#
#   sh c11-kbuild.sh warmup|off|on <n>
#
# The build: GENERIC with its modules from the source tree of the host, configured with config -d into
# $FASE2/c11-<n>-<mode> (nothing is written into the source tree, nothing is installed), make -j$JOBS with the
# host's compiler and /dev/null as make.conf and src.conf (no ccache). Elapsed time into $FASE2/c11.csv.
# C11_SRC and C11_OBJ move the source tree and the build directories, e.g. onto a tmpfs: on this host the
# source and obj trees sit on one 87%-full disk with a 2 GB ARC, and a build there waits on the disk, not the CPU.
set -eu
F=${FASE2:-/mnt/linuxulator2/vm/Vigilantes/fase2}
SRC=${C11_SRC:-/usr/src}
JOBS=${C11_JOBS:-16}
L=$F/caos.log
CHAOS=$(dirname "$(readlink -f "$0")")/phase2.sh
say() { echo "$(date '+%F %T') $*" | tee -a "$L"; }
mode=${1:?warmup|off|on}; n=${2:?run number}
case "$mode" in
off)
	service vigilantes stop >/dev/null 2>&1 || true
	t=$(date +%s)
	while jls -j vigilantes jid >/dev/null 2>&1 || jls -j vgsbx jid >/dev/null 2>&1; do
		[ $(( $(date +%s) - t )) -lt 600 ] || { say "C11 run $n: the jails did not stop in 600 s"; exit 1; }
		sleep 2
	done
	say "C11 run $n: Vigilantes stopped in $(( $(date +%s) - t )) s" ;;
on|warmup)
	service vigilantes start >/dev/null 2>&1 || true
	t=$(date +%s)
	until sh "$CHAOS" stato | grep -q 'health=ok .*watchdog  ok'; do
		[ $(( $(date +%s) - t )) -lt 600 ] || { say "C11 run $n: Vigilantes not up after 600 s"; exit 1; }
		sleep 10
	done ;;
*) echo "warmup|off|on <n>"; exit 2 ;;
esac
D=${C11_OBJ:-$F}/c11-$n-$mode
mkdir -p "$D"
(cd "$SRC/sys/amd64/conf" && config -d "$D" GENERIC) > "$D/config.log" 2>&1
say "C11 run $n ($mode): build starts, load $(sysctl -n vm.loadavg)"
t0=$(date +%s)
rc=0
env __MAKE_CONF=/dev/null SRCCONF=/dev/null /usr/bin/time -l make -C "$D" -j"$JOBS" > "$D/build.log" 2>&1 || rc=$?
t1=$(date +%s)
say "C11 run $n ($mode): rc=$rc, $((t1 - t0)) s, load $(sysctl -n vm.loadavg)"
[ -s "$F/c11.csv" ] || echo "run,mode,seconds,rc" > "$F/c11.csv"
echo "$n,$mode,$((t1 - t0)),$rc" >> "$F/c11.csv"
[ "$rc" = 0 ]
