# Changelog

All notable changes to Celer are documented here.

## 0.3.6 - 29 December 2026

- Updated vendored Nuntiare to v0.3.2 (`0c98453`). Connecting and disconnecting is 1.10 to 1.16 times as fast in native code (Apple M1).
- Made a codec test pass on ARM64, where Luau turns `NaN` into 0 instead of raising. A `NumberU8` array that holds both `NaN` and a numeric string such as `"65"` is an error on x64 and sends 0 for the `NaN` on ARM64. No behaviour changed.
- Corrected the `Data.NumberF16` limit in the API: values up to 65,504 are finite, and only those from 65,520 round to infinity.

## 0.3.5 - 29 December 2026

No wire format or schema hash changes.

### Fixed

- **Errors name the calling line.** Invalid `Config` values, `register`, `Response`, the other event methods, fires, invokes, views, `Data.*` constructors and `measure`/`measureSchema` raise at the caller, interpreted and native. Under `-O2` inlining, many lost the caller's file and line. Message text is unchanged. Errors found while encoding a value, and packets over the size limit, still name a line inside Celer.
- **A failed Boolean array kept a user value alive.** When an array of 264 or more flags ran out of buffer space before a copied value was validated, the encoder's scratch table kept it referenced.

### Changed

- Updated vendored Nuntiare to v0.3.1 (`fc1dabd`). A deferred fire that fails to enqueue no longer keeps its arguments alive, and signal errors name the calling line.

### Testing

- Every library spec also runs as native code (`--native`), against source and minified modules. Lune leaves a chunk with its own environment interpreted, so no spec had run natively before.
- The gate runs specs 6 at a time, tooling and library specs in one pool, except the three with time limits, which run alone, and the spec watchdog no longer holds each process open for its whole deadline.

## 0.3.4 - 26 December 2026

- Updated vendored Nuntiare to v0.3.0 (`cba6fc2`) and explicitly selected `"Roblox"` dispatch mode for `OnServerEvent` and `OnClientEvent`. Revalidate a replacement generated codec entry and reuse tagged struct factories across validation samples. Wire formats are unchanged.
- Refreshed the isolated and 19-library headless measurements on 26 December. Refreshed Studio core and 4× results in 20 pinned Play Solo runs with a 240 FPS cap, no loss or payload mismatches.

## 0.3.3 - 24 December 2026

No wire format or schema hash changes; servers and clients can upgrade independently. The runtime is 0.3.2's (only `Celer.VERSION` differs in `src/`), so the Lune baseline is not re-recorded. To get the faster decoders, run `tools/gen_codecs.luau` again; modules it wrote before still work.

### Performance

- **Generated `u8` struct arrays build their rows from table literals (`tools/lib/gen_codecs.luau`):** `{ Struct }` arrays of up to 32 `NumberU8` fields decode with `out[i] = { id = ..., x = ... }` instead of a `table.clone(template)` call and a store per field. In Studio Play Solo (Entities, 10 paired runs) a game using `Config.CompiledCodecs` now runs ahead of Courier, `+3.7` FPS `[+1.1, +6.2]`, where the clones were level with it (`+0.1` `[-2.0, +2.2]`) and Celer without generated codecs is `6.6` behind. The cost is less even garbage collection: the slowest tenth of Studio samples starts at `120` FPS against `126` with clones (Courier `116`), and in LuneBlox the P99 frame rises to Courier's level. Details in `docs/DESIGN.md`.

### Fixed

- **Field names such as `"@Q1"` (`tools/lib/gen_codecs.luau`):** a struct of six `NumberU8` fields with a field named `@Q` and a digit from 1 to 6 made `tools/gen_codecs.luau` write a module that did not compile.

### Documentation

- **The 19-library LuneBlox comparison is re-recorded (24 December 2026), with 0.3.2's runtime and this release's generator:** `benchmarks/results/rivals.csv` gains a `CelerGenerated` entry (Celer with `Config.CompiledCodecs`, shown apart from the 19 libraries) and a `total_mean` column, since medians leave out most garbage collection pauses. The benchmarks page shows both. With generated codecs Celer has the lowest Entities median and mean in both modes; without them it is `#4` by median.

## 0.3.2 - 17 December 2026

No wire format or schema hash changes; servers and clients can upgrade independently.

### Performance

- **Vector3 codecs use the `buffer.writevectorf32x3` / `readvectorf32x3` fastcalls (`src/Codecs/Collections.luau`, `Primitives.luau`, `ReceiveModes.luau`, `Dynamic.luau`):** Roblox Studio 0.751 has both functions, and Celer already used them, but it fetched them through `(buffer :: any)`, which stops the Luau compiler from making them builtin fastcalls. Named plainly, and with the array encoder letting the builtin reject non-vectors (a failure is checked again to name the bad element), Studio's VM encodes 1,000 arrays of 100 `Vector3` in `1.04` instead of `2.03 ms` (`-48%`) and decodes them in `1.71` instead of `2.42 ms` (`-27%`); a single `Vector3` encodes `-21%` / decodes `-27%`, `Data.columns` `-34%` / `-36%`, structs with two `Vector3` fields `-15%` / `-11%`, `Data.Any` `-6%` / `-8%`. In Studio Play Solo at 4× load (1,000 messages of 100 vectors a frame, 10 runs), `Vectors` rose from `129` to `149` FPS median, paired `+18.7` `[+15.0, +22.1]`, and now leads QuickNet² by `+8.7` `[+5.6, +12.2]` instead of trailing it. Runtimes without the functions keep the `writef32` path.
- **Native `u8` arrays keep the loop decoder (`src/Codecs/init.luau`):** when the load probe picks the plain loop encoder (native code), it no longer races `string.byte` against the loop decoder, a short race that picked the slower decoder on 18 of 24 LuneBlox `@native` server loads. Native LuneBlox `Numbers` (24 fresh loads a side, 200 frames, 64 MB held): total `-6.3%` `[-8.0, -4.6]`, decode `-3.8%`, with an identical-copy control at `-0.5%` `[-2.7, +1.7]`. Interpreted loads are unchanged.

