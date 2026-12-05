#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# nvidia-vulkan.sh -- the NVIDIA Vulkan userland of the runtime jail (decision of 2026-12-02, instead of the
# nvidia-driver package: that one needs xorg-server, mesa and three LLVMs). From the NVIDIA tarball of the
# pinned x11/nvidia-driver (the same 620.73.04 as the host's nvidia-kmod), checked against the port's distinfo,
# only the FreeBSD libraries the Vulkan ICD loads and nvidia_icd.json, into the jail's own /usr/local (no
# libglvnd, no X, no libmap: nothing else in the jail uses OpenGL). The jail runs ldconfig at start.
#
# Usage: nvidia-vulkan.sh [--prova]      (root)
set -eu
CONF=${VIGILANTES_CONF:-/usr/local/etc/rc.conf.d/vigilantes}
PORTS=${VIGILANTES_PORTS:-/usr/local/vigilantes/src/ports}
PROVA=0
case "${1:-}" in "") ;; --prova) PROVA=1 ;; *) sed -n '3,11p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;; esac
# shellcheck disable=SC1090
. "$CONF"
root=${vigilantes_root:?vigilantes_root missing in $CONF}
J=$root/jail/vigilantes
DIST=$root/distfiles
P=$PORTS/x11/nvidia-driver
ver=$(make -C "$P" -V NVIDIA_DISTVERSION 2>/dev/null || true)
[ -n "$ver" ] || ver=$(make -C "$P" -V PORTVERSION)
name=NVIDIA-FreeBSD-x86_64-$ver
tarball=$DIST/$name.tar.xz
[ -r "$tarball" ] || { echo "nvidia-vulkan: no $tarball (run jail/build/fetch.sh)" >&2; exit 1; }
want=$(sed -n "s/^SHA256 ($name.tar.xz) = //p" "$P/distinfo")
have=$(sha256 -q "$tarball")
[ -n "$want" ] && [ "$want" = "$have" ] || { echo "nvidia-vulkan: sha256 of $tarball is $have, distinfo says $want" >&2; exit 1; }
echo "tarball $name.tar.xz: sha256 $have = distinfo"

# the ICD and what it loads; it creates the Vulkan instance through EGL (libEGL.so.1 of libglvnd, which
# finds libEGL_nvidia through obj/10_nvidia.json): without them "Could not get vkCreateInstance" (2026-12-03)
LIBS="libGLX_nvidia.so.0 libnvidia-glcore.so.1 libnvidia-glsi.so.1 libnvidia-glvkspirv.so.1 libnvidia-gpucomp.so.1 libnvidia-tls.so.1 libEGL_nvidia.so.0 libnvidia-eglcore.so.1 libnvidia-ml.so.1"
# nvidia-smi (with libnvidia-ml): VRAM, temperature, power, throttling and Xid for the Phase 1 measures (Q1, Q7)
T=$(mktemp -d -t vgnvvk)
files="$name/nvidia_icd.json $name/obj/10_nvidia.json $name/obj/nvidia-smi"
for l in $LIBS; do files="$files $name/obj/$l"; done
# shellcheck disable=SC2086
tar -xJf "$tarball" -C "$T" $files
[ "$PROVA" = 1 ] || install -d -m 0755 "$J/usr/local/lib"
for l in $LIBS; do
	if [ "$PROVA" = 1 ]; then echo "would install $l -> $J/usr/local/lib/$l"
	else install -o root -g wheel -m 0444 "$T/$name/obj/$l" "$J/usr/local/lib/$l"; fi
done
if [ "$PROVA" = 1 ]; then echo "would install nvidia_icd.json -> $J/usr/local/share/vulkan/icd.d/"; cat "$T/$name/nvidia_icd.json"
else
	install -d -m 0755 "$J/usr/local/share/vulkan/icd.d"
	install -o root -g wheel -m 0444 "$T/$name/nvidia_icd.json" "$J/usr/local/share/vulkan/icd.d/nvidia_icd.json"
	install -d -m 0755 "$J/usr/local/bin"
	install -o root -g wheel -m 0555 "$T/$name/obj/nvidia-smi" "$J/usr/local/bin/nvidia-smi"
	install -d -m 0755 "$J/usr/local/share/glvnd/egl_vendor.d"
	install -o root -g wheel -m 0444 "$T/$name/obj/10_nvidia.json" "$J/usr/local/share/glvnd/egl_vendor.d/10_nvidia.json"
	echo "$ver" > "$T/version"
	install -o root -g wheel -m 0444 "$T/version" "$J/usr/local/share/vulkan/icd.d/.nvidia-version"
fi
echo "done: NVIDIA $ver Vulkan userland in $J/usr/local"
