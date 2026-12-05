#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# jailprep-sim.sh -- tests of host/vigilantes-jailprep with a fake devfs that logs each argument in
# brackets: the variables file, the rulesets emptied then filled, the pattern 'nvidia*' passed as one word,
# unquoted and unexpanded (a file that the glob would match sits in the current directory).
#
# Usage: sh tests/jailprep-sim.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
PREP=${VIGILANTES_SIM_SCRIPT:-$QUI/host/vigilantes-jailprep}
T=$(mktemp -d -t vprep-sim)
mkdir -p "$T/bin" "$T/run" "$T/cwd"
printf '#!/bin/sh\nfor a; do printf "[%%s]" "$a"; done >>%s/log; echo >>%s/log\n' "$T" "$T" >"$T/bin/devfs"
chmod +x "$T/bin/devfs"
export VIGILANTES_CONF=$QUI/host/rc.conf.d/vigilantes VIGILANTES_RUNDIR=$T/run
export VIGILANTES_DEVFS_RULES=$QUI/host/devfs.rules VIGILANTES_DEVFS=$T/bin/devfs
# fake jls / mount / umount (phase 2, C6): never the real ones. A jail runs if its name is in $T/running;
# mount -p prints $T/mounts; umount logs its argument.
export VIGILANTES_JAILCONF=$QUI/host/jail.conf VIGILANTES_JLS=$T/bin/jls VIGILANTES_MOUNT=$T/bin/mount VIGILANTES_UMOUNT=$T/bin/umount
printf '#!/bin/sh\ngrep -qx "$2" %s/running 2>/dev/null\n' "$T" >"$T/bin/jls"
printf '#!/bin/sh\ncat %s/mounts 2>/dev/null\n' "$T" >"$T/bin/mount"
printf '#!/bin/sh\necho "umount $*" >>%s/umount.log\n' "$T" >"$T/bin/umount"
chmod +x "$T/bin/jls" "$T/bin/mount" "$T/bin/umount"
: >"$T/mounts"
touch "$T/cwd/nvidia0" "$T/cwd/nvidiactl"
cd "$T/cwd"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $*"; }
ko() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }

sh "$PREP" --prova >"$T/out"
[ ! -e "$T/run/jail-vars.conf" ] && [ ! -e "$T/log" ] && grep -q 'would add to devfs ruleset 61: add path nvidia\* unhide' "$T/out" &&
    ok "--prova: shows, writes nothing, calls nothing" || ko "--prova: $(cat "$T/out")"
sh "$PREP"
grep -qx '$vg_root = "/mnt/zroot2/vigilantes";' "$T/run/jail-vars.conf" &&
    grep -qx '$vg_kernobj = "/mnt/linuxulator2/vm/freebsd-main-obj/mnt/linuxulator2/vm/freebsd-main-src/amd64.amd64/sys/VMMSNOOP";' "$T/run/jail-vars.conf" && ok "variables from rc.conf.d" || ko "vars: $(cat "$T/run/jail-vars.conf")"
head -n 3 "$T/log" | tr '\n' ' ' | grep -q '^\[rule\]\[-s\]\[61\]\[delset\] \[rule\]\[-s\]\[62\]\[delset\] \[rule\]\[-s\]\[63\]\[delset\]' &&
    ok "rulesets emptied first" || ko "delset: $(head -n 3 "$T/log")"
grep -qx '\[rule\]\[-s\]\[61\]\[add\]\[path\]\[nvidia\*\]\[unhide\]' "$T/log" && ok "nvidia* as one word, unquoted, unexpanded" || ko "nvidia rule: $(grep nvidia "$T/log")"
grep -qx '\[rule\]\[-s\]\[62\]\[add\]\[include\]\[1\]' "$T/log" && ok "includes by number" || ko "include"
[ "$(grep -c '\[add\]' "$T/log")" = 8 ] && ok "all 8 rules" || ko "rules: $(grep -c '\[add\]' "$T/log")"
sh "$PREP"; [ "$(grep -c '\[add\]' "$T/log")" = 16 ] && [ "$(grep -c delset "$T/log")" = 6 ] && ok "a second run: emptied again, same rules" || ko "second run"
cat >"$T/bad.conf" <<'FINECONF'
vigilantes_root='/x$y'
vigilantes_kernobj=/k
FINECONF
rc=0; VIGILANTES_CONF=$T/bad.conf sh "$PREP" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ok "a path with \$ refused" || ko "bad path: rc=$rc"
printf 'vigilantes_kernobj=/k\n' >"$T/noroot.conf"
rc=0; VIGILANTES_CONF=$T/noroot.conf sh "$PREP" >/dev/null 2>&1 || rc=$?
[ "$rc" != 0 ] && ok "missing vigilantes_root refused" || ko "no root accepted"
printf 'add path x unhide\n' >"$T/bad.rules"
rc=0; VIGILANTES_DEVFS_RULES=$T/bad.rules sh "$PREP" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ok "a rule outside a [name=N] section refused" || ko "bad rules: rc=$rc"

# phase 2, C6: mounts left by a jail that is not running are unmounted, deepest first, only under its root
R=/mnt/zroot2/vigilantes/jail
cat >"$T/mounts" <<FINEMOUNTS
/dev/gpt/x / ufs rw 1 1
/bin $R/vigilantes/bin nullfs ro 0 0
/mnt/zroot2/vigilantes/db $R/vigilantes/var/db/vigilantes nullfs rw 0 0
/mnt/zroot2/vigilantes/db/spool $R/vigilantes/var/db/vigilantes/spool nullfs ro 0 0
devfs $R/vigilantes/dev devfs rw 0 0
$R/vigilantes/usr/local $R/vgsbx/usr/local nullfs ro 0 0
/bin $R/vigilantes-other/bin nullfs ro 0 0
FINEMOUNTS
echo vgsbx >"$T/running"; : >"$T/umount.log"
sh "$PREP" >/dev/null
[ "$(grep -c . "$T/umount.log")" = 4 ] && [ "$(head -n 1 "$T/umount.log")" = "umount $R/vigilantes/var/db/vigilantes/spool" ] &&
    ! grep -q 'vgsbx\|vigilantes-other' "$T/umount.log" && ok "stale mounts of a stopped jail: unmounted deepest first, only under its root" ||
    ko "stale mounts: $(cat "$T/umount.log")"
printf 'vgsbx\nvigilantes\n' >"$T/running"; : >"$T/umount.log"
sh "$PREP" >/dev/null
[ ! -s "$T/umount.log" ] && ok "a running jail: nothing unmounted" || ko "running jail: $(cat "$T/umount.log")"
echo vgsbx >"$T/running"; : >"$T/umount.log"
sh "$PREP" --prova >"$T/out2"
[ ! -s "$T/umount.log" ] && grep -q "would unmount $R/vigilantes/bin" "$T/out2" && ok "--prova: shows the stale mounts, unmounts nothing" || ko "--prova mounts: $(cat "$T/umount.log")"
: >"$T/mounts"

echo "risultato: $PASS ok, $FAIL falliti (cartella $T)"
[ "$FAIL" = 0 ]
