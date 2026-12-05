# SPDX-License-Identifier: BSD-2-Clause
"""The LLM scheduler (brief v5, 7.2): one slot, a durable queue in SQLite, priorities
  P0 critical triage, P1 anomaly triage (and the owner's questions: they are waiting), P2 hourly review,
  P3 daily deep review (crash dumps included), P4 probe generation, P5 improvement research (idle time),
and a duty-cycle budget (LLM seconds per hour) that P0 and P1 bypass. The queue survives restarts: a job
running when the daemon stopped is queued again. In blind mode nothing is taken: the queue waits."""

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
    id INTEGER PRIMARY KEY AUTOINCREMENT, prio INTEGER NOT NULL, kind TEXT NOT NULL, ref TEXT NOT NULL,
    state TEXT NOT NULL, created INTEGER NOT NULL, started INTEGER, finished INTEGER,
    attempts INTEGER NOT NULL DEFAULT 0, note TEXT NOT NULL DEFAULT '');
CREATE INDEX IF NOT EXISTS jobs_state ON jobs (state, prio, id);
CREATE TABLE IF NOT EXISTS llm_usage (epoch INTEGER NOT NULL, seconds REAL NOT NULL, kind TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS rejections (epoch INTEGER NOT NULL, job INTEGER NOT NULL, final INTEGER NOT NULL,
    reasons TEXT NOT NULL);
"""

P_CRITICAL, P_TRIAGE, P_HOURLY, P_DAILY, P_PROBES, P_RESEARCH = range(6)
BUDGET_S = 1200			# LLM seconds per hour for P2..P5: a third of the time
MAX_ATTEMPTS = 3


class Scheduler:
    def __init__(self, st, budget_s=BUDGET_S):
        self.st, self.db, self.budget_s = st, st.db, budget_s
        self.db.executescript(SCHEMA)
        self.db.commit()

    def recover(self):
        """At start: what was running when the daemon stopped goes back to the queue."""
        self.db.execute("UPDATE jobs SET state = 'queued' WHERE state = 'running'")
        self.db.commit()

    def enqueue(self, prio, kind, ref, now):
        """Queue a job unless the same one is queued or running. Returns its id or None."""
        if self.db.execute("SELECT 1 FROM jobs WHERE kind = ? AND ref = ? AND state IN ('queued', 'running')",
                           (kind, ref)).fetchone():
            return None
        cur = self.db.execute("INSERT INTO jobs (prio, kind, ref, state, created) VALUES (?, ?, ?, 'queued', ?)",
                              (prio, kind, ref, now))
        self.db.commit()
        return cur.lastrowid

    def done_before(self, kind, ref):
        return self.db.execute("SELECT 1 FROM jobs WHERE kind = ? AND ref = ? AND state IN ('done', 'dropped')",
                               (kind, ref)).fetchone() is not None

    def used(self, now):
        r = self.db.execute("SELECT COALESCE(SUM(seconds), 0) FROM llm_usage WHERE epoch > ?", (now - 3600,))
        return r.fetchone()[0]

    def take(self, now):
        """The next job to run, or None: P0 and P1 always; P2..P5 only within the budget."""
        over = self.used(now) >= self.budget_s
        q = "SELECT id, prio, kind, ref, attempts FROM jobs WHERE state = 'queued'"
        if over:
            q += " AND prio <= %d" % P_TRIAGE
        r = self.db.execute(q + " ORDER BY prio, id LIMIT 1").fetchone()
        if not r:
            return None
        self.db.execute("UPDATE jobs SET state = 'running', started = ?, attempts = attempts + 1 WHERE id = ?",
                        (now, r[0]))
        self.db.commit()
        return {"id": r[0], "prio": r[1], "kind": r[2], "ref": r[3], "attempts": r[4] + 1}

    def finish(self, job, state, now, seconds, note=""):
        """state: done | dropped | queued (blind: back to the queue) | failed."""
        if state == "failed" and job["attempts"] < MAX_ATTEMPTS:
            state = "queued"
        self.db.execute("UPDATE jobs SET state = ?, finished = ?, note = ? WHERE id = ?",
                        (state, now, note[:500], job["id"]))
        if seconds:
            self.db.execute("INSERT INTO llm_usage VALUES (?, ?, ?)", (now, seconds, job["kind"]))
        self.db.commit()

    def reject(self, job, now, final, reasons):
        self.db.execute("INSERT INTO rejections VALUES (?, ?, ?, ?)", (now, job["id"], 1 if final else 0,
                                                                      "\n".join(reasons)[:2000]))
        self.db.commit()

    # ---------------------------------------------------------------- what to queue
    def feed(self, now, questions=()):
        """Queue what is due: triage of open anomalies (critical P0, advice and warning P1), the owner's
        questions (P1), the hourly and daily reviews, the daily probe generation."""
        for aid, rule, key, sev, first, last, text, tag, announced in self.st.open_anomalies():
            if sev in ("info",) or tag == "dev-activity":
                continue
            ref = "%d:%s" % (aid, sev)
            if self.done_before("triage", ref):
                continue
            self.enqueue(P_CRITICAL if sev == "critical" else P_TRIAGE, "triage", ref, now)
        for qid in questions:
            if not self.done_before("ask", qid):
                self.enqueue(P_TRIAGE, "ask", qid, now)
        hour, day = str(now // 3600), str(now // 86400)
        if not self.done_before("review", hour):
            self.enqueue(P_HOURLY, "review", hour, now)
        if not self.done_before("deep", day):
            self.enqueue(P_DAILY, "deep", day, now)
        if not self.done_before("probes", day):
            self.enqueue(P_PROBES, "probes", day, now)

    def kpi(self, now, days=7):
        since = now - days * 86400
        tried = self.db.execute("SELECT COUNT(DISTINCT job) FROM rejections WHERE epoch > ?", (since,)).fetchone()[0]
        final = self.db.execute("SELECT COUNT(*) FROM rejections WHERE epoch > ? AND final = 1", (since,)).fetchone()[0]
        made = self.db.execute("SELECT COUNT(*) FROM jobs WHERE kind = 'triage' AND state = 'done' AND finished > ? "
                               "AND note LIKE 'suggestion %'", (since,)).fetchone()[0]
        return {"suggestions": made, "jobs_with_rejections": tried, "dropped_after_retry": final}
