# Celer Dict experiment log

Attempts to make ordinary `{ [Data.String] = Data.NumberU8 }` maps faster in interpreted Luau. Same rules as [the calibration log](CALIBRATION_EXPERIMENTS.md): read this before a new experiment, give a different idea a new ID, write the plan before the run and the outcome straight after it, and keep failures. Nothing is rerun until it passes. C0's rules for a *regression* (at least +3% with an interval above 0 in two independent blocks, and not in the control) apply.

Closed before this study, not repeated: 64-pair unpacking, 512-slot decode templates, separate key and value columns, `string.pack` in chunks of 40 ([DESIGN.md](DESIGN.md), "Codec polish, load-probe hardening, and rejected experiments"). U5 is separate and untouched.

**Trees.** `build/dict-f42db1bc/mk.py` copied the working tree (127 files, tracked and untracked, `52ecaab` plus uncommitted work; `snapshot.sha256`, `status-start.txt`, `diff-start.patch`) to `trees/refA00` (A), `trees/refA01` (A′, identical) and one tree per candidate. `src/` of A and A′ is `062d6afa…9393`, the same bytes as U5f's reference, with `Codecs/Collections.luau` `422a0e76…4e1c` and `Codecs/init.luau` `e94d2c73…6778`. Lune 0.10.4, Darklua 0.19.0, Argon 2.0.29, luau-lsp 1.70.1, Rojo 7.6.1, Studio 0.750.0.7502041, i7-12700F, Windows 11. Below, paths are under `build/dict-f42db1bc/`.

