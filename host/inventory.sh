#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# inventory.sh -- Vigilantes Phase 0 (G0.1): read-only inventory of the host.
#
# Writes nothing, loads nothing, starts nothing, does not refresh the pkg catalogue. Run it as root for the
# complete picture (zpool status -v, pkg lock -l, SMART are root-only); as a normal user those sections say
# "needs root". Output: Markdown on stdout.
#
# Light on the USB disks (brief R11): on da0 (the noble chroot) it lists one directory and reads a few
# symbolic links; it never walks a tree there.
#
# Usage: sh inventory.sh [--noble <path>] > inventory-<date>.md
set -eu

NOBLE=/mnt/da0p2/Backup/compat/noble
COMPAT=/compat/linux
while [ $# -gt 0 ]; do
	case "$1" in
	--noble) [ $# -ge 2 ] || { echo "--noble wants a path" >&2; exit 64; }; NOBLE=$2; shift 2 ;;
	-h|--help) sed -n '3,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "unknown option: $1" >&2; exit 64 ;;
	esac
done

ROOT=0
[ "$(id -u)" -eq 0 ] && ROOT=1

h() { printf '\n## %s\n\n' "$*"; }
code() { printf '```\n'; "$@" 2>&1 || true; printf '```\n'; }
rootonly() { if [ $ROOT -eq 1 ]; then code "$@"; else printf '(needs root: `%s`)\n' "$*"; fi; }

printf '# Vigilantes inventory\n\nTaken %s on %s by uid %s. Read-only.\n' \
    "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$(hostname)" "$(id -u)"

# ------------------------------------------------------------------ 1. versions and kernel identity
h "1. Versions and kernel identity (brief §1)"
code sh -c '
	echo "freebsd-version -kru: $(freebsd-version -k) / $(freebsd-version -r) / $(freebsd-version -u)"
	echo "uname -v: $(uname -v)"
	echo "uname -K -U: $(uname -K) $(uname -U)"
	echo "uname -i: $(uname -i)"
	echo "kern.bootfile: $(sysctl -n kern.bootfile)"
	echo "kernel sha256: $(sha256 -q "$(sysctl -n kern.bootfile)")"
	echo "/bin/sh: $(file -b /bin/sh)"
	pkg -vv 2>/dev/null | grep -E "^(ABI|OSVERSION)" | tr -s " "
	if sysctl -N debug.witness.watch >/dev/null 2>&1; then echo "WITNESS: present"; else echo "WITNESS: absent"; fi'

# ------------------------------------------------------------------ 2. CPU, memory, racct
h "2. CPU, memory, racct"
code sh -c '
	echo "hw.model: $(sysctl -n hw.model)"
	echo "hw.ncpu: $(sysctl -n hw.ncpu)"
	echo "hw.physmem: $(sysctl -n hw.physmem | awk "{printf \"%.1f GB\", \$1/1073741824}")"
	echo "kern.racct.enable: $(sysctl -n kern.racct.enable 2>/dev/null || echo "absent (racct not in kernel)")"
	echo "vm.loadavg: $(sysctl -n vm.loadavg)"
	echo "cpuset of this shell: $(cpuset -g -p $$ | sed -n "1s/.*mask: //p")"'

# ------------------------------------------------------------------ 3. the GPU
h "3. The 2080 Ti: PCI functions, pptdevs, vmm"
code sh -c '
	pciconf -l | grep -E "vendor=0x10de"
	echo
	for v in pptdevs pptdevs2 pptdevs3; do x=$(kenv -q $v 2>/dev/null || true); [ -n "$x" ] && echo "$v=\"$x\""; done
	echo "hw.vmm.ppt.devices: $(sysctl -n hw.vmm.ppt.devices 2>/dev/null || echo "vmm not loaded")"
	echo "/dev/vmm: $(ls /dev/vmm 2>/dev/null | tr "\n" " ")"
	echo "bhyve processes (arguments hidden by setproctitle):"
	ps -ax -o pid= -o comm= -o args= | awk "\$2 == \"bhyve\" { \$2 = \"\"; print \"  \" \$0 }"
	echo "nvidia units: $(sysctl -N dev.nvidia 2>/dev/null | sed -n "s/^dev\.nvidia\.\([0-9]*\)\.%parent$/nvidia\1/p" | tr "\n" " ")"
	ls -l /dev/nvidia* 2>/dev/null || echo "no /dev/nvidia*"'

# ------------------------------------------------------------------ 4. NVIDIA packages and modules
h "4. NVIDIA packages and modules (V0)"
code sh -c '
	pkg query "%n-%v" 2>/dev/null | grep -i -E "nvidia|widevine|^drm-" || true
	echo
	for p in nvidia-kmod nvidia-driver linux-nvidia-libs; do
		if pkg info -e $p 2>/dev/null; then
			pkg query "%n %v %At=%Av" $p 2>/dev/null | grep -E "FreeBSD_version|build_timestamp" || pkg query "%n %v" $p
		else
			echo "$p: not installed"
		fi
	done
	echo
	for d in $(sysctl -n kern.module_path | tr ";" " "); do ls -l "$d"/nvidia*.ko 2>/dev/null; done
	f=$(for d in $(sysctl -n kern.module_path | tr ";" " "); do [ -f "$d/nvidia.ko" ] && { echo "$d/nvidia.ko"; break; }; done)
	if [ -n "$f" ]; then
		p=$(pkg which -q "$f" 2>/dev/null || true)
		echo "$f from package: ${p:-unknown}"
		c=${p%%_*}; c=${c%%,*}; c=${c##*.}
		k=$(uname -K)
		case "$c" in
		[0-9][0-9][0-9][0-9][0-9][0-9][0-9])
			m=$(( (c / 100000 + 1) * 100000 - 1 ))
			if [ "$k" -lt "$c" ] || [ "$k" -gt "$m" ]; then
				echo "built for $c, valid for $c-$m: the running kernel $k REFUSES it (MODULE_KERNEL_MAXVER)"
			else
				echo "built for $c, valid for $c-$m: the running kernel $k accepts it"
			fi ;;
		*) echo "build version not derivable from the package name" ;;
		esac
	fi
	echo "kldstat nvidia: $(kldstat -q -m vgapci/nvidia && echo loaded || echo "not loaded")"
	echo "nvidia-modeset loaded: $(kldstat -q -n nvidia-modeset && echo yes || echo no)"'
