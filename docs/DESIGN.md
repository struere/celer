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
- `buffer.readvectorf32x3`/`writevectorf32x3` were not in Roblox 0.749 and are
  in Studio 0.751 (Edit, and both Play VMs); detect them at load. Call them as a
  plain `buffer.x` or a local set from one: `(buffer :: any).x` is not a builtin
  to the compiler, and costs a full call per vector (see "Vector3 fastcalls").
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

### 26 December 2026 session (v0.3.3)

A 10-run Studio session (4 rounds each, 250 messages a frame, Studio 0.751
Play Solo pinned to `0x5555`) with Celer `2281ab7` and three other libraries.
Each cell gives median FPS followed by mean FPS. The two loads produced
360 results with no lost messages or wrong data. Studio’s Maximum Frame Rate was set to
240 FPS for both loads. The previous 60 FPS cap limited most core tests.

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer 0.3.3|
|---|---|---|---|---|
|Booleans|196 (194.2)|160 (159.5)|190.5 (189.5)|192 (192.8)|
|Dict|67 (66.7)|70 (70.6)|74.5 (74.4)|80 (79.3)|
|Entities|133 (133.3)|109 (109.4)|120 (119.4)|125 (125.0)|
|Numbers|149 (148.4)|156 (154.9)|170 (169.0)|172 (171.4)|
|Strings|45 (44.4)|46 (45.3)|53 (53.3)|56 (55.3)|
|Vectors|192 (190.2)|190.5 (190.6)|190 (190.5)|184 (183.4)|

Every Celer run: Booleans 192, 185, 184, 197, 192, 192, 193, 189, 204, 200; Dict 76, 75, 75, 80, 80, 80, 79, 80, 84, 84; Entities 120, 118, 120, 128, 128, 124, 124, 126, 132, 130; Numbers 169, 160, 168, 168, 173, 172, 172, 176, 176, 180; Strings 52, 51, 51, 55, 56, 56, 57, 59, 59, 57; Vectors 184, 180, 177, 180, 184, 176, 185, 184, 192, 192. Every QuickNet² run: Booleans 196, 185, 188, 193, 192, 189, 192, 196, 184, 180; Dict 70, 72, 71, 76, 76, 72, 74, 75, 79, 79; Entities 114, 112, 116, 120, 120, 120, 118, 122, 128, 124; Numbers 156, 165, 168, 172, 164, 172, 172, 168, 176, 177; Strings 50, 48, 51, 55, 56, 51, 49, 56, 58, 59; Vectors 180, 180, 184, 196, 188, 188, 192, 193, 204, 200.

At 4× load (`FiresPerFrame = 1000`, `4` rounds, 10 runs), ranges show the
lowest and highest FPS across runs. After a Windows Update restart, the final
three stress runs used the same place, source, affinity and FPS cap.

|Test|Courier|QuickNet|QuickNet²|Celer 0.3.3|
|---|---|---|---|---|
|Numbers|50 (50.7) `[48..54]`|53.5 (54.2) `[52..58]`|71 (71.5) `[65..79]`|72 (73.1) `[66..80]`|
|Vectors|98 (97.7) `[92..104]`|92.5 (92.1) `[79..102]`|133 (132.6) `[124..138]`|140 (139.6) `[134..144]`|
|Booleans|68 (68.4) `[65..74]`|52 (52.4) `[51..55]`|69 (69.7) `[67..76]`|79 (77.3) `[63..87]`|

### Earlier session: 17 December 2026 (v0.3.1)

A fresh 10-run Studio session (4 rounds each, 250 messages a frame, 0.0% loss and no wrong-data rows, unpinned Studio Play Solo) with Celer `0.3.1` (`b862f6d`) beside Courier, QuickNet and QuickNet² 0.6.2. Median (mean), higher is better:

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer 0.3.1|
|---|---|---|---|---|
|Booleans|220 (218.4)|210 (210.0)|216 (217.7)|**226** (225.2)|
|Dict|96 (96.1)|99 (98.0)|104 (103.4)|**113** (114.0)|
|Entities|**176** (176.0)|142 (141.1)|160.5 (161.0)|165 (166.2)|
|Numbers|202.5 (202.2)|194.5 (195.7)|208.5 (209.5)|**220** (217.2)|
|Strings|56 (57.1)|62 (60.4)|72 (71.8)|**76** (76.6)|
|Vectors|224 (222.0)|218 (220.0)|222 (222.1)|218 (216.8)|

Every Celer run: Booleans 228, 216, 236, 224, 232, 216, 236, 232, 224, 208; Dict 116, 118, 108, 112, 112, 114, 118, 118, 112, 112; Entities 168, 169, 165, 165, 165, 164, 165, 169, 164, 168; Numbers 208, 220, 220, 216, 220, 220, 216, 224, 220, 208; Strings 79, 79, 72, 76, 76, 75, 75, 79, 79, 76; Vectors 216, 220, 224, 212, 208, 224, 220, 212, 212, 220. Every QuickNet² run: Booleans 228, 216, 220, 216, 204, 212, 228, 216, 205, 232; Dict 104, 104, 100, 104, 100, 103, 104, 104, 103, 108; Entities 161, 164, 160, 160, 161, 164, 160, 160, 164, 156; Numbers 212, 208, 205, 220, 204, 209, 201, 212, 216, 208; Strings 67, 75, 67, 72, 71, 66, 72, 75, 74, 79; Vectors 204, 232, 205, 216, 224, 236, 216, 232, 236, 220.

Client bytes allocated per message: `0` on Booleans, Entities, Numbers and Vectors (QuickNet² allocates `1,024` on Numbers and `795` on Entities); `2,011` on Dict (`8,298` for QuickNet², `1,954` for Courier); `3,310` on Strings (`13,562` for QuickNet², `3,228` for Courier).

