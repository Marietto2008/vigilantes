#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# install-runtime.sh -- Phase 0: the packages of the runtime jail, only from the local repository (brief v5,
# §5.2: llama-cpp, vulkan-tools, python3 and what they need to run, no build dependencies; R5: never the
# official packages). The jail's pkg sees one repository, file:///var/db/repo (the repo dataset, read-only);
# every FreeBSD repository of the base configuration is switched off. pkg itself is added from the same
# repository. The jail is started for this and removed at the end: the service starts it afterwards.
# The list of installed packages goes to <jail>/var/db/vigilantes-packages.txt.
#
# Usage: install-runtime.sh [--prova]      (root; the jail must not be running)
set -eu
CONF=${VIGILANTES_CONF:-/usr/local/etc/rc.conf.d/vigilantes}
JC=${VIGILANTES_JAILCONF:-/usr/local/etc/vigilantes/jail.conf}
PREP=${VIGILANTES_JAILPREP:-/usr/local/vigilantes/host/vigilantes-jailprep}
PKGS="python3 py312-sqlite3 libX11 libXext libglvnd vulkan-tools llama-cpp"
PROVA=0
case "${1:-}" in "") ;; --prova) PROVA=1 ;; *) sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;; esac
# shellcheck disable=SC1090
. "$CONF"
root=${vigilantes_root:?vigilantes_root missing in $CONF}
J=$root/jail/vigilantes
[ "$(id -u)" = 0 ] || { echo "install-runtime: root only" >&2; exit 1; }
[ -e "$J/etc/rc" ] || { echo "install-runtime: no root in $J (jail/setup-roots.sh first)" >&2; exit 1; }
[ -e "$root/repo/meta.conf" ] || [ -e "$root/repo/packagesite.pkg" ] || { echo "install-runtime: no repository in $root/repo (vigilantes build first)" >&2; exit 1; }
pkgfile=$(cd "$root/repo/All" && ls pkg-[0-9]*.pkg 2>/dev/null | tail -1)
[ -n "$pkgfile" ] || { echo "install-runtime: no pkg package in $root/repo/All" >&2; exit 1; }
jls -j vigilantes > /dev/null 2>&1 && { echo "install-runtime: the jail vigilantes is running (stop the service first)" >&2; exit 1; }

T=$(mktemp -d -t vginst)
cat > "$T/FreeBSD.conf" <<'FINE_REPO_OFF'
# Vigilantes (jail/install-runtime.sh): no official repository in the runtime jail (R5)
FreeBSD: { enabled: no }
FreeBSD-ports: { enabled: no }
FreeBSD-ports-kmods: { enabled: no }
FreeBSD-base: { enabled: no }
FINE_REPO_OFF
cat > "$T/vigilantes.conf" <<'FINE_REPO_ON'
# Vigilantes (jail/install-runtime.sh): the local repository built in vgbuild, mounted read-only
vigilantes: { url: "file:///var/db/repo", signature_type: "none", enabled: yes }
FINE_REPO_ON
if [ "$PROVA" = 1 ]; then
	echo "would install the repository files into $J/usr/local/etc/pkg/repos:"; cat "$T/FreeBSD.conf" "$T/vigilantes.conf"
	echo "would start the jail vigilantes, add /var/db/repo/All/$pkgfile, pkg install -y $PKGS, list, stop the jail"
	exit 0
fi
install -d -m 0755 "$J/usr/local/etc/pkg/repos"
install -m 0644 "$T/FreeBSD.conf" "$T/vigilantes.conf" "$J/usr/local/etc/pkg/repos/"

"$PREP"
jail -f "$JC" -c vigilantes
trap 'jail -f "$JC" -r vigilantes || true' EXIT
jexec -l vigilantes env ASSUME_ALWAYS_YES=yes pkg add "/var/db/repo/All/$pkgfile"
jexec -l vigilantes env ASSUME_ALWAYS_YES=yes pkg update -f
# shellcheck disable=SC2086
jexec -l vigilantes env ASSUME_ALWAYS_YES=yes pkg install -y $PKGS
jexec -l vigilantes service ldconfig restart > /dev/null
jexec -l vigilantes pkg query '%n-%v %R' > "$T/packages.txt"
install -m 0644 "$T/packages.txt" "$J/var/db/vigilantes-packages.txt"
echo "installed: $(wc -l < "$T/packages.txt" | tr -d ' ') packages; the jail is stopped again"
