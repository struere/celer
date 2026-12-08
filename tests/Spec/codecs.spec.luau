--!strict
-- Round-trip tests for all Milestone 1 schemas, fast-path parity, and schema hashing.

local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")
local Vector3 = roblox.Vector3
local Vector2 = roblox.Vector2
local CFrame = roblox.CFrame
local Instance = roblox.Instance
local Enum = roblox.Enum

local function loadCeler(fastMode: string?, boolMode: string?)
	local loader = Loader.new()
	local Celer = loader:require("src/init.luau")
	if fastMode ~= nil then
		Celer.Config.FastPathMode = fastMode
	end
	if boolMode ~= nil then
		Celer.Config.BoolDecodeMode = boolMode
	end
	return Celer
end

local Celer = loadCeler("auto", "auto")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Schema = Celer._Schema

local function roundTrip(schema: any, value: any, instances: { any }?, customCeler: any?): any
	local c = customCeler or Celer
	local codec = c._Compiler.compileType(schema, c.Config)
	local buf = buffer.create(65536)
	local instList: { any } = instances or {}
	local endOff = codec.encode(buf, 0, value, instList)
	if codec.fixedSize ~= nil then
		assert(endOff == codec.fixedSize, `expected fixedSize {codec.fixedSize}, got {endOff}`)
	end
	local decoded, readOff = codec.decode(buf, 0, endOff, instList)
	assert(readOff == endOff, `decode consumed {readOff} bytes, encode wrote {endOff}`)
	return decoded, endOff
end

local function approxEqual(a: number, b: number, eps: number?): boolean
	return math.abs(a - b) <= (eps or 1e-4)
end

-- 1. Integer primitives
do
	local intCases = {
		{ schema = Data.NumberU8, vals = { 0, 1, 127, 255 }, size = 1 },
		{ schema = Data.NumberU16, vals = { 0, 255, 256, 65535 }, size = 2 },
		{ schema = Data.NumberU32, vals = { 0, 65536, 0x7FFFFFFF, 4294967295 }, size = 4 },
		{ schema = Data.NumberI8, vals = { -128, -1, 0, 1, 127 }, size = 1 },
		{ schema = Data.NumberI16, vals = { -32768, -1, 0, 1, 32767 }, size = 2 },
		{ schema = Data.NumberI32, vals = { -2147483648, -1, 0, 1, 2147483647 }, size = 4 },
	}
	for _, tc in intCases do
		for _, v in tc.vals do
			local out, bytes = roundTrip(tc.schema, v)
			assert(bytes == tc.size, `unexpected size {bytes}`)
			assert(out == v, `int round-trip mismatch: expected {v}, got {out}`)
		end
	end
end

-- 2. Float primitives (including NaN and Inf)
do
	local f32 = roundTrip(Data.NumberF32, 3.25)
	assert(approxEqual(f32, 3.25, 1e-6), "NumberF32 mismatch")
	local f32Neg = roundTrip(Data.NumberF32, -125.5)
	assert(approxEqual(f32Neg, -125.5, 1e-5), "NumberF32 negative mismatch")
	local f32Nan = roundTrip(Data.NumberF32, 0 / 0)
	assert(f32Nan ~= f32Nan, "NumberF32 NaN mismatch")

	local f64 = roundTrip(Data.NumberF64, 1.23456789012345)
	assert(f64 == 1.23456789012345, "NumberF64 precision mismatch")
	local f64Inf = roundTrip(Data.NumberF64, math.huge)
	assert(f64Inf == math.huge, "NumberF64 inf mismatch")
end

-- 3. Boolean
do
	assert(roundTrip(Data.Boolean, true) == true, "Boolean true")
	assert(roundTrip(Data.Boolean, false) == false, "Boolean false")
end

-- 4. String (empty, ASCII, UTF-8/binary, 254, 255, 500 bytes)
do
	local strings = {
		"",
		"a",
		"hello, celer!\0with\0nulls",
		string.rep("x", 254),
		string.rep("y", 255),
		string.rep("z", 500),
	}
	for _, s in strings do
		local out = roundTrip(Data.String, s)
		assert(out == s, `String round-trip failed for len {#s}`)
	end
end

-- 5. Buffer (empty, short, 255+, binary)
do
	local lens = { 0, 1, 7, 254, 255, 512 }
	for _, len in lens do
		local b = buffer.create(len)
		for i = 0, len - 1 do
			buffer.writeu8(b, i, (i * 37 + 11) % 256)
		end
		local out = roundTrip(Data.Buffer, b)
		assert(typeof(out) == "buffer" and buffer.len(out) == len, "Buffer length mismatch")
		for i = 0, len - 1 do
			assert(buffer.readu8(out, i) == buffer.readu8(b, i), "Buffer byte mismatch")
		end
	end
