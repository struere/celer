# Codec reuse, packed arguments and a payload profiler

Started 15 December 2026. Three independent candidates. The criteria below were
written before any candidate was built or timed.

## Baseline

**A** is a frozen copy of the uncommitted working tree on top of `52ecaab`, not a
commit: `build/codec-study/trees/A/src` (ignored by Git), tree hash `5ee1b605…`.
**A′** is an identical second copy. The whole starting checkout is in
`build/codec-study/worktree-start`. `build/codec-study/hash.py` makes the tree
hashes (SHA-256 over the LF-normalized SHA-256 of each file). The release gate
passed on A before anything changed (`verify-baseline.log`).

The Sensation converter's vendored Celer is **not** A. Its tree is `99bdf481…`,
synced on 10 December. `Collections`, `Dynamic`, `ReceiveModes`, `Structs`,
`Protocol` and `Queue` differ from A, so the two are measured separately.

**Reproduced first.** `build/advice-mxp3uaz1/check.luau` runs the converter's real
bridge in its own harness: one `Data.any` descriptor is compiled nine times in each
realm, into nine separate encoders. Nine compiled leaves held 95.9 KiB, and one shared
10.6–10.7 KiB (`repro-check.log`). That is memory under Lune for the leaves alone.

## Acceptance criteria

All candidates:

1. Every existing spec, the wire fixtures, types, packaging and the minified source
   pass `lune run tools/verify.luau`. No existing schema hash or packet byte changes.
2. No **confirmed** regression above 5% on an existing workload. An interval that
   touches 5%, or an identical-copy control outside ±5%, is inconclusive, and is
   reported as that and not as a pass.
3. New specs catch deliberate faults put into the new code.

| ID | Candidate | Accept when |
| --- | --- | --- |
| R1 | Reuse of compiled `Data.Any` codecs | Nine uses of one descriptor hold at least 60% less than in A. The codec's own source is unchanged, so encoding and decoding run the same code. Registration and first require are not slower. A descriptor nobody holds, and what was compiled for it, can be collected. Any setting that changes the codec gives a new one. |
| R2 | Reuse of other codecs | Only if a family measures more than 10% of what the converter's registered channels retain after R1. |
| P1 | `Data.packed` | At least 5% fewer bytes **or** 10% less encode plus decode time than `Data.Any` with `table.pack`, on most of the workloads an RPC layer sends (0 to 5 mixed arguments, snapshots, replies), in interpreted Lune, and slower by more than 5% on none of those. Exact argument lists. |
| M1 | Payload profiler | Every reported size equals the bytes captured by FakeNetwork, over every schema family and random values. Nothing on a send or receive path changes. First require grows by less than 2% and retained memory by less than 2 KB. |

## R1 — Share compiled `Data.Any` codecs

**Hypothesis.** A compiled `Data.Any` is about 60 closures and tables that depend only
on its descriptor and eight settings. Events registered with one descriptor can share
one, with no change to what encoding and decoding run.

**Approach.** `Codecs.compile` keeps the last codec of each descriptor in a module-level
table with weak keys, beside every setting it was compiled from: the four length limits,
`MaxInstancesPerPacket`, `MaxSchemaDepth`, `MaxAnyNodes` and whether the vector builtins
are there. A lookup happens only while registering. Enums, their order and the
`unsupported` policy belong to the descriptor, which is frozen when it is made; a table
that is not frozen is never remembered. The codec does not refer to its descriptor, so
nothing keeps either alive. `Codecs/Dynamic.luau` was not touched for this.

Why sharing is safe: the only state a codec keeps is its item counter, which every
argument resets, and neither direction yields or runs a caller's code while it counts.

Not used: the schema hash as the key (it leaves out the `unsupported` policy and every
limit), the caller's own tables (they can change), or a list of codecs per descriptor (it
would grow with every change of a setting).

| Tree | Hash |
| --- | --- |
| B, reuse alone | `2df04ba9…` |
| Final | `112abae7…` |

