#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# phase2.sh -- Phase 2 gate (brief v5, §11): fault injection on the RUNNING service, one test per command, each with
# a deadline and a PASS/FAIL line in the diary. Run as root on the host, one test at a time, with the service up.
#
#   sh phase2.sh stato               the processes, heartbeat age, /health, supervisor status
#   sh phase2.sh kill9 vigilantesd|llama|supervisor
#   sh phase2.sh sigstop vigilantesd|llama
#   sh phase2.sh jail-restart        jail -r vigilantes, then jail -c through the service's own jail.conf
#   sh phase2.sh gpu-wedged          write the current epoch in <db>/gpu_wedged and watch the supervisor
#   sh phase2.sh sbx-full            fill sbx-out up to its quota, watch heartbeat and /health for 180 s, empty it
#   sh phase2.sh db-missing          rename the database marker for 2.5 min: no writes, one warning, then back
#
# Diary: $FASE2/caos.log (default /mnt/linuxulator2/vm/Vigilantes/fase2, outside the repo).
set -eu
. /usr/local/etc/rc.conf.d/vigilantes
DB=${vigilantes_db:?}
JAIL=${vigilantes_jail:-vigilantes}
F=${FASE2:-/mnt/linuxulator2/vm/Vigilantes/fase2}
L=$F/caos.log
mkdir -p "$F"
say() { echo "$(date '+%F %T') $*" | tee -a "$L"; }
now() { date +%s; }
jid() { jls -j "$JAIL" jid 2>/dev/null || true; }
# the brackets keep pgrep from matching this shell's own command line
pid_vgd() { j=$(jid); [ -n "$j" ] && pgrep -j "$j" -f '[v]igilantesd.py run' | head -1 || true; }
pid_llm() { j=$(jid); [ -n "$j" ] && pgrep -j "$j" -f '[l]lama-server -m' | head -1 || true; }
pid_sup() { pgrep -f '[v]igilantes-supervisor run' | head -1 || true; }
hb_age() { echo $(( $(now) - $(cat "$DB/heartbeat" 2>/dev/null || echo 0) )); }
health() { j=$(jid); [ -n "$j" ] && jexec "$JAIL" fetch -q -T 5 -o - http://127.0.0.1:8080/health 2>/dev/null | grep -q '"ok"'; }
status() { sh /usr/local/vigilantes/host/vigilantes-supervisor status 2>&1 | tail -2 | tr '\n' ' '; }
wait_for() {	# wait_for <deadline s> <description> <shell condition>: PASS/FAIL with the time it took
	dl=$1; what=$2; cond=$3; t0=$(now)
	while :; do
		if eval "$cond"; then say "PASS $what after $(( $(now) - t0 )) s"; return 0; fi
		[ $(( $(now) - t0 )) -lt "$dl" ] || { say "FAIL $what: not within $dl s ($(status))"; return 1; }
		sleep 5
	done
}

case "${1:-}" in
stato)
	say "stato: vigilantesd=$(pid_vgd) llama=$(pid_llm) supervisor=$(pid_sup) heartbeat_age=$(hb_age)s health=$(health && echo ok || echo no) | $(status)" ;;
kill9)
	case "${2:-}" in
	vigilantesd)
		p=$(pid_vgd); [ -n "$p" ] || { say "C1 no vigilantesd"; exit 1; }
		t=$(now); say "C1 kill -9 vigilantesd $p"; kill -9 "$p"
		wait_for 120 "C1 vigilantesd restarted and heartbeat fresh" \
		    '[ -n "$(pid_vgd)" ] && [ "$(pid_vgd)" != "'"$p"'" ] && [ "$(cat "$DB/heartbeat" 2>/dev/null || echo 0)" -ge '"$t"' ]' ;;
	llama)
		p=$(pid_llm); [ -n "$p" ] || { say "C2 no llama-server"; exit 1; }
		say "C2 kill -9 llama-server $p"; kill -9 "$p"
		wait_for 300 "C2 llama-server restarted and /health ok" \
		    '[ -n "$(pid_llm)" ] && [ "$(pid_llm)" != "'"$p"'" ] && health' ;;
	supervisor)
		p=$(pid_sup); [ -n "$p" ] || { say "C3 no supervisor"; exit 1; }
		say "C3 kill -9 supervisor $p"; kill -9 "$p"
		wait_for 120 "C3 supervisor restarted" '[ -n "$(pid_sup)" ] && [ "$(pid_sup)" != "'"$p"'" ]' ;;
	*) echo "kill9 vigilantesd|llama|supervisor"; exit 2 ;;
	esac ;;
sigstop)
	case "${2:-}" in
	vigilantesd)
		p=$(pid_vgd); [ -n "$p" ] || { say "C4 no vigilantesd"; exit 1; }
		say "C4 SIGSTOP vigilantesd $p (heartbeat age $(hb_age) s)"; kill -STOP "$p"
		wait_for 900 "C4 vigilantesd running again (new process or continued) and heartbeat fresh" \
		    '[ -n "$(pid_vgd)" ] && [ "$(ps -o state= -p "$(pid_vgd)" | cut -c1)" != T ] && [ "$(hb_age)" -lt 60 ]' ;;
	llama)
		p=$(pid_llm); [ -n "$p" ] || { say "C5 no llama-server"; exit 1; }
		say "C5 SIGSTOP llama-server $p"; kill -STOP "$p"
		if wait_for 900 "C5 llama-server running again and /health ok" \
		    '[ -n "$(pid_llm)" ] && [ "$(ps -o state= -p "$(pid_llm)" | cut -c1)" != T ] && health'; then :; else
			say "C5 nobody recovered llama-server: SIGCONT by hand"; kill -CONT "$p" 2>/dev/null || true
			wait_for 120 "C5 /health ok after SIGCONT by hand" 'health' || true
			exit 1
		fi ;;
	*) echo "sigstop vigilantesd|llama"; exit 2 ;;
	esac ;;
