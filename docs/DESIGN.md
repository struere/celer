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
- **Frames.** A send starts with a little-endian u16 call count. A run of
  1–255 consecutive calls to the same event shares a u8 event id and a u8
  run length, followed by each call's arguments. A function call or reply
  starts its own record with a u8 event id and a u16 request header.
  Reliable packets split at the configured maximum, unreliable packets at
  900 bytes (Roblox drops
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
  next registration. Each channel has a packet and buffer-byte budget. When
  either fills, newer arrivals are dropped first. Held packets expire after
  10 seconds of waiting for a registration by default. While a held packet
  drains, the channel's expiry clock stops (for at most one more window per
  packet), so a listener that yields costs no one a call. New packets queue
  only behind packets still waiting on a registration: once the one left is
  just running, traffic dispatches directly again, as it does whenever a
  listener yields. A listener still blocking after a full window is
  detached once the packet behind it could run: the rest of its packet is
  dropped and the queue drains. While that packet itself still waits on a
  registration, the listener is left to finish and the packet expires on its
  own. Servers drop unknown ids at once.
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

Courier's throughput bench in Roblox Studio, FPS, 10 runs in one session
(4 rounds each) with `29d750d` loaded beside it (`HEAD` = `8d62bbf`). Median,
then every run and mean. Higher is better; Studio caps at 240 and the bench
counts in steps of 4.

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer `29d750d`|Celer|
|---|---|---|---|---|---|
|Booleans|224|204|222|226|**228**|
|Dict|100.5|98|100|112|**114**|
|Entities|**176**|143|164|172|170.5|
|Numbers|198|194.5|212|206|**216**|
|Strings|64|61|71.5|74|**76**|
|Vectors|228|222|228|228|226|

Every run, Celer (`8d62bbf`): Booleans 224, 240, 224, 232, 236, 236, 228, 228,
228, 224 (mean 230.0); Dict 108, 116, 110, 114, 114, 116, 114, 97, 106, 114
(mean 110.9); Entities 173, 169, 164, 161, 176, 173, 172, 168, 172, 169 (mean
169.7); Numbers 220, 220, 216, 216, 224, 224, 205, 216, 216, 204 (mean 216.1);
Strings 75, 76, 76, 76, 77, 76, 79, 72, 75, 76 (mean 75.8); Vectors 236, 220,
232, 232, 220, 216, 224, 236, 208, 228 (mean 225.2). Celer `29d750d`: Booleans
228, 236, 212, 232, 224, 228, 212, 224, 216, 232 (mean 224.4); Dict 114, 112,
110, 110, 112, 112, 110, 112, 102, 112 (mean 110.6); Entities 172, 172, 165,
166, 173, 172, 169, 172, 172, 172 (mean 170.5); Numbers 200, 204, 208, 200, 212,
224, 204, 204, 220, 212 (mean 208.8); Strings 74, 70, 74, 76, 76, 76, 75, 72,
71, 74 (mean 73.8); Vectors 228, 236, 236, 228, 228, 228, 232, 236, 228, 228
(mean 230.8).

Client bytes allocated per message: `0` on Booleans, Entities, Numbers and
Vectors; `2,011` on Dict (`8,298` for QuickNet², `1,954` for Courier); `3,310`
on Strings (`13,562` for QuickNet², `3,228` for Courier).

Against the best other library: Dict is a clear win (+13.5 median / +10.0 mean
over Courier, 95% CI `[+5.9, +13.5]`; +14.0 median over QuickNet²). Strings is a
win (+4.5 median / +3.9 mean over QuickNet², 95% CI `[+2.4, +5.4]`, with 0/10
load-probe misfires after splitting the string-array probe). Numbers leads
QuickNet² by +4.0 median (+3.3 mean, 95% CI `[-0.1, +6.8]`; +10.0 median / +7.3
mean over `29d750d`, 95% CI `[+1.6, +12.5]`) with 0 vs 1,024 client bytes
allocated per message (and led by +9.5 median / +8.2 mean, 95% CI `[+4.7, +11.5]`,
in the dedicated 10-run Numbers A/B). Booleans leads Courier by +4.0 median
(+7.2 mean, 95% CI `[+4.0, +10.4]`) near the 240 FPS cap, and Vectors draws at
the cap. Entities beats QuickNet² by +6.5 and trails Courier by 5.5 because of
Courier's generated literal keys (see below; `Data.view`, `Data.columns` and
`Data.refilled` go past that floor).

### 9 December 2026 session (v0.1.2)

A fresh 10-run Studio session (4 rounds each, 250 messages a frame, all libraries
interpreted, 0.0% loss and no wrong-data rows) with Celer `0.1.2` (`849ddb8`)
beside Courier, QuickNet and QuickNet² 0.6.2. Median (mean), higher is better:

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer 0.1.2|
|---|---|---|---|---|
|Booleans|220 (219.7)|202 (202.1)|216 (216.8)|212 (212.9)|
|Dict|97 (95.9)|96 (95.7)|98 (98.5)|**111** (109.0)|
|Entities|**175** (175.7)|140 (140.7)|164 (162.5)|168 (168.2)|
|Numbers|192 (192.6)|192 (192.4)|212 (209.2)|212 (210.2)|
|Strings|58.5 (58.2)|56 (56.0)|67 (67.2)|**71.5** (71.7)|
|Vectors|220 (222.8)|224 (222.4)|226 (226.8)|228 (229.2)|

Every Celer run: Booleans 204, 212, 224, 208, 216, 212, 212, 205, 220, 216; Dict
112, 110, 104, 106, 112, 116, 102, 112, 114, 102; Entities 168, 160, 172, 172,
165, 172, 164, 176, 165, 168; Numbers 216, 216, 212, 212, 208, 212, 209, 204,
216, 197; Strings 72, 75, 70, 76, 77, 72, 66, 71, 67, 71; Vectors 236, 236, 236,
220, 228, 236, 228, 224, 220, 228. Every QuickNet² run: Numbers 208, 212, 212,
212, 212, 208, 212, 208, 196, 212; Vectors 228, 224, 232, 224, 220, 224, 232,
224, 228, 232.

Against QuickNet² (mean difference, 95% bootstrap CI): Dict +10.5 `[+7.2, +13.7]`
and Strings +4.5 `[+2.0, +7.0]` are wins, Entities +5.7 `[+2.1, +9.5]` is a win,
Numbers (+1.0 `[-3.7, +5.7]`), Vectors (+2.4 `[-2.0, +6.8]`, near the 240 cap)
and Booleans (-3.9 `[-11.0, +3.3]`) are ties. Courier leads Entities by 7 median
(`[-11.6, -3.4]`) and Booleans by 8 median (`[-11.8, -1.7]`). A second copy of the
working tree that had identical Booleans code scored 230 median in the same
session, so Booleans moves by about 9% between loads of the same code; the
Booleans comparison is not conclusive in either direction.

At 4× load (`FiresPerFrame = 1000`, `4` rounds, 10 runs, added as `--fires` to
`tools/studio/bench.py`):

|Test|Courier|QuickNet²|Celer 0.1.2|
|---|---|---|---|
|Numbers|64 (64.4)|89 (89.0)|**102.5** (101.1)|
|Vectors|131 (132.8)|**140** (139.6)|136 (136.0)|

