# Celer roadmap

Work through the phases in order; within a phase, items are ordered by
priority. Each item lists what "done" means. The rules in `GEMINI.md` apply
throughout: clean implementation, a measured before/after number for every
speed change, specs with every change, and ask before pushing, tagging or
releasing.

## Status

|Phase|State|
|---|---|
|0|Done.|
|1|Tooling done (fresh-process median + P10-P90, affinity-pinned on Windows).|
|2|Done in `v0.2.1` and extended in `v0.2.2`–`v0.3.1`. In 3-round pinned `luneblox` across all 19 libraries (`benchmarks/results/rivals.csv`, `v0.3.2`), Celer leads serialized libraries in native `Dict`, `Numbers`, and `Vectors`, and interpreted `Booleans`, `Dict`, and `Strings`, and with generated codecs in `Entities` in both modes (see `docs/DESIGN.md`).|
|3|Done.|
|4|Done (`v0.1.0` through `v0.3.1` shipped).|
|5|Item 1 is on the hub's `celer-network` branch and passes its Lune smoke test; it needs a Studio run before merging. Items 2 and 3 wait for the maintainer.|

## Historical Studio review baseline (`712730e`, pre-`v0.2.1`)

> Note: This table is kept as the historical `712730e` Studio checkpoint. See `docs/DESIGN.md` and `benchmarks/results/` for current `v0.3.1` measurements and 19-library `luneblox` rival comparisons.

Courier's throughput bench in Roblox Studio (see `docs/BENCHMARKING.md`), FPS,
two runs each, all libraries in the same place, everything interpreted (native
code generation was not active in Studio). Higher is better.

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer 712730e|
|---|---|---|---|---|
|Booleans|212, 180|180, 148|208, 172|204, 176|
|Dict|79, 68|79, 67|84, 72|72, 69|
|Entities|156, 138|124, 106|138, 108|139, 116|
|Numbers|176, 128|184, 136|196, 164|193, 164|
|Strings|46, 46|47, 39|58, 46|50, 42|
|Vectors|204, 208|208, 208|193, 204|193, 196|

Client bytes allocated per message: Celer 12 B on Booleans, Entities and
Vectors (Courier's level), 1,036 on Numbers, 2,023 on Dict, 3,322 on Strings.
Memory held after the run: about 600 KB per side (lowest of the four, with
QuickNet²).

So Celer is level with QuickNet² on four tests, behind it on Dict and Strings,
and behind Courier on Entities. All specs pass on source and minified builds.

## Phase 0: correctness fixes (do first)

1. **Isolate listener errors.** `Signal:Fire` calls sync listeners directly, and
   `dispatchCalls` rethrows a listener error, so one failing listener skips the
   event's other listeners and drops the rest of the packet. A client can
   trigger that by sending values that make game code error. Run each sync
   listener under `xpcall` with a traceback `warn`, and keep dispatching.
   Done: a spec where the first of two listeners errors shows the second still
   runs and later calls in the same packet are delivered, on both sides.
2. **Decide and test yielding in sync listeners.** A `Connect` listener that
   yields currently suspends the remote handler mid-packet. Either document
   `Connect` as blocking (like a RemoteEvent handler that yields) and test that
   later calls arrive in order after it resumes, or route yielding listeners to
   `ConnectAsync`. Done: the chosen behavior is in the README and specced.
3. **No closure per call.** `dispatchCalls` builds `fireTail` for every call with
   more than three arguments, and `runLoop` per packet. Build a per-event
   dispatch function at registration (per arity) instead. Done: same specs
   pass; allocation per call for a 5-argument event is 0 B in the Lune bench.
4. **Idle cost.** The Heartbeat connection runs every frame even with nothing
   queued. Connect it only while a queue has calls, and disconnect on the first
   empty frame. Done: a spec shows no frame connection while idle and one
   after a fire.
5. **One runtime per DataModel.** Two copies of the Celer module share the
   `CelerRemotes` folder and would assign clashing event ids. Detect a second
   runtime and error with a clear message (or share the first runtime).
   Done: specced.

## Phase 1: trustworthy measurements

1. **Shim Vector3 in the Lune bench** as Luau's native `vector`
   (`Vector3.new = vector.create`; components read as `.X/.Y/.Z`), the way
   Roblox represents it, so Vectors is not dominated by Lune userdata calls.
2. **Stable numbers.** The recorded Entities AoS figures disagree (17.6 vs
   31.3 ms/frame interpreted). Use more frames, report median and P10-P90, run
   each configuration in a fresh process, and add an allocation column
   (`gcinfo()` per frame, with frames that collected excluded).
3. **Commit results as data** (`benchmarks/results/*.csv`) plus a script that
   compares two result files and flags changes over 5%.
4. Copy the Studio baseline table above into `docs/DESIGN.md`.

Done: two consecutive runs of the Lune bench agree within 5% on every test.

## Phase 2: close the measured gaps

Measure each in the Lune bench first, then confirm in Courier's Studio bench
(ask the maintainer to run it if you cannot run Studio).

1. **Dict** (72 vs QuickNet² 84, Courier 79). Profile encode and decode
   separately. Ideas to measure: writing string keys and u8 values in one pass,
   `string.pack` for a slice of keys, decoding values in place as each key is
   cut, presizing the result table.
2. **Strings** (50 vs QuickNet² 58). Celer allocates a quarter as much as
   QuickNet² here, so find where the time goes: per-slice `string.pack` /
   `string.unpack` with cached formats on interpreted clients, and whether the
   length validation pass can be folded into the write.
3. **Entities** (139 vs Courier 156). The default table-per-struct decode is
   near Luau's floor for runtime keys. Check the encoder first (scratch-table
   plus one `string.char` per message vs the loop, end to end), then make the
   receive modes (`Data.columns`, `Data.view`, `Data.refilled`) easy to find in
   the README with their measured gains.
