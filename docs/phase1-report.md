# Phase 1 report: model qualification (brief v5, §11)

Dates: 2026-12-02 to 2026-12-04. Raw data: `/mnt/linuxulator2/vm/Vigilantes/fase1/` (outside the repo: it holds host
data). Scripts: `phase1/` (q1-fit.sh, q2-parity.sh, q3-speed.sh, q4-tools.py + q4-scenarios.json, q5-make.py,
q5-run.py, q7-load.py, serve.sh, run-gpu.sh).

**Recommendation: M2, Ternary-Bonsai-27B-Q2_g64, with thinking on, at 32K context and q8_0 KV cache.** It passes Q1
up to 100K, Q2 (0.183%) and Q7 (two hours, no errors, no Xid, steady 36 tok/s), and has the highest Q5 score (32/50).
Two costs come with it: answers with thinking on take ~43 s instead of ~8 s, and 7 of 50 were not valid JSON. The
GPU ran at 88.5 °C median and was thermally throttled most of the time under sustained load. The owner decides.

## Candidates

| Id | File | Size |
|---|---|---|
| M1 | Ternary-Bonsai-2-27B-Q2_0.gguf | 7.6 GB |
| M2 | Ternary-Bonsai-27B-Q2_g64.gguf | 7.6 GB |
| M3 | Bonsai-27B-Q1_0.gguf | 3.8 GB (the model the service runs today) |

