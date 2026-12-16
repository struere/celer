--!strict
-- A run of calls to one listener shares a thread for as long as the listener
-- returns without yielding. Sharing must not show: the same calls start in the
-- same order with their own arguments, whatever a listener does part way
-- through, and nothing keeps the packet once the dispatcher has moved on.

local FakeNetwork = require("../Harness/FakeNetwork")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local expectLog = Gate.expectLog

local warnings: { string } = {}
local handovers = 0

-- A connected pair whose Protocol hands calls to listener threads through a counter.
local net = FakeNetwork.new({
	warn = function(...: any)
		warnings[#warnings + 1] = table.concat({ ... }, " ")
	end,
})
local player = net.addPlayer("Player1", true)
local function side(loader: any): any
	local Signal = loader:require("src/Signal.luau")
	local spawnListener = Signal._spawn
	Signal._spawn = function(...: any)
		handovers += 1
		spawnListener(...)
	end
	return loader:require("src/init.luau")
end
local server, client = side(net.createServerLoader()), side(net.createClientLoader())

local names = 0
-- `listen` hides the server's player; `run` sends each packed argument list and flushes once.
local function channel(direction: string, schemas: (Data: any) -> ...any): any
	names += 1
	local id = `Shared{names}`
	local evS = server:register(id, schemas(server.Data))
	local evC = client:register(id, schemas(client.Data))
	net.flushDeferred()
	local toServer = direction == "C2S"
	local signal = if toServer then evS.OnServerEvent else evC.OnClientEvent
	local ch: any = { signal = signal }
	function ch.listen(fn: (...any) -> ()): any
		return signal:Connect(if not toServer then fn else function(from: any, ...: any)
			assert(from == player, "the sending player comes first")
			fn(...)
		end)
	end
	function ch.send(...: any)
		if toServer then evC:FireServer(...) else evS:FireClient(player, ...) end
	end
	function ch.flush()
		if toServer then client:flush() else server:flush() end
	end
	function ch.run(first: number, last: number)
		for i = first, last do ch.send(i) end
		handovers = 0
		ch.flush()
	end
	return ch
end
local function u16(Data: any): any return Data.NumberU16 end

for _, direction in { "C2S", "S2C" } do
	-- 1. The point of it: one handover for a run (>= 4), one a call for short runs (< 4).
	do
		local ch = channel(direction, u16)
		local log: { any } = {}
		ch.listen(function(n: number) log[#log + 1] = n end)
		ch.run(1, 2)
		expectLog(log, "1 2", `{direction}: run of 2`)
		assert(handovers == 2, `{direction}: run of 2 took {handovers} handovers`)
		ch.run(1, 3)
		expectLog(log, "1 2 3", `{direction}: run of 3`)
		assert(handovers == 3, `{direction}: run of 3 took {handovers} handovers`)
		ch.run(1, 4)
		expectLog(log, "1 2 3 4", `{direction}: run of 4`)
		assert(handovers == 1, `{direction}: run of 4 took {handovers} handovers`)
		ch.run(1, 8)
		expectLog(log, "1 2 3 4 5 6 7 8", `{direction}: a run`)
		assert(handovers == 1, `{direction}: a run of 8 took {handovers} handovers`)
		ch.run(1, 600)
		assert(#log == 600 and log[256] == 256 and log[600] == 600, `{direction}: calls past a full run`)
		assert(handovers == 3, `{direction}: 600 calls are three runs, not {handovers}`)
		table.clear(log)
	end

	-- 2. A listener that yields part way: the later calls start at once and not
	-- on its thread, and nothing runs again when it resumes.
	for at = 1, 6 do
		local ch = channel(direction, u16)
		local gate = Gate.new()
		local log: { any } = {}
		ch.listen(function(n: number)
			log[#log + 1] = n
			if n == at or n == 5 then
				gate.hold()
				log[#log + 1] = -n
			end
		end)
		ch.run(1, 6)
		expectLog(log, "1 2 3 4 5 6", `{direction}: call {at} yields`)
		ch.run(7, 10)
		expectLog(log, "7 8 9 10", `{direction}: the next run while {at} is suspended`)
		assert(gate.held[1] ~= gate.held[2], "separate threads")
		gate.releaseAll()
		expectLog(log, if at == 5 then "-5" elseif at > 5 then "-5 -6" else `-{at} -5`, `{direction}: each suspended call finishes once`)
		ch.run(1, 4)
		expectLog(log, "1 2 3 4", `{direction}: a run afterwards`)
	end

	-- 3. Errors are warned once each, before and after a yield, and skip nothing.
	do
		local ch = channel(direction, u16)
		local gate = Gate.new()
		local log: { any } = {}
		ch.listen(function(n: number)
			log[#log + 1] = n
			if n == 2 or n == 4 then error(`boom{n}`) end
			if n == 5 then
				gate.hold()
				error("late")
			end
		end)
		table.clear(warnings)
		ch.run(1, 7)
		expectLog(log, "1 2 3 4 5 6 7", `{direction}: errors skip nothing`)
		assert(#warnings == 2 and string.find(warnings[1], "Signal listener error:\n", 1, true) == 1, `{#warnings} warnings`)
		assert(string.find(warnings[1], "boom2", 1, true) and string.find(warnings[2], "boom4", 1, true), warnings[1])
		gate.releaseAll()
		assert(#warnings == 3 and string.find(warnings[3], "late", 1, true), "an error after a yield is warned")
		table.clear(warnings)
	end

	-- 4. The listener set changes during a call.
	do
		local ch = channel(direction, u16)
		local log: { any } = {}
		local conn: any
		conn = ch.listen(function(n: number)
			log[#log + 1] = n
			if n == 3 then
				ch.listen(function(m: number) log[#log + 1] = `b{m}` end)
			elseif n == 5 then
				conn:Disconnect()
			end
		end)
		ch.run(1, 7)
		expectLog(log, "1 2 3 4 b4 5 b5 b6 b7", `{direction}: one added, then one gone`)
		local alone = channel(direction, u16)
		alone.signal:Connect(function() alone.signal:DisconnectAll() log[#log + 1] = "only" end)
		alone.run(1, 5)
		expectLog(log, "only", `{direction}: nobody left`)
		-- Replaced by another lone listener.
		local swap = channel(direction, u16)
		local old: any
		old = swap.listen(function(n: number)
			log[#log + 1] = `o{n}`
			if n == 2 then
				old:Disconnect()
				swap.listen(function(m: number) log[#log + 1] = `n{m}` end)
			end
		end)
		swap.run(1, 6)
		expectLog(log, "o1 o2 n3 n4 n5 n6", `{direction}: replaced`)
	end

	-- 5. A call delivered from inside a listener, on the same event.
	do
		local ch = channel(direction, u16)
		local log: { any } = {}
		ch.listen(function(n: number)
			log[#log + 1] = n
			if n == 2 then
				for i = 11, 14 do ch.send(i) end
				ch.flush()
				log[#log + 1] = "back"
			end
		end)
		ch.run(1, 5)
		expectLog(log, "1 2 11 12 13 14 back 3 4 5", `{direction}: nested`)
	end

	-- 6. No argument, and several with holes.
	do
		local none = channel(direction, function() return end)
		local count, held = 0, Gate.new()
		none.listen(function(...: any)
			assert(select("#", ...) == 0, "no arguments")
			count += 1
			if count == 3 then held.hold() end
		end)
		for _ = 1, 6 do none.send() end
		none.flush()
		assert(count == 6, `{direction}: {count} of 6 empty calls`)
		held.releaseAll()
		assert(count == 6, "nothing runs twice")
		for arity = 2, 6 do
			local ch = channel(direction, function(Data: any)
				local list = table.create(arity, Data.optional(Data.NumberU16))
				return table.unpack(list, 1, arity)
			end)
			local log: { any } = {}
			local gate = Gate.new()
			ch.listen(function(...: any)
				assert(select("#", ...) == arity, `{arity} arguments arrive as {select("#", ...)}`)
				local first, last = ..., (select(arity, ...))
				if first == 4 then gate.hold() end
				log[#log + 1] = `{first}:{last}`
			end)
			for i = 1, 6 do
				local args: { any } = { [1] = i }
				if i % 2 == 0 then args[arity] = 10 * i end
				ch.send(table.unpack(args, 1, arity))
			end
			ch.flush()
			expectLog(log, "1:nil 2:20 3:nil 5:nil 6:60", `{direction}: arity {arity}`)
			gate.releaseAll()
			expectLog(log, "4:40", `{direction}: arity {arity} resumes`)
		end
	end

	-- 7. Refilled rows are right at every entry of a run.
	do
		local ch = channel(direction, function(Data: any) return Data.refilled({ { a = Data.NumberU8 } }) end)
		local log: { any } = {}
		local rows: any
		ch.listen(function(value: any)
			assert(rows == nil or rows == value, "the rows are reused")
			rows = value
			log[#log + 1] = value[1].a
		end)
		for i = 1, 5 do ch.send({ { a = i } }) end
		ch.flush()
		expectLog(log, "1 2 3 4 5", `{direction}: refilled rows`)
	end
end

-- 8. A call that does not decode ends the packet without a word: calls before
-- it are delivered once, and the next packet is.
do
	local ch = channel("C2S", function(Data: any) return Data.String end)
	local log: { any } = {}
	ch.listen(function(s: string) log[#log + 1] = s end)
	for i = 1, 5 do ch.send(`v{i}`) end
	table.clear(net.sentPackets)
	ch.flush()
	expectLog(log, "v1 v2 v3 v4 v5", "intact")
	local whole: buffer = net.sentPackets[1].buf
	for cut = 1, 3 do
		local short = buffer.create(buffer.len(whole) - cut)
		buffer.copy(short, 0, whole, 0, buffer.len(short))
		table.clear(warnings)
		net.sendRawToServer(player, false, short, nil)
		expectLog(log, "v1 v2 v3 v4", `cut by {cut}`)
		assert(#warnings == 0, "a malformed packet is not a listener error")
	end
	net.sendRawToServer(player, false, whole, nil)
	expectLog(log, "v1 v2 v3 v4 v5", "the next packet")
end

-- 9. Neither a suspended listener nor the recycled freeSt keeps the packet buffer alive.
do
	local ch = channel("C2S", u16)
	local gate = Gate.new()
	ch.listen(function(n: number)
		if n == 3 then gate.hold() end
	end)
	for i = 1, 40 do ch.send(i) end
	table.clear(net.sentPackets)
	ch.flush()
	-- In a function of its own, so no register of this one keeps the packet.
	local function deliverCopy(): any
		local sent: buffer = net.sentPackets[1].buf
		local copy = buffer.create(buffer.len(sent))
		buffer.copy(copy, 0, sent, 0, buffer.len(copy))
		net.sendRawToServer(player, false, copy, nil)
		return setmetatable({ copy }, { __mode = "v" }) :: any
	end
	local weak = deliverCopy()
	assert(#gate.held == 2, "both packets' third calls are suspended")
	assert(Gate.collected(weak), "a suspended listener keeps the packet")
	gate.releaseAll()

	local syncCh = channel("C2S", u16)
	local seen = 0
	syncCh.listen(function()
		seen += 1
	end)
	for i = 1, 40 do syncCh.send(i) end
	table.clear(net.sentPackets)
	syncCh.flush()
	assert(seen == 40, "first sync run delivered all 40")
	local function deliverSyncCopy(): any
		local sent: buffer = net.sentPackets[1].buf
		local copy = buffer.create(buffer.len(sent))
		buffer.copy(copy, 0, sent, 0, buffer.len(copy))
		net.sendRawToServer(player, false, copy, nil)
		return setmetatable({ copy }, { __mode = "v" }) :: any
	end
	local weakSync = deliverSyncCopy()
	assert(seen == 80, "second sync run delivered all 40")
	assert(Gate.collected(weakSync), "recycled state table keeps the packet")
end

-- 10. A listener's thread cancelled while it is suspended takes nothing with it.
do
	local ch = channel("C2S", u16)
	local log: { any } = {}
	local victim: thread
	ch.listen(function(n: number)
		log[#log + 1] = n
		if n == 2 then
			victim = coroutine.running()
			coroutine.yield()
		end
	end)
	ch.run(1, 5)
	coroutine.close(victim)
	ch.run(3, 6)
	expectLog(log, "1 2 3 4 5 3 4 5 6", "after a cancelled thread")
end

finished()
print("shared_run.spec: all shared run tests passed")
