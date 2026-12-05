#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# phase0-jail-sim.sh -- tests of jail/setup-roots.sh, jail/build.sh and jail/nvidia-vulkan.sh with fake
# make, pw, install, chown, id, jls, jail, jexec, cpuset, pkg, all in a temporary directory: the dataset
# root, the database and the ports clone are temporary too. Each fake logs its arguments in brackets.
#
# Usage: sh tests/phase0-jail-sim.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
J=${VIGILANTES_SIM_JAILDIR:-$QUI/jail}
T=$(mktemp -d -t vp0-sim)
B=$T/bin
mkdir -p "$B" "$T/root/jail" "$T/root/build" "$T/root/repo" "$T/db" "$T/src/x" "$T/ports/x11/nvidia-driver"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $*"; }
ko() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }

# a fake that logs "[name][arg]..." into $T/log
fake() {	# fake <name> [shell code run after logging]
	printf '#!/bin/sh\n{ printf "[%s]"; for a; do printf "[%%s]" "$a"; done; echo; } >>%s/log\n%s\n' "$1" "$T" "${2:-}" >"$B/$1"
	chmod +x "$B/$1"
}
# make: distribution creates DESTDIR/etc/rc; -V answers the NVIDIA version
fake make 'for a; do case $a in DESTDIR=*) mkdir -p "${a#DESTDIR=}/etc"; : > "${a#DESTDIR=}/etc/rc";; esac; done
case "$*" in *NVIDIA_DISTVERSION*) echo 9.9.9;; esac
[ -n "${MAKEOBJDIRPREFIX:-}" ] && echo "[objprefix][$MAKEOBJDIRPREFIX]" >>'"$T"'/log; exit 0'
# pw: usershow/groupshow fail until useradd/groupadd ran
fake pw 'case "$*" in *groupshow*) [ -e '"$T"'/pw.group ];; *usershow*) [ -e '"$T"'/pw.user ];; *groupadd*) : > '"$T"'/pw.group;; *useradd*) : > '"$T"'/pw.user;; esac'
# install: -d makes the directories, otherwise copies the files to the last argument (owners ignored)
fake install 'd=0; set -- "$@"; files=""; while [ $# -gt 0 ]; do case $1 in -d) d=1;; -o|-g|-m) shift;; -*) ;; *) files="$files
$1";; esac; shift; done
if [ $d = 1 ]; then printf "%s\n" "$files" | while read -r f; do [ -n "$f" ] && mkdir -p "$f"; done; exit 0; fi
last=$(printf "%s\n" "$files" | tail -1); printf "%s\n" "$files" | sed "\$d" | while read -r f; do [ -n "$f" ] && cp "$f" "$last"; done'
fake chown
fake id 'echo 0'
fake cpuset 'echo "pid -1 mask: 14, 15"; echo "pid -1 domain policy: first-touch mask: 0"'
fake jls 'exit 1'
fake jail
fake jexec 'case "$*" in *"ifconfig -l"*) echo lo0;; *"/usr/ports/misc/rotto"*) exit 1;; esac; exit 0'
fake pkg

cat >"$T/conf" <<FINECONF
vigilantes_root=$T/root
vigilantes_db=$T/db
vigilantes_kernobj=$T/obj$T/src/amd64.amd64/sys/VMMSNOOP
FINECONF
export PATH="$B:$PATH" VIGILANTES_CONF=$T/conf VIGILANTES_SRC=$T/src VIGILANTES_PORTS=$T/ports
export VIGILANTES_JAILCONF=$T/jail.conf VIGILANTES_JAILPREP=$B/prep VIGILANTES_LOGDIR=$T/logs
fake prep

# --- setup-roots.sh ---
rc=0; sh "$J/setup-roots.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && [ ! -e "$T/log" ] && ok "setup-roots: no .vigilantes-db, refused before any step" || ko "no db mark: rc=$rc"
: > "$T/db/.vigilantes-db"
sh "$J/setup-roots.sh" --prova >"$T/prova.out" 2>&1
! grep -qv '^\[jls\]' "$T/log" 2>/dev/null && [ -z "$(ls "$T/root/jail")" ] && grep -q "would: env MAKEOBJDIRPREFIX='$T/obj' make" "$T/prova.out" &&
    ok "setup-roots --prova: shows, runs nothing, writes nothing under the root" || ko "--prova: $(ls "$T/root/jail"; cat "$T/log" 2>/dev/null)"
