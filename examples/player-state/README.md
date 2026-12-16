# Example: public player state

Every player has a marker that follows their character, and an emote. The server
owns both and shows them to everyone. It is small enough to read in a few minutes
and covers what most games need: checked input, a public snapshot, private
replies, and a request that can fail.

> **This example needs Celer `0.2.0` or newer**, not `v0.1.2`, for two
> reasons. `TryInvokeServer` is new: there, use `InvokeServer`, which returns
> nothing when it fails. And 0.1.2's `FireAllClients` freezes the server above
> about 512 bytes, which this snapshot reaches with some 35 players: there, send
> it with `FireClient` to each player. The declarations work on both.

## Run it

```sh
rokit install
argon build examples/player-state/default.project.json -o build/PlayerState.rbxl
```

Open `build/PlayerState.rbxl` in Studio and press Play. The output shows
`Joined as 1`, and a white ball follows your character. Press **G** to wave; a
fourth press within a second shows `failed: RemoteFailed`, the rate limit. To see other
players, use *Test > Clients and Servers* with two players.

The tests run the same modules without Roblox:

```sh
lune run tools/tests/example.spec.luau
```

## The files

| File | What it does |
| --- | --- |
| `shared/Declarations.luau` | Every event, once. Both sides and the schema check use it. |
| `shared/init.luau` | `ReplicatedStorage.Net`: the declarations, registered with your Celer. |
| `shared/Rules.luau` | Limits the client follows and the server enforces. |
| `server/PlayerState.luau` | Checks input, keeps the state, sends snapshots. |
| `client/PlayerView.luau` | Moves its own marker at once, takes the others from snapshots. |
| `old-client/Declarations.luau` | Wrong on purpose, for the schema check. The game does not use it. |

To start your own game from it, copy the folder and point `Celer` in
`default.project.json` at your `Celer.rbxm`.

## What to copy

**The sender is the identity.** `Move` has no player argument. The server acts
for the player Celer passes to the handler, so a client cannot move anyone else.

**A schema checks the type, not the value.** `Data.Vector3F32` guarantees a
`Vector3`, which may still be NaN or 10,000 studs away. The server checks the
place and the distance for the time that passed, and limits the rate.

**Answer in private.** A refused move is answered with
`Correction:FireClient(player, ...)`, and an invoke's reply goes to its caller.
What only one player may know never goes into the snapshot.

**One snapshot for public state.** `Data.columns` sends one array per field, once
per player, however many have moved. Each row starts with an id the server
assigned when the player joined. A player who left is missing from the next
snapshot, and ids are not reused, so a row never turns into someone else.

**Your own row comes back to you.** Everyone gets the same snapshot. The client
skips its own row, which is older than what it already shows, and moves itself
only for a `Correction`.

**Failures are not answers.** `setEmote` can be accepted, refused by the game
(a success that says `false`), or fail (no answer). Only the last says nothing
about what the server did.

## When a snapshot is the wrong tool

Use an event per change, with `FireAllExcept` or `FireClients`, when:

- each change matters on its own (a shot, a chat line), since a snapshot only
  keeps the latest value;
- the sender must not get its own update back;
- some players may not see some rows. A client can read everything it is sent, so
  hiding a row on the client is not enough.

Celer already sends the calls of a frame together, at the end of that frame.
Snapshots are taken 10 times a second because the state allows it, just before
Celer sends, so they add no frame of delay. Do not collect ordinary events the
same way: that delays them and saves little.

## Check the declarations

```sh
lune run tools/schema_check.luau --server examples/player-state/shared/Declarations.luau --client examples/player-state/shared/Declarations.luau
lune run tools/schema_check.luau --server examples/player-state/shared/Declarations.luau --client examples/player-state/old-client/Declarations.luau
```

The first passes. The second shows four breaking changes and exits 1. See
[Schema check](../../docs/SCHEMA_CHECK.md).
