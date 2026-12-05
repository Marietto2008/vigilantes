#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# allowlist-unprivileged.sh -- runs one representative argv of every "none" command of host/policy/allowlist
# as the calling user, with env -i, and prints rc, bytes and the first line of stderr: does each probe work
# without privileges? (brief v5, §8: "verify that it works as vgprobe"). Read-only commands only; run it as an
# unprivileged user without groups (collaudo now, vgprobe once it exists).
#
# Usage: sh tests/allowlist-unprivileged.sh
set -u
P=/sbin:/bin:/usr/sbin:/usr/bin

try() {
	out=$(env -i PATH=$P timeout 10 "$@" 2>/tmp/allowlist-unpriv.$$.err); rc=$?
	err=$(head -n 1 /tmp/allowlist-unpriv.$$.err)
	printf '%-3s %7s  %s\n' "$rc" "$(printf '%s' "$out" | wc -c | tr -d ' ')" "$*${err:+   [stderr: $err]}"
}

try /sbin/sysctl -n kstat.zfs.misc.arcstats.size vm.loadavg
try /usr/bin/vmstat -z
try /usr/bin/vmstat -i
try /usr/sbin/iostat -x -c 1
try /usr/bin/netstat -m
try /usr/bin/netstat -i -b -n
try /usr/bin/sockstat -46l
try /bin/ps -axo pid,user,rss,comm
try /usr/bin/top -b -o res 10
try /usr/sbin/swapinfo -k
try /bin/df -k /
try /usr/bin/uptime
try /usr/bin/uname -a
try /bin/freebsd-version -kru
try /sbin/kldstat -v
try /sbin/dmesg -a
try /usr/sbin/gstat -b -I 1s
try /usr/sbin/devinfo -rv
try /usr/sbin/jls -n
try /usr/bin/procstat -a
try /usr/sbin/pciconf -lv
try /sbin/zpool status -p
try /sbin/zpool list -Hp
try /sbin/zpool iostat -Hp
try /sbin/zpool get -Hp health zroot2
try /sbin/zfs list -Hp -o name,used,avail
try /sbin/zfs get -Hp used zroot2
try /sbin/bectl list
