--!strict
-- FireClients, FireAllClients and FireAllExcept encode a call once and copy its
-- bytes. Every case is checked against a second server that makes the same
-- calls with one FireClient per recipient: each player's packets must match in
-- order, byte for byte, with the same Instance side lists.

local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")
local Instance = roblox.Instance

type Side = {
	net: any,
	celer: any,
	events: { [string]: any },
	players: { any },
	encodes: { [string]: number },
}

-- A server with `playerCount` players. `counted` events count their encodes.
local function newSide(playerCount: number, declare: (any) -> { [string]: { any } }, config: { [string]: any }?): Side
	local net = FakeNetwork.new()
	local players = {}
	for i = 1, playerCount do
		players[i] = net.addPlayer("P" .. i, false)
	end
	local celer = net.createServerLoader():require("src/init.luau")
	for key, value in config or {} do
		celer.Config[key] = value
	end
	local side: Side = { net = net, celer = celer, events = {}, players = players, encodes = {} }
	local compileTuple = celer._Compiler.compileTuple
	local schemas = declare(celer.Data)
	local names = {}
	for name in schemas do
		table.insert(names, name)
	end
	table.sort(names)
	for _, name in names do
		side.encodes[name] = 0
		celer._Compiler.compileTuple = function(...)
			local tuple = compileTuple(...)
			local function count(encode: any): any
				return function(...)
					side.encodes[name] += 1
					return encode(...)
				end
			end
			if tuple.argCount == 1 and tuple.fixedSize == nil then
				local codec = table.clone(tuple.codecs[1])
				codec.encode = count(codec.encode)
				tuple.codecs[1] = codec
			else
				tuple.encode = count(tuple.encode)
			end
			return tuple
		end
		local schema = schemas[name]
		local ev = celer:register(name, table.unpack(schema, 1, schema.n or #schema))
		if string.sub(name, 1, 1) == "U" then
			ev:Unreliable()
		end
		side.events[name] = ev
	end
	celer._Compiler.compileTuple = compileTuple
	return side
end

-- What each player was sent since the last call, as one string per player.
local function takePackets(side: Side): ({ string }, number)
	local perPlayer: { [any]: { string } } = {}
	local count = #side.net.sentPackets
	for _, pkt in side.net.sentPackets do
		local list = perPlayer[pkt.player]
		if list == nil then
			list = {}
			perPlayer[pkt.player] = list
		end
		local insts = {}
		for i, inst in pkt.instances or {} do
			insts[i] = `{i}:{inst.Name}`
		end
		table.insert(list, `{pkt.channel}|{buffer.tostring(pkt.buf)}|{table.concat(insts, ",")}`)
	end
	table.clear(side.net.sentPackets)
	local out = {}
	for i, player in side.players do
		out[i] = table.concat(perPlayer[player] or {}, "\n")
	end
	return out, count
end

local function expectSamePackets(a: Side, b: Side, label: string): number
	a.celer:flush()
	b.celer:flush()
	local got, sent = takePackets(a)
	local want = takePackets(b)
	for i = 1, #want do
		assert(got[i] == want[i], `{label}: player {i} was sent different packets`)
	end
	return sent
end

-- Reads a packet back with the event codecs: { { name, args... } }.
local function decodePacket(side: Side, pkt: any): { any }
	local buf, calls = pkt.buf, {}
	local left, off = buffer.readu16(buf, 0), 2
	while left > 0 do
		local ev = side.celer._runtime._eventsById[buffer.readu8(buf, off)]
		local run = buffer.readu8(buf, off + 1)
		off += 2
		assert(run > 0 and run <= left, "bad run length")
		for _ = 1, run do
			local res = table.pack(ev._argsCodec.decode(buf, off, buffer.len(buf), pkt.instances))
			off = res[1]
			table.insert(calls, { name = ev._name, args = table.pack(table.unpack(res, 2, res.n)) })
		end
		left -= run
	end
	assert(off == buffer.len(buf), "packet not fully read")
	return calls
end

local function part(name: string): any
	local p = Instance.new("Part")
	p.Name = name
	return p
end

local function integers(n: number, seed: number): { number }
	local out = table.create(n)
	for i = 1, n do
		out[i] = (seed + 3 * i) % 256
	end
	return out
end

-- 1. A broadcast without Instances encodes once, whatever the recipients.
do
	local side = newSide(6, function(D)
		return {
			Any = { D.Any },
			Two = { D.Any, D.Any },
			Choice = { D.oneOf(D.NumberU8, D.Any) },
			Link = { D.Instance },
			Typed = { { D.NumberU8 } },
			UAny = { D.Any },
		}
	end, { InitialQueueCapacity = 4096 }) -- no growth, whose retry would count
	local function encodesOf(name: string, fire: () -> ()): number
		side.encodes[name] = 0
		fire()
		return side.encodes[name]
	end
	local ev, players = side.events, side.players
	local data = integers(100, 7)
	assert(encodesOf("Any", function()
		ev.Any:FireAllClients(data)
	end) == 1, "Data.Any list encodes once")
	assert(encodesOf("Two", function()
		ev.Two:FireAllExcept(players[2], table.pack("InputBegan", nil, 5, nil), { a = { b = 1 } })
	end) == 1, "packed arguments and nested maps encode once")
	assert(encodesOf("Choice", function()
		ev.Choice:FireClients({ players[3], players[4], players[5] }, "falls back to Any")
	end) == 1, "oneOf falling back to Any encodes once")
	assert(encodesOf("Link", function()
		ev.Link:FireAllClients(nil)
	end) == 1, "a nil Instance encodes once")
	assert(encodesOf("Typed", function()
		ev.Typed:FireAllClients(data)
	end) == 1, "typed list encodes once")
	assert(encodesOf("UAny", function()
		ev.UAny:FireAllClients({ 1, 2, 3 })
	end) == 1, "unreliable Data.Any encodes once")
	for _, targets in { {}, { players[1] } } do
		assert(encodesOf("Any", function()
			ev.Any:FireClients(targets, 5)
		end) == #targets, `{#targets} recipients`)
	end

	-- Instances: once while every side list numbers them alike, and never more
	-- than once per recipient when they do not.
	side.celer:flush()
	local held = { part("a"), { part("b") } }
	assert(encodesOf("Any", function()
		ev.Any:FireAllClients(held)
		ev.Any:FireAllClients(held)
	end) == 2, "Instances encode once per call while side lists agree")
	ev.Any:FireClient(players[4], part("only4"))
	assert(encodesOf("Any", function()
		ev.Any:FireAllClients(held)
	end) == 3, "only the recipients around the differing side list encode again")
	for i = 1, 6 do
		for _ = 1, i do
			ev.Link:FireClient(players[i], part("offset"))
		end
	end
	assert(encodesOf("Any", function()
		ev.Any:FireAllClients(held)
	end) <= 6, "no extra encode when every side list differs")
end

-- 2. Same packets as one FireClient per recipient: Instances at different side
-- list positions, duplicate and departed recipients, splits, both channels.
local function declareAll(D: any): { [string]: { any } }
	return {
		Any = { D.Any },
		AnyPair = { D.Any, D.Any },
		AnySix = { D.Any, D.NumberU8, D.Any, D.String, D.Any, D.Boolean },
		Choice = { D.oneOf(D.NumberU8, D.Instance, D.Any) },
		Fixed = { D.Instance, D.NumberU8 },
		Maybe = { D.optional(D.Instance) },
		Map = { { [D.String] = D.Any } },
		None = {},
		Numbers = { { D.NumberU8 } },
		Text = { D.String },
		UAny = { D.Any },
		UFixed = { D.NumberU8, D.Instance },
		UText = { D.String, D.Any },
		Vectors = { { D.Vector3F32 } },
	}
end

local function comparePair(playerCount: number, config: { [string]: any }?): (Side, Side)
	return newSide(playerCount, declareAll, config), newSide(playerCount, declareAll, config)
end

-- `targets` are player numbers. Side `b` makes the reference calls.
local function broadcast(a: Side, b: Side, name: string, targets: { number }, ...: any): boolean
	local list = {}
	for i, index in targets do
		list[i] = a.players[index]
	end
	local ok, err = pcall(a.events[name].FireClients, a.events[name], list, ...)
	local okRef, errRef = true, nil
	for _, index in targets do
		local okOne, errOne = pcall(b.events[name].FireClient, b.events[name], b.players[index], ...)
		if not okOne then
			okRef, errRef = false, errOne
			break
		end
	end
	assert(ok == okRef, `{name}: broadcast {tostring(err)}, one by one {tostring(errRef)}`)
	return ok
end

do
	local a, b = comparePair(5)
	local p, q, r = part("p"), part("q"), part("r")
	local packed = table.pack("InputBegan", nil, p, nil)
	-- Offsets and side lists differ between players before the broadcasts.
	for _, side in { a, b } do
		side.events.Text:FireClient(side.players[2], string.rep("x", 300))
		side.events.Any:FireClient(side.players[3], { q, { r } })
		side.events.Fixed:FireClient(side.players[5], p, 9)
	end
	broadcast(a, b, "Any", { 1, 2, 3, 4, 5 }, { hit = p, nested = { list = { 1, q, "s" } } })
	broadcast(a, b, "Any", { 1, 2, 3, 4, 5 }, packed)
	broadcast(a, b, "AnyPair", { 5, 1, 3 }, packed, nil)
	broadcast(a, b, "AnySix", { 2, 4, 1 }, p, 3, { q }, "mid", nil, true)
	broadcast(a, b, "Choice", { 1, 2, 3 }, r)
	broadcast(a, b, "Choice", { 3, 2, 1 }, { r, 4 })
	broadcast(a, b, "Fixed", { 1, 2, 3, 4, 5 }, q, 200)
	broadcast(a, b, "Maybe", { 1, 3, 5 }, p)
	broadcast(a, b, "Maybe", { 1, 3, 5 }, nil)
	broadcast(a, b, "Map", { 2, 3 }, { only = p })
	broadcast(a, b, "None", { 1, 2, 3 })
	-- The same player twice, next to each other and apart.
	broadcast(a, b, "Any", { 1, 1, 2, 1 }, { p, q })
	broadcast(a, b, "Any", { 4, 4, 4, 5 }, integers(50, 1))
	broadcast(a, b, "UFixed", { 1, 1, 3, 1 }, 7, p)
	broadcast(a, b, "UText", { 5, 4, 3, 2, 1 }, "unreliable", { q })
	assert(expectSamePackets(a, b, "mixed calls") > 0, "packets were sent")
	-- Nothing may be left in a queue for the next frame.
	assert(expectSamePackets(a, b, "empty frame") == 0, "nothing more to send")
end

-- 3. A player named twice whose second copy splits the packet: the copy moves
-- over its own source, and the third recipient reads from the moved one.
do
	local a, b = comparePair(3, { MaxPacketSize = 200, InitialQueueCapacity = 16 })
	for size = 60, 140 do
		for _, targets in { { 1, 1, 2 }, { 1, 1, 1, 1, 3 }, { 2, 1, 2, 2 } } do
			broadcast(a, b, "Any", targets, integers(size // 2, size))
			broadcast(a, b, "Text", targets, string.rep("ab", size // 2))
			broadcast(a, b, "Any", targets, { part("i"), string.rep("c", size) })
		end
		expectSamePackets(a, b, `self copy at {size} bytes`)
	end
end

-- 4. A shared table changed between sends: each call carries the table as it
-- was when fired.
do
	local a = newSide(3, declareAll)
	local got = {}
	local state = { score = 1, who = part("first") :: any }
	a.events.Any:FireAllClients(state)
	state.score = 2
	state.who = nil
	a.events.Any:FireAllClients(state)
	state.score = 3
	state.who = part("third")
	a.events.Any:FireAllExcept(a.players[2], state)
	a.celer:flush()
	for _, pkt in a.net.sentPackets do
		local line = {}
		for _, call in decodePacket(a, pkt) do
			local v = call.args[1]
			table.insert(line, `{v.score}{if v.who ~= nil then v.who.Name else "-"}`)
		end
		table.insert(got, `{pkt.player.Name}={table.concat(line, " ")}`)
	end
	table.sort(got)
	assert(
		table.concat(got, "; ") == "P1=1first 2- 3third; P2=1first 2-; P3=1first 2- 3third",
		`mutated table: {table.concat(got, "; ")}`
	)
end

-- 5. FireAllClients, FireAllExcept, departed players, and no recipients.
do
	local a = newSide(4, declareAll)
	local ev = a.events
	local function received(): string
		a.celer:flush()
		local line = {}
		for _, pkt in a.net.sentPackets do
			for _, call in decodePacket(a, pkt) do
				table.insert(line, `{pkt.player.Name}:{call.args[1][1]}`)
			end
		end
		table.clear(a.net.sentPackets)
		table.sort(line)
		return table.concat(line, " ")
	end
	ev.Any:FireAllClients({ 1 })
	assert(received() == "P1:1 P2:1 P3:1 P4:1", "FireAllClients")
	ev.Any:FireAllExcept(a.players[1], { 2 })
	assert(received() == "P2:2 P3:2 P4:2", "FireAllExcept skips the first player")
	ev.Any:FireAllExcept(nil, { 3 })
	assert(received() == "P1:3 P2:3 P3:3 P4:3", "FireAllExcept(nil)")
	local gone = a.players[3]
	a.net.removePlayer(gone)
	ev.Any:FireClients({ gone, a.players[2], gone, a.players[4] }, { 4 })
	assert(received() == "P2:4 P4:4", "departed players are skipped")
	assert(a.celer._runtime._playerQueues[gone] == nil, "no queue is made for a departed player")
	a.encodes.Any = 0
	ev.Any:FireClients({}, { 5 })
	ev.Any:FireClients({ gone }, { 5 })
	assert(a.encodes.Any == 0 and received() == "", "no recipients, no encode")
end

-- 6. A call that cannot be sent raises once, queues nothing for anyone, and
-- leaves what was queued before and after it alone.
do
	local a, b = comparePair(3, { MaxPacketSize = 400 })
	for _, side in { a, b } do
		side.events.Any:FireClient(side.players[2], part("kept"))
	end
	broadcast(a, b, "Any", { 1, 2, 3 }, "before")
	local bad = { part("lost"), { print } }
	assert(not broadcast(a, b, "Any", { 2, 1, 3 }, bad), "a function cannot be sent")
	assert(not broadcast(a, b, "AnyPair", { 1, 2 }, part("lost"), bad), "nor as a second argument")
	assert(not broadcast(a, b, "Any", { 3, 1 }, string.rep("x", 400)), "nor a call over the packet limit")
	assert(not broadcast(a, b, "Numbers", { 1, 2, 3 }, { "x" }), "nor a typed list of the wrong type")
	assert(not broadcast(a, b, "Text", { 1, 2, 3 }, string.rep("x", 400)), "nor a typed call over the limit")
	for _, queues in a.celer._runtime._playerQueues do
		for _, inst in queues.reliable.instances do
			assert(inst.Name == "kept", "a failed call left an Instance behind")
		end
	end
	broadcast(a, b, "Any", { 1, 2, 3 }, { "after", part("after") })
	expectSamePackets(a, b, "after failed calls")
end

-- 7. The frame connection starts for a broadcast, and for nothing else.
do
	local a = newSide(2, declareAll)
	a.events.Any:FireClients({}, 1)
	assert(a.celer._runtime._hbConn == nil, "no recipients, no frame connection")
	a.events.Any:FireAllClients(1)
	assert(a.celer._runtime._hbConn ~= nil, "a broadcast starts the frame connection")
	a.net.stepHeartbeat()
	assert(#a.net.sentPackets == 2, "and is sent at the end of the frame")
end

-- 8. Large typed broadcasts. Up to 0.1.2, one over twice the size of the last
-- (512 bytes at first) never returned.
do
	local a, b = comparePair(3)
	for _, size in { 600, 5000, 16000 } do
		broadcast(a, b, "Text", { 1, 2, 3 }, string.rep("x", size))
		broadcast(a, b, "Numbers", { 1, 2, 3 }, integers(size // 2, size))
	end
	assert(expectSamePackets(a, b, "large typed calls") == 3, "one packet per player")
end

-- 9. Random sequences with small packets and side lists.
do
	local state = 20261211
	local rng = {}
	function rng:NextNumber(): number
		state = (state * 1103515245 + 12345) % 2147483648
		return state / 2147483648
	end
	function rng:NextInteger(low: number, high: number): number
		return low + math.floor(self:NextNumber() * (high - low + 1))
	end
	local parts = {}
	for i = 1, 6 do
		parts[i] = part("I" .. i)
	end
	local function value(depth: number): any
		local roll = rng:NextInteger(1, if depth > 0 then 9 else 6)
		if roll == 1 then
			return rng:NextInteger(-70000, 70000)
		elseif roll == 2 then
			return rng:NextNumber() * 100
		elseif roll == 3 then
			return string.rep("s", rng:NextInteger(0, 60))
		elseif roll == 4 then
			return parts[rng:NextInteger(1, #parts)]
		elseif roll == 5 then
			return rng:NextInteger(0, 1) == 1
		elseif roll == 6 then
			return nil
		elseif roll == 7 then
			return integers(rng:NextInteger(0, 60), roll)
		elseif roll == 8 then
			return table.pack(value(depth - 1), value(depth - 1), value(depth - 1))
		end
		local map = {}
		for i = 1, rng:NextInteger(0, 4) do
			map["k" .. i] = value(depth - 1)
		end
		return map
	end
	local split = 0
	for round = 1, 6 do
		local a, b = comparePair(4, {
			MaxInstancesPerPacket = 1 + round,
			InitialQueueCapacity = rng:NextInteger(8, 256),
		})
		local frame = 0
		local function nextFrame()
			frame += 1
			split += expectSamePackets(a, b, `random round {round}, frame {frame}`)
			local reliable, unreliable = rng:NextInteger(120, 700), rng:NextInteger(80, 300)
			for _, side in { a, b } do
				side.celer.Config.MaxPacketSize = reliable
				side.celer.Config.MaxUnreliablePacketSize = unreliable
			end
		end
		nextFrame()
		for _ = 1, 600 do
			local targets = {}
			for i = 1, rng:NextInteger(0, 6) do
				targets[i] = rng:NextInteger(1, 4)
			end
			local names = { "Any", "Any", "AnyPair", "AnySix", "Choice", "Fixed", "Maybe", "None", "Numbers", "Text", "UAny", "UFixed", "UText" }
			local name = names[rng:NextInteger(1, #names)]
			local inst = if rng:NextInteger(1, 4) == 1 then nil else parts[rng:NextInteger(1, #parts)]
			if name == "Any" or name == "UAny" then
				broadcast(a, b, name, targets, value(2))
			elseif name == "Choice" then
				local v = value(2)
				broadcast(a, b, name, targets, if v == nil then 5 else v)
			elseif name == "AnyPair" then
				broadcast(a, b, name, targets, value(1), value(1))
			elseif name == "AnySix" then
				broadcast(a, b, name, targets, value(1), 3, value(1), "mid", inst, true)
			elseif name == "Fixed" then
				broadcast(a, b, name, targets, inst, round)
			elseif name == "UFixed" then
				broadcast(a, b, name, targets, round, inst)
			elseif name == "Maybe" then
				broadcast(a, b, name, targets, inst)
			elseif name == "Numbers" then
				broadcast(a, b, name, targets, integers(rng:NextInteger(0, 90), round))
			elseif name == "Text" then
				broadcast(a, b, name, targets, string.rep("t", rng:NextInteger(0, 90)))
			elseif name == "UText" then
				broadcast(a, b, name, targets, string.rep("u", rng:NextInteger(0, 40)), value(1))
			else
				broadcast(a, b, name, targets)
			end
			if rng:NextInteger(1, 12) == 1 then
				nextFrame()
			end
		end
		nextFrame()
	end
	assert(split > 1000, `random sequences sent only {split} packets`)
end

print("broadcast.spec: all broadcast tests passed")
