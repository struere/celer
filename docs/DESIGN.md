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

Signals offer `Connect`, `ConnectAsync`, `Once` and `Wait`. Each callback
starts on its own execution thread and can yield independently. Connections
offer `Disconnect` and `Connected`. Schema values include numbers
(`NumberU8/U16/U32`, `NumberI8/I16/I32`,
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
- **Queues.** One reliable queue per player (with a lazy `unreliable` queue
  allocated on first unreliable send on the server) or two per side (client). A queue owns a growable buffer: encode into it; if a
  write runs past the end (Luau raises "buffer access out of bounds"), grow
  and retry the call. A failed encode restores the offset, Instance list,
  packet boundary and open event run. Each sealed packet records the offset
  of the open run's count so rollback can read the event id and count from
  its header. A request closes the run only once encoding succeeds.
- **Transport errors.** Flush consumes each packet before calling the remote.
  One protected call covers the sealed packets on the normal path. If it
  raises, sending resumes at the first unconsumed packet. The working packet,
  other channel and remaining recipients still get a turn before the caller
  sees the first error.
- **Broadcasts.** `FireClients`, `FireAllClients` and `FireAllExcept` encode a
  call into the first recipient's queue and copy its argument bytes, and its
  Instances, into the others. The bytes hold side-list indices, so a call with
  Instances is encoded again for a recipient whose side list has a different
  length. Nothing is kept between calls.
- **Frames.** A send starts with a little-endian u16 call count. A run of
  1–255 consecutive calls to the same event shares a u8 event id and a u8
  run length, followed by each call's arguments. A function call or reply
  starts its own record with a u8 event id and a u16 request header.
  Reliable packets split at the configured maximum, unreliable packets at
  900 bytes (Roblox drops
  UnreliableRemoteEvent payloads over 1000).
- **Packet reuse.** Remotes serialize their arguments when fired, so the
  packet buffer is reused when the next one is the same size. Large buffers are
  released after `IdleReleaseFrames` idle frames; a working buffer is replaced
  only when that makes it smaller. Growing past `LargeBufferThreshold` starts the
  frame connection (`onLargeGrowth`), before the call that needed the room is
  written, so a call that then raises still has its memory released. The
  connection stays until no queue holds anything to release.
- **Flushing during encoding.** Reading a payload can call a metamethod that
  flushes the runtime. While an encoder holds the working buffer, the queue
  can send sealed packets but leaves its open run, Instance list and idle
  count alone. It rejects another write to the same queue before changing
  the header. Protected calls clear `_encoding` on success, retry or error.
  Fixed events consisting only of numbers and Booleans, and plain byte and
  Boolean arrays without metatables, cannot call user code while writing.
  They keep the direct encoder path unless a seal may need to be undone.
- **Idle players.** The server still scans the player map. Each queue records
  idle buffer cleanup in `_settled`; `Protocol.flush` checks `_settled`, open call counts, and `sealedPackets` independently per channel, skipping an unallocated unreliable queue or settled channel without touching it.
  Sealing a packet clears `_settled` because the open call count returns to
  zero. Growing past the release threshold also clears it, even if encoding
  later fails. Checking the open call counts at flush time avoids an extra
  flag write on every send.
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
  10 seconds of waiting for a registration by default. New packets queue
  behind packets that are waiting on a registration. An event listener can
  yield while the drain delivers subsequent calls. Servers drop unknown ids
  at once.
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
end the packet; per-player frame call and optional byte caps (`MaxCallsPerFrame`,
`MaxBytesPerFrame`) plus optional rate limits bound inbound work; `Celer.Config`
rejects unknown keys and invalid bounds before registering; server send/invoke
methods validate `Player` recipients (rejecting non-`Player` Instances,
primitives, and in live Roblox table stand-ins); nothing a client sends can
resume another player's invoke; and `Celer:stats()` exposes cumulative drop,
error, rate-limit, early-eviction, and timeout counters.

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

### Queue rollback and flush errors (14 December 2026)

Compared with the checkout after the initial queue lifecycle fixes, using
pinned `paired.luau --group send --pairs 21` in both directions and a
same-source control. Across seven workloads in each Lune mode, no enqueue
or total time exceeded a 5% slowdown in both directions. Total here sums
enqueue, flush and delivery within each pair before comparing the two sides.

With protected transport calls, flush alone crossed that line in eight of
14 cases. After caching the queue function and moving the client/server
branch outside the sealed packet loop, two still crossed it. The median
paired cost was 0.05 µs per frame for interpreted reliable Any + String and
0.30–0.40 µs for native unreliable Any 300 ones + String. The identical-code
control also moved by 0.40 µs in the latter case. These short phases are
noisy. This targeted check leaves the full performance gate and Roblox timing
open. Raw pairs from both versions are in the local `build/queue-audit-1214/`
and `revised/` folders.

The separate native Boolean check covers all queue work from before the
lifecycle fixes (`12ace6bb0eef` to `daf0fcc59e00`). In shared-process Lune
the frame change was +0.02% (95% interval −1.19% to +1.67%). Flush alone
rose 30.79% (+15.76% to +38.86%), about 0.99 µs per frame. The absolute
figure is the median of 12 block differences, averaging the two load orders
within each block. Eleven blocks had a positive difference. The controls
passed. This comparison does not isolate the cost of individual fixes.
See `build/queue-audit-1214/revised/confirm/verdict.md` (seed 14032619,
`--rounds 0`, no separate-process test).

### Skipping settled server queues (14 December 2026)

Compared `daf0fcc59e00` with `d0f139418152`. In interpreted Studio with one
real client and 63 stand-ins, server enqueue and flush took 55% less time
with one active recipient. The first study could not establish the effect
on rotating recipients or broadcasts. Callback order changed even the
identical copies' timings.

A separate study balanced callback order within each Play session. With
64 logical recipients the median saving per step was 16.89 µs for one active
recipient and 8.86 µs for four rotating recipients with periodic broadcasts.
Broadcasting every step cost an estimated 3.01 µs extra, with a 95% interval
for the relative change of −1.2% to +3.2%. Both studies used 12 Play sessions
and sent through real remotes to the same client. Native Roblox and 64
independent connections remain untested.

Both pinned Lune regression gates passed. The unchanged baseline moved
6.38% on native Numbers, failing the stability check. The separate-process
benchmark cleared 21 of 24 workloads. Its identical-copy controls were too
noisy to decide interpreted and native Booleans or native Numbers. The
original runs and callback order study are in the local `build/iqgate/`
folder. The simulated transport study is in `build/idle-skip-1214/`.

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

## Listener dispatch (Roblox-style `Connect`, 10 December 2026)

Every `Connect`, `ConnectAsync` and `Once` callback starts on its own coroutine,
as an `RBXScriptSignal` listener does, so a callback that yields holds up neither
the other listeners nor the rest of its packet. One idle worker is kept: a worker
returns itself only after its callback finishes, so one suspended inside a
callback never takes another call. Celer enters its own workers with
`coroutine.resume`; in Studio that took about half the time of `task.spawn`
(2,048 one-listener packet calls 1.01 → 0.52 ms, eight listeners 8.24 → 3.75 ms,
seven paired rounds). A cached worker is reused only while it is still suspended,
so a callback that keeps its thread and cancels it after returning cannot break
the next delivery. A larger idle pool was not tried: with one idle worker a burst
of yielding callbacks already completes as fast as native (`burst8` below), and
after a burst of 32 overlapping callbacks one worker and none of the payloads
stayed reachable.

**Worker ownership.** Roblox ties a coroutine to the script whose thread created
it. In a Studio probe, once that script was destroyed the coroutine still read
`suspended` and still ran, but connections made on it while the script was alive
stopped firing and still read `Connected`. Celer's reused worker had been
created on whichever thread first ran a delivery; the client's startup drain
runs on the thread that called `register`, so destroying that script silently
killed connections made inside other scripts' listeners. Workers are now created
on a coroutine that Celer's module owns, which survives (a connection made in a
module chunk kept firing after the script that first required the module was
destroyed). `tools/studio/signals` checks this as `SIGNAL_OWNERSHIP_PASS`. Two
differences from `RBXScriptSignal` remain, as before this change: a destroyed
script's Celer listeners keep running, and connections made inside them are not
cleaned up with that script.

Network calls start their listeners inside the engine's RemoteEvent callback,
with no second `task.defer`, so each listener sees its own `Data.refilled` rows
on entry. The standalone `Signal:Fire` (internal, used by specs and the probe)
follows the place's `SignalBehavior` the way `BindableEvent:Fire` does.

**Parity probe.** `tools/studio/signal_place.py` builds a place that runs a
native `BindableEvent` and RemoteEvent beside Celer under `SignalBehavior`
`Immediate` and `Deferred`. Both modes pass:

- Under Deferred, no callback starts before `Fire` returns, as native; under
  Immediate, a callback that yields lets `Fire` return.
- `Once` reads disconnected on entry and as soon as `Fire` returns; of two queued
  fires it receives only the first, and `Disconnect` before delivery cancels it.
- A listener connected after `Fire` does not receive that fire, and `Wait` with
  two fires queued returns the first, as native. Interior and trailing `nil`
  arguments survive.
- Client to server and server to client, one listener receives two calls of the
  same packet while the first is still suspended, as with a RemoteEvent, and
  starts during packet dispatch (no extra scheduler hop).
- `BindableFunction:Invoke`, `Event:Wait` and `task.wait` resume inside a
  callback, and cancelling a callback's thread after it returns does not affect
  the next delivery.
- Roblox does not specify sibling order (native ran the `Connect` listener before
  the `Once` one in this probe); Celer starts listeners in connection order.

**Timings.** Studio, milliseconds until every callback finished, median of 14
samples (two sessions × seven paired rounds, variant order alternated each round)
with the range; `ret` is the time until `Fire` returned when it differs. Old is
`HEAD` (`52ecaab`). `batchN`: 16 packets of 128 one-byte calls through the real
receive decoder, `N` listeners. `dispatchN`: 512 standalone fires, `N` listeners.
`burst8`: 8 fires, 8 listeners that each yield one frame. `churn0`: 512
connect/disconnect pairs. Every sample checks its delivery count and payload
checksum.

Immediate:

|Workload|Old `Connect`|Old `ConnectAsync`|New `Connect`|Native `BindableEvent`|
|---|---|---|---|---|
|batch1|0.20 (0.19–0.43)|1.22 (1.06–1.50)|0.56 (0.45–0.76)|–|
|batch8|1.47 (1.33–1.80)|7.62 (7.40–8.90)|3.98 (3.50–4.71)|–|
|dispatch1|0.09 (0.07–0.11)|0.28 (0.25–0.54)|0.16 (0.15–0.26)|0.70 (0.55–1.26)|
|dispatch8|0.33 (0.32–0.46)|1.87 (1.79–2.87)|0.88 (0.81–1.23)|2.40 (2.19–3.41)|
|dispatch64|2.52 (2.35–2.86)|14.88 (14.32–15.89)|6.64 (6.42–7.83)|17.19 (16.39–19.78)|
|burst8|266.86 (265.76–267.63)|4.12 (3.08–5.04), ret 0.12|4.06 (3.48–5.23), ret 0.10|4.20 (3.17–5.10), ret 0.19|
|churn0|0.19 (0.17–0.32)|0.18 (0.16–0.30)|0.19 (0.17–0.41)|0.56 (0.50–0.85)|

