-- Run from the repository root: lune run tools/tests/example.spec.luau
-- The modules of examples/player-state, unchanged, on a fake network: one real
-- Celer client and a second player whose packets are replayed by hand. A tool
-- spec, because the minified stage does not hold examples/.

local roblox = require("@lune/roblox")

local FakeNetwork = require("../../tests/Harness/FakeNetwork")

local Vector3 = roblox.Vector3

local DIR = "examples/player-state"

local function eq(got: any, want: any, label: string)
	assert(got == want, `{label}: expected {tostring(want)}, got {tostring(got)}`)
end

local function near(a: any, b: any, label: string)
	assert((a - b).Magnitude < 0.01, `{label}: expected {b}, got {a}`)
end

local warnings = {}
local pair = FakeNetwork.createPair({
	warn = function(...: any)
		table.insert(warnings, tostring((...)))
	end,
})
local net = pair.net
local Rules = pair.serverLoader:require(`{DIR}/shared/Rules.luau`)

-- Both sides run the one declarations file, as shared/init.luau does.
local serverNet = pair.serverLoader:require(`{DIR}/shared/Declarations.luau`)(pair.server)
local clientNet = pair.clientLoader:require(`{DIR}/shared/Declarations.luau`)(pair.client)
local state = pair.serverLoader:require(`{DIR}/server/PlayerState.luau`)(serverNet, Rules, net.serverGame:GetService("Players"))
local view = pair.clientLoader:require(`{DIR}/client/PlayerView.luau`)(clientNet, Rules)

-- What a client receives, own row included, seen beside the view.
local rows: any, snapshots = nil, 0
clientNet.Snapshot.OnClientEvent:Connect(function(received)
	rows = received
	snapshots += 1
end)

local function frame(dt: number?)
	state.step(dt or 1 / 60)
	net.stepHeartbeat()
	net.advance(dt or 1 / 60)
end

local function rowOf(id: number): number?
	return table.find(rows.id, id)
end

local function run(fn: () -> ...any): { any }
	local out = {}
	net.task.spawn(function()
		out.values = table.pack(fn())
	end)
	frame() -- the request
	frame() -- and the answer, if the server flushed before this client
	return out
end

-- Joining: the reply names the caller's id and goes to the caller alone.
eq(view.id, nil, "not joined yet")
frame(1)
eq(snapshots, 0, "no snapshot of nobody")
local joined = run(view.join)
eq(joined.values and joined.values[1], true, "join succeeds")
eq(view.id, 1, "the first id")
local joinPacket = net.sentPackets[1].buf
eq(net.sentPackets[1].direction, "C2S", "the client's own request, to replay as another player")

