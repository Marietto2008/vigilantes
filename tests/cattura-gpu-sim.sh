#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# cattura-gpu-sim.sh -- tests of host/cattura-gpu.sh v2 with fake system commands.
#
# Nothing real is touched: pciconf, devctl, kldstat, kldload, kldunload, sysctl, kenv, pkg, fuser, procstat,
# ps, id, uname, usbconfig and dmesg are shell scripts in a temporary directory placed first in PATH; the
# card's state (driver of each function, module loaded, nvidia's parent) lives in files there. The state file
# and the lock of cattura-gpu.sh are moved there too (CATTURA_GPU_STATO, CATTURA_GPU_LUCCHETTO). Runs as a
# normal user. Exit 0 if every case gives the expected exit code and output.
#
# Usage: sh tests/cattura-gpu-sim.sh
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=${CATTURA_SIM_SCRIPT:-$QUI/host/cattura-gpu.sh}   # la controprova lo punta alla v1
T=$(mktemp -d -t cattura-sim)
F=$T/bin
S=$T/stato
mkdir -p "$F" "$S"

# ---------------------------------------------------------------- fake commands
fake() { cat >"$F/$1"; chmod +x "$F/$1"; }

fake pciconf <<'FINEFAKE'
#!/bin/sh
S=${SIM_S:?}
riga() { printf '%s@pci0:4:0:%s:\tclass=%s rev=0xa1 hdr=0x00 vendor=0x10de device=%s\n' "$(cat $S/f$1)" "$1" "$2" "$3"; }
case "$1" in
-l) riga 0 0x030000 0x1e04; riga 1 0x040300 0x10f7; riga 2 0x0c0330 0x1ad6; riga 3 0x0c8000 0x1ad7 ;;
-lv) riga 0 0x030000 0x1e04; echo "    device     = 'TU102 [GeForce RTX 2080 Ti]'" ;;
esac
FINEFAKE

fake devctl <<'FINEFAKE'
#!/bin/sh
S=${SIM_S:?}
echo "devctl $*" >>$S/log
# devctl set driver -f pci0:4:0:N DRIVER  |  devctl clear driver -f pci0:4:0:N
n=${4##*:}
case "$1 $5" in
"set vgapci")
	[ "${SIM_DEVCTL_BUSY:-0}" = 1 ] && { echo "devctl: Failed to set driver: Device busy" >&2; exit 1; }
	echo "vgapci$n" >$S/f$n
	[ "$(cat $S/modulo)" = 1 ] && echo "vgapci$n" >$S/nvparent
	exit 0 ;;
"set ppt")
	[ "${SIM_MODESET:-0}" = 1 ] && [ "$n" = 0 ] && [ -s $S/nvparent ] && { echo "devctl: Failed to set driver: Device busy" >&2; exit 1; }
	echo "ppt$((n + 2))" >$S/f$n
	[ "$n" = 0 ] && : >$S/nvparent
	exit 0 ;;
esac
[ "$1" = clear ] && echo "none$n" >$S/f$n
exit 0
FINEFAKE

fake kldstat <<'FINEFAKE'
#!/bin/sh
[ "$(cat ${SIM_S:?}/modulo)" = 1 ]
FINEFAKE

fake kldload <<'FINEFAKE'
#!/bin/sh
S=${SIM_S:?}
echo "kldload $*" >>$S/log
[ "${SIM_KLDLOAD_RIFIUTA:-0}" = 1 ] && { echo "kldload: can't load nvidia: Exec format error" >&2; exit 1; }
echo 1 >$S/modulo
echo "Loaded nvidia, id=9"
FINEFAKE

fake kldunload <<'FINEFAKE'
#!/bin/sh
S=${SIM_S:?}
echo "kldunload $*" >>$S/log
echo 0 >$S/modulo
: >$S/nvparent
FINEFAKE

fake sysctl <<'FINEFAKE'
#!/bin/sh
S=${SIM_S:?}
case "$1 $2" in
"-N dev.nvidia") [ -s $S/nvparent ] && echo "dev.nvidia.0.%parent"; exit 0 ;;
"-n dev.nvidia.0.%parent") cat $S/nvparent ;;
"-n hw.nvidia.version") echo "NVIDIA UNIX x86_64 Kernel Module  620.73.04  Fri Nov 21 2026" ;;
"-n kern.module_path") echo "$S/kernel;$S/modules" ;;
"-N dev.usbus") exit 0 ;;
*) exit 1 ;;
esac
FINEFAKE

fake kenv <<'FINEFAKE'
#!/bin/sh
# like the real kenv -q: 255 for an unset variable
[ "$2" = pptdevs ] && { echo "4/0/0 4/0/1 4/0/2 4/0/3"; exit 0; }
exit 255
FINEFAKE

fake pkg <<'FINEFAKE'
#!/bin/sh
[ "$1 $2" = "which -q" ] && { echo "${SIM_PKG:-nvidia-kmod-620.73.04.1600031}"; exit 0; }
exit 1
FINEFAKE

fake fuser <<'FINEFAKE'
#!/bin/sh
# PIDs on stdout, names on stderr, like the real fuser
[ -n "${SIM_FUSER:-}" ] && printf ' %s' $SIM_FUSER
echo
FINEFAKE

fake procstat <<'FINEFAKE'
#!/bin/sh
echo "  PID COMM                FD T V FLAGS    REF  OFFSET PRO NAME"
echo "  186 adjkerntz            0 v c rw------   3       0 -   /dev/null"
[ -n "${SIM_PROCSTAT:-}" ] && printf '%s\n' "$SIM_PROCSTAT"
exit 0
FINEFAKE

