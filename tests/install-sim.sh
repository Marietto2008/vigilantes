#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# install-sim.sh -- tests of install.sh and uninstall.sh into a temporary root (VIGILANTES_DESTDIR), with
# fake pw, zfs, zpool and service, and "removals" that move into a trash directory instead of deleting.
# Checks that install is idempotent, keeps the owner's conf, creates the datasets only after a clean scrub,
# that the cloud-config carries the same bytes as the repository, and that uninstall takes away exactly
# what install put. Touches nothing real.
#
# Usage: sh tests/install-sim.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
INS=${VIGILANTES_SIM_INSTALL:-$QUI/install.sh}
UNI=${VIGILANTES_SIM_UNINSTALL:-$QUI/uninstall.sh}
T=$(mktemp -d -t vinst-sim)
R=$T/root; F=$T/bin; S=$T/sim
mkdir -p "$R" "$F" "$S" "$T/trash"
: >"$S/users"; : >"$S/datasets"; : >"$S/log"
export SIM_S=$S SIM_TRASH=$T/trash
fake() { cat >"$F/$1"; chmod +x "$F/$1"; }
fake pw <<'FINEFAKE'
#!/bin/sh
echo "pw $*" >>$SIM_S/log
case "$1" in
usershow|groupshow) grep -qx "$1:$2" $SIM_S/users ;;
useradd) echo "usershow:$2" >>$SIM_S/users ;;
groupadd) echo "groupshow:$2" >>$SIM_S/users ;;
userdel) sed -i '' "/^usershow:$2\$/d" $SIM_S/users ;;
groupdel) sed -i '' "/^groupshow:$2\$/d" $SIM_S/users ;;
esac
FINEFAKE
fake zfs <<'FINEFAKE'
#!/bin/sh
echo "zfs $*" >>$SIM_S/log
case "$1" in
list) for a; do n=$a; done; grep -qx "$n" $SIM_S/datasets ;;
create) for a; do n=$a; done; echo "$n" >>$SIM_S/datasets ;;
destroy) sed -i '' "\#^$3#d" $SIM_S/datasets ;;
esac
FINEFAKE
fake zpool <<'FINEFAKE'
#!/bin/sh
cat $SIM_S/zpool_status
FINEFAKE
fake service <<'FINEFAKE'
#!/bin/sh
echo "service $*" >>$SIM_S/log
FINEFAKE
fake trash <<'FINEFAKE'
#!/bin/sh
# the fake rm and rmdir: move into the trash, never delete
for a; do case "$a" in -*) continue ;; esac; n=$(ls $SIM_TRASH | wc -l | tr -d ' '); mv "$a" "$SIM_TRASH/$n"; echo "removed $a" >>$SIM_S/log; done
FINEFAKE
export VIGILANTES_DESTDIR=$R VIGILANTES_OWNERS=0 VIGILANTES_PW=$F/pw VIGILANTES_ZFS=$F/zfs VIGILANTES_ZPOOL=$F/zpool
export VIGILANTES_SERVICE=$F/service VIGILANTES_RM=$F/trash VIGILANTES_RMDIR=$F/trash

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $*"; }
ko() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
items() { grep -v '^#' "$QUI/host/manifest" | grep -v '^[[:space:]]*$'; }
nfiles=$(items | awk -F '\t' '$1 == "file" || $1 == "conf"' | wc -l | tr -d ' ')

# --prova changes nothing
sh "$INS" --prova >"$T/out"
[ -z "$(find "$R" -mindepth 1)" ] && [ ! -s "$S/users" ] && ok "install --prova: nothing created" || ko "install --prova created something"
[ "$(grep -c '^would ' "$T/out")" -ge "$nfiles" ] && ok "install --prova: shows every action" || ko "install --prova: $(cat "$T/out")"
# install
sh "$INS" >"$T/out"
bad=0
items | while IFS='	' read -r kind src dest mode owner scope what; do
	case "$kind" in
	file|conf) cmp -s "$QUI/$src" "$R$dest" && [ "$(stat -f %Lp "$R$dest")" = "${mode#0}" ] || echo "$dest" ;;
	dir) [ -d "$R$dest" ] && [ "$(stat -f %Lp "$R$dest")" = "${mode#0}" ] || echo "$dest" ;;
	esac
