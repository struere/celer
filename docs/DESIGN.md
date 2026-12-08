# Celer design

Celer is a runtime-schema networking library for Roblox: events and functions
are declared with Luau schema values at runtime (no code generator), batched
into one buffer per queue per frame, and sent over a pair of remotes.

This document is the plan for the first versions and the record of what was
measured while optimizing QuickNet² (gitlab.com/adiont/iterum/quicknet-squared)
against Courier, BlinkBlox and upstream QuickNet. Celer is a clean
implementation: use the findings below, but do not copy code from QuickNet,
QuickNet², Courier, Blink, Zap, ByteNet or any other library.

## Goals

1. As fast as a runtime-schema library can be in Luau, on interpreted clients
   and native (`@native`) servers.
2. Allocation-aware: steady traffic should allocate only what the receiver
   must receive.
3. Safe against hostile clients by construction.
4. A familiar API so existing QuickNet users (the Sensation converter and hub)
   can switch with small changes.

## API (milestone 1)

```lua
local Celer = require(ReplicatedStorage.Celer)
local Data = Celer.Data

local Move = Celer:register("Move", Data.Vector3F32, Data.NumberU8)
local Ask = Celer:register("Ask", Data.String):Response(Data.Boolean)
local Ping = Celer:register("Ping"):Unreliable()

-- server
Move.OnServerEvent:Connect(function(player, position, flags) end)
Move:FireClient(player, position, flags)
Move:FireClients(players, ...)
Move:FireAllClients(...)
Move:FireAllExcept(player, ...)
Ask.OnServerInvoke = function(player, text) return true end
local ok = Ask:InvokeClient(player, "hi")

-- client
Move.OnClientEvent:Connect(function(position, flags) end)
Move:FireServer(position, flags)
local ok = Ask:InvokeServer("hi")
Ask.OnClientInvoke = function(text) return true end

Celer:flush()                 -- send now instead of at the end of the frame
Move:SetRateLimit(60, 1)      -- calls per window, server side
Ask:SetResponseTimeout(10)
```

Signals offer `Connect`, `ConnectAsync`, `Once` and `Wait`; connections offer
`Disconnect`. Schema values: numbers (`NumberU8/U16/U32`, `NumberI8/I16/I32`,
`NumberF32/F64`), `Boolean`, `String`, `Buffer`, `Vector3F32`, `Vector2F32`,
`CFrameF32`, `Instance`, `EnumItem`, arrays `{T}`, string-keyed structs
`{ field = T }`, maps `{ [K] = V }`, `Data.optional(T)` and `Data.literal(...)`.
More types come after milestone 1.

## Architecture

- **Compile at registration.** `register` turns the schema into an encoder
  and a decoder closure for that event (and a reply pair for functions).
  Nothing is looked up by type at send or receive time. Structs capture their
  field names in upvalues and unroll small field counts (1-8). Fixed-size
  schemas know their exact size, so encoding skips bounds bookkeeping.
- **0- and 1-argument fast paths.** `Fire*(...)` with one argument must not
  build `{...}`; generate per-arity fire functions.
- **Queues.** One reliable and one unreliable queue per player (server) or
  per side (client). A queue owns a growable buffer: encode into it; if a
  write runs past the end (Luau raises "buffer access out of bounds"), grow
  and retry the call. A failed encode leaves the queue as it was (offset and
  Instance list rolled back).
- **Frames.** A send is a u16 call count, then per call a u8 event id, a u16
  request id for functions, and the arguments. Reliable packets split at the
  configured maximum; unreliable packets at 900 bytes (Roblox drops
  UnreliableRemoteEvent payloads over 1000).
- **Packet reuse.** Remotes serialize their arguments when fired, so the
  packet buffer is reused when the next one is the same size. Release large
  buffers after an idle frame.
- **Instances** travel in a side list passed as the remote's second
  argument; the payload holds an index. Decode non-Instance entries as nil.
