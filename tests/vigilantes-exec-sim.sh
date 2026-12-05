#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# vigilantes-exec-sim.sh -- tests of host/vigilantes-exec: a corpus of good and bad probe specs (brief v5,
# Phase 5 gate: the bad ones include specs that name the R2 and R11 paths), the lifecycle (intake, approve,
# retire, the cap), and runs through a fake runner that only prints its arguments. Policy files from the
# repository, database in a temporary directory, the disk ident mapped by VIGILANTES_DISKIDENT. Nothing on
# the host is run but the validator itself and the fake runner.
#
# Usage: sh tests/vigilantes-exec-sim.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
EXEC=${VIGILANTES_SIM_SCRIPT:-$QUI/host/vigilantes-exec}
T=$(mktemp -d -t vexec-sim)
C=$T/corpus
mkdir -p "$C" "$T/bin"
export VIGILANTES_DB=$T/db VIGILANTES_POLICY=$QUI/host/policy VIGILANTES_DISKIDENT="ada2=EXAMPLE0SERIAL da9=EXAMPLE0SERIAL"
export VIGILANTES_EXEC_RUNNER=$T/bin/runner
cat >"$T/bin/runner" <<'FINEFAKE'
#!/bin/sh
# the fake runner: prints its argv, one per line; SIM_FLOOD=N prints N more bytes
for a in "$@"; do printf '[%s]\n' "$a"; done
[ -z "${SIM_FLOOD:-}" ] || head -c "$SIM_FLOOD" /dev/zero | tr '\0' x
echo "to stderr" >&2
FINEFAKE
chmod +x "$T/bin/runner"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $*"; }
ko() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }

# spec <name> <argv json> [privilege] [extra json]: a spec with valid defaults
spec() {
	n=$1; a=$2; p=${3:-none}; x=${4:-}
	printf '{"id": "p-20261201-%s", "purpose": "test %s", "question": "c-0001: does the test %s pass?",\n "argv": %s, "interval_s": 60, "privilege": "%s", "max_runtime_s": 5, "max_output_bytes": 4096%s}\n' \
	    "$n" "$n" "$n" "$a" "$p" "$x" >"$C/p-20261201-$n.json"
}
raw() { printf '%s\n' "$2" >"$C/p-20261201-$1.json"; }

good() {	# good <n> <description>
	if out=$(sh "$EXEC" validate "$C/p-20261201-$1.json" 2>&1); then ok "good $1 $2"; else ko "good $1 $2: $out"; fi
}
bad() {	# bad <n> <expected words in the reason> <description>
	if out=$(sh "$EXEC" validate "$C/p-20261201-$1.json" 2>&1); then
		ko "bad $1 $3: accepted"
	elif printf '%s\n' "$out" | grep -q -- "$2"; then
		ok "bad $1 $3"
	else
		ko "bad $1 $3: refused for another reason: $out"
	fi
}

# ------------------------------------------------------------------ the corpus: good
spec 0001 '["/sbin/sysctl", "-n", "kstat.zfs.misc.arcstats.size", "kstat.zfs.misc.arcstats.c"]'
spec 0002 '["/sbin/zpool", "status", "-p", "zroot2"]'
spec 0003 '["/usr/sbin/iostat", "-x", "ada0", "1", "2"]'
spec 0004 '["/bin/df", "-h", "/usr/local"]'
spec 0005 '["/sbin/nvmecontrol", "logpage", "-p", "2", "nvme0"]' root
spec 0006 '["/usr/bin/uptime"]'
spec 0007 '["/sbin/kldstat", "-n", "vmm"]'
spec 0008 '["/sbin/zfs", "get", "-Hp", "used,available", "zroot2/vigilantes"]'
spec 0009 '["/usr/sbin/bhyvectl", "--get-stats", "--vm=altra"]' root ', "parser": "a-20261201-0001"'
good 0001 "sysctl arcstats (the example of the brief)"
good 0002 "zpool status"
good 0003 "iostat of an internal disk"
good 0004 "df of an allowed path"
good 0005 "root nvmecontrol logpage"
good 0006 "a program without arguments"
good 0007 "kldstat -n vmm: the module name is not /dev/vmm"
good 0008 "zfs get on Vigilantes' datasets"
good 0009 "root bhyvectl stats of another VM, with a parser"

