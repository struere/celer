--!strict
-- Data.Any (self-describing values) and Data.oneOf (a choice of schemas):
-- round trips, sizes, variant choice, limits, hostile input and FakeNetwork.

local Loader = require("../Harness/Loader")
local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")
local Vector3 = roblox.Vector3
local Vector2 = roblox.Vector2
local CFrame = roblox.CFrame
local Color3 = roblox.Color3
local UDim = roblox.UDim
local UDim2 = roblox.UDim2
local BrickColor = roblox.BrickColor
local NumberRange = roblox.NumberRange
local Rect = roblox.Rect
local Vector2int16 = roblox.Vector2int16
local Vector3int16 = roblox.Vector3int16
local Enum = roblox.Enum
local Instance = roblox.Instance

local Celer = Loader.new():require("src/init.luau")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Schema = Celer._Schema

local function expectError(fn: () -> (), label: string, fragment: string?)
	local ok, err = pcall(fn)
	assert(not ok, `expected error for {label}`)
	if fragment ~= nil then
		assert(string.find(tostring(err), fragment, 1, true), `{label}: unexpected error {err}`)
	end
end

local function codec(schema: any, config: any?): any
	return Compiler.compileType(schema, config or Celer.Config)
end

local work = buffer.create(1048576)

-- Encodes `v`, checks the size when given, and returns the decoded value.
local function roundTrip(c: any, v: any, size: number?, label: string): any
	local instances = {}
	local n = c.encode(work, 0, v, instances)
	if size ~= nil then
		assert(n == size, `{label}: expected {size} bytes, got {n}`)
	end
	local out, nextOff = c.decode(work, 0, n, instances)
	assert(nextOff == n, `{label}: decode stopped at {nextOff} of {n}`)
	return out, n
end

local function same(a: any, b: any, label: string)
	assert(a == b or (a ~= a and b ~= b), `{label}: sent {tostring(a)}, got {tostring(b)}`)
end

-- 1. Data.Any: scalars in their smallest exact form.
do
	local any = codec(Data.Any)
	local cases: { { any } } = {
		{ "nil", nil, 1 },
		{ "false", false, 1 },
		{ "true", true, 1 },
		{ "0", 0, 2 },
		{ "255", 255, 2 },
		{ "256", 256, 3 },
		{ "-1", -1, 3 },
		{ "-32768", -32768, 3 },
		{ "40000", 40000, 5 },
		{ "i32 max", 2147483647, 5 },
		{ "i32 min", -2147483648, 5 },
		{ "2^31 (exact f32)", 2147483648, 5 },
		{ "0.5", 0.5, 5 },
		{ "0.1", 0.1, 9 },
		{ "2^53 - 1", 2 ^ 53 - 1, 9 },
		{ "inf", math.huge, 5 },
		{ "-inf", -math.huge, 5 },
		{ "nan", 0 / 0, 5 },
		{ "empty string", "", 2 },
		{ "string", "hello", 7 },
	}
	for _, case in cases do
		local label, value, size = case[1], case[2], case[3]
		same(value, roundTrip(any, value, size, label), label)
	end
	local long = string.rep("x", 300)
	assert(roundTrip(any, long, 1 + 5 + 300, "300-byte string") == long, "long string")
	local bytes = buffer.fromstring("abc")
	assert(buffer.tostring(roundTrip(any, bytes, 5, "buffer")) == "abc", "buffer")
end

