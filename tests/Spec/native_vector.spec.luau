--!strict
-- Roblox represents Vector3 as Luau's native `vector` (`type` is "vector"),
-- while Lune's @lune/roblox Vector3 is a userdata. These cases load Celer with
-- a native-vector Vector3 so every Vector3 codec is covered for that shape too.

local Loader = require("../Harness/Loader")

local loader = Loader.new({
	Vector3 = { new = vector.create, zero = vector.zero, one = vector.one },
})
local Celer = loader:require("src/init.luau")
local Data = Celer.Data

local function roundTrip(schema: any, value: any): any
	local codec = Celer._Compiler.compileType(schema, Celer.Config)
	local buf = buffer.create(65536)
	local endOff = codec.encode(buf, 0, value, {})
	local decoded, readOff = codec.decode(buf, 0, endOff, {})
	assert(readOff == endOff, `decode consumed {readOff} bytes, encode wrote {endOff}`)
	return decoded
end

local function expectError(schema: any, value: any, label: string)
	local ok, err = pcall(roundTrip, schema, value)
	assert(not ok, `{label}: expected an error`)
	assert(string.find(tostring(err), "expected Vector3"), `{label}: unexpected error {err}`)
end

local sample = vector.create(12.5, -45.25, 900.125)
local vectors = {}
for i = 1, 100 do
	vectors[i] = vector.create(i, -i * 0.5, i * 0.25)
end

for _, case in {
	{ name = "Vector3F32", schema = Data.Vector3F32 },
	{ name = "Vector3F16", schema = Data.Vector3F16 },
} do
	local value = if case.name == "Vector3F16" then vector.create(1.5, -2.25, 100) else sample
	local out = roundTrip(case.schema, value)
	assert(type(out) == "vector" and out == value, `{case.name} round trip: got {out}`)
	expectError(case.schema, 5, case.name)
	expectError({ case.schema }, { "no" }, `{case.name} array`)
end

do
	local out = roundTrip({ Data.Vector3F32 }, vectors)
	assert(#out == #vectors, "array length")
	for i = 1, #vectors do
		assert(out[i] == vectors[i], `array element {i}`)
	end
end

do
	local schema = Data.columns({ pos = Data.Vector3F32 })
	local out = roundTrip(schema, { pos = vectors })
	for i = 1, #vectors do
		assert(out.pos[i] == vectors[i], `column element {i}`)
	end
	expectError(schema, { pos = { true } }, "column")
end

print("native_vector.spec: all native-vector Vector3 tests passed")
