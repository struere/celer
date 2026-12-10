--!strict
-- Data.VarUInt32, Data.VarInt32 and Data.flags: wire bytes, limits, hostile
-- input, composition, hashes and delivery.

local Loader = require("../Harness/Loader")
local FakeNetwork = require("../Harness/FakeNetwork")

local Celer = Loader.new():require("src/init.luau")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Schema = Celer._Schema

local function compile(schema: any): any
	return Compiler.compileType(schema, Celer.Config)
end

local function expectError(fn: () -> ...any, needle: string, label: string)
	local ok, err = pcall(fn)
	assert(not ok, `expected error for {label}`)
	assert(string.find(tostring(err), needle, 1, true) ~= nil, `{label}: expected '{needle}', got '{err}'`)
end

local function hex(codec: any, value: any): string
	local buf = buffer.create(64)
	local off = codec.encode(buf, 0, value, {})
	local parts = {}
	for i = 0, off - 1 do
		parts[#parts + 1] = string.format("%02x", buffer.readu8(buf, i))
	end
	return table.concat(parts, " ")
end

local function fromHex(text: string): buffer
	local bytes = {}
	for byte in string.gmatch(text, "%x%x") do
		bytes[#bytes + 1] = string.char(tonumber(byte, 16) :: number)
	end
	return buffer.fromstring(table.concat(bytes))
end

local function decodeHex(codec: any, text: string): (any, number)
	local buf = fromHex(text)
	return codec.decode(buf, 0, buffer.len(buf), {})
end

local function roundtrip(codec: any, value: any): any
	local buf = buffer.create(4096)
	local off = codec.encode(buf, 0, value, {})
	local out, nextOff = codec.decode(buf, 0, off, {})
	assert(nextOff == off, "decode consumes what encode wrote")
	return out
end

local u = compile(Data.VarUInt32)
local i = compile(Data.VarInt32)

-- 1. Shortest unsigned LEB128 at every length boundary
for _, case in {
	{ 0, "00" },
	{ 1, "01" },
	{ 127, "7f" },
	{ 128, "80 01" },
	{ 300, "ac 02" },
	{ 16383, "ff 7f" },
	{ 16384, "80 80 01" },
	{ 2097151, "ff ff 7f" },
	{ 2097152, "80 80 80 01" },
	{ 268435455, "ff ff ff 7f" },
	{ 268435456, "80 80 80 80 01" },
	{ 4294967295, "ff ff ff ff 0f" },
} do
	local value, wire = case[1] :: number, case[2] :: string
	assert(hex(u, value) == wire, `varu32 {value}: {hex(u, value)}`)
	local out, off = decodeHex(u, wire)
	assert(out == value and off == (#wire + 1) / 3, `varu32 decode {wire}`)
end

-- 2. ZigZag signed
for _, case in {
	{ 0, "00" },
	{ -1, "01" },
	{ 1, "02" },
	{ -2, "03" },
	{ 63, "7e" },
	{ -64, "7f" },
	{ 64, "80 01" },
	{ 2147483647, "fe ff ff ff 0f" },
	{ -2147483648, "ff ff ff ff 0f" },
} do
	local value, wire = case[1] :: number, case[2] :: string
	assert(hex(i, value) == wire, `vari32 {value}: {hex(i, value)}`)
	assert(decodeHex(i, wire) == value, `vari32 decode {wire}`)
end
assert(1 / decodeHex(i, "00") > 0, "vari32 decodes positive zero")

-- 3. Same numeric rules as the fixed-width integers
do
	local nan = 0 / 0
	assert(roundtrip(u, -5) == 0 and roundtrip(u, 2 ^ 40) == 4294967295, "varu32 clamps")
	assert(roundtrip(u, math.huge) == 4294967295 and roundtrip(u, -math.huge) == 0, "varu32 infinities")
	assert(roundtrip(u, nan) == 0 and roundtrip(u, 127.9) == 127 and roundtrip(u, -0.5) == 0, "varu32 NaN, fraction")
	assert(roundtrip(i, 2 ^ 40) == 2147483647 and roundtrip(i, -2 ^ 40) == -2147483648, "vari32 clamps")
	assert(roundtrip(i, math.huge) == 2147483647 and roundtrip(i, -math.huge) == -2147483648, "vari32 infinities")
	assert(roundtrip(i, nan) == 0 and roundtrip(i, 1.9) == 1 and roundtrip(i, -1.9) == -1, "vari32 toward zero")
	assert(hex(i, -0.5) == "00" and hex(u, -0) == "00", "negative zero is one zero byte")
	expectError(function()
		return hex(u, "1")
	end, "expected number", "varu32 string")
	expectError(function()
		return hex(i, nil)
	end, "expected number", "vari32 nil")
end

-- 4. Malformed and non-canonical varints
for _, codec in { u, i } do
	for _, wire in { "", "80", "ff ff", "80 80 80 80" } do
		expectError(function()
			return decodeHex(codec, wire)
		end, "underrun", `truncated '{wire}'`)
	end
	for _, wire in { "80 00", "ff 00", "80 80 00", "80 80 80 00", "80 80 80 80 00" } do
		expectError(function()
			return decodeHex(codec, wire)
		end, "non-canonical", `overlong '{wire}'`)
	end
	for _, wire in { "ff ff ff ff 10", "ff ff ff ff 7f", "80 80 80 80 80 00", "ff ff ff ff 8f 00" } do
		expectError(function()
			return decodeHex(codec, wire)
		end, "exceeds 32 bits", `too large '{wire}'`)
	end
	-- The packet limit ends the value even when the buffer goes on.
	expectError(function()
		return codec.decode(fromHex("80 01"), 0, 1, {})
	end, "underrun", "limit inside a varint")
end

-- 5. Random values at all magnitudes
do
	local seed = 99
	for _ = 1, 3000 do
		seed = (seed * 1103515245 + 12345) % 2147483648
		local value = (seed * 2 + seed % 2) // 2 ^ (seed % 29)
		assert(roundtrip(u, value) == value, `varu32 roundtrip {value}`)
		local signed = value - 2147483648
		assert(roundtrip(i, signed) == signed, `vari32 roundtrip {signed}`)
		local small = signed // 65536
		assert(roundtrip(i, small) == small, `vari32 roundtrip {small}`)
	end
end

-- 6. Data.flags: names and wire layout
do
	expectError(function()
		return Data.flags()
	end, "1..32", "no names")
	local many = {}
	for n = 1, 33 do
		many[n] = `f{n}`
	end
	expectError(function()
		return Data.flags(table.unpack(many))
	end, "1..32", "33 names")
	expectError(function()
		return Data.flags("a", "a")
	end, "duplicate", "duplicate name")
	expectError(function()
		return Data.flags("a", 2 :: any)
	end, "non-empty strings", "number name")
	expectError(function()
		return Data.flags("")
	end, "non-empty strings", "empty name")
	expectError(function()
		return Data.flags("a", nil :: any)
	end, "non-empty strings", "nil name")

	local f = compile(Data.flags("a", "b", "c", "d", "e", "f", "g", "h", "i", "j"))
	assert(f.fixedSize == 2 and f.minSize == 2, "10 names are 2 bytes")
	assert(hex(f, { a = true, c = true, i = true }) == "05 01", "bit order")
	assert(hex(f, {}) == "00 00", "absent keys are false")
	local out = decodeHex(f, "05 01")
	local keys = 0
	for name, value in out do
		keys += 1
		assert(value == (name == "a" or name == "c" or name == "i"), `flag {name}`)
	end
	assert(keys == 10, "every name is present and boolean")
	assert(decodeHex(f, "05 01") ~= out, "each decode returns its own table")

	for count = 1, 32 do
		local codec = compile(Data.flags(table.unpack(many, 1, count)))
		assert(codec.fixedSize == math.ceil(count / 8), `size for {count}`)
		local all, odd = {}, {}
		for n = 1, count do
			all[many[n]] = true
			odd[many[n]] = n % 2 == 1
		end
		for _, value in { all, odd } do
			local back = roundtrip(codec, value)
			for n = 1, count do
				assert(back[many[n]] == value[many[n]], `{count} flags, flag {n}`)
			end
		end
	end
	assert(hex(compile(Data.flags(table.unpack(many, 1, 32))), { f32 = true }) == "00 00 00 80", "bit 31")
end

-- 7. Data.flags: bad values and bad bytes
do
	local f = compile(Data.flags("jump", "run", "crouch"))
	for _, bad in { 1 :: any, 0, "true", {} } do
		expectError(function()
			return hex(f, { jump = bad })
		end, "expected boolean for flag 'jump'", `value {typeof(bad)}`)
	end
	expectError(function()
		return hex(f, { jumpng = true })
	end, "unknown flag 'jumpng'", "unknown key")
	expectError(function()
		return hex(f, { jumpng = false })
	end, "unknown flag", "unknown false key")
	expectError(function()
		return hex(f, { true })
	end, "unknown flag '1'", "array key")
	for _, bad in { true :: any, 3, "jump" } do
		expectError(function()
			return hex(f, bad)
		end, "expected table", `not a table: {typeof(bad)}`)
	end
	expectError(function()
		return hex(f, nil)
	end, "expected table", "nil")
	assert(hex(f, setmetatable({}, { __index = { run = true } })) == "02", "fields read like a struct's")

	for _, wire in { "08", "80", "ff" } do
		expectError(function()
			return decodeHex(f, wire)
		end, "padding", `unused bits {wire}`)
	end
	expectError(function()
		return decodeHex(f, "")
	end, "underrun", "empty")
	expectError(function()
		return f.decode(fromHex("01"), 0, 0, {})
	end, "underrun", "limit")
end

-- 8. Composition with other schemas
do
	local nested = compile({
		ids = { Data.VarUInt32 },
		delta = Data.optional(Data.VarInt32),
		scores = Data.map(Data.VarUInt32, Data.VarInt32, 8),
		state = Data.array(Data.flags("x", "y"), 4),
		pair = Data.tuple(Data.VarUInt32, Data.flags("z")),
	})
	local out = roundtrip(nested, {
		ids = { 1, 200, 4000000000 },
		delta = -300,
		scores = { [5] = -5, [1000] = 7 },
		state = { { x = true }, { y = true } },
		pair = { 9, { z = true } },
	})
	assert(out.ids[2] == 200 and out.ids[3] == 4000000000 and out.delta == -300, "struct fields")
	assert(out.scores[5] == -5 and out.scores[1000] == 7, "map")
	assert(out.state[1].x and not out.state[1].y and out.state[2].y, "array of flags")
	assert(out.pair[1] == 9 and out.pair[2].z, "tuple")

	-- A one-byte element still bounds the count before allocating.
	expectError(function()
		return decodeHex(compile({ Data.VarUInt32 }), "ff 03 00")
	end, "underrun", "array count beyond the packet")

	local cols = compile(Data.columns({ n = Data.VarUInt32, f = Data.flags("on") }, 4))
	local colOut = roundtrip(cols, { n = { 1, 500 }, f = { { on = true }, {} } })
	assert(colOut.n[2] == 500 and colOut.f[1].on and colOut.f[2].on == false, "columns")

	local view = roundtrip(compile(Data.view({ f = Data.flags("on", "off") }, 4)), { { f = { off = true } } })
	assert(view:len() == 1 and view:get(1, "f").off, "view takes fixed-size flags")
	expectError(function()
		return compile(Data.view({ n = Data.VarUInt32 }))
	end, "fixed-size", "view rejects a varint")
end

-- 9. Hashes
do
	local function hash(schema: any): string
		return Schema.hashSchemas({ schema })
	end
	assert(Schema.canonicalize(Data.flags("a", "b")) == 'flags("a","b")', "canonical flags")
	local distinct = {
		Data.flags("a", "b"),
		Data.flags("b", "a"),
		Data.flags("a,b"),
		Data.flags('a","b'),
		Data.flags("a\\", "b"),
		Data.flags("a"),
		Data.Boolean,
		Data.VarUInt32,
		Data.VarInt32,
		Data.NumberU32,
		Data.NumberI32,
	}
	local seen: { [string]: number } = {}
	for n, schema in distinct do
		local text = Schema.canonicalize(schema)
		assert(seen[text] == nil, `schemas {seen[text]} and {n} canonicalize alike: {text}`)
		seen[text] = n
	end
	assert(hash(Data.flags("a", "b")) ~= hash(Data.flags("b", "a")), "name order changes the hash")

	-- Literal options are quoted the same way.
	assert(Schema.canonicalize(Data.literal("a", 1, true)) == 'lit(string:"a",number:"1",boolean:"true")', "canonical literal")
	local literals = {
		Data.literal("a", "b"),
		Data.literal("a,string:b"),
		Data.literal('a",string:"b'),
		Data.literal("a\\", "b"),
		Data.literal("1"),
		Data.literal(1),
		Data.literal("true"),
		Data.literal(true),
		Data.literal("b", "a"),
	}
	local seenLit: { [string]: number } = {}
	for n, schema in literals do
		local text = Schema.canonicalize(schema)
		assert(seenLit[text] == nil, `literals {seenLit[text]} and {n} canonicalize alike: {text}`)
		seenLit[text] = n
	end
	assert(hash(Data.literal("a", "b")) ~= hash(Data.literal("a,string:b")), "a separator in an option cannot collide")
	assert(hash(Data.flags("a", "b")) == hash(Data.flags("a", "b")), "equal flags hash alike")
	assert(hash(Data.VarUInt32) ~= hash(Data.NumberU32), "varint is its own wire type")
end

-- 10. Delivery: batched events, invokes, queue growth and a rejected value
do
	local pair = FakeNetwork.createPair()
	local server, client, net = pair.server, pair.client, pair.net
	local function schemas(D: any): ...any
		return D.VarUInt32, D.VarInt32, D.flags("a", "b")
	end
	local evS = server:register("Compact", schemas(server.Data))
	local evC = client:register("Compact", schemas(client.Data))
	local bigS = server:register("Many", { server.Data.VarUInt32 })
	local bigC = client:register("Many", { client.Data.VarUInt32 })
	local askS = server:register("Ask", server.Data.VarInt32):Response(server.Data.flags("negative"))
	local askC = client:register("Ask", client.Data.VarInt32):Response(client.Data.flags("negative"))
	net.flushDeferred()

	local got: { any } = {}
	evS.OnServerEvent:Connect(function(_, a, b, c)
		got[#got + 1] = { a, b, c }
	end)
	evC:FireServer(1, -1, { a = true })
	expectError(function()
		return evC:FireServer(2, 2, { nope = true })
	end, "unknown flag", "rejected call")
	evC:FireServer(70000, -70000, { b = true })
	client:flush()
	assert(#got == 2, `rejected call leaves the queue intact, got {#got}`)
	assert(got[1][1] == 1 and got[1][2] == -1 and got[1][3].a and not got[1][3].b, "first call")
	assert(got[2][1] == 70000 and got[2][2] == -70000 and got[2][3].b, "second call")

	local list = {}
	for n = 1, 5000 do
		list[n] = n * 1000
	end
	local received: any
	bigS.OnServerEvent:Connect(function(_, values)
		received = values
	end)
	bigC:FireServer(list)
	client:flush()
	assert(received ~= nil and #received == 5000 and received[5000] == 5000000, "queue grows for varints")

	askS.OnServerInvoke = function(_, v: number)
		return { negative = v < 0 }
	end
	local reply: any
	coroutine.wrap(function()
		reply = askC:InvokeServer(-3)
	end)()
	client:flush()
	server:flush()
	assert(reply ~= nil and reply.negative == true, "invoke argument and response")
end

print("compact_schemas.spec: all compact schema tests passed")
