--!strict
-- Copies of Celer that keep their remotes inside themselves (CelerLocalRemotes)
-- run side by side without seeing each other, and shared copies still collide.

local FakeNetwork = require("../Harness/FakeNetwork")

local net = FakeNetwork.new()
local player = net.addPlayer("Admin", true)

-- One cloned package: a module node both sides see, and a loader for each side.
local function loadCopy(): (any, any, any)
	local module = net.createModuleNode("Celer")
	module:SetAttribute("CelerLocalRemotes", true)
	local server = net.createServerLoader({ src = module }):require("src/init.luau")
	local client = net.createClientLoader({ src = module }):require("src/init.luau")
	return server, client, module
end

local serverA, clientA, moduleA = loadCopy()
local serverB, clientB, moduleB = loadCopy()
assert(moduleA:FindFirstChild("CelerRemotes") ~= nil, "remotes live inside the copy")
assert(moduleB:FindFirstChild("CelerRemotes") ~= moduleA:FindFirstChild("CelerRemotes"), "each copy has its own")
assert(serverA._runtime._reliable.Parent.Parent == moduleA, "runtime uses its own folder")

-- The same name with different schemas in each copy: nothing is shared.
local textS = serverA:register("Same", serverA.Data.String)
local numberS = serverB:register("Same", serverB.Data.NumberU8)
local textC = clientA:register("Same", clientA.Data.String)
local numberC = clientB:register("Same", clientB.Data.NumberU8)
net.flushDeferred()

local log = {}
textS.OnServerEvent:Connect(function(_from: any, text: string)
	log[#log + 1] = `a-server:{text}`
end)
numberS.OnServerEvent:Connect(function(_from: any, n: number)
	log[#log + 1] = `b-server:{n}`
end)
textC.OnClientEvent:Connect(function(text: string)
	log[#log + 1] = `a-client:{text}`
end)
numberC.OnClientEvent:Connect(function(n: number)
	log[#log + 1] = `b-client:{n}`
end)

textC:FireServer("one")
clientA:flush()
numberC:FireServer(2)
clientB:flush()
textS:FireClient(player, "three")
serverA:flush()
numberS:FireClient(player, 4)
serverB:flush()
net.flushDeferred()
assert(
	table.concat(log, " ") == "a-server:one b-server:2 a-client:three b-client:4",
	`each copy sees only its own calls: {table.concat(log, " ")}`
)

-- A second runtime on the same copy is still refused.
do
	local ok, err = pcall(function()
		net.createServerLoader({ src = moduleA }):require("src/init.luau")
	end)
	assert(not ok and string.find(tostring(err), "already active") ~= nil, "one runtime per copy")
end

-- Without the attribute, copies share ReplicatedStorage and the second is refused.
do
	local plain = net.createModuleNode("Celer")
	net.createServerLoader({ src = plain }):require("src/init.luau")
	assert(plain:FindFirstChild("CelerRemotes") == nil, "default remotes are not inside the module")
	local ok, err = pcall(function()
		net.createServerLoader():require("src/init.luau")
	end)
	assert(not ok and string.find(tostring(err), "CelerLocalRemotes") ~= nil, "error names the way out")
end

print("local_remotes.spec: all per-copy remote tests passed")
