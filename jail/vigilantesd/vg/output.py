# SPDX-License-Identifier: BSD-2-Clause
"""What vigilantesd writes in the database (docs/db-layout.md): the heartbeat, and notices for the
anomalies by mode (brief v5, 7.1): critical always; with "talk", every anomaly at advice and above, each time
it is new or more severe; with "silent", or before the owner chooses, only critical. Every document is
written to a temporary name and renamed."""

import json
import os

from .store import rank


def put(path, data):
    tmp = os.path.join(os.path.dirname(path), "." + os.path.basename(path) + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(data)
    os.replace(tmp, path)


def heartbeat(db, now):
    put(os.path.join(db, "heartbeat"), "%d\n" % now)


def mode(db):
    try:
        with open(os.path.join(db, "state", "mode"), encoding="utf-8") as f:
            m = f.read().strip()
    except OSError:
        return None
    return m if m in ("talk", "silent") else None


def notice(db, now, level, text):
    d = os.path.join(db, "notices")
    os.makedirs(d, exist_ok=True)
    n = 0
    while os.path.exists(os.path.join(d, "%d.%d.json" % (now, n))):
        n += 1
    put(os.path.join(d, "%d.%d.json" % (now, n)),
        json.dumps({"epoch": now, "level": level, "source": "vigilantesd", "text": text}) + "\n")


def announce(st, db, now):
    """Notices for the open anomalies that deserve one. Returns the number written."""
    m = mode(db)
    n = 0
    for aid, rule, key, sev, first, last, text, tag, announced in st.open_anomalies():
        done = rank(announced) if announced else -1
        if rank(sev) <= done:
            continue
        if sev == "critical" or (m == "talk" and rank(sev) >= rank("advice")):
            notice(db, now, sev, "%s (%s %s)" % (text, rule, key))
            st.set_announced(aid, sev)
            n += 1
    st.commit()
    return n
