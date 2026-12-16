--!strict
-- Run from the repository root: lune run tools/tests/pinned.spec.luau
-- benchmarks/pinned.ps1 must hold a command and its children to the cores it
-- names, pass arguments and the exit code through, and the benchmark scripts
-- must use it. A pin that fails without a word looks like a slow codec. Nothing
-- to check outside Windows, where the scripts run as they are.

local fs = require("@lune/fs")
local process = require("@lune/process")

for _, name in { "throughput", "paired", "startup", "u8_inputs", "confirm", "reliable" } do
	local path = `benchmarks/{name}.luau`
	assert(string.find(fs.readFile(path), `if Pin.relaunch("{path}") then`, 1, true), `{path} does not pin itself`)
end

if process.os ~= "windows" then
	print("pinned.spec: passed (nothing to pin here)")
	return
end

local function pinned(...: string): any
	return process.exec("powershell", {
		"-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "benchmarks/pinned.ps1", ...
	})
end

-- The limit reaches a child of the command, and the child cannot lift it.
do
	local child = "$p = Get-Process -Id $PID; try { $p.ProcessorAffinity = 1 -bor [int64]$p.ProcessorAffinity -bor 0xAAAAAAAA } catch {}; "
		.. "$p.Refresh(); '{0} 0x{1:x}' -f $env:CELER_PINNED, [int64]$p.ProcessorAffinity"
	local result = pinned("cmd", "/c", `powershell -NoProfile -Command "{child}"`)
	local said, mask = string.match(result.stdout, "(0x%x+) (0x%x+)")
	assert(result.ok and said ~= nil, `no affinity reported: {result.stdout}{result.stderr}`)
	assert(said == mask, `pinned to {said} but the child ran on {mask}`)
end

-- Arguments and exit codes, with none, one and several arguments.
do
	assert(pinned("whoami").ok, "a command without arguments")
	local one = pinned("lune", "--version")
	assert(one.ok and string.find(one.stdout, "lune", 1, true), `one argument: {one.stdout}{one.stderr}`)
	local echo = pinned("cmd", "/c", "echo", "Entities (view+get)", "--out")
	assert(string.find(echo.stdout, "Entities (view+get)", 1, true) and string.find(echo.stdout, "--out", 1, true), echo.stdout)
	assert(pinned("cmd", "/c", "exit 5").code == 5, "the exit code is lost")
	assert(pinned().code == 2, "no command")
end

-- A benchmark's own failure still fails the run that relaunched it.
do
	local function startup(...: string): any
		return process.exec("lune", { "run", "benchmarks/startup.luau", ... }, { env = { CELER_PINNED = "" } })
	end
	local good = startup("src", "src", "--pairs", "1", "--mode", "native")
	assert(good.ok and string.find(good.stdout, "all families", 1, true), `{good.stdout}{good.stderr}`)
	assert(not startup("src", "no-such-tree", "--pairs", "1").ok, "a missing tree passed")
end

print("pinned.spec: passed")
