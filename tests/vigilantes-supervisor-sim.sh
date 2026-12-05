#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# vigilantes-supervisor-sim.sh -- tests of host/vigilantes-supervisor with fake collectors, executor, GPU
# manager, jls, jexec, jail and logger that only log their calls; time driven through "tick <now>"; the
# database and the run directory in a temporary directory. Touches nothing real.
#
# Usage: sh tests/vigilantes-supervisor-sim.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
SUP=${VIGILANTES_SIM_SCRIPT:-$QUI/host/vigilantes-supervisor}
T=$(mktemp -d -t vsup-sim)
F=$T/bin; S=$T/sim
mkdir -p "$F" "$S" "$T/db"
export SIM_S=$S
fake() { cat >"$F/$1"; chmod +x "$F/$1"; }
for c in collect exec gpu jexec jail logger prep; do
	fake $c <<FINEFAKE
#!/bin/sh
echo "$c \$*" >>\$SIM_S/log
FINEFAKE
done
fake jls <<'FINEFAKE'
#!/bin/sh
[ "$(cat $SIM_S/jail_up 2>/dev/null)" = 1 ]
FINEFAKE
export VIGILANTES_CONF=/nonexistent VIGILANTES_DB=$T/db VIGILANTES_RUNDIR=$T/run VIGILANTES_BG=0
export VIGILANTES_COLLECT=$F/collect VIGILANTES_EXEC=$F/exec VIGILANTES_GPU=$F/gpu VIGILANTES_JLS=$F/jls
export VIGILANTES_JEXEC=$F/jexec VIGILANTES_JAILCMD=$F/jail VIGILANTES_LOGGER=$F/logger VIGILANTES_BOOTTIME=1000
export VIGILANTES_JAILPREP=$F/prep

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $*"; }
ko() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
tk() { : >|"$S/log"; sh "$SUP" tick "$1"; }
has() { grep -qx -- "$1" "$S/log"; }
calls() { grep -c -- "$1" "$S/log" || true; }

# no database: nothing runs, one warning
tk 100000
[ "$(calls '^collect')" = 0 ] && [ "$(calls '^logger')" = 1 ] && ok "no database: no job, one warning" || ko "no database: $(cat "$S/log")"
tk 100005
[ ! -s "$S/log" ] && ok "no database: the warning is not repeated" || ko "no database again: $(cat "$S/log")"
touch "$T/db/.vigilantes-db"
tk 100010
for j in "collect boot" "collect s15" "collect s30" "collect s60" "collect m15" "collect h6" "collect daily" "gpu tick"; do
	has "$j" || ko "first tick: $j missing"
done
grep -q '^exec' "$S/log" && ok "database back: every job starts" || ko "first tick: exec missing"
ls "$T/db/notices/"*.json >/dev/null 2>&1 && grep -q "mounted again" "$T/db/notices/"*.json && ok "database back: a notice" || ko "no notice for the database"
# cadence
tk 100025
[ "$(cat "$S/log")" = "collect s15" ] && ok "t+15: only s15" || ko "t+15: $(cat "$S/log")"
tk 100040
has "collect s15" && has "collect s30" && ! grep -q 's60\|^exec\|^gpu' "$S/log" && ok "t+30: s15 and s30" || ko "t+30: $(cat "$S/log")"
tk 100070
has "collect s60" && grep -q '^exec' "$S/log" && has "gpu tick" && ! has "collect m15" && ok "t+60: s60, exec, gpu" || ko "t+60: $(cat "$S/log")"
tk 100910
has "collect m15" && ! has "collect h6" && ok "t+900: m15, not h6" || ko "t+900: $(cat "$S/log")"
! has "collect boot" && ok "boot: once per boot" || ko "boot ran again"
VIGILANTES_BOOTTIME=2000 tk 100915
has "collect boot" && ok "boot: again after a reboot" || ko "boot after reboot: $(cat "$S/log")"
# pause
mkdir -p "$T/db/state"; echo 1 >|"$T/db/state/paused"
tk 101000
! grep -q '^exec' "$S/log" && has "gpu tick" && ok "paused: no probes, the GPU tick goes on" || ko "paused: $(cat "$S/log")"
echo 0 >|"$T/db/state/paused"
tk 101060
grep -q '^exec' "$S/log" && ok "resumed: probes again" || ko "resumed: $(cat "$S/log")"