**Side workloads.** `lab/maps.luau`, started in fresh processes by `lab/run.py` (refuses to run unless `pinned.ps1`'s mask reads back, before and after). The map changes before every send, outside the timers, also when the same table is sent again. The first and last frame check every key and value, that each result is a table of its own, and that the data really changed. Seeds: `design` to choose, `validation` to report, `confirm` for the frozen candidate only. `gate-200` is the gate's unchanged map, a control.

*Later the same day D1's successor, D3, was built and also not adopted: see [D3 decision](#d3-decision-12-december-2026). The verdict below is the first study's, unchanged. The M-series at the end explains the A/R difference found on the way: see [M decision](#m-decision-12-december-2026-buildmixed-traffic-3f7a1c).*

## Verdict, 12 December 2026

**Nothing adopted. `src/` is unchanged, and neither gate was run, because no candidate reached them.**

| ID | Idea | Ordinary interpreted 200-key frame | Verdict |
| --- | --- | ---: | --- |
| D1 | Remember the encoded keys of maps sent again | **−30.1% and −28.4%**, two blocks; Studio −29.5% | **Rejected**: native Booleans +6.0% [+2.4, +8.4] under the default heap, through garbage collection timing alone |
| D2 | Clamp an out-of-range number inside the loop | +2.1% [+1.2, +3.2] | **Rejected**: −7% to −46% only on maps with out-of-range values, paid for by all others |
| – | Write the length and the value before it as one `u16` | about −2.5% of encoding in a model | Closed: too small |
| – | Native `newkeys-8` with D1 | | Inconclusive: +3.0% and +1.9%, intervals with 0 in them |

Patches, against A: `build/dict-f42db1bc/candidate/d1-map-layouts.patch` (source and spec) and `d2-clamp-in-loop.patch`.

**The one condition that reopens D1:** a module that is required and never called no longer slows the benchmark down. That is, 96 rounds of native Booleans put A with an idle module (`trees/padA`) under +3% of A. Then run the frozen patch through that same test once, and, if it passes, through both gates. Do not shrink or rearrange D1 until it happens to land on the fast collection cycle.

## D0 · Where does the time go?

| Field | Value |
| --- | --- |
| Parent | A `062d6afa…9393` |
| Question | Which part of an interpreted Dict frame is large enough that removing it saves 5% of the frame, on data that changes? |
| D0a | `lab/run.py d0/cases.csv refA00 ALL 6 --seeds design --frames 40 --seed 3101`: all 19 workloads, both modes, 6 fresh processes each |
| D0b | `lab/parts.luau`: the encode loop rebuilt in steps (walk; length and range checks; each write) and then the real codec, the queue, `FireServer`, flush and delivery, on changing 200-key maps, 60 rounds, rotating order, both modes, 5 processes. Differences between steps are the cost of a part |
| D0c | `lab/counts.luau`: encode attempts, buffer growth, seals and bytes retained for a cold codec and for sustained traffic. Not timed |
| Reading | No pass or fail. A mechanism is worth a trial only if the part it removes is at least 10% of the interpreted frame, since no trial removes all of its target |
| Evidence | `d0/` |

**D0 result.** 228 workers (`d0/cases.csv`), five processes a mode for the parts (`d0/parts.txt`), counts (`d0/counts.txt`). A first run of `parts.luau` failed on a script error and produced nothing.

The gate's split repeats today: `gate-200` interpreted is 10.54 ms, 6.02 of it sending. With values that change on every send it is the same (`stable-200` 10.68, 6.02), so A gains nothing from repeated data. What one frame of 250 maps of 200 keys spends, median of five processes, milliseconds:

| Part | Interpreted | Native |
| --- | ---: | ---: |
| Walk the table | 0.55 | 0.23 |
| `#key`, range check, offsets | 1.72 | 0.22 |
| Write the value byte | 0.79 | 0.01 |
| Write the length byte | 0.38 | 0.00 |
| `writestring` of the key | **2.40** | **1.30** |
| *The whole loop* | *5.85* | *1.75* |
| Codec's checks and `pcall` on top | 0.07 | 0.01 |
| Queue | 0.08 | 0.01 |
| `FireServer` | 0.06 | 0.03 |
| Flush | 0.05 | 0.05 |
| Decode: sized table, then unpack, then the assignments | 0.66 + 1.84 + 1.6 = 4.11 | 3.58 (loop) |
| Delivery around the decoder (dispatch, listener, collector) | 0.65 | 0.72 |

- The enqueue column *is* the codec here: queue and `FireServer` add 0.2 ms of 6.0. The "decode" column of the gate is not: 0.7 ms of it is flush and dispatch. `unpack` was timed on one repeated string, so it understates creating new keys.
- *Attempts.* A warm reliable queue encodes each map once. A cold one fails 11 of 261 times while its buffer doubles. At the default 64 KB packet, 7 of 257 attempts in a warm frame run out of room and are repeated (3%), one a packet.
- *Choices.* Loop encoding in all 228 workers, `string.unpack` decoding interpreted and the loop native, as in U5f.
- *Allocation.* The sender allocates nothing in a warm frame. About 2,010 KB a frame is the receiver's maps and packet strings.
- *Order.* New tables filled with the same keys in the same order walk in the same order (`rebuilt-200`: 100% of sends). Filled in another order they never did (`shuffled-200`: 0%), nor with 10% of the keys replaced (`turnover-200`: 0%).
- *Out-of-range values.* One in every map: 14.4 ms where it comes first and **20.3 ms where it comes last**, against 10.7. One map in ten: 11.7 ms (+10%). Native 7.1, 8.9 and 6.4 against 6.1. The map is walked once, refused, and walked again by the slower checked loop. Fractions inside the range cost nothing extra in the codec.

**Reading.** Work that depends only on the key (length, offset, length byte, `writestring`) is about 3.5 to 4 ms of 10.7, a third of the frame, and is repeated unchanged on every send of a map whose keys stay. That is D1. The only other part above the 10% line is the second walk for out-of-range numbers, which ordinary in-range maps never pay.

## D1 · Remember the key layout of a repeated map

| Field | Value |
| --- | --- |
| Parent | A `062d6afa…9393`, as `trees/candB1` |
| Hypothesis | For a map with the same keys in the same order as an earlier one, comparing each key with the remembered one (an array read and a pointer comparison) is much cheaper than `#`, two byte writes and `writestring`. Only value bytes are written, into a private copy of the encoded map, and a hit is one `buffer.copy` |
| Predicted effect | Enqueue from 6.0 to about 2.5 ms on `stable-200` and `rebuilt-200`, frame −30%. Nothing on new keys or new orders, at most +2% there |
| One change | `compileStringU8Map`'s plain loop. A complete hit means: no metatable, every key equal to the remembered one at the same place, every value a number in 0..255, and the same count. Anything else goes through the old code, from the start. Wire bytes are those of A for the same walk |
| Bounds | Built only for a map whose first key, count and size were seen before, so one-off maps never build. A fixed number of layouts a codec and one byte budget over all codecs. Rebuilding backs off when layouts do not get hit. No layout in the load probe's codecs |
| Screen first | D1a: the hit loop alone against A's loop in `lab/steps`, then the finished candidate on design seeds, 8 rounds: `stable-200 stable-32 stable-8 stable-3 rebuilt-200 turnover-200 turnover-32 newkeys-200 newkeys-8 shuffled-200 alternating-200 mixed gate-200`, both modes, sides A, A′, B |
| Stop if | The gain needs identical values; or any miss workload is over +3% with an interval above 0 in the screen and one redesign of the learning rule does not remove it; or retained memory exceeds the maps' own size per layout by more than five times |
| Evidence | `d1/`, `trees/candB1` |

**D1a, the hit loop alone** (`d1/hit.txt`, three processes a mode, values changing every call, bytes compared). Interpreted 23.4 → 10.9 µs at 200 keys, 3.87 → 1.79 at 32, 1.11 → 0.57 at 8, 0.49 → 0.32 at 3. Native 7.1 → 2.2, 1.12 → 0.43, 0.30 → 0.18, 0.15 → 0.12.

*Looked at in the same script and not taken further:* one `writeu16` for a value and the next key's length instead of two `writeu8`. 23.4 → 22.8 µs at 200 keys, nothing at 8, slower at 3. At best 1.5% of a frame. Closed as a trial of its own.

**D1, first build** (`src/` `9dbadf63…a670`). New module `Codecs/MapLayouts.luau`, used by `writeUsualMap`. Layouts are found by the map's first key, from 8 to 1,024 keys, at most 16 a codec and 128 KB for all codecs of a VM. A build is charged against hits ("credit"), and a codec whose maps do not repeat stops looking for 64 and then up to 1,024 maps. One smoke run a case (design seeds, 12 frames, not evidence) read −32% on `stable-200` and +10% enqueue on `newkeys-8`, because the codec still called the module while it slept. The second build (`src/` `3f468e57…e95c`) keeps that state in the codec and skips the calls. That was the one redesign the plan allows. The screen runs on it.

**D1 result, screen** (`d1/screen.csv`, `d1/screen.txt`, 624 workers, design seeds, bytes equal on every row). Median paired frame change against A [95% interval]; A′ stayed within −2.1% and +2.1%.

| Workload | Interpreted | Native |
| --- | ---: | ---: |
| same table, new values, 200 keys | **−29.1% [−29.7, −28.1]** | −19.8% [−21.5, −18.9] |
| same, 32 keys | −23.3% [−24.7, −22.1] | −14.5% [−15.3, −11.6] |
| same, 8 keys | −10.7% [−11.0, −9.7] | −3.0% [−5.0, −1.0] |
| same, 3 keys (never remembered) | +0.3% [−0.2, +1.4] | +0.3% [−1.2, +2.9] |
| new tables, same keys and insertion order | −30.0% [−30.5, −28.5] | −24.5% [−26.3, −21.8] |
| two maps in turn | −29.5% [−29.7, −27.9] | −19.6% [−21.4, −18.3] |
| 24 owners' maps in random order | −14.6% [−16.5, −13.1] | −8.0% [−9.1, −5.2] |
| 10% of 200 keys replaced | +0.8% [−0.8, +1.9] | −0.7% [−3.6, +1.4] |
| 10% of 32 keys replaced | **+2.1% [+1.1, +2.9]** | +1.0% [−0.3, +3.1] |
| all keys new, 200 | 0.0% [−1.0, +1.2] | −1.8% [−2.3, −0.8] |
| all keys new, 8 | +1.1% [+0.4, +1.8] | +1.1% [−0.7, +3.2] |
| same keys, other insertion orders | +0.3% [−0.1, +2.4] | −0.5% [−1.5, +1.7] |
| the gate's unchanged map | −31.8% [−32.0, −30.5] | −19.2% [−21.8, −17.9] |

The gain does not need repeated values: the unchanged gate map gains 2 to 3 points more than changing ones, no more. All of it is in enqueue (−52% interpreted, −66% native). No stop condition is met. **The miss cost is real but small**, at worst 2.1%, below the +3% line. The 1-in-10 maps of `turnover-32` often share a first key, so some are compared before they miss.

*Correctness so far:* new `tests/Spec/map_layouts.spec.luau`, `fast_encoders`, `probes` and `wire_compatibility` pass. `lab/differential.luau`, the same maps through long-lived codecs of A and B: 48,000 encodings interpreted and 48,000 native, 0 differences in success, offset, whole buffer, error text or decoded maps.

## D2 · Clamp an out-of-range number where it stands

| Field | Value |
| --- | --- |
| Parent | A `062d6afa…9393`, as `trees/candB2`. Independent of D1 |
| Why this trial | D0: one out-of-range value costs 35% to 90% of a frame, 10% at one map in ten. It is over the 10% line, and no stronger part of the *ordinary* loop is left that D1 does not take (the merged length and value write reached 1.5%) |
| Hypothesis | Calling `slowClampU8` for that one value inside the plain loop keeps the map on one walk. In-range maps run the same instructions as now |
| One change | In `writeUsualMap`, the range test clamps instead of raising. A wrong type still raises in the comparison before it, and long keys still raise, so the checked loop reports both as now |
| Predicted effect | `clamp-all-late` from 20.3 to about 10.8 ms, `clamp-all-early` from 14.4, `clamp-10th-late` from 11.7. 0% on in-range maps. **Whatever it wins is a gain on unusual input only** |
| Screen | `stable-200 stable-8 newkeys-200 fractions-200 clamp-all-early clamp-all-late clamp-10th-late`, both modes, 12 rounds, design seeds, sides A, A′, D1, D2. D1 is in the block to see what a layout that meets an outlier costs: it should be *worse* than A there |
| Stop if | An in-range row is over +3% with an interval above 0, or any byte or error differs |
| Evidence | `d2/`, `trees/candB2` |

**D2 result** (`d2/screen.csv`, `d2/screen.txt`, `d2/hashes-screen.txt`; 672 workers, bytes equal; `c9ce2213…184d`; 48,000 + 48,000 encodings with 0 differences; `fast_encoders.spec` passes). Median frame change against A [95%]:

| Workload | D2 interpreted | D2 native | D1 interpreted |
| --- | ---: | ---: | ---: |
| every map holds one out-of-range value, last | −46.3% [−46.8, −46.1] | −31.1% | −0.1% [−1.4, +1.0] |
| every map, first | −23.2% [−24.1, −22.1] | −13.1% | +0.1% [−1.0, +0.5] |
| one map in ten, last | −6.7% [−9.8, −5.7] | −5.7% | −22.5% [−23.4, −21.9] |
| in range, 200 keys | **+2.1% [+1.2, +3.2]** | +1.4% [−1.4, +2.6] | −29.6% |
| in range, fractions | **+2.6% [+1.1, +6.8]** | −0.4% | −29.3% |
| in range, all keys new | +1.1% [+0.2, +1.6] | −0.9% | +0.7% |
| in range, 8 keys | +0.5% [−1.7, +2.3] | +0.8% | −10.3% |

**Rejected.** The gain is real but **only for unusual input**, and the hypothesis that in-range maps pay nothing is wrong: the plain loop reads `slowClampU8` as one more upvalue and has one more branch to lay out, and enqueue rises 3.7% for ordinary 200-key maps. The work exists to make the ordinary map cheaper, so a 2% tax on it for maps that a game should not send is a bad trade. (No +3% stop was met; this is a decision, not a failed gate.) The plan expected D1 to be *slower* than A with outliers. It is not, and at one in ten it keeps most of its gain. Two mechanisms have now been tried, so no third is started. D1 alone goes on.

Reopen D2 only if a real game is shown to send out-of-range numbers through this codec often, or if the clamp can be moved out of the plain loop without a second whole walk.

### D1, rest of the correctness and cost checks

- `lune run tools/verify.luau` in `trees/candB1`: passed (types, format, every spec from source and minified, models, tool tests).
- Differential test of A's source against D1's *minified* build: 48,000 interpreted and 48,000 native encodings, 0 differences.
- New codec, 200 keys (`lab/cold.luau`, `d1/cold.txt`): the first send costs 31 µs instead of 26, the second, which builds the layout, 41 instead of 25, later ones 12 instead of 24. Native: 11, 16 and 2.4 against 9, 8.5 and 7.5. It has paid for itself by the fourth send.
- **Memory:** one codec that saw 400 different 200-key maps keeps 320 to 350 KB, A 22 KB. The 128 KB limit counts 32 bytes a key and the encoded map; the key strings it keeps alive come on top. The limit is shared by all codecs, so it is the most a VM pays.
- **Limit found:** the 128 KB are first come, first served *between* codecs; about 15 layouts of 200 short keys fit. In a first version of the cost test with 400 codecs, all after the fifteenth ran at A's speed (`d1/cold-400-codecs.txt`). Within one codec the oldest layout makes room.

### D1 confirmation plan (candidate frozen)

| Field | Value |
| --- | --- |
| Frozen candidate | `trees/candB1`, `src/` hash `41a6672071fc80e5d04d5f353507de0bcd141cdaa6b6354133c78d423f3d2300`: the screened build plus one comment line on memory. Nothing in it may change from here on |
| Primary result, declared now | Interpreted `stable-200` (one table, 200 keys, every value different in each send), full frame. **Pass: at least 5% lower in each of two independent blocks, 95% interval excluding 0, A′ showing no such change** |
| Map blocks | 48 rounds × A/A′/B, every order of the sides equally often, 40 frames a worker. Block 1 `validation` seeds, run seed 4101; block 2 `confirm` seeds, run seed 4201. Interpreted: `stable-200/32/8`, `mixed`, `turnover-200/32`, `newkeys-200/8`. Native: `stable-200/8`, `turnover-32`, `newkeys-8` |
| Untouched codecs | Native Numbers, Booleans, Entities: 48 rounds twice, seeds 4102 and 4202. All 24 gate workloads: 24 rounds, seed 4203. Start-up A/B and A/A once |
| Loss rule (C0) | A regression is a median of +3% or more with an interval above 0 in both blocks and not in A′. Under +3% in both is clean. Anything else is inconclusive |
| Stop if | The primary result misses, or any regression by the rule. Then no gate is run |
| Then | Studio (its own plan below), then the gate AB and BA, once |
| Evidence | `confirm/` (`seq.sh`) |

**Block 1** (`confirm/maps-1.txt`, `native-1.txt`, `startup-*.txt`): the primary result passes its first half, interpreted `stable-200` **−30.1% [−32.0, −28.5]**, A′ −2.2% [−5.3, +1.1]. The machine was noisier than in the screen (A′ p10–p90 about ±12%). No interval above 0 at +3%. Two rows to watch in block 2: native `newkeys-8` +3.0% [−1.0, +6.8] and native Booleans +6.7% [−0.3, +14.3] with a decode change in code D1 does not touch (A′ +3.1% there).

**Block 2 and the wide screen** (`confirm/maps-2.txt`, `native-2.txt`, `all24.txt`, `pool.txt`; sources unchanged). Frame change against A [95%]:

| Workload | Block 1 | Block 2 | By the rule |
| --- | ---: | ---: | --- |
| **Interpreted `stable-200` (primary)** | −30.1% [−32.0, −28.5] | −28.4% [−31.4, −27.1] | **passed** |
| Interpreted `stable-32` | −22.8% | −21.6% [−23.4, −19.9] | gain |
| Interpreted `stable-8` | −10.3% | −9.9% [−13.4, −7.5] | gain |
| Interpreted `mixed` | −17.6% | −18.4% [−19.7, −14.5] | gain |
| Interpreted `turnover-200` / `turnover-32` | +0.5% / +0.6% | +0.8% / −1.6% | clean |
| Interpreted `newkeys-200` / `newkeys-8` | +0.7% / −0.5% | +0.2% / +1.4% | clean |
| Native `stable-200` / `stable-8` | −19.4% / −3.9% | −19.2% / −5.7% | gain |
| Native `turnover-32` | −1.3% | +0.5% | clean |
| Native `newkeys-8` | +3.0% [−1.0, +6.8] | +1.9% [−0.9, +4.3] | inconclusive, by a hair |
| Native Entities | +2.4% [+0.7, +3.9] | −1.1% [−8.0, +1.0] | clean |
| Native Numbers | −1.5% [−5.6, +4.2] | +6.3% [+1.0, +12.9], A′ +4.6% | inconclusive |
| Native Booleans | +6.7% [−0.3, +14.3] | +3.4% [−1.5, +13.4] | **inconclusive** |

In the 24-workload screen Dict gains 28.9% interpreted and 17.4% native, 20 other rows have a median under +3% or an interval with 0 in it, and two do not: **native Numbers +11.6% [+1.3, +16.5] and native Booleans +10.6% [+0.8, +21.6]**. D1 does not run a line in either. But three data sets in a row lean the same way for Booleans. Pooled over all 120 rounds, which is an analysis nobody declared beforehand, D1 is +5.2% [+2.8, +9.1] against the mean of A and A′ on Booleans and +2.9% [−1.5, +6.1] on Numbers. The workers fall on one of two garbage collection cycles, as earlier studies found: 13% to 16% of A's Booleans workers land on the fast one (1.96 ms instead of 2.6), 3% of D1's. That would be a real cost of adopting D1 under the default heap, so it has to be settled before any gate.

### D1 side-effect trial on native Booleans and Numbers

| Field | Value |
| --- | --- |
| Question | Is native Booleans or Numbers really slower with D1 in the tree, and is it the presence of one more module or its use? |
| Sides | A, A′, D1 (frozen), and `padA`: A plus `MapLayouts.luau`, required by `Collections` and never called. `padA` explains; it cannot excuse |
| Size | Native Booleans and Numbers, 96 rounds each, all 24 orders four times, seed 4301, default heap. One run, no repeat |
| Compared | Each D1 worker with the geometric mean of the A and A′ workers of its round, since those are one program |
| Rule | Median +3% or more with the 95% interval above 0: **material regression, D1 is rejected and no gate is run.** Under +3%: settled, D1 goes on to Studio and the gates. +3% or more with 0 in the interval: still inconclusive, recorded as unresolved |
| Evidence | `confirm/side-effect.csv`, `.txt`, `confirm/hash-padA.txt` |

*Note:* the run was started once with a `padA` that held the module without requiring it, and stopped within a minute, before a result was written or read (`side-effect-aborted.csv`). The run below is the only one.

(Stopped a second time for the same reason: the fix had not applied to a file with CRLF line endings. Again nothing had been written. The run after this line is the one that counts.)

**Result: D1 is rejected** (`confirm/side-effect.txt`, 768 workers, sources unchanged, bytes equal).

| 96 rounds, native, default heap | Booleans | Numbers |
| --- | ---: | ---: |
| **D1 against A and A′ together** | **+6.0% [+2.4, +8.4]** | +1.2% [−0.5, +3.6] |
| `padA` (module present, never called) against them | +6.3% [+3.7, +8.6] | −0.1% [−3.5, +1.5] |
| A′ against A | −0.9% [−3.5, +2.6] | +2.9% [+0.1, +7.1] |
| Workers on the fast collection cycle: A / A′ / D1 / `padA` | 38 / 39 / 12 / 10 of 96 | 16 / 24 / 11 / 3 |

Native Booleans is 6% slower with D1 in the tree, so by the rule above D1 is out and **neither gate is run**. The cause is not the map code: a module that is required and never called costs the same. What is already on the heap decides which of two collection cycles a fresh process falls into, and about 200 more lines of codec push most of the workers that were on the fast one to the slow one. This is the bistability that earlier studies met with the load probes and U5. It explains the loss. It does not excuse it, since a default-heap loss stands here whatever its cause, and a smaller or reshaped D1 that happened to land on the other cycle would be tuned to the benchmark. Numbers is settled: no regression.

### D1 in Roblox Studio (information only)

| Field | Value |
| --- | --- |
| Why, when D1 is already out | Whether the gain exists in Roblox, and whether the Booleans cost does, decides if D1 is worth reopening. Nothing here can reverse the rejection |
| Harness | `studio/map_fresh.py` (from U5's, without its runtime): own place, own pinned Studio, a fresh Play session per tree, every setting on auto. Simulated frames, then real reliable `{ [String]: NumberU8 }` events; the client recomputes the sequence and checks every key, value and place in the order |
| Cells | `stable-200/32/8`, `turnover-200/32`, `newkeys-200`, `mixed`, plus `{ NumberU8 }` × 1,000 and `{ Boolean }` × 1,000 as codecs D1 does not touch |
| Size | Four fault runs that must fail (changed value, renamed key, lost map, doubled map), then 12 blocks A/A′/D1, every order twice, seed 5101. Then a separate Script Profiler pass on A and D1 |
| Read as | Median change over blocks with a 95% sign interval. Simulated frames, server sends and client decoding are separate results |
| Evidence | `studio/run/`, `studio/faults.txt` |

*Harness shakedown.* The first build registered an array of maps instead of a map, and its own client check refused every one. Fixed; one clean block then passed with 6,272 real maps a session, all right. All four faults stopped the run at the spoiled map (`studio/faults.txt`). The shakedown block is not used as evidence.

**D1 in Studio, result** (`studio/run/report.txt`, `summary.csv`, `profile.txt`). 36 fresh sessions, 12 whole blocks, Studio pinned throughout. All three trees delivered 75,264 real messages each, every key and value right. Every session was interpreted (native check 0.94 to 1.05×, and the profiler marks every Celer function it sampled as interpreted) and picked loop encoding and unpack decoding. Change against A, median of 12 blocks [95% sign interval]:

| Workload | Simulated frame | Simulated enqueue | Server send, real remotes |
| --- | ---: | ---: | ---: |
| `stable-200` | **−29.5% [−35.0, −23.3]** | −55.1% [−57.8, −51.4] | **−32.1% [−37.9, −25.1]** |
| `stable-32` | −24.6% [−28.5, −13.4] | −44.2% [−47.4, −36.3] | −17.8% [−19.2, −7.8] |
| `stable-8` | −7.0% [−17.2, +0.7] | −16.7% [−27.9, −10.2] | −2.8% [−11.1, +4.1] |
| `mixed` | −11.4% [−21.6, −4.1] | −31.6% [−38.6, −27.0] | −0.1% [−2.7, +17.0] |
| `turnover-200` | −3.7% [−17.5, +15.0] | −3.1% | +1.8% [−13.1, +10.0] |
| `turnover-32` | −5.0% [−9.6, +11.3] | −3.4% | −2.6% [−10.6, +10.6] |
| `newkeys-200` | −0.2% [−13.8, +3.8] | −0.3% | −0.2% [−6.7, +8.1] |
| `{ NumberU8 }` | −1.4% [−9.8, +22.7] | −0.9% | −3.2% [−13.2, +13.3] |
| `{ Boolean }` | −4.1% [−10.7, +3.2] | −4.0% | −3.4% [−7.1, +8.3] |

A′ is noisy here, up to ±10% with intervals of ±10% to ±20%, so Studio confirms the large gains and cannot rule out small costs. Client decoding, measured from the first to the last listener call of a step, does not change in any cell. The real `stable-200` send drops from 0.48 to about 0.33 ms for 16 maps. The real `mixed` cell shows no gain: 16 maps a step over 24 owners leave a map few repeats in 28 steps. Interpreted Booleans shows no cost in Roblox.

## Decision

D1 does what it was built for, in Lune and in Roblox, with identical bytes. It is not adopted, because a default-heap loss in a codec it does not touch was settled against it by a rule written before the run. The gates were not run for a candidate that was already out. The runtime, its specs and the changelog stay as they were.

**Limits of this evidence.** One PC. Native code was measured in Lune only. Studio ran simulated and local remotes with one client. The Lune confirmation ran on a noisier machine than the screen. D1 helps only maps of 8 or more keys that come again with the same keys in the same insertion order. One codec can hold about 300 KB for it, and the first 15 or so large maps of a VM use up the budget.

**To repeat** (Git Bash, from `build/dict-f42db1bc`; every script refuses to overwrite its output):

```sh
P="powershell -NoProfile -ExecutionPolicy Bypass -File"
(cd lab && $P ../../../benchmarks/pinned.ps1 python run.py confirm/new.csv refA00,refA01,candB1 interpreted:stable-200 48 --seeds confirm --frames 40 --seed 1 && python report.py ../confirm/new.csv)
(cd confirm && $P ../../../benchmarks/pinned.ps1 python workers.py new-side.csv refA00,refA01,candB1,padA core:native:Booleans 96 --seed 2)   # side.py reads side-effect.csv
(cd lab && lune run differential.luau ../trees/refA00/src ../trees/candB1/src)
sh studio/restart.sh <new dir> && python studio/map_fresh.py run --dir "$(cygpath -m $PWD)/studio/<new dir>" --blocks 12 --seed 3
```

## D1 follow-up on v0.1.2 and module loading

On 12 December 2026 two diagnostics used the archived D1 worker on native Booleans in Lune. Each used 96 interleaved rounds of fresh processes, the default heap, auto selection and a verified Windows affinity of `0x5555`. All 960 workers reported 127 bytes per message. Each comparison below is the median within-round change in frame time. Brackets give 95% bootstrap intervals over rounds (4,000 samples, seed 7). A pair of identical references contributes its geometric mean per round.

### Release baseline

The release is the source from tag `v0.1.2` (`849ddb8`). The release variants with the idle module or D1 were created solely for this comparison. The checkout baseline is A from the original study. All six sides ran together in balanced order (seed 6412).

| Native Booleans | Change in frame time |
| --- | ---: |
| Release duplicate vs release | −1.3% [−5.2, +2.0] |
| Release + idle module vs release pair | +2.3% [−0.3, +4.3] |
| Release + D1 vs release pair | +1.0% [−2.2, +3.4] |
| A vs release pair | −10.5% [−14.0, −8.4] |
| A + D1 vs release pair | −2.5% [−6.7, +0.4] |
| A + D1 vs A | +8.0% [+3.5, +16.0] |

The old release already showed the slower collection pattern. Of 192 unchanged release workers, zero crossed the study's fast-cycle threshold, compared with 37/96 on A and 2/96 on A + D1. The metric is the share of frames where heap usage fell, here greater than 0.6. It is a proxy for collection activity. The two release copies also selected the rows decoder in 14/192 workers, versus zero on both current sides. Adding the idle module to the tag did not reproduce a clear additional slowdown. D1 gives up much of A's gain while remaining close to the release. This comparison leaves the original rejection in place. Neither full gate ran.

### Unloaded module control

With four sides in all orders four times (seed 6401), the duplicate was +1.3% [−3.0, +6.7] against A. Adding only the file was −2.3% [−5.3, +1.2] against the reference pair. Requiring and retaining it without calling it was +10.4% [+5.7, +14.3]. File-only vs loaded was −10.0% [−13.3, −6.8]. This supports investigating conditional loading. The file-only control contains no D1 integration code.

### Checks before another implementation

- An isolated variant loaded the module at eligible loop-map compilation. It skipped calibration, Boolean registration and the string path, delivered four changing maps and passed the map and fast encoder specs. Injecting another registration of the same name during first load admitted IDs 1 and 2. This is a simulated interleaving in the variant. Preserve atomic registration and response setup if loading can suspend. Keep loading outside the send path.
- Frozen D1 passed the same specs. After 40 temporary compiled codecs and collection of all 40 encoder closures, its shared counter still charged 129,584 bytes. A subsequent codec could admit no layout. A fresh module admitted the same 8,099-byte layout. This is stale accounting under codec turnover. The test does not show that the buffers stayed alive.
- A new candidate should measure Booleans both before and after actual map use in the same VM and run both full gates. Keep the cost relative to A visible even if the release comparison is acceptable.

Evidence is in `build/dict-review-b06fbad7/`. See `plan.txt`, `release-plan.txt`, `confirm/unloaded.csv`, `confirm/release.csv`, `analysis.py`, `probecheck.py`, `lifetime.luau` and `deferred/check.luau`. The Studio results above belong to the original D1. No new Studio measurements were taken.

## D3 · The remembered key layout again, with honest accounting and a load that cannot get in the way

*Started 12 December 2026 in `build/dict-d3-7c41e0b2/`; paths below are under it. D1's rejection and its numbers above stand. D3 is a new trial because the owner changed one product decision: a slight native Lune Booleans slowdown against the checkout is acceptable if performance stays close to the shipped v0.1.2, which already showed the slower collection pattern. Nothing else has an exception.*

| Field | Value |
| --- | --- |
| Trees | `trees/refA00` (A) and `refA01` (A′): the working tree, 129 files, `src/` `062d6afa…9393`, the same bytes as D1's archived A. `candB1` (B). `rel012` (R): `src/` of `v0.1.2` = `849ddb85…75b6`, `a55e839d…e85c`, equal to the review's copy. One worker and one loader for all four (`snapshot.sha256`, `status-start.txt`, `diff-start.patch`, `mk.py`) |
| Start | `d1-map-layouts.patch` checked against its recorded hash and applied to B after a dry run. The result equalled the frozen D1 apart from line endings. Archived files were not touched |
| Hypothesis | D1's gain survives two corrections: charges that end when a codec is collected, and no module load for a user who never compiles an eligible map. The second also removes what the idle-module control measured, for Boolean-only programs. Whether Booleans slow down once maps *are* used is unknown and is measured (coexistence) |
| Change 1, accounting | Each layout's charge sits in a table with weak keys. Layouts are owned by their codec only. When a new layout does not fit, the charges are added up again, so those of collected codecs are gone. A layout that cannot fit even without the codec's own others is refused before anything is evicted. A hit neither looks at the table nor allocates. 128 KB and the limits per codec are unchanged |
| Change 2, loading | `Collections` requires `MapLayouts` on a thread of its own when the first codec with `rememberLayouts and not useStringEncode` is compiled. If that thread suspends or the module fails, codecs encode the ordinary way until it is there |
| Frozen B | `src/` `a88ac301…a223`; `Collections` `e645b509…efed`, `MapLayouts` `32c3dcc5…3c81`, `init` `91a2c804…664d`. Patch `candidate/d3-map-layouts.patch` `660f24c0…bae2`, files in `candidate/files/`. **Nothing in it may change from here on** |

**Loading, decided before any timing.** Three ways were considered, one was built as the candidate and one as the negative control.

- *Inline require at registration* (`loading/naive1`): unsafe. With the first load suspended by the test, a second registration of the same name is accepted with IDs 1 and 2, the caller yields, a second `:Response` is accepted, and the event is public before its response is (`loading/result.txt`).
- *The same with the checks repeated after compiling* in `Protocol`: one winner, but `register` on the server would still yield where it never did, and the gap before the response stays. Not built.
- *A thread of its own*: registration never waits, so there is nothing to interleave with, and `Protocol.luau` is untouched. A failed load costs the optimisation and nothing else, and the next eligible codec tries again. In Roblox, `require` of a module that does not yield returns at once, so the codec has its layouts from the start (checked in Studio below). This is the candidate.

`tests/Spec/map_layouts_loading.spec.luau` holds the load suspended and checks both sides: duplicate names, a waiting client, a second `Response`, `Unreliable` in both orders, a schema that fails to compile, a failed load and its retry, IDs, hashes and attributes. It fails on the inline variant.

**Correctness before freezing.** `lune run tools/verify.luau` from B's root: exit 0, 72 checks, source and minified (`candidate/verify-2.txt`). Differential test, extended with reordered keys, metatables, small configured limits and whole packets from both queues: 66,000 encodings and 1,251 packets, interpreted and native, source and minified, 0 differences. Nine one-line faults put into B are all caught by the specs (`lab/mutants-5.txt`). The first versions of the specs missed two of them (a map that loses its last keys; an encode inside the walk of another map), so cases were added. One mutant run died because two ran at once (`mutants-2-collided.txt`).
The harness loader now resolves a module's file when it builds the node, because Lune's file calls suspend even for a module that is already loaded.

**Real memory** (`lab/memory.txt`, least heap over garbage, one process a case, A's own noise is up to 300 KB). One codec after 400 maps of 200 keys: 168 KB kept (A 40). 100 live codecs with 20 maps each: 407 KB with 200-key maps (A 77), **781 KB with 8-key maps** (A about 0), because the tables around a small layout weigh more than its charge. 100 codecs whose maps never repeat: 494 KB with short keys (A 455), **2.6 MB with 250-byte keys**, which is the list of 64 first keys a codec keeps: at most about 26 KB a codec. It is bounded, and it is not inside the 128 KB.

### D3 plan

| Step | Size and rule |
| --- | --- |
| Decision rule | C0: a *regression* is +3% or more with an interval above 0 in two independent 48-round blocks and not in A′. Under +3% in both is clean. Anything else is inconclusive. Bootstrap over whole rounds, 4,000 samples, seed 7, medians of within-round changes |
| 1. Maps (`seq.sh 1`, `2`) | 48 rounds × A/A′/B twice, every order equally often, run seeds 5101 and 5201, **new data seeds** `d3one`, `d3two`. Interpreted `stable-200/32/8`, `rebuilt-200`, `shuffled-200`, `mixed`, `turnover-200/32`, `newkeys-200/8`; native `stable-200/8`, `mixed`, `turnover-32`, `newkeys-8`. **Primary: interpreted `stable-200`, full frame, at least 5% lower in each block, intervals excluding 0, no such change in A′** |
| 2. Native Booleans | The stock worker plus its readings, A/A′/B/R, 48 rounds twice, every one of the 24 orders twice a block, seeds 5102 and 5202, 250 messages a frame, default heap |
| 3. Other codecs | Native Dict, Numbers, Entities, 48 rounds twice, seeds 5103 and 5203. All 24 gate workloads, 24 rounds, seed 5204. A row of the 24 at +3% or more with an interval above 0 that has no two blocks yet gets one block of 48, and C0 decides. **Worker:** the gate's loader suspends on file reads and its worker never yields, so there B would never get its module. `settle.luau` is the same worker with one `task.wait(0.1)` after registration, on every side |
| 4. Start | `startup.luau` A/B and A/A′, 41 pairs. `lab/cold.py`: first and later compilations and the first five sends, 24 rounds, seed 5104 |
| 5. Coexistence (`seq.sh 3`) | `coexist/`: one VM through booleans, 0.8 s of changing `mixed` maps (the control arm: 0.8 s more of booleans), booleans again, then the two in turn. The throughput worker's on-demand loader. A/A′/B × maps/control, 48 rounds twice, balanced orders, both modes, seeds 5105 and 5205. C0 applies to booleans after maps, to both halves in turn and to their total |
| 6. Studio | `studio/`: 12 blocks A/A′/B, every order twice, seed 5301, four fault runs first. **Required: real `stable-200` enqueue clearly lower, beyond A′** |
| 7. Gate | Both orders, the U5f loop, 5%, no third run. **The Dict row of the gate shows B without its layouts**, for the reason in step 3: it can show a cost and not the gain |
| Booleans exception | Only for the standalone native Booleans timing, and only if needed: over the 96 rounds B/A at most +8.0%, and the upper end of B/R at most +3%. Unresolved if the blocks disagree on B/R (one interval wholly above +3%, the other not) or if A′/A is 3% or more away from 0 with an interval excluding 0. These are limits of this study, not of the repository's gate |
| Stop | A wrong byte, a changed source hash, a failed pin: stop. The primary result missed, or a C0 regression outside standalone native Booleans: rejected, Studio and the gate are not run. Native Booleans alone does not stop the gate runs |
| Known noise | The owner's own Studio (an unrelated place) stays open and idle at about 0.8 core. It is not touched |

**D3, block 1** (`seq1.log`, `confirm/maps-1.txt`, `booleans-1.txt`, `native-1.txt`, `cold.txt`, `startup-*.txt`; 2,160 + 192 + 432 workers, sources unchanged, bytes equal on every row). Written before block 2. A six-round smoke run of the coexistence driver came first and was thrown away.

- *Primary, first half passed:* interpreted `stable-200` **−29.2% [−30.2, −27.9]**, A′ +0.1% [−1.3, +2.3].
- *Interpreted:* `rebuilt-200` −28.7%, `stable-32` −22.4%, `mixed` −13.7% [−15.1, −11.7], `stable-8` −11.0%. Maps that never repeat: `turnover-200` +1.4% [−0.4, +4.3], `turnover-32` +0.6%, `newkeys-200` −0.9%, `newkeys-8` 0.0%, `shuffled-200` −0.5%, all with 0 inside.
- *Native:* `stable-200` −21.1%, gate Dict −17.9%, `mixed` −6.9%, `stable-8` −2.7%, `newkeys-8` +0.6%, `turnover-32` +1.4% [+0.1, +3.4] with A′ at +1.6%. Numbers −3.9%, Entities −0.2%.
- *Native Booleans, block 1:* B/A +5.1% [+0.6, +8.1], **A′/A +3.2% [+0.6, +5.2]** for identical sources, A/R −11.9% [−18.1, −5.2], B/R −6.3% [−11.9, −2.8].
- *Start:* total `startup.luau` time within 0.7 ms of A in all four cells. The first map codec of a process costs 46 µs instead of 19 (native 42 instead of 18), since it runs the new module. The first send costs 34 µs instead of 29, the second, which builds the layout, 42 instead of 27, later ones 12 to 14 instead of 26.

**D3, block 2 and the 24 workloads** (`seq2.log`, `confirm/maps-2.txt`, `booleans.txt`, `native-2.txt`, `all24.txt`; 4,512 workers, sources unchanged, bytes equal). Written while the coexistence runs, before its results were read.

| Workload | Block 1 | Block 2 | By C0 |
| --- | ---: | ---: | --- |
| **Interpreted `stable-200` (primary)** | −29.2% [−30.2, −27.9] | −30.0% [−31.0, −28.3] | **passed**, A′ +0.1% and −0.5% |
| Interpreted `rebuilt-200` / `stable-32` | −28.7% / −22.4% | −29.6% / −22.6% | gain |
| Interpreted `mixed` / `stable-8` | −13.7% / −11.0% | −15.0% / −11.1% | gain |
| Native `stable-200` / `mixed` / `stable-8` | −21.1% / −6.9% / −2.7% | −17.2% / −8.5% / −4.0% | gain |
| Native gate Dict (given time to load) | −17.9% | −18.9% | gain |
| Interpreted `turnover-200` / `newkeys-200` / `shuffled-200` | +1.4% / −0.9% / −0.5% | +0.5% / −0.7% / 0.0% | clean |
| `newkeys-8`, interpreted / native | 0.0% / +0.6% | +1.1% / +1.5% [0.0, +2.3] | clean |
| **Interpreted `turnover-32`** | +0.6% [−0.8, +3.2] | **+3.1% [+2.4, +3.6]**, A′ +1.0% | **inconclusive** |
| **Native `turnover-32`** | +1.4% [+0.1, +3.4] | **+3.4% [+1.2, +4.4]**, A′ −0.6% | **inconclusive** |
| Native Numbers / Entities | −3.9% / −0.2% | −3.1% / +1.4% [−1.4, +3.6] | clean |

| Native Booleans, default heap | Block 1 | Block 2 | 96 rounds |
| --- | ---: | ---: | ---: |
| B / A | +5.1% [+0.6, +8.1] | +5.7% [+0.6, +11.9] | **+5.3% [+1.5, +7.8]** |
| A′ / A (same bytes) | +3.2% [+0.6, +5.2] | +0.1% [−4.5, +3.0] | +1.6% [−0.6, +3.5] |
| A / R | −11.9% [−18.1, −5.2] | −13.2% [−17.4, −7.1] | −12.7% [−16.6, −8.7] |
| B / R | −6.3% [−11.9, −2.8] | −6.9% [−11.9, −2.3] | **−6.5% [−8.7, −4.6]** |

So the loss against the checkout is there even though `MapLayouts` is never loaded by this program. All of it is in decoding, code B does not change. 30 of 96 B workers saw the heap fall in more than 0.6 of their frames, against 55 and 39 of A and A′ and none of R. Every worker chose the branching encoder; the row decoder was chosen by 6 R workers and nobody else. Both limits of the exception hold (+5.3% is at most 8.0%, −4.6% is at most +3%), the blocks agree, and the control is within its rule. The file-only control of the review (−2.3%) did not predict this, as the brief warned.

*The 24 workloads, 24 rounds:* interpreted and native Dict −30.5% and −18.4%. Two other rows have an interval above 0 at +3% or more. Native Entities +4.4% [+0.4, +12.8] has its two blocks above and is clean. Interpreted Numbers +5.2% [+1.7, +12.0] (A′ +3.1%) has none and gets the planned block of 48. Native Booleans reads −0.3% [−5.4, +3.3] there.

**`turnover-32` cannot be waved through.** Nothing was rerun. The sizes of the two halves say where it comes from: in block 2 the *enqueue* half alone adds 2.4% [1.8, 3.0] of an interpreted frame and 1.6% [1.4, 1.9] of a native one, with far tighter intervals than the frame. In block 1 it adds 0.7% and 0.3%, and in D1's two confirmation data sets +0.7% and −0.5%. Each block draws **one** data set of 64 maps, so its interval says nothing about other data.

### D3 · Does the miss cost depend on the data? (C0's one explanation to test, declared before it runs)

| Field | Value |
| --- | --- |
| Explanation | A map with replaced keys often starts with the same key as a remembered one. It is compared until the first difference, and then encoded the ordinary way. How often and how far depends on the keys drawn. `d3two` is an unlucky draw, and over many draws the cost of a frame is under 3% |
| Test 1, not timed | A copy of B that counts layouts found, keys compared and layouts built, on `d3one`, `d3two` and D1's data. `d3two` must have clearly more of them, or the explanation is wrong |
| Test 2 | `turnover-32`, both modes, A/A′/B, 96 rounds, balanced orders, seed 5301, **a fresh data seed every round**, the same for the three sides of a round. One run |
| Result | *Immaterial*: the upper end of the 95% interval of the frame change is under +3%. *Material*: the median is +3% or more. Anything between stays **unresolved, and D3 is not adopted** |
| Why not a third block | It asks about the population of data sets and not about one of them, and passing needs the whole interval under 3%, which is stricter than C0's "clean" |
| With it | Interpreted Numbers, 48 rounds, seed 5302, the planned follow-up. It clears if the median is under +3% |
| Evidence | `turnover/` |

**D3, coexistence** (`seq3.log`, `coexist/coexist-1.csv`, `coexist-2.csv`, `report.txt`; 1,152 workers, two independent blocks of 48 rounds, sources unchanged, every checked delivery right, layouts in use in every B worker with maps). Written before the `turnover-32` test had finished. B against A in the arm with maps, block 1 / block 2:

| In one VM | Interpreted | Native | A′, native |
| --- | ---: | ---: | ---: |
| Changing `mixed` maps | −17.2% / −17.4% | −10.4% / −7.7% | −0.2% / −0.3% |
| **Booleans after the maps** | −0.9% / −0.9% | **+6.9% [+2.9, +11.4] / +10.8% [+6.9, +14.5]** | +3.2% [−0.7, +6.7] / +0.9% [−3.1, +6.4] |
| In turn: the booleans | −1.8% / −1.0% | −0.6% / +2.0% [−4.0, +3.8] | −1.9% / −2.8% |
| In turn: the maps | −20.0% / −18.5% | −6.4% / −8.2% | +0.7% / −0.5% |
| In turn: both together | −7.4% / −6.5% | −2.2% [−6.2, +0.1] / −3.9% [−6.1, +0.4] | 0.0% / −0.8% |

Without maps, for the same time, the booleans of the later phase read +0.9% [−5.7, +6.1] and +1.8% [−1.8, +4.6] with B. So the slowdown belongs to having sent maps and not to time. Memory kept at the end, least heap over garbage: interpreted 3,120 and 2,942 KB (A 2,944 and 2,952), native 2,290 and 2,432 KB (A 2,120 and 2,158), of which 41 to 42 KB is charged to layouts.

**By the plan this is a regression**: over +3%, interval above 0, in both blocks, not in A′, and it is not the standalone Booleans timing, which is all the exception covers. Loading on demand takes the module away from Boolean-only programs. A program that also sends large maps gets the cost back for later stretches of booleans. Traffic that alternates comes out even or ahead. **D3 is rejected here. Studio and the gate are not run.**

**D3, `turnover-32` on fresh data and interpreted Numbers** (`seq4.log`, `turnover/fresh-data.csv`, `report.txt`, `count.txt`, `confirm/numbers.txt`; 576 + 144 workers, sources unchanged, bytes equal within each round). Both were already declared, so they were finished after the rejection.

| 96 rounds, 96 data sets | Frame, B | Enqueue half alone, B | Frame, A′ | Result |
| --- | ---: | ---: | ---: | --- |
| Interpreted | +1.5% [+0.1, +2.4] | +1.4% [+0.8, +1.7] | +1.3% [0.0, +2.1] | *immaterial* |
| Native | +1.4% [0.0, **+4.0**] | +1.0% [+0.6, +1.2] | −0.4% [−1.2, +1.2] | **unresolved** |

The counts support the explanation in part. `d3two` finds a layout in 6.7% of sends and compares 0.56 keys a send, `d3one` 0.3% and 0.01. But half of the 96 fresh sets find one in under 0.5% of sends and the enqueue half still costs about 1%, so part of the cost is the learning step itself and does not depend on the data. Interpreted Numbers: −0.2% [−2.7, +1.2], clear.

### D3 decision, 12 December 2026

**Not adopted. `src/` is still `062d6afa…9393` and the tests and harness in the checkout are as they were.** The Booleans exception was not what failed.

| Condition | Result |
| --- | --- |
| Correctness, minified and source, `tools/verify.luau` from B's root | pass, exit 0 |
| Accounting: charges end with their codec, new layouts fit again, survivor right | pass |
| Loading: no change to registration, the inline variant shown to fail | pass in Lune with an injected suspension. Not checked in Roblox |
| Interpreted Lune gain | pass: −29.2%, −30.0% |
| Native Booleans alone: B/A at most +8.0%, B/R upper end at most +3% | **pass**: +5.3%, −4.6% |
| No other material loss | **fail**: native Booleans after map traffic in the same VM, +6.9% and +10.8% |
| Nothing unresolved | **fail**: native `turnover-32` |
| Memory bounded | pass, with the sizes above |
| Studio gain, real remotes | **not run**. D1's Studio numbers belong to D1 |
| Full gate, AB and BA | **not run, so there are no exit codes**. The plan stops before them on a regression outside standalone Booleans, and no result there could have changed the decision |

What the coexistence result does and does not say: it is native Lune in a process that holds a few megabytes, on one PC, 250 arrays of 1,000 booleans a frame. The loss is in decoding, which B does not change, and the same sends are no slower when booleans and maps alternate. Garbage collection timing is the likely cause and was not isolated. R was not part of this test, so nothing is known about booleans after maps against v0.1.2.

**What is kept.** `candidate/d3-map-layouts.patch` (`660f24c0…bae2`, applies to A with `git apply -p1`), the six files byte for byte in `candidate/files/` with `candidate/files.sha256`, all drivers and raw results. `studio/` holds the harness adapted to D3 (fresh seeds, a check that the module is there at once); it compiles and has never been run. `build/` is ignored by git, so do not clean it.

**The one fact that justifies resuming:** on a Roblox server shown to run native code (profiler flag on the codecs, as U5 asks), native Booleans after map traffic with this frozen B are within 3% of A. Then run Studio and both gate orders, which are still owed, and settle native `turnover-32`. More Lune runs of these comparisons cannot change the decision, and neither should a smaller or rearranged module that happens to land on the other collection cycle.

**To repeat** (Git Bash, from `build/dict-d3-7c41e0b2`; every script refuses to overwrite its output): `bash seq.sh 1`, `2`, `3`, `bash seq4.sh`; reports with `lab/report.py`, `confirm/booleans.py`, `confirm/report24.py`, `coexist/report.py`, `turnover/report.py`; correctness with `lab/differential.luau`, `lab/mutants.py` and the two `map_layouts` specs in `trees/candB1`.

### D3 diagnostic, equal map counts and the release, 12 December 2026

This follow-up adds the missing release comparison for Booleans after maps. The original study allocated 0.8 seconds to maps. B processed 10.3% and 6.7% more map frames than A in that window. The slowdown in the following Boolean phase also appears when summing all 60 timed frames in those two original blocks (+6.3% and +8.1%).

The new test fixed the amount of work. One exploratory native Lune block used the frozen A, A′, B and the exact `v0.1.2` tag R. All 24 orders ran twice, seed 9607. The 192 fresh processes ran sequentially, each checked at affinity `0x5555`. Source hashes matched before and after. All four used the same D3 coexistence worker with a pin guard and 350 timed changing-map frames in place of the time limit. Each worker then measured 60 Boolean frames and 40 alternating pairs of Boolean and map frames. Delivery checks passed and every B worker with maps used layouts. The table gives median paired time changes and 95% bootstrap intervals over 48 rounds (4,000 samples, seed 7).

| Native Lune | B vs R | B vs A | A vs R | A′ vs A |
| --- | ---: | ---: | ---: | ---: |
| **Boolean median after maps, primary** | **−11.4% [−13.9, −7.2]** | +5.3% [+0.4, +12.5] | −13.5% [−16.5, −9.7] | +2.3% [−3.6, +6.6] |
| Boolean total after maps | −11.3% [−15.3, −6.6] | +2.2% [−1.5, +9.9] | −11.3% [−16.0, −8.2] | +3.1% [−1.8, +6.9] |
| Mixed maps, before the Boolean phase | +6.9% [+4.6, +13.1] | −10.2% [−13.0, −8.1] | +20.5% [+17.0, +23.2] | +0.4% [−3.0, +3.5] |
| Alternating total | +7.9% [+1.2, +13.8] | −6.4% [−8.9, +1.4] | +11.7% [+4.9, +18.5] | −0.1% [−5.4, +7.1] |

The primary result favors B over the release. B still cost about 0.11 ms more per median Boolean frame than A at 250 messages per frame. B/A was already +3.2% before map traffic. Comparing the after/before ratios of B and A gives +0.3% [−7.0, +4.9]. The fixed-count test cannot attribute the whole difference to sending maps. The client and server share one Lune heap. GC causation and actual native Roblox performance remain unverified.

**Decision unchanged.** D3 stopped before Studio and both full gates. The exception covered standalone Booleans only. Native 32-key turnover remains unresolved. The alternating total and mixed-map differences between unmodified A and R warrant separate investigation before blaming D3. This single block cannot certify a version regression. If pursuing a new design, consider explicit sender selection per schema with ordinary encoding for changing keys and the same wire bytes and schema hash. Test the default path, opted-in traffic and long stretches of Booleans separately.

Local evidence is in `build/dict-d3-equal-8fd5b9/`. See `plan.txt`, `measure.py`, `manifest.json`, `equal.csv` and `analyze.py`. Run `python build/dict-d3-equal-8fd5b9/analyze.py` to recompute from the saved CSVs without new timings.

## M-series · Maps and Booleans in one session, the checkout against v0.1.2, 12 December 2026

Asks whether the checkout really does more work than v0.1.2 when changing string-to-`u8` maps and Boolean arrays share a session. It started from the two unexplained A/R rows of the table above. D3, U5, lazy calibration, opt-in map work and the 32-key turnover are not part of it. C0's rules apply to each endpoint on its own, and no test is repeated until it passes.

**Trees.** `build/mixed-traffic-3f7a1c/mk.py` (paths below are under that directory) copied all 130 tracked and untracked files of the checkout to `trees/refA00` (A) and `trees/refA01` (A′). `trees/rel012` (R) is `src/` of `v0.1.2^{commit}` = `849ddb85…75b6` and `trees/hed52e` (H) `src/` of `52ecaabb…8b98b`, both from Git objects, with A's benchmark support. `src/` hashes: A and A′ `062d6afa…9393` (the checkout has not drifted since D3), H `a3c1faca…d492`, R `a55e839d…e85c`. `sources.json`, `snapshot.sha256`, `status-start.txt` and `diff-start.patch` record the rest. Lune 0.10.4, i7-12700F, mask `0x5555`. A Roblox Studio window left open by someone else stayed open throughout; every side runs beside it equally.

**Rechecked first.** `analyze.py` still gives the A/R numbers of the table above from `equal.csv`. In that one exploratory block `turns.total` was +11.7% and the median mixed map frame +20.5%, with Boolean frames *faster* alone (−13.5%) and *slower* in turn with maps (+21.1%).

### M1 · Does it repeat, and between which revisions?

| Field | Value, written before the run |
| --- | --- |
| Hypothesis | A takes longer than R for 40 alternating pairs, and for a median mixed map frame. No prediction about H |
| Workload | The archived D3 equal-count worker, byte for byte (`ff66fd62…b928`), `native maps`: 60 Boolean frames, 350 changing `mixed` map frames, 60 Boolean frames, 40 Boolean and map pairs. 250 messages a frame, validation seed, automatic choices, default heap, 0.1 s settle, delivery checks around every phase |
| Order and size | `measure.py`: two independent blocks of 48 rounds × 4 sides in fresh processes, all 24 orders twice a block, shuffle seeds 41027 and 58211 |
| Endpoints, judged separately | `turns.total` (primary: summed timed work of 40 pairs) and `middle.ms` (median of 350 map frames). The Boolean phases are reported, not judged |
| Reported | A/R, H/R, A/H, A′/A: median within-round change, 95% bootstrap over whole rounds (4,000 samples, seed 7), `report.py` |
| Threshold | An endpoint reproduces if A/R is at least +3% with the interval above 0 in both blocks and A′/A shows nothing like it |
| Stop | Wrong mask, failed worker or changed file: stop. If neither endpoint reproduces, write down the limits and stop before any production edit. No third block |
| Evidence | `data/m1-1.*`, `data/m1-2.*` |

**M1 result: both endpoints reproduce, and the change is between `52ecaab` and the checkout.** 384 processes, all at `0x5555`, no failures. Median paired change of time, [95% interval]; blocks 1 and 2 (`m1-1.txt`, `m1-2.txt`).

| Phase | A/R | H/R | A/H | A′/A |
| --- | --- | --- | --- | --- |
| **`turns.total`** | **+14.9% [+10.1, +20.8]**, **+12.7% [+4.8, +18.9]** | −1.5 [−3.3, +2.4], +0.9 [−2.8, +4.2] | **+16.7 [+11.5, +20.1]**, **+10.4 [+7.5, +17.8]** | −3.7 [−8.5, −2.0], +0.2 [−4.9, +2.0] |
| **`middle.ms`** | **+18.9% [+16.3, +22.6]**, **+19.5% [+15.9, +22.8]** | −1.3 [−2.4, +0.1], −1.6 [−3.2, +0.7] | **+20.1 [+19.0, +22.3]**, **+20.2 [+18.5, +22.9]** | +0.4 [−2.3, +1.5], −1.8 [−2.7, +0.2] |
| Booleans before maps, total | −3.2 [−6.0, −0.7], −0.3 [−4.7, +3.5] | −2.4, +1.8 | −1.3, −0.9 | −1.0, +0.1 |
| Booleans after maps, total | −12.9 [−16.4, −10.6], −16.0 [−18.5, −12.3] | −1.3, +0.7 | −13.8, −15.3 | +0.2, +0.8 |
| Boolean frame in turn with maps | +22.4 [+18.3, +28.3], +23.1 [+18.2, +27.4] | −2.9, +0.7 | +29.5, +23.1 | −5.1 [−8.3, −0.6], −2.0 |
| Map frame in turn | +6.0 [+2.9, +11.9], +5.5 [+2.7, +9.9] | +0.4, +2.7 | +6.6, +4.9 | −3.2 [−6.9, −1.3], −0.3 |

Sending a map in turn is *faster* in A (−20.5%, −18.4%), sending booleans unchanged, so everything lost is in flush and delivery. The noise is not small: A′/A excludes 0 once for `turns.total`, in A′'s favour. A′/R, which shares R, gives +10.9% and +9.1%. Nothing here says why, and `middle.ms` is a median with no total beside it. `849ddb8..52ecaab` is cleared; what is left to search is the uncommitted work.

### M2 · Work, or the collector's timing? (written before the runs)

`mkpairs.py` writes a separate worker, `pairs.luau` (`68becd96…903d`), into all four sides. It has the archived worker's loader, environment, data and phases, and its timers start and stop in the same places. It adds a clock around whole phases and whole pairs, the cost of making the data, sending and delivery separately, heap drops while sending and while delivering, heap peaks, percentiles, and packets and bytes. One unchecked smoke run a cell (`smoke.txt`, A and H, not evidence of a difference): equal packets and bytes, and a map changed after delivery fails the worker at its own assertion, outside any listener. The smoke also showed A's heap peaking at 9 to 12 MB during the map phase where H stayed under 5, and the reverse in the Boolean phase after it. That suggested the third hypothesis.

| ID | One question | Workload (native, 48 rounds, 4 sides, all orders twice) | Prediction |
| --- | --- | --- | --- |
| M2a | Is the loss in whole phases, or only in medians and between clocks? | `bm v 0`: booleans first, validation seed, default heap. Seed 70111 | If real in the phase: `middle.outer` and `turns.outer` at least +3% for A/R with the interval above 0. Making data costs the same on every side |
| M2b | Does it follow the codec or the position, and does it hold on other maps? | `mb @round 0`: maps first, another map seed every round, the same for all sides. Seed 70223 | A property of work keeps `turns.outer` up and stays with the same message type. A collection boundary moves between types |
| M2c | Is it there when the collector is not being provoked? | `bm v 64`: 64 MB held from before loading. Seed 70327 | Extra work stays. Collector timing falls within ±3%. Diagnostic only, it does not replace the default heap |

Judged: `middle.outer`, `turns.outer` (complete phases) and `middle.m.sum`, `turns.b.sum+turns.m.sum` (timed work), A/R and A/H, with A′/A beside them. Heap drops stand in for collections and are not a count of them. No collection is forced anywhere. No block is repeated. Evidence: `data/m2a.*`, `m2b.*`, `m2c.*`.

**M2 result: the loss is real time in whole phases, it is in delivery, it costs about the same per message for either type, and the collector does not cause it.** 576 processes, no failures. Packets and bytes are equal on all four sides in every round. A/R, median [95% interval]:

| A/R | M2a, booleans first | M2b, maps first, new maps every round | M2c, 64 MB held |
| --- | --- | --- | --- |
| **Whole map phase** (`middle.outer`) | **+18.8% [+12.7, +22.5]** | **+15.3% [+12.5, +20.2]** | **+17.6% [+14.5, +19.6]** |
| **Whole alternating phase** (`turns.outer`) | **+13.0% [+2.0, +16.7]** | **+6.0% [+2.0, +17.1]** | **+13.3% [+8.7, +17.4]** |
| 40 pairs, timed work only | +13.6 [+1.8, +17.6] | +6.9 [+2.7, +17.5] | +13.8 [+9.2, +17.8] |
| Map phase, flush and delivery only | +28.3 | +24.9 | +27.8 |
| Map phase, sending / making data | +3.1 / +3.9 (both with 0 inside) | +1.6 / +2.1 | −0.1 / +0.9 |
| Booleans in turn, delivery | +23.6 | +22.8 | +34.8 |
| Maps in turn, sending | −23.3 | −24.3 | −0.2 [−11.6, +8.6] |
| Booleans before maps, whole phase (A/H) | −15.7 | −14.1 | **+13.7 [+10.6, +17.8]** |
| Booleans after maps, whole phase | −15.0 | −16.7 | **+31.7 [+27.5, +36.8]** |

A/H says the same as A/R in all three, H/R has 0 inside its interval on every whole phase, and A′/A is within ±3% on both judged phases (M2c's map phase is the largest, +3.0% [+0.9, +5.5]).

- *Not the clocks or the medians.* The clock around the whole phase sees the same loss, p10 to p95 move together, and making data costs the same.
- *Not the codec or the position.* It stays with delivery when the order is reversed and on 48 other sets of maps. Delivery takes 1.1 to 1.8 µs a message more in A for maps and for booleans in turn, though a Boolean array decodes to 16 KB and a small map to a few hundred bytes.
- *Not the collector, which was the guess.* With 64 MB held the heap drops about 10 times in 350 frames instead of 100, and the loss is all there.
- *The collector explains the parts that point the other way.* Under the default heap A's Booleans beat R before and after maps because A's collections are a fifth rarer there (heap peak about 6 to 6.8 MB against 8.6 to 9.5). Held memory removes that luck and A loses there too. The cheaper map sending in turn is the same thing: with R all 40 heap drops fall while maps are sent, with A only about 25 do. **So standalone native Booleans in the stock gate understate what this change costs.**

Evidence: `m2a.txt`, `m2b.txt`, `m2c.txt`, raw rows in `data/`.

**A cost of that size in A's delivery path.** v0.1.2 and `52ecaab` ran one listener's whole run of calls (up to 255) inside a single `xpcall`. The checkout starts every call's listener on a pooled coroutine, one `coroutine.resume` a message (`fast1` in `Protocol.luau`, `spawnListener` in `Signal.luau`), so that a listener may yield. `lab/resume.luau` and `lab/resume-cli.luau` time just that handover, pinned, three processes each (`resume.txt`, `resume-cli.txt`):

| Nanoseconds a call, median | Lune 0.10.4, interpreted / native | Stock `luau` 0.748, interpreted / `--codegen` |
| --- | --- | --- |
| Plain call | 6 / 3 | 3 / 2 |
| `xpcall` | 90 / 70 | 27 / 23 |
| Handover to an idle worker | **1,000 to 1,060 / 870 to 910** | **148 to 152 / 137 to 140** |

Lune replaces `coroutine.resume` with a function of its own scheduler, and it costs six to seven times the VM's. Studio showed 130 to 170 ns a delivery when this dispatch was introduced ([DESIGN.md](DESIGN.md), "Listener dispatch"), which agrees with the stock VM, not with Lune. This is a candidate cause, not yet a demonstrated one.

**A confound found on the way.** The checkout has Windows line endings in some files (`Collections.luau` differs from H in nothing else), R and H from Git have none. The worker's loader reads and rewrites source text, so the line endings change what loading leaves behind: 6,782 bytes of source. M3 therefore uses A with Unix line endings, and keeps A itself as one more side.

### M3 · Which part of the uncommitted work? (written before the runs)

| Field | Value |
| --- | --- |
| Split | `mkfac.py` divides H → A into Q (`Queue.luau` and the broadcast half of `Protocol.luau`), S (`Signal.luau`, `Invokes.luau`, the dispatch half of `Protocol.luau`) and L (everything else: `Dynamic.luau`, `Schema`, `Codecs/init`, `ReceiveModes`, `Config`, `init`; loaded and not used here). `fac<Q><S><L>` are all eight combinations, so each part is both added to H and removed from A. `fac000` is H byte for byte, `fac111` is A with Unix line endings. Controls: `fac11A`, a copy of `fac111`, and `refA00`, A as it is on disk |
| Coherence | Every combination must pass all of A's specs except those for features it does not have (`hybrids.txt`) |
| Runs | `pairs.luau native bm v`, ten sides ordered by Williams squares (`measure_sq.py`), 50 rounds each: M3a default heap, seed 71119; M3b 64 MB held, seed 71233 |
| Reading | A part's effect is the mean over its four matched pairs of log time, per round, then the median and bootstrap interval over rounds, for `middle.outer` and `turns.outer` |
| Prediction | S alone carries it: at least +3% with the interval above 0 in both runs, Q and L within ±3%. Line endings: no prediction |
| Stop | If no single part carries it in both runs, the cause is not demonstrated: no candidate |

**M3 coherence.** `hybrids.txt`: `fac111` passes all 29 of A's specs. Without S the eight that need listeners on their own threads (and dead callers) fail, without L `dynamic` and `probes`, without Q or L `broadcast` and `packet_boundary`, whose cases use `Data.Any` or the fixed broadcast. Nothing else fails anywhere, so no combination is a broken hybrid.

**M3 result: the cause is S, the listener dispatch, alone.** 1,000 processes, no failures (`m3a.txt`, `m3b.txt`).

| Effect on the whole phase | Maps, default heap | Maps, 64 MB held | Alternating, default heap | Alternating, 64 MB held |
| --- | --- | --- | --- | --- |
| **S, mean over four pairs** | **+16.2% [+14.7, +17.1]** | **+16.8% [+15.9, +17.6]** | **+12.2% [+9.6, +14.1]** | **+12.1% [+9.7, +14.6]** |
| S added to H | +17.4 [+15.1, +19.4] | +18.5 [+17.0, +19.2] | +12.7 [+9.6, +18.6] | +12.7 [+8.2, +15.3] |
| S removed from A | −14.9 [−16.0, −13.0] | −14.3 [−15.5, −13.2] | −11.9 [−14.0, −9.9] | −10.5 [−13.3, −8.3] |
| Q, queue and broadcast | −0.2 [−0.9, +1.2] | −0.5 [−1.0, +0.1] | 0.0 [−2.0, +2.8] | +0.5 [−0.4, +1.5] |
| L, loaded only | +0.4 [−0.6, +1.0] | 0.0 [−0.3, +1.2] | −2.7 [−3.7, −1.8] | −0.4 [−1.4, +1.5] |
| Identical copy | −0.2 | +0.3 | −0.1 | −0.3 |
| Line endings | −1.1 [−2.7, +0.6] | −0.1 | −0.3 | +1.3 |

As predicted, and every interaction is within ±2%. The confound was none. Two things to carry forward:

- S also makes Booleans *alone* 12.9% faster before maps and 18.5% faster after them under the default heap, and 15.1% and 28.9% slower with 64 MB held. The first is the lucky collection cycle. **A fix that takes S's cost away can take that luck away with it, and C0 counts that as a loss against A.**
- S is three files. `Invokes` is not on this path and `Signal`'s own `Fire` is not either, which leaves `fast1` and `spawnListener`. The candidate below tests exactly that.

### M4 · The candidate, and what the cause costs without Lune's `resume` (written before the runs)

**Candidate F** (`mkcand.py canF00`, `src/` `8ae1867c…27ba`, one file against A: `Protocol.luau`). A run of three or more calls to one listener is decoded and delivered in a loop on one pooled listener thread, inside one `xpcall`, as long as the listener returns without yielding. A's idle worker was the same thread for each of those calls already; F stops leaving and re-entering it between them. When a listener yields or raises, the rest of the run goes the way it does in A, one handover a call. The suspended thread lets go of the packet, and stops when its own call is over. `Signal.luau` (the pinned Nuntiare copy), the wire format and every public behaviour stay as they are.

*Checked before any timing.* A new spec, `tests/Spec/shared_run.spec.luau`: one handover for a run, yields at every position, errors before and after a yield, listeners added, replaced and removed part way, nested delivery on the same event, 0 to 6 arguments with holes, refilled rows, damaged packets, memory, a cancelled thread. A passes it too once the handover counts are taken out, so it describes A's behaviour. `lab/mutants.py`: 8 of 11 broken versions fail it. The three survivors behave the same (a loop that outlives its call finds its packet gone, and a decode error that is dropped is raised again by the per-call path); the explicit checks stay so that a hostile call is not decoded twice. `lab/differential.luau`: 40 random sessions leave identical logs on A and F (63,368 calls, 518 yields, 432 listener errors, 348 listener changes, 458 damaged packets), and it tells A from R at the second entry.

| ID | Question | Runs | Prediction |
| --- | --- | --- | --- |
| M4a, M4b | How much of A/R is Lune's own `coroutine.resume`? | `mkcli.py` bundles each tree, the same data and the same main block into one file for the stock `luau` 0.748 command (`--codegen -O2`), with a sweep of one-byte calls by run length. A, A′, F, R, 48 rounds, default heap (seed 72101) and 64 MB held (seed 72211) | Run sweep at 240: A about 140 ns a call over R, F within 25 ns of R, runs of 1 and 2 the same in A and F. Map phase A/R +2 to +5%, not +15 to +20% |

This is a closer stand-in for Roblox than Lune, not Roblox. It decides nothing about the gates.

**F is frozen** at `src/` `8ae1867c…27ba`. `tools/verify.luau` from its own root: exit 0, every spec on source and minified builds (`verify-canF00.log`). 240 more differential sessions: identical (364,564 calls, 3,834 yields, 2,858 damaged packets; `differential.txt`).

### M5 · Confirm F on the archived worker (written before the runs)

| Field | Value |
| --- | --- |
| Workload | M1's, unchanged: `coexist.luau` (`ff66fd62…b928`), native, maps, default heap |
| Sides | A, A′, F, R. Two blocks of 48 rounds, all orders twice, seeds 73013 and 73127 |
| Target | `turns.total` (primary) and `middle.ms`: F/A at least −5% with the interval below 0 in both blocks, A′/A showing nothing like it |
| Must not get worse than A | Booleans before maps, Booleans after maps, under C0: a loss is at least +3% with the interval above 0 in both blocks and not in A′ |
| Prediction | Both targets met. **Booleans before and after maps get worse than A and land on R**: M3 showed that A's lead there is the collection cycle the handovers happen to set off |
| Then | If a protected phase is a C0 loss, C0 gives it one specific explanation to test, not a rerun. A default-heap loss counts whatever causes it. If that stands, F is not adopted, the gates are still recorded if F is otherwise credible, and the patch is kept |

**M4 result: most of the size is Lune's, and one prediction failed.** 384 processes on the stock VM, native code, equal bytes (`m4a.txt`, `m4b.txt`). Default heap, then 64 MB held:

| Stock `luau`, `--codegen` | A/R | F/A | F/R |
| --- | --- | --- | --- |
| Whole map phase | +5.9 [+5.0, +8.5], +2.8 [+1.7, +4.5] | −2.1 [−3.5, −0.9], −1.0 [−2.4, +0.2] | +4.1, +1.1 |
| Whole alternating phase | +10.4 [+6.6, +13.0], +8.5 [+6.3, +16.6] | −1.6 [−6.9, +1.5], −1.3 [−5.3, +1.6] | **+7.2, +9.2** |
| Booleans before maps | +16.7 [+12.3, +24.6], +3.3 | −7.2 [−12.9, +0.7], −1.8 | +10.3, +0.5 |
| Booleans after maps | +15.6 [+10.3, +20.3], +3.3 | −4.5 [−9.1, +0.8], −0.4 | +8.4, +2.6 |

| One-byte calls, ns each, default heap | 1 | 2 | 3 | 4 | 8 | 16 | 60 | 240 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| R | 287 | 168 | 128 | 115 | 83 | 66 | 52 | 48 |
| A | 269 | 248 | 233 | 233 | 219 | 214 | 209 | 206 |
| F | 273 | 254 | 242 | 216 | 134 | 97 | 68 | 59 |

- *As predicted:* a handover costs A 158 ns a call in long runs, F gets within 12 ns of R, and the map phase is 3 to 6% over R, not 15 to 20%.
- *Not predicted:* alternating traffic stays about 10% over R on this VM and F does not bring it back. The handover explains the Lune result, not this remainder. M6b looks for it.
- *For the record:* F's cutoff is too low. Runs of 3 cost it +1.7% and +9.6% [+7.8, +12.4], and it earns its table back from 4.

**M5 result: both targets met, and F fails on what it had to protect, as predicted.** 384 processes (`m5-1.txt`, `m5-2.txt`). Blocks 1 and 2:

| Native Lune, default heap | F/A | A′/A | F/R |
| --- | --- | --- | --- |
| **`turns.total`** | **−11.3% [−15.5, −7.5], −12.0% [−15.6, −9.0]** | +1.3, +2.9 [−0.4, +5.1] | +0.2, −0.6 |
| **`middle.ms`** | **−13.7% [−15.2, −12.8], −13.5% [−15.4, −12.0]** | −0.5, +1.5 | +3.1 [+2.0, +5.4], +0.3 |
| Booleans before maps, total | **+4.1% [+1.7, +7.4], +5.7% [+3.0, +10.7]** | −0.1, +1.8 | +2.9 [+0.3, +5.7], +0.4 |
| Booleans after maps, total | **+27.8% [+23.4, +29.8], +25.0% [+21.5, +27.1]** | +0.2, −0.9 | +4.9 [+2.2, +9.0], +2.2 |

Two more blocks of A/R come with it: `turns.total` +12.4% and +11.3%, `middle.ms` +20.8% and +17.8%. Taking out the handover and nothing else takes out the whole difference on both endpoints, which is the second demonstration of the cause after M3. It also takes out A's lead on Booleans, so F is R again in every phase. **By C0 the Boolean rows are regressions against A, in both blocks and with a quiet control. F does not qualify.** Heap drops per Boolean frame go from 0.43 to 0.48 and the peak from 4.4 to 9.6 MB.

### M6 · What is left to record (written before the runs; none of it can qualify F)

| ID | Question | Runs | Prediction |
| --- | --- | --- | --- |
| M6a | The one explanation C0 allows for F's Boolean loss: is it the collection cycle? | `pairs.luau native bm v 64`, A, A′, F, R, 48 rounds, seed 74101 | With 64 MB held F is *faster* than A on `before.outer` and `after.outer`, by what S cost there in M3b. Whatever it shows, the default-heap loss counts |
| M6b | Which part leaves alternating traffic 10% over R on the stock VM, when F does not fix it? | The eight `fac` trees, F and R as `cli0.luau --codegen`, Williams squares, 50 rounds, seed 74203 | None made. Reported only |
| M6c | What does the unchanged gate say? | The loop of `U5_PROMPT.md` §U5f, AB and BA, A as baseline, F as candidate, 5%, `CELER_PINNED` unset. Two orders, no third | It cannot see the mixed-traffic gain (it has no such workload). Native Booleans at about +5% may fail it |

Studio is **not** run for F: the plan needs a candidate that can still qualify, and this one cannot.

**M6 result.**

*M6a, 64 MB held* (`m6a.txt`): **as predicted, it is the collection cycle.** F/A is −13.9% [−15.2, −11.5] on Booleans before maps and −23.7% [−26.4, −21.4] after them, −12.8% on the map phase and −9.0% on the alternating phase. F/R is within 3% everywhere. F does less work for every phase, and under the default heap loses Booleans to the cycle A happens to fall into. C0 still counts the default-heap loss.

*M6b, stock VM by part* (`m6b.txt`, 500 processes). S is again the only part above the noise on both judged phases, at the size the handover predicts: maps +2.8% [+2.1, +3.4], alternating +5.6% [+3.0, +7.6]. F/A is −3.0% [−4.0, −1.2] and −3.5% [−9.8, −0.5]. The rest of A/R there is H/R, +3.1% [+1.6, +5.3] and +6.0% [+1.4, +8.2]: older than the uncommitted work, and not there in Lune (M1: −1.5% and +0.9%). One block, no identical copy among its ten sides (an omission in my plan), bundles of different size: **inconclusive, and not pursued**.

*M6c, the gate* (`gate/`, files byte-identical to the checkout's, two orders, no third): **AB exit 1, BA exit 0. Not passed.**

| Flagged or close | AB | BA |
| --- | ---: | ---: |
| Native Booleans | **+7.87% SLOWER** | +2.37% |
| Native Numbers | **+6.64% SLOWER** | +0.94% |
| FiveArgs, interpreted / native | −38.8% / −67.6% | −38.6% / −67.6% |
| Native Vectors, Entities, Entities (AoS) | −32.9%, −17.2%, −16.2% | −30.6%, −19.8%, −16.9% |
| Rows more than 5% faster / slower | 18 / 2 | 15 / 0 |

The faster rows are Lune's handover price going away and must not be quoted as Roblox gains.

### M decision, 12 December 2026 (`build/mixed-traffic-3f7a1c/`)

**The difference is real, its cause is known, and nothing is adopted.** `src/` is still `062d6afa…9393`.

| Condition | Result |
| --- | --- |
| Both endpoints repeat | yes, four blocks of the archived worker: `turns.total` +14.9, +12.7, +12.4, +11.3%; `middle.ms` +18.9, +19.5, +20.8, +17.8% |
| Revision | the uncommitted work after `52ecaab`. `849ddb8..52ecaab` is clean in Lune |
| Mechanism | one handover to a listener thread a message, where v0.1.2 entered one `xpcall` a run of up to 255. Added to H and removed from A in M3, and removed alone by F in M5 |
| Size outside Lune | about 0.15 µs a message (stock VM; 0.13 to 0.17 in Studio when it was introduced) against about 0.9 µs or more in Lune. There the map phase is 1 to 3% dearer for it, not 16% |
| F: correctness, `tools/verify.luau`, differential | pass |
| F: at least 5% on the endpoints, both blocks | pass, −11.3 and −12.0%, −13.7 and −13.5% |
| F: Booleans before and after maps | **fail**, +4.1 and +5.7%, +27.8 and +25.0% |
| F: both gate orders | **fail**, exits 1 and 0 |
| F: the wider 24 workloads under C0, interpreted mixed traffic, Studio | **not run**: F could no longer qualify |

**What not to repeat.** The map encoder, the queue, the loaded-only code and the line endings were each tested and are not the cause. The collector is not the cause of the loss either; it only decides who wins on Booleans alone. Do not tune F's module size, table or cutoff until its Booleans land on the fast cycle.

**What stays uncertain.** Native Roblox was not measured, nor F in interpreted Studio. Alternating traffic on the stock VM keeps about 6% over R that no part of the uncommitted work explains. Delivery in Lune costs 1.1 to 1.8 µs a message more under the default heap, where the bare handover costs 0.9; the rest was not split. That `Booleans` in the stock gate flatters every tree with this dispatch follows from M2c, M3b and M6a, and was not tested on the gate's own worker.

**D3.** Frozen, and its reopening condition is unchanged. Two things would matter to a future opt-in study. Its failing row, Booleans after maps against A under the default heap, is the row where F, which only removes work, also "loses" 25 to 28%: that comparison can be decided by A's collection cycle alone. Whether it was for D3 is not known. And such a study should report R, 64 MB held and the stock VM beside the default heap from the start. Neither point makes D3 pass.

**What is kept.** `candidate/shared-run.patch` (`7f8475fd…6348`: `Protocol.luau` and the new spec, `git apply -p1` from the root), both files as tested in `candidate/files/`, hashes in `files.sha256`. A future version should raise `SHARED_RUN` from 3 to 4 and then be tested as a new candidate. The diagnostics are `mkpairs.py`, `mkfac.py`, `factor.py`, `mkcli.py`, `lab/differential.luau`, `lab/mutants.py`, with `data/` holding every row and order. `build/` is ignored by git: do not clean it.

**Next step, one:** time F and A in interpreted Studio on runs of small calls (one-byte and five-argument events, 60 or more a frame), where the handover is most of the cost: 206 against 59 ns a call on the stock VM. That is F's real case, not mixed maps. If it is worth at least 5% there, it needs a decision on the Boolean rows, which the rules here forbid and which is not for the person running the benchmark to waive. If not, close F.

**To repeat** (Git Bash, from the study's directory; every run refuses to overwrite): `python mk.py`, `python mkpairs.py`, `python mkfac.py`, `python mkcand.py canF00`; blocks with `run.sh`, `run_sq.sh`, `run_cli.sh` and `run_cli_sq.sh` as listed in `seq2.sh` to `seq6.sh`; tables with `report.py` and `factor.py`.

## SR1 · Is F worth it on small events in Roblox? 13 December 2026

Takes up the "next step" of the M decision: F against A in interpreted Studio, on runs of small events. **Diagnostic only.** F has already failed two protected Boolean phases and one gate order in native Lune, and nothing measured here can qualify it. No gate is run, D3 is not touched, and `src/`, Nuntiare and the earlier patches stay as they are.

### SR1 plan (written before any session)

| Field | Value |
| --- | --- |
| Directory | `build/shared-run-studio-9d2e61/` (git-ignored, do not clean). Paths below are under it |
| Trees | Copies of the M-series' frozen trees, checked by `setup.py` against its `sources.json` and `candidate/files.sha256`: A `refA00` and A′ `refA01`, `src/` `062d6afa…9393`; F `canF00`, `8ae1867c…27ba`. Only `Protocol.luau` differs, A plus `shared-run.patch` gives F, and the checkout is still A. `SHARED_RUN` stays 3 |
| Harness | `studio/study.py`, with the place, pin and session checks of D3's `map_fresh.py` unchanged. Own place, own Studio, one fresh Play session a tree, every setting on auto |
| Boundary | `_dispatchBatch` is looked up for every run, so the harness wraps it from outside, the same way in every tree: two clock reads around decoding and delivering **one whole run**, none inside the loop. No source is changed. The engine's remote, `receivePacket` and the packet header are outside it |
| Question | Does the receiver spend less time on a long run of small events with F, and how many microseconds a step is that? |
| **Primary** | Client receiving (that is where a game has long runs of one event: from its server), real reliable remotes, 240 one-byte events a step in one packet, one synchronous listener that stores the value. A session's number is its **median over 100 steps** after 20 warm-up steps |
| Secondary, real | Runs of 60; five separate `u8` arguments at 240 and 60; a listener with modest work (a lookup, a clamp, a `Vector3` step, a tally); eight listeners (F does not take its path there: the control). All of it also with the server receiving, kept apart |
| Secondary, direct | `signals/Benchmark.luau`'s batch case: bytes handed to the event's own dispatch, 960 messages a sample in runs of 1, 2, 3, 4, 8, 16, 60, 240; `u8`, five `u8`, eight listeners; in the server's and the client's VM |
| Safety | Sessions of their own, whole simulated frames of 250 messages, default heap. Server VM: 1,000 Booleans before maps (60 frames), 350 changing `mixed` map frames, the same Booleans after (60). Client VM: 1,000 Numbers alone (100) |
| Checked, outside the timers | Every value, its order, argument position and count, in every listener; the length of every run, the bytes each run consumed and that the packet ends there; per cell one untimed step that reads the call stack in the listener (F must show its shared loop for every call, A never) |
| Must fail first | Sessions with a message dropped, doubled, dropped and another doubled, changed, swapped with another, its arguments reversed, and a listener that raises (Celer catches that), in both directions and on A and F. Clean sessions beside them must pass |
| Untimed | `behave`: a yield at each of six positions, errors, an error after a yield, a disconnect, a replacement, a listener added and the first removed, a nested delivery, over real remotes both ways. `profile`: Script Profiler on server and client, to see that the dispatch functions ran interpreted |
| Order and size | 12 blocks of A, A′, F, all six orders twice, `live` shuffled with seed 90121, `safety` with 90233. 72 sessions |
| Analysis | Change of F, and of A′, against A **within a block**: median of 12, 95% sign interval (the 3rd to the 10th, 96.1%). Savings in microseconds the same way. A session is one sample; steps and messages never are. p50, p95 and mean per session |
| Screen for further work | Primary F/A at least 5% lower, interval below 0, and nothing comparable in A′/A or in F/A with eight listeners. Savings at 240 and 60 calls are reported whatever the percentage |
| Safety reading | A row of F/A at +3% or more with an interval above 0 and nothing like it in A′ is flagged. One set of blocks is not C0's two, so it is a flag and not a C0 regression |
| Prediction | Stock VM: 206 against 59 ns a call at 240. So the primary at −40 to −60%, 25 to 40 µs a step at 240, a quarter of that at 60, less in per cent with five arguments or work, 0 with eight listeners, a small loss at runs of 3. Safety rows within noise |
| Stop | Wrong mask, place, source or session, or any wrong message: stop. Harness faults found before the first block are fixed and logged; after it, the study is void and is logged as that. No block is repeated or added, no third kind of run |
| Evidence | `setup.py`, `sources.json`, `studio/run/` (`meta.json` with the harness hashes, `faults.txt`, `behave.txt`, `profile.txt`, `live/`, `safety/`, `*-report.txt`, `*-summary.csv`) |

**SR1 shakedown** (five throwaway places, `studio/shake1` to `shake5`; no number in them is evidence). Fixed on the way, all in the harness: the place's `SignalBehavior` cannot be read from a script, so the session observes a `BindableEvent` instead (Immediate); `cases.luau` registers every event under one name unless told otherwise, which stopped the first safety session at its second event; the changed value failed in the direct sweep before the live cells were judged, so the sweep got a fault of its own; a client profile is longer than the 100,000 characters Studio's server hands out, so it is filtered to the tree first. Each session now also records how busy the whole PC was: a Roblox player, Discord and an unrelated Studio that belong to someone else are running and stay running. Every fault then failed and every clean session passed. One block of each kind ran to the end; plan, sizes and screen are unchanged.

**Frozen:** `studio/run/meta.json`, place `CelerSR-1d7654ad.rbxl` (`eb4dbf5a…4f9b`), `Study.luau` `0f9d677f…38c6`, `Study.server.luau` `7821af6b…6508`, `Study.client.luau` `00c8f407…d3b6`, `study.py` `17c0e7ac…cdd9`. Sequence: `seq.sh`.

### SR1 result, 13 December 2026

`seq.sh` ran once, start to end, exit 0. 36 live and 36 safety sessions, 12 whole blocks each, nothing repeated or left out. Every mask read back `0x5555` before and after every session, and place, session and sources matched every time. Each tree made 7,948,800 real deliveries, every value, order, argument position, run length and packet end right.

- *Harness.* All 20 spoiled sessions failed at the spoiled message, on A and on F. Both clean ones passed (`faults.txt`). A listener that raises inside Celer's `xpcall` is seen as a missing message.
- *Behaviour* (`behave.txt`). 12 scenarios each way over real remotes: the same logs and warnings on A, A′ and F.
- *Path.* A hands over once a call at every run length. F does so for runs of 1 and 2, and once a run from 3 on. In the live cells the call stack showed F's shared loop for every call to a single listener, and never in A, A′ or with eight listeners. Every timed packet was one run of the declared length.
- *Interpreted.* The native check read 0.95 to 1.05× in both VMs. The profiler sampled 21 to 25 of each tree's functions on each side, `fast1`, `run1`, `runShared`, `spawnListener` and the `u8` decoder among them, none native (`profile.txt`).

**Real remotes, receiver's decode and delivery of one step.** Session p50, then the median over 12 blocks of the change [95% sign interval]:

| One step | A | F/A | **Saved a step** | A′/A |
| --- | ---: | ---: | ---: | ---: |
| **Client, 240 `u8` (primary)** | 63.2 µs, 263 ns a call | **−42.9% [−47.6, −40.4]** | **27.0 µs [25.4, 29.1]** | +0.2% [−3.7, +2.9] |
| Client, 60 `u8` | 24.5 µs, 409 ns | −14.8% [−18.1, −7.5] | **3.3 µs [1.7, 5.1]** | −1.1% [−4.4, +4.7] |
| Client, 240 × five `u8` | 121.4 µs, 506 ns | −20.2% [−28.2, −18.3] | 23.9 µs [22.5, 38.5] | −0.6% [−4.0, +0.4] |
| Client, 60 × five `u8` | 39.5 µs, 658 ns | −5.9% [−7.8, −1.2] | 2.4 µs [0.4, 3.2] | −1.8% [−3.9, +4.4] |
| Client, 240 `u8`, working listener | 102.0 µs, 425 ns | −26.2% [−28.5, −24.1] | 26.9 µs [24.8, 29.8] | +0.4% [−2.4, +9.9] |
| Client, 240 `u8`, eight listeners (control) | 430.3 µs | +0.5% [−6.2, +5.8] | −2.1 µs [−24.8, +28.5] | +1.5% [−2.7, +15.2] |
| Server, 240 `u8` | 61.7 µs, 257 ns | −39.8% [−42.0, −37.8] | 24.6 µs [22.6, 26.3] | −0.2% [−3.1, +3.5] |
| Server, 60 `u8` | 24.6 µs, 410 ns | −10.4% [−15.1, −8.2] | 2.5 µs [2.1, 3.6] | +0.4% [−4.1, +3.2] |
| Server, 240 × five `u8` | 121.8 µs, 507 ns | −21.0% [−22.4, −18.0] | 25.5 µs [21.3, 27.2] | +0.2% [−3.9, +2.5] |
| Server, 60 × five `u8` | 39.9 µs, 664 ns | −8.4% [−9.6, −2.5] | 3.3 µs [1.0, 3.9] | −0.7% [−4.2, +2.7] |
| Server, 240 `u8`, working listener | 105.3 µs, 439 ns | −28.3% [−36.3, −27.0] | 29.4 µs [27.8, 41.4] | −0.8% [−4.0, +1.6] |
| Server, 240 `u8`, eight listeners (control) | 429.9 µs | +1.5% [−2.6, +7.1] | −6.8 µs [−30.3, +11.1] | +0.1% [−0.8, +1.7] |

Primary p95: A 118.0 µs, F −47.1% [−53.8, −35.4], 55.9 µs saved [37.5, 62.3], A′ 0.0% [−8.7, +17.5]. Its mean: 34.6 µs saved [29.2, 36.7]. p95 and mean of every row are in `live-summary.csv`. All 12 blocks favour F on the primary, from −34.7 to −50.0%.

*Absolute size.* 27 µs is 0.16% of a 16.7 ms frame, and 3.3 µs is 0.02%. The saving is about 112 ns a call at 240 but only 55 ns at 60. The direct control below gives 127 to 134 ns at both, so on real packets something costs F part of it on short bursts. That was not looked into.

**Direct decoder, no remotes**, F/A by run length, 960 messages a sample:

| Run of | 1 | 2 | 3 | 4 | 8 | 16 | 60 | 240 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Server VM, `u8` | +1.5 | +0.6 | **+3.0 [+0.5, +8.1]** | −8.7 [−13.3, −1.0] | −32.9 | −44.3 | −56.5 | −58.2 |
| Client VM, `u8` | −0.1 | −1.1 | +3.7 [−0.4, +9.1] | −6.5 [−14.1, −3.0] | −31.9 | −42.8 | −55.5 | −59.2 |
| Server VM, five `u8` | −0.9 | −1.6 | +3.7 [−2.4, +9.6] | −2.6 [−4.7, +1.4] | −14.9 | −22.5 | −28.7 | −29.9 |
| Client VM, five `u8` | **+7.8 [+1.6, +12.2]** | +4.7 [−1.8, +9.3] | **+5.8 [+2.9, +10.2]** | +2.2 [−6.7, +5.0] | −13.9 | −20.3 | −29.1 | −30.4 |

From 8 on every interval is below 0. The handover costs about what the stock VM said: at 240, 224 ns a call in A against 92 in F, where that VM gave 206 against 59. Runs of 3 cost F time here too. One `u8` gains from 4, **five arguments do not gain at 4** and do at 8; nothing between was measured. The client's +7.8% at runs of 1 was not predicted, A′ there spans −3.4 to +8.1%, and it is one of 48 rows: unexplained. Eight listeners: medians from −3.2 to +2.4%, one of 16 intervals without 0 (server, runs of 2, −1.9%).

**Safety, simulated whole frames, default heap. No row is flagged, and that does not clear F.**

| p50 of a frame | A | F/A | A′/A |
| --- | ---: | ---: | ---: |
| Server VM, Booleans before maps | 4,058 µs | +2.0% [−14.7, +29.3] | −2.7% [−7.8, +8.9] |
| Server VM, changing maps | 1,985 µs | −5.7% [−8.7, +0.8] | −0.3% [−7.4, +11.7] |
| Server VM, Booleans after maps | 3,884 µs | −3.6% [−14.1, +27.5] | −4.3% [−14.2, +8.0] |
| Client VM, Numbers alone | 3,076 µs | −4.2% [−12.8, +19.2] | +0.8% [−12.5, +16.8] |

Single blocks run from −23 to +46% on Booleans and to +74% on Numbers, where A′ reaches +42% in the same block (`sensitivity.txt`). **Inconclusive:** these sessions could not have seen the 25 to 28% that F loses on Booleans after maps in Lune, let alone 5%.

**Prediction against result.** Right: the primary (−40 to −60%, 25 to 40 µs), less with arguments or work, nothing with eight listeners, a small loss at 3. Wrong: 60 calls save an eighth of what 240 do, not a quarter.

**Limits.** One PC, one client, local remotes, interpreted code only. Native Roblox was not measured. Other programs of the PC's owner kept it 27 to 63% busy, and the load fell in block 11. Without that block the primary is −42.5%. The times leave out the engine's remote and `receivePacket`, which F does not change, so F's share of the whole receiving cost is smaller than the percentages here. The intervals are not corrected for the number of rows; only the primary was declared to decide.

### SR1 decision

| Screen | Result |
| --- | --- |
| Primary at least 5% lower | pass, −42.9% |
| Interval below 0 | pass, [−47.6, −40.4] |
| No comparable control effect | pass, A′ +0.2%, eight listeners +0.5%, both with 0 inside |
| Absolute saving reported | 27.0 µs at 240 calls, 3.3 µs at 60 |

**F clears the screen for further work and stays rejected.** Its native Boolean losses and the failed AB gate are as they were, and a Studio gain cannot qualify it. Nothing was adopted, no gate was run, and `src/` is still `062d6afa…9393`.

**What it justifies: one separate candidate, G. Not built here, and for its own decision.**

| G | Outline |
| --- | --- |
| Idea | Cheap scalar calls share a listener thread. Everything else keeps today's path, so expensive decodes keep their handovers |
| Eligible, settled when the schema is compiled | One to five arguments, each a codec that **marks itself** as a plain scalar: the fixed-width numbers and `Boolean`. No instances. The mark has to be on the codec: `fixedSize` is not enough, since a struct, a `CFrame` or anything else that allocates can have one. No byte count and no list of workload names |
| Not eligible | Arrays, maps, structs, strings, buffers, optionals, unions, `Any`, refilled, views, columns, anything of variable size or that allocates. They take A's per-call loop |
| At run time | The existing checks for one listener and no rate limit. **Runs of 8 or more**, fixed in advance: at least 4 was the requirement, and 4 does not pay with five arguments. Do not tune it afterwards |
| Kept from F | Every fallback for a yield, an error, a changed listener set, nested delivery and a decode error, the released packet, `shared_run.spec.luau`, the mutants and the differential test |
| Must pass | Fresh correctness tests, including that each ineligible schema never shares; native Booleans before and after maps and Numbers against A and A′; mixed traffic; the 24 workloads under C0; this study's live cells; the gate in both orders |
| Main risk | The code is still loaded, and loading alone has moved the collector's cycle before (D1). If a protected row fails, G is closed, not rearranged |
| What it cannot do | Fix mixed maps and Booleans, which by design keep the handover. F's gain there is not G's |

**What not to repeat.** This study, a third gate for F, or F with another cutoff.

**Evidence:** `build/shared-run-studio-9d2e61/`: `studio/run/` with `live/` and `safety/` (every session with its raw steps, masks and PC load), `live.log`, `safety.log` (the tables), `live-summary.csv`, `safety-summary.csv`, `faults.txt`, `behave.txt`, `behave-*.json`, `profile.txt`, `profile-*.json`, `sensitivity.txt`, `meta.json`. The plan's `*-report.txt` are those two `.log` files.

**To repeat** (Git Bash, from that directory, with Studio's MCP server on; runs refuse to overwrite): `sh shake.sh <new dir>`, then the commands of `seq.sh` with `--dir <new dir>`.

## SR2 · One trial of selective listener batching (G), 13 December 2026

Carries out the G outline at the end of SR1, once. A long run of cheap scalar calls shares a listener thread; every other event keeps today's path. F, D3 and the calibration are not touched, and F is not rerun.

### SR2 plan (written before G existed and before any timing)

| Field | Value |
| --- | --- |
| Directory | `build/selective-run-c8a926/` (git-ignored, do not clean). Paths below are under it |
| Trees | `mk.py`: A `trees/refA00` and A′ `trees/refA01`, all 132 tracked and untracked files of the checkout, `src/` `062d6afa…9393`. No drift in `src/`, tests, benchmarks or tools since the M-series snapshot; two docs grew by the M and SR1 records and two prompts are new (`sources.json`). G `trees/canG00` is A plus `mkcand.py`'s edit. F's patch, the D3 worker, the M5 worker and the SR1 harness were checked against their recorded hashes and are copied, not changed |
| Hypothesis | Runs of 8 or more calls whose arguments are all plain scalars keep F's Studio receiver gain, while maps, arrays and everything else cost what they cost in A, because they take A's path |
| Eligible | Settled once in `makeEventDispatch`, from the compiled codecs: one to five arguments, every one with a `primKind` in an explicit list: `u8 u16 u32 i8 i16 i32 f16 f32 f64 bool`. No tag or an unknown tag is not eligible (`Data.fixed` and literals have none), and no size is looked at |
| At run time | A's checks for one listener and no rate limit, then the run's own count. **`SHARED_RUN` is 8 and stays 8** |
| Changed files | `src/Protocol.luau` only, and specs. `Signal.luau`, the Nuntiare pin, the wire format and the public API stay |
| Checks before any timing | `tests/Spec/shared_run.spec.luau` rewritten for G; `lab/differential.luau` with long eligible runs of one to five arguments, at least 240 sessions, counting calls that really went through the shared loop; `lab/mutants.py` with broken eligibility, threshold, resume index and delivery; `tools/verify.luau` from G's root. Then the source is frozen |
| **1. Early stop** | Native Lune, default heap, automatic settings, fresh processes, pinned and read back for parent and child. Two blocks of 48 rounds, A, A′, G in all six orders eight times each. `c1`, `c2`: M5's `coexist.luau native maps`, seeds 81013 and 81127. `n1`, `n2`: `worker.luau`, native Booleans and Numbers alone, seeds 81211 and 81331 |
| Protected | `before.total`, `middle.ms`, `after.total`, `turns.total`, and the frame time of Booleans and of Numbers alone. G/A within a round, median, 95% bootstrap over rounds, with the absolute change |
| **2. C0** | *Regression*: at least +3% with the interval above 0 in both blocks, and A′ does not do the same. **One closes G.** *Clean*: median under +3% in both blocks. Anything else is *inconclusive*, and withholds adoption. The four blocks run whatever the first shows. No block is repeated or added; held heap, the release and F excuse nothing |
| **3. Studio, only if all six are clean** | SR1's harness adapted: own place, own Studio, interpreted, fresh sessions, real reliable remotes, the same `_dispatchBatch` boundary. Faults, behaviour, direct sweep, profiler, then 12 blocks of A, A′, G (all six orders twice) each for live (seed 90361) and safety (seed 90473). 20 warm-up and 100 timed steps |
| **4. Primary** | Client receiving 240 one-byte events a step, one synchronous listener: G at least 5% below A, 95% sign interval below 0, nothing comparable in A′ or with eight listeners. Reported with microseconds saved, p50, p95, five arguments, runs of 60, a working listener, and the short-run crossover |
| **5. Only for a winner** | The other 22 rows of the 24-workload matrix (Booleans and Numbers native come from `n1`, `n2`): two blocks of 48 rounds under C0, seeds 82003 and 82129. Then the unchanged 5% gate, AB and BA, A as baseline, `CELER_PINNED` unset. Both must exit 0. Two orders, no third |
| Adopt | Only if correctness, all protected rows, the primary, the matrix and both gates qualify. The working `src/` is not changed by this study either way |
| Prediction | The primary at about F's −43% and 27 µs. Maps and alternating traffic level with A, not F's gain. Booleans and Numbers alone run no line of G's loop, so any change there comes from what the extra code leaves in a nearly empty VM: D1 was lost to exactly that, and it is the likeliest way for G to fail |
| Stop | Wrong mask, hash, child affinity or a failed worker stops a block, and the block is logged as void. A correctness fault found after the freeze ends the trial. No edit of `src/` after the first timed process |
| Evidence | `sources.json`, `snapshot.sha256`, `status-start.txt`, `diff-start.patch`, `data/`, `confirm/`, `studio/run/`, `gate/`, `candidate/` |

**SR2 freeze, before any timing.** G is `src/` `b54b9382…a0f4`, one file against A: `Protocol.luau` (`818dd1c0…f8d4`). `fast1` to `fast5` take one more argument, settled per event; `fast0`, the six-argument path and every loop over single calls are A's lines. Nothing in `src/` was changed after the spec first ran.

- *Spec* (`candidate/files/tests/Spec/shared_run.spec.luau`). Both directions. Handovers for 1, 3, 4, 7, 8, 9, 60, 240, 255, 256, 262, 263 and 600 calls (262 is one shared run and a tail of seven alone), seven and seven with another event between them, ten plain kinds, 29 other kinds that never share (alone, before and after a plain one, at 240 calls), no argument, six arguments, two listeners, `Once`, rate limits. Yields, errors, late errors, five changes of the listener set and nested runs in the first, middle and last call for one to five arguments. A second event ends the packet, so a wrong offset shows. Damaged packets, with each Boolean decode counted. With its handover counts off it passes on A; with them on, A fails at the first run of 8.
- *Differential* (`lab/differential.luau`, `differential-*.txt`). 400 random sessions leave the same log on A and G: 874,786 calls, 5,172 yields, 4,654 damaged packets. G shared 3,472 runs, 96 or more in every arity and group of 100 sessions, 881 of them left early; A none.
- *Faults* (`lab/mutants.py`, `mutants.txt`). 33 of 36 broken versions fail the spec, eligibility, threshold, index and delivery among them. The other three drop the check of `left`; they behave the same because the packet is gone by then, and each fails once that second guard is removed too. A version that swallowed a decode error, and so read the damaged call twice, passed at first; the decode count was added for it.
- *`tools/verify.luau`* from G's own root: exit 0, source and minified (`verify-canG00.log`).

### SR2 result, step 1, 13 December 2026

`seq2.sh` ran once, start to end: `c1`, `n1`, `c2`, `n2`, 864 fresh processes, no failure, nothing repeated. Every parent and child mask read `0x5555`, and sources and workers had their hashes after each block. Payload sizes were equal on all sides. The coexist worker checked every value in the first and last frame of each phase and the count in every frame; the standalone worker checked counts only. Two smoke runs before it used A and A′ only.

| Native Lune, default heap | G/A, block 1 | G/A, block 2 | Absolute | A′/A | C0 |
| --- | ---: | ---: | ---: | ---: | --- |
| Booleans before maps, 60 frames | −2.4% [−3.7, +0.1] | −1.3% [−2.3, +0.9] | −3.0, −1.6 ms | −0.5, +1.9% | clean |
| Changing maps, a frame | +0.6% [−0.8, +1.4] | +0.3% [−0.3, +1.4] | +0.011, +0.005 ms | −1.0, +0.3% | clean |
| **Booleans after maps, 60 frames** | +1.6% [−1.8, +4.7] | **+4.6% [+1.5, +7.6]** | +1.7, +4.8 ms | −1.6, −1.5% [−2.4, +4.2] | **inconclusive** |
| Alternating, 40 pairs | +0.9% [−2.4, +3.3] | +1.6% [−0.1, +3.3] | +1.2, +2.2 ms | −0.6, +0.9% | clean |
| Booleans alone, a frame | +0.1% [−3.6, +3.8] | −0.7% [−3.3, +3.1] | +0.001, −0.013 ms | +3.0, +0.1% | clean |
| Numbers alone, a frame | +1.2% [−2.0, +3.6] | +0.9% [−1.5, +3.8] | +0.037, +0.028 ms | −0.1, +2.0% | clean |

- *The open row.* One block of two is at +3% or more with its interval above 0, and A′ shows nothing. That is neither C0's regression nor clean. In block 2 it is about 0.08 ms a frame of 250 messages, or 0.32 µs a message. Enqueue is level (+0.4 and +0.1%), so the time is in flush and delivery. The phase's median frame, not a declared row, reads +2.8% [+1.1, +6.0] and +5.0% [+2.2, +9.2]: it leans the same way in both blocks.
- *What runs there.* A Boolean array is not eligible, so G takes A's loop after one test a run. What else differs is the code and the tables that were loaded. This is the risk the plan named, but the cause was not tested, and by the rules it cannot excuse the row.
- *Against F.* F lost 25 to 28% on this row and gained 11 to 14% on maps and alternating traffic. G does neither, which is what selecting by argument kind was for.
- *Heap.* Drops a frame before, after and in turn: A 0.52, 0.50, 0.49 and G 0.48, 0.50, 0.47. Peaks are within 3% (`c0-step1.txt`, which also has every probe choice).
- *Do not compare with M5's times.* A's own Boolean phases took a third less today (126 against 191 ms) with the same sources and worker. Why was not looked into; only changes within a round mean anything.

### SR2 decision

**G is not adopted, and the trial is closed.** The plan allowed Studio only if all six rows were clean. Five are. No block was added to settle the sixth, the cutoff is still 8, and nothing in G was rearranged. `src/` is still `062d6afa…9393`.

| Condition for adopting | Result |
| --- | --- |
| Correctness, `tools/verify.luau`, differential, faults | pass |
| Protected workloads under C0 | **not met**: no regression, one row inconclusive |
| Studio benefit, behaviour over real remotes, safety | **not run** |
| The other 22 rows of the matrix, both gate orders | **not run** |

- *What this does not say.* G was not shown to be harmful, only not shown to be harmless. Its Studio benefit is unknown. F's 27.0 µs a step at 240 calls (0.16% of a 60 Hz frame) and 3.3 µs at 60 come from nearly the same loop and are what to expect at best; they are not a measurement of G.
- *What it would cost to keep.* 144 lines added and 16 changed in `Protocol.luau`: a second way to deliver a call, with its own rules for yields, errors, listener changes, damaged packets and the packet's lifetime, a list of kinds that each new scalar codec must be added to by hand, and a spec of 523 lines. For at most about 27 µs a step, and only on runs of 8 or more scalar calls to a single listener.
- *What not to repeat.* G with another cutoff, order or layout, or these blocks again until they come out clean. Both shared-listener candidates have now failed to clear Booleans after maps in native Lune. A future proposal needs a different mechanism, or a decision by the owner, made before it is measured, that this row does not protect what Roblox runs.

**What is kept** (`build/selective-run-c8a926/`, ignored by git, do not clean). `candidate/selective-run.patch` (`1ddf1d90…7425`) applies to A with `git apply -p1` from the root; `freeze.py` proved that it gives G. Both files as tested are in `candidate/files/`, hashes in `candidate/files.sha256`. Raw rows and orders: `data/`. Reading: `c0.py`, written before the blocks, and `c0-step1.txt`.

**To repeat** (Git Bash, from that directory; every run refuses to overwrite): `python mk.py`, `python mkcand.py`, `python freeze.py`, `sh seq1.sh` (correctness), `bash seq2.sh` (timing, pinned).
