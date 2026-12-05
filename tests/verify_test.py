# SPDX-License-Identifier: BSD-2-Clause
"""Tests of jail/vigilantesd/vg/verify.py (brief v5, 9): a fake base tree, a synthetic daily document and,
when VIGILANTES_FIXTURES points at this host's real documents, its real sysctl dumps. Good suggestions must
pass; every kind of hallucination of the list in 9 must be rejected for its own reason.

Usage: python3 tests/verify_test.py -v       (as the collaudo user)
"""

import copy
import json
import os
import sys
import tempfile
import unittest

QUI = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.environ.get("VIGILANTES_VGD_DIR") or os.path.join(QUI, "jail", "vigilantesd"))

from vg.store import Store              # noqa: E402
from vg.verify import Refs, verify      # noqa: E402

POLICY = os.path.join(QUI, "host", "policy")

GOOD = {
    "id": "s-0001", "kind": "improvement", "severity": "advice", "self_affecting": False, "dev_activity": False,
    "title": "Raise kern.maxfiles", "evidence": [{"ref": "anomaly:1"}],
    "diagnosis": "the open file table is near its limit",
    "actions": [{"type": "sysctl", "exact": "kern.maxfiles=200000", "requires_reboot": False}],
    "risk": "more kernel memory", "rollback": "sysctl kern.maxfiles=100000",
    "verification": {"metric": "kern.openfiles", "expected": "below 80% of kern.maxfiles", "window": "24h"},
    "refs": [{"man": "tuning(7)"}]}


def with_action(t, x, reboot=False):
    s = copy.deepcopy(GOOD)
    s["actions"] = [{"type": t, "exact": x, "requires_reboot": reboot}]
    return s


class Base(unittest.TestCase):
    daily_items = None

    def setUp(self):
        self.db = tempfile.mkdtemp(prefix="vgv-test")
        self.root = os.path.join(self.db, "root")
        for p in ("sbin/zpool", "usr/sbin/sysrc", "etc/rc.d/sshd", "usr/share/man/man7/tuning.7.gz",
                  "usr/share/man/man8/zpool.8.gz"):
            os.makedirs(os.path.dirname(os.path.join(self.root, p)), exist_ok=True)
            open(os.path.join(self.root, p), "w").close()
        os.makedirs(os.path.join(self.root, "etc/defaults"), exist_ok=True)
        with open(os.path.join(self.root, "etc/defaults/rc.conf"), "w") as f:
            f.write('zfs_enable="NO"\nsshd_enable="NO"\nkld_list=""\n')
        self.st = Store(os.path.join(self.db, "vigilantesd.sqlite"))
        self.st.raise_anomaly("swap_used", "swap", "warning", "swap 85% used", 1000)
        self.st.event(1000, "usb_ccb_error", "da0", "x")
        self.st.sample(1000, "swap", "used_kb", 5)
        items = self.daily_items or [
            {"cmd": "sysctl -aN", "rc": 0, "text": "kern.maxfiles\nkern.ipc.maxsockbuf\nvm.pmap.ept_ipat\nhw.physmem"},
            {"cmd": "sysctl -aNW", "rc": 0, "text": "kern.maxfiles\nkern.ipc.maxsockbuf"},
            {"cmd": "sysctl -aNT", "rc": 0, "text": "kern.maxfiles\nvm.pmap.ept_ipat"},
            {"cmd": "pkg info -a", "rc": 0, "text": "smartmontools-7.4_1   S.M.A.R.T. disk monitoring tools\n"
                                                   "python311-3.11.10     Interpreted language"}]
        dp = os.path.join(self.db, "daily.json")
        with open(dp, "w") as f:
            json.dump({"collector": "daily", "epoch": 1000, "items": items}, f)
        self.st.fact("daily_doc", dp, 1000)
        self.st.commit()
        self.refs = Refs(self.st, self.db, POLICY, self.root)

    def tearDown(self):
        self.st.close()

    def ok(self, s):
        self.assertEqual(verify(s, self.refs), [])

    def no(self, s, words):
        r = verify(s, self.refs)
        self.assertTrue(r, "accepted")
        self.assertTrue(any(words in x for x in r), "refused for another reason: %s" % r)


