--!strict
-- A transport error is reported after the other packets have had their turn.
-- No assumption about whether the engine rejects a particular Player argument.
local FakeNetwork = require("../Harness/FakeNetwork")
local Loader = require("../Harness/Loader")

-- Queue:flush also reports a false or nil error, even if a later send
-- raises with a different value.
do
	local Queue = Loader.new():require("src/init.luau")._Queue
	local function check(reason: any)
		local q = Queue.new(5)
		for i = 1, 2 do
			q:writeFixed(i, nil, 1, false, function(buf: buffer, off: number)
				buffer.writeu8(buf, off, 7)
				return off + 1
			end)
		end
		local attempts = 0
		local function fail()
			attempts += 1
			if attempts == 1 then error(reason, 0) end
			error("later failure", 0)
		end
		local ok, why = pcall(q.flush, q, fail, nil)
		assert(not ok and why == reason and attempts == 2, "lost the first error")
		assert(not q:flush(fail, nil) and attempts == 2, "replayed a failed packet")
	end
	check(false)
	check(nil)
end

local function settle(pair: any)
	for _ = 1, 4 do
		pair.net.stepHeartbeat()
	end
	assert(pair.net.serverHeartbeatCount() == 0 and pair.net.clientHeartbeatCount() == 0,
		"the frame connection must stop after the queues drain")
end

