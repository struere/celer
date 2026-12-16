-- Shared by the server and client in the isolated signal benchmark place.
local Probe = {}

function Probe.await(predicate, label, timeout)
	local deadline = os.clock() + (timeout or 8)
	while not predicate() do
		assert(os.clock() < deadline, "timed out waiting for " .. label)
		task.wait()
	end
end

-- Two independent deliveries must be able to enter the same listener while
-- the first is suspended. The only thing that releases it is the second.
function Probe.gated()
	local trace, waiting = {}, nil
	local function listen(value)
		table.insert(trace, value)
		if value == 1 then
			waiting = coroutine.running()
			coroutine.yield()
			table.insert(trace, 3)
		elseif value == 2 then
			assert(waiting, "second call arrived before first")
			task.spawn(waiting)
		end
	end
	return listen, function()
		return table.concat(trace, ",")
	end
end

-- Verify starts occur during the engine-delivered packet. A second deferred
-- hop after decode could let the next call overwrite Data.refilled on entry.
function Probe.withBatchGate(event)
	local dispatch = event._dispatchBatch
	local active = false
	event._dispatchBatch = function(...)
		active = true
		local offset = dispatch(...)
		active = false
		return offset
	end
	local listen, log = Probe.gated()
	return function(value)
		assert(active, "extra scheduler hop after packet delivery")
		listen(value)
	end, log
end

