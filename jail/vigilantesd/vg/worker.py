# SPDX-License-Identifier: BSD-2-Clause
"""The LLM work (brief v5, 7.2 and 9): one job at a time from the scheduler.
  triage   an anomaly: a digest within its token budget, the tool loop, one JSON answer; a suggestion goes
           through the verifier; rejected, one retry with the reasons, then it is dropped and counted (the
           hallucination KPI); verified, it is written as suggestions/<id>.json and .md
  ask      one of the owner's questions: the answer in answers/<qid>.md
  review   the hourly review, deep the daily one (with the crash dumps): reports/<kind>-<epoch>.md; skipped
           without the LLM when nothing is open and nothing happened
  probes   at most one probe proposal a day into outbox/probes/, which the host validates again
LLM output is untrusted (R6): its ids are replaced, its JSON is parsed strictly, its tool calls go through
the read-only toolbox, and nothing it writes leaves the database."""

import glob
import json
import os
import re
import time

from .llm import LLMUnavailable
from .tools import SPECS, ToolBox
from .verify import Refs, verify

TOOL_ROUNDS = 6
# Memory of the owner's questions (2026-12-05): the exchanges of the last MEMORY_S, at most MEMORY_TURNS, go to the
# model before the new question; `vigilantes forget` (<db>/questions/forget, an epoch) starts a new conversation.
MEMORY_S = 2 * 3600
MEMORY_TURNS = 8
MEMORY_ANSWER_CHARS = 1200


def recent_exchanges(db, qid, now, window=MEMORY_S, limit=MEMORY_TURNS, chars=MEMORY_ANSWER_CHARS):
    """[(question, answer)] of the questions answered before qid (q-<epoch>-<n>), asked within `window` seconds
    of now and after the last forget, oldest first; answers cut to `chars`."""
    m = re.match(r"q-(\d+)-(\d+)$", qid)
    if not m:
        return []
    current = (int(m.group(1)), int(m.group(2)))
    try:
        with open(os.path.join(db, "questions", "forget"), encoding="utf-8") as f:
            forget = int(f.read().strip() or 0)
    except (OSError, ValueError):
        forget = 0
    found = []
    for p in glob.glob(os.path.join(db, "questions", "q-*.json")):
        name = os.path.basename(p)[:-5]
        mm = re.match(r"q-(\d+)-(\d+)$", name)
        if not mm:
            continue
        key = (int(mm.group(1)), int(mm.group(2)))
        if key >= current or key[0] <= forget or key[0] < now - window:
            continue
        try:
            with open(p, encoding="utf-8") as f:
                question = json.load(f)["question"]
            with open(os.path.join(db, "answers", name + ".md"), encoding="utf-8") as f:
                answer = f.read().strip()
        except (OSError, ValueError, KeyError):
            continue
        if len(answer) > chars:
            answer = answer[:chars].rstrip() + " [...]"
        found.append((key, question, answer))
    found.sort()
    return [(q, a) for _, q, a in found[-limit:]]
DIGEST_TOKENS = 2000
COVERAGE = ["ZFS pools and datasets", "disks and NVMe", "USB transport", "memory", "CPU and temperature",
            "PCIe", "GPU", "network", "jails and VMs", "kernel logs and crash dumps", "packages",
            "Vigilantes itself"]
RULE_METRICS = {
    "pool_capacity": [("pool_cap", "{key}"), ("pool_alloc", "{key}")], "pool_fill_eta": [("pool_alloc", "{key}")],
    "swap_used": [("swap", "used_kb"), ("swap", "total_kb")], "swap_growth": [("swap", "used_kb")],
    "uma_fail": [("uma_fail", "{key}")], "mbuf": [("mbuf", "{key}")], "cpu_temp": [("cpu_temp", "{key}")],
    "nvme_wear": [("nvme_used", "{key}")], "media_errors": [("nvme_media_err", "{key}")],
}
RULE_EVENTS = {"usb_ccb": "usb_ccb_error", "usb_ccb_rising": "usb_ccb_error", "nvrm_xid": "nvrm_xid",
               "lor_new": "lor", "vm_flapping": "vm_start", "kernel_panic_line": "kernel_panic_line"}


