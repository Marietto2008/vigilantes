#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# vigilantes-exec-mutants.sh -- each mutant is host/vigilantes-exec with one safeguard taken out; the
# simulation (tests/vigilantes-exec-sim.sh) must fail on every one of them. A mutant identical to the
# original (a substitution that matched nothing) counts as a failure of this script, not as killed.
# The mutants live in a temporary directory; the real executor only runs the fake runner of the simulation.
#
# Usage: sh tests/vigilantes-exec-mutants.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
ORIG=$QUI/host/vigilantes-exec
SIM=$QUI/tests/vigilantes-exec-sim.sh
T=$(mktemp -d -t vexec-mut)
KILLED=0; SURVIVED=0; BROKEN=0

# mutant <name> <sed program>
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

mutant no-denylist         's/^deny() {$/deny() { return 0;/'
mutant no-lexcanon         's/^lexcanon() {$/lexcanon() { printf "%s\\n" "$1"; return;/'
mutant no-realpath         's/r=$(realpath -q "$c" 2>\/dev\/null || true)/r=/'
mutant no-subcommands      's/if \[ "$i" = 2 \] && \[ "$rsub" != - \]; then/if false; then/'
mutant no-approval         's/if ! cmp -s "$w\/parsed.argv" "$PROBES\/approved\/$id.argv"; then/if false; then/'
mutant unknown-keys        's/if (index(known, " " k " ") == 0) fail("unknown key " k)/k = k/'
mutant no-truncation       's/"$(head -c "$maxb" "$w\/out" | jstr)"/"$(jstr <"$w\/out")"/'
mutant no-privilege-match  's/\[ "$priv" = "$rpriv" \] || echo/true || echo/'
mutant no-escape-check     's/if (c != "\\"" \&\& c != "\\\\" \&\& c != "\/") fail("escape \\\\" c " not allowed")/c = c/'
mutant no-lock             's/VIGILANTES_EXEC_LOCKED=1 lockf -k -t "${VIGILANTES_EXEC_WAIT:-60}" "$PROBES\/.lock" \/bin\/sh/VIGILANTES_EXEC_LOCKED=1 \/bin\/sh/'
mutant no-intake-idcheck   's/if \[ $ok = 1 \] && \[ "$id" != "$b" \]; then/if false; then/'
mutant no-recheck-on-run   's/	if ! check "$spec" "$w"; then/	check "$spec" "$w" || true; if false; then/'

echo "mutanti: $KILLED uccisi, $SURVIVED sopravvissuti, $BROKEN non applicati (cartella $T)"
[ "$SURVIVED" = 0 ] && [ "$BROKEN" = 0 ]
