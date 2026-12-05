# SPDX-License-Identifier: BSD-2-Clause
"""The tools of the LLM (brief v5, 7.2), all read-only, with validated arguments and capped output:
query_metrics, get_events, get_anomaly, list_anomalies, man, apropos, sysctl_describe, src_grep,
crash_summary, probe_output, list_probes. Paths are built from validated names only; src_grep searches a
fixed string (never a regular expression from the model) under /usr/src, and labels its results "may differ
from the running kernel" (6). A tool error is an answer ({"error": ...}), never an exception."""

import glob
import gzip
import json
import os
import re
import time

OUT_MAX = 6000
RE_NAME = re.compile(r"^[A-Za-z0-9_.:%/ -]{1,128}$")


def spec(name, desc, props, required):
    return {"type": "function", "function": {
        "name": name, "description": desc,
        "parameters": {"type": "object", "properties": props, "required": required}}}


S = {"type": "string"}
I = {"type": "integer"}

SPECS = [
    # the metrics and their keys, as ingest.py records them: without the list a model can only guess the names
    # (Phase 1, 2026-12-03: "zfsutil_getpool")
    spec("query_metrics", "Samples of one metric and key over the last hours (at most 336): min, max, last and "
         "up to 60 points. Metrics (key): pool_cap, pool_alloc, pool_size (pool name); swap (used_kb, total_kb); "
         "arc (size, c, ...); vm (v_free_count, v_laundry_count, v_page_count); loadavg (1m, 15m); "
         "mbuf (mbuf-failures, cluster-failures, packet-failures, ...); uma_fail (UMA zone name); "
         "cpu_temp (cpu number); nvme_used, nvme_crit, nvme_media_err (nvme0, ...); "
         "pcie_degraded (device@pci address); smart_passed, smart_attr<id> (disk).",
         {"metric": S, "key": S, "hours": I}, ["metric", "key"]),
    spec("get_events", "Events of one kind (usb_ccb_error, nvrm_xid, lor, vm_start, vm_stop, kernel_panic_line, "
         "ingest_error) over the last hours.", {"kind": S, "hours": I}, ["kind"]),
    spec("get_anomaly", "One anomaly by id.", {"id": I}, ["id"]),
    spec("list_anomalies", "The open anomalies.", {}, []),
    spec("man", "A manual page of this host, as text, e.g. page 'zpool(8)'.", {"page": S}, ["page"]),
    spec("apropos", "Manual pages whose name contains a word.", {"word": S}, ["word"]),
    spec("sysctl_describe", "The description of a sysctl, and whether it is writable or a tunable.",
         {"name": S}, ["name"]),
    spec("src_grep", "Lines of /usr/src containing a fixed string (not a regex), under an optional "
         "subdirectory. The source tree may differ from the running kernel.", {"string": S, "path": S}, ["string"]),
    spec("crash_summary", "The crash dumps in /var/crash and the panic of the newest.", {}, []),
    spec("probe_output", "The last output of an active probe.", {"id": S}, ["id"]),
    spec("list_probes", "The probes and their state.", {}, []),
]


def cap(s, n=OUT_MAX):
    return s if len(s) <= n else s[:n] + "\n[... %d more characters]" % (len(s) - n)


