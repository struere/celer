# Celer codec calibration experiment log

**Decision on 12 December 2026, after the implementation study below.** The eager, per-VM calibration stays the default and `src/` is unchanged. Every way of shortening it that was tried with a real saving either slowed native Booleans in fresh workers or was not shown clean:

| Variant | What it shortens | Native Booleans, pinned | Status |
| --- | --- | ---: | --- |
| C1 | generic batches, ten calls to two | +8.4% [+3.1, +11.7] | closed |
| C2 | `u8` writer race | +6.4% | closed |
| C3 | Boolean encode, early stop | +3.3%, +2.0% | not clean, carried into C9 |
| C8 | C3 and the passes that allocate nothing | +0.2%, then +4.3% [+1.7, +8.2] | closed |
| C9 | the best of these, finished (saves 11 to 13 of 54 ms interpreted, 5 of 21 native) | +8.0%, then +7.6% [+2.1, +9.2] | rejected |
| U5 | no time at all; the native `u8` writer | +1.2% [−3.0, +5.8], then +1.5% and +3.8% [−1.5, +13.9] | compatible and through the gate, **not adopted**: no Roblox server here runs native code, and native Entities is not clean (U5f) |

The cost vanished in the two variants checked with 64 MB held (C1, C9), so it belongs to nearly empty processes. No mechanism for it was found: it follows neither the time spent loading (D2) nor the amount allocated (C8a). **Timings before M1, here and in `DESIGN.md`, came from processes that were never really pinned.** Pin every run (`AGENTS.md`).

**U5 qualification, later on 12 December 2026.** Not adopted; `src/` is unchanged. The tested patch, the conditions for reopening it and the one next step are under "U5 decision" at the end of this file.

**Earlier decision, 11 December 2026.** Keep the current eager, per-VM calibration as the reference. The best lead is to reduce the work in each timed pass while keeping the sample pools, startup scheduling and selection margins. The combined experiment saved substantial startup time but did not establish steady-state parity. No candidate in this study is approved for production.

Read this file before a new experiment. Give each run an ID, record the one thing it changes and name the earlier result it could overturn. Append negative and inconclusive results as well as wins. Do not replace earlier measurements with a later favorable run. The local raw evidence is in `build/calibration-study-178ae6ee/`. The conclusions and experiment definitions below stand on their own if ignored files are missing.

## Prior approaches to leave closed

| ID | What happened | Reopen only if |
| --- | --- | --- |
| P1 · lazy families | The first registration using each family paid for its timings. The earlier implementation already used adaptive races of about 15 µs, 8–64 rounds and a 1.5× separation rule. Studio Edit scalar startup improved from 48.9 to 7.4 ms, but all-family registration grew from 0.30 to 14.12 ms. Native Booleans slowed 22.8% in the eight-round isolated study. | There is a new mechanism for both the first-use stall and the fresh-worker regression. Moving the same timer again is insufficient. |
| P2 · universal static settings | The native preset slowed interpreted u8 frames by about 136%. The interpreted preset slowed native Boolean frames by 115–123% in shared-VM tests. Even matching the native preset gave +26.0% on fresh native Boolean workers, 22/24 above 5%. An unchanged control moved +1.0%. With 64 MB retained those changes were +1.2% and +3.2%. | A new codec eliminates the crossover, or an explicit deployment-specific profile has independent evidence. Never infer actual execution from client/server role. |
| P3 · heap padding | Discarded tables sometimes shifted an isolated process into a faster heap pattern. Buffers and strings behaved differently. Some old-probe variants also lost despite doing the old timing work. | Keep padding and heap size changes as diagnostic controls only. No production dummy allocations, forced collection or startup timing tricks. |
| P4 · very short races | Earlier Studio traces show long, GC-sensitive passes and short, noisy passes can both change the winner. The prior lazy prototype already stopped early. See R1 below. | A held-out replay and fresh runs establish stable decisions for each sensitive family. |
| P5 · removing warmup or diversity | Replaying a single Boolean sequence favors branch prediction. A cold Boolean lookup table and three-sample noise previously caused poor choices. Comparing packed string encode and decode together also hid the faster decoder. | A new design preserves varied data, order checks, independent directions and warmed codec state. Keep the 36-item string packing limit and 512-byte char slices unless separately requalified in Studio. |
| P6 · accepting one green run | The restored tree failed three of six recorded comparisons. Even an original-vs-original comparison flagged four slower workloads in an older run. | Keep the existing comparator intact. Report all runs, use paired workers and controls to investigate failures, and keep any failed gate visible. |

Historical evidence comes from [Celer’s design notes](DESIGN.md) under “The probes stay at load”, “Codec polish, load-probe hardening, and rejected experiments” and “u8 arrays, three encoders”, plus `build/static-research-7b891700/` and `build/studio-startup-2.log`. The Studio results predate this study. The 10-session fresh Play data used simulated transport and the current order-adjusted estimates span −0.8% to +1.5% per frame. It did not establish native parity.

## Eager calibration trials

The reference was `52ecaab` plus the restored working tree. The SHA-256 of `src/Codecs/init.luau` was `e94d2c731424fadd64403b3a8c8edf2e530cf4eb430e27e0e4562c6f0f706778`. All variants ran from ignored copies. Lune 0.10.4 on Windows, i7-12700F, process affinity `0x5555`. Timings here describe this machine. Studio and mobile testing remain open.

### S1 · Find the work before shortening it

`timePair(20, ...)` ignores its first argument. It actually executes each side once to warm it and then takes the minimum of seven passes of ten calls per side. The u8 encoder separately times 16 × 1,000-byte arrays for a warmup and five rounds. Boolean encode and decode each time 32 × 1,000 elements for a warmup and seven rounds. The struct decoder uses a byte-reading proxy, so validate actual row construction separately.

With section clocks in a separate copy, interpreted median costs were 11.51 ms for Boolean encode, 8.26 ms for Boolean decode, 2.81 ms preparing Boolean data, 9.42 ms for u8 encode and 8.17 ms for maps. The corresponding native medians were 4.71, 3.09, 1.17, 2.93 and 3.86 ms. Section medians do not add up to a paired total. After smaller batches Boolean preparation still cost about 2.82 ms interpreted. Shrinking the sample pool therefore has a modest ceiling.

### S2 · Screen at module load

80 loads per mode per row, rotated within one process using new module caches and precompiled code. These are `load("Codecs")` milliseconds, median [p10–p90]. Two extra instrumented variants supplied S1, for 1,280 loads overall.

| ID | Change from stock | Interpreted | Native |
| --- | --- | ---: | ---: |
| S2a | Stock | 54.63 [52.32–58.94] | 21.58 [19.71–24.72] |
| S2b | Early stop with alternating generic order | 42.29 [37.23–47.74] | 18.25 [16.30–21.19] |
| S2c | Smaller batches, full pools, original rounds | 14.07 [13.07–16.17] | 6.02 [5.32–7.01] |
| S2d | S2b and S2c together | 11.32 [10.43–13.27] | 5.34 [4.86–6.17] |
| S2e | S2c with reduced pools | 11.46 [10.68–12.66] | 4.31 [3.68–5.06] |
| S2f | Stock with upper u8 bits | 54.72 [51.95–58.78] | 20.64 [18.95–23.72] |

- S2c reduces the generic ten calls to two. Boolean and u8 rounds each process a rotating block of four arrays from the original 32 and 16. Warmup is round zero. Keep the mutations at bytes 1 and 513. S2e retains only eight Boolean and four u8 samples. Its native u8 decoder chose string 51/80 times against 7/80 for stock. Its native string decoder also changed once. Treat the smaller pool as unqualified.
- S2b alternates the generic A/B order and stops after four measured rounds only when all four positive-duration comparisons lie on the same side of the existing margin by a factor of 1.25. Otherwise it finishes the stock round count. The three-way u8 race only exits early for a clear char win over both others. It retains its original order. Because S2b also changed generic call structure and order, it does not isolate the stopping rule alone.
- Across these six rows all interpreted choices matched in this screen. S2d retained native Boolean branch/btest on 80/80 loads but native u8 decode chose string 23/80 times. S2b selected Boolean rows twice on native. A changed pick is a signal to measure end-to-end cost, not proof of a mistake.

### S3 · Total startup and fresh workers

For S2d, 41 alternating pairs in `benchmarks/startup.luau` covered module execution through the second receive. Scalar totals went from 62.95 to 13.91 ms interpreted and 23.33 to 6.60 ms native. All-family totals went from 64.29 to 14.69 ms and 22.01 to 6.80 ms respectively. The latter candidate p90 values were 17.21 and 9.08 ms. Compilation and engine transport were excluded. The suggested 10 ms target remains unmet in the interpreter.

The stock throughput worker then ran 24 fresh processes per side per workload, one at a time, with balanced order permutations. We used `--worker core native NAME 40 15 noalloc auto 0`. Each delta is the median of within-round frame-time changes, relative to stock. Positive means slower. Bytes per message matched. These focused checks are separate from the full gate.

| Run | Candidate | Unchanged repeat | Candidate rounds over 5% |
| --- | ---: | ---: | ---: |
| Native Booleans, S2c | +6.23% | −5.30% | 12/24 |
| Native Booleans, S2d, same block | −0.02% | −5.30% | 10/24 |
| Native Booleans, S2d, independent block | +9.00% | −0.72% | 14/24 |
| Native Entities, S2d | +5.71% | +4.37% | 13/24 |

The first block used four sides, the other two used three, for 240 workers in total. The two S2d Boolean blocks had descriptive 95% bootstrap intervals of −1.8% to +14.2% and −2.3% to +16.7% for the paired median. The Entities interval was +1.9% to +8.4%, with a positive shift in the control too. These intervals come from 10,000 resamples of rounds and cannot rule out time drift. **Do not ship S2d as measured, or repeat it unchanged until a run turns green.** A follow-up should isolate which family changes the shift, first holding payload generation and code selection constant. Shorter module execution alone is a poor proxy for total runtime.

