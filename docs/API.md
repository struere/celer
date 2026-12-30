# Celer API

- [Setup](#setup)
- [Events](#events)
- [Functions](#functions)
- [Listeners](#listeners)
- [Schemas](#schemas)
- [Receive modes](#receive-modes)
- [Types](#types)
- [Measuring payloads](#measuring-payloads)
- [Limits and what happens at them](#limits-and-what-happens-at-them)

## Setup

```lua
local Celer = require(ReplicatedStorage.Celer)
local Data = Celer.Data
```

Require one shared copy of the module. A second copy in the same DataModel
raises, because both would assign event ids on the same remotes.

### Packages that are cloned

A package that carries its own copy of Celer and is cloned several times (a GUI
given to each admin, say) can keep each copy's remotes inside that copy. Set the
attribute before requiring it, on both server and client:

```lua
local module = script.Parent.Celer
module:SetAttribute("CelerLocalRemotes", true)
local Celer = require(module)
```

Copies then share nothing, and destroying a copy removes its remotes. Both sides
must require the same instance. A client only sees a copy that replicates to it:
inside one player's `PlayerGui`, use `FireClient` for that player, not
`FireAllClients`.

Do not connect your own listeners to Celer's remotes. Roblox keeps what
reaches a remote before anything listens and hands all of it to the first
listener that connects, so a script that connects before Celer's client takes
the server's early calls: an `InvokeClient` sent then times out. (A transport
A/B that counted bytes this way lost the first request of a session.)

| Member | Meaning |
| --- | --- |
| `Celer:register(name, ...schemas)` | Declares an event whose arguments follow `schemas`. Both sides register the same name with the same schemas. At most 255 names. On a client it yields until the server has registered the name. |
| `Celer:flush()` | Sends everything queued now instead of at the end of the frame. |
| `Celer.Config` | See [Limits](#limits-and-what-happens-at-them). |
| `Celer.Data` | Schema values and constructors. |
| `Celer:stats()` | [Read-only `Stats` snapshot](#runtime-counters) of dropped packets, decode errors, rate limits, early drops and invoke timeouts. |
| `Celer.VERSION` | Version string. |

A client whose schemas or `:Response(...)` do not match the server's, or that
leaves out its `:Unreliable()`, gets an error naming the event. That event then
ignores incoming calls and raises when fired or invoked. A call the client cannot
decode also takes the calls behind it in the same packet with it. Adding
`:Unreliable()` that the server does not have raises at that call, or, if the
client was already waiting when the server registered, just after it. The
[schema check](SCHEMA_CHECK.md) finds all of these before you start the game.

Set `Celer.Config.ClientRegisterTimeout` on the client to give
each `register` call a deadline in seconds while waiting for the server's event
ID. The default is `nil`, which waits indefinitely. When the deadline
expires, the error names the event and the client can register it again. It can
also do so after cancelling the thread that was waiting.

## Events

Calls are queued and sent once per frame, in order, as one packet per
destination where they fit.

If encoding a call raises, earlier valid calls keep their place in the queue.
If a payload runs code that calls `Celer:flush()` while Celer writes a packet,
that packet stays open until the next flush. Already sealed packets and other
queues can still send. Trying to write another call to the same destination
and channel while its packet is being written raises an error.

If the underlying remote raises while sending a packet, Celer continues with
the remaining packets, including other channels and players. It reports the
first error at the end of the flush. A manual `Celer:flush()` raises it to the
caller. A failed packet is never retried automatically.

| Method | Side | Meaning |
| --- | --- | --- |
| `event:FireServer(...)` | client | Send to the server. |
| `event:FireClient(player, ...)` | server | Send to one `Player`. Rejects non-`Player` Instances, primitives, and (in live Roblox) table stand-ins. |
| `event:FireClients(players, ...)` | server | Send to a list of `Player`s. Validates the whole list before queueing to any recipient. |
| `event:FireAllClients(...)` | server | Send to everyone. |
| `event:FireAllExcept(player, ...)` | server | Send to everyone but one. |
| `event.OnServerEvent` | server | [Signal](#listeners) of `(player, ...)`. |
| `event.OnClientEvent` | client | Signal of `(...)`. |
| `event:Unreliable()` | both | Send on the unreliable remote: no ordering or delivery guarantee, 900 bytes a packet. Call it on both sides, right after `register`. Returns the event. |
| `event:SetRateLimit(maxCalls, windowSeconds)` | server | Calls per player per window (default window 1 s). `nil` removes it. Returns the event. |

Sending to a departed `Player` does nothing. Fake table players are still accepted in offline harnesses where `typeof(game) ~= "Instance"`.

## Functions

`register(...):Response(...schemas)` turns an event into a function: the first
schemas are the arguments, `Response`'s are the return values.

```lua
local Ask = Celer:register("Ask", Data.String):Response(Data.Boolean)
```

| Member | Side | Meaning |
| --- | --- | --- |
| `fn:InvokeServer(...)` | client | Call the server and yield for the results. |
| `fn:InvokeClient(player, ...)` | server | Call one `Player` and yield for the results. Rejects non-`Player` Instances, primitives, and (in live Roblox) table stand-ins; only that player can answer. |
| `fn:TryInvokeServer(...)` | client | Yield for a result with a `Success` field. |
| `fn:TryInvokeClient(player, ...)` | server | Same result, for a call to one `Player` (same target checks as `InvokeClient`). |
| `fn.OnServerInvoke = function(player, ...) end` | server | The server's handler. It may yield. |
| `fn.OnClientInvoke = function(...) end` | client | The client's handler. |
| `fn:SetResponseTimeout(seconds)` | both | How long this side waits for answers (default 10). |
| `fn:SetRateLimit(maxCalls, windowSeconds)` | server | As for events. |

An invoke returns **nothing** when the handler is missing or raises, the results
do not fit the response schemas, the call is rate limited, the wait times out, or
the player leaves. Handler errors (with a traceback) and unencodable replies
also emit a warning on the handler's side while sending the failure sentinel.
Check for `nil` if `nil` is not a valid result. Functions are always reliable.

Use the `TryInvoke` methods when an empty response or a `nil`
result is valid. On success, `Count` includes nils and `:Unpack()` returns the values
in schema order.

```lua
local result = Ask:TryInvokeServer("hi")
if result.Success then
    local answer = result:Unpack()
    print(answer)
else
    warn(result.Reason)
end
```

`Reason` is `"Timeout"` if the caller's deadline elapsed, `"PlayerLeft"`
if the target of a server-to-client invoke departed, or `"RemoteFailed"`
if the peer signalled failure. A missing handler, handler error, rate limit,
and unencodable response share that last reason. A local argument that fails
to encode still raises at the call site.

## Listeners

`OnServerEvent` and `OnClientEvent` have:

| Method | Behaviour |
| --- | --- |
| `Connect(fn)` | Runs `fn` on its own thread, like an `RBXScriptSignal` listener. If `fn` yields, the other listeners and the rest of the packet carry on without it. An error is warned with a traceback and does not skip other listeners or later calls. |
| `ConnectAsync(fn)` | The same as `Connect`. Kept so existing code keeps working. |
| `Once(fn)` | Like `Connect`, for the next call only. The connection is already disconnected when `fn` starts. |
| `Wait()` | Yields until the next call and returns its arguments. |

`Connect`, `ConnectAsync` and `Once` return a connection with `Disconnect()` and
`Connected`. `Disconnect` may be called more than once. There is no
`ConnectParallel`: listeners run serially, never in an Actor's parallel phase.

**Timing.** Calls from the network start their listeners as soon as Celer reads
them. Celer's RemoteEvent callback is itself a signal listener, so the engine
has already applied the place's `SignalBehavior` when that callback begins.
Within a packet, each listener
starts in connection order and runs until it returns or first yields before the
next listener or call starts. A listener that yields resumes later, alongside
the calls after it.

**Script lifetime.** Unlike an `RBXScriptSignal` connection, a Celer connection is
not disconnected when the script that made it is destroyed, and connections
made inside a listener are not tied to that script. Disconnect them when the
script ends, for example in character scripts that run again on respawn.

Each dispatch visits the listeners connected when that dispatch began.
Disconnecting a listener before its turn skips it. A listener added inside
a callback can receive the next call, including a nested fire.

**A call that arrives while its event has no listener is discarded**, unlike a
RemoteEvent, which queues it. Connect before yielding. (Calls for an event the
client has not registered yet are held; see
[Limits](#limits-and-what-happens-at-them).)

**In 0.1.2**, a yielding `Connect` or `Once` listener holds up the remaining calls
in its packet, and only `ConnectAsync` runs on its own thread as described here. Code that relies on one call finishing before
the next starts must now queue that work explicitly. Copy any `Data.refilled`
values you need after yielding. The next call can overwrite them while the
listener is suspended.

## Schemas

Sizes are bytes on the wire for one value. Each packet starts with a 2-byte
call count. Up to 255 consecutive calls to the same event share a 2-byte
header. A function request or reply has its own 3-byte header.

### Numbers

Integers are clamped to their range, NaN becomes 0, and fractions are cut toward
zero.

| Schema | Bytes | Range |
| --- | ---: | --- |
| `Data.NumberU8` / `U16` / `U32` | 1 / 2 / 4 | 0 to 255 / 65,535 / 4,294,967,295 |
| `Data.NumberI8` / `I16` / `I32` | 1 / 2 / 4 | -128 to 127 / -32,768 to 32,767 / -2^31 to 2^31-1 |
| `Data.VarUInt32` | 1–5 | 0 to 4,294,967,295. Values 0–127 fit in one byte. |
| `Data.VarInt32` | 1–5 | -2^31 to 2^31-1. ZigZag encoding puts -64 through 63 in one byte. |
| `Data.NumberF16` | 2 | about 3 significant digits; up to 65,504; magnitudes from 65,520 become infinity |
| `Data.NumberF32` | 4 | about 7 significant digits |
| `Data.NumberF64` | 8 | any Luau number |
| `Data.fixed(min, max, bits?)` | 1, 2 or 4 | `bits` 8, 16 (default) or 32 evenly spaced steps from `min` to `max`, clamped |

### Basic values

| Schema | Bytes | Notes |
| --- | --- | --- |
| `Data.Boolean` | 1 | In arrays and columns, 8 per byte. |
| `Data.String` | length + 1, or length + 5 from 255 bytes up | Up to `MaxStringLength`. |
| `Data.string(max)` | the same | Its own length limit. |
| `Data.Buffer`, `Data.buffer(max)` | the same | Up to `MaxBufferLength`. |
| `Data.Instance` | 2 | The Instance travels beside the buffer. `nil` is allowed; an Instance the receiver cannot see arrives as `nil`, and a missing Instance used as a map or `Data.Any` table key skips that entry cleanly instead of failing the packet. |
| `Data.EnumItem` | 2 + enum name + item name | Any enum. Use `Data.literal` to send a few known items in 1 byte. |
| `Data.literal(...)` | 1 (2 past 256 options) | Exactly one of the listed values. |
| `Data.optional(T)` | 1, plus `T` when present | |
| `Data.flags(...names)` | 1 byte per 8 names, rounded up | Packs 1–32 unique, nonempty names in declaration order. Both peers must use the same order. |

For example, `Data.flags("jump", "sprint", "crouch")` encodes
`{ sprint = true }` in one byte. It decodes to
`{ jump = false, sprint = true, crouch = false }`. Sending an unknown
field or a non-boolean value raises.

### Roblox datatypes

| Schema | Bytes | Notes |
| --- | ---: | --- |
| `Data.Vector2F32` / `Vector2F16` | 8 / 4 | |
| `Data.Vector3F32` / `Vector3F16` | 12 / 6 | |
| `Data.CFrameF32` / `CFrameF16` | 24 / 12 | Position and axis-angle rotation. |
| `Data.Color3` / `Color3F32` | 3 / 12 | `Color3` is 8 bits a channel, clamped to 0-1. |
| `Data.BrickColor` | 2 | |
| `Data.UDim` / `UDim2` | 8 / 16 | |
| `Data.NumberRange` | 8 | |
| `Data.Rect` | 16 | |
| `Data.Vector2int16` / `Vector3int16` | 4 / 6 | |
| `Data.Region3int16` | 12 | |
| `Data.Faces` / `Axes` | 1 | |

Send each value as its schema's type. With `U8EncodeMode = "auto"` and
`FastPathMode = "auto"`, `NumberU8` arrays and columns accept numeric strings such
as `"65"` consistently across all auto-selected writers (`"char"`, `"lut"`, and
`"loop"`); explicit `"lut"` or `"loop"` require numbers. In `FastPathMode = "string"`
(or `"auto"` when `string.pack` wins the load probe), `{ Data.String }` arrays and
string columns of up to 512 items coerce numbers to their decimal text (`5` arrives
as `"5"`), while `"loop"` requires strings.

### Containers

| Schema | Bytes | Notes |
| --- | --- | --- |
| `{ T }` | 2 + elements | Up to `MaxArrayLength`. Booleans take 1 bit each; string arrays add 1 byte, and 4 per 512 strings. |
| `Data.array(T, max, min?)` | the same | Its own length limits. |
| `{ field = T, ... }` | the fields | A struct. Field names are not sent. |
| `{ [K] = V }` | 2 + pairs | Up to `MaxMapLength`. A string-to-`NumberU8` map adds 1 byte, plus 4 when all keys are 255 bytes or shorter. |
| `Data.map(K, V, max)` | the same | Its own limit. |
| `Data.tuple(A, B, ...)` | the items | A fixed-position array. |
| `Data.union(tag, { Name = fields, ... })` | 1 + that variant's fields | A tagged table: `value[tag]` picks the variant. Up to 256; `{}` is a variant with no fields. |

### Values whose type varies

Everything in this section is new in 0.2.0.

| Schema | Bytes | Notes |
| --- | --- | --- |
| `Data.oneOf(A, B, ...)` | 1 + the chosen schema | 2 to 256 schemas. Each value is sent with the first one that carries it unchanged. |
| `Data.Any` | 1 + the value | Any value listed below, including nested tables. |
| `Data.any({ enums = { ... } })` | the same | `Data.Any`, with the items of up to 64 listed enums in 3 bytes each. |
| `Data.any({ unsupported = "nil" })` | the same | `Data.Any` that sends a value it has no form for as `nil` instead of raising. Combines with `enums`. |

**`Data.oneOf`** picks a schema by the value's type and then by declaration
order, so list smaller schemas first. A schema carries a value unchanged when an
integer is in range, a string or buffer is within its length, or the value
survives the schema's rounding. `-0` counts as 0. `Data.oneOf(Data.NumberU8, Data.NumberU16,
Data.NumberF64)` sends 5 in 2 bytes, 300 in 3 and 0.1 in 9. A `Data.literal`
takes only its listed values.

When no schema of a value's type carries it unchanged, the last one of that type
takes it with its usual rounding and clamping:
`Data.oneOf(Data.NumberU8, Data.String)` sends 300 as 255. End the list with
`Data.Any` and such values go to `Data.Any` instead. A value whose type has no
schema raises, and so does `nil` unless there is a `Data.Instance` or `Data.Any`
to carry it; wrap the whole `Data.oneOf` in `Data.optional` for that. One schema
may describe tables (use `Data.union` to tell tables apart). `register` raises
if a schema can never be chosen, such as `Data.NumberU8` after
`Data.NumberF64`. The order of the schemas is part of the wire format.

**`Data.Any`** sends a type byte, then the value:

| Value | Bytes |
| --- | --- |
| `nil`, `true`, `false` | 1 |
| integers 0 to 255 / to ±32,767 / to ±2^31 | 2 / 3 / 5 |
| other numbers | 5 when a 32-bit float holds them exactly (NaN and infinities too), else 9 |
| string, buffer | 2 + length, or 6 + length from 255 bytes up |
| `Vector3` / `Vector2` | 13 / 9 |
| `CFrame` | 13 without rotation, else 49 |
| `Color3`, `UDim`, `UDim2`, `BrickColor`, `NumberRange`, `Rect`, `Vector2int16`, `Vector3int16`, `Region3int16`, `Faces`, `Axes` | 1 + its `Data` schema's size (`Color3` as `Color3F32`) |
| `EnumItem` | 3 for an item of a listed enum, else 3 + enum name + item name |
| `Ray`, `Region3`, `PhysicalProperties` | 25 |
| `NumberSequence` / `ColorSequence` | 2 + 12 / 16 per keypoint |
| `NumberSequenceKeypoint` / `ColorSequenceKeypoint` | 13 / 17 |
| `DateTime` | 9 |
| `TweenInfo` | 24 |
| `Font` | 5 + the family's length |
| `Instance` | 3, beside the buffer as with `Data.Instance` |
| table | 2 + its items (6 + from 255 items). Values from index 1 up to the first `nil` are sent as a list; any other keys follow as key-value pairs (1 or 5 bytes more for their count). `table.pack(a, b, c)` is a list of three plus `n`, and keeps any `nil`s. |

Every value comes back exactly. Functions, threads, userdata and other Roblox
types (such as `Content`, `OverlapParams` or `SecurityCapabilities`) raise, and
so does a table that contains itself. `PhysicalProperties.AcousticAbsorption`
arrives only when both sides have it.

**Unsupported values.** `Data.any({ unsupported = "nil" })` sends those values
as `nil`, as a RemoteEvent does, instead of raising: a list item keeps its place
as a `nil`, a table value drops out, and a pair whose key is one is left out. A
table that contains itself still raises. Use it to forward values you do not
control, such as every property of an engine object. It changes only what the
sender writes, so it is not part of the schema; the default is
`unsupported = "error"`.

**Listed enums.** `Data.any({ enums = { Enum.KeyCode, Enum.UserInputType } })`
sends an item of a listed enum as its tag and its `Value`, so
`Enum.KeyCode.Space` takes 3 bytes instead of 15. Other enums still work,
by name. Both sides must list the same enums in the same order: the list is part
of the schema, so a difference is reported as a schema mismatch. Tables arrive as new
tables without metatables. Prefer typed schemas where you can: they are smaller,
faster and check what a client sends. `Data.Any` from a client is checked only
against the limits below.

## Receive modes

A `{ Struct }` argument makes a table per element on every call. These avoid
that. DESIGN.md has the measurements.

**`Data.refilled(schema)`** (a struct, or an array of structs) hands the listener
the same tables every time, overwritten by the next call of that event from
anyone. Each listener sees its own call's values when it starts. Copy what you
keep, and do not read them after yielding: the next call may already have
overwritten them. The wire format is the plain one, so only the receiving side
needs it. On interpreted runtimes, 6-field all-`u8` arrays batch reads through
`string.byte` (5 rows per call), allocating one transient buffer string per
message (~150 KB/fr across 250 × 100 rows) with no per-row struct tables; `@native`
runtimes read directly with zero per-call allocation.

**`Data.view(struct, max?)`** (an array of a fixed-size struct) hands the
listener a read-only view of the packet and decodes on access. The wire format is
that of `{ struct }`. Field values are checked when read, so a bad value from a
client raises at `get` or `each`. A `View` retains a reference to the packet buffer,
so iterate or copy rows in the listener rather than holding the `View` across frames.

```lua
view:len()                   -- number of rows
view:get(i, "x")             -- one field
view:each("x", "y")          -- row iterator: index, requested fields (no table allocation)
view:readInto(i, scratch)    -- fill a table you own
view:toTable(i)              -- a new table for one row
```

Use `view:each(field1, ...)` when reading multiple fields per row (up to 6 all-`u8`
or 3 mixed fields are specialized without packing intermediate tables); for reading
just a single field on `@native` servers, `for i = 1, view:len() do view:get(i, "x") end`
avoids generic-loop closure overhead.

**`Data.columns(struct, max?)`** sends one array per field. Both sides must
declare it, and the sender passes columns of equal length:

```lua
local Positions = Celer:register("Positions", Data.columns({ id = Data.NumberU16, at = Data.Vector3F32 }))
Positions:FireAllClients({ id = { 1, 2 }, at = { Vector3.zero, Vector3.one } })
```

## Measuring payloads

`Celer:measure` says how many bytes a call would take, and where
they go. It sends and queues nothing.

```lua
Celer.Config.KeepSchemas = true   -- before registering, to see inside arguments
local Shop = Celer:register("Shop", Data.Any)

local report = Celer:measure(Shop, items)   -- or Celer:measure("Shop", items)
print(report:Format())
```

```
Shop: 137 bytes (1 in every call, 136 for this value), 0 Instances
  alone in a packet: 141 bytes
  values 36, tags 16, lengths 10, keys 75
  1 (Any): 137
    [] (Any): 135 in 3
      rarity (Any): 46 in 3
      name (Any): 37 in 3
      price (Any): 28 in 3
      id (Any): 18 in 3
  repeated 3 times, 21 bytes: "rarity"
  ...
```

Over half of that is key names. `Celer:measureSchema(schema, value)` measures a value
without an event, also outside a running game, so you can try another schema:

```lua
local Item = { id = Data.NumberU16, name = Data.String, price = Data.NumberU16,
    rarity = Data.literal("Common", "Rare") }
print(Celer:measureSchema({ Item }, items).Bytes)   --> 33
```

Use `measureSchema` for a function's response, too.

| Field | Meaning |
| --- | --- |
| `Success`, `Reason` | `Measurement` is `MeasurementOk \| MeasurementFailed`: when `Success` is `false`, `Reason` is the error sending would raise and the other fields are absent. Check `if report.Success then` before reading `Bytes` and the other fields. |
| `Bytes` | The arguments, encoded. Exactly what this call adds to a packet, without framing. |
| `FixedBytes`, `VariableBytes` | The least any value of the schema takes, and the rest. |
| `InstanceCount` | Instances sent beside the buffer. Each takes 2 bytes in it, 3 in `Data.Any`; what Roblox sends for the reference itself is not known. |
| `Type`, `OwnBytes` | Set by `measureSchema`; `nil` from `measure`. `Type` is the schema's type name, and `OwnBytes` the bytes of the value that are in none of its `Fields`: tags and lengths. |
| `Framing` | `Packet` (2 bytes, once a packet), `Call` (3 for a function; 2 for an event, shared by up to 255 calls of it in a row), the packet's `Limit`, and whether this call `Fits` in one. `nil` from `measureSchema`. |
| `Values`, `Tags`, `Lengths`, `Keys` | Where the bytes go; they add up to `Bytes`. Tags say which type, variant or `nil` follows. Keys are map keys with their own tags and lengths. |
| `Fields` | One entry an argument, or a struct's fields from `measureSchema`: `Name`, `Type`, `Bytes`, `Count`, `OwnBytes` (in none of its own `Fields`) and `Fields`. The items of an array are added up under `[]`. |
| `Strings` | Up to 32 strings that were sent more than once, largest first: `Text`, `Count`, `Bytes`. |
| `:Format(depth?)` | The report as text, with fields down to `depth` levels (default 3). |

- **Without `KeepSchemas`** an event remembers how to encode its arguments but not what
  they are called: `Fields` then has one entry an argument with its size, and
  `Values` to `Keys` and `Strings` are `nil`. The setting keeps each event's schema in
  memory, so leave it off in a released game.
- **These are buffer sizes, not bandwidth.** Roblox compresses, adds its own framing and
  sends Instances separately.
- A value is read once, as sending reads it, and again if it needs a larger buffer. Each
  call makes a buffer of at least 64 KB: use it while developing, not every frame.

## Types

`register` returns `any`: Luau cannot work out argument types from schema values.
Annotate the result to have calls and listeners checked and completed:

```lua
local Move = Celer:register("Move", Data.Vector3F32, Data.NumberU8) :: Celer.Event<Vector3, number>
local Ask = Celer:register("Ask", Data.String):Response(Data.Boolean) :: Celer.Function<(string), (boolean)>

-- Separate directional types for server and client modules:
local MoveServer: Celer.ServerEvent<Vector3, number> = Move
local AskServer: Celer.ServerFunction<(string), (boolean)> = Ask
```

Also exported: `Celer.ServerEvent<A...>`, `Celer.ClientEvent<A...>`,
`Celer.ServerFunction<A..., R...>`, `Celer.ClientFunction<A..., R...>`,
`Celer.Signal<A...>`, `Celer.Connection`, `Celer.View<T>`,
`Celer.Config`, `Celer.Stats`, `Celer.Data`, `Celer.Schema`,
`Celer.Measurement`, `Celer.MeasurementOk`, `Celer.MeasurementFailed` and
`Celer.MeasuredField`. Prefer the server/client aliases when typing each side
separately. `Measurement` is a union on `Success`, so strict Luau narrows after
`if report.Success then`. The annotation is your claim; nothing checks it
against the schemas.

## Limits and what happens at them

Set `Celer.Config` before registering events: codecs capture the length limits
when `register` runs. Unknown keys raise on assignment, and field bounds and
mode names are validated when `register` runs. Both sides should use the same values.
Events registered with one `Data.any(...)` result share its codec, about 9 KB, as long
as these limits have not changed in between: call `Data.any` once and reuse the result.

| Config field | Default | At the limit |
| --- | ---: | --- |
| `MaxStringLength` | 16,384 bytes | Sending raises at the `Fire`/`Invoke` call; a received packet is cut off there (see below). `Data.string(n)` sets a per-field limit. |
| `MaxBufferLength` | 32,768 bytes | As above. `Data.buffer(n)` per field. |
| `MaxArrayLength` | 8,192 items | As above. `Data.array(T, n)` per field. |
| `MaxMapLength` | 4,096 pairs | As above. `Data.map(K, V, n)` per field. |
| `MaxPacketSize` | 65,536 bytes | **Split.** Queued calls go out as several packets. A single call that cannot fit raises. A larger incoming packet is dropped. |
| `MaxUnreliablePacketSize` | 900 bytes | **Split**, the same way (Roblox drops unreliable payloads over 1,000 bytes). |
| `MaxInstancesPerPacket` | 256 | **Split.** A single call with more raises. |
| `MaxCallsPerFrame` | 1,024 | **Dropped, server side.** Counted per player per server frame. A packet that would pass the limit is dropped whole without a warning and counted in `FrameCapDrops`. |
| `MaxBytesPerFrame` | `nil` | Optional per-player per-frame server inbound byte cap (reliable and unreliable combined; Instances are not counted). A packet whose byte length would pass it is dropped whole before committing `MaxCallsPerFrame`, and counted in `FrameCapDrops`. Set this to at least `MaxPacketSize` plus room for several bursts arriving in one frame, or legitimate packets will drop silently. In production, setting a per-player per-frame byte cap alongside `MaxCallsPerFrame` is recommended, particularly for events carrying `Data.Any`, large buffers, or large arrays. |
| `MaxEarlyQueueSeconds` | 10 s | Calls waiting for a client to register an event expire after this window. Later packets queue in arrival order. A yielding event listener lets the queue continue draining. |
| `MaxEarlyReliablePackets` / `MaxEarlyReliableBytes` | 512 packets / 4 MiB | Limits the client's reliable registration backlog. When either budget fills, newer packets are dropped first. A partially consumed packet counts at its full buffer size. |
| `MaxEarlyUnreliablePackets` / `MaxEarlyUnreliableBytes` | 256 packets / 256 KiB | Same policy for the independent unreliable backlog. |
| `ClientRegisterTimeout` | `nil` | Optional deadline in seconds for a client waiting for an event ID. |
| `DefaultResponseTimeout` | 10 s | The invoke returns nothing. `SetResponseTimeout` overrides it. |
| `MaxSchemaDepth` | 32 | `register` raises. `Data.Any` raises at that many nested tables when sending, and a packet that has more is dropped. |
| `MaxAnyNodes` | 8,192 | Values in one `Data.Any` argument, counting tables and their contents. Sending more raises; a packet with more is dropped. `Data.Any` arrays and maps also use `MaxArrayLength` and `MaxMapLength`. |

**Register what the server sends.** A reliable call for an event the client never
registers holds every reliable call after it, invoke replies included, until it
expires after `MaxEarlyQueueSeconds`. The calls that arrived with it expire too.

`MaxCallsPerFrame` is the one to watch: the sender does not split on it, so a
client that fires more than 1,024 calls in one frame loses that packet, and
packets that arrive together after a lag spike count toward the same frame.
Raise it for traffic like that.

A received packet that is malformed, truncated or over a limit is dropped from
the bad call on, silently. Calls before it in the packet are delivered. Nothing
raises out of the remote handler.

`SetRateLimit(maxCalls, windowSeconds)` limits one event per player on the
server: calls past it are discarded, and a rate-limited invoke returns nothing
to the client.

### Tuning fields

Set the first three before the first `register`. A client makes both its send
queues in that call, even one that waits for the server, and keeps them; changing
the fields later has no effect on them. The server makes a player's queues, with
the values of that moment, at the first send to that player. In 0.1.2 a client
always used the defaults for its queues.

| Config field | Default | Meaning |
| --- | ---: | --- |
| `InitialQueueCapacity` | 256 bytes | Starting size of each send buffer, and the size an idle one shrinks back to. A value under 8 counts as 8, capped at the channel's packet limit. The buffer always reserves at least 2 bytes for the packet header. In 0.1.2 a value under 8 started the server's buffers at the whole packet limit. |
| `LargeBufferThreshold` | 4,096 bytes | A send buffer that grew past both this and `InitialQueueCapacity`, and a kept packet larger than this, are released once their queue has been idle for `IdleReleaseFrames`. |
| `IdleReleaseFrames` | 2 | Consecutive empty flushes before a queue releases oversized buffers, at least 1. A manual `Celer:flush()` counts too. Celer's frame connection stops after that many idle frames once nothing is left to release. |
| `FastPathMode` | `"auto"` | `"string"` or `"loop"` forces a codec path at registration. `"auto"` uses what Celer measured when it was first required: every kind of codec that has a choice (`u8`, string, six-`u8` struct, map, boolean and vector arrays) is timed once, in that `require`, and later copies in the same Roblox VM reuse the answers. Registering a schema never times anything, and forcing a path does not skip the timing. |
| `BoolDecodeMode` | `"auto"` | `"rows"` or `"btest"`, likewise for decoding boolean arrays. `FastPathMode` does not affect booleans. |
| `BoolEncodeMode` | `"auto"` | `"tree"` or `"branch"`, for encoding them. |
| `KeepSchemas` | `false` | Events keep the schemas they are registered with, for [`Celer:measure`](#measuring-payloads) to name fields. |
| `CompiledCodecs` | `nil` | Optional lookup table generated by `tools/gen_codecs.luau` with literal-key struct codecs. Validated once per struct at registration; schemas not present in it use runtime codecs seamlessly, with the same wire format and schema hashes. |
| `U8EncodeMode` | `"auto"` | `"char"` (`string.char`, fastest alone, a string of garbage per array), `"lut"` (lookup tables, no garbage) or `"loop"`, for encoding `NumberU8` arrays and columns. `"auto"` accepts numeric strings such as `"65"` under every chosen writer; explicit `"lut"` and `"loop"` require numbers. |

## Runtime counters

`Celer:stats()` returns a frozen snapshot of the current runtime's counters
(`Celer.Stats`). Counters are cumulative for that runtime copy since startup and
never reset; calling `Celer:stats()` outside a running game raises an error.

```lua
local stats = Celer:stats()
if stats.FrameCapDrops > 0 then
	warn("dropped inbound frames:", stats.FrameCapDrops)
end
```

| Field | Meaning |
| --- | --- |
| `DecodeErrors` | Packets rejected or cut short by malformed headers, size violations, or codec decode errors. |
| `LastDecodeError` | String message of the most recent decode or packet error recorded in `DecodeErrors`, or `nil` if none. |
| `FrameCapDrops` | Server-side packets dropped by `MaxCallsPerFrame` or `MaxBytesPerFrame`. |
| `UnknownEventDrops` | Server-side packets cut at an unregistered event ID. |
| `RateLimited` | Server-side event calls or invoke requests discarded by `SetRateLimit`. |
| `EarlyDrops` | Client-side early packets evicted by an early-queue budget or expired past `MaxEarlyQueueSeconds`. |
| `InvokeTimeouts` | Pending `Invoke*` / `TryInvoke*` calls that timed out waiting for a reply. |
