#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# vigilantes-supervisor-mutants.sh -- each mutant is host/vigilantes-supervisor with one safeguard or rule
# taken out; tests/vigilantes-supervisor-sim.sh must fail on every one. A mutant identical to the original
# counts as a failure of this script.
#
# Usage: sh tests/vigilantes-supervisor-mutants.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
ORIG=$QUI/host/vigilantes-supervisor
SIM=$QUI/tests/vigilantes-supervisor-sim.sh
T=$(mktemp -d -t vsup-mut)
KILLED=0; SURVIVED=0; BROKEN=0

mutant() {
	m=$T/$1
	sed "$2" "$ORIG" >"$m"
	if cmp -s "$ORIG" "$m"; then
		echo "BROKEN $1: the substitution changed nothing"; BROKEN=$((BROKEN + 1)); return
	fi
	if VIGILANTES_SIM_SCRIPT=$m sh "$SIM" >"$m.out" 2>&1; then
		echo "SURVIVED $1"; SURVIVED=$((SURVIVED + 1))
	else
		echo "killed $1 ($(grep -c '^FAIL' "$m.out") FAIL)"; KILLED=$((KILLED + 1))
	fi
}

mutant no-db-check        's/^db_ready() {$/db_ready() { return 0;/'
mutant no-interval        's/\[ \$((NOW - last)) -ge "\$iv" \] || return 0/true/'
mutant no-pause           's/^paused() { \[ "\$(get "\$DB\/state\/paused" 0)" = 1 \]; }/paused() { false; }/'
mutant no-lock            's/lockf -k -t 0 "\$RUNDIR\/lock\/\$jn" timeout/timeout/'
mutant watchdog-hasty     's/			if \[ \$((NOW - since)) -ge "\$STALE_S" \]; then/			if true; then/'
mutant watchdog-loops     's/		given-up) ;;/		given-up) $JAILCMD -f "$JAILCONF" -rc "$JAIL" >\/dev\/null 2>\&1 || true ;;/'
mutant watchdog-no-grace  's/	\[ "$hb" -ge "$up" \] || hb=$up/	true/'
mutant pending-ignored     's/	if \[ "\$(get "\$RUNDIR\/jails" started)" = pending \]; then/	if false; then/'
mutant gpu-reset-loop     's/	elif \[ "\$gs" = ok \] \&\& \[ "\$wg" -gt "\$gat" \]; then/	elif [ "$gs" != given-up ]; then/'
mutant boot-every-tick    's/	if \[ "\$(get "\$RUNDIR\/sched\/boot-of" -)" != "\${VIGILANTES_BOOTTIME:-\$boot}" \]; then/	if true; then/'

echo "mutanti: $KILLED uccisi, $SURVIVED sopravvissuti, $BROKEN non applicati (cartella $T)"
[ "$SURVIVED" = 0 ] && [ "$BROKEN" = 0 ]