- **Functions.** Request ids are 15 bits; a reply sets the top bit of the
  u16, so each side tells replies to its own invokes from requests. Event id 0
  is "invoke failed" with the request id. The server keeps pending
  InvokeClient calls per player, so only the invoked player can answer.
  Callback errors, missing callbacks, unencodable results, timeouts and
  player departure return nothing to the caller.
- **Early calls.** A client can receive calls for an event it has not
  registered yet (register may yield on the id). Hold the packet from that
  call on, keep later packets behind it, and resume one `task.defer` after the
  next registration; drop after 10 seconds. Servers drop unknown ids at once.
- **Event ids** are assigned by the server and published as attributes on
  the remote; clients wait for them. A schema hash attribute lets a client
  refuse a server built from different schemas.

## Security

Every length is capped before allocating; strings, buffers, arrays and maps
over their limit raise instead of corrupting the stream; integer and
fixed-point codecs clamp; the Instance side list is type-checked; unknown ids
end the packet; per-player call caps and optional rate limits; nothing a
client sends can resume another player's invoke.

## Performance findings (measured on QuickNet², December 2026)

Interpreted Luau (all Roblox clients, and Studio play mode in our setup):

- Byte arrays: `string.char(table.unpack(values, i, j))` in slices of at most
  4096 values, written with one `buffer.writestring`, is 3-8x faster than a
  `writeu8` loop; `string.byte(s, i, j)` the same for decoding.
- String lists: one `string.pack`/`string.unpack` of `"s1"` repeated per slice
  of 512 strings (cache the format strings) beats per-string writes.
  `buffer.writestring` has no fastcall.
- Booleans: pack 8 per byte; unpacking via precomputed rows or `bit32.btest`
  depending on what a load-time timing finds faster.
- **Never make one string per small item.** A `string.char` per 6-byte struct
  (25,000 strings a frame) was faster in a microbenchmark and slower in the
  real frame because of garbage collection. Copy fields into a scratch table
  and make one string per message. Always confirm micro wins end to end.
- Struct decode: building tables with runtime keys is about 15-20% slower
  than constant-key constructors (`{ id = a, x = b }`), which only generated
  code can use. `table.clone(template)` then assigning each field was as fast
  as any runtime-keyed alternative tried (keyed constructor, `string.byte`
  batches, packed u32 reads). Opt-in receive modes that avoid a table per
  struct (columns, views over the buffer, refilled tables) are the way past
  this floor.
- Do not allocate per send: no `{...}` for one argument, reuse packets.

Native (`@native`) servers: plain loops are often as fast as the string
tricks, and natively the string decoders only looked faster in benchmarks
where the client's allocations paid the garbage collection. Time both at load
(once, on the runtime's own code) and let a config value force either.

Measurement pitfalls:

- In Studio play mode, copies with and without `@native` timed the same
  (native code generation was not active); ModuleScripts created at runtime
  are never native. Check before trusting a native number.
- Studio run-to-run noise is about ±10%; use several runs, median.
- `buffer.readvectorf32x3`/`writevectorf32x3` are in the Luau docs but not in
  Roblox 0.749; detect them at load.
- Under Lune, passing `environment = env` to `luau.load` disables
  `LUAU_SAFEENV`, which turns off Luau fastcalls and `--!native` codegen (~40x
  slower on tight loops). `benchmarks/throughput.luau` wraps loaded modules in
  a parameter-injected function without overriding `environment` so both
  interpreted fastcalls and `@native` execute accurately.
- Under Lune, `@lune/roblox`'s `Vector3` is a Rust `mlua` userdata, not
  Roblox's native Luau `vector`. The bench loads Celer with `vector` standing in
  for `Vector3` and rewrites `Vector3.new` to `vector.create` (Roblox compiles
  both to builtins); before that, Vectors measured the FFI boundary (36 ms a
  frame interpreted, now 4 ms).
- Run each case in its own process. In one process, earlier cases leave heap and
  GC state behind: Entities read 17.6 and 31.3 ms a frame in the same bench.
- A hybrid CPU (here an i7-12700F) moves processes between performance and
  efficiency cores. Pin the run to the performance cores (see
  `docs/BENCHMARKING.md`).

Courier's throughput bench in Studio (FPS, 250 payloads a frame, higher is
better), the bar Celer has to clear:

