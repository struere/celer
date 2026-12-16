-- Run from the repository root: lune run tests/Spec/harness.spec.luau
local Loader = require("../Harness/Loader")

local loader = Loader.new({ greeting = "hello" })
local pkg = loader:require("tests/Fixtures/Pkg/init.luau")
assert(pkg.child == "child", "require(script.Child) from init.luau")
assert(pkg.sibling == "sibling of child", "require(script.Parent.Child) from a sibling")
assert(pkg.scriptName == "Pkg", "init.luau's script is its folder")
assert(pkg.greeting == "hello", "extra globals reach the module")
assert(loader:require("tests/Fixtures/Pkg/Child.luau") == loader:require("tests/Fixtures/Pkg/Child.luau"),
	"modules are cached per loader")

-- FakeNetwork schedules like Roblox: a yielding remote listener holds up neither
-- the next listener nor the sender, and a cancelled wait never resumes.
do
	local FakeNetwork = require("../Harness/FakeNetwork")
	local net = FakeNetwork.new()
	local remote = net.Instance.new("RemoteEvent")
	local log = {}
	local cancelled: thread? = nil
	remote.OnServerEvent:Connect(function()
		log[#log + 1] = "a"
		net.task.wait(1)
		log[#log + 1] = "a resumed"
	end)
	remote.OnServerEvent:Connect(function()
		log[#log + 1] = "b"
		cancelled = coroutine.running()
		net.task.wait(1)
		log[#log + 1] = "b resumed"
	end)
	remote:FireServer()
	assert(table.concat(log, ",") == "a,b", "each remote listener has its own thread")
	net.task.cancel(cancelled)
	net.advance(2)
	assert(table.concat(log, ",") == "a,b,a resumed", "a cancelled thread is not resumed")
	assert(coroutine.status(cancelled :: any) == "dead", "cancel closes the thread")
end

local Celer = Loader.new():require("src/init.luau")
assert(type(Celer.VERSION) == "string", "Celer.VERSION must be a string")
print(`Celer {Celer.VERSION}: harness spec passed`)