Numbers leads QuickNet² by +12.1 mean `[+7.9, +15.9]` (+13.5 median) with 0 vs
1,025 client bytes allocated per message, so the Numbers gap that is a tie at 250
messages a frame opens up under load. Vectors trails QuickNet² by 3.6 mean
`[-8.2, +1.0]`, which is not distinguishable from a tie (an earlier session had
Celer `0.1.1` ahead of QuickNet² by 11 at this load, so sessions disagree by more
than the gap).

## Lune benchmark results

`lune run benchmarks/throughput.luau` (Lune 0.10.4): 250 sends, flush and
server decode and dispatch per frame, each case in its own process, 11 rounds,
pinned to the performance cores. The data is in
`benchmarks/results/baseline.csv`; compare another run with
`lune run benchmarks/compare.luau benchmarks/results/baseline.csv new.csv`.

|Test|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|Booleans|127|7.68 (7.31-8.32)|130|4,000|1.99 (1.80-2.32)|504|4,000|
|Entities|602|6.87 (6.62-7.44)|146|8,000|3.89 (3.61-4.45)|257|8,000|
|Strings|3267|5.47 (5.14-5.98)|183|1,200|4.92 (4.65-5.37)|203|1,200|
|Numbers|1002|3.40 (3.20-3.76)|294|4,000|3.01 (2.69-3.37)|332|4,000|
|Dict|1955|10.45 (10.03-11.34)|96|2,050|5.78 (5.51-6.15)|173|2,000|
|Vectors|1202|3.27 (3.11-3.62)|306|400|0.38 (0.30-0.57)|2639|400|

|Receive mode|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|`{Entity}`|602|6.78 (6.58-7.26)|148|8,000|3.89 (3.62-4.40)|257|8,000|
|`Data.refilled({Entity})`|602|7.56 (7.34-7.95)|132|0|2.25 (2.18-2.38)|444|0|
|`Data.view(Entity)`|602|3.11 (3.00-3.36)|322|74|1.05 (0.99-1.15)|954|74|
|`Data.view(Entity)` + `get("x")`|602|8.13 (7.89-8.62)|123|74|2.76 (2.66-2.98)|362|74|
|`Data.columns(Entity)`|602|3.25 (3.07-3.69)|308|2,500|2.48 (2.19-2.75)|403|2,500|

|Event|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|5 x `NumberU8`|5|0.36 (0.35-0.40)|2804|0|0.08 (0.08-0.09)|12000|0|

Load-time probe picks for these runs: interpreted uses the string paths for u8
and string arrays, LUT encode and `string.byte` decode for six-u8 structs, loop
encode and unpack decode for string-to-u8 maps, trees + rows for booleans, and
the speculative `ipairs` encoder for Vector3 arrays; `@native` uses the 512-byte
`string.char` / `string.byte` paths for u8 arrays, `string.unpack` for
string-array decoding (after splitting the encode and decode probes, cutting
`@native` Strings from 5.78 to 5.20 ms), and typed `vector` locals on unroll-4
for Vector3 arrays (`0.80 -> 0.37 ms`).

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

### Where the frame goes in Studio

Diagnostic builds (never committed) run beside the real one in the same
session, so each difference is one change. FPS, median of 3 runs:

|Test|Celer|Server skips decoding|Notes|
|---|---:|---:|---|
|Booleans|232|228|At the 240 cap: every library lands between 216 and 236|
|Dict|102|168|Decoding is about 3.9 ms of a 9.8 ms frame|
|Entities|157|216|Decoding is about 1.7 ms of a 6.4 ms frame|
|Numbers|200|220|About 0.45 ms|
|Strings|72|148|About 7 ms of a 13.9 ms frame|
|Vectors|216|216|At the cap|

- The client's encoding is mostly off the critical path in Play Solo. On
  Entities, sending cached bytes instead of encoding moved 157 to 164 FPS,
  though the encoder costs about 2.6 ms a frame in Studio's VM. This is why
  faster encoders moved Dict and Entities by nothing earlier. Time the
  server's decode first.
- Strings and Dict decoding is mostly creating strings (75,000 a frame on
  Strings) and collecting them, which every library pays; the loop around it
  is already one `string.unpack` per slice.

Client garbage does not set the frame either. Two diagnostic builds, 10 runs
each in one session (Celer / diagnostic / QuickNet², median FPS):

|Build|Strings|Dict|Numbers|
|---|---:|---:|---:|
|Garbage-free encoders: `writestring` loop for string arrays and maps, lookup tables for `u8` arrays|75.5 / 74.5 / 69.5|112 / 107 / 104|208 / 212 / 208|
|Large flush packets padded to a 1/128 size bucket so one buffer is reused (Strings: 825 KB a frame)|77 / 78 / 75|-|-|

Neither moved FPS beyond noise; the padding costs 0.4% more bytes, so
neither shipped. The two sessions also show how close Strings is: Celer led
QuickNet² by 6 and by 2.

Decoding 250 messages of 300 strings in Studio's VM, best of 15:
`string.unpack` with `"s1"` 2.8-3.8 ms, `string.split` on a separator byte
4.1-6.0, a `readstring` loop 4.7-6.9, and zero-terminated `"z"` the same as
`"s1"` within 5%. The cost is creating the strings, not reading them.

### Entities: literal keys

Courier generates code, so its decoder writes `{ id = a, x = b, ... }` with
the field names in the bytecode. Luau looks those up through a slot predicted
at compile time; a runtime schema can only use `t[key] = v`, a hash lookup,
and Roblox clients have no `loadstring` to generate the code.

Decoding 250 messages of 100 entities in Studio's VM, ms per frame, median of
five:

|Decoder|ms|
|---|---:|
|`table.clone(template)`, `readu8` per field (current)|5.04|
|Constructor with runtime keys `{ [k1] = ... }`|5.23|
|Constructor, `string.byte` six at a time|4.90|
|`table.clone`, `string.byte`|4.94|
|`table.clone`, `rawset`|5.21|
|`{}`, `rawset`|7.37|
|Literal keys (only possible with code generation)|4.38|

In the live bench (3 runs, one session): Courier 164, Celer with the bench's
field names written into its decoder 164, the same plus literal keys in the
encoder 157, Celer 153, QuickNet² 152. Literal keys alone close the gap, and
no runtime-key decoder measured faster than the current one, so Entities
cannot be won with plain schemas. `Data.view`, `Data.columns` and
`Data.refilled` go past this floor (see "Large struct arrays" in the README).

### `u8` arrays: three encoders

`string.char` in 512-value stack slices, lookup tables that pack four bytes
per `writeu32` (`U8_B0[v] + U8_B1[w] + ...`, nil for anything but an integer
0..255, so the lookup is also the check), and the clamping loop. Encoding 16
arrays of 1,000 at load, ms:

|Where|`string.char` 512|4,096 (removed)|Lookup tables|Loop|
|---|---:|---:|---:|---:|
|Studio|0.060|0.055-0.082|0.24|0.36|
|Lune interpreted|0.100|0.065|0.46|0.82|
|Lune `@native`|0.084|0.062|0.18|0.14|

A 10-run 3-way Studio A/B (4 rounds each) settled the slice size:

