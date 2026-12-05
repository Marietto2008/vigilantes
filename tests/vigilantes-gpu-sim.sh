#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# vigilantes-gpu-sim.sh -- tests of host/vigilantes-gpu with a fake cattura-gpu.sh, a fake llama-server
# service and fake system commands (sysctl, uname, sha256, jls, pgrep, ps, procstat, fuser) first in PATH.
# State, identity file and log in a temporary directory. Runs as a normal user; touches nothing real.
#
# Usage: sh tests/vigilantes-gpu-sim.sh
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
GPU=${VIGILANTES_SIM_SCRIPT:-$QUI/host/vigilantes-gpu}
T=$(mktemp -d -t vgpu-sim)
F=$T/bin
S=$T/sim
mkdir -p "$F" "$S" "$T/run"

fake() { cat >"$F/$1"; chmod +x "$F/$1"; }

# fake cattura-gpu.sh: rc and message from the environment; every call is logged
cat >"$S/cattura.sh" <<'FINEFAKE'
#!/bin/sh
echo "cattura $*" >>${SIM_S:?}/log
case "$1" in
host) [ -n "${SIM_HOST_MSG:-}" ] && echo "$SIM_HOST_MSG"; exit "${SIM_HOST_RC:-0}" ;;
vm) exit "${SIM_VM_RC:-0}" ;;
esac
FINEFAKE
# fake kldload: every call is logged; SIM_KLD_RC makes it fail
cat >"$S/kldload" <<'FINEFAKE'
#!/bin/sh
echo "kldload $*" >>"$SIM_S/log"
exit "${SIM_KLD_RC:-0}"
FINEFAKE
chmod +x "$S/kldload"
# fake llama-server service: a flag file
cat >"$S/llm" <<'FINEFAKE'
#!/bin/sh
echo "llm $1" >>${SIM_S:?}/log
case "$1" in start) echo 1 >$SIM_S/llama ;; stop) echo 0 >$SIM_S/llama ;; esac
FINEFAKE
chmod +x "$S/cattura.sh" "$S/llm"

fake sysctl <<'FINEFAKE'
#!/bin/sh
[ "$*" = "-n kern.bootfile" ] && echo /boot/kernel/kernel
FINEFAKE
fake uname <<'FINEFAKE'
#!/bin/sh
case "$1" in -v) echo "FreeBSD 16.0-CURRENT #0 sim" ;; -K) echo 1600028 ;; esac
FINEFAKE
fake sha256 <<'FINEFAKE'
#!/bin/sh
echo "${SIM_SHA:-aaaa}"
FINEFAKE
fake jls <<'FINEFAKE'
#!/bin/sh
# jls -j <jid|name> <param>: the Vigilantes jail is jid 7, named vigilantes
case "$2 $3" in
"vigilantes jid") echo 7 ;;
"7 name") echo vigilantes ;;
*) echo "jls: jail \"$2\" not found" >&2; exit 1 ;;
esac
FINEFAKE
fake pgrep <<'FINEFAKE'
#!/bin/sh
# pgrep -j 7 -x llama-server
[ "$(cat ${SIM_S:?}/llama 2>/dev/null)" = 1 ]
FINEFAKE
fake ps <<'FINEFAKE'
#!/bin/sh
# ps -o jid= -p P | ps -o comm= -p P ; pid 500 is llama-server in jail 7
case "$2 $4" in
"jid= 500") echo 7 ;;
"jid= "*) echo 0 ;;
"comm= 500") echo llama-server ;;
"comm= "*) echo "proc$4" ;;
esac
FINEFAKE
fake procstat <<'FINEFAKE'
#!/bin/sh
echo "  PID COMM                FD T V FLAGS    REF  OFFSET PRO NAME"
[ -n "${SIM_PROCSTAT:-}" ] && printf '%s\n' "$SIM_PROCSTAT"
exit 0
FINEFAKE
fake fuser <<'FINEFAKE'
#!/bin/sh
echo
FINEFAKE

ident() { printf 'uname_v=%s\nuname_K=%s\nbootfile=%s\nsha256=%s\n' "FreeBSD 16.0-CURRENT #0 sim" 1600028 /boot/kernel/kernel "$1" >|"$T/identity"; }

