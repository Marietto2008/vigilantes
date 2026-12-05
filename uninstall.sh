#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# uninstall.sh -- removes the host footprint of Vigilantes that install.sh put in place, reading the same
# host/manifest (brief v5, §3, R1). It mirrors install.sh: what install.sh would not create, this does not
# remove (the system directories it may have made, like /usr/local/etc/rc.conf.d, stay).
#
# Usage:
#   sh uninstall.sh --prova                          show every action, change nothing (any user)
#   sh uninstall.sh                                  stop the service and its jails; remove the files, the
#                                                    empty directories and the vgprobe user (root)
#   sh uninstall.sh --logs                           also /var/log/vigilantes and its logs
#   sh uninstall.sh --datasets --destroy-data        also destroy the datasets of §3, with the models and
#                                                    the database: both flags, on purpose
#
# The configuration file (rc.conf.d/vigilantes, the owner's) is printed before it is removed. Nothing here
# touches the kernel: install.sh never replaced a package.
#
# For the tests: VIGILANTES_DESTDIR, VIGILANTES_PW, VIGILANTES_ZFS, VIGILANTES_SERVICE, VIGILANTES_RM,
# VIGILANTES_RMDIR (the commands).
set -eu

QUI=$(cd "$(dirname "$0")" && pwd)
MANIFEST=$QUI/host/manifest
DESTDIR=${VIGILANTES_DESTDIR:-}
PW=${VIGILANTES_PW:-pw}
ZFS=${VIGILANTES_ZFS:-zfs}
SERVICE=${VIGILANTES_SERVICE:-service}
RM=${VIGILANTES_RM:-rm -f}
RMDIR=${VIGILANTES_RMDIR:-rmdir}
CONF=$QUI/host/rc.conf.d/vigilantes

PROVA=0; LOGS=0; DATASETS=0; DESTROY=0
for a in "$@"; do
	case "$a" in
	--prova) PROVA=1 ;;
	--logs) LOGS=1 ;;
	--datasets) DATASETS=1 ;;
	--destroy-data) DESTROY=1 ;;
	*) sed -n '3,19p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;;
	esac
done
if [ "$DATASETS" != "$DESTROY" ]; then
	echo "uninstall.sh: --datasets and --destroy-data go together" >&2; exit 64
fi
[ "$PROVA" = 1 ] || [ "$(id -u)" = 0 ] || [ -n "$DESTDIR" ] || { echo "uninstall.sh: run it as root, or with --prova" >&2; exit 77; }

say() { echo "$*"; }
act() {
	d=$1; shift
	if [ "$PROVA" = 1 ]; then say "would $d"; else say "$d"; "$@"; fi
}
items() { grep -v '^#' "$MANIFEST" | grep -v '^[[:space:]]*$'; }

# the service and its jails first
if [ -z "$DESTDIR" ] && [ -e /usr/local/etc/rc.d/vigilantes ]; then
	act "stop the service and its jails" $SERVICE vigilantes onestop || true
fi

# the items, last first
items | tail -r | while IFS='	' read -r kind src dest mode owner scope what; do
	t=$DESTDIR$dest
	case "$kind" in
	file|conf)
		[ -e "$t" ] || { say "$dest is not there"; continue; }
		if [ "$kind" = conf ]; then
			say "--- $dest, as it was:"; cat "$t"; say "---"
		fi
		# shellcheck disable=SC2086
		act "remove $dest" $RM "$t" ;;
	dir)
		[ -d "$t" ] || { say "directory $dest is not there"; continue; }
		if [ "$dest" = /var/log/vigilantes ] && [ "$LOGS" = 1 ]; then
			for l in "$t"/*; do
				[ -e "$l" ] || continue
				# shellcheck disable=SC2086
				act "remove $dest/$(basename "$l")" $RM "$l"
			done
		fi
		if [ "$PROVA" = 1 ] || [ -z "$(ls -A "$t")" ]; then
			act "remove the directory $dest" $RMDIR "$t"
		else
			say "directory $dest is not empty: left (use --logs for the logs)"
		fi ;;
	user)
		if $PW usershow "$dest" >/dev/null 2>&1; then
			act "remove the user $dest" $PW userdel "$dest"
		else
			say "user $dest is not there"
		fi
		if $PW groupshow "$dest" >/dev/null 2>&1; then act "remove the group $dest" $PW groupdel "$dest"; fi ;;
	esac
done

if [ "$DATASETS" = 1 ]; then
	# shellcheck disable=SC1090
	. "$CONF"
	[ -r /usr/local/etc/rc.conf.d/vigilantes ] && [ -z "$DESTDIR" ] && . /usr/local/etc/rc.conf.d/vigilantes
	ds=${vigilantes_dataset:?}
	case "$ds" in */vigilantes) ;; *) echo "uninstall.sh: refusing to destroy $ds: not a .../vigilantes dataset" >&2; exit 1 ;; esac
	if $ZFS list -H -o name "$ds" >/dev/null 2>&1; then
		act "destroy $ds and its children (models, database, builds)" $ZFS destroy -r "$ds"
	else
		say "$ds is not there"
	fi
fi
say "done"
