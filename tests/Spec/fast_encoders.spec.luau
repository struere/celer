--!strict
-- The array and map encoders have a fast loop without per-item type checks and a
-- checked loop behind it. Both must write the same bytes, clamp the same way,
-- report bad values with Celer's own message, and let "buffer access out of
-- bounds" through, which is how the send queue knows to grow.

local Loader = require("../Harness/Loader")

local function load(mode: string, boolEncode: string): any
	local Celer = Loader.new():require("src/init.luau")
	Celer.Config.FastPathMode = mode
	Celer.Config.BoolEncodeMode = boolEncode
	return Celer
end

local sides = { load("string", "tree"), load("loop", "branch") }

local function compile(side: any, build: (D: any) -> any): any
	return side._Compiler.compileType(build(side.Data), side.Config)
end

local function bytes(codec: any, value: any): string
	local buf = buffer.create(65536)
	local last = codec.encode(buf, 0, value, {})
	return buffer.readstring(buf, 0, last)
end

local function decoded(codec: any, data: string): any
	return (codec.decode(buffer.fromstring(data), 0, #data, {}))
end

local function expectError(codec: any, value: any, needle: string, label: string)
	local ok, err = pcall(bytes, codec, value)
	assert(not ok, `{label}: expected an error`)
	assert(string.find(tostring(err), needle, 1, true) ~= nil, `{label}: error '{err}' should mention '{needle}'`)
end

local function expectGrowSignal(codec: any, value: any, size: number, label: string)
	local ok, err = pcall(codec.encode, buffer.create(size), 0, value, {})
	assert(not ok, `{label}: a {size}-byte buffer is too small`)
	assert(string.find(tostring(err), "buffer access out of bounds", 1, true) ~= nil, `{label}: got '{err}'`)
end

local entity = function(D: any)
	return { { a = D.NumberU8, b = D.NumberU8, c = D.NumberU8, d = D.NumberU8, e = D.NumberU8, f = D.NumberU8 } }
end
local pair = function(D: any)
	return { { x = D.NumberU8, y = D.NumberU8 } }
end

for _, side in sides do
	-- u8 struct arrays, the six-field loop and the general one
	local six, two = compile(side, entity), compile(side, pair)
	local row = { a = -5, b = 300, c = 2.7, d = 0 / 0, e = 255, f = 0 }
	local out = decoded(six, bytes(six, { row }))[1]
	assert(out.a == 0 and out.b == 255 and out.c == 2 and out.d == 0 and out.e == 255 and out.f == 0, "u8 clamping")
	assert(decoded(two, bytes(two, { { x = 9, y = -1 } }))[1].y == 0, "u8 clamping, general loop")
	for _, wrong in { "1", true, {} } do
		local bad = table.clone(row)
		bad.d = wrong
		expectError(six, { bad }, "expected number for u8 field 'd'", `six fields, {type(wrong)}`)
		expectError(two, { { x = 1, y = wrong } }, "expected number for u8 field 'y'", `two fields, {type(wrong)}`)
	end
	expectError(six, { 5 }, "expected table for struct", "six fields, not a table")
	expectError(six, { { a = 1 } }, "expected number for u8 field", "six fields, missing field")
	expectGrowSignal(six, table.create(20, row), 32, "u8 struct array")
	for _, count in { 0, 1, 2, 3, 5, 6, 7, 100 } do
		local batch = table.create(count)
		for i = 1, count do
			batch[i] = { a = (i * 3) % 256, b = (i * 5) % 256, c = (i * 7) % 256, d = (i * 11) % 256, e = (i * 13) % 256, f = (i * 17) % 256 }
		end
		local back = decoded(six, bytes(six, batch))
		assert(#back == count, `six fields count {count}`)
		for i = 1, count do
			local r = back[i]
			local e = batch[i]
			assert(r.a == e.a and r.b == e.b and r.c == e.c and r.d == e.d and r.e == e.e and r.f == e.f, `six fields {count} item {i}`)
		end
	end

	-- boolean arrays, whole bytes and the remainder
	local bools = compile(side, function(D)
		return { D.Boolean }
	end)
	for _, count in { 0, 1, 7, 8, 9, 16, 23, 24, 27, 64, 67, 1000 } do
		local list = table.create(count)
		for i = 1, count do
			list[i] = (i * 7) % 3 == 0
		end
		local back = decoded(bools, bytes(bools, list))
		assert(#back == count, `bools {count}`)
		for i = 1, count do
			assert(back[i] == list[i], `bools {count} at {i}`)
		end
	end
	for _, at in { 1, 8, 12, 17, 20, 25 } do
		for _, wrong in { 1, "true", {} } do
			local list: { any } = table.create(25, true)
			list[at] = wrong
			expectError(bools, list, "expected boolean", `bools, {type(wrong)} at {at}`)
		end
	end
	expectGrowSignal(bools, table.create(800, true), 16, "boolean array")

	-- string -> u8 maps
	local dict = compile(side, function(D)
		return { [D.String] = D.NumberU8 }
	end)
	local clamped = decoded(dict, bytes(dict, { low = -3, high = 999, part = 1.9 }))
	assert(clamped.low == 0 and clamped.high == 255 and clamped.part == 1, "dict clamping")
	expectError(dict, { a = "1" }, "expected number value in map", "dict string value")
	expectError(dict, { a = true }, "expected number value in map", "dict boolean value")
	expectError(dict, { [5] = 1 }, "expected string key in map", "dict number key")
	expectError(dict, { [true] = 1 }, "expected string key in map", "dict boolean key")
	local many = {}
	for i = 1, 300 do
		many[`key{i}`] = i % 256
	end
	expectGrowSignal(dict, many, 64, "dict")
end

-- Both boolean encoders write the same bytes.
do
	local tree = compile(sides[1], function(D)
		return { D.Boolean }
	end)
	local branch = compile(sides[2], function(D)
		return { D.Boolean }
	end)
	local seed = 7
	for _, count in { 8, 16, 24, 40, 999, 1000, 1008 } do
		local list = table.create(count)
		for i = 1, count do
			seed = (seed * 1103515245 + 12345) % 2147483648
			list[i] = seed >= 1073741824
		end
		assert(bytes(tree, list) == bytes(branch, list), `{count} booleans: encoders differ`)
	end
end

-- String arrays around the 32-string and 512-string boundaries, same bytes on
-- both paths, and a long string part way through.
do
	local packed = compile(sides[1], function(D)
		return { D.String }
	end)
	local looped = compile(sides[2], function(D)
		return { D.String }
	end)
	for _, count in { 1, 31, 32, 33, 63, 64, 65, 300, 511, 512, 513, 1100 } do
		local list = table.create(count)
		for i = 1, count do
			list[i] = string.rep("x", i % 19)
		end
		local a, b = bytes(packed, list), bytes(looped, list)
		assert(a == b, `string array of {count}: paths write different bytes`)
		local back = decoded(packed, a)
		for i = 1, count do
			assert(back[i] == list[i], `string array of {count} at {i}`)
		end
		list[count] = string.rep("y", 400)
		assert(decoded(packed, bytes(packed, list))[count] == list[count], `long string last of {count}`)
	end
	local list = table.create(100, "sixteen letters!")
	for _, size in { 8, 600, 1200 } do
		expectGrowSignal(packed, list, size, "string array")
	end
end

print("fast_encoders.spec: all fast encoder tests passed")