end

-- 6. Vector3F32, Vector2F32, CFrameF32
do
	local v3 = Vector3.new(12.5, -45.25, 900.125)
	local outV3 = roundTrip(Data.Vector3F32, v3)
	assert(typeof(outV3) == "Vector3", "Vector3F32 typeof")
	assert(approxEqual(outV3.X, v3.X) and approxEqual(outV3.Y, v3.Y) and approxEqual(outV3.Z, v3.Z), "Vector3F32 value")

	local v2 = Vector2.new(-3.5, 42.125)
	local outV2 = roundTrip(Data.Vector2F32, v2)
	assert(typeof(outV2) == "Vector2", "Vector2F32 typeof")
	assert(approxEqual(outV2.X, v2.X) and approxEqual(outV2.Y, v2.Y), "Vector2F32 value")

	local cframes = {
		CFrame.new(0, 0, 0),
		CFrame.new(10, -20, 30.5),
		CFrame.new(1, 2, 3) * CFrame.Angles(0.5, -0.75, 1.25),
		CFrame.new(-5, 6, 7) * CFrame.Angles(math.pi, 0, 0),
		CFrame.new(4, 5, 6) * CFrame.Angles(0, math.pi, 0),
	}
	for idx, cf in cframes do
		local outCf = roundTrip(Data.CFrameF32, cf)
		assert(typeof(outCf) == "CFrame", "CFrameF32 typeof")
		local cA = { cf:GetComponents() }
		local cB = { outCf:GetComponents() }
		for k = 1, 12 do
			assert(approxEqual(cA[k], cB[k], 1e-4), `CFrame component {k} mismatch at case {idx}`)
		end
	end
end

