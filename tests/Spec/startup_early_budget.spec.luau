--!strict
-- Client early-call budgets: per-channel packet and retained-byte limits that
-- drop the newest packets, keep accepted order (partial packets included),
-- and keep the byte count exact through draining, expiry and listeners that
-- yield or receive more packets mid-drain.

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

-- 5. A listener that yields mid-drain: the head stays in flight and another
-- drain does not replay it. Running alone it waits on no registration, so a
-- new packet dispatches at once, as it would had nothing been held: only the
-- rest of a packet waits for a yielding listener.
do
	local pair = newPair()
	local s, c, net = pair.server, pair.client, pair.net
	local lateS = s:register("Late", s.Data.NumberU8)
	local otherS = s:register("Other", s.Data.NumberU8)
	lateS:FireClient(pair.player1, 1)
	lateS:FireClient(pair.player1, 2)
	s:flush()
	net.flushDeferred()
	local st = relState(pair)
	assert(#st.queue == 1, "packet held")

	local got = {}
	local lateC = c:register("Late", c.Data.NumberU8)
	lateC.OnClientEvent:Connect(function(n)
		got[#got + 1] = n
		if n == 1 then
			net.task.wait(1)
		end
	end)
	net.flushDeferred()
	assert(#got == 1 and st.draining and st.queue[1].inFlight, "drain suspended on the yielding listener")

	-- More traffic and another registration while suspended.
	lateS:FireClient(pair.player1, 3)
	s:flush()
	net.flushDeferred()
	assert(#st.queue == 1 and table.concat(got, ",") == "1,3", "new packet dispatched past the running head")
	checkAccounting(st, "yield")
	c:register("Other", c.Data.NumberU8)
	net.flushDeferred()
	assert(#got == 2, "a second drain does not replay the in-flight head")

	net.advance(1)
	assert(table.concat(got, ",") == "1,3,2", `rest of the packet after resume, got {table.concat(got, ",")}`)
	assert(#st.queue == 0 and st.bytes == 0 and not st.draining, "queue clean after resume")
	otherS:FireClient(pair.player1, 1)
	s:flush()
	net.flushDeferred()
end

-- 6. A listener that yields a whole window while a held packet waits behind
-- it: the head is detached (the rest of its packet is dropped, so it cannot
-- run behind newer packets) and the queue behind it drains.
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
	local nextC = c:register("Next", c.Data.NumberU8)
	nextC.OnClientEvent:Connect(function(n)
		got[#got + 1] = `next{n}`
	end)
	net.flushDeferred()
	assert(#got == 0, "Next waits behind the packet for Late")
	local lateC = c:register("Late", c.Data.NumberU8)
	lateC.OnClientEvent:Connect(function(n)
		got[#got + 1] = `late{n}`
		if n == 1 then
			net.task.wait(30)
		end
	end)
	net.flushDeferred()
	assert(#got == 1 and #st.queue == 2, "head suspended, Next still behind it")

	net.advance(9.9)
	assert(#got == 1, "still waiting within the window")
	net.advance(0.2) -- the head has run for a whole window
	assert(#got == 2 and got[2] == "next7", `queue behind the detached head drains, got {table.concat(got, ",")}`)
	assert(#st.queue == 0 and st.bytes == 0 and not st.draining, "accounting clean after detach")

	net.advance(30)
	assert(#got == 2, "the detached head's remaining calls are dropped")
	lateS:FireClient(pair.player1, 3)
	s:flush()
	net.flushDeferred()
	assert(got[3] == "late3", "channel works afterwards")
end

-- 7. A direct dispatch that yields and then holds its rest goes back in arrival
-- order ahead of a packet held while it was suspended.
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
		if n == 1 then
			net.task.wait(1)
		end
	end)

	-- Packet A: Known(1) (yields), Late("a").
	knownS:FireClient(pair.player1, 1)
	lateS:FireClient(pair.player1, "a")
	s:flush()
	net.flushDeferred()
	-- Packet B arrives while A is suspended; it stops at Late("b") and is held.
	lateS:FireClient(pair.player1, "b")
	s:flush()
	net.flushDeferred()
	local st = relState(pair)
	assert(#st.queue == 1, "B held")
	net.advance(1)
	assert(#st.queue == 2, "A's rest held too")
	checkAccounting(st, "reorder")

	local lateC = c:register("Late", c.Data.String)
	lateC.OnClientEvent:Connect(function(msg)
		got[#got + 1] = msg
	end)
	net.flushDeferred()
	assert(table.concat(got, ",") == "k1,a,b", `arrival order kept, got {table.concat(got, ",")}`)
	assert(#st.queue == 0 and st.bytes == 0, "clean")
end

-- 8. A drain started by the expiry timer whose listener yields still gets an
-- expiry timer, so a head that never comes back is detached and the queue
-- behind it drains.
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

	net.advance(1) -- t=10: Never expires, the timer's drain runs Late and yields
	assert(table.concat(got, ",") == "late1", `head running, got {table.concat(got, ",")}`)
	assert(pair.client._runtime._expiryThread ~= nil, "an expiry timer is armed while the head is in flight")
	net.advance(10.1) -- the head has been in flight for a whole window
	assert(table.concat(got, ",") == "late1,other7", `queue drains past the detached head, got {table.concat(got, ",")}`)
	assert(#st.queue == 0 and st.bytes == 0 and not st.draining, "accounting clean after detach")
end

-- 9. Time spent behind a yielding listener does not age held packets: a packet
-- held 9.5 s keeps the rest of its calls through a short yield, and a packet
-- behind it outlives its 10 s from arrival.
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
	assert(table.concat(got, ",") == "a1", `A runs and yields, got {table.concat(got, ",")}`)
	local st = relState(pair)
	checkAccounting(st, "yielding head")
	net.advance(4) -- t=13.5: A resumes at 12.5, past both arrival deadlines
	assert(
		table.concat(got, ",") == "a1,b1,later2",
		`nothing lost to a short yield, got {table.concat(got, ",")}`
	)
	assert(#st.queue == 0 and st.bytes == 0 and st.pauseStart == nil, "clean")

	-- Held packets still expire while they wait for a registration.
	aS:FireClient(pair.player1, 3)
	s:flush()
	net.flushDeferred()
	assert(#got == 4 and got[4] == "a3", "A is registered now")
	local neverS = s:register("Never", s.Data.NumberU8)
	neverS:FireClient(pair.player1, 1)
	s:flush()
	net.flushDeferred()
	assert(#st.queue == 1, "held for Never")
	net.advance(10.1)
	assert(#st.queue == 0 and st.bytes == 0, "expired after 10 s waiting for a registration")
end

-- 10. Steady traffic for an event whose listener yields on every call returns
-- to direct dispatch at once, and a held packet running alone keeps the rest
-- of its calls however long its listener yields.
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
	local fxC = c:register("Fx", c.Data.NumberU8)
	fxC.OnClientEvent:Connect(function(n)
		got[#got + 1] = n
		net.task.wait(if n == 0 then 25 else 2)
	end)
	net.flushDeferred()
	assert(table.concat(got, ",") == "0", "head running")

	for n = 1, 20 do
		net.advance(1)
		fxS:FireClient(pair.player1, n)
		s:flush()
		net.flushDeferred()
		assert(got[#got] == n, `Fx({n}) dispatched on arrival, got {table.concat(got, ",")}`)
	end
	assert(#st.queue == 1 and st.dropped == 0, "only the running head is held")

	net.advance(8) -- Fx(0) resumes at 25.5, then Fx(100) yields until 27.5
	assert(#got == 22 and got[22] == 100, `the rest of the long-running packet ran, got {table.concat(got, ",")}`)
	assert(#st.queue == 0 and st.bytes == 0 and not st.draining and st.pauseStart == nil, "clean")
end

-- 11. A head whose listener yields a whole window is not detached while the
-- packet behind it still waits on a registration (dropping its rest would
-- unblock nothing); that packet ages on its own. Once it can run, the head is
-- detached as in case 6.
do
	local function setup(yieldFor: number)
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
			if n == 1 then
				net.task.wait(yieldFor)
			end
		end)
		net.flushDeferred() -- t=2: Late(1) runs and yields
		assert(table.concat(got, ",") == "late1", `head running, got {table.concat(got, ",")}`)
		local st = relState(pair)
		assert(#st.queue == 2, "Never waits behind the running head")
		return pair, got, st
	end

	-- The listener yields 15 s and keeps the rest of its packet.
	do
		local pair, got, st = setup(15)
		local net = pair.net
		net.advance(10.5) -- t=12.5: in flight a whole window
		assert(#got == 1 and #st.queue == 2, "not detached while Never is unregistered")
		net.advance(5) -- t=17.5: Late(1) resumed at 17
		assert(table.concat(got, ",") == "late1,late2", `the rest of the packet ran, got {table.concat(got, ",")}`)
		assert(#st.queue == 1 and not st.draining and st.pauseStart == nil, "Never still held")
		checkAccounting(st, "blocked behind")
		-- Never's packet arrived at t=1 and spent 15 s behind the listener,
		-- of which one window (10 s) is credited: it expires at t=21.
		net.advance(3) -- t=20.5
		assert(#st.queue == 1, "Never within its window")
		net.advance(1) -- t=21.5
		assert(#st.queue == 0 and st.bytes == 0, "Never expired on its own")
	end

	-- The listener yields 30 s; Never registers at t=14.
	do
		local pair, got, st = setup(30)
		local c, net = pair.client, pair.net
		net.advance(12) -- t=14
		assert(#got == 1 and #st.queue == 2, "still running")
		local neverC = c:register("Never", c.Data.NumberU8)
		neverC.OnClientEvent:Connect(function(n)
			got[#got + 1] = `never{n}`
		end)
		net.flushDeferred()
		assert(table.concat(got, ",") == "late1,never5", `Never runs past the detached head, got {table.concat(got, ",")}`)
		assert(#st.queue == 0 and st.bytes == 0 and not st.draining, "accounting clean after detach")
		net.advance(30)
		assert(#got == 2, "the detached head's remaining calls are dropped")
	end
end

print("startup_early_budget.spec: all early-call budget tests passed")