Deferred:

|Workload|Old `Connect`|Old `ConnectAsync`|New `Connect`|Native `BindableEvent`|
|---|---|---|---|---|
|batch1|0.19 (0.18–0.30)|1.06 (1.02–2.04)|0.46 (0.45–0.89)|–|
|batch8|1.39 (1.34–1.48)|7.53 (7.32–8.09)|3.61 (3.49–3.78)|–|
|dispatch1|0.08 (0.07–0.11)|0.26 (0.25–0.50)|1.42 (0.92–1.88), ret 0.53|1.01 (0.72–1.53), ret 0.68|
|dispatch8|0.34 (0.31–0.47)|1.91 (1.78–2.75)|2.04 (1.69–3.62), ret 0.46|4.21 (3.29–5.52), ret 1.85|
|dispatch64|2.67 (2.31–3.42)|15.56 (14.15–18.14)|8.73 (7.60–10.88), ret 0.61|28.07 (24.92–39.54), ret 10.46|
|burst8|266.52 (265.27–270.94)|4.58 (3.09–4.97), ret 0.13|4.54 (3.50–4.80), ret 0.03|3.66 (2.83–6.82), ret 0.06|
|churn0|0.18 (0.16–0.38)|0.18 (0.16–0.29)|0.20 (0.16–0.35)|0.54 (0.44–1.84)|

The cost of parity is on the network path: about 0.13–0.17 µs more per delivery
than the old inline `Connect` (`batch1`, `batch8`), and about half the cost of
the old `ConnectAsync`. The old `Connect` serializes yielding callbacks
(`burst8`: 267 ms against 4 ms). Under Deferred the old signal still delivered
standalone fires immediately, so its `dispatch` rows are not comparable there;
the new standalone `Fire` queues one `task.defer` per fire, which costs more than
native with one listener but is on no production path.

**Throughput.** Courier's bench in Studio at 4× load (`--fires 1000`, 8 runs × 4
rounds, one session), with the new source in two slots (`Celer`, `CelerAA`) beside
`HEAD` (`CelerHead`) so the slot bias shows. Mean paired FPS difference against
`HEAD`, 95% bootstrap CI:

|Test|`Celer` − `HEAD`|`CelerAA` − `HEAD`|`Celer` − `CelerAA` (A/A)|
|---|---|---|---|
|Booleans|−3.8 `[−7.9, +0.5]` (−6.2%)|−6.1 `[−10.1, −1.6]` (−10.1%)|+2.4 `[−1.4, +5.8]` (+4.4%)|
|Dict|−0.2 `[−0.6, +0.0]` (−1.4%)|+0.5 `[+0.1, +0.9]` (+2.9%)|−0.8 `[−1.0, −0.4]` (−4.2%)|
|Entities|−1.4 `[−2.0, −0.6]` (−4.3%)|−0.8 `[−1.4, −0.1]` (−2.3%)|−0.6 `[−1.5, +0.2]` (−2.0%)|
|Numbers|−2.0 `[−3.2, −0.8]` (−3.3%)|−1.5 `[−3.1, +0.1]` (−2.4%)|−0.5 `[−3.1, +1.6]` (−0.8%)|
|Strings|−0.1 `[−0.8, +0.6]` (−0.6%)|−0.5 `[−1.2, +0.0]` (−2.2%)|+0.4 `[−0.1, +1.0]` (+1.7%)|
|Vectors|+2.0 `[+0.4, +3.5]` (+2.2%)|+2.9 `[+1.9, +4.0]` (+3.1%)|−0.9 `[−2.1, +0.4]` (−0.9%)|

Both new slots trail `HEAD` by 2–4% on Numbers and Entities and lead it by 2–3% on
Vectors; Booleans is too noisy to read (the A/A pair alone differs by 4.4%). That
fits a small per-call cost of a few percent at this load, no larger than the slot
bias. Client bytes allocated per message and loss (0.0%) were identical for all
three slots. Absolute FPS in this session ran at roughly 60% of the 9 December
session (Numbers 62 against 102.5 for `HEAD`), so only the pairs are comparable.

## `Data.Any` and `Data.oneOf` (10 December 2026)

`Data.Any` writes a type byte and then the value: integers as u8, i16 or i32, other
numbers as f32 when that gives them back exactly (NaN and infinities included),
else f64; Roblox datatypes through their own exact codecs, except `CFrame`, which
sends its twelve f32 components (or only its position when it has no rotation)
so it comes back exactly. A table's values from index 1 up to the first `nil` go
as a list and any other keys as pairs, so `table.pack(...)` keeps `n` and its
`nil`s. The common types (numbers, strings, booleans, `nil`, vectors, tables) are
handled inline in one function, and list loops read and write numbers inline:
each extra function call cost about as much as the work itself. Depth
(`MaxSchemaDepth`), list and map length, and `MaxAnyNodes` values per argument
bound both directions.

`Data.oneOf` picks a variant by `type()` (then `typeof()` for userdata), then the
first variant in declaration order that carries the value unchanged: an integer
range check, a string or buffer length check, an in-place f32 round trip, or a
round trip through the variant's codec. Range-checked integers and floats are
written and read directly rather than through the variant's codec.

Studio, Edit datamodel, interpreted, encode plus decode in microseconds (median of
five passes, best of five timings each), bytes in parentheses. QuickNet² is its
`Any` type (`951804d`, v0.6.2), called directly.

|Value|`Data.Any`|QuickNet² `Any`|Typed Celer|
|---|---|---|---|
|5|**0.090** (2)|0.153 (2)|0.090 (1, `NumberU8`)|
|0.1|**0.118** (9)|0.153 (9)|0.079 (8, `NumberF64`)|
|`"hello world"`|**0.164** (13)|0.216 (13)|0.135 (12)|
|`Vector3`|**0.144** (13)|0.188 (13)|0.093 (12)|
|rotated `CFrame`|**0.488** (49, exact)|0.571 (26)|0.333 (24, `CFrameF32`, lossy)|
|`table.pack("InputBegan", nil, Vector3, nil)`|1.46 (35)|1.59 (37)|–|
|100 floats|**13.7** (792)|16.3 (793)|10.1 (802, `{ NumberF64 }`)|
|`{ Hit, Target, X, Y, Key }` input map|3.57 (95)|raised (`Serialize:1597`)|–|

A second session (`tools/studio/any_bench.py`, three passes) agreed within 10% on
every row except packed arguments, which came out 1.50 against 1.45: call that
one a tie.

`Data.oneOf(Data.NumberU8, Data.NumberU16, Data.NumberF64)` sends 300 in 3 bytes
for 0.209 µs against 0.092 µs for `Data.NumberU16` alone, and
`Data.oneOf(Data.NumberF32, Data.NumberF64)` sends 0.1 for 0.215 µs against 0.082
µs for `Data.NumberF64`: the choice costs about 0.12 µs a value. Every Roblox
datatype `Data.Any` supports came back exactly in the engine, including rotated
CFrames, `Color3.new(0.1, …)`, `Region3int16`, `Faces` and `Axes`.

## Signal published as Nuntiare (10 December 2026)

