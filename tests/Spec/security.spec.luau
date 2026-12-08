--!strict
-- Security, clamping, length limits, hostile input, and invalid schema tests.

local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")
local Instance = roblox.Instance

local function expectError(fn: () -> (), label: string)
	local ok, err = pcall(fn)
	assert(not ok, `expected error for {label}, but succeeded`)
	assert(err ~= nil, `missing error message for {label}`)
end

local Celer = Loader.new():require("src/init.luau")
local Data = Celer.Data
local Compiler = Celer._Compiler

-- 1. Integer clamping (underflow, overflow, Inf, -Inf, NaN)
do
	local clampCases = {
		{ schema = Data.NumberU8, input = -10, expected = 0 },
		{ schema = Data.NumberU8, input = 300, expected = 255 },
		{ schema = Data.NumberU8, input = math.huge, expected = 255 },
		{ schema = Data.NumberU8, input = -math.huge, expected = 0 },
		{ schema = Data.NumberU8, input = 0 / 0, expected = 0 },
		{ schema = Data.NumberU16, input = -1, expected = 0 },
		{ schema = Data.NumberU16, input = 99999, expected = 65535 },
		{ schema = Data.NumberU16, input = 0 / 0, expected = 0 },
		{ schema = Data.NumberU32, input = -5, expected = 0 },
		{ schema = Data.NumberU32, input = 5e10, expected = 4294967295 },
		{ schema = Data.NumberI8, input = -500, expected = -128 },
		{ schema = Data.NumberI8, input = 500, expected = 127 },
		{ schema = Data.NumberI8, input = 0 / 0, expected = 0 },
		{ schema = Data.NumberI16, input = -50000, expected = -32768 },
		{ schema = Data.NumberI16, input = 50000, expected = 32767 },
		{ schema = Data.NumberI32, input = -5e10, expected = -2147483648 },
		{ schema = Data.NumberI32, input = 5e10, expected = 2147483647 },
	}
	local buf = buffer.create(16)
	for i, tc in clampCases do
		local c = Compiler.compileType(tc.schema, Celer.Config)
		local endOff = c.encode(buf, 0, tc.input, {})
		local out = c.decode(buf, 0, endOff, {})
		assert(out == tc.expected, `clamp case {i} failed: expected {tc.expected}, got {out}`)
	end
end

-- 2. Encode & decode length limits (String, Buffer, Array, Map)
do
	local smallLoader = Loader.new()
	local SmallCeler = smallLoader:require("src/init.luau")
	SmallCeler.Config.MaxStringLength = 10
	SmallCeler.Config.MaxBufferLength = 10
	SmallCeler.Config.MaxArrayLength = 5
	SmallCeler.Config.MaxMapLength = 4

	local sCodec = SmallCeler._Compiler.compileType(SmallCeler.Data.String, SmallCeler.Config)
	local bCodec = SmallCeler._Compiler.compileType(SmallCeler.Data.Buffer, SmallCeler.Config)
	local aCodec = SmallCeler._Compiler.compileType({ SmallCeler.Data.NumberU8 }, SmallCeler.Config)
	local saCodec = SmallCeler._Compiler.compileType({ SmallCeler.Data.String }, SmallCeler.Config)
	local mCodec = SmallCeler._Compiler.compileType({ [SmallCeler.Data.String] = SmallCeler.Data.NumberU8 }, SmallCeler.Config)

	local tmp = buffer.create(1024)
	expectError(function()
		sCodec.encode(tmp, 0, "12345678901", {})
	end, "string encode limit")
	expectError(function()
		bCodec.encode(tmp, 0, buffer.create(11), {})
	end, "buffer encode limit")
	expectError(function()
		aCodec.encode(tmp, 0, { 1, 2, 3, 4, 5, 6 }, {})
	end, "array encode limit")
	expectError(function()
		saCodec.encode(tmp, 0, { "12345678901" }, {})
	end, "string array item encode limit")
	expectError(function()
		mCodec.encode(tmp, 0, { a = 1, b = 2, c = 3, d = 4, e = 5 }, {})
	end, "map encode limit")

	-- Now decode payloads encoded with large limits using small-limit decoders.
	local fullStr = Compiler.compileType(Data.String, Celer.Config)
	local sEnd = fullStr.encode(tmp, 0, "12345678901", {})
	expectError(function()
		sCodec.decode(tmp, 0, sEnd, {})
	end, "string decode limit")

	local fullBuf = Compiler.compileType(Data.Buffer, Celer.Config)
	local bEnd = fullBuf.encode(tmp, 0, buffer.create(11), {})
	expectError(function()
		bCodec.decode(tmp, 0, bEnd, {})
	end, "buffer decode limit")

	local fullArr = Compiler.compileType({ Data.NumberU8 }, Celer.Config)
	local aEnd = fullArr.encode(tmp, 0, { 1, 2, 3, 4, 5, 6 }, {})
	expectError(function()
		aCodec.decode(tmp, 0, aEnd, {})
	end, "array decode limit")

	local fullMap = Compiler.compileType({ [Data.String] = Data.NumberU8 }, Celer.Config)
	local mEnd = fullMap.encode(tmp, 0, { a = 1, b = 2, c = 3, d = 4, e = 5 }, {})
	expectError(function()
		mCodec.decode(tmp, 0, mEnd, {})
	end, "map decode limit")
