#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# setup-roots.sh -- Phase 0: the roots of the three jails of Vigilantes (brief v5, §5.1) in the jail dataset,
# and the subdirectories of the database that jail.conf mounts again read-only (they must exist before
# jail -c). Run as root on the host.
#
# Each root gets the hierarchy of `make distrib-dirs` and the /etc, /var, /root of `make distribution`, from
# /usr/src and the obj tree of the INSTALLED world: the same world the jails mount read-only (brief: "/etc
# from the etc tree of a 16.0-CURRENT base distribution"; this one is exactly the host's, 1600032). The base
# directories stay empty: jail.conf mounts the host's over them. Then the mount points of jail.conf and the
# jail's own rc.conf. The runtime jail also gets its user vigilantesd (uid/gid 870), the jail side of the
# code (jail/vigilantesd, jail/prompts) and its two rc.d scripts; vgbuild gets jail/build/make.conf.
#
# Idempotent: a root that already has /etc/rc keeps its /etc; mount points, rc.conf, code and make.conf are
# written again. Nothing is deleted.
#
# Usage: setup-roots.sh [--prova]
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
CONF=${VIGILANTES_CONF:-/usr/local/etc/rc.conf.d/vigilantes}
SRC=${VIGILANTES_SRC:-/usr/src}
PROVA=0
case "${1:-}" in
"") ;;
--prova) PROVA=1 ;;
*) sed -n '3,19p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;;
esac
# shellcheck disable=SC1090
. "$CONF"
root=${vigilantes_root:?vigilantes_root missing in $CONF}
kobj=${vigilantes_kernobj:?vigilantes_kernobj missing in $CONF}
db=${vigilantes_db:?vigilantes_db missing in $CONF}
[ -e "$db/.vigilantes-db" ] || { echo "setup-roots: $db is not the database (no .vigilantes-db): datasets first" >&2; exit 1; }
[ -d "$root/jail" ] || { echo "setup-roots: no $root/jail" >&2; exit 1; }
for n in vigilantes vgsbx vgbuild; do
	! jls -j "$n" > /dev/null 2>&1 || { echo "setup-roots: the jail $n is running: its mount points are in use" >&2; exit 1; }
done

# MAKEOBJDIRPREFIX of the installed world, from the running kernel's obj directory:
# <prefix><realpath of /usr/src>/<arch>/sys/<CONF>
rsrc=$(realpath "$SRC")
case "$kobj" in
*"$rsrc"/*/sys/*) objprefix=${kobj%%"$rsrc"/*} ;;
*) echo "setup-roots: $kobj is not under the obj tree of $rsrc" >&2; exit 1 ;;
esac
[ -n "$objprefix" ] || objprefix=/usr/obj

UID_VGD=870
T=$(mktemp -d -t vgroots)	# the rc.conf files before install (also with --prova: nothing under $root)
fai() {		# a step that changes the host: shown with --prova, run otherwise
	if [ "$PROVA" = 1 ]; then echo "would: $*"; else eval "$@"; fi
}

for name in vigilantes vgsbx vgbuild; do
	d=$root/jail/$name
	echo "== $name: $d"
	if [ -e "$d/etc/rc" ]; then
		echo "   /etc already there: kept"
	else
		fai "mkdir -p '$d'"
		fai "env MAKEOBJDIRPREFIX='$objprefix' make -C '$SRC' distrib-dirs distribution DESTDIR='$d' > '$root/jail/$name-distribution.log' 2>&1"
	fi
	# mount points of jail.conf (the base ones come from distrib-dirs)
	case $name in
	vigilantes) pts="var/db/vigilantes var/db/models var/db/repo var/crash-host usr/src usr/local/etc/vigilantes" ;;
	vgsbx) pts="in out usr/local" ;;
	vgbuild) pts="usr/src usr/obj/kernel usr/ports distfiles build" ;;
	esac
	for p in $pts; do fai "install -d -m 0755 '$d/$p'"; done

	rc=$d/etc/rc.conf
	{
		echo "# rc.conf of the jail $name (Vigilantes, written by jail/setup-roots.sh: edits are overwritten)"
		echo 'sendmail_enable="NONE"'
		echo 'cron_enable="NO"'
		echo 'clear_tmp_enable="NO"'
		case $name in
		vigilantes)
			echo 'syslogd_flags="-ss"'
			echo 'vigilantesd_enable="YES"'
			echo '# llama-server is started and stopped by the host (vigilantes-gpu: onestart/onestop)'
			echo 'vigilantes_llm_enable="NO"' ;;
		*)	echo 'syslogd_enable="NO"' ;;
		esac
	} > "$T/rc.conf.$name"
	fai "install -m 0644 '$T/rc.conf.$name' '$rc'"

	case $name in
	vigilantes)
		if [ "$PROVA" = 1 ] || ! pw -R "$d" groupshow vigilantesd > /dev/null 2>&1; then
			fai "pw -R '$d' groupadd vigilantesd -g $UID_VGD"
		fi
		if [ "$PROVA" = 1 ] || ! pw -R "$d" usershow vigilantesd > /dev/null 2>&1; then
			fai "pw -R '$d' useradd vigilantesd -u $UID_VGD -g vigilantesd -d /nonexistent -s /usr/sbin/nologin -c 'Vigilantes'"
		fi
		fai "install -d -m 0755 '$d/usr/local/vigilantes/jail' '$d/usr/local/etc/rc.d'"
		fai "tar -C '$HERE' -cf - vigilantesd prompts | tar -C '$d/usr/local/vigilantes/jail' -xf -"
		fai "install -m 0555 '$HERE/rc.d/vigilantesd' '$HERE/rc.d/vigilantes_llm' '$d/usr/local/etc/rc.d/'"
		;;
	vgbuild)
		fai "install -m 0644 '$HERE/build/make.conf' '$d/etc/make.conf'"
		;;
	esac
done

# the database: the parts the host writes (mounted again read-only in the runtime jail) root-owned; the
# directory itself and the parts the jail writes owned by vigilantesd (uid 870)
for p in spool probes decisions applied facts questions state sbx-in; do
	fai "install -d -o root -g wheel -m 0755 '$db/$p'"
done
for p in suggestions answers notices outbox outbox/probes; do
	fai "install -d -o $UID_VGD -g $UID_VGD -m 0755 '$db/$p'"
done
fai "chown $UID_VGD:$UID_VGD '$db'"
# the mark jail/build/make.conf tests (exists(/build/.vgbuild)): only inside vgbuild
fai "install -d -o root -g wheel -m 0755 '$root/build/.vgbuild'"
echo "done"
