#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause
"""vigilantesd -- the jail side of Vigilantes (brief v5, 7.2), unprivileged, Python 3 standard library.

The main thread is the deterministic core, which runs with or without the LLM (blind mode): every few
seconds it writes the heartbeat the host watchdog reads, ingests the new documents of the spool into
SQLite, runs the rules, writes notices by mode and queues the LLM work. A second thread takes the jobs
(triage, questions, reviews, probe proposals) when llama-server answers and Vigilantes is not paused, so a
long LLM call never stops the heartbeat.

Usage:
  vigilantesd.py run  [--db DIR] [--dev-vms LIST] [--llm URL]   the service loop
  vigilantesd.py work [--db DIR] [--llm URL] [--now EPOCH]
                                                      queue what is due, then run the jobs until none is left
                                                      or the LLM stops answering (tests, by hand)
  vigilantesd.py once [--db DIR] [--dev-vms LIST] [--now EPOCH]
                                                      one pass (tests, replay); prints the open anomalies
  vigilantesd.py verify FILE [--db DIR] [--policy DIR] [--root DIR]
                                                      the verifier of 9 on one suggestion: "verified" or
                                                      its reasons (exit 0 or 65)
"""

import argparse
import glob
import os
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from vg.store import Store          # noqa: E402
from vg.ingest import ingest_spool  # noqa: E402
from vg.analyze import Analyzer     # noqa: E402
from vg import output               # noqa: E402
from vg.verify import Refs, verify  # noqa: E402
from vg.llm import LLM              # noqa: E402
from vg.scheduler import Scheduler  # noqa: E402
from vg.worker import Worker        # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
PROMPTS = os.path.join(os.path.dirname(HERE), "prompts")

HEARTBEAT_S = 30
STEP_S = 5


def one_pass(st, db, now, dev_vms):
    n = ingest_spool(st, os.path.join(db, "spool"), now, dev_vms)
    if n:
        Analyzer(st, now, dev_vms).run()
        output.announce(st, db, now)
    return n


def paused(db):
    try:
        with open(os.path.join(db, "state", "paused"), encoding="utf-8") as f:
            return f.read().strip() == "1"
    except OSError:
        return False


def open_questions(db):
    out = []
    for p in sorted(glob.glob(os.path.join(db, "questions", "q-*.json"))):
        qid = os.path.basename(p)[:-5]
        if not os.path.exists(os.path.join(db, "answers", qid + ".md")):
            out.append(qid)
    return out


WEDGE_S = 180   # llama-server present but /health failing this long: a wedge (loading takes ~20-75 s)


def llama_present():
    """True if a llama-server process exists in this jail (it is ours: same user)."""
    try:
        return subprocess.run(["pgrep", "-x", "llama-server"], stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=10).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def write_wedged(db, value):
    """<db>/gpu_wedged (docs/db-layout.md): the epoch of the last wedge seen, 0 when none.  The supervisor
    releases and acquires the card on a new epoch, and gives up after a second one."""
    p = os.path.join(db, "gpu_wedged")
    try:
        with open(p + ".tmp", "w", encoding="utf-8") as f:
            f.write("%d\n" % value)
        os.replace(p + ".tmp", p)
    except OSError:
        pass


def read_wedged(db):
    try:
        with open(os.path.join(db, "gpu_wedged"), encoding="utf-8") as f:
            return int(f.read().strip() or 0)
    except (OSError, ValueError):
        return 0


class WedgeWatch:
    """Phase 2, C5 (2026-12-04): nothing wrote gpu_wedged, so a llama-server that stops answering (stopped,
    hung in the driver, a wedged GPU) was never noticed: vigilantesd just waited blind.  Now: llama-server
    present and unhealthy for WEDGE_S -> one epoch per episode; healthy again -> 0."""

    def __init__(self, db, clock=time.time):
        self.db, self.clock = db, clock
        self.bad_since = None       # start of the current episode (present and unhealthy)
        self.reported = False       # this episode already written
        self.any = read_wedged(db) != 0     # an epoch left by a previous run is cleared too, or the next
                                            # wedge would look like a second one to the supervisor

    def update(self, healthy, present):
        now = self.clock()
        if healthy:
            # 0 only when the model answers again: not when llama-server is merely gone (the supervisor's release
            # stops it), or a wedge after the reset would look like a first one and loop release/acquire
            if self.any:
                write_wedged(self.db, 0)
            self.bad_since, self.reported, self.any = None, False, False
        elif not present:
            self.bad_since, self.reported = None, False
        elif self.bad_since is None:
            self.bad_since = now
        elif not self.reported and now - self.bad_since >= WEDGE_S:
            write_wedged(self.db, int(now))
            self.reported = self.any = True


