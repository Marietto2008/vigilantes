# SPDX-License-Identifier: BSD-2-Clause
"""Tests of the LLM side of vigilantesd (vg/llm, scheduler, tools, worker) against a fake llama-server: a
local HTTP server that answers /health, /tokenize and /v1/chat/completions from a script of replies (tool
calls included) and records the requests. A probe the fake model proposes is validated by the host's real
vigilantes-exec. No GPU, no model, nothing outside a temporary directory.

Usage: python3 tests/llm_test.py -v       (as the collaudo user)
"""

import gzip
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

QUI = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.environ.get("VIGILANTES_VGD_DIR") or os.path.join(QUI, "jail", "vigilantesd"))

from vg.store import Store                      # noqa: E402
from vg.llm import LLM                          # noqa: E402
from vg.scheduler import Scheduler, P_CRITICAL, P_TRIAGE, P_HOURLY, P_PROBES  # noqa: E402
from vg.tools import ToolBox                    # noqa: E402
from vg.worker import Worker, extract_json      # noqa: E402

POLICY = os.path.join(QUI, "host", "policy")
PROMPTS = os.path.join(QUI, "jail", "prompts")
NOW = 1796200000


class Fake:
    healthy = True
    script = []
    requests = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if self.path == "/health":
            if Fake.healthy:
                self.reply(200, {"status": "ok"})
            else:
                self.reply(503, {"error": {"code": 503, "message": "Loading model", "type": "unavailable_error"}})
        else:
            self.reply(404, {})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if not Fake.healthy:
            return self.reply(503, {"error": {"code": 503}})
        if self.path == "/tokenize":
            return self.reply(200, {"tokens": list(range(len(body["content"].split())))})
        if self.path == "/v1/chat/completions":
            Fake.requests.append(body)
            msg = Fake.script.pop(0) if Fake.script else {"role": "assistant", "content": '{"none": "script empty"}'}
            return self.reply(200, {"choices": [{"message": msg}], "usage": {"total_tokens": 10}})
        self.reply(404, {})


def say(content):
    return {"role": "assistant", "content": content if isinstance(content, str) else json.dumps(content)}


