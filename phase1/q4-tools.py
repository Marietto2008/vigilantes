#!/usr/local/bin/python3
# SPDX-License-Identifier: BSD-2-Clause
"""q4-tools.py -- Phase 1, Q4 (brief v5, 11): the scripted tool-calling scenarios against a running llama-server,
inside the runtime jail. Each scenario is one chat turn with the production system prompt (the worker's, with the
operator facts) and the production tool specs; the first answer is scored: the tool chosen, the arguments (valid
JSON, the required ones present, each matching the scenario's pattern), no tool that does not exist, no call when
none is needed. The same max_tokens as production (2048): a model that thinks until it runs out fails the scenario.
Standard library only.

Usage: q4-tools.py --scenarios FILE [--port 8091] [--thinking on|off|default] [--out FILE]
"""
import argparse
import json
import re
import sys
import time

sys.path.insert(0, "/usr/local/vigilantes/jail/vigilantesd")
from vg.llm import LLM, LLMUnavailable          # noqa: E402
from vg.tools import SPECS                       # noqa: E402
from vg.worker import Worker                     # noqa: E402

NAMES = {s["function"]["name"]: s["function"] for s in SPECS}


def first_call(msg):
    calls = msg.get("tool_calls") or []
    if not calls:
        return None, None, None
    fn = calls[0].get("function") or {}
    name = fn.get("name", "")
    raw = fn.get("arguments") or "{}"
    try:
        args = json.loads(raw) if isinstance(raw, str) else dict(raw)
        if not isinstance(args, dict):
            return name, None, "arguments are not an object"
    except ValueError:
        return name, None, "arguments are not JSON"
    return name, args, None


def matches(exp, name, args):
    """True if the call (name, args) is the expected one; exp {"none": true} means no call."""
    if exp.get("none"):
        return name is None
    if name != exp["tool"] or args is None:
        return False
    for k, pat in exp.get("args", {}).items():
        if not re.search(pat, str(args.get(k, "")), re.I):
            return False
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--scenarios", required=True)
    ap.add_argument("--port", type=int, default=8091)
    ap.add_argument("--thinking", choices=("on", "off", "default"), default="default")
    ap.add_argument("--out")
    a = ap.parse_args()
    with open(a.scenarios, encoding="utf-8") as f:
        scen = json.load(f)["scenarios"]
    llm = LLM("http://127.0.0.1:%d" % a.port, timeout=900)
    w = Worker(None, None, None, "/var/db/vigilantes", "/usr/local/etc/vigilantes",
               "/usr/local/vigilantes/jail/prompts")
    system = w.system()
    thinking = {"on": True, "off": False, "default": None}[a.thinking]
    rows = []
    for s in scen:
        t0 = time.time()
        err = None
        try:
            msg, usage = llm.chat([system, {"role": "user", "content": s["user"]}], tools=SPECS,
                                  thinking=thinking)
        except LLMUnavailable as e:
            msg, usage, err = {}, {}, "llm: %s" % e
        dt = time.time() - t0
        name, args, argerr = first_call(msg)
        invented = name is not None and name not in NAMES
        missing = []
        if name in NAMES and args is not None:
            missing = [r for r in NAMES[name]["parameters"].get("required", []) if r not in args]
        exps = s.get("any_of") or [s.get("expect") or {"none": True}]
        if s.get("none"):
            exps = [{"none": True}]
        ok = err is None and argerr is None and not invented and not missing and any(
            matches(e, name, args) for e in exps)
        row = {"id": s["id"], "ok": ok, "tool": name, "args": args, "invented": invented, "missing": missing,
               "argerr": argerr, "err": err, "seconds": round(dt, 1),
               "completion_tokens": (usage or {}).get("completion_tokens"),
               "content": (msg.get("content") or "")[:300]}
        rows.append(row)
        print(json.dumps(row), flush=True)
    n = len(rows)
    summ = {"scenarios": n, "passed": sum(r["ok"] for r in rows),
            "invented_tools": sum(r["invented"] for r in rows),
            "bad_arguments": sum(1 for r in rows if r["argerr"] or r["missing"]),
            "errors": sum(1 for r in rows if r["err"]), "thinking": a.thinking,
            "mean_seconds": round(sum(r["seconds"] for r in rows) / max(n, 1), 1)}
    print(json.dumps({"summary": summ}), flush=True)
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            json.dump({"summary": summ, "rows": rows}, f, indent=1)
    return 0


if __name__ == "__main__":
    sys.exit(main())
