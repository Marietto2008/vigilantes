#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# build.sh -- one vgbuild run (brief v5, §5.2), started by `vigilantes build` (root, already on the cpuset of
# Vigilantes): the devfs rules and the variables file (vigilantes-jailprep), jail -c vgbuild, inside it under
# nice -n 10 the packages of jail/build/ports with all their dependencies (offline: a vnet with no interface;
# BATCH; the distfiles fetched before by jail/build/fetch.sh), jail -r vgbuild. Then, on the host, the packages
# are copied into the repo dataset and indexed with pkg repo. Nothing is deleted.
#
# Usage: build.sh [origin ...]      (default: the list in jail/build/ports)
# Log: /var/log/vigilantes/build-<time>.log (VIGILANTES_LOGDIR for the tests)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
CONF=${VIGILANTES_CONF:-/usr/local/etc/rc.conf.d/vigilantes}
JC=${VIGILANTES_JAILCONF:-/usr/local/etc/vigilantes/jail.conf}
PREP=${VIGILANTES_JAILPREP:-/usr/local/vigilantes/host/vigilantes-jailprep}
# shellcheck disable=SC1090
. "$CONF"
root=${vigilantes_root:?vigilantes_root missing in $CONF}
[ "$(id -u)" = 0 ] || { echo "build.sh: root only" >&2; exit 1; }
[ -d "$root/build/.vgbuild" ] || { echo "build.sh: no $root/build/.vgbuild (jail/setup-roots.sh first)" >&2; exit 1; }
if [ $# -gt 0 ]; then list=$*; else list=$(grep -v -e '^#' -e '^$' "$HERE/build/ports"); fi
LOGDIR=${VIGILANTES_LOGDIR:-/var/log/vigilantes}
mkdir -p "$LOGDIR"
LOG=$LOGDIR/build-$(date +%Y%m%d-%H%M%S).log
say() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }

jls -j vgbuild > /dev/null 2>&1 && { echo "build.sh: vgbuild is already running" >&2; exit 1; }
"$PREP" >> "$LOG" 2>&1
install -d -m 0755 "$root/build/work" "$root/build/packages" "$root/build/db/ports"
say "start: CPUs $(cpuset -g | sed -n '1s/.*mask: //p'), ports: $(echo $list)"
jail -f "$JC" -c vgbuild >> "$LOG" 2>&1
trap 'jail -f "$JC" -r vgbuild >> "$LOG" 2>&1 || true' EXIT
say "vgbuild interfaces: $(jexec vgbuild ifconfig -l)"

for o in $list; do
	say "== $o"
	t=$(date +%s)
	if ! jexec -l vgbuild /usr/bin/nice -n 10 make -C "/usr/ports/$o" package-recursive >> "$LOG" 2>&1; then
		say "FAILED $o after $(( $(date +%s) - t )) s (log $LOG)"
		exit 1
	fi
	say "ok $o in $(( $(date +%s) - t )) s"
done

install -d -m 0755 "$root/repo/All"
cp -p "$root"/build/packages/All/*.pkg "$root/repo/All/"
pkg repo "$root/repo" >> "$LOG" 2>&1
say "repository: $(ls "$root/repo/All" | wc -l | tr -d ' ') packages in $root/repo"