-- A failed packet in a split send must not leave a hole, lose the other
-- channel, or be replayed on the next frame. Exercise both directions and a
-- failure in either the sealed prefix or the last working buffer.
for _, serverSends in { false, true } do
	for _, failAt in { 1, 2, 4 } do
		local pair = FakeNetwork.createPair()
		local s, c, net = pair.server, pair.client, pair.net
		s.Config.MaxPacketSize, c.Config.MaxPacketSize = 128, 128
		local sBlob = s:register("Blob", s.Data.Buffer)
		local cBlob = c:register("Blob", c.Data.Buffer)
		local sLoose = s:register("Loose", s.Data.NumberU8):Unreliable()
		local cLoose = c:register("Loose", c.Data.NumberU8):Unreliable()
		net.flushDeferred()

		local sender = if serverSends then s else c
		local reliable = net.getRemotes()
		local method = if serverSends then "FireClient" else "FireServer"
		local original = reliable[method]
		local attempted = 0
		local problem = {}
		local function alsoFails(index: number): boolean
			return failAt == 2 and (index == 3 or index == 4)
		end
		reliable[method] = function(self: any, ...: any)
			attempted += 1
			if attempted == failAt then
				error(problem, 0)
			elseif alsoFails(attempted) then
				error("later transport failure", 0)
			end
			original(self, ...)
		end

		local got = {}
		local function record(b: buffer)
			table.insert(got, buffer.readu8(b, 0))
		end
		if serverSends then
			cBlob.OnClientEvent:Connect(record)
			cLoose.OnClientEvent:Connect(function(n) table.insert(got, n) end)
		else
			sBlob.OnServerEvent:Connect(function(_, b) record(b) end)
			sLoose.OnServerEvent:Connect(function(_, n) table.insert(got, n) end)
		end

		local function send(n: number)
			local b = buffer.create(96)
			buffer.writeu8(b, 0, n)
			if serverSends then
				sBlob:FireClient(pair.player1, b)
			else
				cBlob:FireServer(b)
			end
		end
		local expected = {}
		for i = 1, 4 do
			send(i)
			if i ~= failAt and not alsoFails(i) then table.insert(expected, i) end
		end
		if serverSends then
			sLoose:FireClient(pair.player1, 9)
		else
			cLoose:FireServer(9)
		end
		table.insert(expected, 9)
		local ok, why = pcall(sender.flush, sender)
		assert(not ok and why == problem, "manual flush must rethrow the original error value")
		assert(attempted == 4, "one failing packet blocked later packets")
		assert(table.concat(got, ",") == table.concat(expected, ","), "other packets must arrive once, in order")
		settle(pair)
		assert(attempted == 4 and #got == #expected, "a failed flush replayed a packet")
		send(7)
		settle(pair)
		assert(attempted == 5 and #got == #expected + 1 and got[#got] == 7, "a later valid send must still work")
	end
end

-- Make the first destination in the actual traversal fail every frame.
-- Picking it after enqueue makes this independent of hash iteration order.
do
	local pair = FakeNetwork.createPair()
	local s, net = pair.server, pair.net
	local players = { pair.player1, net.addPlayer("Second", false), net.addPlayer("Third", false) }
	local event = s:register("Ping", s.Data.NumberU8)
	local remote = net.getRemotes()
	local original = remote.FireClient
	local bad: any = nil
	local attempts = 0
	remote.FireClient = function(self: any, player: any, ...: any)
		if player == bad then
			attempts += 1
			error("simulated transport failure", 0)
		end
		original(self, player, ...)
	end
	for i = 1, 4 do
		table.clear(net.sentPackets)
		event:FireClients(players, i)
		bad = next(s._runtime._playerQueues)
		local ok, problem = pcall(net.stepHeartbeat)
		assert(not ok and string.find(tostring(problem), "simulated transport failure", 1, true))
		assert(attempts == i and #net.sentPackets == 2, "a transport error starved another player")
		local seen = {}
		for _, packet in net.sentPackets do
			assert(packet.player ~= bad and not seen[packet.player], "wrong destination or duplicate")
			seen[packet.player] = true
		end
	end
	settle(pair)
	assert(attempts == 4, "the broken destination was retried")
end

-- Sealing new packets or calling flush() re-entrantly while sealedPackets are
-- draining must never create sparse holes, lose packets, or crash.
do
	local Queue = Loader.new():require("src/init.luau")._Queue

	-- Scenario A: sendFn seals a 3rd packet while 2 sealed packets flush, and
	-- writes a 4th packet into the working buffer. All 4 must send in FIFO order.
	local q = Queue.new(32)
	local function writeTag(tag: number)
		q:writeVar1(1, function(buf: buffer, off: number)
			buffer.writeu8(buf, off, tag)
			buffer.fill(buf, off + 1, tag, 20)
			return off + 21
		end, false, tag)
	end
	writeTag(1)
	writeTag(2)
	q:sealCurrent() -- 2 sealed packets, working buffer empty

	local delivered = {}
	local function sendCapture(buf: buffer)
		local tag = buffer.readu8(buf, 4)
		table.insert(delivered, tag)
		if tag == 1 then
			-- Enqueues packet 3 (seals it via size overflow when #4 is written) and leaves #4 in working buffer.
			writeTag(3)
			writeTag(4)
		end
	end
	q:flush(sendCapture, nil)
	q:flush(sendCapture, nil)
	assert(#delivered == 4, `expected 4 packets, got {#delivered}`)
	assert(table.concat(delivered, ",") == "1,2,3,4", `expected FIFO 1,2,3,4, got {table.concat(delivered, ",")}`)
	assert(#q.sealedPackets == 0 and next(q.sealedPackets) == nil, "no leaked sparse entries in sealedPackets")

	-- Scenario B: re-entrant flush() inside sendFn while 2 sealed packets flush must not crash.
	local q2 = Queue.new(32)
	local function writeTag2(tag: number)
		q2:writeVar1(1, function(buf: buffer, off: number)
			buffer.writeu8(buf, off, tag)
			buffer.fill(buf, off + 1, tag, 20)
			return off + 21
		end, false, tag)
	end
	writeTag2(1)
	writeTag2(2)
	q2:sealCurrent()
	local reentrantLog = {}
	local didReentrant = false
	local function sendReentrant(buf: buffer)
		table.insert(reentrantLog, buffer.readu8(buf, 4))
		if not didReentrant then
			didReentrant = true
			q2:flush(sendReentrant, nil)
		end
	end
	q2:flush(sendReentrant, nil)
	assert(table.concat(reentrantLog, ",") == "1,2", `re-entrant flush corrupted delivery: {table.concat(reentrantLog, ",")}`)
end

print("flush_errors.spec: passed")