### R1 · Replay previously captured Studio timings

This is an offline check using `build/perf-20261211/raw1.json` and `raw40.json` from the earlier Edit VM experiment. Each sample contains paired timings in alternating order. Use the last half of each trace as a disjoint comparison and apply the existing ratio-of-minima margin. For Boolean decode the margin is 0.90. The percentage measures disagreement with the later segment. Neither half is a ground truth oracle.

| Saved Boolean workload | Trials | First 4 | First 7 | Four clear wins else 7 | Entire first half |
| --- | ---: | ---: | ---: | ---: | ---: |
| One call, 100 rounds | 308 | 16.2% | 11.0% | 11.0% | 1.0% |
| Roughly 40 µs, 48 rounds | 400 | 48.0% | 34.5% | 34.8% | 12.2% |

On the one-call traces the four-win rule exited early in just 10.1% of Boolean trials and 0% of vector trials, versus 65.6% of u8 decode trials. Tune by family. The archived pass sizes differ from S2d, so this replay cannot validate S2d in Studio.

## A separate finding about data selection

### U1 · Why the u8 probe is biased

The generator in `src/Codecs/init.luau` multiplies a 31-bit state by `1103515245` and selects `state % 256`. The product can exceed the exact integer range of [Luau numbers](https://luau.org/syntax/). Replaying its first 16,000 bytes in Lune before the two per-array mutations produced only **21 distinct byte values**. Of those 16,000 values, **11,887 were zero** (74.29%). The production wire data is unaffected. This is a calibration sample problem.

Changing just the extracted byte to `(state // 65536) % 256` in S2f flipped native u8 encoding from char 80/80 times to LUT 80/80 times. Interpreted chose char in both sets. This sensitivity makes a blind generator replacement risky. `benchmarks/throughput.luau` already uses xorshift32, while `benchmarks/lib/cases.luau` uses a different extraction. Keep the published workload unchanged and add separate test populations.

### U2 · Force the writers on the same inputs

Using current Celer with simulated transport, force char, LUT and loop in turn. Each measured frame delivered 250 calls of 1,000 bytes. The decoder was fixed to loop for native and string for interpreted. Each of two independent module load orders rotated all six execution permutations over 36 measured rounds per distribution, after six warmups. Both 512-byte slices changed each round. Untimed frames checked every decoded element, counts and packet fingerprints before and after. The percentages below are median paired changes in total enqueue, flush and delivery time for **LUT versus char**.

| Payload generator | Native forward / reverse | Interpreted forward / reverse |
| --- | ---: | ---: |
| Probe low bits | +38.2% / +42.7% | +123.3% / +121.2% |
| Uniform xorshift32 | −20.8% / −21.0% | +82.2% / +72.5% |
| Three zeros then a random byte | +30.4% / +26.4% | +118.8% / +108.3% |
| Random nonzero base | −30.0% / −26.3% | +71.9% / +96.0% |
| Probe upper bits | −25.6% / −24.4% | +69.6% / +72.4% |

Distribution names describe the base arrays before the changing slice markers. Results from one population alone do not support a general choice. Keep numeric-string behavior in mind. Of the three explicit u8 modes, only char accepts `"65"` as a byte.

### U3 · Isolate zero lookups

The current LUTs use keys 0–255. In the [Luau table implementation](https://github.com/luau-lang/luau/blob/master/VM/src/ltable.cpp#L907-L920), zero lies outside the one-based array portion. This is a plausible mechanism, not proof of the cost on every VM.

- Bypassing table access when the byte is zero improved native frame time versus the original LUT by 31–33% on probe-like data. Yet a random 50% mixture of zeros was 6.0–9.5% slower than char. This branch alone is not a general fix.
- The bypass only changed full eight-byte batches. It did not touch the remainder loop. Keep it closed unless a new approach handles both random zeros and uniformly distributed data.

### U4 · Guarded one-based lookup candidate

A second scratch writer stored byte `v` at `v + 1`. Its lookup checked the number type before indexing with `math.floor(x) + 1` in both bulk and tail loops. Invalid indices retained the existing protected fallback. In a fresh pair of native simulated-transport runs with the U2 methodology it beat char on all five tested distributions. It gave back some speed versus the existing LUT on uniform bytes.

| Input | Frame time vs char, two load orders | Frame time vs existing LUT |
| --- | ---: | ---: |
| Probe low bits | −13.6% / −15.3% | −38.5% / −42.0% |
| Uniform | −6.4% / −16.6% | +16.1% / +3.1% |
| Three zeros then a random byte | −16.2% / −12.0% | −32.0% / −27.6% |
| Nonzero base | −21.6% / −20.4% | +1.5% / +2.2% |
| Random half zeros | −6.9% / −17.4% | −40.4% / −43.0% |

On 40 separate loads per mode per side, automatic selection picked char throughout on stock, and char interpreted and LUT native throughout on the experimental copy. These load decisions were measured separately from the following fresh workers.

The unmodified throughput worker in automatic mode then ran native Numbers in 24 balanced rounds with stock, a stock repeat and U4, each in a fresh process. Median paired frame time changed by **−12.8%** for U4 (descriptive bootstrap interval −16.8% to −10.2%) and −1.5% for the unchanged control. Enqueue changed by −29.0%. No U4 round exceeded +5%. All 72 workers reported 1,002 bytes per message. This is one workload and one comparison block.

**Compatibility finding.** In a separate automatic-mode check, the stock native codec accepted a numeric string in the final slot of an otherwise numeric ten-byte array in 10/10 loads. U4 selected LUT and rejected it in 10/10. Interpreted accepted it on both trees. The difference follows the existing explicit-mode contract, yet changing the default can still break callers. A focused comparison of forced LUT and loop bytes for fractional values near integers, infinities, NaN and out-of-range values passed, as did rejection of a table with an addition metamethod without invoking it. See `bound.luau` and `bound.csv`.

**Status: investigate separately.** The forced-LUT slowdown, automatic numeric-string acceptance change, untested lengths and absence of fresh Roblox evidence prevent promotion. Do not roll this into a calibration timing experiment. First check the documented behavior in `tests/Spec/fast_encoders.spec.luau` and `docs/API.md` and decide how to preserve it. A naive shifted index can coerce a string or round a fraction onto an integer.

## Evidence and next experiment

*Written before the implementation study. The experiment proposed here is C1 and it failed. What is worth trying now is at the end of this file.*

All three diagnostic copies S2d, U3 and U4 passed the existing `fast_encoders`, `probes` and `wire_compatibility` source specs in their own directories. These were focused checks. The full 24-case gate, minification, packaged models, full release verification, new Studio runs and physical devices are untested here. No runtime, test or gate changes were made in the working tree.

The best next calibration experiment is **generic batches only**, with both special loops, all warmups, seven rounds, generic order and choice margins unchanged. It is distinct from S2c, which also shortened Boolean and u8 writer passes. If it qualifies, change only one special loop in the next experiment. If it loses, split the allocating comparisons from the nonallocating ones before attempting another control policy. In particular, separate Boolean encode from decode.

| Files under `build/calibration-study-178ae6ee/` | Purpose |
| --- | --- |
| `variants.py`, `screen.luau`, `screen.csv`, `screen-summary.csv`, `screen.txt` | Exact variant generation, cold module measurements, decisions and section clocks |
| `screen.py`, `studio-replay.csv` | Offline comparison of the two saved Studio traces and S2 reduction |
| `startup.csv`, `fresh.py`, `bool.csv`, `bool-repeat.csv`, `entities.csv`, `numbers.csv` | Total startup and raw fresh workers |
| `analyze.py`, `analysis.txt`, `uncertainty.py`, `uncertainty.txt` | Worker deltas, paired medians and resampling |
| `check-seeds.luau`, `seed.log`, `u8.luau`, `u8-*.csv` | Input audit and forced-writer comparisons |
| `zero.py`, `offset.py`, `zero-summary.txt`, `offset-summary.txt`, `offset-picks.csv` | Diagnostic alternatives and independent automatic choices |

Use new output directories for follow-ups. `stock-AA` runs a second independent process from the same stock path. The worker driver shuffles complete sets of order permutations using a fixed seed, following the rationale for [interleaved benchmarks](https://google.github.io/benchmark/user_guide.html). GC work can affect throughput even without a large pause, as described in [Luau’s performance guide](https://luau.org/performance/). Heap observations alone cannot identify collector internals. Use the [Roblox Script Profiler’s native marker](https://create.roblox.com/docs/luau/native-code-gen) and [MicroProfiler on real devices](https://create.roblox.com/docs/performance-optimization/microprofiler) to distinguish a target-runtime win from a Lune result.

## Append future attempts here

Use a new ID for each changed hypothesis. Keep confirmations under the same ID and retain all results. Record the parent snapshot, changed variable, expected outcome, stopping rule, modes and order, bytes and correctness, paired result and A/A noise, gate exit, artifact paths, decision and specific condition for reopening. If a run stops early, identify the last completed check. Never use an unchanged rerun as a new hypothesis.


## Implementation study, 11 December 2026 (`build/calibration-impl-4cb9df5e/`)

### C0 · Reference, instruments and decision rule, fixed before any variant

**Reference.** The working tree at the start of this task: `52ecaab` plus uncommitted work, 119 files copied to `snapshot/` with hashes in `snapshot.sha256`. `src/Codecs/init.luau` is still `e94d2c73…6778`, and `src/` is byte-identical to the S-series `stock` copy, so S, R and U results apply to it.

**Trees.** `mk.py` copies `src/`, `benchmarks/` and `rokit.toml` from the snapshot into `trees/<name>/`, applies exact-match patches and records the hash of every tree in `trees.sha256`. Directory names have the same length. `stockA` is a second, byte-identical copy of the reference (the A/A control).

**Instruments.**
- `screen.luau`: fresh module copies in one process, rotated order. Records load time and all eleven choices.
- `workers.py`: the throughput worker in a fresh process per sample, one at a time, affinity `0x5555`, every permutation of the sides used equally often in a seeded order. The worker is the stock `throughput.luau` with two additions outside the timed region: `gcinfo()` before and after each frame, and a line printed at the end with the choices *that worker* made on both sides.
- `benchmarks/startup.luau`, `benchmarks/paired.luau`, and the unmodified `benchmarks/throughput.luau` with `compare.luau` at 5% for the gate.

**Rule.** A block is 48 rounds per side (S3 used 24 and could not separate 9% from 0%). For each workload the estimate is the median within-round change of frame time against `stock0`, with a 95% bootstrap interval over rounds.
- *Regression*: the interval excludes 0 and the median is at least +3% in a block, and the same holds in an independent block while `stockA` does not show it.
- *Clean*: the median is under +3% in both blocks.
- Anything else is *inconclusive*; it is parked or given one specific explanation to test, not rerun.

The gate is reported as it exits, whatever the paired study says.

### C1 · Generic batches only

| Field | Value |
| --- | --- |
| Parent | `stock0` (S1 found the ten-call passes; distinct from S2c, which also shortened the u8-writer and Boolean passes) |
| Hypothesis | The eight `timePair` comparisons cost 10 + 10 calls × 7 rounds. Two calls a pass keep the decisions, because the estimator is already a minimum over seven passes, and leave the Boolean garbage that S3's regression may depend on untouched. |
| One change | `for _ = 1, 10 do` → `for _ = 1, 2 do`, twice, in `timePair` |
| Deciding measurement | Choices over 80 loads a mode, then fresh native Booleans and Entities, two blocks |
| Stop if | A choice changes on more than 5% of loads beyond `stockA`'s own rate, or the rule above says *regression* |
| Evidence | `trees/gen2xx`, `c1-*` |

**C1 result, screen** (`c1-screen.csv`, 80 loads a mode). Module load 59.1 → 40.9 ms interpreted and 24.6 → 16.0 native (`stockA` 59.9 and 23.6). Interpreted choices are identical on all 80 loads. Native choices differ by no more than `stockA` differs from `stock0`, with one exception that is not C1's doing: the *two identical reference trees* disagree on string-array encoding on 80/80 loads each (pack/loop ratio 0.61 against 1.51, C1 1.10). Within one process each tree is compiled once, so a layout accident repeats on every load of it. **Loads in one process are not independent samples of a native choice. Count choices over fresh processes.**

**C1 result, block 1** (`c1-native-1.csv`, native core suite, 48 rounds, 864 workers, bytes equal). Change of frame time, median [95% interval]:

| Workload | C1 | `stockA` |
| --- | ---: | ---: |
| Booleans | **+7.9% [+2.4, +11.6]** | −2.3% [−9.8, +2.3] |
| Numbers | +5.0% [−0.4, +9.7] | −1.0% [−6.3, +4.0] |
| Entities | 0.0% [−4.6, +4.3] | −0.3% [−3.7, +7.1] |
| Strings | −1.9% [−6.2, +3.6] | +0.3% [−3.3, +5.9] |
| Dict | −1.6% [−3.5, +0.4] | −2.2% [−5.8, +1.8] |
| Vectors | +0.3% [−2.1, +2.7] | +1.3% [−0.2, +5.4] |

All of the Booleans change is in the decode half (+9.6%, encode +0.4%), and the workers' Boolean choices are the same on every side. Leaving the Boolean probes byte-identical did not protect them. The independent block the rule asks for follows.

### R2 · Can Boolean *decode* stop early? Offline replay, no new variant

Question left by R1: would a stricter early rule be safe for Boolean decode? The same two archives (`raw1.json`, `raw40.json`), the first round dropped as warm-up, then an early answer only when 2 or 4 consecutive rounds all sit on one side of the 0.90 margin by a factor K. "Wrong" is disagreement with the second half of the same trace.

| Archive | Rule | Stops early | Wrong among those | Seven rounds, for comparison |
| --- | --- | ---: | ---: | ---: |
| `raw40` (400) | 2 rounds, K 1.25 | 8.5% | 22/34 | 40.8% of all |
| `raw40` (400) | 4 rounds, K 1.15 | 4.8% | 10/19 | 40.8% |
| `raw1` (308) | 2 rounds, K 1.25 | 15.3% | 4/47 | 17.5% |
| `raw1` (308) | 4 rounds, K 1.15 | 11.0% | 1/34 | 17.5% |

A streak that looks clear is wrong as often as not at 40 µs a pass, and it rarely happens anyway, so there is nothing to save in Studio. **Closed: no early exit for Boolean decode.** Reopen only with fresh Studio traces at the real pass size (32 arrays). For `u8` decode, map decode and vectors the 4-round rule at K 1.15 was never wrong (0/778 early stops over both archives).

**C1 result, independent block 2** (`c1-native-2.csv`, 48 rounds, new seed). Booleans **+8.9% [+2.7, +14.5]**, `stockA` +1.3% [−4.9, +5.2]. Numbers **+6.4% [+1.8, +9.2]**, `stockA` +1.1% [−3.5, +5.7]. Again all in the decode half (+10.5%, +8.4%).

**C1 decision: regression. Not proposed.** It saves 18 ms interpreted and 8.6 native at load, and costs 6–9% a frame on the two native workloads that decode 1,000-element arrays. Entities, Strings, Dict and Vectors are clean in the one block they had. Reopen only with a change that removes the cost found by C4/C5 below.

### C4, C5 and C6 · Which part of C1 costs the frame time?

| Field | Value |
| --- | --- |
| Parent | C1 |
| Hypothesis | The cost follows the *garbage* C1 no longer makes, not the timings. Three of the eight comparisons (`u8` decode, string decode, map decode) allocate result arrays and maps; the other five allocate almost nothing. |
| One change each | C4 `gennon`: two calls a pass for the five that allocate almost nothing (string encode, struct encode, struct decode, map encode, vector encode), ten for the rest. C5 `genalc`: the reverse. C6: C1 itself, unchanged, with `--heap 64` |
| Deciding measurement | Fresh native Booleans and Numbers, 48 rounds, with `stock0` and `stockA` |
| Stop if | C4 also regresses (then shorter load-time probing of any kind moves the workers, and the family is closed) |
| Evidence | `trees/gennon`, `trees/genalc`, `c4-*`, `c6-*` |

**C4/C5 result** (`c4-native-1.csv`, 48 rounds, 384 workers). Booleans: C4 +4.6% [−0.1, +8.2], C5 +4.3% [+0.2, +9.0], `stockA` −0.3% [−7.0, +4.5]. Numbers: C4 +5.0% [+3.2, +7.0], C5 −1.5% [−3.2, +2.5], `stockA` +0.1%. The hypothesis is not supported: shortening the passes that allocate *nothing* costs as much as shortening those that do.

**C6 result** (`c6-heap64.csv`, C1 with 64 MB held). Booleans +1.7% [−1.1, +4.2] (`stockA` +0.7%), Numbers −0.7% [−3.0, +0.9] (`stockA` −1.5%). C1's cost disappears with a larger heap. The codecs and choices are the same on both sides, so this is the small-process effect described in `DESIGN.md`, not slower code.

**Defect found in C1, C4 and C5 as built.** The reference `Codecs/init.luau` has CRLF line endings. `mk.py` wrote the patched file with LF, so those trees also differ in source length, a second changed variable. (The S-series variants kept CRLF.) Their numbers stand as measured, but not their attribution, until C7 settles it. `mk.py` now keeps the original line endings.

### C7 · Null controls: what does an edit that changes no work cost?

| Field | Value |
| --- | --- |
| Parent | `stock0` |
| Question | `DESIGN.md` records that an uncalled function moved native Numbers by 11%. Do C1/C4/C5 measure less probing, or just an edited file? |
| Trees | `stocLF`: the reference with LF endings (identical bytecode). `nulprm`: the reference with the call count passed as `timePair`'s argument, still ten everywhere (identical work, different code). `gen2CR`: C1 with CRLF kept, the clean version of C1 |
| Deciding measurement | Fresh native Booleans and Numbers, 48 rounds against `stock0` |
| Reading | If `stocLF` or `nulprm` moves like C1, frame time here cannot judge an edit to this file, and only designs with null controls count. If both stay at 0 and `gen2CR` moves, C1's regression is confirmed |
| Evidence | `c7-*` |

**C7 result** (`c7-native-1.csv`, 48 rounds, 384 workers). The null edits do nothing: Booleans `stocLF` −0.5% [−5.3, +2.6] and `nulprm` −0.1% [−8.5, +6.8]; Numbers +2.1% [−2.9, +7.3] and −0.5% [−2.6, +1.2]. C1 rebuilt with CRLF still costs Booleans **+6.4% [+1.9, +11.0]** (Numbers +3.0% [−2.2, +6.8], decode half +6.6%). The line endings were harmless, the attribution of C1, C4 and C5 stands, and **C1 is closed**: three independent blocks, +7.9%, +8.9% and +6.4%. Neither half of it (C4, C5) is clean either.

### C2 and C3 · The two special loops, each alone on the reference

| Field | Value |
| --- | --- |
| Parent | `stock0`, not C1, because C1 failed. S2c/S2d only ever measured these together with C1's change, so their separate cost is unknown |
| Hypothesis | `DESIGN.md` found that string garbage at load does not move the workers and table garbage does. The `u8` writer race makes only strings, and Boolean *encode* makes only empty tables, so both might be shortened where the generic passes cannot |
| C2 `u8only` | Each of the six rounds times a rotating window of 4 of the 16 arrays. All 16 samples, both mutations, order, rounds and margins stay |
| C3 `benonl` | A first stage for Boolean encode: one warm-up and four rounds of 8 arrays, covering all 32, alternating the order. If all four rounds put the same writer 15% past the 0.90 margin, and no pass is under 10 µs, that is the answer. Otherwise the original seven full rounds run unchanged. Decode is untouched (R2) |
| Deciding measurement | Choices and section times (80 loads a mode), then native Booleans and Numbers, 48 rounds, then an independent block |
| Stop if | *Regression* under C0's rule. One may fail without closing the other |
| Evidence | `trees/u8only`, `trees/benonl`, `c2-*`, `c3-*` |

**C2 and C3 result, screen** (`c2c3-screen.csv`, 80 loads a mode, with section clocks). C2 takes the writer race from 10.2 to 2.5 ms interpreted and 3.4 to 0.8 native. C3 takes Boolean encode from 12.5 to 2.0 and 5.1 to 0.8. Together the module load goes from 60.7 to 44.3 ms interpreted and 23.9 to 17.6 native. Writer and Boolean choices match the reference on 80/80 loads, except native `u8` encode `loop` on 1 and 2 loads of 80 (`stockA` did that twice in C1's screen).

**C2 and C3 result, block 1** (`c2c3-native-1.csv`, 48 rounds, 384 workers).

| Workload | C2 | C3 | `stockA` |
| --- | ---: | ---: | ---: |
| native Booleans | **+11.4% [+5.6, +19.4]** | +4.6% [+0.4, +9.9] | +1.3% [−3.9, +6.2] |
| native Numbers | +0.5% [−4.8, +6.3] | −1.0% [−5.7, +2.6] | −2.7% [−6.4, +3.8] |

C2 only removes string garbage and time, and it moves Booleans more than anything else here. The hypothesis is wrong: the kind of garbage is not what protects the workers. Five different ways of doing less work at load (C1, C4, C5, C2, C3) all slow native Booleans by 4–11%, and two edits that change no work do not.

### D1 · How long does the cost last?

| Field | Value |
| --- | --- |
| Question | The gate's worker measures frames 100–340 of a process that is 0.4 s old. Is the slower state permanent, or does it wear off? This decides what the number means. It does not change any gate. |
| One change | None in Celer. `stock0`, `stockA` and C2 (the largest effect) run 3,000 frames after the same warm-up instead of 163, and report the median of each block of 250 |
| Deciding measurement | C2 against `stock0` per block of frames, 24 rounds, native Booleans |
| Evidence | `d1-*` |

**D1 result, first run: invalid after frame 1,000** (`d1-booleans.csv`, kept). Every side, reference included, slowed by half near frame 1,000–1,250, and the *encode* half doubled from 0.43 to 0.83 ms. That is the machine, not Celer. `lune` on `PATH` is rokit's shim, and the real Lune process it starts is cut to half speed about 2.5 s into its life. The same command through `~/.rokit/tool-storage/lune-org/lune/0.10.4/lune.exe` never slows (`throttle.py`, three runs of 3,000 frames and two of 8,000; turning off Windows' execution-speed throttling makes no difference because there is nothing to turn off). Blocks before frame 1,000 stay valid: C2 +5.0% [+2.3, +14.3] there, `stockA` +1.2%. **Use the real binary for any worker that can live longer than 2 s.** D1 is repeated with it, as D1b; the question is unchanged.

**D1b and the correction** (`d1b-booleans.csv`, `throttle.py`, `throttle2.py`, `affcheck.py`). The paragraph above blames rokit's shim. **That was wrong.** D1b used the real binary and slowed at the same point on every side. With the workers verifiably on mask `0x5555`, 18 of 18 runs of 2,500 frames kept their speed, shim or no shim, with or without high priority or Windows' power-throttling flag. The cause is that the drivers were never pinned:

```python
ctypes.windll.kernel32.SetProcessAffinityMask(ctypes.windll.kernel32.GetCurrentProcess(), 0x5555)
```

returns 0 (error 6) and leaves the mask at `0xfffff` on 64-bit Windows, because the untyped call truncates the handle. Nobody checked the return value. After about 2.5 s Windows moves the busy process to an efficiency core, where encoding takes twice as long.

**What this touches.** All of this study so far (C1–C7, D1, D1b), and every script in `build/perf-fix-882ff586/lab/scripts` that claims `0x5555`, including `ab.py`, `diag.py` and `gate.py`, whose results `DESIGN.md` quotes for the lazy probes and the restored tree. Workers shorter than 2.5 s mostly stayed on performance cores, but could share one with another thread or be moved at any time. The S-series `fresh.py` sets no mask and relied on its parent; whether that was pinned is not recorded. The numbers stay here as measured and are **not** evidence for a pinned machine.

**Fix.** `benchmarks/pinned.ps1` sets the mask and a job limit, reads the mask back and refuses to run otherwise; the three benchmark scripts relaunch themselves through it, and `AGENTS.md` says so. This study's drivers now stop unless they are pinned (`pin.py`).

### M1 · The same variants on a machine that is really pinned

| Field | Value |
| --- | --- |
| Why repeat | Not a rerun of a red result: the instrument was faulty in a way that could have produced either answer. Every variant is measured again, including the ones that looked clean, and C0's rule is unchanged |
| Sides | `stock0`, `stockA`, C1 (`gen2CR`), C2 (`u8only`), C3 (`benonl`), C2 + C3 (`u8benc`) |
| Deciding measurement | Fresh native Booleans and Numbers, 48 rounds, then an independent block |
| Evidence | `m1-*` |

**M1 result, block 1** (`m1-native-1.csv`, 576 workers, pinned, bytes equal).

| Workload | C1 | C2 | C3 | C2 + C3 | `stockA` |
| --- | ---: | ---: | ---: | ---: | ---: |
| native Booleans | **+8.4% [+3.1, +11.7]** | **+6.4% [+0.1, +11.3]** | +3.3% [−1.2, +7.5] | **+5.4% [+0.9, +12.1]** | +1.4% [−7.7, +5.7] |
| native Numbers | +0.9% [−0.6, +4.4] | +5.2% [−0.7, +11.9] | +0.8% [−3.3, +4.7] | +2.9% [+0.4, +5.1] | −0.7% [−2.1, +2.8] |

Pinning was not the explanation. Together with the unpinned blocks C1 and C2 have each regressed native Booleans in two independent blocks. **C2 is closed, and so is C2 + C3.** C3 is +4.6% and +3.3%, the second interval including 0: not yet decided by the rule.

### D1c · D1 again, pinned

The question of D1 is still open, since both earlier runs left the performance cores. Same trees, 24 rounds of 3,000 frames, pinned. Evidence `d1c-booleans.csv`.

**D1c result** (72 runs). The encode half stays at 0.42–0.44 ms throughout, so the pin held. Three things:
- Every side speeds up by itself, from 2.24 to 1.55 ms a frame over 3,000 frames on the reference, with the same codecs and no Celer work in between. The gate reads the first 163 of those frames.
- C2 is not distinguishable from the reference after frame 500: +0.4% [−1.3, +7.3] over frames 1,000–2,000, +2.6% [−2.5, +6.3] over the whole run.
- The reference against its own copy reads +9.5% [+0.4, +16.6] over frames 2,000–3,000. With 24 rounds, long runs of this workload cannot resolve 5%.

So what C1 and C2 cost is how soon a 4 MB process drifts into its faster state, not a slower codec. The rule and the gate still count it, because the gate measures exactly that window.

### C3 confirmation and D2 · Is it the work, or just the time?

| Field | Value |
| --- | --- |
| Question | C3 is undecided (+4.6%, +3.3%). One planned confirmation with three times the rounds' power settles it: 96 rounds, no further repeats whatever it says |
| D2, in the same block | `u8spin`: C2, then a busy loop that only reads the clock for as long as the skipped writer passes would have taken. It allocates nothing. A diagnostic, never a candidate (P3) |
| Reading of D2 | If `u8spin` returns to the reference, the workers respond to *elapsed time* at load, and no faster start can pass on this workload by construction. If it stays with C2, they respond to the skipped allocation |
| Evidence | `c3-native-3.csv` |

**Result** (`c3-native-3.csv`, 96 rounds, 384 workers, pinned). C3 **+2.0% [−2.8, +4.2]**, `stockA` −0.4% [−5.2, +2.1]: not a regression, and the interval ends below the gate's 5%. C3 goes on to the wider checks. `u8spin` **+7.1% [+4.1, +11.7]**: spending the same time without allocating does not help, so the third block confirms C2's cost and rules out elapsed time. What the workers respond to is the allocation C2 skips, 512-byte strings here. Together with C4 (whose five "almost nothing" comparisons include string and map packing, which make strings) that corrects the reading of `DESIGN.md`: string garbage counts too.

### C8 · Shorten only the passes that allocate nothing

| Field | Value |
| --- | --- |
| Parent | C3, D2 |
| Hypothesis | If skipped allocation is the cost, passes that allocate nothing can shrink freely. There is also an ordinary reason to treat them differently: their times are steady, while a pass that makes garbage needs length to average the collector in |
| C8a `u8free` | In the `u8` writer race, `string.char` keeps its 16 arrays a round. The lookup and loop writers, which allocate nothing, time a rotating window of 4, scaled by 4. All samples, mutations, rounds, order and margins stay |
| C8b `gen3xx` | Two calls a pass instead of ten for three comparisons: struct encode, struct decode, vector encode. The five that make strings, arrays or maps keep ten |
| C8 `allfre` | C3 + C8a + C8b |
| Deciding measurement | Choices and ratios over 80 loads a mode, then native Booleans and Numbers, 96 rounds each, all sides in one block. Independent block for the one that goes forward |
| Stop if | *Regression* under C0's rule, or a writer ratio that moves by more than its own p10–p90 spread |
| Evidence | `trees/{u8free,gen3xx,allfre}`, `c8-*` |

**C8 result, screen** (`c8-screen.csv`). All interpreted choices match on 80/80 loads, and no ratio's median leaves the reference's p10–p90. Module load, interpreted and native: reference 61.5 / 24.9 ms, C8a 54.4 / 22.3, C8b 56.0 / 22.9, C8 **43.9 / 16.5**. Sections of C8 interpreted: writer race 3.2 ms (10.5), structs 0.9 (4.1), Boolean encode 2.3 (12.9), vectors 0.5 (2.3).

**C8 result, block 1** (`c8-booleans-1.csv`, native Booleans, 96 rounds, 480 workers).

| Side | Change | Interval |
| --- | ---: | ---: |
| C8 `allfre` | +0.2% | −1.8, +4.9 |
| C8b `gen3xx` | 0.0% | −2.1, +4.0 |
| C8a `u8free` | **+5.8%** | +2.8, +11.5 |
| `stockA` | +1.5% | −4.4, +5.1 |

C8a allocates exactly what the reference does and still moved, while C8, which contains it, did not. So "skipped allocation" is at best a tendency and the response is not additive. One clean block is weak evidence here, and C8 was picked from several, so it needs an independent block before anything else. The block also carries `bengen` (C3 + C8b, without the suspect writer change) as the fallback.

**A choice that moves.** C8's fresh workers choose the string `u8` decoder more often (client copy 42% against about 10%). That choice is a coin toss on the reference too: 10% on the client copy, 32% on the server copy, 75% with `--heap 64`. Over 528 reference workers on Numbers it does not matter which wins: decoding 2.10 ms with string and 2.20 with the loop (heap 64: 3.03 and 3.05). Not a loss against the forced alternative.

**C8 block 2.** `stock0`, `stockA`, `allfre`, `bengen`; native Booleans and Numbers; 96 rounds; new seed. If `allfre` regresses, `bengen` goes forward, and if that regresses too, the family is closed. Evidence `c8-native-2.csv`.

**C8 result, block 2** (`c8-native-2.csv`, 768 workers).

| Workload | C8 `allfre` | `bengen` (C3 + C8b) | `stockA` |
| --- | ---: | ---: | ---: |
| native Booleans | **+4.3% [+1.7, +8.2]** | +1.8% [−2.1, +5.6] | −0.9% [−3.0, +3.4] |
| native Numbers | −0.8% [−4.4, +2.9] | −0.8% [−3.6, +0.7] | −1.2% [−3.5, +2.6] |

**Decision.** C8's clean first block did not hold, and C8a regressed alone, so the writer race stays as it is. **C8 and C8a are closed.** Reopen only if the writer race is shortened by a mechanism that is clean *alone* over two 96-round blocks. `bengen` goes forward as declared.

### C9 · The candidate in its finished form

| Field | Value |
| --- | --- |
| Parent | `bengen` |
| Change | The same measurement, written to ship (`final.py`, tree `fin1xx`): `Codecs.shortRace` holds the early rule and can be tested with scripted times, gives up at the first round that is close, contradictory or under 10 µs instead of finishing all four, and `timePair` takes its calls per pass. Boolean decode, the `u8` race, payloads, warm-ups, margins, the cache key and every result field are unchanged |
| Expected | 61 → about 46 ms interpreted and 24 → about 19 ms native at load. The 10 ms target is out of reach without shortening passes that closed C1, C2 and C8 |
| Deciding measurement | All 24 gate workloads, 24 rounds with `stockA`; a separate 96-round block on native Booleans and Entities; startup in 41 pairs; heap 64; then full gate runs in both orders |
| Stop if | *Regression* on any workload under C0's rule after its independent block |
| Evidence | `trees/fin1xx`, `c9-*` |

**C9 result, choices** (`c9-screen.csv`, 80 loads a mode, pinned). Interpreted choices identical on 80/80. Native choices identical except the coin-toss families: string `u8` decode 17/80 against 6/80, string map decode 5 against 0, lookup struct encode 3 against 0, byte-string struct decode 3 against 2. `stockA` and `stock0` differ by as much in C1's screen. Ratios stay inside the reference's p10–p90.

**C9 result, startup** (`c9-startup.csv`, 41 alternating pairs, pinned, module execution through the second receive, milliseconds, median [p10–p90]).

| Start | Reference | C9 | Saved |
| --- | ---: | ---: | ---: |
| interpreted, scalars | 53.9 [52.2–55.8] | 40.8 [39.1–50.8] | 24% |
| interpreted, all families | 54.2 [50.2–58.6] | 43.4 [37.4–54.3] | 20% |
| native, scalars | 21.1 [19.1–22.7] | 16.2 [14.2–18.6] | 23% |
| native, all families | 21.6 [18.4–23.8] | 16.7 [14.4–20.9] | 23% |

The longest step is the `require` in both. Registration and first use do not change. The p90 is nearer the reference because about one interpreted load in ten finds a close round and pays for the full Boolean encode race as well.

**C9 result, all 24 workloads** (`c9-all24.csv`, 24 rounds, 1,728 workers, pinned, bytes equal on every row). 23 workloads are clean: medians from −3.3% to +2.2%, where `stockA` spans −3.1% to +3.2%. **Native Booleans is not: +8.0% [+0.7, +12.6]**, `stockA` +0.4% [−4.6, +3.4], all of it in the decode half (+9.1%). Its prototype `bengen` read +1.8% over 96 rounds. The planned independent block of 96 rounds (`c9-native-2.csv`) decides by C0's rule. It is the last one for C9.

**C9 result, independent block** (`c9-native-2.csv`, 96 rounds, 576 workers). Native Booleans **+7.6% [+2.1, +9.2]**, 54 of 96 rounds over 5%, `stockA` +0.3% [−2.0, +4.9]. Native Entities +1.1% [+0.1, +3.0], `stockA` −0.1%.

**C9 decision: regression in two independent blocks. Not promoted.** `src/` keeps the eager reference. The candidate stays in `trees/fin1xx` with its generator `final.py`. Its gate and Studio runs were not made, because it had already failed. For whoever weighs the trade, one planned check remains: C9 with 64 MB held (`c9-heap64.csv`).

### G1 · The gate against itself, pinned

`DESIGN.md` reports that the gate failed half its runs, and once on the original against its own copy, all with drivers that never pinned. Question: does it pass an identical pair now? `throughput.luau` from the snapshot, unmodified, run from each tree's own root (`stock0` as baseline, `stockA` as candidate), compared by the original `compare.luau` at 5%, once in each order. `src/` is unchanged, so this is also this task's own gate. Evidence `g1-*`.

### U5 · The one-based lookup with the compatibility break fixed

| Field | Value |
| --- | --- |
| Parent | U4 |
| Blocker | U4 made automatic mode refuse `"65"` in native code, where the reference takes it. `tools/tests/u8_text.spec.luau` and `probes.spec.luau` now hold the reference to that, so U4 as built fails |
| Change | When the lookup was chosen *automatically* and refuses an array, the array goes to the `string.char` writer before the clamping loop, which is exactly `"char"`'s own path, so acceptance and bytes match it by construction. `U8EncodeMode = "lut"` still refuses text. Otherwise U4: tables keyed `v + 1`, a type guard before the index, and the probe's sample drawn from the generator's upper bits |
| Deciding measurements | Both specs; `benchmarks/u8_inputs.luau` (new: eight inputs, seven lengths, separate seeds) on the reference and on U5; then fresh native Numbers and Booleans, 96 rounds |
| Stop if | Any compatibility difference from the reference, any validation input where the automatic choice is over 5% slower than the reference's, or *regression* on Booleans |
| Limit set now | Native execution cannot be confirmed in this Studio (`--!native` measures 1.00×), and the choice only changes in native code. Even a clean result is therefore recorded as ready for a Roblox check, not promoted |
| Evidence | `trees/u8o1bx`, `u5-*` |

**C9 with 64 MB held** (`c9-heap64.csv`, 48 rounds). Native Booleans +0.9% [−0.7, +2.7] (`stockA` 0.0%), native Numbers −1.5% [−2.8, +1.6] (`stockA` −2.3%). As with C1 (C6), the cost exists only in the default small process. The candidate is still rejected: the gate runs at the default heap and is not to be changed for this.

**G1 result** (`g1a-*`, `g1b-*`). `compare.luau --threshold 5 --fail-on-regression` **exits 0 in both orders**, nothing slower by 5%. It is not silent: five rows read 5.7–6.1% *faster* on identical code (native Booleans and Strings in both runs, Entities in one), so a 5% verdict on those three can still be noise. A full run takes 3.7 minutes pinned.

### G2 · Was the restored tree's failing gate also the missing pin?

| Field | Value |
| --- | --- |
| Question | `DESIGN.md` leaves the gate open: the restored eager tree failed three of six runs against the original (`build/perf-fix-882ff586/lab/before`), on different workloads each time, and those runs came from `gate.py`, whose pin failed silently |
| Why repeat | The instrument changed. Same two source trees, same gate, really pinned |
| Plan, fixed now | One gate run in each order with the original as baseline, then 48 paired rounds of the three workloads that recurred (native Booleans, Entities, Numbers). Reported as they come out; no third run |
| Evidence | `trees/orig00`, `g2*` |

**G2 result, the gate.** It split. Original as baseline, original first: **exit 0**, nothing slower by 5%. Reverse order: **exit 1**, one row, *interpreted* Booleans +5.83% (p10 −1.1%, p90 +16.2%). That workload is not one of the three that failed before. Nothing native failed in either order. The failure stands and the gate is not run a third time.

**G2 result, paired** (`g2-paired.csv`, 48 rounds, 432 workers, against the original). None of the three old failures is there once the workers are pinned.

| Workload | Current tree | Identical copy of it |
| --- | ---: | ---: |
| native Booleans | −4.3% [−9.3, +4.8] | −6.4% [−9.9, +4.2] |
| native Entities | −1.8% [−3.9, +2.4] | −1.2% [−4.7, +0.6] |
| native Numbers | −1.5% [−6.3, +3.2] | −2.4% [−5.2, +2.5] |

### G3 · Is the interpreted Booleans row from G2 real?

Paired workers, as P6 asks of a failed row; not another gate run. `orig00`, an identical copy `origA`, and `stock0`; interpreted Booleans; 48 rounds; one block. Fixed now: if `stock0` is at +3% or more with an interval that excludes 0 and `origA` is not, the restored tree has a real interpreted cost that predates this task, and it is reported as open. Evidence `g3-paired.csv`.

**G3 result** (144 workers). `stock0` +3.0% [−3.6, +6.5], `origA` −0.9% [−3.8, +1.9]. The interval includes 0, so the rule does not call it real, and the median is not small enough to call it clean. **Inconclusive, left open.** It concerns changes made before this task (`Queue`, `Protocol`, `ReceiveModes`, `Dynamic`); the codecs and the probes are the same file in both trees.

**U5 result, writers** (`benchmarks/u8_inputs.luau`, first run of that script; `u5-*.csv`). Automatic mode picks the lookup on 20/20 native loads and `string.char` on 20/20 interpreted ones (there a 512-byte array takes three to four times the frame with the lookup). Native frame time against `string.char`, validation seeds: at 7 to 9 elements −19% to +2%, at 1,000 elements −26% to −9%. Around one packed slice it is not established: medians run from −21% to +11%, most intervals cross 0, and **two cells are over the limit: uniform at 512, +10.3% [−8.7, +19.0], and alternating 0 and 255 at 512, +11.0% [−11.3, +21.0]**. The training seeds read −7.9% and −4.7% for the same two cells. Enqueue time alone favours the lookup in both (−8%, −13%). The reference's own lookup, with zero reading as missing, is the one that loses badly: up to +69% on arrays with many zeros (training seeds).

**U5 result, fresh workers** (`u5-native.csv`, 96 rounds, 576 workers). Native Numbers **−13.5% [−15.4, −10.4]** (`stockA` +2.0% [−0.8, +5.3]), encoding −27%. Native Booleans +1.2% [−3.0, +5.8] (`stockA` +0.8%): neither clean evidence of a cost nor of none.

**U5 decision: stopped by its own rule, not promoted.** The limit was any validation input over 5% slower, and two are. Their intervals are wide enough that this is probably noise, but that was not the rule, and rerunning those cells until they pass would be the thing this log forbids. It is still the best lead here. Reopen with (1) a steadier measurement at 511 to 513 elements, fixed in advance and wide enough to resolve 5% (about ±15% now), and (2) a Roblox runtime that really executes native code, because the choice changes nowhere else.

### Closing state, 12 December 2026

| Check | Result |
| --- | --- |
| `src/` against the snapshot from the start | identical |
| `lune run tools/verify.luau` | exit 0: source and minified specs, types, tools and both models |
| Gate, current `src/` against itself (G1) | exit 0, exit 0 |
| Gate, against the original tree (G2) | exit 0, **exit 1** (interpreted Booleans +5.83%); paired +3.0% [−3.6, +6.5], open (G3) |
| Studio, Roblox native code, physical devices | **not run**. No candidate qualified, and `--!native` measured 1.00× in this Studio |

**What is worth trying next, in order.**

1. U5 on a Roblox runtime that executes native code, and a measurement of 511 to 513 elements that resolves 5%. Its gain is in the steady state, so it does not depend on the load-time problem.
2. G3 with more rounds, fixed in advance, and if it is real, one of `Queue`, `Protocol`, `ReceiveModes` and `Dynamic` reverted at a time.
3. Calibration again only with a new mechanism: an explanation of the slower state that predicts C8a and C9, or evidence from a live game that the state does not occur there. Another mix of shorter passes is not new.

**Files** under `build/calibration-impl-4cb9df5e/`: `snapshot/` and `trees/` (sources, built by `mk.py`, `more.py`, `final.py`, `u5.py`), `workers.py` (paired fresh workers; refuses to run unpinned), `report.py`, `screen.luau` and `screenrep.py` (choices and load time), `long.py` (D1), `gate.py`, `u5rep.py`, `seq2.sh` (the exact G2 and U5 commands), and one CSV or log per result named above.

### U5a and U5b · Recheck the two 512-byte failures, 12 December 2026

The U5 decision above stands. Its two flagged rows came from `u5rep.py` comparing **forced** lookup and `string.char` inside `u8o1bx`, with the decoder fixed. The stop rule asks about **automatic** selection against the reference. These follow-ups separate those questions using the archived trees unchanged. All 17 runtime files in the current checkout match the study snapshot, `stock0` and `stockA`.

Both plans were written to disk before their respective runs. Each uses 12 fresh Lune processes with native code generation, 48 paired rounds per process, 250 calls per frame, all eight existing validation patterns and lengths 511, 512 and 513. Each process cycles all six orders of the three sides. Each length order occurs twice across processes. The Windows launcher restricted the job to `0x5555` and each driver checked its affinity before and after every block. There are 576 paired rounds per cell but only 12 process medians. Report the median of those medians of paired frame-time changes. Brackets are the third and tenth ordered process medians, a pointwise 96.1% sign interval assuming independent processes with a common median. Negative means faster. This is a focused check of the same data, with no new validation seeds.

**U5a, forced writers.** Keep the original harness, balance length order and use the larger sample to check whether the two losses persist. Uniform 512 went from +10.3% to **−5.8% [−7.3, −2.6]**. Alternating 0 and 255 went from +11.0% to **−4.4% [−7.9, +1.7]**. No process median exceeded +5% in any of the 24 cases. The candidate chose lookup in 240/240 separate native probes. This measures the writers with loop decoding. It cannot qualify the automatic setting.

**U5b, defaults.** Compare `u8o1bx` against `stock0` with an identical `stockA` control in the same process. Leave both `FastPathMode` and `U8EncodeMode` on auto and retain every probe choice. Balance tree setup order as well. Keep the payload generation, packet checks and timing boundaries from U5a. Flag a median above +5%, mark an upper bound at or above +5% unresolved, and report control warnings separately. The two primary cases are uniform and alternating at 512. Retain all 22 neighboring or additional cases.

Evidence under `build/u5-review-70d92c0e/` includes the frozen plans (`plan.txt`, `auto/design.txt`), drivers (`check.py`, `defaults.py`), analyses (`audit.py`, `analyze_defaults.py`), pinned manifests, logs, per-round CSVs and summaries (`summary.csv`, `auto/summary.csv`). `prior.csv` independently recomputes the saved C9, U5, G2 and G3 paired medians and checks bytes across sides.

**U5b result.** Over 12 processes the reference and identical control picked `char` 12/12 each, and U5 picked `lut` 12/12. String decode was selected 5/12, 5/12 and 4/12 respectively. All processes completed the packet and delivery checks. At 512 bytes, uniform was **−2.5% [−7.4, +0.2]** versus the control's −1.5% [−3.5, +1.1]. Alternating was **−3.2% [−7.7, −0.2]** versus the control's −1.9% [−3.8, +3.5]. Neither original loss repeated. The uniform interval includes zero.

Across all 24 cases the candidate had 23 lower frame medians and 15 intervals wholly below zero. The only higher median was three zeros then one byte at 512 (+2.0% [−1.7, +4.1]). Every candidate upper endpoint was below +5%. **Six control intervals still reached +5%** and none of the control intervals excluded zero. Those six noise warnings cover half zeros at 511, three zeros then one byte at 511 and 512, sparse at 512, alternating at 513 and the probe sample at 512. These are pointwise intervals on related inputs, not a simultaneous guarantee across the suite.

**Decision.** Keep C9 closed. U5 warrants checking on Roblox with native execution verified. Compare the unchanged reference and candidate in automatic mode there, include an identical control and keep the full gate and compatibility checks. The 511–513 Lune results above address the original uncertainty in that range. Repeating the same forced test adds little. This follow-up did not run Studio, physical devices, or the full gate, and made no runtime change.

### U5c · Mixed versions share the first writer decision, 12 December 2026

**Question.** Can U5 and stock both run their own automatic selection when required in one Roblox VM? U5b ran under Lune's benchmark loader, where the Roblox cache is inactive. This check isolates the cache path. It uses the real stock and archived U5 modules, the test harness loader, a simulated DataModel, one shared table and a scripted clock to make each first writer choice deterministic. Count clock reads and compare table identity, acceptance and bytes. There is no timing result here.

**Reproduction.** With independent stores, the scripted stock choice was `char` and U5's was `lut`. Both accepted `"65"` as byte 65 in slots 3 and 10 of a ten-byte array. In either shared load order the second tree made zero probe clock reads and returned the first tree's result table. Stock first made U5 choose `char`. U5 first made stock choose its older `lut`, which rejected the same input at both positions. Both use `shared.__CelerLoadProbe1`. Same-version reuse is intentional. Reusing results across these implementations can hide the change or affect the older copy's behavior. This is a deterministic demonstration of a possible ordering, not an estimate of its frequency on Roblox.

**Other checks.** Automatic U5 with a scripted loop win still rejects text. The existing majority test can miss that distinction. A separate sweep compared stock automatic char against U5 automatic lookup and the three matching explicit modes. Across 6,720 comparisons including repeated positions, fractional and invalid elements, and short buffers, there were no differences in success, returned offset and full buffer on success, or broad error category on failure. This sweep did not compare exact error messages, post-failure bytes, or real native execution.

**Decision.** Separate the probe versions before testing U5 in a shared VM. Test both mixed orders and preserve same-version reuse. The live Studio harness currently loads Before first on both sides and has no timed typed `{ Data.NumberU8 }` broadcast. The existing fresh Play case uses a simulated transport. Retain U5a and U5b as local evidence only. Scripts and copies for this check are in `build/u5-handoff-c90c871e/` (`repro.luau`, `check-inputs.luau`, `Loader.luau`, `stock/`, `u5/`). Run from there with `powershell -NoProfile -ExecutionPolicy Bypass -File ../../benchmarks/pinned.ps1 lune run repro.luau` and the same command for `check-inputs.luau`. Neither script measures time.

## U5 qualification, 12 December 2026 (`build/u5-qualify-2b3a7038/`)

**Trees, shared by U5d, U5e and U5f.** `mk.py` copies the working tree (126 files, tracked and untracked, `52ecaab` plus uncommitted work; `status-start.txt`, `diff-start.patch`, `snapshot.sha256`) to `trees/refA00` (reference A), `trees/refA01` (A′, identical) and `trees/candB0` (B). `src/` hash of A and A′ `062d6afa…9393`, with `Codecs/init.luau` `e94d2c73…6778` and `Codecs/Collections.luau` `422a0e76…4e1c`, the same bytes as `stock0`. B starts as A with the archived U5 hunks in those two files (`u5-archived.patch`, `src/` `af89e0ce…cf3a`, identical to `u8o1bx`). Lune 0.10.4, Darklua 0.19.0, Argon 2.0.29, luau-lsp 1.70.1, Rojo 7.6.1, i7-12700F, Studio 0.750.0.7502041.

### U5d · Separate cache versions and prove compatibility

| Field | Value |
| --- | --- |
| Parent | B as archived (`af89e0ce…cf3a`), against A |
| Hypothesis | The only things between U5 and full compatibility are the shared probe key (U5c) and specs written for the old rule. A probe key of its own makes the two versions independent in either load order, and the `string.char` retry already gives automatic lookup the reference's acceptance and bytes |
| Changed variable | `PROBE_KEY` in B, then its specs and comments. Writers, sample, races, margins and decoder stay as archived |
| Order | 1. reproduce U5c with the real trees; 2. new specs on B *before* the fix, which must fail; 3. fix; 4. the same specs, then the byte and error comparison against A, interpreted and native, source and minified; 5. `tools/verify.luau` from B's own root |
| Sample size | Deterministic: scripted clocks or a fixed probe answer, every selection. No timing |
| Pass | Both load orders independent; one version still times once and shares one frozen answer; old entries untouched; no difference from A's automatic `char` in acceptance, end offset, accepted bytes or error; explicit `lut` and `loop` still refuse `"65"`; focused specs and `verify.luau` exit 0 |
| Stop | Any difference that needs more than this scope to fix |
| Evidence | `u5d/`, `trees/candB0` |

**U5d result.** Pass. B is now `src/` `9ba195ce…452d` (`Codecs/init.luau` `c4f11049…e910`, `Codecs/Collections.luau` `5a6e5d3e…1dae`; `u5d/candidate-src.patch`). Nothing was timed.

- *Reproduced first* (`u5d/u5c-rerun.txt`, `u5d/mixed-before.txt`). With the real A and archived U5 in one simulated VM, 0 of 18 ordered pairs of scripted choices are independent; U5 first with `lut` makes A refuse `"65"`.
- *The new specs fail before the fix* (`u5d/before-fix.txt`: "version 1 chose char first: this version timed nothing") and fail on A (`u5d/teeth.txt`), so they test something.
- *Fix*: `PROBE_KEY = "__CelerLoadProbe3"`. Not 2, which the withdrawn lazy probes used with other fields. Validation of an entry is unchanged. After it 18 of 18 pairs are independent in both orders, each version reads the clock 302 times once, a later copy of the same version reads it 0 times and gets the same frozen table, and the other version's entry is not touched (`u5d/mixed-after.txt`). Cost: a VM that holds both versions times the probes twice.
- *Correction to U5c's premise*: the last commit and the releases have no probe cache. Key 1 exists only in the uncommitted tree and copies of it, so no released version can collide.
- *Text rule, every choice scripted*: automatic `char` and `lut` take `"65"` in a packed group, the tail and a later slice with `char`'s bytes; explicit `lut` and `loop` refuse it; `U8EncodeMode` beats `FastPathMode`, which beats the probe. **Left as it was: where the plain loop wins the race, automatic mode refuses text.** `probes.spec` section 6, new `tests/Spec/u8_writers.spec.luau`, rewritten `tools/tests/u8_text.spec.luau` (native too). No assertion rests on lucky picks any more; the old majority check stays as an extra.
- *Bytes and errors*. Against an oracle that uses none of Celer's codecs: 44,304 encodings a run, 13 lengths from 0 to 8,192, interpreted and native, source and minified, including undersized buffers, offsets, cross-decoding, limits, and a queue that grows around retried and refused arrays. Against A directly (`u5d/differential.txt`): 8 pairs of settings × 4,636 cases × 4 builds, **no difference** in success, end offset, buffer on success or exact error text. After a *refusal* the bytes past the message's start can differ (539 of 3,837 cases for automatic `lut` against `char`); they are never committed, and the queue test shows the next message intact.
- *A stale comment in the archive* said the tables were keyed by the byte. Corrected in B, with no change to the code.
- `lune run tools/verify.luau` in `trees/candB0`: exit 0, source and minified (`u5d/verify-1.txt`).
- *Not covered*: what a refused array costs. An array with a value out of range is now tried by three writers instead of two.

### U5e · Establish what Roblox actually runs

**Setup check, made before this plan was written** (`u5e/native/`). It decides what the plan can ask. A second Studio, opened on a place of its own through `pinned.ps1` (mask read back as `0x5555`; the Studio that was already open was not used), ran hot `--!native` work. `ScriptProfilerService` works from Studio's MCP server and gives `Functions[].Flags`.

| Server | `--!native` against the same code without it | Script Profiler, hot function |
| --- | ---: | --- |
| Play, module and server Script | 1.00×, 0.99×, 1.02× | 4.03 s of samples, `Flags` 0 for the Script, its `@native` function and the module: **interpreted** (`play-server-profile.json`) |
| Run mode | 0.99× | not profiled |
| Multiplayer test, a server process of its own (pinned too) | 1.01× | not profiled |

So this is not missing evidence but evidence of absence: **no server this Studio can start runs native code**, with no breakpoint set in the place. The public settings for the PC Studio application carry `FFlagLuauCodegen=False` (`flags.txt`), which would explain it; they say the same for Android, so this is not proof. Changing it would mean editing Studio's global settings, which is out of bounds, and a real Roblox server would mean publishing.

| Field | Value |
| --- | --- |
| Parents | A `062d6afa…9393`, A′ the same bytes, B `9ba195ce…452d` |
| Question left | On Roblox as it runs here (interpreted): what does each side choose, is every array delivered, and does B cost anything? The native gain cannot be measured here, and nothing below may be read as if it were |
| Changed variable | The source tree. One tree per fresh Play session, loaded by server and client, both modes on auto |
| Harness | New `tools/studio/u8_fresh.py` with `paired/U8.server.luau`, `U8.client.luau`, `U8Values.luau` in B. A place with all three trees (`Before`, `Again`, `After`), of which a session requires one. Per session: simulated frames (250 calls) and a real reliable server-to-client `{ D.NumberU8 }` event, 32 calls every fourth heartbeat, enqueue and flush timed apart on the server. The client checks every sequence number, length and byte after each cell, outside the timing |
| Cells | 1,000 bytes: the gate's Numbers generator, uniform, mixed rows, one in twenty, three zeros then a byte. 511, 512, 513 bytes: uniform, alternating 0 and 255. Both 512-byte slices change on every call |
| Order and size | 12 blocks of A, A′, B, every setup order twice, 36 sessions. The estimate is the median over blocks of the ratio of session medians, with the third and tenth of the twelve as a 96% interval |
| A session counts if | Its own id, place, tree and source hash come back, the probe cache was empty before loading, both picks are logged, every cell completes with no loss, duplicate, reordering or wrong byte, and Studio's affinity is the pinned mask before and after. Otherwise the run stops |
| Reading, fixed now | Correctness must hold in all 36. *Loss* if a B median is at least +5% and its interval excludes 0 while A′ does not; intervals past +5% are unresolved |
| Profiling | A separate session for A and for B at 10 kHz, matching the hot function's source and line. Not timed |
| Evidence | `u5e/` |

**U5e result.** 36 of 36 sessions counted (`u5e/run1/`, `run1.txt`; place `CelerU8-*.rbxl` and source hashes in `meta.json`). Studio on `0x5555` before and after each.

*Before it, shakedowns that are not counted and are kept:* `smoke2` (the MCP console returns only its last 16 KB, so results were cut), `smoke3` (`game.Name` is "Game" during Play, so the place check failed), `smoke4` (one whole block, clean). With `--fault byte|lost|twice` the run stops each time (`faults.txt`), so the delivery check can fail.

- *Choices, from the sessions themselves.* A, A′ and B all chose `char` with string decoding on the server and `char` on the client, 12 of 12 each. **On interpreted Roblox the candidate selects the same writer as the reference, so there is no gain to find here.**
- *Delivery.* 9,856 arrays a session, 354,816 in all, through a real reliable remote: none lost, doubled, out of order or changed. `"65"` was taken and arrived as 65 in the group of eight and in the tail on every side.
- *Cache.* No probe answers before loading; one key after it. Load 54.9, 54.0 and 54.6 ms.
- *Profile* (`profile-auto.txt`, `profile-lut.txt`, raw JSON in `faults/`; server, 10 s at 10 kHz, matched by source and line). Hot on auto: `writeChars`, 3.17 s in A and 3.22 s in B. With `lut` forced: `writeLut`, 5.32 s and 6.33 s. **All `Flags` 0: interpreted.** No native execution of either version was seen on any server.
- *Times* (change against A, median of 12 blocks [96% interval]). Simulated Numbers frame: B −3.1% [−4.9, −0.7], A′ −3.7% [−8.6, +6.8]. The other ten simulated frames: B −1.5% to +3.5%, every interval across 0. Real enqueue: B −1.7% to +5.0%, A′ −0.4% to +4.3%.
- **One row is a loss by the rule fixed above:** the flush of real Numbers sends, +8.6% [+3.2, +23.6], A′ +4.1% [−16.2, +26.5]. It is 2.6 µs on 30 µs, in code that is the same in both trees after the same writer, and one of 66 rows read at 96% each, so chance or layout is likelier than a cost. That is an argument, not a measurement: the row stands as flagged. Two more B rows sit wholly above 0 (uniform 511 enqueue +0.7%, alternating 513 flush +4.5%).
- **Resolution is poor.** 61 of 66 intervals for B reach +5%, and so do 60 of 66 for the identical control. This run shows correct delivery and equal choices. It can neither show nor rule out a 5% cost on interpreted Roblox, and it says nothing about native code, network latency or FPS.
- *Missing:* a Roblox server with verified native execution. The harness is ready for a *Studio* whose server runs native code (`u8_fresh.py profile`, then `run`). It drives sessions through Studio, so a live Roblox server would first need another way to start it and collect its output. (Corrected while writing U5f; this line first said nothing else was missing.)

### U5f · Qualify the exact candidate under the existing gate

*Written while U5e was running and before any timing here.*

| Field | Value |
| --- | --- |
| Parents | A `062d6afa…9393` (`refA00`), A′ the same bytes (`refA01`), B `9ba195ce…452d` (`candB0`). B differs from the archived `u8o1bx` by its cache key and comments only |
| Hypothesis | The archived gain on native Numbers (−13.5%) repeats with the exact candidate, with no regression elsewhere under C0's rule, and the gate passes in both orders |
| Changed variable | The two codec files |
| Instruments | `u5f/workers.py`, `pin.py`, `report.py`: the archived drivers with other paths. `benchmarks/worker.luau` is today's `throughput.luau` plus the archived heap readings (before the first clock read and after the last) and a line of choices at the end. Gate files are byte-identical in A and B |
| 1. Fresh workers | Native Numbers, Booleans, Entities; A, A′, B; every order equally often; 48 rounds, seed 2601, then an independent 48, seed 2602 |
| 2. Wider | All 24 workloads, 24 rounds, seed 2603. Interpreted Numbers, 48 rounds, seed 2604. A row at +3% or more whose interval excludes 0 gets one independent block of 48, seed 2606, and C0's rule decides |
| 3. Diagnosis only | The three native workloads with 64 MB held, 48 rounds, seed 2605 |
| 4. Startup | `startup.luau` A to B and A to A′, 41 pairs. `u5f/requires.luau`: a first, a repeated and a mixed-version require with the probe cache active, 40 rounds |
| 5. Refused arrays (gap left by U5d) | `u5f/refused.luau`: encode time of arrays with one text byte or one value out of range, first or last; lengths 8, 100, 1,000; settings on auto; six processes, 36 rounds. Reported as a cost on rare input, with no threshold |
| 6. Gate | The task's own loop, both orders, `CELER_PINNED` unset, A as baseline, 5%. Two runs and no third, whatever they say |
| Pass | Both exits 0. Numbers faster in both blocks with intervals that exclude 0 while A′'s does not exclude it on the same side. No *regression* by C0's rule, and no row left at +3% or more with an interval that excludes 0 |
| Evidence | `u5f/` |

*Steps 1 to 5 finished with both source hashes unchanged. Written before the confirmation block and before the gate.* B against A, median paired frame time with a 95% bootstrap interval:

| Row | B | A′ (same bytes as A) | By C0's rule |
| --- | ---: | ---: | --- |
| Native Numbers, block 1 | −12.0% [−15.3, −9.7] | +0.7% [−2.4, +2.2] | gain |
| Native Numbers, block 2 | −16.0% [−18.1, −13.1] | +0.5% [−1.0, +2.6] | gain repeats |
| Native Entities, block 1 | +0.3% [−1.1, +2.0] | −1.4% [−2.6, +0.4] | |
| Native Entities, block 2 | **+3.7% [+2.1, +5.8]** | +0.3% [−1.1, +2.6] | one block of two: *inconclusive* |
| Native Booleans, block 1 | +1.5% [−1.6, +5.0] | −3.8% [−6.1, +2.2] | |
| Native Booleans, block 2 | **+3.8% [−1.5, +13.9]** | +2.0% [−2.0, +8.5] | *inconclusive* |
| Native Entities (AoS), 24 rounds | +2.95% [+0.8, +5.8] | −0.7% [−2.2, +1.7] | see below |
| Interpreted Numbers, 48 rounds | −1.7% [−2.6, −0.2] | | no loss |

- B chose `lut` in every native worker, A and A′ `char`; all sides chose `char` interpreted. Bytes per message were equal everywhere. Numbers enqueue alone fell 28.0% and 29.5%.
- Other rows of the 24 whose interval lies above 0: native Strings +1.0%, native Entities (view+get) +0.9%, native Entities +0.8%. None reaches +3%.
- With 64 MB held: Numbers −9.3% [−10.3, −8.5], Booleans 0.0%, Entities −2.5% [−4.4, +0.5]. Diagnosis only. It places the Booleans and Entities shifts with the nearly-empty-process effect of C1 and C9, and does not excuse them.
- *Startup:* total A to B went 53.0 to 54.1 ms (scalars) and 53.5 to 55.3 ms (all families) interpreted, 20.2 to 19.1 and 22.0 to 19.8 ms native. A to A′ moved at most 0.6 ms. So the interpreter pays about 1 to 2 ms more and native saves 1 to 2 ms.
- *Mixed versions:* with A loaded first, B's require costs a full first load (53.0 against 52.5 ms interpreted, 17.1 against 17.1 native), as the new cache key intends. A repeat of the same version still costs 0.6 and 0.2 ms.
- *Refused arrays cost more on native code, and this was not known before.* B tries the table, fails and retries. Encode time per array, one bad element:

| Native, automatic | A | B adds |
| --- | ---: | ---: |
| 8 elements, a text byte first / last | 0.22 / 0.28 µs | +2.8 / +2.8 µs (about 14× / 11×) |
| 100 elements, a text byte first / last | 0.59 / 0.68 µs | +2.8 / +3.3 µs |
| 1,000 elements, a text byte first / last | 5.7 / 5.8 µs | +3.0 / +6.9 µs (+52% / +120%) |
| 8 to 1,000 elements, a 300 | 3.2 to 17.8 µs | +3.1 to +7.0 µs (+25% to +97%) |

  Interpreted, the change is within ±2% (plain arrays of 8: +2.9%, 0.01 µs). A game that sends numeric text in small `u8` arrays would lose far more than it gains. The plan set no threshold for this, so it is a stated cost and not a failure.
- *Confirmation block for Entities (AoS).* The unrounded median is +2.953%, so the preset +3% trigger is **not** met. The block is run anyway, once, as a departure in the cautious direction: it can add a reason against B and cannot remove one.

**U5f, the AoS block and the gate** (`aos-confirm.csv`, `gate/`, `last.log`; hashes equal before, between and after).

- *Native Entities (AoS)*, 48 rounds: B +2.4% [−0.8, +4.5], A′ −0.7% [−2.8, +1.9]. Not a regression by C0's rule.
- *Gate:* **exit 0 in both orders**, nothing slower by 5%. Native Numbers −17.7% (AB) and −14.7% (BA). Two other rows read more than 5% faster in BA only (interpreted Booleans, native Entities (columns)), in code B does not change: noise, as in G1. Two runs, no third.
- *The same small shift shows in the gate.* Native Entities +3.0% and +1.5%, native Entities (AoS) +3.0% and +1.5%. Every estimate of those two rows in U5f is above 0, from +0.3% to +3.7%, at the default heap. A cost of 1 to 3% in a nearly empty process is likelier than none. The gate at 5% cannot see it.

**U5f result: not passed.** The gate and the Numbers gain pass. The last pass condition does not: native Entities stands at +3.7% [+2.1, +5.8] in one of its two blocks, and Booleans is not clean. By C0 such a row is parked, not rerun.

### U5 decision, 12 December 2026 (`build/u5-qualify-2b3a7038/`)

**Not adopted. `src/` is still `062d6afa…9393`.** The calibration and the thresholds are untouched.

| Condition for adopting | Result |
| --- | --- |
| Correctness and verification | pass: U5d, and `lune run tools/verify.luau` exit 0 on the final tree (`u5f/verify-final.txt`) |
| Gate in both orders | pass: exit 0, exit 0 |
| Numbers gain repeats | pass, Lune native only: −12.0%, −16.0% |
| No C0 regression and no unresolved material loss | no regression; **unresolved**: native Entities and Booleans, and the flush row of U5e |
| Verified native Roblox tests support the gain | **not met**: every server tried here interprets, and there B picks the same writer as A |

What each kind of evidence covers:

- *Lune*: the gain, the gate, startup, and the cost of refused arrays.
- *Simulated Studio frames*: no useful difference, interpreted.
- *Real remotes in Studio*: 354,816 arrays delivered correctly, interpreted.
- *A live Roblox server, native Roblox code, physical devices*: nothing.

**What is kept.** `candidate/u5-candidate.patch` (SHA-256 `bc6f04be…cca`) holds the two codec files, the specs, the Studio harness and the `API.md` text. It applies to A with `git apply -p1`. `candidate/files/` has the 13 files byte for byte, with `files.sha256`, because line endings after `git apply` depend on the git settings. `candidate/instrument-worker.luau` is the timing worker, not part of the patch. Since the gate only `API.md` and `pinned.spec.luau` changed, not `src/`.

**Reopen when** a Studio whose server runs native code is available (`native` well above 1 in every session and `Flags` bit 0 set on the writer). Then, in this order:

1. `python tools/studio/u8_fresh.py profile`, then `run --blocks 12`, from a tree with the patch. If B does not pick `lut` there, or real or simulated Numbers do not gain, close U5.
2. If it gains, one block for native Entities and Booleans, sized in advance to resolve 3%. The U5f blocks count as already seen.
3. Decide about refused arrays: small arrays with numeric text cost about 3 µs more each.

More Lune runs of the same comparison cannot change this decision.