|Test|Courier|QuickNet|QuickNet² 0.6.2|
|---|---|---|---|
|Booleans|176|144|176|
|Dict|67|66|70|
|Entities|136|116|126|
|Numbers|140|156|172|
|Strings|41|40|50|
|Vectors|209|200|212|

(Entities from the 10-round Entities-only run; the rest from the three
six-test runs. Bytes per message there: Booleans 127-128, Dict 1954-2010,
Entities 602-603, Numbers 1002-1003, Strings 3228-3309, Vectors 1202-1203.)

## Studio baseline (review of 712730e)

Courier's throughput bench in Roblox Studio, FPS, two runs each, all libraries
in one place, everything interpreted. Higher is better.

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

## Lune benchmark results

`lune run benchmarks/throughput.luau` (Lune 0.10.4): 250 sends, flush and
server decode and dispatch per frame, each case in its own process, 11 rounds,
pinned to the performance cores. The data is in
`benchmarks/results/baseline.csv`; compare another run with
`lune run benchmarks/compare.luau benchmarks/results/baseline.csv new.csv`.

|Test|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|Booleans|128|11.70 (11.00-13.23)|86|4,000|2.23 (1.92-2.71)|448|4,000|
|Entities|603|17.33 (16.37-18.70)|58|7,750|5.39 (4.97-5.96)|186|7,750|
|Strings|3268|9.29 (8.77-9.99)|108|3,700|6.71 (6.28-7.23)|149|1,200|
|Numbers|1003|3.67 (3.24-4.18)|272|4,250|3.35 (2.96-3.96)|299|4,250|
|Dict|1956|22.00 (20.87-23.70)|45|2,000|7.75 (7.31-8.40)|129|2,000|
|Vectors|1203|4.12 (3.88-4.52)|242|400|1.02 (0.90-1.26)|979|410|

|Receive mode|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|`{Entity}`|603|17.04 (16.16-18.15)|59|7,750|5.16 (4.73-5.92)|194|7,750|
|`Data.refilled({Entity})`|603|14.48 (13.90-15.92)|69|0|2.89 (2.76-3.08)|346|0|
|`Data.view(Entity)`|603|9.41 (8.98-10.34)|106|74|1.49 (1.38-1.61)|673|74|
|`Data.view(Entity)` + `get("x")`|603|15.01 (14.39-16.14)|67|74|3.49 (3.34-3.69)|286|74|
|`Data.columns(Entity)`|603|3.93 (3.53-4.64)|255|2,500|2.88 (2.63-3.22)|347|2,500|

|Event|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|5 x `NumberU8`|6|0.45 (0.43-0.51)|2201|0|0.14 (0.13-0.16)|7407|0|

Load-time probe picks for these runs: interpreted uses the string paths for u8
and string arrays and rows for booleans; `@native` uses the string path for u8
arrays only.

Allocation is for both sides together. Two consecutive full runs agreed within
5% on 20 of 24 cases and within 10.3% on all of them, on a machine that was
also running Roblox Studio and a browser.

### Milestone 1 optimization wins

Measured before/after codec optimization wins (same 250-msg frame bench):
- `Booleans` encode (inline `== true` / `~= false` vs `type()`): 13.742 -> 11.136 ms
  interpreted, 3.043 -> 2.198 ms `@native` (encode microbench: 8.112 -> 5.230 ms
  interpreted, 0.596 -> 0.374 ms `@native`).
- `Entities` encode (inline `[0, 255]` range check vs helper + `math.clamp`):
  encode microbench 7.749 -> 6.906 ms interpreted, 1.324 -> 0.598 ms `@native`;
  end-to-end `@native` 8.909 -> 8.695 ms.
- `Strings` (direct `pcall(string.pack)` skipping pre-loop for <=512 short
  strings interpreted; single-pass loop writer for `@native`): 10.856 -> 8.685 ms
  interpreted, 12.731 -> 12.217 ms `@native`.