- `Char512`: median **216.0** FPS, mean **214.40** (SD 7.82), **0 B/msg** client allocation, 49.7 MB server heap rise.
- `Char4096`: median 212.0 FPS, mean 208.80 (SD 7.96), **1,024 B/msg** client allocation, 54.4 MB server heap rise (`Char512 - Char4096 = +5.60 FPS` mean, 95% CI `[+0.40, +10.80]`).
- `Celer` (probe had auto-picked 4096): median 208.0 FPS, mean 209.20, 1,024 B/msg.
- `Lut`: median 208.0 FPS, mean 208.50 (SD 3.98), 0 B/msg, 57.6 MB (`Char512 - Lut = +5.90 FPS` mean, 95% CI `[+0.10, +11.50]`).
- `QuickNetSquaredNew`: median 206.5 FPS, mean 206.20, 1,024 B/msg (`Char512 - QuickNetSquaredNew = +8.20 FPS` mean, 95% CI `[+4.70, +11.50]`).

Luau's `string.char` builds results up to 512 bytes on its stack `luaL_Strbuf`
and spills into a heap buffer above 512 bytes. The 16-array load probe timed
4,096-byte slices slightly faster in isolation without seeing the sustained
client GC cost, so `4096` was removed and `U8_CHAR_SLICE` fixed at 512. In
Lune, 512-byte slices save 250 KB/frame allocation (`4,250 -> 4,000 KB`) while
costing `+0.49 ms` interpreted / `+0.41 ms` `@native` (`2.99 -> 3.48 ms`,
`2.80 -> 3.21 ms` in the 5-round core comparison) from two `string.char(table.unpack)`
calls per 1,000-byte array; `char` remains 1.6x faster than `loop` on `@native`
and 4.6x faster than `lut` interpreted. `Config.U8EncodeMode` forces any mode.

### Booleans

Decoding reads six bytes at a time through a 12-bit table (4,096 rows of 12
booleans in one flat table, four `table.move` calls per 48 values) instead of
eight rows of eight. Encoding walks four 4-bit trees (60 tables) instead of
one 8-bit tree (511). Both are built on first use.

To check whether the ~768 KB `BOOL_FLAT12` table hurt subsequent tests through
GC pressure, a 5-run Studio A/B (`Booleans,Entities`) compared `BOOL_FLAT12`
against a ~160 KB `BOOL_FLAT10` (10-bit / 5-byte / 40-bit blocks) and zero-table
`btest`: `BOOL_FLAT12` led both `Booleans` (`232.0` median / `230.40` mean vs
`Flat10` `228.0` / `225.60` `[-4.80]` and `btest` `224.0` / `224.80` `[-5.60]`)
and `Entities` (`168.0` / `168.80` vs `Flat10` `168.0` / `166.20` `[-2.60]` and
`btest` `168.0` / `167.60` `[-1.20]`). In Studio's VM microbench on 250 real
payloads, `flat12` (`min 1.090 / med 2.014 / mean 2.139 ms`) also beat `flat10`
(`min 1.232 / med 2.148 / mean 2.368 ms`) and `flat8` (`min 1.430 / med 2.135 /
mean 2.229 ms`). `BOOL_FLAT12` stays.

### Codec polish, load-probe hardening, and rejected experiments

Shipped wins (`36c3ad4`, `2d53e2b`, `8d62bbf`):

- **Dict (`compileStringU8Map`)**: switched mode-0 headers to a single `u32`
  total byte length (`[u16 count][u8 0][u32 totalByteLen]`) with a simplified
  `writeUsualMap` (`-4.9%` mean encode in Studio VM, `2.914 -> 2.771 ms`) and
  decoded via `FMT_S1B_32` + `16`/`8` tail unpacks (`-10.5%` mean `8.823 ->
  7.899 ms` and `-14.0%` min `5.453 -> 4.692 ms` in Studio VM; `-8.83%` in Lune
  interpreted; `+13.5` FPS over Courier in the final 10-run Studio proof).
- **Strings (`compileStringArray`)**: tuned `PACK_CHUNK = 36` (zero heap spills
  on both 4–16-char bench pools and 13-char probe strings), cached `prevCount`/
  `prevFmt` in single-slice decode, and split `useStringForStringArrayEncode`
  and `useStringForStringArrayDecode` (`@native` Strings `-19.65%` `6.051 ->
  4.862 ms`, Decode `-31.41%` in Lune; `+2.0` median / `+2.00` mean over `29d750d`
  and `+4.5` median / `+3.90` mean over QuickNet² in Studio).
- **Vectors (`compileVector3Array`, `makeVector3Codec`, `v3f16`, `Data.columns`, `.darklua.json5`)**:
  added `sizeFn`, split `useVecBuiltin` into separate compile-time closures,
  unrolled array and column encode/decode by 4 with typed `vector` locals
  (`local v1: vector = val[i]`), and kept type annotations in `.darklua.json5`
  so minified release builds preserve `--!native` codegen hints and public
  `export type`s. In Studio's VM microbench (250 × 100 Vector3): decode `-21.9%`
  med (`1.510 -> 1.180 ms`, then `0.661 ms` median in tight loop) and encode
  `-5.8%` med (`0.720 -> 0.679 ms`). In the 11-round P-core Lune bench:
  `@native` Vectors **`0.800 -> 0.377 ms`** (**-52.88%**, `1,250 -> 2,650 FPS`;
  encode **-79.44%** `0.496 -> 0.102 ms`, decode `-6.25%` `0.288 -> 0.270 ms`),
  interpreted `3.508 -> 3.419 ms` (`-2.54%`, encode `-4.83%`). In a 10-run
  Studio `Vectors`-only A/B (`HEAD` vs `9a7185c`), everything remained pinned at
  the 240 FPS cap (`Celer` 224.0 med / 224.00 mean `[216, 240, 240, 212, 236,
  228, 200, 220, 240, 208]` vs `9a7185c` 234.0 / 232.40, `QuickNet²` 236.0 /
  232.00, `QuickNet` 228.0 / 225.20, `Courier` 222.0 / 221.20; `Celer - Prev`
  95% CI `[-18.40, +2.00]`, crossing zero because Studio frame jitter dominates at
  the cap).
- **Vectors Studio `ipairs` encoder (`compileVector3Array`, `src/Codecs/init.luau`)**:
  at 4× Studio load (`FiresPerFrame = 1000`, `~1.20 MB/frame`, dropping below
  the 240 ceiling to `104–120 FPS` with `0.0%` loss), `v0.1.0` trailed
  `QuickNet²` (`112` vs `116`, prior 10-run `110` vs `119`) because checking
  `type(v) == "vector"` per element in Studio's interpreter cost ~0.35 ms per
  1,000 messages (`3.25 ms` vs `2.91 ms` unchecked). A speculative
  `ipairs(val)` helper with `acc += v` (vector addition rejects numbers,
  strings, booleans, and plain tables `{ X = 1, Y = 2, Z = 3 }`) plus
  `o ~= expectedEnd` nil-hole detection inside `pcall` (rethrowing OOB and
  falling back to `encodeChecked`) is **12/12** chosen in Studio Edit
  (`useIpairsForVec3Encode`, ratio `0.855–0.964` against `0.97`), and **false**
  under Lune `@native` (`0.0217` vs `0.0036 ms`). In a 10-run 4× `Vectors`
  Studio proof (`FiresPerFrame = 1000`, `4` rounds): `Celer` jumped from
  `v0.1.0` **112.0** (`114.00` mean) to **127.0** (`124.40` mean, `[116..130]`),
  leading `QuickNet²` (**116.0** / `117.60`, paired `+7.0` med / `+6.80` mean,
  95% CI `[+3.80, +9.80]`), `Courier` (**114.0** / `115.00`, paired `+8.0` med /
  `+9.40` mean, 95% CI `[+7.60, +11.40]`), `v0.1.0` (paired `+10.0` med /
  `+10.40` mean, 95% CI `[+6.60, +14.40]`), and `QuickNet` (**107.0** /
  `106.10`). In the 11-round P-core Lune bench: `@native` Vectors stayed fast at
  **0.371 ms** (`2,698 FPS`, encode `0.102 ms`) while interpreted Vectors
  dropped `-4.68%` (`3.419 -> 3.259 ms`, encode `-7.70%` `1.949 -> 1.799 ms`).
