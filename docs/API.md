# Celer API

- [Setup](#setup)
- [Events](#events)
- [Functions](#functions)
- [Listeners](#listeners)
- [Schemas](#schemas)
- [Receive modes](#receive-modes)
- [Types](#types)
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

| Member | Meaning |
| --- | --- |
| `Celer:register(name, ...schemas)` | Declares an event whose arguments follow `schemas`. Both sides register the same name with the same schemas. At most 255 names. On a client it yields until the server has registered the name. |
| `Celer:flush()` | Sends everything queued now instead of at the end of the frame. |
| `Celer.Config` | See [Limits](#limits-and-what-happens-at-them). |
| `Celer.Data` | Schema values and constructors. |
| `Celer.VERSION` | Version string. |

A client whose schemas or `:Response(...)` do not match the server's, or that
leaves out its `:Unreliable()`, gets an error naming the event. That event then
ignores incoming calls and raises when fired or invoked. Adding `:Unreliable()`
that the server does not have raises at that call.

Set `Celer.Config.ClientRegisterTimeout` on the client to give each
`register` call a deadline in seconds while waiting for the server's event
ID. The default is `nil`, which waits indefinitely. When the deadline
expires, the error names the event and the client can register it again.

## Events

Calls are queued and sent once per frame, in order, as one packet per
destination where they fit.

| Method | Side | Meaning |
| --- | --- | --- |
| `event:FireServer(...)` | client | Send to the server. |
| `event:FireClient(player, ...)` | server | Send to one player. |
| `event:FireClients(players, ...)` | server | Send to a list of players. |
| `event:FireAllClients(...)` | server | Send to everyone. |
| `event:FireAllExcept(player, ...)` | server | Send to everyone but one. |
| `event.OnServerEvent` | server | [Signal](#listeners) of `(player, ...)`. |
| `event.OnClientEvent` | client | Signal of `(...)`. |
| `event:Unreliable()` | both | Send on the unreliable remote: no ordering or delivery guarantee, 900 bytes a packet. Call it on both sides, right after `register`. Returns the event. |
| `event:SetRateLimit(maxCalls, windowSeconds)` | server | Calls per player per window (default window 1 s). `nil` removes it. Returns the event. |

Sending to a player who has left does nothing.

## Functions

`register(...):Response(...schemas)` turns an event into a function: the first
schemas are the arguments, `Response`'s are the return values.

```lua
local Ask = Celer:register("Ask", Data.String):Response(Data.Boolean)
```

| Member | Side | Meaning |
| --- | --- | --- |
| `fn:InvokeServer(...)` | client | Call the server and yield for the results. |
| `fn:InvokeClient(player, ...)` | server | Call one client and yield for the results. Only that player can answer. |
| `fn:TryInvokeServer(...)` | client | Yield for a result with a `Success` field. |
| `fn:TryInvokeClient(player, ...)` | server | Same result, for a call to one player. |
| `fn.OnServerInvoke = function(player, ...) end` | server | The server's handler. It may yield. |
| `fn.OnClientInvoke = function(...) end` | client | The client's handler. |
| `fn:SetResponseTimeout(seconds)` | both | How long this side waits for answers (default 10). |
| `fn:SetRateLimit(maxCalls, windowSeconds)` | server | As for events. |

An invoke returns **nothing** when the handler is missing or raises, the results
do not fit the response schemas, the call is rate limited, the wait times out, or
the player leaves. Check for `nil` if `nil` is not a valid result. Functions are
always reliable.

Use the `TryInvoke` methods when an empty response or a `nil` result is
valid. On success, `Count` includes nils and `:Unpack()` returns the values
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
| `Connect(fn)` | Runs inline, in call order. An error is warned with a traceback and does not skip other listeners or later calls. If `fn` yields, later listeners and the rest of the packet wait for it. |
| `ConnectAsync(fn)` | Runs `fn` on a pooled coroutine, so yielding does not hold anything up. |
| `Once(fn)` | Like `Connect`, for the next call only. |
| `Wait()` | Yields until the next call and returns its arguments. |

`Connect`, `ConnectAsync` and `Once` return a connection with `Disconnect()` and
`Connected`.

Each dispatch visits the listeners connected when that dispatch began.
Disconnecting a listener before its turn skips it. A listener added inside
a callback can receive the next call, including a nested fire. These rules
also apply when an inline callback yields.

**A call that arrives while its event has no listener is discarded**, unlike a
RemoteEvent, which queues it. Connect before yielding. (Calls for an event the
client has not registered yet are held; see
[Limits](#limits-and-what-happens-at-them).)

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
| `Data.NumberF16` | 2 | about 3 significant digits; magnitudes past 65,504 become infinity |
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
| `Data.Instance` | 2 | The Instance travels beside the buffer. `nil` is allowed; an Instance the receiver cannot see arrives as `nil`. |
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

Send each value as its schema's type. Some of the faster array paths convert
between a number and its text instead of raising (`5` arrives as `"5"` in a
string array, `"65"` as `65` in a `u8` array); other paths raise, and which one
runs depends on the machine.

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

## Receive modes

A `{ Struct }` argument makes a table per element on every call. These avoid
that. DESIGN.md has the measurements.

**`Data.refilled(schema)`** (a struct, or an array of structs) hands the listener
the same tables every time, overwritten by the next call of that event from
anyone. Copy what you keep, and do not read them after yielding. The wire format
is the plain one, so only the receiving side needs it.

**`Data.view(struct, max?)`** (an array of a fixed-size struct) hands the
listener a read-only view of the packet and decodes on access. The wire format is
that of `{ struct }`. Field values are checked when read, so a bad value from a
client raises at `get`.

```lua
view:len()                   -- number of rows
view:get(i, "x")             -- one field
view:readInto(i, scratch)    -- fill a table you own
view:toTable(i)              -- a new table for one row
```

**`Data.columns(struct, max?)`** sends one array per field. Both sides must
declare it, and the sender passes columns of equal length:

```lua
local Positions = Celer:register("Positions", Data.columns({ id = Data.NumberU16, at = Data.Vector3F32 }))
Positions:FireAllClients({ id = { 1, 2 }, at = { Vector3.zero, Vector3.one } })
```

## Types

`register` returns `any`: Luau cannot work out argument types from schema values.
Annotate the result to have calls and listeners checked and completed:

```lua
local Move = Celer:register("Move", Data.Vector3F32, Data.NumberU8) :: Celer.Event<Vector3, number>
local Ask = Celer:register("Ask", Data.String):Response(Data.Boolean) :: Celer.Function<(string), (boolean)>
```

Also exported: `Celer.Signal<A...>`, `Celer.Connection`, `Celer.View<T>`,
`Celer.Data` and `Celer.Schema`. The annotation is your claim; nothing checks it
against the schemas.

## Limits and what happens at them

Set `Celer.Config` before registering events: codecs capture the length limits
when `register` runs. Both sides should use the same values.

| Config field | Default | At the limit |
| --- | ---: | --- |
| `MaxStringLength` | 16,384 bytes | Sending raises at the `Fire`/`Invoke` call; a received packet is cut off there (see below). `Data.string(n)` sets a per-field limit. |
| `MaxBufferLength` | 32,768 bytes | As above. `Data.buffer(n)` per field. |
| `MaxArrayLength` | 8,192 items | As above. `Data.array(T, n)` per field. |
| `MaxMapLength` | 4,096 pairs | As above. `Data.map(K, V, n)` per field. |
| `MaxPacketSize` | 65,536 bytes | **Split.** Queued calls go out as several packets. A single call that cannot fit raises. A larger incoming packet is dropped. |
| `MaxUnreliablePacketSize` | 900 bytes | **Split**, the same way (Roblox drops unreliable payloads over 1,000 bytes). |
| `MaxInstancesPerPacket` | 256 | **Split.** A single call with more raises. |
| `MaxCallsPerFrame` | 1,024 | **Dropped, server side.** Counted per player per server frame. A packet that would pass the limit is dropped whole, without a warning. |
| `MaxEarlyQueueSeconds` | 10 s | Calls held on a client for an event it has not registered are dropped. Later packets wait behind them, in order. Time spent waiting on a listener that yields while held calls run counts for at most one more window. If a listener has yielded for this long and the packet behind it could run, the rest of the listener's packet is dropped so the queue can drain. |
| `MaxEarlyReliablePackets` / `MaxEarlyReliableBytes` | 512 packets / 4 MiB | Limits the client's reliable registration backlog. When either budget fills, newer packets are dropped first. A partially consumed packet counts at its full buffer size. |
| `MaxEarlyUnreliablePackets` / `MaxEarlyUnreliableBytes` | 256 packets / 256 KiB | Same policy for the independent unreliable backlog. |
| `ClientRegisterTimeout` | `nil` | Optional deadline in seconds for a client waiting for an event ID. |
| `DefaultResponseTimeout` | 10 s | The invoke returns nothing. `SetResponseTimeout` overrides it. |
| `MaxSchemaDepth` | 32 | `register` raises. |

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

| Config field | Default | Meaning |
| --- | ---: | --- |
| `InitialQueueCapacity` | 256 bytes | Starting size of each send buffer. |
| `LargeBufferThreshold` | 4,096 bytes | Buffers that grew past this are released after an idle frame. |
| `FastPathMode` | `"auto"` | `"string"` or `"loop"` forces a codec path; `"auto"` times both at load. |
| `BoolDecodeMode` | `"auto"` | `"rows"` or `"btest"`, likewise for decoding boolean arrays. |
| `BoolEncodeMode` | `"auto"` | `"tree"` or `"branch"`, for encoding them. |
| `U8EncodeMode` | `"auto"` | `"char"` (`string.char`, fastest alone, a string of garbage per array), `"lut"` (lookup tables, no garbage) or `"loop"`, for encoding `NumberU8` arrays. Only `"char"` takes a numeric string such as `"65"`. |
