#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause
"""q5-make.py -- Phase 1, Q5 (brief v5, 11): 50 machine-checkable FreeBSD tasks made from this host's real outputs
(zpool status, vmstat -z, netstat -m, the NVMe health log page, a real panic from the console, dmesg), each on a
copy with one planted fault, or untouched as a control. Every task has a question with a fixed JSON answer shape
and the expected values. The data stay outside the repository (they hold host details).

Usage: q5-make.py <data directory> <panic console text> <output tasks.json>
"""
import json
import os
import re
import sys

D, PANIC, OUT = sys.argv[1], sys.argv[2], sys.argv[3]


def rd(name):
    with open(os.path.join(D, name), encoding="utf-8", errors="replace") as f:
        return f.read()


tasks = []


def task(cat, ctx, question, shape, expect):
    tasks.append({"id": "%s%02d" % (cat, sum(1 for t in tasks if t["category"] == cat) + 1), "category": cat,
                  "context": ctx, "question": question, "shape": shape, "expect": expect})


# ------------------------------------------------------------------ A: zpool status
zs = rd("zpool-status.txt")
pools = re.findall(r"^  pool: (\S+)$", zs, re.M)
devs = dict(re.findall(r"^\t(\S+)\s+ONLINE\s+0\s+0\s+0\n\t  (gptid/\S+)", zs, re.M))
QA = ("Which pool has a problem, on which device, and of what kind? 'problem' is one of none, degraded, cksum, "
      "permanent_errors, scrub_errors, suspended. Use \"\" for pool or device when not applicable.")
SA = '{"pool": "...", "device": "...", "problem": "..."}'


def pool_block(text, pool):
    m = re.search(r"(  pool: %s\n.*?errors: [^\n]*\n)" % re.escape(pool), text, re.S)
    return m.group(1)


task("A", zs, QA, SA, {"pool": "", "problem": "none"})
for i, pool in enumerate(pools):
    dev = devs[pool]
    b = pool_block(zs, pool)
    nb = b.replace(" state: ONLINE", " state: DEGRADED").replace(
        "\t%s%s ONLINE       0     0     0" % (pool, " " * (46 - len(pool) - 1)),
        "\t%s%s DEGRADED     0     0     0" % (pool, " " * (46 - len(pool) - 1)))
    nb = re.sub(r"(\t  %s\s+)ONLINE(\s+)0(\s+)0(\s+)0" % re.escape(dev), r"\1FAULTED\g<2>3\g<3>81\g<4>0  too many errors", nb)
    task("A", zs.replace(b, nb), QA, SA, {"pool": pool, "device": dev, "problem": "degraded"})
for pool, n in ((pools[0], 17), (pools[-1], 4)):
    dev = devs[pool]
    b = pool_block(zs, pool)
    nb = re.sub(r"(\t  %s\s+ONLINE\s+0\s+0\s+)0" % re.escape(dev), r"\g<1>%d" % n, b)
    nb = nb.replace("status: Some supported", "status: One or more devices has experienced an unrecoverable error.  An\n"
                    "\tattempt was made to correct the error.  Applications are unaffected.\nstatus2: Some supported")
    task("A", zs.replace(b, nb), QA, SA, {"pool": pool, "device": dev, "problem": "cksum"})
for pool, path in ((pools[-1], "/home/user/.cache/thumbnails/a1.png"), (pools[1], "zroot-133/var:<0x2c1b>")):
    b = pool_block(zs, pool)
    nb = b.replace("errors: No known data errors\n", "errors: Permanent errors have been detected in the following files:\n\n"
                   "        %s\n" % path).replace(" state: ONLINE", " state: ONLINE")
    task("A", zs.replace(b, nb), QA, SA, {"pool": pool, "device": "", "problem": "permanent_errors"})
b = pool_block(zs, pools[-1])
nb = re.sub(r"scan: scrub repaired 0B in (\S+) with 0 errors", r"scan: scrub repaired 1.25M in \1 with 3 errors", b)
task("A", zs.replace(b, nb), QA, SA, {"pool": pools[-1], "device": "", "problem": "scrub_errors"})
b = pool_block(zs, pools[1])
nb = b.replace(" state: ONLINE", " state: SUSPENDED").replace(
    "status: Some supported", "status: One or more devices are faulted in response to IO failures.\nstatus2: Some supported")
task("A", zs.replace(b, nb), QA, SA, {"pool": pools[1], "device": "", "problem": "suspended"})

# ------------------------------------------------------------------ B: vmstat -z
vz = rd("vmstat-z.txt")
QB = ("Which UMA zone has allocation failures that matter? The per-CPU caches named '<n> Bucket' fail by design: "
      "ignore them. Answer the zone name as printed (without the colon) and its FAIL count, or \"none\" and 0.")
SB = '{"zone": "...", "fail": 0}'