- **Load-probe stability (`src/Codecs/init.luau`)**: auditing 12 Studio Edit
  loads caught three probe instabilities — `Strings` misfired 9/12 in Edit mode
  and 3/10 in Play Solo (dropping `76–79` to `60–62` FPS) because `PACK_CHUNK =
  40` spilled 512 bytes on `item_100_data` (40 * 14 = 560 B) under a combined
  `0.75` threshold, while `u8Dec` (1/12) and `boolRows` (2/12) tripped on 3-run
  `timePair` GC noise and cold `BOOL_FLAT12` initialization. Setting `PACK_CHUNK
  = 36`, separating string-array encode/decode probes, increasing `timePair` to
  7 samples, warming `boolRows.decode` before timing, and raising `useRowsBool`
  to `0.90` achieved **12/12** Edit probe stability across all 10 flags and
  **0/10** misfires in the final 10-run Studio proof.
- **Booleans (`compileBoolArray`, `writeBoolBytesByTree`, `src/Codecs/init.luau`)**:
  replaced `writeBoolBytesByTree`'s index-arithmetic loop with 256-bool
  `GETTABLEN` chunks (`t[1]..t[256]`, reading `val` directly for the first 32
  bytes and copying subsequent chunks via one `table.move` into lazy
  `BOOL_SCRATCH256`) plus an `__index`-raising `BOOL_FAIL_MT` metatable across
  the 60 nibble-tree nodes (removing the per-message `pcall` while clearing
  scratch on error and letting buffer OOB propagate); switched `decodeRows` to
  overlapping `4 × readu32` (96-bit) `BOOL_FLAT12` blocks (`blocks12`) and
  `decodeBtest` to `readu32` 32-bit word unrolls (`fullWords`) with typed `out:
  { boolean }`; and updated the bool load probe to rotate across all 32 random
  buffers with alternating round order (12/12 Studio Edit `rows=true`,
  `tree=true`; Lune `@native` `false`/`false`; Lune interpreted `true`/`true`).
  In Studio's VM on 1,000 × 1,000 random payloads (10 interleaved rounds),
  compiled encode dropped **-12.0%** median (`9.709 -> 8.543 ms`, mean `-11.1%`
  `9.761 -> 8.680 ms`) and compiled decode dropped **-11.1%** median (`16.645
  -> 14.800 ms`, mean `-8.2%` `16.654 -> 15.287 ms`; zero-GC decode `-7.9%`
  `3.423 -> 3.154 ms` across 16 rounds). In a 10-run 4× `Booleans` Studio proof
  (`FiresPerFrame = 1000`, `4` rounds, `127 B/msg` and `0.0%` loss): `Celer`
  reached **86.0** median / **84.30** mean FPS (`[74..89]`, SD `4.88`), beating
  `Celer v0.1.1` (**81.0** / `78.30`, paired `+5.5` med / `+6.00` mean, 95% CI
  `[+0.90, +11.40]`), `QuickNet²` (**74.0** / `73.20`, `128 B/msg`, paired
  `+12.0` med / `+11.10` mean, 95% CI `[+7.30, +14.10]`), `Courier` (**74.0** /
  `71.20`, paired `+13.5` med / `+13.10` mean, 95% CI `[+8.80, +17.30]`), and
  `QuickNet` (**54.0** / `53.80`, `128 B/msg`, paired `+32.0` med / `+30.50`
  mean, 95% CI `[+27.30, +33.30]`). In the 11-round P-core (`0x5555`) Lune bench
  (`250` msgs/fr, `baseline.csv`): interpreted `Booleans` dropped **-14.59%**
  (`8.990 -> 7.678 ms`, `111.2 -> 130.2 FPS`, encode **-25.98%** `5.766 ->
  4.268 ms`) and `@native Booleans` dropped **-1.05%** (`2.007 -> 1.986 ms`,
  `498.2 -> 503.5 FPS`, decode `1.607 -> 1.589 ms`; an earlier `--suite core`
  run measured `7.572` / `1.928 ms`).

Rejected and failed experiments (Studio VM / Lune measurements):

- **Strings**:
  - `table.create(300)` + batched `string.unpack` (50/60/100/150): slower
    (`min 4.655–5.084 ms` vs single `{ string.unpack }` `min 4.120 ms`), and
    `{ string.unpack }` already allocates exact array capacity (`1,187` vs
    `1,184 KB` across 250 tables; `SETLIST` does not round up to 512).
  - `PACK_CHUNK = 48/50/60`: `3.10–3.96 ms` encode (spilled `string.pack`'s
    512-byte stack buffer); `PACK_CHUNK = 40`: `2.418 ms` vs `2.466` for `38`
    on bench pools (`2/2,000` spills), but spilled 100% on 13-char probe strings
    and triggered the load-probe misfire above. `PACK_CHUNK = 36` gives `2.507 ms`
    with `0` spills up to 13-byte strings (`36 * 14 = 504 <= 512`).
  - `HttpService:JSONDecode`: `14.48 ms` and `3,830 B/msg` (much slower and larger).
  - Zstd packet compression via `EncodingService:CompressBuffer`/`DecompressBuffer`:
    level 1 compressed `Strings` from `827 KB` to `526 KB` (`63.6%`) at `0.922 ms`
    compress and `1.027 ms` server decompress (adding >1 ms server CPU), while
    levels `-1`/`-5` barely compressed (`99.9%`). **Disqualified on security**:
    `EncodingService:DecompressBuffer(cb, Zstd, 65536)` ignores the 3rd size-cap
    argument and expands a 327-byte bomb into 10,000,000 bytes on the server.
- **Numbers**:
  - `Char4096` and forced `Lut`: covered in "`u8` arrays: three encoders" above.
  - `writeLut` unroll-16 vs unroll-8: identical (`2.140` vs `2.160 ms`).
  - `table.create(1000)` + `string.byte` 100×10: nearly 2x slower CPU (`min 1.685`
    vs `{ string.byte }` `min 0.896 ms`), and `{ string.byte }` already allocates
    exact capacity (`3,933` vs `3,918 KB`).
  - `string.unpack("B" × 1000)`: `2.948 ms` mean (`2.228 ms` min) vs `string.byte`
    `1.604 ms` mean (`0.847 ms` min).
- **Dict**:
  - `FMT_S1B_64`: `8.068 ms` mean / `5.089 ms` min vs `FMT_S1B_32` `7.899 ms`
    mean / `4.692 ms` min.
  - 512-slot map template (lower load factor): `8.792` vs `6.953 ms` mean (2× GC
    bytes).
  - Columnar keys + values wire split: `8.253` vs `6.953 ms` mean.
  - `string.pack` chunk-40 encode: `3.231` vs `2.771 ms` mean plus heap garbage.
