#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# collect.sh -- Vigilantes host collectors (brief v5, §7.1). Read-only, base tools only.
#
# One run of one group writes one JSON document to <spool>/<group>/<epoch>.json, through a temporary file and
# rename(2), so a reader never sees a partial document. Each command of the group becomes one item:
#   {"cmd": "...", "rc": N, "libxo": <the command's own --libxo json output>}     where supported
#   {"cmd": "...", "rc": N, "text": "..."}                                       otherwise
#
# Usage: collect.sh <group> [--spool <dir>] [--stdout]
#   groups: s15 s30 s60 m15 h6 boot daily  (the interval of the brief's table)
#   --stdout  print the document instead of writing it to the spool (for tests)
#
# Never touches the HAMMER2 paths or ada2's data (only kernel counters about it); SMART only on internal
# disks (USB disks only on request: da0's bridge returned a silent short read); no pkg audit -F.
set -eu

GROUP=${1:-}
[ $# -gt 0 ] && shift
SPOOL=${VIGILANTES_SPOOL:-/var/db/vigilantes/spool}
STDOUT=0
while [ $# -gt 0 ]; do
	case "$1" in
	--spool) SPOOL=$2; shift 2 ;;
	--stdout) STDOUT=1; shift ;;
	*) echo "unknown option: $1" >&2; exit 64 ;;
	esac
done
STATE=${VIGILANTES_COLLECT_STATE:-/var/db/vigilantes/collect-state}
CATTURA=${VIGILANTES_CATTURA:-/usr/local/vigilantes/host/cattura-gpu.sh}

# ------------------------------------------------------------------ JSON helpers
jstr() {	# stdin -> one JSON string
	awk 'BEGIN { ORS = ""; printf "\"" }
	{
		gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, "\\t"); gsub(/\r/, "\\r")
		gsub(/[\001-\010\013\014\016-\037]/, "")
		if (NR > 1) printf "\\n"
		printf "%s", $0
	}
	END { printf "\"" }'
}

FIRST=1
item_sep() { if [ $FIRST = 1 ]; then FIRST=0; else printf ',\n'; fi; }

txt() {	# txt <command line...>: run, store its text output
	item_sep
	out=$( "$@" 2>&1 ) && rc=0 || rc=$?
	printf '{"cmd": %s, "rc": %s, "text": %s}' "$(printf '%s' "$*" | jstr)" "$rc" "$(printf '%s\n' "$out" | jstr)"
}

xo() {	# xo <program> <args...>: run with --libxo json first, store its JSON; text if that fails
	p=$1; shift
	out=$( "$p" --libxo json "$@" 2>/dev/null ) && rc=0 || rc=$?
	case "$out" in
	"{"*) item_sep; printf '{"cmd": %s, "rc": %s, "libxo": %s}' "$(printf '%s' "$p $*" | jstr)" "$rc" "$out" ;;
	*) txt "$p" "$@" ;;
	esac
}

new_lines() {	# new_lines <file> <key>: the lines of a growing log since the last run (by size)
	f=$1 k=$2
	[ $STDOUT = 1 ] || mkdir -p "$STATE"
	prev=$(cat "$STATE/$k.off" 2>/dev/null || echo 0)
	size=$(stat -f %z "$f" 2>/dev/null || echo 0)
	[ "$size" -lt "$prev" ] && prev=0	# rotated
	item_sep
	printf '{"cmd": %s, "rc": 0, "from": %s, "to": %s, "text": %s}' "$(printf 'new lines of %s' "$f" | jstr)" \
	    "$prev" "$size" "$(tail -c +$((prev + 1)) "$f" 2>/dev/null | head -c 262144 | jstr)"
	[ $STDOUT = 1 ] || echo "$size" >|"$STATE/$k.off"
}

# ada2 holds the HAMMER2 test VM: no Vigilantes activity on it, not even SMART queries (brief v5 §6)
EXCLUDE=${VIGILANTES_DISKS_EXCLUDE:-ada2}
internal_disks() {	# ada*, nda*: never the USB da* disks, never the excluded ones
	sysctl -n kern.disks | tr ' ' '\n' | grep -E '^(ada|nda|nvd)[0-9]+$' | grep -v -x -F -e "$(echo $EXCLUDE | tr ' ' '\n')" | sort
}

# ------------------------------------------------------------------ groups
group_s15() {
	txt sysctl vm.stats vm.loadavg kern.cp_times kstat.zfs.misc.arcstats
	txt sh -c 'sysctl -a 2>/dev/null | grep -E "^dev\.cpu\.[0-9]+\.temperature"'
	xo vmstat -i
	xo netstat -m
	txt swapinfo -k
}
group_s30() {
	new_lines /var/log/messages messages
	txt dmesg
}
group_s60() {
	txt top -b -o res 30
	txt iostat -x -d
	txt gstat -b
	txt zpool iostat -Hp
	txt netstat -i -b -n
	txt ps -ax -o pid,ppid,jid,stat,wchan,%cpu,rss,comm
	xo jls
	txt sh -c 'ls /dev/vmm 2>/dev/null; ps -ax -o pid,comm,args | grep "[b]hyve"'
	if [ -r "$CATTURA" ]; then txt sh "$CATTURA" stato; fi
}
group_m15() {
	txt zpool status -p
	txt zpool list -Hp
	txt zfs list -Hp -o name,used,avail,refer,mountpoint
	xo df -k
	xo vmstat -z
	xo netstat -s
	txt kldstat
	txt service -e
	xo sockstat -46l
	if command -v bectl >/dev/null 2>&1; then txt bectl list; fi
}
group_h6() {
	for n in $(sysctl -n kern.disks | tr ' ' '\n' | grep -E '^nvme|^nda' | sed 's/^nda/nvme/' | sort -u); do
		txt nvmecontrol logpage -p 2 "$n"
	done
	txt pciconf -lvc
	if command -v smartctl >/dev/null 2>&1; then
		for d in $(internal_disks); do txt smartctl -a -j "/dev/$d"; done
	fi
}
group_boot() {
	txt sh -c 'ls -lt /var/crash/core.txt.* 2>/dev/null | head -n 5'
	txt uname -v -K
	txt freebsd-version -kru
	txt sh -c 'k=$(sysctl -n kern.bootfile); echo "bootfile=$k sha256=$(sha256 -q "$k")"'
	txt sh -c 'sysctl -N debug.witness.watch >/dev/null 2>&1 && echo "WITNESS present" || echo "WITNESS absent"'
	txt sh -c 'zpool list -H -o name | grep -qx zroot2 && echo "zroot2 imported" || echo "zroot2 NOT imported"'
}
group_daily() {
	txt sysctl -ad
	txt sysctl -aN
	txt sysctl -aNW
	txt sysctl -aNT
	txt pkg info -a
	txt pkg audit
}

case "$GROUP" in
s15|s30|s60|m15|h6|boot|daily) ;;
*) sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;;
esac

TS=$(date +%s)
doc() {
	printf '{"collector": "%s", "epoch": %s, "host": %s, "items": [\n' "$GROUP" "$TS" "$(hostname | jstr)"
	"group_$GROUP"
	printf '\n]}\n'
}
if [ $STDOUT = 1 ]; then
	doc
else
	d="$SPOOL/$GROUP"
	mkdir -p "$d"
	doc >|"$d/.$TS.json.tmp"
	mv -f "$d/.$TS.json.tmp" "$d/$TS.json"
fi