class ToolBox:
    def __init__(self, st, db, root="/", refs=None, now=None):
        self.st, self.db, self.root, self.refs = st, db, root, refs
        self.now = now or int(time.time())

    def path(self, p):
        return os.path.join(self.root, p.lstrip("/"))

    def call(self, name, args):
        try:
            if isinstance(args, str):
                args = json.loads(args or "{}")
            if not isinstance(args, dict):
                raise ValueError("arguments must be an object")
            fn = getattr(self, "t_" + name, None)
            if fn is None or name not in {s["function"]["name"] for s in SPECS}:
                raise ValueError("no tool %s" % name)
            out = fn(**args)
        except (ValueError, TypeError, OSError) as e:
            out = {"error": str(e)[:300]}
        return cap(json.dumps(out, ensure_ascii=False))

    @staticmethod
    def _name(v, what):
        if not isinstance(v, str) or not RE_NAME.match(v):
            raise ValueError("bad %s" % what)
        return v

    @staticmethod
    def _hours(h):
        h = 24 if h is None else h
        if not isinstance(h, int) or not 1 <= h <= 336:
            raise ValueError("hours must be 1..336")
        return h

    def t_query_metrics(self, metric, key, hours=None):
        metric, key = self._name(metric, "metric"), self._name(key, "key")
        pts = self.st.series(metric, key, self.now - self._hours(hours) * 3600)
        if not pts:
            return {"metric": metric, "key": key, "points": [], "note": "no samples"}
        step = max(1, len(pts) // 60)
        vals = [p[1] for p in pts]
        return {"metric": metric, "key": key, "n": len(pts), "min": min(vals), "max": max(vals), "last": vals[-1],
                "points": [[p[0], p[1]] for p in pts[::step]]}

    def t_get_events(self, kind, hours=None):
        kind = self._name(kind, "kind")
        ev = self.st.events_since(kind, self.now - self._hours(hours) * 3600)
        return {"kind": kind, "n": len(ev), "events": [
            {"epoch": e, "key": k, "text": t[-200:], "tag": g} for e, k, t, g in ev[-50:]]}

    def t_get_anomaly(self, id):
        if not isinstance(id, int):
            raise ValueError("id must be an integer")
        r = self.st.db.execute("SELECT id, rule, key, severity, first, last, state, text, tag FROM anomalies "
                               "WHERE id = ?", (id,)).fetchone()
        if not r:
            raise ValueError("no anomaly %d" % id)
        return dict(zip(("id", "rule", "key", "severity", "first", "last", "state", "text", "tag"), r))

    def t_list_anomalies(self):
        return [{"id": a[0], "rule": a[1], "key": a[2], "severity": a[3], "text": a[6], "tag": a[7]}
                for a in self.st.open_anomalies()]

    def _manfile(self, page):
        m = re.match(r"^([A-Za-z0-9_.+-]{1,64})\(([0-9n][a-z]{0,3})\)$", page or "")
        if not m:
            raise ValueError("page must look like name(8)")
        name, sec = m.groups()
        for d in ("usr/share/man/man%s" % sec[0], "usr/share/openssl/man/man%s" % sec[0]):
            for ext in (".gz", ""):
                p = self.path("%s/%s.%s%s" % (d, name, sec, ext))
                if os.path.isfile(p):
                    return p
        raise ValueError("no manual page %s on this host" % page)

    def t_man(self, page):
        p = self._manfile(page)
        opener = gzip.open if p.endswith(".gz") else open
        with opener(p, "rt", encoding="utf-8", errors="replace") as f:
            raw = f.read(400000)
        lines = []
        for line in raw.split("\n"):
            if line.startswith(('.\\"', "'\\\"")):
                continue
            m = re.match(r"^\.(Sh|SH|Ss|SS)\s+(.*)", line)
            if m:
                lines.append("\n" + m.group(2).upper())
                continue
            line = re.sub(r"^\.[A-Za-z]{1,3}\s?", "", line)
            line = re.sub(r"\\f[BIRP]|\\&|\\\(..|\\\*.", "", line)
            if line.strip():
                lines.append(line)
        return {"page": page, "text": cap("\n".join(lines), OUT_MAX - 200)}

    def t_apropos(self, word):
        word = self._name(word, "word").lower()
        if len(word) < 3:
            raise ValueError("word too short")
        found = []
        for p in sorted(glob.glob(self.path("usr/share/man/man[1-9n]/*"))):
            b = os.path.basename(p)
            if word in b.lower():
                found.append(re.sub(r"\.([0-9n][a-z]*)(\.gz)?$", r"(\1)", b))
            if len(found) >= 40:
                break
        return {"word": word, "pages": found}

    def t_sysctl_describe(self, name):
        name = self._name(name, "sysctl")
        doc = self.st.get_fact("daily_doc")
        if not doc or not os.path.exists(doc):
            raise ValueError("no daily dump yet")
        with open(doc, encoding="utf-8", errors="replace") as f:
            d = json.load(f)
        out = {"name": name, "exists": False}
        for it in d.get("items", []):
            t = it.get("text") or ""
            if it.get("cmd") == "sysctl -ad":
                for line in t.split("\n"):
                    if line.startswith(name + ": "):
                        out["description"] = line[len(name) + 2:]
            elif it.get("cmd") in ("sysctl -aN", "sysctl -aNW", "sysctl -aNT"):
                key = {"sysctl -aN": "exists", "sysctl -aNW": "writable", "sysctl -aNT": "tunable"}[it["cmd"]]
                out[key] = name in set(t.split("\n"))
        return out

    def t_src_grep(self, string, path=""):
        if not isinstance(string, str) or not 3 <= len(string) <= 120 or "\n" in string:
            raise ValueError("string: 3 to 120 characters, one line")
        if not isinstance(path, str) or ".." in path.split("/"):
            raise ValueError("bad path")
        base = os.path.normpath(self.path("usr/src/" + path.lstrip("/")))
        top = os.path.normpath(self.path("usr/src"))
        if not (base == top or base.startswith(top + os.sep)):
            raise ValueError("path outside /usr/src")
        hits, files, t0 = [], 0, time.time()
        for dp, dns, fns in os.walk(base):
            dns[:] = [d for d in dns if not d.startswith(".")]
            for fn in fns:
                if not fn.endswith((".c", ".h", ".S", ".m", ".s", ".src", ".conf")):
                    continue
                files += 1
                p = os.path.join(dp, fn)
                try:
                    with open(p, encoding="utf-8", errors="replace") as f:
                        for i, line in enumerate(f, 1):
                            if string in line:
                                hits.append("%s:%d: %s" % (os.path.relpath(p, top), i, line.strip()[:160]))
                                if len(hits) >= 30:
                                    break
                except OSError:
                    continue
                if len(hits) >= 30 or time.time() - t0 > 20 or files > 60000:
                    break
            if len(hits) >= 30 or time.time() - t0 > 20 or files > 60000:
                break
        return {"label": "may differ from the running kernel: /usr/src is dirty and evolving",
                "string": string, "matches": hits, "complete": len(hits) < 30 and time.time() - t0 <= 20}

    def t_crash_summary(self):
        cores = sorted(glob.glob(self.path("var/crash-host/core.txt.*")),
                       key=lambda p: int(p.rsplit(".", 1)[1]) if p.rsplit(".", 1)[1].isdigit() else -1)
        out = {"dumps": [os.path.basename(p) for p in cores]}
        if cores:
            with open(cores[-1], encoding="utf-8", errors="replace") as f:
                head = f.read(20000)
            m = re.search(r"^panic: .*$", head, re.M)
            out["newest"] = os.path.basename(cores[-1])
            out["panic"] = m.group(0) if m else None
            out["head"] = cap(head, 3000)
        return out

    def t_probe_output(self, id):
        if not isinstance(id, str) or not re.match(r"^p-[0-9]{8}-[0-9]{4}$", id):
            raise ValueError("bad probe id")
        files = glob.glob(os.path.join(self.db, "spool", "probes", id, "*.json"))
        if not files:
            raise ValueError("no output for %s" % id)
        newest = max(files, key=lambda p: (int(os.path.basename(p).split(".")[0]), p))
        with open(newest, encoding="utf-8", errors="replace") as f:
            d = json.load(f)
        return {"id": id, "epoch": d.get("epoch"), "rc": d.get("rc"), "truncated": d.get("truncated"),
                "stdout": cap(d.get("stdout") or "", 4000)}

    def t_list_probes(self):
        out = {}
        for state in ("active", "pending", "rejected", "retired"):
            out[state] = sorted(os.path.basename(p)[:-5] for p in glob.glob(os.path.join(self.db, "probes", state,
                                                                                          "*.json")))
        return out
