--!strict
-- A client built with different schemas is refused with a clear error, and the
-- refused event must not stall or misparse the traffic around it.

local FakeNetwork = require("../Harness/FakeNetwork")

local function expectError(fn: () -> (), needle: string, label: string)
	local ok, err = pcall(fn)
	assert(not ok, `{label}: expected an error`)
	assert(string.find(tostring(err), needle, 1, true), `{label}: error '{err}' should mention '{needle}'`)
end

-- Server events "Bad" (the one the client gets wrong) and "Good", with a
-- client listener on Good. Returns a function that fires Bad then Good in
-- separate packets and reports how many Good calls have arrived.
local function setup(serverBad: (s: any) -> any)
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local bad = serverBad(s)
	local goodS = s:register("Good", s.Data.NumberU8)
	local goodC = c:register("Good", c.Data.NumberU8)
	net.flushDeferred()
	local got = {}
	goodC.OnClientEvent:Connect(function(n)
		got[#got + 1] = n
	end)
	return pair, bad, goodS, got
end

local function checkTrafficFlows(pair: any, fireBad: () -> (), goodS: any, got: { number }, label: string)
	fireBad()
	pair.server:flush()
	goodS:FireClient(pair.player1, 7)
	pair.server:flush()
	pair.net.flushDeferred()
	assert(#got == 1 and got[1] == 7, `{label}: a later packet must arrive at once, got {#got}`)
end

-- 1. Argument schema mismatch
do
	local pair, badS, goodS, got = setup(function(s)
		return s:register("Bad", s.Data.NumberU8)
	end)
	local c = pair.client
	expectError(function()
		c:register("Bad", c.Data.NumberU16)
	end, "schema mismatch for event 'Bad'", "args")
	pair.net.flushDeferred()
	checkTrafficFlows(pair, function()
		badS:FireClient(pair.player1, 1)
	end, goodS, got, "args")
end

-- 2. Response schema mismatch, raised by :Response()
do
	local pair, badS, goodS, got = setup(function(s)
		return s:register("Bad", s.Data.NumberU8):Response(s.Data.NumberU8)
	end)
	local c = pair.client
	local refused
	expectError(function()
		refused = c:register("Bad", c.Data.NumberU8)
		refused:Response(c.Data.String)
	end, "response schema mismatch for 'Bad'", "response")
	expectError(function()
		refused:InvokeServer(1)
	end, "response schema mismatch for 'Bad'", "response: refused handle")
	pair.net.flushDeferred()
	checkTrafficFlows(pair, function()
		coroutine.wrap(function()
			badS:InvokeClient(pair.player1, 1)
		end)()
	end, goodS, got, "response")
end

-- 3. Client forgets :Response() on a server function (found after registration)
do
	local pair, badS, goodS, got = setup(function(s)
		return s:register("Bad", s.Data.NumberU8):Response(s.Data.NumberU8)
	end)
	local c = pair.client
	local refused = c:register("Bad", c.Data.NumberU8)
	expectError(function()
		pair.net.flushDeferred()
	end, "'Bad' has Response on the server", "missing Response")
	expectError(function()
		refused:FireServer(1)
	end, "'Bad' has Response on the server", "missing Response: refused handle")
	checkTrafficFlows(pair, function()
		coroutine.wrap(function()
			badS:InvokeClient(pair.player1, 1)
		end)()
	end, goodS, got, "missing Response")
end

-- 4. Client declares :Response() on a plain server event
do
	local pair, badS, goodS, got = setup(function(s)
		return s:register("Bad", s.Data.NumberU8)
	end)
	local c = pair.client
	local refused = c:register("Bad", c.Data.NumberU8):Response(c.Data.NumberU8)
	expectError(function()
		pair.net.flushDeferred()
	end, "'Bad' is not a function on the server", "extra Response")
	expectError(function()
		refused:InvokeServer(1)
	end, "'Bad' is not a function on the server", "extra Response: refused handle")
	checkTrafficFlows(pair, function()
		badS:FireClient(pair.player1, 1)
	end, goodS, got, "extra Response")
end

-- 5. A refusal does not stop calls already held for other events from draining
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	s:register("Bad", s.Data.NumberU8):Response(s.Data.NumberU8)
	local lateS = s:register("Late", s.Data.NumberU8)
	c:register("Bad", c.Data.NumberU8)
	lateS:FireClient(pair.player1, 9)
	s:flush()
	local lateC = c:register("Late", c.Data.NumberU8)
	local got = {}
	lateC.OnClientEvent:Connect(function(n)
		got[#got + 1] = n
	end)
	expectError(function()
		net.flushDeferred()
	end, "'Bad' has Response on the server", "drain")
	assert(#got == 1 and got[1] == 9, "held call must still be delivered")
end

-- An unrelated registration can drain while this event is still waiting for
-- its ID. The modifier check belongs after that ID arrives.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	c.Config.ClientRegisterTimeout = 5
	local late
	net.task.spawn(function()
		late = c:register("LateFunction")
	end)
	s:register("Ready")
	c:register("Ready")
	net.flushDeferred()
	assert(late == nil)
	s:register("LateFunction"):Response(s.Data.NumberU8)
	expectError(net.flushDeferred, "'LateFunction' has Response on the server", "delayed event ID")
	expectError(function()
		late:FireServer()
	end, "'LateFunction' has Response on the server", "delayed event handle")
	expectError(function()
		late:Response(c.Data.NumberU8)
	end, "'LateFunction' has Response on the server", "refused handle stays refused")
end

print("schema_mismatch.spec: all schema mismatch tests passed")
