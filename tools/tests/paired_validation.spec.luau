-- Run from the repository root: lune run tools/tests/paired_validation.spec.luau
-- The paired benchmark must fail when a value arrives different from what the
-- check frame expects. Signal catches listener errors, so a bare assert in a
-- listener once let a wrong value pass with exit 0. These tests change only the
-- value a check frame expects (--fault), never the packets or the call counts,
-- and run the worker and the parent in real processes. A tool spec: it needs
-- benchmarks/, which the minified stage does not hold.

local process = require("@lune/process")

local Cases = require("../../benchmarks/lib/cases")
local Paired = require("../../benchmarks/lib/paired")

-- The audit ---------------------------------------------------------------------

local function raises(fn: () -> (), text: string, label: string)
	local ok, err = pcall(fn)
	assert(not ok, `{label}: expected an error`)
	assert(string.find(tostring(err), text, 1, true), `{label}: expected "{text}" in "{tostring(err)}"`)
end

do
	local audit = Cases.newAudit()
	audit.begin()
	for i = 1, 3 do
		audit.observe(i, { i, "x" }, { i, "x" })
	end
	audit.finish(3) -- the passing control

	audit.begin()
	audit.observe(1, 5, 6)
	for i = 2, 4 do
		audit.observe(i, i, i)
	end
	raises(function()
		audit.finish(4)
	end, "value 1 arrived changed", "an early mismatch followed by good values")

	audit.begin()
	audit.observe(1, { 1 }, setmetatable({}, {
		__index = function()
			error("boom")
		end,
	}))
	audit.observe(2, 2, 2)
	raises(function()
		audit.finish(2)
	end, "comparing it raised", "a comparison that throws")

	audit.begin()
	audit.observe(1, 1, 1)
	raises(function()
		audit.finish(2)
	end, "only 1 of 2 values were validated", "a callback that never ran")

	audit.begin()
	audit.observe(1, 1, 1)
	audit.fail("call 2 arrived with 0 arguments, not 1")
	raises(function()
		audit.finish(1)
	end, "arrived with 0 arguments", "a wrong argument count")

	-- The first failure is the one reported.
	audit.begin()
	audit.observe(1, 1, 2)
	audit.observe(2, 1, 3)
	raises(function()
		audit.finish(2)
	end, "value 1 arrived changed", "the first failure")
end

-- The faults change the expectation only -----------------------------------------

do
	local list = { 1, { a = 2 }, "z" }
	for name, fault in Cases.faults do
		local changed = fault(list, 3)
		assert(list[1] == 1 and list[2].a == 2 and list[3] == "z", `{name} must not touch the input`)
		assert(changed ~= list, `{name} returns a copy`)
	end
end

-- The shared run loop, which Studio also uses ---------------------------------------

local function index(name: string): number
	for i, case in Cases.list do
		if case.name == name then
			return i
		end
	end
	error(`no case named {name}`)
end

local SEND = "Any input map, reliable"
local BROADCAST = "Any nested maps x1"
local SCALAR = "typed number x1"
local SRC = "src"

do
	local function env(fault: string?): any
		return {
			fault = fault,
			Vector3 = { new = function(x: number, y: number, z: number): any
				return { x = x, y = y, z = z }
			end },
			part = function(): any
				return {}
			end,
			player = function(i: number): any
				return { Name = "Player" .. i }
			end,
		}
	end
	local function load(): any
		local Load = require("../../benchmarks/lib/load")
		local root = Load.tree(SRC, false)()
		return { Protocol = root("Protocol"), Schema = root("Schema"), Config = root("Config") }
	end
	local celer = load()
	for _, name in { SEND, BROADCAST } do
		local case = Cases.list[index(name)]
		Paired.run(case.make, env(nil), { celer, celer }, 1, 1)
		raises(function()
			Paired.run(case.make, env("first"), { celer, celer }, 1, 1)
		end, "arrived changed", `Paired.run on {name}`)
	end
end

-- Real processes ----------------------------------------------------------------------

local function worker(name: string, mode: string, fault: string?)
	local args = { "run", "benchmarks/paired.luau", SRC, SRC, "--worker", tostring(index(name)), "--mode", mode, "--pairs", "1", "--warmups", "1" }
	if fault then
		table.insert(args, "--fault")
		table.insert(args, fault)
	end
	return process.exec("lune", args)
end

local function parent(group: string, name: string, mode: string, fault: string?)
	local args = { "run", "benchmarks/paired.luau", SRC, SRC, "--group", group, "--match", name, "--mode", mode, "--pairs", "1", "--warmups", "1" }
	if fault then
		table.insert(args, "--fault")
		table.insert(args, fault)
	end
	return process.exec("lune", args)
end

for _, row in { { SEND, "send" }, { BROADCAST, "broadcast" } } do
	local name, group = row[1], row[2]

	-- Passing controls, in both modes.
	for _, mode in { "interpreted", "native" } do
		local ok = worker(name, mode, nil)
		assert(ok.ok, `control worker ({name}, {mode}) failed:\n{ok.stderr}`)
		assert(not string.find(ok.stderr, "Signal listener error", 1, true), `control worker ({name}) warned:\n{ok.stderr}`)
	end
	local control = parent(group, name, "interpreted", nil)
	assert(control.ok, `control parent ({name}) failed:\n{control.stderr}`)

	-- Each fault fails the worker, and the parent reports the case.
	for _, fault in { "first", "last", "throw" } do
		local result = worker(name, "interpreted", fault)
		assert(not result.ok, `worker ({name}, fault {fault}) exited {result.code} with a wrong value`)
		local expected = if fault == "throw" then "comparing it raised" else "arrived changed"
		assert(string.find(result.stderr, expected, 1, true), `worker ({name}, fault {fault}) said:\n{result.stderr}`)
		assert(not string.find(result.stderr, "Signal listener error", 1, true), "the harness must not rely on listener errors")
	end
	local failed = parent(group, name, "interpreted", "first")
	assert(not failed.ok, `parent ({name}) exited {failed.code} after a worker failed`)
	assert(string.find(failed.stderr, name, 1, true), `the parent should name the case:\n{failed.stderr}`)
	assert(string.find(failed.stderr, "arrived changed", 1, true), `the parent should carry the diagnostic:\n{failed.stderr}`)
end

-- A fault on a value that cannot raise still fails.
do
	local result = worker(SCALAR, "interpreted", "throw")
	assert(not result.ok, "a scalar mismatch must fail the worker")
end

print("paired_validation.spec: a wrong decoded value fails the worker and the parent")