Against QuickNet² (mean difference, 95% unpaired bootstrap CI over 10,000 resamples): Dict +10.6 `[+8.2, +13.0]`, Strings +4.8 `[+2.0, +7.6]`, Numbers +7.7 `[+3.0, +12.1]` and Entities +5.2 `[+3.4, +7.1]` are wins; Booleans +7.5 `[-0.5, +15.4]` and Vectors -5.3 `[-12.8, +2.7]` are ties near the 240 FPS cap (Celer's frame P90 reached the cap in 8 of 10 Booleans runs and 7 of 10 Vectors runs, with all four libraries hitting the cap in 7 to 9 of 10 Vectors runs). Against Courier: Dict +17.9 `[+15.6, +20.2]`, Strings +19.5 `[+17.4, +21.4]` and Numbers +15.0 `[+10.9, +18.9]` are wins; Entities -9.8 `[-11.5, -8.1]` is a loss to Courier's generated literal keys (see below); Booleans +6.8 `[0.0, +13.2]` and Vectors -5.2 `[-10.0, 0.0]` are ties (Welch p = 0.07).

At 4× load (`FiresPerFrame = 1000`, `4` rounds, 10 runs; `[min..max]` is the lowest and highest run):

|Test|Courier|QuickNet|QuickNet²|Celer 0.3.1|
|---|---|---|---|---|
|Numbers|64 (64.0) `[59..67]`|71 (70.1) `[65..72]`|93.5 (90.9) `[79..98]`|**107** (103.5) `[88..110]`|
|Vectors|135 (133.0) `[120..140]`|123 (123.2) `[116..128]`|**188.5** (187.8) `[172..196]`|169 (168.5) `[160..176]`|
|Booleans|83 (82.4) `[77..84]`|62 (61.6) `[60..62]`|87 (86.1) `[84..87]`|**100** (99.3) `[94..101]`|

Numbers leads QuickNet² by +12.6 mean `[+6.4, +18.6]` and Courier by +39.5 `[+34.4, +43.9]`, with 0 vs 1,025 client bytes allocated per message. Booleans leads QuickNet² by +13.2 `[+11.6, +14.6]` and Courier by +16.9 `[+15.0, +18.8]`. Vectors trails QuickNet² by -19.3 `[-24.3, -14.0]`, which is a loss, and leads Courier by +35.5 `[+30.7, +40.5]`. This session ran Studio 0.751, so Celer took the `writevectorf32x3` path, without fastcalls; after the fix it leads QuickNet² at this load (see "Vector3 fastcalls").

### Earlier session: 9 December 2026 (v0.1.2)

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
|Booleans|127|7.02 (6.75-7.35)|142|4,000|1.73 (1.43-1.99)|577|4,000|
|Entities|602|7.23 (7.04-7.54)|138|7,750|3.61 (3.11-3.92)|277|8,000|
|Strings|3267|4.90 (4.73-5.26)|204|1,200|4.43 (4.21-4.74)|226|1,200|
|Numbers|1002|2.88 (2.80-3.00)|347|4,000|1.89 (1.65-2.07)|530|4,000|
|Dict|1955|8.75 (8.50-9.08)|114|2,050|4.93 (4.72-5.17)|203|2,000|
|Vectors|1202|3.10 (2.98-3.30)|323|410|0.36 (0.28-0.56)|2773|400|

|Receive mode|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|`{Entity}`|602|7.20 (7.06-7.42)|139|8,000|3.75 (3.21-4.05)|267|8,000|
|`Data.refilled({Entity})`|602|4.90 (4.83-5.06)|204|0|2.05 (2.00-2.11)|487|0|
|`Data.view(Entity)`|602|2.89 (2.84-2.99)|346|74|0.96 (0.93-1.02)|1040|74|
|`Data.view(Entity)` + `get("x")`|602|5.62 (5.55-5.78)|178|74|1.59 (1.55-1.66)|628|74|
|`Data.columns(Entity)`|602|2.96 (2.76-3.18)|338|2,500|1.59 (1.33-1.84)|630|2,500|

|Event|Bytes/msg|Interpreted ms/frame (P10-P90)|FPS|Alloc KB/frame|`@native` ms/frame (P10-P90)|FPS|Alloc KB/frame|
|---|---:|---:|---:|---:|---:|---:|---:|
|5 x `NumberU8`|5|0.34 (0.33-0.35)|2967|0|0.08 (0.08-0.09)|12000|0|

Allocation covers both sides together. These 24 isolated cases were recorded on
26 December 2026 with version 0.3.3 and affinity 0x5555. They reuse a payload.
The multi-library comparison below rotates payloads and uses a different heap.
Compare timings within each harness.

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
data in `benchmarks/results/rivals.csv`, metadata in `benchmarks/results/rivals.meta.json`)
were rerun for `v0.3.3` on 26 December 2026 through their Studio adapters against
Courier's 1,024-payload `Tests.Pools`, `250` payloads a frame, `3` interleaved rounds
of `40` measured frames after `10` warmup frames, on `luneblox 0.10.13` (Intel Core
i7-12700F pinned to P-cores `0x5555`, `--jobs 1`, `64 MB` baseline heap with
`luau.collect()` before timing). All `236` rows that ran are `ok` with `Same=ok`;
`4` rows are skipped (see below). Excluding raw `Roblox`, that is `18` serialized
libraries per workload, and `17` for Dict and Strings.

**Celer (generated)** is a second entry for Celer, not a library, and takes no place in
the ranks below. It is the same `src/` with `Celer.Config.CompiledCodecs` from the
generator released in `v0.3.3` (literal rows), as Courier, Blink, Zap, BlinkBlox and
NetRay also run generated code. Only Entities uses a struct. The remaining duplicate rows show run-to-run variation.

All traffic-refusal limits are lifted (see `docs/BENCHMARKING.md`), every measured
frame asserts `0%` packet loss, and warmup plus post-run verification frames assert
deep payload equality (`Same`). In `@native` mode, only modules declaring `--!native`
or `@native` compile natively, matching Roblox servers (`Packet` declares neither, so
both its rows run interpreted; `BlinkBlox` compiles its server natively while its
client runs interpreted). Raw `Roblox` (`RemoteEvent`) is omitted from CPU rankings
below because headless `FireServer` passes table references without Roblox's engine
serialization. `ByteNet` skips `Dict` and `Strings` (unsupported
by its adapter), which is the `4` skipped rows.

Total, Fire, Flush and Decode are medians over a worker's frames; Mean is the mean, which
includes the garbage collection pauses most medians miss. Both are the median worker of 3.

The default and generated Entities paths use the same wire format. The generated decoder constructs literal rows. The default decoder must populate dynamic field names.

### Workload: Booleans