-- 2. Data.Any: Roblox datatypes come back exactly.
do
	local any = codec(Data.Any)
	local rotated = CFrame.new(1.5, -2, 3) * CFrame.Angles(0.3, 0.2, 0.1)
	local cases: { { any } } = {
		{ "Vector3", Vector3.new(1.5, -2.25, 1e6), 13 },
		{ "Vector2", Vector2.new(0.1, -7), 9 },
		{ "CFrame without rotation", CFrame.new(1, 2, 3), 13 },
		{ "rotated CFrame", rotated, 49 },
		{ "Color3", Color3.new(0.1, 0.5, 1), 13 },
		{ "EnumItem", Enum.KeyCode.E, nil },
		{ "UDim", UDim.new(0.25, -12), 9 },
		{ "UDim2", UDim2.new(0.5, 10, 1, -3), 17 },
		{ "BrickColor", BrickColor.new("Bright red"), 3 },
		{ "NumberRange", NumberRange.new(1, 5), 9 },
		{ "Rect", Rect.new(1, 2, 3, 4), 17 },
		{ "Vector2int16", Vector2int16.new(-3, 400), 5 },
		{ "Vector3int16", Vector3int16.new(1, -2, 30000), 7 },
	}
	for _, case in cases do
		local label, value, size = case[1], case[2], case[3]
		local out = roundTrip(any, value, size, label)
		assert(typeof(out) == typeof(value) and out == value, `{label}: sent {tostring(value)}, got {tostring(out)}`)
	end
	local a = { rotated:GetComponents() }
	local b = { roundTrip(any, rotated, nil, "rotated CFrame components"):GetComponents() }
	for i = 1, 12 do
		assert(a[i] == b[i], `rotated CFrame component {i}: {a[i]} vs {b[i]}`)
	end
	-- A native vector arrives as a Vector3.
	local v = roundTrip(any, vector.create(1, 2, 3), 13, "vector")
	assert(v == Vector3.new(1, 2, 3), "vector arrives as Vector3")
	-- Instances travel beside the buffer, as with Data.Instance.
	local part = Instance.new("Part")
	local instances = {}
	local n = any.encode(work, 0, part, instances)
	assert(n == 3 and instances[1] == part, "Instance goes to the side list")
	assert(any.decode(work, 0, n, instances) == part, "Instance round trip")
	assert(any.decode(work, 0, n, {}) == nil, "a missing Instance arrives as nil")
end