class Verify(Base):
    def test_good(self):
        self.ok(GOOD)

    def test_schema(self):
        s = copy.deepcopy(GOOD)
        del s["rollback"]
        s["kind"] = "magic"
        r = verify(s, self.refs)
        self.assertTrue(any("rollback" in x for x in r) and any("kind" in x for x in r))

    def test_evidence(self):
        for ref, ok in (("anomaly:1", True), ("anomaly:999", False), ("event:1", True), ("event:77", False),
                        ("sample:swap/used_kb", True), ("sample:swap/nope", False), ("probe:p-20261201-0001", False),
                        ("rumour:x", False)):
            s = copy.deepcopy(GOOD)
            s["evidence"] = [{"ref": ref}]
            if ok:
                self.ok(s)
            else:
                self.no(s, "does not resolve")
        s = copy.deepcopy(GOOD)
        s["evidence"] = []
        self.no(s, "evidence: none")

    def test_sysctl(self):
        self.no(with_action("sysctl", "kern.maxfilez=1"), "does not exist")
        self.no(with_action("sysctl", "vm.pmap.ept_ipat=0"), "not writable at runtime")
        self.ok(with_action("sysctl", "kern.ipc.maxsockbuf=16777216"))
        self.no(with_action("sysctl", "hw.physmem=1G", True), "not a tunable")
        self.no(with_action("sysctl", "kern.maxfiles 1"), "not name=value")

    def test_loader(self):
        self.ok(with_action("loader_tunable", 'vm.pmap.ept_ipat="0"', True))
        self.no(with_action("loader_tunable", 'kern.ipc.maxsockbuf="1"', True), "not a tunable")
        self.ok(with_action("loader_tunable", 'coretemp_load="YES"', True))

    def test_rc_conf(self):
        self.ok(with_action("rc_conf", 'zfs_enable="YES"'))
        self.ok(with_action("rc_conf", 'sshd_flags="-4"'))
        self.no(with_action("rc_conf", 'turbo_mode="YES"'), "not defined")
        self.ok(with_action("rc_conf", 'smartmontools_enable="YES"'))

    def test_pkg(self):
        self.ok(with_action("pkg", "pkg lock smartmontools"))
        self.no(with_action("pkg", "pkg install htop"), "not installed")

    def test_command(self):
        self.ok(with_action("command", "zpool status -x"))
        self.ok(with_action("command", "/sbin/zpool status"))
        self.no(with_action("command", "zfs-turbo --on"), "does not exist")
        # /usr/local is not visible in the jail: a binary there passes only as an installed package's name
        self.ok(with_action("command", "/usr/local/sbin/smartmontools -a /dev/ada0"))
        self.no(with_action("command", "/usr/local/sbin/smartctl -a /dev/ada0"), "does not exist")

    def test_operator_facts(self):
        for x, fact in (("freebsd-update fetch install", "kernel"), ("env IGNORE_OSVERSION=yes pkg upgrade", "kernel"),
                        ("cd /usr/src && make buildworld", "kernel"), ("sysrc -f /boot/loader.conf -x pptdevs", "pptdevs"),
                        ("rm -rf /compat/linux/usr/lib/x", "compat"), ("bhyvectl --destroy --vm=h2prova", "hammer2"),
                        ("zpool scrub linuxulator2", "usb"), ("gpart show EXAMPLE0SERIAL", "ident")):
            self.no(with_action("command", x), "operator fact " + fact)

    def test_denylist_paths(self):
        self.no(with_action("config_file", "/mnt/ada2p2/hammer2-prove/x.conf: a=1"), "R2/R11")
        self.no(with_action("config_file", "/mnt/da0p2/Backup/compat/noble/etc/x: y"), "R2/R11")

    def test_repeat(self):
        d = os.path.join(self.db, "suggestions")
        os.makedirs(d)
        old = copy.deepcopy(GOOD)
        old["id"] = "s-0000"
        with open(os.path.join(d, "s-0000.json"), "w") as f:
            json.dump(old, f)
        self.no(GOOD, "repeats s-0000 (open)")
        os.makedirs(os.path.join(self.db, "decisions"))
        with open(os.path.join(self.db, "decisions", "s-0000.json"), "w") as f:
            json.dump({"id": "s-0000", "decision": "reject", "reason": "no", "epoch": 1}, f)
        self.no(GOOD, "repeats s-0000 (rejected)")
        s = copy.deepcopy(GOOD)
        s["evidence"].append({"ref": "event:1"})
        self.ok(s)			# new evidence: may come back
        with open(os.path.join(self.db, "decisions", "s-0000.json"), "w") as f:
            json.dump({"id": "s-0000", "decision": "accept", "reason": "", "epoch": 1}, f)
        self.ok(GOOD)			# an accepted one is not a repeat to refuse

    def test_man(self):
        s = copy.deepcopy(GOOD)
        s["refs"] = [{"man": "zpool(8)"}, {"man": "turbo(7)"}]
        self.no(s, "man page turbo(7)")

    def test_no_dumps_means_no(self):
        self.refs.names = self.refs.writable = self.refs.tunable = self.refs.packages = None
        self.no(GOOD, "no daily dump")
        self.no(with_action("pkg", "pkg lock smartmontools"), "no package list")


@unittest.skipUnless(os.environ.get("VIGILANTES_FIXTURES"), "no host fixtures")
class RealDumps(Base):
    def setUp(self):
        with open(os.path.join(os.environ["VIGILANTES_FIXTURES"], "daily.json")) as f:
            Base.daily_items = json.load(f)["items"]
        super().setUp()

    def tearDown(self):
        Base.daily_items = None
        super().tearDown()

    def test_this_host(self):
		# this host's sysctls on 2026-12-01
        self.ok(with_action("sysctl", "kern.ipc.maxsockbuf=16777216"))
        self.no(with_action("sysctl", "vm.pmap.ept_ipat=0"), "not writable at runtime")
        self.ok(with_action("loader_tunable", 'vm.pmap.ept_ipat="0"', True))
        self.no(with_action("loader_tunable", 'hw.physmem="8G"', True), "not a tunable")
        self.no(with_action("sysctl", "vfs.zfs.arc.maxx=1"), "does not exist")
        # pkg info failed as an unprivileged user: packages cannot be verified, and are refused
        self.no(with_action("pkg", "pkg lock smartmontools"), "no package list")


if __name__ == "__main__":
    unittest.main()
