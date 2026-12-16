# Schema check

Finds events that a client and a server declare differently, before you start the
game. It is a [Lune](https://github.com/lune-org/lune) script in this repository,
not part of the module you ship.

## Use it

Put the declarations in a module that takes Celer and registers:

```lua
-- Net/Declarations.luau
return function(Celer)
	local Data = Celer.Data
	return {
		Move = Celer:register("Move", Data.Vector3F32),
		Ask = Celer:register("Ask", Data.String):Response(Data.Boolean),
	}
end
```

The game calls it once on each side,
`local Net = require(Declarations)(Celer)`, and the check reads the same file, so
there is no second list to keep. The file may `require("./Name")` files beside
it, and must not use `game` or `script`, or yield.

From a clone of this repository, with the tools from `rokit install`:

```sh
lune run tools/schema_check.luau --server new/Declarations.luau --client old/Declarations.luau
```

| Option | Meaning |
| --- | --- |
| `--server <file>`, `--client <file>` | The declarations of each side. Both required. The same file twice checks that it registers. |
| `--celer <path>` | The Celer both sides run: a source folder or a `.rbxm`. Default: this repository's `src/`. |
| `--server-celer <path>`, `--client-celer <path>` | The same, for one side. |
| `--exact` | Also fail on events that only the server declares. |

| Exit code | Meaning |
| ---: | --- |
| 0 | This client can use this server. |
| 1 | At least one declaration is incompatible. |
| 2 | Wrong arguments, or a file that does not register: an error, no events, the same name twice. |

## Try it

The [example](../examples/player-state/README.md) matches itself and exits 0:

```sh
lune run tools/schema_check.luau --server examples/player-state/shared/Declarations.luau --client examples/player-state/shared/Declarations.luau
```

`old-client/` is wrong on purpose. This exits 1:

```sh
lune run tools/schema_check.luau --server examples/player-state/shared/Declarations.luau --client examples/player-state/old-client/Declarations.luau
```

```text
Celer schema check: can this client use this server?
  server  examples/player-state/shared/Declarations.luau (Celer 0.2.0, source 0eeb4aba0f54)
  client  examples/player-state/old-client/Declarations.luau (Celer 0.2.0, source 0eeb4aba0f54)

INCOMPATIBLE  Chat
    declaration: server missing
                 client declared
    check: the client's register waits for the server, forever unless ClientRegisterTimeout is set. Declare it on the server, or remove it from the client
added         Correction
    declaration: only the server has it
    check: safe while the server never sends it to this client. If it does, the
           client holds its other reliable calls behind it for up to 10 seconds
ok            Join
INCOMPATIBLE  Move
    arguments: server v3 [964a498e]
               client v3f16 [876c4fa7]
    check: pass the same schemas, in the same order, to register on both sides
INCOMPATIBLE  SetEmote
    kind: server function
          client event
    check: call :Response(...) on both sides or on neither. A function with no results still needs :Response()
INCOMPATIBLE  Snapshot
    arguments: server cols(struct("emote":lit(string:"none",string:"wave",string:"sit"),"id":u16,"position":v3)) [d0ba6834]
               client cols(struct("emote":lit(string:"none",string:"wave"),"id":u16,"position":v3)) [05990add]
    check: pass the same schemas, in the same order, to register on both sides
    channel: server reliable
             client unreliable
    check: call :Unreliable() on both sides or on neither

FAIL: 4 of 6 declarations are incompatible
```

Schemas are shown in Celer's short form (`v3` is `Vector3F32`), followed by the
hash that the two sides compare.

## Direction

The question is always "can **this client** use **this server**?".

- An event only the **client** has is incompatible: its `register` waits for the
  server.
- An event only the **server** has is an addition, reported as `added`, and
  passes. It is safe as long as the server does not send it to that client. If it
  does, the client holds its later reliable calls behind it, invoke replies
  included, until the event is registered or 10 seconds have passed, and then
  drops them. Use `--exact` when both sides should have the same events.

For an upgrade where old and new meet, ask twice: new server with old client,
then old server with new client. A removed event fails the first, an added one
fails the second.

## In CI

It is one command with an exit code. Check the old declarations out beside the
new ones:

```sh
git show origin/main:Net/Declarations.luau > old-declarations.luau
lune run celer/tools/schema_check.luau --server Net/Declarations.luau --client old-declarations.luau
```

## What it compares, and what it cannot

It runs your declarations through a real Celer server registration and reads what
that publishes: for each name, the hash of the argument schemas, whether it has a
`Response` and that schema's hash, and whether it is unreliable. That is what a
client checks when it registers. Order and event ids do not matter.

A pass does not prove that the two sides work together. It does not see:

- **`Celer.Config`.** If one side allows longer strings or arrays, the other drops
  the packet.
- **Meaning.** Studs or metres, or which number a field holds. It also cannot see
  handlers, rate limits or whether anything is connected.
- **`Data.refilled`, `Data.view` and `Data.any({ unsupported = "nil" })`**, which
  change one side only.
- **The bytes that two versions of Celer write.** With two different copies,
  equal hashes mean equal schemas, not equal encoders. The report says when the
  copies differ. `tests/Spec/wire_compatibility.spec.luau` holds fixed bytes from
  0.1.2 for some schemas, and [Upgrading](UPGRADING.md) lists what changed.
- **Hash collisions.** The hash has 32 bits.
