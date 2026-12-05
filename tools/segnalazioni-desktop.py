#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause
"""segnalazioni-desktop.py -- what Vigilantes reports, as a text file for the owner (2026-12-05).

Two parts, both read-only on the database:
  1. PROBLEMI APERTI: the anomalies still open in vigilantesd.sqlite (the state: what is not solved yet), one per
     line for the levels of --livelli (default critical and warning), the others summed up by rule;
  2. the critical notices (<db>/notices/*.json, the history: a notice is announced once).
A notice alone was not enough (2026-12-05): the problems they cared about were warnings, announced once
and still open. The file is rewritten (atomically) only when its content changes. Runs as the owner, not as a part
of the service: the supervisor never writes outside its footprint.

Usage:
  segnalazioni-desktop.py [--db DIR] [--out FILE] [--livelli L]          once
  segnalazioni-desktop.py [--db DIR] [--out FILE] [--livelli L] --loop   every --every seconds (default 60)

--livelli: comma-separated levels listed one per line (critical, warning, advice, info), or "all".
"""

import argparse
import glob
import json
import os
import sqlite3
import time

LEVELS = {"critical": "CRITICO", "warning": "ATTENZIONE", "advice": "CONSIGLIO", "info": "INFO"}
ORDER = {"critical": 0, "warning": 1, "advice": 2, "info": 3}


def when(epoch, fmt="%d/%m/%Y %H:%M"):
    return time.strftime(fmt, time.localtime(epoch))


def open_anomalies(db):
    """[(id, rule, key, severity, first, last, text)], or None if the database cannot be read now."""
    try:
        c = sqlite3.connect("file:%s?mode=ro" % os.path.join(db, "vigilantesd.sqlite"), uri=True, timeout=10)
        try:
            return c.execute("SELECT id, rule, key, severity, first, last, text FROM anomalies "
                             "WHERE state = 'open'").fetchall()
        finally:
            c.close()
    except sqlite3.Error:
        return None


def critical_notices(db):
    out = []
    for p in glob.glob(os.path.join(db, "notices", "*.json")):
        try:
            with open(p, encoding="utf-8") as f:
                n = json.load(f)
        except (OSError, ValueError):
            continue
        if n.get("level") == "critical":
            out.append((int(n.get("epoch", 0)), os.path.basename(p), n))
    out.sort(key=lambda t: (t[0], t[1]), reverse=True)
    return out


def body(anomalies, notices, levels):
    """Everything but the line with the time of the update, so that an unchanged state gives the same text."""
    lines = []
    if anomalies is None:
        lines += ["PROBLEMI APERTI: il database di vigilantesd non si legge in questo momento (riprovo tra poco).", ""]
    else:
        listed = [a for a in anomalies if levels is None or a[3] in levels]
        rest = [a for a in anomalies if not (levels is None or a[3] in levels)]
        listed.sort(key=lambda a: (ORDER.get(a[3], 9), a[4]))
        lines.append("PROBLEMI APERTI (non ancora risolti): %d" % len(anomalies))
        lines.append("")
        for _, rule, key, sev, first, last, text in listed:
            # not "last": vigilantesd moves it at every pass, and the file would be rewritten every minute
            lines.append("%-10s  dal %s" % (LEVELS.get(sev, sev.upper()), when(first)))
            lines.append("            %s  [%s %s]" % (text.strip(), rule, key))
        if rest:
            byrule = {}
            for _, rule, key, sev, first, last, text in rest:
                byrule.setdefault((ORDER.get(sev, 9), sev, rule), []).append(key)
            lines.append("")
            lines.append("Altri problemi aperti, di livello piu' basso:")
            for (_, sev, rule), keys in sorted(byrule.items()):
                shown = ", ".join(sorted(keys)[:4]) + (", ..." if len(keys) > 4 else "")
                lines.append("  %-10s  %-16s x%d  (%s)" % (LEVELS.get(sev, sev.upper()), rule, len(keys), shown))
        if not anomalies:
            lines.append("Nessuno.")
        lines.append("")
    lines.append("STORICO DEGLI AVVISI CRITICI (dal piu' recente; ogni avviso viene dato una volta sola): %d"
                 % len(notices))
    lines.append("")
    for epoch, _, n in notices:
        lines.append("%s  %-12s  %s" % (when(epoch, "%d/%m/%Y %H:%M:%S"), n.get("source", "?"),
                                        n.get("text", "").strip()))
    if not notices:
        lines.append("Nessuno.")
    lines.append("")
    lines.append("Per chiedere spiegazioni: sudo sh /usr/local/vigilantes/host/vigilantes ask \"...\"")
    return "\n".join(lines) + "\n"


def write_if_changed(path, text, last):
    if text == last and os.path.exists(path):
        return last
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("Segnalazioni di Vigilantes, aggiornato il %s\n\n" % time.strftime("%d/%m/%Y %H:%M"))
        f.write(text)
    os.replace(tmp, path)
    return text


def main():
    ap = argparse.ArgumentParser(prog="segnalazioni-desktop")
    ap.add_argument("--db", default="/mnt/zroot2/vigilantes/db")
    ap.add_argument("--out", default=os.path.expanduser("~/Desktop/Vigilantes-segnalazioni.txt"))
    ap.add_argument("--loop", action="store_true")
    ap.add_argument("--every", type=int, default=60)
    ap.add_argument("--livelli", default="critical,warning")
    a = ap.parse_args()
    levels = None if a.livelli == "all" else set(filter(None, a.livelli.split(",")))
    last = None
    while True:
        if os.path.isdir(os.path.join(a.db, "notices")):     # the pool may not be imported yet
            last = write_if_changed(a.out, body(open_anomalies(a.db), critical_notices(a.db), levels), last)
        if not a.loop:
            return 0
        time.sleep(a.every)


if __name__ == "__main__":
    raise SystemExit(main())
