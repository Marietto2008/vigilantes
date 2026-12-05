#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# phase0-jail-mutants.sh -- each mutant is a copy of jail/ with one rule changed; tests/phase0-jail-sim.sh must
# fail on every one. A mutant identical to the original counts as a failure.
#
# Usage: sh tests/phase0-jail-mutants.sh       (as the collaudo user)
set -eu
QUI=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d -t vp0-mut)
KILLED=0; SURVIVED=0; BROKEN=0

mutant() {	# mutant <name> <file under jail/> <sed program>
	d=$T/$1
	cp -R "$QUI/jail" "$d"
	sed "$3" "$QUI/jail/$2" >"$d/$2"
	if cmp -s "$QUI/jail/$2" "$d/$2"; then echo "BROKEN $1: the substitution changed nothing"; BROKEN=$((BROKEN + 1)); return; fi
	if VIGILANTES_SIM_JAILDIR=$d sh "$QUI/tests/phase0-jail-sim.sh" >"$d.out" 2>&1; then
		echo "SURVIVED $1"; SURVIVED=$((SURVIVED + 1))
	else
		echo "killed $1 ($(grep -c '^FAIL' "$d.out") failed)"; KILLED=$((KILLED + 1))
	fi
}

mutant roots-no-db-check    setup-roots.sh  's/^\[ -e "\$db\/.vigilantes-db" \] ||/true ||/'
mutant roots-prova-runs     setup-roots.sh  's/if \[ "\$PROVA" = 1 \]; then echo "would: \$\*"; else eval "\$@"; fi/eval "$@"/'
mutant roots-objprefix      setup-roots.sh  's/objprefix=\${kobj%%"\$rsrc"\/\*}/objprefix=\/usr\/obj/'
mutant roots-redo-etc       setup-roots.sh  's/if \[ -e "\$d\/etc\/rc" \]; then/if false; then/'
mutant roots-llm-at-boot    setup-roots.sh  's/vigilantes_llm_enable="NO"/vigilantes_llm_enable="YES"/'
mutant roots-db-all-root    setup-roots.sh  's/install -d -o \$UID_VGD -g \$UID_VGD/install -d -o root -g wheel/'
mutant roots-while-running setup-roots.sh 's/^	! jls -j "$n" > \/dev\/null 2>\&1 ||/	true ||/'
mutant build-no-remove      build.sh        's/^trap .*EXIT$/: no trap/'
mutant build-no-nice        build.sh        's|/usr/bin/nice -n 10 ||'
mutant build-continue       build.sh        's/^		exit 1$/		continue/'
mutant build-not-root-ok    build.sh        's/^\[ "\$(id -u)" = 0 \] ||/true ||/'
mutant vk-no-sha            nvidia-vulkan.sh 's/^\[ -n "\$want" \] && \[ "\$want" = "\$have" \] ||/true ||/'
mutant vk-prova-installs    nvidia-vulkan.sh 's/if \[ "\$PROVA" = 1 \]; then echo "would install \$l/if false; then echo "would install $l/'
mutant ir-official-on       install-runtime.sh 's/^FreeBSD-ports: { enabled: no }/FreeBSD-ports: { enabled: yes }/'
mutant ir-no-remove         install-runtime.sh 's/^trap .*EXIT$/: no trap/'
mutant ir-prova-runs        install-runtime.sh 's/^if \[ "\$PROVA" = 1 \]; then$/if false; then/'

echo "mutanti: $KILLED uccisi, $SURVIVED sopravvissuti, $BROKEN non applicati (cartella $T)"
[ "$SURVIVED" = 0 ] && [ "$BROKEN" = 0 ]
