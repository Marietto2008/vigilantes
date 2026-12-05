# SPDX-License-Identifier: BSD-2-Clause
"""Deterministic analysis (brief v5, 7.2 analyze): no LLM. Each rule opens, refreshes or closes an anomaly
keyed by (rule, key). Thresholds:
  pool capacity    80% advice, 90% warning, 95% critical (ZFS slows down past ~80-90%)
  pool fill ETA    under 7 days, from the allocation of the last 7 days: warning
  swap             80% used warning, 95% critical; +10% of the total in 6 h: advice
  UMA zones        any new allocation failure, except the per-CPU caches that fail by design (Bucket
                   zones, vm pgcache, buffer arena): warning
  mbufs            any new failure or denial: warning
  CPU temperature  90 C warning, 100 C critical (no data on this host until coretemp is loaded)
  NVRM Xid, a new crash dump, a pool not ONLINE, permanent pool errors, NVMe critical warning,
  SMART failed: critical
  USB CCB errors   a device seen for the first time: advice; more in 24 h than on any of the 7 days
                   before: warning (da0's errors are a known fact: only a change is news)
  WITNESS          with WITNESS, LORs are baseline: only a lock pair never seen before, info, for a day
  VMs              restarts of the development VMs (dev_vms, h2prova) are dev-activity, never an anomaly;
                   another VM starting 6 times in an hour: advice
"""

DAY = 86400


def slope(points):
    """Least-squares slope (per second) of [(epoch, value)], or None."""
    n = len(points)
    if n < 2:
        return None
    mx = sum(p[0] for p in points) / n
    my = sum(p[1] for p in points) / n
    den = sum((p[0] - mx) ** 2 for p in points)
    if den == 0:
        return None
    return sum((p[0] - mx) * (p[1] - my) for p in points) / den