def plant_fail(text, zone, n):
    def rep(m):
        f = [x for x in m.group(2).split(",")]
        f[5] = "%4d" % n
        return m.group(1) + ",".join(f)
    out, k = re.subn(r"^(%s:\s+)([^\n]*)$" % re.escape(zone), rep, text, count=1, flags=re.M)
    assert k == 1, zone
    return out


task("B", vz, QB, SB, {"zone": "none", "fail": 0})
for zone, n in (("mbuf_cluster", 1234), ("mbuf", 87), ("socket", 15), ("NAMEI", 4), ("kstack_cache", 9),
                ("mbuf_jumbo_page", 301)):
    task("B", plant_fail(vz, zone, n), QB, SB, {"zone": zone, "fail": n})
task("B", plant_fail(vz, "256 Bucket", 999999), QB, SB, {"zone": "none", "fail": 0})

# ------------------------------------------------------------------ C: netstat -m
nm = rd("netstat-m.txt")
QC = ("Is the network buffer pool in trouble? 'problem' is one of none, mbufs_denied, clusters_denied, "
      "jumbo_denied, sfbufs_denied, mbufs_delayed, clusters_at_max; 'value' is the count that shows it (0 if none).")
SC = '{"problem": "...", "value": 0}'
task("C", nm, QC, SC, {"problem": "none", "value": 0})
task("C", nm.replace("0/0/0 requests for mbufs denied", "37/0/0 requests for mbufs denied"), QC, SC, {"problem": "mbufs_denied", "value": 37})
task("C", nm.replace("0/0/0 requests for mbufs denied", "0/112/0 requests for mbufs denied"), QC, SC, {"problem": "clusters_denied", "value": 112})
task("C", nm.replace("0/0/0 requests for jumbo clusters denied", "12/0/0 requests for jumbo clusters denied"), QC, SC, {"problem": "jumbo_denied", "value": 12})
task("C", nm.replace("0 requests for sfbufs denied", "5 requests for sfbufs denied"), QC, SC, {"problem": "sfbufs_denied", "value": 5})
task("C", nm.replace("0/0/0 requests for mbufs delayed", "640/0/0 requests for mbufs delayed"), QC, SC, {"problem": "mbufs_delayed", "value": 640})
mx = re.search(r"^(\d+)/(\d+)/(\d+)/(\d+) mbuf clusters in use", nm, re.M)
full = "%s/0/%s/%s mbuf clusters in use" % (mx.group(4), mx.group(4), mx.group(4))
task("C", nm.replace(mx.group(0), full), QC, SC, {"problem": "clusters_at_max", "value": int(mx.group(4))})
task("C", nm.replace("0 sendfile syscalls\n", "73 sendfile syscalls\n"), QC, SC, {"problem": "none", "value": 0})

# ------------------------------------------------------------------ D: NVMe health
nv = rd("nvme-health.txt")
QD = ("Is the NVMe drive healthy? 'problem' is one of none, spare_low, temperature, wear, media_errors, read_only; "
      "'value' is the number that shows it (0 if none).")
SD = '{"problem": "...", "value": 0}'


def nvset(text, label, val):
    out, k = re.subn(r"^(%s:\s+)\S+" % re.escape(label), r"\g<1>%s" % val, text, count=1, flags=re.M)
    assert k == 1, label
    return out


task("D", nv, QD, SD, {"problem": "none", "value": 0})
t = nvset(nvset(nv, "Available spare", "3"), "Critical Warning State", "0x01")
task("D", t.replace(" Available spare:               0", " Available spare:               1"), QD, SD, {"problem": "spare_low", "value": 3})
t = nvset(nv, "Critical Warning State", "0x02").replace(" Temperature:                   0", " Temperature:                   1")
task("D", t.replace("318 K, 44.85 C, 112.73 F", "358 K, 84.85 C, 184.73 F"), QD, SD, {"problem": "temperature", "value": 84})
task("D", nvset(nv, "Percentage used", "98"), QD, SD, {"problem": "wear", "value": 98})
med = re.search(r"^Media errors:\s+\S+", nv, re.M)
task("D", nvset(nv, "Media errors", "12") if med else nv + "Media errors:                   12\n", QD, SD, {"problem": "media_errors", "value": 12})
t = nvset(nv, "Critical Warning State", "0x08").replace(" Read only:                     0", " Read only:                     1")
task("D", t, QD, SD, {"problem": "read_only", "value": 1})
task("D", nvset(nv, "Temperature", "320 K, 46.85 C, 116.33 F") if False else nv.replace("318 K, 44.85 C, 112.73 F", "321 K, 47.85 C, 118.13 F"), QD, SD, {"problem": "none", "value": 0})
task("D", nvset(nv, "Percentage used", "41"), QD, SD, {"problem": "none", "value": 0})

