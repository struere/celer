# Celer movement relay benchmarks

**Decision on 2026-12-13** — Measure the cost of preparing movement updates for many recipients in Studio. Leave ordinary listener dispatch alone. The largest opportunity in this simulation was on the sending server. No change to Celer was adopted.

**GP3, the same day** — A bulk relay call was built, checked and [rejected](#gp3-decision). It cut server time at 32 senders by 74% / 63% in Lune and 61% in Studio, but native Booleans alone lost 7% in two blocks, no real traffic was found that needs it, and `Data.columns` already covers public state with less client work.

These are synthetic Lune measurements derived from the [README movement example](../README.md). No gameplay capture was available. The results describe busy updates, with no assumption that every frame is busy. They do not estimate Roblox frame rate, transport latency or bandwidth after compression.

## GP1 — Where time goes

Each active player sends a position and flags. The server receives all inputs, then relays them in roster order with a 16-bit source ID. Every player gets a targeted acknowledgement on every update and a changing 24-key stats map every tenth update. All events use the reliable channel. In GP1 every player moves.

Server time includes receive, preparation of outgoing updates, side traffic and flush to simulated remotes. These are median worker means in microseconds per update. Each cell lists interpreted / native Lune.

| Players | FireAllExcept | Cached FireClients lists | Public row snapshot | Public Data.columns snapshot |
| ---: | ---: | ---: | ---: | ---: |
| 8 | 68.1 / 23.7 | 66.2 / 22.9 | 42.3 / 18.1 | 40.6 / 17.1 |
| 32 | 661.4 / 181.7 | 642.4 / 166.9 | 163.2 / 70.7 | 153.5 / 65.5 |
| 64 | 2354.0 / 606.0 | 2318.7 / 551.3 | 327.1 / 143.3 | 313.9 / 134.2 |

At 32 players the ordinary relay spent 527.6 / 119.8 µs preparing movement sends alone. Celer [already encodes one call once](../src/Protocol.luau) and copies the arguments to recipient queues. The server still handles 32 × 31 = 992 recipient entries per update. Caching exclusion lists leaves those entries in place. Even with free list maintenance it saved only 2.9% / 8.4% of server time in paired comparisons. **Do not pursue roster caching on this evidence.**

The two public snapshots use one FireAllClients call. The columnar version reuses position and flag arrays collected during input, builds the ID array in the timed region and sends one array per field. It saved 76.8% / 63.7% against the relay and 77.1% / 62.7% against individual public broadcasts to the same audience. At 32 players, a sampled client took 13.0 / 6.9 µs with columns and 53.4 / 35.7 µs with ordinary relay. Server and client shared a heap. Treat client timings as exploratory, especially since even cached lists shifted client timings.

Snapshots change the schema, callback count and audience. Each client discards its own row. At 32 movers this cost 17 additional buffer bytes per recipient, 544 total per update. Use this option only for public state where the game can process a whole update at once. It does not preserve per-event callback behavior or sender exclusion.

## GP2 — Can the original messages be kept?

With 32 recipients, vary the number of active senders. A benchmark-only path encodes the fixed-width records into a scratch buffer, then copies the spans before and after each recipient's own record into that recipient's queue. Full participation takes 62 span copies instead of 992 individual queue entries. The recipient still gets the original individual calls in order. The amount of data sent remains the same.

| Movers | Interpreted relay → grouped, µs | Paired change, 95% interval | Native relay → grouped, µs | Paired change, 95% interval |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 75.9 → 71.6 | −6.1% [−6.9, −3.3] | 22.3 → 22.8 | +3.6% [+0.3, +7.1] |
| 4 | 134.7 → 80.3 | −40.4% [−41.4, −39.3] | 37.4 → 27.3 | −28.5% [−29.7, −25.8] |
| 12 | 287.8 → 104.0 | −63.5% [−64.3, −63.1] | 78.6 → 39.2 | −50.0% [−50.8, −49.2] |
| 32 | 658.9 → 162.9 | −75.4% [−75.6, −75.0] | 181.6 → 70.3 | −61.4% [−61.8, −60.4] |

At 32 movers the paired savings were 495.4 µs [492.6, 500.8] / 112.7 µs [107.5, 114.4]. The grouped path won all 24 comparisons per mode. The identical relay control differed by +0.5% / −0.5%. Median worker p95 server time fell from 774.0 to 281.6 µs interpreted and 236.3 to 116.9 µs native. Movement preparation fell from 524.9 to 33.5 µs interpreted and 120.5 to 11.2 µs native. A single mover cost an extra 0.76 µs native. **Keep the single-send path.** Four and twelve movers saved only 10.6 and 39.1 µs native, respectively.

The diagnostic writes internal queue counters directly. It assumes a known roster in the same order, one update per active sender, already initialized empty reliable queues, no Instances, 15-byte records, a single event run and enough packet space. It does not model arbitrary interleaving, changing recipients, errors, packet splitting or a drop-in implementation. The first warmup update uses the ordinary relay. All measured updates must take the diagnostic path.

**Next experiment.** First check how often real traffic has several eligible moves waiting together. If common, measure an explicit bulk send in interpreted Studio over real remotes, with ordinary sends and an identical control. Include queue setup, realistic sender order, partial participation, existing queued calls, player departure and fallback costs. Verify packet bytes, ordering, exclusions, errors and listener behavior. Keep the existing release gates. Close the idea if the workload rarely occurs or the gain disappears after handling real queue states. For public state, compare the existing columns API before adding an API.

## GP3 — An explicit bulk relay, 13 December 2026

Turns GP2's diagnostic into something that could ship: a public call that takes a collection of updates and sends exactly what the same `FireAllExcept` calls would have sent. Everything is under `build/gp3-0cdd0b/` (ignored by Git, do not clean). Paths below are relative to it.

### GP3 feasibility, before the plan

**Trees.** `mk.py` copied all 133 tracked and untracked files of the checkout to `trees/refA00` (A), `trees/refA01` (A′) and `trees/canB00` (B before its edit). `src/` is `062d6afa…9393` in all three, the source of GP1 and GP2. `status-start.txt`, `diff-start.patch` and `snapshot.sha256` hold the dirty checkout.

**Where a relay's time goes** (`cost.luau`, `cost.txt`; copies of A with one step removed, medians of 300, pinned, one process a cell). Microseconds for n players each relaying to the n − 1 others:

| Part | 8, interpreted / native | 32 | 64 |
| --- | ---: | ---: | ---: |
| Whole relay | 33 / 8.5 | 514 / 117 | 2,082 / 469 |
| Encoding the n records | 2.7 / 0.8 | 10.5 / 3.0 | 21 / 6 |
| Copying the bytes | 3.4 / 1.8 | 62 / 26 | 256 / 91 |
| Offset, run and header bookkeeping in `appendCopy` | 8.6 / 0.7 | 184 / 22 | 768 / 94 |
| Looping over recipients, finding their queues, the rest | 18.5 / 5.2 | 258 / 66 | 1,037 / 278 |

Encoding is 2% of it. The other 98% is paid once for every recipient of every record, 992 times at 32 players. Only an operation that sees several records at once can avoid that, which is why GP1's cached rosters saved so little.

**Packets.** A run is an id, a count and the argument bytes of its calls laid end to end. Fixed-width records of one event that follow each other are therefore contiguous, and a recipient who skips some of them gets the spans in between. The layout does not change.

**Real traffic: none found.** The Luau sources beside this repository (Sensation hub, converter, guns and gears, and the older projects) contain no application call to `FireAllExcept`, only libraries and their tests. The closest thing is the guns, which relay a shot to everyone from inside the listener, one at a time. The relay in the README's quick start does the same. **So everything below is synthetic**, and how often a game holds several relays at once is not known.

**Latency, order, errors.** A listener gets one input at a time, so a game has to store the inputs of a frame and relay them once. Called in `PreSimulation`, before Celer sends at `PostSimulation`, that adds no frame. Other events fired between an input and the bulk call now go before that input's relay. Order among the collected updates is the collection's. Deferring ordinary `FireAllExcept` calls to collect them silently would impose all of this on code that did not ask, and is ruled out.

**`Data.columns`** already does better where it fits (GP1, GP2): the same server saving, and a quarter of the client time, because each client gets one call. It needs another schema, other listeners, every client dropping its own row and, if a sender may not see something, it does not fit at all. GP3 is only for code that must keep one call per update or must really exclude the sender.

### GP3 plan (written before the candidate existed and before any timing of it)

| Field | Value |
| --- | --- |
| Approach | One new server method, `event:FireAllExceptEach(players, ...)`, with one array per argument: the same as `for i = 1, #players do event:FireAllExcept(players[i], a[i], b[i]) end`. It rests on one new queue operation that appends a number of equal-sized calls |
| Rejected beforehand | Holding back ordinary calls (latency and order, above). An internal operation without an API (an ordinary call has one record, so there is nothing to group). A row table per update (allocates) |
| Hypothesis | With the recipients looked up once each and their bookkeeping done once per span, B keeps most of GP2's −75% / −61% at 32 senders, with byte-identical packets |
| Fast path | Two or more updates, every argument of fixed width, no Instances, at least one byte, and one call fits an empty packet. Reliable or unreliable. Queues in any state. All records are encoded into a scratch buffer first |
| Everything else | The ordinary loop, through the event's own `FireAllExcept`. A record that fails to encode does the same: nothing has been queued yet, so the loop then queues what comes before the bad record and raises its error, as today |
| Two updates | GP2 had one sender slower and four faster. One update always takes the loop. The limit is 2 and is not tuned |
| Not changed | `Signal.luau`, dispatch, codecs, probes, the wire format, and the code of `FireClient`, `FireClients`, `FireAllClients` and `FireAllExcept` |
| Correctness first | `tests/Spec/bulk_relay.spec.luau`, `lab/differential.luau` (seeded, B's bulk call against A's loop in A's own source, every packet byte and every decoded call), `lab/mutants.py` (broken versions that must fail), `tools/verify.luau` from B's root. Then B is frozen |
| **P, the screen** | `bulk.luau`, GP2's worker with three trees in it. 32 players of whom 1, 4, 12 or 32 move, arriving in a new random order each update; an acknowledgement each, a changing 24-key map every tenth update. Arms: A and A′ relay inside the listener as the README does; B stores the inputs and makes one bulk call; L is B's tree relaying one by one. Every order of the four arms once: 24 fresh processes a mode, 20 warm-up and 80 timed updates. Seed 41001 |
| Timed for B | Storing the inputs, the roster, every check, the scratch buffer and clearing it |
| **Pass** | Server time of a whole update at 32 senders: at least 10% **and** 50 µs lower than A in both modes, paired 95% interval (10,000 resamples of the 24 workers) not touching 0, A′ within 5%, equal packets and bytes |
| S, scaling | Same arms and size, seed 42001: 8 players with 2 and 8 moving, 64 with 16 and 64, 32 with other events already queued and between the moves, 32 on the unreliable channel, 64 on it (which splits). Reported, no threshold but this: L more than 3% slower than A with an interval above 0 and A′ not is a loss on ordinary sends |
| C, against columns | 32 players all moving: A, B, columns. Seed 43001. Reported |
| Allocation | `gcinfo()` growth per update and collections per update for every arm, outside the timers |
| **Protected** | SR2's step 1 unchanged: `c1`, `c2` (Booleans, maps, Booleans again, in turn; seeds 81013 and 81127) and `n1`, `n2` (native Booleans and Numbers alone; 81211, 81331), 48 rounds of A, A′, B each, under C0's rule. A *regression* closes GP3. A row that is *inconclusive* withholds adoption |
| Studio, if the screen passes and nothing closed GP3 | Own place, interpreted, real remotes to the one client there is, recipients beyond it simulated **and labelled so**. Independent sessions of A, A′, B. Server time, messages, exclusions, profile |
| Wider | `paired.luau` broadcast and send groups, A against B and A against A′. The other 22 rows of the 24 under C0, two blocks of 48 rounds (82003, 82129). Then the unchanged 5% gate in both orders, two runs, no third |
| Adopt | Only if all of it passes **and** Studio shows at least 10% and 50 µs at 32 recipients and 32 senders, **and** the saving is worth an API that `Data.columns` does not already cover |
| Stop | As in the brief. A second candidate only for a specific fault that a profile shows. No block is repeated to get another answer |
| Prediction | −65 to −75% interpreted, −50 to −60% native at 32. The danger is the same as for D1, U5 and G: any added code can move a nearly empty native process to the other collection cycle |

### GP3 log

**Frozen B, before any timing.** `src/` is `e50aeee4…7c8a`: 153 lines added to A and none changed, in `Protocol.luau` (105), `Queue.luau` (45), `init.luau` (2, the type) and `Invokes.luau` (1). Hashes of every file that differs are in `candidate/files.sha256`.

**Verdict, 13 December 2026: B is closed by C0's rule.** The screen passed by a wide margin. Of the six protected rows five are clean, and native Booleans alone is a *regression* in both blocks. The numbers are below. The matrix of 22 rows, the `paired.luau` groups and both gate orders are not run for a candidate that is out, and `src/` stays `062d6afa…9393`.

**Two diagnostics after the verdict** (written before they ran; neither can change it). `h1`: the failed row once more with 64 MB held, 48 rounds, seed 81411, to see whether it belongs to the nearly empty process. And the Studio sessions. My plan had made them depend on the protected rows, but the brief asks for them once correctness and the screen pass, and whether the gain exists in Roblox at all is the open question a reopening would turn on.

### GP3 results

**Correctness: all passed.**

| Check | Result |
| --- | --- |
| `tests/Spec/bulk_relay.spec.luau`, 14 sections | Pass |
| `lab/differential.luau`, 4 seeds of 150 sessions a mode, against A's own source | About 5,265 bulk calls, 422,000 packets and 4.39 million calls a mode. Every packet byte-identical. Six injected faults caught in both modes |
| `lab/mutants.py` | 36 of 38 broken versions caught. The other two behave identically: a new run cut at 254 is topped up by the next pass, and trailing nils left out still read as nil |
| `tools/verify.luau` from B's root, source and minified | Pass (`verify-canB00.log`) |
| Wire audit of the timing worker, 18 scenarios in both modes | A, A′, B and L send the same bytes. Two injected faults caught |

**P, the screen: passed** (24 fresh workers a mode, default heap). Server time of a whole update in µs, 32 players. Changes are medians of paired ratios with 95% intervals:

| Moving | Interpreted A → B | Change | Native A → B | Change |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 76.5 → 77.1 | +0.5% [−2.4, +3.9] | 22.4 → 22.6 | +0.6% [−2.6, +5.2] |
| 4 | 135.5 → 88.6 | −34.5% [−35.5, −33.3] | 40.2 → 28.7 | −28.4% [−30.2, −26.5] |
| 12 | 294.5 → 116.4 | −60.8% [−61.6, −60.3] | 86.3 → 42.3 | −50.8% [−52.4, −49.9] |
| 32 | 681.0 → 176.3 | −73.8% [−74.4, −73.7] | 200.6 → 73.0 | −63.4% [−64.4, −62.4] |

At 32 that is 504.5 µs [497.0, 507.8] and 126.5 µs [123.7, 129.5] saved, faster in all 24 workers of both modes. A′ moved +0.0% / +0.3%. The p95 went from 806 to 296 and from 259 to 121 µs. Heap growth fell from 20.9 to 4.1 KB an update. Packets (32), bytes (15,536) and client time (−1.2% / −0.3%) stayed as they were. B's tree relaying one by one (L) was +0.4% / −0.4%.

**S, scaling**, interpreted / native:

| Case | B against A |
| --- | ---: |
| 8 players, 2 moving | −7.3% / −2.7% (native not significant) |
| 8 players, 8 moving | −35.5% / −27.4% |
| 64 players, 16 moving | −71.0% / −62.9% |
| 64 players, 64 moving | −85.4% / −77.0% (2,417 → 355 and 653 → 149 µs) |
| 32, other events already queued | −74.1% / −63.5% |
| 32, other events between the moves | −72.9% / −61.8% |
| 32, unreliable | −73.4% / −63.3% |
| 64, unreliable, split packets | −81.8% / −71.7% |

In the "between the moves" case the calls also go out in another order, which saves 12 bytes of run headers. Ordinary sends showed no loss in any case.

**C, against columns**, 32 players all moving: server time −73.1% / −64.1% for B and −76.4% / −65.7% for `Data.columns`. Client time fell 66.8% / 74.9% with columns and did not change with B. Columns sent 544 more bytes an update across all recipients.

**Protected rows**, two blocks of 48 rounds each of A, A′ and B. `c0.py` is SR2's and calls B "G" in `c0-protected.txt`:

| Row | B/A, block 1 | B/A, block 2 | C0 |
| --- | ---: | ---: | --- |
| Booleans before maps | −1.3% | +1.8% | clean |
| Changing maps | +0.3% | +1.3% | clean |
| Booleans after maps | −1.0% | −0.0% | clean |
| In turn | +0.6% | +0.9% | clean |
| Native Numbers alone | +2.9% [−0.9, +7.1] | +0.4% [−2.6, +3.7] | clean |
| **Native Booleans alone** | **+7.5% [+2.3, +16.3]**, +0.156 ms | **+6.8% [+2.3, +12.6]**, +0.137 ms | **regression** |

A′ was +4.7% [−1.7, +9.1] and −2.1% [−4.9, +1.3] on the failed row. That row never calls the bulk relay, and the loss is in flush and delivery, with enqueueing level. With 64 MB held (`h1`, `h1.txt`) it is gone: B/A +0.6% [−1.5, +1.9], A′/A −0.0% [−1.2, +2.1]. This fits what D1, U5 and the calibration studies found: added code moves a nearly empty native process to a slower state. It was not traced further here, and a held heap does not overrule the default one.

**Studio** (`studio/study.py`, own place `CelerGP3-d7a0b7c6.rbxl`, 12 blocks of one fresh Play session each of A, A′ and B, seed 44001). **This is one real client, not 32.** The other recipients are stand-ins whose packets all go over real remotes to that one client. All movers' inputs come from that client too, in one packet a step, and it checks every call it gets back. Median server time of an update in µs, with sign intervals of about 96% over the 12 blocks:

| Recipients × moving | A | B | Change | Saved |
| --- | ---: | ---: | ---: | ---: |
| 32 × 32 | 607.8 | 238.0 | −61.4% [−63.5, −59.9] | 383.9 [361.4, 397.9] |
| 32 × 12 | 342.7 | 217.7 | −37.8% [−39.5, −34.9] | 130.1 [115.5, 137.5] |
| 32 × 4 | 247.7 | 209.2 | −14.5% [−18.6, −10.0] | 37.4 [25.7, 47.8] |
| 32 × 1 | 200.4 | 193.1 | −3.0% [−9.2, +3.9] | 6.1 [−7.8, +19.6] |
| 8 × 8 | 141.5 | 131.2 | −9.0% [−16.0, −4.5] | 13.2 [6.2, 18.9] |
| 64 × 64 | 2,064.0 | 425.1 | −79.9% [−80.7, −77.9] | 1,657.4 [1,552.9, 1,727.3] |
| 32 × 12, B one by one | 383.4 | 386.1 | −0.8% [−5.6, +4.1] | 3.4 [−15.3, +22.4] |

The medians of A′ were within 2.7% of A in every case. Client time per packet did not change. All 8,609,760 calls of each tree were right. Four kinds of injected fault were caught (`s1/faults.txt`). Errors, yields, disconnects and nested sends during delivery gave the same log in all three trees (`s1/behave.txt`). No native code ran (0.93 to 1.05× on the check, no native function in the profile), so **native Roblox is untested**. The PC was 32 to 60% busy, because the user's own Roblox programs stayed open. In the profile `appendCopy`, `fireTargets` and `getPlayerQueues` carry A's relay, and `appendCalls` replaces them in B.

### GP3 decision

**Reject B. Do not add the API.** `src/` is unchanged.

1. The plan said a regression on a protected row closes GP3, and native Booleans alone regressed in both blocks. The cause is probably the benchmark process, not Celer's code. The rule does not ask.
2. No game code was found that would call it. The gain depends on many senders at once: nothing with one mover, 37 µs an update in Studio with four.
3. `Data.columns` already saves as much on the server and far more on the client, with no new code in Celer. Use it for public state. The bulk relay is only better where a sender must not receive its own update, or where the client must keep one call per update.

**No second candidate.** The brief allows one if a profile shows a specific and materially different improvement. None did. The relay itself has no fault left to fix, and the failed row does not run it. What remains is loading the code later or arranging it differently, which is the layout tuning the brief forbids. D3 already tried loading its code lazily and still failed on native Booleans.

**What did not work, and why**

- *Roster caching* (GP1): the cost is paid per recipient and record, and a cached roster leaves every pair in place.
- *Holding back ordinary `FireAllExcept` calls*: ruled out on paper, because it changes latency, order and where errors surface for code that did not ask.
- *B*: closed as above.

**Not run**, because B was already out: the other 22 benchmark rows, the `paired.luau` broadcast and send groups, and the gate in either order. Nothing here says B would pass them.

**Reopen only if** one of these holds, and then with B as it is and new seeds:

- A real game is captured relaying about 12 or more `FireAllExcept` updates of one event in a frame to about 32 players, and `Data.columns` does not fit it. This is needed in every case.
- *And* the native Booleans row is settled: either the user decides before any run that this Lune row does not stand for Roblox, or a Studio server that runs native code shows no loss on it.

After that B still has to pass everything under "Not run".

### GP3 evidence and commands

In `build/gp3-0cdd0b/`. Keep it. `src/` hashes: A and A′ `062d6afa6e04df654961aa866cbe01d51cbd1041c177fae69b197f8df16c9393`, B `e50aeee4e52e4f5838304699ed39a735049f3a55ae6ba1e9662f6c5cdd8e7c8a`.

| What | Where |
| --- | --- |
| The candidate | `candidate/B.patch` (against `trees/refA00`, SHA-256 `649717e19bc4ff386411454e9e2b01493ced7f3b8467d4c149a5e858a4a3f357`), `candidate/files/`, `candidate/files.sha256`, `trees/canB00` |
| Baseline | `trees/refA00`, `trees/refA01`, `snapshot.sha256`, `sources.json`, `status-start.txt`, `diff-start.patch` |
| P, S, C | `data/P`, `data/S`, `data/C`: one file a worker, a `.log` and a `.txt` each |
| Protected | `data/{c1,n1,c2,n2}.{csv,json}`, `seq2.log`, `c0-protected.txt`. Held heap: `data/h1.*`, `h1.txt` |
| Studio | `studio/s1/`: `live/*.json` (one a session), `live-summary.csv`, `faults.txt`, `behave.txt`, `profile-*.json`, `meta.json`. Report in `studio/s1-run.log` |

Every timing process ran under `benchmarks/pinned.ps1` with mask `0x5555`, read back in the driver and in each child, and for Studio before and after each session. The drivers refuse to overwrite results, so a repeat needs a fresh copy of the directory. From that directory, one at a time with nothing else running:

```sh
sh seq1.sh                                             # differential and mutants
sh pin.sh python bulk.py audit                         # bytes and injected faults
sh seqP.sh                                             # P, S and C
sh seq2.sh                                             # the four protected runs, then c0.py
DRIVER=standalone64.py bash run.sh h1 81411 8 refA00,refA01,canB00 core:native:Booleans
for c in build open faults behave profile; do sh studio/pin.sh $c --dir s1; done
sh studio/pin.sh run --dir s1 --blocks 12 --seed 44001
sh studio/pin.sh close --dir s1
```

## Evidence and limits

- Lune 0.10.4, Windows, default heap, launcher mask `0x5555` read back in the driver and each worker. Source tree including local edits at `52ecaab`, SHA-256 `062d6afa6e04df654961aa866cbe01d51cbd1041c177fae69b197f8df16c9393`. The native setting enables code generation for Celer modules. The driver and synthetic game callbacks run as usual under Lune.
- Each study ran 24 fresh workers per mode. Arms shared each worker with balanced ordering. GP1 used six arms in a Williams design and GP2 used all orders of four arms. Each combination had 20 warmup and 80 measured updates. GP1 recorded 69,120 measured updates, GP2 recorded 61,440. Each worker contributes one mean per case. Percentage changes use the median of within-worker ratios. Intervals resample the 24 paired effects 10,000 times. Percentiles are calculated per worker before taking the median.
- The predeclared priority screen at 32 active players was at least 10% and 50 µs saved per mode, intervals excluding zero and under 5% duplicate drift. It prioritizes a follow-up only. No release gates, Studio runs, v0.1.2 comparisons or retests of [F or G](DICT_EXPERIMENTS.md) were performed.
- The fixture pre-encodes incoming packets outside the clocks. The server processes every input and prepares output for every player. One rotating client receives and applies the data. Counts, order, destinations, input values, visible records, acknowledgements and map contents are checked outside the timed sections. A separate audit compared complete outgoing buffers for all 32 recipients at 1, 2, 3, 4, 8, 12, 16, 23, 31 and 32 movers in both modes. All matched the relay. Injected bad IDs and corrupted packet comparisons failed as expected. This covers the tested fixtures only.
- The local evidence is in [build/gameplay-71da92](../build/gameplay-71da92/), ignored by Git. Keep it. It contains the frozen source, the two plans, benchmark workers, the copied harness with an input replay helper, per-process CSVs and hashes in `study/` and `sparse/`, plus `results.json`, `sparse-results.json` and `audit.log`. The initial same-source broadcast and receive screens are separate from the reported studies.

To reproduce from the repository root with the same source and tools, copy only the harness and frozen inputs into a fresh sibling directory. The study drivers refuse to overwrite existing output. Run sequentially with no other heavy work.

```powershell
$study = 'build/gameplay-71da92'
$copy = 'build/gameplay-repeat-' + [guid]::NewGuid().ToString('N').Substring(0,8)
New-Item -ItemType Directory -Path $copy -ErrorAction Stop | Out-Null
foreach ($name in 'base.json','base.py','run.py','sparse.py','analyze.py','read_sparse.py','benchmarks','src','tools') {
    Copy-Item -LiteralPath "$study/$name" -Destination $copy -Recurse -ErrorAction Stop
}
foreach ($job in 'run.py smoke','run.py study','analyze.py','sparse.py audit','sparse.py study','read_sparse.py') {
    $parts = $job.Split(' ')
    $scriptArgs = @($parts | Select-Object -Skip 1)
    powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 python "$copy/$($parts[0])" @scriptArgs
    if ($LASTEXITCODE -ne 0) { throw "$job failed" }
}
```
