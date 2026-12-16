-- Run from the repository root: lune run tools/tests/reliable.spec.luau
-- Python is optional for building Celer. Exercise the monitor wherever the
-- interpreter is installed, without depending on machine load or wall time.
local process = require("@lune/process")
local python = if process.os == "windows" then "python" else "python3"
local found, version = pcall(process.exec, python, {
	"-c", "import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)",
})
if not found or not version.ok then
	print("skipped: Python 3.10+ needed for reliable.luau")
	return
end

local tests = process.exec(python, { "-B", "tools/tests/test_reliable.py" })
assert(tests.ok, tests.stdout .. tests.stderr)

local function run(...: string): any
	return process.exec("lune", { "run", "benchmarks/reliable.luau", ... })
end
local invalid = run("src", "src", "--blocks", "2", "--out", "build/unused")
assert(invalid.code == 2, invalid.stdout .. invalid.stderr)
local missing = run("--read", "benchmarks/results")
assert(missing.code == 5, missing.stdout .. missing.stderr)
if process.os == "windows" then
	local disabled = process.exec("lune", {
		"run", "benchmarks/reliable.luau", "src", "src", "--out", "build/unused",
	}, { env = { CELER_PINNED = "off" } })
	assert(disabled.code == 3, disabled.stdout .. disabled.stderr)
end
print("reliable.spec: passed")