end

-- 3. Hostile forged wire payloads (claimed huge counts, truncated buffers, invalid tags/bytes)
do
	local hostile = buffer.create(16)
	-- String claiming 50000 bytes on a 5-byte slice
	buffer.writeu8(hostile, 0, 255)
	buffer.writeu32(hostile, 1, 50000)
	local sCodec = Compiler.compileType(Data.String, Celer.Config)
	expectError(function()
		sCodec.decode(hostile, 0, 5, {})
	end, "hostile string length")

	-- Buffer claiming 50000 bytes
	local bCodec = Compiler.compileType(Data.Buffer, Celer.Config)
	expectError(function()
		bCodec.decode(hostile, 0, 5, {})
	end, "hostile buffer length")

	-- Array claiming 65000 Vector3s in 2 bytes
	buffer.writeu16(hostile, 0, 65000)
	local vArrCodec = Compiler.compileType({ Data.Vector3F32 }, Celer.Config)
	expectError(function()
		vArrCodec.decode(hostile, 0, 2, {})
	end, "hostile vector3 array count")

	-- Map claiming 65000 entries in 4 bytes
	buffer.writeu16(hostile, 0, 65000)
	buffer.writeu8(hostile, 2, 1)
	local mCodec = Compiler.compileType({ [Data.String] = Data.NumberU8 }, Celer.Config)
	expectError(function()
		mCodec.decode(hostile, 0, 4, {})
	end, "hostile map count")

	-- Boolean invalid byte (2)
	buffer.writeu8(hostile, 0, 2)
	local boolCodec = Compiler.compileType(Data.Boolean, Celer.Config)
	expectError(function()
		boolCodec.decode(hostile, 0, 1, {})
	end, "invalid boolean byte")

	-- Optional invalid tag (2)
	local optCodec = Compiler.compileType(Data.optional(Data.NumberU8), Celer.Config)
	expectError(function()
		optCodec.decode(hostile, 0, 2, {})
	end, "invalid optional tag")

	-- Literal invalid index
	buffer.writeu8(hostile, 0, 5)
	local litCodec = Compiler.compileType(Data.literal("only", "two"), Celer.Config)
	expectError(function()
		litCodec.decode(hostile, 0, 1, {})
	end, "invalid literal index")

	-- Unknown EnumType / unknown EnumItem
	local enumCodec = Compiler.compileType(Data.EnumItem, Celer.Config)
	local eBuf = buffer.create(64)
	buffer.writeu8(eBuf, 0, 12)
	buffer.writestring(eBuf, 1, "NoSuchEnumXX")
	buffer.writeu8(eBuf, 13, 3)
	buffer.writestring(eBuf, 14, "Foo")
	expectError(function()
		enumCodec.decode(eBuf, 0, 17, {})
	end, "unknown EnumType")

	buffer.writeu8(eBuf, 0, 8)
	buffer.writestring(eBuf, 1, "Material")
	buffer.writeu8(eBuf, 9, 10)
	buffer.writestring(eBuf, 10, "NoSuchItem")
	expectError(function()
		enumCodec.decode(eBuf, 0, 20, {})
	end, "unknown EnumItem")

	-- Hostile NaN map key on wire
	local nanMapCodec = Compiler.compileType({ [Data.NumberF64] = Data.NumberU8 }, Celer.Config)
	local nanBuf = buffer.create(16)
	buffer.writeu16(nanBuf, 0, 1)
	buffer.writef64(nanBuf, 2, 0 / 0)
	buffer.writeu8(nanBuf, 10, 42)
	expectError(function()
		nanMapCodec.decode(nanBuf, 0, 11, {})
	end, "NaN map key on wire")

	-- Non-Instance entry in Instance side list must decode as nil (not return forged table/string)
	local instCodec = Compiler.compileType(Data.Instance, Celer.Config)
	local iBuf = buffer.create(4)
	buffer.writeu16(iBuf, 0, 1)
	local decodedFake, nextOff = instCodec.decode(iBuf, 0, 2, { "not an instance" })
	assert(decodedFake == nil and nextOff == 2, "non-Instance entry must decode as nil")

	local decodedTable, _ = instCodec.decode(iBuf, 0, 2, { { Name = "Spoof" } })
	assert(decodedTable == nil, "table entry in side list must decode as nil")

	-- Hostile NaN/Inf CFrame rotation decodes safely without crashing
	local cfCodec = Compiler.compileType(Data.CFrameF32, Celer.Config)
	local cfBuf = buffer.create(24)
	buffer.writef32(cfBuf, 0, 1)
	buffer.writef32(cfBuf, 4, 2)
	buffer.writef32(cfBuf, 8, 3)
	buffer.writef32(cfBuf, 12, 0 / 0)
	buffer.writef32(cfBuf, 16, math.huge)
	buffer.writef32(cfBuf, 20, 0)
	local safeCf, cfOff = cfCodec.decode(cfBuf, 0, 24, {})
	assert(typeof(safeCf) == "CFrame" and cfOff == 24, "hostile CFrame decodes to valid CFrame")
