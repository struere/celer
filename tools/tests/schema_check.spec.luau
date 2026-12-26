-- Run from the repository root: lune run tools/tests/schema_check.spec.luau
-- tools/schema_check.luau as its users run it: a process, its exit code and its
-- report. Every verdict is also taken to a real server and client runtime, and
-- hashes to the fixed ones in tests/Spec/wire_compatibility.spec.luau.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")

local Check = require("../lib/schema_check")
local FakeNetwork = require("../../tests/Harness/FakeNetwork")
local Source = require("../lib/celer_source")
local Toolchain = require("../lib/toolchain")

local DIR = Toolchain.scratch("build/tool-tests/schema-check")
local EXAMPLE = "examples/player-state"

local function has(text: string, wanted: string, label: string)
	assert(string.find(text, wanted, 1, true), `{label}: expected "{wanted}" in:\n{text}`)
end

local function hasNot(text: string, unwanted: string, label: string)
	assert(not string.find(text, unwanted, 1, true), `{label}: did not expect "{unwanted}" in:\n{text}`)
end

local files = 0
local function declarations(body: string): string
	files += 1
	local path = `{DIR}/{files}.luau`
	fs.writeFile(path, `return function(Celer)\n\tlocal Data = Celer.Data\n{body}\nend\n`)
	return path
end

local function check(args: { string }, cwd: string?): (number, string, string)
	local tool = if cwd then process.cwd .. "/tools/schema_check.luau" else "tools/schema_check.luau"
	local result = process.exec("lune", { "run", tool, table.unpack(args) }, if cwd then { cwd = cwd } else nil)
	return result.code, result.stdout, result.stderr
end

-- What really happens when a client with `client` joins a server with `server`:
-- the names its registration refuses, and the names it waits for.
local current = Source.read("src")
local function realRefusals(server: string, client: string, serverCopy: any?, clientCopy: any?): { [string]: string }
	local net = FakeNetwork.new({ warn = function() end })
	net.addPlayer("Player1", true)
	local function start(copy: any, game: any): any
		return Source.run(copy, { game = game, task = net.task, os = net.os, Instance = net.Instance, warn = function() end })
	end
	local serverCeler = start(serverCopy or current, net.serverGame)
	local clientCeler = start(clientCopy or current, net.clientGame)
	local function declare(path: string, celer: any)
		local env = Source.environment({})
		luau.load(fs.readFile(path), { debugName = path, environment = env })()(celer)
	end
	declare(server, serverCeler)

	-- One event at a time, each on its own thread, so that one refusal or wait
	-- does not hide the next.
	local refused: { [string]: string } = {}
	local each = setmetatable({}, { __index = clientCeler })
	function each.register(_self: any, name: string, ...: any): any
		local schemas = table.pack(...)
		local chain: { any } = {}
		net.task.defer(function()
			refused[name] = "waits"
			local ok, err = pcall(function()
				local event = clientCeler:register(name, table.unpack(schemas, 1, schemas.n))
				for _, step in chain do
					event = event[step.method](event, table.unpack(step.args, 1, step.args.n))
				end
			end)
			refused[name] = if ok then nil :: any else tostring(err)
		end)
		local recorder = {}
		for _, method in { "Response", "Unreliable" } do
			recorder[method] = function(self: any, ...: any): any
				table.insert(chain, { method = method, args = table.pack(...) })
				return self
			end
		end
		return recorder
	end
	declare(client, each)
	for _ = 1, 10 do
		local ok, err = pcall(net.flushDeferred)
		if not ok then -- the deferred check of the modifiers, which names its events
			for name in string.gmatch(tostring(err), "event '([^']+)'") do
				refused[name] = tostring(err)
			end
		end
	end
	return refused
end