function Probe.trace(signal, fire)
	local trace, conn = {}, nil
	local function mark(value) table.insert(trace, value) end
	local handle = signal:Once(function(a, b, c, ...)
		assert(not conn.Connected, "Once remained connected on entry")
		assert(a == 1 and b == nil and c == 3 and select("#", ...) == 1, "vararg loss")
		mark("once")
		fire(2)
	end)
	conn = handle
	local observe = signal:Connect(function(value) mark("seen" .. value) end)
	mark("before")
	fire(1, nil, 3, nil)
	mark("after")
	Probe.await(function() return #trace == 5 end, "nested delivery")
	observe:Disconnect()
	local calls = 0
	local pending = signal:Connect(function() calls += 1 end)
	fire(4)
	pending:Disconnect()
	task.wait()
	local onceValues = {}
	local once = signal:Once(function(v) table.insert(onceValues, v) end)
	fire(5)
	assert(not once.Connected, "Once remained connected after Fire returned")
	fire(6)
	task.wait()
	assert(#onceValues == 1 and onceValues[1] == 5, "Once delivered the wrong queued call")
	local cancelledCalls = 0
	local cancelled = signal:Once(function() cancelledCalls += 1 end)
	fire(7)
	cancelled:Disconnect()
	task.wait()
	assert(cancelledCalls == calls, "explicit Disconnect failed to cancel pending Once delivery")
	-- A listener connected after Fire returns, before delivery.
	local lateCalls = 0
	fire(8)
	local late = signal:Connect(function() lateCalls += 1 end)
	task.wait()
	late:Disconnect()
	-- A waiter with two fires queued behind it.
	local waited = nil
	task.spawn(function() waited = signal:Wait() end)
	fire(9)
	fire(10)
	task.wait()
	return { trace = table.concat(trace, ","), callsBeforeDisconnect = calls, lateCalls = lateCalls, waited = waited }
end

function Probe.workers(Signal)
	local sig = Signal.new()
	local saved, calls = nil, 0
	local conn = sig:Connect(function()
		saved = coroutine.running()
		calls += 1
	end)
	sig:Fire()
	Probe.await(function() return calls == 1 end, "capture callback thread")
	task.cancel(saved)
	sig:Fire()
	Probe.await(function() return calls == 2 end, "delivery after cached thread cancellation")
	conn:Disconnect()
	saved = nil

	local invoke = Instance.new("BindableFunction")
	local gate = Instance.new("BindableEvent")
	invoke.OnInvoke = function(value) task.wait() return value + 1 end
	local step = 0
	sig:Once(function()
		step = invoke:Invoke(2)
		assert(gate.Event:Wait() == 4)
		task.wait()
		step = 5
	end)
	sig:Fire()
	Probe.await(function() return step == 3 end, "engine invocation continuation")
	gate:Fire(4)
	Probe.await(function() return step == 5 end, "engine wait continuation")
	invoke:Destroy()
	gate:Destroy()

	-- Track reachability after a fully overlapping burst. The unrelated weak
	-- control tells us whether a GC cycle actually ran during the observation.
	local waiting = {}
	local weak = setmetatable({}, { __mode = "v" })
	local finished = 0
	local handle = sig:Connect(function(payload)
		waiting[#waiting + 1] = coroutine.running()
		coroutine.yield()
		assert(payload.id > 0)
		finished += 1
	end)
	for i = 1, 32 do
		local payload = { id = i }
		weak[i] = payload
		sig:Fire(payload)
	end
	Probe.await(function() return #waiting == 32 end, "overlapping burst")
	for i, thread in waiting do
		weak[32 + i] = thread
		task.spawn(thread)
	end
	table.clear(waiting)
	handle:Disconnect()
	Probe.await(function() return finished == 32 end, "burst completion")
	weak.control = {}
	for _ = 1, 120 do
		if weak.control == nil then break end
		table.create(8192, 0)
		task.wait()
	end
	local payloads, threads = 0, 0
	for i = 1, 32 do
		if weak[i] then payloads += 1 end
		if weak[32 + i] then threads += 1 end
	end
	assert(handle.Connected == false)
	return { gcObserved = weak.control == nil, payloadsReachable = payloads, threadsReachable = threads }
end

-- Runs `job` on the thread of a fresh clone of `template` (a Script kept in
-- ServerStorage), which stays alive until the caller destroys it.
function Probe.inScript(template, job)
	Probe._job = job
	local owner = template:Clone()
	owner.Parent = game:GetService("ServerScriptService")
	Probe.await(function() return Probe._job == nil end, "disposable script job")
	return owner
end

function Probe.runJob()
	local job = Probe._job
	job()
	Probe._job = nil
end

-- Roblox ties a coroutine to the script whose thread created it: once that
-- script is destroyed, connections made on the coroutine stop firing, although
-- they still read as Connected. Celer's reused worker must not belong to
-- whichever script first ran a delivery, or connections made inside every
-- later listener die with that script.
function Probe.ownership(signalModule, template)
	local clone = signalModule:Clone()
	clone.Parent = signalModule.Parent
	local Signal = require(clone)
	clone:Destroy()
	local seed = Signal.new()
	seed:Connect(function() end)
	local owner = Probe.inScript(template, function() seed:_deliver() end)
	local sig, bind = Signal.new(), Instance.new("BindableEvent")
	local hits = 0
	sig:Connect(function()
		bind.Event:Connect(function() hits += 1 end)
	end)
	sig:_deliver()
	owner:Destroy()
	task.wait()
	bind:Fire()
	Probe.await(function() return hits > 0 end, "a listener's connection after an unrelated script was destroyed", 2)
	bind:Destroy()
	return hits
end

-- Celer's frame connection is made when something first sends. It must not
-- belong to that sender's script: if it did, destroying the script would stop
-- it while it still reads as connected, and Celer would never send again.
-- Returns whether a call sent after the script is destroyed goes out.
function Probe.flushOwnership(celer, template, player, name)
	local runtime = celer._runtime
	local event = celer:register(name, celer.Data.NumberU8)
	Probe.await(function() return runtime._hbConn == nil end, "an idle frame connection", 5)
	local owner = Probe.inScript(template, function() event:FireClient(player, 1) end)
	owner:Destroy()
	task.wait()
	local sends = 0
	local send = runtime._sendRel
	runtime._sendRel = function(...)
		sends += 1
		return send(...)
	end
	event:FireClient(player, 2)
	local deadline = os.clock() + 2
	while sends == 0 and os.clock() < deadline do
		task.wait()
	end
	runtime._sendRel = send
	return sends > 0
end

return Probe
