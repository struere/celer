--!strict
-- Client early-call budgets: per-channel packet and retained-byte limits that
-- drop the newest packets, keep accepted order (partial packets included),
-- and keep the byte count exact through draining, expiry and listeners that
-- yield, error or receive more packets mid-drain.

local FakeNetwork = require("../Harness/FakeNetwork")

local function newPair(warnings: { string }?)
	return FakeNetwork.createPair({
		deferPackets = true,
		warn = function(...)
			if warnings ~= nil then
				warnings[#warnings + 1] = table.concat({ ... }, " ")
			end
		end,
	})
end

local function relState(pair: any): any
	return pair.client._runtime._earlyRelState
end

local function unrelState(pair: any): any
	return pair.client._runtime._earlyUnrelState
end

local function heldBytes(st: any): number
	local total = 0
	for _, entry in st.queue do
		total += buffer.len(entry.buf)
	end
	return total
end

local function checkAccounting(st: any, label: string)
	assert(st.bytes == heldBytes(st), `{label}: byte count {st.bytes} should equal held bytes {heldBytes(st)}`)
	for i = 2, #st.queue do
		assert(st.queue[i - 1].seq < st.queue[i].seq, `{label}: held packets out of arrival order`)
	end
end

-- Defaults are finite.
do
	local pair = newPair()
	local cfg = pair.client.Config
	for _, key in { "MaxEarlyReliablePackets", "MaxEarlyReliableBytes", "MaxEarlyUnreliablePackets", "MaxEarlyUnreliableBytes" } do
		local v = cfg[key]
		assert(type(v) == "number" and v > 0 and v < math.huge, `{key} default must be finite and positive`)
	end
end

-- 1. Packet budget: the newest packets past the budget are dropped, the
-- accepted ones drain in order, one warning per overflow.
do
	local warnings = {}
	local pair = newPair(warnings)
	local s, c, net = pair.server, pair.client, pair.net
	c.Config.MaxEarlyReliablePackets = 3
	local lateS = s:register("Late", s.Data.NumberU8)
	for i = 1, 5 do
		lateS:FireClient(pair.player1, i)
		s:flush()
	end
	net.flushDeferred()
	local st = relState(pair)
	assert(#st.queue == 3, `packet budget keeps 3, got {#st.queue}`)
	assert(st.dropped == 2, `2 packets dropped, got {st.dropped}`)
	assert(#warnings == 1 and string.find(warnings[1], "reliable channel is full", 1, true), `one overflow warning, got {#warnings}: {warnings[1]}`)
	checkAccounting(st, "packet budget")

	local got = {}
	local lateC = c:register("Late", c.Data.NumberU8)
	lateC.OnClientEvent:Connect(function(n)
		got[#got + 1] = n
	end)
	net.flushDeferred()
	assert(#got == 3 and got[1] == 1 and got[2] == 2 and got[3] == 3, "accepted packets drain in order")
	assert(#st.queue == 0 and st.bytes == 0, "drained queue holds nothing")
	assert(not st.warned, "warning re-armed once drained")

	-- Later traffic flows directly.
	lateS:FireClient(pair.player1, 9)
	s:flush()
	net.flushDeferred()
	assert(got[4] == 9, "traffic after the drain is delivered")
end

-- 2. Byte budget, counted on whole retained buffers (partial packets too).
do
	local pair = newPair()
	local s, c, net = pair.server, pair.client, pair.net
	local knownS = s:register("Known", s.Data.NumberU8)
	local lateS = s:register("Late", s.Data.String)
	local knownC = c:register("Known", c.Data.NumberU8)
	net.flushDeferred()
	local log = {}
	knownC.OnClientEvent:Connect(function(n)
		log[#log + 1] = `k{n}`
	end)

	-- Packet 1 is partial: Known(1) runs, Late("a") + Known(2) are held with the
	-- whole buffer retained.
	knownS:FireClient(pair.player1, 1)
	lateS:FireClient(pair.player1, "a")
	knownS:FireClient(pair.player1, 2)
	s:flush()
	net.flushDeferred()
	local st = relState(pair)
	assert(#log == 1 and log[1] == "k1", "calls before the unknown event ran")
	assert(#st.queue == 1 and st.queue[1].offset > 2, "partial packet held from the unknown call")
	local firstSize = st.bytes
	assert(firstSize == buffer.len(st.queue[1].buf), "partial packet counts its whole buffer")

	-- Room for exactly one more packet of 100 bytes of string payload.
	local payload = string.rep("x", 100)
	c.Config.MaxEarlyReliableBytes = firstSize + 110
	lateS:FireClient(pair.player1, payload)
	s:flush()
	lateS:FireClient(pair.player1, payload .. "y")
	s:flush()
	net.flushDeferred()
	assert(#st.queue == 2, `byte budget keeps 2 packets, got {#st.queue}`)
	assert(st.dropped == 1, "newest packet over the byte budget dropped")
	assert(st.bytes <= c.Config.MaxEarlyReliableBytes, "retained bytes within budget")
	checkAccounting(st, "byte budget")

	local lateC = c:register("Late", c.Data.String)
	lateC.OnClientEvent:Connect(function(msg)
		log[#log + 1] = if #msg > 10 then `late:{#msg}` else `late:{msg}`
	end)
	net.flushDeferred()
	assert(#log == 4, `expected 4 calls, got {#log}`)
	assert(log[2] == "late:a" and log[3] == "k2" and log[4] == "late:100", "partial then later packet, in order")
	assert(#st.queue == 0 and st.bytes == 0, "byte count back to zero")
end

-- 3. Budgets are per channel, and invalid values fall back to finite defaults.
do
	local pair = newPair()
	local s, c, net = pair.server, pair.client, pair.net
	c.Config.MaxEarlyUnreliablePackets = 1
	c.Config.MaxEarlyReliablePackets = math.huge -- invalid: default applies
	local relS = s:register("RelLate", s.Data.NumberU8)
	local unrelS = s:register("UnrelLate", s.Data.NumberU8):Unreliable()
	for i = 1, 4 do
		relS:FireClient(pair.player1, i)
		unrelS:FireClient(pair.player1, i)
		s:flush()
	end
	net.flushDeferred()
	assert(#relState(pair).queue == 4, "reliable budget unaffected by the unreliable one")
	assert(#unrelState(pair).queue == 1 and unrelState(pair).dropped == 3, "unreliable budget of 1")
	checkAccounting(relState(pair), "reliable")
	checkAccounting(unrelState(pair), "unreliable")

	-- A zero budget holds nothing.
	c.Config.MaxEarlyReliablePackets = 0
	relS:FireClient(pair.player1, 5)
	s:flush()
	net.flushDeferred()
	assert(#relState(pair).queue == 4, "zero budget refuses the newest packet")
end

-- 4. Expiry releases the bytes and re-arms the warning.
do
	local warnings = {}
	local pair = newPair(warnings)
	local s, c, net = pair.server, pair.client, pair.net
	c.Config.MaxEarlyReliablePackets = 1
	local lateS = s:register("Late", s.Data.NumberU8)
	lateS:FireClient(pair.player1, 1)
	s:flush()
	lateS:FireClient(pair.player1, 2)
	s:flush()
	net.flushDeferred()
	local st = relState(pair)
	assert(#st.queue == 1 and st.bytes > 0 and #warnings == 1, "one held, one dropped")
	net.advance(10.1)
	assert(#st.queue == 0 and st.bytes == 0, "expired packet released")
	assert(not st.warned, "warning re-armed after expiry")
	lateS:FireClient(pair.player1, 3)
	s:flush()
	lateS:FireClient(pair.player1, 4)
	s:flush()
	net.flushDeferred()
	assert(#warnings == 2, "next overflow warns again")
end

local function expect(got: { any }, expected: string, label: string)
	local actual = table.concat(got, ",")
	assert(actual == expected, `{label}: expected {expected}, got {actual}`)
end

local function expectEmpty(st: any, label: string)
	assert(#st.queue == 0 and st.bytes == 0, `{label}: held queue not empty ({#st.queue}, {st.bytes} bytes)`)
	assert(not st.draining and st.pauseStart == nil, `{label}: drain left open`)
end

-- 5. A listener that yields mid-drain holds up neither the rest of its packet
-- nor new traffic, and a later drain replays nothing.
do
	local pair = newPair()
	local s, c, net = pair.server, pair.client, pair.net
	local lateS = s:register("Late", s.Data.NumberU8)
	s:register("Other", s.Data.NumberU8)
	lateS:FireClient(pair.player1, 1)
	lateS:FireClient(pair.player1, 2)
	s:flush()
	net.flushDeferred()
	local st = relState(pair)
	assert(#st.queue == 1, "packet held")

	local got = {}
	local finished = {}
	local lateC = c:register("Late", c.Data.NumberU8)
	lateC.OnClientEvent:Connect(function(n)
		got[#got + 1] = n
		net.task.wait(1)
		finished[#finished + 1] = n
	end)
	net.flushDeferred()
	expect(got, "1,2", "every held call starts")
	expect(finished, "", "all still suspended")
	expectEmpty(st, "yielding drain")

	lateS:FireClient(pair.player1, 3)
	s:flush()
	net.flushDeferred()
	expect(got, "1,2,3", "new packet dispatched on arrival")
	c:register("Other", c.Data.NumberU8)
	net.flushDeferred()
	expect(got, "1,2,3", "a second drain replays nothing")

	net.advance(1)
	expect(finished, "1,2,3", "each call completes once")
end

-- 6. Packets for several events drain in arrival order however long their
-- listeners yield, and listeners that outlive the expiry window lose nothing.
do
	local pair = newPair()
	local s, c, net = pair.server, pair.client, pair.net
	local lateS = s:register("Late", s.Data.NumberU8)
	local nextS = s:register("Next", s.Data.NumberU8)
	lateS:FireClient(pair.player1, 1)
	lateS:FireClient(pair.player1, 2)
	s:flush()
	net.flushDeferred()
	net.advance(5)
	nextS:FireClient(pair.player1, 7)
	s:flush()
	net.flushDeferred()
	local st = relState(pair)
	assert(#st.queue == 2, "both packets held")

	local got = {}
	local finished = 0
	local function listener(tag: string)
		return function(n: number)
			got[#got + 1] = `{tag}{n}`
			net.task.wait(30)
			finished += 1
		end
	end
	local nextC = c:register("Next", c.Data.NumberU8)
	nextC.OnClientEvent:Connect(listener("next"))
	net.flushDeferred()
	expect(got, "", "Next waits behind the packet for Late")
	local lateC = c:register("Late", c.Data.NumberU8)
	lateC.OnClientEvent:Connect(listener("late"))
	net.flushDeferred()
	expect(got, "late1,late2,next7", "both packets drain at once, in order")
	expectEmpty(st, "two held packets")

	net.advance(30)
	assert(finished == 3, `all listeners complete, got {finished}`)
	assert(#got == 3, "nothing runs twice")
	lateS:FireClient(pair.player1, 3)
	s:flush()
	net.flushDeferred()
	assert(got[4] == "late3", "channel works afterwards")
end

-- 7. A direct dispatch that stops at an unregistered event holds its rest ahead
-- of later packets, whether or not its earlier listeners have finished.
do
	local pair = newPair()
	local s, c, net = pair.server, pair.client, pair.net
	local knownS = s:register("Known", s.Data.NumberU8)
	local lateS = s:register("Late", s.Data.String)
	local knownC = c:register("Known", c.Data.NumberU8)
	net.flushDeferred()
	local got = {}
	knownC.OnClientEvent:Connect(function(n)
		got[#got + 1] = `k{n}`
		net.task.wait(1)
	end)

	-- Packet A: Known(1) (yields), Late("a"). Packet B: Late("b").
	knownS:FireClient(pair.player1, 1)
	lateS:FireClient(pair.player1, "a")
	s:flush()
	net.flushDeferred()
	local st = relState(pair)
	assert(#st.queue == 1, "A's rest held while Known(1) is still suspended")
	lateS:FireClient(pair.player1, "b")
	s:flush()
	net.flushDeferred()
	assert(#st.queue == 2, "B held behind it")
	checkAccounting(st, "partial then whole")
	net.advance(1)
	assert(#st.queue == 2, "resuming Known(1) holds nothing again")

	local lateC = c:register("Late", c.Data.String)
	lateC.OnClientEvent:Connect(function(msg)
		got[#got + 1] = msg
		net.task.wait(1)
	end)
	net.flushDeferred()
	expect(got, "k1,a,b", "arrival order kept")
	expectEmpty(st, "partial then whole")
end

-- 8. A drain started by the expiry timer is not held by a yielding listener.
do
	local pair = newPair()
	local s, c, net = pair.server, pair.client, pair.net
	local neverS = s:register("Never", s.Data.NumberU8)
	local lateS = s:register("Late", s.Data.NumberU8)
	local otherS = s:register("Other", s.Data.NumberU8)
	local got = {}
	local lateC = c:register("Late", c.Data.NumberU8)
	lateC.OnClientEvent:Connect(function(n)
		got[#got + 1] = `late{n}`
		net.task.wait(1000)
	end)
	local otherC = c:register("Other", c.Data.NumberU8)
	otherC.OnClientEvent:Connect(function(n)
		got[#got + 1] = `other{n}`
	end)
	net.flushDeferred()

	neverS:FireClient(pair.player1, 1) -- t=0, never registered: holds the queue
	s:flush()
	net.flushDeferred()
	net.advance(5)
	lateS:FireClient(pair.player1, 1) -- t=5, held behind it
	s:flush()
	net.flushDeferred()
	net.advance(4)
	otherS:FireClient(pair.player1, 7) -- t=9
	s:flush()
	net.flushDeferred()
	local st = relState(pair)
	assert(#st.queue == 3, "three packets held")

	net.advance(1.1) -- Never expires; the timer drains the rest
	expect(got, "late1,other7", "queue drains past the yielding listener")
	expectEmpty(st, "timer drain")
end

-- 9. A short yield costs held calls nothing, and held packets still expire
-- while they wait for a registration.
do
	local pair = newPair()
	local s, c, net = pair.server, pair.client, pair.net
	local aS = s:register("A", s.Data.NumberU8)
	local bS = s:register("B", s.Data.NumberU8)
	local laterS = s:register("Later", s.Data.NumberU8)
	local got = {}
	local laterC = c:register("Later", c.Data.NumberU8)
	laterC.OnClientEvent:Connect(function(n)
		got[#got + 1] = `later{n}`
	end)
	net.flushDeferred()

	aS:FireClient(pair.player1, 1) -- t=0: one packet, A(1) then B(1)
	bS:FireClient(pair.player1, 1)
	s:flush()
	net.flushDeferred()
	net.advance(1)
	laterS:FireClient(pair.player1, 2) -- t=1, held behind it
	s:flush()
	net.flushDeferred()

	net.advance(8.5) -- t=9.5
	local bC = c:register("B", c.Data.NumberU8)
	bC.OnClientEvent:Connect(function(n)
		got[#got + 1] = `b{n}`
	end)
	local aC = c:register("A", c.Data.NumberU8)
	aC.OnClientEvent:Connect(function(n)
		got[#got + 1] = `a{n}`
		net.task.wait(3) -- WaitForChild, a tween...
	end)
	net.flushDeferred()
	expect(got, "a1,b1,later2", "nothing waits for the yielding listener")
	local st = relState(pair)
	expectEmpty(st, "short yield")
	net.advance(4)

	aS:FireClient(pair.player1, 3)
	s:flush()
	net.flushDeferred()
	assert(got[4] == "a3", "A is registered now")
	local neverS = s:register("Never", s.Data.NumberU8)
	neverS:FireClient(pair.player1, 1)
	s:flush()
	net.flushDeferred()
	assert(#st.queue == 1, "held for Never")
	net.advance(10.1)
	assert(#st.queue == 0 and st.bytes == 0, "expired after 10 s waiting for a registration")
end

-- 10. Steady traffic for an event whose listener yields on every call is
-- dispatched on arrival, and every call completes once.
do
	local pair = newPair()
	local s, c, net = pair.server, pair.client, pair.net
	local fxS = s:register("Fx", s.Data.NumberU8)
	fxS:FireClient(pair.player1, 0) -- t=0, one packet: Fx(0), Fx(100)
	fxS:FireClient(pair.player1, 100)
	s:flush()
	net.flushDeferred()
	local st = relState(pair)
	assert(#st.queue == 1, "held until Fx is registered")

	net.advance(0.5)
	local got = {}
	local completed: { [number]: number } = {}
	local fxC = c:register("Fx", c.Data.NumberU8)
	fxC.OnClientEvent:Connect(function(n)
		got[#got + 1] = n
		net.task.wait(if n == 0 then 25 else 2)
		completed[n] = (completed[n] or 0) + 1
	end)
	net.flushDeferred()
	expect(got, "0,100", "both held calls start")

	for n = 1, 20 do
		net.advance(1)
		fxS:FireClient(pair.player1, n)
		s:flush()
		net.flushDeferred()
		assert(got[#got] == n, `Fx({n}) dispatched on arrival, got {table.concat(got, ",")}`)
		expectEmpty(st, `Fx({n})`)
	end
	assert(st.dropped == 0, "nothing refused")

	net.advance(30)
	assert(#got == 22, `no call runs twice, got {#got}`)
	for _, n in got do
		assert(completed[n] == 1, `Fx({n}) completed {tostring(completed[n])} times`)
	end
end

-- 11. A packet held behind an unregistered event expires from its arrival time:
-- a yielding listener ahead of it neither delays nor extends that.
do
	local function setup()
		local pair = newPair()
		local s, c, net = pair.server, pair.client, pair.net
		local lateS = s:register("Late", s.Data.NumberU8)
		local neverS = s:register("Never", s.Data.NumberU8)
		lateS:FireClient(pair.player1, 1) -- t=0, one packet: Late(1), Late(2)
		lateS:FireClient(pair.player1, 2)
		s:flush()
		net.flushDeferred()
		net.advance(1)
		neverS:FireClient(pair.player1, 5) -- t=1, held behind it
		s:flush()
		net.flushDeferred()
		net.advance(1)
		local got = {}
		local lateC = c:register("Late", c.Data.NumberU8)
		lateC.OnClientEvent:Connect(function(n)
			got[#got + 1] = `late{n}`
			net.task.wait(30)
		end)
		net.flushDeferred() -- t=2
		expect(got, "late1,late2", "Late's calls both start")
		local st = relState(pair)
		assert(#st.queue == 1 and not st.draining, "Never alone is held")
		checkAccounting(st, "blocked behind")
		return pair, got, st
	end

	do
		local pair, got, st = setup()
		local net = pair.net
		net.advance(8.9) -- t=10.9
		assert(#st.queue == 1, "Never within its window")
		net.advance(0.2) -- t=11.1
		expectEmpty(st, "Never expired from its own arrival")
		net.advance(30)
		expect(got, "late1,late2", "nothing runs twice")
	end

	do
		local pair, got, st = setup()
		local c, net = pair.client, pair.net
		net.advance(5)
		local neverC = c:register("Never", c.Data.NumberU8)
		neverC.OnClientEvent:Connect(function(n)
			got[#got + 1] = `never{n}`
		end)
		net.flushDeferred()
		expect(got, "late1,late2,never5", "Never runs while Late is still suspended")
		expectEmpty(st, "registered in time")
	end
end

-- 12. Held calls with ordinary, Once, erroring and registering listeners: Once
-- takes one call, errors are warned, and a listener that waits for another
-- registration does not stall the drain.
do
	local warnings = {}
	local pair = newPair(warnings)
	local s, c, net = pair.server, pair.client, pair.net
	local lateS = s:register("Late", s.Data.NumberU8)
	for n = 1, 3 do
		lateS:FireClient(pair.player1, n)
		s:flush()
	end
	net.flushDeferred()

	local got = {}
	local waited: any = nil
	local lateC = c:register("Late", c.Data.NumberU8)
	lateC.OnClientEvent:Once(function(n)
		got[#got + 1] = `once{n}`
		waited = c:register("NotYet", c.Data.NumberU8)
		got[#got + 1] = "once-resumed"
	end)
	lateC.OnClientEvent:Connect(function(n)
		got[#got + 1] = `c{n}`
		net.task.wait(1)
		error(`held boom {n}`)
	end)
	net.flushDeferred()
	expect(got, "once1,c1,c2,c3", "the drain passes a listener waiting on a registration")
	expectEmpty(relState(pair), "registering listener")
	net.advance(1)
	assert(#warnings == 3, `one warning per error, got {#warnings}`)
	for n = 1, 3 do
		assert(string.find(warnings[n], `held boom {n}`, 1, true), `warning {n}: {warnings[n]}`)
	end
	assert(waited == nil, "still waiting for the server")
	s:register("NotYet", s.Data.NumberU8)
	net.flushDeferred()
	assert(waited ~= nil and got[#got] == "once-resumed", "the waiting listener resumes")
end

print("startup_early_budget.spec: all early-call budget tests passed")
