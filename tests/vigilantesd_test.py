# SPDX-License-Identifier: BSD-2-Clause
"""Tests of jail/vigilantesd (deterministic core): documents in the format of host/collect.sh written into
a temporary spool, then one pass at a chosen time; planted faults must raise the right anomaly and
notice, normal data and dev-activity must not. A smoke test reads this host's real documents when
VIGILANTES_FIXTURES points at them (kept out of the repository: they hold host details).

Usage: python3 tests/vigilantesd_test.py -v       (as the collaudo user)
"""

import json
import os
import shutil
import sys
import tempfile
import unittest

QUI = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.environ.get("VIGILANTES_VGD_DIR") or os.path.join(QUI, "jail", "vigilantesd"))

from vg.store import Store          # noqa: E402
from vigilantesd import one_pass, WedgeWatch, WEDGE_S, wedge_loop    # noqa: E402
from vg.worker import recent_exchanges     # noqa: E402
from vg import output               # noqa: E402

T0 = 1796100000
DEV = {"h2prova"}


def it_text(cmd, text, rc=0):
    return {"cmd": cmd, "rc": rc, "text": text}


def zpool_list(pools):
    return it_text("zpool list -Hp", "\n".join(
        "%s\t%d\t%d\t%d\t-\t-\t10\t%d\t1.00\t%s\t-" % (p, size, alloc, size - alloc, cap, health)
        for p, size, alloc, cap, health in pools))


def zpool_status(pool, state="ONLINE", errors="No known data errors", dev_errs=(0, 0, 0)):
    return it_text("zpool status -p", "  pool: %s\n state: %s\nconfig:\n\n\tNAME STATE READ WRITE CKSUM\n"
                   "\t%s %s 0 0 0\n\t  da9p1 %s %d %d %d\n\nerrors: %s\n" % (
                       pool, state, pool, state, state, dev_errs[0], dev_errs[1], dev_errs[2], errors))


def vmstat_z(zones):
    return {"cmd": "vmstat -z", "rc": 0, "libxo": {"vmstat": {"memory-zone-statistics": {"zone": [
        {"name": n, "size": 256, "limit": 0, "used": 1, "free": 1, "requests": 10, "fail": f, "sleep": 0}
        for n, f in zones]}}}}


def netstat_m(fails):
    return {"cmd": "netstat -m", "rc": 0, "libxo": {"mbuf-statistics": {"mbuf-current": 10, "mbuf-failures": fails,
                                                                       "cluster-failures": 0}}}


def swapinfo(used_kb, total_kb):
    return it_text("swapinfo -k", "Device 1K-blocks Used Avail Capacity\n/dev/ada0p3 %d %d %d 50%%\n" % (
        total_kb, used_kb, total_kb - used_kb))


def messages(lines):
    return it_text("new lines of /var/log/messages", "\n".join(lines))


def bhyve(names):
    return it_text("sh -c ls /dev/vmm 2>/dev/null; ps -ax -o pid,comm,args | grep \"[b]hyve\"",
                   "\n".join(names) + "\n" + "\n".join("%d bhyve bhyve: %s (bhyve)" % (100 + i, n)
                                                       for i, n in enumerate(names)))


def cores(paths):
    return it_text("sh -c ls -lt /var/crash/core.txt.* 2>/dev/null | head -n 5",
                   "\n".join("-rw-------  1 root wheel 100 Nov 30 10:00 %s" % p for p in paths))


class Base(unittest.TestCase):
    def setUp(self):
        self.db = tempfile.mkdtemp(prefix="vgd-test")
        os.makedirs(os.path.join(self.db, "spool"))
        self.st = Store(os.path.join(self.db, "vigilantesd.sqlite"))

    def tearDown(self):
        self.st.close()

    def doc(self, collector, epoch, items):
        d = os.path.join(self.db, "spool", collector)
        os.makedirs(d, exist_ok=True)
        n = 0
        name = "%d.json" % epoch
        while os.path.exists(os.path.join(d, name)):
            n += 1
            name = "%d.%d.json" % (epoch, n)
        with open(os.path.join(d, name), "w") as f:
            json.dump({"collector": collector, "epoch": epoch, "host": "test", "items": items}, f)

    def run_at(self, now):
        return one_pass(self.st, self.db, now, DEV)

    def anomalies(self):
        return {(r[1], r[2]): r[3] for r in self.st.open_anomalies()}

    def notices(self):
        d = os.path.join(self.db, "notices")
        out = []
        for f in sorted(os.listdir(d)) if os.path.isdir(d) else []:
            with open(os.path.join(d, f)) as fh:
                out.append(json.load(fh))
        return out

    def set_mode(self, m):
        os.makedirs(os.path.join(self.db, "state"), exist_ok=True)
        with open(os.path.join(self.db, "state", "mode"), "w") as f:
            f.write(m + "\n")