- **Entities**:
  - Runtime-key constructor literals `{ [k1] = ... }` with `strbyte30`/`strbyte24`:
    `lit5` `med 4.042 ms` (`min 2.134`), `lit4` `med 5.034 ms` vs `table.clone`
    `clone5` `med 2.097 ms` (`min 1.882`), because runtime-key literals rehash
    every table.
  - `clone4` (`min 1.961 / med 4.372 ms`) and `strbyte48` (8 structs/call over
    40 interleaved rounds: `min 1.714 / med 3.889 ms` vs `strbyte30` `min 1.656 /
    med 3.639 ms`).
  - 16-slot struct template: `med 5.732 / min 1.969 ms` vs 8-slot `med 4.614 /
    min 1.632 ms`.
- **Booleans**:
  - `BOOL_FLAT10`, `BOOL_FLAT8`, and forced `btest` in Studio VM: covered in
    "Booleans" above.
  - Studio VM encode alternatives (`1,000 × 1,000` random arrays, 10 interleaved
    rounds): `table.unpack` 16/32 (`med 10.963` / `10.005–10.038 ms`), 2-bit
    trees (`med 11.375 ms`), 5/6-bit trees (`med 11.532` / `8.247 ms`), weight
    tables `W0..W15` (`med 10.777`–`12.954 ms`), and 8-bit trees (`tree8_u16`
    `med 8.739 ms`, `gettablen256_tree8` `8.612 ms`) all lost to `GETTABLEN`
    256-bool chunking with 4-bit nibble trees (`6.844 ms` med).
  - Studio VM decode alternatives (`1,000 × 1,000` zero-GC / alloc): `FLAT13`
    (`zero-GC 3.518` / `alloc 9.722 ms`), `FLAT14` (`3.656` / `10.278 ms`),
    `FLAT15` (`9.930` / `13.295 ms`), `FLAT16` (`9.594` / `14.619 ms`), `ROWS12`
    (`4.532` / `9.975 ms`), `buffer.readbits` (`5.553` / `10.523 ms`), and
    overlapping `readu16` (`4.520 ms` zero-GC) were slower or built larger GC
    tables than `BOOL_FLAT12` overlapping `4 × readu32` (`3.154 ms` zero-GC).
  - Lune `@native` (`250 × 1,000`, 11–21 interleaved rounds): `btest` is already
    allocation-bound rather than branch-bound (`table.create(1000)` alone is
    `2.671 ms` vs `2.613 ms` zero-buffer and `2.814 ms` random-buffer `btest`,
    while zero-GC `btest` compute is only `0.320 -> 0.247 ms` with `readu32`);
    numeric LUT `TF = {false, true}` + `extract` (`med 3.819 ms`), `FLAT8`
    inline (`2.972 ms`) / `table.move` (`4.268 ms`), `BOOL_FLAT12` (`3.338 ms`),
    and `writeu32` branching encode (`2.241 ms` vs `writeu8` `1.551 ms`) were
    all slower.
- **Vectors & Queue/Protocol**:
  - `string.unpack("fff" × 10)` decode (`2.306` vs `1.424 ms` mean for unroll-4
    literal `Vector3.new`) and `string.pack("fff" × 10)` encode (`1.289` vs
    `0.679 ms`).
  - `vector.max(v, v)` branchless type check (`0.779` vs `0.679 ms`) and
    `v + vector.zero` (accepts fake tables with `__add` metamethods).
  - Pre-filling decode arrays with `table.create(n, Vector3.zero)` (`0.669` vs
    `0.661 ms`); lowercase `v.x/.y/.z` vs `v.X/.Y/.Z` (`0.678` vs `0.679 ms`);
    `typeof(v) == "Vector3"` vs `type(v) == "vector"` (1,000 × 100 in Studio VM:
    `3.390` vs `3.308 ms` med); `vector.create` vs `Vector3.new` and `buffer.readf32`
    upvalue vs global in zero-GC decode (`2.111–2.146 ms` across 15 interleaved
    rounds, unroll-4 vs unroll-1 `2.269 ms` and unroll-8 `2.198 ms`).
  - Removing `Queue:writeSized1` + `sizeFn` indirection: measured `0.015 ms` total
    for 250 calls — negligible compared to codec and allocation cost.
- **Lune `@native` JIT code-layout sensitivity**:
  - Adding an uncalled 120-line dead function to `29d750d`'s `Collections.luau`
    shifted Lune `@native` `Numbers` from `2.502` to `2.776 ms` (matching the
    shift seen when adding Dict/Vector optimizations in `36c3ad4`), confirming
    small `@native` shifts inside `Collections.luau` come from code alignment
    rather than algorithmic regression.
- **Lune-tuned Numbers and Vectors encoders (rejected, 9 December 2026)**:
  a headless `luneblox` run (3 and 7 rounds, P-cores, `Numbers` and `Vectors`
  against Courier and QuickNet²) showed an experimental build ahead of QuickNet²
  everywhere (`Vectors` native `0.339` vs `1.462 ms`, interpreted `2.151` vs
  `2.305 ms`; `Numbers` native `1.49-1.57` vs `1.74 ms`, interpreted `2.37` vs
  `2.43 ms`). The build had a protected unroll-16 `u8` loop encoder, a
  `string.char` encoder in 4,096-byte slices (`char4096`), an 8-bytes-a-step
  `u8` decode through `readu32`/`extract`, a `vector.max`-validated Vector3
  encoder writing 64 vectors a call, and a Vector3 decode through a 384-byte
  scratch buffer. It did not hold up in Studio. The load probe chose `char4096`
  there, which spills every 1,000-byte array onto the heap (1,024 B per message,
  the `-5.6 FPS` regression the 512-byte slices were chosen to avoid); with
  `char4096` removed from auto-selection it was still slower than `HEAD`
  (`Numbers` 208 vs 216 median over 10 runs); and at 4× load `Numbers` fell from
  102.5 to 88 median (1,025 B per message) and `Vectors` from 136 to 133, with
  QuickNet² at 89 and 140. Lune interpreted timings do not predict Studio here.
  Everything was reverted (the patch is kept locally, outside the repository).
  - A gap `0.1.2` had and the experiment's `vector.max` validator closed: the
    `ipairs` Vector3 array encoder accepted a plain table with `X`/`Y`/`Z` fields
    and an `__add` metamethod (`acc += v` succeeds). Fixed on `0.1.2` without the
    validator by one `typeof(acc) ~= "Vector3"` check after the loop, which sends
    such a table to the checked encoder (a table whose `__add` returns a real
    Vector3 still passes, and only encodes its own `X`/`Y`/`Z`).

## Multi-library headless comparison (LuneBlox)

All 19 libraries from the expanded benchmark suite (`celer-bench/headless/compare.luau`,
data in `benchmarks/results/rivals.csv`) run through their Studio adapters against
Courier's 1,024-payload `Tests.Pools`, `250` payloads a frame, `3` interleaved rounds
of `40` measured frames after `10` warmup frames, on `luneblox 0.10.13` (Intel Core
i7-12700F pinned to P-cores `0x5555`, `--jobs 1`, `64 MB` baseline heap with
`luau.collect()` before timing).

All traffic-refusal limits are lifted (see `docs/BENCHMARKING.md`), every measured
frame asserts `0%` packet loss, and warmup plus post-run verification frames assert
deep payload equality (`Same`). In `@native` mode, only modules declaring `--!native`
or `@native` compile natively, matching Roblox servers (`Packet` declares neither, so
both its rows run interpreted; `BlinkBlox` compiles its server natively while its
client runs interpreted). Raw `Roblox` (`RemoteEvent`) is omitted from CPU rankings
below because headless `FireServer` passes table references without Roblox's engine
serialization (`~0.24 ms/frame`). `ByteNet` skips `Dict` and `Strings` (unsupported
by its adapter).

