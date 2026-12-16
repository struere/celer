--!strict
-- Listener behavior through the packet path: several calls of one received
-- batch, in both directions, with listeners that yield, error, disconnect or are
-- replaced between calls. Only what a caller can observe is asserted.

local FakeNetwork = require("../Harness/FakeNetwork")
local Gate = require("../Harness/Gate")
local expectLog = Gate.expectLog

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
local server, client, net, player = pair.server, pair.client, pair.net, pair.player1

local names = 0
local function name(): string
	names += 1
	return `Delivery{names}`
end

-- A channel in one direction: `listen` connects (hiding the server's player
-- argument), `send` queues a call and `flush` delivers the queue as one packet.
local function channel(direction: string, serverSchemas: { any }?, clientSchemas: { any }?): any
	local id = name()
	local evS = server:register(id, table.unpack(serverSchemas or { server.Data.NumberU16 }))
	local evC = client:register(id, table.unpack(clientSchemas or { client.Data.NumberU16 }))
	net.flushDeferred()
	local toServer = direction == "C2S"
	local signal = if toServer then evS.OnServerEvent else evC.OnClientEvent
	local ch: any = { signal = signal, server = evS, client = evC }
	function ch.listen(method: string, fn: (...any) -> ()): any
		if toServer then
			return signal[method](signal, function(from: any, ...: any)
				assert(from == player, "the sending player comes first")
				fn(...)
			end)
		end
		return signal[method](signal, fn)
	end
	function ch.send(...: any)
		if toServer then
			evC:FireServer(...)
		else
			evS:FireClient(player, ...)
		end
	end
	function ch.flush()
		if toServer then
			client:flush()
		else
			server:flush()
		end
	end
	function ch.batch(...: any)
		for i = 1, select("#", ...) do
			ch.send((select(i, ...)))
		end
		table.clear(net.sentPackets)
		ch.flush()
		assert(#net.sentPackets == 1, "the calls travel in one packet")
	end
	return ch
end

for _, direction in { "C2S", "S2C" } do
	-- 1. One ordinary listener, two calls in one batch: the second starts with
	-- its own payload while the first is still suspended.
	for _, method in { "Connect", "ConnectAsync" } do
		local ch = channel(direction)
		local gate = Gate.new()
		local log: { any } = {}
		ch.listen(method, function(n: number)
			log[#log + 1] = `s{n}`
			gate.hold()
			log[#log + 1] = `e{n}`
		end)
		ch.batch(11, 22)
		expectLog(log, "s11 s22", `{direction} {method}: both calls start`)
		assert(gate.held[1] ~= gate.held[2], "separate threads")
		gate.release(2)
		gate.release(1)
		expectLog(log, "e22 e11", `{direction} {method}: each keeps its payload`)
	end

	-- 2. Two listeners: neither the other listener nor the next call waits.
	do
		local ch = channel(direction)
		local gate = Gate.new()
		local log: { any } = {}
		ch.listen("Connect", function(n: number)
			log[#log + 1] = `a{n}`
			gate.hold()
			log[#log + 1] = `A{n}`
		end)
		ch.listen("Connect", function(n: number)
			log[#log + 1] = `b{n}`
		end)
		ch.batch(1, 2, 3)
		expectLog(log, "a1 b1 a2 b2 a3 b3", `{direction}: two listeners`)
		gate.releaseAll()
		expectLog(log, "A1 A2 A3", `{direction}: two listeners resume`)
	end

	-- 3. Once through a packet: alone, and beside a Connect listener.
	do
		local alone = channel(direction)
		local gate = Gate.new()
		local log: { any } = {}
		local conn: any
		conn = alone.listen("Once", function(n: number)
			log[#log + 1] = `once{n}:{conn.Connected}`
			gate.hold()
			log[#log + 1] = `done{n}`
		end)
		alone.batch(1, 2)
		expectLog(log, "once1:false", `{direction}: lone Once takes one call`)
		gate.releaseAll()
		expectLog(log, "done1", `{direction}: lone Once resumes`)

		local both = channel(direction)
		both.listen("Once", function(n: number)
			log[#log + 1] = `once{n}`
			gate.hold()
			log[#log + 1] = `done{n}`
		end)
		both.listen("Connect", function(n: number)
			log[#log + 1] = `c{n}`
		end)
		both.batch(1, 2)
		expectLog(log, "once1 c1 c2", `{direction}: Once beside Connect`)
		gate.releaseAll()
		expectLog(log, "done1", `{direction}: Once beside Connect resumes`)
	end

	-- 4. A listener that errors before it yields, and after resuming.
	for _, count in { 1, 2 } do
		table.clear(warnings)
		local ch = channel(direction)
		local gate = Gate.new()
		local log: { any } = {}
		ch.listen("Connect", function(n: number)
			if n == 1 then
				error("before yield")
			end
			log[#log + 1] = `s{n}`
			gate.hold()
			error(`after yield {n}`)
		end)
		if count == 2 then
			ch.listen("Connect", function(n: number)
				log[#log + 1] = `b{n}`
			end)
		end
		ch.batch(1, 2, 3)
		expectLog(log, if count == 1 then "s2 s3" else "b1 s2 b2 s3 b3", `{direction}: errors, {count} listeners`)
		assert(#warnings == 1 and string.find(warnings[1], "before yield", 1, true), "warned before yielding")
		gate.releaseAll()
		assert(#warnings == 3, `each resumed error warns, got {#warnings}`)
		assert(string.find(warnings[2], "after yield 2", 1, true), "first resumed error")
		assert(string.find(warnings[3], "after yield 3", 1, true), "second resumed error")
		ch.batch(4)
		expectLog(log, if count == 1 then "s4" else "s4 b4", `{direction}: the channel still works`)
		gate.releaseAll()
	end

	-- 5. A connection replaced between the calls of a batch while the replaced
	-- listener is suspended.
	do
		local ch = channel(direction)
		local gate = Gate.new()
		local log: { any } = {}
		local first: any
		first = ch.listen("Connect", function(n: number)
			log[#log + 1] = `old{n}`
			first:Disconnect()
			ch.listen("Connect", function(m: number)
				log[#log + 1] = `new{m}`
			end)
			gate.hold()
			log[#log + 1] = `resumed{n}`
		end)
		ch.batch(1, 2, 3)
		expectLog(log, "old1 new2 new3", `{direction}: replaced mid-batch`)
		gate.releaseAll()
		expectLog(log, "resumed1", `{direction}: the replaced listener finishes`)
	end

	-- 6. A listener added, or every listener disconnected, before a yield.
	do
		local ch = channel(direction)
		local gate = Gate.new()
		local log: { any } = {}
		ch.listen("Connect", function(n: number)
			log[#log + 1] = `a{n}`
			if n == 1 then
				ch.listen("Connect", function(m: number)
					log[#log + 1] = `b{m}`
				end)
				gate.hold()
			elseif n == 3 then
				ch.signal:DisconnectAll()
				gate.hold()
			end
		end)
		ch.batch(1, 2, 3, 4)
		expectLog(log, "a1 a2 b2 a3", `{direction}: added, then DisconnectAll`)
		gate.releaseAll()
		expectLog(log, "", `{direction}: nothing runs twice`)
		ch.batch(5)
		expectLog(log, "", `{direction}: no listeners left`)
	end

	-- 7. Refilled payloads: each callback sees its own call's values on entry,
	-- though the tables may be refilled once it yields.
	for _, count in { 1, 2 } do
		local sRow = { id = server.Data.NumberU8, hp = server.Data.NumberU16 }
		local cRow = { id = client.Data.NumberU8, hp = client.Data.NumberU16 }
		local ch = if direction == "C2S"
			then channel(direction, { server.Data.refilled({ sRow }) }, { { cRow } })
			else channel(direction, { { sRow } }, { client.Data.refilled({ cRow }) })
		local gate = Gate.new()
		local log: { any } = {}
		for i = 1, count do
			ch.listen("Connect", function(rows: { any })
				local seen = {}
				for j, row in rows do
					seen[j] = `{row.id}/{row.hp}`
				end
				log[#log + 1] = `L{i}:{table.concat(seen, ",")}`
				gate.hold()
			end)
		end
		ch.batch(
			{ { id = 1, hp = 100 }, { id = 2, hp = 200 } },
			{ { id = 3, hp = 300 } },
			{ { id = 4, hp = 400 }, { id = 5, hp = 500 }, { id = 6, hp = 600 } }
		)
		local expected = {}
		for _, rows in { "1/100,2/200", "3/300", "4/400,5/500,6/600" } do
			for i = 1, count do
				table.insert(expected, `L{i}:{rows}`)
			end
		end
		expectLog(log, table.concat(expected, " "), `{direction}: refilled values on entry, {count} listeners`)
		gate.releaseAll()
	end

	-- 8. Argument counts, with and without interior and trailing nils, for each
	-- decoder shape, through one listener, two, and Once.
	for argCount = 0, 7 do
		for _, mode in { "one", "two", "once" } do
			local sSchemas, cSchemas = {}, {}
			for i = 1, argCount do
				sSchemas[i] = server.Data.optional(server.Data.NumberU8)
				cSchemas[i] = client.Data.optional(client.Data.NumberU8)
			end
			local ch = channel(direction, sSchemas, cSchemas)
			local got: { string } = {}
			local function record(...: any)
				local parts = {}
				for i = 1, select("#", ...) do
					parts[i] = tostring((select(i, ...)))
				end
				got[#got + 1] = `{select("#", ...)}[{table.concat(parts, ",")}]`
			end
			ch.listen(if mode == "once" then "Once" else "Connect", record)
			if mode == "two" then
				ch.listen("Connect", record)
			end
			-- All nil, only the first set, only the last set.
			local calls: { { [number]: number } } = { {}, {}, {} }
			if argCount > 0 then
				calls[2][1] = 1
				calls[3][argCount] = 9
			end
			for _, values in calls do
				ch.send(table.unpack(values, 1, argCount))
			end
			ch.flush()
			local expected = {}
			for index, values in calls do
				if mode == "once" and index > 1 then
					break
				end
				local parts = {}
				for i = 1, argCount do
					parts[i] = tostring(values[i])
				end
				for _ = 1, if mode == "two" then 2 else 1 do
					table.insert(expected, `{argCount}[{table.concat(parts, ",")}]`)
				end
			end
			assert(
				table.concat(got, " ") == table.concat(expected, " "),
				`{direction} arity {argCount}, {mode}: expected {table.concat(expected, " ")}, got {table.concat(got, " ")}`
			)
		end
	end

	-- 9. A long run split over the run-length limit, every call yielding: all
	-- start before any resumes, and each completes once with its payload.
	do
		local ch = channel(direction)
		local gate = Gate.new()
		local started, completed, sum = 0, 0, 0
		ch.listen("Connect", function(n: number)
			started += 1
			gate.hold()
			completed += 1
			sum += n
		end)
		for i = 1, 300 do
			ch.send(i)
		end
		ch.flush()
		assert(started == 300 and completed == 0, `{direction}: {started} started, {completed} completed`)
		gate.releaseAll()
		assert(completed == 300 and sum == 300 * 301 / 2, `{direction}: {completed} completed, checksum {sum}`)
	end

	-- 10. Calls of other events in the same packet do not wait either.
	do
		local a, b = channel(direction), channel(direction)
		local gate = Gate.new()
		local log: { any } = {}
		a.listen("Connect", function(n: number)
			log[#log + 1] = `a{n}`
			gate.hold()
		end)
		b.listen("Connect", function(n: number)
			log[#log + 1] = `b{n}`
		end)
		a.send(1)
		b.send(2)
		a.send(3)
		a.flush()
		expectLog(log, "a1 b2 a3", `{direction}: interleaved events`)
		gate.releaseAll()
	end
end

-- 11. A rate-limited server event takes the other dispatch route; yielding does
-- not change which calls are accepted.
do
	local ch = channel("C2S")
	ch.server:SetRateLimit(3, 60)
	local gate = Gate.new()
	local log: { any } = {}
	ch.listen("Connect", function(n: number)
		log[#log + 1] = n
		gate.hold()
	end)
	ch.batch(1, 2, 3, 4, 5)
	expectLog(log, "1 2 3", "rate limit with a yielding listener")
	gate.releaseAll()
end

-- 12. Deferred delivery: the network event arrives later, and Celer adds no
-- deferral of its own after it.
do
	local deferred = FakeNetwork.createPair({ deferPackets = true })
	local s, c, dnet = deferred.server, deferred.client, deferred.net
	local function register(id: string): (any, any)
		local evS = s:register(id, s.Data.NumberU8)
		local evC = c:register(id, c.Data.NumberU8)
		dnet.flushDeferred()
		return evS, evC
	end
	local evS, evC = register("Deferred")
	local onceS, onceC = register("DeferredOnce")
	local cutS, cutC = register("DeferredCut")
	local log: { any } = {}
	local gate = Gate.new()
	evS.OnServerEvent:Connect(function(_, n)
		log[#log + 1] = n
		gate.hold()
	end)
	local once = onceS.OnServerEvent:Once(function(_, n)
		log[#log + 1] = `once{n}`
	end)
	local cut = cutS.OnServerEvent:Connect(function(_, n)
		log[#log + 1] = `cut{n}`
	end)
	-- Connected after Celer's own receive handler, so it runs after it within the
	-- same delivery.
	local reliable = dnet.getRemotes()
	reliable.OnServerEvent:Connect(function()
		log[#log + 1] = "delivered"
	end)

	evC:FireServer(1)
	evC:FireServer(2)
	onceC:FireServer(1)
	onceC:FireServer(2)
	cutC:FireServer(1)
	c:flush()
	evC:FireServer(3)
	onceC:FireServer(3)
	c:flush()
	expectLog(log, "", "nothing before delivery")
	assert(once.Connected, "a queued call has not consumed Once")
	cut:Disconnect()
	dnet.flushDeferred()
	expectLog(log, "1 2 once1 delivered 3 delivered", "delivery of two queued packets")
	assert(not once.Connected, "Once consumed on delivery")
	gate.releaseAll()
end

-- 13. In a place with deferred signals, standalone Fire is deferred but the
-- network path is not deferred again.
do
	local deferred = FakeNetwork.createPair({ deferPackets = true })
	local s, c, dnet = deferred.server, deferred.client, deferred.net
	local Signal = s._Signal
	-- Test hook: FakeNetwork has no BindableEvent for Celer to probe.
	Signal._setFireBehavior("Deferred")
	local evS = s:register("DeferredPlace", s.Data.NumberU8)
	local evC = c:register("DeferredPlace", c.Data.NumberU8)
	dnet.flushDeferred()
	local log: { any } = {}
	evS.OnServerEvent:Connect(function(_, n)
		log[#log + 1] = n
	end)
	local reliable = dnet.getRemotes()
	reliable.OnServerEvent:Connect(function()
		log[#log + 1] = "delivered"
	end)
	local plain = Signal.new()
	plain:Connect(function()
		log[#log + 1] = "plain"
	end)
	plain:Fire()
	expectLog(log, "", "standalone Fire waits for the resumption point")
	dnet.flushDeferred()
	expectLog(log, "plain", "standalone Fire delivered")
	evC:FireServer(1)
	evC:FireServer(2)
	c:flush()
	dnet.flushDeferred()
	expectLog(log, "1 2 delivered", "packet listeners start within the delivery")
	Signal._setFireBehavior(nil)
end

print("signal_delivery.spec: all packet delivery tests passed")