# ------------------------------------------------------------------ the corpus: bad
spec 0101 '["/sbin/sysctl", "kern.securelevel=1"]';                    bad 0101 "=" "sysctl with ="
spec 0102 '["/sbin/zfs", "set", "compression=off", "zroot2"]';          bad 0102 "subcommand set" "zfs set"
spec 0103 '["/sbin/zpool", "scrub", "zroot2"]';                         bad 0103 "subcommand scrub" "zpool scrub"
spec 0104 '["/bin/df", "/mnt/linuxulator2/vm/hammer2/src"]';            bad 0104 "under /mnt/linuxulator2/vm/hammer2" "R2 HAMMER2 tree"
spec 0105 '["/bin/df", "/mnt/linuxulator2/vm/x/../hammer2/obj"]';      bad 0105 "under /mnt/linuxulator2/vm/hammer2" "R2 tree through .."
spec 0106 '["/bin/df", "/compat/linux/usr"]';                           bad 0106 "under /compat/linux" "R11 /compat/linux"
spec 0107 '["/usr/sbin/iostat", "ada2"]';                               bad 0107 "ada2" "R2 the ada2 disk"
spec 0108 '["/usr/sbin/gstat", "-f", "ada2p1"]';                        bad 0108 "ada2" "R2 a partition of ada2"
spec 0109 '["/usr/sbin/bhyvectl", "--get-stats", "--vm=h2prova"]' root; bad 0109 "h2prova" "R2 the HAMMER2 VM"
spec 0110 '["/bin/sh", "-c", "id"]';                                    bad 0110 "not in the allowlist" "a shell"
spec 0111 '["/usr/bin/../../sbin/sysctl", "-a"]';                       bad 0111 "not in the allowlist" "a path not exactly listed"
spec 0112 '["/sbin/nvmecontrol", "identify", "nvme0"]';                 bad 0112 "needs root" "root program as none"
spec 0113 '["/bin/df", "/mnt/da0p2/Backup/compat/noble/usr"]';          bad 0113 "noble" "R11 the noble chroot"
spec 0114 '["/bin/df", "/mnt/ada2p2/hammer2-prove"]';                   bad 0114 "under /mnt/ada2p2" "R2 the images on ada2"
spec 0115 '["/usr/bin/netstat", "-I", "tap16"]';                        bad 0115 "tap16" "R2 the VM's tap"
spec 0116 '["/bin/df", "/dev/vmm/h2prova"]';                            bad 0116 "/dev/vmm" "R2 /dev/vmm"
spec 0117 '["/usr/sbin/iostat", "da9"]';                                bad 0117 "ident EXAMPLE0SERIAL" "R2 the disk by its ident"
spec 0118 '["/bin/ls", "/"]';                                           bad 0118 "not in the allowlist" "a program not listed"
spec 0119 '["/sbin/sysctl", "-n", "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p"]'
bad 0119 "arguments, at most" "too many arguments"
spec 0120 '["/bin/df", "/usr/src/sys"]';                                bad 0120 "under /usr/src" "the source tree"
spec 0121 '["/sbin/sysctl", "-n", "kern.hostname"]' none ', "env": "X=1"'; bad 0121 "unknown key env" "unknown key"
spec 0122 '["/sbin/sysctl", "-n", "kern.hostname"]' none ', "argv": ["/bin/sh"]'; bad 0122 "duplicate key argv" "duplicate key"
raw 0123 '{"id": "p-20261201-0123", "purpose": "x\u0000", "question": "c-0001: q?", "argv": ["/usr/bin/uptime"], "interval_s": 60, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}'
bad 0123 "escape" "unicode escape"
printf '{"id": "p-20261201-0124", "purpose": "tab\there", "question": "c-0001: q?", "argv": ["/usr/bin/uptime"], "interval_s": 60, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}\n' >"$C/p-20261201-0124.json"
bad 0124 "control character" "control character"
spec 0125 '["/usr/bin/uptime"]' none ', "interval_s": 5'
bad 0125 "duplicate key interval_s" "a second interval"
raw 0126 '{"id": "p-20261201-0126", "purpose": "p", "question": "c-0001: q?", "argv": ["/usr/bin/uptime"], "interval_s": 5, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}'
bad 0126 "interval_s out of range" "interval too short"
raw 0127 '{"id": "p-20261201-0127", "purpose": "p", "question": "why not?", "argv": ["/usr/bin/uptime"], "interval_s": 60, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}'
bad 0127 "question must state" "no question id"
raw 0128 '{"id": "x-1", "purpose": "p", "question": "c-0001: q?", "argv": ["/usr/bin/uptime"], "interval_s": 60, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}'
bad 0128 "bad id" "bad id"
raw 0129 '{"id": "p-20261201-0129", "purpose": {"a": 1}, "question": "c-0001: q?", "argv": ["/usr/bin/uptime"], "interval_s": 60, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}'
bad 0129 "bad value for purpose" "nested object"
raw 0130 '{"id": "p-20261201-0130", "purpose": "p", "question": "c-0001: q?", "argv": ["/bin/df", "a\nb"], "interval_s": 60, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}'
bad 0130 "escape" "newline in an argument"
raw 0131 '{"id": "p-20261201-0131", "purpose": "p", "question": "c-0001: q?", "argv": [], "interval_s": 60, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}'
bad 0131 "argv is empty" "empty argv"
raw 0132 '{"id": "p-20261201-0132", "purpose": "p", "question": "c-0001: q?", "argv": ["/usr/bin/uptime"], "interval_s": 060, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}'
bad 0132 "bad number" "leading zero"
{ printf '{"id": "p-20261201-0133", "purpose": "'; head -c 9000 /dev/zero | tr '\0' a; printf '", "question": "c-0001: q?", "argv": ["/usr/bin/uptime"], "interval_s": 60, "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 10}\n'; } >"$C/p-20261201-0133.json"
bad 0133 "larger than" "a spec too large"
ln -s /compat/linux "$T/scorciatoia"
spec 0134 "[\"/bin/df\", \"$T/scorciatoia/lib\"]";                     bad 0134 "under /compat/linux" "R11 through a symlink (realpath)"
spec 0135 '["/sbin/zpool", "status", "-p", "zroot2"]' root;             bad 0135 "needs none" "a none program asked as root"
spec 0136 '["/sbin/zpool"]';                                            bad 0136 "needs a subcommand" "no subcommand"
spec 0137 '["/sbin/sysctl", "-n", "kern.hostname"]' none '}, {"x": 1'; bad 0137 "data after the object" "two objects"
spec 0138 '["/bin/df", "/mnt/linuxulator2/vm/hammer2"]';                bad 0138 "under /mnt/linuxulator2/vm/hammer2" "R2 the prefix itself"
spec 0139 '["/sbin/zfs", "list", "-r", "zroot2/../../mnt/ada2p2"]';    bad 0139 "under /mnt/ada2p2" "a path hidden in a dataset name"

