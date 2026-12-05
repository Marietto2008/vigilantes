# SPDX-License-Identifier: BSD-2-Clause
"""Ingestion (brief v5, 7.2): the documents of host/collect.sh in the spool become samples and events.
One extractor per command; an extractor that does not understand its input records nothing (the raw
document stays in the spool). Formats checked on this host's real output (2026-12-01)."""

import json
import os
import re

TAG_SYSTEM, TAG_VM, TAG_DEV, TAG_SELF = "system", "vm", "dev-activity", "self"


def items(doc):
    for it in doc.get("items", []):
        if isinstance(it, dict) and isinstance(it.get("cmd"), str):
            yield it


def text(it):
    t = it.get("text")
    return t if isinstance(t, str) else ""


# ---------------------------------------------------------------- s15
def x_sysctl(st, e, it):
    for line in text(it).split("\n"):
        k, sep, v = line.partition(": ")
        if not sep:
            continue
        if k == "vm.loadavg":
            p = v.strip("{} ").split()
            if len(p) >= 3:
                st.sample(e, "loadavg", "1m", p[0])
                st.sample(e, "loadavg", "15m", p[2])
        elif k in ("kstat.zfs.misc.arcstats.size", "kstat.zfs.misc.arcstats.c"):
            st.sample(e, "arc", k.rsplit(".", 1)[1], v)
        elif k in ("vm.stats.vm.v_free_count", "vm.stats.vm.v_page_count", "vm.stats.vm.v_laundry_count"):
            st.sample(e, "vm", k.rsplit(".", 1)[1], v)
        elif re.match(r"dev\.cpu\.\d+\.temperature$", k):
            m = re.match(r"([0-9.]+)C", v)
            if m:
                st.sample(e, "cpu_temp", k.split(".")[2], m.group(1))


def x_temps(st, e, it):
    x_sysctl(st, e, it)


def x_swapinfo(st, e, it):
    used = total = 0
    for line in text(it).split("\n")[1:]:
        p = line.split()
        if len(p) >= 4 and p[1].isdigit() and p[2].isdigit():
            total += int(p[1])
            used += int(p[2])
    if total:
        st.sample(e, "swap", "used_kb", used)
        st.sample(e, "swap", "total_kb", total)


def x_netstat_m(st, e, it):
    m = (it.get("libxo") or {}).get("mbuf-statistics")
    if not isinstance(m, dict):
        return
    for k, v in m.items():
        if (k.endswith("-failures") or k.endswith("-denied") or k.endswith("-delayed")) and isinstance(v, int):
            st.sample(e, "mbuf", k, v)


# ---------------------------------------------------------------- s30
RE_CCB = re.compile(r"\((da\d+|ada\d+|nda\d+|cd\d+):[^)]*\): CAM status: CCB request completed with an error")
# the NVIDIA driver: "NVRM: Xid (PCI:0000:03:00): 79, pid=..., name=..., GPU has fallen off the bus."
RE_XID = re.compile(r"NVRM: Xid(?: \([^)]*\))?:? (\d+)")
RE_LOR_ADDR = re.compile(r"\s(1st|2nd) 0x[0-9a-f]+ (\S+) \(")


def x_messages(st, e, it):
    lor = None
    for line in text(it).split("\n"):
        m = RE_CCB.search(line)
        if m:
            st.event(e, "usb_ccb_error", m.group(1), line[-300:])
            continue
        m = RE_XID.search(line)
        if m:
            st.event(e, "nvrm_xid", m.group(1), line[-300:])
            continue
        if "panic:" in line and "kernel:" in line:
            st.event(e, "kernel_panic_line", "host", line[-300:])
        if "lock order reversal" in line:
            lor = []
            continue
        if lor is not None:
            m = RE_LOR_ADDR.search(line)
            if m:
                lor.append(m.group(2))
                if len(lor) == 2:
                    st.event(e, "lor", lor[0] + " -> " + lor[1], line[-300:])
                    lor = None
            elif "1st" not in line and "2nd" not in line:
                lor = None


