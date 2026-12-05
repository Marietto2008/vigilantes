#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# check-kmod-source.sh -- Vigilantes Phase 0 (G0.2), read-only.
#
# The running kernel was built from a dirty /usr/src. nvidia-kmod may be built against /usr/src only if that
# tree still matches the kernel (brief §4.2). This script checks, without writing anything:
#   1. /usr/src is on the branch and commit named in the running kernel's ident (uname -v);
#   2. records the uncommitted files (git status --short);
#   3. no header or interface file under /usr/src/sys is newer than the installed kernel;
#   4. the running kernel's build directory exists (its opt_*.h go to KERNBUILDDIR).
# Exit 0 = all pass; 1 = a check failed (stop and ask the owner); 64 = usage.
# Output: Markdown on stdout.
#
# Usage: sh check-kmod-source.sh [--src /usr/src]
set -eu

SRC=/usr/src
while [ $# -gt 0 ]; do
	case "$1" in
	--src) [ $# -ge 2 ] || { echo "--src wants a path" >&2; exit 64; }; SRC=$2; shift 2 ;;
	-h|--help) sed -n '3,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "unknown option: $1" >&2; exit 64 ;;
	esac
done

fail=0
ok() { printf -- '- PASS: %s\n' "$*"; }
ko() { printf -- '- **FAIL**: %s\n' "$*"; fail=1; }

KERNEL=$(sysctl -n kern.bootfile)
IDENT=$(uname -v)
# "FreeBSD 16.0-CURRENT #0 vmm-ottobre-2716932c4984-dirty: Wed Oct 14 ... root@host:/usr/obj/.../sys/CONF";
# since 2026-12-02 the build directory is outside /usr/obj (".../freebsd-main-obj/.../sys/VMMSNOOP").
TAG=$(printf '%s\n' "$IDENT" | awk '{print $4}' | sed 's/:$//')
DIRTY=0
case "$TAG" in *-dirty) DIRTY=1; TAG=${TAG%-dirty} ;; esac
KHASH=${TAG##*-}
KBRANCH=${TAG%-*}
OBJ=$(printf '%s\n' "$IDENT" | sed -n 's/.*@[^ :]*:\(\/[^ ]*\/sys\/[^ /]*\) *$/\1/p')

printf '# check-kmod-source\n\nTaken %s. Read-only.\n\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
printf 'Running kernel: `%s`\n\n' "$IDENT"
printf 'Parsed: branch `%s`, commit `%s`, dirty %s, build directory `%s`, file `%s`\n\n' \
    "$KBRANCH" "$KHASH" "$DIRTY" "${OBJ:-?}" "$KERNEL"

printf '## Checks\n\n'

# 1. branch and commit
if [ ! -d "$SRC/.git" ]; then
	ko "$SRC is not a git work tree"
else
	b=$(git -C "$SRC" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')
	c=$(git -C "$SRC" rev-parse --short=12 HEAD 2>/dev/null || echo '?')
	if [ "$b" = "$KBRANCH" ]; then ok "branch is \`$b\`"; else ko "branch is \`$b\`, the kernel was built from \`$KBRANCH\`"; fi
	case "$c" in
	"$KHASH"*) ok "HEAD is \`$c\`" ;;
	*) ko "HEAD is \`$c\`, the kernel was built from \`$KHASH\`" ;;
	esac
fi

# 2. uncommitted files (recorded, not judged: the kernel itself was built dirty)
printf '\n## Uncommitted files in %s (recorded)\n\n```\n' "$SRC"
git -C "$SRC" status --short 2>/dev/null | head -n 200 || true
n=$(git -C "$SRC" status --short 2>/dev/null | wc -l | tr -d ' ')
printf '```\n%s entries%s\n\n' "$n" "$( [ "$n" -gt 200 ] && echo ' (first 200 shown)')"

# 3. headers and interface files newer than the installed kernel
printf '## Headers and interface files newer than %s\n\n' "$KERNEL"
newer=$(find "$SRC/sys" -newer "$KERNEL" \( -name '*.h' -o -name '*.m' \) 2>/dev/null | head -n 100)
if [ -z "$newer" ]; then
	ok "none"
else
	ko "$(printf '%s\n' "$newer" | wc -l | tr -d ' ') or more files (first 100 below)"
	printf '```\n%s\n```\n' "$newer"
fi

# 4. build directory of the running kernel
printf '\n## Build directory\n\n'
if [ -n "$OBJ" ] && [ -d "$OBJ" ]; then
	ok "\`$OBJ\` exists, $(ls "$OBJ"/opt_*.h 2>/dev/null | wc -l | tr -d ' ') opt_*.h files"
else
	ko "build directory \`${OBJ:-?}\` not found"
fi

printf '\n## Result\n\n'
if [ $fail -eq 0 ]; then
	echo 'All checks pass: nvidia-kmod may be built against this /usr/src with KERNBUILDDIR set to the build directory.'
else
	echo '**At least one check failed: do not build nvidia-kmod; stop and ask the owner** (brief §4.2).'
fi
exit $fail
