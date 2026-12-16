# Native Booleans in Lune

**13 December 2026.** The two [registration fixes](DESIGN.md#feature-interactions-a-schema-check-and-an-example-13-december-2026) passed correctness verification. Their performance gate remains open. The failure in one run was real as a measurement. It did not reproduce as a 5% slowdown when the two implementations shared a process. The strongest evidence points to the cost of allocating decoded arrays and sensitivity to the state of a small heap, amplified by the way the gate selects workers.

**Later the same day, [NB4](#nb4--a-command-that-can-answer)** made the paired check a command, `benchmarks/confirm.luau`. It puts the fixes at −0.04% [−0.58, +0.68] in a shared process. The gate and C0 results stand as they were.

## What failed

The ordinary native Booleans run reported 2.082 → 2.492 ms a frame (+19.69%) with the original first, then 2.427 → 2.297 ms (−5.36%) in reverse order. It was the only slower row flagged. Enqueue was 0.484 ms on both sides of the failed comparison. The difference was in flush and delivery. These entire runs occurred at different times, so this does not establish an order effect.

The independent protected check also stayed open. Over 48 rounds per block the fixes measured +5.46% [−3.0, +8.5] and +4.33% [−4.6, +7.0]. Both intervals span zero and neither block was clean under C0. The other five protected rows were clean. See the [original verdict](../build/stability-adoption-20261213/perf/c0.txt) and [two full comparisons](../build/stability-adoption-20261213/perf/data/).

## Why the row moves

1. **The payload expands in memory.** [The workload](../benchmarks/throughput.luau) sends 250 arrays of 1,000 Booleans per frame. Each message needs 127 bytes for the array, but both [Boolean decoders](../src/Codecs/Collections.luau) create a fresh 1,000-slot table per call. The worker estimates 4,000 KiB of allocation per frame. Native Numbers also allocates that much, but spends substantially more time enqueuing its larger payload. A delay in delivery accounts for more of a Boolean frame.
2. **Identical workers can settle at different speeds.** The two fixes changed only registration in Protocol. The collection codec files match byte for byte. All 864 archived standalone Boolean observations across the registration, GP3 and G checks selected the same client Boolean encoder and server decoder. The registration check's paired timing differences correlated with the difference in the share of frames where the heap ended lower than it started (Pearson r = −0.83 in each block). The GP3 values were −0.88 and −0.77. G's standalone row was clean and showed little relationship. G failed to clear a different row, Booleans after maps.
3. **The gate samples a small part of the distribution.** The default [throughput benchmark](../benchmarks/throughput.luau) sorts 11 worker medians and averages ranks 2–4. This suppresses slow outliers but is sensitive to the number of workers that land in a faster state. [The comparison](../benchmarks/compare.luau) applies its threshold directly to that single estimate.

To check the last point, take the original and its byte-identical control from each registration block. Draw 11 matched rounds without replacement and apply that ranking separately to each side. Over 10,000 such draws per block the identical copy appeared more than 5% slower in **38.1% and 30.3%** of draws. Using all 11 worker medians and taking their median reduced that to 18.0% and 11.0%. Even the original ranking produced +19.69% or more only 0.63% and 0.05% of the time. These overlapping resamples describe the two archived blocks. They do not measure the false-positive rate of the full sequential gate, explain away a 19.69% loss or justify changing a threshold after the fact.

## NB1 — Isolate array allocation

24 balanced blocks of eight fresh native Lune processes. A is the starting checkout, A′ is its exact copy, B includes the two fixes. A64 and B64 hold 64 MiB. Use the existing worker with three calibration frames, 80 fixed warmups and 160 measured frames. Store phase clocks and before/after heap readings, validate call counts and check every value and the table identities of two further messages outside timing. All 192 workers used the same Boolean codec choices.

| Diagnostic | Median worker frame, ms | Worker p10–p90, ms | Median flush and delivery, ms |
| --- | ---: | ---: | ---: |
| A | 2.206 | 1.898–2.555 | 1.736 |
| A′ | 2.218 | 1.878–2.422 | 1.751 |
| B | 2.220 | 1.911–2.687 | 1.766 |
| A64 | 3.047 | 2.950–3.175 | 2.609 |
| B64 | 3.091 | 2.968–3.451 | 2.629 |
| Diagnostic, fresh table each call | 2.362 | 2.087–2.697 | 1.910 |
| Diagnostic, reuse one table | 1.007 | 0.961–1.161 | 0.546 |
| Diagnostic, reuse plus a new unused table each call | 2.762 | 2.659–3.456 | 2.305 |

The last three rows load exactly the same diagnostic source. Suppressing output allocation saved 57.4% [53.1, 59.0] in paired frame time. Adding the same capacity back while filling the same reused table more than erased the saving. This isolates substantial allocation pressure. It cannot distinguish individual costs of allocation, garbage collection, memory locality and table lifetime. Reuse breaks ownership for listeners that retain their payloads, including across a yield. **Do not ship this substitution.** An opt-in form that keeps ordinary arrays safe was built and measured later: [RB1](REFILLED_BOOLEANS.md). It is not adopted.

For B, the correlation between the first and second halves of a worker was +0.83. The association between median time and the share of frames ending with lower heap use was −0.94. A net decrease in `gcinfo()` is a proxy, not a count or duration of collections. The previous [load-time investigation](DESIGN.md) also found that extra warmups failed to eliminate different heap states.

Median paired B/A was +6.3% [−3.4, +16.8] on the default heap and +2.3% [−1.4, +4.5] with 64 MiB held. Paired ratios and ratios of the marginal medians in the table differ. Holding memory increased absolute time and changed the tail. It is a diagnostic only. Replacing medians with whole-window means alone also left the default comparison inconclusive.

## NB2 and NB3 — Can a paired test catch real work?

**NB2.** Run the existing [paired worker](../benchmarks/paired.luau) on the native typed 1,000-Boolean case. In each worker both trees share one heap. Alternate frame order, verify bytes and delivered values, and use 12 warmups and 40 measured pairs. Across 24 fresh workers per comparison, with balanced load order, A′ measured −1.02% [−3.12, +1.36] and B −1.41% [−3.37, +1.34]. Adding four full-array copies per decode in a scratch tree measured +18.85% [17.42, 21.69]. An injected wrong result failed validation. The load orders for B differed (−5.08% and +0.83%), so a single process is insufficient.

**NB3.** Repeat with the exact seeded Boolean payload generator from throughput, including both module load orders in *each* of 12 independent blocks. Compare A with A′, B, and two synthetic builds of B copying the result into a scratch table one or two times per call. This changes the work done, preserving the delivered values. No prescribed size of the slowdown was assumed.

| Compared with A | Paired change in total time | 95% interval | Blocks over +5% |
| --- | ---: | ---: | ---: |
| A′, identical | +0.78% | [−0.48, +1.77] | 1/12 |
| B, registration fixes | +1.53% | [−1.05, +2.36] | 0/12 |
| B plus one copy | +8.39% | [+7.52, +10.51] | 12/12 |
| B plus two copies | +11.26% | [+8.33, +12.01] | 12/12 |

The per-worker ratio uses mean total time across the measured pairs, including enqueue, flush and delivery. NB3 takes the geometric mean of the two load-order ratios within each block. All new intervals are 95% percentile bootstrap intervals on median paired effects with 10,000 draws across independent blocks or workers. Individual frames are not independent replicates.

## How to use this evidence

Keep the default-heap result visible. When it flags native Booleans, report enqueue separately from delivery, record per-worker heap behavior and codec choices, and confirm on identical and changed trees in both load orders. Include a positive control. A disagreement should trigger investigation. The paired check shares a heap and can conceal a real isolated-process footprint cost. It is evidence about active processing, not a replacement pass. No gate, threshold, library code or vendored signal changed in this study. No new Roblox timing was performed. The true minimum detectable slowdown and generality across machines are open.

## Reproduction

The ignored [study directory](../build/native-booleans-98b2c6/) contains the three plans, frozen trees, scripts, orders, frame samples, hashes and reports. Keep it. The SHA-256 source prefixes are `062d6afa` for A/A′ and `12ace6bb` for B. All timed workers ran serially under Lune 0.10.4 on Windows with mask `0x5555` read back from the driver and each child. The launcher and benchmark pin spec passed.

From the repository root, reanalyze the saved data with `python build/native-booleans-98b2c6/archive.py`, then `analyze.py`, `read_paired.py` and `read_mirror.py` in that directory. These read existing samples. The archive script also uses the original GP3, G and registration CSVs and order files. To replicate the timings, copy the Python scripts alone to a fresh sibling under `build/` with the same starting checkout and original source snapshots present. Run each of the following jobs in order through `powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 python`, prefixing each script with the new directory. The timing drivers refuse to overwrite raw runs.

1. `study.py setup`, `study.py smoke`, `study.py study`
2. `paired.py setup`, `paired.py study`
3. `mirrored.py`

## NB4 — A command that can answer

**13 December 2026.** `benchmarks/confirm.luau` turns NB3 into one command that needs no old study ([how to use it](BENCHMARKING.md#when-the-gate-flags-native-booleans)). The rules, seeds and hashes were fixed in [PLAN.md](../build/nb4-028c2a/PLAN.md) before timing. Each run was made once.

**The registration fixes do not slow native Boolean work in a shared process: −0.04% [−0.58, +0.68], wholly below +5%, with every control passing.** That does not clear the gate. Three results stand side by side:

| Check of the fixes (B against A) | Result | Status |
| --- | --- | --- |
| Throughput gate, two orders | +19.69%, then −5.36% | failed once, passed once |
| C0, fresh processes, two blocks of 48 rounds | +5.5% [−3.0, +8.5], +4.3% [−4.6, +7.0] | inconclusive |
| NB4, shared process | −0.04% [−0.58, +0.68] | below +5% |

The first two were recomputed from the saved rows and came out the same (exit 1 and 0 from `compare.luau`, and an identical C0 report). B was not timed in fresh processes again: C0 parks an inconclusive row.

### Paired results

12 blocks, 96 processes, 40 measured pairs each, seed 47120613. "Change" is the median over blocks of the geometric mean of the two load orders, with a 95% bootstrap interval over blocks.

| Against A | Change | A loaded first | A loaded second | Frame, ms | p95, ms | Enqueue | Delivery |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| A′, identical | +0.23% [−0.52, +0.60] | +1.82% | −1.78% | 2.356 → 2.347 | 2.744 → 2.768 | −0.28% | +0.21% |
| **B, the fixes** | **−0.04% [−0.58, +0.68]** | +0.91% | −0.77% | 2.405 → 2.389 | 2.792 → 2.715 | −0.08% | −0.02% |
| B plus one copy | +6.18% [+5.63, +6.60] | +6.59% | +5.72% | 2.429 → 2.538 | 2.844 → 2.975 | −0.22% | +7.46% |
| B plus two copies | +10.03% [+9.41, +11.57] | +10.87% | +9.84% | 2.376 → 2.624 | 2.787 → 3.102 | +0.53% | +12.22% |

- Both slowed copies read as above 5%, so the check can see a loss of that size. The smallest loss it can tell from 5% is not known.
- The tree loaded second is about 1.8% slower even when both are the same code. One load order alone would be off by that much.
- Flush is about 0.005 ms and noisy. Its changes mean nothing here.
- Every worker chose the branching encoder and the `btest` decoder, ran on mask `0x5555` and delivered identical packets and values.

### The fresh check missed a real slowdown

The fresh half was tried on an input with no earlier verdict: A against "B plus two copies", which the paired study had just measured 10% slower. 288 workers, seed 47120614.

| | Block 1 | Block 2 | C0 |
| --- | ---: | ---: | --- |
| B plus two copies | **−4.65% [−9.40, −0.61]** | **−3.82% [−10.28, −0.47]** | clean |
| A′, identical | −1.62% [−2.97, −0.13] | +0.36% [−2.87, +1.63] | |

C0's rule calls it clean, and both intervals say it is *faster*. Enqueue, which no extra copy touches, was 3% faster too. So a tree's load state can move this row by more than a 10% change in the work, in either direction. Those workers spread more widely (p10–p90 1.87–2.37 ms, A 2.02–2.40) and 15 of 96 peaked under 5,000 KB, against 3 of 96. Neither heap reading explains the gain: at the same share of frames ending lower they were still faster. The cause is unknown.

To rule out the harness, the whole command then compared A with itself (384 workers, seed 47120615). It exited 0: paired −0.10% [−0.25, +0.42], fresh +1.59% [−1.41, +3.92] and −0.19% [−1.66, +1.57], slowed copies +6.76% and +9.45%. The place of "after" has no visible bias.

Because of this, one reading rule was tightened after the first runs: a fresh check without the paired study now always exits 4. It had exited 0 on the slower decoder. No worker, timing or paired rule changed, and nothing about B depends on it.

### How it differs from the other harnesses

- **`throughput.luau`**: the generator, module loader and fake network are cut out of that file when a worker starts, so the 1,000 values, 250 calls, fresh tables and single counting listener are the same. The command also reads the clock around the packet handover, and `gcinfo()` around each frame outside the clocks. A paired process holds two trees. 12 alternating workers of each kind on A gave medians of 2.048 (stock) and 2.171 ms (the command, fresh), over similar ranges of 1.79–2.27 and 1.77–2.36. That is too few to say whether the 6% is real, so never compare the two directly.
- **NB3**: it used `paired.luau`'s cases, which call Protocol below the public API. NB4 goes through `register`, `FireServer` and `OnServerEvent`. The slowed decoders are the same but for line endings.
- The audit (500 calls and 500,000 values a tree) runs after timing, in place of the counting listener. It proves the tree delivers correctly, not that each timed frame did. Timed frames check their call count.
- The affinity is read from Lune's own process, once, after timing. Not recorded: time spent collecting, which Lune does not show.

### Recommendation

1. **Use it routinely as the second check** when the gate flags native Booleans. It answers in 8 minutes and says when it cannot. It covers only this row.
2. **For the fixes, active work is settled in native Lune and the rest is not.** The evidence is against a 5% cost in what a delivery runs. Whether a fresh process really pays something stays open, and the fresh check is now known to be a poor judge of it. Accepting the fixes remains a release decision.
3. **A change of release policy deserves its own study.** On this row the fresh comparison can fail identical code (38.1% and 30.3% of resamples above) and pass slower code. Any new rule should be fixed first and tried on several known slowdowns and unchanged copies, also on another machine. Nothing in CI or the gate changed here.

**Limits.** One PC, one Lune version, one workload, with the user's Roblox Studio and Player open (4–33% CPU load between runs). The fresh miss is one slowed tree. **This is native Lune: no Roblox timing was made, and native Roblox stays untested.**

**Reopen if** a Studio server that really runs native code shows a loss in B, a new run of this command on other hardware puts B's interval at or above +5%, or someone finds what sets a fresh worker's speed.

### Evidence and commands

Everything is in [build/nb4-028c2a](../build/nb4-028c2a/) (18 MB, ignored by Git, keep it): `paired/`, `fresh/` and `self/` each hold the frozen trees and harness, `plan.json` with every order and hash, one file a worker in `raw/`, `summary.json` and `verdict.md`. `fresh/verdict.md` is as first written, under the old reading. `explore.txt` holds the heap readings, looked at afterwards. A is `062d6afa…9393` and B `12ace6bb…04d2`, as saved and recorded; B equals the working checkout's `src/`.

| Command, from the repository root | Workers | Time | Exit |
| --- | ---: | ---: | ---: |
| `confirm.luau $T/refA00/src $T/canB00/src --out $D/paired --seed 47120613 --rounds 0` | 96 | 2 min | 0 |
| `confirm.luau $T/refA00/src $D/paired/trees/C2/src --out $D/fresh --seed 47120614 --blocks 0` | 288 | 6 min | 0, now 4 with `--read` |
| `pinned.ps1 python $D/parity.py` | 24 | 40 s | 0 |
| `confirm.luau $T/refA00/src $T/refA01/src --out $D/self --seed 47120615` | 384 | 8 min | 0 |
| `lune run tools/verify.luau`, after timing | | 4 min | 0 |

`$T` is `build/stability-adoption-20261213/perf/trees`, `$D` is `build/nb4-028c2a`. `run.sh` holds the first three. The command refuses to overwrite a folder.
