# Changelog

## Unreleased

- Added per-channel client startup queue limits and an optional `ClientRegisterTimeout`. A client can retry a timed-out registration. Pending registrations validate their modifiers once their server ID arrives. Held calls no longer age while a listener yields during their delivery, a listener that never resumes no longer stalls calls behind it that could run (it keeps the rest of its packet while those still wait on a registration), and a yielding listener no longer keeps later traffic queued once nothing is waiting on a registration.
- Added `TryInvokeServer` and `TryInvokeClient` for callers that need to distinguish a successful empty or nil reply from a timeout, a departing player, or a remote failure.
- Fixed listener dispatch when callbacks connect, disconnect, yield, or fire the signal recursively. A disconnected listener can no longer cause unrelated listeners to miss a call.
- Added `Data.VarUInt32` and ZigZag `Data.VarInt32` for 1–5 byte integers and `Data.flags(...names)` for 1–32 named booleans.
- Fixed `Data.literal` schema hashes that could match for different options, such as `literal("a", "b")` and `literal("a,string:b")`. Options are now quoted in the canonical form, so the hash of every schema containing `Data.literal` changes: update server and client together.
- Added fixed wire fixtures checked against v0.1.2, automated positive and negative public API type checks, and a single local and CI command that tests source and minified code and inspects both built models.
- Benchmark comparisons now validate each input and identify missing or added workloads. A missing baseline workload fails the regression gate.

- Expanded the multi-library benchmark suite in `celer-bench` from 4 to all 19 libraries (`BlinkBlox v1.6.3`, `Blink v0.18.9`, `Zap v0.6.29`, `NetRayCompile v0.2.1`, `NetRayChecked v0.2.1`, `ByteNet 92addc1`, `Packet 1.7.0`, `Warp 1.1.0-pre8`, `Satset v0.6.0`, `Roblox`, `BitNet f16394b`, `Lync 3dbcbd3`, `PakNet v0.9.0`, `Squash v5.0.0`, `VoidSentryUltimate V1.2.0` alongside `Celer`, `Courier`, `QuickNet`, and `QuickNet²`), with traffic caps lifted for 0% loss and rebuilt `bench-courier.rbxl`.
- Upgraded `tools/studio/bench.py` with `--libs` presets (`all`, `blinkblox`, `core`, or custom lists), `--csv` export, place availability checks, dynamic timeouts, and `Lost`/`unsupported`/`(wrong data)` reporting.
- Added a clean-room headless `luneblox` comparative runner (`celer-bench/headless/RobloxEnv.luau` and `compare.luau`), recorded full 19-library P-core measurements in `benchmarks/results/rivals.csv` and `docs/DESIGN.md`, and updated `docs/BENCHMARKING.md`, `README.md`, and the site benchmark charts (`tools/site/build.py`, `tools/site/bench.css`).

- Added `--fires N` to `tools/studio/bench.py` (sets `FiresPerFrame` for the run, restored afterwards) so the 4× load Studio runs are reproducible.
- Re-ran the Studio benchmark for Celer `0.1.2` (10 runs, 4 rounds, plus 10 runs at 1,000 messages a frame) and refreshed the README, `docs/DESIGN.md` and the website: Dict, Strings and Entities (vs QuickNet²) are wins, Numbers and Vectors tie QuickNet² at 250 messages, `Numbers` leads QuickNet² by +13.5 FPS at 4× load, and `Vectors` at 4× is a tie within noise.
- Fixed `{ Data.Vector3F32 }` array encoding accepting a plain table with `X`/`Y`/`Z` fields and an `__add` metamethod; it now raises `expected Vector3 in array` (`src/Codecs/Collections.luau`, one check per array after the fast loop).
- Tried and reverted Lune-tuned `u8` array and Vector3 array encoders and decoders: they beat QuickNet² under `luneblox` but lost to `0.1.2` in Studio (the load probe selected a 4,096-byte `string.char` slice that allocates 1,024 B per message). See `docs/DESIGN.md`.

## 0.1.2 - 2026-12-08