# ---------------------------------------------------------------- s60
def x_bhyve(st, e, it, dev_vms):
    names = set()
    for line in text(it).split("\n"):
        line = line.strip()
        m = re.search(r"bhyve: (\S+)", line)
        if m:
            names.add(m.group(1))
        elif line and re.match(r"^[A-Za-z0-9_.-]+$", line):
            names.add(line)		# a name in /dev/vmm
    prev = set(filter(None, (st.get_fact("vms", "") or "").split(",")))
    for n in sorted(names - prev):
        st.event(e, "vm_start", n, "VM %s appeared" % n, TAG_DEV if n in dev_vms else TAG_VM)
    for n in sorted(prev - names):
        st.event(e, "vm_stop", n, "VM %s disappeared" % n, TAG_DEV if n in dev_vms else TAG_VM)
    st.fact("vms", ",".join(sorted(names)), e)


def x_cattura(st, e, it):
    t = text(it).lower()
    refused = "rifiut" in t or "refused" in t or "exec format error" in t
    st.fact("kmod_refused", "1" if refused else "0", e)


# ---------------------------------------------------------------- m15
def x_zpool_list(st, e, it):
    for line in text(it).split("\n"):
        p = line.split("\t")
        if len(p) < 10 or not p[1].isdigit():
            continue
        pool, size, alloc = p[0], int(p[1]), int(p[2])
        st.sample(e, "pool_alloc", pool, alloc)
        st.sample(e, "pool_size", pool, size)
        cap = p[7].rstrip("%")
        if cap.isdigit():
            st.sample(e, "pool_cap", pool, int(cap))
        st.fact("pool_health:" + pool, p[9], e)


def x_zpool_status(st, e, it):
    pool = None
    for line in text(it).split("\n"):
        m = re.match(r"\s*pool: (\S+)", line)
        if m:
            pool = m.group(1)
            st.fact("pool_errors:" + pool, "", e)
            st.fact("pool_dev_errors:" + pool, "0", e)
            continue
        if pool is None:
            continue
        m = re.match(r"\s*state: (\S+)", line)
        if m:
            st.fact("pool_state:" + pool, m.group(1), e)
            continue
        m = re.match(r"errors: (.*)", line)
        if m:
            v = m.group(1).strip()
            st.fact("pool_errors:" + pool, "" if v == "No known data errors" else v, e)
            continue
        p = line.split()
        if len(p) >= 5 and p[1] in ("ONLINE", "DEGRADED", "FAULTED", "OFFLINE", "UNAVAIL", "REMOVED") \
                and all(x.isdigit() for x in p[2:5]):
            n = sum(int(x) for x in p[2:5])
            if n:
                cur = int(st.get_fact("pool_dev_errors:" + pool, "0"))
                st.fact("pool_dev_errors:" + pool, str(cur + n), e)


NOISY_ZONES = re.compile(r"(Bucket$|^vm pgcache$|^buffer arena-)")


def x_vmstat_z(st, e, it):
    z = ((it.get("libxo") or {}).get("vmstat") or {}).get("memory-zone-statistics", {}).get("zone")
    if not isinstance(z, list):
        return
    seen = {}
    for zone in z:
        name, fail = zone.get("name"), zone.get("fail")
        if not isinstance(name, str) or not isinstance(fail, int):
            continue
        seen[name] = seen.get(name, 0) + fail	# zones may repeat (per domain): summed
    for name, fail in seen.items():
        st.sample(e, "uma_fail", name, fail, "self" if NOISY_ZONES.search(name) else "system")


def x_kldstat(st, e, it):
    mods = [l.split()[-1] for l in text(it).split("\n")[1:] if l.strip()]
    st.fact("kld_nvidia", "1" if "nvidia.ko" in mods else "0", e)


# ---------------------------------------------------------------- h6
def x_nvme(st, e, it, dev):
    t = text(it)
    for label, metric in (("Critical Warning State", "nvme_crit"), ("Percentage used", "nvme_used"),
                          ("Media errors", "nvme_media_err")):
        m = re.search(r"^\s*" + label + r":\s+(0x[0-9a-f]+|\d+)", t, re.M)
        if m:
            st.sample(e, metric, dev, int(m.group(1), 0))


RE_LINK = re.compile(r"link x(\d+)\(x(\d+)\) speed ([0-9.]+)\(([0-9.]+)\)")


def x_pciconf(st, e, it):
    dev = None
    for line in text(it).split("\n"):
        m = re.match(r"^(\S+@pci\S+):", line)
        if m:
            dev = m.group(1)
            continue
        m = RE_LINK.search(line)
        if m and dev:
            w, wmax, sp, spmax = int(m.group(1)), int(m.group(2)), float(m.group(3)), float(m.group(4))
            st.sample(e, "pcie_degraded", dev, 1 if (w < wmax or sp < spmax) else 0)