4. **Vectors** (193-196 vs 204-208). Check the Vector3F32 array codec reads
   components once per vector and writes with as few calls as possible; use
   `buffer.writevectorf32x3` when the runtime has it.

Done: Celer at or above QuickNet² on every test in two Studio runs, with each
win recorded in `docs/DESIGN.md`.

## Phase 3: hardening

1. **Fuzz the receive path.** Random and mutated packets (wrong counts,
   truncated calls, huge lengths, bad Instance lists, reply bits, sentinel
   abuse) into the server's receive function: it never errors out of the
   remote handler, never allocates past the configured caps, and never
   resumes another player's invoke. Thousands of seeded cases in a spec.
2. **Player lifecycle.** After `PlayerRemoving`, nothing refers to the player:
   queues, rate buckets, pending invokes, early-call holds. Specced with a
   weak-table check.
3. **Defaults review.** `MaxPacketSize` 64 KB and `MaxCallsPerFrame` 1024 are
   fine for games but document them and what happens at the limit (split,
   drop, warn).
4. **Schema mismatch.** A client built with different schemas refuses with a
   clear error, specced for argument and response schemas.

## Phase 4: API and docs

1. Luau types for the public API (`Event<A...>`, `Function<A..., R...>`) so
   users get checked arguments and autocomplete.
2. `docs/API.md`: every `Data` type with its wire size and range, every event
   and function method, Config fields, receive modes.
3. README: install, quick start, the benchmark table, and a "coming from
   QuickNet" section mapping `register`, `Data`, `Response` and invokes.
4. `CHANGELOG.md` kept current; version `0.1.0` when phases 0-3 are done.

## Phase 5: adoption

1. Port the Sensation hub's `Packages/Network.luau` to Celer on a branch of
   `hub-caelum` (it uses `register`, `Response`, `InvokeServer`,
   `InvokeClient`, `FireClient`, `FireAllExcept`; types `Buffer`, `Instance`,
   `String`, `StringLong`, `NumberU8/U32/I8`, `NumberF32`, `Boolean`,
   `EnumItem`, `{String}`). A Lune smoke test round-trips every hub event.
   Ask before pushing.
2. Then the converter's `QuickNetTransport`, which needs a design discussion
   with the maintainer first.
3. Publishing (Wally, GitHub org) waits for the maintainer: the GitLab
   repository uses SHA-256 object IDs, which GitHub does not accept.