# watchdog
tk 101100
# since phase 2, C6: a missing jail is started again (the fake jail only logs, so it stays down)
[ "$(cat "$T/run/watchdog/state")" = no-jail ] && ! grep -q '^jexec' "$S/log" && grep -q -- "-c vigilantes" "$S/log" \
    && ok "watchdog: no jail -> started again, no jexec" || ko "watchdog no jail: $(cat "$S/log")"
echo 1 >|"$S/jail_up"; echo 101120 >|"$T/db/heartbeat"
tk 101130
[ "$(cat "$T/run/watchdog/state")" = ok ] && ok "watchdog: fresh heartbeat" || ko "watchdog fresh: $(cat "$T/run/watchdog/state")"
tk 101310
has "jexec vigilantes service vigilantesd restart" && [ "$(cat "$T/run/watchdog/state")" = services-restarted ] && ok "watchdog: stale 180 s, services restarted" || ko "watchdog step 1: $(cat "$S/log")"
tk 101340
! grep -q '^jexec\|^jail' "$S/log" && ok "watchdog: no second action before 180 s" || ko "watchdog too eager: $(cat "$S/log")"
tk 101490
has "jail -f /usr/local/etc/vigilantes/jail.conf -rc vigilantes" && ok "watchdog: still stale, jail restarted" || ko "watchdog step 2: $(cat "$S/log")"
tk 101670
grep -q '"level": "critical"' $(ls -t "$T/db/notices/"*.json | head -n 1) && [ "$(cat "$T/run/watchdog/state")" = given-up ] && ok "watchdog: critical notice after the jail restart" || ko "watchdog step 3"
tk 101700
! grep -q '^jexec\|^jail' "$S/log" && ok "watchdog: given up, no loop of restarts" || ko "watchdog loops: $(cat "$S/log")"
echo 101720 >|"$T/db/heartbeat"
tk 101730
[ "$(cat "$T/run/watchdog/state")" = ok ] && grep -q "heartbeat back" "$T/db/notices/"*.json && ok "watchdog: recovery noticed" || ko "watchdog recovery"
# GPU wedged
echo 101750 >|"$T/db/gpu_wedged"
tk 101760
has "gpu release" && has "gpu acquire" && ok "gpu wedged: release and acquire" || ko "gpu wedged: $(cat "$S/log")"
tk 101790
! grep -q '^gpu release' "$S/log" && ok "gpu wedged: the same wedge is not reset twice" || ko "gpu reset twice"
echo 101800 >|"$T/db/gpu_wedged"
tk 101820
! grep -q '^gpu release' "$S/log" && grep -q "needs a host reboot" "$T/db/notices/"*.json && [ "$(cat "$T/run/watchdog/gpu")" = given-up ] && ok "gpu wedged again: critical notice, no reboot" || ko "gpu step 2: $(cat "$S/log")"
echo 0 >|"$T/db/gpu_wedged"
tk 101850
[ "$(cat "$T/run/watchdog/gpu")" = ok ] && ok "gpu: back to normal" || ko "gpu normal"
# the jail comes up again with no heartbeat yet: a grace of 180 s from that moment, not from the epoch
echo 0 >|"$S/jail_up"
tk 101900
: >|"$T/db/heartbeat"; echo 1 >|"$S/jail_up"; : >|"$S/log"
tk 101930
[ "$(cat "$T/run/watchdog/state")" = ok ] && ! grep -q '^jexec\|^jail' "$S/log" && ok "watchdog: jail up without heartbeat, grace" || ko "watchdog grace: $(cat "$T/run/watchdog/state") $(cat "$S/log")"
tk 102060
! grep -q '^jexec\|^jail' "$S/log" && ok "watchdog: no action within 180 s of the jail coming up" || ko "watchdog grace too short: $(cat "$S/log")"
tk 102110
has "jexec vigilantes service vigilantesd restart" && ok "watchdog: still no heartbeat 180 s after, services restarted" || ko "watchdog after grace: $(cat "$S/log")"
# the notices are JSON
bad=0
for n in "$T/db/notices/"*.json; do python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$n" || bad=$((bad + 1)); done
[ "$bad" = 0 ] && ok "notices: valid JSON ($(ls "$T/db/notices" | wc -l | tr -d ' '))" || ko "notices: $bad invalid"
# a running job is not started twice
lockf -k -t 0 "$T/run/lock/s15" sleep 3 &
sleep 1
tk 102200	# after every other tick: the interval of s15 has passed, only the lock can stop it
wait
! has "collect s15" && ok "lock: a job still running is not started again" || ko "lock: $(cat "$S/log")"