def fill(template, **kw):
    for k, v in kw.items():
        template = template.replace("{" + k + "}", v)
    return template


def extract_json(content):
    """The one JSON object of an answer (a ```json fence is tolerated), or ValueError."""
    if not isinstance(content, str):
        raise ValueError("no text answer")
    t = content.strip()
    m = re.match(r"^```(?:json)?\s*(.*?)\s*```$", t, re.S)
    if m:
        t = m.group(1)
    t = re.sub(r"^<think>.*?</think>\s*", "", t, flags=re.S)
    obj = json.loads(t)
    if not isinstance(obj, dict):
        raise ValueError("the answer is not a JSON object")
    return obj


def render_md(s):
    out = ["# %s %s: %s" % (s["severity"], s["kind"], s["title"]), "", s["diagnosis"], "", "Actions:"]
    for a in s["actions"]:
        out.append("- [%s] `%s`%s" % (a["type"], a["exact"], " (needs a reboot)" if a.get("requires_reboot") else ""))
    v = s["verification"]
    out += ["", "Risk: " + s["risk"], "Rollback: " + s["rollback"],
            "Verification: %s, expected %s, within %s" % (v["metric"], v["expected"], v["window"]),
            "Evidence: " + ", ".join(e["ref"] for e in s["evidence"])]
    if s.get("refs"):
        out.append("See: " + ", ".join(r["man"] for r in s["refs"] if isinstance(r, dict) and "man" in r))
    return "\n".join(out) + "\n"


