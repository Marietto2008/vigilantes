# SPDX-License-Identifier: BSD-2-Clause
"""The verifier (brief v5, 9): deterministic, against the host's daily dumps and inventory. A suggestion
of the LLM is rejected, with every reason, when:
  - it does not follow the schema of 9;
  - an evidence reference does not resolve (anomaly:<id>, event:<rowid>, sample:<metric>/<key>,
    probe:<id>);
  - a sysctl does not exist, is not writable for a runtime change, or is not a tunable for loader.conf
    (sysctl -aN, -aNW, -aNT of the last daily document);
  - a binary, a package or a man page does not exist (base trees as the jail sees them; installed
    packages from pkg info -a; a package not installed cannot be verified offline, so it is refused);
  - an rc.conf variable is not defined (defaults/rc.conf, base rc.d scripts, installed packages);
  - an action matches a forbidden pattern of an operator fact, or names an R2/R11 path or token of the
    probe denylist;
  - it repeats an open or rejected suggestion without new evidence.
What cannot be verified is rejected (R5)."""

import json
import os
import re

KINDS = ("fix", "improvement", "capacity", "security", "hygiene")
SEVERITIES = ("info", "advice", "warning", "critical")
ACTION_TYPES = ("sysctl", "loader_tunable", "rc_conf", "pkg", "command", "config_file", "none")
BASE_BIN = ("/bin", "/sbin", "/usr/bin", "/usr/sbin")
RE_ASSIGN = re.compile(r'^\s*([A-Za-z0-9_.%-]+)\s*=\s*"?([^"]*)"?\s*$')


class Refs:
    """What the verifier checks against. Every source can be replaced in the tests."""

    def __init__(self, st, db, policy_dir, root="/"):
        self.st, self.db, self.root = st, db, root
        self.names = self.writable = self.tunable = None
        self.packages = None
        doc = st.get_fact("daily_doc") if st else None
        if doc and os.path.exists(doc):
            self.load_daily(doc)
        with open(os.path.join(policy_dir, "operator-facts.json"), encoding="utf-8") as f:
            self.facts = json.load(f)["facts"]
        self.deny_paths, self.deny_tokens = [], []
        with open(os.path.join(policy_dir, "denylist"), encoding="utf-8") as f:
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) == 2 and p[0] == "path":
                    self.deny_paths.append(p[1])
                elif len(p) == 2 and p[0] == "token":
                    self.deny_tokens.append(p[1])

    def load_daily(self, path):
        with open(path, encoding="utf-8", errors="replace") as f:
            d = json.load(f)
        for it in d.get("items", []):
            t, c = it.get("text") or "", it.get("cmd")
            lines = set(filter(None, t.split("\n")))
            if c == "sysctl -aN" and it.get("rc") == 0:
                self.names = lines
            elif c == "sysctl -aNW" and it.get("rc") == 0:
                self.writable = lines
            elif c == "sysctl -aNT" and it.get("rc") == 0:
                self.tunable = lines
            elif c == "pkg info -a" and it.get("rc") == 0:
                self.packages = {re.sub(r"-[^-]+$", "", l.split()[0]) for l in lines if l.split()}

    def path(self, p):
        return os.path.join(self.root, p.lstrip("/"))

    def exists(self, p):
        return os.path.exists(self.path(p))

    def binary(self, name):
        if name.startswith("/"):
            if self.exists(name):
                return True
            # /usr/local is the host's, not visible in the jail: an installed package of that name
            return name.startswith("/usr/local/") and self.packages is not None and \
                os.path.basename(name) in self.packages
        return any(self.exists(os.path.join(d, name)) for d in BASE_BIN)

    def man(self, ref):
        m = re.match(r"^([A-Za-z0-9_.+-]+)\(([0-9n][a-z]*)\)$", ref)
        if not m:
            return False
        name, sec = m.groups()
        for d in ("/usr/share/man/man%s" % sec[0], "/usr/share/openssl/man/man%s" % sec[0]):
            for ext in ("", ".gz"):
                if self.exists("%s/%s.%s%s" % (d, name, sec, ext)):
                    return True
        return self.packages is not None and name in self.packages

    def rc_var(self, var):
        defaults = self.path("/etc/defaults/rc.conf")
        if os.path.exists(defaults):
            with open(defaults, encoding="utf-8", errors="replace") as f:
                if re.search(r"^%s=" % re.escape(var), f.read(), re.M):
                    return True
        m = re.match(r"^([a-z0-9_]+?)_(enable|flags|args|user|group|env|program|profiles)$", var)
        if m:
            svc = m.group(1)
            if self.exists("/etc/rc.d/" + svc):
                return True
            if self.packages is not None and (svc in self.packages or svc.replace("_", "-") in self.packages):
                return True
        return False