# ------------------------------------------------------------------ lifecycle
D=$VIGILANTES_DB
mkdir -p "$D/outbox/probes"
cp "$C/p-20261201-0001.json" "$C/p-20261201-0005.json" "$C/p-20261201-0104.json" "$D/outbox/probes/"
cp "$C/p-20261201-0002.json" "$D/outbox/probes/p-20261201-9999.json"
sh "$EXEC" intake >"$T/intake.out"
[ -f "$D/probes/active/p-20261201-0001.json" ] && ok "intake: valid none probe to active" || ko "intake: 0001 not active"
[ -f "$D/probes/pending/p-20261201-0005.json" ] && ok "intake: root probe to pending" || ko "intake: 0005 not pending"
[ -f "$D/probes/rejected/p-20261201-0104.json" ] && grep -q hammer2 "$D/probes/rejected/p-20261201-0104.reason" &&
    ok "intake: R2 spec rejected with its reason" || ko "intake: 0104"
[ -f "$D/probes/rejected/p-20261201-9999.json" ] && grep -q "differs from id" "$D/probes/rejected/p-20261201-9999.reason" &&
    ok "intake: file name must be the id" || ko "intake: 9999"
[ -z "$(ls "$D/outbox/probes")" ] && ok "intake: outbox emptied" || ko "intake: outbox not empty"
cp "$C/p-20261201-0001.json" "$D/outbox/probes/"
sh "$EXEC" intake >/dev/null
grep -q "already used" "$D/probes/rejected/p-20261201-0001.reason" 2>/dev/null && ok "intake: an id is used once" || ko "intake: id reuse"