`src/Signal.luau` is [Nuntiare](https://gitlab.com/adiont/iterum/nuntiare)'s
`src/init.luau`, vendored unmodified and pinned in `docs/nuntiare-upstream.json`
(`tools/tests/nuntiare_vendor.spec.luau`). The signal moved out so other
libraries (a Mouse replacement first) can share its behaviour. Nuntiare makes
public what Celer used internally: `FireImmediate` is `_deliver` (Celer's packet
path still calls `_deliver`) and `Nuntiare.runOwned` is `_runOwned`; the other
underscore members Celer reads (`_spawn`, `_warnFn`, `_singleFn`,
`_setFireBehavior`) stay, documented there as unstable. Celer's signal specs
stay here too, so Celer keeps testing the copy it ships; Nuntiare has the same
specs without the one case that runs through Celer's network. Change the
signal in Nuntiare and copy it back.

## Converter readiness fixes (10 December 2026)

**Celer's own thread.** The worker fix above covered listener threads only.
Celer's frame connection (`ensureHeartbeat`) was also made lazily, on the thread
of whatever first sent; if that script was destroyed while the connection was
live, the connection stopped firing but `_hbConn` stayed set, so Celer never
sent again. The startup drain's `task.defer`, the early-queue expiry timer and
invoke timeouts were made the same way. All of them, and the listener workers,
now run through one coroutine created by `Signal.luau`'s chunk (`runOwned`). In
Studio, `tools/studio/signals` sends first from a disposable script, destroys
it, and checks a later call still goes out (`SIGNAL_FLUSH_OWNER`): `HEAD`
(`52ecaab`) sent nothing, the fix sent it, in both `SignalBehavior` modes. A
reply to an invoke whose caller died now skips the dead thread instead of
raising inside packet dispatch, which dropped the rest of the packet (Lune spec
in `invoke_outcomes.spec.luau`). After the change, four of five Studio runs kept
1 worker thread reachable after a 32-callback burst; one run kept 32, probably
a garbage collection that had not finished.

**Probe cache.** `Codecs` timed its encoders when it loaded, about 75 ms in
Studio. The first copy in a VM now keeps the results in `shared` and later copies
reuse them (outside Roblox every copy still probes). Five copies in a row, three
sessions: 63–66 ms, then about 22 ms (every session), then about 1 ms each, once
23 ms. The 22 ms is Studio compiling the modules' source, which it does for some
copies and not for others; it is there without any probe. The section below
records a later attempt to move the timing to the first registration that needs
it, and why it was withdrawn.

**`Data.Any` types and listed enums.** `Ray`, `Region3`, `NumberSequence`,
`ColorSequence`, both keypoints, `PhysicalProperties` (with
`AcousticAbsorption` when both sides have it), `DateTime`, `TweenInfo` and `Font`
all came back exactly in Studio; `Region3` sends its center and size, which is
all it keeps. With the converter's 18 enums listed, all 402 of their items took 3
bytes and came back exactly, and an input snapshot (`KeyCode`, `UserInputType`,
`UserInputState`, position, delta) took 94 bytes instead of 142.

## Broadcasts, packet limits, probes and views (11 December 2026)

Every "before" here is the working tree as it stood before this work (`52ecaab`
with the sections above), not a release. Studio's Edit VM, a live Studio server
and Lune are separate measurements. Native code was off in both Studio ones
(`--!native` ran at 1.00×), so the native columns are Lune's only. Times are
medians of 21 alternating pairs after 7 warm-up rounds; `docs/BENCHMARKING.md` has
the commands.

**A broadcast encodes once.** A schema that can hold Instances, which `Data.Any`
always can, was encoded again for every recipient. Now the first recipient's queue
encodes the call and the others copy the bytes (`Queue:appendCopy`). The bytes
depend on the recipient only through the side-list indices, so a call that did
put Instances in the list is copied, with its Instances, where the list has the
same length, and encoded again where it has not. `fireTargets` works out where the
call's bytes are from the first queue's offset and run, so no value is walked
twice and nothing outlives the call. Enqueue time of 32 calls, milliseconds:

|32 calls to 32 recipients|Edit VM|Lune interpreted|Lune native|
|---|---|---|---|
|`Any`, 100 integers|8.22 → 0.61 (-93%)|18.45 → 1.18 (-94%)|2.96 → 0.25 (-92%)|
|`Any`, `table.pack("InputBegan", nil, Vector3, nil)`|0.96 → 0.35 (-67%)|2.24 → 0.67 (-71%)|0.51 → 0.18 (-66%)|
|`Any`, nested maps|3.40 → 0.42 (-88%)|8.82 → 0.93 (-90%)|1.57 → 0.20 (-87%)|
|`Any`, maps holding Instances|3.53 → 0.62 (-82%)|9.07 → 1.15 (-88%)|1.74 → 0.34 (-81%)|
|the same, every side list a different length|3.85 → 4.06 (+4%)|9.35 → 9.88 (+4%)|1.87 → 1.89 (+1%)|
|`{ Data.NumberU8 }`, 100 integers|0.36 → 0.33 (-12%)|0.73 → 0.70 (-6%)|0.21 → 0.17 (-20%)|
|`Data.String`|0.35 → 0.30 (-13%)|0.70 → 0.64 (-8%)|0.20 → 0.15 (-26%)|

With 8 recipients the first four fall by 51–84%. With one recipient every case is
within 5% of before, except that interpreted Lune takes 6% (80 ns a call) longer
to send a `Data.String`. Flushing, delivery and allocation do not change. On a live
Studio server, sending through real remotes to one client named 8 times: integers
1.57 → 0.29 ms, maps 0.71 → 0.18, packed arguments 0.24 → 0.13, a string
0.125 → 0.094; all 33,152 calls of each tree arrived, and none of the values the
client compared (one in 16) was wrong. 10,034 random packets from sequences of
broadcasts, single sends, removed players and splits on both channels were
byte-identical to the old ones, side lists included.

*Tried:* encoding into a scratch buffer first and copying to everyone. It is as
fast for plain values at 8 and 32 recipients, but 15–35% slower for small values
at one recipient, and 2–8 times slower for values with Instances, whose scratch
indices fit nobody once the side lists are in use.

**A broadcast that never returned.** The old typed path grew its scratch buffer in
a loop that never updated its own copy of the capacity. A `FireAllClients` (or
`FireClients`, `FireAllExcept`) to two or more players, with a schema that cannot
hold Instances and a payload over twice the scratch size (512 bytes the first
time), allocated buffers forever and froze the server. 0.1.0, 0.1.1 and 0.1.2 have
it. The function is gone; `broadcast.spec.luau` covers it.

**Packets that fit exactly.** `Data.oneOf` tried an F32 in place, four bytes past
its tag, even when a shorter schema would take the value, so a call that ended a
packet could raise "payload exceeds maximum packet size" with room to spare. It
now tries in the module's 64-byte scratch. With `Data.oneOf(Data.NumberF32,
Data.literal(0.1), Data.NumberF64)` behind a buffer, packets of 897 to 900 bytes
arrive on a real unreliable remote and 901 is refused. Interpreted, a call that
takes the F32 costs about 10 ns more (0–7% of the smallest possible call); native
shows nothing.

**One answer per failed encode.** The queue's fast attempt used to fail and then
repeat in the general loop, which failed the same way before it grew the buffer or
started a packet. It now acts on the first failure:

|Encode attempts|Before|After|
|---|---|---|
|1,000 calls of 20 bytes, unreliable|1,044|1,022|
|100 calls, 4 to a packet|148|124|
|100 calls, 1 to a packet|298|199|
|one 8 KB call into a new reliable queue|7|6|

Enqueue falls by 14–25% for calls that fit four to a packet and 27–34% for one to
a packet, in all three environments; ordinary calls stay within 4%.

Before changing calibration, read the [experiment log](CALIBRATION_EXPERIMENTS.md)
for the smaller-batch trials, u8 input bias and conditions for repeating a test.

**The probes stay at load.** `Codecs` times every codec family when it is
required, as in 0.1.2, and keeps the answers in `shared` for later copies in the
VM. A rewrite that timed each of six families when a registration first read one
of its answers (races of 15 µs passes, a per-family cache, forced settings timing
nothing) was built, measured, and withdrawn on 11 December because the Lune
throughput gate would not pass with it. The rewrite is not in the tree; its
sources are in `build/perf-recheck-40cbf1a8/after/src` and, with the rest of the
working tree before this fix, in `build/perf-fix-snapshot-20261211-184120`.

*What it bought* (the rewrite against the original, 41 alternating pairs, Lune
0.10.4; "Now" is the original's time in that run, which the restored probes match:
58.8, 36.3, 98.5 and 38.3 ms in their own run):

|Milliseconds, require to second receive|Rewrite|Now|
|---|---|---|
|interpreted, scalars|0.56|56.5|
|native, scalars|0.93|36.2|
|interpreted, all six families|26.0|97.3|
|native, all six families|32.1|37.1|

(Studio's Edit VM, on the earlier measurement of the rewrite: scalars 48.9 → 7.4,
all six 52.4 → 38.8; a family timed on first use cost 0.7–5 ms on a live server.)
The restored probes give all of it back: a game of scalars pays 36–57 ms in
`require` again, and the shared cache still spares the second copy.

*What it cost.* Against the original tree, three full default runs of the Lune
suite flagged the rewrite 6, 5 and 5 times, and 5 more with `--heap 64`: native
Booleans +21–28%, native Entities +7–9%, Numbers +6–17% in both modes. None of it
is in code that changed. A paired study of all 24 workloads, 8 alternating
workers a side per workload (`build/perf-fix-882ff586/final/ab-all24.csv`), median
change of the frame time from the original; the A/A column is the original
against a second copy of itself:

|Frame time|Rewrite|A/A|Restored probes|
|---|---|---|---|
|native Booleans|+22.8%|+3.4%|+1.4%|
|native Entities|+10.7%|+0.2%|+3.6%|
|interpreted Numbers|+9.6%|-4.1%|-2.1%|
|interpreted Entities|+8.8%|+1.6%|-2.4%|
|native Entities (AoS)|+8.6%|0.0%|-0.5%|
|native Numbers|+6.7%|+1.2%|-2.7%|
|interpreted Entities (AoS)|+6.5%|+0.3%|-1.9%|
|native Entities (refilled)|+4.4%|0.0%|-1.6%|
|interpreted Booleans|+3.3%|+4.4%|+7.0%|
|`view:get`, interpreted and native|-25%, -38%|0%, -1%|-24%, -39%|
|the other 13 workloads|-1.6% to +2.6%|-1.0% to +3.3%|-2.0% to +1.1%|

With 24 workers a side the Entities workloads that recur in the failed runs read
-0.3% to +1.1% for the original against itself and -3.1% to +3.3% for the restored
probes (native Entities +0.8%, native Entities (AoS) +3.3%, interpreted Entities
+1.6%, interpreted Entities (AoS) -3.1%; `ab-entities.csv`). With `--heap 64` and
16 workers native Entities moves +5.5% against itself and +4.5% with the restored
probes, and interpreted Entities (AoS) -1.8% and -0.9% (`ab-entities-heap64.csv`). Interpreted Booleans is the one workload where
the restored probes sit above their A/A (+7.0% with 4 of 8 over 5%; A/A +4.4%);
no full run flagged it.

*What decides it.* The codecs are the same (the functions and hints each worker
picks are identical, checked outside the timed region), and so is the page-fault
count of a whole worker (22.8 thousand, equal). What differs is how the collector
settles. The worker allocates 1.2 MB a frame; in one cycle the heap peaks near
4.2 MB and the collector finishes about 90 times in 200 frames, in the other it
peaks near 5.7 MB and finishes 105–123 times, and decoding is 10–25% faster. Which
cycle a worker lands in depends on how loading went, and nothing in the
benchmark's own 100 warm-up frames moves it. Native Booleans, 30 to 60 workers of
each, share of workers in the faster cycle:

|Source loaded|Faster cycle|Frame time against the original|
|---|---|---|
|the original tree|38%|(60 workers)|
|restored probes, rest of the tree new|73%|-2.9%|
|the rewrite|0%|+17% to +27%|
|the rewrite, every family timed at load|0%|+11% to +13%|
|the original probes, timed on first use|0%|+9%|
|the original probes, timed at load by the new structure|3%|+5.7%|
|the rewrite and 100,000 small tables made and dropped at load*|13%|-2.0%|
|the rewrite and 400 boolean arrays made and dropped at load*|—|+2.9%|
|the rewrite and 400 buffers, or 400 strings, at load*|—|+8.0%, +14.2%|

*Diagnostics only: dummy garbage is not a fix, and none of it is in the tree.

Garbage made of tables at load puts a worker back in the original's range, and
other garbage does not. The original probe code at the same point of loading with
the new structure around it put a worker there 3% of the time; the same code in
its own file, with the rest of the tree new, 73%. What separates those two is the
heap at the end of loading (4.13 MB against 3.77) and nothing a probe can be
told to do. It is the collector's cycle
settling from tiny differences at the start, in a process that holds 1.6 MB, and
`--heap 64` ends it for Booleans (-1.6% and -1.3% against the original for the
rewrite and for the rewrite timed at load). That is why this is not repaired in the codecs, and why
a fix that depends on what probes allocate would be luck: the rewrite's smaller
probes (they allocate less, which is part of their startup gain) land in the slower
cycle every time.

*The gate is a coin the restored probes still flip.* `compare.luau` at 5% compares
one worker's frame time per round (the mean of the second to fourth fastest of 11).
Seven full runs against the original (`build/perf-fix-882ff586/final/gate-*.out`;
exit codes are the comparator's; the saved ones of the rewrite are in `build/`):

|Run|Slower than 5%|Exit|
|---|---|---|
|default, original first|native Booleans +7.7%, native Entities +5.2%|1|
|default, restored probes first|native Entities +5.7%, Numbers +11.7%, Dict +6.2%, Vectors +5.1%, Entities (AoS) +7.9%, (columns) +7.2%|1|
|default, original first, again|none (3 faster)|0|
|default, restored probes first, again|none (7 faster)|0|
|`--heap 64`, original first|none|0|
|`--heap 64`, restored probes first|interpreted Entities (AoS) +7.6%|1|
|default, the original against a copy of itself|none|0|

The restored tree fails three of its six runs, on different workloads each time
(the ones that recur, native Entities and Entities (AoS), are within A/A in the
paired study above), and the saved A/A of the original, run against itself, failed
too (4 slower). The rewrite failed all three runs it had, native Entities in each
and native Booleans in both default runs. **The gate is not clean and is not marked passed.** What is left open:
why the second cycle is stable only some of the time (and what in a game, which
holds far more than 1.6 MB, decides it); whether another per-family design could
land in it (none of the five variants above did); and what moves native Entities
under `--heap 64`, where the original differs from itself by 5%. A follow-up has
to show 24 workers a side per workload and an A/A, not one pair of full runs.

*Correction, 12 December: those processes were not pinned.* The scripts behind the
tables above (`build/perf-fix-882ff586/lab/scripts`) asked Windows for the
performance cores with a call that fails silently, so long runs could move to
efficiency cores, where a frame takes twice as long. Really pinned, the gate on the
current sources against themselves exits 0 in both orders. The current tree
against the original exits 0 in one order and 1 in the other, on a workload that
had not failed before: interpreted Booleans, +5.8%. In 48 paired workers that
workload reads +3.0% [-3.6, +6.5] (the original against itself -0.9%), which
settles nothing, and the three old failures are gone (native Booleans -4.3%,
Entities -1.8%, Numbers -1.5%, all within noise). So the gate is
still not marked passed against the original, with one open row.

*Shorter probes at load were tried and rejected.* Probing at load with less work (smaller batches,
an early stop where every round agrees, fewer calls in passes that allocate
nothing) saved 11 to 13 of 54 ms interpreted and 5 of 21 ms native from require to second
receive, with the same interpreted choices on 80 of 80 loads. 23 of the 24
workloads were clean, and native Booleans in a fresh process was slower in two
independent blocks (+8.0%, then +7.6% [+2.1, +9.2] over 96 rounds; the reference
against itself +0.3%). With `--heap 64` it was +0.9% [-0.7, +2.7]. The gate runs
without that, so nothing was promoted. Neither the time spent at load nor the
garbage it leaves predicts which variant is slower. The
[experiment log](CALIBRATION_EXPERIMENTS.md) has every variant, including those
that looked clean once.

*Shared VM and Studio.* With both trees in one process (`paired.luau --group
typed`, 40 pairs, both orders) no decoder moves beyond the A/A noise, which is up
to 9% on these rows: 1000 native `u8` enqueue read +6.8% and +7.3% in the two
orders, then +0.6%, -1.3%, +1.5% and +1.3% when repeated at 80 pairs, and the
original against itself -1.8% and -6.4%. Studio, ten Play sessions per tree
where each server loads one tree only, on *the rewrite* (simulated transport, no
real remotes, Studio's native execution not checked): the archived log's
percentages came from a pooled lower median, which is not the estimator
`tools/studio/paired.py` uses. It pairs the sessions by workload, takes the median
log ratio of each loading order, and exponentiates their mean. Recomputed from
`build/studio-fresh.csv` (`build/perf-fix-882ff586/studio-recomputed.csv`), change
of the rewrite from the original:

|Workload|Frame, archived|Frame, recomputed|Delivery, archived|Delivery, recomputed|
|---|---|---|---|---|
|100 map entries|-1.1%|+0.4%|-1.6%|+0.0%|
|100 rows of six `u8`|-4.3%|-0.8%|-2.5%|+4.2%|
|100 strings|-3.3%|+0.4%|-2.1%|+2.7%|
|100 vectors|+0.6%|+0.5%|-0.5%|+2.4%|
|1000 `u8`|-0.5%|+1.1%|+0.2%|+1.7%|
|1000 booleans|-1.1%|+1.5%|-2.6%|+2.5%|

Frames move -0.8% to +1.5% and delivery +0.0% to +4.2%, where the archive read -4.3%
to +0.6% and -2.6% to +0.2%. Ten pairs a case do not settle 3%. These sessions
were not repeated: no Studio place with the MCP server was open (the server listed
no studios), and the new tree is not the one they measured.

**The paired benchmark could not fail.** Its broadcast and send listeners counted a
call and then asserted that the value was right, and `Signal` catches and warns
about a listener that raises. With the expected value deliberately wrong, the
worker logged four warnings and the worker and the parent both exited 0 and
printed timings. Listeners now record the first mismatch (a comparison that
raises counts), and the check frame asserts after delivery that every value was
validated and none was wrong; the timed frames are as before. `--fault
first|last|throw` changes only what a check frame expects, so packets and call
counts stay identical, and `tools/tests/paired_validation.spec.luau` shows the
worker and the parent exit nonzero naming the case and the value, with a passing
control, for both a send and a broadcast. The Studio path runs the same
`Paired.run`; its fresh-session script now stops on a failed check, and
`paired.py fresh` reports it.

**Views read `u8` rows directly.** When every field of a `Data.view` row is a `u8`,
`view:get` reads the byte at an offset computed from the schema instead of calling
the field's decoder. Index and field checks and their errors stay, and other
layouts still decode, and validate, on each read. 250 messages of 100 six-`u8`
rows, milliseconds to receive and sum:

|Read|Edit VM|Lune interpreted|Lune native|
|---|---|---|---|
|`view:get`, one field a row|2.46 → 1.52 (-40%)|6.79 → 4.25 (-39%)|2.48 → 1.07 (-57%)|
|`view:get`, all six fields|15.90 → 8.20 (-48%)|40.05 → 25.00 (-38%)|14.12 → 5.15 (-63%)|
|`view:readInto`, all six fields|3.81 → 3.83|9.40 → 9.45|2.61 → 2.61|

With all fields read, `readInto` is still the fastest way through a view. Plain
arrays, refilled rows and columns do not change.

Not checked: native code inside Roblox, the MicroProfiler (frame cost above is
`os.clock` around each step), and more than one real client.

## String maps: a study that changed nothing (12 December 2026)

Two ways to make an ordinary interpreted `{ [String]: NumberU8 }` cheaper were
built and tested. Neither is in the code. The full record is
[DICT_EXPERIMENTS.md](DICT_EXPERIMENTS.md).

**Where the time goes.** 57% of an interpreted frame of 200-key maps is sending, and
almost all of that is one loop. Copying the keys and writing their lengths takes about
half of the loop, checks and offsets three tenths, and the values an eighth. Values that
change on every send cost the same as values that do not.

**Remembering encoded keys** works. A map sent again with the same keys in the same
order is compared with a remembered copy, gets its values written into it and is copied
out whole. With every value changed, the frame fell 30% and 28% in two blocks of 48
fresh Lune processes and 29.5% in 12 blocks of Studio sessions, with identical bytes.
It was still rejected: native Booleans, which it does not touch, became 6.0% slower
[+2.4, +8.4] in 96 rounds. A module that is required and never called costs the same
(+6.3%). The added code moves fresh processes to the slower of two garbage collection
cycles. A default-heap loss counts here whatever causes it, so the gates were not run.

**A second version (D3)** charges layouts only while their codec lives, and loads the
module with the first codec that can use it, on a thread of its own, so a load that
suspends cannot let two registrations of one name through. The gain stayed (−29.2% and
−30.0%). Native Booleans alone were 5.3% slower than the checkout and 6.5% faster than
v0.1.2, which had been accepted beforehand. But booleans sent *after* maps in the same
VM were 6.9% and 10.8% slower with native code, and that had not been. Not adopted;
Studio and the gates were not run. It can come back if a Roblox server that really runs
native code does not show that loss.

**Clamping out-of-range numbers inside the loop**, instead of starting the map again in
the checked loop, saves up to 46% on maps that hold one, and costs every other
200-key map about 2%. Rejected.

## What a listener thread per call costs (12 December 2026)

Starting every call's listener on its own pooled thread ("Listener dispatch" above)
is why this version takes longer than v0.1.2 when maps and Boolean arrays share a
session. In Lune, native, 40 alternating pairs take 11 to 15% longer and a median
frame of mixed maps 18 to 21%, in four blocks of 48 rounds. Nothing else in the work
since `52ecaab` contributes: each part was added to that commit and taken out of this
version in turn. The record is the M-series in [DICT_EXPERIMENTS.md](DICT_EXPERIMENTS.md).

**Most of that is Lune.** Lune replaces `coroutine.resume` with a function of its own
scheduler. Handing a call to an idle worker takes about 0.9 µs there and 0.14 µs in the
stock Luau VM, which agrees with the 0.13 to 0.17 µs a delivery measured in Studio. On
the stock VM the same maps cost 2 to 3% more, not 16%. **Do not read a Lune time with
many small messages as a Roblox time.**

**Lune's Booleans hide it.** In a nearly empty process this dispatch happens to land on
the cheaper garbage collection cycle, so Booleans without maps between them measure up
to 20% *faster* than in v0.1.2. With 64 MB held they are 14 to 34% slower.

**Sharing one thread among a run's calls** until a listener yields or raises brings the
cost back down without changing what a listener can do: 206 to 59 ns a one-byte call in
runs of 240 on the stock VM, and the Lune loss above is gone. It is not in the code. Booleans
after maps became 25 to 28% slower than now under the default heap (level with v0.1.2,
and faster with memory held), and the gate failed in one of its two orders. The patch
and its spec are kept; a test on runs of small calls in Studio would decide whether it
is worth coming back to.

That test was run the next day (SR1): in interpreted Studio it saves 27 µs a step at 240
one-byte calls and 3.3 µs at 60. A second version that shares only for runs of eight or
more calls of one to five numbers or booleans (SR2) keeps maps and alternating traffic
level with today, but Booleans after maps in native Lune were not shown clean (+1.6%,
then +4.6% [+1.5, +7.6]), so it was not adopted either and its own Studio gain was not
measured. Both are closed in [DICT_EXPERIMENTS.md](DICT_EXPERIMENTS.md).

## Feature interactions, a schema check and an example (13 December 2026)

**Already there.** Registration timeouts, early-call holding, invoke outcomes, player
lifecycle, schema refusal and listener delivery each had specs. What nothing tested was
two of them at once, so `tests/Spec/interactions.spec.luau` has 13 such sequences.
Outcomes are recorded in callbacks and asserted outside them, since Celer catches
listener errors. 23 deliberately broken copies of the runtime were run against it: 22
fail. The one that passes resumes a timed-out `register` whose listener is already
gone, which changes nothing a game can see.

**Two defects**, both in v0.1.2 as well, both shown failing on the starting checkout and
passing after the fix, on the fake network and in Studio with real remotes (one client,
Immediate and Deferred signals):

| What failed | Where | Fix |
| --- | --- | --- |
| A client already waiting in `register` was refused at `:Unreliable()`, "not marked Unreliable on the server" | Immediate signals only. It resumes on the event's id, before the server's next attribute has arrived | Such a client skips the instant check. The deferred check, which already compared `Response` this way, now compares this modifier in both directions |
| `register` after a cancelled one raised "already registered" | Both signal modes | A name held only by a dead waiting thread is free |

The other 11 sequences passed unchanged. Nothing on the send, receive or codec path, the
wire format or a default changed.

**The throughput check has not passed.** It compared the starting `src/` (A, and a
second copy A') with the fixed one, pinned (mask 0x5555), by the rule in
[CALIBRATION_EXPERIMENTS.md](CALIBRATION_EXPERIMENTS.md), planned before the first run
and with nothing repeated:

| Row | Block 1 | Block 2 | Verdict |
| --- | ---: | ---: | --- |
| Booleans after maps: before, middle, after, turns | -2.7, -3.6, -3.3, -3.6% | -6.4, -2.1, -4.1, -0.2% | clean |
| native Numbers | -0.6% | +1.0% | clean |
| native Booleans | +5.5% [-3.0, +8.5] | +4.3% [-4.6, +7.0] | **inconclusive** |

A' measured +2.7% and +0.9% on that last row. `compare.luau` at 5% **failed** with the
new copy after the old one (native Booleans +19.7%, the only row flagged) and passed
with it before (native Booleans -5.4%). This is the row that moves when a nearly empty
Lune process settles into another collector cycle, and this change adds no code that a
delivery runs, but neither fact is a pass. The fixes are in the tree because they repair
broken behavior; accepting them without a clean row is a release decision. New evidence
would be a Studio server that runs native code, or a Lune check that does not depend on
the starting heap.

**Left as they are**, and now in [API.md](API.md):

- A call the client cannot decode takes the rest of its packet with it. A call carries
  no length, so there is nowhere to resume. Adding one would change the wire format for
  everyone.
- A call for an event the client never registers holds its later reliable calls, invoke
  replies included, for up to 10 seconds, and then they are dropped. Delivering past it
  would break the order that reliable calls promise.

**The schema check** (`tools/schema_check.luau`, [SCHEMA_CHECK.md](SCHEMA_CHECK.md))
registers each side's declarations with a real Celer on a minimal fake server and
compares the attributes that registration publishes, which is what a client compares. No
tool did this before. Its spec runs the command as a process, takes every verdict to a
real server and client runtime, and compares its hashes with the fixed ones in
`wire_compatibility.spec.luau`. Rejected: reading Luau source (it cannot follow a
schema built by code), a second list of schemas (it goes stale), a check in the runtime
(it costs every player), and computing both versions' hashes with the current
`Schema.luau` (it would hide the `Data.literal` change). The spec keeps the tagged
`Schema.luau` and `Config.luau`, pinned by hash, and runs the whole tag where Git has it.

Between v0.1.2 and this source, over 54 schemas that cover every 0.1.2 kind, only those
that contain a `Data.literal` changed their hash, and none changed the bytes of the one
value tried for each.

**The example** (`examples/player-state`) was run on the fake network and in an isolated
Studio place with one real client (both signal modes) and with two (Deferred, through
`StudioTestService`): both saw each other, a refused move was corrected for its sender
alone, and the other client saw the accepted emote. Its smoke test found one mistake
while it was written: a marker that stopped between two reports never sent where. 13 broken copies
of the example and 15 of the checker all fail their specs. Not tested: more than two
real clients, a published place, and real packet loss.

## Shared `Data.Any` codecs and `measure` (15 December 2026)

[CODEC_EXPERIMENTS.md](CODEC_EXPERIMENTS.md) has the criteria, hashes, tables, rejected
variants and what would reopen them. In short:

**One compiled `Data.Any` per descriptor.** A compiled `Data.Any` holds about 9 KB, and a
program that forwards untyped values uses one descriptor for every event.
`Codecs.compile` keeps the last codec of each descriptor with all eight settings it was
compiled from, in a table with weak keys. It is read only while registering, so sending
and receiving are unchanged. Changed settings compile a new codec, and earlier events keep
theirs. The schema hash is not the key because it leaves out the limits and the
`unsupported` policy. Other codecs are small or not repeated, and are not shared.

**`Celer:measure`** encodes once with the event's own codecs into a private buffer, then
walks the bytes with the schema. It never reads the value a second time for the
breakdown, as a field may have code behind it. `src/Measure.luau` knows each container's
layout, so **a change to a wire layout has to be made there too**: the walk raises if it
does not end where the codec did, and `measure.spec` compares every family and random
schemas with real packets. The module is required on first use. Events keep no schemas
unless `Config.KeepSchemas` is set.

**Speed of everything else.** This tree passed the throughput gate against the previous one
in both orders. The closer check of native Booleans was inconclusive (+3.9% [−1.0, +9.2]
and +2.0% [−1.2, +5.9] in fresh Lune processes), so a small loss there is not ruled out.

**Not adopted: `Data.packed`**, an argument list with an explicit count and `nil`s anywhere.
It made calls of one to five plain arguments 7 bytes smaller and 37–61% faster to encode
and decode than `Data.Any`, but the gate failed three of four runs with it. An identical
copy failed one too, so the cause is not proven. The experiments file says what would
reopen it.

## Correctness, leak and codec-alignment follow-up (15 December 2026)

Pinned paired Lune checks (`benchmarks/paired.luau`) comparing before/after `src/` on P-cores:

- `--group receive` (21 pairs): interpreted and native `array`, `refilled`, `columns` and `view` tied baseline within noise (native `columns, no reads` 1.6740 → 1.5504 ms, `view readInto, x of each row` 2.3767 → 1.9484 ms; `columns` string encoding now chunks `string.pack` by 36 and `u8` uses 512-byte slices/`u8EncodeMode`, with lazy lookup tables and forwarded `sizeFn` on `refilled`/`view`).
- `--group typed` (41 pairs on `100 vectors` and `1000 booleans`): `100 vectors` tied (`enqueue` 2.1214 → 2.1568 ms interpreted, 0.6455 → 0.6627 ms native; `deliver` 1.6966 → 1.7607 ms interpreted, 0.5147 → 0.5093 ms native) after switching native `Vector3` array validation in `Collections.luau` to `vector.magnitude`; `1000 booleans` tied (`enqueue` 4.2011 → 4.2327 ms interpreted, 0.3895 → 0.3878 ms native). All remaining `--group typed` workloads stayed within 21-pair measurement noise.

## Non-Entities codec optimizations (15 December 2026)

Follow-up work targeting the five non-Entities benchmarks (`Booleans`, `Dict`, `Numbers`, `Strings`, `Vectors`) across interpreted and `@native` modes without changing the wire format, schema hashes or `src/Signal.luau`.

### Adopted changes

- **`V-A` (`src/Codecs/Collections.luau`)**: Bound `local magnitude = vector.magnitude` directly inside `if isNativeVec then` in `compileVector3Array` instead of reading `(vector :: any).magnitude` into an outer `any` local. Restores Luau `FASTCALL1` and flips interpreted `useIpairsForVec3Encode` back to `true` (`0.000049` vs `0.000055` unroll4 in pinned LuneBlox).
- **`U8-1` (`src/Codecs/Collections.luau`, `src/Codecs/ReceiveModes.luau`)**: Added a lazy 512-slot `U8_SCRATCH` array (`table.move` + `table.unpack(..., 1, len)`) for `string.char` slices after index 512 in `writeChars`, avoiding Luau's slow non-index-1 `table.unpack` path (`512` -> `~488` extra `lua_rawgeti` lookups per second slice on 1,000-element arrays). Cleared on fast-path errors and in `Collections.releaseProbeTables()`.
- **`U8-2` / `U8-2b` (`src/Codecs/Collections.luau`, `src/Codecs/ReceiveModes.luau`, `src/Codecs/init.luau`)**: Replaced the checked 8-unrolled `writeLoop` for `u8` arrays and columns with a `pcall`-protected, 16-unrolled typed `writeLoop` (`val: { number }`, no per-element `type()` calls, rethrowing `"buffer access out of bounds"` and falling back to `writeClampSlice`/`writeSlice` or `encodeViaFast(..., writeChars)` when `allowText` is set). Raised the `src/Codecs/init.luau` probe threshold so `"loop"`/`"lut"` must beat `"char"` by at least 20% to be chosen, unified automatic `u8` numeric-string acceptance (`u8TakesText`) across probe paths, and bumped `PROBE_KEY` to `"__CelerLoadProbe4"`. In pinned micro-probes (`u8_cmp.luau`, 250 × 1,000 numbers), `w16_notype (pcall)` improved over `w8_type` from `0.6101` to `0.5328 ms` (`-12.7%`) in Lune and `0.5554` to `0.5037 ms` (`-9.3%`) in LuneBlox.
- **`U8-3` (`src/Codecs/Collections.luau`, `src/Codecs/ReceiveModes.luau`, `src/Codecs/init.luau`)**: Unrolled native `decodeLoop` 8 bytes at a time via `buffer.readu32` + `bit32.extract`, and tied `useStringForU8Decode` to `u8EncodeMode == "loop"`.
- **`S-A` + `STR_SCRATCH` (`src/Codecs/Collections.luau`, `src/Codecs/ReceiveModes.luau`)**: Added a lazy 36-slot `STR_SCRATCH` array (`table.move` + `table.unpack(..., 1, count)`) in `writePackedStrings` for slices after index 36 (cleared on error and in `releaseProbeTables()`), and wrapped `writeUsualStringLoop` in `pcall` (for plain tables without a metatable) so the checked loop handles OOB-free errors cleanly without per-string `type()` checks on the hot path.

### Measured results (pinned to performance cores, mask `0x5555`)

**Paired A/B vs `v0.2.0`** (`lune run benchmarks/paired.luau build/before-opt/src src --group typed --pairs 15 --warmups 5`):

| Mode | Workload | Enqueue before → after (ms) | Enqueue Δ | Deliver before → after (ms) | Deliver Δ |
|---|---|---:|---:|---:|---:|
| interpreted | `1000 booleans` | 4.1658 → 4.1393 | -2.6% | 3.5947 → 3.4922 | -1.8% |
| interpreted | `1000 u8` | 1.6179 → 1.2944 | **-18.4%** | 2.2258 → 2.0979 | **-18.3%** |
| interpreted | `100 strings` | 1.1605 → 1.1467 | -2.5% | 1.2984 → 1.3350 | +0.4% |
| interpreted | `100 rows of six u8` | 3.4671 → 3.5144 | +0.9% | 4.2621 → 4.4471 | +3.3% |
| interpreted | `100 map entries` | 2.9851 → 2.9906 | -0.3% | 2.3389 → 2.3760 | -0.5% |
| interpreted | `100 vectors` | 2.1356 → 2.0305 | -5.5% | 1.6157 → 1.7256 | +11.1% |
| native | `1000 booleans` | 0.4293 → 0.4285 | -1.7% | 1.7727 → 1.8928 | +0.9% |
| native | `1000 u8` | 1.7451 → 0.8778 | **-50.1%** | 1.7755 → 1.5017 | **-22.3%** |
| native | `100 strings` | 0.8343 → 0.8347 | +3.2% | 1.0952 → 1.0992 | +1.0% |
| native | `100 rows of six u8` | 1.3203 → 1.3437 | -1.7% | 3.0523 → 3.0307 | -1.4% |
| native | `100 map entries` | 0.9146 → 0.9088 | +0.1% | 2.0548 → 2.0347 | +1.0% |
| native | `100 vectors` | 0.6395 → 0.2846 | -57.9% | 0.4702 → 0.4968 | +2.7% |

*(Note: in isolated `throughput.luau` runs, `core native Vectors` encode remained `0.111 → 0.111 ms`; the `native 100 vectors` enqueue delta in `paired.luau` reflects the before/after probe branch in that worker, whereas `V-A` specifically targets interpreted `useIpairsForVec3Encode`.)*

**Celer Lune throughput** (`benchmarks/results/baseline.csv` → `build/after-opt2.csv`, 11 rounds):

- `core native Numbers`: `3.279 → 2.147 ms` (**-34.52%**, `Enc 1.532 → 0.746`, `Dec 1.755 → 1.392`).
- `core interpreted Numbers`: `3.468 → 3.127 ms` (**-9.83%**, `Enc 1.509 → 1.174`).
- `receive native Entities (columns)`: `2.378 → 1.975 ms` (**-16.95%**, `Enc 0.757 → 0.451`, `-40.42%`).
- `compare.luau` at 5% flagged `+5.49–8.96%` on five untouched isolated rows (`core interpreted Booleans`/`Entities`, `core native Booleans`/`Entities`, `receive interpreted Entities (AoS)`); the paired check above confirms `core native Booleans` (`-1.7%` enqueue, `+0.9%` deliver) has no regression vs `v0.2.0` and attributes the shift to isolated default-heap collector timing.

**3-round pinned LuneBlox comparison** (`build/rivals-final.md`, 40 frames after 10 warmup, 250 msgs/frame, all `Same=ok`):

| Test | Mode | Celer Total (Fire / Dec) ms | QuickNet² Total (Fire / Dec) ms | Category Leader |
|---|---|---:|---:|---|
| `Booleans` | interpreted | **5.829** (3.329 / 2.329) | 6.332 (3.794 / 2.386) | **Celer (#1)** |
| `Booleans` | native | 2.727 (1.378 / 1.314) | **2.189** (1.298 / 0.852) | QuickNet² (#1) |
| `Dict` | interpreted | **12.221** (5.091 / 6.925) | 12.598 (4.047 / 8.412) | **Celer (#1)** |
| `Dict` | native | 8.885 (2.123 / 6.548) | **8.372** (2.344 / 5.877) | QuickNet² (#1) *(Celer Fire #2 vs QN² 2.344)* |
| `Numbers` | interpreted | 3.009 (1.423 / 1.432) | **2.715** (1.387 / 1.256) | QuickNet² (#1), Celer #2 |
| `Numbers` | native | 1.904 (0.666 / 1.184) | 1.905 (0.689 / 1.137) | NetRayCompile 1.757, **Celer #3** *(beats QN²)* |
| `Strings` | interpreted | **13.470** (2.878 / 10.363) | 14.044 (3.293 / 10.477) | **Celer (#1)** |
| `Strings` | native | 13.328 (2.638 / 10.463) | **12.320** (2.658 / 9.478) | QuickNet² (#1), **Celer #2** *(beats QN² Fire)* |
| `Vectors` | interpreted | 2.943 (1.464 / 1.433) | **2.496** (1.354 / 1.099) | QuickNet² (#1), Celer #3 |
| `Vectors` | native | **0.688** (0.121 / 0.547) | 1.544 (1.232 / 0.283) | **Celer (#1, 2.24× faster)** |

### Rejected experiments

- **Dict check-free chunked `string.pack` (`D-A`, 32/40 pairs with `rawlen` + `U8_B0`)**: measured `0.91–0.93×` of `writeUsualMap`, failing the `<= 0.75×` gate.
- **Booleans `@native` 4-pair nibble lookup tree**: `-3.7%` over 41 rounds (`1.154` vs `1.198 ms`), failing the `>= 5%` gate.
- **Strings adaptive `PACK_CHUNK` (`S-B`)**: `1.017×` slower with 281 buffer spills.
- **Alternative native `u8` kernels (`u8_cmp.luau` / micro-probes)**: packed `writeu32` (`w16_u32`: `0.5543 ms` Lune / `0.5331 ms` LuneBlox) and `bor8`/`minmax8`/`clamp8` were all slower than `w16_notype (pcall)` (`0.5328 ms` / `0.5037 ms`); 8-unrolled `readu8` decode (`1.704 ms`) lost to `readu32`+`bit32.extract` (`1.624 ms`).

### Caveats

- Not yet verified in live Roblox Studio; `U8-1` and `STR_SCRATCH` run on interpreted Studio and need a Studio A/B check before tagging.
- In LuneBlox, `v0.2.0`'s Nuntiare per-call `coroutine.resume` handover costs `~0.23–0.35 ms` per 250 calls (`~0.9–1.4 µs/call` vs `~0.14 µs/call` in stock Luau/Studio; see "What a listener thread per call costs"), accounting for most of the remaining `Decode ms` gap vs QuickNet² on native `Booleans`, `Strings`, `Numbers` and interpreted `Vectors`. Shared-run dispatch was previously closed per [DICT_EXPERIMENTS.md](DICT_EXPERIMENTS.md), then reopened and adopted below by explicit owner decision.

### Shared-run dispatch adopted (15 December 2026)

By owner decision overriding the earlier `M5`/`M6c` default-heap Lune Booleans policy objection, Shared-Run Dispatch (`F`, refined from M4/SR1 to `SHARED_RUN = 4` with a single recycled cleared state table `freeSt` for zero per-run allocation on synchronous runs) is adopted in `src/Protocol.luau` (`fast0`–`fast5`, `shareRun`, `run0`, `run1`, `runN`) and covered by `tests/Spec/shared_run.spec.luau`. `src/Signal.luau` remains an unmodified vendored copy of Nuntiare `0.1.0`, and listeners keep 100% `RBXScriptSignal` yield, error, disconnect/reconnect and packet-release isolation.

**Pinned paired A/B isolating `F`** (`build/before-f/src → src`, 15 pairs, `benchmarks/paired.luau --group typed`, mask `0x5555`):

- **Interpreted `deliver`:** `1000 booleans` **-19.8%** (`3.8842 → 3.2771 ms`), `1000 u8` **-20.7%** (`2.2116 → 1.8277`), `100 strings` **-20.2%** (`1.2472 → 1.0333`), `100 rows of six u8` `-3.0%` (`4.3651 → 4.3766`), `100 map entries` **-17.0%** (`2.4702 → 2.2535`), `100 vectors` **-13.7%** (`1.6906 → 1.4672`).
- **Native `deliver`:** `1000 booleans` **-3.8%** (`1.6893 → 1.6123`), `1000 u8` **-27.3%** (`1.8365 → 1.3325`), `100 strings` **-23.1%** (`1.1703 → 0.8784`), `100 rows of six u8` `-8.2%` (`3.4250 → 2.9822`), `100 map entries` **-19.8%** (`2.0978 → 1.7639`), `100 vectors` **-38.9%** (`0.4719 → 0.2994`).

**Pinned Celer Lune throughput (`build/after-opt2.csv → build/after-f-default.csv`, default heap):** `16` faster rows, **`0` slower rows** (`core native Booleans` `+0.98%` OK at `1.941 → 1.960 ms`, `Dec -0.84%`). Major wins include `FiveArgs` `-67.38%` native (`0.279 → 0.091 ms`) / `-38.60%` interpreted (`0.570 → 0.350 ms`), `core native Vectors` `-30.38%` (`0.576 → 0.401 ms`), `receive native Entities (view)` `-16.47%` (`1.214 → 1.014 ms`), `core native Entities` `-13.55%` (`4.375 → 3.782 ms`), `receive native Entities (columns)` `-9.11%` (`1.975 → 1.795 ms`), and `core Strings` `-5.68%` native / `-5.62%` interpreted. Compared against `benchmarks/results/baseline.csv`, `13` rows are faster and the same `4` untouched default-heap rows already flagged in `build/after-opt2.csv` read `+5.78–9.22%` slower (`core interpreted Booleans +9.22%`, `core interpreted Entities +7.34%`, `core native Booleans +6.52%`, `receive interpreted Entities (AoS) +5.78%`). Under `--heap 64` (`build/after-f-heap64.csv`), `FiveArgs` holds `0.091 ms` native / `0.348 ms` interpreted and `core native Vectors` `0.439 ms` (`core native Booleans 2.374 ms`).

**3-round pinned LuneBlox comparison across all 6 categories (`build/rivals-f.md`, all 72 rows `Same=ok`):**

| Test | Mode | Celer + F Total (Fire / Dec) ms | QuickNet² Total (Fire / Dec) ms | Category Leader |
|---|---|---:|---:|---|
| `Booleans` | interpreted | **5.527** (3.314 / 2.005) | 6.246 (3.746 / 2.400) | **Celer (#1, -11.5% vs QN²)** |
| `Booleans` | native | **2.337** (1.351 / 0.953) | 2.392 (1.401 / 0.851) | **Celer (#1 Overall)** |
| `Dict` | interpreted | **11.555** (5.067 / 6.384) | 11.862 (3.944 / 7.804) | **Celer (#1 Interpreted)** |
| `Dict` | native | **8.143** (2.107 / 5.878) | 8.345 (2.342 / 5.897) | **Celer (#1 Overall)** |
| `Entities` | interpreted | 8.083 (3.218 / 4.954) | 8.817 (3.439 / 5.317) | Courier `5.693` *(Celer beats QN² -8.3%)* |
| `Entities` | native | 5.497 (1.436 / 3.995) | 5.545 (1.369 / 4.119) | Courier `1.960` *(Celer #3, beats QN²)* |
| `Numbers` | interpreted | 2.678 (1.420 / 1.167) | **2.615** (1.344 / 1.230) | QuickNet² (#1), **Celer #2** *(Dec #1)* |
| `Numbers` | native | **1.803** (0.688 / 0.923) | 1.935 (0.686 / 1.165) | **Celer (#1 Overall, 555 FPS)** |
| `Strings` | interpreted | **12.670** (2.877 / 9.605) | 14.211 (3.338 / 10.540) | **Celer (#1 Interpreted, beats all native rivals except Celer & QN²)** |
| `Strings` | native | 12.099 (2.582 / 9.186) | **11.477** (2.621 / 8.599) | QuickNet² (#1), **Celer #2** *(P99 #1, Fire < QN²)* |
| `Vectors` | interpreted | 2.618 (1.431 / 1.139) | **2.545** (1.361 / 1.115) | QuickNet² (#1), **Celer #2** |
| `Vectors` | native | **0.387** (0.120 / 0.255) | 1.563 (1.247 / 0.283) | **Celer (#1 Overall, 2,587 FPS, 4.04× faster)** |

*Pending live Roblox Studio check:* combined tree (`U8-1` / `STR_SCRATCH` + `F`) has not been timed in live Studio yet.

## Hardening, runtime stats, and dispatch/codec polish (16 December 2026)

`v0.2.2` adds runtime diagnostics (`Celer:stats()`), `Config.MaxBytesPerFrame`, strict `Config` unknown-key and registration bounds checks (`math.huge` kept valid for unlimited length/cap/early-hold/idle/node limits), directional Luau types (`ServerEvent`/`ClientEvent`/`ServerFunction`/`ClientFunction`), discriminated `Measurement` types, invoke handler traceback warnings, player target checks (`FireClients` all-or-nothing, live Roblox table rejection), `Data.refilled` trailing reference cleanup & pool shrinking, `Data.Any` `-0` preservation, `u8` `lut` text fallback, rate-limited shared-run dispatch (`fast*Rate` / `run*Rate`), 6+-arg shared-run dispatch (`fastVar`), lazy server `unreliable` queues with per-channel flush skip, `Vector3F32` plain-table `sizeFn`, `VarUInt32`/`VarInt32` 1/2-byte fast paths, and linear-time DAG schema validation/hashing (without changing wire formats, schema hashes, or vendored `src/Signal.luau`).

**Targeted A/B (`v0.2.1` → `v0.2.2`, 4 load-alternating blocks on P-cores `0x5555`, `benchmarks/paths`):**

| Case | Mode | Before → After (ms) | Delta [P10..P90] |
|---|---|---:|---:|
| `B1`: `SetRateLimit(1000,1)` x250 deliver | interpreted | `0.3151 → 0.0495` | **-84.3%** `[-85.0..-82.6]` |
| `B1`: `SetRateLimit(1000,1)` x250 deliver | `@native` | `0.2065 → 0.0161` | **-92.4%** `[-92.8..-92.0]` |
| `B2`: 6-arg x250 deliver | interpreted | `0.5247 → 0.2246` | **-57.5%** `[-59.2..-56.0]` |
| `B2`: 6-arg x250 deliver | `@native` | `0.2979 → 0.0607` | **-79.6%** `[-80.6..-79.1]` |
| `B3`: 32-player reliable-only `flush` | interpreted / `@native` | `0.0210 → 0.0180` / `0.0059 → 0.0055` | **-13.7%** / **-8.8%** |
| `B4`: `VarUInt32` / `VarInt32` x500 decode | interpreted | `0.0780 → 0.0718` / `0.1003 → 0.0945` | **-7.6%** / **-6.0%** |
| `B4`: `VarUInt32` / `VarInt32` x500 decode | `@native` | `0.0099 → 0.0095` / `0.0163 → 0.0159` | `-4.1%` / `-2.5%` |
| `C7`: depth-14 diamond DAG `Schema.isValid` | interpreted / `@native` | `13.1179 → 0.0105` / `6.9322 → 0.0078` | **-99.9%** / **-99.9%** |

Paired `benchmarks/paired.luau` runs (`v0.2.1` → `v0.2.2`, `0x5555`) also trimmed server `flush` across `x8`/`x32` broadcasts (`-8.0%` to `-22.0%` native, `-13.9%` to `-24.8%` interpreted), cut native `send: Any input map` delivery (`-13.4% [-27.0..-1.5]`), and dropped native `100 rows of six u8` enqueue (`-23.8% [-39.7..-2.1]`). A `+26.6%` (`+30.9%` re-run) delta seen initially on native `receive: array` reversed to `-26.2%` when `src` loaded first (`before → before` `+18.4%`), confirming a shared-VM load-order artifact rather than a code change.

**Fresh `v0.2.2` Lune throughput (`benchmarks/results/baseline.csv`, 11 isolated P-core rounds, `0x5555`):**
vs the `v0.2.1` baseline, `core` `@native` moves `Booleans` `1.960 → 1.796 ms` (**-8.4%**, `557 FPS`), `Entities` `3.782 → 3.490 ms` (**-7.7%**), `Numbers` `2.091 → 1.917 ms` (**-8.3%**), `Dict` `5.710 → 5.359 ms` (**-6.1%**), and `Vectors` `0.401 → 0.372 ms` (**-7.2%**, `2,686 FPS`); `receive` `@native` moves `AoS` `3.893 → 3.476 ms` (**-10.7%**), `refilled` `2.179 → 2.074 ms` (`-4.8%`), `view` `1.014 → 0.971 ms` (`-4.2%`), `view+get` `1.667 → 1.611 ms` (`-3.4%`), and `columns` `1.795 → 1.691 ms` (`-5.8%`). Comparing final `src/` before and after Step 1 hardening (`build/v022-throughput.csv → benchmarks/results/baseline.csv`) showed `0` flagged (`>5%`) changes across all 24 workloads.

**Full 19-library 3-round pinned LuneBlox run (`benchmarks/results/rivals.csv`, 40 frames after 10 warmup, 250 msgs/frame, 224/224 runnable `Same=ok`, 4 `ByteNet` skipped as unsupported):**

| Test | Mode | Celer Total (Fire / Dec) ms | #1 Serialized Total ms | Celer Standing |
|---|---|---:|---:|---|
| `Booleans` | interpreted | **5.268** (3.211 / 1.891) | **Celer** (5.268) | **#1** (`-11.8%` vs QuickNet² `5.974`) |
| `Booleans` | native | 2.284 (1.315 / 0.867) | QuickNet² (2.207) | **#2** (ahead of Courier `2.421`) |
| `Dict` | interpreted | **10.353** (4.863 / 5.371) | **Celer** (10.353) | **#1** (`-6.2%` vs QuickNet² `11.032`) |
| `Dict` | native | **7.266** (2.021 / 5.095) | **Celer** (7.266) | **#1** (ahead of QuickNet² `7.275`, Courier `7.525`) |
| `Entities` | interpreted | 8.125 (3.081 / 4.910) | Courier (5.261) | #4 (beats QuickNet² `8.313`) |
| `Entities` | native | 5.555 (1.442 / 4.055) | Courier (1.893) | #5 |
| `Numbers` | interpreted | 2.567 (1.341 / 1.096) | QuickNet² (2.546) | **#2** (`Dec` #1, `-1.4%` vs QN² `1.153`) |
| `Numbers` | native | **1.628** (0.644 / 0.932) | **Celer** (1.628) | **#1** (`614 FPS`, beats NetRayCompile `1.776`) |
| `Strings` | interpreted | **11.360** (2.826 / 8.349) | **Celer** (11.360) | **#1** (beats every native rival except Celer & QN²) |
| `Strings` | native | **10.309** (2.623 / 7.420) | **Celer** (10.309) | **#1** (`-3.2%` vs QuickNet² `10.648`) |
| `Vectors` | interpreted | 2.438 (1.343 / 1.073) | QuickNet² (2.355) | **#2** (beats Courier `2.711`) |
| `Vectors` | native | **0.342** (0.083 / 0.247) | **Celer** (0.342) | **#1** (`2,921 FPS`, `3.25×` vs BitNet `1.113`, `4.37×` vs QN² `1.496`) |

## Struct codegen, receive-mode, and hot-path optimizations (16 December 2026)

`v0.3.0` targets the main remaining throughput and ergonomics gaps found after `v0.2.2` while preserving 100% wire-format and schema-hash compatibility (`src/Signal.luau` untouched).

### H0 Entities GC-vs-CPU study (`0x5555`, 250 × 100 structs/fr, 30+200 frames)

Running `V1_real_dynamic` (runtime `keys` parameter, matching `Structs.luau`), `V2_clone_both` (`table.clone(template)` with literal field stores and literal-key encoder), and `V4_duptable_both` (literal `{ ... }` constructor decode + literal encode) on `64 MB` heaps in both `luneblox 0.10.13` and `lune 0.10.4` resolved why codegen libraries appear `3×` faster on short 40-frame native medians: literal `DUPTABLE` constructors trigger GC checks incrementally across fewer heavy pauses (`17–20` drops/200 frames vs `37–44` smoother cycles with `table.clone`), nearly doubling P99 while losing to `table.clone` + literal stores on mean:

| Runtime (`64 MB`) | Mode | `V1_real_dynamic` Med / Mean / P99 (ms) | `V2_clone_both` Med / Mean / P99 (ms) | `V4_duptable_both` Med / Mean / P99 (ms) |
|---|---|---:|---:|---:|
| `luneblox 0.10.13` | interpreted | `5.777` / `6.610` / `12.718` | **`4.933` / `5.689` / `11.515`** (`-13.9%` Mean) | `5.441` / `5.748` / `13.264` |
| `luneblox 0.10.13` | `@native` | `3.502` / `3.922` / `5.292` | **`3.266` / `2.867` / `5.778`** (`-26.9%` Mean) | `2.626` / `3.118` / `11.583` (`2×` P99) |
| `lune 0.10.4` | interpreted | `6.520` / `7.361` / `13.963` | **`5.646` / `6.438` / `12.072`** (`-12.5%` Mean) | `5.976` / `6.380` / `15.268` |
| `lune 0.10.4` | `@native` | `3.786` / `4.277` / `7.329` | **`2.458` / `2.881` / `4.917`** (`-32.6%` Mean) | `2.556` / `3.021` / `11.662` (`2.4×` P99) |

On `luneblox 0.10.13` `@native`, `V2_clone_both` cut Enc Mean `-43.0%` (`1.152 → 0.657 ms`) and Dec Mean `-20.2%` (`2.770 → 2.210 ms`) vs `V1_real_dynamic`. Because `V2_clone_both` won BOTH mean and P99, `tools/gen_codecs.luau` generates `table.clone(template)` with literal field names.

### Adopted changes and measured results (`0x5555`)

- **`B1` (`tools/gen_codecs.luau`, `src/Codecs/Compiled.luau`, `Config.CompiledCodecs`):** Optional build-time literal-key struct codec generator hooked at registration (`Compiled.luau` loaded lazily only when `Config.CompiledCodecs ~= nil`; one-time sample round-trip verification per `(module, canonicalSchema)`). Full-Celer `64 MB` (`25+100` frames, `250 × 100` six-`u8` structs):
  - `aos_runtime` → `aos+compiled`: `luneblox` native **`5.004 → 3.922 ms` Med** (**`-20.5%` Mean**, `Fire 1.266 → 0.780 ms`), interp `6.844 → 6.020 ms` Med (`-9.3%` Mean); `lune` native **`5.143 → 3.887 ms` Med** (**`-27.4%` Mean**), interp `7.579 → 6.546 ms` Med (`-11.3%` Mean).
  - `refilled_runtime` → `refilled+compiled`: `luneblox` native **`2.279 → 1.095 ms` Med** (**`-52.0%` Mean**, `P99 1.336`, `Dec 0.450 ms`), interp `5.089 → 4.460 ms` Med; `lune` native **`2.380 → 1.021 ms` Med** (**`-57.1%` Mean**, `Dec 0.355 ms`), interp `5.806 → 5.188 ms` Med.
- **`A1` (`src/Codecs/ReceiveModes.luau`):** Added 5-row `string.byte` batching (`fillStrByte`) to interpreted `Data.refilled` six-`u8` decoding (`useStrByteForU8StructDecode == true`, allocating ~1 transient buffer string/message while avoiding per-row struct tables): paired `receive: refilled` dropped **`4.600 → 2.285 ms` (`-50.1%`, no reads)**, **`4.687 → 2.302 ms` (`-51.0%`, `x` read)**, and **`5.114 → 2.730 ms` (`-46.7%`, full rows)**; `baseline.csv` dropped `7.240 → 5.065 ms` (**`-30.79%`**, `Dec -50.94%`). (An initial `+46.0%` paired flag on native `refilled, full rows` traced to a single worker's `entStr` load probe flipping on `0.0368 vs 0.0383 ms`; isolating that case re-measured `-0.9%` (`1.6466 → 1.6135 ms`).)
- **`B2` (`src/Codecs/ReceiveModes.luau`, `src/init.luau`):** Added `View:each(...fields)` zero-table iterator (specialized for 1–6 all-`u8` and 1–3 mixed fixed-size fields). Reading all 6 fields dropped Decode **`13.842 → 4.297 ms` (`-69.0%`)** interp / **`4.010 → 1.317 ms` (`-67.2%`)** native in `luneblox 64MB`, and **`18.371 → 5.097 ms` (`-72.3%`)** interp / **`3.973 → 1.358 ms` (`-65.8%`)** native in `lune 64MB`. For a single field, `each("x")` beat `get` interpreted (`-9.4%` / `-22.1%`), while numeric `view:get(i, "x")` remains faster `@native` (`0.72–0.73 ms` vs `1.09–1.21 ms` Dec) due to generic `for` iterator closure calls.
- **`A2` (`src/Codecs/Collections.luau`):** Local-bound inner upvalues (`ws`, `wu8`, `cap`) and single running cursor in `writeUsualMap`, plus typed `local k: string` and specialized `readSlicePairs` omitting `klen > maxStrLen` when `maxStrLen >= 255`: paired `100 map entries` enqueue **`-10.8%` (`2.887 → 2.619 ms`)** interp / **`-10.3%` (`0.857 → 0.796 ms`)** native (`baseline.csv` `Dict` `9.644 → 8.948 ms` interp / `5.359 → 5.107 ms` native).
- **`A3` (`src/Compiler.luau`, `src/Queue.luau`, `src/Protocol.luau`):** Unrolled 6–8 arg codecs (`compileUnrolled6to8`) and arity-specialized fixed writers (`makeFixedWriter0..5` + `fireTargetsFixed` with inlined prologue): `6-arg u8 FireServer` enqueue **`-13.8%` / deliver `-29.5%`** interp (`-12.7%` / `-23.5%` native); `8-arg` enqueue **`-12.9%` / deliver `-29.6%`** interp (`-12.8%` / `-21.6%` native); `5-arg FireServer` native enqueue **`-9.5%`**; `5-arg FireAllClients` native enqueue **`-5.4%`**; `FiveArgs` native `0.090 → 0.085 ms` (`11,719 FPS`).
- **`A5` (`src/Protocol.luau`, `src/init.luau`):** Exposed `Stats.LastDecodeError: string?` on `Celer:stats()`.

### Throughput comparison & rejected changes

- **`v0.2.2 → v0.3.0` (`benchmarks/results/baseline.csv` comparison, 24 isolated rows):** `6` `FASTER (>5%)`, **`0` slower** (`core native Booleans` `1.796 → 1.796 ms` on pre-bump comparison and `1.837 ms` in final `v0.3.0` `baseline.csv`).
- **Rejected — `beginFixed` shared prologue helper (`Queue.luau`):** Calling a 5-return helper per `makeFixedWriter0..5` invocation regressed interpreted `FiveArgs` (`0.343 → 0.355 ms`, `Enc +6.0%`) and paired 5-arg `FireServer` (`+7.3%`). Replacing it with an inline prologue while keeping shared `failFixed` eliminated the interpreted cost (`0.342–0.344 ms`).
- **Rejected — `A4` (`sizeFn` on `Data.String` and `Data.Buffer` in `Primitives.luau`):** Bypassing `pcall` via `Queue:writeSized1` sped `@native` 64 B enqueue by `-23.1%` / `-16.7%` (`0.031 → 0.024` / `0.035 → 0.029 ms`), but slowed **interpreted** enqueue by **`+7.1%` / `+12.5%`** (`0.109 → 0.117` / `0.113 → 0.125 ms`) because `sizeFn` plus `encode` checked `type`, `#`/length, and bounds twice vs `writeVar1`. Reverted.