### Workload: Booleans

|Library|Mode|Total ms|Fire ms|Flush ms|Decode ms|FPS|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|
|QuickNet²|`@native`|2.143|1.290|0.015|0.813|467|128.0|128.0|
|**Celer**|`@native`|2.183|1.333|0.011|0.808|458|127.0|127.0|
|Courier|`@native`|2.390|1.310|0.011|1.056|418|127.0|127.0|
|QuickNet|`@native`|3.138|1.981|0.009|1.117|319|128.0|128.0|
|NetRayCompile|`@native`|3.585|1.962|0.024|1.534|279|127.0|127.0|
|Satset|`@native`|4.198|2.611|0.093|1.456|238|127.0|127.1|
|Squash|`@native`|4.387|1.420|0.002|2.961|228|127.0|127.0|
|Blink|`@native`|4.844|2.657|0.072|2.052|206|1003.0|190.1|
|**Celer**|interpreted|5.117|3.167|0.011|1.873|195|127.0|127.0|
|Warp|`@native`|5.283|0.044|2.997|2.173|189|128.0|128.1|
|BlinkBlox|`@native`|5.505|4.587|0.012|0.853|182|127.0|127.0|
|QuickNet²|interpreted|5.997|3.628|0.013|2.239|167|128.0|128.0|
|Zap|`@native`|7.199|4.929|0.055|2.230|139|1003.0|190.1|
|Courier|interpreted|7.205|4.395|0.014|2.774|139|127.0|127.0|
|BlinkBlox|interpreted|7.349|4.534|0.012|2.641|136|127.0|127.0|
|VoidSentryUltimate|`@native`|7.366|3.316|0.002|3.942|136|1002.0|190.3|
|QuickNet|interpreted|9.271|5.738|0.011|3.507|108|128.0|128.0|
|NetRayChecked|`@native`|10.304|8.645|0.028|1.480|97|127.0|127.0|
|BitNet|`@native`|10.709|4.328|0.089|6.213|93|128.0|125.1|
|NetRayCompile|interpreted|12.260|5.672|0.047|6.499|82|127.0|127.0|
|Squash|interpreted|13.604|4.951|0.002|8.502|74|127.0|127.0|
|Lync|`@native`|15.004|7.058|0.042|7.721|67|127.0|127.1|
|Blink|interpreted|17.810|8.143|0.076|9.492|56|1003.0|190.1|
|ByteNet|`@native`|20.011|7.775|0.046|12.149|50|1003.0|190.4|
|Lync|interpreted|20.365|11.050|0.043|8.985|49|127.0|127.1|
|Satset|interpreted|21.308|8.504|0.786|11.666|47|127.0|127.1|
|Warp|interpreted|22.306|0.046|10.253|11.856|45|128.0|128.1|
|VoidSentryUltimate|interpreted|24.047|11.157|0.002|12.895|42|1002.0|190.3|
|PakNet|`@native`|25.616|13.429|0.003|12.166|39|131.0|131.0|
|ByteNet|interpreted|27.085|14.610|0.053|12.190|37|1003.0|190.4|
|Zap|interpreted|27.278|17.835|0.057|8.959|37|1003.0|190.1|
|Packet|`@native`|29.705|14.850|0.063|14.687|34|1003.0|190.1|
|Packet|interpreted|29.995|14.876|0.059|14.825|33|1003.0|190.1|
|NetRayChecked|interpreted|30.825|23.827|0.059|6.528|32|127.0|127.0|
|BitNet|interpreted|34.629|15.565|0.511|18.326|29|128.0|125.1|
|PakNet|interpreted|59.864|34.503|0.004|25.290|17|131.0|131.0|

### Workload: Entities

|Library|Mode|Total ms|Fire ms|Flush ms|Decode ms|FPS|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|
|Courier|`@native`|2.084|0.645|0.020|1.274|480|602.0|602.0|
|NetRayCompile|`@native`|3.519|0.688|0.040|2.742|284|602.0|602.1|
|BlinkBlox|`@native`|4.561|3.445|0.015|1.070|219|601.0|601.1|
|Courier|interpreted|5.325|2.163|0.018|3.031|188|602.0|602.0|
|**Celer**|`@native`|5.511|1.341|0.021|4.136|181|602.0|602.1|
|QuickNet²|`@native`|5.724|1.334|0.019|4.361|175|603.0|603.1|
|NetRayChecked|`@native`|5.740|2.978|0.035|2.672|174|602.0|602.1|
|Blink|`@native`|6.541|0.794|0.023|5.727|153|603.0|603.0|
|QuickNet|`@native`|6.829|1.797|0.016|4.992|146|603.0|603.1|
|BlinkBlox|interpreted|6.866|3.503|0.018|3.303|146|601.0|601.1|
|VoidSentryUltimate|`@native`|7.099|2.616|0.002|4.478|141|602.0|602.0|
|NetRayCompile|interpreted|7.512|3.424|0.053|4.012|133|602.0|602.1|
|Zap|`@native`|8.016|2.103|0.028|5.843|125|603.0|603.0|
|**Celer**|interpreted|8.103|3.005|0.020|4.959|123|602.0|602.1|
|QuickNet²|interpreted|8.745|3.284|0.018|5.430|114|603.0|603.1|
|BitNet|`@native`|9.039|2.847|0.057|6.101|111|602.0|602.1|
|Blink|interpreted|11.547|3.558|0.028|7.961|87|603.0|603.0|
|QuickNet|interpreted|12.525|4.661|0.019|7.982|80|603.0|603.1|
|Warp|`@native`|13.578|0.075|5.553|7.743|74|602.0|602.1|
|Lync|`@native`|14.624|6.068|0.086|8.409|68|602.0|602.1|
|VoidSentryUltimate|interpreted|16.354|7.473|0.002|8.737|61|602.0|602.0|
|Zap|interpreted|17.620|9.040|0.031|8.344|57|603.0|603.0|
|NetRayChecked|interpreted|18.861|14.622|0.063|4.048|53|602.0|602.1|
|PakNet|`@native`|19.433|8.036|0.003|11.343|52|606.0|606.0|
|ByteNet|`@native`|20.202|7.517|0.061|12.565|50|603.0|603.1|
|Satset|`@native`|20.515|9.988|0.303|10.079|49|602.0|602.1|
|Squash|`@native`|20.695|9.916|0.002|11.033|48|601.0|601.0|
|BitNet|interpreted|23.193|10.076|0.064|13.031|43|602.0|602.1|
|ByteNet|interpreted|23.785|11.266|0.064|12.508|42|603.0|603.1|
|Packet|interpreted|28.034|10.838|0.054|17.315|36|603.0|603.0|
|Packet|`@native`|28.119|10.993|0.056|17.287|36|603.0|603.0|
|Satset|interpreted|30.970|10.762|3.149|16.858|32|602.0|602.1|
|Warp|interpreted|33.063|0.075|17.808|15.003|30|602.0|602.1|
|PakNet|interpreted|42.217|20.803|0.004|21.092|24|606.0|606.0|
|Squash|interpreted|49.159|26.730|0.003|22.815|20|601.0|601.0|
|Lync|interpreted|50.892|25.773|0.098|25.382|20|602.0|602.1|

### Workload: Strings

