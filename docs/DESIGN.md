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
- **Where the remotes live.** `ReplicatedStorage.CelerRemotes` for the one
  shared copy. A copy with the `CelerLocalRemotes` attribute keeps the folder
  inside its own ModuleScript, for packages that are cloned.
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

## Studio results

Courier's throughput bench in Roblox Studio, FPS, three runs, with two older
Celer builds also loaded. Higher is better; Studio caps at 240.

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer|
|---|---|---|---|---|
|Booleans|216, 216, 212|184, 188, 188|224, 228, 220|216, 196, 216|
|Dict|76, 77, 79|84, 83, 80|89, 80, 96|94, 85, 92|
|Entities|156, 160, 164|124, 116, 124|136, 132, 140|138, 135, 142|
|Numbers|172, 172, 168|184, 181, 177|192, 200, 201|200, 205, 208|
|Strings|51, 46, 50|51, 46, 54|64, 57, 67|66, 60, 64|
|Vectors|228, 216, 216|224, 220, 208|212, 232, 236|232, 220, 232|

By median: Celer leads or ties on Dict, Numbers, Strings and Vectors, ties
Courier on Booleans (QuickNet² is 4% ahead), and trails Courier on Entities
(138 against 160). Runs of unchanged code differed by up to 7%.

## Lune benchmark results

`lune run benchmarks/throughput.luau` (Lune 0.10.4): 250 sends, flush and
server decode and dispatch per frame, each case in its own process, 11 rounds,
pinned to the performance cores. The data is in
`benchmarks/results/baseline.csv`; compare another run with
`lune run benchmarks/compare.luau benchmarks/results/baseline.csv new.csv`.

|Test|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|Booleans|128|10.31 (9.99-10.78)|97|4,000|1.79 (1.59-2.06)|559|4,000|
|Entities|603|13.54 (13.17-14.17)|74|7,750|4.30 (3.97-4.73)|232|7,750|
|Strings|3268|5.91 (5.63-6.50)|169|1,200|5.78 (5.49-6.23)|173|1,200|
|Numbers|1003|3.21 (2.82-3.52)|311|4,250|2.66 (2.37-3.02)|376|4,250|
|Dict|1956|11.49 (11.10-12.03)|87|2,000|5.83 (5.53-6.19)|172|2,000|
|Vectors|1203|3.64 (3.48-3.95)|275|400|0.88 (0.77-1.08)|1140|400|

|Receive mode|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|`{Entity}`|603|13.40 (12.93-13.84)|75|7,750|4.46 (4.13-4.80)|224|7,750|
|`Data.refilled({Entity})`|603|11.32 (11.11-11.57)|88|0|2.41 (2.34-2.53)|415|0|
|`Data.view(Entity)`|603|6.78 (6.63-7.00)|147|74|1.16 (1.11-1.28)|863|75|
|`Data.view(Entity)` + `get("x")`|603|11.87 (11.57-12.25)|84|74|2.89 (2.78-3.08)|346|74|
|`Data.columns(Entity)`|603|3.27 (3.06-3.58)|306|2,500|2.45 (2.25-2.71)|409|2,500|

|Event|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|5 x `NumberU8`|6|0.40 (0.39-0.47)|2473|0|0.12 (0.12-0.14)|8547|0|

Load-time probe picks for these runs: interpreted uses the string paths for u8
and string arrays, the unpack decoder for string-to-u8 maps, and rows for
booleans; `@native` uses the string path for u8 arrays only.

Allocation is for both sides together. These are one full run on a quiet
machine: code that had not changed ran 10-20% faster than in the previous
baseline, so compare runs made in the same session. Earlier pairs of runs
agreed within 7.5%.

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
- Number/string conversion is allowed on the packed paths, because the value
  that arrives is the one meant: a number in a string array goes as its digits,
  and `"65"` in a `u8` array as 65. Rejecting the first cost Strings 7.6 ->
  9.8 ms a frame interpreted, and checking `u8` arrays would roughly double
  Numbers.
- Entities: the loop encoder the probe already picks beats one `string.char`
  per message end to end (11% interpreted, 29% `@native`). Use
  `Data.columns`, `Data.view` or `Data.refilled` to go past the table-per-struct
  floor.
- Vectors: the array codec already reads each vector once and writes three
  `writef32` (or `writevectorf32x3` when present); unrolling by four measured
  no better interpreted. No change.

These are Lune numbers. The Studio comparison has not been rerun since.

### Encoders measured inside Studio

The real codecs, run in Studio's VM, ms per 250 messages:

|Change|Before|After|
|---|---:|---:|
|String arrays: `string.pack` 32 at a time, not all 300|3.5 encode, 5.3 decode|2.1 encode, 3.5 decode|
|String-to-`u8` maps: no `type()` per pair|3.6 encode|2.7 encode|
|Six-`u8` struct arrays: no `type()` per field|3.1 encode|2.6 encode|

- `string.pack` builds a result over 512 bytes by doubling a heap buffer, so
  packing 300 words left about 10 KB of garbage a message. Decoding got faster
  because there is less to collect.
- The length operator and range comparisons already refuse wrong types; a
  checked loop redoes a failing value to report it, and the out-of-bounds error
  the queue grows on still gets out.
- In frame rate (12-round runs, three times): Strings 65 -> 68 FPS and client
  allocation 13.5 -> 3.3 KB a message. Dict (98) and Entities (138 -> 139) did
  not move, so codec time saved is not frame time saved there.
- Boolean arrays: a lookup tree (`BYTES[a][b]..[h]` is the byte) is about 30%
  faster than branching in Studio and 2-5 times slower under `@native`, so the
  load probe chooses. It has to time many different arrays: encoding one again
  and again lets the processor learn the branches. A first attempt with weight
  tables was dropped for being measured that way.
- Studio's interpreter and Lune's differ enough to reverse a choice, so check a
  speed change in both.

### Booleans against QuickNet²

Booleans-only runs (12 rounds each), same session for each row, FPS:

|Build|Runs|Celer median|QuickNet² median|Celer minus QuickNet², mean|
|---|---:|---:|---:|---:|
|Branching encoder (`567c364`)|3 full runs|216|224|-9|
|Nibble tree|10|216|222|-4.0|
|Byte tree, shorter queue and dispatch paths|10|216|216|-1.3 (one run picked branching)|
|The same, probe timing its own passes|10|210|212|-1.6|

The bench counts frames in quarter-second windows, so it moves in steps of 4
FPS: the last two rows are a draw, not a lead.

- Both directions matter to this FPS: forcing the slower decoder cost as much as
  the old encoder did.
- Per frame of 250 messages in the live game, the client spends about 2.1 ms
  encoding and the server 1.6 ms decoding plus the garbage collection of 4 MB of
  decoded tables. Other encoder and decoder designs measured no better.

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
