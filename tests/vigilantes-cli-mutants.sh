#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# vigilantes-cli-mutants.sh -- each mutant is host/vigilantes with one check taken out;
# tests/vigilantes-cli-sim.sh must fail on every one. A mutant identical to the original counts as a failure.
#
# Usage: sh tests/vigilantes-cli-mutants.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
ORIG=$QUI/host/vigilantes
SIM=$QUI/tests/vigilantes-cli-sim.sh
T=$(mktemp -d -t vcli-mut)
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

mutant no-id-check        's/^valid_id() {	# a suggestion id: s- and safe characters only$/valid_id() { return 0;/'
mutant no-escape          's/^jesc() { printf .*/jesc() { printf "%s" "$1"; }/'
mutant reason-optional    's/\[ "\$cmd" = accept \] || \[ -n "\$reason" \] || die 64/true || die 64/'
mutant decide-twice       's/\[ -z "\$(decision "\$1")" \] || die 2 "\$1 is already decided/true || die 2 "$1 is already decided/'
mutant applied-unaccepted 's/\[ "\$(decision "\$1")" = accept \] || die 2/true || die 2/'
mutant no-writable-check  's/	\[ -w "\$DB\/\$1" \] || die 77/	true || die 77/'
mutant no-db-check        's/	\[ -e "\$DB\/.vigilantes-db" \] || die 69/	true || die 69/'
mutant any-mode           's/	case "\$1" in talk|silent) ;; \*) usage ;; esac/	true/'
mutant decided-in-inbox   's/		\[ -z "\$(decision "\$id")" \] || continue/		true/'

echo "mutanti: $KILLED uccisi, $SURVIVED sopravvissuti, $BROKEN non applicati (cartella $T)"
[ "$SURVIVED" = 0 ] && [ "$BROKEN" = 0 ]