class Analyzer:
    def __init__(self, st, now, dev_vms):
        self.st, self.now, self.dev_vms = st, now, dev_vms
        self.since = int(st.get_fact("last_analyze", "0"))
        self.since_id = int(st.get_fact("last_event_id", "0"))

    def up(self, rule, key, sev, text, tag="system"):
        self.st.raise_anomaly(rule, key, sev, text, self.now, tag)

    def down(self, rule, key):
        self.st.clear_anomaly(rule, key, self.now)

    def level(self, rule, key, value, steps, fmt):
        """steps: [(threshold, severity)] from high to low."""
        for thr, sev in steps:
            if value >= thr:
                self.up(rule, key, sev, fmt % value)
                return
        self.down(rule, key)

    # ---------------------------------------------------------------- pools
    def pools(self):
        st = self.st
        for pool in st.keys("pool_cap"):
            last = st.last2("pool_cap", pool)
            if last:
                self.level("pool_capacity", pool, last[0][1], [(95, "critical"), (90, "warning"), (80, "advice")],
                           "pool " + pool + " is %d%% full")
            h = st.get_fact("pool_health:" + pool)
            if h is not None:
                if h != "ONLINE":
                    self.up("pool_health", pool, "critical", "pool %s is %s" % (pool, h))
                else:
                    self.down("pool_health", pool)
            pts = st.series("pool_alloc", pool, self.now - 7 * DAY)
            size = st.last2("pool_size", pool)
            s = slope(pts)
            if s and s > 0 and size and pts[-1][0] - pts[0][0] >= 6 * 3600:
                eta = (size[0][1] - pts[-1][1]) / s
                if eta < 7 * DAY:
                    self.up("pool_fill_eta", pool, "warning", "pool %s fills up in %.1f days at the rate of the "
                            "last %d hours" % (pool, eta / DAY, (pts[-1][0] - pts[0][0]) // 3600))
                else:
                    self.down("pool_fill_eta", pool)
            else:
                self.down("pool_fill_eta", pool)
        for row in st.db.execute("SELECT name, value FROM facts WHERE name LIKE 'pool_errors:%'"):
            pool = row[0].split(":", 1)[1]
            if row[1]:
                self.up("pool_errors", pool, "critical", "pool %s: %s" % (pool, row[1]))
            else:
                self.down("pool_errors", pool)
        for row in st.db.execute("SELECT name, value FROM facts WHERE name LIKE 'pool_dev_errors:%'"):
            pool = row[0].split(":", 1)[1]
            if int(row[1] or 0) > 0:
                self.up("pool_dev_errors", pool, "warning", "pool %s: %s read/write/checksum errors on its "
                        "devices" % (pool, row[1]))
            else:
                self.down("pool_dev_errors", pool)

    # ---------------------------------------------------------------- memory
    def memory(self):
        st = self.st
        u, t = st.last2("swap", "used_kb"), st.last2("swap", "total_kb")
        if u and t and t[0][1] > 0:
            frac = u[0][1] / t[0][1]
            self.level("swap_used", "swap", frac * 100, [(95, "critical"), (80, "warning")],
                       "swap %d%% used")
            pts = st.series("swap", "used_kb", self.now - 6 * 3600)
            if len(pts) >= 2 and pts[-1][1] - pts[0][1] >= 0.10 * t[0][1]:
                self.up("swap_growth", "swap", "advice", "swap grew by %d MB in %d minutes" % (
                    (pts[-1][1] - pts[0][1]) / 1024, (pts[-1][0] - pts[0][0]) / 60))
            else:
                self.down("swap_growth", "swap")
        for zone in st.keys("uma_fail"):
            tag = st.db.execute("SELECT tag FROM samples WHERE metric = 'uma_fail' AND key = ? LIMIT 1",
                                (zone,)).fetchone()[0]
            if tag == "self":
                continue
            l2 = st.last2("uma_fail", zone)
            if len(l2) == 2 and l2[0][1] > l2[1][1]:
                self.up("uma_fail", zone, "warning", "UMA zone %s: %d new allocation failures" % (
                    zone, l2[0][1] - l2[1][1]))
            elif len(l2) == 2:
                self.down("uma_fail", zone)
        for k in st.keys("mbuf"):
            l2 = st.last2("mbuf", k)
            if len(l2) == 2 and l2[0][1] > l2[1][1]:
                self.up("mbuf", k, "warning", "mbufs: %s grew by %d" % (k, l2[0][1] - l2[1][1]))
            elif len(l2) == 2:
                self.down("mbuf", k)
        for cpu in st.keys("cpu_temp"):
            l2 = st.last2("cpu_temp", cpu)
            self.level("cpu_temp", cpu, l2[0][1], [(100, "critical"), (90, "warning")],
                       "CPU " + cpu + " at %.0f C")

    # ---------------------------------------------------------------- devices
    def devices(self):
        st = self.st
        for dev in st.keys("nvme_crit"):
            v = st.last2("nvme_crit", dev)[0][1]
            if v:
                self.up("nvme_critical", dev, "critical", "%s reports critical warning 0x%02x" % (dev, int(v)))
            else:
                self.down("nvme_critical", dev)
        for dev in st.keys("nvme_used"):
            self.level("nvme_wear", dev, st.last2("nvme_used", dev)[0][1], [(90, "warning")],
                       dev + " has used %d%% of its rated endurance")
        for metric, rule in (("nvme_media_err", "media_errors"), ("smart_attr5", "smart_reallocated"),
                             ("smart_attr197", "smart_pending"), ("smart_attr198", "smart_uncorrectable")):
            for dev in st.keys(metric):
                l2 = st.last2(metric, dev)
                if len(l2) == 2 and l2[0][1] > l2[1][1]:
                    self.up(rule, dev, "warning", "%s: %s grew from %d to %d" % (dev, metric, l2[1][1], l2[0][1]))
        for dev in st.keys("smart_passed"):
            if st.last2("smart_passed", dev)[0][1] == 0:
                self.up("smart_failed", dev, "critical", "%s: SMART overall health test FAILED" % dev)
            else:
                self.down("smart_failed", dev)
        for dev in st.keys("pcie_degraded"):
            if st.last2("pcie_degraded", dev)[0][1]:
                self.up("pcie_degraded", dev, "advice", "%s runs on a degraded PCIe link (width or speed)" % dev)
            else:
                self.down("pcie_degraded", dev)

    # ---------------------------------------------------------------- events
    def events(self):
        st = self.st
        for e, key, text, tag in st.events_after("nvrm_xid", self.since_id):
            self.up("nvrm_xid", key, "critical", "NVIDIA Xid %s: %s" % (key, text[-160:]))
        cores = set(filter(None, (st.get_fact("crash_cores", "") or "").split(",")))
        known = st.get_fact("crash_cores_known")
        if known is None:
            if cores:
                self.up("crash_dumps_existing", "host", "info", "%d crash dumps already in /var/crash" % len(cores))
            st.fact("crash_cores_known", ",".join(sorted(cores)), self.now)
        else:
            new = cores - set(filter(None, known.split(",")))
            if new:
                self.up("crash_dump", ",".join(sorted(new)), "critical", "new crash dump: " + ", ".join(sorted(new)))
                st.fact("crash_cores_known", ",".join(sorted(cores)), self.now)
        for e, key, text, tag in st.events_after("kernel_panic_line", self.since_id):
            self.up("kernel_panic_line", key, "critical", text[-200:])
        # USB transport errors, per device
        for (dev,) in st.db.execute("SELECT DISTINCT key FROM events WHERE kind = 'usb_ccb_error' AND rowid > ?",
                                    (self.since_id,)).fetchall():
            day = st.db.execute("SELECT COUNT(*) FROM events WHERE kind = 'usb_ccb_error' AND key = ? AND "
                                "epoch > ?", (dev, self.now - DAY)).fetchone()[0]
            before = [st.db.execute("SELECT COUNT(*) FROM events WHERE kind = 'usb_ccb_error' AND key = ? AND "
                                    "epoch > ? AND epoch <= ?", (dev, self.now - (d + 1) * DAY,
                                                                 self.now - d * DAY)).fetchone()[0]
                      for d in range(1, 8)]
            if st.get_fact("ccb_seen:" + dev) is None:
                self.up("usb_ccb", dev, "advice", "%s: %d USB transport errors (CCB request completed with an "
                        "error) in 24 h, first seen now" % (dev, day))
                st.fact("ccb_seen:" + dev, "1", self.now)
            elif day > max(before):
                self.up("usb_ccb_rising", dev, "warning", "%s: %d USB transport errors in 24 h, more than on any "
                        "of the 7 days before (max %d)" % (dev, day, max(before)))
        known_lor = set(filter(None, (st.get_fact("lor_known", "") or "").split("|")))
        for e, key, text, tag in st.events_after("lor", self.since_id):
            if key not in known_lor:
                self.up("lor_new", key, "info", "WITNESS: a lock order reversal never seen before: " + key)
                known_lor.add(key)
        st.fact("lor_known", "|".join(sorted(known_lor)), self.now)
        # the news of a new pair lasts a day; the pair stays known, so it does not come back
        for (key,) in st.db.execute("SELECT key FROM anomalies WHERE rule = 'lor_new' AND state = 'open' AND "
                                    "last < ?", (self.now - DAY,)).fetchall():
            self.down("lor_new", key)
        # VMs: dev VMs are dev-activity; another VM restarting often is worth a look
        starts = {}
        for e, key, text, tag in st.events_since("vm_start", self.now - 3600):
            if key not in self.dev_vms:
                starts[key] = starts.get(key, 0) + 1
        for vm, n in starts.items():
            if n >= 6:
                self.up("vm_flapping", vm, "advice", "VM %s started %d times in the last hour" % (vm, n), "vm")
        if st.get_fact("kmod_refused") == "1":
            self.up("kmod_refused", "nvidia", "info", "the kernel refuses the installed nvidia-kmod (known: the "
                    "kmod is for a newer kernel; Vigilantes stays blind until it is rebuilt, Phase 0)")
        elif st.get_fact("kmod_refused") == "0":
            self.down("kmod_refused", "nvidia")

    def run(self):
        self.pools()
        self.memory()
        self.devices()
        self.events()
        self.st.fact("last_analyze", str(self.now), self.now)
        self.st.fact("last_event_id", str(self.st.last_event_id()), self.now)
        self.st.commit()
