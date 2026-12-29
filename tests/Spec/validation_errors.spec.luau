--!strict
-- Invalid calls should identify the public caller even when -O2 inlines a validator.
local FakeNetwork = require("../Harness/FakeNetwork")
local Gate = require("../Harness/Gate")
local Loader = require("../Harness/Loader")
local Enum = require("@lune/roblox").Enum

local finished = Gate.watchdog()

local function raises(message: string, invoke: ((() -> ()) -> ()))
	local source, line
	local ok, problem = pcall(invoke, function()
		source, line = debug.info(2, "sl")
	end)
	local expected = `:{line}: Celer: {message}`
	assert(not ok and type(problem) == "string", `expected {expected}, got {tostring(problem)}`)
	assert(string.sub(problem, -#expected) == expected, `expected {expected}, got {problem}`)
	local caller = (source :: string):match("[^/\\]+$")
	assert(caller and string.find(problem, caller, 1, true), `expected caller {source}, got {problem}`)
end

local pair = FakeNetwork.createPair()
local server, client = pair.server, pair.client
local config, D = server.Config, server.Data
local function registerError(key: string, value: any, message: string)
	local previous = config[key]
	config[key] = value
	raises(`Config.{key} must be {message}`, function(mark)
		mark() server:register("Invalid")
	end)
	config[key] = previous
end

for _, key in {
	"MaxStringLength", "MaxBufferLength", "MaxArrayLength", "MaxMapLength",
	"MaxInstancesPerPacket", "MaxEarlyQueueSeconds", "IdleReleaseFrames",
} do
	registerError(key, -1, ">= 0, got -1")
	registerError(key, 0 / 0, "a number")
end
for _, key in { "MaxPacketSize", "MaxUnreliablePacketSize", "DefaultResponseTimeout" } do
	registerError(key, 0, "> 0, got 0")
	registerError(key, math.huge, "a finite number")
end
for _, key in { "MaxCallsPerFrame", "MaxBytesPerFrame" } do
	registerError(key, 0, "> 0, got 0")
	registerError(key, "bad", "a number")
end
for _, key in { "InitialQueueCapacity", "LargeBufferThreshold" } do
	registerError(key, -1, ">= 0, got -1")
	registerError(key, math.huge, "a finite number")
end
registerError("MaxSchemaDepth", 0, ">= 1, got 0")
registerError("MaxSchemaDepth", math.huge, "a finite number")
registerError("MaxAnyNodes", 0, ">= 1, got 0")
registerError("MaxAnyNodes", 0 / 0, "a number")
registerError("FastPathMode", "bad", '"auto", "string", or "loop", got bad')
registerError("BoolDecodeMode", "bad", '"auto", "rows", or "btest", got bad')
registerError("BoolEncodeMode", "bad", '"auto", "tree", or "branch", got bad')
registerError("U8EncodeMode", "bad", '"auto", "char", "lut", or "loop", got bad')
registerError("KeepSchemas", 1, "a boolean, got number")
registerError("CompiledCodecs", true, "a table or nil, got boolean")
raises("unknown Config field 'Unexpected'", function(mark) mark() config.Unexpected = true end)

raises("event name must be a non-empty string", function(mark) mark() server:register("") end)
local longName = string.rep("a", 99)
raises(`escaped attribute name for '{longName}' exceeds 100 characters`, function(mark)
	mark() server:register(longName)
end)
raises("invalid schema of type 'number'", function(mark) mark() server:register("InvalidSchema", { nested = 7 }) end)
local event = server:register("Existing", D.NumberU8)
raises("event 'Existing' is already registered", function(mark) mark() server:register("Existing") end)

client.Config.ClientRegisterTimeout = false
raises("Config.ClientRegisterTimeout must be a positive number of seconds or nil", function(mark)
	mark() client:register("NoId")
end)
assert(client._runtime._eventsByName.NoId == nil, "invalid registration leaked its name")
client.Config.ClientRegisterTimeout = nil
raises("event 'Existing' is not marked Unreliable on the server", function(mark)
	local counterpart = client:register("Existing", client.Data.NumberU8)
	mark() counterpart:Unreliable()
end)

for _, schemas in { {}, { D.NumberU8 }, { D.String }, { D.String, D.NumberU8 },
	{ D.NumberU8, D.NumberU8, D.NumberU8 }, table.create(4, D.NumberU8),
	table.create(5, D.NumberU8), table.create(6, D.NumberU8) } do
	local fire = server:register(`Fire{server._runtime._nextEventId}`, table.unpack(schemas))
	raises("FireClient expected a Player, got nil", function(mark) mark() fire:FireClient(nil) end)
	raises("FireClient expected a Player, got number", function(mark) mark() fire:FireClient(3) end)
	raises("FireClients expected a table of Players, got string", function(mark) mark() fire:FireClients("bad") end)
	raises("FireClients expected a Player, got number", function(mark) mark() fire:FireClients({ 3 }) end)
end

-- Reading the value can run user code that changes the list, so a bad recipient can
-- turn up after the first one was written.
for name, field in { Fixed = D.NumberU8, Variable = D.String } do
	local fire = server:register(`ListChanged{name}`, { a = field })
	local targets: { any } = { pair.player1, pair.player1 }
	local value = setmetatable({}, {
		__index = function(_, key)
			targets[2] = 3
			return if key ~= "a" then nil elseif name == "Fixed" then 1 else "x"
		end,
	})
	raises("FireClients expected a Player, got number", function(mark) mark() fire:FireClients(targets, value) end)
end

raises("SetRateLimit maxCalls must be a non-negative number", function(mark) mark() event:SetRateLimit(-1) end)
raises("SetRateLimit windowSeconds must be positive", function(mark) mark() event:SetRateLimit(1, math.huge) end)
raises("SetResponseTimeout seconds must be a positive number", function(mark) mark() event:SetResponseTimeout(0) end)
raises("invalid schema of type 'number'", function(mark) mark() event:Response(10) end)
event:Response(D.Boolean)
raises("Response has already been configured on 'Existing'", function(mark) mark() event:Response() end)
raises("event 'Existing' cannot be Unreliable after Response", function(mark) mark() event:Unreliable() end)
local unreliable = server:register("Unreliable"):Unreliable()
raises("function 'Unreliable' cannot be Unreliable", function(mark) mark() unreliable:Response() end)
for n = 0, 4 do
	local invoke = server:register(`Invoke{n}`, table.unpack(table.create(n, D.NumberU8))):Response(D.Boolean)
	raises("InvokeClient expected a Player, got nil", function(mark) mark() invoke:InvokeClient(nil) end)
	raises("InvokeClient expected a Player, got number", function(mark) mark() invoke:InvokeClient(3) end)
	raises("TryInvokeClient expected a Player, got nil", function(mark) mark() invoke:TryInvokeClient(nil) end)
	raises("TryInvokeClient expected a Player, got number", function(mark) mark() invoke:TryInvokeClient(3) end)
end
raises("no event 'Missing' is registered", function(mark) mark() server:measure("Missing") end)
raises("measure takes an event from Celer:register, or its name", function(mark) mark() server:measure({}) end)
raises("invalid schema of type 'number'", function(mark) mark() server:measureSchema(10, 10) end)

local cycle = {}
cycle.self = cycle
local schemaCases: { { any } } = {
	{ "Data.any expects an options table", function(mark) mark() D.any(1) end },
	{ "unknown Data.any option 'other'", function(mark) mark() D.any({ other = true }) end },
	{ 'Data.any unsupported must be "error" or "nil", got bad', function(mark) mark() D.any({ unsupported = "bad" }) end },
	{ "Data.any enums must be a list of 1..64 Enums", function(mark) mark() D.any({ enums = {} }) end },
	{ "Data.any enums must be a list without gaps", function(mark) mark() D.any({ enums = { Enum.KeyCode, extra = true } }) end },
	{ "Data.any enums[1] must be an Enum such as Enum.KeyCode, got number", function(mark) mark() D.any({ enums = { 3 } }) end },
	{ "Data.any lists Enum.KeyCode twice", function(mark) mark() D.any({ enums = { Enum.KeyCode, Enum.KeyCode } }) end },
	{ "schema exceeds maximum nesting depth (possible cycle)", function(mark) mark() D.optional(cycle) end },
	{ "invalid schema of type 'number'", function(mark) mark() D.array({ deep = { inner = 3 } }, 10) end },
	{ "empty table is not a valid schema", function(mark) mark() D.map({}, D.Boolean, 2) end },
	{ "invalid struct key of type 'number' (expected string)", function(mark) mark() D.map(D.NumberU8, { D.Boolean, D.Boolean }, 2) end },
	{ "Data.literal requires at least one option", function(mark) mark() D.literal() end },
	{ "Data.literal options cannot be nil", function(mark) mark() D.literal("a", nil) end },
	{ "Data.literal options cannot be NaN", function(mark) mark() D.literal(0 / 0) end },
	{ "duplicate option 'a' in Data.literal", function(mark) mark() D.literal("a", "a") end },
	{ "Data.flags requires 1..32 names", function(mark) mark() D.flags() end },
	{ "Data.flags names must be non-empty strings", function(mark) mark() D.flags("") end },
	{ "duplicate name 'a' in Data.flags", function(mark) mark() D.flags("a", "a") end },
	{ "Data.fixed min must be a finite number", function(mark) mark() D.fixed(-math.huge, 1, 8) end },
	{ "Data.fixed max must be a finite number", function(mark) mark() D.fixed(0, math.huge, 8) end },
	{ "Data.fixed requires min < max", function(mark) mark() D.fixed(0, 0, 8) end },
	{ "Data.fixed bits must be 8, 16, or 32", function(mark) mark() D.fixed(0, 1, 9) end },
	{ "Data.fixed range cannot be represented finitely", function(mark) mark() D.fixed(-1e308, 1e308, 8) end },
	{ "Data.string maxLen must be a non-negative integer", function(mark) mark() D.string(-1) end },
	{ "Data.buffer maxLen must be a non-negative integer", function(mark) mark() D.buffer(0.5) end },
	{ "Data.array maxLen must be an integer in 0..65535", function(mark) mark() D.array(D.Boolean, 65536) end },
	{ "Data.array minLen must be an integer in 0..maxLen", function(mark) mark() D.array(D.Boolean, 1, 2) end },
	{ "Data.map maxLen must be an integer in 0..65535", function(mark) mark() D.map(D.NumberU8, D.Boolean, -1) end },
	{ "Data.tuple requires at least one schema", function(mark) mark() D.tuple() end },
	{ "invalid schema of type 'boolean'", function(mark) mark() D.tuple(D.Boolean, true) end },
	{ "Data.union tagField must be a non-empty string", function(mark) mark() D.union("", {}) end },
	{ "Data.union variants must be a table", function(mark) mark() D.union("tag", 1) end },
	{ "Data.union variant key must be string, got number", function(mark) mark() D.union("tag", { {} }) end },
	{ "Data.union variant 'v' must be a struct table or empty table", function(mark) mark() D.union("tag", { v = D.Boolean }) end },
	{ "Data.union variant 'v' has non-string key", function(mark) mark() D.union("tag", { v = { D.Boolean } }) end },
	{ "Data.union variant 'v' field collides with tagField 'tag'", function(mark) mark() D.union("tag", { v = { tag = D.Boolean } }) end },
	{ "Data.union requires 1..256 variants", function(mark) mark() D.union("tag", {}) end },
	{ "Data.oneOf requires 2..256 variants", function(mark) mark() D.oneOf(D.Boolean) end },
	{ "Data.oneOf variant 1 cannot be 'optional': wrap the whole Data.oneOf in Data.optional instead", function(mark)
		mark() D.oneOf(D.optional(D.Boolean), D.String)
	end },
	{ "Data.Any must be the last Data.oneOf variant", function(mark) mark() D.oneOf(D.Any, D.String) end },
	{ "Data.columns requires a string-keyed struct schema", function(mark) mark() D.columns(D.Boolean) end },
	{ "Data.columns maxLen must be an integer in 0..65535", function(mark) mark() D.columns({ a = D.Boolean }, -1) end },
	{ "Data.refilled array element must be a struct schema", function(mark) mark() D.refilled({ D.Boolean }) end },
	{ "Data.refilled array element must be a struct schema", function(mark) mark() D.refilled(D.array(D.Boolean, 3)) end },
	{ "Data.refilled requires a struct or array-of-struct schema", function(mark) mark() D.refilled(D.Boolean) end },
	{ "Data.view requires a fixed-size struct schema", function(mark) mark() D.view(D.Boolean) end },
	{ "Data.view maxLen must be an integer in 0..65535", function(mark) mark() D.view({ a = D.Boolean }, -1) end },
}
for _, case in schemaCases do
	raises(case[1], case[2])
end

raises("Data.view requires a fixed-size struct schema (all fields must have fixed byte size)", function(mark)
	local schema = D.view({ text = D.String })
	mark() server:register("VariableView", schema)
end)
for _, field in { D.NumberU8, D.NumberU16 } do
	local codec = server._Compiler.compileType(D.view({ value = field }), config)
	local buf = buffer.create(8)
	local limit = codec.encode(buf, 0, { { value = 21 } }, {})
	local view = codec.decode(buf, 0, limit, {})
	raises("view index 0 out of bounds 1..1", function(mark) mark() view:get(0, "value") end)
	raises("unknown field 'unknown' on view", function(mark) mark() view:get(1, "unknown") end)
	raises("view index 0 out of bounds 1..1", function(mark) mark() view:readInto(0, {}) end)
	for _, stray in { "x", 0, 9 } :: { any } do
		raises("view index 0 out of bounds 1..1", function(mark) mark() view:readInto(0, {}, stray) end)
	end
	raises("view index 0 out of bounds 1..1", function(mark) mark() view:toTable(0) end)
	raises("View:each requires at least one field name", function(mark) mark() view:each() end)
	raises("unknown field 'unknown' on view", function(mark) mark() view:each("value", "unknown") end)
end

-- A generated codec module of the wrong format, or one that no longer matches.
config.CompiledCodecs = { _format = 0, structs = {} }
local function compiledError(pattern: string)
	local line
	local ok, problem = pcall(function()
		line = debug.info(1, "l") + 1
		server:register("Generated", { a = D.NumberU8 })
	end)
	assert(not ok and string.find(problem, `validation_errors.spec:{line}: Celer: {pattern}`), tostring(problem))
end
compiledError("Config%.CompiledCodecs is not a format %d+ module")
local canonical = server._Schema.canonicalize({ a = D.NumberU8 })
config.CompiledCodecs = { _format = 1, structs = { [canonical] = {} } }
compiledError("Config%.CompiledCodecs does not match the runtime codec of ")
config.CompiledCodecs = nil

local standalone = Loader.new():require("src/init.luau")
raises("Roblox DataModel (game) is required to register events", function(mark) mark() standalone:register("Any") end)
raises("Roblox DataModel (game) is required to flush queues", function(mark) mark() standalone:flush() end)
raises("Roblox DataModel (game) is required to measure events", function(mark) mark() standalone:measure("Any") end)
raises("Roblox DataModel (game) is required to read stats", function(mark) mark() standalone:stats() end)
-- Errors the client raises when its definitions do not match the server's, and
-- the ones found while compiling a schema for an event.
do
	local other = FakeNetwork.createPair()
	local s, c = other.server, other.client
	local function problemAt(invoke: () -> ()): (string, string)
		local ok, problem = pcall(invoke)
		assert(not ok and type(problem) == "string", `expected an error at line {debug.info(invoke, "l")}, got {tostring(problem)}`)
		return problem, (string.match(problem, "validation_errors%.spec:(%d+): Celer: ") or "none")
	end
	local function atCaller(pattern: string, invoke: () -> ())
		local first = debug.info(invoke, "l") :: number
		local problem, line = problemAt(invoke)
		assert(string.find(problem, pattern), `expected {pattern}, got {problem}`)
		assert(tonumber(line) == first + 1, `expected line {first + 1}, got {problem}`)
	end

	s:register("Args", s.Data.NumberU8)
	s:register("Reply", s.Data.NumberU8):Response(s.Data.NumberU8)
	local refused
	atCaller("schema mismatch for event 'Args'", function()
		c:register("Args", c.Data.String)
	end)
	local reply = c:register("Reply", c.Data.NumberU8)
	atCaller("response schema mismatch for 'Reply'", function()
		reply:Response(c.Data.String)
	end)
	refused = reply
	atCaller("response schema mismatch for 'Reply'", function()
		refused:FireServer(1)
	end)

	atCaller("Data%.oneOf variant 2 can never be chosen: an earlier", function()
		s:register("Twice", s.Data.oneOf(s.Data.Boolean, s.Data.Boolean))
	end)
	atCaller("Data%.oneOf variant 2 can never be chosen: only one table", function()
		s:register("Tables", s.Data.oneOf({ a = s.Data.Boolean }, { b = s.Data.Boolean }))
	end)

	for i = s._runtime._nextEventId, 255 do
		s:register(`Filler{i}`)
	end
	atCaller("maximum 255 registered events exceeded", function()
		s:register("OneTooMany")
	end)
end

finished()
print("validation_errors.spec: passed")