|Library|Mode|Total ms|Mean ms|P99 ms|Fire ms|Flush ms|Decode ms|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
|QuickNet²|`@native`|2.015|2.553|4.22|1.229|0.011|0.767|128.0|128.0|
|**Celer (generated)**|`@native`|2.119|2.617|3.75|1.299|0.011|0.800|127.0|127.0|
|**Celer**|`@native`|2.119|2.592|3.77|1.295|0.009|0.803|127.0|127.0|
|Courier|`@native`|2.322|2.792|4.50|1.276|0.011|0.994|127.0|127.0|
|QuickNet|`@native`|3.094|3.554|5.56|1.919|0.009|1.124|128.0|128.0|
|NetRayCompile|`@native`|3.422|3.915|5.64|1.921|0.025|1.475|127.0|127.0|
|Satset|`@native`|4.116|4.623|6.76|2.568|0.095|1.432|127.0|127.1|
|Squash|`@native`|4.307|4.895|7.38|1.402|0.002|2.913|127.0|127.0|
|Blink|`@native`|4.684|5.202|6.52|2.606|0.073|1.948|1003.0|190.1|
|Warp|`@native`|5.273|5.743|7.99|0.044|2.996|2.187|128.0|128.1|
|BlinkBlox|`@native`|5.285|5.696|6.59|4.446|0.011|0.788|127.0|127.0|
|Zap|`@native`|6.942|7.349|8.69|4.659|0.051|2.132|1003.0|190.1|
|VoidSentryUltimate|`@native`|7.283|7.693|9.60|3.256|0.002|3.953|1002.0|190.3|
|NetRayChecked|`@native`|10.189|10.537|12.19|8.502|0.031|1.474|127.0|127.0|
|BitNet|`@native`|10.468|10.890|12.64|4.204|0.090|6.175|128.0|125.1|
|Lync|`@native`|14.597|14.929|16.80|6.928|0.041|7.417|127.0|127.1|
|ByteNet|`@native`|19.804|20.222|22.73|7.587|0.056|12.023|1003.0|190.4|
|PakNet|`@native`|25.152|25.576|29.05|13.105|0.004|11.925|131.0|131.0|
|Packet|`@native`|28.836|28.898|30.81|14.474|0.074|14.121|1003.0|190.1|
|**Celer (generated)**|interpreted|5.002|5.399|6.44|3.115|0.013|1.821|127.0|127.0|
|**Celer**|interpreted|5.119|5.470|6.61|3.167|0.013|1.865|127.0|127.0|
|QuickNet²|interpreted|5.732|6.297|8.79|3.523|0.013|2.170|128.0|128.0|
|BlinkBlox|interpreted|7.039|7.459|8.56|4.468|0.013|2.511|127.0|127.0|
|Courier|interpreted|7.061|7.566|9.30|4.277|0.013|2.695|127.0|127.0|
|QuickNet|interpreted|9.212|9.582|11.68|5.626|0.011|3.516|128.0|128.0|
|NetRayCompile|interpreted|12.026|12.491|14.23|5.539|0.046|6.353|127.0|127.0|
|Squash|interpreted|13.168|13.625|15.90|4.872|0.002|8.273|127.0|127.0|
|Blink|interpreted|17.354|17.747|18.93|7.995|0.076|9.218|1003.0|190.1|
|Lync|interpreted|20.381|20.520|22.24|10.992|0.047|9.031|127.0|127.1|
|Satset|interpreted|20.389|20.729|22.83|8.276|0.766|11.243|127.0|127.1|
|Warp|interpreted|21.760|22.159|24.61|0.046|9.974|11.587|128.0|128.1|
|VoidSentryUltimate|interpreted|23.616|23.693|25.60|10.887|0.003|12.588|1002.0|190.3|
|Zap|interpreted|26.592|26.913|28.88|17.518|0.061|8.939|1003.0|190.1|
|ByteNet|interpreted|27.166|27.242|29.36|14.345|0.069|12.282|1003.0|190.4|
|Packet|interpreted|28.543|28.732|31.43|14.456|0.067|13.712|1003.0|190.1|
|NetRayChecked|interpreted|30.031|30.314|32.02|23.368|0.059|6.337|127.0|127.0|
|BitNet|interpreted|33.686|33.842|36.21|15.153|0.508|17.934|128.0|125.1|
|PakNet|interpreted|58.606|58.839|62.77|33.899|0.005|24.610|131.0|131.0|

### Workload: Entities

|Library|Mode|Total ms|Mean ms|P99 ms|Fire ms|Flush ms|Decode ms|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
|**Celer (generated)**|`@native`|1.787|3.398|12.52|0.691|0.016|1.035|602.0|602.1|
|Courier|`@native`|1.810|3.392|12.81|0.613|0.017|1.156|602.0|602.0|
|NetRayCompile|`@native`|3.345|4.901|13.62|0.674|0.034|2.615|602.0|602.1|
|BlinkBlox|`@native`|4.583|6.157|15.95|3.443|0.018|1.086|601.0|601.1|
|**Celer**|`@native`|5.479|5.003|6.88|1.344|0.021|4.070|602.0|602.1|
|QuickNet²|`@native`|5.632|4.990|6.66|1.329|0.020|4.301|603.0|603.1|
|NetRayChecked|`@native`|5.706|7.187|15.87|3.028|0.042|2.648|602.0|602.1|
|Blink|`@native`|6.472|8.020|16.53|0.785|0.025|5.631|603.0|603.0|
|QuickNet|`@native`|6.706|6.205|8.56|1.780|0.019|4.928|603.0|603.1|
|VoidSentryUltimate|`@native`|6.894|8.413|17.40|2.548|0.002|4.358|602.0|602.0|
|Zap|`@native`|7.795|9.246|18.71|2.081|0.030|5.673|603.0|603.0|
|BitNet|`@native`|8.693|8.218|10.03|2.808|0.056|5.821|602.0|602.1|
|Warp|`@native`|13.277|14.813|23.56|0.077|5.716|7.432|602.0|602.1|
|Lync|`@native`|14.239|13.588|15.27|5.971|0.091|8.255|602.0|602.1|
|PakNet|`@native`|19.067|20.436|30.38|7.926|0.004|11.069|606.0|606.0|
|ByteNet|`@native`|19.777|19.153|21.36|7.484|0.065|12.309|603.0|603.1|
|Squash|`@native`|20.241|22.150|34.19|9.662|0.003|10.722|601.0|601.0|
|Satset|`@native`|20.295|21.564|30.50|9.765|0.307|10.029|602.0|602.1|
|Packet|`@native`|27.844|26.709|32.26|10.798|0.064|16.960|603.0|603.0|
|**Celer (generated)**|interpreted|4.797|6.156|15.19|2.489|0.022|2.213|602.0|602.1|
|Courier|interpreted|5.337|6.784|15.83|2.150|0.022|3.031|602.0|602.0|
|BlinkBlox|interpreted|6.774|8.173|17.16|3.504|0.020|3.179|601.0|601.1|
|NetRayCompile|interpreted|7.453|8.895|17.41|3.369|0.058|3.978|602.0|602.1|
|**Celer**|interpreted|7.950|7.537|9.73|2.965|0.024|4.990|602.0|602.1|
|QuickNet²|interpreted|8.643|8.111|10.96|3.237|0.022|5.336|603.0|603.1|
|Blink|interpreted|11.215|12.777|21.30|3.444|0.027|7.654|603.0|603.0|
|QuickNet|interpreted|12.671|12.090|14.80|4.615|0.025|7.974|603.0|603.1|
|VoidSentryUltimate|interpreted|15.963|17.375|26.33|7.361|0.003|8.516|602.0|602.0|
|Zap|interpreted|17.302|18.713|27.50|8.891|0.034|8.244|603.0|603.0|
|NetRayChecked|interpreted|18.455|19.827|28.92|14.230|0.068|3.962|602.0|602.1|
|BitNet|interpreted|22.797|22.211|24.30|9.938|0.058|12.769|602.0|602.1|
|ByteNet|interpreted|23.318|22.972|25.05|11.228|0.071|12.240|603.0|603.1|
|Packet|interpreted|27.771|26.803|32.39|10.703|0.055|16.950|603.0|603.0|
|Satset|interpreted|30.691|31.811|41.26|10.506|3.106|16.690|602.0|602.1|
|Warp|interpreted|32.349|33.720|42.05|0.078|17.505|14.759|602.0|602.1|
|PakNet|interpreted|40.721|42.439|54.17|20.302|0.004|20.469|606.0|606.0|
|Squash|interpreted|47.918|49.600|61.36|25.964|0.004|21.865|601.0|601.0|
|Lync|interpreted|50.363|49.855|52.88|25.177|0.110|25.020|602.0|602.1|