**Memory**, retained, interpreted Lune (`mem-base.tsv`, `mem-B.tsv`, `events-mem.tsv`,
`converter-mem.tsv`). A control of known size read right, and A′ matched A.

| | A | B |
| --- | ---: | ---: |
| Nine uses of one `Data.any` | 85.3 KiB | **10.6 KiB (−87.5%)** |
| One codec, descriptor still held | 9.84 | 10.45 (+0.6, the record) |
| 1,000 events with one `Data.any`, each | 12.70 | 3.37 |
| 1,000 events, each with a new `Data.any` | 12.69 | 12.73 |
| 1,000 events of scalars | 4.33 | 4.34 |
| Descriptor dropped, after collection | 0–2 | 0–2 |
| **The converter's bridge, a player, both realms** | 1,837–1,838 | **1,697–1,701** |

**In Roblox** (`studio/play-1.log`, `play-2.log`): 24 cloned copies of Celer in one Studio
Play server, each registering seven channels with nine uses of one `Data.any`. The heap
grew by 133–216 KiB a copy with Final (5 readings) and 194–326 with A or A′ (10), about 80
KiB less on average. Roblox's collector makes these readings coarse, so only the direction
and rough size are established. Registering the seven took 0.40–0.43 ms instead of 0.44–0.55.

The last row of the table is the converter's real source in its own harness, in scratch copies with
only Celer replaced. Its current vendored copy holds 1,817–1,821, so the saving there is
about 119 KiB a player, 6–7% of what that harness holds, with one Celer copy per player.

**Registration** (pinned, 12 fresh processes a tree in rotating order, `reg-B.txt`),
microseconds an event at 1,000 events:

| | A | A′ | B |
| --- | ---: | ---: | ---: |
| One `Data.any`, interpreted / native | 27.5 / 18.8 | 26.4 / 19.2 | **15.5 / 9.2** |
| A new one each | 31.7 / 22.3 | 32.6 / 22.1 | 33.2 / 23.3 |
| No `Data.Any` | 15.3 / 8.8 | 15.5 / 8.6 | 15.5 / 8.9 |

A descriptor used only once pays about 1 µs for the record, within the spread of A and A′.

**Correctness.** `tests/Spec/codec_cache.spec.luau`: sharing across events, nesting,
requests and responses; each of the eight settings gives a new codec while earlier events
keep theirs; equal hashes with different policies stay apart; two copies of the module
share nothing; descriptors and codecs are collected; nested sends, yields and failed
calls; 500 random values byte for byte against a codec compiled alone. 15 deliberate
faults, all caught (`faults-reuse.txt`).

**Verdict: adopted.** Its own criteria hold. For existing workloads see "Regression checks".

## R2 — Share other codecs

**Question.** After R1, does the converter, or an ordinary program, still compile
something large several times from one descriptor?

**Answer.** No (`converter-uses.txt`, `families-B.txt`). In one realm the bridge compiles
its `Data.any` nine times, and `Data.String`, `Data.Instance`, `Data.NumberU8` three times
and `Data.Vector3F32` twice, about 1 KiB each or less. Its three large lists of names
(`Data.literal`, 3.6 KiB, and `Data.oneOf` around one, 7.4 KiB) are three different
descriptors, so reuse by identity saves nothing there.

**Verdict: rejected without building it.** It would have added keys for every limit
and probe answer those codecs read, for no measured program. Also seen and left alone:
`Data.oneOf` keeps a second table of a literal's values, about 2 KiB for 33 names.

**Reopen when** a program is shown to register one large `Data.literal`, `Data.oneOf` or
struct descriptor many times and to retain more than 10% of its Celer memory in the copies.

## P1 — `Data.packed`

**Hypothesis.** `table.pack` inside `Data.Any` pays for a table with a string key: a
second count, the key `"n"` and its value, 6 or 7 bytes, and a walk over the table's
pairs. An argument list needs one count.

