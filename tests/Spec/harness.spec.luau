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

local Celer = Loader.new():require("src/init.luau")
assert(type(Celer.VERSION) == "string", "Celer.VERSION must be a string")
print(`Celer {Celer.VERSION}: harness spec passed`)