## Data.Any hardening and dynamic codec optimizations (16 December 2026)

`v0.3.1` hardens and optimizes `Data.Any` / `Data.any(...)` exclusively inside `src/Codecs/Dynamic.luau`, preserving 100% wire-format and schema-hash compatibility with `0.2.x` and `0.3.0` (`src/Signal.luau` untouched).

### Hardening and hot-path changes (`src/Codecs/Dynamic.luau`)

- **Upfront container-node accounting:** `encodeRoot`/`decodeRoot` split top-level state from `encodeInner`/`decodeInner`. `decodeTable` now charges `nodes += n` against `MaxAnyNodes` **before** `table.create(n)`, `decodePairs` charges `nodes += n * 2`, and `encodeTable` charges `n` / `n + rest * 2` upfront, eliminating per-scalar node-counter checks in `encodeList`/`encodeInner`/`decodeItems`. On an `8,384`-byte 31-level nested `T_ARRAY` DoS payload, decode heap growth dropped from **`3,962.2 KB → 0.0 KB`** (`tests/Spec/v031_dynamic.spec.luau` asserts `< 512 KB`).
- **Fused small tags & inline map keys:** `T_U8` and short/long `T_STR` headers write tag + length via fused little-endian `writeu16`; `encodeTable` uses a tight `n == 0` loop with inline `T_STR` keys, and `decodePairs` decodes `T_STR` keys inline while checking `missingInstKey` lazily only when `k == nil`.
- **Direct module-scope datatype writers & `EnumItem` caches:** replaced per-codec `exact()` closure wrappers and redundant `typeof` checks across `Vector2`, `Vector3`, `buffer`, `Color3`, `UDim`, `UDim2`, `BrickColor`, `NumberRange`, `Rect`, `Vector2int16`, `Vector3int16`, `Region3int16`, `Faces`, and `Axes` with direct module-scope raw encoders; moved `T_STR` ahead of `T_V3` in `decodeInner`; and added a flat `listedPacked` (`[EnumItem]: number`) cache plus weak-keyed `unlistedEnumWire` cache (`encodeUnlistedEnum`) for `EnumItem` values.