|Library|Mode|Total ms|Fire ms|Flush ms|Decode ms|FPS|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|
|QuickNet²|`@native`|10.128|2.520|0.229|7.385|99|3297.9|2112.1|
|**Celer**|`@native`|10.653|2.740|0.225|7.667|94|3297.9|2111.9|
|Courier|`@native`|11.282|2.599|0.211|8.493|89|3217.4|2030.7|
|**Celer**|interpreted|11.358|2.917|0.236|8.100|88|3297.9|2111.9|
|NetRayCompile|`@native`|11.482|2.481|0.238|8.812|87|3292.9|2099.6|
|QuickNet²|interpreted|12.007|3.187|0.231|8.519|83|3297.9|2112.1|
|QuickNet|`@native`|12.151|2.351|0.220|9.281|82|3297.9|2111.8|
|Satset|`@native`|12.698|3.122|0.348|9.211|79|3592.9|2280.3|
|VoidSentryUltimate|`@native`|12.706|3.063|0.002|9.576|79|3292.9|2099.6|
|NetRayChecked|`@native`|13.687|4.410|0.231|9.047|73|3292.9|2099.6|
|BitNet|`@native`|14.067|3.121|0.224|10.678|71|3293.9|2100.9|
|Zap|`@native`|14.292|4.619|0.209|9.439|70|3293.9|2100.8|
|Blink|`@native`|14.424|4.137|0.223|10.036|69|3593.9|2053.3|
|QuickNet|interpreted|15.570|3.809|0.221|11.464|64|3297.9|2111.8|
|BlinkBlox|`@native`|16.027|6.744|0.230|8.943|62|3292.9|2099.7|
|Squash|`@native`|18.008|6.715|0.003|11.261|56|3292.9|2099.5|
|Lync|`@native`|18.305|5.404|0.315|12.481|55|3293.9|2100.3|
|Warp|`@native`|18.424|0.079|5.576|12.773|54|3293.9|2358.1|
|NetRayCompile|interpreted|18.678|6.160|0.244|12.185|54|3292.9|2099.6|
|PakNet|`@native`|19.739|7.244|0.004|12.226|51|3296.9|2103.6|
|Courier|interpreted|19.753|6.721|0.233|12.822|51|3217.4|2030.7|
|BlinkBlox|interpreted|20.769|6.803|0.217|13.720|48|3292.9|2099.7|
|VoidSentryUltimate|interpreted|21.063|6.646|0.003|14.558|48|3292.9|2099.6|
|Packet|`@native`|21.903|7.868|0.232|13.942|46|3293.9|2100.8|
|Packet|interpreted|22.247|7.908|0.218|13.991|45|3293.9|2100.8|
|Satset|interpreted|23.038|8.464|0.430|13.972|43|3592.9|2280.3|
|BitNet|interpreted|23.480|7.386|0.234|15.601|43|3293.9|2100.9|
|Blink|interpreted|23.501|9.536|0.225|13.848|43|3593.9|2053.3|
|NetRayChecked|interpreted|24.832|11.642|0.248|12.823|40|3292.9|2099.6|
|Zap|interpreted|27.252|13.049|0.211|13.953|37|3293.9|2100.8|
|Lync|interpreted|30.679|11.482|0.319|18.826|33|3293.9|2100.3|
|PakNet|interpreted|34.989|15.694|0.004|19.304|29|3296.9|2103.6|
|Squash|interpreted|45.059|25.229|0.003|20.022|22|3292.9|2099.5|
|Warp|interpreted|48.507|0.079|19.979|28.238|21|3293.9|2358.1|
|ByteNet|interpreted|-|-|-|-|-|-|-|
|ByteNet|`@native`|-|-|-|-|-|-|-|

### Workload: Numbers

|Library|Mode|Total ms|Fire ms|Flush ms|Decode ms|FPS|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|
|QuickNet|`@native`|1.699|0.585|0.015|1.084|588|1003.0|1003.1|
|QuickNet²|`@native`|1.746|0.666|0.018|1.057|573|1003.0|1003.1|
|NetRayCompile|`@native`|1.747|0.686|0.049|0.931|572|1002.0|1002.1|
|Courier|`@native`|1.748|0.624|0.016|1.051|572|1002.0|1002.0|
|BitNet|`@native`|2.067|0.735|0.041|1.284|484|1003.0|1003.1|
|**Celer**|`@native`|2.178|1.018|0.018|1.014|459|1002.0|1002.1|
|QuickNet²|interpreted|2.424|1.255|0.016|1.091|412|1003.0|1003.1|
|Satset|`@native`|2.522|0.776|0.413|1.314|396|1002.0|1002.1|
|**Celer**|interpreted|2.788|1.662|0.017|1.109|359|1002.0|1002.1|
|Blink|`@native`|3.009|1.170|0.068|1.774|332|1003.0|1003.0|
|Zap|`@native`|5.652|3.342|0.055|2.223|177|1003.0|1003.0|
|VoidSentryUltimate|`@native`|6.697|2.899|0.002|3.752|149|1002.0|1002.0|
|BlinkBlox|`@native`|7.006|5.699|0.020|1.067|143|1002.0|1002.1|
|QuickNet|interpreted|7.755|3.413|0.017|4.263|129|1003.0|1003.1|
|BitNet|interpreted|9.124|4.439|0.047|4.492|110|1003.0|1003.1|
|NetRayChecked|`@native`|9.432|8.293|0.063|0.937|106|1002.0|1002.1|
|Courier|interpreted|9.575|4.910|0.021|4.436|104|1002.0|1002.0|
|Squash|`@native`|9.636|6.272|0.002|3.298|104|1002.0|1002.0|
|NetRayCompile|interpreted|9.662|4.444|0.073|5.065|104|1002.0|1002.1|
|Warp|`@native`|10.101|0.046|6.005|4.107|99|1003.0|1003.1|
|BlinkBlox|interpreted|10.433|5.681|0.021|4.602|96|1002.0|1002.1|
|Blink|interpreted|12.800|5.903|0.076|6.842|78|1003.0|1003.0|
|PakNet|`@native`|15.119|8.636|0.002|6.138|66|1006.0|1006.0|
|Satset|interpreted|15.903|4.470|5.177|6.158|63|1002.0|1002.1|
|ByteNet|`@native`|16.526|6.826|0.048|9.475|60|1003.0|1003.1|
|Lync|`@native`|18.182|15.489|0.096|2.074|55|1002.1|1002.1|
|VoidSentryUltimate|interpreted|19.696|8.770|0.002|10.728|51|1002.0|1002.0|
|ByteNet|interpreted|23.280|13.359|0.059|9.504|43|1003.0|1003.1|
|Zap|interpreted|23.882|15.588|0.059|8.097|42|1003.0|1003.0|
|Packet|`@native`|24.575|12.516|0.062|11.702|41|1003.0|1003.0|
|Packet|interpreted|24.587|12.900|0.056|11.500|41|1003.0|1003.0|
|Lync|interpreted|28.579|18.827|0.105|9.258|35|1002.1|1002.1|
|NetRayChecked|interpreted|35.761|30.306|0.090|5.051|28|1002.0|1002.1|
|Warp|interpreted|36.272|0.048|22.849|12.870|28|1003.0|1003.1|
|Squash|interpreted|37.910|24.871|0.003|12.869|26|1002.0|1002.0|
|PakNet|interpreted|43.739|26.450|0.004|17.011|23|1006.0|1006.0|

### Workload: Dict

