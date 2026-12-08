--!strict
-- Signal tests: Connect, ConnectAsync (pooling + yield), Once, Wait, Disconnect.

local Loader = require("../Harness/Loader")
local task = require("@lune/task")

local Celer = Loader.new({ task = task }):require("src/init.luau")
local Signal = Celer._Signal

-- 1. Connect, Fire order, Disconnect idempotence
do
	local sig = Signal.new()
	local log = {}
	local c1 = sig:Connect(function(a: number, b: string)
		log[#log + 1] = `1:{a}:{b}`
	end)
	local c2 = sig:Connect(function(a: number, b: string)
		log[#log + 1] = `2:{a}:{b}`
	end)
	assert(c1.Connected and c2.Connected, "connections active")
	sig:Fire(7, "hi")
	assert(#log == 2 and log[1] == "1:7:hi" and log[2] == "2:7:hi", "Connect fire")

	c1:Disconnect()
	c1:Disconnect()
	assert(not c1.Connected, "disconnected flag")
	sig:Fire(8, "yo")
	assert(#log == 3 and log[3] == "2:8:yo", "after disconnect")
end

-- 2. Disconnect during Fire does not skip remaining listeners
do
	local sig = Signal.new()
	local hit = {}
	local c1: any
	c1 = sig:Connect(function()
		hit[#hit + 1] = 1
		c1:Disconnect()
	end)
	sig:Connect(function()
		hit[#hit + 1] = 2
	end)
	sig:Fire()
	assert(#hit == 2 and hit[1] == 1 and hit[2] == 2, "disconnect during fire preserves iteration")
end

-- 3. Once disconnects before invoking handler (safe if handler re-fires)
do
	local sig = Signal.new()
	local calls = 0
	sig:Once(function(x: number)
		calls += 1
		if x == 1 then
			sig:Fire(2)
		end
	end)
	sig:Fire(1)
	assert(calls == 1, "Once fires exactly once even when re-fired inside handler")
end

-- 4. Wait resumes caller coroutine with all arguments
do
	local sig = Signal.new()
	local gotA, gotB
	task.spawn(function()
		gotA, gotB = sig:Wait()
	end)
	sig:Fire("ok", 123)
	assert(gotA == "ok" and gotB == 123, "Wait resumed with args")
end

-- 5. ConnectAsync reuses pooled thread across fires and stays safe under yield
do
	local sig = Signal.new()
	local threads: { thread } = {}
	local finished = 0
	sig:ConnectAsync(function(shouldYield: boolean)
		threads[#threads + 1] = coroutine.running()
		if shouldYield then
			task.wait(0.02)
		end
		finished += 1
	end)
	sig:Fire(false)
	sig:Fire(false)
	assert(#threads == 2 and threads[1] == threads[2], "ConnectAsync reuses pooled coroutine")

	sig:Fire(true)
	sig:Fire(false)
	assert(#threads == 4 and threads[4] ~= threads[3], "yielding async listener does not block next fire")
	task.wait(0.05)
	assert(finished == 4, "all async listeners completed")
end

print("signal.spec: all signal tests passed")
