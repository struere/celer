--!strict
-- A call that raises leaves no trace in what is sent. Each case writes the same
-- valid calls twice, once with a failing call among them, and compares the
-- packets: their number, bytes, order and Instances. Every case runs, so a
-- failure lists all that did not hold.

local FakeNetwork = require("../Harness/FakeNetwork")
local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")

local Celer = Loader.new():require("src/init.luau")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Queue = Celer._Queue

local failures: { string } = {}
local passed = 0

local function case(name: string, fn: () -> ())
	local ok, err = pcall(fn)
	if ok then
		passed += 1
	else
		failures[#failures + 1] = `{name}\n    {tostring(err)}`
	end
end

local function eq(got: any, want: any, label: string)
	if got ~= want then
		error(`{label}: expected {tostring(want)}, got {tostring(got)}`, 0)
	end
end

local function hex(bytes: string): string
	local shown = string.gsub(string.sub(bytes, 1, 48), ".", function(c)
		return string.format("%02x ", string.byte(c))
	end)
	return `{#bytes} bytes: {shown}`
end

type Packet = { bytes: string, instances: { any } }

local function samePackets(got: { Packet }, want: { Packet }, label: string)
	local sizes: { string } = {}
	for i, packet in got do
		sizes[i] = tostring(#packet.bytes)
	end
	eq(#got, #want, `{label}: packets (sizes {table.concat(sizes, ", ")})`)
	for i, packet in want do
		if got[i].bytes ~= packet.bytes then
			error(`{label}: packet {i}: expected {hex(packet.bytes)}, got {hex(got[i].bytes)}`, 0)
		end
		eq(#got[i].instances, #packet.instances, `{label}: Instances in packet {i}`)
		for at, instance in packet.instances do
			assert(got[i].instances[at] == instance, `{label}: Instance {at} of packet {i} is another one`)
		end
	end
end

-- ---------------------------------------------------------------------------
-- 1. The queue alone: every way it writes a call.

local P: { any } = {}
for i = 1, 4 do
	P[i] = roblox.Instance.new("Part")
end

-- Two Instances fit a packet.
local LIMITED = table.clone(Celer.Config)
LIMITED.MaxInstancesPerPacket = 2

local function tuple(...: any): any
	return Compiler.compileTuple({ ... }, LIMITED)
end

local U8 = tuple(Data.NumberU8)
local WIDE = tuple(Data.NumberF64, Data.NumberF64, Data.NumberU8)
local TEXT = tuple(Data.String)
local TEXT_U8 = tuple(Data.String, Data.NumberU8)
local ONE = tuple(Data.Instance, Data.NumberU8)
local TWO = tuple(Data.Instance, Data.Instance)
local TWO_U8 = tuple(Data.Instance, Data.Instance, Data.NumberU8)
local THREE = tuple(Data.Instance, Data.Instance, Data.Instance)
local TEXT_THREE = tuple(Data.String, Data.Instance, Data.Instance, Data.Instance)
local TEXT_1 = Compiler.compileType(Data.String, LIMITED).encode
local THREE_1 = Compiler.compileType({ a = Data.Instance, b = Data.Instance, c = Data.Instance }, LIMITED).encode

local function nothing(_buf: buffer, off: number): number
	return off
end

local function fixed(q: any, id: number, req: number?, codec: any, ...: any)
	q:writeFixed(id, req, codec.fixedSize, codec.hasInstance, codec.encode, ...)
end

-- A one-argument codec of as many bytes as its value says, which raises after
-- writing them if told to.
type Run = { size: number, bad: boolean? }
local function runSize(value: Run): number
	return value.size
end
local function runEncode(buf: buffer, off: number, value: Run): number
	buffer.fill(buf, off, value.size, value.size)
	if value.bad then
		error("bad sized value")
	end
	return off + value.size
end

type Write = (q: any) -> ()
type Bad = {
	name: string,
	text: string,
	eventOnly: boolean?,
	-- The error is the codec's own, whatever the queue did before giving up.
	codecError: boolean?,
	write: (q: any, id: number, req: number?) -> (),
}

local TOO_LARGE = "Celer: payload exceeds maximum packet size"
local TOO_MANY = "Instance side list limit exceeded"
local BAD: { Bad } = {
	{ name = "fixed, bad value", text = "expected", codecError = true, write = function(q, id, req)
		fixed(q, id, req, U8, "x")
	end },
	{ name = "wide fixed, bad value", text = "expected", codecError = true, write = function(q, id, req)
		fixed(q, id, req, WIDE, 1, 2, "x")
	end },
	{ name = "fixed, too large", text = TOO_LARGE, write = function(q, id, req)
		q:writeFixed(id, req, 5000, false, nothing)
	end },
	{ name = "fixed with an Instance, bad value", text = "expected", codecError = true, write = function(q, id, req)
		fixed(q, id, req, ONE, P[3], "x")
	end },
	{ name = "fixed, too many Instances", text = TOO_MANY, codecError = true, write = function(q, id, req)
		fixed(q, id, req, THREE, P[3], P[4], P[3])
	end },
	{ name = "fixed, bad value after two Instances", text = "expected", codecError = true, write = function(q, id, req)
		fixed(q, id, req, TWO_U8, P[3], P[4], "x")
	end },
	{ name = "variable, bad value", text = "expected", codecError = true, write = function(q, id, req)
		q:writeVar(id, req, TEXT_U8.encode, "abc", "x")
	end },
	{ name = "variable, bad value after a long one", text = "expected", codecError = true, write = function(q, id, req)
		q:writeVar(id, req, TEXT_U8.encode, string.rep("s", 14), "x")
	end },
	{ name = "variable, too large", text = TOO_LARGE, write = function(q, id, req)
		q:writeVar(id, req, TEXT.encode, string.rep("s", 5000))
	end },
	{ name = "variable, too many Instances", text = TOO_MANY, codecError = true, write = function(q, id, req)
		q:writeVar(id, req, TEXT_THREE.encode, "a", P[3], P[4], P[3])
	end },
	{ name = "one argument, bad value", text = "expected", codecError = true, eventOnly = true, write = function(q, id)
		q:writeVar1(id, TEXT_1, false, 5)
	end },
	{ name = "one argument, too large", text = TOO_LARGE, eventOnly = true, write = function(q, id)
		q:writeVar1(id, TEXT_1, false, string.rep("s", 5000))
	end },
	{ name = "one argument, too many Instances", text = TOO_MANY, codecError = true, eventOnly = true, write = function(q, id)
		q:writeVar1(id, THREE_1, true, { a = P[3], b = P[4], c = P[3] })
	end },
	{ name = "sized, bad value", text = "bad sized value", codecError = true, eventOnly = true, write = function(q, id)
		q:writeSized1(id, runSize, runEncode, { size = 1, bad = true })
	end },
	{ name = "wide sized, bad value", text = "bad sized value", codecError = true, eventOnly = true, write = function(q, id)
		q:writeSized1(id, runSize, runEncode, { size = 17, bad = true })
	end },
	{ name = "sized, too large", text = TOO_LARGE, eventOnly = true, write = function(q, id)
		q:writeSized1(id, runSize, runEncode, { size = 5000 })
	end },
}

local function times(count: number, write: Write): Write
	return function(q)
		for _ = 1, count do
			write(q)
		end
	end
end
local function u8(id: number, value: number): Write
	return function(q)
		fixed(q, id, nil, U8, value)
	end
end
local function text(id: number, value: string): Write
	return function(q)
		q:writeVar(id, nil, TEXT.encode, value)
	end
end
local function empty(q: any)
	q:writeFixed(1, nil, 0, false, nothing)
end
local function request(q: any)
	fixed(q, 1, 77, U8, 5)
end
local function two(a: any, b: any): Write
	return function(q)
		fixed(q, 1, nil, TWO, a, b)
	end
end

-- `long` runs are only followed by what can end or join one.
local BEFORE: { { name: string, writes: { Write }, long: boolean? } } = {
	{ name = "nothing", writes = {} },
	{ name = "one call", writes = { u8(1, 10) } },
	{ name = "a run of three", writes = { times(3, u8(1, 11)) } },
	{ name = "a run after another event's", writes = { u8(2, 12), u8(1, 13), u8(1, 14) } },
	{ name = "a run after a request", writes = { u8(1, 15), request, u8(1, 16) } },
	{ name = "a request after a run", writes = { u8(1, 17), request } },
	{ name = "254 calls", long = true, writes = { times(254, empty) } },
	{ name = "255 calls", long = true, writes = { times(255, empty) } },
	{ name = "256 calls", long = true, writes = { times(256, empty) } },
	{ name = "one Instance", writes = { two(P[1], nil) } },
	{ name = "a full side list", writes = { u8(2, 18), two(P[1], P[2]), two(nil, nil) } },
	{ name = "packets already sealed", writes = { times(3, text(1, "twelve bytes")), two(P[1], P[2]), two(P[2], nil) } },
}

local AFTER: { { name: string, writes: { Write }, long: boolean? } } = {
	{ name = "nothing", writes = {} },
	{ name = "the same event", long = true, writes = { u8(1, 20), u8(1, 21) } },
	{ name = "the same event, variable", writes = { text(1, "a"), text(1, "b") } },
	{ name = "the same event, one argument", writes = { function(q)
		q:writeVar1(1, TEXT_1, false, "c")
	end } },
	{ name = "the same event, sized", writes = { function(q)
		q:writeSized1(1, runSize, runEncode, { size = 3 })
	end } },
	{ name = "the same event with Instances", writes = { two(nil, nil), two(P[4], nil), two(P[3], P[4]) } },
	{ name = "the same event, copied", writes = { function(q)
		local bytes = buffer.fromstring("....xyz")
		assert(q:appendCopy(1, bytes, 4, 3, {}, 0, 0), "copied")
	end } },
	{ name = "another event, then the first", writes = { u8(2, 22), u8(1, 23) } },
	{ name = "a request", long = true, writes = { request, u8(1, 24) } },
	{ name = "a failure sentinel", writes = { function(q)
		q:writeFixed(0, 0x8000 + 77, 0, false, nothing)
	end, u8(1, 25) } },
	{ name = "a call for a new packet", writes = { text(1, "seventeen bytes!!"), u8(1, 26) } },
}

local function send(q: any): { Packet }
	local out: { Packet } = {}
	q:flush(function(buf: buffer, instances: { any }?)
		table.insert(out, { bytes = buffer.tostring(buf), instances = table.clone(instances or {}) })
	end, nil)
	return out
end

local function run(q: any, writes: { Write })
	for _, write in writes do
		write(q)
	end
end

-- The calls a failed one must leave alone, as the queue holds them.
local function state(q: any): any
	return {
		calls = q.callCount,
		offset = q.offset,
		run = q._runCount,
		runEvent = if q._runCount > 0 then q._runEventId else nil,
		runAt = if q._runCount > 0 then q._runCountOff else nil,
		sealed = table.clone(q.sealedPackets),
		instances = table.clone(q.instances),
	}
end
local function sameState(q: any, want: any, label: string)
	local got = state(q)
	for _, field in { "calls", "offset", "run", "runEvent", "runAt" } do
		eq(got[field], want[field], `{label}: {field}`)
	end
	for _, field in { "sealed", "instances" } do
		eq(#got[field], #want[field], `{label}: {field}`)
		for i, held in want[field] do
			assert(got[field][i] == held, `{label}: {field} [{i}] is another one`)
		end
	end
end

-- Counts the packets a queue closes while it looks for room.
local seals = 0
local function newQueue(limit: number): any
	local q = Queue.new(limit, 8)
	q.sealCurrent = function(self: any)
		seals += 1
		return Queue.sealCurrent(self)
	end
	return q
end

local function mustFail(q: any, bad: Bad, id: number, req: number?, label: string)
	local alone = Queue.new(q.maxPacketSize, 8)
	local _, own = pcall(bad.write, alone, id, req)
	local was = state(q)
	local ok, err = pcall(bad.write, q, id, req)
	assert(not ok, `{label}: the call raises`)
	assert(string.find(tostring(err), bad.text, 1, true) ~= nil, `{label}: raised "{err}", expected "{bad.text}"`)
	if bad.codecError then
		eq(err, own, `{label}: error`)
	end
	sameState(q, was, label)
end

local sealedAndUndone: { [string]: number } = {}
for _, bad in BAD do
	for _, kind in { "same event", "another event", "request" } do
		if bad.eventOnly and kind == "request" then
			continue
		end
		local id = if kind == "another event" then 9 else 1
		local req = if kind == "request" then 300 else nil
		for _, limit in { 24, 4096 } do
			case(`{bad.name}, {kind}, limit {limit}`, function()
				for _, before in BEFORE do
					for _, after in AFTER do
						if before.long and not after.long then
							continue
						end
						local label = `{before.name} / {after.name}`
						local control, q = newQueue(limit), newQueue(limit)
						run(control, before.writes)
						run(control, after.writes)
						run(q, before.writes)
						seals = 0
						mustFail(q, bad, id, req, label)
						sealedAndUndone[bad.name] = (sealedAndUndone[bad.name] or 0) + seals
						-- Once more: the state put back can be put back again.
						mustFail(q, bad, id, req, `{label}, again`)
						run(q, after.writes)
						samePackets(send(q), send(control), label)
					end
				end
			end)
		end
	end
end

case("the failing calls above that can seal a packet did", function()
	for _, name in {
		"wide fixed, bad value",
		"fixed, too many Instances",
		"fixed, bad value after two Instances",
		"variable, bad value after a long one",
		"variable, too large",
		"variable, too many Instances",
		"one argument, too large",
		"one argument, too many Instances",
		"wide sized, bad value",
	} do
		assert((sealedAndUndone[name] or 0) > 0, `"{name}" never sealed a packet`)
	end
end)

-- A packet that holds as many calls as its count allows is sealed for any call.
case("a failing call after 65,535 others", function()
	local control, q = newQueue(4096), newQueue(4096)
	for _, each in { control, q } do
		for _ = 1, 65535 do
			empty(each)
		end
		eq(each.callCount, 65535, "setup: calls in the packet")
		eq(#each.sealedPackets, 0, "setup: packets sealed")
	end
	for _, bad in BAD do
		mustFail(q, bad, 1, nil, bad.name)
	end
	run(control, { u8(1, 30) })
	run(q, { u8(1, 30) })
	samePackets(send(q), send(control), "sent")
end)

case("random calls with failing ones among them", function()
	for seed = 1, 150 do
		math.randomseed(seed)
		local limit = ({ 24, 40, 900 })[seed % 3 + 1]
		local control, q = newQueue(limit), newQueue(limit)
		for step = 1, 60 do
			if math.random() < 0.4 then
				local bad = BAD[math.random(#BAD)]
				local req = if not bad.eventOnly and math.random() < 0.3 then step else nil
				mustFail(q, bad, math.random(2), req, `seed {seed}, step {step}, {bad.name}`)
			elseif math.random() < 0.05 then
				samePackets(send(q), send(control), `seed {seed}, step {step}`)
			else
				local pick = AFTER[math.random(#AFTER)]
				run(control, pick.writes)
				run(q, pick.writes)
			end
		end
		samePackets(send(q), send(control), `seed {seed}`)
	end
end)

-- ---------------------------------------------------------------------------
-- 2. What valid calls look like, byte for byte.

local function expect(got: { Packet }, want: { { any } })
	local packets: { Packet } = {}
	for i, entry in want do
		packets[i] = { bytes = entry[1], instances = entry[2] or {} }
	end
	samePackets(got, packets, "sent")
end

case("a fixed call that needs an empty side list starts a packet", function()
	local q = Queue.new(4096, 8)
	two(P[1], nil)(q)
	two(P[2], P[3])(q)
	two(nil, nil)(q)
	expect(send(q), {
		{ "\1\0\1\1\1\0\0\0", { P[1] } },
		{ "\2\0\1\2\1\0\2\0\0\0\0\0", { P[2], P[3] } },
	})
end)

case("so does a fixed request, and the next event opens a run", function()
	local q = Queue.new(4096, 8)
	two(P[1], nil)(q)
	fixed(q, 1, 77, TWO, P[2], P[3])
	two(nil, nil)(q)
	expect(send(q), {
		{ "\1\0\1\1\1\0\0\0", { P[1] } },
		{ "\2\0\1\77\0\1\0\2\0\1\1\0\0\0\0", { P[2], P[3] } },
	})
end)

case("requests and failure sentinels close a run", function()
	local q = Queue.new(4096, 8)
	u8(1, 1)(q)
	u8(1, 2)(q)
	q:writeVar(1, 77, TEXT.encode, "hi")
	u8(1, 3)(q)
	q:writeFixed(0, 0x8000 + 77, 0, false, nothing)
	u8(1, 4)(q)
	local hi = buffer.create(8)
	local length = TEXT.encode(hi, 0, {}, "hi")
	expect(send(q), {
		{ "\6\0\1\2\1\2\1\77\0" .. buffer.readstring(hi, 0, length) .. "\1\1\3\0\77\128\1\1\4" },
	})
end)

case("a request that does not fit starts a packet", function()
	local q = Queue.new(9, 8)
	u8(1, 1)(q)
	u8(1, 2)(q)
	u8(1, 3)(q)
	request(q)
	u8(1, 4)(q)
	expect(send(q), { { "\3\0\1\3\1\2\3" }, { "\2\0\1\77\0\5\1\1\4" } })
end)

case("a run ends at 255 calls, with a failing one before and after", function()
	local q = Queue.new(4096, 8)
	local want = { "\0\1\1\255" } -- 256 calls
	for i = 1, 256 do
		if i == 255 or i == 256 then
			assert(not pcall(fixed, q, 1, nil, U8, "x"), "a bad event raises")
			assert(not pcall(fixed, q, 1, 77, U8, "x"), "a bad request raises")
		end
		u8(1, i % 256)(q)
		want[#want + 1] = if i == 256 then "\1\1\0" else string.char(i)
	end
	expect(send(q), { { table.concat(want) } })
end)

-- ---------------------------------------------------------------------------
-- 3. Through a pair of Celers.

type Api = {
	name: string,
	text: string,
	instances: number?,
	limit: number,
	schema: (data: any) -> ...any,
	first: () -> ...any,
	bad: () -> ...any,
	last: () -> ...any,
	-- Packet sizes, with or without the failing call.
	sizes: { number },
}

local long = string.rep("l", 12)
local API: { Api } = {
	{ name = "two Instances", text = TOO_MANY, instances = 1, limit = 65536, schema = function(data)
		return data.Instance, data.Instance
	end, first = function()
		return P[1], nil
	end, bad = function()
		return P[2], P[2]
	end, last = function()
		return nil, nil
	end, sizes = { 12 } },
	{ name = "two Instances that fill the packet", text = TOO_MANY, instances = 1, limit = 12, schema = function(data)
		return data.Instance, data.Instance
	end, first = function()
		return P[1], nil
	end, bad = function()
		return P[2], P[2]
	end, last = function()
		return nil, nil
	end, sizes = { 12 } },
	{ name = "a string", text = TOO_LARGE, limit = 24, schema = function(data)
		return data.String
	end, first = function()
		return "one"
	end, bad = function()
		return string.rep("s", 40)
	end, last = function()
		return "two"
	end, sizes = { 12 } },
	{ name = "a string and a number", text = "expected", limit = 24, schema = function(data)
		return data.String, data.NumberU8
	end, first = function()
		return "one", 1
	end, bad = function()
		return long .. "long", "x"
	end, last = function()
		return "two", 2
	end, sizes = { 14 } },
	{ name = "an array", text = "", limit = 24, schema = function(data)
		return { data.NumberU8 }
	end, first = function()
		return { 1, 2, 3 }
	end, bad = function()
		local values: { any } = table.create(16, 1)
		values[16] = "x"
		return values
	end, last = function()
		return { 4, 5, 6 }
	end, sizes = { 14 } },
}

local function sentBy(net: any, direction: string, from: number): { Packet }
	local out: { Packet } = {}
	for i = from, #net.sentPackets do
		local packet = net.sentPackets[i]
		if packet.direction == direction then
			table.insert(out, { bytes = buffer.tostring(packet.buf), instances = packet.instances or {} })
		end
	end
	return out
end

local function configure(pair: any, api: Api)
	for _, side in { pair.server, pair.client } do
		side.Config.MaxPacketSize = api.limit
		side.Config.MaxUnreliablePacketSize = api.limit
		if api.instances then
			side.Config.MaxInstancesPerPacket = api.instances
		end
	end
end

type Subject = { pair: any, server: any, client: any, got: { any } }

-- The api's event on one pair, which all its trials share: they end with a flush.
local function subject(pair: any, api: Api, unreliable: boolean): Subject
	local name = if unreliable then "Unreliable" else "Reliable"
	local se = pair.server:register(name, api.schema(pair.server.Data))
	local ce = pair.client:register(name, api.schema(pair.client.Data))
	if unreliable then
		se:Unreliable()
		ce:Unreliable()
	end
	pair.net.flushDeferred()
	local made: Subject = { pair = pair, server = se, client = ce, got = {} }
	se.OnServerEvent:Connect(function(_, ...)
		table.insert(made.got, table.pack(...))
	end)
	ce.OnClientEvent:Connect(function(...)
		table.insert(made.got, table.pack(...))
	end)
	return made
end

-- Two valid sends with a failing one between, or without it.
local function apiTrial(api: Api, on: Subject, way: string, fails: boolean): ({ Packet }, { any })
	local pair, se, ce = on.pair, on.server, on.client
	on.got = {}
	local function fire(...: any)
		if way == "FireServer" then
			ce:FireServer(...)
		elseif way == "FireClient" then
			se:FireClient(pair.player1, ...)
		else
			se:FireAllClients(...)
		end
	end
	local from = #pair.net.sentPackets + 1
	fire(api.first())
	if fails then
		local ok, err = pcall(fire, api.bad())
		assert(not ok, "the failing call raises")
		assert(string.find(tostring(err), api.text, 1, true) ~= nil, `raised "{err}", expected "{api.text}"`)
	end
	fire(api.last())
	pair.client:flush()
	pair.server:flush()
	pair.net.flushDeferred()
	return sentBy(pair.net, if way == "FireServer" then "C2S" else "S2C", from), on.got
end

for _, api in API do
	local pair = FakeNetwork.createPair()
	configure(pair, api)
	for _, unreliable in { false, true } do
		local on = subject(pair, api, unreliable)
		for _, way in { "FireServer", "FireClient", "FireAllClients" } do
			case(`{api.name}, {way}{if unreliable then ", unreliable" else ""}`, function()
				local want = apiTrial(api, on, way, false)
				local sent, got = apiTrial(api, on, way, true)
				samePackets(sent, want, "sent")
				eq(#sent, #api.sizes, "packets")
				for i, size in api.sizes do
					eq(#sent[i].bytes, size, `size of packet {i}`)
				end
				eq(#got, 2, "deliveries")
				for i, args in { table.pack(api.first()), table.pack(api.last()) } do
					for at = 1, args.n do
						local value, sentValue = got[i][at], args[at]
						if type(sentValue) == "table" then
							value, sentValue = table.concat(value, ","), table.concat(sentValue, ",")
						end
						eq(value, sentValue, `delivery {i}, argument {at}`)
					end
				end
			end)
		end
	end
end

-- A refused InvokeServer, between two events.
for _, request in {
	{ name = "a fixed request", args = { "x" } },
	{ name = "a variable request", args = { "fine", "x" } },
	{ name = "a variable request too long for the packet", args = { long, "x" } },
} :: { { name: string, args: { any } } } do
	case(`{request.name} that raises between two events`, function()
		local pair = FakeNetwork.createPair()
		local s, c = pair.server, pair.client
		s.Config.MaxPacketSize, c.Config.MaxPacketSize = 24, 24
		local function schema(data: any): ...any
			if #request.args == 1 then
				return data.NumberU8
			end
			return data.String, data.NumberU8
		end
		local note = s:register("Note", s.Data.NumberU8)
		local ask = s:register("Ask", schema(s.Data)):Response(s.Data.NumberU8)
		local noteC = c:register("Note", c.Data.NumberU8)
		local askC = c:register("Ask", schema(c.Data)):Response(c.Data.NumberU8)
		pair.net.flushDeferred()
		local heard: { string } = {}
		note.OnServerEvent:Connect(function(_, value)
			table.insert(heard, tostring(value))
		end)
		ask.OnServerInvoke = function()
			table.insert(heard, "asked")
			return 1
		end
		local function trial(fails: boolean): ({ Packet }, string)
			table.clear(heard)
			local from = #pair.net.sentPackets + 1
			for value = 1, 5 do
				noteC:FireServer(value)
			end
			if fails then
				local ok, err = pcall(askC.InvokeServer, askC, table.unpack(request.args))
				assert(not ok and string.find(tostring(err), "expected", 1, true) ~= nil, `raised "{err}"`)
			end
			noteC:FireServer(6)
			c:flush()
			return sentBy(pair.net, "C2S", from), table.concat(heard, " ")
		end
		local sent, log = trial(true)
		samePackets(sent, (trial(false)), "sent")
		eq(#sent, 1, "packets")
		eq(#sent[1].bytes, 10, "one run of six")
		eq(log, "1 2 3 4 5 6", "deliveries")
	end)
end

-- A reply that cannot be encoded sends only the failure sentinel: the same bytes
-- as a handler that raises, which never tries a reply.
for _, size in { 1, 12 } do
	case(`an unencodable reply of {size} characters between events`, function()
		local function trial(handler: () -> ...any): ({ Packet }, string)
			local pair = FakeNetwork.createPair({ warn = function() end })
			local s, c, net = pair.server, pair.client, pair.net
			s.Config.MaxPacketSize, c.Config.MaxPacketSize = 24, 24
			local note = s:register("Note", s.Data.NumberU8)
			local ask = s:register("Ask"):Response(s.Data.String, s.Data.NumberU8)
			local noteC = c:register("Note", c.Data.NumberU8)
			local askC = c:register("Ask"):Response(c.Data.String, c.Data.NumberU8)
			net.flushDeferred()
			local log: { string } = {}
			noteC.OnClientEvent:Connect(function(value)
				table.insert(log, tostring(value))
			end)
			ask.OnServerInvoke = handler
			local from = #net.sentPackets + 1
			for value = 1, 6 do
				note:FireClient(pair.player1, value)
			end
			net.task.spawn(function()
				table.insert(log, `answer of {select("#", askC:InvokeServer())}`)
			end)
			c:flush()
			note:FireClient(pair.player1, 7)
			note:FireClient(pair.player1, 8)
			s:flush()
			net.flushDeferred()
			return sentBy(net, "S2C", from), table.concat(log, " ")
		end
		local sent, log = trial(function()
			return string.rep("r", size), "x"
		end)
		local want, wantLog = trial(function()
			error("handler failed")
		end)
		samePackets(sent, want, "sent")
		eq(#sent, 1, "packets")
		eq(#sent[1].bytes, 17, "a run of six, the sentinel, a run of two")
		eq(log, wantLog, "what the client saw")
		eq(log, "1 2 3 4 5 6 answer of 0 7 8", "deliveries")
	end)
end

-- A payload's __index can flush the runtime while an encoder holds the
-- working buffer. Bound the number of retries so a regression cannot hang CI.
for _, writer in { "variable", "one", "sized", "fixed", "request" } do
	for _, when in { "before", "after" } do
		case(`flush {when} writing a large {writer} value`, function()
			local q = Queue.new(2048, 256, 300, 1)
			local attempts = 0
			local function encode(buf: buffer, off: number): number
				attempts += 1
				assert(attempts <= 4, "growth did not make progress")
				if when == "before" then
					eq(#send(q), 0, "before payload")
				end
				buffer.fill(buf, off, 37, 600)
				if when == "after" then
					eq(#send(q), 0, "after payload")
				end
				return off + 600
			end
			if writer == "one" then
				q:writeVar1(1, encode, false, 0)
			elseif writer == "sized" then
				q:writeSized1(1, function() return 600 end, encode, 0)
			elseif writer == "fixed" then
				q:writeFixed(1, nil, 600, false, encode)
			else
				q:writeVar(1, if writer == "request" then 7 else nil, encode)
			end
			assert(q.offset <= buffer.len(q.buf), "committed past the working buffer")
			local header = if writer == "request" then "\1\0\1\7\0" else "\1\0\1\1"
			samePackets(send(q), { { bytes = header .. string.rep("%", 600), instances = {} } }, "payload")
			eq(#send(q), 0, "no replay")
			eq(q.capacity, 256, "released when idle")
		end)
	end
end

case("a growth callback cannot shrink the new working buffer", function()
	local q: any
	q = Queue.new(1024, 8, 16, 1, function()
		eq(#send(q), 0, "flush during growth")
	end)
	local attempts = 0
	q:writeVar(1, nil, function(buf, off)
		attempts += 1
		assert(attempts < 8, "growth did not make progress")
		buffer.writeu8(buf, off + 60, 42)
		return off + 61
	end)
	eq(string.byte(send(q)[1].bytes, 65), 42, "last byte")
end)

case("a second write cannot overwrite a call being encoded", function()
	local q = Queue.new(64)
	local ok, reason = pcall(q.writeFixed, q, 1, nil, 1, false, function(buf, off)
		buffer.writeu8(buf, off, 99)
		fixed(q, 2, nil, U8, 1)
		return off + 1
	end)
	assert(not ok and string.find(tostring(reason), "same queue", 1, true), "nested write was not refused")
	fixed(q, 1, nil, U8, 7)
	samePackets(send(q), { { bytes = "\1\0\1\1\7", instances = {} } }, "later send")
end)

case("a fixed struct field can flush without splitting the open run", function()
	local pair = FakeNetwork.createPair()
	local s, c = pair.server, pair.client
	local se = s:register("Value", { x = s.Data.NumberU8 })
	local ce = c:register("Value", { x = c.Data.NumberU8 })
	local got = {}
	ce.OnClientEvent:Connect(function(v) table.insert(got, v.x) end)
	se:FireClient(pair.player1, { x = 1 })
	se:FireClient(pair.player1, setmetatable({}, { __index = function()
		s:flush()
		return 2
	end }))
	eq(#pair.net.sentPackets, 0, "open packet held")
	s:flush()
	eq(#pair.net.sentPackets, 1, "one packet")
	eq(table.concat(got, ","), "1,2", "both calls arrived in order")
end)

case("a sized array with a metatable can flush during encoding", function()
	local pair = FakeNetwork.createPair()
	local s, c = pair.server, pair.client
	c.Config.LargeBufferThreshold = 300
	c.Config.IdleReleaseFrames = 1
	local se = s:register("Bytes", { s.Data.NumberU8 })
	local ce = c:register("Bytes", { c.Data.NumberU8 })
	local received
	se.OnServerEvent:Connect(function(_, v) received = v end)
	local reads = 0
	local bytes = setmetatable(table.create(600, 9), { __len = function()
		reads += 1
		c:flush()
		return 600
	end })
	ce:FireServer(bytes)
	assert(reads >= 2, "length read for sizing and encoding")
	c:flush()
	eq(#received, 600, "byte count")
	eq(received[600], 9, "last byte")
end)

for _, mode in { "loop", "string" } do
	case(`six-byte rows protect fast and checked writes ({mode})`, function()
		local config = table.clone(Celer.Config)
		config.FastPathMode = mode
		local u8 = Data.NumberU8
		local codec = Compiler.compileType({ { a = u8, b = u8, c = u8, d = u8, e = u8, f = u8 } }, config)
		local q, control = Queue.new(128), Queue.new(128)
		local row = { a = 1, b = 2, c = 3, d = 4, e = 5, f = 6 }
		local function write(queue: any, value: any)
			queue:writeSized1(1, codec.sizeFn, codec.encode, { value })
		end
		write(q, row)
		local problem = {}
		local reads = 0
		local proxy = setmetatable({}, { __index = function(_, key)
			reads += 1
			eq(#send(q), 0, "open packet held during row access")
			if reads <= 2 then
				error(problem, 0)
			end
			return row[key]
		end })
		local ok, reason = pcall(write, q, proxy)
		assert(not ok and reason == problem, "checked writer must return the original error")
		eq(reads, 2, "fast attempt and checked fallback")
		write(q, proxy)
		write(control, row)
		write(control, row)
		samePackets(send(q), send(control), "successful retry")
	end)
end

case("a nested flush sends sealed packets and leaves the open run and Instances intact", function()
	local q, control = Queue.new(64), Queue.new(64)
	for _, queue in { q, control } do
		fixed(queue, 2, nil, U8, 11)
		queue:sealCurrent()
	end
	local sealed = send(control)
	for _, queue in { q, control } do
		fixed(queue, 1, nil, ONE, P[1], 7)
	end
	local sent
	local function encode(buf: buffer, off: number, instances: { any }): number
		local finish = ONE.encode(buf, off, instances, P[2], 8)
		sent = send(q)
		return finish
	end
	q:writeFixed(1, nil, ONE.fixedSize, true, encode)
	samePackets(sent, sealed, "nested flush")
	fixed(control, 1, nil, ONE, P[2], 8)
	samePackets(send(q), send(control), "open packet")
end)

case("a failed Instance retry after a nested flush leaves no side list", function()
	local q = Queue.new(64)
	fixed(q, 1, nil, TWO, P[1], P[2])
	local problem = {}
	local ok, reason = pcall(q.writeFixed, q, 2, nil, ONE.fixedSize, true, function(buf, off, instances)
		-- The full side list makes the first attempt seal the older packet.
		ONE.encode(buf, off, instances, P[3], 3)
		local packets = send(q)
		eq(#packets, 1, "the retry flushed the older packet")
		eq(#packets[1].instances, 2, "original Instances")
		error(problem, 0)
	end)
	assert(not ok and reason == problem, "retry error lost")
	eq(#q.instances, 0, "partial retry side list")
	fixed(q, 1, nil, ONE, P[4], 4)
	local packets = send(q)
	eq(#packets, 1, "no replay")
	eq(packets[1].instances[1], P[4], "first slot available")
end)

case("a failed encoder unlocks its queue and rolls back partial Instances", function()
	local q, control = Queue.new(128), Queue.new(128)
	fixed(q, 1, nil, ONE, P[1], 12)
	local problem = {}
	local ok, reason = pcall(q.writeVar, q, 2, nil, function(buf, off, instances)
		ONE.encode(buf, off, instances, P[2], 13)
		eq(#send(q), 0, "open packet held")
		error(problem, 0)
	end)
	assert(not ok and reason == problem, "original error lost")
	fixed(q, 1, nil, ONE, P[3], 14)
	fixed(control, 1, nil, ONE, P[1], 12)
	fixed(control, 1, nil, ONE, P[3], 14)
	samePackets(send(q), send(control), "rollback")
end)

for _, server in { false, true } do
	case(`{if server then "server" else "client"} flush from a payload field`, function()
		local pair = FakeNetwork.createPair()
		local s, c = pair.server, pair.client
		local owner = if server then s else c
		owner.Config.LargeBufferThreshold = 300
		owner.Config.IdleReleaseFrames = 1
		local se = s:register("Blob", { data = s.Data.Buffer })
		local ce = c:register("Blob", { data = c.Data.Buffer })
		local sl = s:register("Loose", s.Data.NumberU8):Unreliable()
		local cl = c:register("Loose", c.Data.NumberU8):Unreliable()
		local payload = string.rep("b", 600)
		local reads = 0
		local value = setmetatable({}, { __index = function()
			reads += 1
			assert(reads <= 4, "flush caused unbounded retries")
			owner:flush()
			return buffer.fromstring(payload)
		end })
		local got = {}
		if server then
			ce.OnClientEvent:Connect(function(v) table.insert(got, buffer.tostring(v.data)) end)
			cl.OnClientEvent:Connect(function(v) table.insert(got, v) end)
			sl:FireClient(pair.player1, 7)
			se:FireClient(pair.player1, value)
		else
			se.OnServerEvent:Connect(function(_, v) table.insert(got, buffer.tostring(v.data)) end)
			sl.OnServerEvent:Connect(function(_, v) table.insert(got, v) end)
			cl:FireServer(7)
			ce:FireServer(value)
		end
		eq(#got, 1, "only the other channel flushed")
		eq(got[1], 7, "other channel")
		pair.net.stepHeartbeat()
		eq(got[2], payload, "complete payload on next frame")
		pair.net.stepHeartbeat()
		eq(#got, 2, "no duplicates")
	end)
end

-- A table whose __len grows between sizeFn and encode must grow or reject cleanly.
for _, useVec in { false, true } do
	local schema = if useVec then { Data.Vector3F32 } else { Data.NumberU8 }
	local elem = if useVec then roblox.Vector3.new(1, 2, 3) else 42
	case(`writeSized1 mutating __len ({if useVec then "Vector3" else "u8"})`, function()
		local codec = Compiler.compileType(schema, LIMITED)
		local backed = table.create(24, elem)
		local reads = 0
		local backedMut = setmetatable(backed, {
			__len = function()
				reads += 1
				return if reads == 1 then 2 else 24
			end,
		})
		-- Case A: exceeds initial capacity (32), fits maxPacketSize (1024) -> succeeds via growth.
		local qGrow = Queue.new(1024, 32)
		qGrow:writeSized1(1, codec.sizeFn, codec.encode, backedMut)
		local pkts = send(qGrow)
		eq(#pkts, 1, "grew packet sent")
		local raw = buffer.fromstring(pkts[1].bytes)
		eq(buffer.readu16(raw, 0), 1, "callCount")
		local dArr = (codec.decode(raw, 4, #pkts[1].bytes, {}))
		eq(#dArr, 24, "decoded grown array")

		-- Case B: capacity (512) > maxPacketSize (64); sizeFn passes (<= 64), then encode exceeds maxPacketSize -> must reject cleanly.
		local over = table.create(70, elem)
		local overReads = 0
		local overMut = setmetatable(over, {
			__len = function()
				overReads += 1
				return if overReads == 1 then 2 else 70
			end,
		})
		local qSmall = Queue.new(64, 512)
		local qCtrl = Queue.new(64, 512)
		fixed(qSmall, 2, nil, U8, 9)
		fixed(qCtrl, 2, nil, U8, 9)
		local okLarge, errLarge = pcall(qSmall.writeSized1, qSmall, 1, codec.sizeFn, codec.encode, overMut)
		assert(not okLarge and string.find(tostring(errLarge), TOO_LARGE, 1, true) ~= nil, `expected size error, got {errLarge}`)
		samePackets(send(qSmall), send(qCtrl), "oversized mutating __len preserved prior call")
	end)
end

if #failures > 0 then
	-- Printed one by one: Lune cuts a long error message short.
	for _, failure in failures do
		print(failure)
	end
	error(`queue_rollback.spec: {#failures} of {#failures + passed} cases failed`, 0)
end
print(`queue_rollback.spec: all {passed} cases passed`)