# runs
out=$(sh "$EXEC" run p-20261201-0001)
j=$(ls "$D/spool/probes/p-20261201-0001/"*.json | head -n 1)
if [ -n "$j" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["rc"]==0 and "[kstat.zfs.misc.arcstats.size]" in d["stdout"] and d["truncated"] is False and "[/sbin/sysctl]" in d["stdout"]' "$j"; then
	ok "run: JSON in the spool, argv passed one by one"
else ko "run: $out"; fi
if sh "$EXEC" run p-20261201-0005 2>/dev/null; then ko "run: root probe ran without approval"; else ok "run: root probe refused before approve"; fi
sh "$EXEC" approve p-20261201-0005 >/dev/null && [ -f "$D/probes/active/p-20261201-0005.json" ] && ok "approve: pending to active" || ko "approve"
sh "$EXEC" run p-20261201-0005 >/dev/null && ok "run: approved root probe runs" || ko "run: approved root probe"
printf '/sbin/nvmecontrol\nlogpage\n-p\n2\nnvme1\n' >| "$D/probes/approved/p-20261201-0005.argv"
if sh "$EXEC" run p-20261201-0005 2>/dev/null; then ko "run: ran with an argv different from the approved one"; else ok "run: approved argv pinned byte for byte"; fi
# truncation
spec 0010 '["/usr/bin/uptime"]' none ''
sed 's/"max_output_bytes": 4096/"max_output_bytes": 100/' "$C/p-20261201-0010.json" >"$D/outbox/probes/p-20261201-0010.json"
sh "$EXEC" intake >/dev/null
SIM_FLOOD=100000 sh "$EXEC" run p-20261201-0010 >/dev/null
j=$(ls "$D/spool/probes/p-20261201-0010/"*.json | head -n 1)
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["truncated"] is True and len(d["stdout"])==100 and d["bytes"]>100000' "$j" &&
    ok "run: output cut at max_output_bytes, truncated recorded" || ko "run: truncation"
# tick and the interval
n0=$(ls "$D/spool/probes/p-20261201-0001/" | wc -l)
sh "$EXEC" tick >/dev/null
n1=$(ls "$D/spool/probes/p-20261201-0001/" | wc -l)
[ "$n0" = "$n1" ] && ok "tick: no run before interval_s" || ko "tick: ran too early ($n0 -> $n1)"
echo 0 >| "$D/probes/last/p-20261201-0001"
sh "$EXEC" tick >/dev/null; sleep 1
n2=$(ls "$D/spool/probes/p-20261201-0001/" | wc -l)
[ "$n2" -gt "$n1" ] && ok "tick: runs when the interval has passed" || ko "tick: did not run"
# policy change under an active probe
mkdir -p "$T/policy2"; cp "$QUI/host/policy/allowlist" "$T/policy2/"
{ cat "$QUI/host/policy/denylist"; printf 'token\tarcstats\n'; } >"$T/policy2/denylist"
if VIGILANTES_POLICY=$T/policy2 sh "$EXEC" run p-20261201-0001 2>/dev/null; then ko "run: probe ran against a new denylist"
else [ -f "$D/probes/rejected/p-20261201-0001.json" ] && ok "run: probe no longer valid moves to rejected" || ko "run: not moved"; fi
# cap
spec 0011 '["/usr/bin/uptime"]'; spec 0012 '["/usr/bin/uptime"]'
cp "$C/p-20261201-0011.json" "$C/p-20261201-0012.json" "$D/outbox/probes/"
cap=$(($(ls "$D/probes/active" | grep -c '\.json$') + 1))
VIGILANTES_MAX_PROBES=$cap sh "$EXEC" intake >/dev/null
grep -q "already $cap active" "$D/probes/rejected/p-20261201-0012.reason" 2>/dev/null && ok "intake: cap on active probes" || ko "intake: cap"
sh "$EXEC" retire p-20261201-0011 && [ -f "$D/probes/retired/p-20261201-0011.json" ] && ok "retire" || ko "retire"
# serialization: a held lock makes the command wait, then give up (75)
lockf -k -t 0 "$D/probes/.lock" sleep 3 &
sleep 1
rc=0; VIGILANTES_EXEC_WAIT=0 sh "$EXEC" tick >/dev/null 2>&1 || rc=$?
wait
[ "$rc" = 75 ] && ok "lock: a second executor gives up with 75" || ko "lock: rc=$rc"

echo "risultato: $PASS ok, $FAIL falliti (cartella $T)"
[ "$FAIL" = 0 ]