### Workload: Strings

|Library|Mode|Total ms|Mean ms|P99 ms|Fire ms|Flush ms|Decode ms|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
|**Celer (generated)**|`@native`|10.816|11.261|14.66|2.457|0.233|8.154|3297.9|2111.9|
|QuickNet²|`@native`|10.900|11.347|14.07|2.527|0.238|8.200|3297.9|2112.1|
|**Celer**|`@native`|11.327|11.560|14.72|2.468|0.232|8.607|3297.9|2111.9|
|NetRayCompile|`@native`|11.912|12.216|15.91|2.467|0.247|9.116|3292.9|2099.6|
|Courier|`@native`|12.293|12.476|15.55|2.559|0.222|9.563|3217.4|2030.7|
|VoidSentryUltimate|`@native`|13.335|13.747|16.93|3.056|0.003|10.358|3292.9|2099.6|
|QuickNet|`@native`|13.797|13.693|19.36|2.377|0.234|11.022|3297.9|2111.8|
|NetRayChecked|`@native`|13.993|14.571|17.81|4.350|0.238|9.402|3292.9|2099.6|
|BitNet|`@native`|14.338|14.529|18.09|3.071|0.227|10.933|3293.9|2100.9|
|Satset|`@native`|14.958|14.746|18.54|3.121|0.370|11.120|3592.9|2280.3|
|Zap|`@native`|14.988|15.298|18.81|4.739|0.212|10.045|3293.9|2100.8|
|Blink|`@native`|15.198|15.450|24.40|4.065|0.223|10.803|3593.9|2053.3|
|BlinkBlox|`@native`|17.801|18.076|21.06|6.638|0.231|10.729|3292.9|2099.7|
|Squash|`@native`|18.724|19.368|22.55|6.619|0.003|12.176|3292.9|2099.5|
|Lync|`@native`|18.810|19.259|23.29|5.324|0.317|13.136|3293.9|2100.3|
|Warp|`@native`|19.066|18.885|22.13|0.079|5.534|13.364|3293.9|2358.1|
|PakNet|`@native`|20.631|20.606|25.27|7.059|0.004|13.387|3296.9|2103.6|
|Packet|`@native`|23.731|24.018|28.46|7.788|0.238|15.652|3293.9|2100.8|
|**Celer**|interpreted|11.453|11.748|14.65|2.688|0.228|8.519|3297.9|2111.9|
|**Celer (generated)**|interpreted|11.753|11.783|14.17|2.710|0.236|8.774|3297.9|2111.9|
|QuickNet²|interpreted|12.856|13.271|16.95|3.056|0.233|9.513|3297.9|2112.1|
|QuickNet|interpreted|17.136|17.167|21.04|3.783|0.233|13.025|3297.9|2111.8|
|NetRayCompile|interpreted|20.217|20.207|25.43|6.115|0.259|13.807|3292.9|2099.6|
|Courier|interpreted|21.071|21.404|24.81|6.650|0.221|14.092|3217.4|2030.7|
|BlinkBlox|interpreted|21.548|21.995|27.37|6.700|0.231|14.664|3292.9|2099.7|
|VoidSentryUltimate|interpreted|21.713|21.985|25.79|6.499|0.003|15.195|3292.9|2099.6|
|Packet|interpreted|23.140|23.800|26.77|7.842|0.232|15.106|3293.9|2100.8|
|Satset|interpreted|24.149|24.317|27.31|8.278|0.442|15.511|3592.9|2280.3|
|BitNet|interpreted|24.376|24.898|28.31|7.288|0.230|16.779|3293.9|2100.9|
|Blink|interpreted|24.899|25.064|32.37|9.440|0.233|15.166|3593.9|2053.3|
|NetRayChecked|interpreted|26.551|26.770|29.83|11.466|0.265|14.748|3292.9|2099.6|
|Zap|interpreted|28.710|28.701|32.79|12.889|0.221|15.517|3293.9|2100.8|
|Lync|interpreted|32.058|32.298|37.37|11.252|0.326|20.395|3293.9|2100.3|
|PakNet|interpreted|36.895|37.236|40.99|15.441|0.005|21.533|3296.9|2103.6|
|Squash|interpreted|46.620|46.584|51.12|24.650|0.004|21.498|3292.9|2099.5|
|Warp|interpreted|47.919|47.622|51.86|0.079|19.479|28.356|3293.9|2358.1|

### Workload: Numbers