WEDGE_POLL_S = 30


def wedge_loop(a, stop, llm=None, present=llama_present):
    """The wedge thread: only /health (5 s timeout) every WEDGE_POLL_S.  Its own thread, not the LLM one: a
    chat call on a stopped llama-server blocks up to the client timeout (600 s), and C5 (2026-12-04) saw the
    wedge written 13 min after the stop instead of 3."""
    llm = llm or LLM(a.llm)
    wedge = WedgeWatch(a.db)
    while not stop.is_set():
        healthy = llm.healthy()
        wedge.update(healthy, healthy or present())
        stop.wait(WEDGE_POLL_S)


def work_loop(a, stop):
    """The LLM thread: its own store connection; waits while blind or paused."""
    st = Store(os.path.join(a.db, "vigilantesd.sqlite"))
    sched = Scheduler(st)
    llm = LLM(a.llm, thinking={"on": True, "off": False}.get(a.thinking))
    w = Worker(st, sched, llm, a.db, a.policy, PROMPTS, a.root)
    while not stop.is_set():
        healthy = llm.healthy()
        if paused(a.db) or not healthy:
            stop.wait(30)
            continue
        job = sched.take(int(time.time()))
        if job is None:
            stop.wait(10)
            continue
        w.run(job)
    st.close()


def main():
    ap = argparse.ArgumentParser(prog="vigilantesd")
    ap.add_argument("command", choices=("run", "once", "verify", "work"))
    ap.add_argument("--llm", default="http://127.0.0.1:8080")
    ap.add_argument("--thinking", choices=("on", "off", "default"), default="default",
                    help="chat_template_kwargs enable_thinking for the model (default: the template's own)")
    ap.add_argument("file", nargs="?")
    ap.add_argument("--policy", default="/usr/local/etc/vigilantes")
    ap.add_argument("--root", default="/")
    ap.add_argument("--db", default="/var/db/vigilantes")
    # the VMs of the HAMMER2 work on this host (its bench scripts g1.sh, g4.sh): restarts are dev-activity
    ap.add_argument("--dev-vms", default="h2prova,h2uefi,h2radice",
                    help="comma-separated: VMs whose restarts are dev-activity")
    ap.add_argument("--now", type=int, help="the clock, for once (tests and replay)")
    a = ap.parse_args()
    dev_vms = set(filter(None, a.dev_vms.split(",")))
    st = Store(os.path.join(a.db, "vigilantesd.sqlite"))
    if a.command == "verify":
        import json
        with open(a.file, encoding="utf-8") as f:
            sug = json.load(f)
        reasons = verify(sug, Refs(st, a.db, a.policy, a.root))
        st.close()
        print("verified" if not reasons else "\n".join(reasons))
        return 0 if not reasons else 65
    if a.command == "work":
        now = a.now or int(time.time())
        sched = Scheduler(st)
        sched.recover()
        sched.feed(now, open_questions(a.db))
        llm = LLM(a.llm)
        w = Worker(st, sched, llm, a.db, a.policy, PROMPTS, a.root, clock=(lambda: now) if a.now else time.time)
        n = 0
        while llm.healthy():
            job = sched.take(now)
            if job is None:
                break
            state, note = w.run(job)
            print("%s %s %s: %s" % (job["kind"], job["ref"], state, note))
            n += 1
            if state == "queued":
                break
        st.close()
        return 0
    if a.command == "once":
        now = a.now or int(time.time())
        one_pass(st, a.db, now, dev_vms)
        output.heartbeat(a.db, now)
        for aid, rule, key, sev, first, last, text, tag, announced in st.open_anomalies():
            print("%s\t%s\t%s\t%s" % (sev, rule, key, text))
        st.close()
        return 0
    sched = Scheduler(st)
    sched.recover()
    stop = threading.Event()
    threading.Thread(target=work_loop, args=(a, stop), daemon=True).start()
    threading.Thread(target=wedge_loop, args=(a, stop), daemon=True).start()
    last_hb = last_prune = last_feed = 0
    while True:
        now = int(time.time())
        if now - last_hb >= HEARTBEAT_S:
            output.heartbeat(a.db, now)
            last_hb = now
        one_pass(st, a.db, now, dev_vms)
        if now - last_feed >= 60:
            sched.feed(now, open_questions(a.db))
            last_feed = now
        if now - last_prune >= 3600:
            st.prune(now)
            st.commit()
            last_prune = now
        time.sleep(STEP_S)


if __name__ == "__main__":
    sys.exit(main())
