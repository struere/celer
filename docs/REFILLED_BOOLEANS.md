# Refilled Boolean arrays (RB1)

**13 December 2026. Not adopted.** RB1 let a listener take `{ Data.Boolean }` through `Data.refilled`, into one table that the next call overwrites. It is correct, uses the plain wire format and allocates nothing per call. In Lune it saves 13–31% of the frame in the two deciding cases. It still missed two conditions that were fixed before timing:

1. **The throughput gate failed in both orders.** The PC slowed down during those runs, so they say little about the candidate, but the failure stands.
2. **In Studio, 20 arrays a step showed a gain from client to server and no clear gain from server to client.** Only bursts of 250 × 1,000 and 60 × 64 gained in both directions.

The checkout's `src/` is unchanged: `Data.refilled({ Data.Boolean })` still raises. The candidate is a tested patch in [build/rb1-5e19c4](../build/rb1-5e19c4/). The question came from [NB1](NATIVE_BOOLEANS.md#nb1--isolate-array-allocation), whose scratch copy saved 57.4% by breaking ownership for everyone.

## The candidate

```luau
local flags = D.refilled({ D.Boolean })
local bounded = D.refilled(D.array(D.Boolean, 1024, 1))
```

The packed Boolean decoders take the function that makes their table. Ordinary arrays pass `table.create`, as before; a refilled argument passes a closure over its own table. The decoding loops are shared, with no new branch. The closure runs only after the length and packet checks, clears what a shorter call leaves behind and grows the table once.

- **Same wire.** Hash, bytes, size, limits and offsets are the plain schema's, so only the receiver needs the new version.
- **Same lifetime as refilled structs.** Each listener starts with its own call's values. The next call of that event, from anyone, overwrites them. Clone before yielding or keeping them, and do not change or freeze the table. Function arguments and replies behave the same way.
- **One table per compiled argument**: two arguments of one event, two events and two runtimes never share.
- **Use it as a whole argument.** In an array of refilled arrays every row is one table. Refilled structs already do this today.
- **Memory.** Each argument keeps 16 bytes a value for the longest array it has accepted, and never gives it back: 16 KB for 1,000 values, 128 KB at the default limit of 8,192, 1 MB at 65,535. A refused packet takes none.

## Correctness

- Both decoders (`rows`, `btest`) and both encoders, every length from 0 to 101 and the boundaries up to 8,192, four patterns, against hand-packed bytes and the ordinary codec. Truncated and oversized arrays, recovery after them, two refilled arguments, two senders, both directions, yields, nested delivery, replaced and failing listeners, functions.
- 14 pairings with saved v0.1.2 and the starting checkout: packets byte for byte equal.
- 16 deliberately broken copies, all caught. One, which cleared only up to `#table`, survived twice: the spec used a hole that does not make `#` stop early. It now tries every position and checks that one does. That was before any timing.
- `confirm.luau`'s injected copies and wrong value still reach the ordinary path of both decoders in both layouts, and a miss raises. That file needed no change.
- `tools/verify.luau` passes on the starting checkout plus the patch: source, minified, types, tools and packages.

## What a listener saves

Same source and plain sender, changing payloads. Intervals are 95%, over 24 independent workers an arm in Lune and over 12 blocks of fresh Play sessions in Studio. An identical second ordinary receiver ran beside every comparison.

**Lune, whole frame (enqueue, flush and delivery), default heap**

| Case, listener reads every value | Interpreted, ms | Change | Native, ms | Change |
| --- | ---: | ---: | ---: | ---: |
| 250 × 1,000 | 17.14 → 14.46 | −15.5% [−16.9, −14.7] | 6.03 → 4.26 | −31.3% [−33.2, −29.5] |
| 250 × 1–1,000 | 9.16 → 8.54 | −6.3% [−8.2, −4.5] | 3.67 → 2.56 | −29.8% [−31.5, −27.9] |
| 20 × 1,000 | 1.316 → 1.143 | −13.0% [−17.0, −10.1] | 0.464 → 0.339 | −26.8% [−30.1, −23.4] |
| 1 × 1,000 | 0.065 → 0.058 | −10.5% [−12.6, −8.8] | 0.024 → 0.018 | −24.7% [−26.4, −19.2] |
| 60 × 64 | 0.407 → 0.370 | −8.5% [−10.1, −7.2] | 0.156 → 0.106 | −32.3% [−34.3, −30.1] |
| 250 × 1,000, only counted | 11.05 → 9.11 | −19.5% [−22.5, −19.3] | 3.93 → 2.15 | −46.5% [−47.8, −41.1] |
| **250 × 1,000, kept (cloned)** | 11.57 → 11.78 | −0.9% [−2.2, +2.3] | 4.68 → 4.40 | −10.0% [−12.7, −5.4] |

- **Allocation** falls from 3,918 KB a frame to 0 at 250 × 1,000, and from 314 KB to 0 at 20 × 1,000. With varying lengths 16 KB is left. The default-heap rows for 250 × 1,000 read only about 890 KB, because the collector runs inside the frame; 3,918 is from the run with 64 MB held.
- **p95** falls further than the median: 7.66 → 5.08 ms natively at 250 × 1,000.
- With 64 MB held: 250 × 1,000 −15.3% and −37.4%, 20 × 1,000 −13.4% and −33.4% (interpreted, native).
- **Keeping the values removes the benefit.** The clone allocates as much as before and the peak heap rises, from 23 to 31 MB natively. Use an ordinary array.

**Roblox Studio, real remotes, one client, receiver time of one step.** The native check read 0.88–1.05×, so this is interpreted code on both sides. Signals were Immediate. All 2,142,720 deliveries were right.

