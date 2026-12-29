--!strict
-- One compiled codec per Data.Any descriptor: what is shared, what must not be,
-- settings changed between registrations, and what is released.

local FakeNetwork = require("../Harness/FakeNetwork")
local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")
local Enum = roblox.Enum

local loader = Loader.new()
local Celer = loader:require("src/init.luau")
local Dynamic = loader:require("src/Codecs/Dynamic.luau")
local Data, Config, Codecs, Compiler, Schema = Celer.Data, Celer.Config, Celer._Codecs, Celer._Compiler, Celer._Schema

local work = buffer.create(1048576)

local function compile(schema: any): any
	return Compiler.compileType(schema, Config)
end

local function encodes(codec: any, value: any): string
	local n = codec.encode(work, 0, value, {})
	return buffer.readstring(work, 0, n)
end

local function refuses(codec: any, value: any, fragment: string)
	local ok, err = pcall(codec.encode, work, 0, value, {})
	assert(not ok and string.find(tostring(err), fragment, 1, true), `expected "{fragment}", got {err}`)
end

-- Reading a weak entry leaves it in a register of the reader, where a collection finds it.
-- The unused `...` keeps this from being inlined, so that is never the loop's own frame.
local function cleared(weak: { any }, ...: any): boolean
	return weak[1] == nil
end

-- Returns once a full collection has cleared an otherwise unused weak entry.
local function collect()
	for _ = 1, 3 do
		local weak = setmetatable({ {} }, { __mode = "v" }) :: any
		for _ = 1, 4000000 do
			local _ = table.create(64, false)
			if cleared(weak) then
				break
			end
		end
		assert(cleared(weak), "nothing was collected")
	end
end

-- 1. The same descriptor gives the same codec wherever it is used.
do
	local any = Data.any({ enums = { Enum.KeyCode }, unsupported = "nil" })
	local codec = compile(any)
	assert(compile(any) == codec, "compiled again")
	assert(Compiler.compileTuple({ any, any }, Config).codecs[2] == codec, "in a tuple")
	assert(compile(Data.Any) == compile(Data.Any) and compile(Data.Any) ~= codec, "Data.Any has its own")
	assert(compile(Data.any({})) == compile(Data.Any), "Data.any without options is Data.Any")
	-- Nested uses call the shared functions: count the Any codecs made.
	local made = 0
	local real = Dynamic.compileAny
	Dynamic.compileAny = function(...: any): any
		made += 1
		return real(...)
	end
	local fresh = Data.any({ unsupported = "nil" })
	compile({ a = fresh, b = { fresh }, c = Data.optional(fresh), d = Data.map(Data.String, fresh, 8), e = Data.tuple(fresh, Data.oneOf(Data.NumberU8, fresh)) })
	assert(made == 1, `one descriptor was compiled {made} times`)
	Dynamic.compileAny = real
end

-- 2. Descriptors that differ in behaviour never share, also when the schema hash
-- is the same.
do
	local strict, lenient = Data.Any, Data.any({ unsupported = "nil" })
	assert(Schema.hashSchemas({ strict }) == Schema.hashSchemas({ lenient }), "unsupported is not part of the hash")
	assert(encodes(compile(lenient), print) == "\0", "nil for a function")
	refuses(compile(strict), print, "cannot send a function")
	assert(encodes(compile(lenient), print) == "\0", "still nil")

	local ab = Data.any({ enums = { Enum.KeyCode, Enum.Material } })
	local ba = Data.any({ enums = { Enum.Material, Enum.KeyCode } })
	local value = Enum.KeyCode.E
	assert(string.byte(encodes(compile(ab), value)) == 64, "KeyCode first")
	assert(string.byte(encodes(compile(ba), value)) == 65, "KeyCode second")
	assert(compile(ab) ~= compile(ba), "enum order")
end

