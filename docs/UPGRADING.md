# Upgrading from 0.1.2

For games that move from Celer `0.1.2` to `0.2.0` or newer (`0.2.x` / `0.3.x`). Nothing here applies between
two copies of the same version.

**Which one do I have?** Check `Celer.VERSION`: `"0.3.x"` (such as `"0.3.6"`) or `"0.2.x"` is the new one and
`"0.1.2"` the old one.

```lua
print(Celer.VERSION)
```

## Checklist

1. **Replace Celer on the server and the client together** if any schema uses
   `Data.literal`. [Why](#dataliteral-changes-its-hash).
2. Look for `Connect` and `Once` listeners that yield and count on the next call
   waiting for them. [What changed](#listeners-that-yield).
3. Run the [schema check](SCHEMA_CHECK.md) with each side's own Celer:

   ```sh
   lune run tools/schema_check.luau \
     --server Net/Declarations.luau --server-celer path/to/new/Celer.rbxm \
     --client Net/Declarations.luau --client-celer path/to/old/Celer.rbxm
   ```

   It lists the events a client on the old copy could not use.

To go back, put the old copy on both sides again. The same events are refused if
only one side goes back.

## `Data.literal` changes its hash

A client refuses an event whose schema hash differs from the server's. In 0.1.2
two different literals could have the same hash: `Data.literal("a", "b")` and
`Data.literal("a,string:b")`. The hash now quotes each option, so it changed for
**every schema that contains a `Data.literal`**, at any depth, in arguments and
in responses. For `Data.literal("none", "wave", "sit")` it was `9cc6791b` and is
`ceb9a13d`. Its bytes did not change, and other schemas kept their hashes.

With one side upgraded, the client's `register` raises
`schema mismatch for event '...'` for those events, and the rest work.

When can the two sides differ? In a published place both come from the same
version, so replacing one shared module upgrades both, and servers that are
already running keep their old clients. They can differ when a package carries
its own Celer, when the server loads its modules from somewhere else, or when a
place update replaces only one of two copies. Upgrade those together.

The new schemas (`Data.Any`, `Data.oneOf`, `Data.flags`, `Data.VarUInt32`,
`Data.VarInt32`) do not exist in 0.1.2, so an event that uses one needs the new
copy on both sides anyway.

## Registration

On a client, `register` waits until the server has registered the name. In 0.1.2
it waits forever. That is still the default. To get an error instead, set a
deadline before the first `register`:

```lua
Celer.Config.ClientRegisterTimeout = 30 -- seconds, for each register call

local ok, problem = pcall(function()
	return Celer:register("Move", Data.Vector3F32)
end)
if not ok then
	warn(problem) -- names the event; register it again to retry
end
```

0.1.2 ignores the field. What else is new for a client that registers late:

- A name can be registered again after the deadline, and after the thread that
  was waiting for it has been cancelled. In 0.1.2 a cancelled `register` keeps
  its name, and trying again raises `already registered`.
- `:Unreliable()` works on a client that was already waiting when the server
  registered. In 0.1.2, in a place with **Immediate** signals, it raises `is not
  marked Unreliable on the server`, because the client resumes before the
  server's `:Unreliable()` has arrived. On 0.1.2, register such events as soon as
  the server starts, or use Deferred signals.
- What a client may hold for events it has not registered is limited
  ([Limits](API.md#limits-and-what-happens-at-them)). The 10 second window is as
  before.

## Invoke outcomes

`InvokeServer` and `InvokeClient` return what they always did: the results, or
**nothing** on any failure. That cannot tell a failure from an empty result or a
`nil`. The new methods can:

```lua
-- 0.1.2, and still valid
local price = Net.Price:InvokeServer("sword")
if price == nil then
	warn("no price, or no answer")
end

-- 0.2.0+
local result = Net.Price:TryInvokeServer("sword")
if result.Success then
	print(result:Unpack())
else
	warn(result.Reason) -- "Timeout", "RemoteFailed", or on the server "PlayerLeft"
end
```

A failed invoke may still have run on the other side: a timeout only means that
no answer came in time. Repeat only what is safe to repeat. A server's refusal
("you cannot afford it") is a success with that answer, so put it in the
`Response`.

## Listeners that yield

In 0.1.2 a `Connect` or `Once` listener that yields holds up the calls behind it
in the same packet. Every listener now runs on its own thread, as with a
`RemoteEvent`, and the next call starts as soon as this one yields.

- Code that needs one call to finish before the next must queue that work.
- Copy what you keep from a `Data.refilled` value before you yield. The next call
  overwrites it.
- `ConnectAsync` now does the same as `Connect`, and still works.

## Fixed along the way

- `FireAllClients`, `FireClients` and `FireAllExcept` could freeze a 0.1.2 server
  when they sent more than about 512 bytes to two or more players. If you cannot
  upgrade yet, use `FireClient` in a loop for large payloads.
- `SetRateLimit` (window), `SetResponseTimeout`, and `Data.fixed` now reject `NaN`, infinite windows/timeouts, and overflowing float ranges when configured instead of misbehaving at runtime.
- Celer 0.1.2 can stop sending after the script that sent first is destroyed.

## Moving between 0.2.x and 0.3.x

`0.3.x` keeps the exact same wire format and schema hashes as `0.2.x`, so clients
and servers can upgrade independently without schema mismatches. New capabilities
are opt-in:

- **`Celer.Config.CompiledCodecs`:** set to a module generated by
  `lune run tools/gen_codecs.luau --declarations <file> --out <file>` before
  `register` to accelerate hot struct codecs with literal field names; unlisted
  schemas fall back to runtime codecs seamlessly.
- **`View:each(...)`:** zero-table row iterator on `Data.view` structs (`for i, ... in view:each("x", "y") do`).
- **`Stats.LastDecodeError`:** exposed alongside `DecodeErrors` on `Celer:stats()`.
- **`Data.Any` upfront container-node checks (0.3.1):** nested container lengths are charged against `MaxAnyNodes` before `table.create` preallocation, preventing nested-list heap amplification with no wire-format or schema-hash change.
- **Vector3 fastcalls (0.3.2):** the Vector3 codecs call `buffer.writevectorf32x3` and `buffer.readvectorf32x3` as builtin fastcalls where the runtime has them (Studio 0.751), writing the same bytes as before, so 0.3.2 talks to every `0.2.x` and `0.3.x` peer.
- **Faster generated codecs (0.3.3):** if you set `Celer.Config.CompiledCodecs`, run `tools/gen_codecs.luau` again so arrays of all-`NumberU8` structs decode with table literals. Modules generated before 0.3.3 keep working.
- **Nuntiare v0.3.0 & codec validation (0.3.4):** updates the vendored signal to Nuntiare v0.3.0 (explicit `"Roblox"` dispatch mode), revalidates replacement generated codec entries, and reuses tagged struct factories across validation samples. Wire formats and schema hashes are unchanged.
- **Error locations (0.3.5):** invalid configuration, registration, fires, invokes and `Data.*` schemas name the line that called Celer. If you compare whole error strings, note that some now start with a different file and line; the messages after it are the same. Wire formats and schema hashes are unchanged.

### From 0.2.0 / 0.2.1 to 0.2.2

Upgrades inside `0.2.x` also keep the same wire format and schema hashes. In `0.2.2`, three checks became stricter:

- **Unknown `Celer.Config` keys fail immediately.** Setting an unlisted or misspelled field on `Celer.Config` now errors on assignment instead of being ignored, and `Celer:register` checks active config bounds and modes before registering (`math.huge` stays valid for unlimited length, frame-cap, early-hold, idle-release, and `MaxAnyNodes` limits).
- **Server target checks.** `FireClient`, `FireClients`, `InvokeClient`, and `TryInvokeClient` error immediately on non-`Player` Instances, primitives, or (in live Roblox) table stand-ins, and `FireClients` checks every element before queueing to any recipient. Departed `Player` instances are still ignored silently.
- **`Measurement` narrowing.** `Celer.Measurement` is now a union on `Success` (`Celer.MeasurementOk | Celer.MeasurementFailed`), so `--!strict` callers check `if report.Success then` before reading `Fields` or `Format`.

The [changelog](../CHANGELOG.md) has everything else.