All runs in the `vigilantes` jail as vigilantesd, llama.cpp b12181 with Vulkan on the RTX 2080 Ti (11 264 MiB). GPU
runs took turns through a lock (`/var/run/vigilantes/phase1-gpu.lock`) while the service had yielded the card.
CPUs: the GPU chain on 12-13, the CPU reference runs on 14-15 (the owner's choice).

## Q1, fit (VRAM headroom ≥ 300 MB required)

| Context | M1 f16 / q8_0 / q4_0 | M2 f16 / q8_0 / q4_0 | M3 f16 / q8_0 / q4_0 |
|---|---|---|---|
| 16K | pass / pass / pass | pass / pass / pass | pass / pass / pass |
| 32K | pass / pass / pass | pass / pass / pass | pass / pass / pass |
| 64K | **fail** / pass / pass | **fail** / pass / pass | pass / pass / pass |
| 100K | **fail** / pass (523 MB) / pass | **fail** / pass (559 MB) / pass | pass / pass / pass |

All three pass at 32K or more. At 32K with q8_0 the headroom is 2.9 GB (M1, M2) and 6.4 GB (M3). Host RSS of
llama-server ~1.3 GB.

## Q2, backend parity (llama-perplexity, GPU against CPU, ≤ 1%)

| Model | PPL GPU | PPL CPU | Difference | Corpus |
|---|---|---|---|---|
| M3 | 4.9854 | 4.9904 | 0.100% | ~4.6K tokens, all chunks |
| M1 | 3.5981 | 3.5905 | 0.212% | 4 chunks of 512 tokens |
| M2 | 4.2794 | 4.2716 | 0.183% | 4 chunks of 512 tokens |

All pass. The CPU run must use `-ngl 0 -dev none --no-op-offload`: with `-ngl 0` alone llama.cpp still offloads the
large matrix products to the GPU, and the first run compared the GPU with itself (failed attempt below). On CPUs
14-15 a 27B model takes ~3.8 h per pass of 4 chunks, so M1 and M2 ran on the shorter corpus (the owner's choice).

## Q3, speed (llama-bench, tok/s, q8_0 KV, flash attention)

| Model | pp512 at depth 0 / 8K / 32K | tg128 at depth 0 / 8K / 32K |
|---|---|---|
| M1 | 370 / 549 / 453 | 27.2 / 24.9 / 26.1 |
| M2 | 376 / 603 / 498 | 31.9 / 33.5 / 30.4 |
| M3 | 340 / 665 / 527 | 28.3 / 32.5 / 26.9 |

The end-to-end latency of a 6K-token digest (`q3-digest.sh`) was not measured: open issue.

## Q4, tool calling (30 scripted scenarios)

| Model | Passed | Invented tools | Bad arguments | Mean time |
|---|---|---|---|---|
| M1 | **30/30** | 0 | 0 | 4.7 s |
| M2 | 28/30 | 0 | 0 | 5.3 s |
| M3 | 29/30 | 0 | 0 | 7.7 s |

## Q5 and Q6, FreeBSD grounding (50 tasks from this host's data with planted faults), thinking off and on

| Model | Thinking | Correct | Invented identifiers | Not JSON / error | Mean time | Mean tokens |
|---|---|---|---|---|---|---|
| M1 | off | 27 | 0 | 0 | 8.7 s | 24 |
| M1 | on | 27 | 0 | 20 | 52.7 s | 1248 |
| M2 | off | 26 | 0 | 0 | 7.7 s | 22 |
| M2 | on | **32** | 0 | 7 | 42.9 s | 1216 |
| M3 | off | 18 | 1 | 0 | 7.5 s | 26 |
| M3 | on | 27 | 0 | 12 | 53.7 s | 1355 |

Thinking helps M2 (+6) and M3 (+9), not M1. With thinking on a part of the answers are not valid JSON, so with a
stricter output format (or a retry) the thinking scores could rise. The verifier pass rate of §11 needs the verifier
of phase 4: not measured here.

## Q7, sustained load (M2 only, the best Q5; the owner's choice)

Two hours (2026-12-03 23:35 to 2026-12-04 01:36) through serve.sh with the production settings (32K, q8_0): one
request after the other, 512 generated tokens each (`ignore_eos`), nvidia-smi every 10 s, Xid from the host's dmesg
before and after.

| Measure | Value |
|---|---|
| Requests | 494, all 512 tokens, 0 errors |
| Generation speed | median 36.1 tok/s (34.3-40.5); quarters 36.1 / 36.1 / 36.1 / 36.0: no drift |
| Xid errors | 0 before, 0 after |
| Temperature | median 88.5 °C, max 89.7 °C |
| Power | median 220 W, max 241 W |
| SM clock | median 1350 MHz (960-1890) |
| GPU utilization | median 96% |
| Throttle reasons (719 samples) | SW thermal slowdown 0x20: 394; thermal + SW power cap 0x24: 183; SW power cap 0x4: 141; 0x400: 1 |

Pass: stable throughput and no errors. But the card sits at its thermal limit and is thermally throttled most of the
time; for an always-on service a lower power limit or better airflow should be considered (Phase 2).

## Decision rule (§11)

Candidates that pass Q1 at ≥ 32K, Q2 and Q7: Q7 was run on M2 only, so M2 is the only fully qualified candidate, and it
also has the highest Q5 score (32/50, thinking on). If the thinking latency or the 7 invalid answers are judged too
costly, the alternative with thinking off is M1 (27/50, 0 invalid, 8.7 s, best Q4); M1 would then need its own Q7.
Option B (CUDA in `noble`) is not needed: M1 passes Q2.

## Failed attempts

- **Q2, first run:** `-ngl 0` still offloaded the big matrix products (op-offload is on by default): the "CPU" run
  used the GPU and the comparison was vacuous. Fixed with `-dev none --no-op-offload`.
- **q2-parity.sh edited while the chain ran:** sh reads scripts incrementally, so the running instance hit
  `Syntax error: "{" unexpected` after printing M3's result. M3's result stands; M1 and M2 ran on the new version.
- **Q7, first run (1 minute):** without `ignore_eos` about one request in two ended after one token (the model closes
  the raw, untemplated prompt at once) and the GPU was busy half of the time. Discarded
  (`catena-q7-scartata-senza-ignore_eos.out`, `q7-M2-*-scartata.csv`); q7-load.py now sets `ignore_eos`.
- **Stopping that run:** `pkill -f 'python3 /tmp/q7-load.py'` also matched the chain's own `sh -c` and serve.sh,
  leaving llama-server on port 8091 orphaned; it was stopped by hand (`pkill -j <jid> -f -- '--port 8091'`).

## Open issues

1. Q3 end-to-end latency of a 6K-token digest: not measured.
2. Thermal: 88.5 °C median under sustained load, throttled most of the time (Q7).
3. Thinking on: 7-20 of 50 answers not valid JSON; consider a stricter format or a retry.
4. Q7 only for M2; M1 or M3 would need their own Q7 if chosen.
5. The service still runs M3 (`model.gguf` -> Bonsai-27B-Q1_0.gguf): switching to the chosen model is the owner's step.

The GPU was given back to the service after Q7 (`vigilantes-gpu resume`, 2026-12-04 01:37); llama-server healthy.