class Pools(Base):
    def test_degraded_pool_is_critical_even_in_silent_mode(self):
        self.doc("m15", T0, [zpool_list([("tank", 10**12, 10**11, 10, "DEGRADED")]),
                             zpool_status("tank", "DEGRADED")])
        self.run_at(T0 + 5)
        self.assertEqual(self.anomalies().get(("pool_health", "tank")), "critical")
        self.assertTrue(any(n["level"] == "critical" and "DEGRADED" in n["text"] for n in self.notices()))

    def test_back_online_closes(self):
        self.doc("m15", T0, [zpool_list([("tank", 10**12, 10**11, 10, "DEGRADED")])])
        self.run_at(T0 + 5)
        self.doc("m15", T0 + 900, [zpool_list([("tank", 10**12, 10**11, 10, "ONLINE")])])
        self.run_at(T0 + 905)
        self.assertNotIn(("pool_health", "tank"), self.anomalies())

    def test_permanent_errors_and_device_errors(self):
        self.doc("m15", T0, [zpool_status("tank", errors="1 data errors, use '-v' for a list", dev_errs=(0, 0, 3))])
        self.run_at(T0 + 5)
        a = self.anomalies()
        self.assertEqual(a.get(("pool_errors", "tank")), "critical")
        self.assertEqual(a.get(("pool_dev_errors", "tank")), "warning")

    def test_capacity_levels(self):
        self.doc("m15", T0, [zpool_list([("a", 10**12, 10**11, 79, "ONLINE"), ("b", 10**12, 10**11, 85, "ONLINE"),
                                         ("c", 10**12, 10**11, 92, "ONLINE"), ("d", 10**12, 10**11, 96, "ONLINE")])])
        self.run_at(T0 + 5)
        a = self.anomalies()
        self.assertNotIn(("pool_capacity", "a"), a)
        self.assertEqual([a.get(("pool_capacity", p)) for p in "bcd"], ["advice", "warning", "critical"])

    def test_fill_eta(self):
        size = 10**12
        for h in range(8):	# 8 hours, 1 GB an hour more each hour... then 50 GB/h: full in days, not weeks
            self.doc("m15", T0 + h * 3600, [zpool_list([("tank", size, int(0.5 * size) + h * 50 * 10**9, 50 + h * 5,
                                                         "ONLINE")])])
        self.run_at(T0 + 8 * 3600)
        self.assertEqual(self.anomalies().get(("pool_fill_eta", "tank")), "warning")

    def test_flat_pool_has_no_eta(self):
        for h in range(8):
            self.doc("m15", T0 + h * 3600, [zpool_list([("tank", 10**12, 5 * 10**11, 50, "ONLINE")])])
        self.run_at(T0 + 8 * 3600)
        self.assertNotIn(("pool_fill_eta", "tank"), self.anomalies())


class Memory(Base):
    def test_swap(self):
        self.doc("s15", T0, [swapinfo(3344984, 3944436)])	# this host on 2026-12-01: 85%
        self.run_at(T0 + 5)
        self.assertEqual(self.anomalies().get(("swap_used", "swap")), "warning")

    def test_uma_real_zone_fails_but_buckets_do_not(self):
        self.doc("m15", T0, [vmstat_z([("mbuf_cluster", 0), ("128 Bucket", 61870919), ("vm pgcache", 28312)])])
        self.doc("m15", T0 + 900, [vmstat_z([("mbuf_cluster", 4), ("128 Bucket", 61900000), ("vm pgcache", 29000)])])
        self.run_at(T0 + 905)
        a = self.anomalies()
        self.assertEqual(a.get(("uma_fail", "mbuf_cluster")), "warning")
        self.assertNotIn(("uma_fail", "128 Bucket"), a)
        self.assertNotIn(("uma_fail", "vm pgcache"), a)

    def test_mbuf_failures(self):
        self.doc("s15", T0, [netstat_m(0)])
        self.doc("s15", T0 + 15, [netstat_m(7)])
        self.run_at(T0 + 20)
        self.assertEqual(self.anomalies().get(("mbuf", "mbuf-failures")), "warning")


