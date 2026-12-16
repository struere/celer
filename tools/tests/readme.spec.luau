-- Run from the repository root: lune run tools/tests/readme.spec.luau
-- The README's quick start, run as it is printed, on this source and, where Git
-- has the tag, on the release it tells people to download. And every Luau block
-- of the guides compiles.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local roblox = require("@lune/roblox")

local FakeNetwork = require("../../tests/Harness/FakeNetwork")
local Source = require("../lib/celer_source")
local Toolchain = require("../lib/toolchain")

local function read(path: string): string
	return (string.gsub(fs.readFile(path), "\r\n", "\n"))
end

local function blocks(text: string): { string }
	local found = {}
	for body in string.gmatch(text, "\n```lua\n(.-)\n```") do
		table.insert(found, body)
	end
	return found
end

local section = string.match(read("README.md"), "\n## Quick start\n(.-)\n## ")
assert(section, "README.md: no quick start")
local steps = blocks(section)
assert(#steps == 3, `README.md: expected the shared, server and client modules, found {#steps} blocks`)

local function quickStart(copy: any, label: string)
	local net = FakeNetwork.new()
	local player = net.addPlayer("Player1", true)
	local other = net.addPlayer("Player2", false)
	local function side(game: any): (string) -> ...any
		local celer = Source.run(copy, { game = game, task = net.task, os = net.os, Instance = net.Instance })
		local replicated: any = { Celer = celer }
		local env = {
			game = {
				GetService = function(_self: any, name: string): any
					assert(name == "ReplicatedStorage", name)
					return replicated
				end,
			},
			require = function(module: any): any
				return module
			end,
		}
		local function run(code: string): ...any
			return luau.load(code, { debugName = `README {label}`, environment = Source.environment(env) })()
		end
		replicated.Net = run(steps[1])
		return function(code: string): ...any
			return run(code), celer, replicated.Net
		end
	end
	local server = side(net.serverGame)
	local client = side(net.clientGame)
	net.flushDeferred()
	local _, _, serverNet = server(steps[2])
	local moved
	serverNet.Move.OnServerEvent:Connect(function(from, position, flags)
		moved = { from, position, flags }
	end)
	local answer, clientCeler
	net.task.spawn(function()
		-- The printed code keeps the answer in a local, so ask for it back.
		answer, clientCeler = client(steps[3] .. "\nreturn ok")
	end)
	for _ = 1, 3 do
		net.stepHeartbeat()
	end
	assert(answer == true, `{label}: the invoke returned {answer}`)
	assert(moved and moved[1] == player and moved[2] == roblox.Vector3.zero and moved[3] == 1, `{label}: the move arrived`)
	local relayed = {}
	for _, packet in net.sentPackets do
		if packet.direction == "S2C" then
			table.insert(relayed, packet.player.Name)
		end
	end
	table.sort(relayed)
	assert(table.concat(relayed, " ") == "Player1 Player2", `{label}: an answer to one and a relay to the other, got {table.concat(relayed, " ")}`)
	assert(other ~= nil and clientCeler ~= nil)
	print(`README quick start runs on {label}`)
end

quickStart(Source.read("src"), "this source")
local found, listing = pcall(process.exec, "git", { "ls-tree", "--full-tree", "-r", "--name-only", "v0.1.2", "src" })
if not found or not listing.ok then
	print("skipped: no v0.1.2 tag here, so the quick start was not run on the release")
else
	local tag = Toolchain.scratch("build/tool-tests/readme")
	for path in string.gmatch(listing.stdout, "[^\r\n]+") do
		fs.writeDir(`{tag}/{string.match(path, "^(.*)/")}`)
		fs.writeFile(`{tag}/{path}`, Toolchain.check("git", { "show", `v0.1.2:{path}` }).stdout)
	end
	quickStart(Source.read(`{tag}/src`), "the v0.1.2 release")
	fs.removeDir(tag)
end

local compiled = 0
for _, path in { "README.md", "docs/API.md", "docs/UPGRADING.md", "docs/SCHEMA_CHECK.md", "examples/player-state/README.md" } do
	for i, code in blocks(read(path)) do
		local ok, err = pcall(luau.compile, code)
		-- A block that lists calls (`view:len()  -- ...`) is an excerpt, not code.
		assert(ok, `{path}, Luau block {i}: {err}`)
		compiled += 1
	end
end
assert(compiled > 10, `only {compiled} blocks found`)
print(`readme.spec: quick start runs, {compiled} Luau blocks compile`)