### Changed

- **Type checks need luau-lsp 1.71.0** (`rokit.toml`, `.github/workflows/ci.yml`, `tools/typecheck.luau`), which knows the two vector functions; `tools/typecheck.luau` keeps the old type solver with `--flag:LuauSolverV2=false`.
- **Probe logging:** `benchmarks/throughput.luau` prints every probe choice with its timings for each mode, and `tools/studio/bench.py` writes the Studio probe's choices to `probe.json` before a run.
- **Lune baseline re-recorded for 0.3.2 (`benchmarks/results/baseline.csv`):** Lune has no vector builtins, so only the native `u8` decoder changed there. Against the 0.3.1 file most rows read `1-4%` slower, but 0.3.1 measured again in the same pinned session read the same: against it, 0.3.2 is within `±1%` on most rows and faster on native `Numbers` (`-4.4%`, decode `-7.5%`). The shift is the machine, not the release.

## 0.3.1 - 16 December 2026

No wire format or schema hash changes vs `0.2.x` / `0.3.0`; servers and clients can upgrade independently.

### Security

- **`Data.Any` upfront container-node accounting (`src/Codecs/Dynamic.luau`):** `decodeTable` and `decodePairs` now charge container element/pair counts against `Config.MaxAnyNodes` **before** calling `table.create(n)` (`encodeTable` also charges upfront), preventing nested-list preallocation heap amplification (`8,384`-byte 31-level `T_ARRAY` decode heap delta reduced from **`3,962.2 KB → 0.0 KB`**) with no wire-format change.
- **Production byte-cap guidance (`docs/API.md`):** documented recommending `Config.MaxBytesPerFrame` alongside `MaxCallsPerFrame` in production, especially for events carrying `Data.Any`, large buffers, or large arrays.

### Performance

- **`Data.Any` / `Data.any(...)` codec optimizations (`src/Codecs/Dynamic.luau`):** fused little-endian `writeu16` writes for `T_U8` and `T_STR`, `encodeTable` tight map loop with inline `T_STR` keys and lazy `missingInstKey` check in `decodePairs`, direct module-scope raw datatype encoders replacing per-codec `exact()` closures, `T_STR` decoded ahead of `T_V3`, and `listedPacked` + weak-keyed `unlistedEnumWire` `EnumItem` caches:
  - **Paired `Any` (`0x5555`, 21 pairs):** cuts interpreted enqueue by `-5.9%` to `-18.3%` and deliver by `-9.3%` to `-27.3%` (`Any integers x32` deliver `9.2591 → 7.0704 ms`, `-24.2%`; `Any nested maps x32` deliver `8.2720 → 6.6632 ms`, `-21.6%`), and cuts `@native` enqueue by `-7.8%` to `-26.1%` and deliver by `-5.2%` to `-36.8%` (`send: Any 300 ones, unreliable` `-36.8%`; `send: Any 300 ones + String` `-32.9%`).
  - **Complex `Data.Any` ABBA (`0x5555`, 21 pairs):** cuts `Loadout` (`458 B`) by **`-24.1%` Enc / `-18.2%` Dec** interp (`-21.0% / -16.0%` `@native`), `Enums listed+unlisted` (`256 B`) by **`-30.8%` Enc / `-16.8%` Dec** interp (`-33.1% / -12.0%` `@native`), and `Map200` (`3,094 B`) by **`-33.6%` Enc / `-32.1%` Dec** interp (`-30.5% / -20.9%` `@native`).

### Changed

- **Documentation site (`tools/site/`):** migrated from MkDocs Material to Astro Starlight (`astro@6.4.8` / `@astrojs/starlight@0.39.3`) with self-hosted IBM Plex Sans & IBM Plex Mono fonts, native Shiki `luau` syntax highlighting, single-source-of-truth Markdown/JSON syncing with post-build route and anchor validation (`sync-docs.mjs` / `check-links.mjs`), a custom landing page with a live 17-byte Quick Start wire diagram, and interactive benchmark explorers for Lune, receive modes, 19-library LuneBlox rivals, and Studio (`0.1.2`).

## 0.3.0 - 16 December 2026

No wire format or schema hash changes vs `0.2.x`; servers and clients can upgrade independently.

### Added

- **Optional build-time struct codec generator (`tools/gen_codecs.luau`) & `Celer.Config.CompiledCodecs`:** generates a `--!native` module of literal-key struct codecs (`table.clone(template)` + literal field accesses) from declarations, validated once per schema at registration in `src/Codecs/Compiled.luau` with automatic fallback to runtime codecs for unlisted schemas (`--check` flag supported in CI).
- **`View:each(...fields)`:** zero-table row iterator on `Data.view` structs yielding `(index, v1, ...)` with upfront field validation and specialized fast paths (1–6 all-`u8` and 1–3 mixed fixed-size fields).
- **`Stats.LastDecodeError`:** optional string field on `Celer:stats()` capturing the most recent decode/packet error recorded in `DecodeErrors`.