**Wire.** The count as a varint, then the items. Elements with a form for `nil`
(`Data.Any`, `Data.Instance`, a `Data.oneOf` with either) write every item. Any other
element writes a bitmap of who is there, then those. Canonical form `packed(T,max)`.
Existing schemas keep their hashes. The count is read once from `n` with `rawget` and
checked before anything is written or allocated; `#` is never used, because the length of
a table with holes is not defined. A bitmap whose padding is not zero is refused, so a
list has one encoding.

| Tree | Hash |
| --- | --- |
| C, packed alone | `a8a7a5d2…` |
| C as benchmarked (with R1) | `00f11db1…` |

Two details that cost a measurement to find:

- Giving a new table its first named key rebuilds it, and the room `table.create` made is
  lost. Setting `n` first therefore threw the allocation away. Lists of up to 16 items are
  now copies of a blank made by `table.pack`, which has room for the items and `n`.
- A list of `Data.Any` runs `Data.Any`'s own loops for table items, where numbers are
  written without a call each, on one item budget.

**Against `Data.Any` with `table.pack`** (`packed.txt`, `packed.tsv`; pinned, 15 fresh
workers a mode, every scheme in every worker in rotating order; encode plus decode, [least,
most] over the workers; whole call is enqueue, flush and delivery on a simulated remote):

| List | Bytes | Encode + decode, interpreted | Native | Whole call, interpreted / native |
| --- | ---: | ---: | ---: | ---: |
| no arguments | 7 → 1 | −61% [−62, −60] | −50% | −28 / −15% |
| one `nil` | 7 → 2 | −34% [−35, −32] | −34% | −16 / −10% |
| one number | 10 → 3 | −61% [−62, −61] | −58% | −35 / −21% |
| one string | 15 → 8 | −55% [−56, −53] | −48% | −33 / −16% |
| Instance and number | 13 → 6 | −48% [−50, −47] | −48% | −30 / −18% |
| 3 mixed | 16 → 9 | −47% [−48, −46] | −46% | −32 / −18% |
| 5 mixed | 35 → 28 | −37% [−38, −36] | −37% | −28 / −15% |
| two `nil`s first / last | 11 → 5 / 10 → 5 | −29 / −23% | −41 / −30% | −17 / −14% |
| input snapshot, listed enums | 103 → 96 | −10% [−13, −7] | −6% | −10 / −4% |
| method request | 42 → 35 | −26% [−29, −25] | −20% | −21 / −11% |
| method reply | 45 → 38 | −16% [−17, −14] | −10% | −13 / −7% |
| nested tables | 36 → 29 | −15% [−16, −12] | −13% | −12 / −9% |
| 200 numbers | 408 → 402 | −27% [−35, −22] | −31% | −27 / −25% |
| **5 items in 20** | 27 → 26 | **+52%** [+50, +58] | +16% | +37 / +4% |
| **64 `nil`s** | 7 → 65 | **×15** | ×8.6 | ×8 / ×3 |

The input-snapshot row compares the same listed-enum descriptor on both sides. The
`+enums` lists otherwise measure like the plain ones.

`Data.packed` of a typed element: `(5, nil, nil)` 10 → 3 bytes and −53%, three Instances
17 → 7 and −71%, 200 strings 1,700 → 1,519 and −34%, but 200 `NumberU8`s natively **+32%**.
A schema that lists the arguments wins everywhere (`3 mixed`: 6 bytes, −77%), and a plain
array of 200 numbers takes 96% less time. The documentation says so.

**In Roblox Studio**, interpreted (`studio/play-1.log`, the bridge's listed enums, median of
41 alternating rounds): 3 mixed −41%, 5 mixed −32%, five with two `nil`s −37%, input
snapshot −10%, method reply −16%, 200 numbers −32%, 5 items in 20 +36%. Bytes are those
above. Forwarded calls with leading and trailing `nil`s, `false`, no arguments, an
Instance, a listed enum, a function and a CFrame came back right over real remotes.

Decoded lists take as much memory as today, or less (5 mixed: 209 → 160 bytes).

