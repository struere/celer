--!strict
-- TryInvokeServer / TryInvokeClient: a result that tells a successful reply
-- (empty, nil or several values) from a timeout, the player leaving, or the
-- other side failing (the existing eventId-0 sentinel). Invoke* and the wire
-- format are unchanged; refused events cannot be invoked; pending entries and
-- timers are cleaned up in every case.

local FakeNetwork = require("../Harness/FakeNetwork")

local function expectError(fn: () -> (), needle: string, label: string)
	local ok, err = pcall(fn)
	assert(not ok, `{label}: expected an error`)
	assert(string.find(tostring(err), needle, 1, true), `{label}: error '{err}' should mention '{needle}'`)
end

local function pendingClient(pair: any): number
	local n = 0
	for _ in pair.client._runtime._pendingClientInvokes do
		n += 1
	end
	return n
end

local function pendingServer(pair: any, player: any): number
	local map = pair.server._runtime._pendingServerInvokes[player]
	local n = 0
	if map ~= nil then
		for _ in map do
			n += 1
		end
	end
	return n
end

local function spawnTry(net: any, fn: () -> any): () -> any
	local result
	net.task.spawn(function()
		result = fn()
	end)
	return function()
		return result
	end
end

-- 1. Success: empty, nil and multiple results, false included.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local D = s.Data
	local emptyS = s:register("Empty"):Response()
	local optS = s:register("Opt", D.String):Response(D.optional(D.String))
	local multiS = s:register("Multi", D.NumberU8):Response(D.NumberU8, D.Boolean, D.String)
	local emptyC = c:register("Empty"):Response()
	local optC = c:register("Opt", c.Data.String):Response(c.Data.optional(c.Data.String))
	local multiC = c:register("Multi", c.Data.NumberU8):Response(c.Data.NumberU8, c.Data.Boolean, c.Data.String)
	net.flushDeferred()
	emptyS.OnServerInvoke = function() end
	optS.OnServerInvoke = function(_, text)
		return if text == "none" then nil else text
	end
	multiS.OnServerInvoke = function(_, n)
		return n + 1, false, "ok"
	end

	local empty = spawnTry(net, function()
		return emptyC:TryInvokeServer()
	end)
	local optNil = spawnTry(net, function()
		return optC:TryInvokeServer("none")
	end)
	local optStr = spawnTry(net, function()
		return optC:TryInvokeServer("x")
	end)
	local multi = spawnTry(net, function()
		return multiC:TryInvokeServer(4)
	end)
	assert(pendingClient(pair) == 4, "four pending")
	c:flush()
	s:flush()

	local r = empty()
	assert(r.Success == true and r.Count == 0 and select("#", r:Unpack()) == 0, "empty success")
	r = optNil()
	assert(r.Success == true and r.Count == 1 and select("#", r:Unpack()) == 1 and r:Unpack() == nil, "nil success keeps its count")
	r = optStr()
	assert(r.Success and r:Unpack() == "x", "string success")
	r = multi()
	local a, b, d = r:Unpack()
	assert(r.Success and r.Count == 3 and a == 5 and b == false and d == "ok", "multiple results, false kept")
	assert(r.Reason == nil, "success has no reason")
	assert(table.isfrozen(r), "result is read-only")
	assert(pendingClient(pair) == 0, "no pending entries after success")
end

-- 2. Remote failures: callback error, missing callback, unencodable result.
do
	local pair = FakeNetwork.createPair({ warn = function() end })
	local s, c, net = pair.server, pair.client, pair.net
	local errS = s:register("Err"):Response(s.Data.NumberU8)
	local missingS = s:register("Missing"):Response(s.Data.NumberU8)
	local badS = s:register("Bad"):Response(s.Data.String)
	local errC = c:register("Err"):Response(c.Data.NumberU8)
	local missingC = c:register("Missing"):Response(c.Data.NumberU8)
	local badC = c:register("Bad"):Response(c.Data.String)
	net.flushDeferred()
	errS.OnServerInvoke = function()
		error("boom")
	end
	badS.OnServerInvoke = function()
		return 123 :: any
	end
	local _ = missingS

	local results = {
		spawnTry(net, function()
			return errC:TryInvokeServer()
		end),
		spawnTry(net, function()
			return missingC:TryInvokeServer()
		end),
		spawnTry(net, function()
			return badC:TryInvokeServer()
		end),
	}
	c:flush()
	s:flush()
	for i, get in results do
		local r = get()
		assert(r ~= nil and r.Success == false and r.Reason == "RemoteFailed", `case {i}: RemoteFailed`)
	end
	assert(pendingClient(pair) == 0, "no pending entries after failures")
	net.advance(20)
	-- Invoke keeps returning nothing for the same failures.
	local plain
	net.task.spawn(function()
		plain = table.pack(errC:InvokeServer())
	end)
	c:flush()
	s:flush()
	assert(plain ~= nil and plain.n == 0, "InvokeServer still returns nothing on failure")