sh "$J/setup-roots.sh" >"$T/run1.out" 2>&1
[ "$(grep -c '^\[make\].*\[distrib-dirs\]\[distribution\]' "$T/log")" = 3 ] && grep -qx "\[objprefix\]\[$T/obj\]" "$T/log" &&
    ok "three roots from distrib-dirs+distribution, obj prefix from the kernel's obj directory" || ko "make: $(grep make "$T/log")"
for n in vigilantes vgsbx vgbuild; do [ -s "$T/root/jail/$n/etc/rc.conf" ] || ko "no rc.conf in $n"; done
grep -qx 'vigilantesd_enable="YES"' "$T/root/jail/vigilantes/etc/rc.conf" && grep -qx 'vigilantes_llm_enable="NO"' "$T/root/jail/vigilantes/etc/rc.conf" &&
    ! grep -q vigilantesd "$T/root/jail/vgbuild/etc/rc.conf" && ok "rc.conf: vigilantesd on, llama-server off (the host starts it), nothing in vgbuild" || ko "rc.conf"
[ -d "$T/root/jail/vigilantes/var/db/models" ] && [ -d "$T/root/jail/vgbuild/usr/obj/kernel" ] && [ -d "$T/root/jail/vgsbx/out" ] &&
    ok "mount points of jail.conf" || ko "mount points"
[ -f "$T/root/jail/vigilantes/usr/local/vigilantes/jail/vigilantesd/vigilantesd.py" ] && [ -f "$T/root/jail/vigilantes/usr/local/vigilantes/jail/prompts/system.md" ] &&
    [ -f "$T/root/jail/vigilantes/usr/local/etc/rc.d/vigilantes_llm" ] && cmp -s "$J/build/make.conf" "$T/root/jail/vgbuild/etc/make.conf" &&
    ok "jail code and rc.d in the runtime jail, make.conf in vgbuild" || ko "code/make.conf"
grep -q '^\[pw\]\[-R\]\[.*/vigilantes\]\[useradd\]\[vigilantesd\]\[-u\]\[870\]' "$T/log" && ok "user vigilantesd 870 in the runtime jail" || ko "pw: $(grep pw "$T/log")"
grep -q "^\[install\]\[-d\]\[-o\]\[870\].*\[$T/db/suggestions\]" "$T/log" && grep -q "^\[install\]\[-d\]\[-o\]\[root\].*\[$T/db/spool\]" "$T/log" &&
    grep -q "^\[chown\]\[870:870\]\[$T/db\]" "$T/log" && [ -d "$T/root/build/.vgbuild" ] &&
    ok "db: host parts root, jail parts 870; the vgbuild mark" || ko "db owners"
: > "$T/log"; sh "$J/setup-roots.sh" >/dev/null 2>&1
! grep -q '^\[make\]' "$T/log" && ! grep -q 'useradd' "$T/log" && ok "second run: /etc and the user kept" || ko "second run: $(grep -e make -e useradd "$T/log")"
sed 's|^vigilantes_kernobj=.*|vigilantes_kernobj=/elsewhere/sys/X|' "$T/conf" >"$T/conf2"
rc=0; VIGILANTES_CONF=$T/conf2 sh "$J/setup-roots.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ok "a kernel obj directory outside the obj tree of /usr/src refused" || ko "foreign kobj: rc=$rc"
fake jls 'exit 0'; : > "$T/log"; rc=0; sh "$J/setup-roots.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ! grep -q '^\[install\]' "$T/log" && ok "setup-roots: refused while a jail runs" || ko "jail running: rc=$rc"
fake jls 'exit 1'

