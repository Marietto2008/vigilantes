#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
#
# vigilantesd-mutants.sh -- each mutant is a copy of jail/vigilantesd with one rule changed;
# tests/vigilantesd_test.py must fail on every one. A mutant identical to the original counts as a failure.
#
# Usage: sh tests/vigilantesd-mutants.sh       (as the collaudo user)
set -eu

QUI=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d -t vgd-mut)
FIX=""; [ -d "$QUI/../fixture-host" ] && FIX="$QUI/../fixture-host"
KILLED=0; SURVIVED=0; BROKEN=0

# mutant <name> <file under jail/vigilantesd> <sed program> [test file, default vigilantesd_test.py]
mutant() {
	d=$T/$1
	cp -R "$QUI/jail/vigilantesd" "$d"
	sed "$3" "$QUI/jail/vigilantesd/$2" >"$d/$2"
	if cmp -s "$QUI/jail/vigilantesd/$2" "$d/$2"; then
		echo "BROKEN $1: the substitution changed nothing"; BROKEN=$((BROKEN + 1)); return
	fi
	if VIGILANTES_VGD_DIR=$d VIGILANTES_FIXTURES=${FIX:-} python3 "$QUI/tests/${4:-vigilantesd_test.py}" >"$d.out" 2>&1; then
		echo "SURVIVED $1"; SURVIVED=$((SURVIVED + 1))
	else
		echo "killed $1 ($(grep -c '^FAIL:\|^ERROR:' "$d.out") failed)"; KILLED=$((KILLED + 1))
	fi
}

mutant noisy-zones-counted   vg/ingest.py   's/NOISY_ZONES = re.compile(r"(Bucket\$|^vm pgcache\$|^buffer arena-)")/NOISY_ZONES = re.compile(r"^$")/'
mutant dev-vms-flap          vg/analyze.py  's/            if key not in self.dev_vms:/            if True:/'
mutant silent-hides-critical vg/output.py   's/        if sev == "critical" or (m == "talk"/        if (m == "talk"/'
mutant crash-baseline-alerts vg/analyze.py  's/                self.up("crash_dumps_existing", "host", "info"/                self.up("crash_dump", "existing", "critical"/'
mutant capacity-off-by-ten   vg/analyze.py  's/\[(95, "critical"), (90, "warning"), (80, "advice")\]/[(99, "critical"), (95, "warning"), (90, "advice")]/'
mutant announce-every-pass   vg/output.py   's/        if rank(sev) <= done:/        if False:/'
mutant lor-every-time        vg/analyze.py  's/            if key not in known_lor:/            if True:/'
mutant xid-old-format        vg/ingest.py   's/RE_XID = re.compile(r"NVRM: Xid(?: \\(\[^)\]\*\\))?:? (\\d+)")/RE_XID = re.compile(r"NVRM: Xid (\\d+)")/'
mutant late-docs-lost        vg/analyze.py  's/st.events_after("nvrm_xid", self.since_id)/st.events_since("nvrm_xid", self.since + 1)/'
mutant ccb-no-baseline       vg/analyze.py  's/            elif day > max(before):/            elif day > 0:/'

V=verify_test.py
mutant v-no-writable       vg/verify.py 's/        elif n not in (refs.writable or ()):/        elif False:/' $V
mutant v-no-tunable        vg/verify.py 's/        elif n not in refs.tunable:/        elif False:/' $V
mutant v-module-anything   vg/verify.py 's/_(load|name|type|flags)\$", n):/.*", n):/' $V
mutant v-no-facts          vg/verify.py 's/                if re.search(pat, x, re.I):/                if False:/' $V
mutant v-no-deny-paths     vg/verify.py 's/                if c == p or c.startswith(p + "\/"):/                if False:/' $V
mutant v-no-repeat         vg/verify.py 's/        if same and mine_ev <= their_ev:/        if False:/' $V
mutant v-evidence-ok       vg/verify.py 's/        if not ok:/        if False:/' $V
mutant v-no-dumps-ok       vg/verify.py 's/            reasons.append("sysctl: no daily dump to check %s against" % n)/            pass/' $V
mutant v-new-pkg-ok        vg/verify.py 's/            if refs.packages is not None and w not in refs.packages:/            if False:/' $V
mutant v-man-always        vg/verify.py 's/^    def man(self, ref):$/    def man(self, ref):\n        return True/' $V
mutant v-rc-any            vg/verify.py 's/^    def rc_var(self, var):$/    def rc_var(self, var):\n        return True/' $V
mutant v-binary-any        vg/verify.py 's/^    def binary(self, name):$/    def binary(self, name):\n        return True/' $V

L=llm_test.py
mutant l-no-verify          vg/worker.py    's/                reasons = verify(s, refs)/                reasons = []/' $L
mutant l-no-retry           vg/worker.py    's/        for attempt in (1, 2):/        for attempt in (2,):/' $L
mutant l-keeps-model-id     vg/worker.py    's/        s\["id"\] = "s-%d-%d" % (self.now(), a\[0\])/        s.setdefault("id", "s-%d-%d" % (self.now(), a[0]))/' $L
mutant l-no-source-evidence vg/worker.py    's/        if ref not in ev:/        if False:/' $L
mutant l-no-tools           vg/worker.py    's/            msg, usage = self.llm.chat(messages, tools=SPECS, json_mode=False)/            msg, usage = self.llm.chat(messages, json_mode=False)/' $L
mutant l-budget-ignored     vg/scheduler.py 's/        over = self.used(now) >= self.budget_s/        over = False/' $L
mutant l-blind-is-busy      vg/worker.py    's/time.monotonic() - t0 if state != "queued" else 0/time.monotonic() - t0 + 1/' $L
mutant l-src-grep-escape    vg/tools.py     's/        if not isinstance(path, str) or ".." in path.split("\/"):/        if not isinstance(path, str):/' $L
mutant l-probe-all-keys     vg/worker.py    's/        spec = {k: obj\[k\] for k in ("purpose", "question", "argv", "interval_s", "privilege", "max_runtime_s",/        spec = dict(obj); _ = {k: 1 for k in ("purpose", "question", "argv", "interval_s", "privilege", "max_runtime_s",/' $L
mutant l-review-always      vg/worker.py    's/        if not opened and not changed:/        if False:/' $L
mutant l-info-triaged       vg/scheduler.py 's/            if sev in ("info",) or tag == "dev-activity":/            if tag == "dev-activity":/' $L
mutant l-dev-triaged        vg/scheduler.py 's/            if sev in ("info",) or tag == "dev-activity":/            if sev in ("info",):/' $L
mutant l-no-recover         vg/scheduler.py 's/        self.db.execute("UPDATE jobs SET state = .queued. WHERE state = .running.")/        pass/' $L
mutant l-unknown-tool-runs  vg/tools.py     's/            if fn is None or name not in {s\["function"\]\["name"\] for s in SPECS}:/            if fn is None:/' $L

echo "mutanti: $KILLED uccisi, $SURVIVED sopravvissuti, $BROKEN non applicati (cartella $T)"
[ "$SURVIVED" = 0 ] && [ "$BROKEN" = 0 ]