-- 3. Every setting that changes the codec gives a new one; a codec made before
-- the change keeps its limits.
do
	local deep: any = {}
	for _ = 1, 4 do
		deep = { deep }
	end
	local many = {}
	for i = 1, 6 do
		many["k" .. i] = true
	end
	local cases: { { any } } = {
		{ "MaxStringLength", 4, "hello", "string length" },
		{ "MaxBufferLength", 4, buffer.create(5), "buffer length" },
		{ "MaxArrayLength", 4, { 1, 2, 3, 4, 5 }, "array length" },
		{ "MaxMapLength", 4, many, "map size" },
		{ "MaxInstancesPerPacket", 0, roblox.Instance.new("Part"), "side list limit" },
		{ "MaxSchemaDepth", 3, deep, "nesting exceeds" },
		{ "MaxAnyNodes", 4, { 1, 2, 3, 4, 5 }, "more than" },
	}
	for _, case in cases do
		local key, low, value, fragment = case[1], case[2], case[3], case[4]
		local any = Data.any({ unsupported = "nil" })
		local before = compile(any)
		local bytes = encodes(before, value)
		local saved = Config[key]
		Config[key] = low
		local limited = compile(any)
		assert(limited ~= before, `{key} changed, same codec`)
		refuses(limited, value, fragment)
		assert(encodes(before, value) == bytes, `{key}: a codec made earlier changed`)
		Config[key] = saved
		local after = compile(any)
		assert(encodes(after, value) == bytes, `{key}: restored`)
		refuses(limited, value, fragment)
		assert(compile(any) == after, `{key}: shared again`)
	end
	-- Settings of other codecs do not matter to this one.
	local any = Data.any({ unsupported = "nil" })
	local codec = compile(any)
	Config.FastPathMode = "loop"
	assert(compile(any) == codec, "FastPathMode is not used by Data.Any")
	Config.FastPathMode = "auto"
end

-- 4. The vector builtin is part of the key.
do
	local hints = Codecs.getHints(Config)
	local other = table.clone(hints)
	other.hasVector3Builtin = not hints.hasVector3Builtin
	assert(Codecs.compile(Data.Any, Config, hints) ~= Codecs.compile(Data.Any, Config, other), "hasVector3Builtin")
end

-- 5. A descriptor table that can still be edited is never remembered.
do
	local editable = { [Schema.KEY] = "any" } :: any
	refuses(compile(editable), print, "cannot send a function")
	editable.unsupportedNil = true
	assert(encodes(compile(editable), print) == "\0", "the edit is seen")
end

-- 6. Copies of the module share nothing.
do
	local other = Loader.new():require("src/init.luau")
	assert(compile(Data.Any) ~= other._Compiler.compileType(other.Data.Any, other.Config), "across modules")
end

-- 7. Nothing is held for a descriptor that is gone, or for settings replaced.
do
	local weak = setmetatable({}, { __mode = "v" }) :: any
	;(function()
		local any = Data.any({ enums = { Enum.KeyCode } })
		weak.descriptor, weak.codec = any, compile(any)
	end)()
	local kept = Data.any({ unsupported = "nil" })
	;(function()
		for i = 1, 8 do
			Config.MaxAnyNodes = 100 + i
			weak["setting" .. i] = compile(kept)
		end
		Config.MaxAnyNodes = 8192
		compile(kept)
	end)()
	collect()
	assert(weak.descriptor == nil, "an unused descriptor is held")
	assert(weak.codec == nil, "the codec of an unused descriptor is held")
	for i = 1, 8 do
		assert(weak["setting" .. i] == nil, "a codec for replaced settings is held")
	end
end

-- 8. A codec outlives its descriptor for as long as something uses it.
do
	local weak = setmetatable({}, { __mode = "v" }) :: any
	local codec = (function()
		local any = Data.any({ enums = { Enum.KeyCode } })
		weak[1] = any
		return compile(any)
	end)()
	collect()
	assert(weak[1] == nil, "the codec holds its descriptor")
	assert(encodes(codec, Enum.KeyCode.E) == "\64\101\0", "still works")
end