# --- build.sh ---
mkdir -p "$T/root/build/packages/All"; : > "$T/root/build/packages/All/a-1.pkg"; : > "$T/root/build/packages/All/b-2.pkg"
: > "$T/log"
sh "$J/build.sh" ports-mgmt/pkg misc/llama-cpp >"$T/b1.out" 2>&1
grep -q '^\[jail\]\[-f\]\[.*\]\[-c\]\[vgbuild\]' "$T/log" && tail -1 "$T/log" | grep -q '^\[jail\]\[-f\]\[.*\]\[-r\]\[vgbuild\]' &&
    ok "build: jail -c vgbuild, jail -r at the end" || ko "jail: $(grep jail "$T/log")"
[ "$(grep -c '\[jexec\]\[-l\]\[vgbuild\]\[/usr/bin/nice\]\[-n\]\[10\]\[make\]\[-C\]' "$T/log")" = 2 ] &&
    grep '\[jexec\]\[-l\]' "$T/log" | head -1 | grep -q 'ports-mgmt/pkg\]\[package-recursive\]' &&
    ok "build: each port with nice -n 10 make package-recursive, in order" || ko "jexec: $(grep jexec "$T/log")"
[ -e "$T/root/repo/All/a-1.pkg" ] && grep -q "^\[pkg\]\[repo\]\[$T/root/repo\]" "$T/log" && grep -q 'vgbuild interfaces: lo0' "$T/b1.out" &&
    ok "build: packages copied, pkg repo on the repo dataset, interfaces recorded" || ko "repo: $(cat "$T/b1.out")"
: > "$T/log"; rc=0; sh "$J/build.sh" misc/rotto misc/llama-cpp >"$T/b2.out" 2>&1 || rc=$?
[ "$rc" = 1 ] && ! grep -q 'misc/llama-cpp' "$T/log" && tail -1 "$T/log" | grep -q '\[-r\]\[vgbuild\]' && ! grep -q '^\[pkg\]' "$T/log" &&
    ok "build: a failed port stops the run, the jail is still removed, no repo" || ko "failure: rc=$rc $(cat "$T/log")"
fake jls 'exit 0'; : > "$T/log"; rc=0; sh "$J/build.sh" x/y >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ! grep -q '^\[jail\]' "$T/log" && ok "build: refused while vgbuild runs" || ko "running: rc=$rc"
fake jls 'exit 1'; fake id 'echo 1001'; rc=0; sh "$J/build.sh" x/y >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ok "build: root only" || ko "non-root: rc=$rc"
fake id 'echo 0'

# --- nvidia-vulkan.sh ---
N=NVIDIA-FreeBSD-x86_64-9.9.9
mkdir -p "$T/tb/$N/obj" "$T/root/distfiles"
for l in libGLX_nvidia.so.0 libnvidia-glcore.so.1 libnvidia-glsi.so.1 libnvidia-glvkspirv.so.1 libnvidia-gpucomp.so.1 libnvidia-tls.so.1 libEGL_nvidia.so.0 libnvidia-eglcore.so.1 libnvidia-ml.so.1; do
	echo "$l" > "$T/tb/$N/obj/$l"
done
echo '{"ICD": {"library_path": "libGLX_nvidia.so.0"}}' > "$T/tb/$N/nvidia_icd.json"
echo '{"ICD": {"library_path": "libEGL_nvidia.so.0"}}' > "$T/tb/$N/obj/10_nvidia.json"
echo smi > "$T/tb/$N/obj/nvidia-smi"
tar -cJf "$T/root/distfiles/$N.tar.xz" -C "$T/tb" "$N"
echo "SHA256 ($N.tar.xz) = 0000" > "$T/ports/x11/nvidia-driver/distinfo"
rc=0; sh "$J/nvidia-vulkan.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && [ ! -e "$T/root/jail/vigilantes/usr/local/lib/libGLX_nvidia.so.0" ] && ok "vulkan: a tarball that differs from distinfo refused" || ko "sha: rc=$rc"
echo "SHA256 ($N.tar.xz) = $(sha256 -q "$T/root/distfiles/$N.tar.xz")" > "$T/ports/x11/nvidia-driver/distinfo"
mkdir -p "$T/root/jail/vigilantes/usr/local/lib"	# so that an install in --prova would succeed and be seen
rc=0; sh "$J/nvidia-vulkan.sh" --prova >/dev/null 2>&1 || rc=$?
[ "$rc" = 0 ] && [ ! -e "$T/root/jail/vigilantes/usr/local/lib/libGLX_nvidia.so.0" ] && ok "vulkan --prova: nothing installed" || ko "vulkan --prova: rc=$rc"
sh "$J/nvidia-vulkan.sh" >/dev/null 2>&1
[ "$(ls "$T/root/jail/vigilantes/usr/local/lib" | grep -c nvidia)" = 9 ] && grep -q libGLX_nvidia "$T/root/jail/vigilantes/usr/local/share/vulkan/icd.d/nvidia_icd.json" &&
    grep -qx 9.9.9 "$T/root/jail/vigilantes/usr/local/share/vulkan/icd.d/.nvidia-version" &&
    grep -q libEGL_nvidia "$T/root/jail/vigilantes/usr/local/share/glvnd/egl_vendor.d/10_nvidia.json" &&
    [ -f "$T/root/jail/vigilantes/usr/local/bin/nvidia-smi" ] &&
    ok "vulkan: the nine libraries, nvidia-smi, nvidia_icd.json, the EGL vendor file and the version in the runtime jail" || ko "vulkan: $(ls -R "$T/root/jail/vigilantes/usr/local")"


