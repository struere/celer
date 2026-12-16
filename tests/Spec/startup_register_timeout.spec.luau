--!strict
-- Optional client registration timeout (Config.ClientRegisterTimeout): off by
-- default; when set, a client register gives up waiting for the server's event
-- id with an error naming the event, leaves no listener, timer or name behind,
-- and the same name can be registered again.

local FakeNetwork = require("../Harness/FakeNetwork")

-- A pair whose task.delay / task.cancel are tracked, so a spec can check that no
-- timer is left armed. Wrapped before the modules load (they cache the functions).
local function newPair()
	local net = FakeNetwork.new()
	local timers = {}
	local delay, cancel = net.task.delay, net.task.cancel
	net.task.delay = function(dt: number, target: any, ...: any)
		local record = { done = false }
		local handle = delay(dt, function(...: any)
			record.done = true
			if type(target) == "thread" then
				coroutine.resume(target, ...)
			else
				target(...)
			end
		end, ...)
		record.handle = handle
		timers[#timers + 1] = record
		return handle
	end
	net.task.cancel = function(handle: any)
		for _, record in timers do
			if record.handle == handle then
				record.done = true
			end
		end
		cancel(handle)
	end
	local player = net.addPlayer("Player1", true)
	local s = net.createServerLoader():require("src/init.luau")
	local c = net.createClientLoader():require("src/init.luau")
	local function armedTimers(): number
		local n = 0
		for _, record in timers do
			if not record.done then
				n += 1
			end
		end
		return n
	end
	return s, c, net, player, armedTimers
end

local function idListeners(net: any, name: string): number
	local reliable = net.getRemotes()
	return reliable:GetAttributeChangedSignal("I_" .. name):count()
end

-- 1. Off by default: waits past any deadline, then completes.
do
	local s, c, net, player, armedTimers = newPair()
	assert(c.Config.ClientRegisterTimeout == nil, "timeout is disabled by default")
	local ev, err
	net.task.spawn(function()
		local ok, result = pcall(function()
			return c:register("Slow", c.Data.NumberU8)
		end)
		if ok then
			ev = result
		else
			err = result
		end
	end)
	net.advance(120)
	assert(ev == nil and err == nil, "still waiting after 120 s")
	assert(armedTimers() == 0, "no timer when disabled")
	local slowS = s:register("Slow", s.Data.NumberU8)
	assert(ev ~= nil and err == nil, "completes once the server registers")
	assert(idListeners(net, "Slow") == 0, "no listener left")
	net.flushDeferred()
	local got
	ev.OnClientEvent:Connect(function(n)
		got = n
	end)
	slowS:FireClient(player, 4)
	s:flush()
	assert(got == 4, "event works")
end

-- 2. Times out: explicit error, nothing left behind, retry succeeds.
do
	local s, c, net, player, armedTimers = newPair()
	c.Config.ClientRegisterTimeout = 2
	local err
	local finished = false
	net.task.spawn(function()
		local ok, result = pcall(function()
			return c:register("Missing", c.Data.NumberU8)
		end)
		finished = true
		if not ok then
			err = result
		end
	end)
	assert(idListeners(net, "Missing") == 1, "waiting on the id attribute")
	net.advance(1.9)
	assert(not finished, "still waiting before the deadline")
	net.advance(0.2)
	assert(finished and err ~= nil, "register raised after the timeout")
	assert(string.find(tostring(err), "'Missing'", 1, true), `error names the event: {err}`)
	assert(string.find(tostring(err), "timed out", 1, true), `error says it timed out: {err}`)
	assert(idListeners(net, "Missing") == 0, "attribute listener disconnected")
	assert(armedTimers() == 0, "no timer left")
	assert(c._runtime._eventsByName.Missing == nil, "name released")

	-- The id arriving late does not resume anything.
	local missingS = s:register("Missing", s.Data.NumberU8)
	net.flushDeferred()

	-- Retry now succeeds at once and works end to end.
	local ev = c:register("Missing", c.Data.NumberU8)
	net.flushDeferred()
	local got
	ev.OnClientEvent:Connect(function(n)
		got = n
	end)
	missingS:FireClient(player, 9)
	s:flush()
	assert(got == 9, "retried registration receives events")
end

-- 3. Retry while still missing, then success within the deadline: timer is
-- cancelled and the listener removed.
do
	local s, c, net, player, armedTimers = newPair()
	c.Config.ClientRegisterTimeout = 3
	local first
	net.task.spawn(function()
		first = select(2, pcall(function()
			return c:register("Later", c.Data.String)
		end))
	end)
	net.advance(3.5)
	assert(type(first) == "string", "first attempt timed out")

	local ev
	net.task.spawn(function()
		ev = c:register("Later", c.Data.String)
	end)
	net.advance(1)
	local laterS = s:register("Later", s.Data.String)
	assert(ev ~= nil, "second attempt completes when the id arrives")
	assert(armedTimers() == 0, "deadline timer cancelled on success")
	assert(idListeners(net, "Later") == 0, "listener removed on success")
	net.advance(5)
	net.flushDeferred()
	local got
	ev.OnClientEvent:Connect(function(msg)
		got = msg
	end)
	laterS:FireClient(player, "hi")
	s:flush()
	assert(got == "hi", "event works after a bounded wait")
end

-- 4. Packets for the event that arrive while the client waits are held and
-- delivered after the (retried) registration.
do
	local s, c, net, player = newPair()
	c.Config.ClientRegisterTimeout = 1
	local pending = s:register("Early", s.Data.NumberU8)
	-- The client's wait is on another name; the server's Early call is held.
	net.task.spawn(function()
		pcall(function()
			c:register("Nope", c.Data.NumberU8)
		end)
	end)
	pending:FireClient(player, 5)
	s:flush()
	net.advance(1.5)
	local ev = c:register("Early", c.Data.NumberU8)
	local got
	ev.OnClientEvent:Connect(function(n)
		got = n
	end)
	net.flushDeferred()
	assert(got == 5, "held call delivered after registration")
	assert(c._runtime._eventsByName.Nope == nil, "timed-out name not left behind")
end

-- 5. A bad Config value is reported without leaving the name registered.
do
	local _s, c, _net = newPair()
	for _, bad in { 0, -1, "5" :: any, 0 / 0 } do
		c.Config.ClientRegisterTimeout = bad
		local ok, err = pcall(function()
			c:register("Bad", c.Data.NumberU8)
		end)
		assert(not ok and string.find(tostring(err), "ClientRegisterTimeout", 1, true), `rejects {tostring(bad)}`)
		assert(c._runtime._eventsByName.Bad == nil, "name released after a config error")
	end
end

-- 6. A register whose thread is cancelled while it waits: the deadline later
-- fires without trying to resume a dead thread.
do
	local _s, c, net, _player, armedTimers = newPair()
	c.Config.ClientRegisterTimeout = 1
	local waiter = coroutine.create(function()
		c:register("Abandoned", c.Data.NumberU8)
	end)
	coroutine.resume(waiter)
	assert(coroutine.status(waiter) == "suspended", "register waits")
	coroutine.close(waiter)
	net.advance(2) -- would raise "cannot resume dead coroutine"
	net.flushDeferred()
	assert(armedTimers() == 0, "abandoned waiter timer cleared")
	assert(idListeners(net, "Abandoned") == 0, "abandoned waiter listener removed on timeout")
	assert(c._runtime._eventsByName.Abandoned == nil, "abandoned waiter name cleared on timeout")
end

-- 7. Cancelling a waiting register and retrying immediately cleans up the old
-- attribute listener and timer instead of leaking them until the old deadline.
do
	local s, c, net, player, armedTimers = newPair()
	c.Config.ClientRegisterTimeout = 30
	local waiter1 = net.task.spawn(function()
		c:register("Gone", c.Data.NumberU8)
	end)
	assert(idListeners(net, "Gone") == 1, "initial listener")
	assert(armedTimers() == 1, "initial timer")
	net.task.cancel(waiter1)

	local ev2
	net.task.spawn(function()
		ev2 = c:register("Gone", c.Data.NumberU8)
	end)
	assert(idListeners(net, "Gone") == 1, "cancelled waiter listener cleaned up immediately on retry")
	assert(armedTimers() == 1, "cancelled waiter timer cancelled immediately on retry")

	local goneS = s:register("Gone", s.Data.NumberU8)
	assert(ev2 ~= nil, "retried register succeeded")
	assert(idListeners(net, "Gone") == 0, "no listeners remaining")
	assert(armedTimers() == 0, "no timers remaining")
	net.flushDeferred()
	local got
	ev2.OnClientEvent:Connect(function(v)
		got = v
	end)
	goneS:FireClient(player, 12)
	s:flush()
	assert(got == 12, "retried event works")
end

print("startup_register_timeout.spec: all registration timeout tests passed")