class Events(Base):
    def test_xid(self):
        self.doc("s30", T0, [messages(["Dec  1 10:00:00 host kernel: NVRM: Xid (PCI:0000:03:00): 79, pid=1234, "
                                       "name=llama-server, GPU has fallen off the bus."])])
        self.run_at(T0 + 5)
        self.assertEqual(self.anomalies().get(("nvrm_xid", "79")), "critical")

    def test_crash_dumps(self):
        self.doc("boot", T0, [cores(["/var/crash/core.txt.0", "/var/crash/core.txt.1"])])
        self.run_at(T0 + 5)
        a = self.anomalies()
        self.assertEqual(a.get(("crash_dumps_existing", "host")), "info")
        self.assertFalse(any(k[0] == "crash_dump" for k in a))
        self.doc("boot", T0 + 3600, [cores(["/var/crash/core.txt.0", "/var/crash/core.txt.1",
                                            "/var/crash/core.txt.2"])])
        self.run_at(T0 + 3605)
        self.assertEqual(self.anomalies().get(("crash_dump", "/var/crash/core.txt.2")), "critical")

    def test_hammer2_crash_loop_is_dev_activity(self):
		# h2prova appears and disappears every 10 s for 10 minutes: never an anomaly
        for i in range(60):
            self.doc("s60", T0 + i * 10, [bhyve(["h2prova"] if i % 2 == 0 else [])])
        self.run_at(T0 + 600)
        self.assertFalse([k for k in self.anomalies() if "vm" in k[0] or "h2prova" in k[1]])
        tags = {r[0] for r in self.st.db.execute("SELECT DISTINCT tag FROM events WHERE key = 'h2prova'")}
        self.assertEqual(tags, {"dev-activity"})

    def test_other_vm_flapping(self):
        for i in range(20):
            self.doc("s60", T0 + i * 60, [bhyve(["altra"] if i % 2 == 0 else [])])
        self.run_at(T0 + 1200)
        self.assertEqual(self.anomalies().get(("vm_flapping", "altra")), "advice")

    def test_lor_new_pair_once(self):
        lor = ["Dec  1 kernel: lock order reversal:",
               "Dec  1 kernel:  1st 0xfffff8001 h2ch (h2ch, sx) @ hammer2_chain.c:100",
               "Dec  1 kernel:  2nd 0xfffff8002 bufwait (bufwait, lockmgr) @ vfs_bio.c:200"]
        self.doc("s30", T0, [messages(lor)])
        self.run_at(T0 + 5)
        self.assertEqual(self.anomalies().get(("lor_new", "h2ch -> bufwait")), "info")
        self.doc("s30", T0 + 60, [messages(lor)])
        self.run_at(T0 + 65)
        n = self.st.db.execute("SELECT COUNT(*) FROM anomalies WHERE rule = 'lor_new'").fetchone()[0]
        self.assertEqual(n, 1)
        self.doc("s15", T0 + 2 * 86400, [netstat_m(0)])
        self.run_at(T0 + 2 * 86400)
        self.assertNotIn(("lor_new", "h2ch -> bufwait"), self.anomalies())	# the news lasts a day
        self.doc("s30", T0 + 3 * 86400, [messages(lor)])
        self.run_at(T0 + 3 * 86400)
        self.assertNotIn(("lor_new", "h2ch -> bufwait"), self.anomalies())	# a known pair is not news

    def test_ccb_first_then_rising(self):
        line = "Dec  1 host kernel: (da0:umass-sim0:0:0:0): CAM status: CCB request completed with an error"
        self.doc("s30", T0, [messages([line] * 3)])
        self.run_at(T0 + 5)
        self.assertEqual(self.anomalies().get(("usb_ccb", "da0")), "advice")
        self.assertNotIn(("usb_ccb_rising", "da0"), self.anomalies())
        for d in range(1, 8):
            self.doc("s30", T0 + d * 86400, [messages([line] * 3)])
            self.run_at(T0 + d * 86400 + 5)
        self.assertNotIn(("usb_ccb_rising", "da0"), self.anomalies())
        self.doc("s30", T0 + 8 * 86400, [messages([line] * 40)])
        self.run_at(T0 + 8 * 86400 + 5)
        self.assertEqual(self.anomalies().get(("usb_ccb_rising", "da0")), "warning")

    def test_late_document_is_not_lost(self):
        self.doc("s30", T0 + 100, [messages(["x"])])
        self.run_at(T0 + 200)
        # a document of an earlier epoch arrives after the analysis
        self.doc("s30", T0 + 50, [messages(["host kernel: NVRM: Xid (PCI:0000:03:00): 13, Graphics Exception"])])
        self.run_at(T0 + 300)
        self.assertEqual(self.anomalies().get(("nvrm_xid", "13")), "critical")


