# SPDX-License-Identifier: BSD-2-Clause
"""The SQLite store of vigilantesd (brief v5, 7.2 ingest): WAL mode, samples and events tagged
self | dev-activity | vm | system, the documents already ingested, the anomalies found by the rules.
Raw samples are kept for 14 days."""

import sqlite3

SCHEMA = """
CREATE TABLE IF NOT EXISTS docs (
    path TEXT PRIMARY KEY, collector TEXT NOT NULL, epoch INTEGER NOT NULL, ingested INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS samples (
    epoch INTEGER NOT NULL, metric TEXT NOT NULL, key TEXT NOT NULL, value REAL NOT NULL,
    tag TEXT NOT NULL DEFAULT 'system');
CREATE INDEX IF NOT EXISTS samples_mke ON samples (metric, key, epoch);
CREATE TABLE IF NOT EXISTS events (
    epoch INTEGER NOT NULL, kind TEXT NOT NULL, key TEXT NOT NULL, text TEXT NOT NULL,
    tag TEXT NOT NULL DEFAULT 'system');
CREATE INDEX IF NOT EXISTS events_ke ON events (kind, epoch);
CREATE TABLE IF NOT EXISTS facts (
    name TEXT PRIMARY KEY, value TEXT NOT NULL, epoch INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS anomalies (
    id INTEGER PRIMARY KEY AUTOINCREMENT, rule TEXT NOT NULL, key TEXT NOT NULL, severity TEXT NOT NULL,
    first INTEGER NOT NULL, last INTEGER NOT NULL, state TEXT NOT NULL, text TEXT NOT NULL,
    tag TEXT NOT NULL DEFAULT 'system', announced TEXT NOT NULL DEFAULT '');
CREATE INDEX IF NOT EXISTS anomalies_rk ON anomalies (rule, key, state);
"""

RAW_DAYS = 14
SEVERITIES = ("info", "advice", "warning", "critical")


def rank(sev):
    return SEVERITIES.index(sev)


class Store:
    def __init__(self, path):
        self.db = sqlite3.connect(path, timeout=60)
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=NORMAL")
        self.db.executescript(SCHEMA)
        self.db.commit()

    def close(self):
        self.db.commit()
        self.db.close()

    # ---------------------------------------------------------------- documents
    def seen(self, path):
        return self.db.execute("SELECT 1 FROM docs WHERE path = ?", (path,)).fetchone() is not None

    def mark(self, path, collector, epoch, now):
        self.db.execute("INSERT OR REPLACE INTO docs VALUES (?, ?, ?, ?)", (path, collector, epoch, now))

    # ---------------------------------------------------------------- samples and events
    def sample(self, epoch, metric, key, value, tag="system"):
        self.db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", (epoch, metric, key, float(value), tag))

    def event(self, epoch, kind, key, text, tag="system"):
        self.db.execute("INSERT INTO events VALUES (?, ?, ?, ?, ?)", (epoch, kind, key, text, tag))

    def fact(self, name, value, epoch):
        self.db.execute("INSERT OR REPLACE INTO facts VALUES (?, ?, ?)", (name, str(value), epoch))

    def get_fact(self, name, default=None):
        r = self.db.execute("SELECT value FROM facts WHERE name = ?", (name,)).fetchone()
        return r[0] if r else default

    def series(self, metric, key, since):
        return self.db.execute(
            "SELECT epoch, value FROM samples WHERE metric = ? AND key = ? AND epoch >= ? ORDER BY epoch",
            (metric, key, since)).fetchall()

    def last2(self, metric, key):
        """The last two samples of a series, newest first."""
        return self.db.execute(
            "SELECT epoch, value FROM samples WHERE metric = ? AND key = ? ORDER BY epoch DESC LIMIT 2",
            (metric, key)).fetchall()

    def keys(self, metric):
        return [r[0] for r in self.db.execute("SELECT DISTINCT key FROM samples WHERE metric = ?", (metric,))]

    def events_since(self, kind, since):
        return self.db.execute(
            "SELECT epoch, key, text, tag FROM events WHERE kind = ? AND epoch >= ? ORDER BY epoch",
            (kind, since)).fetchall()

    def events_after(self, kind, rowid):
        """The events of a kind recorded after the event rowid (ingestion order, not their epoch)."""
        return self.db.execute(
            "SELECT epoch, key, text, tag FROM events WHERE kind = ? AND rowid > ? ORDER BY rowid",
            (kind, rowid)).fetchall()

    def last_event_id(self):
        r = self.db.execute("SELECT MAX(rowid) FROM events").fetchone()
        return r[0] or 0

    def prune(self, now):
        self.db.execute("DELETE FROM samples WHERE epoch < ?", (now - RAW_DAYS * 86400,))

    # ---------------------------------------------------------------- anomalies
    def raise_anomaly(self, rule, key, severity, text, now, tag="system"):
        """Open an anomaly, or refresh the open one of the same rule and key. Returns (id, new, escalated)."""
        r = self.db.execute(
            "SELECT id, severity FROM anomalies WHERE rule = ? AND key = ? AND state = 'open'",
            (rule, key)).fetchone()
        if r:
            escalated = rank(severity) > rank(r[1])
            sev = severity if escalated else r[1]
            self.db.execute("UPDATE anomalies SET last = ?, text = ?, severity = ?, tag = ? WHERE id = ?",
                            (now, text, sev, tag, r[0]))
            return r[0], False, escalated
        cur = self.db.execute(
            "INSERT INTO anomalies (rule, key, severity, first, last, state, text, tag) "
            "VALUES (?, ?, ?, ?, ?, 'open', ?, ?)", (rule, key, severity, now, now, text, tag))
        return cur.lastrowid, True, False

    def clear_anomaly(self, rule, key, now):
        """Close the open anomaly of rule and key, if any. Returns its id or None."""
        r = self.db.execute("SELECT id FROM anomalies WHERE rule = ? AND key = ? AND state = 'open'",
                            (rule, key)).fetchone()
        if r:
            self.db.execute("UPDATE anomalies SET state = 'closed', last = ? WHERE id = ?", (now, r[0]))
            return r[0]
        return None

    def open_anomalies(self):
        return self.db.execute(
            "SELECT id, rule, key, severity, first, last, text, tag, announced FROM anomalies "
            "WHERE state = 'open' ORDER BY id").fetchall()

    def set_announced(self, aid, severity):
        self.db.execute("UPDATE anomalies SET announced = ? WHERE id = ?", (severity, aid))

    def commit(self):
        self.db.commit()