- Optimized `{ Data.Boolean }` arrays across Studio VM, Lune interpreted, and `--!native` (`src/Codecs/Collections.luau`, `src/Codecs/init.luau`):
  - Replaced `writeBoolBytesByTree`'s index-arithmetic loop with 256-bool `GETTABLEN` chunks (reading `val` directly for the first 32 bytes and copying subsequent chunks once into lazy `BOOL_SCRATCH256`) and added an `__index`-raising `BOOL_FAIL_MT` metatable across the 60 nibble-tree nodes so invalid elements and `nil` holes error without a per-message `pcall` while buffer OOB still propagates cleanly.
  - Upgraded `decodeRows` to overlapping `4 × readu32` (96-bit) `BOOL_FLAT12` blocks and `decodeBtest` to `readu32` 32-bit word unrolls (`fullWords`) with typed `out: { boolean }`.
  - Updated the load-time bool probes to rotate across all 32 random buffers and alternate round order.
  - Measured results: Studio VM compiled codec (`1,000 × 1,000`) encode `-12.0%` median (`9.709 -> 8.543 ms`), decode `-11.1%` median (`16.645 -> 14.800 ms`); 10-run 4× `Booleans` Studio stress test (`1,000` msgs/fr, `0.0%` loss) improved to **86.0** median / **84.30** mean FPS vs Celer `0.1.1` (`81.0` / `78.30`, 95% CI `[+0.90, +11.40]`), QuickNet² (`74.0`), Courier (`74.0`), and QuickNet (`54.0`); 11-round P-core Lune baseline improved interpreted `Booleans` by `-14.59%` (`8.990 -> 7.678 ms`, encode `-25.98%` `5.766 -> 4.268 ms`, `130.2 FPS`) and `--!native` `Booleans` by `-1.05%` (`2.007 -> 1.986 ms`, `503.5 FPS`; earlier `--suite core` run measured `7.572` / `1.928 ms`).

## 0.1.1 - 2026-12-08

- Added a load-probed `ipairs` + `acc += v` fast-path encoder for `{ Data.Vector3F32 }` arrays (`useIpairsForVec3Encode`), picking the `ipairs` path in interpreted Studio (`12/12` loads) while keeping the typed unroll-4 encoder for `--!native` (`0.371 ms`, `2,698 FPS` in Lune; interpreted `Vectors` `-4.68%` `3.419 -> 3.259 ms`, encode `-7.70%`). In a 10-run 4× `Vectors` Studio stress test (`1,000` msgs/frame, below the 240 FPS ceiling), Celer improved from `112.0` (`v0.1.0`) to **127.0 FPS** (`124.40` mean), beating QuickNet² (`116.0`), Courier (`114.0`), and QuickNet (`107.0`).

## 0.1.0 - 2026-12-08

- Optimized `Vector3` codecs for `--!native` and preserved Luau type annotations in minified builds (`.darklua.json5` no longer strips types, keeping `--!native` hints and public `export type` definitions): typed `vector` locals, unroll-4 encode/decode across arrays and `Data.columns`, and split `useVecBuiltin` closures cut Lune `@native Vectors` by **-52.88%** (`0.800 -> 0.377 ms`, encode `-79.44%`, `2,650 FPS`; interpreted `-2.54%`, Studio VM encode `-5.8%`).
- Optimized array and map codecs and hardened load-time probes (10-run Studio medians: Dict **114**, Strings **76**, Numbers **216**, Booleans **228**, Vectors **226**, Entities **170.5**):
  - Dict mode-0 wire format now uses a single `u32` total byte length (`[u16 count][u8 0][u32 byteLen]`) with a simplified `writeUsualMap` encoder and `FMT_S1B_32`/`16`/`8` unpack decoder.
  - Vector3 arrays add `sizeFn`, unroll encode by 2, and unroll decode by 4 (`Vector3.new`).
  - `NumberU8` arrays fix `U8_CHAR_SLICE = 512` to stay inside `string.char`'s stack buffer (eliminating 1,024 B/msg client allocation on `Numbers`, +5.6 FPS mean in Studio).
  - String arrays tune `PACK_CHUNK = 36` to avoid 512-byte heap spills, cache `prevCount`/`prevFmt`, split encode/decode load probes (`@native` Strings -19.65% in Lune), and stabilize `timePair` (7 samples + `BOOL_FLAT12` warmup).
- Faster boolean and `NumberU8` arrays on interpreted Luau (Lune: Booleans -12%, Numbers -9% a frame): booleans decode six bytes at a time through a 12-bit table and encode through 4-bit trees, and `u8` arrays choose at load between `string.char`, garbage-free lookup tables and a loop (new `U8EncodeMode` setting). No change in Studio's bench outside noise; the README table is now the median of 10 runs.
- Faster boolean array encoding on interpreted clients (a lookup tree, chosen at load; new `BoolEncodeMode` setting), and slightly less work per message when sending and receiving.
- Faster encoding of string arrays (a quarter of the client garbage; Studio Strings bench +4% FPS), string-keyed `u8` maps and six-`u8` struct arrays.
- A documentation site on GitLab Pages with the API reference, design notes and benchmark charts.
- A copy of Celer with the `CelerLocalRemotes` attribute keeps its remotes inside the module, so packages cloned several times can each run their own.
- Luau types for the public API (`Celer.Event<A...>`, `Celer.Function<A..., R...>`, typed `Celer.Data`), checked in `tests/Types`.
- `docs/API.md` covers every method, schema, receive mode and limit; the README has install, quick start, a QuickNet mapping and the benchmark table.
- Hardening:
  - Fixed: a `Data.refilled` array whose decode failed partway could leave rows behind for the next call, including another player's.
  - Fixed: after a schema mismatch the client held every later packet for 10 seconds, or decoded function calls as plain events. The refused event now drops its packets and raises on use.
  - Fixed: the 257th Instance-carrying call in a frame raised instead of starting a new packet.
  - Seeded fuzzing of the server receive path, a player cleanup check, and a limits table in `docs/API.md`.