### Performance

- **Compiled struct codecs (opt-in `CompiledCodecs`, `64 MB` full Celer):** cuts `Entities` AoS (`250 × 100` six-`u8` structs) native mean by `-20.5%` in `luneblox` (`5.071 → 4.033 ms`; `Fire -38.4%`) and `-27.4%` in `lune` (`5.389 → 3.910 ms`), interpreted by `-9.3%` / `-11.3%`; `Data.refilled` + `CompiledCodecs` drops native `Entities` to **`1.095 ms` (`luneblox`) / `1.021 ms` (`lune`)** (`-52%` / `-57%` vs runtime `refilled`, `P99 1.34 / 1.21 ms`).
- **`Data.refilled` interpreted 6-`u8` batching:** uses 5-row `string.byte` slices (`useStrByteForU8StructDecode`, one transient buffer string per message with no per-row struct tables), cutting `receive: refilled` by **`-46.7%` to `-51.0%`** in paired Lune runs and `-30.79%` in isolated `baseline.csv` (`7.240 → 5.065 ms`, `Dec -50.94%`).
- **`View:each` multi-field iteration:** reading all 6 `Entity` fields drops decode time by **`-69.0%` / `-72.3%`** interpreted (`13.842 → 4.297 ms` in `luneblox`, `18.371 → 5.097 ms` in `lune`) and **`-67.2%` / `-65.8%`** `@native` (`4.010 → 1.317 ms` / `3.973 → 1.358 ms`) vs `view:get`.
- **`Dict` (`{ [String]: NumberU8 }`) encode & decode polish:** local-bound writer primitives, running offset cursor, `local k: string` annotation, and omission of redundant `klen > maxStrLen` checks when `maxStrLen >= 255` cut `100 map entries` enqueue by **`-10.8%`** interpreted / **`-10.3%`** `@native` paired and improved `baseline.csv` `Dict` to `8.948 ms` interp (`-7.2%` vs `0.2.2`) / `5.107 ms` native (`-4.7%`).
- **6–8 arg codec unroll & non-vararg 0–5 arg fixed writers:** `compileUnrolled6to8` (`Compiler.luau`) and inlined arity-specialized fixed writers (`Queue.luau` / `Protocol.luau`) cut 6- and 8-arg `FireServer` by `-12.7%` to `-13.8%` enqueue and `-21.6%` to `-29.6%` deliver, cut 5-arg native `FireServer` / `FireAllClients` enqueue by `-9.5%` / `-5.4%`, and lowered `FiveArgs` native to `0.085 ms` (`11,719 FPS`).

## 0.2.2 - 16 December 2026

No wire format or schema hash changes.

### Added

- `Celer:stats()` returning a frozen `Celer.Stats` snapshot (`DecodeErrors`, `FrameCapDrops`, `UnknownEventDrops`, `RateLimited`, `EarlyDrops`, `InvokeTimeouts`).
- `Celer.Config.MaxBytesPerFrame` optional per-player per-frame inbound byte cap on the server (shared across reliable and unreliable packets).
- Directional public type aliases `Celer.ServerEvent<A...>`, `Celer.ClientEvent<A...>`, `Celer.ServerFunction<A..., R...>`, and `Celer.ClientFunction<A..., R...>`, plus exported `Celer.Config` and `Celer.Stats`.

### Behaviour changes

- `Celer.Measurement` is now the discriminated union `Celer.MeasurementOk | Celer.MeasurementFailed` on `Success`.
- Assigning an unknown field to `Celer.Config` now errors immediately (both statically in `--!strict` type checks and at runtime via `__newindex`), and `Celer:register` validates active config bounds and modes before registering (`math.huge` stays accepted for unlimited length, packet-count, frame-cap, early-queue, idle-release, and `MaxAnyNodes` limits, while packet sizes, response timeout, and schema depth remain finite; `MaxEarlyQueueSeconds >= 0`).
- `FireClient`, `FireClients`, `InvokeClient`, and `TryInvokeClient` now reject non-`Player` Instances, primitives, and (when `typeof(game) == "Instance"`) table stand-ins on call instead of failing at flush or timing out, while silently ignoring departed `Player` instances and preserving table-player support for offline harnesses; `FireClients` validates every target in the list before queueing to any recipient.

### Performance