fake ps <<'FINEFAKE'
#!/bin/sh
case "$*" in
"-ax -o pid= -o args=")
	echo "    1 /sbin/init"
	echo "85330 bhyve: h2prova (bhyve)"
	[ -n "${SIM_QEMU:-}" ] && echo "4242 /usr/local/bin/qemu-system-x86_64 -device vfio-pci,host=$SIM_QEMU"
	exit 0 ;;
esac
# ps -o pid= -o comm= -p 1,2,3
for p in $(echo "$6" | tr ',' ' '); do echo "$p fakeproc$p"; done
FINEFAKE

fake id <<'FINEFAKE'
#!/bin/sh
echo 0
FINEFAKE

fake uname <<'FINEFAKE'
#!/bin/sh
case "$1" in
-s) echo FreeBSD ;;
-K) echo "${SIM_K:-1600031}" ;;
-r) echo 16.0-CURRENT ;;
esac
FINEFAKE

fake usbconfig <<'FINEFAKE'
#!/bin/sh
exit 0
FINEFAKE

fake dmesg <<'FINEFAKE'
#!/bin/sh
echo "nvidia0: <NVIDIA GeForce RTX 2080 Ti> on vgapci0"
FINEFAKE

# ---------------------------------------------------------------- cases
iniz() {	# card on ppt, module not loaded, nvidia.ko present
	for n in 0 1 2 3; do echo "ppt$((n + 2))" >$S/f$n; done
	echo 0 >$S/modulo
	: >$S/nvparent
	: >$S/log
	[ -e $T/cattura.stato ] && : >| $T/cattura.stato
	mkdir -p $S/lib64
	mkdir -p $S/modules
	: >$S/modules/nvidia.ko
}

PASS=0
FAIL=0
caso() {	# caso <name> <expected rc> <expected text or -> -- <VAR=value ...> -- <args...>
	nome=$1 atteso=$2 testo=$3
	shift 3
	shift	# the first --
	out=$(
		export PATH="$F:/usr/bin:/bin" SIM_S="$S" CATTURA_GPU_STATO="$T/cattura.stato" \
		    CATTURA_GPU_LUCCHETTO="$T/cattura.lock" NVIDIA_LIB64_DIR="$S/lib64"
		while [ "$1" != -- ]; do export "$1"; shift; done
		shift
		/bin/sh "$SCRIPT" "$@" 2>&1
	) && rc=0 || rc=$?
	ok=1
	[ "$rc" = "$atteso" ] || ok=0
	if [ "$testo" != - ]; then
		printf '%s\n' "$out" | grep -q -- "$testo" || ok=0
	fi
	if [ $ok = 1 ]; then
		PASS=$((PASS + 1)); printf 'PASS  %-46s rc=%s\n' "$nome" "$rc"
	else
		FAIL=$((FAIL + 1)); printf 'FAIL  %-46s rc=%s (expected %s, text "%s")\n' "$nome" "$rc" "$atteso" "$testo"
		printf '%s\n' "$out" | sed 's/^/      | /'
	fi
}

iniz; caso "usage: no arguments" 64 - -- -- --
iniz; caso "usage: unknown option" 64 "opzione sconosciuta" -- -- stato --boh
iniz; caso "stato without pptdevs2/3 (kenv 255)" 0 "Librerie Linux" -- -- stato
iniz; caso "host: kmod built for 1600031, kernel 1600028" 3 "rifiuterebbe" -- SIM_K=1600028 -- host
iniz; caso "host: kldload refused" 3 "rifiuta nvidia.ko" -- SIM_PKG=nvidia-kmod-620 SIM_KLDLOAD_RIFIUTA=1 -- host
iniz; caso "host: qemu names the card" 2 "nominata da una VM" -- SIM_QEMU=pci0:4:0:0 -- host
iniz; caso "host: card assigned to a bhyve VM (EBUSY)" 2 "assegnata a una VM" -- SIM_DEVCTL_BUSY=1 -- host
iniz; caso "host: free card" 0 "e' dell'host come nvidia0" -- -- host
caso "host: already the host's" 0 "gia' dell'host" -- -- host
caso "vm: fuser sees a process" 2 "fakeproc777" -- SIM_FUSER=777 -- vm
caso "vm: only procstat sees it (noble devfs)" 2 "fakeproc888" -- "SIM_PROCSTAT=  888 python3.12  5 v c rw------  1  0 -  /mnt/da0p2/Backup/compat/noble/dev/nvidia0" -- vm
caso "vm: procstat, other device (not ours)" 0 "e' a ppt" -- "SIM_PROCSTAT=  889 cat  5 v c rw------  1  0 -  /dev/nvidia-foo" -- vm
iniz; caso "host then lock held by another caller" 0 - -- -- host
lockf -k -t 0 $T/cattura.lock sleep 4 &
sleep 1
caso "vm: lock held elsewhere, wait 1 s" 2 "lucchetto" -- CATTURA_GPU_ATTESA=1 -- vm
wait
caso "vm: lock free again" 0 "e' a ppt" -- CATTURA_GPU_ATTESA=1 -- vm
grep -q 'kldunload -i 9' $S/log && echo "      (module loaded by host was unloaded by vm)"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
echo "(temporary files left in $T)"
[ "$FAIL" -eq 0 ]