-- Runs the tool, and takes each verdict to the real runtimes.
local function agrees(label: string, server: string, client: string, incompatible: { string }): string
	local code, report, err = check({ "--server", server, "--client", client })
	assert(err == "", `{label}: {err}`)
	assert(code == (if #incompatible > 0 then 1 else 0), `{label}: exit {code}\n{report}`)
	local real = realRefusals(server, client)
	local listed = {}
	for name in string.gmatch(report, "INCOMPATIBLE  ([^\n]+)") do
		table.insert(listed, name)
	end
	assert(table.concat(listed, " ") == table.concat(incompatible, " "), `{label}: reported {table.concat(listed, " ")}`)
	for _, name in incompatible do
		assert(real[name] ~= nil, `{label}: the tool refuses '{name}' and Celer does not`)
		real[name] = nil
	end
	assert(next(real) == nil, `{label}: Celer refuses '{next(real)}' and the tool does not`)
	return report
end

-- 1. The example against itself, and against its intentional mismatch.
do
	local code, report = check({ "--server", `{EXAMPLE}/shared/Declarations.luau`, "--client", `{EXAMPLE}/shared/Declarations.luau` })
	assert(code == 0, report)
	has(report, "PASS: 5 of 5 declarations match", "example")

	local old = `{EXAMPLE}/old-client/Declarations.luau`
	report = agrees("old client", `{EXAMPLE}/shared/Declarations.luau`, old, { "Chat", "Move", "SetEmote", "Snapshot" })
	has(report, "Move\n    arguments: server v3 [", "what the server has")
	has(report, "client v3f16 [", "what the client has")
	has(report, "kind: server function", "event against function")
	has(report, "channel: server reliable\n             client unreliable", "both differences of one event")
	has(report, "Chat\n    declaration: server missing", "the missing side")
	has(report, "added         Correction", "an addition is not a failure")
	has(report, "FAIL: 4 of 6 declarations are incompatible", "summary")

	-- The guide prints this report. Only the source's own hash may go stale.
	local function unsourced(text: string): string
		return (string.gsub(string.gsub(text, "\r\n", "\n"), "source %x+", "source"))
	end
	local guide = unsourced(fs.readFile("docs/SCHEMA_CHECK.md"))
	has(guide, "```text\n" .. string.gsub(unsourced(report), "%s+$", "") .. "\n```", "docs/SCHEMA_CHECK.md")
end

-- 2. Order, and the ids it decides, do not matter; neither does what else a
-- declaration sets up. The report is the same either way and every time.
do
	local a = declarations([[
	Celer:register("First", Data.NumberU8)
	Celer:register("Second_name é", { hp = Data.NumberU16, name = Data.String }):SetRateLimit(5, 1)
	Celer:register("Third"):Response():SetResponseTimeout(3)]])
	local b = declarations([[
	Celer:register("Third"):Response()
	Celer:register("Second_name é", { name = Data.String, hp = Data.NumberU16 })
	Celer:register("First", Data.NumberU8)]])
	local _, forward = check({ "--server", a, "--client", b })
	local code, backward = check({ "--server", b, "--client", a })
	assert(code == 0, backward)
	local function body(report: string): string
		return string.match(report, "\n\n(.*)$") :: string
	end
	assert(body(forward) == body(backward), `the order changes the report:\n{forward}\n{backward}`)
	has(forward, "ok            First\nok            Second_name é\nok            Third\n", "sorted names, unescaped")
	local _, again = check({ "--server", a, "--client", b })
	assert(again == forward, "the same input gives the same report")
	agrees("reordered", a, b, {})
end

-- 3. One changed property at a time.
do
	local base = [[Celer:register("E", Data.NumberU8, Data.String)]]
	local changes: { any } = {
		{ "argument type", [[Celer:register("E", Data.NumberU16, Data.String)]], "arguments: server u8, str [" },
		{ "argument order", [[Celer:register("E", Data.String, Data.NumberU8)]], "client str, u8 [" },
		{ "argument count", [[Celer:register("E", Data.NumberU8)]], "client u8 [" },
		{ "no arguments", [[Celer:register("E")]], "client nothing [" },
		{ "a length limit", [[Celer:register("E", Data.NumberU8, Data.string(20))]], "client u8, str(20) [" },
		{ "channel", base .. ":Unreliable()", "channel: server reliable" },
		{ "a zero-result function", base .. ":Response()", "kind: server event" },
	}
	for _, change in changes do
		local a, b = declarations(base), declarations(change[2])
		has(agrees(change[1], a, b, { "E" }), change[3], change[1])
		agrees(`{change[1]}, the other way round`, b, a, { "E" })
	end

	local functions: { any } = {
		{ "Data.NumberU8", "Data.NumberU16", "response: server u8 [" },
		{ "Data.NumberU8", "", "client nothing [" },
		{ "Data.Boolean, Data.String", "Data.String, Data.Boolean", "response: server bool, str [" },
	}
	for _, pair in functions do
		local a = declarations(`Celer:register("F", Data.String):Response({pair[1]})`)
		local b = declarations(`Celer:register("F", Data.String):Response({pair[2]})`)
		local report = agrees(`response {pair[1]} against {pair[2]}`, a, b, { "F" })
		has(report, pair[3], "response")
		hasNot(report, "kind:", "both are functions")
		hasNot(report, "arguments:", "the arguments match")
	end

	-- Receive modes are the receiver's own business.
	agrees(
		"refilled and view",
		declarations([[Celer:register("R", { { a = Data.NumberU8 } }) Celer:register("V", { { a = Data.NumberU8 } })]]),
		declarations([[Celer:register("R", Data.refilled({ { a = Data.NumberU8 } })) Celer:register("V", Data.view({ a = Data.NumberU8 }))]]),
		{}
	)
end

-- 4. Direction. A name only the server has is an addition; one only the client
-- has leaves the client waiting. `--exact` refuses both.
do
	local small = declarations([[Celer:register("Old", Data.NumberU8)]])
	local large = declarations([[Celer:register("New", Data.NumberU8) Celer:register("Old", Data.NumberU8)]])
	local report = agrees("new server, old client", large, small, {})
	has(report, "added         New", "addition")
	has(report, "PASS: 1 of 2 declarations match, 1 only on the server", "addition")
	report = agrees("old server, new client", small, large, { "New" })
	has(report, "New\n    declaration: server missing", "required and absent")
	local code
	code, report = check({ "--server", large, "--client", small, "--exact" })
	assert(code == 1, report)
	has(report, "FAIL: 1 of 2 declarations are incompatible", "--exact")
end

-- 5. Input that cannot be checked exits 2, says why on stderr and prints no
-- verdict.
do
	local good = declarations([[Celer:register("E", Data.NumberU8)]])
	local function raw(text: string): string
		files += 1
		fs.writeFile(`{DIR}/{files}.luau`, text)
		return `{DIR}/{files}.luau`
	end
	local function refuses(label: string, wanted: string, args: { string })
		local code, out, err = check(args)
		assert(code == 2, `{label}: exit {code}\n{out}{err}`)
		assert(out == "", `{label}: a verdict was printed:\n{out}`)
		has(err, wanted, label)
	end
	local function bad(label: string, wanted: string, path: string)
		refuses(label, wanted, { "--server", good, "--client", path })
		refuses(label, `the server declarations are not usable.\n{path}`, { "--server", path, "--client", good })
	end
	bad("duplicate", "event 'Twice' is already registered", declarations([[Celer:register("Twice") Celer:register("Twice")]]))
	bad("no events", "registers no events", declarations(""))
	bad("bad schema", "invalid schema", declarations([[Celer:register("E", "NumberU8")]]))
	bad("unknown schema", "invalid schema", declarations([[Celer:register("E", { hp = Data.string, n = 5 })]]))
	bad("modifiers", "cannot be Unreliable", declarations([[Celer:register("E"):Unreliable():Response()]]))
	bad("yields", "it yielded", declarations([[coroutine.yield()]]))
	bad("uses the game", "there is no 'game' here (game.GetService)", declarations([[game:GetService("Players")]]))
	bad("uses script", "there is no 'script' here (script.Parent)", declarations([[require(script.Parent.Shapes)]]))
	bad("syntax", "", raw("return function(Celer"))
	bad("not a function", "it returns a table", raw("return {}"))
	bad("returns nothing", "", raw("local x = 1"))
	refuses("missing file", "no declarations file", { "--server", good, "--client", `{DIR}/missing.luau` })
	refuses("missing Celer", "no Celer source folder", { "--server", good, "--client", good, "--celer", `{DIR}/missing` })
	refuses("not Celer", "is not Celer", { "--server", good, "--client", good, "--client-celer", "tools" })
	refuses("no arguments", "--server is required", {})
	refuses("one side", "--client is required", { "--server", good })
	refuses("no value", "--client needs a path", { "--server", good, "--client" })
	refuses("no value before a flag", "--server needs a path", { "--server", "--client", good })
	refuses("twice", "given twice", { "--server", good, "--server", good, "--client", good })
	refuses("unknown", "unknown argument --sever", { "--sever", good })
	local code, out = check({ "--help" })
	assert(code == 0 and string.find(out, "Usage:", 1, true), "help")
end

-- 6. From a game's own folder, with declarations split over files, and with
-- Celer as the built model instead of its source.
do
	fs.writeDir(`{DIR}/game/net`)
	fs.writeFile(`{DIR}/game/net/Shapes.luau`, "return function(Data) return { hp = Data.NumberU16 } end\n")
	fs.writeFile(
		`{DIR}/game/net/init.luau`,
		'local shapes = require("./Shapes")\nreturn function(Celer)\n\tCeler:register("Hit", shapes(Celer.Data))\nend\n'
	)
	local game = `{DIR}/game`
	local code, out, err = check({ "--server", "net/init.luau", "--client", "net/init.luau" }, game)
	assert(code == 0, `{out}{err}`)
	has(out, "PASS: 1 of 1", "another working folder")

	local function module(name: string, path: string, parent: any?): any
		local made = roblox.Instance.new("ModuleScript") :: any
		made.Name = name
		made.Source = fs.readFile(if fs.isDir(path) then `{path}/init.luau` else path)
		made.Parent = parent
		if fs.isDir(path) then
			for _, entry in fs.readDir(path) do
				if entry ~= "init.luau" then
					module((string.gsub(entry, "%.luau$", "")), `{path}/{entry}`, made)
				end
			end
		end
		return made
	end
	fs.writeFile(`{game}/Celer.rbxm`, roblox.serializeModel({ module("Celer", "src") }))
	code, out, err = check({ "--server", "net/init.luau", "--client", "net/init.luau", "--celer", "Celer.rbxm" }, game)
	assert(code == 0, `{out}{err}`)
	local config = string.gsub(fs.readFile("src/Config.luau"), "\r\n", "\n")
	for label, ending in { lf = "\n", crlf = "\r\n" } do
		fs.copy("src", `{game}/{label}`)
		fs.writeFile(`{game}/{label}/Config.luau`, (string.gsub(config, "\n", ending)))
		assert(Source.read(`{game}/{label}`).hash == current.hash, `{label}: line endings do not make another Celer`)
	end
	assert(Source.read(`{game}/Celer.rbxm`).hash == current.hash, "a model is identified by its sources, as a folder is")
end

-- 7. The hashes are Celer's own: those fixed by hand in the wire fixtures.
do
	local fixture = string.gsub(fs.readFile("tests/Spec/wire_compatibility.spec.luau"), "\r\n", "\n")
	local body = string.match(fixture, "local function register%(celer%)(.-)\nend\n")
	assert(body, "the wire fixture's declarations")
	local path = `{DIR}/wire.luau`
	fs.writeFile(path, `return function(celer){body}\nend\n`)
	local collected = Check.collect(path, current)
	local seen = 0
	for kind, name, hash in string.gmatch(fixture, 'GetAttribute%("([HR])_(%w+)"%) == "(%x+)"') do
		local event = collected.events[name]
		assert((if kind == "H" then event.arguments else event.response) == hash, `{kind}_{name}`)
		seen += 1
	end
	assert(seen == 5, `found {seen} fixed hashes`)
	assert(collected.events.Mask.unreliable and not collected.events.Delta.unreliable, "channel")
	assert(collected.events.Query.response ~= nil and collected.events.Delta.response == nil, "kind")
end

-- 8. Data.literal hashes differ between 0.1.2 and this source, each computed by
-- its own version. The old one's Schema module is a verbatim copy, and the
-- unchanged control must agree.
do
	local OLD = "tools/tests/fixtures/celer-0.1.2"
	local PINNED = {
		Schema = "6efe8108d56df94d7610485088d2ff12eec99f44c35297833ae03bfb2dad46fb",
		Config = "84061825f5b65b9e30cd2ba8d40644d3d4cedf13689c43e769a025dfe938cef7",
	}
	local function oldModule(name: string): string
		local source = string.gsub(fs.readFile(`{OLD}/{name}.luau`), "\r\n", "\n")
		assert(serde.hash("sha256", source) == PINNED[name], `{OLD}/{name}.luau is not the tagged file`)
		return source
	end
	local config = luau.load(oldModule("Config"), { environment = Source.environment({}) })()
	local oldSchema = luau.load(oldModule("Schema"), {
		environment = Source.environment({
			script = { Parent = { Config = "Config" } },
			require = function()
				return config
			end,
		}),
	})()
	local newSchema = Source.run(current, {})._Schema
	assert(oldSchema ~= newSchema, "two implementations")

	local function hashes(schema: any, make: (any) -> any): string
		return schema.hashSchemas({ make(schema.Data) })
	end
	local function literal(Data: any): any
		return Data.literal("none", "wave", "sit")
	end
	local function control(Data: any): any
		return { id = Data.NumberU16, at = Data.Vector3F32, note = Data.optional(Data.string(20)) }
	end
	local old, new = hashes(oldSchema, literal), hashes(newSchema, literal)
	assert(old ~= new, `Data.literal kept its hash {old}`)
	assert(hashes(oldSchema, control) == hashes(newSchema, control), "the control changed")
	print(`Data.literal("none", "wave", "sit"): {old} in 0.1.2, {new} now; control unchanged`)

	-- The whole release through the tool, where Git has the tag.
	local tag = `{DIR}/v0.1.2`
	local listed, listing = pcall(process.exec, "git", { "ls-tree", "--full-tree", "-r", "--name-only", "v0.1.2", "src" })
	if not listed or not listing.ok then
		print("skipped: no v0.1.2 tag here, so the whole release was not run through the tool")
	else
		for path in string.gmatch(listing.stdout, "[^\r\n]+") do
			fs.writeDir(`{tag}/{string.match(path, "^(.*)/")}`)
			fs.writeFile(`{tag}/{path}`, Toolchain.check("git", { "show", `v0.1.2:{path}` }).stdout)
		end
		local shared = `{EXAMPLE}/shared/Declarations.luau`
		local code, report = check({ "--server", shared, "--client", shared, "--client-celer", `{tag}/src` })
		assert(code == 1, report)
		has(report, "INCOMPATIBLE  Snapshot", "the event with a Data.literal")
		has(report, "FAIL: 1 of 5 declarations are incompatible", "and only that one")
		has(report, "run different Celer sources", "a warning about what hashes cannot show")
		local real = realRefusals(shared, shared, nil, Source.read(`{tag}/src`))
		assert(real.Snapshot ~= nil, "a real 0.1.2 client is refused")
		real.Snapshot = nil
		assert(next(real) == nil, `and refused nothing else: {next(real)}`)
	end
end

fs.removeDir(DIR)
print("schema_check.spec: verdicts, exit codes and reports match real registration")