# jails left pending by rc.d/vigilantes (no database at boot): they start when the database appears
mv "$T/db/.vigilantes-db" "$T/db/.vigilantes-db.via"
echo pending >|"$T/run/jails"
tk 102300
! grep -q '^jail\|^prep' "$S/log" && [ "$(cat "$T/run/jails")" = pending ] && ok "pending jails: nothing while the database is missing" || ko "pending without db: $(cat "$S/log")"
mv "$T/db/.vigilantes-db.via" "$T/db/.vigilantes-db"
tk 102310
grep -q "^prep" "$S/log" && has "jail -f /usr/local/etc/vigilantes/jail.conf -c vigilantes" && has "jail -f /usr/local/etc/vigilantes/jail.conf -c vgsbx" &&
    has "gpu boot" && [ "$(cat "$T/run/jails")" = started ] && ok "pending jails: started once the database is mounted, then the gpu policy" || ko "pending: $(cat "$S/log")"
tk 102320
! grep -q '^jail -f .* -c ' "$S/log" && ok "pending jails: started only once" || ko "pending twice: $(cat "$S/log")"

# C4 (2026-12-04): a restart that never finishes (vigilantesd stopped by SIGSTOP) must not block the supervisor:
# bounded, then SIGKILL, and the tick returns
fake jexec-hang <<'EOF_HANG'
#!/bin/sh
echo "jexec $*" >>"$SIM_S/log"
case "$*" in *"service vigilantesd restart"*) sleep 30 ;; *"service vigilantesd status"*) exit 1 ;; esac
exit 0
EOF_HANG
echo ok >|"$T/run/watchdog/state"; : >|"$T/db/heartbeat"; echo 102330 >|"$T/run/watchdog/up"; touch "$T/db/.vigilantes-db"; echo 1 >|"$S/jail_up"
t0=$(date +%s)
: >|"$S/log"; VIGILANTES_JEXEC=$F/jexec-hang VIGILANTES_RESTART_TIMEOUT_S=2 sh "$SUP" tick 102600
dt=$(( $(date +%s) - t0 ))
[ "$dt" -lt 15 ] && grep -qxF -- "jexec vigilantes pkill -KILL -f [v]igilantesd.py run" "$S/log" && grep -q "did not finish" "$T/db/notices/"*.json \
    && ok "watchdog: a hung restart is bounded and vigilantesd killed (${dt} s)" || ko "watchdog hung restart: ${dt} s $(cat "$S/log") | state=$(cat "$T/run/watchdog/state") wd_last=$(cat "$T/run/sched/watchdog") up=$(cat "$T/run/watchdog/up")"
has "jexec vigilantes service vigilantesd start" && ok "watchdog: after the kill, no daemon left: vigilantesd started" || ko "no start after the kill: $(cat "$S/log")"

# phase 2 (2026-12-04): the restart returns at once but leaves a daemon behind, as rc.d does.  A plain timeout is the
# reaper of all the descendants: it waited for that daemon, then killed it at the deadline.  timeout -f must not.
fake jexec-daemon <<'EOF_DAEMON'
#!/bin/sh
echo "jexec $*" >>"$SIM_S/log"
case "$*" in *"service vigilantesd restart"*) sleep 20 </dev/null >/dev/null 2>&1 & echo $! >|"$SIM_S/daemon.pid" ;; esac
exit 0
EOF_DAEMON
echo ok >|"$T/run/watchdog/state"; : >|"$T/db/heartbeat"; echo 102330 >|"$T/run/watchdog/up"; echo 102600 >|"$T/run/sched/watchdog"
n0=$(grep -l "did not finish" "$T/db/notices/"*.json 2>/dev/null | wc -l)
t0=$(date +%s)
: >|"$S/log"; VIGILANTES_JEXEC=$F/jexec-daemon VIGILANTES_RESTART_TIMEOUT_S=3 sh "$SUP" tick 102900
dt=$(( $(date +%s) - t0 ))
n1=$(grep -l "did not finish" "$T/db/notices/"*.json 2>/dev/null | wc -l)
dp=$(cat "$S/daemon.pid" 2>/dev/null)
[ "$dt" -lt 3 ] && [ "$n1" = "$n0" ] && [ -n "$dp" ] && kill -0 "$dp" 2>/dev/null && ! grep -q "pkill -KILL" "$S/log" \
    && ok "watchdog: a restart that leaves a daemon returns at once and the daemon lives (${dt} s)" \
    || ko "restart with daemon: ${dt} s, notices $n0 -> $n1, daemon ${dp:-none} $(kill -0 "$dp" 2>/dev/null && echo alive || echo dead) | $(cat "$S/log")"