local second = net.addPlayer("Second", false)
local before = #net.sentPackets
net.sendRawToServer(second, false, joinPacket, nil)
pair.server:flush()
eq(#net.sentPackets, before + 1, "one reply")
eq(net.sentPackets[before + 1].player, second, "to the player who asked")
eq(view.id, 1, "the other client's id is untouched")

-- The snapshot goes out in the frame it was taken, to everyone, and holds one
-- row per player. The client keeps the others and not itself.
snapshots = 0
state.step(1)
pair.server:flush()
eq(snapshots, 1, "sent by the first flush after the step")
eq(#rows.id, 2, "a row for each player")
assert(rowOf(1) and rowOf(2), "with the ids the server gave them")
eq(view.others[1], nil, "own row ignored")
near(view.others[2].position, Vector3.zero, "the other player's row")
eq(view.others[2].emote, "none", "the other player's emote")

-- Moving: the marker moves at once here and the server follows. The snapshot,
-- a step behind, must not pull it back.
local goal = Vector3.new(40, 0, 0)
for _ = 1, 30 do
	view.step(1 / 60, goal)
	frame()
end
assert(view.position.X > 12 and view.position.X <= 0.51 * Rules.MAX_SPEED, `moved at the speed limit: {view.position}`)
local own = rows.position[rowOf(1) :: number]
assert(own.X > 8 and own.X < view.position.X, `the server's copy is behind: {own}`)
for _ = 1, 120 do
	view.step(1 / 60, goal)
	frame()
end
near(view.position, goal, "arrived")
frame(1)
near(rows.position[rowOf(1) :: number], goal, "and the server agrees, with no correction on the way")

-- Refused moves: too far, outside the world, not a number. Each is answered
-- with the right place, to the sender alone, and changes nothing public.
for label, position in
	{
		teleport = Vector3.new(500, 0, 0),
		outside = Vector3.new(0, 1e6, 0),
		infinite = Vector3.new(math.huge, 0, 0),
		nan = Vector3.new(0 / 0, 0, 0),
	}
do
	before = #net.sentPackets
	view.position = position
	clientNet.Move:FireServer(position)
	pair.client:flush()
	pair.server:flush()
	eq(#net.sentPackets, before + 2, `{label}: the move and one answer`)
	eq(net.sentPackets[before + 2].player, pair.player1, `{label}: answered to the sender`)
	near(view.position, goal, `{label}: the client is put back`)
	frame(1)
	near(rows.position[rowOf(1) :: number], goal, `{label}: the public state did not move`)
end

-- The edge of the world, a short step away, so that only its own rule refuses.
local edge = Rules.WORLD
Rules.WORLD = 42
view.position = Vector3.new(43, 0, 0)
clientNet.Move:FireServer(view.position)
pair.client:flush()
pair.server:flush()
near(view.position, goal, "a step past the edge is refused")
Rules.WORLD = edge

-- A player who never joined cannot act for anyone.
local stranger = net.addPlayer("Stranger", false)
clientNet.Move:FireServer(Vector3.new(41, 0, 0))
pair.client:flush()
local movePacket = net.sentPackets[#net.sentPackets].buf
before = #net.sentPackets
net.sendRawToServer(stranger, false, movePacket, nil)
pair.server:flush()
eq(#net.sentPackets, before, "a move before joining is ignored")
view.position = Vector3.new(41, 0, 0)
frame(1)
eq(#rows.id, 2, "and adds no row")

-- The flood limit: calls past it never reach the handler.
for _ = 1, 100 do
	net.sendRawToServer(second, false, movePacket, nil)
end
pair.server:flush()
local corrections = 0
for i = before + 1, #net.sentPackets do
	if net.sentPackets[i].player == second and net.sentPackets[i].direction == "S2C" then
		corrections += 1
	end
end
assert(corrections > 0, "the flooding player was answered")
eq(second.UserId, 2, "identity is the sender's")
near(view.position, Vector3.new(41, 0, 0), "another player's corrections do not reach this client")

-- A request: a success with true, a success with false, and a failure.
net.advance(2)
local function emote(name: string): string
	local out = run(function()
		return view.setEmote(name)
	end)
	return out.values and out.values[1] or "pending"
end
eq(emote("wave"), "accepted", "known emote")
eq(emote("fly"), "refused", "an answer of false is not a failure")
eq(emote("sit"), "accepted", "known emote")
eq(emote("sit"), "failed: RemoteFailed", "rate limited")
frame(1)
eq(rows.emote[rowOf(1) :: number], "sit", "the accepted one is public")
local handler = serverNet.SetEmote.OnServerInvoke
serverNet.SetEmote.OnServerInvoke = function()
	net.task.wait(60)
	return true
end
local slow = run(function()
	return view.setEmote("none")
end)
eq(slow.values, nil, "waiting")
net.advance(10)
eq(slow.values[1], "failed: Timeout", "no answer in time")
net.advance(60)
serverNet.SetEmote.OnServerInvoke = handler

-- Leaving: the row goes, the view forgets it, and the id is not given again.
net.removePlayer(second)
frame(1)
eq(rowOf(2), nil, "no row for a player who left")
eq(next(view.others), nil, "the client forgets the player")
local third = net.addPlayer("Third", false)
net.sendRawToServer(third, false, joinPacket, nil)
frame(1)
eq(view.others[2], nil, "the old id stays unused")
assert(view.others[3], "the next player gets a new one")

net.removePlayer(third)
net.removePlayer(pair.player1)
frame(1)
snapshots = 0
frame(1)
eq(snapshots, 0, "and nobody is left to send to")
eq(#warnings, 0, `no listener raised: {warnings[1]}`)
print("example.spec: examples/player-state joins, moves, refuses, answers and leaves")