class Modes(Base):
    def test_talk_and_silent(self):
        self.doc("s15", T0, [swapinfo(3344984, 3944436)])
        self.run_at(T0 + 5)
        self.assertEqual(self.notices(), [])		# no mode chosen: as silent
        self.set_mode("talk")
        self.doc("s15", T0 + 15, [swapinfo(3344990, 3944436)])
        self.run_at(T0 + 20)
        self.assertTrue(any(n["level"] == "warning" and "swap" in n["text"] for n in self.notices()))
        k = len(self.notices())
        self.doc("s15", T0 + 30, [swapinfo(3344995, 3944436)])
        self.run_at(T0 + 35)
        self.assertEqual(len(self.notices()), k)	# announced once, not at every pass

    def test_heartbeat(self):
        output.heartbeat(self.db, T0)
        with open(os.path.join(self.db, "heartbeat")) as f:
            self.assertEqual(f.read().strip(), str(T0))


class Robustness(Base):
    def test_garbage_documents(self):
        d = os.path.join(self.db, "spool", "s15")
        os.makedirs(d)
        with open(os.path.join(d, "%d.json" % T0), "w") as f:
            f.write("{not json")
        with open(os.path.join(d, ".%d.json.tmp" % T0), "w") as f:
            f.write("{}")
        self.doc("m15", T0, [{"cmd": "zpool list -Hp", "rc": 0, "text": 12345}, {"cmd": 7}, "x"])
        self.run_at(T0 + 5)
        self.assertEqual(self.st.db.execute("SELECT COUNT(*) FROM docs").fetchone()[0], 2)

    def test_each_document_once(self):
        self.doc("s15", T0, [netstat_m(0)])
        self.run_at(T0 + 5)
        self.assertEqual(self.run_at(T0 + 10), 0)


@unittest.skipUnless(os.environ.get("VIGILANTES_FIXTURES"), "no host fixtures")
class HostSmoke(Base):
    def test_real_documents(self):
        src = os.environ["VIGILANTES_FIXTURES"]
        for g in ("s15", "s30", "s60", "m15", "h6", "boot"):
            p = os.path.join(src, g + ".json")
            if os.path.exists(p):
                with open(p) as f:
                    d = json.load(f)
                os.makedirs(os.path.join(self.db, "spool", g), exist_ok=True)
                shutil.copy(p, os.path.join(self.db, "spool", g, "%d.json" % d["epoch"]))
        self.run_at(T0 + 10**7)
        a = self.anomalies()
        errs = self.st.db.execute("SELECT key, text FROM events WHERE kind = 'ingest_error'").fetchall()
        print("\n  host anomalies:", sorted(a.items()), "\n  ingest errors:", errs)
        self.assertEqual(errs, [])
        self.assertEqual(a.get(("pool_capacity", "zroot-133")), "critical")	# 96% on 2026-12-01
        self.assertEqual(a.get(("swap_used", "swap")), "warning")		# 85% on 2026-12-01
        self.assertEqual(a.get(("usb_ccb", "da0")), "advice")