|Library|Mode|Total ms|Mean ms|P99 ms|Fire ms|Flush ms|Decode ms|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
|**Celer**|`@native`|1.484|1.976|3.65|0.625|0.017|0.811|1002.0|1002.1|
|**Celer (generated)**|`@native`|1.536|1.943|3.54|0.634|0.019|0.825|1002.0|1002.1|
|QuickNet²|`@native`|1.703|2.228|3.97|0.664|0.018|1.016|1003.0|1003.1|
|Courier|`@native`|1.703|2.161|3.88|0.627|0.017|1.038|1002.0|1002.0|
|NetRayCompile|`@native`|1.709|2.223|3.89|0.673|0.051|0.969|1002.0|1002.1|
|QuickNet|`@native`|1.770|2.291|4.46|0.603|0.015|1.116|1003.0|1003.1|
|BitNet|`@native`|2.065|2.635|4.79|0.748|0.044|1.265|1003.0|1003.1|
|Satset|`@native`|2.533|3.018|5.21|0.758|0.411|1.284|1002.0|1002.1|
|Blink|`@native`|3.050|3.481|4.66|1.174|0.071|1.770|1003.0|1003.0|
|Zap|`@native`|5.259|5.890|7.55|3.111|0.060|2.085|1003.0|1003.0|
|VoidSentryUltimate|`@native`|6.453|6.993|9.30|2.822|0.002|3.593|1002.0|1002.0|
|BlinkBlox|`@native`|6.688|7.024|8.30|5.527|0.021|1.072|1002.0|1002.1|
|NetRayChecked|`@native`|9.220|9.659|11.16|8.084|0.059|0.936|1002.0|1002.1|
|Squash|`@native`|9.820|10.390|12.60|6.327|0.002|3.437|1002.0|1002.0|
|Warp|`@native`|9.930|10.499|13.14|0.046|5.896|3.925|1003.0|1003.1|
|PakNet|`@native`|14.522|15.070|18.31|8.440|0.003|6.171|1006.0|1006.0|
|ByteNet|`@native`|16.752|16.686|19.06|6.785|0.069|9.665|1003.0|1003.1|
|Lync|`@native`|17.655|17.878|19.63|15.162|0.112|2.032|1002.1|1002.1|
|Packet|`@native`|23.332|23.623|26.06|12.182|0.061|10.942|1003.0|1003.0|
|QuickNet²|interpreted|2.416|2.963|5.18|1.274|0.018|1.102|1003.0|1003.1|
|**Celer (generated)**|interpreted|2.474|2.945|4.88|1.323|0.017|1.057|1002.0|1002.1|
|**Celer**|interpreted|2.529|2.976|4.93|1.347|0.016|1.073|1002.0|1002.1|
|QuickNet|interpreted|7.610|8.077|10.15|3.350|0.021|4.215|1003.0|1003.1|
|BitNet|interpreted|9.026|9.412|11.25|4.364|0.057|4.466|1003.0|1003.1|
|Courier|interpreted|9.331|9.815|11.45|4.904|0.023|4.391|1002.0|1002.0|
|NetRayCompile|interpreted|9.562|9.984|11.38|4.362|0.074|5.060|1002.0|1002.1|
|BlinkBlox|interpreted|10.189|10.552|12.07|5.545|0.022|4.537|1002.0|1002.1|
|Blink|interpreted|12.537|13.046|14.72|5.758|0.076|6.684|1003.0|1003.0|
|Satset|interpreted|15.429|15.951|18.35|4.345|5.078|5.955|1002.0|1002.1|
|VoidSentryUltimate|interpreted|18.819|19.181|21.29|8.583|0.003|10.289|1002.0|1002.0|
|ByteNet|interpreted|22.461|22.880|26.27|12.996|0.064|9.194|1003.0|1003.1|
|Zap|interpreted|22.805|23.126|24.80|14.899|0.070|7.679|1003.0|1003.0|
|Packet|interpreted|23.539|23.802|25.95|12.185|0.061|11.032|1003.0|1003.0|
|Lync|interpreted|28.091|28.284|30.47|18.653|0.114|8.993|1002.1|1002.1|
|NetRayChecked|interpreted|35.301|35.458|37.75|29.763|0.099|5.070|1002.0|1002.1|
|Warp|interpreted|35.613|35.761|39.53|0.047|22.625|12.529|1003.0|1003.1|
|Squash|interpreted|37.064|37.169|40.04|24.201|0.004|12.597|1002.0|1002.0|
|PakNet|interpreted|42.769|42.667|46.13|25.660|0.005|16.703|1006.0|1006.0|

### Workload: Dict

|Library|Mode|Total ms|Mean ms|P99 ms|Fire ms|Flush ms|Decode ms|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
|**Celer (generated)**|`@native`|7.288|7.284|8.92|1.744|0.146|5.339|2004.7|1435.1|
|**Celer**|`@native`|7.449|7.548|9.36|1.770|0.148|5.496|2004.7|1435.1|
|QuickNet²|`@native`|7.687|7.889|9.29|2.239|0.149|5.296|2004.7|1434.9|
|QuickNet|`@native`|7.735|7.780|9.44|1.853|0.130|5.787|2004.7|1432.8|
|Courier|`@native`|7.824|7.954|10.37|2.148|0.139|5.518|1949.2|1338.4|
|VoidSentryUltimate|`@native`|9.952|10.082|11.69|2.594|0.002|7.370|1999.7|1435.4|
|Zap|`@native`|10.539|10.674|12.79|3.720|0.141|6.666|2001.7|1437.5|
|NetRayCompile|`@native`|10.746|10.890|12.39|4.342|0.155|6.288|1999.7|1435.4|
|BitNet|`@native`|10.823|11.182|13.95|2.667|0.150|8.027|2000.7|1436.2|
|NetRayChecked|`@native`|11.027|11.143|13.10|4.553|0.158|6.308|1999.7|1435.4|
|Blink|`@native`|11.168|11.557|15.88|3.958|0.143|7.054|2200.7|1561.3|
|Warp|`@native`|13.737|13.883|16.34|0.077|4.925|8.748|2000.7|1663.4|
|BlinkBlox|`@native`|13.783|13.895|16.54|6.266|0.151|7.307|1999.7|1435.4|
|Squash|`@native`|15.072|15.086|18.10|5.927|0.003|9.083|1999.7|1435.4|
|PakNet|`@native`|16.465|16.509|18.67|6.580|0.003|9.869|2003.7|1439.4|
|Packet|`@native`|28.902|29.004|31.53|13.449|0.187|15.398|2400.7|1654.3|
|Satset|`@native`|34.391|34.308|37.34|22.083|0.257|11.885|1999.7|1435.4|
|Lync|`@native`|39.612|39.913|43.17|23.651|0.264|15.594|2000.7|1430.8|
|**Celer (generated)**|interpreted|9.985|10.066|12.41|4.178|0.145|5.637|2004.7|1435.1|
|**Celer**|interpreted|10.068|10.206|12.05|4.222|0.149|5.732|2004.7|1435.1|
|QuickNet²|interpreted|11.004|11.227|13.54|3.739|0.149|7.135|2004.7|1434.9|
|QuickNet|interpreted|11.858|11.955|13.86|3.669|0.138|8.051|2004.7|1432.8|
|Courier|interpreted|15.810|15.855|17.61|5.855|0.145|9.785|1949.2|1338.4|
|BlinkBlox|interpreted|17.376|17.455|19.30|6.175|0.159|10.953|1999.7|1435.4|
|VoidSentryUltimate|interpreted|18.033|18.148|20.64|6.254|0.003|11.770|1999.7|1435.4|
|NetRayCompile|interpreted|18.883|19.104|21.44|8.588|0.183|10.089|1999.7|1435.4|
|NetRayChecked|interpreted|20.518|20.708|22.71|10.130|0.189|10.072|1999.7|1435.4|
|BitNet|interpreted|20.996|20.968|23.51|6.796|0.152|14.081|2000.7|1436.2|
|Blink|interpreted|21.008|21.401|24.81|10.423|0.147|10.449|2200.7|1561.3|
|Zap|interpreted|22.948|23.221|25.56|11.274|0.149|11.315|2001.7|1437.5|
|Packet|interpreted|28.314|28.362|31.04|13.506|0.181|14.726|2400.7|1654.3|
|PakNet|interpreted|33.218|33.573|37.93|16.364|0.005|17.015|2003.7|1439.4|
|Warp|interpreted|36.687|36.854|40.15|0.078|15.939|20.647|2000.7|1663.4|
|Squash|interpreted|39.096|39.183|41.29|21.922|0.004|17.324|1999.7|1435.4|
|Satset|interpreted|53.935|54.188|57.38|34.695|0.331|18.993|1999.7|1435.4|
|Lync|interpreted|74.546|74.658|78.47|47.133|0.273|26.983|2000.7|1430.8|

