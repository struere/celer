--!strict
-- The array and map encoders have a fast loop without per-item type checks and a
-- checked loop behind it. Both must write the same bytes, clamp the same way,
-- report bad values with Celer's own message, and let "buffer access out of
-- bounds" through, which is how the send queue knows to grow.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local Vector3 = require("@lune/roblox").Vector3

local function load(mode: string, boolEncode: string, boolDecode: string?): any
	local Celer = Loader.new():require("src/init.luau")
	Celer.Config.FastPathMode = mode
	Celer.Config.BoolEncodeMode = boolEncode
	if boolDecode ~= nil then
		Celer.Config.BoolDecodeMode = boolDecode
	end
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

-- A copied chunk can hold invalid user values even if an earlier word first
-- runs out of buffer space. The queue retries that error with a larger buffer.
do
	local tree = compile(sides[1], function(D) return { D.Boolean } end)
	local branch = compile(sides[2], function(D) return { D.Boolean } end)
	local function failAfterCopy(capacity: number, diagnosis: string): { any }
		local invalid = {}
		local values = table.create(520, false)
		values[300] = invalid :: any
		local ok, problem = pcall(tree.encode, buffer.create(capacity), 0, values, {})
		assert(not ok and string.find(tostring(problem), diagnosis, 1, true), tostring(problem))
		return setmetatable({ invalid }, { __mode = "v" })
	end

	assert(Gate.collected(failAfterCopy(34, "buffer access out of bounds")), "buffer failure retained a user value")
	assert(Gate.collected(failAfterCopy(100, "expected boolean")), "type failure retained a user value")
	-- Just past the first 32 bytes, which are read from the array itself.
	local invalid = {}
	local short = table.create(320, false)
	short[316] = invalid :: any
	assert(not pcall(tree.encode, buffer.create(34), 0, short, {}))
	local weak = setmetatable({ invalid }, { __mode = "v" })
	invalid, short = nil :: any, nil :: any
	assert(Gate.collected(weak), "a 40-byte array retained a user value")

	local outer = table.create(777, false)
	for i = 1, 777, 5 do
		outer[i] = true
	end
	local expected = bytes(branch, outer)
	local inner = table.create(513, true)
	local innerExpected = bytes(branch, inner)
	outer[9] = nil :: any
	local calls = 0
	setmetatable(outer, {
		__index = function(_, index)
			assert(index == 9, `unexpected missing slot {index}`)
			calls += 1
			assert(bytes(tree, inner) == innerExpected, "nested encode used the outer values")
			return false
		end,
	})
	assert(bytes(tree, outer) == expected and calls == 1, "reentrant tree encode changed the outer bytes")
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

	-- boolean arrays, whole bytes and the remainder (across 4/8/12-byte blocks and 256-bool GETTABLEN chunks)
	local bools = compile(side, function(D)
		return { D.Boolean }
	end)
	for _, count in { 0, 1, 7, 8, 9, 11, 12, 13, 15, 16, 17, 23, 24, 25, 31, 32, 33, 39, 40, 41, 47, 48, 49, 63, 64, 65, 95, 96, 97, 103, 104, 105, 191, 192, 193, 248, 255, 256, 257, 264, 511, 512, 513, 767, 768, 769, 959, 960, 961, 999, 1000, 1001, 1008, 1025 } do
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
	for _, at in { 1, 8, 12, 16, 17, 20, 25, 32, 48, 49, 64, 255, 256, 257, 300, 512, 513, 769, 992, 999, 1000 } do
		for _, wrong in { 1, 0, "true", {}, 0 / 0 } do
			local list: { any } = table.create(1000, true)
			list[at] = wrong
			expectError(bools, list, "expected boolean", `bools, {type(wrong)} at {at}`)
		end
	end
	-- Prime BOOL_SCRATCH256 with a valid 1000-bool encode before checking nil holes
	-- across chunk and tail boundaries.
	assert(#decoded(bools, bytes(bools, table.create(1000, true))) == 1000, "prime bool scratch")
	for _, holeAt in { 1, 16, 256, 257, 300, 512, 769, 990, 999 } do
		local hole: { any } = table.create(1000, true)
		hole[holeAt] = nil
		expectError(bools, hole, "expected boolean", `bools nil hole at {holeAt}`)
	end
	for _, size in { 16, 40, 100 } do
		expectGrowSignal(bools, table.create(1000, true), size, `boolean array {size}`)
	end

	-- u8 arrays: the 8-at-a-time lookup encoder with its tail, and 4096-byte decode slices
	local nums = compile(side, function(D)
		return { D.NumberU8 }
	end)
	for _, count in { 0, 1, 7, 8, 9, 15, 16, 17, 511, 512, 513, 1000, 5000 } do
		local list = table.create(count)
		for i = 1, count do
			list[i] = (i * 13) % 256
		end
		local back = decoded(nums, bytes(nums, list))
		assert(#back == count, `u8 array {count}`)
		for i = 1, count do
			assert(back[i] == list[i], `u8 array {count} at {i}`)
		end
	end
	do
		local back = decoded(nums, bytes(nums, { 1, 2, 3, 4, 5, 6, 7, 8, -5, 300, 2.7, 0 / 0 }))
		assert(back[8] == 8 and back[9] == 0 and back[10] == 255 and back[11] == 2 and back[12] == 0, "u8 clamping fallback")
	end
	expectError(nums, { true }, "expected number in u8 array", "u8 array bool")
	expectGrowSignal(nums, table.create(600, 7), 100, "u8 array")

	-- string -> u8 maps
	local dict = compile(side, function(D)
		return { [D.String] = D.NumberU8 }
	end)
	local clamped = decoded(dict, bytes(dict, { low = -3, high = 999, part = 1.9, nanVal = 0 / 0 }))
	assert(clamped.low == 0 and clamped.high == 255 and clamped.part == 1 and clamped.nanVal == 0, "dict clamping")
	expectError(dict, { a = "1" }, "expected number value in map", "dict string value")
	expectError(dict, { a = true }, "expected number value in map", "dict boolean value")
	expectError(dict, { [5] = 1 }, "expected string key in map", "dict number key")
	expectError(dict, { [true] = 1 }, "expected string key in map", "dict boolean key")
	local many = {}
	for i = 1, 300 do
		many[`key{i}`] = i % 256
	end
	expectGrowSignal(dict, many, 64, "dict")

	-- vector3 arrays across unroll-2 encode and unroll-4 decode boundaries
	local vecs = compile(side, function(D)
		return { D.Vector3F32 }
	end)
	for _, count in { 0, 1, 2, 3, 4, 5, 100 } do
		local list = table.create(count)
		for i = 1, count do
			list[i] = Vector3.new(i * 0.25, -i * 0.5, i * 1.25)
		end
		local back = decoded(vecs, bytes(vecs, list))
		assert(#back == count, `vector array {count}`)
		for i = 1, count do
			assert(back[i].X == list[i].X and back[i].Y == list[i].Y and back[i].Z == list[i].Z, `vector array {count} at {i}`)
		end
	end
	expectError(vecs, { { X = 1, Y = 2, Z = 3 } }, "expected Vector3", "vector array plain table")
	expectGrowSignal(vecs, table.create(100, Vector3.new(1, 2, 3)), 100, "vector array")
end

-- Both boolean encoders and decoders interop across block and chunk boundaries.
do
	local rowsEnc = load("string", "tree", "rows")
	local btestEnc = load("loop", "branch", "btest")
	local treeRows = compile(rowsEnc, function(D)
		return { D.Boolean }
	end)
	local branchBtest = compile(btestEnc, function(D)
		return { D.Boolean }
	end)
	local seed = 7
	for _, count in { 0, 1, 7, 8, 9, 11, 12, 13, 15, 16, 17, 23, 24, 25, 31, 32, 33, 39, 40, 41, 47, 48, 49, 63, 64, 65, 95, 96, 97, 103, 104, 105, 191, 192, 193, 248, 255, 256, 257, 264, 511, 512, 513, 767, 768, 769, 959, 960, 961, 999, 1000, 1001, 1008, 1025 } do
		local list = table.create(count)
		for i = 1, count do
			seed = (seed * 1103515245 + 12345) % 2147483648
			list[i] = seed >= 1073741824
		end
		local wTree = bytes(treeRows, list)
		local wBranch = bytes(branchBtest, list)
		assert(wTree == wBranch, `{count} booleans: encoders differ`)
		local dRows = decoded(treeRows, wBranch)
		local dBtest = decoded(branchBtest, wTree)
		assert(#dRows == count and #dBtest == count, `{count} booleans: decode length`)
		for i = 1, count do
			assert(dRows[i] == list[i] and dBtest[i] == list[i], `{count} booleans: interop at {i}`)
		end
	end
end

-- String arrays around the 36-string pack chunk and 512-string slice
-- boundaries, same bytes on both paths, and a long string part way through.
do
	local packed = compile(sides[1], function(D)
		return { D.String }
	end)
	local looped = compile(sides[2], function(D)
		return { D.String }
	end)
	for _, count in { 0, 1, 31, 32, 33, 35, 36, 37, 39, 40, 41, 63, 64, 65, 71, 72, 73, 79, 80, 81, 300, 511, 512, 513, 600, 1100 } do
		local list = table.create(count)
		for i = 1, count do
			list[i] = string.rep("x", i % 19)
		end
		local a, b = bytes(packed, list), bytes(looped, list)
		assert(a == b, `string array of {count}: paths write different bytes`)
		local back = decoded(packed, a)
		assert(#back == count, `string array of {count}: count`)
		for i = 1, count do
			assert(back[i] == list[i], `string array of {count} at {i}`)
		end
		if count > 0 then
			list[count] = string.rep("y", 400)
			assert(decoded(packed, bytes(packed, list))[count] == list[count], `long string last of {count}`)
		end
	end
	local list = table.create(100, "sixteen letters!")
	for _, size in { 8, 600, 1200 } do
		expectGrowSignal(packed, list, size, "string array")
	end
end

-- String -> u8 maps across 8/16/32 unpack boundaries, string vs loop interop,
-- long-key mode-1 fallback, bounded key decode, and malformed byteLen rejection.
do
	local dictStr = compile(sides[1], function(D)
		return { [D.String] = D.NumberU8 }
	end)
	local dictLoop = compile(sides[2], function(D)
		return { [D.String] = D.NumberU8 }
	end)
	for _, count in { 0, 1, 7, 8, 9, 15, 16, 17, 23, 24, 25, 31, 32, 33, 40, 48, 56, 64, 200, 300 } do
		local map = {}
		for i = 1, count do
			map[`key_{i}`] = (i * 19) % 256
		end
		local wStr = bytes(dictStr, map)
		local wLoop = bytes(dictLoop, map)
		local outLoop = decoded(dictLoop, wStr)
		local outStr = decoded(dictStr, wLoop)
		local nLoop, nStr = 0, 0
		for k, v in outLoop do
			assert(map[k] == v, `dict {count} string->loop mismatch at {k}`)
			nLoop += 1
		end
		for k, v in outStr do
			assert(map[k] == v, `dict {count} loop->string mismatch at {k}`)
			nStr += 1
		end
		assert(nLoop == count and nStr == count, `dict {count} count mismatch`)
	end

	-- Long key (>255 bytes) triggers mode 1 on both string and loop encoders.
	local longKey = string.rep("k", 260)
	local withLong = { short = 12, [longKey] = 200 }
	for _, writer in { dictStr, dictLoop } do
		for _, reader in { dictStr, dictLoop } do
			local out = decoded(reader, bytes(writer, withLong))
			assert(out.short == 12 and out[longKey] == 200, "dict mode-1 long key interop")
		end
	end

	-- Bounded maxStrLen < 255 forces checked key decode and rejects oversized keys.
	local limStr = compile(sides[1], function(D)
		return { [D.string(10)] = D.NumberU8 }
	end)
	local limLoop = compile(sides[2], function(D)
		return { [D.string(10)] = D.NumberU8 }
	end)
	local overKeyWire = bytes(dictStr, { [string.rep("z", 11)] = 4 })
	assert(not pcall(decoded, limStr, overKeyWire), "bounded dict (string) rejects 11-byte key")
	assert(not pcall(decoded, limLoop, overKeyWire), "bounded dict (loop) rejects 11-byte key")

	-- Malformed mode-0 byteLen headers must be rejected before decoding/allocating.
	local function makeBadDict(count: number, byteLen: number, payload: string, pad: number): string
		local b = buffer.create(7 + #payload + pad)
		buffer.writeu16(b, 0, count)
		buffer.writeu8(b, 2, 0)
		buffer.writeu32(b, 3, byteLen)
		if #payload > 0 then
			buffer.writestring(b, 7, payload, #payload)
		end
		return buffer.readstring(b, 0, buffer.len(b))
	end
	for _, reader in { dictStr, dictLoop } do
		assert(not pcall(decoded, reader, makeBadDict(2, 3, "abcd", 0)), "reject byteLen < count*2")
		assert(not pcall(decoded, reader, makeBadDict(1, 258, "", 300)), "reject byteLen > count*257")
		assert(not pcall(decoded, reader, makeBadDict(1, 50, "\1a\7", 10)), "reject byteLen > remaining")
		assert(not pcall(decoded, reader, makeBadDict(1, 4, "\1a\7\99", 0)), "reject corrupt trailing byte in byteLen")
		assert(not pcall(decoded, reader, makeBadDict(32, 64, string.rep("\2ab\1", 16), 0)), "reject cut-short 32-pair group")
	end
end

-- The three u8 array encoders write the same bytes, clamp the same way and let
-- the grow signal through. Only string.char takes "65" as 65.
do
	local codecs = {}
	for _, mode in { "char", "lut", "loop" } do
		local Celer = Loader.new():require("src/init.luau")
		Celer.Config.U8EncodeMode = mode
		codecs[mode] = compile(Celer, function(D)
			return { D.NumberU8 }
		end)
	end
	local seed = 99
	for _, count in { 0, 1, 7, 8, 9, 511, 512, 513, 1000, 1025 } do
		local list = table.create(count)
		for i = 1, count do
			seed = (seed * 1103515245 + 12345) % 2147483648
			list[i] = seed % 256
		end
		local want = bytes(codecs.loop, list)
		assert(bytes(codecs.char, list) == want and bytes(codecs.lut, list) == want, `u8 array {count}: encoders differ`)
	end
	local odd = { 1, 2, 3, 4, 5, 6, 7, 8, -5, 300, 2.7, 0 / 0, 9 }
	local want = bytes(codecs.loop, odd)
	assert(bytes(codecs.char, odd) == want and bytes(codecs.lut, odd) == want, "u8 array clamping differs")
	for mode, codec in codecs do
		expectGrowSignal(codec, table.create(600, 7), 100, `u8 array {mode}`)
		expectError(codec, { 1, true }, "expected number in u8 array", `u8 array {mode} bool`)
	end
	expectError(codecs.lut, { 1, 2, 3, 4, 5, 6, 7, 8, 9, "65" }, "expected number in u8 array", "u8 array lut numeric string")
end

-- Vector3 arrays with @lune/roblox userdata Vector3 under both FastPathMode = "string" and "loop".
do
	local vecStr = compile(sides[1], function(D)
		return { D.Vector3F32 }
	end)
	local vecLoop = compile(sides[2], function(D)
		return { D.Vector3F32 }
	end)
	for _, count in { 0, 1, 2, 3, 4, 5, 100 } do
		local list = table.create(count)
		for i = 1, count do
			list[i] = Vector3.new(i * 1.25, -i * 0.5, i * 0.25)
		end
		local bStr, bLoop = bytes(vecStr, list), bytes(vecLoop, list)
		assert(bStr == bLoop, `Vector3 array {count}: string vs loop wire mismatch`)
		local back = decoded(vecLoop, bStr)
		assert(#back == count, `Vector3 array {count}: count`)
		for i = 1, count do
			assert(back[i] == list[i], `Vector3 array {count} at {i}`)
		end
	end
	local big = table.create(100, Vector3.new(1, 2, 3))
	local fake = { X = 1, Y = 2, Z = 3 }
	local holed: { any } = { Vector3.new(1, 2, 3), Vector3.new(4, 5, 6), Vector3.new(7, 8, 9) }
	holed[2] = nil
	for idx, codec in { vecStr, vecLoop } do
		local tag = if idx == 1 then "string" else "loop"
		expectGrowSignal(codec, big, 10, `vec3 {tag}`)
		expectError(codec, { fake }, "expected Vector3 in array", `vec3 {tag} plain table`)
		expectError(codec, { big[1], big[2], big[3], big[4], fake }, "expected Vector3 in array", `vec3 {tag} tail table`)
		expectError(codec, { 5 }, "expected Vector3 in array", `vec3 {tag} number`)
		if #holed == 3 then
			expectError(codec, holed, "expected Vector3 in array", `vec3 {tag} nil hole`)
		end
	end
end

print("fast_encoders.spec: all fast encoder tests passed")
