# Celer

Celer is a runtime-schema networking library for Roblox: events and functions
declared with Luau schemas, batched into one buffer per frame, with codecs
built once per event when it is registered.

Release: [v0.3.1](https://gitlab.com/adiont/iterum/celer/-/releases/v0.3.1) · [Docs & benchmarks](https://celer-03641a.gitlab.io/)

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
session (9 December 2026, Celer `0.1.2`), higher is better. Studio caps at 240
and the bench counts in steps of 4.

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer|
|---|---|---|---|---|
|Booleans|220|202|216|212|
|Dict|97|96|98|111|
|Entities|175|140|164|168|
|Numbers|192|192|212|212|
|Strings|58.5|56|67|71.5|
|Vectors|220|224|226|228|

Celer wins Dict (+13 median over QuickNet², 95% CI `[+7.2, +13.7]` on the mean)
and Strings (+4.5), beats QuickNet² on Entities (+4), and ties QuickNet² on
Numbers (212 each, with 0 vs 1,024 bytes per message client allocation), Vectors
(at the 240 cap) and Booleans (within run-to-run noise of about 9%). Courier
leads Entities by 7 and Booleans by 8 because its generated code writes literal
field names into bytecode. Under 4× load (1,000 messages a frame, 10 Studio
runs), Celer leads `Numbers` at **102.5** FPS (`101.1` mean) vs QuickNet² `89`
and Courier `64`, a gap that is a tie at 250 messages, and `Vectors` is a tie
within noise (Celer `136`, QuickNet² `140`, Courier `131`). At 4× `Booleans`
load, Celer `0.1.2` led at **86** FPS (`84.3` mean) vs Celer `0.1.1` `81`,
QuickNet² `74`, Courier `74`, and QuickNet `54` in an earlier session. Every run
and the measurements behind this are in
[docs/DESIGN.md](docs/DESIGN.md#studio-results).

## Multi-library benchmark (LuneBlox)

Headless comparison of Celer against 18 networking libraries (`Courier`, `QuickNet`,
`QuickNet²`, `BlinkBlox`, `Blink`, `Zap`, `NetRayCompile`, `NetRayChecked`, `ByteNet`,
`Packet`, `Warp`, `Satset`, `BitNet`, `Lync`, `PakNet`, `Squash`, `VoidSentryUltimate`,
plus raw `Roblox` excluded from CPU ranks because headless `FireServer` skips engine
serialization), `250` payloads/frame on `luneblox 0.10.13` (i7-12700F P-cores,
median ms/frame across 3 rounds, lower is better, `0%` loss, `Same` verified):

| Test | Celer (interp / `@native`) | #1 Serialized (interp) | #1 Serialized (`@native`) | Celer B/msg (zstd) |
|---|---|---|---|---:|
| Booleans | **5.27 ms** / 2.28 ms | **Celer** (5.27) | QuickNet² (2.21) | 127 (127) |
| Entities | 8.13 ms / 5.56 ms | Courier (5.26) | Courier (1.89) | 602 (602) |
| Strings | **11.36 ms** / **10.31 ms** | **Celer** (11.36) | **Celer** (10.31) | 3298 (2112) |
| Numbers | 2.57 ms / **1.63 ms** | QuickNet² (2.55) | **Celer** (1.63) | 1002 (1002) |
| Dict | **10.35 ms** / **7.27 ms** | **Celer** (10.35) | **Celer** (7.27) | 2005 (1435) |
| Vectors | 2.44 ms / **0.34 ms** | QuickNet² (2.36) | **Celer** (0.34) | 1202 (1067) |

All 19 libraries are also wired into `bench-courier.rbxl` in the benchmark suite
for Studio runs via `python tools/studio/bench.py --libs all`. Complete per-library
timings (`Fire`, `Flush`, `Decode`, `Total`, `FPS`, wire bytes) are in
[docs/DESIGN.md](docs/DESIGN.md#hardening-runtime-stats-and-dispatchcodec-polish-16-december-2026) and
[benchmarks/results/rivals.csv](benchmarks/results/rivals.csv).

## Large struct arrays

A `{ Struct }` argument builds one table per element on receive. When that is the
cost that matters, these keep allocation down (100 entities of six `u8` fields,
250 messages a frame, `@native` ms per frame from the Lune benchmark and `64 MB`
full-Celer measurements):

| Schema | ms/frame | What the listener gets |
| --- | ---: | --- |
| `{ Entity }` | 3.7 | a new array of new tables |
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
schema hashes).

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
`benchmarks/results/{baseline,rivals}.csv`.

## License

MIT. See [LICENSE](LICENSE).