end

-- 3. Timeout, and a late reply after it is ignored.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local slowS = s:register("Slow"):Response(s.Data.NumberU8)
	local slowC = c:register("Slow"):Response(c.Data.NumberU8):SetResponseTimeout(1)
	net.flushDeferred()
	slowS.OnServerInvoke = function()
		net.task.wait(3)
		return 1
	end
	local resumed = 0
	local result
	net.task.spawn(function()
		result = slowC:TryInvokeServer()
		resumed += 1
	end)
	c:flush()
	net.advance(1.05)
	assert(result ~= nil and result.Success == false and result.Reason == "Timeout", "Timeout")
	assert(pendingClient(pair) == 0, "entry removed on timeout")
	net.advance(3)
	s:flush()
	net.flushDeferred()
	assert(resumed == 1, "late reply does not resume the caller again")

	-- Plain invoke: same timeout, nothing returned.
	local plain
	net.task.spawn(function()
		plain = table.pack(slowC:InvokeServer())
	end)
	c:flush()
	net.advance(1.05)
	assert(plain ~= nil and plain.n == 0, "InvokeServer returns nothing on timeout")
	net.advance(5)
	s:flush()
end

-- 4. Server side: success, client failure, player leaving mid-call, and an
-- already-departed player.
do
	local pair = FakeNetwork.createPair({ warn = function() end })
	local s, c, net = pair.server, pair.client, pair.net
	local askS = s:register("Ask", s.Data.NumberU8):Response(s.Data.NumberU8)
	local askC = c:register("Ask", c.Data.NumberU8):Response(c.Data.NumberU8)
	net.flushDeferred()
	askC.OnClientInvoke = function(n)
		if n == 0 then
			error("no")
		elseif n == 1 then
			net.task.wait(60)
		end
		return n * 2
	end
	local ok = spawnTry(net, function()
		return askS:TryInvokeClient(pair.player1, 3)
	end)
	local fail = spawnTry(net, function()
		return askS:TryInvokeClient(pair.player1, 0)
	end)
	s:flush()
	c:flush()
	assert(ok().Success and ok():Unpack() == 6, "TryInvokeClient success")
	assert(fail().Success == false and fail().Reason == "RemoteFailed", "TryInvokeClient remote failure")

	local left = spawnTry(net, function()
		return askS:TryInvokeClient(pair.player1, 1)
	end)
	local leftPlain
	net.task.spawn(function()
		leftPlain = table.pack(askS:InvokeClient(pair.player1, 1))
	end)
	s:flush()
	assert(pendingServer(pair, pair.player1) == 2, "two pending")
	net.removePlayer(pair.player1)
	assert(left().Success == false and left().Reason == "PlayerLeft", "PlayerLeft when the player leaves")
	assert(leftPlain ~= nil and leftPlain.n == 0, "InvokeClient still returns nothing when the player leaves")
	assert(s._runtime._pendingServerInvokes[pair.player1] == nil, "per-player map released")

	local gone = askS:TryInvokeClient(pair.player1, 3)
	assert(gone.Success == false and gone.Reason == "PlayerLeft", "PlayerLeft at once for a departed player")
	assert(s._runtime._pendingServerInvokes[pair.player1] == nil, "nothing registered for a departed player")
	expectError(function()
		askS:TryInvokeClient(nil :: any, 1)
	end, "expected a Player", "nil player raises like InvokeClient")
	net.advance(60)
end