|Library|Mode|Total ms|Fire ms|Flush ms|Decode ms|FPS|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|
|**Celer**|`@native`|7.102|1.983|0.138|4.975|141|2004.7|1435.1|
|Courier|`@native`|7.305|2.139|0.136|5.069|137|1949.2|1338.4|
|QuickNet²|`@native`|7.499|2.235|0.146|5.143|133|2004.7|1434.9|
|QuickNet|`@native`|7.542|1.881|0.131|5.512|133|2004.7|1432.8|
|VoidSentryUltimate|`@native`|9.672|2.585|0.001|7.021|103|1999.7|1435.4|
|Zap|`@native`|9.854|3.732|0.133|5.939|102|2001.7|1437.5|
|**Celer**|interpreted|10.416|4.800|0.154|5.450|96|2004.7|1435.1|
|NetRayCompile|`@native`|10.442|4.360|0.148|5.941|96|1999.7|1435.4|
|QuickNet²|interpreted|10.462|3.711|0.137|6.680|96|2004.7|1434.9|
|NetRayChecked|`@native`|10.698|4.614|0.148|5.932|94|1999.7|1435.4|
|Blink|`@native`|10.723|3.983|0.143|6.385|93|2200.7|1561.3|
|BitNet|`@native`|10.730|2.673|0.142|7.884|93|2000.7|1436.2|
|QuickNet|interpreted|11.492|3.752|0.138|7.693|87|2004.7|1432.8|
|BlinkBlox|`@native`|12.997|6.249|0.140|6.620|77|1999.7|1435.4|
|Warp|`@native`|13.514|0.075|4.937|8.188|74|2000.7|1663.4|
|Squash|`@native`|14.675|5.991|0.002|8.629|68|1999.7|1435.4|
|Courier|interpreted|15.597|6.010|0.142|9.373|64|1949.2|1338.4|
|PakNet|`@native`|16.202|6.695|0.003|9.506|62|2003.7|1439.4|
|BlinkBlox|interpreted|16.754|6.254|0.143|10.464|60|1999.7|1435.4|
|VoidSentryUltimate|interpreted|17.236|6.247|0.002|11.020|58|1999.7|1435.4|
|NetRayCompile|interpreted|18.487|8.662|0.174|9.387|54|1999.7|1435.4|
|NetRayChecked|interpreted|20.158|10.278|0.173|9.738|50|1999.7|1435.4|
|Blink|interpreted|20.599|10.523|0.144|9.911|48|2200.7|1561.3|
|BitNet|interpreted|20.671|6.985|0.147|13.515|48|2000.7|1436.2|
|Zap|interpreted|22.036|11.519|0.143|10.396|45|2001.7|1437.5|
|Packet|interpreted|27.785|13.594|0.172|13.918|36|2400.7|1654.3|
|Packet|`@native`|28.310|13.726|0.180|14.327|35|2400.7|1654.3|
|PakNet|interpreted|32.582|16.508|0.003|15.985|31|2003.7|1439.4|
|Satset|`@native`|33.028|22.054|0.229|10.898|30|1999.7|1435.4|
|Warp|interpreted|36.635|0.078|16.303|20.167|27|2000.7|1663.4|
|Lync|`@native`|38.211|23.743|0.243|14.298|26|2000.7|1430.8|
|Squash|interpreted|38.280|22.382|0.003|16.071|26|1999.7|1435.4|
|Satset|interpreted|53.672|34.868|0.316|18.400|19|1999.7|1435.4|
|Lync|interpreted|75.124|48.145|0.260|26.591|13|2000.7|1430.8|
|ByteNet|interpreted|-|-|-|-|-|-|-|
|ByteNet|`@native`|-|-|-|-|-|-|-|

### Workload: Vectors

|Library|Mode|Total ms|Fire ms|Flush ms|Decode ms|FPS|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|
|**Celer**|`@native`|0.338|0.082|0.009|0.247|2960|1202.0|1066.6|
|BitNet|`@native`|1.121|0.485|0.083|0.541|892|1202.0|1066.6|
|QuickNet²|`@native`|1.477|1.189|0.011|0.261|677|1203.0|1067.6|
|NetRayCompile|`@native`|1.629|1.213|0.096|0.328|614|1202.0|1066.6|
|Courier|`@native`|1.653|1.221|0.012|0.434|605|1202.0|1066.6|
|BlinkBlox|`@native`|1.881|1.585|0.010|0.270|532|1201.0|1065.6|
|QuickNet|`@native`|1.908|1.353|0.010|0.536|524|1203.0|1067.6|
|Zap|`@native`|2.137|1.498|0.082|0.534|468|1203.0|1067.6|
|Blink|`@native`|2.199|1.744|0.077|0.356|455|1203.0|1067.6|
|VoidSentryUltimate|`@native`|2.210|1.481|0.001|0.686|452|1202.0|1066.6|
|QuickNet²|interpreted|2.309|1.273|0.011|1.007|433|1203.0|1067.6|
|Satset|`@native`|2.365|0.631|1.017|0.703|423|1202.0|1082.4|
|**Celer**|interpreted|2.381|1.296|0.012|1.058|420|1202.0|1066.6|
|NetRayChecked|`@native`|2.425|2.010|0.087|0.320|412|1202.0|1066.6|
|Courier|interpreted|2.655|1.262|0.013|1.362|377|1202.0|1066.6|
|Warp|`@native`|2.680|0.043|1.623|1.002|373|1202.0|1082.4|
|BlinkBlox|interpreted|2.835|1.613|0.011|1.212|353|1201.0|1065.6|
|NetRayCompile|interpreted|2.840|1.444|0.106|1.302|352|1202.0|1066.6|
|BitNet|interpreted|3.040|1.215|0.083|1.749|329|1202.0|1066.6|
|Squash|`@native`|3.158|1.688|0.001|1.485|317|1201.0|1065.6|
|Blink|interpreted|3.501|1.828|0.077|1.584|286|1203.0|1067.6|
|QuickNet|interpreted|3.683|1.893|0.012|1.766|272|1203.0|1067.6|
|VoidSentryUltimate|interpreted|3.779|1.849|0.001|1.916|265|1202.0|1066.6|
|PakNet|`@native`|4.327|2.201|0.002|2.098|231|1206.0|1070.6|
|ByteNet|`@native`|4.711|2.797|0.085|1.812|212|1203.0|1067.6|
|NetRayChecked|interpreted|4.974|3.585|0.103|1.276|201|1202.0|1066.6|
|Packet|interpreted|5.343|2.664|0.087|2.598|187|1203.0|1067.6|
|Packet|`@native`|5.352|2.628|0.086|2.615|187|1203.0|1067.6|
|ByteNet|interpreted|6.191|4.264|0.082|1.799|162|1203.0|1067.6|
|Zap|interpreted|6.702|4.830|0.079|1.799|149|1203.0|1067.6|
|Lync|`@native`|7.877|4.852|0.108|2.895|127|1202.1|1066.6|
|Squash|interpreted|10.237|5.968|0.001|4.251|98|1201.0|1065.6|
|PakNet|interpreted|10.525|6.002|0.002|4.493|95|1206.0|1070.6|
|Warp|interpreted|11.284|0.044|6.560|4.650|89|1202.0|1082.4|
|Satset|interpreted|13.480|2.379|6.724|4.293|74|1202.0|1082.4|
|Lync|interpreted|16.930|9.786|0.106|7.008|59|1202.1|1066.6|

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
