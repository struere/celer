--!strict
-- Keeps a benchmark on the performance cores on Windows (see ../pinned.ps1).
-- A benchmark script starts with
--	if Pin.relaunch("benchmarks/name.luau") then return end
-- which runs the same script again, pinned, with its output and exit code passed
-- through. `CELER_PINNED=off` skips that, for a run whose times do not matter.

local process = require("@lune/process")

local Pin = {}

function Pin.relaunch(script: string): boolean
	if process.os ~= "windows" then
		return false
	end
	local pinned = process.env.CELER_PINNED
	if pinned ~= nil and pinned ~= "" then
		if pinned == "off" then
			print("CELER_PINNED=off: not pinned, so do not compare these times")
		end
		return false
	end
	local args = {
		"-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "benchmarks/pinned.ps1",
		"lune", "run", script,
	}
	for _, arg in process.args do
		table.insert(args, arg)
	end
	local result = process.exec("powershell", args, { stdio = "forward" })
	if not result.ok then
		process.exit(result.code)
	end
	return true
end

return Pin