printf '\nLocked packages:\n'
rootonly pkg lock -l

# ------------------------------------------------------------------ 5. Linux NVIDIA libraries (read only)
h "5. NVIDIA libraries for Linux: /compat/linux and noble (inventory only, never written)"
libs() {	# $1 directory: NVIDIA library versions present and where the main symlinks point
	d=$1
	if [ ! -d "$d" ]; then echo "$d: absent"; return; fi
	echo "$d:"
	ls "$d" 2>/dev/null | sed -E -n 's/^(lib(cuda|nvidia-ml|nvidia-opencl|nvidia-glcore|GLX_nvidia|nvidia-nvvm))\.so\.([0-9][0-9.]*[0-9])$/  \1 \3/p' | sort
	for l in libcuda.so.1 libnvidia-ml.so.1 libGLX_nvidia.so.0 libnvidia-opencl.so.1; do
		[ -L "$d/$l" ] && echo "  $l -> $(readlink "$d/$l")"
	done
	return 0
}
code libs "$COMPAT/usr/lib64"
code libs "$NOBLE/usr/lib/x86_64-linux-gnu"
code sh -c "head -n 2 '$NOBLE/etc/os-release' 2>/dev/null || echo 'noble: os-release not readable'"

# ------------------------------------------------------------------ 6. jails and devfs
h "6. Jails and devfs rules"
code sh -c '
	jls 2>/dev/null || true
	echo
	ls -l /etc/jail.conf /etc/jail.conf.d 2>/dev/null || echo "no /etc/jail.conf*"
	echo
	echo "devfs rulesets in /etc/devfs.rules:"; grep -n "^\[" /etc/devfs.rules 2>/dev/null || echo "  none"
	echo "rulesets loaded: $(devfs rule showsets 2>/dev/null | tr "\n" " ")"'

# ------------------------------------------------------------------ 7. storage
h "7. Storage: pools, usable space, disks and transport"
code sh -c '
	zpool list -o name,size,alloc,free,cap,frag,health
	echo
	echo "usable space per pool (zfs list AVAIL, what datasets can really use):"
	for p in $(zpool list -H -o name); do zfs list -H -o name,used,avail "$p"; done
	echo
	zpool status -x
	echo
	echo "pool -> disk:"
	for p in $(zpool list -H -o name); do
		for v in $(zpool status -P "$p" 2>/dev/null | awk "\$1 ~ \"^/dev/\" {print \$1}"); do
			n=${v#/dev/}
			g=$(glabel status -s 2>/dev/null | awk -v n="$n" "\$1 == n {print \$3}")
			echo "  $p: $n ${g:+($g)}"
		done
	done
	echo
	camcontrol devlist 2>/dev/null
	nvmecontrol devlist 2>/dev/null || true
	echo
	echo "USB transport errors (CCB) per device and day in /var/log/messages:"
	grep "CCB request completed with an error" /var/log/messages 2>/dev/null | awk "{print \$1, \$2, \$6}" | sort | uniq -c || true'
printf '\nPermanent errors per pool (root):\n'
rootonly sh -c 'for p in $(zpool list -H -o name); do echo "$p: $(zpool status -v $p | sed -n "s/^errors: //p")"; zpool history $p | grep -E "scrub|clear" | tail -n 3; done'

# ------------------------------------------------------------------ 8. official packages Vigilantes would need
h "8. FreeBSD_version of the official packages (local catalogue, not refreshed; never installed)"
code sh -c '
	echo "catalogue files: $(ls -l /var/db/pkg/repos/*/db 2>/dev/null | awk "{print \$6, \$7, \$8, \$9}" | tr "\n" ";")"
	for p in llama-cpp ggml vulkan-loader vulkan-tools python3 python311 nvidia-driver nvidia-kmod pkg; do
		r=$(pkg rquery "%n %v %At=%Av" "$p" 2>/dev/null | grep FreeBSD_version | head -n 1)
		[ -n "$r" ] || r="$p: not in the local catalogue (or no annotation)"
		echo "$r"
	done
	echo "host userland: $(uname -U); a package with FreeBSD_version above it is refused without IGNORE_OSVERSION"'

# ------------------------------------------------------------------ 9. HAMMER2 coexistence (what not to disturb)
h "9. HAMMER2 coexistence snapshot (read only)"
code sh -c '
	echo "h2prova: $( [ -e /dev/vmm/h2prova ] && echo running || echo "not running")"
	for d in /mnt/linuxulator2/vm/hammer2 /mnt/ada2p2/hammer2-prove /mnt/da0p2/Backup/vm/hammer2-immagini; do
		[ -d "$d" ] && echo "protected path present: $d"
	done
	echo "ada2 I/O now (must stay HAMMER2-only):"; iostat -x -w 1 -c 2 ada2 2>/dev/null | tail -n 1'

printf '\n---\nEnd of inventory.\n'
