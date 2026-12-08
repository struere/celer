--!strict
-- After PlayerRemoving nothing in Celer refers to the player: queues, call
-- counts, rate buckets, pending invokes and queued Instances all let go, shown
-- by the player object being garbage collected.

local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")

-- Luau has no collectgarbage("collect"); allocate until the collector has run.
local function waitForCollection(weak: { any }): boolean
	for _ = 1, 2000 do
		if next(weak) == nil then
			return true
		end
		local garbage = table.create(100)
		for i = 1, 100 do
			garbage[i] = { string.rep("x", 100), table.create(32, i) }
		end
	end
	return next(weak) == nil
end

local pair = FakeNetwork.createPair()
local s, net = pair.server, pair.net
local runtime = s._runtime

local plain = s:register("Plain", s.Data.NumberU8):SetRateLimit(100, 60)
local unreliable = s:register("Loose", s.Data.NumberU8):Unreliable()
local withInstance = s:register("Target", s.Data.Instance)
local ask = s:register("Ask", s.Data.NumberU8):Response(s.Data.NumberU8)

plain.OnServerEvent:Connect(function() end)
plain.OnServerEvent:ConnectAsync(function() end)
ask.OnServerInvoke = function(_player: any, n: number)
	return n
end

local invokeReturned = false

-- Everything that touches the leaving player lives in this function, so none of
-- its locals can keep the player alive afterwards.
local function exercise(): { any }
	local player = net.addPlayer("Leaver", false)

	-- Inbound calls create the call counter, a rate bucket and a reply queue.
	local packet = buffer.create(2 + 3 + 4)
	buffer.writeu16(packet, 0, 2)
	buffer.writeu8(packet, 2, 1) -- Plain
	buffer.writeu8(packet, 3, 1) -- runCount
	buffer.writeu8(packet, 4, 5)
	buffer.writeu8(packet, 5, 4) -- Ask request id 1
	buffer.writeu16(packet, 6, 1)
	buffer.writeu8(packet, 8, 9)
	net.sendRawToServer(player, false, packet, nil)

	-- Outbound calls still queued when the player leaves.
	plain:FireClient(player, 1)
	unreliable:FireClient(player, 2)
	withInstance:FireClient(player, roblox.Instance.new("Folder"))
	coroutine.wrap(function()
		ask:InvokeClient(player, 3)
		invokeReturned = true
	end)()

	assert(runtime._playerQueues[player] ~= nil, "setup: player has queues")
	assert(runtime._frameCallCounts[player] == 2, "setup: player has a call count")
	assert(next(plain._rateBuckets) == player, "setup: player has a rate bucket")
	assert(runtime._pendingServerInvokes[player] ~= nil, "setup: player has a pending invoke")

	net.removePlayer(player)

	assert(invokeReturned, "pending InvokeClient resumes when the player leaves")
	assert(runtime._playerQueues[player] == nil, "queues dropped")
	assert(runtime._frameCallCounts[player] == nil, "call count dropped")
	assert(plain._rateBuckets[player] == nil, "rate bucket dropped")
	assert(runtime._pendingServerInvokes[player] == nil, "pending invokes dropped")
	assert(runtime._serverReqCursors[player] == nil, "request cursor dropped")
	assert(#runtime._earlyReliable == 0 and #runtime._earlyUnreliable == 0, "server holds no early calls")

	-- Late traffic and late fires for a departed player create nothing.
	net.sendRawToServer(player, false, packet, nil)
	plain:FireClient(player, 1)
	assert(runtime._playerQueues[player] == nil, "no queue after departure")
	assert(runtime._frameCallCounts[player] == nil, "no call count after departure")

	table.clear(net.sentPackets)
	return setmetatable({ player }, { __mode = "v" }) :: any
end

local weak = exercise()
net.stepHeartbeat()
net.advance(30)
table.clear(net.sentPackets)
assert(waitForCollection(weak), "departed player is still referenced somewhere")

print("player_lifecycle.spec: all player lifecycle tests passed")