done >"$T/bad"
[ ! -s "$T/bad" ] && ok "install: every item in place, same bytes and mode" || ko "install: wrong items: $(cat "$T/bad")"
grep -qx "usershow:vgprobe" "$S/users" && grep -qx "groupshow:vgprobe" "$S/users" && ok "install: user and group vgprobe" || ko "install: user"
[ -d "$R/usr/local/etc/rc.conf.d" ] && ok "install: makes the missing system directory rc.conf.d" || ko "install: rc.conf.d"
# idempotent
: >"$S/log"
sh "$INS" >"$T/out"
if ! grep -q '^install \|^make \|^add ' "$T/out" && ! grep -q 'useradd\|groupadd' "$S/log"; then ok "install again: nothing to do"; else ko "install again: $(grep '^install \|^make \|^add ' "$T/out")"; fi
# the owner's conf is kept; a changed file is put back
echo 'vigilantes_cpuset="10-11"' >>"$R/usr/local/etc/rc.conf.d/vigilantes"
chmod u+w "$R/usr/local/vigilantes/host/vigilantes-exec"; echo "# altered" >>"$R/usr/local/vigilantes/host/vigilantes-exec"
sh "$INS" >"$T/out"
grep -q '10-11' "$R/usr/local/etc/rc.conf.d/vigilantes" && grep -q "left as it is" "$T/out" && ok "install: the conf is the owner's, kept" || ko "install: conf overwritten"
cmp -s "$QUI/host/vigilantes-exec" "$R/usr/local/vigilantes/host/vigilantes-exec" && ok "install: an altered file is put back" || ko "install: altered file left"

# datasets: only after a clean scrub
printf '  pool: zroot2\n state: ONLINE\nconfig:\n\nerrors: No known data errors\n' >"$S/zpool_status"
rc=0; sh "$INS" --datasets >"$T/out" 2>&1 || rc=$?
[ "$rc" = 3 ] && [ ! -s "$S/datasets" ] && ok "datasets: refused without a scrub (G0.0)" || ko "datasets without scrub: rc=$rc"
printf '  pool: zroot2\n state: ONLINE\n  scan: scrub repaired 0B in 03:10:11 with 1 errors on Tue Dec  2 01:00:00 2026\n' >"$S/zpool_status"
rc=0; sh "$INS" --datasets >"$T/out" 2>&1 || rc=$?
[ "$rc" = 3 ] && ok "datasets: refused after a scrub with errors" || ko "datasets after a bad scrub: rc=$rc"
printf '  pool: zroot2\n state: ONLINE\n  scan: scrub repaired 0B in 03:10:11 with 0 errors on Tue Dec  2 01:00:00 2026\n' >"$S/zpool_status"
mkdir -p "$R/mnt/zroot2/vigilantes/db"
sh "$INS" --datasets >"$T/out"
[ "$(wc -l <"$S/datasets" | tr -d ' ')" = 16 ] && grep -q 'create -o reservation=10G -o compression=lz4 zroot2/vigilantes/db$' "$S/log" && grep -q 'create -o compression=lz4 zroot2/vigilantes/db/spool$' "$S/log" &&
    grep -q 'create -o mountpoint=/vigilantes -o canmount=on -o atime=off zroot2/vigilantes$' "$S/log" && ok "datasets: the 16 (§3, the host parts of db, ports), with their properties" || ko "datasets: $(cat "$S/datasets")"
[ -e "$R/mnt/zroot2/vigilantes/db/.vigilantes-db" ] && ok "datasets: the database mark" || ko "datasets: no mark"
: >"$S/log"; sh "$INS" --datasets >"$T/out"
! grep -q create "$S/log" && ok "datasets again: nothing created" || ko "datasets twice"