end

-- 4. Bad encode argument types & invalid schemas
do
	local tmp = buffer.create(64)
	local u8c = Compiler.compileType(Data.NumberU8, Celer.Config)
	expectError(function()
		u8c.encode(tmp, 0, "bad", {})
	end, "string to NumberU8")

	local boolc = Compiler.compileType(Data.Boolean, Celer.Config)
	expectError(function()
		boolc.encode(tmp, 0, 1, {})
	end, "number to Boolean")

	local strc = Compiler.compileType(Data.String, Celer.Config)
	expectError(function()
		strc.encode(tmp, 0, 123, {})
	end, "number to String")

	local instc = Compiler.compileType(Data.Instance, Celer.Config)
	expectError(function()
		instc.encode(tmp, 0, {}, {})
	end, "table to Instance")

	local litc = Compiler.compileType(Data.literal("a", "b"), Celer.Config)
	expectError(function()
		litc.encode(tmp, 0, "c", {})
	end, "unlisted literal value")

	expectError(function()
		Compiler.compileType({}, Celer.Config)
	end, "empty table schema")
	expectError(function()
		Compiler.compileType({ [1] = Data.NumberU8, foo = Data.Boolean }, Celer.Config)
	end, "mixed array+struct keys")
	expectError(function()
		local cyc: any = {}
		cyc.selfRef = cyc
		Compiler.compileType(cyc, Celer.Config)
	end, "cyclic schema")
	expectError(function()
		Data.literal()
	end, "empty literal")
	expectError(function()
		Data.literal(nil :: any)
	end, "nil in literal")
	expectError(function()
		Data.literal("dup", "dup")
	end, "duplicate literal")
end

print("security.spec: all security and validation tests passed")
