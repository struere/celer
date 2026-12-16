--!strict
-- Keep the Python monitor and all stock throughput workers in the same Windows
-- job. See docs/BENCHMARKING.md for the load limits and verdicts.
local Pin = require("./lib/pin")
if Pin.relaunch("benchmarks/reliable.luau") then
	return
end

local process = require("@lune/process")
local python = if process.os == "windows" then "python" else "python3"
local result = process.exec(python, { "-B", "-u", "benchmarks/lib/reliable.py", table.unpack(process.args) }, {
	stdio = "forward",
})
process.exit(result.code)