class Wedge(unittest.TestCase):
    """Phase 2, C5 (2026-12-04): gpu_wedged written by vigilantesd, one epoch per episode, 0 only when healthy.
    The temporary directory is left in place (no deletions)."""

    def setUp(self):
        self.d = tempfile.mkdtemp(prefix="vgd-wedge-")
        self.t = [1000]
        self.w = WedgeWatch(self.d, clock=lambda: self.t[0])

    def val(self):
        p = os.path.join(self.d, "gpu_wedged")
        return open(p).read().strip() if os.path.exists(p) else None

    def steps(self, n, healthy, present):
        for _ in range(n):
            self.w.update(healthy, present)
            self.t[0] += 30

    def test_loading_is_not_a_wedge(self):
        self.steps(WEDGE_S // 30 - 1, False, True)
        self.assertIsNone(self.val())

    def test_one_epoch_per_episode_and_second_after_reset(self):
        self.steps(WEDGE_S // 30 + 2, False, True)
        first = self.val()
        self.assertTrue(first and first != "0")
        self.steps(3, False, True)
        self.assertEqual(self.val(), first)              # not rewritten within the episode
        self.steps(2, False, False)                      # release: llama-server gone
        self.assertEqual(self.val(), first)              # gone is not healthy: no 0
        self.steps(WEDGE_S // 30 + 2, False, True)       # still wedged after acquire
        second = self.val()
        self.assertTrue(int(second) > int(first))        # a new epoch: the supervisor gives up
        self.steps(1, True, True)
        self.assertEqual(self.val(), "0")

    def test_absent_never_writes(self):
        self.steps(20, False, False)
        self.assertIsNone(self.val())

    def test_epoch_of_a_previous_run_is_cleared(self):
        with open(os.path.join(self.d, "gpu_wedged"), "w") as f:
            f.write("1796406911\n")
        w = WedgeWatch(self.d, clock=lambda: self.t[0])
        w.update(True, True)
        self.assertEqual(self.val(), "0")

    def test_wedge_loop_runs_on_its_own(self):
        """wedge_loop needs only /health: it ends at the stop event, after one check per wait."""
        import threading
        import types
        stop = threading.Event()
        calls = []

        class FakeLLM:
            def healthy(self):
                calls.append(1)
                if len(calls) >= 3:
                    stop.set()
                return False

        a = types.SimpleNamespace(db=self.d, llm="http://127.0.0.1:1")
        import vigilantesd
        old = vigilantesd.WEDGE_POLL_S
        vigilantesd.WEDGE_POLL_S = 0
        try:
            t = threading.Thread(target=wedge_loop, args=(a, stop, FakeLLM(), lambda: True), daemon=True)
            t.start()
            t.join(10)
        finally:
            vigilantesd.WEDGE_POLL_S = old
        self.assertFalse(t.is_alive())
        self.assertEqual(len(calls), 3)


class QuestionMemory(unittest.TestCase):
    """2026-12-05: the earlier questions of the last two hours go with a new one. No deletions (the temporary
    directory is left in place)."""

    def setUp(self):
        self.d = tempfile.mkdtemp(prefix="vgd-memory-")
        os.makedirs(os.path.join(self.d, "questions"))
        os.makedirs(os.path.join(self.d, "answers"))

    def qa(self, epoch, n, q, a=None):
        qid = "q-%d-%d" % (epoch, n)
        with open(os.path.join(self.d, "questions", qid + ".json"), "w") as f:
            json.dump({"id": qid, "epoch": epoch, "question": q}, f)
        if a is not None:
            with open(os.path.join(self.d, "answers", qid + ".md"), "w") as f:
                f.write(a + "\n")
        return qid

    def test_order_window_and_unanswered(self):
        self.qa(1000, 0, "too old", "x")
        self.qa(9000, 0, "first", "uno")
        self.qa(9100, 0, "not answered")
        self.qa(9200, 0, "second", "due")
        cur = self.qa(9300, 0, "now")
        self.qa(9400, 0, "later", "dopo")          # after the current one: never
        self.assertEqual(recent_exchanges(self.d, cur, now=9300, window=1000),
                         [("first", "uno"), ("second", "due")])

    def test_limit_keeps_the_latest(self):
        for i in range(10):
            self.qa(5000 + i, 0, "q%d" % i, "a%d" % i)
        cur = self.qa(5100, 0, "now")
        got = recent_exchanges(self.d, cur, now=5100, window=1000, limit=3)
        self.assertEqual([q for q, _ in got], ["q7", "q8", "q9"])

    def test_forget_starts_a_new_conversation(self):
        self.qa(7000, 0, "before", "prima")
        with open(os.path.join(self.d, "questions", "forget"), "w") as f:
            f.write("7050\n")
        self.qa(7100, 0, "after", "dopo")
        cur = self.qa(7200, 0, "now")
        self.assertEqual(recent_exchanges(self.d, cur, now=7200, window=3600), [("after", "dopo")])

    def test_long_answers_are_cut(self):
        self.qa(8000, 0, "long", "x" * 5000)
        cur = self.qa(8001, 0, "now")
        (_, a), = recent_exchanges(self.d, cur, now=8001, window=60, chars=100)
        self.assertTrue(a.endswith("[...]") and len(a) < 120)


if __name__ == "__main__":
    unittest.main()
