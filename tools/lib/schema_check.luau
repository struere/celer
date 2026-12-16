--!strict
-- What tools/schema_check.luau does: registers a set of declarations with a
-- real copy of Celer, reads back what registration published, and compares two
-- such sets. Nothing here knows how Celer hashes a schema.

local fs = require("@lune/fs")
local luau = require("@lune/luau")

local Source = require("./celer_source")

-- What a server publishes for one event, which is what a client compares its
-- own registration with. `text` fields are only shown, never compared.
export type Event = {
	arguments: string,
	response: string?, -- nil for an event, a hash for a function
	unreliable: boolean,
	argumentsText: string?,
	responseText: string?,
}
export type Declarations = {
	path: string,
	version: string,
	source: string,
	events: { [string]: Event },
}
export type Finding = {
	name: string,
	verdict: "ok" | "added" | "incompatible",
	differences: { { property: string, server: string, client: string, check: string } },
}

local Check = {}

local function signal(): any
	local made = {}
	function made.Connect()
		return { Connected = true, Disconnect = function() end }
	end
	return made
end

-- Just enough of a DataModel for a server runtime to start and to publish its
-- registrations as attributes. No packet is ever sent.
local function fakeServer(): ({ [string]: any }, { [string]: any })
	local published: { [string]: any } = {}
	local function instance(className: string): any
		local made: any = { ClassName = className, children = {}, attributes = {} }
		function made.FindFirstChild(_self: any, _name: string): any
			return nil
		end
		function made.SetAttribute(self: any, key: string, value: any)
			self.attributes[key] = value
			if self.Name == "Reliable" then
				published[key] = value
			end
		end
		function made.GetAttribute(self: any, key: string): any
			return self.attributes[key]
		end
		made.OnServerEvent = signal()
		made.OnClientEvent = signal()
		return made
	end
	local services: { [string]: any } = {
		RunService = {
			IsServer = function()
				return true
			end,
			IsClient = function()
				return false
			end,
			Heartbeat = signal(),
			PostSimulation = signal(),
		},
		Players = {
			PlayerRemoving = signal(),
			GetPlayers = function()
				return {}
			end,
		},
		ReplicatedStorage = instance("ReplicatedStorage"),
	}
	local game = {
		GetService = function(_self: any, name: string): any
			return services[name] or error(`Celer asked for {name}, which this check does not provide`)
		end,
	}
	return { game = game, Instance = { new = instance }, warn = function() end }, published
end

-- There is no game here. Say so, rather than fail on an index of nil.
local function absent(name: string): any
	return setmetatable({}, {
		__index = function(_self: any, key: any)
			error(`there is no '{name}' here ({name}.{tostring(key)}); a declarations file may use only the Celer it is given`, 2)
		end,
	})
end

-- A declarations file: a module returning `function(Celer) ... end`. It may
-- require files beside it with "./name" or "../name", as Roblox and Lune both
-- allow.
local function loadDeclarations(path: string): (any) -> any
	local loaded: { [string]: any } = {}
	local function load(file: string): any
		if loaded[file] ~= nil then
			return loaded[file]
		end
		local dir = string.match(file, "^(.*)[/\\][^/\\]+$") or "."
		local env = Source.environment({
			game = absent("game"),
			script = absent("script"),
			workspace = absent("workspace"),
			require = function(target: any): any
				if type(target) ~= "string" or not string.match(target, "^%.%.?/") then
					error("a declarations file can only require files beside it, as \"./Name\"", 2)
				end
				local base = `{dir}/{target}`
				for _, candidate in { `{base}.luau`, `{base}/init.luau` } do
					if fs.isFile(candidate) then
						return load(candidate)
					end
				end
				error(`no module at {base}`, 2)
			end,
		})
		loaded[file] = luau.load(fs.readFile(file), { debugName = file, environment = env })()
		return loaded[file]
	end
	local declare = load(path)
	if type(declare) ~= "function" then
		error(`it returns {if declare == nil then "nothing" else `a {type(declare)}`}, not a function that takes Celer`, 0)
	end
	return declare
end

local function describe(celer: any, schemas: { any }): string?
	local schema = celer._Schema
	if type(schema) ~= "table" or type(schema.canonicalize) ~= "function" then
		return nil
	end
	local parts = {}
	for i, item in schemas do
		local ok, text = pcall(schema.canonicalize, item)
		if not ok then
			return nil
		end
		parts[i] = text
	end
	return if #parts == 0 then "nothing" else table.concat(parts, ", ")
end