- `Data.Vector3F32` arrays report plain-table safety in `sizeFn` (with `ipairs` userdata validation kept protected), cutting outer `pcall` overhead on native `vector` writes (`-7.2%` `core native Vectors` `0.401 -> 0.372 ms` at `2,686 FPS`; `-13.4%` native `send: Any input map` deliver in paired Lune runs).
- Rate-limited events (`SetRateLimit`) now use the shared-run / single-listener fast path (`fast*Rate`, `run*Rate`), hoist `os.clock()` once per packet batch, and reuse per-player bucket entries on window rollover (`-92.4%` native `0.2065 -> 0.0161 ms` and `-84.3%` interpreted `0.3151 -> 0.0495 ms` deliver on 250-call dispatch in 4-block load-alternating A/B).
- Events with 6+ arguments now use a fast/shared-run single-listener dispatch path (`fastVar`) without allocating closures or argument tables per call (`-79.6%` native `0.2979 -> 0.0607 ms` and `-57.5%` interpreted `0.5247 -> 0.2246 ms` deliver on 6-arg 250-call dispatch).
- Server player queues now allocate the `unreliable` `Queue` lazily on first unreliable send, and `Protocol.flush` skips settled channels independently per channel (`-8.8%` native / `-13.7%` interpreted 32-player reliable-only `flush`; `-8.0%` to `-22.0%` native and `-13.9%` to `-24.8%` interpreted `flush` across paired `x32` broadcasts).
- Annotated local struct key locals (`lk1: string, ...`) in `Structs.compileU8StructArray` and `ReceiveModes` refilled/view helpers for tighter native field lookups (`receive native Entities (AoS)` `3.893 -> 3.476 ms`, `-10.7%`; `refilled` `2.179 -> 2.074 ms`, `-4.8%`; `view` `1.014 -> 0.971 ms`, `-4.2%`; `view+get` `1.667 -> 1.611 ms`, `-3.4%`).
- Added 1-byte and 2-byte fast paths to `Compact` `writeUnsigned`/`readUnsigned` (`Data.VarUInt32` / `Data.VarInt32`) while preserving all canonical and 32-bit wire checks (`-4.1%` / `-2.5%` native and `-7.6%` / `-6.0%` interpreted 500-item array decode).
- Memoised subtree heights in `Schema.classifyInternal` (`13.1179 -> 0.0105 ms` interpreted and `6.9322 -> 0.0078 ms` native on depth-14 diamond DAG `Schema.isValid`, `-99.9%`) and canonical substrings with arithmetic `fnv1a32` in `Schema.hashSchemas` (`7.8 ms` canonicalize / `0.245s` vs `~1.01s` custom-env hash on depth-16 diamond DAG with bit-for-bit identical hashes) while still enforcing cycles and nesting depth limits.
- In combined pinned (`0x5555`) benchmarks vs `0.2.1`: Lune throughput improves across native `Booleans` (`1.960 -> 1.796 ms`, `-8.4%`), `Numbers` (`2.091 -> 1.917 ms`, `-8.3%`), `Entities` (`3.782 -> 3.490 ms`, `-7.7%`), `Dict` (`5.710 -> 5.359 ms`, `-6.1%`), `Vectors` (`0.401 -> 0.372 ms`, `-7.2%`), and `AoS` (`3.893 -> 3.476 ms`, `-10.7%`); in 3-round 19-library `luneblox`, Celer leads all 18 serialized libraries in `@native` `Dict` (`7.27 ms`), `Numbers` (`1.63 ms`, `614 FPS`), `Strings` (`10.31 ms`), and `Vectors` (`0.34 ms`, `2,921 FPS`), and in interpreted `Booleans` (`5.27 ms`), `Dict` (`10.35 ms`), and `Strings` (`11.36 ms`).

### Fixed

- Invoke handler errors now run under `xpcall` with `Signal._errorHandler` and emit traceback warnings, and unencodable invoke replies emit error warnings alongside sending the failure sentinel (`InvokeClient` / `TryInvokeClient` error messages also name the method called).
- Automatic `u8` array and column `lut` encoders (`u8TakesText = true`) now fall back to `writeChars` before clamping, matching `"char"` and `"loop"` on numeric strings such as `"65"`.
- `Data.refilled` arrays of structs with reference-type fields now nil out reference fields on dropped idle rows and shrink oversized row pools (`poolItems`) after sustained low-count calls.
- `Data.Any` preserves `-0` accurately (encoding it via `T_F32` instead of clamping its sign bit in `T_U8`) and bounds list-length probing by `MaxArrayLength + 1`.

## 0.2.1 - 15 December 2026

### Performance

- Shared-run single-listener dispatch (`Protocol.luau`, `SHARED_RUN = 4` with a single recycled cleared state table `freeSt` for zero per-run allocation): runs of 4 or more calls to one `Connect` listener stay on one pooled thread while returning without yielding, immediately handing off the remainder per call if a listener yields, raises, or mutates connections (`Signal.luau` unchanged, full `RBXScriptSignal` yield/error isolation preserved). Cuts per-call handover overhead in Lune throughput (`FiveArgs` `-67.4%` native to `0.091 ms` / `-38.6%` interpreted to `0.350 ms`, `core native Vectors` `-30.4%` to `0.401 ms`, `receive native Entities (view)` `-16.5%` to `1.014 ms`), and in 3-round pinned LuneBlox puts Celer `#1` overall in native `Booleans` (`2.337 ms`), `Dict` (`8.143 ms`), `Numbers` (`1.803 ms`), and `Vectors` (`0.387 ms`), and `#1` interpreted in `Booleans` (`5.527 ms`), `Dict` (`11.555 ms`), and `Strings` (`12.670 ms`).
- Reused a lazy 512-slot scratch table when packing `string.char` slices past index 512 (`u8` arrays and `Data.columns`) and a lazy 36-slot scratch table past index 36 in `writePackedStrings` so `table.unpack` starts at index 1; wrapped the check-free string array loop writer in `pcall` (`-18.4%` interpreted `1000 u8` enqueue in paired Lune checks; `-10.8%` vs QuickNet² in interpreted `Strings` on LuneBlox).
- Upgraded `@native` `u8` array and column encoding to a `pcall`-protected 16-unrolled loop without per-element `type()` checks, unrolled native `u8` decoding 8 bytes at a time via `buffer.readu32`/`bit32.extract`, tied native `u8` string-byte decoding to loop mode, and required `"loop"`/`"lut"` writers to beat `"char"` by at least 20% in the load probe (`-36.2%` on `core native Numbers`, `-24.5%` on `receive native Entities (columns)` in combined Lune throughput vs `v0.2.0`; `-50.1%` native `1000 u8` enqueue in paired Lune checks).
- Bound `vector.magnitude` directly inside native vector validation (`Collections.luau`), restoring Luau `FASTCALL1` and interpreted `ipairs` vector encoding (`useIpairsForVec3Encode = true` in interpreted LuneBlox, `-5.5%` interpreted `100 vectors` enqueue in paired Lune checks).