- Faster receiving of string-keyed maps and string arrays on interpreted clients (Dict workload -26%, Strings -24% in the Lune bench); the wire format is unchanged.
- Benchmarks: each case runs in its own process over several rounds, with median, P10-P90 and allocation columns, CSV output, and `benchmarks/compare.luau` to flag changes over 5%.
- Vector3 codecs accept Luau's native `vector` by `type` before falling back to `typeof`.
- Phase 0 correctness fixes:
  - Isolate `Signal` sync/async listener errors via `xpcall` with traceback `warn` without skipping remaining listeners or packet calls (`Signal.luau`).
  - Document blocking/ordering `Connect` yield semantics and non-blocking `ConnectAsync` in `README.md`.
  - Eliminate per-call `fireTail`/`replyTail`/`reqTail` closures and per-packet `runLoop` closure via registration-time dispatch closures and 4/5-arg tuple unrolling (`Protocol.luau`, `Invokes.luau`, `Compiler.luau`).
  - Connect `RunService.Heartbeat` lazily on queue writes or inbound server traffic and disconnect on the first empty frame (`Protocol.luau`, `Invokes.luau`).
  - Detect duplicate Celer runtimes in the same `DataModel` and raise a clear error (`Protocol.luau`).
- Milestone 2 datatypes, schema combinators, and low-allocation receive modes:
  - Roblox datatype codecs (`Color3`, `Color3F32`, `BrickColor`, `UDim`, `UDim2`, `NumberRange` with inverted/NaN guard, `Rect`, `Vector3int16`, `Vector2int16`, `Region3int16`, `Faces` LUT, `Axes` LUT) in `Codecs/Roblox.luau`.
  - IEEE-754 float16 (`NumberF16`, `Vector3F16`, `Vector2F16`, `CFrameF16`) and fixed-point quantization (`Data.fixed(min, max, bits)`) in `Codecs/Quantized.luau`.
  - Bounded schema constructors (`Data.string`, `Data.buffer`, `Data.array` with optional `minLen`, `Data.map`), `Data.tuple(...)`, and tagged `Data.union(tagField, variants)`.
  - Opt-in low-allocation receive modes (`Data.columns`, `Data.refilled`, `Data.view`) in `Codecs/ReceiveModes.luau`, specs in `tests/Spec/datatypes.spec.luau`, `combinators.spec.luau`, and `receive_modes.spec.luau`, and receive-mode benchmarks in `benchmarks/throughput.luau`.
- Milestone 1 runtime-schema networking implementation:
  - Public API (`register`, `Data`, `FireClient`/`FireClients`/`FireAllClients`/`FireAllExcept`/`FireServer`, `OnServerEvent`/`OnClientEvent`, `Response`, `InvokeServer`/`InvokeClient`, `Unreliable`, `flush`, `SetRateLimit`, `SetResponseTimeout`) and configuration defaults (`Config`).
  - Schema descriptors (`NumberU8/U16/U32`, `NumberI8/I16/I32`, `NumberF32/F64`, `Boolean`, `String`, `Buffer`, `Vector3F32`, `Vector2F32`, `CFrameF32`, `Instance`, `EnumItem`, `optional`, `literal`, arrays, string-keyed structs, maps) with deterministic canonicalization and FNV-1a schema hashing.
  - Compile-time schema compiler with 0/1/2/3/N-arg fast paths, load-time runtime probes, specialized collection/struct codecs, and `table.clone` struct templates.
  - Linked-list `Signal` with pooled coroutine `ConnectAsync`, `Once`, `Wait`, and `Disconnect`.
  - Growable transactional `Queue` with grow-and-retry on OOB, ACID rollback (including speculative split undo), 900-byte unreliable splitting, packet buffer reuse, and idle-frame buffer release.
  - `Protocol` and `Invokes` with 15-bit request IDs and `0x8000` reply bit, event ID `0` failure sentinels, per-player server pending maps, `Instance` side-list sanitization, rate limits, frame call caps, client early-call holding with 10-second expiry, and `PlayerRemoving` cleanup.
  - Production-sized default `Config` limits (`MaxPacketSize = 65536`, `MaxCallsPerFrame = 1024`, etc.) with live packet-limit updates, and Darklua minification configured to preserve `--!native` and `--!optimize 2` directives.
  - Full test suite under `tests/Spec/` (codecs, security, signal, queue, events, functions) and Lune throughput benchmark under `benchmarks/throughput.luau`.
- Project scaffolding.
