--!strict
-- Fixed byte strings from the 0.1.2 wire format. Keep the expected data
-- independent of Celer's encoders so changes to both sides cannot mask drift.
local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")

local pair = FakeNetwork.createPair()
local client, server, net = pair.client, pair.server, pair.net

local function register(celer)
	local d = celer.Data
	return {
		delta = celer:register("Delta", d.NumberI16),
		marker = celer:register("Marker", { name = d.String, id = d.NumberU16 }, d.Instance),
		mask = celer:register("Mask", { d.Boolean }):Unreliable(),
		query = celer:register("Query", d.String):Response(d.NumberU16),
	}
end

local s = register(server)
local c = register(client)
net.flushDeferred()

local function expectPacket(index: number, direction: string, channel: string, expected: string)
	local packet = net.sentPackets[index]
	assert(packet and packet.direction == direction and packet.channel == channel, "unexpected packet route")
	assert(buffer.tostring(packet.buf) == expected, "wire bytes changed at packet " .. index)
	return packet
end

-- Registration hashes are part of the protocol even before a packet is sent.
local remote = server._runtime._reliable
assert(remote:GetAttribute("H_Delta") == "56a2c0db")
assert(remote:GetAttribute("H_Marker") == "a0a00113")
assert(remote:GetAttribute("H_Mask") == "0cf9843b")
assert(remote:GetAttribute("H_Query") == "c24bd190")
assert(remote:GetAttribute("R_Query") == "79ee1b1f")

local part = roblox.Instance.new("Part")
local deltas = {}
local markers = {}
s.delta.OnServerEvent:Connect(function(_, delta)
	table.insert(deltas, delta)
end)
s.marker.OnServerEvent:Connect(function(_, marker, instance)
	table.insert(markers, { marker, instance })
end)

-- Three calls. The first two share a single run. Struct keys are sorted,
-- and the Instance's one-based side-list index is a little-endian u16.
local batch = "\x03\x00" .. "\x01\x02\xFE\xFF\x2C\x01"
	.. "\x02\x01\x34\x12\x02Hi\x01\x00"
c.delta:FireServer(-2)
c.delta:FireServer(300)
c.marker:FireServer({ name = "Hi", id = 0x1234 }, part)
client:flush()
local packet = expectPacket(1, "C2S", "Reliable", batch)
assert(#packet.instances == 1 and packet.instances[1] == part)
table.clear(deltas)
table.clear(markers)
net.sendRawToServer(pair.player1, false, buffer.fromstring(batch), { part })
assert(#deltas == 2 and deltas[1] == -2 and deltas[2] == 300)
assert(#markers == 1 and markers[1][1].id == 0x1234 and markers[1][1].name == "Hi" and markers[1][2] == part)

-- Nine booleans span two bytes, least significant bit first.
local bools = { true, false, true, false, false, false, false, true, true }
local maskPacket = "\x01\x00\x03\x01\x09\x00\x85\x01"
local received
c.mask.OnClientEvent:Connect(function(value)
	received = value
end)
s.mask:FireClient(pair.player1, bools)
server:flush()
expectPacket(2, "S2C", "Unreliable", maskPacket)
received = nil
net.sendRawToClient(true, buffer.fromstring(maskPacket), nil)
assert(received and #received == #bools)
for i, value in bools do
	assert(received[i] == value)
end

-- Request id 1 succeeds, id 2 receives the existing failure sentinel.
-- A normal reply and a sentinel both set the top bit of the request id.
s.query.OnServerInvoke = function(_, key)
	assert(key == "A")
	return 0xBEEF
end
local result
net.task.spawn(function()
	result = c.query:InvokeServer("A")
end)
client:flush()
expectPacket(3, "C2S", "Reliable", "\x01\x00\x04\x01\x00\x01A")
server:flush()
expectPacket(4, "S2C", "Reliable", "\x01\x00\x04\x01\x80\xEF\xBE")
assert(result == 0xBEEF)
s.query.OnServerInvoke = nil
local failure
net.task.spawn(function()
	failure = table.pack(c.query:InvokeServer(""))
end)
client:flush()
expectPacket(5, "C2S", "Reliable", "\x01\x00\x04\x02\x00\x00")
server:flush()
expectPacket(6, "S2C", "Reliable", "\x01\x00\x00\x02\x80")
assert(failure and failure.n == 0 and #net.sentPackets == 6)

print("wire_compatibility.spec passed")
