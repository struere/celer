-- Timings include verified deliveries. All variants run in the same Studio VM.
local Probe = require(game.ReplicatedStorage.Probe)
local Benchmark = {}

local function measure(variant, workload, listeners)
	local native = variant.api == nil
	local bindable = if native then Instance.new("BindableEvent") else nil
	local signal = if native then bindable.Event else variant.api._Signal.new()
	local fire = if native then function(i) bindable:Fire(i) end else function(i) signal:Fire(i) end
	local count = if workload == "burst" then 8 else 512
	local batch = workload == "batch"
	if batch then
		-- A run of consecutive one-byte calls, through the real receive decoder.
		signal = variant.event.OnServerEvent
		local bytes = buffer.create(128)
		for i = 0, 127 do buffer.writeu8(bytes, i, i + 1) end
		fire = function()
			assert(variant.event._dispatchBatch(nil, bytes, 0, 128, nil, 128) == 128)
		end
		count = 16
	end
	local deliveries = 0
	local checksum = 0
	local completedAt = 0
	local expected = count * listeners * (if batch then 128 else 1)
	local sum = if batch then count * listeners * 128 * 129 / 2 else listeners * count * (count + 1) / 2
	local threads = {}
	local function listener(a, b)
		if workload == "burst" then
			threads[coroutine.running()] = true
			task.delay(0, coroutine.running())
			coroutine.yield()
		end
		checksum += if batch then b else a
		deliveries += 1
		if deliveries == expected then completedAt = os.clock() end
	end
	local handles = {}
	local function subscribe()
		if variant.async then return signal:ConnectAsync(listener) end
		return signal:Connect(listener)
	end
	if workload ~= "churn" then
		for _ = 1, listeners do table.insert(handles, subscribe()) end
	end
	local start = os.clock()
	for i = 1, count do
		if workload == "churn" then subscribe():Disconnect() else fire(i) end
	end
	local returned = os.clock()
	if expected > 0 then Probe.await(function() return deliveries == expected end, "benchmark callbacks") end
	assert(deliveries == expected and checksum == sum, "benchmark lost or duplicated payloads")
	local elapsed = math.max(returned, completedAt) - start
	for _, conn in handles do conn:Disconnect() end
	if bindable then bindable:Destroy() end
	local workers = 0
	for _ in threads do workers += 1 end
	return { (returned - start) * 1000, elapsed * 1000, workers }
end

function Benchmark.run(before, candidate)
	local variants = {
		{ name = "old", api = before },
		{ name = "oldAsync", api = before, async = true },
		{ name = "current", api = candidate },
		{ name = "native" },
	}
	for i, variant in variants do
		if variant.api then variant.event = variant.api:register("Bench" .. i, variant.api.Data.NumberU8) end
	end
	local workloads = { { "dispatch", 0 }, { "dispatch", 1 }, { "dispatch", 8 }, { "dispatch", 64 },
		{ "churn", 0 }, { "burst", 8 }, { "batch", 1 }, { "batch", 8 } }
	local results = {}
	for _, work in workloads do
		local name, listeners = work[1], work[2]
		local samples = {}
		for round = 0, 7 do
			for pos = 1, #variants do
				local index = if round % 2 == 0 then pos else #variants + 1 - pos
				local variant = variants[index]
				if name == "batch" and variant.api == nil then continue end
				task.wait()
				local sample = measure(variant, name, listeners)
				if round > 0 then
					samples[variant.name] = samples[variant.name] or {}
					table.insert(samples[variant.name], sample)
				end
			end
		end
		results[name .. listeners] = samples
	end
	return results
end

return Benchmark