**Correctness.** `tests/Spec/packed.spec.luau`: exact bytes; every position of `nil`;
invalid counts and packets; limits, nested too; Instances; 22 nestings; 1,600 random
lists against `Data.Any` and against an array; every truncation refused; forwarded calls,
replies, yields and kept lists. Two packed events are in `fuzz.spec`. 28 deliberate
faults, 26 caught (`faults-packed.txt`). The two that pass only make a refused or empty
list allocate up to 1 MB for a moment, which nothing a spec can read shows.

**Verdict: correct and faster, but held back.** Every named RPC workload is smaller and
faster. The two lists that are mostly `nil`s are slower. They are not among "0 to 5 mixed
arguments, snapshots, replies", but a wrapper around a function with many optional
arguments could send one. A bitmap for `Data.Any` would fix them and add a byte to every
other call, so it was not used.

It was first left in the tree and then taken out, because the stock throughput gate failed
in three of four runs with it ("Regression checks" below). It is not proven to be the
cause: no code those rows run was changed, and an identical copy failed once too.

It is kept in `build/codec-study/packed-candidate/packed.patch` with its spec, types and
documentation (apply with `git apply --ignore-whitespace`), and as a full copy beside it.
That folder is not in Git.

**Reopen when** a gate that an identical copy passes in both orders also passes in both
orders with packed, or when native Booleans is measured in a real native Roblox server.

## M1 — `Celer:measure`

**Hypothesis.** The compiled codecs already say exactly what a value costs. A report only
has to encode once into a private buffer and walk the bytes.

**Approach.** `src/Measure.luau` is required by the first call to `Celer:measure` or
`Celer:measureSchema`. It encodes with the event's own codecs, one argument after another,
into its own buffer and Instance list, then walks those bytes with the schema. It never
goes back to the value, whose fields may have code behind them. The walk must end exactly
where each codec did, and its four kinds of bytes must add up, or it raises. So a codec
whose layout changes without `Measure.luau` fails loudly, and the spec fails first.

Events do not keep their schemas, only codecs and a hash, so field names need
`Config.KeepSchemas`. A schema whose hash no longer matches the registered one is not used.

Not done: attribution by array index (merged into `[]`), Instance reference sizes
(unknown), compression, and any claim about bandwidth.

| Tree | Hash |
| --- | --- |
| D, profiler alone | `63ed3883…` |

**Accuracy.** `tests/Spec/measure.spec.luau` compares reports with the packets FakeNetwork
captures: 37 calls that cover every schema family, and 2,880 random values of 240 random
schemas. All equal, in bytes and Instances. The breakdown is checked against sizes worked out by
hand, and against what removing one field saves. `Fits` is right to the byte at the packet
limit for events, unreliable events and functions. 28 deliberate faults, all caught
(`faults-measure.txt`).

In Studio, over a real RemoteEvent, three measured calls (a packed list, typed packed lists
with an Instance, and a struct with columns, a map and `Data.Any`) matched the length of
the buffer the server received: 29, 15 and 72 bytes.

**Cost when unused** (`heap.luau`, two runs): a loaded Celer holds 146.45 KiB instead of
145.6–145.9 with the profiler alone, 146.95 with everything. The spec checks that the
module is not loaded before its first use, and that a queue holding a call is the same
after 40 measurements. The Studio sizes and the fault run above were made with packed
still present; its cases left the spec with it.

**Verdict: adopted.** For existing workloads see "Regression checks".

## Regression checks: plan for the second run

Written after the first `reliable.luau` run of A against Final (12 blocks, seed 90210)
came out **inconclusive**: no row failed, 11 passed, 13 had intervals too wide to decide,
and several medians lean 2 to 4% slower. One larger run follows: all 24 rows again, 48
blocks, seed 90311. Both results stand, and there is no third.