-- 9. Events over the network: requests, responses and nested uses of one
-- descriptor, a setting changed between registrations, nested sends and yields.
do
	local pair = FakeNetwork.createPair()
	local server, client, net = pair.server, pair.client, pair.net
	local s, c = {}, {}
	for _, side in { { server, s }, { client, c } } do
		local celer, events = side[1], side[2] :: any
		local D = celer.Data
		local any = D.any({ unsupported = "nil" })
		events.plain = celer:register("Plain", any)
		events.nested = celer:register("Nested", { v = any }, { any })
		events.other = celer:register("Other", any, any):Unreliable()
		events.ask = celer:register("Ask", any):Response(any, any)
		assert(events.plain._argsCodec.codecs[1] == events.ask._respCodec.codecs[2], "request and response share")
		celer.Config.MaxStringLength = 4
		events.short = celer:register("Short", any)
		assert(events.short._argsCodec.codecs[1] ~= events.plain._argsCodec.codecs[1], "not after a change")
		celer.Config.MaxStringLength = 16384
	end
	net.flushDeferred()

	local log = {}
	local held: { thread } = {}
	s.plain.OnServerEvent:Connect(function(player, value)
		table.insert(log, value)
		if value.reply then
			-- A send from a listener, while the packet that started it is read.
			s.plain:FireClient(player, { echo = value.reply })
			table.insert(held, coroutine.running())
			coroutine.yield()
			assert(value.list[2] == 2, "a held value was changed by a later call")
			table.insert(log, "resumed")
		end
	end)
	local echoes = {}
	c.plain.OnClientEvent:Connect(function(value)
		table.insert(echoes, value.echo)
	end)
	c.plain:FireServer({ reply = "a", list = { 1, 2 } })
	c.plain:FireServer({ reply = "b", list = { 3, 2 } })
	c.plain:FireServer("plain again")
	client:flush()
	assert(#log == 3 and log[1].list[1] == 1 and log[2].list[1] == 3 and log[3] == "plain again")
	for _, thread in held do
		assert(coroutine.resume(thread))
	end
	assert(log[5] == "resumed")
	server:flush()
	assert(echoes[1] == "a" and echoes[2] == "b")

	-- Reading a field sends on another event with the same codec, halfway
	-- through a call that has already written part of its value.
	local got = {}
	s.nested.OnServerEvent:Connect(function(_, a, b)
		table.insert(got, { a.v, b })
	end)
	s.other.OnServerEvent:Connect(function(_, a, b)
		table.insert(got, { a, b })
	end)
	local reads = 0
	c.nested:FireServer(setmetatable({}, {
		__index = function(_, key)
			reads += 1
			c.other:FireServer({ "inner", { 1 } }, reads)
			return { key, { true } }
		end,
	}), { { x = 1 }, "y" })
	client:flush()
	assert(reads == 1 and #got == 2)
	for _, entry in got do
		if entry[2] == 1 then
			assert(entry[1][1] == "inner" and entry[1][2][1] == 1)
		else
			assert(entry[1][1] == "v" and entry[1][2][1] == true and entry[2][1].x == 1 and entry[2][2] == "y")
		end
	end

	-- A call that fails partway leaves the next event a full budget.
	client.Config.MaxAnyNodes = 8192
	local big = table.create(8191, true)
	local ok = pcall(function()
		c.plain:FireServer({ big, big })
	end)
	assert(not ok, "over the budget")
	local count = 0
	s.ask.OnServerInvoke = function(_, value)
		count = #value
		return value[1], { #value }
	end
	local a, b
	net.task.spawn(function()
		a, b = c.ask:InvokeServer(big)
	end)
	client:flush()
	server:flush()
	assert(count == 8191 and a == true and b[1] == 8191, "the full budget of one argument")

	-- The old limit holds for the old event, the new one for the new event.
	c.plain:FireServer("five!")
	ok = pcall(function()
		c.short:FireServer("five!")
	end)
	assert(not ok, "the event registered at the lower limit")
	client:flush()
	assert(log[6] == "five!")
end

-- 10. A shared codec writes what one compiled on its own writes.
do
	local rng = 7
	local function random(n: number): number
		rng = (rng * 1103515245 + 12345) % 2147483648
		return rng // 65536 % n
	end
	local function value(depth: number): any
		local pick = random(if depth > 3 then 7 else 9)
		if pick == 0 then
			return nil
		elseif pick == 1 then
			return random(2) == 0
		elseif pick == 2 then
			return random(70000) - 35000
		elseif pick == 3 then
			return random(1000) / 7
		elseif pick == 4 then
			return string.rep("s", random(300))
		elseif pick == 5 then
			return Enum.KeyCode.E
		elseif pick == 6 then
			return roblox.Vector3.new(random(9), 1, 2)
		end
		local out = {}
		for i = 1, random(5) do
			out[if pick == 7 then i else "k" .. random(9)] = value(depth + 1)
		end
		return out
	end
	local any = Data.any({ enums = { Enum.KeyCode }, unsupported = "nil" })
	local shared = compile(any)
	for _ = 1, 500 do
		local sent = value(0)
		local alone = Dynamic.compileAny(Config, Codecs.getHints(Config), any.enums, true)
		local bytes = encodes(compile(any), sent)
		assert(bytes == encodes(alone, sent), "different bytes")
		local _, finish = shared.decode(buffer.fromstring(bytes), 0, #bytes, {})
		assert(finish == #bytes, "different length")
	end
end

print("codec_cache.spec passed")