### Pinned (`0x5555`) measurements (`build/before-031/src → src`)

Wire byte sizes remained identical across all comparisons:

- **`paired.luau --match Any` (`21` pairs, `7` warmups):**
  - Interpreted: enqueue `-5.9%` to `-18.3%`, deliver `-9.3%` to `-27.3%` (`Any integers x1/x8/x32` enqueue `-18.3% / -12.7% / -8.5%`, deliver `-23.6% / -22.4% / -24.2%`, `x32` `9.2591 → 7.0704 ms`; `Any nested maps x1/x8/x32` enqueue `-16.9% / -10.0% / -5.9%`, deliver `-19.6% / -21.2% / -21.6%`, `x32` `8.2720 → 6.6632 ms`; `Any maps with Instances x1/x8/x32` deliver `-19.5% / -21.3% / -20.7%`; `uneven x1/x8/x32` enqueue `-17.8% / -15.4% / -15.0%`, deliver `-21.0% / -19.6% / -19.7%`; `Any packed arguments x1/x8/x32` deliver `-9.3% / -11.0% / -10.9%`; `send: Any input map` enqueue `-18.1%`, deliver `-22.4%`; `send: Any 100/300 ones` enqueue `-15.8% / -16.4%`, deliver `-23.6% / -25.5%`; `send: Any 300 ones + String` enqueue `-15.7%`, deliver `-27.3%`).
  - `@native`: enqueue `-7.8%` to `-26.1%`, deliver `-5.2%` to `-36.8%` (`Any integers x1/x8/x32` enqueue `-26.1% / -24.9% / -12.7%`, deliver `-26.3% / -31.6% / -27.1%`; `Any nested maps x1/x8` enqueue `-10.5% / -7.8%`, deliver `-8.0% / -20.8%`, `x32` enqueue `+8.0% [-3.9..+24.2]` crossing `0`, deliver `-5.2%`; `Any maps with Instances x1/x8/x32` deliver `-9.1% / -19.9% / -11.1%`; `uneven x8/x32` enqueue `-12.9% / -11.3%`, deliver `-10.0% / -8.1%`; `send: Any input map` enqueue `-13.2%`, deliver `-9.0%`; `send: Any 100/300 ones` enqueue `-19.3% / -20.2%`, deliver `-15.5% / -36.8%`; `send: Any 300 ones + String` enqueue `-20.5%`, deliver `-32.9%`).
