--!strict
-- Features that are each covered on their own, used together: registration
-- timeouts with early calls and refusals, invoke replies racing timeouts and
-- departures, and listeners that yield, disconnect or raise around values
-- Celer reuses. Every outcome is recorded by the callback and asserted outside
-- it: Celer catches and warns about listener errors, so an assert inside one
-- could never fail this spec.

local FakeNetwork = require("../Harness/FakeNetwork")

local function quiet(): (any, { string })
	local warnings = {}
	return FakeNetwork.createPair({
		warn = function(...: any)
			warnings[#warnings + 1] = tostring((...))
		end,
	}),
		warnings
end

local function idListeners(net: any, name: string): number
	local reliable = net.getRemotes()
	return reliable:GetAttributeChangedSignal("I_" .. name):count()
end

local function count(map: any): number
	local n = 0
	for _ in map or {} do
		n += 1
	end
	return n
end

local function eq(got: any, want: any, label: string)
	assert(got == want, `{label}: expected {tostring(want)}, got {tostring(got)}`)
end

-- Runs `fn` on its own thread and keeps what came of it. `finished` counts, so
-- a second completion shows.
local function attempt(net: any, fn: () -> ...any): any
	local record: any = { finished = 0 }
	record.thread = coroutine.create(function()
		local out = table.pack(pcall(fn))
		record.finished += 1
		record.ok = out[1]
		record.err = if out[1] then nil else tostring(out[2])
		record.n = out.n - 1
		record.values = { select(2, table.unpack(out, 1, out.n)) }
	end)
	net.task.spawn(record.thread)
	return record
end

local function failedWith(record: any, text: string, label: string)
	assert(record.finished == 1 and record.ok == false, `{label}: expected one error`)
	assert(string.find(record.err, text, 1, true), `{label}: "{record.err}" should mention "{text}"`)
end

-- Registration ----------------------------------------------------------------

-- 1. The server registers only after the client gave up once. What it sends
-- before the retry is held and delivered once, in order; what arrives once the
-- event is registered but has no listener is discarded, as documented.
do
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	c.Config.ClientRegisterTimeout = 2
	local first = attempt(net, function()
		return c:register("Late", c.Data.NumberU8)
	end)
	net.advance(2)
	failedWith(first, "timed out", "first attempt")

	local lateS = s:register("Late", s.Data.NumberU8)
	for i = 1, 3 do
		lateS:FireClient(pair.player1, i)
		s:flush()
	end
	local got = {}
	local second = attempt(net, function()
		local ev = c:register("Late", c.Data.NumberU8)
		ev.OnClientEvent:Connect(function(n)
			got[#got + 1] = n
		end)
		return ev
	end)
	assert(second.ok, second.err)
	eq(#got, 0, "held calls wait for the deferred drain, so Connect can follow register")
	net.flushDeferred()
	eq(table.concat(got, ","), "1,2,3", "held calls, once each and in order")
	lateS:FireClient(pair.player1, 4)
	s:flush()
	eq(table.concat(got, ","), "1,2,3,4", "one listener: later calls arrive once")
	eq(first.finished, 1, "the first attempt does not complete again")
	eq(idListeners(net, "Late"), 0, "no listener left on the id")
	net.advance(30)
	eq(net.armedTimers(), 0, "no timer left")
	eq(#c._runtime._earlyReliable, 0, "nothing held")

	-- The same, with the listener connected after a yield: the calls are gone.
	c.Config.ClientRegisterTimeout = nil
	local slowS = s:register("SlowConnect", s.Data.NumberU8)
	slowS:FireClient(pair.player1, 1)
	s:flush()
	local slowGot = {}
	attempt(net, function()
		local ev = c:register("SlowConnect", c.Data.NumberU8)
		net.task.wait(0.1)
		ev.OnClientEvent:Connect(function(n)
			slowGot[#slowGot + 1] = n
		end)
	end)
	net.flushDeferred()
	net.advance(0.2)
	slowS:FireClient(pair.player1, 2)
	s:flush()
	eq(table.concat(slowGot, ","), "2", "a call drained before Connect is discarded")
end

-- 2. The id arrives in the same instant as the deadline, on either side of it:
-- the attempt settles once, and a retry is possible only after it failed.
for _, idFirst in { true, false } do
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	c.Config.ClientRegisterTimeout = 1
	if idFirst then
		net.task.delay(1, function()
			s:register("Edge", s.Data.NumberU8)
		end)
	end
	local record = attempt(net, function()
		return c:register("Edge", c.Data.NumberU8)
	end)
	if not idFirst then
		net.task.delay(1, function()
			s:register("Edge", s.Data.NumberU8)
		end)
	end
	net.advance(1)
	eq(record.finished, 1, "settled once")
	eq(record.ok, idFirst, "whichever came first decides")
	net.advance(5)
	eq(record.finished, 1, "and stays settled")
	eq(idListeners(net, "Edge"), 0, "no listener left")
	eq(net.armedTimers(), 0, "no timer left")
	local retry = attempt(net, function()
		return c:register("Edge", c.Data.NumberU8)
	end)
	if idFirst then
		failedWith(retry, "already registered", "retry after success")
	else
		assert(retry.ok, retry.err)
	end
end

-- 3. The retry finds another schema on the server. It is refused, the calls
-- held for it are dropped with the rest of their packet (their length is
-- unknown without the schema), later packets flow at once, and registering
-- once more with the right schema works.
do
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	c.Config.ClientRegisterTimeout = 1
	local okS = s:register("Fine", s.Data.NumberU8)
	local fine = {}
	c:register("Fine", c.Data.NumberU8).OnClientEvent:Connect(function(n)
		fine[#fine + 1] = n
	end)
	net.flushDeferred()
	local first = attempt(net, function()
		return c:register("Changed", c.Data.NumberU8)
	end)
	net.advance(1)
	failedWith(first, "timed out", "first attempt")

	local changedS = s:register("Changed", s.Data.NumberU16)
	okS:FireClient(pair.player1, 1)
	changedS:FireClient(pair.player1, 500)
	okS:FireClient(pair.player1, 2) -- same packet, behind the refused call
	s:flush()
	okS:FireClient(pair.player1, 3) -- a packet of its own
	s:flush()
	eq(table.concat(fine, ","), "1", "everything behind the unregistered event is held")

	local second = attempt(net, function()
		return c:register("Changed", c.Data.NumberU8)
	end)
	failedWith(second, "schema mismatch for event 'Changed'", "refused")
	net.flushDeferred()
	eq(table.concat(fine, ","), "1,3", "the refused call takes the rest of its packet with it, not later packets")
	okS:FireClient(pair.player1, 4)
	s:flush()
	eq(table.concat(fine, ","), "1,3,4", "and holds nothing up")

	local got = {}
	local third = attempt(net, function()
		c:register("Changed", c.Data.NumberU16).OnClientEvent:Connect(function(n)
			got[#got + 1] = n
		end)
	end)
	assert(third.ok, third.err)
	net.flushDeferred()
	changedS:FireClient(pair.player1, 501)
	s:flush()
	eq(table.concat(got, ","), "501", "registered with the right schema: no replay of the dropped call")
	eq(idListeners(net, "Changed"), 0, "no listener left")
	net.advance(20)
	eq(net.armedTimers(), 0, "no timer left")
end

-- 4. A registration whose thread was cancelled while it waited (the only way to
-- give up without ClientRegisterTimeout) does not keep the name.
for _, timeout in { false, 5 } :: { any } do
	local label = if timeout then "bounded wait" else "unbounded wait"
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	c.Config.ClientRegisterTimeout = timeout or nil
	local abandoned = attempt(net, function()
		return c:register("Gone", c.Data.NumberU8)
	end)
	local busy = attempt(net, function()
		return c:register("Gone", c.Data.NumberU8)
	end)
	failedWith(busy, "already registered", `{label}: a live wait keeps its name`)
	net.task.cancel(abandoned.thread)

	local got = {}
	local retry = attempt(net, function()
		local ev = c:register("Gone", c.Data.NumberU8)
		ev.OnClientEvent:Connect(function(n)
			got[#got + 1] = n
		end)
		return ev
	end)
	eq(retry.finished, 0, `{label}: the retry waits; {retry.err}`)
	net.advance(1)
	local goneS = s:register("Gone", s.Data.NumberU8)
	assert(retry.finished == 1 and retry.ok, `{label}: {retry.err}`)
	net.flushDeferred()
	goneS:FireClient(pair.player1, 9)
	s:flush()
	eq(table.concat(got, ","), "9", `{label}: the retried event receives each call once`)
	eq(abandoned.finished, 0, `{label}: the cancelled attempt never completes`)
	eq(idListeners(net, "Gone"), 0, `{label}: no listener left`)
	eq(net.armedTimers(), 0, `{label}: no timer left`)
	failedWith(
		attempt(net, function()
			return c:register("Gone", c.Data.NumberU8)
		end),
		"already registered",
		`{label}: a finished registration keeps its name`
	)
end

-- 5. The client is already waiting when the server registers. With Immediate
-- signals it resumes on the id, before the server's chained modifier has
-- arrived (observed in Studio), so the modifiers are compared a step later.
do
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	local got = {}
	local record = attempt(net, function()
		local ev = c:register("LateLoose", c.Data.NumberU8):Unreliable()
		ev.OnClientEvent:Connect(function(n)
			got[#got + 1] = n
		end)
		return ev
	end)
	local looseS = s:register("LateLoose", s.Data.NumberU8):Unreliable()
	looseS:FireClient(pair.player1, 1) -- arrives before the deferred check
	s:flush()
	net.flushDeferred()
	assert(record.ok, record.err)
	looseS:FireClient(pair.player1, 2)
	s:flush()
	eq(table.concat(got, ","), "1,2", "the unreliable event works")
	local fromClient = {}
	looseS.OnServerEvent:Connect(function(_, n)
		fromClient[#fromClient + 1] = n
	end)
	record.values[1]:FireServer(3)
	c:flush()
	eq(table.concat(fromClient, ","), "3", "in both directions")
	eq(net.sentPackets[#net.sentPackets].channel, "Unreliable", "on the unreliable remote")

	-- A modifier the server never adds is still refused, by the same check.
	local extra = attempt(net, function()
		return c:register("LatePlain", c.Data.NumberU8):Unreliable()
	end)
	s:register("LatePlain", s.Data.NumberU8)
	local ok, err = pcall(net.flushDeferred)
	assert(not ok and string.find(tostring(err), "'LatePlain' is not marked Unreliable on the server", 1, true), `refused: {err}`)
	failedWith(
		attempt(net, function()
			extra.values[1]:FireServer(1)
		end),
		"'LatePlain' is not marked Unreliable on the server",
		"the refused handle"
	)

	-- Once the id was there before register, the call itself raises, as before.
	s:register("Plain", s.Data.NumberU8)
	failedWith(
		attempt(net, function()
			return c:register("Plain", c.Data.NumberU8):Unreliable()
		end),
		"'Plain' is not marked Unreliable on the server",
		"known id"
	)
	-- And so does one chained long after a wait.
	local tardy = attempt(net, function()
		return c:register("Tardy", c.Data.NumberU8)
	end)
	s:register("Tardy", s.Data.NumberU8)
	net.flushDeferred()
	failedWith(
		attempt(net, function()
			return tardy.values[1]:Unreliable()
		end),
		"'Tardy' is not marked Unreliable on the server",
		"a modifier added after the check"
	)
end

-- 6. A call for an event the client has not registered holds the reliable calls
-- behind it, invoke replies included. Registering it in time releases them.
do
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	local lateS = s:register("Unknown", s.Data.NumberU8)
	local askS = s:register("Ask", s.Data.NumberU8):Response(s.Data.NumberU8)
	local askC = c:register("Ask", c.Data.NumberU8):Response(c.Data.NumberU8):SetResponseTimeout(4)
	net.flushDeferred()
	askS.OnServerInvoke = function(_, n)
		return n * 2
	end
	lateS:FireClient(pair.player1, 1)
	s:flush()
	local slow = attempt(net, function()
		return askC:TryInvokeServer(4)
	end)
	c:flush()
	s:flush()
	net.advance(4)
	eq(slow.finished, 1, "the held reply is too late")
	eq(slow.values[1].Reason, "Timeout", "and the invoke says so")

	local second = attempt(net, function()
		return askC:TryInvokeServer(5)
	end)
	c:flush()
	s:flush()
	net.advance(1)
	eq(second.finished, 0, "the second reply is held too")
	c:register("Unknown", c.Data.NumberU8)
	net.flushDeferred()
	eq(second.finished, 1, "both replies drain")
	eq(second.values[1]:Unpack(), 10, "and the late one is not taken for the second")
	eq(slow.finished, 1, "nor does it resume the first caller again")
	eq(count(c._runtime._pendingClientInvokes), 0, "nothing pending")
	net.advance(20)
	eq(net.armedTimers(), 0, "no timer left")
end

-- 7. The server invokes a function the client registers late. The request it
-- gave up on still runs the handler, but its reply must not answer the next.
do
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	local fnS = s:register("LateFn", s.Data.NumberU8):Response(s.Data.NumberU8):SetResponseTimeout(1)
	local first = attempt(net, function()
		return fnS:TryInvokeClient(pair.player1, 10)
	end)
	s:flush()
	net.advance(1)
	eq(first.values[1].Reason, "Timeout", "no client function yet")
	local second = attempt(net, function()
		return fnS:TryInvokeClient(pair.player1, 20)
	end)
	s:flush()
	local ran = {}
	local fnC = c:register("LateFn", c.Data.NumberU8):Response(c.Data.NumberU8)
	fnC.OnClientInvoke = function(n)
		ran[#ran + 1] = n
		return n + 1
	end
	net.flushDeferred()
	c:flush()
	eq(table.concat(ran, ","), "10,20", "both held requests run, in order")
	eq(second.finished, 1, "the second is answered once")
	eq(second.values[1]:Unpack(), 21, "with its own result")
	eq(first.finished, 1, "the first stays timed out")
	eq(count(s._runtime._pendingServerInvokes[pair.player1]), 0, "nothing pending")

	-- A handler set only after a yield misses the held request: it fails at once
	-- instead of waiting for its timeout.
	local tardyS = s:register("TardyFn"):Response(s.Data.NumberU8)
	local tardy = attempt(net, function()
		return tardyS:TryInvokeClient(pair.player1)
	end)
	s:flush()
	attempt(net, function()
		local fn = c:register("TardyFn"):Response(c.Data.NumberU8)
		net.task.wait(0.1)
		fn.OnClientInvoke = function()
			return 1
		end
	end)
	net.flushDeferred()
	c:flush()
	eq(tardy.values[1].Reason, "RemoteFailed", "no handler when the request drained")
	net.advance(20)
	eq(tardy.finished, 1, "and only that once")
	eq(net.armedTimers(), 0, "no timer left")
end

-- Invokes ---------------------------------------------------------------------

-- Server-to-client invokes with replies written by hand, so that they can be
-- timed and attributed to any player. Every player's first request id is 1.
local SUCCESS = 0x8000

local function reply(net: any, player: any, eventId: number, reqId: number, payload: string)
	local buf = buffer.create(5 + #payload)
	buffer.writeu16(buf, 0, 1)
	buffer.writeu8(buf, 2, eventId)
	buffer.writeu16(buf, 3, bit32.bor(reqId, SUCCESS))
	buffer.writestring(buf, 5, payload)
	net.sendRawToServer(player, false, buf, nil)
end

-- 8. A reply against a timeout and against a departure, in both orders, for two
-- players whose requests have the same id.
do
	local OUTCOMES = {
		{ "reply", "timeout", "Success" },
		{ "timeout", "reply", "Timeout" },
		{ "reply", "leave", "Success" },
		{ "leave", "reply", "PlayerLeft" },
		{ "timeout", "leave", "Timeout" },
		{ "leave", "timeout", "PlayerLeft" },
	}
	for _, case in OUTCOMES do
		local label = `{case[1]} then {case[2]}`
		local pair = quiet()
		local s, net = pair.server, pair.net
		local a = net.addPlayer("A", false)
		local b = net.addPlayer("B", false)
		local fn = s:register("Race"):Response(s.Data.NumberU8):SetResponseTimeout(5)
		local forA = attempt(net, function()
			return fn:TryInvokeClient(a)
		end)
		net.advance(1) -- B's deadline is later, so A's timeout leaves it alone
		local forB = attempt(net, function()
			return fn:TryInvokeClient(b)
		end)
		s:flush()
		for step = 1, 2 do
			if case[step] == "reply" then
				reply(net, a, fn._id, 1, "\x07")
			elseif case[step] == "leave" then
				net.removePlayer(a)
			else
				net.advance(4)
			end
			eq(forA.finished, 1, `{label}: A finishes on the first of the two`)
		end
		local result = forA.values[1]
		eq(if result.Success then "Success" else result.Reason, case[3], label)
		if result.Success then
			eq(result:Unpack(), 7, `{label}: A's value`)
		end
		eq(forB.finished, 0, `{label}: B, with the same request id, is untouched`)
		eq(count(s._runtime._pendingServerInvokes[a]), 0, `{label}: nothing pending for A`)
		reply(net, b, fn._id, 1, "\x09")
		eq(forB.finished, 1, `{label}: B answered once`)
		eq(forB.values[1]:Unpack(), 9, `{label}: B's own value`)
		reply(net, b, fn._id, 1, "\x0A")
		eq(forB.finished, 1, `{label}: a repeated reply is ignored`)
		eq(count(s._runtime._pendingServerInvokes[b]), 0, `{label}: nothing pending for B`)
		eq(net.armedTimers(), 0, `{label}: no timer left`)
	end
end

-- 9. A late reply in the same packet as the answer to a second, pending request
-- completes neither twice, and keeps the number of results: none, or nils at
-- the end.
do
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	local D, E = s.Data, c.Data
	local shapes: { any } = {
		{ "Empty", 0, {}, {} },
		{ "OneNil", 1, { D.optional(D.NumberU8) }, { E.optional(E.NumberU8) } },
		{ "TrailingNils", 3, { D.NumberU8, D.optional(D.String), D.optional(D.String) }, { E.NumberU8, E.optional(E.String), E.optional(E.String) } },
		{
			"FiveWithNils",
			5,
			{ D.NumberU8, D.optional(D.String), D.Boolean, D.optional(D.String), D.optional(D.String) },
			{ E.NumberU8, E.optional(E.String), E.Boolean, E.optional(E.String), E.optional(E.String) },
		},
	}
	for _, shape in shapes do
		local name, size = shape[1], shape[2]
		local fnS = s:register(name, D.NumberU8):Response(table.unpack(shape[3]))
		local fnC = c:register(name, E.NumberU8):Response(table.unpack(shape[4])):SetResponseTimeout(1)
		net.flushDeferred()
		fnS.OnServerInvoke = function(_, n): ...any
			if n == 1 then
				net.task.wait(1.5)
			end
			if size == 5 then
				return n, nil, false, nil, nil
			elseif size == 3 then
				return n, nil, nil
			end
			return nil
		end
		for _, method in { "TryInvokeServer", "InvokeServer" } do
			local late = attempt(net, function()
				return fnC[method](fnC, 1)
			end)
			c:flush()
			net.advance(1)
			eq(late.finished, 1, `{name} {method}: timed out`)
			local second = attempt(net, function()
				return fnC[method](fnC, 2)
			end)
			c:flush()
			net.advance(0.5) -- the first handler returns; both replies share a packet
			eq(second.finished, 0, `{name} {method}: the second is still pending`)
			s:flush()
			eq(second.finished, 1, `{name} {method}: answered once`)
			eq(late.finished, 1, `{name} {method}: the late reply resumes nobody`)
			local values
			if method == "TryInvokeServer" then
				eq(late.values[1].Reason, "Timeout", `{name}: reason`)
				eq(second.values[1].Success, true, `{name}: an empty or nil success is a success`)
				eq(second.values[1].Count, size, `{name}: Count`)
				values = table.pack(second.values[1]:Unpack())
			else
				eq(late.n, 0, `{name}: a timed-out invoke returns nothing`)
				values = table.pack(table.unpack(second.values, 1, second.n))
			end
			eq(values.n, size, `{name} {method}: result count, nils included`)
			if size >= 3 then
				eq(values[1], 2, `{name} {method}: the second request's own value`)
			end
			if size == 5 then
				eq(values[3], false, `{name} {method}: false among nils`)
			end
			eq(count(c._runtime._pendingClientInvokes), 0, `{name} {method}: nothing pending`)
		end
	end
	net.advance(20)
	eq(net.armedTimers(), 0, "no timer left")
end

-- 10. Seeded histories of two players' requests, replies (good, repeated,
-- misattributed), timeouts and departures against a plain model of what each
-- request must end as.
for seed = 1, 60 do
	math.randomseed(seed)
	local pair = quiet()
	local s, net = pair.server, pair.net
	local players = { net.addPlayer("A", false), net.addPlayer("B", false) }
	local fns = {
		s:register("One"):Response(s.Data.NumberU8):SetResponseTimeout(3),
		s:register("Two"):Response(s.Data.NumberU8):SetResponseTimeout(3),
	}
	local requests: { any } = {}
	local sent = { 0, 0 }
	local gone = { false, false }
	local now = 0
	for step = 1, 80 do
		local which = math.random(1, 2)
		local roll = math.random(1, 100)
		if roll <= 35 then
			local fn = fns[math.random(1, 2)]
			if not gone[which] then
				sent[which] += 1
			end
			requests[#requests + 1] = {
				who = which,
				id = sent[which],
				fn = fn,
				deadline = now + 3,
				want = if gone[which] then "PlayerLeft" else nil,
				got = attempt(net, function()
					return fn:TryInvokeClient(players[which])
				end),
			}
		elseif roll <= 75 and #requests > 0 then
			-- Usually the right player and event for some request, old ones too.
			local request = requests[math.random(1, #requests)]
			local from = if math.random(1, 5) == 1 then which else request.who
			local fn = if math.random(1, 5) == 1 then fns[math.random(1, 2)] else request.fn
			local value = math.random(0, 255)
			reply(net, players[from], fn._id, request.id, string.char(value))
			for _, other in requests do
				if other.want == nil and other.who == from and other.id == request.id and other.fn == fn and not gone[from] then
					other.want = value
				end
			end
		elseif roll <= 97 then
			local dt = math.random(1, 8) / 4
			now += dt
			net.advance(dt)
			for _, request in requests do
				if request.want == nil and request.deadline <= now then
					request.want = "Timeout"
				end
			end
		elseif not gone[which] then
			gone[which] = true
			net.removePlayer(players[which])
			for _, request in requests do
				if request.want == nil and request.who == which then
					request.want = "PlayerLeft"
				end
			end
		end
		for i, request in requests do
			local label = `seed {seed} step {step} request {i}`
			eq(request.got.finished, if request.want == nil then 0 else 1, `{label}: completions`)
			if request.want ~= nil then
				local result = request.got.values[1]
				eq(if result.Success then result:Unpack() else result.Reason, request.want, label)
			end
		end
	end
	net.advance(10)
	for i = 1, 2 do
		eq(count(s._runtime._pendingServerInvokes[players[i]]), 0, `seed {seed}: nothing pending`)
	end
	eq(net.armedTimers(), 0, `seed {seed}: no timer left`)
end

-- Delivery --------------------------------------------------------------------

-- 11. How long a received value stays as it was, for a listener that yields
-- while later calls arrive. Plain tables, columns and views are the listener's
-- own; `Data.refilled` tables are overwritten by the next call, so what was
-- read before the yield is right and what is read after it is not its own.
do
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	local function row(D: any)
		return { id = D.NumberU8 }
	end
	local kinds: { any } = {
		{ "Plain", { row(s.Data) }, { row(c.Data) }, function(v)
			return v[1].id
		end },
		{ "Columns", s.Data.columns(row(s.Data)), c.Data.columns(row(c.Data)), function(v)
			return v.id[1]
		end },
		{ "View", { row(s.Data) }, c.Data.view(row(c.Data)), function(v)
			return v:get(1, "id")
		end },
		{ "Refilled", { row(s.Data) }, c.Data.refilled({ row(c.Data) }), function(v)
			return v[1].id
		end },
	}
	for _, kind in kinds do
		local name, read = kind[1], kind[4]
		local evS = s:register(name, kind[2])
		local evC = c:register(name, kind[3])
		net.flushDeferred()
		local before, after, other = {}, {}, {}
		evC.OnClientEvent:Connect(function(value)
			local n = read(value)
			before[#before + 1] = n
			net.task.wait(1)
			after[#after + 1] = read(value)
		end)
		evC.OnClientEvent:Connect(function(value)
			other[#other + 1] = read(value)
		end)
		for i = 1, 3 do
			evS:FireClient(pair.player1, if name == "Columns" then { id = { i } } else { { id = i } })
			if i == 2 then
				s:flush() -- two calls in one packet, the third in another
			end
		end
		s:flush()
		eq(table.concat(before, ","), "1,2,3", `{name}: each call's value on entry`)
		eq(table.concat(other, ","), "1,2,3", `{name}: a listener that yields does not disturb the next`)
		net.advance(1)
		eq(table.concat(after, ","), if name == "Refilled" then "3,3,3" else "1,2,3", `{name}: after the yield`)
	end
end

-- 12. Packets delivered later, with listeners that yield then raise, disconnect
-- themselves or each other, or replace themselves. Later calls reach exactly
-- the listeners still connected.
do
	local warnings = {}
	local pair = FakeNetwork.createPair({
		deferPackets = true,
		warn = function(...: any)
			warnings[#warnings + 1] = tostring((...))
		end,
	})
	local s, c, net = pair.server, pair.client, pair.net
	local evS = s:register("Ev", s.Data.NumberU8)
	local evC = c:register("Ev", c.Data.NumberU8)
	net.flushDeferred()
	local log = {}
	local second: any
	evC.OnClientEvent:Connect(function(n)
		log[#log + 1] = `raise:{n}`
		if n == 1 then
			second:Disconnect()
			net.task.wait(1)
			error("after the yield")
		elseif n == 2 then
			error("before any yield")
		end
	end)
	second = evC.OnClientEvent:Connect(function(n)
		log[#log + 1] = `second:{n}`
	end)
	local once = 0
	evC.OnClientEvent:Once(function(n)
		once += 1
		log[#log + 1] = `once:{n}`
		evC.OnClientEvent:Connect(function(m)
			log[#log + 1] = `new:{m}`
		end)
		net.task.wait(0.5)
		once += 10
	end)
	evS:FireClient(pair.player1, 1)
	evS:FireClient(pair.player1, 2)
	s:flush()
	evS:FireClient(pair.player1, 3)
	s:flush()
	eq(#log, 0, "nothing runs before delivery")
	net.flushDeferred()
	eq(table.concat(log, " "), "raise:1 once:1 raise:2 new:2 raise:3 new:3", "listeners run per call")
	eq(#warnings, 1, "the error before a yield is warned")
	net.advance(2)
	eq(#warnings, 2, "and the one after it, once")
	assert(string.find(warnings[2], "after the yield", 1, true), warnings[2])
	eq(once, 11, "a disconnected Once listener finishes what it started, once")
	evS:FireClient(pair.player1, 4)
	s:flush()
	net.flushDeferred()
	eq(table.concat(log, " "), "raise:1 once:1 raise:2 new:2 raise:3 new:3 raise:4 new:4", "still connected after raising")
end

-- 13. A listener that removes its player, with that player's later calls and a
-- request in the same packet: they still run, and the reply goes nowhere.
do
	local pair = quiet()
	local s, net = pair.server, pair.net
	local p = net.addPlayer("Leaver", false)
	local evS = s:register("Act", s.Data.NumberU8):SetRateLimit(10, 60)
	local fnS = s:register("Ask", s.Data.NumberU8):Response(s.Data.NumberU8)
	local log = {}
	evS.OnServerEvent:Connect(function(player, n)
		log[#log + 1] = n
		if n == 1 then
			net.removePlayer(player)
		end
	end)
	fnS.OnServerInvoke = function(_, n)
		log[#log + 1] = n
		return n
	end
	local packet = "\x03\x00" .. string.char(evS._id, 2, 1, 2) .. string.char(fnS._id) .. "\x01\x00\x03"
	net.sendRawToServer(p, false, buffer.fromstring(packet), nil)
	eq(table.concat(log, ","), "1,2,3", "the packet already accepted is dispatched")
	local before = #net.sentPackets
	s:flush()
	eq(#net.sentPackets, before, "no reply to a departed player")
	eq(s._runtime._playerQueues[p], nil, "and no queue made for one")
	net.advance(5)
	eq(net.armedTimers(), 0, "no timer left")
end

-- 14. Client replies to server InvokeClient must not burn SetRateLimit quota.
do
	local pair = quiet()
	local s, c, net = pair.server, pair.client, pair.net
	local fnS = s:register("BiDir", s.Data.NumberU8):Response(s.Data.NumberU8):SetRateLimit(1, 60)
	local fnC = c:register("BiDir", c.Data.NumberU8):Response(c.Data.NumberU8)
	net.flushDeferred()

	fnC.OnClientInvoke = function(n)
		return n + 10
	end
	fnS.OnServerInvoke = function(_, n)
		return n * 2
	end

	local serverCall = attempt(net, function()
		return fnS:TryInvokeClient(pair.player1, 5)
	end)
	s:flush()
	c:flush()
	eq(serverCall.finished, 1, "InvokeClient completes")
	eq(serverCall.values[1].Success, true, "InvokeClient succeeded")
	eq(serverCall.values[1]:Unpack(), 15, "InvokeClient value")

	local clientFirst = attempt(net, function()
		return fnC:TryInvokeServer(7)
	end)
	c:flush()
	s:flush()
	eq(clientFirst.finished, 1, "first TryInvokeServer completes")
	eq(clientFirst.values[1].Success, true, "reply did not consume client request quota")
	eq(clientFirst.values[1]:Unpack(), 14, "TryInvokeServer value")

	local clientSecond = attempt(net, function()
		return fnC:TryInvokeServer(8)
	end)
	c:flush()
	s:flush()
	eq(clientSecond.finished, 1, "second TryInvokeServer fails rate limit")
	eq(clientSecond.values[1].Success, false, "rate limit enforced")
	eq(clientSecond.values[1].Reason, "RemoteFailed", "second call rate-limited")
end

-- 15. Player leaving during InvokeClient / TryInvokeClient payload encoding
-- returns PlayerLeft / nil immediately without waiting for timeout.
do
	local pair = quiet()
	local s, _c, net = pair.server, pair.client, pair.net
	local fnS = s:register("LeaveDuringEncode", { x = s.Data.NumberU8 }):Response(s.Data.NumberU8):SetResponseTimeout(5)
	net.flushDeferred()

	local p2 = net.addPlayer("DepartingTry", false)
	local p3 = net.addPlayer("DepartingBare", false)

	local function makeLeavingPayload(player: any)
		return setmetatable({}, {
			__index = function()
				net.removePlayer(player)
				return 42
			end,
		})
	end

	local tryRes = attempt(net, function()
		return fnS:TryInvokeClient(p2, makeLeavingPayload(p2))
	end)
	eq(tryRes.finished, 1, "TryInvokeClient returns immediately on leave during encode")
	eq(tryRes.values[1].Success, false, "TryInvokeClient reports failure")
	eq(tryRes.values[1].Reason, "PlayerLeft", "TryInvokeClient reports PlayerLeft instead of timing out")

	local bareRes = attempt(net, function()
		return table.pack(fnS:InvokeClient(p3, makeLeavingPayload(p3)))
	end)
	eq(bareRes.finished, 1, "InvokeClient returns immediately on leave during encode")
	eq(bareRes.values[1].n, 0, "InvokeClient returns nothing")
	eq(net.armedTimers(), 0, "no timeout timer armed")
end

print("interactions.spec: all interaction tests passed")