[ -n "$dp" ] && kill "$dp" 2>/dev/null || true

# phase 2, C6 (2026-12-04): a jail that should run and is gone is started again by the watchdog, at most every
# STALE_S; two failures in a row -> critical notice, no more tries
fake jail-ok <<'EOF_JOK'
#!/bin/sh
echo "jail $*" >>"$SIM_S/log"
echo 1 >|"$SIM_S/jail_up"
EOF_JOK
fake jail-ko <<'EOF_JKO'
#!/bin/sh
echo "jail $*" >>"$SIM_S/log"
exit 1
EOF_JKO
echo started >|"$T/run/jails"; echo 0 >|"$S/jail_up"; echo ok >|"$T/run/watchdog/state"
date +%s >|"$T/db/heartbeat"
nb() { grep -l "$1" "$T/db/notices/"*.json 2>/dev/null | wc -l | tr -d ' '; }
n0=$(nb "was gone: started again")
# C11 (2026-12-05): a jail just seen missing may be one being created by someone else: left alone at first
: >|"$S/log"; VIGILANTES_JAILCMD=$F/jail-ok sh "$SUP" tick 102960
! grep -q -- "-c vigilantes" "$S/log" && ! grep -q '^prep' "$S/log" && [ "$(cat "$T/run/watchdog/missing-vigilantes")" = 102960 ] \
    && ok "revive: a jail missing for less than REVIVE_AFTER_S is left alone" || ko "revive too early: $(cat "$S/log")"
: >|"$S/log"; VIGILANTES_JAILCMD=$F/jail-ok sh "$SUP" tick 103000
grep -q -- "-c vigilantes" "$S/log" && grep -q '^prep' "$S/log" && [ "$(cat "$S/jail_up")" = 1 ] && [ "$(nb "was gone: started again")" -gt "$n0" ] \
    && ok "revive: a vanished jail is started again, with a notice" || ko "revive: $(cat "$S/log") | jail_up=$(cat "$S/jail_up")"
echo 0 >|"$S/jail_up"; echo 0 >|"$T/run/watchdog/revive-vigilantes" 2>/dev/null || true
: >|"$S/log"; VIGILANTES_JAILCMD=$F/jail-ko sh "$SUP" tick 103060
! grep -q -- "-c vigilantes" "$S/log" && ok "revive: not tried again before STALE_S" || ko "revive too soon: $(cat "$S/log")"
c0=$(nb "does not start again")
: >|"$S/log"; VIGILANTES_JAILCMD=$F/jail-ko sh "$SUP" tick 103200
grep -q -- "-c vigilantes" "$S/log" && [ "$(cat "$T/run/watchdog/revive-vigilantes")" = 1 ] && ok "revive: first failure counted" || ko "revive failure 1: $(cat "$S/log") n=$(cat "$T/run/watchdog/revive-vigilantes")"
: >|"$S/log"; VIGILANTES_JAILCMD=$F/jail-ko sh "$SUP" tick 103400
[ "$(cat "$T/run/watchdog/revive-vigilantes")" = 2 ] && [ "$(nb "does not start again")" -gt "$c0" ] && ok "revive: second failure -> critical notice" || ko "revive failure 2: n=$(cat "$T/run/watchdog/revive-vigilantes") $(cat "$S/log")"
: >|"$S/log"; VIGILANTES_JAILCMD=$F/jail-ko sh "$SUP" tick 103600
! grep -q -- "-c vigilantes" "$S/log" && ok "revive: given up after two failures" || ko "revive after giving up: $(cat "$S/log")"
echo 1 >|"$S/jail_up"
: >|"$S/log"; sh "$SUP" tick 103800
[ "$(cat "$T/run/watchdog/revive-vigilantes")" = 0 ] && ok "revive: the count is cleared once the jail runs" || ko "revive count: $(cat "$T/run/watchdog/revive-vigilantes")"

echo "risultato: $PASS ok, $FAIL falliti (cartella $T)"
[ "$FAIL" = 0 ]