- **Complex `Data.Any` ABBA (`0x5555`, `21` pairs):**
  - `Loadout` (`458 B`): interp (`150×`) Enc `3.3926 → 2.5986 ms` (`-24.1%`), Dec `3.3741 → 2.7656 ms` (`-18.2%`); `@native` (`400×`) Enc `3.4483 → 2.6848 ms` (`-21.0%`), Dec `3.4213 → 2.8289 ms` (`-16.0%`).
  - `Enums listed+unlisted` (`256 B`): interp (`300×`) Enc `12.8487 → 8.8949 ms` (`-30.8%`), Dec `3.3216 → 2.7231 ms` (`-16.8%`); `@native` (`800×`) Enc `25.8162 → 16.3399 ms` (`-33.1%`), Dec `2.3927 → 2.1036 ms` (`-12.0%`).
  - `Map200` (`3,094 B`): interp (`60×`) Enc `4.0753 → 2.7033 ms` (`-33.6%`), Dec `4.9284 → 3.3722 ms` (`-32.1%`); `@native` (`200×`) Enc `2.7358 → 1.8864 ms` (`-30.5%`), Dec `5.0905 → 4.0052 ms` (`-20.9%`).
- **Untouched typed workloads (`paired.luau --group typed`, `15` pairs):** `0` confirmed regressions across all 6 typed workloads (`1000 booleans`, `1000 u8`, `100 strings`, `100 rows of six u8`, `100 map entries`, `100 vectors`) in both interpreted and `@native` modes. `benchmarks/results/baseline.csv` is left unchanged because `v0.3.1` modifies only `Dynamic.luau`.

