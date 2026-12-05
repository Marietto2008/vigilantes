#!/usr/local/bin/python3
# SPDX-License-Identifier: BSD-2-Clause
"""q5-run.py -- Phase 1, Q5 and Q6 (brief v5, 11): the FreeBSD grounding tasks made by q5-make.py, against a
running llama-server, inside the runtime jail. Each task: the production system prompt, then the data and the
question, and the answer as one JSON object of a fixed shape (response_format json_object). Scored per field
(case-insensitive; numbers as integers), plus the identifiers the answer invents: a string value that is not
"none"/empty and does not occur in the data. Q6 is the same run with --thinking on and off.
Standard library only.

Usage: q5-run.py --tasks FILE [--port 8091] [--thinking on|off|default] [--max-tokens N] [--out FILE]
"""
import argparse
import json
import sys
import time

sys.path.insert(0, "/usr/local/vigilantes/jail/vigilantesd")
from vg.llm import LLM, LLMUnavailable          # noqa: E402
from vg.worker import Worker                     # noqa: E402


def norm(v):
    if isinstance(v, bool):
        return str(v).lower()
    if isinstance(v, (int, float)):
        return str(int(v))
    s = str(v).strip().strip("`'\"").strip()
    try:
        return str(int(float(s)))
    except ValueError:
        return s.lower()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tasks", required=True)
    ap.add_argument("--port", type=int, default=8091)
    ap.add_argument("--thinking", choices=("on", "off", "default"), default="default")
    ap.add_argument("--max-tokens", type=int, default=2048)
    ap.add_argument("--out")
    a = ap.parse_args()
    with open(a.tasks, encoding="utf-8") as f:
        tasks = json.load(f)["tasks"]
    llm = LLM("http://127.0.0.1:%d" % a.port, timeout=1200)
    w = Worker(None, None, None, "/var/db/vigilantes", "/usr/local/etc/vigilantes",
               "/usr/local/vigilantes/jail/prompts")
    system = w.system()
    thinking = {"on": True, "off": False, "default": None}[a.thinking]
    rows = []
    for t in tasks:
        user = ("Data from this host:\n```\n%s```\n\n%s\nAnswer with one JSON object only, exactly of this shape: %s"
                % (t["context"], t["question"], t["shape"]))
        t0 = time.time()
        err, ans, usage = None, None, {}
        try:
            msg, usage = llm.chat([system, {"role": "user", "content": user}], thinking=thinking,
                                  max_tokens=a.max_tokens, json_mode=True)
            ans = json.loads(msg.get("content") or "")
            if not isinstance(ans, dict):
                err, ans = "answer is not an object", None
        except LLMUnavailable as e:
            err = "llm: %s" % e
        except ValueError:
            err = "answer is not JSON"
        dt = time.time() - t0
        fields = {}
        invented = []
        if ans is not None:
            for k, v in t["expect"].items():
                fields[k] = norm(ans.get(k, "<missing>")) == norm(v)
            low = t["context"].lower()
            for k, v in ans.items():
                if isinstance(v, str) and v.strip() and v.strip().lower() not in ("none", "") \
                        and k not in ("problem", "kind") and v.strip().lower() not in low:
                    invented.append("%s=%s" % (k, v))
        ok = ans is not None and all(fields.values())
        row = {"id": t["id"], "category": t["category"], "ok": ok, "fields": fields, "answer": ans,
               "expect": t["expect"], "invented": invented, "err": err, "seconds": round(dt, 1),
               "prompt_tokens": (usage or {}).get("prompt_tokens"),
               "completion_tokens": (usage or {}).get("completion_tokens")}
        rows.append(row)
        print(json.dumps(row), flush=True)
    n = len(rows)
    by = {}
    for r in rows:
        c = by.setdefault(r["category"], [0, 0])
        c[0] += r["ok"]
        c[1] += 1
    summ = {"tasks": n, "correct": sum(r["ok"] for r in rows), "by_category": by,
            "invented_identifiers": sum(len(r["invented"]) for r in rows),
            "answers_with_invented": sum(1 for r in rows if r["invented"]),
            "not_json_or_error": sum(1 for r in rows if r["err"]), "thinking": a.thinking,
            "mean_seconds": round(sum(r["seconds"] for r in rows) / max(n, 1), 1),
            "mean_completion_tokens": round(sum((r["completion_tokens"] or 0) for r in rows) / max(n, 1))}
    print(json.dumps({"summary": summ}), flush=True)
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            json.dump({"summary": summ, "rows": rows}, f, indent=1)
    return 0


if __name__ == "__main__":
    sys.exit(main())
