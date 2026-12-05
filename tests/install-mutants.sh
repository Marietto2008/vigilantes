#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# install-mutants.sh -- each mutant is install.sh or uninstall.sh with one rule taken out;
# tests/install-sim.sh must fail on every one. A mutant identical to the original counts as a failure.
# Each mutant lives in its own directory, next to a link to the repository's host/ (for the manifest).
#
# Usage: sh tests/install-mutants.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
SIM=$QUI/tests/install-sim.sh
T=$(mktemp -d -t vinst-mut)
KILLED=0; SURVIVED=0; BROKEN=0

# mutant <name> <install.sh|uninstall.sh> <sed program>
mutant() {
	d=$T/$1; mkdir -p "$d"; ln -s "$QUI/host" "$d/host"
	cp "$QUI/install.sh" "$QUI/uninstall.sh" "$d/"
	sed "$3" "$QUI/$2" >"$d/$2"
	if cmp -s "$QUI/$2" "$d/$2"; then
		echo "BROKEN $1: the substitution changed nothing"; BROKEN=$((BROKEN + 1)); return
	fi
	if VIGILANTES_SIM_INSTALL=$d/install.sh VIGILANTES_SIM_UNINSTALL=$d/uninstall.sh sh "$SIM" >"$d.out" 2>&1; then
		echo "SURVIVED $1"; SURVIVED=$((SURVIVED + 1))
	else
		echo "killed $1 ($(grep -c '^FAIL' "$d.out") FAIL)"; KILLED=$((KILLED + 1))
	fi
}

mutant conf-overwritten   install.sh   's/if \[ "\$kind" = conf \]; then say "\$dest exists: left as it is (it is the owner.s)"; continue; fi/true/'
mutant no-scrub-check     install.sh   's/	if ! printf .%s\\n. "\$st" | grep -Eq .scan: scrub repaired 0B? .\* with 0 errors.; then/	if false; then/'
mutant not-idempotent     install.sh   's/if cmp -s "\$QUI\/\$src" "\$t"; then say "\$dest unchanged"; continue; fi/true/'
mutant user-every-time    install.sh   's/		if \$PW usershow "\$dest" >\/dev\/null 2>\&1; then/		if false; then/'
mutant prova-acts         install.sh   's/	if \[ "\$PROVA" = 1 \]; then say "would \$d"; else say "\$d"; "\$@"; fi/	say "$d"; "$@"/'
mutant cloud-wrong-bytes  install.sh   's/b64encode -r "\$QUI\/\$src" x/b64encode -r "$MANIFEST" x/'
mutant keeps-conf         uninstall.sh 's/	file|conf)$/	file)/'
mutant datasets-alone     uninstall.sh 's/if \[ "\$DATASETS" != "\$DESTROY" \]; then/if false; then/'
mutant rmdir-anyway       uninstall.sh 's/		if \[ "\$PROVA" = 1 \] || \[ -z "\$(ls -A "\$t")" \]; then/		if true; then/'
mutant prova-removes      uninstall.sh 's/	if \[ "\$PROVA" = 1 \]; then say "would \$d"; else say "\$d"; "\$@"; fi/	say "$d"; "$@"/'
mutant keeps-user         uninstall.sh 's/			act "remove the user \$dest" \$PW userdel "\$dest"/			true/'

echo "mutanti: $KILLED uccisi, $SURVIVED sopravvissuti, $BROKEN non applicati (cartella $T)"
[ "$SURVIVED" = 0 ] && [ "$BROKEN" = 0 ]