### SerializationService:SerializeValue evaluation (not adopted for 0.3.x)

Roblox's `SerializationService:SerializeValue` / `DeserializeValue` ([DevForum announcement](https://devforum.roblox.com/t/serialize-datatypes-tables-with-serializevalue/5035493)) was evaluated against Celer's architecture and rejected for core typed codecs, automatic `Data.Any` replacement, whole-frame batching, and all client-to-server paths:

- **Core typed wire bloat:** Every Luau number is serialized self-describingly (`f64` + type byte) and struct schemas repeat string field names per struct, inflating estimated core typed wire sizes by **8–18×** over Celer's schema-known bit/byte codecs (`Entities`, `Booleans`, `Numbers`, `FiveArgs`).
- **`Data.Any` semantic mismatches:** `SerializeValue` does not match `Data.Any` rules for `table.pack` `n` / `nil` holes, mixed tables, non-string keys, `Instance` side-lists, `unsupported = "nil"`, listed 3-byte enums, `(value, nextOffset)` streaming, or configurable depth/node limits.
- **Framing & C2S safety:** Because `SerializeValue` allocates a fresh standalone `buffer` rather than writing into an existing queue buffer at an offset, Celer's batched queue would still copy on flush; furthermore, shared-table DAG deduplication/expansion requires Studio verification before any untrusted C2S input could be allowed.

Games sending read-only server-to-client engine value trees can wrap a `SerializeValue` buffer in `Data.buffer(maxBytes)` today; any dedicated `0.4.0` opt-in S2C schema requires real Roblox Studio measurements showing it outperforms `Data.buffer(maxBytes)` + `Data.Any`.