- `Dict` (single-pass hash iteration with inline range check): 35.942 -> 33.525 ms
  interpreted, 16.150 -> 13.204 ms `@native`.

### Phase 2: the measured gaps

Before and after on the same machine, 250 messages a frame, ms per frame
(the other workloads moved less than 6% either way):

|Test|Mode|Before|After|Alloc KB/frame|
|---|---|---:|---:|---:|
|Dict|interpreted|23.0|17.0 (-26%)|2,000, unchanged|
|Dict|`@native`|8.1|7.0 (-14%)|2,000, unchanged|
|Strings|interpreted|9.7|7.3 (-24%)|3,700, unchanged|

- Dict decode (interpreted): `string.unpack` of eight `s1B` pairs per call,
  assigned straight into the result, with no temporary table per slice
  (decode 12.2 -> 5.9 ms). Natively the loop stays faster; the load-time probe
  now picks the Dict encoder and decoder separately.
- String-keyed maps are decoded into a clone of an empty table that already has
  the capacity, which skips the rehashes (native Dict decode 5.9 -> 4.7 ms).
  Number-keyed maps stay on `{}` so their iteration order does not change.
- Dict encode keeps the loop: `string.pack` was 4% faster end to end for 75%
  more garbage.
- Strings: the per-string length check after decoding is skipped when the limit
  is 255 or more, which `s1` cannot exceed (decode 5.8 -> 3.7 ms).
- Entities: the loop encoder the probe already picks beats one `string.char`
  per message end to end (11% interpreted, 29% `@native`). Use
  `Data.columns`, `Data.view` or `Data.refilled` to go past the table-per-struct
  floor.
- Vectors: the array codec already reads each vector once and writes three
  `writef32` (or `writevectorf32x3` when present); unrolling by four measured
  no better interpreted. No change.

These are Lune numbers. The Studio comparison has not been rerun since.

## Milestone 1

1. `src/` modules: `init.luau` (API, remotes, queues, dispatch), a schema
   compiler, codecs for the types above, a signal implementation.
2. Specs under `tests/Spec` using `tests/Harness/Loader.luau`: codec round
   trips for every type, length/clamp/hostile-input errors, queue growth and
   rollback, packet splitting, a server and client wired together through
   fake remotes (events, functions, InvokeClient, early calls, timeouts,
   player leaving).
3. A Lune benchmark (`benchmarks/`) timing the six Courier workloads
   (Booleans `{Boolean}` x1000, Entities 100 structs of six u8 fields,
   Strings 300 of 4-16 letters, Numbers `{NumberU8}` x1000, Dict 200 words to
   u8, Vectors 100 `Vector3F32`), 250 sends + decode per frame.
4. A library adapter for Courier's bench so Celer can be compared in Studio
   (see docs/BENCHMARKING.md).

Done when the specs pass on source and minified builds (CI) and the Lune
bench numbers are recorded in this file.

## Milestone 2 additions & receive-mode benchmark

Added Roblox datatype codecs (`Color3`, `Color3F32`, `BrickColor`, `UDim`,
`UDim2`, `NumberRange`, `Rect`, `Vector3int16`, `Vector2int16`, `Region3int16`,
`Faces`, `Axes`), quantized numeric codecs (`NumberF16`, `Vector3F16`,
`Vector2F16`, `CFrameF16`, `Data.fixed(min, max, bits)`), bounded constructors
(`Data.string`, `Data.buffer`, `Data.array(elem, max, min?)`, `Data.map`),
`Data.tuple(...)`, tagged `Data.union(tagField, variants)`, and opt-in
low-allocation receive modes:

- `Data.columns(structSchema, maxLen?)`: Struct-of-Arrays columnar encoding
  (`u16 count` followed by packed columns).
- `Data.refilled(schema)`: wire- and schema-hash-transparent wrapper over a
  struct or struct array that refills persistent tables in place across frames.
- `Data.view(structSchema, maxLen?)`: wire- and schema-hash-transparent
  read-only buffer view over fixed-size struct arrays (`len`, `get`, `readInto`,
  `toTable`).

Receive-mode timings are in the Lune benchmark results above.