jail-restart)
	# nothing but the supervisor brings it back (2026-12-04: "service vigilantes start" only says "already
	# running"; the watchdog now starts a vanished jail again, and the gpu tick llama-server)
	say "C6 jail -r $JAIL (llama=$(pid_llm))"
	jail -r "$JAIL" >> "$L" 2>&1 || true
	say "C6 jail removed; waiting for the supervisor"
	wait_for 300 "C6 jail and vigilantesd back, heartbeat fresh" '[ -n "$(pid_vgd)" ] && [ "$(hb_age)" -lt 60 ]' || true
	wait_for 300 "C6 llama-server back and /health ok" 'health' ;;
gpu-wedged)
	p=$(pid_llm); t=$(now); say "C7 gpu_wedged <- $t (llama=$p)"
	echo "$t" > "$DB/gpu_wedged"
	# a NEW llama-server: before the supervisor reacts the old one is still healthy and "gpu ok" still shows
	rc=0
	wait_for 900 "C7 release+acquire done, a new llama-server and /health ok" \
	    '[ -n "$(pid_llm)" ] && [ "$(pid_llm)" != "'"$p"'" ] && health' || rc=1
	# the injected epoch is not vigilantesd's own (WedgeWatch clears only the epochs it wrote, or one left by a
	# previous run): clear it, or the next real wedge would look like a second one ("host reboot")
	echo 0 > "$DB/gpu_wedged"
	wait_for 120 "C7 cleanup: gpu ok again" 'status | grep -q "gpu ok"' || rc=1
	exit $rc ;;
sbx-full)
	# random data: zeros would be compressed away and never reach the quota
	SBX=${vigilantes_root:-/mnt/zroot2/vigilantes}/sbx-out
	[ -d "$SBX" ] || { say "C8 no $SBX"; exit 1; }
	say "C8 filling $SBX up to its quota ($(zfs get -H -o value quota "$(zfs list -H -o name "$SBX")"))"
	dd if=/dev/random of="$SBX/c8-riempi.bin" bs=1m 2>> "$L" || true
	say "C8 full: $(df -h "$SBX" | awk 'NR==2{print $3" used, "$4" free"}')"
	t=$(now); ok=1
	while [ $(( $(now) - t )) -lt 180 ]; do
		[ "$(hb_age)" -lt 60 ] && health || { ok=0; say "C8 FAIL at $(( $(now) - t )) s: heartbeat_age=$(hb_age)s health=$(health && echo ok || echo no)"; break; }
		sleep 15
	done
	[ "$ok" = 1 ] && say "PASS C8 heartbeat fresh and /health ok for 180 s with sbx-out full ($(status))"
	# with the quota used up ZFS refuses even the truncation (it writes metadata): one more GB for a moment
	ds=$(zfs list -H -o name "$SBX"); q=$(zfs get -H -o value quota "$ds")
	zfs set quota=$(( $(zfs get -Hp -o value quota "$ds") + 1073741824 )) "$ds"
	: >| "$SBX/c8-riempi.bin"
	sync
	zfs set quota="$q" "$ds"
	say "C8 sbx-out emptied again: $(df -h "$SBX" | awk 'NR==2{print $3" used"}')"
	[ "$ok" = 1 ] ;;
db-missing)
	# the pool is simulated away by renaming the marker the supervisor looks for (exporting zroot2 under the
	# running jails is not a test; "absent at boot" is covered by tests/vigilantes-supervisor-sim.sh)
	M=$DB/.vigilantes-db; [ -e "$M" ] || { say "C9 no $M"; exit 1; }
	rc=0; t=$(now); touch "$F/c9-inizio"
	w0=$(grep -c "database $DB not mounted" /var/log/messages || true)
	a0=$(grep -l "mounted again" "$DB"/notices/*.json 2>/dev/null | wc -l | tr -d ' ')
	mv "$M" "$M.c9"
	say "C9 marker renamed: the database looks missing"
	wait_for 60 "C9 the supervisor sees the database missing" 'status | grep -q "database  missing"' || rc=1
	sleep 90
	n=$(find "$DB/spool" -type f -newer "$F/c9-inizio" 2>/dev/null | wc -l | tr -d ' ')
	w1=$(grep -c "database $DB not mounted" /var/log/messages || true)
	if [ "$n" = 0 ] && [ $((w1 - w0)) = 1 ]; then say "PASS C9 while missing: no new spool file, one warning"
	else say "FAIL C9 while missing: $n new spool files, $((w1 - w0)) warnings"; rc=1; fi
	mv "$M.c9" "$M"
	say "C9 marker back"
	wait_for 120 "C9 database ready again, a notice, heartbeat fresh" \
	    'status | grep -q "database  ready" && [ "$(grep -l "mounted again" "$DB"/notices/*.json 2>/dev/null | wc -l | tr -d " ")" -gt '"$a0"' ] && [ "$(hb_age)" -lt 60 ]' || rc=1
	exit $rc ;;
*) sed -n '2,15p' "$0"; exit 2 ;;
esac