### Behaviour changes

- Automatic `u8` array and column encoding (`U8EncodeMode = "auto"`) now accepts numeric strings consistently across both `"char"` and `"loop"` probe selections; explicit `"loop"` and `"lut"` overrides continue to reject them.
- Bumped the VM-wide load-probe cache key to `__CelerLoadProbe4` so updated probe fields initialize cleanly when loaded alongside older copies. No wire format or schema hash changes.

## 0.2.0 - 15 December 2026

[Upgrading from 0.1.2](docs/UPGRADING.md) lists what to change. Every schema that contains `Data.literal` has a new hash, so replace Celer on the server and the client together.

### Behaviour changes

- **Listeners run on their own threads.** `Connect` and `Once` listeners on `OnServerEvent` and `OnClientEvent` now run on their own threads, like `RBXScriptSignal` listeners. A listener that yields no longer holds up the other listeners or the rest of its packet; each listener still starts in connection order and runs until it first yields before the next starts. `ConnectAsync` now behaves exactly like `Connect` and is kept for compatibility. Network calls start their listeners when Celer reads them, without a second deferral on top of the engine's. Code that relied on a yielding `Connect` to hold back later calls must serialize that work itself, and `Data.refilled` tables must be copied before the listener yields. A `Once` connection is already disconnected when its callback starts.
- **`Data.literal` schema hashes changed.** Hashes could match for different options, such as `literal("a", "b")` and `literal("a,string:b")`. Options are now quoted in the canonical form, so the hash of every schema containing `Data.literal` changes: update server and client together. Bytes on the wire are unchanged.
- `src/Signal.luau` is now [Nuntiare](https://github.com/struere/nuntiare) 0.1.0, Celer's signal published as its own package and vendored back unmodified, pinned by hash in `docs/nuntiare-upstream.json` (`tools/tests/nuntiare_vendor.spec.luau` fails on a local edit). Listener errors now warn `Signal listener error:` and a non-function passed to `Connect`, `ConnectAsync` or `Once` raises `Signal: ... expected function`, where both named Celer.
- A rejected write can no longer split an earlier group of events or leave a packet sealed after a failed Instance retry. Queued calls retain their bytes and Instance lists, and the next event can still join the open run. The packet format is unchanged.
- If a remote raises during a flush, Celer now attempts the other queued packets, channels and recipients before raising the first error. Failed packets are never replayed. Previously a failed send could leave a split queue stuck on later frames.
- A nested write to the same queue (a payload's metamethod that sends on the queue being written) now raises before it can overwrite the pending call. Sealed packets and other queues can still flush.

### Added

- `Celer:measure(event, ...)` and `Celer:measureSchema(schema, value)` report the exact bytes a call would take and which fields take them, without sending it. `Config.KeepSchemas` lets `measure` name the fields inside an event's arguments. `measureSchema` accounts for buffer, sequence and font lengths and `Font.Family` string repetition without allocating, and a `Measurement` from `measureSchema` exposes `Type` and `OwnBytes` (both `nil` from `measure`). See "Measuring payloads" in `docs/API.md`.
- `Data.oneOf(...)`, which sends each value with the first of several schemas that carries it unchanged (for example `Data.NumberU8` before `Data.NumberF64`), and `Data.Any`, which sends any value with a type byte: numbers in their smallest exact form, strings, buffers, Roblox datatypes, Instances, EnumItems and nested tables, with `nil` holes kept. `Config.MaxAnyNodes` bounds one `Data.Any` value.
- `Data.any({ unsupported = "nil" })`, which sends a value `Data.Any` has no form for (a function, a thread, a datatype such as `SecurityCapabilities`) as `nil` instead of raising, and leaves out a table pair whose key is one, as a RemoteEvent does. `Data.Any` still raises. The `Data.any` type now accepts lists such as `{ Enum.KeyCode }`, which its `{ Enum }` type refused.
- `Data.Any` also carries `Ray`, `Region3`, `NumberSequence`, `ColorSequence` and their keypoints, `PhysicalProperties`, `DateTime`, `TweenInfo` and `Font`. `Data.any({ enums = { ... } })` sends the items of up to 64 listed enums in 3 bytes each.
- `Data.VarUInt32` and ZigZag `Data.VarInt32` for 1–5 byte integers, and `Data.flags(...names)` for 1–32 named booleans.
- `TryInvokeServer` and `TryInvokeClient` for callers that need to distinguish a successful empty or nil reply from a timeout, a departing player, or a remote failure.
- Per-channel client startup queue limits and an optional `ClientRegisterTimeout`. A client can retry a timed-out registration. Pending registrations validate their modifiers once their server ID arrives.
- `tools/schema_check.luau`, an offline command that compares the declarations of a server and a client (arguments, event or function, response, channel, missing names) by registering them with a real Celer, also with a different version on each side. See `docs/SCHEMA_CHECK.md`.
- `examples/player-state`, a small game with checked input, a public `Data.columns` snapshot, private replies and a request that can fail, tested on a fake network by `tools/tests/example.spec.luau`.
- An upgrade guide from 0.1.2 (`docs/UPGRADING.md`). `docs/API.md` also says that a call a client cannot decode takes the rest of its packet with it and that a call for an event the client never registers holds up later ones.

### Performance

- A broadcast of `Data.Any`, or of any schema that can hold Instances, now encodes once instead of once per player. Sending 100 integers to 32 players takes 93% less time in Studio and a nested table 88% less; calls that do hold Instances gain the same while the players' queued Instances line up, and cost about what they did otherwise. Other broadcasts encode up to 15% faster. Packets are unchanged.
- Events that use the same `Data.Any` or `Data.any(...)` descriptor now share one compiled codec (about 9 KB each before) as long as the limits it depends on are the same. In Lune nine uses hold 10.6 KiB instead of 85.3, and registering an event with it takes about 40–50% less time. Encoding, packets and hashes are unchanged, and an unused descriptor can still be collected. With this and `measure` the throughput gate passed in both orders; the closer check of native Booleans was inconclusive (`docs/CODEC_EXPERIMENTS.md`).
- A call that does not fit in the current packet encodes twice instead of three times: about 30% less time for unreliable calls that fill a packet each.
- `view:get` on rows made only of `NumberU8` fields takes 40–50% less time in Studio.
- The server skips both send queues for an idle player once they have released any oversized buffers and have no packets waiting. A send on either channel resumes flushing. This saves work when only a few players receive updates.
- A place that loads several copies of Celer (one per player, say) now times its codecs once per VM, where every copy timed them all before.
- Aligned `Data.columns` with array codecs (`u8EncodeMode`, 512-byte `string.char` slices, 36-string `string.pack` chunks, lazy lookup tables), forwarded `sizeFn` on `Data.refilled`/`Data.view` 6-u8 arrays, cleared 6+-arg `Compiler.compileTuple` scratch references after unpack, and made the `Primitives` enum name cache weak-keyed.
- Timing each codec kind only when a schema first needs it was tried and withdrawn: a game of scalars skipped 49 ms of startup in Studio, but every full Lune throughput gate against the previous tree failed (native Booleans, Entities and Numbers decoded 5–30% slower in a fresh process, with identical codecs, because the collector settled into a different cycle). `require` times every codec kind once, as before; `docs/DESIGN.md` ("The probes stay at load") has the measurements and what a follow-up would have to show.
- Lune-tuned `u8` array and Vector3 array encoders and decoders were tried and reverted: they beat QuickNet² under `luneblox` but lost to `0.1.2` in Studio (the load probe selected a 4,096-byte `string.char` slice that allocates 1,024 B per message). See `docs/DESIGN.md`.

### Fixed

- **A broadcast that froze the server.** `FireAllClients`, `FireClients` or `FireAllExcept` to two or more players never returned when the schema cannot hold Instances and the arguments took more than twice Celer's broadcast buffer (over 512 bytes the first time). 0.1.0 to 0.1.2 are affected.
- Celer silently stopping sending when the script that first sent was destroyed (a character script on respawn, say). Celer's frame connection was made on that script's thread, and Roblox stops a destroyed script's connections while they still read as connected. Its frame connection, its timers and its listener threads are now made on a thread Celer's module owns.
- Connections made inside a `ConnectAsync` listener silently stopping when an unrelated script was destroyed. Listener threads were created on whichever script's thread first ran a delivery, and Roblox ties a thread to that script. Celer now creates them on its own thread.
- Listener dispatch when callbacks connect, disconnect, yield, or fire the signal recursively. A disconnected listener can no longer cause unrelated listeners to miss a call.
- A reply to an invoke whose caller was destroyed or cancelled while it waited raising inside packet dispatch and dropping the rest of the packet.
- Client replies to `InvokeClient` consuming the function's `SetRateLimit` server quota, and `InvokeClient` / `TryInvokeClient` hanging until timeout instead of returning nothing / `PlayerLeft` if a player leaves during payload encoding.
- `SetRateLimit` and `SetResponseTimeout` accepting `NaN` or infinite timeouts, and `Data.fixed` ranges whose span overflows float precision.
- `Protocol.register` leaving the previous waiter's listener and timer active until the deadline when cancelled and immediately retried.
- `:Unreliable()` raising "is not marked Unreliable on the server" on a client that was already waiting when the server registered the event, in places with Immediate signals. The client resumed on the event's id before the server's modifier had replicated. The modifier is now compared a step later, as `:Response()` already was, and a client that really differs is refused then. 0.1.2 is affected.
- A client `register` whose thread is cancelled while it waits for the server no longer keeps its name: registering it again works instead of raising "already registered". 0.1.2 is affected. The throughput check of this and the fix above has not passed: native Booleans was inconclusive and one of two gate runs failed (`docs/DESIGN.md`, "Feature interactions").
- A flush inside a payload's metamethod shrinking the working buffer mid-write, which could cause an out-of-bounds error, repeated retries or a corrupted packet.
- `Queue:tryFlush` creating sparse `sealedPackets` entries or crashing on nested or re-entrant flushes while draining sealed packets, and `Queue:writeSized1` failing with an out-of-bounds error or committing oversized packets if a table's `__len` grows between size estimation and encoding.
- Four faults in how large send buffers are and how long they are kept (`tests/Spec/queue_lifecycle.spec.luau`). 0.1.2 is affected by all four. Packets, delivery order, errors and defaults are unchanged.
  - With `InitialQueueCapacity` above `LargeBufferThreshold`, an idle queue made a new buffer of the same size every frame. It now replaces one only to shrink it.
  - `InitialQueueCapacity`, `LargeBufferThreshold` and `IdleReleaseFrames` had no effect on a client's queues, which were made when Celer was required. They are now made by the first `register`. A lower `IdleReleaseFrames` could also stop the frame connection before a large buffer was released, and so could a manual `flush` between idle frames; the connection now stays until that is done.
  - A send that grew the buffer and then raised (too large, or a bad value after a large one) kept up to `MaxPacketSize` bytes until a later send succeeded. They are now released after `IdleReleaseFrames` idle frames.
  - An `InitialQueueCapacity` under 8 started each player's send buffers on the server at the whole packet limit (65,536 bytes reliable and 900 unreliable by default), and they never shrank below it. It now counts as 8 bytes, or the packet limit if that is smaller, on the server and on clients, whose queues ignored the setting in 0.1.2.
- `Data.oneOf` raising "payload exceeds maximum packet size" for a call that fits the packet exactly, when an F32 variant was tried before a shorter one.
- An Instance the receiver cannot see used as a table key in `Data.Any` or a `{ [Data.Instance] = V }` map now skips that entry cleanly instead of failing and dropping the rest of the packet.
- `{ Data.Vector3F32 }` array encoding accepting a plain table with `X`/`Y`/`Z` fields and an `__add` metamethod. It now raises `expected Vector3 in array` (`src/Codecs/Collections.luau`, one check per array after the fast loop), including tables whose `__add` returns vectors on Roblox (`vector.magnitude` check), while the native-vector fast path is kept in Lune. `Data.oneOf` accepts native `vector` literals and keeps `NaN` in `Data.NumberF16`.

### Benchmarks and tooling

- Expanded the multi-library benchmark suite in `celer-bench` from 4 to all 19 libraries (`BlinkBlox v1.6.3`, `Blink v0.18.9`, `Zap v0.6.29`, `NetRayCompile v0.2.1`, `NetRayChecked v0.2.1`, `ByteNet 92addc1`, `Packet 1.7.0`, `Warp 1.1.0-pre8`, `Satset v0.6.0`, `Roblox`, `BitNet f16394b`, `Lync 3dbcbd3`, `PakNet v0.9.0`, `Squash v5.0.0`, `VoidSentryUltimate V1.2.0` alongside `Celer`, `Courier`, `QuickNet`, and `QuickNet²`), with traffic caps lifted for 0% loss and rebuilt `bench-courier.rbxl`.
- Upgraded `tools/studio/bench.py` with `--libs` presets (`all`, `blinkblox`, `core`, or custom lists), `--csv` export, place availability checks, dynamic timeouts, and `Lost`/`unsupported`/`(wrong data)` reporting, and added `--fires N` (sets `FiresPerFrame` for the run, restored afterwards) so the 4× load Studio runs are reproducible.
- Added a clean-room headless `luneblox` comparative runner (`celer-bench/headless/RobloxEnv.luau` and `compare.luau`), recorded full 19-library P-core measurements in `benchmarks/results/rivals.csv` and `docs/DESIGN.md`, and updated `docs/BENCHMARKING.md`, `README.md`, and the site benchmark charts (`tools/site/build.py`, `tools/site/bench.css`).
- Re-ran the Studio benchmark for Celer `0.1.2` (10 runs, 4 rounds, plus 10 runs at 1,000 messages a frame) and refreshed the README, `docs/DESIGN.md` and the website: Dict, Strings and Entities (vs QuickNet²) are wins, Numbers and Vectors tie QuickNet² at 250 messages, `Numbers` leads QuickNet² by +13.5 FPS at 4× load, and `Vectors` at 4× is a tie within noise.
- Added `benchmarks/paired.luau`, `benchmarks/startup.luau` and `tools/studio/paired.py`, which compare two source trees in one process with alternating order, under Lune, in Studio's Edit mode and on a live server, and `--heap` for `benchmarks/throughput.luau`.
- The paired benchmark now fails when a decoded value arrives different from what was sent. Listener asserts could not: `Signal` catches and warns about listener errors, so a wrong value once left the worker and the parent exiting 0. The check frames record the first mismatch (or a comparison that raises) and assert after delivery, counting the values validated; `--fault first|last|throw` changes only what a check frame expects, and `tools/tests/paired_validation.spec.luau` runs the worker and parent as processes to show both exit nonzero with the diagnostic.
- `benchmarks/throughput.luau`, `paired.luau` and `startup.luau` now pin themselves and their workers to the performance cores on Windows (`benchmarks/pinned.ps1`, checked by `tools/tests/pinned.spec.luau`). Unpinned, Windows moved long runs to efficiency cores, where a frame takes twice as long.
- Added `benchmarks/reliable.luau`, an optional throughput check that waits through busy periods, interleaves the candidate with two identical baseline copies and reports when the measurements cannot resolve a 5% change.
- Added `benchmarks/confirm.luau`, a second check for a native Booleans warning from the throughput gate: both trees in one process and in both load orders, with an identical copy and two slowed copies as controls, and apart in fresh processes. The gate, its 5% threshold and its exit codes are unchanged. See `docs/BENCHMARKING.md` and NB4 in `docs/NATIVE_BOOLEANS.md`.
- Added `benchmarks/u8_inputs.luau`, which compares the `u8` array writers over different inputs and lengths, and tests that automatic mode keeps accepting a numeric string for a byte. Shorter load-time timing was tried again and not adopted (`docs/CALIBRATION_EXPERIMENTS.md`).
- Benchmark comparisons now validate each input and identify missing or added workloads. A missing baseline workload fails the regression gate.
- Added fixed wire fixtures checked against v0.1.2, automated positive and negative public API type checks, and a single local and CI command that tests source and minified code and inspects both built models.
- Added `tests/Spec/interactions.spec.luau`: registration timeouts with held calls and refusals, invoke replies racing timeouts and departures, and listeners that yield, disconnect or raise around reused values.

## 0.1.2 - 8 December 2026

- Optimized `{ Data.Boolean }` arrays across Studio VM, Lune interpreted, and `--!native` (`src/Codecs/Collections.luau`, `src/Codecs/init.luau`):
  - Replaced `writeBoolBytesByTree`'s index-arithmetic loop with 256-bool `GETTABLEN` chunks (reading `val` directly for the first 32 bytes and copying subsequent chunks once into lazy `BOOL_SCRATCH256`) and added an `__index`-raising `BOOL_FAIL_MT` metatable across the 60 nibble-tree nodes so invalid elements and `nil` holes error without a per-message `pcall` while buffer OOB still propagates cleanly.
  - Upgraded `decodeRows` to overlapping `4 × readu32` (96-bit) `BOOL_FLAT12` blocks and `decodeBtest` to `readu32` 32-bit word unrolls (`fullWords`) with typed `out: { boolean }`.
  - Updated the load-time bool probes to rotate across all 32 random buffers and alternate round order.
  - Measured results: Studio VM compiled codec (`1,000 × 1,000`) encode `-12.0%` median (`9.709 -> 8.543 ms`), decode `-11.1%` median (`16.645 -> 14.800 ms`); 10-run 4× `Booleans` Studio stress test (`1,000` msgs/fr, `0.0%` loss) improved to **86.0** median / **84.30** mean FPS vs Celer `0.1.1` (`81.0` / `78.30`, 95% CI `[+0.90, +11.40]`), QuickNet² (`74.0`), Courier (`74.0`), and QuickNet (`54.0`); 11-round P-core Lune baseline improved interpreted `Booleans` by `-14.59%` (`8.990 -> 7.678 ms`, encode `-25.98%` `5.766 -> 4.268 ms`, `130.2 FPS`) and `--!native` `Booleans` by `-1.05%` (`2.007 -> 1.986 ms`, `503.5 FPS`; earlier `--suite core` run measured `7.572` / `1.928 ms`).

## 0.1.1 - 8 December 2026

- Added a load-probed `ipairs` + `acc += v` fast-path encoder for `{ Data.Vector3F32 }` arrays (`useIpairsForVec3Encode`), picking the `ipairs` path in interpreted Studio (`12/12` loads) while keeping the typed unroll-4 encoder for `--!native` (`0.371 ms`, `2,698 FPS` in Lune; interpreted `Vectors` `-4.68%` `3.419 -> 3.259 ms`, encode `-7.70%`). In a 10-run 4× `Vectors` Studio stress test (`1,000` msgs/frame, below the 240 FPS ceiling), Celer improved from `112.0` (`v0.1.0`) to **127.0 FPS** (`124.40` mean), beating QuickNet² (`116.0`), Courier (`114.0`), and QuickNet (`107.0`).

## 0.1.0 - 8 December 2026

- Optimized `Vector3` codecs for `--!native` and preserved Luau type annotations in minified builds (`.darklua.json5` no longer strips types, keeping `--!native` hints and public `export type` definitions): typed `vector` locals, unroll-4 encode/decode across arrays and `Data.columns`, and split `useVecBuiltin` closures cut Lune `@native Vectors` by **-52.88%** (`0.800 -> 0.377 ms`, encode `-79.44%`, `2,650 FPS`; interpreted `-2.54%`, Studio VM encode `-5.8%`).
- Optimized array and map codecs and hardened load-time probes (10-run Studio medians: Dict **114**, Strings **76**, Numbers **216**, Booleans **228**, Vectors **226**, Entities **170.5**):
  - Dict mode-0 wire format now uses a single `u32` total byte length (`[u16 count][u8 0][u32 byteLen]`) with a simplified `writeUsualMap` encoder and `FMT_S1B_32`/`16`/`8` unpack decoder.
  - Vector3 arrays add `sizeFn`, unroll encode by 2, and unroll decode by 4 (`Vector3.new`).
  - `NumberU8` arrays fix `U8_CHAR_SLICE = 512` to stay inside `string.char`'s stack buffer (eliminating 1,024 B/msg client allocation on `Numbers`, +5.6 FPS mean in Studio).
  - String arrays tune `PACK_CHUNK = 36` to avoid 512-byte heap spills, cache `prevCount`/`prevFmt`, split encode/decode load probes (`@native` Strings -19.65% in Lune), and stabilize `timePair` (7 samples + `BOOL_FLAT12` warmup).
- Faster boolean and `NumberU8` arrays on interpreted Luau (Lune: Booleans -12%, Numbers -9% a frame): booleans decode six bytes at a time through a 12-bit table and encode through 4-bit trees, and `u8` arrays choose at load between `string.char`, garbage-free lookup tables and a loop (new `U8EncodeMode` setting). No change in Studio's bench outside noise; the README table is now the median of 10 runs.
- Faster boolean array encoding on interpreted clients (a lookup tree, chosen at load; new `BoolEncodeMode` setting), and slightly less work per message when sending and receiving.
- Faster encoding of string arrays (a quarter of the client garbage; Studio Strings bench +4% FPS), string-keyed `u8` maps and six-`u8` struct arrays.
- A documentation site on GitHub Pages with the API reference, design notes and benchmark charts.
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