**Result** (`bench/reliable-2`, `bench/confirm-2`). No row failed. 20 of 24 pass and four
are inconclusive: native Numbers +4.7% [−3.7, +11.6], with an identical copy that drifts
too; native Entities as arrays +3.6% [+1.3, +6.1] and as columns +3.7% [−1.2, +5.8];
interpreted Numbers +0.4% [−3.4, +5.3]. Interpreted Entities pass at +2.7% [+1.5, +4.0].

`confirm.luau` on native Booleans is **inconclusive**: +0.4% [−0.1, +1.7] when both trees
share a process, and +3.3% [+0.8, +6.0] and +4.0% [+1.9, +6.9] in fresh processes, where
the identical copy shows +0.1% and +0.9%. That is under the 5% limit and is a regression by
C0's 3% rule. (A first attempt ended as invalid before timing, because the snapshots were
read-only.)

## Regression checks: plan for attribution

Which change costs native Booleans its 2–4% in a fresh process? One `confirm.luau` run each
for B, C and D against A, seeds 90321 to 90323. They explain the result above and cannot
overturn it. Then the stock throughput gate, A and Final, once in each order.

**Result.** Compiled-codec reuse alone (B) and the profiler alone (D) are both **below**
the threshold: fresh processes gave −1.7% and −1.6% for B, +1.7% and +0.6% for D. Packed
alone (C) is **inconclusive**: +6.3% [+2.6, +10.2] in one block, −0.4% [−1.9, +5.1] in the
other.

The stock gate **failed in both orders**. Baseline first: interpreted Numbers +6.4%, native
Booleans +6.8%, native Numbers +5.5%. Final first: native Booleans +6.6%, native Numbers
+9.9%, native Entities as columns +6.8%.

## Regression checks: plan for the gate's control

The gate runs above had no identical copy of the baseline, and do not say which change is
responsible. One more set, written before it ran: the stock gate on A, an identical copy
of A, BD (reuse and the profiler, no packed) and Final, in that order and then reversed,
each compared with the A of its own order.

- If BD passes both orders and Final fails again, packed is the cause. It leaves
  `src/` and is kept as a patch.
- If BD fails both orders as well, packed is not shown to be the cause.
- If the identical copy fails, the gate cannot tell these trees apart today.

The failed gate above stands whatever this shows: Final has not passed the release gate.

**Result** (`gate2/`).

| Tree against A | First order | Reversed order |
| --- | --- | --- |
| Identical copy of A | **fail**: native Booleans +7.3% | pass |
| BD, reuse and profiler | pass | pass |
| Final, with packed | **fail**: interpreted Booleans +6.0%, native Booleans +7.3% | pass |

Both the first and the third rule apply: BD passes twice and Final fails again, and the
identical copy fails as well. So packed is **not proven** to be the cause, and it is not
verified either: with it the gate failed three runs of four. It left `src/` and is kept as
a patch. What remains is reuse and the profiler.

## Final check of what remains: plan

Tree `46adcd3a…`: BD, with the packed layout also gone from `Measure.luau`. One
`confirm.luau` run against A (seed 90330) and one `paired.luau` run. BD's two gate runs
above are its gate result.

**Result.** `lune run tools/verify.luau` passes (`verify-bd.log`).

`confirm.luau` is **inconclusive** on native Booleans (`bench/confirm-Ship`): +1.0%
[−2.0, +1.7] in a shared process; +3.9% [−1.0, +9.2] and +2.0% [−1.2, +5.9] in fresh ones.
No interval shows a loss, and none of the fresh ones excludes 5%. Reuse alone and the
profiler alone were both below the threshold in their own runs.

`paired.luau` has a median of −0.4% over 250 figures, with 24 above +5% against 16 for an
identical copy. Most are flushes of a few microseconds, and in all but one the middle 80%
of pairs includes zero. The exception is native delivery of one map with Instances,
+7.8% [+0.6, +25.6].

`reliable.luau` was run on Final only, not on this tree.

So what remains has passed the stock gate in both orders, has no confirmed regression, and
has one open question: native Booleans in a fresh Lune process. None of this is a
measurement of native code in Roblox.