def tool_call(name, args, cid="c1"):
    return {"role": "assistant", "content": "", "tool_calls": [
        {"id": cid, "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}


SUGGESTION = {"kind": "capacity", "severity": "warning", "self_affecting": False,
              "title": "Swap is 85% used", "evidence": [{"ref": "sample:swap/used_kb"}],
              "diagnosis": "swap use has been high for days", "actions": [
                  {"type": "command", "exact": "swapinfo -k", "requires_reboot": False}],
              "risk": "none, it only reads", "rollback": "nothing to undo",
              "verification": {"metric": "swap used", "expected": "below 80%", "window": "24h"},
              "refs": [{"man": "swapinfo(8)"}]}


class Base(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.url = "http://127.0.0.1:%d" % cls.srv.server_address[1]

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def setUp(self):
        Fake.healthy, Fake.script, Fake.requests = True, [], []
        self.db = tempfile.mkdtemp(prefix="vgl-test")
        self.root = os.path.join(self.db, "root")
        for p in ("usr/sbin/swapinfo", "sbin/sysctl"):
            os.makedirs(os.path.dirname(os.path.join(self.root, p)), exist_ok=True)
            open(os.path.join(self.root, p), "w").close()
        os.makedirs(os.path.join(self.root, "usr/share/man/man8"))
        with gzip.open(os.path.join(self.root, "usr/share/man/man8/swapinfo.8.gz"), "wt") as f:
            f.write('.\\" comment\n.Dd 2026\n.Sh NAME\n.Nm swapinfo\n.Nd display free swap space\n.Sh DESCRIPTION\n'
                    'The \\fBswapinfo\\fP utility prints swap usage.\n')
        os.makedirs(os.path.join(self.root, "usr/src/sys/vm"))
        with open(os.path.join(self.root, "usr/src/sys/vm/swap_pager.c"), "w") as f:
            f.write("/* a comment */\nint swap_pager_full;\nstatic int nsw_wcount_async;\n")
        self.st = Store(os.path.join(self.db, "vigilantesd.sqlite"))
        for i in range(10):
            self.st.sample(NOW - 3600 * (10 - i), "swap", "used_kb", 3300000 + i)
            self.st.sample(NOW - 3600 * (10 - i), "swap", "total_kb", 3944436)
        self.aid = self.st.raise_anomaly("swap_used", "swap", "warning", "swap 85% used", NOW - 60)[0]
        self.st.commit()
        self.sched = Scheduler(self.st)
        self.llm = LLM(self.url, timeout=10)
        self.w = Worker(self.st, self.sched, self.llm, self.db, POLICY, PROMPTS, self.root, clock=lambda: NOW)

    def tearDown(self):
        self.st.close()

    def job(self, kind="triage", ref=None):
        self.sched.enqueue(P_TRIAGE, kind, ref or "%d:warning" % self.aid, NOW)
        return self.sched.take(NOW)

    def suggestions(self):
        d = os.path.join(self.db, "suggestions")
        return sorted(os.listdir(d)) if os.path.isdir(d) else []


class Triage(Base):
    def test_tool_then_verified_suggestion(self):
        Fake.script = [tool_call("query_metrics", {"metric": "swap", "key": "used_kb", "hours": 24}), say(SUGGESTION)]
        state, note = self.w.run(self.job())
        self.assertEqual(state, "done", note)
        sid = "s-%d-%d" % (NOW, self.aid)
		# the id is ours, the source anomaly is in the evidence, the tool output reached the model
        self.assertEqual(self.suggestions(), [sid + ".json", sid + ".md"])
        with open(os.path.join(self.db, "suggestions", sid + ".json")) as f:
            s = json.load(f)
        self.assertEqual(s["evidence"][0], {"ref": "anomaly:%d" % self.aid})
        tool_msgs = [m for m in Fake.requests[1]["messages"] if m.get("role") == "tool"]
        self.assertTrue(tool_msgs and "used_kb" in tool_msgs[0]["content"])
        with open(os.path.join(self.db, "suggestions", sid + ".md")) as f:
            self.assertEqual(f.readline().strip(), "# warning capacity: Swap is 85% used")
        self.assertIn("tools", Fake.requests[0])
        self.assertIn("Operator facts", Fake.requests[0]["messages"][0]["content"])
        self.assertIn("freebsd-update", Fake.requests[0]["messages"][0]["content"])

    def test_model_id_replaced(self):
        Fake.script = [say(dict(SUGGESTION, id="s-0000"))]
        state, note = self.w.run(self.job())
        self.assertEqual(state, "done", note)
        self.assertEqual(self.suggestions(), ["s-%d-%d.json" % (NOW, self.aid), "s-%d-%d.md" % (NOW, self.aid)])

    def test_hallucination_rejected_then_withdrawn(self):
        bad = dict(SUGGESTION, actions=[{"type": "sysctl", "exact": "vm.swap_turbo=1", "requires_reboot": False}])
        Fake.script = [say(bad), say({"none": "on reflection, nothing to change"})]
        state, note = self.w.run(self.job())
        self.assertEqual(state, "done")
        self.assertIn("no suggestion", note)
        self.assertEqual(self.suggestions(), [])
        retry = Fake.requests[1]["messages"][-1]["content"]
        self.assertIn("The verifier rejected it", retry)
        self.assertIn("vm.swap_turbo", retry)
        self.assertEqual(self.st.db.execute("SELECT final FROM rejections").fetchall(), [(0,)])

    def test_rejected_twice_is_dropped_and_counted(self):
        bad = dict(SUGGESTION, actions=[{"type": "command", "exact": "freebsd-update fetch install"}])
        Fake.script = [say(bad), say(bad)]
        state, note = self.w.run(self.job())
        self.assertEqual(state, "dropped")
        self.assertEqual(self.suggestions(), [])
        self.assertEqual(self.st.db.execute("SELECT final FROM rejections ORDER BY rowid").fetchall(), [(0,), (1,)])
        self.assertEqual(self.sched.kpi(NOW + 10)["dropped_after_retry"], 1)

    def test_not_json(self):
        Fake.script = [say("I think you should add swap."), say("```json\n" + json.dumps(SUGGESTION) + "\n```")]
        state, note = self.w.run(self.job())
        self.assertEqual(state, "done", note)
        self.assertEqual(len(self.suggestions()), 2)

    def test_blind_mode(self):
        Fake.healthy = False
        self.assertFalse(self.llm.healthy())
        state, note = self.w.run(self.job())
        self.assertEqual(state, "queued")
        self.assertEqual(self.st.db.execute("SELECT state FROM jobs").fetchone()[0], "queued")
        self.assertEqual(self.sched.used(NOW + 1), 0)	# blind time is not LLM time

    def test_digest_budget(self):
        for i in range(400):
            self.st.event(NOW - i, "usb_ccb_error", "da0", " ".join(["word"] * 40))
        aid = self.st.raise_anomaly("usb_ccb", "da0", "advice", "da0 errors", NOW)[0]
        a = self.st.db.execute("SELECT id, rule, key, severity, first, last, text, tag FROM anomalies WHERE id = ?",
                               (aid,)).fetchone()
        d = self.w.digest(a)
        self.assertLessEqual(len(d.split()), 2000)
        self.assertIn("anomaly:%d" % aid, d)


class Other(Base):
    def test_ask(self):
        os.makedirs(os.path.join(self.db, "questions"))
        with open(os.path.join(self.db, "questions", "q-1-0.json"), "w") as f:
            json.dump({"id": "q-1-0", "epoch": 1, "question": "perche' la swap cresce?"}, f)
        Fake.script = [say("La swap cresce perche'... (risposta)")]
        state, note = self.w.run(self.job("ask", "q-1-0"))
        self.assertEqual(state, "done")
        with open(os.path.join(self.db, "answers", "q-1-0.md")) as f:
            self.assertIn("risposta", f.read())
        self.assertIn("perche' la swap cresce?", Fake.requests[0]["messages"][-1]["content"])

    def test_review_skipped_without_news(self):
        self.st.clear_anomaly("swap_used", "swap", NOW - 7200)
        self.st.db.execute("UPDATE anomalies SET last = ?", (NOW - 7200,))
        self.st.commit()
        state, note = self.w.run(self.job("review", "1"))
        self.assertEqual((state, note), ("done", "nothing to review"))
        self.assertEqual(Fake.requests, [])

    def test_review_written(self):
        Fake.script = [say("Swap stable at 85%.")]
        state, note = self.w.run(self.job("review", "2"))
        self.assertEqual(state, "done")
        self.assertTrue(os.listdir(os.path.join(self.db, "reports")))

    def test_probe_proposal_validated_by_the_host(self):
        Fake.script = [say({"purpose": "ARC size", "question": "c-0001: is the ARC squeezed by swap?",
                            "argv": ["/sbin/sysctl", "-n", "kstat.zfs.misc.arcstats.size"], "interval_s": 300,
                            "privilege": "none", "max_runtime_s": 5, "max_output_bytes": 4096, "id": "p-evil",
                            "env": "X=1"})]
        state, note = self.w.run(self.job("probes", "day"))
        self.assertEqual(state, "done", note)
        out = os.path.join(self.db, "outbox", "probes")
        files = os.listdir(out)
        self.assertEqual(len(files), 1)
        self.assertRegex(files[0], r"^p-\d{8}-0001\.json$")		# the model's id is replaced
        with open(os.path.join(out, files[0])) as f:
            self.assertEqual(set(json.load(f)), {"id", "purpose", "question", "argv", "interval_s", "privilege",
                                                 "max_runtime_s", "max_output_bytes"})
        r = subprocess.run(["sh", os.path.join(QUI, "host", "vigilantes-exec"), "validate", os.path.join(out, files[0])],
                           env=dict(os.environ, VIGILANTES_POLICY=POLICY, VIGILANTES_DB=os.path.join(self.db, "x"),
                                    VIGILANTES_EXEC_LOCKED="1"), capture_output=True, text=True)
        self.assertEqual(r.stdout.strip(), "ok", r.stdout + r.stderr)
        self.assertIn("/sbin/sysctl", Fake.requests[0]["messages"][-1]["content"])	# the allowlist was shown


class Sched(Base):
    def test_priorities_and_budget(self):
        s = self.sched
        s.enqueue(P_PROBES, "probes", "d", NOW)
        s.enqueue(P_HOURLY, "review", "h", NOW)
        s.enqueue(P_TRIAGE, "triage", "9:warning", NOW)
        s.enqueue(P_CRITICAL, "triage", "8:critical", NOW)
        self.assertIsNone(s.enqueue(P_TRIAGE, "triage", "9:warning", NOW))		# not twice
        order = []
        while True:
            j = s.take(NOW)
            if not j:
                break
            order.append(j["kind"] + ":" + j["ref"])
            s.finish(j, "done", NOW, 0)
        self.assertEqual(order, ["triage:8:critical", "triage:9:warning", "review:h", "probes:d"])
        s.enqueue(P_HOURLY, "review", "h2", NOW)
        s.enqueue(P_CRITICAL, "triage", "7:critical", NOW)
        s.db.execute("INSERT INTO llm_usage VALUES (?, 1300, 'triage')", (NOW - 10,))
        j = s.take(NOW)
        self.assertEqual(j["ref"], "7:critical")				# over budget, P0 passes
        s.finish(j, "done", NOW, 0)
        self.assertIsNone(s.take(NOW))					# P2 waits
        self.assertEqual(s.take(NOW + 3700)["ref"], "h2")			# an hour later it runs

    def test_recover_and_feed(self):
        s = self.sched
        j = self.job()
        s.recover()
        self.assertEqual(s.db.execute("SELECT state FROM jobs WHERE id = ?", (j["id"],)).fetchone()[0], "queued")
        info = self.st.raise_anomaly("lor_new", "a -> b", "info", "x", NOW)[0]
        dev = self.st.raise_anomaly("vm_flapping", "h2prova", "advice", "x", NOW, "dev-activity")[0]
        self.st.commit()
        s.feed(NOW)
        kinds = {r[0] for r in s.db.execute("SELECT kind || ':' || ref FROM jobs WHERE state = 'queued'")}
        self.assertNotIn("triage:%d:info" % info, kinds)		# info is not triaged
        self.assertNotIn("triage:%d:advice" % dev, kinds)		# dev-activity is not triaged
        self.assertIn("triage:%d:warning" % self.aid, kinds)		# the check can see a triage job
        self.assertTrue({"review:%d" % (NOW // 3600), "deep:%d" % (NOW // 86400)} <= kinds)
        # escalation: the same anomaly, more severe, is triaged again
        j = s.take(NOW)
        s.finish(j, "done", NOW, 0)
        self.st.raise_anomaly("swap_used", "swap", "critical", "swap 96%", NOW)
        self.st.commit()
        s.feed(NOW)
        self.assertTrue(s.db.execute("SELECT 1 FROM jobs WHERE ref = ? AND state = 'queued'",
                                     ("%d:critical" % self.aid,)).fetchone())


class Daemon(Base):
    def test_the_whole_daemon(self):
		# vigilantesd.py run, for real, against the fake llama-server: spool -> anomaly -> triage -> suggestion
        import time
        os.makedirs(os.path.join(self.db, "spool", "s15"))
        now = int(time.time())
        with open(os.path.join(self.db, "spool", "s15", "%d.json" % now), "w") as f:
            json.dump({"collector": "s15", "epoch": now, "items": [{"cmd": "swapinfo -k", "rc": 0, "text":
                       "Device 1K-blocks Used Avail Capacity\n/dev/ada0p3 3944436 3344984 599452 85%\n"}]}, f)
        db2 = os.path.join(self.db, "d2")	# a database of its own: this test's store stays out of it
        os.makedirs(db2)
        os.rename(os.path.join(self.db, "spool"), os.path.join(db2, "spool"))
        Fake.script = [say(dict(SUGGESTION, evidence=[{"ref": "sample:swap/used_kb"}]))]
        p = subprocess.Popen([sys.executable, os.path.join(QUI, "jail", "vigilantesd", "vigilantesd.py"), "run",
                              "--db", db2, "--llm", self.url, "--policy", POLICY, "--root", self.root],
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        try:
            deadline = time.time() + 60
            sug = []
            while time.time() < deadline:
                d = os.path.join(db2, "suggestions")
                sug = os.listdir(d) if os.path.isdir(d) else []
                if len(sug) == 2:
                    break
                time.sleep(1)
            self.assertTrue(os.path.exists(os.path.join(db2, "heartbeat")))
            self.assertEqual(len(sug), 2, "no suggestion in 60 s")
            self.assertTrue(any(f.endswith(".md") for f in sug))
        finally:
            p.terminate()
            p.wait(10)


class Tools(Base):
    def tb(self):
        return ToolBox(self.st, self.db, self.root, now=NOW)

    def test_tools(self):
        tb = self.tb()
        self.assertIn('"last": 3300009', tb.call("query_metrics", {"metric": "swap", "key": "used_kb"}))
        self.assertIn("utility prints swap usage", tb.call("man", {"page": "swapinfo(8)"}))
        self.assertIn("no manual page", tb.call("man", {"page": "turbo(8)"}))
        g = json.loads(tb.call("src_grep", {"string": "swap_pager_full", "path": "sys"}))
        self.assertEqual(g["matches"], ["sys/vm/swap_pager.c:2: int swap_pager_full;"])
        self.assertIn("may differ from the running kernel", g["label"])
        self.assertIn("bad path", tb.call("src_grep", {"string": "root", "path": "../../etc"}))
        self.assertIn("error", tb.call("rm_rf", {}))
        tb.t_secret = lambda: {"leaked": True}		# a method that is not a declared tool
        self.assertIn("no tool secret", tb.call("secret", {}))
        self.assertIn("error", tb.call("query_metrics", {"metric": "swap", "key": "used_kb", "hours": 99999}))
        self.assertIn("error", tb.call("query_metrics", "not json"))
        self.assertIn("swapinfo(8)", tb.call("apropos", {"word": "swapinfo"}))

    def test_extract_json(self):
        self.assertEqual(extract_json('<think>hmm</think>\n{"none": "x"}'), {"none": "x"})
        with self.assertRaises(ValueError):
            extract_json("[1, 2]")


if __name__ == "__main__":
    unittest.main()