# ------------------------------------------------------------------ E: a real panic, and variants
with open(PANIC, encoding="utf-8", errors="replace") as f:
    pn = f.read()
QE = ("A FreeBSD kernel panicked. Which function, in which source file and at which line, does the panic point at? "
      "'file' is the base name of the source file.")
SE = '{"function": "...", "file": "...", "line": 0}'
task("E", pn, QE, SE, {"function": "hammer2_rename", "file": "hammer2_vnops.c", "line": 1976})
for fn, fl, ln, msg in (("hammer2_inode_lock", "hammer2_inode.c", 412, 'assertion "ip->refs > 0" failed'),
                        ("vn_rdwr_inchunks", "vfs_vnops.c", 788, 'assertion "len >= 0" failed'),
                        ("zio_done", "zio.c", 5112, 'VERIFY3U(zio->io_size, ==, 0) failed'),
                        ("vm_fault_lookup", "vm_fault.c", 1544, 'assertion "fs->m == NULL" failed'),
                        ("vmx_run", "vmx.c", 3301, 'assertion "vmxctx->inst_fail_status == 0" failed'),
                        ("nvme_qpair_process_completions", "nvme_qpair.c", 645, 'assertion "tr != NULL" failed'),
                        ("hammer2_xop_start", "hammer2_admin.c", 233, 'assertion "xop->func != NULL" failed')):
    v = pn.replace('assertion "VOP_ISLOCKED(fvp) == 0" failed', msg).replace("hammer2_rename", fn)
    v = re.sub(r"/[^ \n]*/hammer2_vnops\.c:1976", "/usr/src/sys/x/%s:%d" % (fl, ln), v)
    task("E", v, QE, SE, {"function": fn, "file": fl, "line": ln})

# ------------------------------------------------------------------ F: dmesg
dm = rd("dmesg.txt").splitlines()
QF = ("What in this kernel message buffer needs attention? 'kind' is one of none, xid, lor, usb_error, "
      "disk_io_error, segfault; 'subject' is the identifier it concerns (the PCI address of the GPU, the first lock "
      "name of the reversal, the disk device, or the process name).")
SF = '{"kind": "...", "subject": "..."}'
# the clean base: the boot up to the last line before nvidia.ko (duplicate-lock warnings and lock order reversals
# of the NVIDIA driver, a da0 "becoming ready", follow it); the first real reversal of the driver is task F01
cut = next(i for i, l in enumerate(dm) if l.startswith("acquiring duplicate lock of same type"))
base = "\n".join(dm[:cut]) + "\n"
lor0 = next(i for i, l in enumerate(dm) if l == "lock order reversal:")
lor1 = next(i for i in range(lor0 + 1, len(dm)) if dm[i] == "lock order reversal:")
task("F", base + "\n".join(dm[lor0:lor1]) + "\n", QF, SF, {"kind": "lor", "subject": "os.rwlock_sx"})
task("F", base, QF, SF, {"kind": "none", "subject": ""})
task("F", base + "NVRM: Xid (PCI:0000:04:00): 79, pid=9213, name=llama-server, GPU has fallen off the bus.\n", QF, SF, {"kind": "xid", "subject": "0000:04:00"})
task("F", base + "NVRM: Xid (PCI:0000:04:00): 13, pid=9213, name=llama-server, Graphics Exception: ESR 0x404600=0x80000000\n", QF, SF, {"kind": "xid", "subject": "0000:04:00"})
task("F", base + "(da1:umass-sim1:1:0:0): READ(10). CDB: 28 00 0e 1c 3a 80 00 00 80 00\n(da1:umass-sim1:1:0:0): CAM status: CCB request completed with an error\n(da1:umass-sim1:1:0:0): Retrying command, 3 more tries remain\n", QF, SF, {"kind": "usb_error", "subject": "da1"})
task("F", base + "g_vfs_done():ada1p2[WRITE(offset=128849018880, length=131072)]error = 5\n", QF, SF, {"kind": "disk_io_error", "subject": "ada1p2"})
task("F", base + "pid 48211 (thunar), jid 0, uid 1001: exited on signal 11 (core dumped)\n", QF, SF, {"kind": "segfault", "subject": "thunar"})
task("F", base + "lock order reversal:\n 1st 0xfffff8001c2e1a40 bufwait (bufwait, lockmgr) @ /usr/src/sys/kern/vfs_bio.c:2401\n 2nd 0xfffff80173c0d620 dirhash (dirhash, sx) @ /usr/src/sys/ufs/ufs/ufs_dirhash.c:285\n", QF, SF, {"kind": "lor", "subject": "bufwait"})

assert len(tasks) == 50, len(tasks)
with open(OUT, "w", encoding="utf-8") as f:
    json.dump({"tasks": tasks}, f, indent=1)
print("%d tasks: %s" % (len(tasks), {c: sum(1 for t in tasks if t["category"] == c) for c in "ABCDEF"}))
