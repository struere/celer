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
	expectError(case.schema, { X = 1, Y = 2, Z = 3 }, `{case.name} plain table`)
	expectError({ case.schema }, { "no" }, `{case.name} array`)
end

local fakeTable = { X = 1, Y = 2, Z = 3 }
-- A plain table whose __add makes `acc += v` succeed must still be rejected.
local fakeAdd = setmetatable({ X = 1, Y = 2, Z = 3 }, {
	__add = function(_a: any, b: any)
		return b
	end,
})
for _, count in { 0, 1, 2, 3, 4, 5, 100 } do
	local sub = table.create(count)
	for i = 1, count do
		sub[i] = vector.create(i * 1.25, -i * 0.5, i * 0.25)
	end
	local out = roundTrip({ Data.Vector3F32 }, sub)
	assert(#out == count, `array length {count}`)
	for i = 1, count do
		assert(out[i] == sub[i], `array {count} element {i}`)
	end

	local colOut = roundTrip(Data.columns({ pos = Data.Vector3F32 }), { pos = sub })
	assert(#colOut.pos == count, `column length {count}`)
	for i = 1, count do
		assert(colOut.pos[i] == sub[i], `column {count} element {i}`)
	end
end
expectError({ Data.Vector3F32 }, { fakeTable }, "array plain table")
expectError({ Data.Vector3F32 }, { vectors[1], vectors[2], vectors[3], vectors[4], fakeTable }, "array plain table tail")
expectError(Data.columns({ pos = Data.Vector3F32 }), { pos = { true } }, "column")
expectError(Data.columns({ pos = Data.Vector3F32 }), { pos = { fakeTable } }, "column plain table")
expectError(Data.columns({ pos = Data.Vector3F32 }), { pos = { vectors[1], vectors[2], vectors[3], vectors[4], fakeTable } }, "column plain table tail")

for _, mode in { "string", "loop" } do
	Celer.Config.FastPathMode = mode
	local vecArr = Celer._Compiler.compileType({ Data.Vector3F32 }, Celer.Config)
	local function encodeMode(v: any): string
		local buf = buffer.create(65536)
		local last = vecArr.encode(buf, 0, v, {})
		return buffer.readstring(buf, 0, last)
	end
	for _, count in { 0, 1, 2, 3, 4, 5, 31, 32, 33, 63, 64, 65, 100, 127, 128, 129, 192, 200, 1000 } do
		local sub = table.create(count)
		for i = 1, count do
			sub[i] = vector.create(i * 1.25, -i * 0.5, i * 0.25)
		end
		local wire = encodeMode(sub)
		local out = (vecArr.decode(buffer.fromstring(wire), 0, #wire, {}))
		assert(#out == count, `native_vector {mode} len {count}`)
		for i = 1, count do
			assert(out[i] == sub[i], `native_vector {mode} {count} element {i}`)
		end
	end
	for _, bad in { { fakeAdd }, { vectors[1], fakeAdd }, { fakeTable }, { vectors[1], vectors[2], vectors[3], vectors[4], fakeTable }, { "no" }, { 5 }, { true } } do
		local ok, err = pcall(encodeMode, bad)
		assert(not ok and string.find(tostring(err), "expected Vector3", 1, true) ~= nil, `native_vector {mode} bad: {err}`)
	end
	-- Invalid elements at every chunk-64 position (head, middle of a scratch-copied chunk, tail)
	-- must still be rejected, including tables that would pass an arithmetic check.
	local big: { any } = {}
	for i = 1, 200 do
		big[i] = vector.create(i, i, i)
	end
	for _, pos in { 1, 33, 64, 65, 100, 128, 129, 200 } do
		for _, badValue in { fakeAdd, fakeTable, "x", true } do
			local copy = table.clone(big)
			copy[pos] = badValue
			local okBad, errBad = pcall(encodeMode, copy)
			assert(not okBad and string.find(tostring(errBad), "expected Vector3", 1, true) ~= nil, `native_vector {mode} bad at {pos}: {errBad}`)
		end
		local copy = table.clone(big)
		copy[pos] = nil
		if #copy == 200 then
			local okHole, errHole = pcall(encodeMode, copy)
			assert(not okHole and string.find(tostring(errHole), "expected Vector3", 1, true) ~= nil, `native_vector {mode} hole at {pos}: {errHole}`)
		end
	end
	-- string and loop encoders produce identical wire bytes, and a failed chunked validation leaves no state behind.
	local goodWire = encodeMode(big)
	assert(#goodWire == 2 + 200 * 12, "native_vector wire size")
	local holed: { any } = { vectors[1], vectors[2], vectors[3] }
	holed[2] = nil
	if #holed == 3 then
		local okHole, errHole = pcall(encodeMode, holed)
		assert(not okHole and string.find(tostring(errHole), "expected Vector3", 1, true) ~= nil, `native_vector {mode} hole: {errHole}`)
	end
	local okOob, errOob = pcall(vecArr.encode, buffer.create(10), 0, vectors, {})
	assert(not okOob and string.find(tostring(errOob), "buffer access out of bounds", 1, true) ~= nil, `native_vector {mode} oob: {errOob}`)
end
Celer.Config.FastPathMode = "auto"

-- A table whose __add returns Vector3.zero or second arg must still be rejected.
local fakeAddZero = setmetatable({ X = 1, Y = 2, Z = 3 }, {
	__add = function(_a: any, _b: any)
		return vector.zero
	end,
})
for _, mode in { "string", "loop" } do
	Celer.Config.FastPathMode = mode
	local vecArr = Celer._Compiler.compileType({ Data.Vector3F32 }, Celer.Config)
	local function enc(v: any): string
		local buf = buffer.create(4096)
		local last = vecArr.encode(buf, 0, v, {})
		return buffer.readstring(buf, 0, last)
	end
	for _, bad in { { fakeAdd, vectors[1] }, { fakeAddZero }, { vectors[1], fakeAddZero } } do
		local ok, err = pcall(enc, bad)
		assert(not ok and string.find(tostring(err), "expected Vector3", 1, true) ~= nil, `native_vector {mode} zero-__add: {err}`)
	end
	Celer.Config.FastPathMode = "auto"
end

-- Mimic Roblox where typeof(native vector) == "Vector3".
do
	local baseTypeof = typeof
	local rbxLoader = Loader.new({
		Vector3 = { new = vector.create, zero = vector.zero, one = vector.one },
		typeof = function(v: any): string
			if type(v) == "vector" then
				return "Vector3"
			end
			return baseTypeof(v)
		end,
	})
	local rbxCeler = rbxLoader:require("src/init.luau")
	rbxCeler.Config.FastPathMode = "string"
	local codec = rbxCeler._Compiler.compileType({ rbxCeler.Data.Vector3F32 }, rbxCeler.Config)
	local buf = buffer.create(4096)
	local okGood, last = pcall(codec.encode, buf, 0, { vector.create(1, 2, 3), vector.one }, {})
	assert(okGood and last == 2 + 2 * 12, "roblox-like native vector encode")
	for _, bad in { { fakeAdd, vector.one }, { fakeAddZero }, { vector.one, fakeAddZero }, { fakeTable } } do
		local okBad, errBad = pcall(codec.encode, buf, 0, bad, {})
		assert(not okBad and string.find(tostring(errBad), "expected Vector3", 1, true) ~= nil, `roblox-like bypass rejected: {errBad}`)
	end
end

-- Both encoder modes agree byte for byte.
do
	local wires: { [string]: string } = {}
	local data: { any } = {}
	for i = 1, 333 do
		data[i] = vector.create(i * 0.1, -i * 3, i / 7)
	end
	for _, mode in { "string", "loop" } do
		Celer.Config.FastPathMode = mode
		local codec = Celer._Compiler.compileType({ Data.Vector3F32 }, Celer.Config)
		local buf = buffer.create(65536)
		local last = codec.encode(buf, 0, data, {})
		wires[mode] = buffer.readstring(buf, 0, last)
	end
	assert(wires.string == wires.loop, "native_vector string/loop wire mismatch")
	Celer.Config.FastPathMode = "auto"
end

-- Studio 0.751 added `buffer.readvectorf32x3` and `buffer.writevectorf32x3`, and
-- Celer takes another path through every Vector3 codec when they exist. Lune has
-- neither, so stand-ins that raise as the real ones do go into `buffer` here.
do
	local calls = { read = 0, write = 0 }
	local withVectors: any = table.clone(buffer :: any)
	function withVectors.writevectorf32x3(b: buffer, offset: number, v: any)
		if type(v) ~= "vector" then
			error(`invalid argument #3 to 'writevectorf32x3' (vector expected, got {type(v)})`)
		elseif offset < 0 or offset + 12 > buffer.len(b) then
			error("buffer access out of bounds")
		end
		calls.write += 1
		buffer.writef32(b, offset, v.x)
		buffer.writef32(b, offset + 4, v.y)
		buffer.writef32(b, offset + 8, v.z)
	end
	function withVectors.readvectorf32x3(b: buffer, offset: number): vector
		calls.read += 1
		return vector.create(buffer.readf32(b, offset), buffer.readf32(b, offset + 4), buffer.readf32(b, offset + 8))
	end
	local builtinLoader = Loader.new({
		Vector3 = { new = vector.create, zero = vector.zero, one = vector.one },
		buffer = withVectors,
	})
	local builtin = builtinLoader:require("src/init.luau")
	local D = builtin.Data
	assert(builtinLoader:require("src/Codecs/init.luau").probeResults.hasVector3Builtin, "builtins not detected")

	local function codecOf(celer: any, schema: any): any
		return celer._Compiler.compileType(schema, celer.Config)
	end
	local function wireOf(codec: any, value: any): string
		local buf = buffer.create(65536)
		return buffer.readstring(buf, 0, (codec.encode(buf, 0, value, {})))
	end
	local function refuses(codec: any, value: any, label: string)
		local ok, err = pcall(wireOf, codec, value)
		assert(not ok and string.find(tostring(err), "Celer: expected Vector3", 1, true) ~= nil, `builtin {label}: {err}`)
	end

	local list: { any } = {}
	for i = 1, 101 do
		list[i] = vector.create(i * 1.25, -i * 0.5, i * 0.25)
	end
	local schemas = {
		{ "single", D.Vector3F32, Data.Vector3F32, sample },
		{ "array", { D.Vector3F32 }, { Data.Vector3F32 }, list },
		{ "column", D.columns({ pos = D.Vector3F32 }), Data.columns({ pos = Data.Vector3F32 }), { pos = list } },
		{ "any", D.Any, Data.Any, { list[1], "x", { at = list[2] } } },
		{ "struct", { { pos = D.Vector3F32 } }, { { pos = Data.Vector3F32 } }, { { pos = list[1] }, { pos = list[2] } } },
	}
	local function same(a: any, b: any): boolean
		if type(a) ~= "table" or type(b) ~= "table" then
			return a == b
		end
		for key, value in a do
			if not same(value, b[key]) then
				return false
			end
		end
		for key in b do
			if a[key] == nil then
				return false
			end
		end
		return true
	end
	-- Either side may lack the builtins, so the bytes have to agree.
	for _, case in schemas :: { any } do
		local label, with, without = case[1], codecOf(builtin, case[2]), codecOf(Celer, case[3])
		calls.read, calls.write = 0, 0
		local wire = wireOf(with, case[4])
		assert(wire == wireOf(without, case[4]), `builtin {label}: bytes differ`)
		local back, last = with.decode(buffer.fromstring(wire), 0, #wire, {})
		assert(last == #wire and same(back, case[4]), `builtin {label}: round trip`)
		assert(calls.write > 0 and calls.read > 0, `builtin {label}: did not use the builtins`)
	end

	local arrays = codecOf(builtin, { D.Vector3F32 })
	for _, count in { 0, 1, 2, 3, 4, 5, 7, 8 } do
		local sub = table.move(list, 1, count, 1, table.create(count))
		local wire = wireOf(arrays, sub)
		assert(#wire == 2 + count * 12, `builtin array {count}: size`)
		assert(same((arrays.decode(buffer.fromstring(wire), 0, #wire, {})), sub), `builtin array {count}: round trip`)
	end
	for _, pos in { 1, 2, 50, 100, 101 } do
		for _, bad in { fakeAdd, fakeAddZero, fakeTable, "x", 5, true } :: { any } do
			local copy = table.clone(list)
			copy[pos] = bad
			refuses(arrays, copy, `array at {pos}`)
		end
	end
	local holedList = table.clone(list)
	holedList[50] = nil
	if #holedList == 101 then
		refuses(arrays, holedList, "array hole")
	end
	refuses(codecOf(builtin, D.Vector3F32), fakeTable, "single")
	refuses(codecOf(builtin, D.columns({ pos = D.Vector3F32 })), { pos = { list[1], fakeTable } }, "column")

	-- No room left is the queue's signal to grow, and a caller's own error stays its own.
	local okOob, errOob = pcall(arrays.encode, buffer.create(50), 0, list, {})
	assert(not okOob and string.find(tostring(errOob), "buffer access out of bounds", 1, true) ~= nil, `builtin oob: {errOob}`)
	local raising = setmetatable({}, {
		__len = function()
			return 2
		end,
		__index = function()
			error("mine", 0)
		end,
	})
	local okMine, errMine = pcall(arrays.encode, buffer.create(50), 0, raising, {})
	assert(not okMine and errMine == "mine", `builtin metamethod error: {errMine}`)
	local short = wireOf(arrays, list)
	assert(not pcall(arrays.decode, buffer.fromstring(short), 0, #short - 1, {}), "builtin array: underrun accepted")
end

print("native_vector.spec: all native-vector Vector3 tests passed")
