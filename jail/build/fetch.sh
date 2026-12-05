#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# fetch.sh -- on the host, before a vgbuild run (brief v5, §5.2): the source archives of the ports of
# jail/build/ports and of all their dependencies, with the options of jail/build/make.conf, into the distfiles
# dataset; and the NVIDIA tarball of x11/nvidia-driver (for jail/nvidia-vulkan.sh). It writes only DISTDIR:
# options come from make.conf, PORT_DBDIR points nowhere. Run as the unprivileged user that owns the dataset.
#
# Usage: fetch.sh
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
CONF=${VIGILANTES_CONF:-/usr/local/etc/rc.conf.d/vigilantes}
# shellcheck disable=SC1090
. "$CONF"
PORTS=${VIGILANTES_PORTS:-/usr/local/vigilantes/src/ports}
DIST=${vigilantes_root:?vigilantes_root missing in $CONF}/distfiles
[ -w "$DIST" ] || { echo "fetch.sh: $DIST is not writable by $(id -un)" >&2; exit 1; }
export __MAKE_CONF="$HERE/make.conf" PORT_DBDIR=/nonexistent PORTSDIR="$PORTS" DISTDIR="$DIST" BATCH=yes
grep -v -e '^#' -e '^$' "$HERE/ports" | while read -r o; do
	echo "== $o"
	make -C "$PORTS/$o" fetch-recursive
done
echo "== x11/nvidia-driver (the tarball only)"
make -C "$PORTS/x11/nvidia-driver" fetch
echo "done: $(find "$DIST" -type f | wc -l | tr -d ' ') files, $(du -sh "$DIST" | cut -f1)"