-- 7. Instance (present and nil)
do
	local part = Instance.new("Part")
	local list: { any } = {}
	local outPart = roundTrip(Data.Instance, part, list)
	assert(outPart == part and #list == 1, "Instance Part round-trip")

	local nilList: { any } = {}
	local outNil = roundTrip(Data.Instance, nil, nilList)
	assert(outNil == nil and #nilList == 0, "Instance nil round-trip")
end

-- 8. EnumItem
do
	local enums = { Enum.Material.Plastic, Enum.Material.SmoothPlastic, Enum.KeyCode.Space }
	for _, e in enums do
		local out = roundTrip(Data.EnumItem, e)
		assert(out == e, `EnumItem mismatch for {tostring(e)}`)
	end
end

-- 9. literal (<= 256 and > 256)
do
	local lit = Data.literal("idle", "walk", "run", 42, true, false)
	for _, opt in { "idle", "walk", "run", 42, true, false } do
		assert(roundTrip(lit, opt) == opt, `literal mismatch for {tostring(opt)}`)
	end

	local bigArgs = table.create(300)
	for i = 1, 300 do
		bigArgs[i] = `opt_{i}`
	end
	local bigLit = Data.literal(table.unpack(bigArgs))
	assert(roundTrip(bigLit, "opt_1") == "opt_1", "big literal first")
	assert(roundTrip(bigLit, "opt_300") == "opt_300", "big literal last")
end

-- 10. optional (including nil, false, 0, nested)
do
	local optNum = Data.optional(Data.NumberU16)
	assert(roundTrip(optNum, nil) == nil, "optional nil")
	assert(roundTrip(optNum, 0) == 0, "optional 0")
	assert(roundTrip(optNum, 50000) == 50000, "optional 50000")

	local optBool = Data.optional(Data.Boolean)
	assert(roundTrip(optBool, nil) == nil, "optional bool nil")
	assert(roundTrip(optBool, false) == false, "optional bool false")
	assert(roundTrip(optBool, true) == true, "optional bool true")
end

-- 11. Arrays (specialized and generic, including large multi-slice > 4096)
do
	-- {NumberU8}: empty, 1, 1000, 5000
	for _, count in { 0, 1, 1000, 5000 } do
		local arr = table.create(count)
		for i = 1, count do
			arr[i] = (i * 13) % 256
		end
		local out = roundTrip({ Data.NumberU8 }, arr)
		assert(#out == count, `u8 array len {count}`)
		for i = 1, count do
			assert(out[i] == arr[i], `u8 array elem {i}`)
		end
	end

	-- {Boolean}: 0, 1, 7, 8, 9, 1000
	for _, count in { 0, 1, 7, 8, 9, 1000 } do
		local arr = table.create(count)
		for i = 1, count do
			arr[i] = (i % 3) == 0
		end
		local out = roundTrip({ Data.Boolean }, arr)
		assert(#out == count, `bool array len {count}`)
		for i = 1, count do
			assert(out[i] == arr[i], `bool array elem {i}`)
		end
	end

	-- {String}: empty, 300 short strings, >512 short strings, and mixed with >255B long strings
	assert(#roundTrip({ Data.String }, {}) == 0, "empty string array")
	for _, count in { 1, 300, 700 } do
		local arr = table.create(count)
		for i = 1, count do
			arr[i] = if i % 10 == 0 then "" else `item_{i}`
		end
		local out = roundTrip({ Data.String }, arr)
		assert(#out == count, `string array len {count}`)
		for i = 1, count do
			assert(out[i] == arr[i], `string array elem {i}`)
		end
	end
	local longStrArr = { "a", string.rep("L", 300), "b" }
	local outLongStr = roundTrip({ Data.String }, longStrArr)
	assert(#outLongStr == 3 and outLongStr[2] == longStrArr[2], "long string array")

	-- {Vector3F32}
	local vecs = table.create(100)
	for i = 1, 100 do
		vecs[i] = Vector3.new(i, -i * 0.5, i * 0.25)
	end
	local outVecs = roundTrip({ Data.Vector3F32 }, vecs)
	assert(#outVecs == 100, "Vector3 array len")
	for i = 1, 100 do
		assert(approxEqual(outVecs[i].X, vecs[i].X) and approxEqual(outVecs[i].Y, vecs[i].Y), "Vector3 array elem")
	end

	-- Generic {NumberU16}
	local u16s = { 10, 2000, 65535 }
	local outU16 = roundTrip({ Data.NumberU16 }, u16s)
	assert(#outU16 == 3 and outU16[3] == 65535, "u16 array")
end

-- 12. Structs (1..10 fields, field named "type", nested structs, array of all-u8 structs)
do
	local s1 = roundTrip({ type = Data.String }, { type = "reserved_key_name" })
	assert(s1.type == "reserved_key_name", "struct field named 'type'")

	local s10Schema = {
		f1 = Data.NumberU8,
		f2 = Data.NumberU16,
		f3 = Data.Boolean,
		f4 = Data.String,
		f5 = Data.Vector2F32,
		f6 = Data.optional(Data.NumberI16),
		f7 = Data.literal("a", "b"),
		f8 = Data.NumberF32,
		f9 = { inner = Data.NumberU8 },
		f10 = Data.Instance,
	}
	local p = Instance.new("Part")
	local insts: { any } = {}
	local s10In = {
		f1 = 7,
		f2 = 1234,
		f3 = true,
		f4 = "ten",
		f5 = Vector2.new(1, 2),
		f6 = -42,
		f7 = "b",
		f8 = 2.5,
		f9 = { inner = 99 },
		f10 = p,
	}
	local s10Out = roundTrip(s10Schema, s10In, insts)
	assert(s10Out.f1 == 7 and s10Out.f2 == 1234 and s10Out.f3 == true and s10Out.f4 == "ten", "s10 fields 1-4")
	assert(s10Out.f6 == -42 and s10Out.f7 == "b" and approxEqual(s10Out.f8, 2.5) and s10Out.f9.inner == 99 and s10Out.f10 == p, "s10 fields 6-10")

	-- Array of 6-u8 structs (Entities)
	local entSchema = { { id = Data.NumberU8, x = Data.NumberU8, y = Data.NumberU8, z = Data.NumberU8, vx = Data.NumberU8, vy = Data.NumberU8 } }
	local ents = table.create(100)
	for i = 1, 100 do
		ents[i] = { id = i % 256, x = (i * 2) % 256, y = (i * 3) % 256, z = 10, vx = 20, vy = 30 }
	end
	local outEnts = roundTrip(entSchema, ents)
	assert(#outEnts == 100 and outEnts[42].id == 42 and outEnts[42].y == 126 and outEnts[42].vy == 30, "entity struct array")
end

-- 13. Maps ({ [String] = NumberU8 } empty/200/300/long keys, and generic { [NumberU16] = Vector3F32 })
do
	local dictSchema = { [Data.String] = Data.NumberU8 }
	local emptyDict = roundTrip(dictSchema, {})
	assert(next(emptyDict) == nil, "empty dict")

	local dict300: { [string]: number } = {}
	for i = 1, 300 do
		dict300[`word_{i}`] = i % 256
	end
	local outDict = roundTrip(dictSchema, dict300)
	for k, v in dict300 do
		assert(outDict[k] == v, `dict mismatch at {k}`)
	end

	local longKeyDict = { [string.rep("k", 300)] = 77, short = 5 }
	local outLongKey = roundTrip(dictSchema, longKeyDict)
	assert(outLongKey[string.rep("k", 300)] == 77 and outLongKey.short == 5, "long key dict")

	local genMapSchema = { [Data.NumberU16] = Data.Vector3F32 }
	local genMap = { [1] = Vector3.new(1, 2, 3), [500] = Vector3.new(-4, 5, -6) }
	local outGenMap = roundTrip(genMapSchema, genMap)
	assert(approxEqual(outGenMap[1].X, 1) and approxEqual(outGenMap[500].Y, 5), "generic map")
end

-- 14. Cross-mode wire compatibility ("string" <-> "loop" and "rows" <-> "btest")
do
	local cStr = loadCeler("string", "rows")
	local cLoop = loadCeler("loop", "btest")
	local function makeParityCases(D: any)
		return {
			{ schema = { D.NumberU8 }, val = { 0, 1, 128, 255, 42 } },
			{ schema = { D.Boolean }, val = { true, false, true, true, false, false, true, false, true } },
			{ schema = { D.String }, val = { "alpha", "", "beta", string.rep("q", 255) } },
			{ schema = { { a = D.NumberU8, b = D.NumberU8, c = D.NumberU8, d = D.NumberU8, e = D.NumberU8, f = D.NumberU8 } }, val = { { a = 1, b = 2, c = 3, d = 4, e = 5, f = 6 } } },
			{ schema = { [D.String] = D.NumberU8 }, val = { apple = 1, banana = 200, [""] = 0 } },
		}
	end
	local strCases = makeParityCases(cStr.Data)
	local loopCases = makeParityCases(cLoop.Data)
	for idx = 1, #strCases do
		local pc = strCases[idx]
		local lc = loopCases[idx]
		local encStr = cStr._Compiler.compileType(pc.schema, cStr.Config)
		local decLoop = cLoop._Compiler.compileType(lc.schema, cLoop.Config)
		local encLoop = cLoop._Compiler.compileType(lc.schema, cLoop.Config)
		local decStr = cStr._Compiler.compileType(pc.schema, cStr.Config)

		local b1 = buffer.create(4096)
		local n1 = encStr.encode(b1, 0, pc.val, {})
		local v1, r1 = decLoop.decode(b1, 0, n1, {})
		assert(r1 == n1, `parity str->loop consumed mismatch at {idx}`)

		local b2 = buffer.create(4096)
		local n2 = encLoop.encode(b2, 0, pc.val, {})
		local v2, r2 = decStr.decode(b2, 0, n2, {})
		assert(r2 == n2, `parity loop->str consumed mismatch at {idx}`)

		assert(n1 == n2, `wire size mismatch between string and loop at {idx}: {n1} vs {n2}`)
		if idx == 4 then
			assert(v1[1].f == 6 and v2[1].f == 6, "struct parity")
		elseif idx == 5 then
			assert(v1.apple == 1 and v2.banana == 200 and v1[""] == 0, "dict parity")
		else
			assert(#v1 == #pc.val and #v2 == #pc.val, "array parity")
		end
	end
end

-- 15. Tuple compiler (0, 1, 2, 3, 4+ args) & fixedSize tracking
do
	local t0 = Compiler.compileTuple({}, Celer.Config)
	assert(t0.fixedSize == 0, "0-arg fixedSize")
	local b0 = buffer.create(16)
	assert(t0.encode(b0, 0, {}) == 0 and t0.decode(b0, 0, 0) == 0, "0-arg tuple")

	local t2 = Compiler.compileTuple({ Data.Vector3F32, Data.NumberU8 }, Celer.Config)
	assert(t2.fixedSize == 13, "2-arg fixedSize")
	local b2 = buffer.create(32)
	local end2 = t2.encode(b2, 0, {}, Vector3.new(1, 2, 3), 99)
	assert(end2 == 13)
	local r2, rv, rn = t2.decode(b2, 0, end2)
	assert(r2 == 13 and rv.X == 1 and rn == 99, "2-arg decode")

	local t4 = Compiler.compileTuple({ Data.NumberU8, Data.String, Data.Boolean, Data.optional(Data.NumberU16) }, Celer.Config)
	assert(t4.fixedSize == nil, "variable tuple fixedSize is nil")
	local b4 = buffer.create(64)
	local end4 = t4.encode(b4, 0, {}, 12, "hi", true, nil)
	local r4, a1, a2, a3, a4 = t4.decode(b4, 0, end4)
	assert(r4 == end4 and a1 == 12 and a2 == "hi" and a3 == true and a4 == nil, "4-arg decode")
end

-- 16. Schema canonicalization and hashing
do
	local h1 = Schema.hashSchemas({ { a = Data.NumberU8, b = Data.String } })
	local h2 = Schema.hashSchemas({ { b = Data.String, a = Data.NumberU8 } })
	local h3 = Schema.hashSchemas({ { a = Data.NumberU16, b = Data.String } })
	local h4 = Schema.hashSchemas({ Data.literal("a", "b") })
	local h5 = Schema.hashSchemas({ Data.literal("b", "a") })
	assert(#h1 == 8 and h1 == h2, "struct key order does not affect schema hash")
	assert(h1 ~= h3, "different field types produce different hashes")
	assert(h4 ~= h5, "literal option order affects hash")
end

print("codecs.spec: all round-trip tests passed")

-- String -> u8 maps around the eight-pair unpack groups and 256-pair slices,
-- with the encoder and decoder paths mixed, and with a key limit under 255.
do
	local paths = { loadCeler("string", "auto"), loadCeler("loop", "auto") }
	for _, count in { 1, 7, 8, 9, 16, 255, 256, 257, 264, 520 } do
		local dict = {}
		for i = 1, count do
			dict[`k{i}`] = i % 256
		end
		for _, writer in paths do
			for _, reader in paths do
				local enc = writer._Compiler.compileType({ [writer.Data.String] = writer.Data.NumberU8 }, writer.Config)
				local dec = reader._Compiler.compileType({ [reader.Data.String] = reader.Data.NumberU8 }, reader.Config)
				local buf = buffer.create(65536)
				local last = enc.encode(buf, 0, dict, {})
				local out, read = dec.decode(buf, 0, last, {})
				assert(read == last, `map of {count}: consumed {read} of {last}`)
				local seen = 0
				for k, v in out do
					assert(dict[k] == v, `map of {count}: wrong value for {k}`)
					seen += 1
				end
				assert(seen == count, `map of {count}: got {seen} pairs`)
				-- The decoded table is a normal, independent table.
				out.extra = 1
				assert(dec.decode(buf, 0, last, {}).extra == nil, "decoded maps are not shared")
			end
		end
	end
	for _, side in paths do
		local limited = side._Compiler.compileType(side.Data.map(side.Data.string(4), side.Data.NumberU8, 8), side.Config)
		local open = side._Compiler.compileType({ [side.Data.String] = side.Data.NumberU8 }, side.Config)
		local buf = buffer.create(256)
		local last = open.encode(buf, 0, { toolong = 1 }, {})
		assert(not pcall(limited.decode, buf, 0, last, {}), "over-long key rejected on decode")
		local strings = side._Compiler.compileType({ side.Data.string(4) }, side.Config)
		local any = side._Compiler.compileType({ side.Data.String }, side.Config)
		last = any.encode(buf, 0, { "ok", "toolong" }, {})
		assert(not pcall(strings.decode, buf, 0, last, {}), "over-long string rejected on decode")
	end
	print("codecs.spec: map grouping and key limit tests passed")
end

-- String arrays may send a number as its digits (see DESIGN.md), but a value
-- with no text form raises on every path.
do
	for _, mode in { "string", "loop" } do
		local side = loadCeler(mode, "auto")
		local codec = side._Compiler.compileType({ side.Data.String }, side.Config)
		local buf = buffer.create(65536)
		for _, count in { 1, 512, 513 } do
			for _, wrong in { true, {} } do
				local list: { any } = table.create(count, "ok")
				list[count] = wrong
				assert(not pcall(codec.encode, buf, 0, list, {}), `{mode}: {count} items ending in a {type(wrong)}`)
			end
		end
		local ok, last = pcall(codec.encode, buf, 0, { 5 }, {})
		if ok then
			assert(codec.decode(buf, 0, last, {})[1] == "5", `{mode}: a converted number arrives as its digits`)
		end
	end
	print("codecs.spec: string array value checks passed")
end
