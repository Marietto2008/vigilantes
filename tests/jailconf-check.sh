#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# jailconf-check.sh -- reads host/jail.conf with jail(8) itself (jail -e: the parameters of each configured
# jail, nothing created) after writing the variables file the service writes, and checks: the three jails,
# their paths under the datasets, the base read-only, the host-owned parts of the database read-only over
# the read-write database, no network in vgsbx, and devfs_ruleset matching host/devfs.rules.
#
# Usage: sh tests/jailconf-check.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d -t vjail-chk)
printf '$vg_root = "/mnt/zroot2/vigilantes";\n$vg_kernobj = "/usr/obj/usr/src/amd64.amd64/sys/VMMSNOOP";\n' >"$T/vars.conf"
sed "s|/var/run/vigilantes/jail-vars.conf|$T/vars.conf|" "$QUI/host/jail.conf" >"$T/jail.conf"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $*"; }
ko() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }

if jail -f "$T/jail.conf" -e '
' >"$T/params" 2>"$T/err"; then ok "jail(8) reads the file"; else ko "jail -e: $(cat "$T/err")"; fi
[ "$(grep -c '^name=' "$T/params")" = 3 ] && ok "three jails" || ko "jails: $(grep '^name=' "$T/params" | tr '\n' ' ')"
for j in vigilantes vgsbx vgbuild; do
	grep -qx "path=/mnt/zroot2/vigilantes/jail/$j" "$T/params" || ko "path of $j"
done
ok "paths under the jail dataset"
grep -q '^mount=.*/usr/lib /mnt/zroot2/vigilantes/jail/vigilantes/usr/lib nullfs ro' "$T/params" && ok "base read-only" || ko "base mounts: $(grep -c '^mount=' "$T/params")"
grep -q '/db/decisions /mnt/zroot2/vigilantes/jail/vigilantes/var/db/vigilantes/decisions nullfs ro' "$T/params" && ok "decisions read-only in the jail" || ko "decisions mount"
grep -q '/db/spool /mnt/zroot2/vigilantes/jail/vigilantes/var/db/vigilantes/spool nullfs ro' "$T/params" && ok "spool read-only in the jail" || ko "spool mount"
grep -qx 'ip4=disable' "$T/params" && ok "vgsbx without network" || ko "vgsbx ip4"
for j in vigilantes:61 vgsbx:62 vgbuild:63; do
	n=${j#*:}; nm=${j%:*}
	grep -q "^\[$nm=$n\]" "$QUI/host/devfs.rules" || ko "devfs.rules has no [$nm=$n]"
done
[ "$(grep -c '^devfs_ruleset=6[123]$' "$T/params")" = 3 ] && ok "devfs rulesets 61 62 63, as in devfs.rules" || ko "devfs_ruleset: $(grep devfs_ruleset "$T/params")"
grep -q '^allow\.' "$T/params" && ko "an allow.* parameter" || ok "no allow.*"

echo "risultato: $PASS ok, $FAIL falliti (cartella $T)"
[ "$FAIL" = 0 ]