def check_schema(s, reasons):
    for k, kind in (("id", str), ("kind", str), ("severity", str), ("title", str), ("evidence", list),
                    ("diagnosis", str), ("actions", list), ("risk", str), ("rollback", str), ("verification", dict)):
        if not isinstance(s.get(k), kind):
            reasons.append("schema: %s missing or not a %s" % (k, kind.__name__))
    if s.get("kind") not in KINDS:
        reasons.append("schema: kind must be one of " + ", ".join(KINDS))
    if s.get("severity") not in SEVERITIES:
        reasons.append("schema: severity must be one of " + ", ".join(SEVERITIES))
    if isinstance(s.get("id"), str) and not re.match(r"^s-[A-Za-z0-9_.-]{1,64}$", s["id"]):
        reasons.append("schema: bad id")
    for a in s.get("actions") or []:
        if not isinstance(a, dict) or a.get("type") not in ACTION_TYPES or not isinstance(a.get("exact"), str):
            reasons.append("schema: an action needs a type of %s and an exact text" % "|".join(ACTION_TYPES))
    v = s.get("verification") or {}
    if isinstance(v, dict) and not all(isinstance(v.get(k), str) for k in ("metric", "expected", "window")):
        reasons.append("schema: verification needs metric, expected, window")


def check_evidence(s, refs, reasons):
    ev = s.get("evidence") or []
    if not ev:
        reasons.append("evidence: none")
    st = refs.st
    for e in ev:
        r = e.get("ref") if isinstance(e, dict) else None
        if not isinstance(r, str) or ":" not in r:
            reasons.append("evidence: bad reference %r" % (r,))
            continue
        scheme, val = r.split(":", 1)
        ok = False
        if scheme == "anomaly" and val.isdigit():
            ok = st.db.execute("SELECT 1 FROM anomalies WHERE id = ?", (int(val),)).fetchone() is not None
        elif scheme == "event" and val.isdigit():
            ok = st.db.execute("SELECT 1 FROM events WHERE rowid = ?", (int(val),)).fetchone() is not None
        elif scheme == "sample" and "/" in val:
            m, k = val.split("/", 1)
            ok = st.db.execute("SELECT 1 FROM samples WHERE metric = ? AND key = ? LIMIT 1", (m, k)).fetchone() is not None
        elif scheme == "probe" and re.match(r"^p-[0-9]{8}-[0-9]{4}$", val):
            ok = os.path.isdir(os.path.join(refs.db, "spool", "probes", val))
        if not ok:
            reasons.append("evidence: %s does not resolve" % r)