PASS=0
FAIL=0
caso() {	# caso <name> <rc> <text|-> -- <VAR=value...> -- <args...>
	nome=$1 atteso=$2 testo=$3
	shift 4
	out=$(
		export PATH="$F:/usr/bin:/bin" SIM_S="$S" VIGILANTES_RUNDIR="$T/run" VIGILANTES_IDENTITY="$T/identity" \
		    VIGILANTES_CATTURA="$S/cattura.sh" VIGILANTES_LLM_START="$S/llm start" VIGILANTES_LLM_STOP="$S/llm stop" \
		    VIGILANTES_GPU_LOG="$T/gpu.log" VIGILANTES_YIELD_WAIT_S=2 VIGILANTES_KLDLOAD="$S/kldload" \
		    "VIGILANTES_GPU_FIRMWARE=fw_gsp fw_ucodes"
		while [ "$1" != -- ]; do export "$1"; shift; done
		shift
		/bin/sh "$GPU" "$@" 2>&1
	) && rc=0 || rc=$?
	ok=1
	[ "$rc" = "$atteso" ] || ok=0
	[ "$testo" = - ] || printf '%s\n' "$out" | grep -q -- "$testo" || ok=0
	if [ $ok = 1 ]; then
		PASS=$((PASS + 1)); printf 'PASS  %-52s rc=%s\n' "$nome" "$rc"
	else
		FAIL=$((FAIL + 1)); printf 'FAIL  %-52s rc=%s (expected %s, "%s")\n' "$nome" "$rc" "$atteso" "$testo"
		printf '%s\n' "$out" | sed 's/^/      | /'
	fi
}
verifica() {	# verifica <description> <shell condition>
	if eval "$2"; then PASS=$((PASS + 1)); printf 'PASS  %-52s\n' "  -> $1"
	else FAIL=$((FAIL + 1)); printf 'FAIL  %-52s\n' "  -> $1"; fi
}
calls() { grep -c "^cattura $1" "$S/log" 2>/dev/null || true; }
st() { cat "$T/run/$1" 2>/dev/null || true; }

: >|"$S/log"; echo 0 >|"$S/llama"
caso "usage" 64 - -- -- bogus
caso "acquire, no kmod identity: blind" 3 "no recorded kmod identity" -- -- acquire
verifica "cattura not called" '[ "$(calls host)" = 0 ]'
ident bbbb
caso "acquire, kernel identity mismatch: blind" 3 "kernel changed" -- SIM_SHA=aaaa -- acquire
caso "status shows blind mode" 0 "mode: blind kernel changed" -- SIM_SHA=aaaa -- status
caso "acquire --force skips the identity check" 0 "acquired" -- SIM_SHA=aaaa -- acquire --force
verifica "owner vigilantes, llama-server running" '[ "$(st owner)" = vigilantes ] && [ "$(cat $S/llama)" = 1 ]'
caso "acquire again: already ours" 0 "already" -- SIM_SHA=bbbb -- acquire
caso "status: llama-server in its jail is not foreign" 0 "foreign holders: none" -- SIM_SHA=bbbb "SIM_PROCSTAT=  500 llama-server  9 v c rw------ 1 0 - /usr/local/vigilantes/jail/dev/nvidia1" -- status
caso "tick: foreign holder (torch in noble) -> auto yield" 0 - -- SIM_SHA=bbbb "SIM_PROCSTAT=  888 python3.12  5 v c rw------ 1 0 - /mnt/da0p2/Backup/compat/noble/dev/nvidia1" -- tick
verifica "owner -, hold manual, llama-server stopped" '[ "$(st owner)" = - ] && [ "$(st hold)" = manual ] && [ "$(cat $S/llama)" = 0 ]'
n=$(calls host)
caso "tick with policy acquire but held: nothing" 0 - -- SIM_SHA=bbbb vigilantes_gpu_boot=acquire -- tick
verifica "cattura host not called while held" '[ "$(calls host)" = "$n" ]'
caso "boot, policy leave (default)" 0 "not taking" -- SIM_SHA=bbbb -- boot
caso "resume clears the hold and acquires" 0 "acquired" -- SIM_SHA=bbbb -- resume
caso "release: yield, then cattura vm" 0 "back to ppt" -- SIM_SHA=bbbb -- release
verifica "hold manual after release" '[ "$(st hold)" = manual ]'
caso "acquire: card assigned to a VM (EBUSY)" 2 "busy" -- SIM_SHA=bbbb SIM_HOST_RC=2 "SIM_HOST_MSG=ERRORE: il kernel non stacca pci0:4:0:0 da ppt: e' assegnata a una VM (Device busy)" -- acquire
verifica "EBUSY hold set" 'case "$(st hold)" in "until "*) true ;; *) false ;; esac'
n=$(calls host)
caso "boot, policy acquire, EBUSY hold active" 2 "held" -- SIM_SHA=bbbb vigilantes_gpu_boot=acquire -- boot
caso "tick, policy acquire, EBUSY hold active: no retry" 0 - -- SIM_SHA=bbbb vigilantes_gpu_boot=acquire -- tick
verifica "no retry while the EBUSY hold lasts" '[ "$(calls host)" = "$n" ]'
echo "until $(( $(date +%s) - 1 ))" >|"$T/run/hold"
caso "tick after the EBUSY hold expired: acquires" 0 - -- SIM_SHA=bbbb vigilantes_gpu_boot=acquire -- tick
verifica "acquired after expiry" '[ "$(st owner)" = vigilantes ]'
caso "yield --wait" 0 "yielded" -- SIM_SHA=bbbb -- yield --wait
caso "acquire: kmod refused (cattura rc 3)" 3 - -- SIM_SHA=bbbb SIM_HOST_RC=3 "SIM_HOST_MSG=ERRORE: il kernel rifiuterebbe nvidia.ko" -- acquire
caso "acquire: foreign holder before taking" 2 "held by other processes" -- SIM_SHA=bbbb "SIM_PROCSTAT=  777 blender  5 v c rw------ 1 0 - /dev/nvidia1" -- acquire
caso "release: cattura vm busy (rc 2)" 2 - -- SIM_SHA=bbbb SIM_VM_RC=2 -- release