| Case | Client to server, µs | Change | Server to client, µs | Change |
| --- | ---: | ---: | ---: | ---: |
| 250 × 1,000, read | 6,208 → 4,509 | −27.0% [−29.8, −22.9] | 6,129 → 4,441 | −28.6% [−31.8, −22.8] |
| 20 × 1,000, read | 519 → 468 | −10.4% [−12.8, −5.7] | 510 → 506 | **−2.3% [−14.0, +7.5]** |
| 20 × 1–1,000, read | 324 → 328 | +2.7% [−4.7, +10.0] | 357 → 362 | +1.5% [−6.4, +6.2] |
| 60 × 64, read | 140 → 120 | −13.2% [−17.8, −8.3] | 163 → 122 | −24.6% [−27.5, −21.6] |
| 20 × 1,000, kept (cloned) | 295 → 284 | +2.2% [−5.5, +8.6] | 278 → 292 | +2.7% [−2.1, +15.6] |

In absolute terms that is 1.7 ms a step at 250 × 1,000 and 19–40 µs at 60 × 64. At 20 × 1,000 it is 55 µs on the server, with nothing proven on the client. Change is the median of the blocks' own ratios, so it can differ in sign from the two medians beside it. Every read case stopped growing the heap, with or without a gain in time.

## What it costs everyone else

Ordinary arrays throughout: A is the starting checkout, A′ its copy, B the candidate.

| Check | Result |
| --- | --- |
| C0, separate processes, 2 blocks of 48 rounds | All six protected rows clean. Native Booleans +1.1% [−1.6, +5.2] and −0.7% [−5.4, +3.3] |
| Gate, A then B | **Exit 1.** 19 of 24 rows slower by more than 5%, native Booleans +12.49% (2.066 → 2.324 ms) |
| Gate, B then A | **Exit 1.** Interpreted Strings +6.15% and Numbers +9.61%; native Booleans −9.12% |
| `confirm.luau`, one process, seed 95801 | Below 5%: +0.39% [−1.12, +1.05], controls passed (+6.7% and +10.8%) |
| `confirm.luau`, separate processes | Clean: −4.97% [−9.79, −0.94] and −5.81% [−10.31, +1.33] |

The four gate runs took 16 minutes. A's last run was slower than A's first by 7.5% at the median, and by more than 5% on **22 of 24 rows**, with the same source. The gate would have failed A against itself. So the two failures do not show that B is slow, nor do they clear it. They were not repeated, and neither C0 nor the confirmation cancels them. The paired result also leans on load order (+2.0% with A first, −2.5% with B first). The separate-process half has missed a real slowdown before ([NB4](NATIVE_BOOLEANS.md#the-fresh-check-missed-a-real-slowdown)).

## Approaches that failed

- **First draft** (`draft1/`): passed the table into the decoder through a wrapper. The `rows` decoder then grew it 12 values at a time, and a first array of 65,535 took 4.5 ms against 1.4 for an ordinary one. Growing once brought that to 1.3 (untimed-quality readings, used only to find the fault).
- No other layout was tried, as planned.

## Other primitive arrays

Left alone. Decoders that fill `out[i]` (the `u8` loop, Vector3 and the packed Booleans) could take the same table-making function. Those that build their table from `{ string.byte(…) }` or `string.unpack` make a new one by nature and would need another decoder, with its own timing.

## Reopen if

- a game has a listener that takes large or frequent Boolean arrays and does not keep them, and its profile shows the collector or this decode; or
- native Roblox can be measured. **It is untested here**, and it is where Lune suggests the larger gain.

Then rebase the patch and write a new plan with new seeds. It still has to pass the gate in both orders. Run that on a quiet PC, and read A's first run against its last before trusting it. Whether the gate should do that itself is a release-policy question, not settled here.

**Limits.** One PC, one Lune version, one client on the same machine. The user's Studio and Roblox Player stayed open (32–57% total CPU load in the Studio sessions).

## Evidence and commands

[build/rb1-5e19c4](../build/rb1-5e19c4/) is ignored by Git; keep it. `PLAN.md` was hashed at 19:24, before the first timing (`plan.sha256`, `frozen.json`). The starting source is `12ace6bb…04d2`, the same as NB4's fixed tree. The candidate is `670a1a12…f76f`.

| What | Where or how |
| --- | --- |
| The patch: 4 source files, 5 specs, 1 benchmark | `candidate/rb1.patch`; `sh candidate/apply.sh <copy of the checkout>` |
| Broken copies, interop, controls, memory | `checks/`; `python checks/mutants.py`, `lune run checks/interop.luau`. `mutants-before.txt` shows the copy that survived |
| Cost to existing users, 40 min | `bash seq.sh` → `c0.txt`, `data/gate-ab.out`, `data/gate-ba.out`; seeds 95107, 95203, 95311, 95419 |
| Confirmation, 10 min | `lune run benchmarks/confirm.luau $S/refA00/src $S/canB00/src --out … --seed 95801` → `data/confirm/` |
| Benefit in Lune, 55 min | `bash seq2.sh` → `data/benefit*/report.txt`; seeds 95527, 95603, 95713 |
| Benefit in Studio, 15 min | `sh studio/pin.sh build`, `open`, `faults`, `run --seed 95917`, `report`, `close`, each with `--dir run` → `studio/run/` |
| Verification | `verify/B2.log` |

`$S` is `build/rb1-5e19c4/trees`. Results are never overwritten: to repeat a run, copy the folder without `data/` and `studio/run/`. Every timed worker and Studio process read its affinity back as `0x5555`.