def check_action(a, refs, reasons):
    t, x = a.get("type"), a.get("exact", "")
    if t == "sysctl":
        m = RE_ASSIGN.match(x)
        if not m:
            reasons.append("sysctl: %r is not name=value" % x)
            return
        n = m.group(1)
        if refs.names is None:
            reasons.append("sysctl: no daily dump to check %s against" % n)
        elif n not in refs.names:
            reasons.append("sysctl: %s does not exist" % n)
        elif a.get("requires_reboot"):
            if n not in (refs.tunable or ()):
                reasons.append("sysctl: %s needs a reboot but is not a tunable" % n)
        elif n not in (refs.writable or ()):
            reasons.append("sysctl: %s is not writable at runtime" % n)
    elif t == "loader_tunable":
        m = RE_ASSIGN.match(x)
        if not m:
            reasons.append("loader_tunable: %r is not name=value" % x)
            return
        n = m.group(1)
        if re.match(r"^[a-z0-9_]+_(load|name|type|flags)$", n):
            return		# a module line of loader.conf(5), not a sysctl
        if refs.tunable is None:
            reasons.append("loader_tunable: no daily dump to check %s against" % n)
        elif n not in refs.tunable:
            reasons.append("loader_tunable: %s is not a tunable" % n)
    elif t == "rc_conf":
        m = RE_ASSIGN.match(x)
        if not m:
            reasons.append("rc_conf: %r is not var=\"value\"" % x)
        elif not refs.rc_var(m.group(1)):
            reasons.append("rc_conf: %s is not defined by defaults/rc.conf, a base rc.d script or an installed "
                           "package" % m.group(1))
    elif t == "pkg":
        words = [w for w in x.split() if not w.startswith("-") and w not in ("pkg", "install", "upgrade", "delete",
                                                                           "remove", "lock", "unlock", "info")]
        if refs.packages is None:
            reasons.append("pkg: no package list to check against")
        for w in words:
            if refs.packages is not None and w not in refs.packages:
                reasons.append("pkg: %s is not installed (a new package cannot be verified offline)" % w)
    elif t == "command":
        w = x.split()
        if not w:
            reasons.append("command: empty")
        elif not refs.binary(w[0]):
            reasons.append("command: %s does not exist" % w[0])
    elif t == "config_file":
        if not x.split(":", 1)[0].startswith("/"):
            reasons.append("config_file: %r does not start with an absolute path" % x[:40])


def check_policy(s, refs, reasons):
    texts = [a.get("exact", "") for a in s.get("actions") or [] if isinstance(a, dict)]
    for x in texts:
        for f in refs.facts:
            for pat in f.get("forbid", []):
                if re.search(pat, x, re.I):
                    reasons.append("operator fact %s: the action %r matches %s" % (f["id"], x[:60], pat))
        for p in refs.deny_paths:
            for c in re.findall(r"/[^\s\"';|&]*", x):
                c = os.path.normpath(c)
                if c == p or c.startswith(p + "/"):
                    reasons.append("R2/R11: the action names %s" % p)
        for tok in refs.deny_tokens:
            for word in re.split(r"[\s\"';|&=]+", x):
                if word and re.search(tok, word):
                    reasons.append("R2/R11: the action names %s" % word)


def norm(t):
    return re.sub(r"[^a-z0-9]+", " ", (t or "").lower()).strip()


def check_repeat(s, refs, reasons):
    d = os.path.join(refs.db, "suggestions")
    if not os.path.isdir(d):
        return
    mine_ev = {e.get("ref") for e in s.get("evidence") or [] if isinstance(e, dict)}
    mine_act = {a.get("exact") for a in s.get("actions") or [] if isinstance(a, dict)} - {""}
    for f in os.listdir(d):
        if not f.endswith(".json") or f == "%s.json" % s.get("id"):
            continue
        try:
            with open(os.path.join(d, f), encoding="utf-8") as fh:
                o = json.load(fh)
        except (OSError, ValueError):
            continue
        dec = None
        dp = os.path.join(refs.db, "decisions", f)
        if os.path.exists(dp):
            try:
                with open(dp, encoding="utf-8") as fh:
                    dec = json.load(fh).get("decision")
            except (OSError, ValueError):
                dec = None
        if dec not in (None, "reject"):
            continue
        same = norm(o.get("title")) == norm(s.get("title")) or \
            (mine_act and mine_act == {a.get("exact") for a in o.get("actions") or [] if isinstance(a, dict)})
        their_ev = {e.get("ref") for e in o.get("evidence") or [] if isinstance(e, dict)}
        if same and mine_ev <= their_ev:
            reasons.append("repeats %s (%s) without new evidence" % (o.get("id"), "rejected" if dec else "open"))


def verify(s, refs):
    """Returns the list of reasons; empty means verified."""
    reasons = []
    if not isinstance(s, dict):
        return ["schema: not an object"]
    check_schema(s, reasons)
    check_evidence(s, refs, reasons)
    for a in s.get("actions") or []:
        if isinstance(a, dict):
            check_action(a, refs, reasons)
    check_policy(s, refs, reasons)
    check_repeat(s, refs, reasons)
    for r in s.get("refs") or []:
        if isinstance(r, dict) and "man" in r and not refs.man(r["man"]):
            reasons.append("man page %s does not exist" % r["man"])
    return reasons
