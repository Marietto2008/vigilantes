#!/usr/local/bin/python3
# SPDX-License-Identifier: BSD-2-Clause
"""q7-load.py -- Phase 1, Q7 (brief v5, 11): sustained load against a running llama-server, inside the runtime
jail. For --minutes, one generation request after the other (a long FreeBSD question, 512 tokens, no thinking),
the tok/s of each from llama-server's timings; every 10 s nvidia-smi: temperature, power, SM clock, the active
throttle reasons. Xid errors are read on the host from dmesg by the caller. Output: two CSV files.
Standard library only.

Usage: q7-load.py [--port 8091] [--minutes 120] --out PREFIX
"""
import argparse
import json
import subprocess
import threading
import time
import urllib.request

PROMPT = ("Explain in detail how ZFS on FreeBSD decides when to free space after files are deleted, how scrub "
          "and resilver differ, and what the ARC and L2ARC do. Write at least 400 words.")
SMI = ["/usr/local/bin/nvidia-smi", "--query-gpu=temperature.gpu,power.draw,clocks.sm,clocks_event_reasons.active,"
       "memory.used,utilization.gpu", "--format=csv,noheader,nounits"]


def sampler(stop, path):
    with open(path, "w", encoding="utf-8") as f:
        f.write("epoch,temp_c,power_w,sm_mhz,reasons,vram_mib,util_pct\n")
        while not stop.is_set():
            try:
                out = subprocess.run(SMI, capture_output=True, text=True, timeout=20).stdout.strip()
                f.write("%d,%s\n" % (time.time(), out.replace(" ", "")))
                f.flush()
            except (OSError, subprocess.SubprocessError):
                f.write("%d,error\n" % time.time())
            stop.wait(10)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8091)
    ap.add_argument("--minutes", type=float, default=120)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    stop = threading.Event()
    th = threading.Thread(target=sampler, args=(stop, a.out + "-gpu.csv"), daemon=True)
    th.start()
    end = time.time() + a.minutes * 60
    # ignore_eos: always 512 tokens. Without it, about one request in two ended after a single token (the model
    # closes a raw, untemplated prompt at once) and the GPU was busy half of the time (first run, 2026-12-03).
    body = json.dumps({"prompt": PROMPT, "n_predict": 512, "temperature": 0.7, "cache_prompt": False,
                       "ignore_eos": True}).encode()
    with open(a.out + "-req.csv", "w", encoding="utf-8") as f:
        f.write("epoch,predicted_n,predicted_per_second,prompt_per_second,error\n")
        while time.time() < end:
            t0 = time.time()
            try:
                req = urllib.request.Request("http://127.0.0.1:%d/completion" % a.port, data=body, method="POST",
                                             headers={"Content-Type": "application/json"})
                with urllib.request.urlopen(req, timeout=600) as r:
                    tm = json.loads(r.read().decode()).get("timings", {})
                f.write("%d,%s,%.2f,%.2f,\n" % (t0, tm.get("predicted_n"), tm.get("predicted_per_second", 0),
                                                tm.get("prompt_per_second", 0)))
            except Exception as e:      # noqa: BLE001 -- any failure is a data point of the load test
                f.write("%d,,,,%s\n" % (t0, str(e).replace(",", ";")[:120]))
                time.sleep(5)
            f.flush()
    stop.set()
    th.join(30)
    return 0


if __name__ == "__main__":
    main()