# --- install-runtime.sh ---
fake jls 'exit 1'
: > "$T/log"; rc=0; sh "$J/install-runtime.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ! grep -q '^\[jail\]' "$T/log" && ok "runtime: no repository, refused" || ko "runtime: no repository accepted (rc=$rc)"
mkdir -p "$T/root/repo/All"; : > "$T/root/repo/meta.conf"; : > "$T/root/repo/All/pkg-2.9.4.pkg"
: > "$T/log"; rc=0; sh "$J/install-runtime.sh" --prova >"$T/ir.out" 2>&1 || rc=$?
[ "$rc" = 0 ] && [ ! -e "$T/root/jail/vigilantes/usr/local/etc/pkg/repos/vigilantes.conf" ] && ! grep -q '^\[jail\]' "$T/log" &&
    grep -q 'pkg-2.9.4.pkg' "$T/ir.out" && ok "runtime --prova: shows, installs nothing, starts nothing" || ko "runtime --prova: rc=$rc"
: > "$T/log"; sh "$J/install-runtime.sh" >"$T/ir.out" 2>&1
R=$T/root/jail/vigilantes/usr/local/etc/pkg/repos
for r in FreeBSD FreeBSD-ports FreeBSD-ports-kmods FreeBSD-base; do grep -q "^$r: { enabled: no }" "$R/FreeBSD.conf" || ko "runtime: $r not switched off"; done
grep -q 'url: "file:///var/db/repo"' "$R/vigilantes.conf" && ok "runtime: only the local repository, every official one off" || ko "runtime: repos"
grep -q '^\[jail\]\[-f\]\[.*\]\[-c\]\[vigilantes\]' "$T/log" && grep -q '\[jexec\].*\[pkg\]\[add\]\[/var/db/repo/All/pkg-2.9.4.pkg\]' "$T/log" &&
    grep -q '\[jexec\].*\[pkg\]\[install\]\[-y\]\[python3\]\[py312-sqlite3\]\[libX11\]\[libXext\]\[libglvnd\]\[vulkan-tools\]\[llama-cpp\]' "$T/log" && tail -1 "$T/log" | grep -q '\[-r\]\[vigilantes\]' &&
    ok "runtime: jail started, pkg from the repo, the three packages, jail removed" || ko "runtime: $(cat "$T/log")"
fake jls 'exit 0'; : > "$T/log"; rc=0; sh "$J/install-runtime.sh" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ! grep -q '^\[jail\]' "$T/log" && ok "runtime: refused while the jail runs" || ko "runtime running: rc=$rc"
fake jls 'exit 1'
# --- jail rc.d: never ${name}_user (rc.subr would run daemon itself through su, and daemon -u then fails)
! grep -n -E '^: \$\{[a-z_]+_user:=' "$J/rc.d/"* >/dev/null && ok "jail rc.d: no \${name}_user, daemon starts as root and drops with -u" || ko "jail rc.d: $(grep -n _user "$J/rc.d/"*)"

echo "risultato: $PASS ok, $FAIL falliti (cartella $T)"
[ "$FAIL" = 0 ]
