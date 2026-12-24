# Celer

Celer is a runtime-schema networking library for Roblox: events and functions
declared with Luau schemas, batched into one buffer per frame, with codecs
built once per event when it is registered.

Release: [v0.3.3](https://gitlab.com/adiont/iterum/celer/-/releases/v0.3.3) · [Docs & benchmarks](https://celer-03641a.gitlab.io/)

## Install

Download `Celer.rbxm` (minified, with `--!native` hints and Luau types preserved) or `Celer-source.rbxm` (readable source) from [GitLab Releases](https://gitlab.com/adiont/iterum/celer/-/releases) and put it in `ReplicatedStorage` under the name `Celer`.

Coming from `v0.1.2`? [Upgrading from 0.1.2](docs/UPGRADING.md) covers the move.

Or build from source:

```sh
rokit install
darklua process src build/src -c .darklua.json5
argon build default.project.json -o build/Celer-source.rbxm   # readable source
```

For the minified build, as CI makes it:

```sh
mkdir -p build/minified && cp default.project.json build/minified/ && cp -r build/src build/minified/src
argon build build/minified/default.project.json -o build/Celer.rbxm
```

## Quick start

A shared ModuleScript declares the events, so both sides register the same schemas:

```lua
-- ReplicatedStorage.Net
local Celer = require(game:GetService("ReplicatedStorage").Celer)
local Data = Celer.Data

return {
	Move = Celer:register("Move", Data.Vector3F32, Data.NumberU8),
	Ask = Celer:register("Ask", Data.String):Response(Data.Boolean),
}
```

```lua
-- server
local Net = require(game:GetService("ReplicatedStorage").Net)

Net.Move.OnServerEvent:Connect(function(player, position, flags)
	Net.Move:FireAllExcept(player, position, flags)
end)
Net.Ask.OnServerInvoke = function(player, text)
	return text == "hi"
end
```

```lua
-- client
local Net = require(game:GetService("ReplicatedStorage").Net)

Net.Move.OnClientEvent:Connect(function(position, flags) end)
Net.Move:FireServer(Vector3.zero, 1)
local ok = Net.Ask:InvokeServer("hi")
```

Calls go out together at the end of the frame. [docs/API.md](docs/API.md) lists
every method, schema, receive mode and limit.

## Example, schema check and upgrading

- [Player state example](examples/player-state/README.md): a small game with
  checked input, a public snapshot, private replies and a request that can fail.
- [Schema check](docs/SCHEMA_CHECK.md): a command that finds events a client and a
  server declare differently, before you start the game.
- [Upgrading from 0.1.2](docs/UPGRADING.md): what to change, and which schemas
  need both sides replaced together.

## Finding large payloads

`Celer:measure` and `Celer:measureSchema` report the exact bytes a call would
take and which fields take them.

```lua
-- What a value would take on the wire, and which fields take it. Sends nothing.
print(Celer:measureSchema(Data.Any, inventory):Format())
```

See [measuring payloads](docs/API.md#measuring-payloads).

## Runtime stats and directional types

Use `Celer:stats()` to inspect runtime drops and timeouts, set
`Celer.Config.MaxBytesPerFrame` to bound per-player inbound traffic per server
frame, and type server/client modules separately with directional aliases:

```lua
Celer.Config.MaxBytesPerFrame = 16384

local Move: Celer.ServerEvent<Vector3, number> =
	Celer:register("Move", Data.Vector3F32, Data.NumberU8)

local stats = Celer:stats()
if stats.FrameCapDrops > 0 then
	warn("frame cap drops:", stats.FrameCapDrops)
end
```

See [Runtime counters](docs/API.md#runtime-counters) and [Types](docs/API.md#types).

## Coming from QuickNet

The shapes you already use are the same:

| You use | In Celer |
| --- | --- |
| `register(name, ...types)` | `Celer:register(name, ...schemas)` |
| `:Response(...types)` | the same |
| `InvokeServer`, `InvokeClient`, `OnServerInvoke`, `OnClientInvoke` | the same |
| `FireServer`, `FireClient`, `FireAllClients`, `FireAllExcept` | the same |
| `Data.Buffer`, `Instance`, `String`, `Boolean`, `EnumItem`, `NumberU8`, `NumberU32`, `NumberI8`, `NumberF32`, `{ Data.String }` | the same names |
| `Data.StringLong` | `Data.String` (16 KB by default; `Data.string(max)` for another limit) |

Check these when you switch:

- Both sides must run the same library: the wire format is Celer's own.
- An invoke that fails or times out returns nothing; it does not raise.
- Register every event on the server. A client's `register` yields until it has.
- A call that arrives before a listener is connected is discarded.
- `Data.Instance` carries Instances only. Tables and strings need their own
  schemas.
- One copy of Celer serves one DataModel. A package that is cloned per player
  must set `CelerLocalRemotes` on its copy (see
  [Packages that are cloned](docs/API.md#packages-that-are-cloned)).

## Performance

Courier's throughput bench in Roblox Studio, FPS, median of 10 runs in one
session (17 December 2026, Celer `0.3.1`), higher is better. Studio caps at 240
and the bench counts in steps of 4.

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer|
|---|---|---|---|---|
|Booleans|220|210|216|226|
|Dict|96|99|104|113|
|Entities|176|142|160.5|165|
|Numbers|202.5|194.5|208.5|220|
|Strings|56|62|72|76|
|Vectors|224|218|222|218|

Celer wins Dict (+10.6 mean over QuickNet², 95% CI `[+8.2, +13.0]`), Strings
(+4.8, `[+2.0, +7.6]`) and Numbers (+7.7, `[+3.0, +12.1]`) over both QuickNet²
and Courier, and beats QuickNet² on Entities (+5.2, `[+3.4, +7.1]`). Booleans
and Vectors are ties near the 240 cap (Booleans `+7.5 [-0.5, +15.4]`, Vectors
`-5.3 [-12.8, +2.7]` against QuickNet²), with 0 vs 1,024 bytes per message
client allocation on Numbers. Courier leads Entities by 9.8 (`[8.1, 11.5]`)
because its generated code writes literal field names into bytecode; with
[generated codecs](#large-struct-arrays) of its own, Celer leads it by 3.7
(`[+1.1, +6.2]`, a separate 10-run session on 23 December 2026). Under 4×
load (1,000 messages a frame, 10 Studio runs), Celer leads `Numbers` at **107**
FPS (`103.5` mean) vs QuickNet² `93.5` and Courier `64`, and `Booleans` at **100**
FPS (`99.3` mean) vs QuickNet² `87` and Courier `83`, while `Vectors` at `169`
FPS (`168.5` mean) trails QuickNet² `188.5` and leads Courier `135`. In 0.3.2
the Vector3 codecs call Studio 0.751's buffer vector builtins as fastcalls: in a
separate 10-run 4× `Vectors` session Celer 0.3.2 ran at **149** FPS against
QuickNet² `138` and 0.3.1's `129` (see the
[changelog](CHANGELOG.md#032---2026-12-17)). Every run and the measurements behind
this are in
[docs/DESIGN.md](docs/DESIGN.md#studio-results).

## Multi-library benchmark (LuneBlox)

Headless comparison of Celer against 18 networking libraries (`Courier`, `QuickNet`,
`QuickNet²`, `BlinkBlox`, `Blink`, `Zap`, `NetRayCompile`, `NetRayChecked`, `ByteNet`,
`Packet`, `Warp`, `Satset`, `BitNet`, `Lync`, `PakNet`, `Squash`, `VoidSentryUltimate`,
plus raw `Roblox` excluded from CPU ranks because headless `FireServer` skips engine
serialization), `250` payloads/frame on `luneblox 0.10.13` (i7-12700F P-cores,
median ms/frame across 3 rounds, lower is better, `0%` loss, `Same` verified,
`v0.3.2`, 24 December 2026):

| Test | Celer (interp / `@native`) | #1 Serialized (interp) | #1 Serialized (`@native`) | Celer B/msg (zstd) |
|---|---|---|---|---:|
| Booleans | **5.15 ms** / 2.12 ms | **Celer** (5.15) | QuickNet² (2.05) | 127 (127) |
| Entities | 8.03 ms / 5.21 ms | Courier (5.19) | Courier (2.14) | 602 (602) |
| Entities, [generated codecs](#large-struct-arrays) | **4.58 ms** / **1.75 ms** | **Celer** (4.58) | **Celer** (1.75) | 602 (602) |
| Strings | **12.06 ms** / 11.19 ms | **Celer** (12.06) | QuickNet² (11.13) | 3298 (2112) |
| Numbers | 2.55 ms / **1.55 ms** | QuickNet² (2.42) | **Celer** (1.55) | 1002 (1002) |
| Dict | **10.17 ms** / **7.22 ms** | **Celer** (10.17) | **Celer** (7.22) | 2005 (1435) |
| Vectors | 2.37 ms / **0.35 ms** | QuickNet² (2.30) | **Celer** (0.35) | 1202 (1067) |

Celer ranks among 17 serialized libraries on Dict and Strings (`ByteNet` skips
both) and among 18 on the other workloads. The generated row is Celer with
`Celer.Config.CompiledCodecs` set (0.3.3's generator), as Courier and others also generate code; the
default is `#4` on Entities. Identical code differs by about 4% between rows here, so
`@native` Booleans and Strings are ties. Medians leave out most garbage collection
pauses: by mean, generated Entities is `6.10` / `3.42 ms` against Courier's `6.71` /
`3.58`, where the `@native` lead is within what other runs found to be level.

All 19 libraries are also wired into `bench-courier.rbxl` in the benchmark suite
for Studio runs via `python tools/studio/bench.py --libs all`. Complete per-library
timings (`Fire`, `Flush`, `Decode`, `Total`, `FPS`, wire bytes) are in
[docs/DESIGN.md](docs/DESIGN.md#multi-library-headless-comparison-luneblox) and
[benchmarks/results/rivals.csv](benchmarks/results/rivals.csv).

## Large struct arrays

A `{ Struct }` argument builds one table per element on receive. When that is the
cost that matters, these keep allocation down (100 entities of six `u8` fields,
250 messages a frame, `@native` ms per frame from the Lune benchmark and `64 MB`
full-Celer measurements):

| Schema | ms/frame | What the listener gets |
| --- | ---: | --- |
| `{ Entity }` | 3.8 | a new array of new tables |
| `Data.refilled({ Entity })` | 2.1 | the same tables, refilled: copy what you keep |
| `Data.refilled({ Entity })` + `CompiledCodecs` | 1.0 | the same pooled tables with literal-key generated codecs (64 MB Lune) |
| `Data.columns(Entity)` | 1.7 | one array per field (a different wire format) |
| `Data.view(Entity)` | 1.0 | a read-only view of the buffer, decoded on `get` or `each` |

Reading one field (`x`) through `view:get(i, "x")` costs `1.6 ms` total native
(`5.7 ms` interpreted), while iterating all six fields with
`for i, id, x, y, z, vx, vy in view:each("id", "x", "y", "z", "vx", "vy") do`
avoids per-row tables and cuts decode time by `3.0x–3.6x` compared with
`view:get`. For hot struct schemas that must return plain tables, generate an
optional lookup module with `lune run tools/gen_codecs.luau --declarations ... --out ...`
and assign `Celer.Config.CompiledCodecs` before `register` (same wire format and
schema hashes). For arrays of all-`u8` structs of up to 32 fields this is what puts Celer ahead of
Courier in Studio: 138 FPS against 134, and 128 without it (medians of 10 runs).

## Docs

- [docs/API.md](docs/API.md): methods, schemas, receive modes and limits.
- [docs/UPGRADING.md](docs/UPGRADING.md): moving on from 0.1.2.
- [docs/SCHEMA_CHECK.md](docs/SCHEMA_CHECK.md): comparing two sets of declarations.
- [examples/player-state](examples/player-state/README.md): a working example.
- [docs/DESIGN.md](docs/DESIGN.md): architecture, security and measurements.
- [docs/CODEC_EXPERIMENTS.md](docs/CODEC_EXPERIMENTS.md): shared codecs, packed arguments
  and the payload profiler, with what was tried and not kept.
- [docs/BENCHMARKING.md](docs/BENCHMARKING.md): comparing against Courier and
  others, and the Lune benchmark.

## Tooling

[Rokit](https://github.com/rojo-rbx/rokit) pins Lune, Darklua, Argon and luau-lsp in
`rokit.toml`:

```sh
rokit install
```

## Testing

Run the release checks from the repository root on Windows, macOS, or Linux
with the pinned Rokit tools:

```sh
lune run tools/verify.luau
```

This checks the public types, runs the specs against source and minified
modules, and verifies both built models. To run just the public API type
fixtures, use `lune run tools/typecheck.luau`.

## Documentation site

CI builds and publishes the Astro Starlight documentation site and interactive
benchmark explorers to GitLab Pages from `main`. To build or preview it locally
(Node 22+), then open `public/index.html` (or use the dev server):

```sh
cd tools/site
npm ci
npm run build   # syncs docs, builds static public/, and checks every link/anchor
npm run dev     # local dev preview
```

The pages and chart datasets come from this README, `docs/`,
`examples/player-state/`, `CHANGELOG.md`, and
`benchmarks/results/{baseline,rivals,studio-core,studio-4x,studio-vectors-4x}.csv`.

## License

MIT. See [LICENSE](LICENSE).