-- 5. Wire format: TryInvoke sends the same bytes as Invoke.
do
	local function requestBytes(useTry: boolean): string
		local pair = FakeNetwork.createPair()
		local s, c, net = pair.server, pair.client, pair.net
		local fnS = s:register("Wire", s.Data.NumberU16, s.Data.String):Response(s.Data.Boolean)
		local fnC = c:register("Wire", c.Data.NumberU16, c.Data.String):Response(c.Data.Boolean)
		net.flushDeferred()
		fnS.OnServerInvoke = function()
			return true
		end
		net.task.spawn(function()
			if useTry then
				fnC:TryInvokeServer(513, "abc")
			else
				fnC:InvokeServer(513, "abc")
			end
		end)
		local before = #net.sentPackets
		c:flush()
		s:flush()
		local out = {}
		for i = before + 1, #net.sentPackets do
			out[#out + 1] = net.sentPackets[i].direction .. ":" .. buffer.tostring(net.sentPackets[i].buf)
		end
		return table.concat(out, "|")
	end
	assert(requestBytes(true) == requestBytes(false), "TryInvoke request and reply bytes match Invoke")
end

-- 6. Refused events cannot be invoked, and a pending invoke on an event that
-- is refused afterwards ends as RemoteFailed.
do
	-- Response schema mismatch, raised by :Response().
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	s:register("Mis", s.Data.NumberU8):Response(s.Data.NumberU8)
	local refused
	expectError(function()
		refused = c:register("Mis", c.Data.NumberU8)
		refused:Response(c.Data.String)
	end, "response schema mismatch for 'Mis'", "Response mismatch")
	expectError(function()
		refused:TryInvokeServer(1)
	end, "response schema mismatch for 'Mis'", "TryInvokeServer on a refused handle")
	pcall(net.flushDeferred)
	assert(pendingClient(pair) == 0, "nothing pending")

	-- Client declares Response on a plain server event; found on the deferred
	-- check, after an invoke was already sent.
	local pair2 = FakeNetwork.createPair()
	local s2, c2, net2 = pair2.server, pair2.client, pair2.net
	s2:register("Plain", s2.Data.NumberU8)
	local plainC = c2:register("Plain", c2.Data.NumberU8):Response(c2.Data.NumberU8)
	local early = spawnTry(net2, function()
		return plainC:TryInvokeServer(1)
	end)
	assert(pendingClient(pair2) == 1, "invoke pending before the check")
	expectError(function()
		net2.flushDeferred()
	end, "'Plain' is not a function on the server", "deferred refusal")
	local r = early()
	assert(r ~= nil and r.Success == false and r.Reason == "RemoteFailed", "pending invoke failed on refusal")
	assert(pendingClient(pair2) == 0, "entry removed on refusal")
	expectError(function()
		plainC:TryInvokeServer(1)
	end, "'Plain' is not a function on the server", "TryInvokeServer after refusal")
	expectError(function()
		plainC:InvokeServer(1)
	end, "'Plain' is not a function on the server", "InvokeServer after refusal")
	net2.advance(20) -- the refused invoke's timer was cancelled: nothing resumes
	c2:flush()
	s2:flush()
end

-- 7. Events without Response have no TryInvoke.
do
	local pair = FakeNetwork.createPair()
	local s, c = pair.server, pair.client
	local evS = s:register("Ev", s.Data.NumberU8)
	local evC = c:register("Ev", c.Data.NumberU8)
	assert(evS.TryInvokeClient == nil and evC.TryInvokeServer == nil, "plain events have no TryInvoke")
end

-- A reply whose caller died while it waited (its script destroyed, or the
-- thread closed) is dropped, and the calls after it in the packet still arrive.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local askS = s:register("AskDead", s.Data.NumberU8):Response(s.Data.NumberU8)
	local afterS = s:register("AfterDead", s.Data.NumberU8)
	local askC = c:register("AskDead", c.Data.NumberU8):Response(c.Data.NumberU8)
	local afterC = c:register("AfterDead", c.Data.NumberU8)
	net.flushDeferred()
	askS.OnServerInvoke = function(_, n)
		return n + 1
	end
	local got = {}
	afterC.OnClientEvent:Connect(function(n)
		got[#got + 1] = n
	end)
	local caller = coroutine.create(function()
		return askC:InvokeServer(1)
	end)
	coroutine.resume(caller)
	assert(coroutine.status(caller) == "suspended", "caller waits for the reply")
	coroutine.close(caller)
	c:flush()
	afterS:FireClient(pair.player1, 7)
	s:flush()
	assert(#got == 1 and got[1] == 7, "the call after a dead caller's reply arrives")
	assert(pendingClient(pair) == 0, "the dead caller's entry is released")
end

print("invoke_outcomes.spec: all invoke outcome tests passed")
