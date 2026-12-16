--!strict
-- End-to-end event tests over FakeNetwork:
-- 0/1/2/3/4+ args, Fire* variants, Unreliable & 900B split, Instance side list,
-- rate limiting, frame call cap, schema hash mismatch, early calls + FIFO + 10s expiry,
-- server unknown-id drop, and PlayerRemoving cleanup.

local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")
local Instance = roblox.Instance
local Vector3 = roblox.Vector3

-- 1. Arities (0, 1, 2, 3, 4+ args), flush, Heartbeat, and Fire* variants
do
	local pair = FakeNetwork.createPair()
	local net = pair.net
	local p1 = pair.player1
	local p2 = net.addPlayer("Player2", false)
	local s, c = pair.server, pair.client

	local ev0S = s:register("Ev0")
	local ev1S = s:register("Ev1", s.Data.NumberU8)
	local ev2S = s:register("Ev2", s.Data.Vector3F32, s.Data.NumberU8)
	local ev3S = s:register("Ev3", s.Data.Boolean, s.Data.String, s.Data.NumberI16)
	local ev5S = s:register("Ev5", s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8, s.Data.String)

	local ev0C = c:register("Ev0")
	local ev1C = c:register("Ev1", c.Data.NumberU8)
	local ev2C = c:register("Ev2", c.Data.Vector3F32, c.Data.NumberU8)
	local ev3C = c:register("Ev3", c.Data.Boolean, c.Data.String, c.Data.NumberI16)
	local ev5C = c:register("Ev5", c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8, c.Data.String)
	net.flushDeferred()

	local sLog, cLog = {}, {}
	ev0S.OnServerEvent:Connect(function(p)
		sLog[#sLog + 1] = { 0, p }
	end)
	ev2S.OnServerEvent:Connect(function(p, v, f)
		sLog[#sLog + 1] = { 2, p, v, f }
	end)
	ev5S.OnServerEvent:Connect(function(p, a, b, d, e, str)
		sLog[#sLog + 1] = { 5, p, a, b, d, e, str }
	end)

	ev1C.OnClientEvent:Connect(function(n)
		cLog[#cLog + 1] = { 1, n }
	end)
	ev3C.OnClientEvent:Connect(function(ok, text, num)
		cLog[#cLog + 1] = { 3, ok, text, num }
	end)

	ev0C:FireServer()
	ev2C:FireServer(Vector3.new(1, 2, 3), 7)
	ev5C:FireServer(10, 20, 30, 40, "five")
	assert(#sLog == 0, "calls batch until flush/Heartbeat")
	c:flush()
	assert(#sLog == 3, "flush delivered 3 calls")
	assert(sLog[1][2] == p1, "0-arg player")
	assert(sLog[2][3] == Vector3.new(1, 2, 3) and sLog[2][4] == 7, "2-arg values")
	assert(sLog[3][3] == 10 and sLog[3][6] == 40 and sLog[3][7] == "five", "5-arg values")

	-- Broadcast FireAllClients, FireClients, FireAllExcept
	ev1S:FireAllClients(11)
	ev1S:FireClients({ p1, p2 }, 22)
	ev1S:FireAllExcept(p2, 33)
	ev3S:FireClient(p1, true, "hey", -500)
	net.stepHeartbeat()

	assert(#cLog == 4, `client received 4 events, got {#cLog}`)
	assert(cLog[1][2] == 11 and cLog[2][2] == 22 and cLog[3][2] == 33, "Fire* variants for p1")
	assert(cLog[4][2] == true and cLog[4][3] == "hey" and cLog[4][4] == -500, "3-arg values")
end

-- 2. Unreliable events and 900B splitting
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local pingS = s:register("Ping", s.Data.String):Unreliable()
	local pingC = c:register("Ping", c.Data.String):Unreliable()
	net.flushDeferred()

	local got = {}
	pingS.OnServerEvent:Connect(function(_, msg)
		got[#got + 1] = msg
	end)

	for i = 1, 5 do
		pingC:FireServer(string.rep(tostring(i), 300))
	end
	local before = #net.sentPackets
	c:flush()
	local sentCount = #net.sentPackets - before
	assert(sentCount == 3, `expected 3 unreliable packets, got {sentCount}`)
	for idx = before + 1, #net.sentPackets do
		local pkt = net.sentPackets[idx]
		assert(pkt.channel == "Unreliable" and pkt.size <= 900, "packet channel & 900B cap")
	end
	assert(#got == 5 and got[5] == string.rep("5", 300), "all 5 unreliable calls received")
end

-- 3. Instance side list & hostile non-Instance sanitization
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local evS = s:register("InstEv", s.Data.Instance, s.Data.Instance)
	local evC = c:register("InstEv", c.Data.Instance, c.Data.Instance)
	net.flushDeferred()

	local gotA, gotB
	evS.OnServerEvent:Connect(function(_, a, b)
		gotA, gotB = a, b
	end)

	local part = Instance.new("Part")
	evC:FireServer(part, nil)
	c:flush()
	assert(gotA == part and gotB == nil, "Instance round-trip over FakeNetwork")

	-- Hostile client injects non-Instance entries in side list
	local raw = buffer.create(8)
	buffer.writeu16(raw, 0, 1)
	buffer.writeu8(raw, 2, evS._id)
	buffer.writeu8(raw, 3, 1)
	buffer.writeu16(raw, 4, 1)
	buffer.writeu16(raw, 6, 2)
	gotA, gotB = part, part
	net.sendRawToServer(pair.player1, false, raw, { { fake = true }, "evil" })
	assert(gotA == nil and gotB == nil, "non-Instance entries decode as nil")
end

-- 4. Server rate limit & frame call cap
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local limitedS = s:register("Limited", s.Data.NumberU8):SetRateLimit(2, 1)
	local normalS = s:register("Normal", s.Data.NumberU8)
	local limitedC = c:register("Limited", c.Data.NumberU8)
	local normalC = c:register("Normal", c.Data.NumberU8)
	net.flushDeferred()

	local limitedGot, normalGot = {}, {}
	limitedS.OnServerEvent:Connect(function(_, v)
		limitedGot[#limitedGot + 1] = v
	end)
	normalS.OnServerEvent:Connect(function(_, v)
		normalGot[#normalGot + 1] = v
	end)

	limitedC:FireServer(1)
	limitedC:FireServer(2)
	limitedC:FireServer(3) -- rate-limited
	normalC:FireServer(99) -- must still decode cleanly behind rate-limited call!
	c:flush()

	assert(#limitedGot == 2 and limitedGot[1] == 1 and limitedGot[2] == 2, "rate limit dropped 3rd call")
	assert(#normalGot == 1 and normalGot[1] == 99, "stream stayed aligned after rate-limited call")

	-- Advance past 1s window: rate limit resets
	net.advance(1.01)
	limitedC:FireServer(4)
	c:flush()
	assert(#limitedGot == 3 and limitedGot[3] == 4, "rate limit resets after window")

	-- Frame call cap drops oversized callCount packets
	s.Config.MaxCallsPerFrame = 5
	local buf = buffer.create(10)
	buffer.writeu16(buf, 0, 6)
	buffer.writeu8(buf, 2, normalS._id)
	buffer.writeu8(buf, 3, 6)
	for i = 0, 5 do
		buffer.writeu8(buf, 4 + i, i)
	end
	net.sendRawToServer(pair.player1, false, buf, nil)
	assert(#normalGot == 1, "packet exceeding MaxCallsPerFrame dropped")
end

-- 5. Schema hash mismatch refused on client
do
	local pair = FakeNetwork.createPair()
	local s, c = pair.server, pair.client
	s:register("Typed", s.Data.NumberU8)
	local ok, err = pcall(function()
		c:register("Typed", c.Data.NumberU16)
	end)
	assert(not ok and string.find(tostring(err), "schema mismatch") ~= nil, "client refuses schema mismatch")
end

-- 6. Early calls: partial packet hold, FIFO ordering across later packets, one task.defer resume, 10s expiry
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net

	local firstS = s:register("First", s.Data.NumberU8)
	local late1S = s:register("Late1", s.Data.String)
	local late2S = s:register("Late2", s.Data.NumberU8)

	local firstC = c:register("First", c.Data.NumberU8)
	net.flushDeferred()

	local log = {}
	firstC.OnClientEvent:Connect(function(n)
		log[#log + 1] = `first:{n}`
	end)

	-- Packet 1: First(1), Late1("a"), First(2) -> First(1) runs now, Late1("a") + First(2) held!
	-- Packet 2: First(3), Late2(99) -> held behind Packet 1 to preserve FIFO order!
	firstS:FireClient(pair.player1, 1)
	late1S:FireClient(pair.player1, "a")
	firstS:FireClient(pair.player1, 2)
	s:flush()

	firstS:FireClient(pair.player1, 3)
	late2S:FireClient(pair.player1, 99)
	s:flush()

	assert(#log == 1 and log[1] == "first:1", "only calls before unknown event ran immediately")

	-- Client registers Late1; Connect happens synchronously right after register() before task.defer drains!
	local late1C = c:register("Late1", c.Data.String)
	late1C.OnClientEvent:Connect(function(msg)
		log[#log + 1] = `late1:{msg}`
	end)
	assert(#log == 1, "drain runs on task.defer so OnClientEvent:Connect sees held calls")

	net.flushDeferred()
	-- Should have drained Late1("a"), First(2), First(3), and stopped at Late2(99)!
	assert(#log == 4, `expected 4 items drained, got {#log}`)
	assert(log[1] == "first:1" and log[2] == "late1:a" and log[3] == "first:2" and log[4] == "first:3",
		"FIFO ordering preserved across packets up to next unregistered event")

	-- Register Late2 after 10 seconds -> Late2(99) should have expired and been dropped!
	net.advance(10.1)
	local late2C = c:register("Late2", c.Data.NumberU8)
	late2C.OnClientEvent:Connect(function(v)
		log[#log + 1] = `late2:{v}`
	end)
	net.flushDeferred()
	assert(#log == 4, "expired early packet dropped after 10s")
end

-- 7. Server drops unknown event id immediately (even if a valid call follows in the same packet)
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local knownS = s:register("Known", s.Data.NumberU8)
	local _knownC = c:register("Known", c.Data.NumberU8)
	net.flushDeferred()

	local got = 0
	knownS.OnServerEvent:Connect(function()
		got += 1
	end)

	local pkt = buffer.create(8)
	buffer.writeu16(pkt, 0, 2)
	buffer.writeu8(pkt, 2, 240) -- unknown event id
	buffer.writeu8(pkt, 3, 1)
	buffer.writeu8(pkt, 4, 99)
	buffer.writeu8(pkt, 5, knownS._id)
	buffer.writeu8(pkt, 6, 1)
	buffer.writeu8(pkt, 7, 7)
	net.sendRawToServer(pair.player1, false, pkt, nil)
	assert(got == 0, "server drops packet immediately on unknown event id")
end

-- 8. PlayerRemoving cleans up queues and ignores further FireClient for departed player
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local evS = s:register("Bye", s.Data.NumberU8)
	local _evC = c:register("Bye", c.Data.NumberU8)
	net.flushDeferred()

	evS:FireClient(pair.player1, 1)
	assert(s._runtime._playerQueues[pair.player1] ~= nil, "player queue created")
	net.removePlayer(pair.player1)
	assert(s._runtime._playerQueues[pair.player1] == nil, "player queue removed on PlayerRemoving")
	evS:FireClient(pair.player1, 2)
	assert(s._runtime._playerQueues[pair.player1] == nil, "FireClient for departed player does not recreate queue")
end

-- 9. Updating Config.MaxPacketSize after require/register propagates to existing queues
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	s.Config.MaxStringLength = 100000
	c.Config.MaxStringLength = 100000

	local bigS = s:register("BigPkt", s.Data.String)
	local bigC = c:register("BigPkt", c.Data.String)
	net.flushDeferred()

	local got = {}
	bigS.OnServerEvent:Connect(function(_, str)
		got[#got + 1] = #str
	end)

	-- Default MaxPacketSize is 65536; an 80 KB payload is rejected until MaxPacketSize is raised.
	local payload80k = string.rep("a", 80000)
	local okDefault = pcall(function()
		bigC:FireServer(payload80k)
	end)
	assert(not okDefault, "80KB payload exceeds default 64KB MaxPacketSize")

	s.Config.MaxPacketSize = 200000
	c.Config.MaxPacketSize = 200000
	bigC:FireServer(payload80k)
	c:flush()
	assert(#got == 1 and got[1] == 80000, "raising Config.MaxPacketSize post-register allows 80KB payload")

	-- Lowering Config.MaxPacketSize post-register splits multi-call packets at the new limit.
	c.Config.MaxPacketSize = 100
	s.Config.MaxPacketSize = 100
	local smallS = s:register("SmallSplit", s.Data.String)
	local smallC = c:register("SmallSplit", c.Data.String)
	net.flushDeferred()

	local smallGot = {}
	smallS.OnServerEvent:Connect(function(_, str)
		smallGot[#smallGot + 1] = str
	end)

	local before = #net.sentPackets
	smallC:FireServer(string.rep("x", 60))
	smallC:FireServer(string.rep("y", 60))
	c:flush()
	assert(#net.sentPackets - before == 2, "lowering Config.MaxPacketSize splits existing client queue at 100B")
	assert(#smallGot == 2 and #smallGot[1] == 60 and #smallGot[2] == 60, "split packets delivered cleanly")
end

-- 10. Listener error isolation on both sides: second listener + rest of packet still run
do
	local warnings: { string } = {}
	local pair = FakeNetwork.createPair({
		warn = function(...: any)
			local parts = {}
			for i = 1, select("#", ...) do
				parts[i] = tostring(select(i, ...))
			end
			warnings[#warnings + 1] = table.concat(parts, " ")
		end,
	})
	local s, c, net = pair.server, pair.client, pair.net
	local evS = s:register("ErrIso", s.Data.NumberU8, s.Data.String)
	local otherS = s:register("OtherIso", s.Data.NumberU8)
	local evC = c:register("ErrIso", c.Data.NumberU8, c.Data.String)
	local otherC = c:register("OtherIso", c.Data.NumberU8)
	net.flushDeferred()

	local sLog, cLog = {}, {}
	evS.OnServerEvent:Connect(function(_p, n, tag)
		error(`server boom {n}:{tag}`)
	end)
	evS.OnServerEvent:Connect(function(_p, n, tag)
		sLog[#sLog + 1] = `ev2:{n}:{tag}`
	end)
	otherS.OnServerEvent:Connect(function(_p, n)
		sLog[#sLog + 1] = `other:{n}`
	end)

	evC.OnClientEvent:Connect(function(n, tag)
		error(`client boom {n}:{tag}`)
	end)
	evC.OnClientEvent:Connect(function(n, tag)
		cLog[#cLog + 1] = `cev2:{n}:{tag}`
	end)
	otherC.OnClientEvent:Connect(function(n)
		cLog[#cLog + 1] = `cother:{n}`
	end)

	-- Client -> Server packet with multiple calls
	evC:FireServer(1, "a")
	otherC:FireServer(2)
	evC:FireServer(3, "b")
	c:flush()
	assert(#sLog == 3 and sLog[1] == "ev2:1:a" and sLog[2] == "other:2" and sLog[3] == "ev2:3:b",
		"server delivered second listener and remaining packet calls after listener error")
	assert(#warnings == 2 and string.find(warnings[1], "server boom 1:a", 1, true) ~= nil,
		"server listener error warned with message/traceback")

	-- Server -> Client packet with multiple calls
	evS:FireClient(pair.player1, 10, "x")
	otherS:FireClient(pair.player1, 20)
	cLog = {}
	s:flush()
	assert(#cLog == 2 and cLog[1] == "cev2:10:x" and cLog[2] == "cother:20",
		"client delivered second listener and remaining packet calls after listener error")
	assert(#warnings == 3 and string.find(warnings[3], "client boom 10:x", 1, true) ~= nil,
		"client listener error warned with message/traceback")
end

-- 11. A yielding listener, ordinary or Async, holds up neither the other
-- listeners nor the later calls of its packet.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local syncS = s:register("SyncYield", s.Data.NumberU8)
	local syncC = c:register("SyncYield", c.Data.NumberU8)
	local asyncS = s:register("AsyncYield", s.Data.NumberU8)
	local asyncC = c:register("AsyncYield", c.Data.NumberU8)
	net.flushDeferred()

	local log = {}
	syncS.OnServerEvent:Connect(function(_p, n)
		log[#log + 1] = `L1_start:{n}`
		net.task.wait(0.05)
		log[#log + 1] = `L1_end:{n}`
	end)
	syncS.OnServerEvent:Connect(function(_p, n)
		log[#log + 1] = `L2:{n}`
	end)

	syncC:FireServer(1)
	syncC:FireServer(2)
	c:flush()
	assert(
		table.concat(log, " ") == "L1_start:1 L2:1 L1_start:2 L2:2",
		`yielding Connect holds up nothing: {table.concat(log, " ")}`
	)
	net.advance(0.05)
	assert(
		table.concat(log, " ") == "L1_start:1 L2:1 L1_start:2 L2:2 L1_end:1 L1_end:2",
		`each call resumes: {table.concat(log, " ")}`
	)

	local asyncLog = {}
	asyncS.OnServerEvent:ConnectAsync(function(_p, n)
		asyncLog[#asyncLog + 1] = `A1_start:{n}`
		net.task.wait(0.05)
		asyncLog[#asyncLog + 1] = `A1_end:{n}`
	end)
	asyncS.OnServerEvent:Connect(function(_p, n)
		asyncLog[#asyncLog + 1] = `A2:{n}`
	end)
	asyncC:FireServer(10)
	asyncC:FireServer(20)
	c:flush()
	assert(#asyncLog == 4 and asyncLog[1] == "A1_start:10" and asyncLog[2] == "A2:10"
		and asyncLog[3] == "A1_start:20" and asyncLog[4] == "A2:20",
		"ConnectAsync does not block L2 or subsequent packet calls")
	net.advance(0.05)
	assert(#asyncLog == 6, "ConnectAsync listeners finished after wait")
end

-- 12. Idle Heartbeat disconnects on first empty frame and reconnects on next fire/inbound packet
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local evS = s:register("IdleHB", s.Data.NumberU8)
	local evC = c:register("IdleHB", c.Data.NumberU8)
	net.flushDeferred()

	assert(net.serverHeartbeatCount() == 0 and net.clientHeartbeatCount() == 0,
		"no Heartbeat connections while idle")

	-- Outbound client -> server flow
	evC:FireServer(7)
	assert(net.clientHeartbeatCount() == 1, "client connects Heartbeat after FireServer")
	assert(net.serverHeartbeatCount() == 0, "server still idle before packet arrives")

	net.stepHeartbeat() -- frame 1: client flushes (stays connected), server receives inbound (connects!)
	assert(net.clientHeartbeatCount() == 1, "client Heartbeat stays connected on flushing frame")
	assert(net.serverHeartbeatCount() == 1, "server Heartbeat connects on inbound packet")

	net.stepHeartbeat() -- frame 2: client empty (idle 1, stays warm); server clears inbound counts
	assert(net.clientHeartbeatCount() == 1, "client Heartbeat stays warm on 1st empty frame")
	assert(net.serverHeartbeatCount() == 1, "server stayed connected to finalize inbound frame")

	net.stepHeartbeat() -- frame 3: client empty (idle 2 -> disconnects); server empty (idle 1)
	assert(net.clientHeartbeatCount() == 0, "client Heartbeat disconnects after idle grace frames")
	assert(net.serverHeartbeatCount() == 1, "server Heartbeat stays warm on 1st empty frame")

	net.stepHeartbeat() -- frame 4: server empty (idle 2 -> disconnects)
	assert(net.serverHeartbeatCount() == 0, "server Heartbeat disconnects after idle grace frames")

	-- Manual flush followed by idle grace frames also disconnects
	evS:FireClient(pair.player1, 9)
	assert(net.serverHeartbeatCount() == 1, "server connects Heartbeat after FireClient")
	s:flush()
	net.stepHeartbeat()
	assert(net.serverHeartbeatCount() == 1, "server Heartbeat stays warm on 1st empty frame post flush")
	net.stepHeartbeat()
	assert(net.serverHeartbeatCount() == 0, "server Heartbeat disconnects after idle grace frames post manual flush")

	-- Inbound-only server frame resets _frameCallCounts before disconnecting
	evC:FireServer(11)
	c:flush()
	assert(net.serverHeartbeatCount() == 1 and s._runtime._frameCallCounts[pair.player1] == 1,
		"inbound call recorded and server Heartbeat armed")
	net.stepHeartbeat()
	assert(s._runtime._frameCallCounts[pair.player1] == nil, "Heartbeat reset _frameCallCounts")
	net.stepHeartbeat()
	net.stepHeartbeat()
	assert(net.serverHeartbeatCount() == 0, "server Heartbeat idle again")
end

-- 13. One runtime per DataModel enforcement
do
	local pair = FakeNetwork.createPair()
	local net = pair.net

	local secondServerLoader = net.createServerLoader()
	local okS, errS = pcall(function()
		secondServerLoader:require("src/init.luau")
	end)
	assert(not okS and string.find(tostring(errS), "already active", 1, true) ~= nil,
		`expected clear error for second server runtime, got: {tostring(errS)}`)

	local secondClientLoader = net.createClientLoader()
	local okC, errC = pcall(function()
		secondClientLoader:require("src/init.luau")
	end)
	assert(not okC and string.find(tostring(errC), "already active", 1, true) ~= nil,
		`expected clear error for second client runtime, got: {tostring(errC)}`)
end

print("events.spec: all event runtime tests passed")

-- A full Instance side list starts a new packet, like a full buffer does.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	c.Config.MaxInstancesPerPacket = 4
	s.Config.MaxInstancesPerPacket = 4

	local fixedS = s:register("OneInst", s.Data.Instance)
	local varS = s:register("InstAndText", s.Data.Instance, s.Data.String)
	local manyS = s:register("ManyInst", { s.Data.Instance })
	local fixedC = c:register("OneInst", c.Data.Instance)
	local varC = c:register("InstAndText", c.Data.Instance, c.Data.String)
	local manyC = c:register("ManyInst", { c.Data.Instance })
	net.flushDeferred()

	local got = {}
	fixedS.OnServerEvent:Connect(function(_player, inst)
		got[#got + 1] = inst.Name
	end)
	varS.OnServerEvent:Connect(function(_player, inst, text)
		got[#got + 1] = inst.Name .. text
	end)
	manyS.OnServerEvent:Connect(function(_player, list)
		got[#got + 1] = `many{#list}`
	end)

	local function folder(name: string): any
		local f = Instance.new("Folder")
		f.Name = name
		return f
	end

	table.clear(net.sentPackets)
	for i = 1, 6 do
		fixedC:FireServer(folder(`f{i}`))
	end
	for i = 1, 6 do
		varC:FireServer(folder(`v{i}`), "!")
	end
	assert(not pcall(function()
		manyC:FireServer({ folder("a"), folder("b"), folder("c"), folder("d"), folder("e") })
	end), "one call with more Instances than a packet allows still raises")
	c:flush()

	assert(#got == 12, `every call arrives, got {#got}`)
	for i = 1, 6 do
		assert(got[i] == `f{i}` and got[6 + i] == `v{i}!`, "calls keep their order and Instances")
	end
	assert(#net.sentPackets == 3, `12 Instances at 4 per packet make 3 packets, got {#net.sentPackets}`)
	print("events.spec: Instance side list splitting passed")
end

-- 14. Run-length event runs (>255 same-event calls, interleaved FIFO, batch error isolation, dynamic listeners, and yield mid-run)
do
	local warnings: { string } = {}
	local pair = FakeNetwork.createPair({
		warn = function(...: any)
			local parts = {}
			for i = 1, select("#", ...) do
				parts[i] = tostring(select(i, ...))
			end
			warnings[#warnings + 1] = table.concat(parts, " ")
		end,
	})
	local s, c, net = pair.server, pair.client, pair.net
	local aS = s:register("RunA", s.Data.NumberU16)
	local bS = s:register("RunB", s.Data.NumberU8)
	local aC = c:register("RunA", c.Data.NumberU16)
	local bC = c:register("RunB", c.Data.NumberU8)
	net.flushDeferred()

	-- Over 255 consecutive calls split across runs (255 + 45) while preserving order and interleaved calls.
	local order: { string } = {}
	aS.OnServerEvent:Connect(function(_p, v)
		order[#order + 1] = `A{v}`
	end)
	bS.OnServerEvent:Connect(function(_p, v)
		order[#order + 1] = `B{v}`
	end)

	for i = 1, 300 do
		aC:FireServer(i)
	end
	bC:FireServer(1)
	aC:FireServer(301)
	table.clear(net.sentPackets)
	c:flush()
	assert(#net.sentPackets == 1, "all 302 calls fit in one packet")
	assert(#order == 302 and order[1] == "A1" and order[255] == "A255" and order[300] == "A300" and order[301] == "B1" and order[302] == "A301",
		"run-length >255 and interleaved order preserved")

	-- Single listener throws on call 2 of a 4-call run: remaining calls still run.
	local errS = s:register("RunErr", s.Data.NumberU8)
	local errC = c:register("RunErr", c.Data.NumberU8)
	net.flushDeferred()
	local errGot: { number } = {}
	errS.OnServerEvent:Connect(function(_p, v)
		if v == 2 then
			error("mid-run boom")
		end
		errGot[#errGot + 1] = v
	end)
	for i = 1, 4 do
		errC:FireServer(i)
	end
	c:flush()
	assert(#errGot == 3 and errGot[1] == 1 and errGot[2] == 3 and errGot[3] == 4,
		"single-listener batch xpcall delivers calls after mid-run error")
	assert(#warnings == 1 and string.find(warnings[1], "mid-run boom", 1, true) ~= nil, "mid-run error warned")

	-- Listener disconnects itself and adds a second listener mid-run.
	local mutS = s:register("RunMut", s.Data.NumberU8)
	local mutC = c:register("RunMut", c.Data.NumberU8)
	net.flushDeferred()
	local mutLog: { string } = {}
	local c1: any
	c1 = mutS.OnServerEvent:Connect(function(_p, v)
		mutLog[#mutLog + 1] = `L1:{v}`
		if v == 1 then
			mutS.OnServerEvent:Connect(function(_p2, v2)
				mutLog[#mutLog + 1] = `L2:{v2}`
			end)
		elseif v == 2 then
			c1:Disconnect()
		end
	end)
	mutC:FireServer(1)
	mutC:FireServer(2)
	mutC:FireServer(3)
	c:flush()
	assert(
		#mutLog == 4 and mutLog[1] == "L1:1" and mutLog[2] == "L1:2" and mutLog[3] == "L2:2" and mutLog[4] == "L2:3",
		`listener mutation mid-run stayed exact: {table.concat(mutLog, ",")}`
	)

	-- Yielding inside a single-listener run does not hold up the rest of it.
	local yS = s:register("RunYield", s.Data.NumberU8)
	local yC = c:register("RunYield", c.Data.NumberU8)
	net.flushDeferred()
	local yLog: { string } = {}
	yS.OnServerEvent:Connect(function(_p, v)
		yLog[#yLog + 1] = `s{v}`
		if v == 1 then
			net.task.wait(0.05)
		end
		yLog[#yLog + 1] = `e{v}`
	end)
	yC:FireServer(1)
	yC:FireServer(2)
	c:flush()
	assert(table.concat(yLog, " ") == "s1 s2 e2", `call 2 runs while call 1 waits: {table.concat(yLog, " ")}`)
	net.advance(0.05)
	assert(table.concat(yLog, " ") == "s1 s2 e2 e1", `call 1 resumes: {table.concat(yLog, " ")}`)
	print("events.spec: run-length & batch dispatch passed")
end

-- SetRateLimit rejects NaN / non-finite windows, and 6+-arg tuples clear scratch between calls
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local evS = s:register(
		"SixArgs",
		s.Data.NumberU8,
		s.Data.optional(s.Data.String),
		s.Data.optional({ a = s.Data.NumberU8 }),
		s.Data.Boolean,
		s.Data.optional(s.Data.NumberU16),
		s.Data.optional(s.Data.String)
	)
	local evC = c:register(
		"SixArgs",
		c.Data.NumberU8,
		c.Data.optional(c.Data.String),
		c.Data.optional({ a = c.Data.NumberU8 }),
		c.Data.Boolean,
		c.Data.optional(c.Data.NumberU16),
		c.Data.optional(c.Data.String)
	)
	net.flushDeferred()

	assert(not pcall(function() evS:SetRateLimit(0 / 0, 1) end), "NaN maxCalls rejected")
	assert(not pcall(function() evS:SetRateLimit(1, 0 / 0) end), "NaN windowSeconds rejected")
	assert(not pcall(function() evS:SetRateLimit(1, math.huge) end), "infinite windowSeconds rejected")

	local received = {}
	evS.OnServerEvent:Connect(function(_p, ...)
		table.insert(received, table.pack(...))
	end)
	evC:FireServer(1, "hi", { a = 9 }, true, 300, "tail")
	evC:FireServer(2, nil, nil, false, nil, nil)
	c:flush()
	assert(#received == 2, "two 6-arg calls received")
	assert(received[1].n == 6 and received[1][1] == 1 and received[1][2] == "hi" and received[1][3].a == 9 and received[1][6] == "tail", "first 6-arg call")
	assert(received[2].n == 6 and received[2][1] == 2 and received[2][2] == nil and received[2][3] == nil and received[2][4] == false and received[2][5] == nil and received[2][6] == nil, "second 6-arg call keeps nils cleanly")
end

-- Missing replicated Instance map key skips pair cleanly; forged index-0 key still errors
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local mapS = s:register("InstMap", { [s.Data.Instance] = s.Data.NumberU8 })
	local mapC = c:register("InstMap", { [c.Data.Instance] = c.Data.NumberU8 })
	local afterS = s:register("InstMapAfter", s.Data.NumberU8)
	local afterC = c:register("InstMapAfter", c.Data.NumberU8)
	net.flushDeferred()

	local gotMap, afterLog = nil :: any, {}
	mapC.OnClientEvent:Connect(function(m)
		gotMap = m
	end)
	afterC.OnClientEvent:Connect(function(n)
		table.insert(afterLog, n)
	end)

	local unseen = Instance.new("Part")
	local seen = Instance.new("Part")
	mapS:FireClient(pair.player1, { [unseen] = 1, [seen] = 9 })
	afterS:FireClient(pair.player1, 77)
	local q = s._runtime._playerQueues[pair.player1].reliable
	q:flush(function(buf: buffer, instances: { any }?)
		local filtered: { any } = {}
		if instances ~= nil then
			for idx, inst in instances do
				filtered[idx] = if inst == unseen then false else inst
			end
		end
		net.sendRawToClient(false, buf, filtered)
	end)
	local mapKeys = 0
	for _ in gotMap do
		mapKeys += 1
	end
	assert(gotMap ~= nil and gotMap[seen] == 9 and mapKeys == 1, "missing Instance map key skipped cleanly while keeping seen key")
	assert(#afterLog == 1 and afterLog[1] == 77, "trailing call preserved after skipped Instance map key")

	local mapCodec = c._Compiler.compileType({ [c.Data.Instance] = c.Data.NumberU8 }, c.Config)
	local forged = buffer.create(8)
	buffer.writeu16(forged, 0, 1)
	buffer.writeu16(forged, 2, 0) -- index 0 (explicit nil Instance)
	buffer.writeu8(forged, 4, 5)
	local okZero, errZero = pcall(mapCodec.decode, forged, 0, 5, {})
	assert(not okZero and string.find(tostring(errZero), "invalid nil or NaN map key", 1, true) ~= nil, `index-0 key rejected: {errZero}`)
end
