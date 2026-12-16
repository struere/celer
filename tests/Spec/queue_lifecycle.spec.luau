--!strict
-- Send queue lifetime through a whole pair of Celers: when a working buffer is
-- replaced, which Config the client's queues use, what a failed send leaves
-- behind, and how small a queue may start. Every case runs, so a failure lists all that did not hold. Deliveries are recorded by the listeners and checked outside them.

local roblox = require("@lune/roblox")
local FakeNetwork = require("../Harness/FakeNetwork")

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

local function listEq(got: { any }, want: { any }, label: string)
	eq(#got, #want, `{label}, count`)
	for i = 1, #want do
		eq(got[i], want[i], `{label} [{i}]`)
	end
end

local function configure(celer: any, settings: { [string]: any })
	for key, value in settings do
		celer.Config[key] = value
	end
end

-- Runs `fn` on its own thread, for the calls that yield.
local function spawn(fn: () -> ())
	local ok, err = coroutine.resume(coroutine.create(fn))
	if not ok then
		error(err, 0)
	end
end

local function steps(pair: any, count: number)
	for _ = 1, count do
		pair.net.stepHeartbeat()
	end
end

-- A buffer whose bytes differ, so a truncated or shifted copy shows.
local function blob(size: number, seed: number): buffer
	local period = buffer.create(256) -- 7 is odd, so the bytes repeat every 256
	for at = 0, 255 do
		buffer.writeu8(period, at, (at * 7 + seed) % 256)
	end
	return buffer.fromstring(string.sub(string.rep(buffer.tostring(period), math.ceil(size / 256)), 1, size))
end

local function isBlob(value: any, size: number, seed: number): boolean
	return typeof(value) == "buffer" and buffer.tostring(value) == buffer.tostring(blob(size, seed))
end

local function serverQueues(pair: any, player: any): any
	return pair.server._runtime._playerQueues[player]
end

-- ---------------------------------------------------------------------------
-- 1. An idle queue replaces its working buffer only to shrink it.

for _, initial in { 1024, 4096, 8192 } do
	case(`an idle queue keeps one buffer, initial capacity {initial}`, function()
		local pair = FakeNetwork.createPair()
		local s, c, net = pair.server, pair.client, pair.net
		configure(s, { InitialQueueCapacity = initial, LargeBufferThreshold = 4096 })
		local ping = s:register("Ping", s.Data.NumberU8)
		local blobs = s:register("Blob", s.Data.Buffer)
		local got: { any } = {}
		c:register("Ping", c.Data.NumberU8).OnClientEvent:Connect(function(value)
			got[#got + 1] = value
		end)
		c:register("Blob", c.Data.Buffer).OnClientEvent:Connect(function(value)
			got[#got + 1] = value
		end)
		local a = pair.player1
		local b = net.addPlayer("Other", false)

		ping:FireClient(a, 10)
		steps(pair, 1)
		local queue = serverQueues(pair, a).reliable
		eq(queue.capacity, initial, "starting capacity")
		local replaced = 0
		local held = queue.buf
		local function idle(frames: number)
			for _ = 1, frames do
				ping:FireClient(b, 20) -- keeps the frame connection running
				steps(pair, 1)
				if queue.buf ~= held then
					held = queue.buf
					replaced += 1
				end
			end
		end
		idle(10)
		eq(replaced, 0, "buffers replaced over ten idle frames")
		eq(queue.capacity, initial, "capacity after ten idle frames")
		eq(buffer.len(queue.buf), initial, "buffer size after ten idle frames")

		-- Past both limits: kept for one idle frame, shrunk on the second, then left.
		blobs:FireClient(a, blob(12000, 3))
		steps(pair, 1)
		assert(queue.capacity > 8192, "setup: the queue grew past both limits")
		assert(queue._reusablePacketSize > 4096, "setup: and holds a large packet")
		held = queue.buf
		idle(1)
		eq(replaced, 0, "buffers replaced on the first idle frame")
		idle(1)
		eq(replaced, 1, "buffers replaced on the second")
		eq(queue.capacity, initial, "capacity after the release")
		eq(buffer.len(queue.buf), initial, "buffer size after the release")
		eq(queue._reusablePacket, nil, "packet after the release")
		idle(8)
		eq(replaced, 1, "buffers replaced after that")

		ping:FireClient(a, 30)
		steps(pair, 1)
		eq(#got, 3, "deliveries")
		eq(got[1], 10, "first")
		assert(isBlob(got[2], 12000, 3), "second arrived whole")
		eq(got[3], 30, "third, into the released buffer")
	end)
end

case("a large packet is released while the working buffer stays", function()
	local pair = FakeNetwork.createPair()
	local s, net = pair.server, pair.net
	configure(s, { InitialQueueCapacity = 8192, LargeBufferThreshold = 4096 })
	local blobs = s:register("Blob", s.Data.Buffer)
	local a = net.addPlayer("Idle", false)
	blobs:FireClient(a, blob(6000, 1))
	local queue = serverQueues(pair, a).reliable
	local held = queue.buf
	steps(pair, 2)
	assert(queue._reusablePacketSize > 6000, "kept for one idle frame")
	steps(pair, 1)
	eq(queue._reusablePacket, nil, "packet")
	eq(queue._reusablePacketSize, 0, "packet size")
	eq(queue.buf, held, "working buffer")
	eq(net.serverHeartbeatCount(), 0, "frame connections")
end)

-- ---------------------------------------------------------------------------
-- 2. The client's queues use the Config of the first register.

type Tuning = { initial: number, threshold: number, idle: number, size: number }

local TUNINGS: { Tuning } = {
	{ initial = 256, threshold = 4096, idle = 2, size = 8192 }, -- the defaults
	{ initial = 1024, threshold = 4096, idle = 1, size = 8192 },
	{ initial = 128, threshold = 512, idle = 2, size = 2048 },
	{ initial = 512, threshold = 1024, idle = 4, size = 3000 },
}

for _, tuning in TUNINGS do
	local label = `{tuning.initial}/{tuning.threshold}/{tuning.idle}`
	for _, viaInvoke in { false, true } do
		case(`client tuning {label}, first send by {if viaInvoke then "invoke" else "event"}`, function()
			local pair = FakeNetwork.createPair()
			local s, c, net = pair.server, pair.client, pair.net
			configure(c, {
				InitialQueueCapacity = tuning.initial,
				LargeBufferThreshold = tuning.threshold,
				IdleReleaseFrames = tuning.idle,
			})
			local got: { any } = {}
			local reply: any = nil
			if viaInvoke then
				s:register("Ask", s.Data.Buffer):Response(s.Data.NumberU32).OnServerInvoke = function(_, value)
					got[#got + 1] = value
					return buffer.len(value)
				end
			else
				s:register("Blob", s.Data.Buffer).OnServerEvent:Connect(function(_, value)
					got[#got + 1] = value
				end)
			end
			if viaInvoke then
				local ask = c:register("Ask", c.Data.Buffer):Response(c.Data.NumberU32)
				spawn(function()
					reply = ask:InvokeServer(blob(tuning.size, 5))
				end)
			else
				c:register("Blob", c.Data.Buffer):FireServer(blob(tuning.size, 5))
			end
			local queue = c._runtime._clientReliable
			eq(queue.initialCapacity, tuning.initial, "initial capacity")
			eq(queue.largeBufferThreshold, tuning.threshold, "threshold")
			eq(queue.idleReleaseFrames, tuning.idle, "idle frames")

			steps(pair, 1)
			eq(#got, 1, "deliveries")
			assert(isBlob(got[1], tuning.size, 5), "arrived whole")
			for frame = 1, tuning.idle - 1 do
				steps(pair, 1)
				assert(queue.capacity > tuning.threshold, `buffer kept on idle frame {frame}`)
				assert(queue._reusablePacketSize > tuning.threshold, `packet kept on idle frame {frame}`)
				eq(net.clientHeartbeatCount(), 1, `frame connections on idle frame {frame}`)
			end
			steps(pair, 1)
			eq(queue.capacity, tuning.initial, "capacity after the idle period")
			eq(queue._reusablePacketSize, 0, "packet after the idle period")
			eq(net.clientHeartbeatCount(), 0, "frame connections after the idle period")
			if viaInvoke then
				-- The reply waits for the server's next frame in some step orders.
				steps(pair, 2)
				eq(reply, tuning.size, "invoke reply")
			end
		end)
	end
end

case("client tuning on the unreliable channel, under its packet cap", function()
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	configure(c, { InitialQueueCapacity = 128, LargeBufferThreshold = 256, IdleReleaseFrames = 1 })
	local got: { any } = {}
	s:register("Blob", s.Data.Buffer):Unreliable().OnServerEvent:Connect(function(_, value)
		got[#got + 1] = value
	end)
	local ev = c:register("Blob", c.Data.Buffer):Unreliable()
	local queue = c._runtime._clientUnreliable
	eq(queue.initialCapacity, 128, "initial capacity")
	eq(queue.largeBufferThreshold, 256, "threshold")
	eq(queue.idleReleaseFrames, 1, "idle frames")
	ev:FireServer(blob(800, 2))
	steps(pair, 1)
	eq(#got, 1, "deliveries")
	assert(isBlob(got[1], 800, 2), "arrived whole")
	assert(queue.capacity > 256 and queue.capacity <= 900, "grew, but not past the cap")
	steps(pair, 1)
	eq(queue.capacity, 128, "capacity after one idle frame")
	eq(queue._reusablePacketSize, 0, "packet after one idle frame")
	eq(net.clientHeartbeatCount(), 0, "frame connections")
	eq(pcall(ev.FireServer, ev, blob(900, 2)), false, "a call over the cap raises")
end)

case("the unreliable queue never starts above its packet cap", function()
	for _, cap in { 900, 300 } do
		local pair = FakeNetwork.createPair()
		local c = pair.client
		configure(c, { InitialQueueCapacity = 8192, MaxUnreliablePacketSize = cap })
		pair.server:register("Ping", pair.server.Data.NumberU8)
		c:register("Ping", c.Data.NumberU8)
		eq(c._runtime._clientReliable.capacity, 8192, "reliable capacity")
		eq(c._runtime._clientUnreliable.capacity, cap, "unreliable capacity")
	end
end)

case("flushing before the first register does nothing", function()
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	c:flush()
	s:flush()
	eq(#net.sentPackets, 0, "packets")
	configure(c, { InitialQueueCapacity = 1024 })
	local got: { any } = {}
	s:register("Ping", s.Data.NumberU8).OnServerEvent:Connect(function(_, value)
		got[#got + 1] = value
	end)
	local ping = c:register("Ping", c.Data.NumberU8)
	c:flush()
	eq(#net.sentPackets, 0, "packets with nothing queued")
	eq(c._runtime._clientReliable.capacity, 1024, "capacity")
	ping:FireServer(7)
	c:flush()
	listEq(got, { 7 }, "delivered by a manual flush")
	steps(pair, 4)
	listEq(got, { 7 }, "and not again")
	eq(net.clientHeartbeatCount(), 0, "frame connections")
end)

case("a later register keeps the queues and what they hold", function()
	local pair = FakeNetwork.createPair()
	local s, c = pair.server, pair.client
	configure(c, { InitialQueueCapacity = 512 })
	local got: { any } = {}
	for _, name in { "First", "Second" } do
		s:register(name, s.Data.NumberU8).OnServerEvent:Connect(function(_, value)
			got[#got + 1] = `{name}{value}`
		end)
	end
	local first = c:register("First", c.Data.NumberU8)
	first:FireServer(1)
	local reliable, unreliable = c._runtime._clientReliable, c._runtime._clientUnreliable
	configure(c, { InitialQueueCapacity = 2048 })
	local second = c:register("Second", c.Data.NumberU8)
	eq(c._runtime._clientReliable, reliable, "reliable queue")
	eq(c._runtime._clientUnreliable, unreliable, "unreliable queue")
	second:FireServer(2)
	first:FireServer(3)
	steps(pair, 1)
	listEq(got, { "First1", "Second2", "First3" }, "order")
end)

case("a register that waits for the server already fixed the tuning", function()
	local pair = FakeNetwork.createPair()
	local s, c = pair.server, pair.client
	configure(c, { InitialQueueCapacity = 1024, IdleReleaseFrames = 1 })
	local ev: any = nil
	spawn(function()
		ev = c:register("Late", c.Data.Buffer)
	end)
	eq(ev, nil, "still waiting")
	c:flush()
	local got: { any } = {}
	s:register("Late", s.Data.Buffer).OnServerEvent:Connect(function(_, value)
		got[#got + 1] = value
	end)
	assert(ev ~= nil, "registered")
	ev:FireServer(blob(8192, 9))
	steps(pair, 1)
	eq(#got, 1, "deliveries")
	steps(pair, 1)
	eq(c._runtime._clientReliable.capacity, 1024, "capacity after one idle frame")
end)

case("a client's reply to an invoke uses the tuned queue", function()
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	configure(c, { InitialQueueCapacity = 1024, IdleReleaseFrames = 1 })
	local ask = s:register("Ask", s.Data.NumberU8):Response(s.Data.Buffer)
	c:register("Ask", c.Data.NumberU8):Response(c.Data.Buffer).OnClientInvoke = function(seed)
		return blob(8192, seed)
	end
	local reply: any = nil
	spawn(function()
		reply = ask:InvokeClient(pair.player1, 4)
	end)
	steps(pair, 1) -- request, answer and reply
	assert(isBlob(reply, 8192, 4), "reply arrived whole")
	local queue = c._runtime._clientReliable
	assert(queue.capacity > 4096, "setup: the reply grew the queue")
	steps(pair, 1)
	eq(queue.capacity, 1024, "capacity after one idle frame")
	eq(queue._reusablePacketSize, 0, "packet after one idle frame")
	steps(pair, 2)
	eq(net.clientHeartbeatCount(), 0, "client frame connections")
	eq(net.serverHeartbeatCount(), 0, "server frame connections")
end)

case("the frame connection outlasts the release, whatever Config says later", function()
	for _, side in { "client", "server" } do
		local pair = FakeNetwork.createPair()
		local s, c, net = pair.server, pair.client, pair.net
		local celer = if side == "client" then c else s
		local count = if side == "client" then net.clientHeartbeatCount else net.serverHeartbeatCount
		configure(celer, { IdleReleaseFrames = 4 })
		local se, ce = s:register("Blob", s.Data.Buffer), c:register("Blob", c.Data.Buffer)
		local queue
		if side == "client" then
			ce:FireServer(blob(8192, 1))
			queue = c._runtime._clientReliable
		else
			se:FireClient(pair.player1, blob(8192, 1))
			queue = serverQueues(pair, pair.player1).reliable
		end
		configure(celer, { IdleReleaseFrames = 1 })
		steps(pair, 4)
		assert(queue.capacity > 4096, `{side}: kept for three idle frames`)
		eq(count(), 1, `{side}: frame connections while the queue holds a large buffer`)
		steps(pair, 1)
		eq(queue.capacity, 256, `{side}: capacity`)
		eq(queue._reusablePacketSize, 0, `{side}: packet`)
		eq(count(), 0, `{side}: frame connections after the release`)
	end
end)

case("the frame connection outlasts a large packet in a buffer that stays", function()
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	configure(c, { InitialQueueCapacity = 8192, IdleReleaseFrames = 3 })
	s:register("Blob", s.Data.Buffer)
	c:register("Blob", c.Data.Buffer):FireServer(blob(6000, 1))
	local queue = c._runtime._clientReliable
	local held = queue.buf
	configure(c, { IdleReleaseFrames = 1 })
	steps(pair, 3)
	assert(queue._reusablePacketSize > 6000, "kept for two idle frames")
	eq(net.clientHeartbeatCount(), 1, "frame connections while it is")
	steps(pair, 1)
	eq(queue._reusablePacketSize, 0, "packet")
	eq(queue.buf, held, "working buffer")
	eq(net.clientHeartbeatCount(), 0, "frame connections after the release")
end)

case("a manual flush between idle frames does not strand a large buffer", function()
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local got = 0
	s:register("Blob", s.Data.Buffer).OnServerEvent:Connect(function()
		got += 1
	end)
	local ev = c:register("Blob", c.Data.Buffer)
	ev:FireServer(blob(4, 1))
	steps(pair, 2) -- sent, then one idle frame
	ev:FireServer(blob(8192, 1))
	c:flush()
	eq(got, 2, "deliveries")
	steps(pair, 2)
	eq(c._runtime._clientReliable.capacity, 256, "capacity")
	eq(c._runtime._clientReliable._reusablePacketSize, 0, "packet")
	steps(pair, 1)
	eq(net.clientHeartbeatCount(), 0, "frame connections")
end)

-- ---------------------------------------------------------------------------
-- 3. A send that raises does not keep the memory it grew into.

-- Both directions of one pair, so every failure below runs on each.
local function makeSide(side: string): any
	local pair = FakeNetwork.createPair()
	local toServer = side == "client"
	local sender = if toServer then pair.client else pair.server
	local made: any = { pair = pair, name = side, sender = sender }

	function made.event(name: string, schemaOf: (data: any) -> ...any): (any, { any })
		local se = pair.server:register(name, schemaOf(pair.server.Data))
		local ce = pair.client:register(name, schemaOf(pair.client.Data))
		local got: { any } = {}
		if toServer then
			se.OnServerEvent:Connect(function(_, ...)
				got[#got + 1] = table.pack(...)
			end)
		else
			ce.OnClientEvent:Connect(function(...)
				got[#got + 1] = table.pack(...)
			end)
		end
		return if toServer then ce else se, got
	end

	function made.fire(ev: any, ...: any)
		if toServer then
			ev:FireServer(...)
		else
			ev:FireClient(pair.player1, ...)
		end
	end

	function made.queue(): any
		return if toServer then pair.client._runtime._clientReliable else serverQueues(pair, pair.player1).reliable
	end

	function made.connections(): number
		return if toServer then pair.net.clientHeartbeatCount() else pair.net.serverHeartbeatCount()
	end

	return made
end

local function mustRaise(text: string, fn: (...any) -> (), ...: any)
	local ok, err = pcall(fn, ...)
	eq(ok, false, "the send raised")
	if string.find(tostring(err), text, 1, true) == nil then
		error(`raised "{tostring(err)}", expected "{text}"`, 0)
	end
end

local TOO_LARGE = "Celer: payload exceeds maximum packet size"

type Failing = { name: string, text: string, schema: (any) -> ...any, args: () -> ...any }

local WIDE: { string } = {}
for i = 1, 40 do
	WIDE[i] = string.format("f%02d", i)
end

-- 40 fields holding `inner`; nested twice with F64 that is 12,800 bytes.
local function wide(inner: any): { [string]: any }
	local fields: { [string]: any } = {}
	for _, field in WIDE do
		fields[field] = inner
	end
	return fields
end

-- One for each way a queue writes a call.
local FAILING: { Failing } = {
	{
		name = "several arguments, too large",
		text = TOO_LARGE,
		schema = function(data)
			return data.Buffer, data.Buffer
		end,
		args = function()
			return buffer.create(32768), buffer.create(32768)
		end,
	},
	{
		name = "several arguments, bad value after a large one",
		text = "expected",
		schema = function(data)
			return data.Buffer, data.NumberU8
		end,
		args = function()
			return buffer.create(20000), {}
		end,
	},
	{
		name = "one argument, too large",
		text = TOO_LARGE,
		schema = function(data)
			return { a = data.Buffer, b = data.Buffer, c = data.Buffer }
		end,
		args = function()
			return { a = buffer.create(32768), b = buffer.create(32768), c = buffer.create(1) }
		end,
	},
	{
		name = "one argument sized up front, bad value",
		text = "",
		schema = function(data)
			return { data.NumberU8 }
		end,
		args = function()
			local values: { any } = table.create(8000, 1)
			values[8000] = {}
			return values
		end,
	},
	{
		name = "a fixed-size struct, bad value",
		text = "",
		schema = function(data)
			return wide(wide(data.NumberF64))
		end,
		args = function()
			local value = wide(wide(1))
			value[WIDE[#WIDE]] = wide({})
			return value
		end,
	},
}

for _, side in { "client", "server" } do
	for _, failing in FAILING do
		case(`{side}: {failing.name}, nothing else queued`, function()
			local at = makeSide(side)
			local ev, refused = at.event("Bad", failing.schema)
			local good, got = at.event("Good", function(data)
				return data.NumberU8
			end)
			mustRaise(failing.text, at.fire, ev, failing.args())
			local queue = at.queue()
			local initial, threshold = queue.initialCapacity, queue.largeBufferThreshold
			assert(queue.capacity > threshold, "setup: the failed send grew the queue")
			eq(queue.callCount, 0, "calls queued")
			eq(queue.offset, 2, "bytes queued")
			eq(#queue.sealedPackets, 0, "packets sealed")
			steps(at.pair, queue.idleReleaseFrames)
			eq(queue.capacity, initial, "capacity after the idle period")
			eq(buffer.len(queue.buf), initial, "buffer size after the idle period")
			eq(at.connections(), 0, "frame connections after the idle period")
			eq(#at.pair.net.sentPackets, 0, "packets sent")

			at.fire(good, 42)
			steps(at.pair, 1)
			eq(#got, 1, "later deliveries")
			eq(got[1][1], 42, "later value")
			eq(#refused, 0, "refused deliveries")
			steps(at.pair, 3)
			eq(#got, 1, "later deliveries after idling")
			eq(at.connections(), 0, "frame connections at the end")
		end)

		case(`{side}: {failing.name}, behind sealed packets and Instances`, function()
			local at = makeSide(side)
			local ev, refused = at.event("Bad", failing.schema)
			local good, got = at.event("Good", function(data)
				return data.NumberU8, data.Buffer, data.Instance
			end)
			local parts: { any } = {}
			local function sendGood(index: number)
				parts[index] = roblox.Instance.new("Part")
				at.fire(good, index, blob(30000, index), parts[index])
			end
			for index = 1, 5 do -- two to a packet
				sendGood(index)
			end
			local queue = at.queue()
			local sealed, calls, offset, insts = #queue.sealedPackets, queue.callCount, queue.offset, #queue.instances
			assert(sealed == 2 and calls == 1 and insts == 1, "setup: two packets sealed and one call open")
			mustRaise(failing.text, at.fire, ev, failing.args())
			eq(#queue.sealedPackets, sealed, "packets sealed")
			eq(queue.callCount, calls, "calls in the open packet")
			eq(queue.offset, offset, "bytes in the open packet")
			eq(#queue.instances, insts, "Instances in the open packet")
			eq(queue.instances[1], parts[5], "the open packet's Instance")
			eq(at.connections(), 1, "frame connections with calls waiting")
			sendGood(6)
			steps(at.pair, 1)
			eq(#got, 6, "deliveries")
			for index = 1, 6 do
				eq(got[index][1], index, `order [{index}]`)
				assert(isBlob(got[index][2], 30000, index), `call {index} arrived whole`)
				eq(got[index][3], parts[index], `Instance [{index}]`)
			end
			eq(#refused, 0, "refused deliveries")
			eq(#at.pair.net.sentPackets, 3, "packets sent")
			steps(at.pair, queue.idleReleaseFrames)
			eq(queue.capacity, queue.initialCapacity, "capacity after the idle period")
			eq(queue._reusablePacketSize, 0, "packet after the idle period")
			eq(#got, 6, "deliveries after idling")
			eq(at.connections(), 0, "frame connections after the idle period")
		end)
	end

	case(`{side}: a failed invoke request`, function()
		local at = makeSide(side)
		local s, c = at.pair.server, at.pair.client
		local sf = s:register("Ask", s.Data.Buffer, s.Data.Buffer):Response(s.Data.NumberU8)
		local cf = c:register("Ask", c.Data.Buffer, c.Data.Buffer):Response(c.Data.NumberU8)
		local function answer(a: any, b: any): number
			return buffer.len(a) + buffer.len(b)
		end
		sf.OnServerInvoke = function(_, a, b)
			return answer(a, b)
		end
		cf.OnClientInvoke = answer
		local function ask(...: any): any
			if side == "client" then
				return cf:InvokeServer(...)
			end
			return sf:InvokeClient(at.pair.player1, ...)
		end
		mustRaise(TOO_LARGE, ask, buffer.create(32768), buffer.create(32768))
		local queue = at.queue()
		assert(queue.capacity > 4096, "setup: the failed request grew the queue")
		steps(at.pair, 2)
		eq(queue.capacity, 256, "capacity after the idle period")
		eq(at.connections(), 0, "frame connections after the idle period")
		eq(at.pair.net.armedTimers(), 0, "timeouts left")
		local reply: any = nil
		spawn(function()
			reply = ask(buffer.create(3), buffer.create(4))
		end)
		steps(at.pair, 3)
		eq(reply, 7, "a later invoke")
	end)

	case(`{side}: a failed send with nothing to release connects nothing`, function()
		local at = makeSide(side)
		local ev = at.event("Bad", FAILING[2].schema)
		for _, size in { 1, 1000 } do -- 1,000 bytes grow the queue, but not past the threshold
			eq(pcall(at.fire, ev, buffer.create(size), {} :: any), false, "the send raised")
			eq(at.connections(), 0, `frame connections after {size} bytes`)
		end
		assert(at.queue().capacity > 1000 and at.queue().capacity <= 4096, "setup: the second grew the queue")
	end)

	case(`{side}: failing every frame stays bounded and stops`, function()
		local at = makeSide(side)
		local ev = at.event("Bad", FAILING[1].schema)
		for _ = 1, 6 do
			pcall(at.fire, ev, FAILING[1].args())
			eq(at.connections() <= 1, true, "at most one frame connection")
			steps(at.pair, 1)
		end
		steps(at.pair, 2)
		eq(at.queue().capacity, 256, "capacity")
		eq(at.connections(), 0, "frame connections")
	end)
end

case("a failed broadcast, and one to a player who leaves", function()
	local pair = FakeNetwork.createPair()
	local s, net = pair.server, pair.net
	local ev = s:register("Bad", s.Data.Buffer, s.Data.Buffer)
	local leaver = net.addPlayer("Leaver", false)
	local big = buffer.create(32768)
	mustRaise(TOO_LARGE, ev.FireAllClients, ev, big, big)
	steps(pair, 2)
	eq(serverQueues(pair, pair.player1).reliable.capacity, 256, "capacity")
	eq(net.serverHeartbeatCount(), 0, "frame connections")

	mustRaise(TOO_LARGE, ev.FireClient, ev, leaver, big, big)
	eq(net.serverHeartbeatCount(), 1, "frame connections while it holds a large buffer")
	net.removePlayer(leaver)
	eq(serverQueues(pair, leaver), nil, "queues of the player who left")
	steps(pair, 2)
	eq(net.serverHeartbeatCount(), 0, "frame connections after they left")

	-- Out of the game, but PlayerRemoving has not fired: flush skips the queue, so
	-- nothing may wait for it.
	local halfway = net.addPlayer("Halfway", false)
	ev:FireClient(halfway, buffer.create(8000), buffer.create(1))
	s._runtime._removedPlayers[halfway] = true
	steps(pair, 4)
	eq(net.serverHeartbeatCount(), 0, "frame connections for a player halfway out")
end)

-- ---------------------------------------------------------------------------
-- 4. A small InitialQueueCapacity stays small: at least 8 bytes, within the
-- packet cap, where one under 8 used to start the queue at the whole cap.

local MIN_CAPACITY = 8

-- One side sending on one channel, with both sides configured alike.
local function makeChannel(side: string, unreliable: boolean, settings: { [string]: any }): any
	local at = makeSide(side)
	configure(at.pair.server, settings)
	configure(at.pair.client, settings)
	local chan: any = { at = at, pair = at.pair }

	function chan.event(name: string, schemaOf: (data: any) -> ...any): (any, { any })
		local ev, got = at.event(name, schemaOf)
		if unreliable then
			-- The server's side first, as the client checks for its modifier.
			at.pair.server._runtime._eventsByName[name]:Unreliable()
			at.pair.client._runtime._eventsByName[name]:Unreliable()
		end
		return ev, got
	end

	function chan.queue(): any
		if side == "client" then
			local runtime = at.pair.client._runtime
			return if unreliable then runtime._clientUnreliable else runtime._clientReliable
		end
		local queues = serverQueues(at.pair, at.pair.player1)
		return if unreliable then queues.unreliable else queues.reliable
	end

	return chan
end

local function oneU8(data: any): any
	return data.NumberU8
end

local function oneBuffer(data: any): any
	return data.Buffer
end

-- Every packet sent so far, as text.
local function wire(pair: any): string
	local out = {}
	for i, packet in pair.net.sentPackets do
		out[i] = `{packet.direction} {packet.channel} {string.gsub(buffer.tostring(packet.buf), ".", function(ch)
			return string.format("%02x", string.byte(ch))
		end)}`
	end
	return table.concat(out, "\n")
end

for _, side in { "client", "server" } do
	for _, unreliable in { false, true } do
		local label = `{side}, {if unreliable then "unreliable" else "reliable"}`

		for _, initial in { 1, 4, 7, 8, 9, 16 } do
			case(`{label}: initial capacity {initial}`, function()
				local chan = makeChannel(side, unreliable, { InitialQueueCapacity = initial, LargeBufferThreshold = 64 })
				local small, gotSmall = chan.event("Small", oneU8)
				local large, gotLarge = chan.event("Large", oneBuffer)
				local want = math.max(MIN_CAPACITY, initial)

				-- 2 bytes of call count, 2 of run header, 1 of argument.
				chan.at.fire(small, 42)
				local queue = chan.queue()
				eq(queue.initialCapacity, want, "initial capacity")
				eq(queue.capacity, want, "capacity with five bytes queued")
				eq(buffer.len(queue.buf), want, "buffer size")
				steps(chan.pair, 1)

				-- Grows for a larger call, shrinks once idle, and serves again.
				chan.at.fire(large, blob(600, 3))
				chan.at.fire(small, 43)
				assert(queue.capacity > 600 and queue.capacity <= queue.maxPacketSize, "grew, within the packet cap")
				steps(chan.pair, 2)
				assert(queue.capacity > 600, "kept for one idle frame")
				steps(chan.pair, 1)
				eq(queue.capacity, want, "capacity after the idle period")
				eq(buffer.len(queue.buf), want, "buffer size after the idle period")
				eq(queue._reusablePacketSize, 0, "packet after the idle period")
				eq(chan.at.connections(), 0, "frame connections after the idle period")
				local held = queue.buf
				chan.at.fire(small, 44)
				steps(chan.pair, 4)
				eq(queue.buf, held, "working buffer after shrinking")
				eq(#gotSmall, 3, "small deliveries")
				for i = 1, 3 do
					eq(gotSmall[i][1], 41 + i, `small [{i}]`)
				end
				eq(#gotLarge, 1, "large deliveries")
				assert(isBlob(gotLarge[1][1], 600, 3), "the large call arrived whole")
			end)
		end

		case(`{label}: a small starting capacity does not change the packets`, function()
			local want: string? = nil
			for _, initial in { 256, 1, 7, 8 } do
				local chan = makeChannel(side, unreliable, { InitialQueueCapacity = initial })
				local small = chan.event("Small", oneU8)
				local large = chan.event("Large", oneBuffer)
				for frame = 1, 3 do
					for i = 1, 5 do
						chan.at.fire(small, i)
						chan.at.fire(large, blob(100 * i, frame)) -- fills more than one unreliable packet
					end
					steps(chan.pair, frame)
				end
				local got = wire(chan.pair)
				assert(#got > 0, "setup: packets were sent")
				want = want or got
				assert(got == want, `packets from initial capacity {initial} differ from 256's`)
			end
		end)

		case(`{label}: a failed send after a small start rolls back and shrinks`, function()
			local chan = makeChannel(side, unreliable, {
				InitialQueueCapacity = 1,
				LargeBufferThreshold = 64,
				MaxPacketSize = 900,
			})
			local good, got = chan.event("Good", oneU8)
			local bad, refused = chan.event("Bad", function(data)
				return data.Buffer, data.NumberU8
			end)
			local function failBoth()
				-- A bad value after the buffer grew, then a call over the packet cap.
				mustRaise("expected", chan.at.fire, bad, buffer.create(500), {})
				mustRaise(TOO_LARGE, chan.at.fire, bad, buffer.create(1000), 1)
			end
			failBoth()
			local queue = chan.queue()
			assert(queue.capacity > 500, "setup: the failed send grew the queue")
			eq(queue.callCount, 0, "calls queued")
			eq(queue.offset, 2, "bytes queued")
			steps(chan.pair, 2)
			eq(queue.capacity, MIN_CAPACITY, "capacity after the idle period")
			eq(chan.at.connections(), 0, "frame connections after the idle period")
			eq(#chan.pair.net.sentPackets, 0, "packets sent")

			chan.at.fire(good, 1)
			failBoth()
			eq(queue.callCount, 1, "calls queued behind the failures")
			eq(#queue.sealedPackets, 0, "packets sealed")
			chan.at.fire(good, 2)
			steps(chan.pair, 1)
			eq(#chan.pair.net.sentPackets, 1, "packets sent with two good calls")
			steps(chan.pair, 2)
			eq(queue.capacity, MIN_CAPACITY, "capacity at the end")
			eq(#got, 2, "deliveries")
			eq(got[1][1], 1, "first")
			eq(got[2][1], 2, "second")
			eq(#refused, 0, "refused deliveries")
		end)

		-- A U8 event takes five bytes, so a cap of 5 to 8 carries it; a cap below
		-- that refuses every call with the usual error.
		for _, cap in { 1, 2, 4, 5, 7, 8, 9 } do
			case(`{label}: packet cap {cap}`, function()
				for _, initial in { 1, 7, 256 } do
					local chan = makeChannel(side, unreliable, {
						InitialQueueCapacity = initial,
						MaxPacketSize = cap,
						MaxUnreliablePacketSize = cap,
					})
					local small, got = chan.event("Small", oneU8)
					local large = chan.event("Large", oneBuffer)
					local sent = cap >= 5
					if sent then
						chan.at.fire(small, 1)
						chan.at.fire(small, 2)
						chan.at.fire(small, 3)
					else
						mustRaise(TOO_LARGE, chan.at.fire, small, 1)
					end
					local queue = chan.queue()
					local want = math.max(2, math.min(math.max(initial, MIN_CAPACITY), cap))
					eq(queue.initialCapacity, want, `initial capacity from {initial}`)
					assert(queue.capacity <= math.max(2, cap), `capacity from {initial} is within the cap`)
					mustRaise(TOO_LARGE, chan.at.fire, large, buffer.create(10))
					steps(chan.pair, 4)
					eq(#got, if sent then 3 else 0, `deliveries from {initial}`)
					for i, args in got do
						eq(args[1], i, `delivery [{i}] from {initial}`)
					end
					eq(chan.at.connections(), 0, `frame connections from {initial}`)
				end
			end)
		end
	end
end

case("a small initial capacity holds for an invoke and its reply", function()
	local pair = FakeNetwork.createPair()
	local s, c = pair.server, pair.client
	configure(s, { InitialQueueCapacity = 1 })
	configure(c, { InitialQueueCapacity = 1 })
	s:register("Ask", s.Data.NumberU8):Response(s.Data.NumberU8).OnServerInvoke = function(_, value)
		return value + 1
	end
	local ask = c:register("Ask", c.Data.NumberU8):Response(c.Data.NumberU8)
	local reply: any = nil
	spawn(function()
		reply = ask:InvokeServer(6)
	end)
	steps(pair, 3)
	eq(reply, 7, "reply")
	eq(c._runtime._clientReliable.capacity, MIN_CAPACITY, "client capacity")
	eq(serverQueues(pair, pair.player1).reliable.capacity, MIN_CAPACITY, "server capacity")
end)

-- ---------------------------------------------------------------------------
-- 5. Once both queues settle, other players can keep the server busy without
-- advancing this player's idle counters. Either channel can still need work.

for _, unreliable in { false, true } do
	local label = if unreliable then "unreliable" else "reliable"

	case(`settled server queues wake for open and sealed {label} calls`, function()
		local chan = makeChannel("server", unreliable, { IdleReleaseFrames = 2 })
		local pair = chan.pair
		local small, got = chan.event("Small", oneU8)
		local other = pair.net.addPlayer("Busy", false)
		chan.at.fire(small, 1)
		steps(pair, 3)
		local queues = serverQueues(pair, pair.player1)
		local r = queues.reliable._idleFrames
		if unreliable then
			local u = queues.unreliable._idleFrames
			small:FireClient(other, 10)
			steps(pair, 1)
			eq(queues.reliable._idleFrames, r, "skipped reliable queue")
			eq(queues.unreliable._idleFrames, u, "skipped unreliable queue")
		else
			eq(queues.unreliable, nil, "unreliable queue not created on reliable send")
			small:FireClient(other, 10)
			steps(pair, 1)
			eq(queues.reliable._idleFrames, r, "skipped reliable queue")
		end

		chan.at.fire(small, 2)
		steps(pair, 1)
		eq(chan.queue()._idleFrames, 0, "idle count reset on send")
		steps(pair, 2)
		eq(chan.queue()._idleFrames, 2, "reused packet starts a full idle period")
		chan.at.fire(small, 3)
		-- Between packets the open call count is zero even with work pending.
		chan.queue():sealCurrent()
		steps(pair, 3)
		eq(#got, 3, "deliveries")
		for i = 1, 3 do
			eq(got[i][1], i, `delivery {i}`)
		end
		eq(chan.at.connections(), 0, "frame connections after draining")
	end)

	case(`settled server queues release storage after a failed {label} write`, function()
		local chan = makeChannel("server", unreliable, { LargeBufferThreshold = 300, IdleReleaseFrames = 2 })
		local ev, got = chan.event("Data", function(data)
			return data.Buffer, data.NumberU8
		end)
		chan.at.fire(ev, buffer.create(1), 1)
		steps(chan.pair, 3)
		eq(chan.at.connections(), 0, "idle before failure")
		mustRaise("expected", chan.at.fire, ev, buffer.create(600), {})
		local queue = chan.queue()
		assert(queue.capacity > 600, "setup: failed write grew the queue")
		eq(queue.callCount, 0, "no call committed")
		steps(chan.pair, 1)
		eq(queue.capacity, queue.initialCapacity, "already idle, released on next flush")
		steps(chan.pair, 1)
		eq(#got, 1, "only the first call arrived")
		eq(chan.at.connections(), 0, "frame connection stopped again")
	end)
end

case("a nested flush cannot strand the outer flush's reusable packet", function()
	local chan = makeChannel("server", false, {
		InitialQueueCapacity = 1024, MaxPacketSize = 1024, LargeBufferThreshold = 300, IdleReleaseFrames = 1,
	})
	local ev, got = chan.event("Blob", oneBuffer)
	local server = chan.pair.server
	local remote = chan.pair.net.getRemotes()
	local send = remote.FireClient
	remote.FireClient = function(self: any, ...: any)
		remote.FireClient = send
		send(self, ...)
		server:flush() -- drain the open packet
		server:flush() -- settle the queues
		chan.at.fire(ev, blob(700, 3))
	end
	chan.at.fire(ev, blob(900, 1))
	chan.at.fire(ev, blob(900, 2)) -- seals the first packet
	server:flush()
	eq(#got, 3, "deliveries")
	assert(isBlob(got[3][1], 700, 3), "outer flush delivered the last packet")
	assert(chan.queue()._reusablePacketSize > 700, "setup: large packet held")
	steps(chan.pair, 1)
	eq(chan.queue()._reusablePacket, nil, "large packet released")
	eq(chan.at.connections(), 0, "frame connection stopped")
end)

case("lazy server unreliable queue creation and per-queue settled skip", function()
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	configure(s, { IdleReleaseFrames = 2 })
	local relS = s:register("RelOnly", s.Data.NumberU8)
	local unrelS = s:register("UnrelAlso", s.Data.NumberU8):Unreliable()
	local got = {}
	c:register("RelOnly", c.Data.NumberU8).OnClientEvent:Connect(function(v) got[#got + 1] = v end)
	c:register("UnrelAlso", c.Data.NumberU8):Unreliable().OnClientEvent:Connect(function(v) got[#got + 1] = v end)

	relS:FireClient(pair.player1, 1)
	local pq = serverQueues(pair, pair.player1)
	eq(pq.unreliable, nil, "unreliable queue stays nil until used")
	steps(pair, 3)
	assert(pq.reliable._settled, "reliable settled")
	eq(pq.unreliable, nil, "still nil after idle settle")

	unrelS:FireClient(pair.player1, 2)
	assert(pq.unreliable ~= nil, "unreliable queue created on first unreliable fire")
	steps(pair, 3)
	assert(pq.unreliable._settled, "unreliable settled")

	local unrelIdle = pq.unreliable._idleFrames
	relS:FireClient(pair.player1, 3)
	steps(pair, 1)
	eq(pq.unreliable._idleFrames, unrelIdle, "settled unreliable queue skipped when only reliable sends")
	eq(#got, 3, "all three calls delivered")
	eq(net.serverHeartbeatCount(), 1, "active while reliable counts down idle frames")
	steps(pair, 2)
	eq(net.serverHeartbeatCount(), 0, "stopped after idle release")
end)

if #failures > 0 then
	for _, failure in failures do
		print(`- {failure}`)
	end
	error(`queue_lifecycle.spec: {#failures} of {#failures + passed} cases failed`, 0)
end
print(`queue_lifecycle.spec: all {passed} cases passed`)
