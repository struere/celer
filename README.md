# Celer

Celer is a runtime-schema networking library for Roblox: events and functions
declared with Luau schemas, batched into one buffer per frame, with codecs
built once per event when it is registered.

Release: [v0.3.4](https://github.com/struere/celer/releases/tag/v0.3.4) · [Docs & benchmarks](https://struere.github.io/celer/)

## Install

Download `Celer.rbxm` (minified, with `--!native` hints and Luau types preserved) or `Celer-source.rbxm` (readable source) from [GitHub Releases](https://github.com/struere/celer/releases) and put it in `ReplicatedStorage` under the name `Celer`.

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

Courier's throughput benchmark in one pinned Studio Play Solo session
(26 December 2026, Celer `0.3.3`). Median FPS over 10 runs of four rounds
at 250 messages per frame. Higher is better. Studio’s frame rate cap was set to 240 FPS.

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer 0.3.3|
|---|---|---|---|---|
|Booleans|196|160|190.5|192|
|Dict|67|70|74.5|80|
|Entities|133|109|120|125|
|Numbers|149|156|170|172|
|Strings|45|46|53|56|
|Vectors|192|190.5|190|184|

At 4× load (1,000 messages per frame), Celer recorded `Numbers` at **72** FPS (`73.1` mean), `Vectors` at **140** FPS (`139.6` mean), `Booleans` at **79** FPS (`77.3` mean).
All 360 results had zero loss and correct payloads. See the
[full Studio results](docs/DESIGN.md#studio-results) for means and ranges.

## Multi-library benchmark (LuneBlox)

Headless comparison of Celer against 18 networking libraries (`Courier`, `QuickNet`,
`QuickNet²`, `BlinkBlox`, `Blink`, `Zap`, `NetRayCompile`, `NetRayChecked`, `ByteNet`,
`Packet`, `Warp`, `Satset`, `BitNet`, `Lync`, `PakNet`, `Squash`, `VoidSentryUltimate`,
plus raw `Roblox` excluded from CPU ranks because headless `FireServer` skips engine
serialization), `250` payloads/frame on `luneblox 0.10.13` (i7-12700F P-cores,
median ms/frame across 3 rounds, lower is better, `0%` loss, `Same` verified,
`v0.3.3`, 26 December 2026):

| Test | Celer (interp / `@native`) | #1 Serialized (interp) | #1 Serialized (`@native`) | Celer B/msg (zstd) |
|---|---|---|---|---:|
| Booleans | **5.12 ms** / 2.12 ms | **Celer** (5.12) | QuickNet² (2.02) | 127 (127) |
| Entities | 7.95 ms / 5.48 ms | Courier (5.34) | Courier (1.81) | 602 (602) |
| Entities, [generated codecs](#large-struct-arrays) | **4.80 ms** / **1.79 ms** | **Celer** (4.80) | **Celer** (1.79) | 602 (602) |
| Strings | **11.45 ms** / 11.33 ms | **Celer** (11.45) | QuickNet² (10.90) | 3298 (2112) |
| Numbers | 2.53 ms / **1.48 ms** | QuickNet² (2.42) | **Celer** (1.48) | 1002 (1002) |
| Dict | **10.07 ms** / **7.45 ms** | **Celer** (10.07) | **Celer** (7.45) | 2005 (1435) |
| Vectors | **2.35 ms** / **0.34 ms** | **Celer** (2.35) | **Celer** (0.34) | 1202 (1067) |

The generated Entities row substitutes Celer with compiled codecs for the
default entry. ByteNet skips Dict and Strings. Close medians can change order
between processes. See the mean and P99 columns for the cost of GC pauses.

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
| `{ Entity }` | 3.75 | a new array of new tables |
| `Data.refilled({ Entity })` | 2.05 | the same tables, refilled: copy what you keep |
| `Data.refilled({ Entity })` + `CompiledCodecs` | 1.0 | the same pooled tables with literal-key generated codecs (64 MB Lune) |
| `Data.columns(Entity)` | 1.59 | one array per field (a different wire format) |
| `Data.view(Entity)` | 0.96 | a read-only view of the buffer, decoded on `get` or `each` |

Reading one field (`x`) through `view:get(i, "x")` costs `1.59 ms` total native
(`5.62 ms` interpreted), while iterating all six fields with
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
modules, interpreted and as native code, and verifies both built models. One
spec runs as native code with `lune run tests/Spec/<name>.spec.luau --native`.
To run just the public API type fixtures, use `lune run tools/typecheck.luau`.

## Documentation site

CI builds and publishes the Astro Starlight documentation site and interactive
benchmark explorers to GitHub Pages from `main`. To build or preview it locally
(Node 22+), then open `public/index.html` (or use the dev server):

```sh
cd tools/site
npm ci
npm run build   # syncs docs, builds static public/, and checks every link/anchor
npm run dev     # local dev preview
```

The pages and chart datasets come from this README, `docs/`,
`examples/player-state/`, `CHANGELOG.md`, and
`benchmarks/results/{baseline,rivals,studio-core,studio-4x}.csv`.

## License

MIT. See [LICENSE](LICENSE).