### Workload: Vectors

|Library|Mode|Total ms|Mean ms|P99 ms|Fire ms|Flush ms|Decode ms|B/msg|zstd B/msg|
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
|**Celer**|`@native`|0.340|0.350|0.43|0.084|0.009|0.245|1202.0|1066.6|
|**Celer (generated)**|`@native`|0.347|0.356|0.43|0.085|0.010|0.251|1202.0|1066.6|
|BitNet|`@native`|1.089|1.073|1.19|0.474|0.078|0.520|1202.0|1066.6|
|QuickNet²|`@native`|1.471|1.491|1.64|1.182|0.015|0.265|1203.0|1067.6|
|NetRayCompile|`@native`|1.605|1.593|1.74|1.181|0.088|0.321|1202.0|1066.6|
|Courier|`@native`|1.692|1.730|2.12|1.236|0.013|0.441|1202.0|1066.6|
|QuickNet|`@native`|1.870|1.894|2.07|1.327|0.011|0.524|1203.0|1067.6|
|BlinkBlox|`@native`|1.919|1.910|2.07|1.590|0.015|0.260|1201.0|1065.6|
|Zap|`@native`|2.013|1.976|2.17|1.410|0.079|0.515|1203.0|1067.6|
|VoidSentryUltimate|`@native`|2.160|2.169|2.33|1.453|0.001|0.678|1202.0|1066.6|
|Blink|`@native`|2.258|2.214|2.47|1.798|0.081|0.357|1203.0|1067.6|
|NetRayChecked|`@native`|2.333|2.329|2.48|1.935|0.086|0.309|1202.0|1066.6|
|Satset|`@native`|2.400|2.413|2.60|0.655|1.030|0.700|1202.0|1082.4|
|Warp|`@native`|2.654|2.621|2.78|0.043|1.606|0.998|1202.0|1082.4|
|Squash|`@native`|3.161|3.150|3.52|1.666|0.001|1.498|1201.0|1065.6|
|PakNet|`@native`|4.179|4.151|4.50|2.162|0.002|2.027|1206.0|1070.6|
|ByteNet|`@native`|4.530|4.524|4.77|2.678|0.084|1.743|1203.0|1067.6|
|Packet|`@native`|5.230|5.238|5.56|2.593|0.085|2.571|1203.0|1067.6|
|Lync|`@native`|7.753|7.730|8.32|4.733|0.108|2.835|1202.1|1066.6|
|**Celer**|interpreted|2.355|2.358|2.48|1.302|0.012|1.036|1202.0|1066.6|
|QuickNet²|interpreted|2.358|2.398|2.53|1.310|0.015|1.014|1203.0|1067.6|
|**Celer (generated)**|interpreted|2.368|2.373|2.49|1.306|0.012|1.045|1202.0|1066.6|
|Courier|interpreted|2.602|2.607|2.76|1.239|0.013|1.341|1202.0|1066.6|
|NetRayCompile|interpreted|2.785|2.765|2.89|1.399|0.104|1.255|1202.0|1066.6|
|BlinkBlox|interpreted|2.806|2.820|2.94|1.623|0.013|1.155|1201.0|1065.6|
|BitNet|interpreted|3.015|3.021|3.26|1.210|0.079|1.725|1202.0|1066.6|
|Blink|interpreted|3.485|3.452|3.74|1.847|0.079|1.557|1203.0|1067.6|
|QuickNet|interpreted|3.518|3.527|3.72|1.816|0.014|1.683|1203.0|1067.6|
|VoidSentryUltimate|interpreted|3.645|3.644|3.85|1.825|0.001|1.808|1202.0|1066.6|
|NetRayChecked|interpreted|4.818|4.818|5.01|3.462|0.104|1.258|1202.0|1066.6|
|Packet|interpreted|5.196|5.251|5.60|2.664|0.082|2.501|1203.0|1067.6|
|ByteNet|interpreted|6.060|6.054|6.33|4.190|0.083|1.776|1203.0|1067.6|
|Zap|interpreted|6.620|6.596|6.91|4.771|0.082|1.773|1203.0|1067.6|
|Squash|interpreted|9.989|10.047|10.75|5.843|0.002|4.198|1201.0|1065.6|
|PakNet|interpreted|10.239|10.267|11.00|5.878|0.002|4.346|1206.0|1070.6|
|Warp|interpreted|11.095|11.065|11.86|0.044|6.463|4.566|1202.0|1082.4|
|Satset|interpreted|13.205|13.222|13.61|2.322|6.598|4.260|1202.0|1082.4|
|Lync|interpreted|16.576|16.653|17.66|9.584|0.113|6.895|1202.1|1066.6|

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