# cloud-config: the same bytes as the repository
sh "$INS" --cloud-config >"$T/cc.yaml"
python3 - "$T/cc.yaml" "$QUI" <<'FINEPY' && ok "cloud-config: every file with the repository's bytes, user and directories" || ko "cloud-config"
import base64, sys
text = open(sys.argv[1]).read().split('\n')
assert text[0] == '#cloud-config'
assert '  - name: vgprobe' in text and '    lock_passwd: true' in text
files = {}
path = None
for l in text:
    if l.startswith('  - path: '):
        path = l[len('  - path: '):]
    elif l.startswith('    content: ') and path:
        files[path] = base64.b64decode(l[len('    content: '):])
man = [l.split('\t') for l in open(sys.argv[2] + '/host/manifest').read().split('\n') if l and not l.startswith('#')]
for m in man:
    if m[0] in ('file', 'conf'):
        assert files[m[2]] == open(sys.argv[2] + '/' + m[1], 'rb').read(), m[2]
dirs = [m[2] for m in man if m[0] == 'dir']
for d in dirs:
    assert any(l.startswith('  - install -d') and l.endswith(' ' + d) for l in text), d
assert len(files) == len([m for m in man if m[0] in ('file', 'conf')])
FINEPY
cmp -s "$T/cc.yaml" "$QUI/host/cloud-config/vigilantes.yaml" && ok "cloud-config: host/cloud-config/vigilantes.yaml is up to date" ||
    ko "cloud-config: host/cloud-config/vigilantes.yaml differs: regenerate it with install.sh --cloud-config"
sh "$INS" --inventario >"$T/inv"
[ "$(wc -l <"$T/inv" | tr -d ' ')" = "$(items | wc -l | tr -d ' ')" ] && grep -q "sha \`$(sha256 -q "$QUI/host/vigilantes-exec")\`" "$T/inv" && ok "inventario: one row per item, with sha" || ko "inventario"

# uninstall
rc=0; sh "$UNI" --datasets >/dev/null 2>&1 || rc=$?
[ "$rc" = 64 ] && ok "uninstall: --datasets alone refused (64)" || ko "uninstall --datasets alone: $rc"
: >"$S/log"
sh "$UNI" --prova >"$T/out"
! grep -q '^removed' "$S/log" && [ -e "$R/usr/local/vigilantes/host/vigilantes" ] && ok "uninstall --prova: nothing removed" || ko "uninstall --prova removed"
mkdir -p "$R/var/log/vigilantes"; echo log >"$R/var/log/vigilantes/supervisor.log"
sh "$UNI" >"$T/out"
grep -q "not empty: left" "$T/out" && [ -e "$R/var/log/vigilantes/supervisor.log" ] && ok "uninstall: logs kept without --logs" || ko "uninstall: logs"
grep -q 'vigilantes_cpuset="10-11"' "$T/out" && ok "uninstall: the conf printed before going" || ko "uninstall: conf not printed"
sh "$UNI" --logs >"$T/out"
left=$(find "$R" -type f ! -path "$R/mnt/*")
[ -z "$left" ] && ok "uninstall: no file of the footprint left" || ko "uninstall left: $left"
leftd=$(find "$R/usr/local/vigilantes" "$R/usr/local/etc/vigilantes" "$R/var/log/vigilantes" 2>/dev/null || true)
[ -z "$leftd" ] && ok "uninstall: the footprint's directories gone" || ko "uninstall dirs left: $leftd"
[ -d "$R/usr/local/etc/rc.conf.d" ] && ok "uninstall: the system directory rc.conf.d stays" || ko "uninstall removed rc.conf.d"
! grep -q vgprobe "$S/users" && ok "uninstall: user and group removed" || ko "uninstall user: $(cat "$S/users")"
[ "$(ls "$T/trash" | wc -l | tr -d ' ')" -gt 0 ] && ok "uninstall: removals went through the (fake) rm, moved to the trash" || ko "trash empty"
sh "$UNI" --datasets --destroy-data >"$T/out"
grep -q 'zfs destroy -r zroot2/vigilantes' "$S/log" && [ ! -s "$S/datasets" ] && ok "uninstall: datasets destroyed only with both flags" || ko "uninstall datasets"

echo "risultato: $PASS ok, $FAIL falliti (cartella $T)"
[ "$FAIL" = 0 ]