def x_smartctl(st, e, it, dev):
    try:
        j = json.loads(text(it))
    except ValueError:
        return
    passed = (j.get("smart_status") or {}).get("passed")
    if isinstance(passed, bool):
        st.sample(e, "smart_passed", dev, 1 if passed else 0)
    for a in (j.get("ata_smart_attributes") or {}).get("table", []):
        if a.get("id") in (5, 197, 198):
            st.sample(e, "smart_attr%d" % a["id"], dev, (a.get("raw") or {}).get("value", 0))
    n = j.get("nvme_smart_health_information_log") or {}
    if "media_errors" in n:
        st.sample(e, "nvme_media_err", dev, n["media_errors"])


# ---------------------------------------------------------------- boot and daily
def x_crash(st, e, it):
    cores = sorted(set(re.findall(r"(/var/crash/core\.txt\.\d+)", text(it))))
    st.fact("crash_cores", ",".join(cores), e)


def x_boot_line(st, e, it, name):
    st.fact(name, text(it).strip(), e)


def ingest_doc(st, doc, path, dev_vms):
    e = doc.get("epoch")
    if not isinstance(e, int):
        return False
    for it in items(doc):
        c = it["cmd"]
        try:
            if c.startswith("sysctl vm.stats"):
                x_sysctl(st, e, it)
            elif "temperature" in c:
                x_temps(st, e, it)
            elif c.startswith("swapinfo"):
                x_swapinfo(st, e, it)
            elif c.startswith("netstat -m"):
                x_netstat_m(st, e, it)
            elif c.startswith("new lines of /var/log/messages"):
                x_messages(st, e, it)
            elif "/dev/vmm" in c:		# its grep is "[b]hyve": "bhyve" is not in the command
                x_bhyve(st, e, it, dev_vms)
            elif "cattura" in c and c.endswith("stato"):
                x_cattura(st, e, it)
            elif c.startswith("zpool list -Hp"):
                x_zpool_list(st, e, it)
            elif c.startswith("zpool status"):
                x_zpool_status(st, e, it)
            elif c.startswith("vmstat -z"):
                x_vmstat_z(st, e, it)
            elif c == "kldstat":
                x_kldstat(st, e, it)
            elif c.startswith("nvmecontrol logpage -p 2 "):
                x_nvme(st, e, it, c.split()[-1])
            elif c.startswith("pciconf -lvc"):
                x_pciconf(st, e, it)
            elif c.startswith("smartctl -a -j "):
                x_smartctl(st, e, it, c.split()[-1].rsplit("/", 1)[-1])
            elif "/var/crash/core.txt" in c:
                x_crash(st, e, it)
            elif c.startswith("uname -v -K"):
                x_boot_line(st, e, it, "uname")
            elif "WITNESS" in c:
                x_boot_line(st, e, it, "witness")
            elif c.startswith("sysctl -aN") and c == "sysctl -aN":
                st.fact("daily_doc", path, e)
        except (ValueError, KeyError, TypeError, AttributeError) as x:
            st.event(e, "ingest_error", c[:60], "%s: %s" % (type(x).__name__, x), TAG_SELF)
    return True


def ingest_spool(st, spool, now, dev_vms):
    """Every new document of the spool, oldest first. Returns the number ingested."""
    found = []
    for coll in sorted(os.listdir(spool)) if os.path.isdir(spool) else []:
        d = os.path.join(spool, coll)
        if coll == "probes" or not os.path.isdir(d):
            continue
        for f in os.listdir(d):
            if f.startswith(".") or not f.endswith(".json"):
                continue
            p = os.path.join(d, f)
            if not st.seen(p):
                try:
                    ep = int(f.split(".")[0])
                except ValueError:
                    continue
                found.append((ep, coll, p))
    n = 0
    for ep, coll, p in sorted(found):
        try:
            with open(p, encoding="utf-8", errors="replace") as fh:
                doc = json.load(fh)
        except (OSError, ValueError) as x:
            st.event(now, "ingest_error", os.path.basename(p), str(x)[:200], TAG_SELF)
            st.mark(p, coll, ep, now)
            continue
        ingest_doc(st, doc, p, dev_vms)
        st.mark(p, coll, ep, now)
        n += 1
    st.commit()
    return n