# the firmware modules (2026-12-03): loaded as root by acquire, before llama-server
echo - >|"$T/run/owner"; : >|"$T/run/hold"; echo 0 >|"$S/llama"; : >|"$S/log"
caso "acquire: firmware module refused: blind" 3 "firmware module fw_gsp" -- SIM_SHA=bbbb SIM_KLD_RC=1 -- acquire
verifica "no llama-server without the firmware" '[ "$(cat "$S/llama")" = 0 ] && [ "$(st owner)" != vigilantes ]'
verifica "mode says why" 'st mode | grep -q "blind firmware fw_gsp"'
: >|"$S/log"
caso "acquire loads the firmware modules" 0 "acquired" -- SIM_SHA=bbbb -- acquire
verifica "both firmware modules, with -n" 'grep -qx "kldload -n fw_gsp" "$S/log" && grep -qx "kldload -n fw_ucodes" "$S/log"'

# phase 2, C6 (2026-12-04): the card is Vigilantes' but llama-server is gone (its jail was restarted):
# the tick starts it again; not when the card is not ours (after a host reboot, policy leave)
echo vigilantes >|"$T/run/owner"; : >|"$T/run/hold"; echo 0 >|"$S/llama"; : >|"$S/log"
caso "tick: card ours, llama-server gone -> started again" 0 - -- SIM_SHA=bbbb -- tick
verifica "llama-server running again, no cattura" '[ "$(cat "$S/llama")" = 1 ] && [ "$(calls host)" = 0 ] && grep -q "started again" "$T/gpu.log"'
echo - >|"$T/run/owner"; echo 0 >|"$S/llama"; : >|"$S/log"
caso "tick: card not ours, policy leave: nothing" 0 - -- SIM_SHA=bbbb -- tick
verifica "llama-server not started when the card is not ours" '[ "$(cat "$S/llama")" = 0 ] && ! grep -q "^llm" "$S/log"'
# one state-changing command at a time: a tick finding the lock taken skips its turn (lockf -t 0: rc 75)
echo vigilantes >|"$T/run/owner"; echo 0 >|"$S/llama"; : >|"$S/log"
lockf -k "$T/run/gpu.lock" sleep 4 &
sleep 1
caso "tick while another command holds the lock: skipped" 75 - -- SIM_SHA=bbbb -- tick
verifica "nothing done by the skipped tick" '[ "$(cat "$S/llama")" = 0 ] && ! grep -q "^llm" "$S/log"'
wait

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
echo "(temporary files left in $T)"
[ "$FAIL" -eq 0 ]
