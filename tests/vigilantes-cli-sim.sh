#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# vigilantes-cli-sim.sh -- tests of host/vigilantes (the CLI) on a database in a temporary directory, with
# fake vigilantes-exec and vigilantes-gpu that only log their calls. Touches nothing real.
#
# Usage: sh tests/vigilantes-cli-sim.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
CLI=${VIGILANTES_SIM_SCRIPT:-$QUI/host/vigilantes}
T=$(mktemp -d -t vcli-sim)
D=$T/db; F=$T/bin
mkdir -p "$D/suggestions" "$F" "$T/run"
export SIM_LOG=$T/log VIGILANTES_CONF=/nonexistent VIGILANTES_DB=$D VIGILANTES_RUNDIR=$T/run
export VIGILANTES_EXEC=$F/exec VIGILANTES_GPU=$F/gpu VIGILANTES_SUP=$F/sup VIGILANTES_BUILD=$T/no-build.sh
# the host may run the real service: the simulated status must not see it
export VIGILANTES_PGREP=false
printf '#!/bin/sh\necho "exec $*" >>$SIM_LOG\n[ "$1" = list ] && printf "active p-1\\nactive p-2\\npending p-3\\n"\nexit 0\n' >"$F/exec"
printf '#!/bin/sh\necho "gpu $*" >>$SIM_LOG\necho "owner vigilantes"\n' >"$F/gpu"
chmod +x "$F/exec" "$F/gpu"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $*"; }
ko() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
v() { sh "$CLI" "$@"; }
rcof() { rc=0; v "$@" >"$T/out" 2>&1 || rc=$?; echo "$rc"; }
json() { python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$1"; }

# no database
[ "$(rcof inbox)" = 69 ] && ok "no database: commands refuse (69)" || ko "no database: inbox"
v status >"$T/out"; grep -q "not mounted" "$T/out" && ok "no database: status says so" || ko "status without db"
touch "$D/.vigilantes-db"

sug() {	# sug <id> <severity> <title>
	printf '{"id": "%s", "severity": "%s"}\n' "$1" "$2" >"$D/suggestions/$1.json"
	printf '# %s hygiene: %s\n\nbody of %s\n' "$2" "$3" "$1" >"$D/suggestions/$1.md"
}
sug s-0001 info "una informazione"
sug s-0002 critical "pool degraded"
sug s-0003 advice "a tuning"
sug s-0004 warning "swap grows"

v inbox >"$T/out"
[ "$(cut -d ' ' -f 1 "$T/out" | tr '\n' ' ')" = "s-0002 s-0004 s-0003 s-0001 " ] && ok "inbox: most severe first" || ko "inbox order: $(cat "$T/out")"
v show s-0002 >"$T/out"; grep -q "body of s-0002" "$T/out" && grep -q "decision: open" "$T/out" && ok "show: the report and its decision" || ko "show"
[ "$(rcof show s-9999)" = 2 ] && ok "show: unknown id (2)" || ko "show unknown"
[ "$(rcof show ../../etc/passwd)" = 64 ] && ok "show: a path is not an id (64)" || ko "show path"
[ "$(rcof accept s-0003)" = 0 ] && json "$D/decisions/s-0003.json" && ok "accept: decision written, JSON" || ko "accept"
[ "$(rcof accept s-0003)" = 2 ] && ok "accept: not twice (2)" || ko "accept twice"
[ "$(rcof reject s-0001)" = 64 ] && ok "reject: needs a reason (64)" || ko "reject without reason"
[ "$(rcof reject s-0001 "")" = 64 ] && [ ! -e "$D/decisions/s-0001.json" ] && ok "reject: an empty reason is no reason (64)" || ko "reject with an empty reason"
[ "$(rcof reject s-0001 'il "motivo" con \ e tab	qui')" = 0 ] && json "$D/decisions/s-0001.json" &&
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["decision"]=="reject" and "\"motivo\"" in d["reason"]' "$D/decisions/s-0001.json" &&
    ok "reject: reason kept, quotes and backslash escaped" || ko "reject: $(cat "$D/decisions/s-0001.json")"
v inbox >"$T/out"; ! grep -q 's-0003\|s-0001' "$T/out" && ok "inbox: decided ones leave it" || ko "inbox after decisions"
[ "$(rcof applied s-0004)" = 2 ] && ok "applied: only after accept (2)" || ko "applied not accepted"
[ "$(rcof applied s-0003)" = 0 ] && json "$D/applied/s-0003.json" && ok "applied: recorded" || ko "applied"
[ "$(rcof applied s-0003)" = 2 ] && ok "applied: not twice (2)" || ko "applied twice"
# mode
v status >"$T/out"; grep -q "not chosen yet" "$T/out" && ok "status: asks for the mode the first time" || ko "status mode question"
[ "$(rcof mode loud)" = 64 ] && ok "mode: only talk or silent (64)" || ko "mode loud"
v mode silent >/dev/null; [ "$(cat "$D/state/mode")" = silent ] && ok "mode: silent written" || ko "mode silent"
v status >"$T/out"; grep -q "mode:      silent" "$T/out" && grep -q "4 open\|2 open suggestions (1 critical)" "$T/out" && ok "status: mode and inbox count" || ko "status: $(cat "$T/out")"
# note
v note 'un "fatto" dell operatore' >/dev/null
f=$(ls "$D/facts/"*.json | head -n 1); json "$f" && grep -q 'fatto' "$f" && ok "note: an operator fact, JSON" || ko "note"
# pause
v pause >/dev/null; [ "$(cat "$D/state/paused")" = 1 ] && ok "pause" || ko "pause"
v status >"$T/out"; grep -q "paused:    yes" "$T/out" && ok "status: paused shown" || ko "status paused"
v resume >/dev/null; [ "$(cat "$D/state/paused")" = 0 ] && ok "resume" || ko "resume"
# probes and gpu go to their programs
: >"$SIM_LOG"
v probes pending >"$T/out"; [ "$(cat "$T/out")" = "pending p-3" ] && ok "probes: filtered by state" || ko "probes: $(cat "$T/out")"
v approve p-3 >/dev/null; grep -qx "exec approve p-3" "$SIM_LOG" && ok "approve: to vigilantes-exec" || ko "approve"
v gpu yield --wait >/dev/null; grep -qx "gpu yield --wait" "$SIM_LOG" && ok "gpu: to vigilantes-gpu" || ko "gpu"
[ "$(rcof gpu reboot)" = 64 ] && ok "gpu: unknown subcommand refused (64)" || ko "gpu reboot"
# ask
(sleep 3; mkdir -p "$D/answers"; f=$(ls "$D/questions/" | head -n 1); echo "la risposta" >"$D/answers/${f%.json}.md") &
v ask "perche' la swap cresce?" --wait 10 >"$T/out"; wait
grep -q "la risposta" "$T/out" && json "$(ls "$D/questions/"*.json | head -n 1)" && ok "ask: question written, answer printed" || ko "ask: $(cat "$T/out")"
v ask "un'altra?" --wait 0 >"$T/out"; grep -q "no answer yet" "$T/out" && ok "ask: no answer, says where it will be" || ko "ask no answer"
# build
[ "$(rcof build)" = 69 ] && ok "build: not available before the vgbuild jail (69)" || ko "build"
[ "$(rcof build --cpus '1;reboot')" = 64 ] && ok "build: bad cpu list (64)" || ko "build cpus"
# permissions
chmod 555 "$D/decisions"
[ "$(rcof accept s-0004)" = 77 ] && ok "no write access: 77" || ko "permission: $(cat "$T/out")"
chmod 755 "$D/decisions"
# notices in status
mkdir -p "$D/notices"; e=$(date +%s)
printf '{"epoch": %s, "level": "critical", "source": "supervisor", "text": "the GPU needs a host reboot"}\n' "$e" >"$D/notices/$e.0.json"
v status >"$T/out"; grep -q "critical: the GPU needs a host reboot" "$T/out" && ok "status: recent critical notices" || ko "status notices: $(cat "$T/out")"

echo "risultato: $PASS ok, $FAIL falliti (cartella $T)"
[ "$FAIL" = 0 ]
