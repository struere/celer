local rs = game:GetService("ReplicatedStorage")
local http = game:GetService("HttpService")
local probe = require(rs.Probe)
local mode = script:GetAttribute("ConfiguredMode")

local function run()
	local candidate = require(rs.Candidate)
	local before = require(rs.Before)
	local nativeLog, customLog
	local event = candidate:register("SignalProbe", candidate.Data.NumberU8)
	local native, custom
	native, nativeLog = probe.gated()
	custom, customLog = probe.withBatchGate(event)
	rs.Reference.OnServerEvent:Connect(function(_, value) native(value) end)
	event.OnServerEvent:Connect(function(_, value) custom(value) end)
	local clientPassed = false
	rs.Control.OnServerEvent:Connect(function(player, phase)
		if phase == "ready" then
			rs.Reference:FireClient(player, 1)
			rs.Reference:FireClient(player, 2)
			event:FireClient(player, 1)
			event:FireClient(player, 2)
			candidate:flush()
		elseif phase == "passed" then
			clientPassed = true
		end
	end)
	local raw = Instance.new("BindableEvent")
	local signal = candidate._Signal.new()
	local reference = probe.trace(raw.Event, function(...) raw:Fire(...) end)
	local observed = probe.trace(signal, function(...) signal:Fire(...) end)
	raw:Destroy()
	print("SIGNAL_TRACE", http:JSONEncode({ behavior = mode, native = reference, celer = observed }))
	-- Listener order is unspecified by Roblox. What the caller can observe is
	-- whether any callback starts before Fire returns and pending work survives.
	local function deferred(trace) return string.find(trace, "^before,after,") ~= nil end
	assert(deferred(reference.trace) == deferred(observed.trace), "Fire and callback ordering differ")
	if mode ~= "Default" then
		assert(deferred(reference.trace) == (mode == "Deferred"), "native timing differs from fixture mode")
	end
	assert(reference.callsBeforeDisconnect == observed.callsBeforeDisconnect, "pending disconnect differs")
	assert(reference.lateCalls == observed.lateCalls, "late connect after Fire differs")
	assert(reference.waited == observed.waited, "Wait with queued fires differs")
	probe.await(function() return clientPassed and nativeLog() == "1,2,3" and customLog() == nativeLog() end,
		"client/server network probes", 30)
	print("SIGNAL_NETWORK_PASS", mode)
	print("SIGNAL_WORKERS", http:JSONEncode(probe.workers(candidate._Signal)))
	probe.ownership(rs.Candidate.Signal, game:GetService("ServerStorage").Owner)
	print("SIGNAL_OWNERSHIP_PASS")
	local player = game:GetService("Players"):GetPlayers()[1]
	local ownerTemplate = game:GetService("ServerStorage").Owner
	local flushes = {
		candidate = probe.flushOwnership(candidate, ownerTemplate, player, "FlushOwnerCandidate"),
		before = probe.flushOwnership(before, ownerTemplate, player, "FlushOwnerBefore"),
	}
	print("SIGNAL_FLUSH_OWNER", http:JSONEncode(flushes))
	assert(flushes.candidate, "Celer stopped sending after the first sender's script was destroyed")
	local results = require(script.Parent.Benchmark).run(before, candidate)
	-- Keep each console line short enough for Studio's logging window.
	for workload, samples in results do
		print("SIGNAL_SAMPLE " .. workload .. " " .. http:JSONEncode(samples))
	end
	print("SIGNAL_PASS " .. mode)
end

local ok, err = xpcall(run, debug.traceback)
if not ok then warn("SIGNAL_FAIL " .. tostring(err)) end