def put(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = os.path.join(os.path.dirname(path), "." + os.path.basename(path) + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(data)
    os.replace(tmp, path)


class Worker:
    def __init__(self, st, sched, llm, db, policy, prompts, root="/", clock=time.time):
        self.st, self.sched, self.llm, self.db = st, sched, llm, db
        self.policy, self.prompts, self.root, self.clock = policy, prompts, root, clock

    def now(self):
        return int(self.clock())

    def prompt(self, name):
        with open(os.path.join(self.prompts, name + ".md"), encoding="utf-8") as f:
            return f.read()

    def facts(self):
        with open(os.path.join(self.policy, "operator-facts.json"), encoding="utf-8") as f:
            lines = ["- " + x["fact"] for x in json.load(f)["facts"]]
        for p in sorted(glob.glob(os.path.join(self.db, "facts", "*.json"))):
            try:
                with open(p, encoding="utf-8") as f:
                    lines.append("- (noted by the owner) " + json.load(f)["fact"])
            except (OSError, ValueError, KeyError):
                continue
        return "\n".join(lines)

    def system(self):
        return {"role": "system", "content": fill(self.prompt("system"), facts=self.facts())}

    # ---------------------------------------------------------------- the tool loop
    def converse(self, messages, json_mode):
        tb = ToolBox(self.st, self.db, self.root, now=self.now())
        for _ in range(TOOL_ROUNDS):
            msg, usage = self.llm.chat(messages, tools=SPECS, json_mode=False)
            calls = msg.get("tool_calls") or []
            if not calls:
                if json_mode:
                    return msg.get("content")
                return msg.get("content") or ""
            messages.append({"role": "assistant", "content": msg.get("content") or "", "tool_calls": calls})
            for c in calls:
                fn = c.get("function") or {}
                out = tb.call(fn.get("name", ""), fn.get("arguments") or "{}")
                messages.append({"role": "tool", "tool_call_id": c.get("id", ""), "content": out})
        # out of rounds: one last answer without tools
        msg, usage = self.llm.chat(messages + [{"role": "user", "content": "No more tools: answer now."}],
                                   json_mode=json_mode)
        return msg.get("content")

    # ---------------------------------------------------------------- triage
    def digest(self, a):
        aid, rule, key, sev, first, last, text, tag = a[:8]
        parts = ["anomaly:%d rule=%s key=%s severity=%s tag=%s first=%d last=%d\n%s" % (
            aid, rule, key, sev, tag, first, last, text)]
        now = self.now()
        for metric, k in RULE_METRICS.get(rule, []):
            k = k.replace("{key}", key)
            pts = self.st.series(metric, k, now - 7 * 86400)
            if pts:
                vals = [p[1] for p in pts]
                step = max(1, len(pts) // 12)
                parts.append("sample:%s/%s over 7 days: n=%d min=%g max=%g last=%g; points %s" % (
                    metric, k, len(pts), min(vals), max(vals), vals[-1],
                    ", ".join("%d=%g" % (p[0], p[1]) for p in pts[::step])))
        kind = RULE_EVENTS.get(rule)
        if kind:
            ev = self.st.db.execute("SELECT rowid, epoch, key, text FROM events WHERE kind = ? AND key = ? "
                                    "ORDER BY rowid DESC LIMIT 10", (kind, key)).fetchall()
            for rowid, e, k, t in ev:
                parts.append("event:%d %s %s: %s" % (rowid, e, k, t[-200:]))
        others = [o for o in self.st.open_anomalies() if o[0] != aid][:10]
        if others:
            parts.append("other open anomalies: " + "; ".join("anomaly:%d %s %s %s" % (o[0], o[3], o[1], o[2])
                                                               for o in others))
        out, used = [], 0
        for p in parts:
            n = self.llm.count_tokens(p)
            if used + n > DIGEST_TOKENS and out:
                break
            out.append(p)
            used += n
        return "\n".join(out)

    def triage(self, job):
        aid = int(job["ref"].split(":")[0])
        a = self.st.db.execute("SELECT id, rule, key, severity, first, last, text, tag FROM anomalies WHERE id = ? "
                               "AND state = 'open'", (aid,)).fetchone()
        if not a:
            return "done", "anomaly closed before triage"
        messages = [self.system(), {"role": "user", "content": fill(self.prompt("triage"), digest=self.digest(a))}]
        refs = Refs(self.st, self.db, self.policy, self.root)
        for attempt in (1, 2):
            content = self.converse(messages, json_mode=True)
            try:
                obj = extract_json(content)
            except ValueError as e:
                reasons = ["the answer is not one JSON object: %s" % e]
                obj = None
            if obj is not None and "none" in obj and len(obj) == 1:
                return "done", "no suggestion: " + str(obj["none"])[:200]
            if obj is not None:
                s = self.complete(obj, a)
                reasons = verify(s, refs)
                if not reasons:
                    put(os.path.join(self.db, "suggestions", s["id"] + ".json"), json.dumps(s, indent=1) + "\n")
                    put(os.path.join(self.db, "suggestions", s["id"] + ".md"), render_md(s))
                    return "done", "suggestion " + s["id"]
            self.sched.reject(job, self.now(), attempt == 2, reasons)
            if attempt == 1:
                messages.append({"role": "assistant", "content": content if isinstance(content, str) else ""})
                messages.append({"role": "user", "content": "The verifier rejected it:\n- " + "\n- ".join(reasons) +
                                 "\nFix it, or answer {\"none\": \"...\"}."})
        return "dropped", "rejected twice: " + "; ".join(reasons)[:300]

    def complete(self, obj, a):
        """The parts that are not the LLM's to choose: the id, the source anomaly, the tags."""
        s = dict(obj)
        s["id"] = "s-%d-%d" % (self.now(), a[0])
        ev = s.get("evidence") if isinstance(s.get("evidence"), list) else []
        ref = {"ref": "anomaly:%d" % a[0]}
        if ref not in ev:
            ev = [ref] + ev
        s["evidence"] = ev
        s["dev_activity"] = a[7] == "dev-activity"
        s.setdefault("self_affecting", False)
        return s

    # ---------------------------------------------------------------- questions, reviews, probes
    def ask(self, job):
        qid = job["ref"]
        p = os.path.join(self.db, "questions", qid + ".json")
        with open(p, encoding="utf-8") as f:
            q = json.load(f)["question"]
        anomalies = "\n".join("anomaly:%d %s %s %s: %s" % (o[0], o[3], o[1], o[2], o[6])
                              for o in self.st.open_anomalies()) or "none"
        messages = [self.system()]
        for pq, pa in recent_exchanges(self.db, qid, self.now()):
            messages += [{"role": "user", "content": pq}, {"role": "assistant", "content": pa}]
        messages.append({"role": "user", "content": fill(self.prompt("ask"), anomalies=anomalies, question=q)})
        answer = self.converse(messages, json_mode=False) or "(no answer)"
        put(os.path.join(self.db, "answers", qid + ".md"), answer.strip() + "\n")
        return "done", "answered"

    def review(self, job, period):
        now = self.now()
        since = now - (3600 if period == "hourly" else 86400)
        opened = self.st.open_anomalies()
        changed = self.st.db.execute("SELECT COUNT(*) FROM anomalies WHERE last > ?", (since,)).fetchone()[0]
        if not opened and not changed:
            return "done", "nothing to review"
        lines = ["open: anomaly:%d %s %s %s: %s" % (o[0], o[3], o[1], o[2], o[6]) for o in opened]
        lines.append("anomalies changed in the period: %d" % changed)
        if period == "daily":
            lines.append("crash dumps: " + ToolBox(self.st, self.db, self.root, now=now).call("crash_summary", {}))
        messages = [self.system(), {"role": "user", "content": fill(self.prompt("review"), period=period,
                                                                    summary="\n".join(lines))}]
        text = self.converse(messages, json_mode=False) or ""
        put(os.path.join(self.db, "reports", "%s-%d.md" % (period, now)), text.strip() + "\n")
        return "done", "report %s-%d" % (period, now)

    def probes(self, job):
        active = glob.glob(os.path.join(self.db, "probes", "active", "*.json"))
        if len(active) >= 64:
            return "done", "64 probes already"
        allow = []
        with open(os.path.join(self.policy, "allowlist"), encoding="utf-8") as f:
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) == 5 and not line.startswith("#") and p[1] == "none":
                    allow.append("%s %s args %s" % (p[0], ("subcommands " + p[3]) if p[3] != "-" else "", p[4]))
        coverage = "\n".join("c-%04d: %s" % (i + 1, c) for i, c in enumerate(COVERAGE))
        messages = [self.system(), {"role": "user", "content": fill(
            self.prompt("probes"), coverage=coverage, probes="\n".join(os.path.basename(p) for p in active) or "none",
            allowlist="\n".join(allow))}]
        obj = extract_json(self.converse(messages, json_mode=True))
        if "none" in obj:
            return "done", "no probe: " + str(obj["none"])[:200]
        day = time.strftime("%Y%m%d", time.gmtime(self.now()))
        def taken(pid):
            return os.path.exists(os.path.join(self.db, "outbox", "probes", pid + ".json")) or \
                bool(glob.glob(os.path.join(self.db, "probes", "*", pid + ".json")))
        n = 1
        while taken("p-%s-%04d" % (day, n)):
            n += 1
        spec = {k: obj[k] for k in ("purpose", "question", "argv", "interval_s", "privilege", "max_runtime_s",
                                    "max_output_bytes") if k in obj}
        spec["id"] = "p-%s-%04d" % (day, n)
        put(os.path.join(self.db, "outbox", "probes", spec["id"] + ".json"), json.dumps(spec) + "\n")
        return "done", "probe " + spec["id"]

    # ---------------------------------------------------------------- one job
    def run(self, job):
        t0 = time.monotonic()
        try:
            if job["kind"] == "triage":
                state, note = self.triage(job)
            elif job["kind"] == "ask":
                state, note = self.ask(job)
            elif job["kind"] == "review":
                state, note = self.review(job, "hourly")
            elif job["kind"] == "deep":
                state, note = self.review(job, "daily")
            elif job["kind"] == "probes":
                state, note = self.probes(job)
            else:
                state, note = "dropped", "unknown job kind"
        except LLMUnavailable as e:
            state, note = "queued", "blind: %s" % e
        except (ValueError, KeyError, TypeError, OSError) as e:
            state, note = "failed", "%s: %s" % (type(e).__name__, e)
        self.sched.finish(job, state, self.now(), time.monotonic() - t0 if state != "queued" else 0, note)
        return state, note