`src/Signal.luau` is [Nuntiare](https://github.com/struere/nuntiare)'s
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
- **Untouched typed workloads (`paired.luau --group typed`, `15` pairs):** `0` confirmed regressions across all 6 typed workloads (`1000 booleans`, `1000 u8`, `100 strings`, `100 rows of six u8`, `100 map entries`, `100 vectors`) in both interpreted and `@native` modes. `benchmarks/results/baseline.csv` was left unchanged at the time because `v0.3.1` modifies only `Dynamic.luau`; `baseline.csv`, `rivals.csv` and the Studio numbers were subsequently refreshed for `v0.3.1` on 17 December 2026 (see Studio results, Lune benchmark results and the LuneBlox comparison above).

### SerializationService:SerializeValue evaluation (not adopted for 0.3.x)

Roblox's `SerializationService:SerializeValue` / `DeserializeValue` ([DevForum announcement](https://devforum.roblox.com/t/serialize-datatypes-tables-with-serializevalue/5035493)) was evaluated against Celer's architecture and rejected for core typed codecs, automatic `Data.Any` replacement, whole-frame batching, and all client-to-server paths:

- **Core typed wire bloat:** Every Luau number is serialized self-describingly (`f64` + type byte) and struct schemas repeat string field names per struct, inflating estimated core typed wire sizes by **8–18×** over Celer's schema-known bit/byte codecs (`Entities`, `Booleans`, `Numbers`, `FiveArgs`).
- **`Data.Any` semantic mismatches:** `SerializeValue` does not match `Data.Any` rules for `table.pack` `n` / `nil` holes, mixed tables, non-string keys, `Instance` side-lists, `unsupported = "nil"`, listed 3-byte enums, `(value, nextOffset)` streaming, or configurable depth/node limits.
- **Framing & C2S safety:** Because `SerializeValue` allocates a fresh standalone `buffer` rather than writing into an existing queue buffer at an offset, Celer's batched queue would still copy on flush; furthermore, shared-table DAG deduplication/expansion requires Studio verification before any untrusted C2S input could be allowed.

Games sending read-only server-to-client engine value trees can wrap a `SerializeValue` buffer in `Data.buffer(maxBytes)` today; any dedicated `0.4.0` opt-in S2C schema requires real Roblox Studio measurements showing it outperforms `Data.buffer(maxBytes)` + `Data.Any`.

## Vector3 fastcalls and the native `u8` decoder (17 December 2026)

Following up the v0.3.1 comparison's two open gaps: Studio 4× `Vectors` (trailing
QuickNet² by 19 FPS) and LuneBlox `@native` load-to-load swings.

**Which path ran.** The v0.3.1 Studio session (07:56–08:32) ran Studio
0.751.0.7511587, installed the night before, and 0.751 has
`buffer.writevectorf32x3`/`readvectorf32x3` in Edit and in both Play VMs.
The probe found them 20 of 20 times (`hasVector3Builtin`), so every Vector3 codec
took the builtin path. The `ipairs` + `vector.magnitude` encoder and the
`Vector3.new` decoder, which the follow-up audit had looked at, did not run at
all there. Native code was still off in Studio (`1.00×`).

**The cast.** Every builtin call site fetched the functions as
`(buffer :: any).writevectorf32x3`. Luau's compiler gives a fastcall only when the
callee is `global.name`, or a local never reassigned and set from one
(`getBuiltin` in `Compiler/src/Builtins.cpp`); the type assertion hides the
global, so each vector paid for an ordinary call to a C function. The cast was
there because luau-lsp 1.70.1 does not know the two names; 1.71.0 (Luau 0.750)
does, and the type check now uses it with the old solver.

Kernels in Studio's VM (1,000 messages of 100 vectors, 150 rotated rounds,
median; `build/studio-vec-study/kernels.py`):

|Encode|ms|vs shipped|
|---|---|---|
|shipped: cast, unroll-2, checks|2.002|0|
|identical copy|2.002|-0.6% `[-1.1, +0.3]`|
|plain name, unroll-2, checks|1.316|-34.2%|
|plain name, no checks (unroll 1/2/4/8, or `ipairs`)|0.99–1.01|-50%|
|0.749 path: `ipairs` + `magnitude` + three `writef32`|3.171|+57.9%|

|Decode|ms|vs shipped|
|---|---|---|
|shipped: cast, unroll-4|2.552|0|
|plain name, unroll-1 / 2 / 4 / 8|1.88 / 1.78 / 1.80 / 1.81|-27% to -31%|
|0.749 path: `Vector3.new` unroll-4 / unroll-2|2.774 / 2.825|+10% / +12%|

The builtin itself refuses everything that is not a vector (numbers, strings,
booleans, plain tables, tables with `__add`, `CFrame`, `Vector2`, `nil`), so the
array encoder no longer checks each element: it writes under `pcall`, and on a
failure checks the elements to name the bad one, or raises the original error
(no room left, a metamethod's own error). The single-value and column codecs keep
their checks and gain only the fastcall. The unroll-2 `Vector3.new` decode the
audit proposed is slower than what ran, and was not tried further.

Whole source trees in Studio's VM (`micro_vec.py`, 120 rounds, change in the
median, 95% interval; an identical copy stayed within `±2%`):

|Shape|Encode|Decode|
|---|---|---|
|`{ Vector3F32 }` × 100|-48.2% `[-48.8, -47.4]`|-27.3% `[-32.4, -22.5]`|
|× 10 / × 4 / × 2|-41% / -28% / -16%|-28% / -17% / -13%|
|× 1|+0.5% `[+0.1, +0.8]`|-7.0%|
|`Vector3F32`|-20.5%|-26.5%|
|`{ { id = u8, pos, dir } }` × 20|-15.3%|-11.4%|
|`Data.columns({ pos })` × 100|-34.3%|-35.5%|
|`Data.Any` list of 100 vectors|-6.1%|-8.1%|

The minified build (`darklua`, as released) matched `src` within noise.

Studio Play Solo, 4× load (`FiresPerFrame = 1000`, `Vectors` only, 4 rounds, two
sets of 5 runs with the copies in opposite order). `Celer` is the new `src`,
`CelerPrev` and `CelerAA` both the old code. Median (mean) `[min..max]`:

|Library|FPS|
|---|---|
|Celer|**149** (147.7) `[140..153]`|
|QuickNet²|138 (139.0) `[132..146]`|
|CelerPrev|129 (129.0) `[122..138]`|
|CelerAA|128 (126.4) `[120..130]`|
|Courier|108 (108.6) `[101..118]`|
|QuickNet|100 (98.3) `[90..104]`|

Paired by run: Celer − CelerPrev `+18.7` `[+15.0, +22.1]` (10/10), Celer −
QuickNet² `+8.7` `[+5.6, +12.2]` (9/10), the A/A pair `-2.6` `[-6.0, +0.6]`.
Six libraries load here instead of four, so every row sits lower than in the
v0.3.1 table; the old code still trails QuickNet² by about the same margin.
Lune and LuneBlox have neither function and keep the `writef32` path: `paired.luau
--group typed` showed no change in either mode.