-- 3. Data.Any: tables as arrays or maps, nested, with nil holes kept.
do
	local any = codec(Data.Any)
	local arr = roundTrip(any, { 1, "two", true, { 3, 4 } }, nil, "array")
	assert(#arr == 4 and arr[1] == 1 and arr[2] == "two" and arr[3] == true and arr[4][2] == 4, "array")
	assert(next((roundTrip(any, {}, 2, "empty table"))) == nil, "empty table")
	local map = roundTrip(any, { name = "a", [Vector3.new(1, 2, 3)] = 5, [10] = false }, nil, "map")
	assert(map.name == "a" and map[10] == false, "map")
	local packed = roundTrip(any, table.pack(1, nil, "x", nil), nil, "packed args")
	assert(packed.n == 4 and packed[1] == 1 and packed[2] == nil and packed[3] == "x", "table.pack keeps n and holes")
	local holey = roundTrip(any, { 1, nil, 3 } :: any, nil, "array with a hole")
	assert(holey[1] == 1 and holey[2] == nil and holey[3] == 3, "a hole is kept")
	local nested = roundTrip(any, { a = { b = { c = { "deep" } } } }, nil, "nested")
	assert(nested.a.b.c[1] == "deep", "nested maps")
	-- Instances inside tables share the side list.
	local p1, p2 = Instance.new("Part"), Instance.new("Model")
	local instances = {}
	local n = any.encode(work, 0, { p1, { owner = p2 } }, instances)
	assert(#instances == 2, "two Instances on the side list")
	local out = any.decode(work, 0, n, instances)
	assert(out[1] == p1 and out[2].owner == p2, "Instances inside tables")
	-- A list part and pairs together list each Instance once.
	instances = {}
	local withHole = { p1, nil, p2, x = 1 } :: any
	assert(rawlen(withHole) == 3, "test table has length 3")
	n = any.encode(work, 0, withHole, instances)
	out = any.decode(work, 0, n, instances)
	assert(#instances == 2 and out[1] == p1 and out[3] == p2 and out.x == 1, "list and pairs list each Instance once")
	-- Sizes: the run from index 1 is a list; other keys follow as pairs.
	assert(select(2, roundTrip(any, { 1, 2, 3 }, 8, "list")) == 8, "list of three")
	local triple = roundTrip(any, table.pack(1, 2, 3), 14, "table.pack(1, 2, 3)")
	assert(triple.n == 3 and triple[3] == 3, "list plus n")
	local gap = roundTrip(any, { 1, nil, 3 } :: any, 9, "list of one, then key 3")
	assert(gap[1] == 1 and gap[2] == nil and gap[3] == 3, "a gap ends the list")
end

-- 4. Data.Any: what it refuses to send.
do
	local any = codec(Data.Any)
	expectError(function() any.encode(work, 0, function() end, {}) end, "function", "cannot send a function")
	expectError(function() any.encode(work, 0, coroutine.create(function() end), {}) end, "thread", "cannot send a thread")
	local cycle = {}
	cycle.self = cycle
	expectError(function() any.encode(work, 0, cycle, {}) end, "cycle", "nesting exceeds")
	local small = table.clone(Celer.Config)
	small.MaxAnyNodes = 10
	small.MaxArrayLength = 4
	small.MaxMapLength = 2
	local tight = codec(Data.Any, small)
	expectError(function() tight.encode(work, 0, { 1, 2, 3, 4, 5 }, {}) end, "array over limit", "array length")
	expectError(function() tight.encode(work, 0, { a = 1, b = 2, c = 3 }, {}) end, "map over limit", "map size")
	expectError(function() tight.encode(work, 0, { { 1, 2, 3 }, { 4, 5, 6 }, { 7, 8, 9 } }, {}) end, "too many values", "more than 10")
	tight.encode(work, 0, { 1, 2, 3, 4 }, {})
end

-- 5. Data.Any: hostile bytes.
do
	local any = codec(Data.Any)
	local hostile = buffer.create(64)
	local function decodeBytes(bytes: { number }, c: any?)
		for i, b in bytes do
			buffer.writeu8(hostile, i - 1, b)
		end
		return (c or any).decode(hostile, 0, #bytes, {})
	end
	expectError(function() decodeBytes({ 200 }) end, "unknown tag", "invalid Data.Any tag")
	expectError(function() decodeBytes({}) end, "empty", "underrun")
	expectError(function() decodeBytes({ 7, 0, 0 }) end, "truncated f64", "underrun")
	expectError(function() decodeBytes({ 27, 200 }) end, "array longer than the packet", "underrun")
	expectError(function() decodeBytes({ 28, 1, 0, 3, 1 }) end, "nil map key", "invalid Data.Any map key")
	expectError(function() decodeBytes({ 28, 1, 16, 0, 0, 3, 1 }) end, "zero-index Instance map key", "invalid Data.Any map key")
	expectError(function() decodeBytes({ 29, 1, 3, 1, 200 }) end, "mixed table with more pairs than bytes", "underrun")
	local mixed = decodeBytes({ 29, 1, 3, 7, 1, 8, 1, 110, 3, 4 })
	assert(mixed[1] == 7 and mixed.n == 4, "hand-written mixed table")
	-- Arrays nested past MaxSchemaDepth.
	local deep = table.create(40, 0)
	for i = 1, 40 do
		deep[i] = if i % 2 == 1 then 27 else 1
	end
	local deepBuf = buffer.create(80)
	for i, b in deep do
		buffer.writeu8(deepBuf, i - 1, b)
	end
	local limited = table.clone(Celer.Config)
	limited.MaxSchemaDepth = 8
	expectError(function() codec(Data.Any, limited).decode(deepBuf, 0, 40, {}) end, "depth bomb", "nesting exceeds")
	-- Many small values past the decode budget.
	local budget = table.clone(Celer.Config)
	budget.MaxAnyNodes = 5
	local wide = codec(Data.Any, budget)
	expectError(function() decodeBytes({ 27, 6, 0, 0, 0, 0, 0, 0 }, wide) end, "too many decoded values", "more than 5")
end

-- 5b. Random bytes: decoding stops with a value or an error, within the bytes.
do
	local any = codec(Data.Any)
	local choice = codec(Data.oneOf(Data.NumberU8, Data.String, { Data.Any }, Data.Any))
	local seed = 1234
	local function nextInt(n: number): number
		seed = (seed * 1103515245 + 12345) % 2147483648
		return seed % n
	end
	local junk = buffer.create(256)
	for _ = 1, 3000 do
		local len = 1 + nextInt(64)
		for i = 0, len - 1 do
			-- Bias toward real tags so decoding gets past the first byte.
			buffer.writeu8(junk, i, if nextInt(10) < 6 then nextInt(31) else nextInt(256))
		end
		for _, c in { any, choice } do
			local ok, _, nextOff = pcall(c.decode, junk, 0, len, {})
			assert(not ok or nextOff <= len, "decoding read past the bytes it was given")
		end
	end
end

-- 6. Data.oneOf: sizes tiered by declaration order.
do
	local tiers = codec(Data.oneOf(Data.NumberU8, Data.NumberU16, Data.NumberF64))
	assert(roundTrip(tiers, 5, 2, "u8 tier") == 5, "u8 tier")
	assert(roundTrip(tiers, 300, 3, "u16 tier") == 300, "u16 tier")
	assert(roundTrip(tiers, 70000, 9, "f64 tier") == 70000, "f64 tier")
	assert(roundTrip(tiers, -1, 9, "negative falls to f64") == -1, "negative")
	same(0 / 0, roundTrip(tiers, 0 / 0, 9, "nan"), "nan")

	local floats = codec(Data.oneOf(Data.NumberF32, Data.NumberF64))
	assert(roundTrip(floats, 0.5, 5, "exact f32") == 0.5, "f32 tier")
	assert(roundTrip(floats, 0.1, 9, "inexact f32 falls to f64") == 0.1, "f64 tier")

	local strings = codec(Data.oneOf(Data.string(4), Data.String))
	assert(roundTrip(strings, "abc", 5, "short string") == "abc", "short")
	assert(roundTrip(strings, "abcdef", 8, "long string") == "abcdef", "long")

	local vectors = codec(Data.oneOf(Data.Vector3F16, Data.Vector3F32))
	assert(roundTrip(vectors, Vector3.new(1, 2, 3), 7, "f16 vector") == Vector3.new(1, 2, 3), "f16 vector")
	local fine = Vector3.new(0.1, 0.2, 0.3)
	assert(roundTrip(vectors, fine, 13, "f32 vector") == fine, "f32 vector")
end

-- 7. Data.oneOf: mixed types, literals, nil, tables.
do
	local mixed = codec(Data.oneOf(Data.literal("none", "all"), Data.NumberU16, Data.String, Data.Vector3F32))
	assert(roundTrip(mixed, "none", 2, "literal") == "none", "literal")
	assert(roundTrip(mixed, "other", 7, "string not in literal") == "other", "string")
	assert(roundTrip(mixed, 7, 3, "number") == 7, "number")
	assert(roundTrip(mixed, Vector3.one, 13, "vector") == Vector3.one, "vector")
	expectError(function() mixed.encode(work, 0, true, {}) end, "no boolean variant", "no Data.oneOf variant takes the boolean")
	expectError(function() mixed.encode(work, 0, nil, {}) end, "no nil variant", "no Data.oneOf variant takes the nil")

	-- Without Data.Any, the last variant of a type takes values that fit no
	-- variant exactly, with its own clamping.
	local clamped = codec(Data.oneOf(Data.NumberU8, Data.String))
	assert(roundTrip(clamped, 300, 2, "clamped to the last number variant") == 255, "clamp")
	-- With Data.Any last, those go to Data.Any instead.
	local open = codec(Data.oneOf(Data.NumberU8, Data.Any))
	assert(roundTrip(open, 5, 2, "u8 before Any") == 5, "u8")
	assert(roundTrip(open, 300, 4, "Any takes 300") == 300, "Any")
	assert(roundTrip(open, nil, 2, "Any takes nil") == nil, "nil")
	assert(roundTrip(open, { 1, 2 }, nil, "Any takes tables")[2] == 2, "table")

	local withInstance = codec(Data.oneOf(Data.Instance, Data.NumberU8))
	assert(roundTrip(withInstance, nil, 3, "Instance variant carries nil") == nil, "nil Instance")

	local withStruct = codec(Data.oneOf(Data.NumberU8, { x = Data.NumberU8, y = Data.String }))
	local s = roundTrip(withStruct, { x = 1, y = "a" }, 4, "struct variant")
	assert(s.x == 1 and s.y == "a", "struct variant")

	-- Inside other schemas.
	local inStruct = codec({ id = Data.NumberU8, value = Data.oneOf(Data.NumberU8, Data.String) })
	local r = roundTrip(inStruct, { id = 1, value = "x" }, nil, "oneOf in a struct")
	assert(r.id == 1 and r.value == "x", "oneOf in a struct")
	local list = roundTrip(codec({ Data.Any }), { 1, "a", { true } }, nil, "array of Any")
	assert(list[1] == 1 and list[2] == "a" and list[3][1] == true, "array of Any")
	-- The MaxAnyNodes budget is per Data.Any value, not shared by an array of them.
	local rows = table.create(200)
	for i = 1, 200 do
		rows[i] = table.create(50, i)
	end
	local many = roundTrip(codec({ Data.Any }), rows, nil, "200 Any values of 51 items each")
	assert(#many == 200 and many[200][50] == 200, "array of Any keeps a budget per element")
end

-- 8. Data.oneOf: schemas it refuses.
do
	expectError(function() Data.oneOf(Data.NumberU8) end, "one variant", "2..256")
	expectError(function() Data.oneOf(Data.optional(Data.NumberU8), Data.String) end, "optional variant", "Data.optional")
	expectError(function() Data.oneOf(Data.Any, Data.String) end, "Any not last", "must be the last")
	expectError(function() Data.oneOf(Data.oneOf(Data.NumberU8, Data.String), Data.Boolean) end, "nested oneOf", "list its variants")
	expectError(function() Data.oneOf(Data.refilled({ x = Data.NumberU8 }), Data.String) end, "receive mode", "receive mode")
	expectError(function()
		codec(Data.oneOf(Data.NumberF64, Data.NumberU8))
	end, "unreachable tier", "can never be chosen")
	expectError(function()
		codec(Data.oneOf({ x = Data.NumberU8 }, { Data.NumberU8 }))
	end, "two table variants", "use Data.union")
	expectError(function()
		codec(Data.oneOf(Data.Boolean, Data.Boolean))
	end, "duplicate boolean", "can never be chosen")
	local hostile = buffer.create(4)
	buffer.writeu8(hostile, 0, 9)
	expectError(function()
		codec(Data.oneOf(Data.NumberU8, Data.String)).decode(hostile, 0, 4, {})
	end, "variant index out of range", "invalid Data.oneOf tag")
end

-- 9. Schema hashes tell the new schemas and their variant orders apart.
do
	local function hash(...: any): string
		return Schema.hashSchemas({ ... })
	end
	assert(hash(Data.Any) ~= hash(Data.String), "Any has its own hash")
	assert(
		hash(Data.oneOf(Data.NumberU8, Data.String)) ~= hash(Data.oneOf(Data.String, Data.NumberU8)),
		"variant order is part of the wire format"
	)
	assert(
		hash(Data.oneOf(Data.NumberU8, Data.String)) == hash(Data.oneOf(Data.NumberU8, Data.String)),
		"the same oneOf hashes the same"
	)
end

-- 10. End to end over FakeNetwork, both directions.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local evS = s:register("Dynamic", s.Data.Any, s.Data.oneOf(s.Data.NumberU8, s.Data.String))
	local evC = c:register("Dynamic", c.Data.Any, c.Data.oneOf(c.Data.NumberU8, c.Data.String))
	net.flushDeferred()

	local got = {}
	evS.OnServerEvent:Connect(function(_, value, choice)
		got[#got + 1] = { value, choice }
	end)
	evC:FireServer(table.pack("click", nil, Vector3.new(1, 2, 3)), 7)
	evC:FireServer({ hit = CFrame.new(1, 2, 3), key = Enum.KeyCode.Space }, "named")
	c:flush()
	assert(#got == 2, "two calls arrive")
	local first = got[1][1]
	assert(first.n == 3 and first[1] == "click" and first[2] == nil and first[3] == Vector3.new(1, 2, 3), "packed args")
	assert(got[1][2] == 7 and got[2][2] == "named", "oneOf arguments")
	assert(got[2][1].hit == CFrame.new(1, 2, 3) and got[2][1].key == Enum.KeyCode.Space, "map with Roblox values")

	local back = {}
	evC.OnClientEvent:Connect(function(value)
		back[#back + 1] = value
	end)
	evS:FireAllClients({ 1, { 2, { 3 } } }, "x")
	s:flush()
	assert(#back == 1 and back[1][2][2][1] == 3, "server to client")
end

-- 11. Data.Any: the remaining Roblox datatypes.
do
	local any = codec(Data.Any)
	local ray = roblox.Ray.new(Vector3.new(1.5, -2, 3), Vector3.new(0.1, 0.2, -0.3))
	local outRay = roundTrip(any, ray, 25, "Ray")
	assert(outRay.Origin == ray.Origin and outRay.Direction == ray.Direction, "Ray")

	local region = roblox.Region3.new(Vector3.new(0.1, 0.2, 0.3), Vector3.new(1.7, 2.9, 3.3))
	local outRegion = roundTrip(any, region, 25, "Region3")
	assert(outRegion.CFrame == region.CFrame and outRegion.Size == region.Size, "Region3 center and size")

	local NSK, CSK = roblox.NumberSequenceKeypoint, roblox.ColorSequenceKeypoint
	local numbers = roblox.NumberSequence.new({ NSK.new(0, 0.1, 0.2), NSK.new(0.4, 3), NSK.new(1, 0.3) })
	local outNumbers = roundTrip(any, numbers, 2 + 3 * 12, "NumberSequence")
	assert(outNumbers == numbers, "NumberSequence")
	local colors = roblox.ColorSequence.new({ CSK.new(0, Color3.new(0.1, 0.2, 0.3)), CSK.new(1, Color3.new(1, 0.5, 0)) })
	local outColors = roundTrip(any, colors, 2 + 2 * 16, "ColorSequence")
	assert(outColors == colors, "ColorSequence")
	assert(roundTrip(any, NSK.new(0.5, 2, 1), 13, "NumberSequenceKeypoint") == NSK.new(0.5, 2, 1), "number keypoint")
	local colorKey = CSK.new(0.25, Color3.new(0.3, 0.6, 0.9))
	assert(roundTrip(any, colorKey, 17, "ColorSequenceKeypoint") == colorKey, "color keypoint")

	local physical = roblox.PhysicalProperties.new(0.7, 0.3, 0.5, 1, 2)
	local outPhysical = roundTrip(any, physical, 25, "PhysicalProperties")
	assert(
		outPhysical.Density == physical.Density
			and outPhysical.Friction == physical.Friction
			and outPhysical.Elasticity == physical.Elasticity
			and outPhysical.FrictionWeight == physical.FrictionWeight
			and outPhysical.ElasticityWeight == physical.ElasticityWeight,
		"PhysicalProperties"
	)

	local family = "rbxasset://fonts/families/SourceSansPro.json"
	local font = roblox.Font.new(family, Enum.FontWeight.Bold, Enum.FontStyle.Italic)
	local outFont = roundTrip(any, font, 1 + 1 + #family + 3, "Font")
	assert(outFont.Family == family and outFont.Weight == Enum.FontWeight.Bold and outFont.Style == Enum.FontStyle.Italic, "Font")

	-- Inside tables, as the converter sends them.
	local packed = roundTrip(any, table.pack("Changed", ray, font, nil), nil, "datatypes in packed args")
	assert(packed.n == 4 and packed[2].Origin == ray.Origin and packed[3].Family == family, "datatypes in tables")

	-- Hostile bytes.
	local hostile = buffer.create(32)
	buffer.writeu8(hostile, 0, 32)
	buffer.writeu8(hostile, 1, 20)
	expectError(function() any.decode(hostile, 0, 10, {}) end, "NumberSequence longer than the packet", "underrun")
	buffer.writeu8(hostile, 0, 39)
	buffer.writeu8(hostile, 1, 200)
	expectError(function() any.decode(hostile, 0, 32, {}) end, "Font family longer than the packet", "underrun")
end

-- 12. Data.any({ enums = ... }): listed enums travel as 3 bytes.
do
	local listed = codec(Data.any({ enums = { Enum.KeyCode, Enum.UserInputType } }))
	local plain = codec(Data.Any)
	assert(roundTrip(listed, Enum.KeyCode.E, 3, "listed KeyCode") == Enum.KeyCode.E, "listed KeyCode")
	assert(roundTrip(listed, Enum.UserInputType.MouseButton1, 3, "listed UserInputType") == Enum.UserInputType.MouseButton1, "listed UserInputType")
	local _, plainSize = roundTrip(plain, Enum.KeyCode.E, nil, "KeyCode by name")
	assert(plainSize > 3, "an unlisted KeyCode is sent by name")
	local _, unlistedSize = roundTrip(listed, Enum.Material.Plastic, nil, "unlisted enum")
	assert(unlistedSize > 3 and roundTrip(listed, Enum.Material.Plastic, nil, "unlisted") == Enum.Material.Plastic, "an unlisted enum still works")
	-- An input snapshot shaped like the converter's.
	local snapshot = { KeyCode = Enum.KeyCode.Space, UserInputType = Enum.UserInputType.Keyboard, Position = Vector3.new(1, 2, 0) }
	local _, listedBytes = roundTrip(listed, snapshot, nil, "snapshot, listed")
	local _, plainBytes = roundTrip(plain, snapshot, nil, "snapshot, by name")
	assert(listedBytes < plainBytes, `listing enums shrinks snapshots ({listedBytes} vs {plainBytes} bytes)`)

	-- An out-of-range Value and a tag past the list are refused.
	local hostile = buffer.create(8)
	buffer.writeu8(hostile, 0, 64)
	buffer.writeu16(hostile, 1, 65000)
	expectError(function() listed.decode(hostile, 0, 3, {}) end, "invalid listed value", "invalid KeyCode value")
	buffer.writeu8(hostile, 0, 66)
	expectError(function() listed.decode(hostile, 0, 3, {}) end, "tag past the list", "invalid Data.Any tag")

	-- The list is part of the schema: order and contents change the hash.
	local function hash(schema: any): string
		return Schema.hashSchemas({ schema })
	end
	local a = Data.any({ enums = { Enum.KeyCode, Enum.UserInputType } })
	local b = Data.any({ enums = { Enum.UserInputType, Enum.KeyCode } })
	assert(hash(a) ~= hash(b) and hash(a) ~= hash(Data.Any), "listed enums change the hash")
	assert(hash(a) == hash(Data.any({ enums = { Enum.KeyCode, Enum.UserInputType } })), "same list, same hash")
	assert(hash(Data.any({})) == hash(Data.Any), "no list is plain Data.Any")

	expectError(function() Data.any({ enums = { "KeyCode" } }) end, "enum names", "must be an Enum")
	expectError(function() Data.any({ enums = { Enum.KeyCode, Enum.KeyCode } }) end, "duplicate", "twice")
	expectError(function() Data.any({ enums = {} }) end, "empty list", "1..64")
	expectError(function() Data.any({ limit = 3 } :: any) end, "unknown option", "unknown Data.any option")
	-- As the last Data.oneOf variant.
	local choice = codec(Data.oneOf(Data.NumberU8, Data.any({ enums = { Enum.KeyCode } })))
	assert(roundTrip(choice, Enum.KeyCode.E, 4, "listed Any inside oneOf") == Enum.KeyCode.E, "oneOf with listed Any")
end

-- 13. Raised limits carry large values end to end.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	for _, side in { s, c } do
		side.Config.MaxPacketSize = 4194304
		side.Config.MaxStringLength = 1048576
		side.Config.MaxInstancesPerPacket = 4096
	end
	local evS = s:register("Big", s.Data.Any)
	local evC = c:register("Big", c.Data.Any)
	net.flushDeferred()
	local got = {}
	evS.OnServerEvent:Connect(function(_, value)
		got[#got + 1] = value
	end)
	local source = string.rep("print('hi')\n", 20000)
	local parts = table.create(600)
	for i = 1, 600 do
		parts[i] = Instance.new("Part")
	end
	evC:FireServer(table.pack(source))
	evC:FireServer(parts)
	c:flush()
	assert(#got == 2 and got[1][1] == source, "a 240 KB string")
	assert(#got[2] == 600 and got[2][600] == parts[600], "600 Instances in one value")
end

-- 14. Data.any({ unsupported = "nil" }) sends what Data.Any has no form for as
-- nil, as a RemoteEvent does, and Data.Any still raises.
do
	local strict = codec(Data.Any)
	local lenient = codec(Data.any({ unsupported = "nil" }))
	local fn = function() end
	local thread = coroutine.create(fn)
	local opaque = newproxy(false)
	expectError(function() roundTrip(strict, fn, nil, "strict function") end, "strict function", "cannot send a function")
	expectError(function() roundTrip(strict, { opaque }, nil, "strict userdata") end, "strict userdata in a list", "cannot send a userdata")
	assert(roundTrip(lenient, fn, 1, "function") == nil, "a function arrives as nil")
	assert(roundTrip(lenient, thread, 1, "thread") == nil, "a thread arrives as nil")
	assert(roundTrip(lenient, opaque, 1, "userdata") == nil, "an unknown datatype arrives as nil")

	-- List items keep their places; map values become nil; a pair whose key
	-- cannot be sent is left out.
	local sent = {
		1, fn, 3, n = 3,
		Callback = fn, [fn] = "function key", [opaque] = 4, Name = "kept",
		Nested = { opaque, x = thread, y = 2 },
	}
	local out = roundTrip(lenient, sent, nil, "mixed table")
	assert(out[1] == 1 and out[2] == nil and out[3] == 3 and out.n == 3, "list items keep their places")
	assert(out.Callback == nil and out.Name == "kept", "map values")
	local keys = 0
	for _ in out do
		keys += 1
	end
	assert(keys == 5, `pairs with unsendable keys are left out (got {keys} keys)`)
	assert(out.Nested[1] == nil and out.Nested.x == nil and out.Nested.y == 2, "nested tables")
	-- Only unsendable keys are counted out: a map of nothing but those.
	local empty = roundTrip(lenient, { [fn] = 1, [thread] = 2 }, nil, "all keys unsendable")
	assert(next(empty) == nil, "a table of only unsendable keys arrives empty")

	-- With listed enums, and as the last Data.oneOf variant.
	local listed = codec(Data.any({ enums = { Enum.KeyCode }, unsupported = "nil" }))
	assert(roundTrip(listed, Enum.KeyCode.E, 3, "listed, lenient") == Enum.KeyCode.E, "listed enums still apply")
	assert(roundTrip(listed, { Key = Enum.KeyCode.Q, Bad = opaque }, nil, "listed snapshot").Key == Enum.KeyCode.Q, "listed snapshot")
	local choice = codec(Data.oneOf(Data.NumberU8, Data.any({ unsupported = "nil" })))
	assert(roundTrip(choice, fn, nil, "oneOf, lenient Any") == nil, "oneOf hands an unsupported value to the lenient Any")

	-- The receiver decodes the same bytes either way, so it is not in the hash.
	local function hash(schema: any): string
		return Schema.hashSchemas({ schema })
	end
	assert(hash(Data.any({ unsupported = "nil" })) == hash(Data.Any), "lenient Any hashes as Data.Any")
	assert(
		hash(Data.any({ enums = { Enum.KeyCode }, unsupported = "nil" })) == hash(Data.any({ enums = { Enum.KeyCode } })),
		"lenient listed Any hashes as the strict one"
	)
	assert(Data.any({ unsupported = "error" }) == Data.Any, "unsupported = \"error\" is Data.Any")
	expectError(function() Data.any({ unsupported = "drop" } :: any) end, "bad unsupported mode", "must be \"error\" or \"nil\"")
end

-- 15. Native vector literals in Data.oneOf and NaN in NumberF16/NumberF64
do
	local fChoice = codec(Data.oneOf(Data.NumberF16, Data.NumberF64))
	local instances = {}
	local nNan = fChoice.encode(work, 0, 0 / 0, instances)
	assert(nNan == 3, `expected NaN to encode in 3-byte NumberF16, got {nNan}`)
	local decodedNan, nextOff = fChoice.decode(work, 0, nNan, instances)
	assert(nextOff == nNan and decodedNan ~= decodedNan, "NaN round-trips through NumberF16")

	local nvCeler = Loader.new({
		Vector3 = { new = vector.create, zero = vector.zero, one = vector.one },
	}):require("src/init.luau")
	local nvData = nvCeler.Data
	local lit = vector.create(1, 2, 3)
	local vLit = nvCeler._Compiler.compileType(nvData.oneOf(nvData.literal(lit), nvData.String), nvCeler.Config)
	assert(roundTrip(vLit, lit, 2, "native vector literal in oneOf") == lit, "native vector literal round-trip")
	assert(roundTrip(vLit, "ok", nil, "string fallback in oneOf") == "ok", "string fallback")

	local vMixed = nvCeler._Compiler.compileType(nvData.oneOf(nvData.literal(lit), nvData.Vector3F32), nvCeler.Config)
	assert(roundTrip(vMixed, lit, 2, "native vector literal before Vector3F32") == lit, "literal chosen over Vector3F32")
	assert(roundTrip(vMixed, vector.create(4, 5, 6), 13, "other native vector in Vector3F32") == vector.create(4, 5, 6), "Vector3F32 fallback")
end

-- 16. Missing replicated Instance used as Data.Any map key skips pair without dropping packet
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local evAnyS = s:register("InstKeyAny", s.Data.Any)
	local evAnyC = c:register("InstKeyAny", c.Data.Any)
	local evAfterS = s:register("InstKeyAfter", s.Data.NumberU8)
	local evAfterC = c:register("InstKeyAfter", c.Data.NumberU8)
	net.flushDeferred()

	local gotAny, afterLog = nil :: any, {}
	evAnyC.OnClientEvent:Connect(function(v)
		gotAny = v
	end)
	evAfterC.OnClientEvent:Connect(function(n)
		table.insert(afterLog, n)
	end)

	local unseen = Instance.new("Part")
	evAfterS:FireClient(pair.player1, 1)
	evAnyS:FireClient(pair.player1, { [unseen] = 5, keep = "yes" })
	evAfterS:FireClient(pair.player1, 2)
	-- Capture raw packet and deliver with empty Instance side list (unseen by receiver).
	local q = s._runtime._playerQueues[pair.player1].reliable
	q:flush(function(buf: buffer)
		net.sendRawToClient(false, buf, {})
	end)
	local keyCount = 0
	for _ in gotAny do
		keyCount += 1
	end
	assert(gotAny ~= nil and gotAny.keep == "yes" and keyCount == 1, "missing Instance key skipped in Data.Any")
	assert(table.concat(afterLog, ",") == "1,2", `rest of packet preserved: {table.concat(afterLog, ",")}`)
	local _unused = evAnyS
end

print("dynamic.spec: all Data.Any and Data.oneOf tests passed")
