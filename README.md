# Celer

Celer is a runtime-schema networking library for Roblox: events and functions
declared with Luau schemas, batched into one buffer per frame, with codecs
built once per event when it is registered.

Release: [v0.1.2](https://gitlab.com/adiont/iterum/celer/-/releases/v0.1.2) · [Docs & benchmarks](https://celer-03641a.gitlab.io/)

## Install

Download `Celer.rbxm` (minified, with `--!native` hints and Luau types preserved) or `Celer-source.rbxm` (readable source) from [GitLab Releases](https://gitlab.com/adiont/iterum/celer/-/releases) and put it in `ReplicatedStorage` under the name `Celer`.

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

A shared module declares the events, so both sides register the same schemas:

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
session, higher is better. Studio caps at 240 and the bench counts in steps
of 4.

|Test|Courier|QuickNet|QuickNet² 0.6.2|Celer|
|---|---|---|---|---|
|Booleans|224|204|222|228|
|Dict|100.5|98|100|114|
|Entities|176|143|164|170.5|
|Numbers|198|194.5|212|216|
|Strings|64|61|71.5|76|
|Vectors|228|222|228|226|

Celer wins Dict (+13.5) and Strings (+4.5), leads Numbers (+4, with 0 vs 1,024
bytes per message client allocation) and Booleans (+4 median / +7.2 mean, near
the 240 frame cap), and draws Vectors at the cap. At 4× `Vectors` load (1,000
messages a frame, below the 240 FPS ceiling, 10 Studio runs), Celer `0.1.1` leads
at **127** FPS (`124.4` mean) vs QuickNet² `116`, Courier `114`, Celer `0.1.0`
`112`, and QuickNet `107`. At 4× `Booleans` load (1,000 messages a frame, below
the 240 FPS ceiling, 10 Studio runs), Celer `0.1.2` leads at **86** FPS (`84.3`
mean) vs Celer `0.1.1` `81`, QuickNet² `74`, Courier `74`, and QuickNet `54`.
Courier still leads Entities by 5.5 because its
generated code writes literal field names into bytecode; Celer beats QuickNet²
by 6.5 and the receive modes below go past that floor. Every run and the
measurements behind this are in [docs/DESIGN.md](docs/DESIGN.md#studio-results).

## Large struct arrays

A `{ Struct }` argument builds one table per element on receive. When that is the
cost that matters, these keep the allocation down (100 entities of six `u8`
fields, 250 messages a frame, `@native` ms per frame from the Lune benchmark):

| Schema | ms/frame | What the listener gets |
| --- | ---: | --- |
| `{ Entity }` | 3.9 | a new array of new tables |
| `Data.refilled({ Entity })` | 2.3 | the same tables, refilled: copy what you keep |
| `Data.columns(Entity)` | 2.5 | one array per field (a different wire format) |
| `Data.view(Entity)` | 1.0 | a read-only view of the buffer, decoded on `get` |

Reading one field of every element through a view costs 2.8 ms in total.

## Docs

- [docs/API.md](docs/API.md): methods, schemas, receive modes and limits.
- [docs/DESIGN.md](docs/DESIGN.md): architecture, security and measurements.
- [docs/BENCHMARKING.md](docs/BENCHMARKING.md): comparing against Courier and
  others, and the Lune benchmark.

## Tooling

[Rokit](https://github.com/rojo-rbx/rokit) pins Lune, Darklua and Argon in
`rokit.toml`:

```sh
rokit install
```

## Testing

Specs run under Lune from the repository root:

```sh
find tests -type f -name '*.spec.luau' | sort | xargs -n 1 lune run
```

## Documentation site

CI publishes the docs and benchmark charts to GitLab Pages from `main`. To build
it locally (Python 3), then open `public/index.html`:

```sh
pip install -r tools/site/requirements.txt
python tools/site/build.py
mkdocs build --strict -f tools/site/mkdocs.yml
```

The pages come from this README, `docs/`, `CHANGELOG.md` and
`benchmarks/results/baseline.csv`.

## License

MIT. See [LICENSE](LICENSE).