-- Registers the declarations in `path` as a server running `copy` would. `visit`
-- gets that Celer and each list of schemas passed to `register` or `Response`.
function Check.collect(path: string, copy: Source.Copy, visit: ((celer: any, schemas: { any }) -> ())?): Declarations
	if not fs.isFile(path) then
		error(`no declarations file at {path}`, 0)
	end
	local globals, published = fakeServer()
	local celer = Source.run(copy, globals)
	local texts: { [string]: { arguments: string?, response: string? } } = {}

	-- The declarations get the real Celer. `register` and `Response` also note
	-- the schemas passed, for a report that shows more than hashes.
	local recording = setmetatable({}, { __index = celer })
	function recording.register(_self: any, name: string, ...: any): any
		local event = celer:register(name, ...)
		local text: { arguments: string?, response: string? } = { arguments = describe(celer, { ... }) }
		texts[name] = text
		if visit ~= nil then
			visit(celer, { ... })
		end
		local respond = event.Response
		event.Response = function(self: any, ...: any): any
			local result = respond(self, ...)
			text.response = describe(celer, { ... })
			if visit ~= nil then
				visit(celer, { ... })
			end
			return result
		end
		return event
	end

	local ok, problem = pcall(function()
		local declare = loadDeclarations(path)
		local thread = coroutine.create(declare)
		local resumed, err = coroutine.resume(thread, recording)
		if not resumed then
			error(err, 0)
		elseif coroutine.status(thread) ~= "dead" then
			error("it yielded; a declarations function must only register, and require its files at the top", 0)
		end
	end)
	if not ok then
		error(`{path}: {problem}`, 0)
	end

	local events: { [string]: Event } = {}
	for key, hash in published do
		local escaped = string.match(key, "^H_(.*)$")
		if escaped ~= nil then
			-- Celer writes every byte that is not a letter or a digit as _XX.
			local name = string.gsub(escaped, "_(%x%x)", function(hex: string): string
				return string.char(tonumber(hex, 16) :: number)
			end)
			local text: any = texts[name] or {}
			events[name] = {
				arguments = hash,
				response = published["R_" .. escaped],
				unreliable = published["U_" .. escaped] == true,
				argumentsText = text.arguments,
				responseText = text.response,
			}
		end
	end
	if next(events) == nil then
		error(`{path}: it registers no events`, 0)
	end
	return { path = path, version = tostring(celer.VERSION), source = copy.hash, events = events }
end

local function sortedNames(...: { [string]: any }): { string }
	local seen: { [string]: boolean } = {}
	local names = {}
	for _, set in { ... } do
		for name in set do
			if not seen[name] then
				seen[name] = true
				table.insert(names, name)
			end
		end
	end
	table.sort(names)
	return names
end

local function shown(hash: string, text: string?): string
	return if text ~= nil then `{text} [{hash}]` else `[{hash}]`
end

-- What a client built from `client` meets on a server running `server`.
function Check.compare(server: Declarations, client: Declarations): { Finding }
	local findings: { Finding } = {}
	for _, name in sortedNames(server.events, client.events) do
		local s, c = server.events[name], client.events[name]
		local finding: Finding = { name = name, verdict = "ok", differences = {} }
		local function differ(property: string, serverValue: string, clientValue: string, check: string)
			finding.verdict = "incompatible"
			table.insert(finding.differences, { property = property, server = serverValue, client = clientValue, check = check })
		end
		if s == nil then
			differ(
				"declaration",
				"missing",
				"declared",
				"the client's register waits for the server, forever unless ClientRegisterTimeout is set. Declare it on the server, or remove it from the client"
			)
		elseif c == nil then
			finding.verdict = "added"
		else
			if s.arguments ~= c.arguments then
				differ(
					"arguments",
					shown(s.arguments, s.argumentsText),
					shown(c.arguments, c.argumentsText),
					"pass the same schemas, in the same order, to register on both sides"
				)
			end
			if (s.response ~= nil) ~= (c.response ~= nil) then
				differ(
					"kind",
					if s.response ~= nil then "function" else "event",
					if c.response ~= nil then "function" else "event",
					"call :Response(...) on both sides or on neither. A function with no results still needs :Response()"
				)
			elseif s.response ~= nil and c.response ~= nil and s.response ~= c.response then
				differ(
					"response",
					shown(s.response, s.responseText),
					shown(c.response, c.responseText),
					"pass the same schemas, in the same order, to :Response on both sides"
				)
			end
			if s.unreliable ~= c.unreliable then
				differ(
					"channel",
					if s.unreliable then "unreliable" else "reliable",
					if c.unreliable then "unreliable" else "reliable",
					"call :Unreliable() on both sides or on neither"
				)
			end
		end
		table.insert(findings, finding)
	end
	return findings
end

-- The report, and whether the pair passes. With `exact`, an event only the
-- server has fails too.
function Check.report(server: Declarations, client: Declarations, exact: boolean): (string, boolean)
	local lines = {
		"Celer schema check: can this client use this server?",
		`  server  {server.path} (Celer {server.version}, source {string.sub(server.source, 1, 12)})`,
		`  client  {client.path} (Celer {client.version}, source {string.sub(client.source, 1, 12)})`,
		"",
	}
	local problems, added, total = 0, 0, 0
	for _, finding in Check.compare(server, client) do
		total += 1
		if finding.verdict == "ok" then
			table.insert(lines, `ok            {finding.name}`)
		elseif finding.verdict == "added" then
			added += 1
			table.insert(lines, `{if exact then "INCOMPATIBLE" else "added       "}  {finding.name}`)
			table.insert(lines, "    declaration: only the server has it")
			table.insert(lines, "    check: safe while the server never sends it to this client. If it does, the")
			table.insert(lines, "           client holds its other reliable calls behind it for up to 10 seconds")
		else
			problems += 1
			table.insert(lines, `INCOMPATIBLE  {finding.name}`)
			for _, difference in finding.differences do
				table.insert(lines, `    {difference.property}: server {difference.server}`)
				table.insert(lines, `    {string.rep(" ", #difference.property)}  client {difference.client}`)
				table.insert(lines, `    check: {difference.check}`)
			end
		end
	end
	table.insert(lines, "")
	if server.source ~= client.source then
		table.insert(lines, "The two sides run different Celer sources. Equal hashes do not show that both")
		table.insert(lines, "write the same bytes: see the upgrade guide, docs/UPGRADING.md.")
	end
	if exact then
		problems += added
	end
	local passed = problems == 0
	table.insert(
		lines,
		if passed
			then `PASS: {total - added} of {total} declarations match{if added > 0 then `, {added} only on the server` else ""}`
			else `FAIL: {problems} of {total} declarations are incompatible`
	)
	return table.concat(lines, "\n"), passed
end

return Check
