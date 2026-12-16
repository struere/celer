--!strict
-- Remote function tests: Response, InvokeServer, InvokeClient, timeouts, error/missing/unencodable
-- handling, cross-player and cross-event spoofing, malformed wire drop, PlayerRemoving, and early calls.

local FakeNetwork = require("../Harness/FakeNetwork")

-- Helper to capture exact multi-return count including nils.
local function packResults(...)
	return table.pack(...)
end

-- 1. InvokeServer & InvokeClient round trips (0, 1, 2, 4+ args/returns, false, optional nil, yielding, concurrent)
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net

	local pingS = s:register("PingFn"):Response()
	local pingC = c:register("PingFn"):Response()

	local addS = s:register("AddFn", s.Data.NumberI16, s.Data.NumberI16):Response(s.Data.NumberI32, s.Data.Boolean)
	local addC = c:register("AddFn", c.Data.NumberI16, c.Data.NumberI16):Response(c.Data.NumberI32, c.Data.Boolean)

	local optS = s:register("OptFn", s.Data.optional(s.Data.String)):Response(s.Data.optional(s.Data.String))
	local optC = c:register("OptFn", c.Data.optional(c.Data.String)):Response(c.Data.optional(c.Data.String))

	local fourS = s:register("FourFn", s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8)
		:Response(s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8)
	local fourC = c:register("FourFn", c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8)
		:Response(c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8)

	net.flushDeferred()

	pingS.OnServerInvoke = function() end
	addS.OnServerInvoke = function(player, a, b)
		assert(player == pair.player1)
		if a + b == 0 then
			net.task.wait(0.05) -- yielding handler
		end
		return a + b, false
	end
	optS.OnServerInvoke = function(_, msg)
		return if msg == "none" then nil else msg
	end
	fourS.OnServerInvoke = function(_, a, b, d, e)
		return e, d, b, a
	end

	-- InvokeClient handler
	addC.OnClientInvoke = function(a, b)
		return a * b, true
	end

	local gotPing, gotAdd, gotOptNil, gotOptStr, gotFour, gotYield
	net.task.spawn(function()
		gotPing = packResults(pingC:InvokeServer())
	end)
	net.task.spawn(function()
		gotAdd = packResults(addC:InvokeServer(10, -3))
	end)
	net.task.spawn(function()
		gotOptNil = packResults(optC:InvokeServer("none"))
	end)
	net.task.spawn(function()
		gotOptStr = packResults(optC:InvokeServer("hello"))
	end)
	net.task.spawn(function()
		gotFour = packResults(fourC:InvokeServer(1, 2, 3, 4))
	end)
	net.task.spawn(function()
		gotYield = packResults(addC:InvokeServer(5, -5))
	end)

	-- Flush client requests -> server handlers run -> flush server replies
	c:flush()
	s:flush()
	assert(gotPing.n == 0, "0-return InvokeServer")
	assert(gotAdd.n == 2 and gotAdd[1] == 7 and gotAdd[2] == false, "2-return InvokeServer including false")
	assert(gotOptNil.n == 1 and gotOptNil[1] == nil, "optional nil return preserves return count 1")
	assert(gotOptStr.n == 1 and gotOptStr[1] == "hello", "optional string return")
	assert(gotFour.n == 4 and gotFour[1] == 4 and gotFour[4] == 1, "4-arg/4-return InvokeServer")
	assert(gotYield == nil, "yielding handler still pending before timer")

	net.advance(0.05)
	s:flush()
	assert(gotYield ~= nil and gotYield.n == 2 and gotYield[1] == 0 and gotYield[2] == false, "yielding handler resolved")

	-- InvokeClient round trip
	local clientRes
	net.task.spawn(function()
		clientRes = packResults(addS:InvokeClient(pair.player1, 6, 7))
	end)
	s:flush()
	c:flush()
	assert(clientRes ~= nil and clientRes.n == 2 and clientRes[1] == 42 and clientRes[2] == true, "InvokeClient round trip")