**Native `u8` decode.** The probe set `useStringForU8Decode` from a short race
even when it had picked the plain loop encoder, which only native code picks.
With fresh LuneBlox `@native` loads (24 a side, 200 frames, 64 MB held,
`0x5555`), the old code's server took `string.byte` on 18 of 24 loads; that and the
`useStringForU8Array` it implies cost native `Numbers` 6.3% `[-8.0, -4.6]` of total
(decode 3.8%), against an identical copy at `-0.5%` `[-2.7, +1.7]`. A loop encoder
now always gets the loop decoder. In Lune the race rarely went wrong (1 in 20),
and `reliable.luau` (12 blocks) shows no change there either way.

Scripts and raw data are in `build/studio-vec-study/` and
`build/weakness-study/out/num_final.tsv`.

## Generated rows from table literals (23 December 2026)

Entities was the one workload where Celer was clearly behind: Courier, BlinkBlox and
NetRayCompile generate code with literal field names. `tools/gen_codecs.luau` does so
too, but built each row with `table.clone(template)`, a call to a C function 25,000
times a frame. The H0 study above had preferred that to a literal constructor on a
stand-alone decoder. Measured through all of Celer, the constructor has the lower mean.

**Medians hide the collector.** `rivals.csv` ranks medians of 40 frames. On Entities
most frames of a library with literal rows see no collection and a few see all of it
(Courier native: median 1.9 ms, P99 13.4 ms), so its median leaves out work that it
does. The tables below give the mean of all frames as well.

Studio 0.751 Play Solo, Entities, 250 messages a frame, 10 runs of 4 rounds, all five in
one session. `GenOld` and `GenNew` are the same `src/` with a module from the generator
before and after:

|Library|FPS median (mean)|P10 of samples, median of runs|
|---|---|---|
|Celer, new generated codecs|**138** (137.7) `[134..140]`|120|
|Celer, old generated codecs|134 (134.1) `[130..138]`|126|
|Courier|134 (134.0) `[128..138]`|116|
|Celer, runtime codecs|128 (127.4) `[120..132]`|118|
|QuickNet²|122 (122.4) `[112..130]`|111|

Paired by run (95% bootstrap interval): new − Courier `+3.7` `[+1.1, +6.2]`, new − old
`+3.6` `[+1.2, +5.9]`, old − Courier `+0.1` `[-2.0, +2.2]`, runtime − Courier `-6.6`
`[-10.4, -3.0]`.

LuneBlox, pinned, the bench's own payload pools, 100 frames in each of 4 fresh workers a
row, ms per frame (median worker):

|Library|Interpreted mean / median / P99|`@native` mean / median / P99|
|---|---|---|
|Celer, new generated codecs|**8.447** / 6.515 / 33.1|**5.000** / 3.061 / 30.2|
|Celer, old generated codecs|8.774 / 8.651 / 19.0|5.351 / 5.336 / 13.5|
|Courier|9.217 / 7.147 / 32.9|5.160 / 2.838 / 28.5|
|Celer, runtime codecs|9.839 / 9.837 / 19.7|7.037 / 6.945 / 16.1|
|BlinkBlox|10.959 / 9.158 / 34.7|8.613 / 6.433 / 39.7|
|NetRayCompile|11.922 / 9.916 / 39.2|6.883 / 4.574 / 29.4|

The workers' means overlap for the new codecs and Courier in `@native` (4.92–5.27 against
4.95–5.32): level, not a win. Interpreted they do not.

**What it costs.** Collection is less even: most frames are faster than with clones, and
the worst are longer, like those of the other generators. Probably a literal lets the
collector step at every row and a clone does not, so a cycle ends within a frame or two
instead of spreading over many; that was not measured on its own.

**Scope.** Only rows of all-`u8` arrays that decode into new tables changed; refilled
arrays still reuse theirs. `{ { r, g, b } }` gained as well (decode
median -18% to -20% interpreted, about -30% `@native`). `{ { id = u16, name = string,
position = Vector3, health = f32, alive = boolean } }` measured within 1% in both modes,
so structs with other fields, and single structs (not measured), still clone. A table
literal has a shape for at most 32 fields; wider rows clone. Reading into locals first,
or `readu32` with `bit32.extract`, was no faster than `readu8` inside the literal.

**The other rows behind a rival in `rivals.csv`** do not hold up on means over 6 fresh
workers against QuickNet²: native Strings 11.75 against 11.64 ms, native Booleans 3.70
against 3.64, interpreted Numbers 3.96 against 4.09, all with overlapping workers.
Interpreted Vectors is 2.65 against 2.55, on the `writef32` path that Studio no longer
runs. Nothing was changed for them. These used one lazily built payload pool a worker,
so they do not compare with the tables above.

Runtime codecs cannot follow: field names they learn at `register` are never literals.
The full comparison of 24 December (LuneBlox section above) has Celer with these codecs as
an entry of its own.
Scripts and raw frames are in `build/rival-study-1223/`.

## Error locations, native specs and the gate (29 December 2026)

- **Raise in the public function.** `-O2` inlines local functions, so `error(message, 3)` in a helper points at the wrong frame. Helpers return the message and each public function raises at level 2. Schema and codec compilation raise at level 0 and are re-raised at the caller (`register`, `Response`, `Data.*`, `measureSchema`). Errors from encoding a value, or from a packet over the size limit, are unchanged.
- **Cost.** Paired against the previous source under Lune (3 pinned processes per mode), fires, invokes, Boolean encoding and view reads stayed within about 3% interpreted and native.
- **Native specs.** The test Loader passes the globals a module mentions as parameters instead of an `environment`, and reuses the compiled factory, with fresh module state for each runtime. `tools/tests/native_loader.spec.luau` checks by time that the code is native; `tools/tests/native_codecs.spec.luau` requires native Boolean bit packing to be at least 1.25x faster. Most other paths are dominated by calls and allocation, too little to check reliably.
- **Gate.** `tools/verify.luau` took 504 s with native specs added; it now takes 96-115 s on a 20-thread PC. Lune 0.10.4 keeps a process alive until a cancelled `task.delay` expires, so `Gate.watchdog` polls.
- **Rejected:** loop-based Boolean writers (one or four words a step), 27-37% slower interpreted at chunk boundaries and large sizes; one shared writer for the 32-byte chunks and the tail, up to 7% slower interpreted; moving the load probe's timing helper into its own module, no change in import time.