end

-- 2. Callback error, missing callback, and unencodable return value return nothing & keep queue clean
do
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
	local s, c, net = pair.server, pair.client, pair.net

	local errS = s:register("ErrFn"):Response(s.Data.String)
	local errC = c:register("ErrFn"):Response(c.Data.String)
	local missS = s:register("MissFn"):Response(s.Data.Boolean)
	local missC = c:register("MissFn"):Response(c.Data.Boolean)
	local badRetS = s:register("BadRetFn"):Response(s.Data.String)
	local badRetC = c:register("BadRetFn"):Response(c.Data.String)
	local okS = s:register("OkFn"):Response(s.Data.NumberU8)
	local okC = c:register("OkFn"):Response(c.Data.NumberU8)
	net.flushDeferred()

	errS.OnServerInvoke = function()
		error("boom in handler")
	end
	-- missS.OnServerInvoke intentionally nil
	badRetS.OnServerInvoke = function()
		return 12345 :: any -- not a string -> unencodable!
	end
	okS.OnServerInvoke = function()
		return 77
	end

	local rErr, rMiss, rBadRet, rOk
	net.task.spawn(function() rErr = packResults(errC:InvokeServer()) end)
	net.task.spawn(function() rMiss = packResults(missC:InvokeServer()) end)
	net.task.spawn(function() rBadRet = packResults(badRetC:InvokeServer()) end)
	net.task.spawn(function() rOk = packResults(okC:InvokeServer()) end)

	c:flush()
	s:flush()

	assert(rErr ~= nil and rErr.n == 0, "callback error returns nothing")
	assert(rMiss ~= nil and rMiss.n == 0, "missing callback returns nothing")
	assert(rBadRet ~= nil and rBadRet.n == 0, "unencodable return value returns nothing")
	assert(rOk ~= nil and rOk.n == 1 and rOk[1] == 77, "queue remained uncorrupted after unencodable reply")
	assert(#warnings == 2, `expected 2 warnings (handler + bad reply), got {#warnings}`)
	assert(string.find(warnings[1], "ErrFn", 1, true) ~= nil and string.find(warnings[1], "boom in handler", 1, true) ~= nil, "handler error warned with event and message")
	assert(string.find(warnings[2], "BadRetFn", 1, true) ~= nil and string.find(warnings[2], "expected string", 1, true) ~= nil, "unencodable reply warned with event and codec error")
end

-- 3. Timeouts via SetResponseTimeout and ignoring late replies cleanly
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net

	local slowS = s:register("SlowFn", s.Data.NumberU8):Response(s.Data.NumberU8)
	local slowC = c:register("SlowFn", c.Data.NumberU8):Response(c.Data.NumberU8):SetResponseTimeout(0.5)
	net.flushDeferred()

	slowS.OnServerInvoke = function(_, x)
		if x == 10 then
			net.task.wait(2.0)
		end
		return x + 1
	end

	local timedOutRes
	net.task.spawn(function()
		timedOutRes = packResults(slowC:InvokeServer(10))
	end)
	c:flush()

	net.advance(0.51)
	assert(timedOutRes ~= nil and timedOutRes.n == 0, "InvokeServer returned nothing on timeout")

	-- Finish the slow handler so its late reply sits in the same server packet as a fresh invoke.
	net.advance(1.5)
	local freshRes
	net.task.spawn(function()
		freshRes = packResults(slowC:InvokeServer(20))
	end)
	c:flush()
	s:flush()
	assert(freshRes ~= nil and freshRes.n == 1 and freshRes[1] == 21, "late reply ignored cleanly and fresh invoke succeeds")
end

-- 4. PlayerRemoving unblocks pending InvokeClient with nothing; InvokeClient on departed player returns nothing
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net

	local askS = s:register("AskLeave", s.Data.String):Response(s.Data.Boolean)
	local askC = c:register("AskLeave", c.Data.String):Response(c.Data.Boolean)
	net.flushDeferred()

	askC.OnClientInvoke = function()
		net.task.wait(5)
		return true
	end

	local pendingRes
	net.task.spawn(function()
		pendingRes = packResults(askS:InvokeClient(pair.player1, "still there?"))
	end)
	s:flush()
	assert(pendingRes == nil, "InvokeClient is yielded pending client reply")

	net.removePlayer(pair.player1)
	assert(pendingRes ~= nil and pendingRes.n == 0, "PlayerRemoving unblocks InvokeClient with nothing")

	local afterLeaveRes
	net.task.spawn(function()
		afterLeaveRes = packResults(askS:InvokeClient(pair.player1, "gone"))
	end)
	assert(afterLeaveRes ~= nil and afterLeaveRes.n == 0, "InvokeClient on removed player returns nothing immediately")
end

-- 5. Cross-player spoofing & cross-event spoofing blocked
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local p1 = pair.player1
	local p2 = net.addPlayer("Attacker", false)

	local fnAS = s:register("FnA"):Response(s.Data.String)
	local fnAC = c:register("FnA"):Response(c.Data.String)
	local fnBS = s:register("FnB"):Response(s.Data.String)
	local _fnBC = c:register("FnB"):Response(c.Data.String)
	net.flushDeferred()

	fnAC.OnClientInvoke = function()
		net.task.wait(1.0)
		return "legit_from_p1"
	end

	local serverGot
	net.task.spawn(function()
		serverGot = packResults(fnAS:InvokeClient(p1))
	end)
	s:flush()

	-- Inspect sent S2C request packet to steal exact reqId
	local lastPkt = net.sentPackets[#net.sentPackets]
	assert(lastPkt.direction == "S2C", "expected S2C request packet")
	local sentEventId = buffer.readu8(lastPkt.buf, 2)
	local reqId = bit32.band(buffer.readu16(lastPkt.buf, 3), 0x7FFF)
	assert(sentEventId == fnAS._id, "request eventId matches FnA")

	-- Attacker p2 sends forged reply for p1's reqId on FnA
	local spoofP1 = buffer.create(12)
	buffer.writeu16(spoofP1, 0, 1)
	buffer.writeu8(spoofP1, 2, fnAS._id)
	buffer.writeu16(spoofP1, 3, bit32.bor(reqId, 0x8000))
	buffer.writeu8(spoofP1, 5, 5)
	buffer.writestring(spoofP1, 6, "spoof")
	net.sendRawToServer(p2, false, spoofP1, nil)
	assert(serverGot == nil, "attacker p2 cannot resolve p1's InvokeClient")

	-- Even p1 sending a forged reply with wrong eventId (FnB instead of FnA) must be ignored!
	local spoofEv = buffer.create(12)
	buffer.writeu16(spoofEv, 0, 1)
	buffer.writeu8(spoofEv, 2, fnBS._id)
	buffer.writeu16(spoofEv, 3, bit32.bor(reqId, 0x8000))
	buffer.writeu8(spoofEv, 5, 5)
	buffer.writestring(spoofEv, 6, "wrong")
	net.sendRawToServer(p1, false, spoofEv, nil)
	assert(serverGot == nil, "wrong eventId reply must be ignored")

	-- Real reply from p1 resolves cleanly
	net.advance(1.0)
	c:flush()
	assert(serverGot ~= nil and serverGot.n == 1 and serverGot[1] == "legit_from_p1", "legitimate p1 reply resolves")
end

-- 6. Malformed/truncated/channel-mismatched raw packets silently dropped without throwing
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local relEv = s:register("RelOnly", s.Data.NumberU8)
	local _relEvC = c:register("RelOnly", c.Data.NumberU8)
	local fnEv = s:register("FnDrop", s.Data.NumberU8):Response(s.Data.NumberU8)
	local _fnEvC = c:register("FnDrop", c.Data.NumberU8):Response(c.Data.NumberU8)
	net.flushDeferred()

	-- Truncated packet header (missing payload)
	local trunc = buffer.create(3)
	buffer.writeu16(trunc, 0, 1)
	buffer.writeu8(trunc, 2, relEv._id)
	net.sendRawToServer(pair.player1, false, trunc, nil)

	-- Truncated function header (only 1 byte after eventId)
	local truncFn = buffer.create(4)
	buffer.writeu16(truncFn, 0, 1)
	buffer.writeu8(truncFn, 2, fnEv._id)
	buffer.writeu8(truncFn, 3, 1)
	net.sendRawToServer(pair.player1, false, truncFn, nil)

	-- Channel mismatch (reliable event sent on unreliable remote)
	local wrongChan = buffer.create(5)
	buffer.writeu16(wrongChan, 0, 1)
	buffer.writeu8(wrongChan, 2, relEv._id)
	buffer.writeu8(wrongChan, 3, 1)
	buffer.writeu8(wrongChan, 4, 42)
	net.sendRawToServer(pair.player1, true, wrongChan, nil)

	-- Failure sentinel on unreliable channel
	local badSent = buffer.create(5)
	buffer.writeu16(badSent, 0, 1)
	buffer.writeu8(badSent, 2, 0)
	buffer.writeu16(badSent, 3, 0x8001)
	net.sendRawToServer(pair.player1, true, badSent, nil)
end

-- 7. Schema mismatch on Response and Unreliable+Response error
do
	local pair = FakeNetwork.createPair()
	local s, c = pair.server, pair.client
	s:register("RespCheck", s.Data.NumberU8):Response(s.Data.Boolean)
	local okMismatch, errMismatch = pcall(function()
		c:register("RespCheck", c.Data.NumberU8):Response(c.Data.String)
	end)
	assert(not okMismatch and string.find(tostring(errMismatch), "response schema mismatch") ~= nil,
		"client rejects mismatched Response schema")

	local okUnrel = pcall(function()
		s:register("UnrelFn"):Unreliable():Response(s.Data.Boolean)
	end)
	assert(not okUnrel, "Unreliable event cannot become Response function")

	local okUnrel2 = pcall(function()
		s:register("FnUnrel"):Response(s.Data.Boolean):Unreliable()
	end)
	assert(not okUnrel2, "Response function cannot become Unreliable")
end

-- 8. Early InvokeClient arriving before client registers function
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net

	local earlyFnS = s:register("EarlyFn", s.Data.String):Response(s.Data.String)
	local serverAnswer
	net.task.spawn(function()
		serverAnswer = packResults(earlyFnS:InvokeClient(pair.player1, "ping"))
	end)
	s:flush()
	assert(serverAnswer == nil, "early InvokeClient waiting on client registration")

	local earlyFnC = c:register("EarlyFn", c.Data.String):Response(c.Data.String)
	earlyFnC.OnClientInvoke = function(text)
		return text .. ":pong"
	end
	net.flushDeferred()
	c:flush()
	assert(serverAnswer ~= nil and serverAnswer.n == 1 and serverAnswer[1] == "ping:pong",
		"early InvokeClient drained and returned reply to server")
end

-- 9. SetResponseTimeout rejects NaN and math.huge
do
	local pair = FakeNetwork.createPair()
	local fn = pair.server:register("TimeoutCheck", pair.server.Data.NumberU8):Response(pair.server.Data.NumberU8)
	assert(not pcall(function() fn:SetResponseTimeout(0 / 0) end), "NaN SetResponseTimeout rejected")
	assert(not pcall(function() fn:SetResponseTimeout(math.huge) end), "infinite SetResponseTimeout rejected")
end

print("functions.spec: all function invoke tests passed")
