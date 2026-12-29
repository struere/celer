--!native
--!optimize 2
-- Data.Any (self-describing values) and Data.oneOf (a tagged choice of schemas).

local Primitives = require(script.Parent.Primitives)
local Roblox = require(script.Parent.Roblox)

local Dynamic = {}

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local readu16 = buffer.readu16
local writeu16 = buffer.writeu16
local readu32 = buffer.readu32
local writeu32 = buffer.writeu32
local readi16 = buffer.readi16
local writei16 = buffer.writei16
local readi32 = buffer.readi32
local writei32 = buffer.writei32
local readf32 = buffer.readf32
local writef32 = buffer.writef32
local readf64 = buffer.readf64
local writef64 = buffer.writef64
local readstring = buffer.readstring
local writestring = buffer.writestring
local bufCopy = buffer.copy
local bufLen = buffer.len
local floor = math.floor
local clamp = math.clamp
local band = bit32.band
local rshift = bit32.rshift

-- Data.Any wire tags. Part of the wire format: append, never renumber.
local T_NIL = 0
local T_FALSE = 1
local T_TRUE = 2
local T_U8 = 3
local T_I16 = 4
local T_I32 = 5
local T_F32 = 6
local T_F64 = 7
local T_STR = 8
local T_BUF = 9
local T_V3 = 10
local T_V2 = 11
local T_CF_POS = 12
local T_CF = 13
local T_COLOR3 = 14
local T_ENUM = 15
local T_INST = 16
local T_UDIM = 17
local T_UDIM2 = 18
local T_BRICK = 19
local T_NUMRANGE = 20
local T_RECT = 21
local T_V2I16 = 22
local T_V3I16 = 23
local T_R3I16 = 24
local T_FACES = 25
local T_AXES = 26
local T_ARRAY = 27
local T_MAP = 28
-- A table with both: its run of values from index 1, then its other keys.
local T_MIXED = 29
local T_RAY = 30
local T_REGION3 = 31
local T_NUMSEQ = 32
local T_COLORSEQ = 33
local T_NUMSEQ_KEY = 34
local T_COLORSEQ_KEY = 35
local T_PHYSICAL = 36
local T_DATETIME = 37
local T_TWEENINFO = 38
local T_FONT = 39
-- 64 + i: an item of the i-th enum a `Data.any({ enums = ... })` lists, as its
-- u16 Value. Tags 40 to 63 are free for more types.
local T_ENUM_LISTED = 64
local MAX_LISTED_ENUMS = 64

-- An enum's name, without the "Enum." prefix Lune adds. Weak keys: an EnumType
-- is not guaranteed to be the same object each time it is read.
local enumNames: { [any]: string } = setmetatable({}, { __mode = "k" }) :: any
local function enumName(enumType: any): string
	local name = enumNames[enumType]
	if name == nil then
		name = (string.gsub(tostring(enumType), "^Enum%.", ""))
		enumNames[enumType] = name
	end
	return name
end

-- An enum's items by Value, built on first use. When two items share a Value
-- the first is kept, and the other is sent by name.
local itemsByValueCache: { [string]: { [number]: EnumItem } } = {}
local function itemsByValue(name: string): { [number]: EnumItem }
	local map = itemsByValueCache[name]
	if map == nil then
		map = {}
		for _, item in (Enum :: any)[name]:GetEnumItems() do
			if map[item.Value] == nil then
				map[item.Value] = item
			end
		end
		itemsByValueCache[name] = map
	end
	return map
end

Dynamic.MAX_LISTED_ENUMS = MAX_LISTED_ENUMS

local function enumItemByValue(name: string, value: number): EnumItem
	local item = itemsByValue(name)[value]
	if item == nil then
		error(`Celer: invalid {name} value {value}`)
	end
	return item
end

-- Lengths: one byte below 255, else 255 and a u32, as strings do.
local function writeLen(buf: buffer, off: number, n: number): number
	if n < 255 then
		writeu8(buf, off, n)
		return off + 1
	end
	writeu8(buf, off, 255)
	writeu32(buf, off + 1, n)
	return off + 5
end

local function clampI32(v: number): number
	if v ~= v then
		return 0
	end
	return clamp(v, -2147483648, 2147483647)
end

local function clampI16(v: number): number
	if v ~= v then
		return 0
	end
	return clamp(v, -32768, 32767)
end

local function encodeV2(buf: buffer, off: number, v: Vector2): number
	writeu8(buf, off, T_V2)
	writef32(buf, off + 1, v.X)
	writef32(buf, off + 5, v.Y)
	return off + 9
end

local function encodeColor3(buf: buffer, off: number, v: Color3): number
	writeu8(buf, off, T_COLOR3)
	writef32(buf, off + 1, v.R)
	writef32(buf, off + 5, v.G)
	writef32(buf, off + 9, v.B)
	return off + 13
end

local function encodeUDim(buf: buffer, off: number, v: UDim): number
	writeu8(buf, off, T_UDIM)
	writef32(buf, off + 1, v.Scale)
	writei32(buf, off + 5, clampI32(v.Offset))
	return off + 9
end

local function encodeUDim2(buf: buffer, off: number, v: UDim2): number
	local x, y = v.X, v.Y
	writeu8(buf, off, T_UDIM2)
	writef32(buf, off + 1, x.Scale)
	writei32(buf, off + 5, clampI32(x.Offset))
	writef32(buf, off + 9, y.Scale)
	writei32(buf, off + 13, clampI32(y.Offset))
	return off + 17
end

local function encodeBrickColor(buf: buffer, off: number, v: BrickColor): number
	writeu8(buf, off, T_BRICK)
	writeu16(buf, off + 1, clamp(v.Number, 0, 65535))
	return off + 3
end

local function encodeNumberRange(buf: buffer, off: number, v: NumberRange): number
	writeu8(buf, off, T_NUMRANGE)
	writef32(buf, off + 1, v.Min)
	writef32(buf, off + 5, v.Max)
	return off + 9
end

local function encodeRect(buf: buffer, off: number, v: Rect): number
	local minP, maxP = v.Min, v.Max
	writeu8(buf, off, T_RECT)
	writef32(buf, off + 1, minP.X)
	writef32(buf, off + 5, minP.Y)
	writef32(buf, off + 9, maxP.X)
	writef32(buf, off + 13, maxP.Y)
	return off + 17
end

local function encodeV2i16(buf: buffer, off: number, v: Vector2int16): number
	writeu8(buf, off, T_V2I16)
	writei16(buf, off + 1, clampI16(v.X))
	writei16(buf, off + 3, clampI16(v.Y))
	return off + 5
end

local function encodeV3i16(buf: buffer, off: number, v: Vector3int16): number
	writeu8(buf, off, T_V3I16)
	writei16(buf, off + 1, clampI16(v.X))
	writei16(buf, off + 3, clampI16(v.Y))
	writei16(buf, off + 5, clampI16(v.Z))
	return off + 7
end

local function encodeR3i16(buf: buffer, off: number, v: Region3int16): number
	local minV, maxV = v.Min, v.Max
	writeu8(buf, off, T_R3I16)
	writei16(buf, off + 1, clampI16(minV.X))
	writei16(buf, off + 3, clampI16(minV.Y))
	writei16(buf, off + 5, clampI16(minV.Z))
	writei16(buf, off + 7, clampI16(maxV.X))
	writei16(buf, off + 9, clampI16(maxV.Y))
	writei16(buf, off + 11, clampI16(maxV.Z))
	return off + 13
end

local function encodeFaces(buf: buffer, off: number, v: Faces): number
	local mask = (if v.Right then 1 else 0)
		+ (if v.Top then 2 else 0)
		+ (if v.Back then 4 else 0)
		+ (if v.Left then 8 else 0)
		+ (if v.Bottom then 16 else 0)
		+ (if v.Front then 32 else 0)
	writeu16(buf, off, T_FACES + mask * 256)
	return off + 2
end

local function encodeAxes(buf: buffer, off: number, v: Axes): number
	local mask = (if v.X then 1 else 0)
		+ (if v.Y then 2 else 0)
		+ (if v.Z then 4 else 0)
	writeu16(buf, off, T_AXES + mask * 256)
	return off + 2
end

-- Weak keys: cache exact wire bytes for unlisted EnumItems without retaining mocks.
local unlistedEnumWire: { [EnumItem]: string } = setmetatable({}, { __mode = "k" }) :: any
local function encodeUnlistedEnum(buf: buffer, off: number, v: EnumItem): number
	local packed = unlistedEnumWire[v]
	if packed ~= nil then
		local plen = #packed
		writestring(buf, off, packed, plen)
		return off + plen
	end
	local ename = enumName(v.EnumType)
	local iname = v.Name
	local elen = #ename
	local ilen = #iname
	if elen > 255 or ilen > 255 then
		error("Celer: EnumItem name exceeds 255 bytes")
	end
	packed = string.char(T_ENUM, elen) .. ename .. string.char(ilen) .. iname
	unlistedEnumWire[v] = packed
	local plen = #packed
	writestring(buf, off, packed, plen)
	return off + plen
end

local function readLen(buf: buffer, off: number, limit: number): (number, number)
	if off >= limit then
		error("Celer: buffer underrun")
	end
	local n = readu8(buf, off)
	if n < 255 then
		return n, off + 1
	end
	if off + 5 > limit then
		error("Celer: buffer underrun")
	end
	return readu32(buf, off + 1), off + 5
end

-- `enums`: the Enum objects a `Data.any({ enums = ... })` lists, or nil.
-- `sendNil`: `Data.any({ unsupported = "nil" })`, which writes a value it has no
-- form for as nil and leaves out a table pair whose key is one.
function Dynamic.compileAny(config: any, hints: any, enums: { any }?, sendNil: boolean?): any
	local maxStr = config.MaxStringLength
	local maxArr = config.MaxArrayLength
	local maxMap = config.MaxMapLength
	local maxDepth = config.MaxSchemaDepth
	local maxNodes = config.MaxAnyNodes or 8192

	local v3Codec = Primitives.get("v3", config, hints) :: any
	-- Only a plain `buffer.x`, with no cast or condition, compiles to a fastcall.
	local useVecBuiltin = hints.hasVector3Builtin == true
	local writevec = buffer.writevectorf32x3
	local readvec = buffer.readvectorf32x3

	-- Rarer types, by typeof on the way out and by tag on the way in. Numbers,
	-- strings, booleans, nil, vectors and tables are handled inline below.
	local encoders: { [string]: any } = {}
	local decoders: { any } = table.create(T_ENUM_LISTED + MAX_LISTED_ENUMS)

	local maxBuf = config.MaxBufferLength
	encoders.buffer = function(buf: buffer, off: number, v: buffer): number
		local len = bufLen(v)
		if len > maxBuf then
			error(`Celer: buffer length {len} exceeds limit {maxBuf}`)
		end
		writeu8(buf, off, T_BUF)
		local o = writeLen(buf, off + 1, len)
		if len > 0 then
			bufCopy(buf, o, v, 0, len)
		end
		return o + len
	end
	decoders[T_BUF + 1] = Primitives.makeBufferCodec(maxBuf).decode

	if useVecBuiltin then
		encoders.Vector3 = function(buf: buffer, off: number, v: any): number
			writeu8(buf, off, T_V3)
			writevec(buf, off + 1, v)
			return off + 13
		end
	else
		encoders.Vector3 = function(buf: buffer, off: number, v: Vector3): number
			writeu8(buf, off, T_V3)
			writef32(buf, off + 1, v.X)
			writef32(buf, off + 5, v.Y)
			writef32(buf, off + 9, v.Z)
			return off + 13
		end
	end
	decoders[T_V3 + 1] = v3Codec.decode

	encoders.Vector2 = encodeV2
	decoders[T_V2 + 1] = (Primitives.get("v2", config, hints) :: any).decode

	-- An item of a listed enum is its tag and its Value; any other by name.
	decoders[T_ENUM + 1] = (Primitives.get("enum", config, hints) :: any).decode
	local listedIndex: { [string]: number } = {}
	local listedItems: { { [number]: EnumItem } } = {}
	local listedPacked: { [EnumItem]: number } = {}
	local hasListed = enums ~= nil and #enums > 0
	if enums ~= nil then
		for i, enumObject in enums do
			local name = enumName(enumObject)
			local map = itemsByValue(name)
			local tagByte = T_ENUM_LISTED + i - 1
			listedIndex[name] = i - 1
			listedItems[i] = map
			for value, item in map do
				if value >= 0 and value <= 65535 then
					listedPacked[item] = tagByte + value * 256
				end
			end
			decoders[T_ENUM_LISTED + i] = function(buf: buffer, off: number, limit: number): (EnumItem, number)
				if off + 2 > limit then
					error("Celer: buffer underrun")
				end
				local value = readu16(buf, off)
				local item = map[value]
				if item == nil then
					error(`Celer: invalid {name} value {value}`)
				end
				return item, off + 2
			end
		end
	end
	encoders.EnumItem = function(buf: buffer, off: number, v: EnumItem): number
		if hasListed then
			local packed = listedPacked[v]
			if packed ~= nil then
				writeu8(buf, off, band(packed, 255))
				writeu16(buf, off + 1, rshift(packed, 8))
				return off + 3
			end
			local index = listedIndex[enumName(v.EnumType)]
			if index ~= nil then
				local value = v.Value
				if value >= 0 and value <= 65535 and listedItems[index + 1][value] == v then
					writeu8(buf, off, T_ENUM_LISTED + index)
					writeu16(buf, off + 1, value)
					return off + 3
				end
			end
		end
		return encodeUnlistedEnum(buf, off, v)
	end

	local instCodec = Primitives.get("inst", config, hints) :: any
	local instEncode = instCodec.encode
	encoders.Instance = function(buf: buffer, off: number, v: Instance, instances: { any }): number
		writeu8(buf, off, T_INST)
		return instEncode(buf, off + 1, v, instances)
	end
	decoders[T_INST + 1] = instCodec.decode

	encoders.Color3 = encodeColor3
	decoders[T_COLOR3 + 1] = Roblox.get("color3f32").decode
	encoders.UDim = encodeUDim
	decoders[T_UDIM + 1] = Roblox.get("udim").decode
	encoders.UDim2 = encodeUDim2
	decoders[T_UDIM2 + 1] = Roblox.get("udim2").decode
	encoders.BrickColor = encodeBrickColor
	decoders[T_BRICK + 1] = Roblox.get("brickcolor").decode
	encoders.NumberRange = encodeNumberRange
	decoders[T_NUMRANGE + 1] = Roblox.get("numrange").decode
	encoders.Rect = encodeRect
	decoders[T_RECT + 1] = Roblox.get("rect").decode
	encoders.Vector2int16 = encodeV2i16
	decoders[T_V2I16 + 1] = Roblox.get("v2i16").decode
	encoders.Vector3int16 = encodeV3i16
	decoders[T_V3I16 + 1] = Roblox.get("v3i16").decode
	encoders.Region3int16 = encodeR3i16
	decoders[T_R3I16 + 1] = Roblox.get("r3i16").decode
	encoders.Faces = encodeFaces
	decoders[T_FACES + 1] = Roblox.get("faces").decode
	encoders.Axes = encodeAxes
	decoders[T_AXES + 1] = Roblox.get("axes").decode

	-- CFrame components are 32-bit floats, so twelve f32 carry one exactly; a
	-- CFrame with no rotation sends only its position.
	encoders.CFrame = function(buf: buffer, off: number, v: CFrame): number
		local x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 = v:GetComponents()
		writef32(buf, off + 1, x)
		writef32(buf, off + 5, y)
		writef32(buf, off + 9, z)
		if r00 == 1 and r01 == 0 and r02 == 0 and r10 == 0 and r11 == 1 and r12 == 0 and r20 == 0 and r21 == 0 and r22 == 1 then
			writeu8(buf, off, T_CF_POS)
			return off + 13
		end
		writeu8(buf, off, T_CF)
		writef32(buf, off + 13, r00)
		writef32(buf, off + 17, r01)
		writef32(buf, off + 21, r02)
		writef32(buf, off + 25, r10)
		writef32(buf, off + 29, r11)
		writef32(buf, off + 33, r12)
		writef32(buf, off + 37, r20)
		writef32(buf, off + 41, r21)
		writef32(buf, off + 45, r22)
		return off + 49
	end
	decoders[T_CF_POS + 1] = function(buf: buffer, off: number, limit: number): (CFrame, number)
		if off + 12 > limit then
			error("Celer: buffer underrun")
		end
		return CFrame.new(readf32(buf, off), readf32(buf, off + 4), readf32(buf, off + 8)), off + 12
	end
	decoders[T_CF + 1] = function(buf: buffer, off: number, limit: number): (CFrame, number)
		if off + 48 > limit then
			error("Celer: buffer underrun")
		end
		return CFrame.new(
			readf32(buf, off),
			readf32(buf, off + 4),
			readf32(buf, off + 8),
			readf32(buf, off + 12),
			readf32(buf, off + 16),
			readf32(buf, off + 20),
			readf32(buf, off + 24),
			readf32(buf, off + 28),
			readf32(buf, off + 32),
			readf32(buf, off + 36),
			readf32(buf, off + 40),
			readf32(buf, off + 44)
		),
			off + 48
	end

	-- Datatypes whose parts are 32-bit floats inside the engine, written as such.
	encoders.Ray = function(buf: buffer, off: number, v: Ray): number
		local o, d = v.Origin, v.Direction
		writeu8(buf, off, T_RAY)
		writef32(buf, off + 1, o.X)
		writef32(buf, off + 5, o.Y)
		writef32(buf, off + 9, o.Z)
		writef32(buf, off + 13, d.X)
		writef32(buf, off + 17, d.Y)
		writef32(buf, off + 21, d.Z)
		return off + 25
	end
	decoders[T_RAY + 1] = function(buf: buffer, off: number, limit: number): (Ray, number)
		if off + 24 > limit then
			error("Celer: buffer underrun")
		end
		return Ray.new(
			Vector3.new(readf32(buf, off), readf32(buf, off + 4), readf32(buf, off + 8)),
			Vector3.new(readf32(buf, off + 12), readf32(buf, off + 16), readf32(buf, off + 20))
		),
			off + 24
	end

	-- A Region3 keeps only its center and size, so those are sent; the corners
	-- are rebuilt from them.
	encoders.Region3 = function(buf: buffer, off: number, v: Region3): number
		local c, size = v.CFrame.Position, v.Size
		writeu8(buf, off, T_REGION3)
		writef32(buf, off + 1, c.X)
		writef32(buf, off + 5, c.Y)
		writef32(buf, off + 9, c.Z)
		writef32(buf, off + 13, size.X)
		writef32(buf, off + 17, size.Y)
		writef32(buf, off + 21, size.Z)
		return off + 25
	end
	decoders[T_REGION3 + 1] = function(buf: buffer, off: number, limit: number): (Region3, number)
		if off + 24 > limit then
			error("Celer: buffer underrun")
		end
		local c = Vector3.new(readf32(buf, off), readf32(buf, off + 4), readf32(buf, off + 8))
		local half = Vector3.new(readf32(buf, off + 12), readf32(buf, off + 16), readf32(buf, off + 20)) / 2
		return Region3.new(c - half, c + half), off + 24
	end

	encoders.NumberSequenceKeypoint = function(buf: buffer, off: number, k: NumberSequenceKeypoint): number
		writeu8(buf, off, T_NUMSEQ_KEY)
		writef32(buf, off + 1, k.Time)
		writef32(buf, off + 5, k.Value)
		writef32(buf, off + 9, k.Envelope)
		return off + 13
	end
	local function readNumberKey(buf: buffer, off: number): NumberSequenceKeypoint
		return NumberSequenceKeypoint.new(readf32(buf, off), readf32(buf, off + 4), readf32(buf, off + 8))
	end
	decoders[T_NUMSEQ_KEY + 1] = function(buf: buffer, off: number, limit: number): (NumberSequenceKeypoint, number)
		if off + 12 > limit then
			error("Celer: buffer underrun")
		end
		return readNumberKey(buf, off), off + 12
	end

	encoders.ColorSequenceKeypoint = function(buf: buffer, off: number, k: ColorSequenceKeypoint): number
		local c = k.Value
		writeu8(buf, off, T_COLORSEQ_KEY)
		writef32(buf, off + 1, k.Time)
		writef32(buf, off + 5, c.R)
		writef32(buf, off + 9, c.G)
		writef32(buf, off + 13, c.B)
		return off + 17
	end
	local function readColorKey(buf: buffer, off: number): ColorSequenceKeypoint
		return ColorSequenceKeypoint.new(
			readf32(buf, off),
			Color3.new(readf32(buf, off + 4), readf32(buf, off + 8), readf32(buf, off + 12))
		)
	end
	decoders[T_COLORSEQ_KEY + 1] = function(buf: buffer, off: number, limit: number): (ColorSequenceKeypoint, number)
		if off + 16 > limit then
			error("Celer: buffer underrun")
		end
		return readColorKey(buf, off), off + 16
	end

	-- Sequences: a keypoint count (Roblox allows at most 20), then the keypoints.
	encoders.NumberSequence = function(buf: buffer, off: number, v: NumberSequence): number
		local keys = v.Keypoints
		local n = #keys
		if n > 255 then
			error(`Celer: Data.Any NumberSequence has {n} keypoints, more than 255`)
		end
		writeu8(buf, off, T_NUMSEQ)
		writeu8(buf, off + 1, n)
		local o = off + 2
		for i = 1, n do
			local k = keys[i]
			writef32(buf, o, k.Time)
			writef32(buf, o + 4, k.Value)
			writef32(buf, o + 8, k.Envelope)
			o += 12
		end
		return o
	end
	decoders[T_NUMSEQ + 1] = function(buf: buffer, off: number, limit: number): (NumberSequence, number)
		if off >= limit then
			error("Celer: buffer underrun")
		end
		local n = readu8(buf, off)
		local nextOff = off + 1 + n * 12
		if nextOff > limit then
			error("Celer: buffer underrun")
		end
		local keys = table.create(n)
		for i = 1, n do
			keys[i] = readNumberKey(buf, off + 1 + (i - 1) * 12)
		end
		return NumberSequence.new(keys), nextOff
	end

	encoders.ColorSequence = function(buf: buffer, off: number, v: ColorSequence): number
		local keys = v.Keypoints
		local n = #keys
		if n > 255 then
			error(`Celer: Data.Any ColorSequence has {n} keypoints, more than 255`)
		end
		writeu8(buf, off, T_COLORSEQ)
		writeu8(buf, off + 1, n)
		local o = off + 2
		for i = 1, n do
			local k = keys[i]
			local c = k.Value
			writef32(buf, o, k.Time)
			writef32(buf, o + 4, c.R)
			writef32(buf, o + 8, c.G)
			writef32(buf, o + 12, c.B)
			o += 16
		end
		return o
	end
	decoders[T_COLORSEQ + 1] = function(buf: buffer, off: number, limit: number): (ColorSequence, number)
		if off >= limit then
			error("Celer: buffer underrun")
		end
		local n = readu8(buf, off)
		local nextOff = off + 1 + n * 16
		if nextOff > limit then
			error("Celer: buffer underrun")
		end
		local keys = table.create(n)
		for i = 1, n do
			keys[i] = readColorKey(buf, off + 1 + (i - 1) * 16)
		end
		return ColorSequence.new(keys), nextOff
	end

	-- AcousticAbsorption is newer than the other five. A sender without it
	-- sends NaN, and a receiver without it ignores it.
	local hasAcoustic = type(PhysicalProperties) ~= "nil"
		and pcall(function()
			return (PhysicalProperties :: any).new(1, 1, 1, 1, 1, 1).AcousticAbsorption
		end)
	encoders.PhysicalProperties = function(buf: buffer, off: number, v: PhysicalProperties): number
		writeu8(buf, off, T_PHYSICAL)
		writef32(buf, off + 1, v.Density)
		writef32(buf, off + 5, v.Friction)
		writef32(buf, off + 9, v.Elasticity)
		writef32(buf, off + 13, v.FrictionWeight)
		writef32(buf, off + 17, v.ElasticityWeight)
		writef32(buf, off + 21, if hasAcoustic then (v :: any).AcousticAbsorption else 0 / 0)
		return off + 25
	end
	decoders[T_PHYSICAL + 1] = function(buf: buffer, off: number, limit: number): (PhysicalProperties, number)
		if off + 24 > limit then
			error("Celer: buffer underrun")
		end
		local d, f, e = readf32(buf, off), readf32(buf, off + 4), readf32(buf, off + 8)
		local fw, ew, a = readf32(buf, off + 12), readf32(buf, off + 16), readf32(buf, off + 20)
		if hasAcoustic and a == a then
			return (PhysicalProperties :: any).new(d, f, e, fw, ew, a), off + 24
		end
		return PhysicalProperties.new(d, f, e, fw, ew), off + 24
	end

	encoders.DateTime = function(buf: buffer, off: number, v: DateTime): number
		writeu8(buf, off, T_DATETIME)
		writef64(buf, off + 1, v.UnixTimestampMillis)
		return off + 9
	end
	decoders[T_DATETIME + 1] = function(buf: buffer, off: number, limit: number): (DateTime, number)
		if off + 8 > limit then
			error("Celer: buffer underrun")
		end
		return DateTime.fromUnixTimestampMillis(readf64(buf, off)), off + 8
	end

	encoders.TweenInfo = function(buf: buffer, off: number, v: TweenInfo): number
		writeu8(buf, off, T_TWEENINFO)
		writef64(buf, off + 1, v.Time)
		writef64(buf, off + 9, v.DelayTime)
		writei32(buf, off + 17, v.RepeatCount)
		writeu8(buf, off + 21, if v.Reverses then 1 else 0)
		writeu8(buf, off + 22, v.EasingStyle.Value)
		writeu8(buf, off + 23, v.EasingDirection.Value)
		return off + 24
	end
	decoders[T_TWEENINFO + 1] = function(buf: buffer, off: number, limit: number): (TweenInfo, number)
		if off + 23 > limit then
			error("Celer: buffer underrun")
		end
		return TweenInfo.new(
			readf64(buf, off),
			enumItemByValue("EasingStyle", readu8(buf, off + 21)) :: any,
			enumItemByValue("EasingDirection", readu8(buf, off + 22)) :: any,
			readi32(buf, off + 16),
			readu8(buf, off + 20) ~= 0,
			readf64(buf, off + 8)
		),
			off + 23
	end

	-- Font: its family (a content id), weight and style.
	encoders.Font = function(buf: buffer, off: number, v: Font): number
		local family = v.Family
		local len = #family
		if len > maxStr then
			error(`Celer: string length {len} exceeds limit {maxStr}`)
		end
		writeu8(buf, off, T_FONT)
		local o = writeLen(buf, off + 1, len)
		writestring(buf, o, family, len)
		o += len
		writeu16(buf, o, v.Weight.Value)
		writeu8(buf, o + 2, v.Style.Value)
		return o + 3
	end
	decoders[T_FONT + 1] = function(buf: buffer, off: number, limit: number): (Font, number)
		local len, o = readLen(buf, off, limit)
		if len > maxStr then
			error(`Celer: decoded string length {len} exceeds limit {maxStr}`)
		end
		if o + len + 3 > limit then
			error("Celer: buffer underrun")
		end
		local family = readstring(buf, o, len)
		o += len
		return Font.new(
			family,
			enumItemByValue("FontWeight", readu16(buf, o)) :: any,
			enumItemByValue("FontStyle", readu8(buf, o + 2)) :: any
		),
			o + 3
	end

	-- Whether encodeValue has a form for `v` (list items always count: one it
	-- cannot send is written as nil, which keeps the item's place).
	local function canSend(v: any): boolean
		local kind = type(v)
		if kind == "number" or kind == "string" or kind == "boolean" or kind == "table" or kind == "vector" then
			return true
		end
		return encoders[typeof(v)] ~= nil
	end

	-- Values in the value being encoded or decoded, so nested tables cannot
	-- outgrow one argument's budget. Neither direction yields, so one counter
	-- does; containers charge all direct items upfront before allocating.
	local nodes = 0
	local encodeInner: (buffer, number, any, { any }, number) -> number
	local decodeInner: (buffer, number, number, { any }?, number) -> (any, number)

	-- Writes list items 1..n of `t` (nodes already charged by caller).
	local function encodeList(buf: buffer, o: number, t: { any }, n: number, instances: { any }, depth: number): number
		local nextDepth = depth + 1
		for i = 1, n do
			local item = rawget(t, i)
			if type(item) == "number" then
				if item == floor(item) and (item ~= 0 or 1 / item > 0) and item >= -2147483648 and item <= 2147483647 then
					if item >= 0 and item <= 255 then
						writeu16(buf, o, T_U8 + item * 256)
						o += 2
					elseif item >= -32768 and item <= 32767 then
						writeu8(buf, o, T_I16)
						writei16(buf, o + 1, item)
						o += 3
					else
						writeu8(buf, o, T_I32)
						writei32(buf, o + 1, item)
						o += 5
					end
				else
					writef32(buf, o + 1, item)
					if readf32(buf, o + 1) == item or item ~= item then
						writeu8(buf, o, T_F32)
						o += 5
					else
						writeu8(buf, o, T_F64)
						writef64(buf, o + 1, item)
						o += 9
					end
				end
			else
				o = encodeInner(buf, o, item, instances, nextDepth)
			end
		end
		return o
	end

	-- A table's run of values from index 1 is sent as a list; any other keys
	-- follow as key-value pairs. `table.pack(...)` keeps its `n` and its nils.
	local function encodeTable(buf: buffer, off: number, t: { [any]: any }, instances: { any }, depth: number): number
		if depth >= maxDepth then
			error(`Celer: Data.Any nesting exceeds {maxDepth} levels (does a table contain itself?)`)
		end
		local n = 0
		while n <= maxArr and rawget(t, n + 1) ~= nil do
			n += 1
		end
		if n > maxArr then
			error(`Celer: Data.Any array length {n} exceeds limit {maxArr}`)
		end
		local count = 0
		if sendNil then
			-- Pairs whose key cannot be sent are left out (a nil key would not
			-- decode), so count only the rest.
			for k in next, t do
				if canSend(k) then
					count += 1
				end
			end
		else
			for _ in next, t do
				count += 1
			end
		end
		local rest = count - n
		if rest == 0 then
			nodes += n
			if nodes > maxNodes then
				error(`Celer: Data.Any value has more than {maxNodes} items`)
			end
			writeu8(buf, off, T_ARRAY)
			return encodeList(buf, writeLen(buf, off + 1, n), t, n, instances, depth)
		end
		if rest > maxMap then
			error(`Celer: Data.Any map size {rest} exceeds limit {maxMap}`)
		end
		nodes += n + rest * 2
		if nodes > maxNodes then
			error(`Celer: Data.Any value has more than {maxNodes} items`)
		end
		local nextDepth = depth + 1
		local o
		if n == 0 then
			writeu8(buf, off, T_MAP)
			o = writeLen(buf, off + 1, rest)
			for k, item in next, t do
				if sendNil and not canSend(k) then
					continue
				end
				if type(k) == "string" then
					local klen = #k
					if klen > maxStr then
						error(`Celer: string length {klen} exceeds limit {maxStr}`)
					end
					if klen < 255 then
						writeu16(buf, o, T_STR + klen * 256)
						writestring(buf, o + 2, k, klen)
						o += 2 + klen
					else
						writeu16(buf, o, 0xFF00 + T_STR)
						writeu32(buf, o + 2, klen)
						writestring(buf, o + 6, k, klen)
						o += 6 + klen
					end
				else
					o = encodeInner(buf, o, k, instances, nextDepth)
				end
				o = encodeInner(buf, o, item, instances, nextDepth)
			end
			return o
		end
		writeu8(buf, off, T_MIXED)
		o = encodeList(buf, writeLen(buf, off + 1, n), t, n, instances, depth)
		o = writeLen(buf, o, rest)
		for k, item in next, t do
			if type(k) == "number" and k >= 1 and k <= n and k == floor(k) then
				continue
			end
			if sendNil and not canSend(k) then
				continue
			end
			if type(k) == "string" then
				local klen = #k
				if klen > maxStr then
					error(`Celer: string length {klen} exceeds limit {maxStr}`)
				end
				if klen < 255 then
					writeu16(buf, o, T_STR + klen * 256)
					writestring(buf, o + 2, k, klen)
					o += 2 + klen
				else
					writeu16(buf, o, 0xFF00 + T_STR)
					writeu32(buf, o + 2, klen)
					writestring(buf, o + 6, k, klen)
					o += 6 + klen
				end
			else
				o = encodeInner(buf, o, k, instances, nextDepth)
			end
			o = encodeInner(buf, o, item, instances, nextDepth)
		end
		return o
	end

	encodeInner = function(buf: buffer, off: number, v: any, instances: { any }, depth: number): number
		local kind = type(v)
		if kind == "number" then
			-- The smallest form that gives the number back exactly.
			if v == floor(v) and (v ~= 0 or 1 / v > 0) then
				if v >= 0 and v <= 255 then
					writeu16(buf, off, T_U8 + v * 256)
					return off + 2
				elseif v >= -32768 and v <= 32767 then
					writeu8(buf, off, T_I16)
					writei16(buf, off + 1, v)
					return off + 3
				elseif v >= -2147483648 and v <= 2147483647 then
					writeu8(buf, off, T_I32)
					writei32(buf, off + 1, v)
					return off + 5
				end
			end
			writef32(buf, off + 1, v)
			if readf32(buf, off + 1) == v or v ~= v then
				writeu8(buf, off, T_F32)
				return off + 5
			end
			writeu8(buf, off, T_F64)
			writef64(buf, off + 1, v)
			return off + 9
		elseif kind == "string" then
			local len = #v
			if len > maxStr then
				error(`Celer: string length {len} exceeds limit {maxStr}`)
			end
			if len < 255 then
				writeu16(buf, off, T_STR + len * 256)
				writestring(buf, off + 2, v, len)
				return off + 2 + len
			end
			writeu16(buf, off, 0xFF00 + T_STR)
			writeu32(buf, off + 2, len)
			writestring(buf, off + 6, v, len)
			return off + 6 + len
		elseif kind == "boolean" then
			writeu8(buf, off, if v then T_TRUE else T_FALSE)
			return off + 1
		elseif kind == "table" then
			return encodeTable(buf, off, v, instances, depth)
		elseif kind == "nil" then
			writeu8(buf, off, T_NIL)
			return off + 1
		elseif kind == "vector" then
			writeu8(buf, off, T_V3)
			if useVecBuiltin then
				writevec(buf, off + 1, v)
			else
				local vec: vector = v
				writef32(buf, off + 1, vec.x)
				writef32(buf, off + 5, vec.y)
				writef32(buf, off + 9, vec.z)
			end
			return off + 13
		end
		local enc = encoders[typeof(v)]
		if enc == nil then
			if sendNil then
				writeu8(buf, off, T_NIL)
				return off + 1
			end
			error(`Celer: Data.Any cannot send a {typeof(v)}`)
		end
		return enc(buf, off, v, instances)
	end

	local function encodeRoot(buf: buffer, off: number, v: any, instances: { any }): number
		nodes = 1
		if nodes > maxNodes then
			error(`Celer: Data.Any value has more than {maxNodes} items`)
		end
		return encodeInner(buf, off, v, instances, 0)
	end

	-- Reads `n` list items into `out`; the caller has checked `n` and nodes.
	local function decodeItems(buf: buffer, o: number, limit: number, instances: { any }?, depth: number, out: { any }, n: number): number
		local nextDepth = depth + 1
		for i = 1, n do
			if o >= limit then
				error("Celer: buffer underrun")
			end
			local tag = readu8(buf, o)
			if tag == T_F64 then
				if o + 9 > limit then
					error("Celer: buffer underrun")
				end
				out[i] = readf64(buf, o + 1)
				o += 9
			elseif tag == T_U8 then
				if o + 2 > limit then
					error("Celer: buffer underrun")
				end
				out[i] = readu8(buf, o + 1)
				o += 2
			elseif tag == T_F32 then
				if o + 5 > limit then
					error("Celer: buffer underrun")
				end
				out[i] = readf32(buf, o + 1)
				o += 5
			else
				out[i], o = decodeInner(buf, o, limit, instances, nextDepth)
			end
		end
		return o
	end

	-- Reads `n` key-value pairs into `out` (each takes at least two bytes).
	local function decodePairs(buf: buffer, o: number, limit: number, instances: { any }?, depth: number, out: { [any]: any }, n: number): number
		if n > maxMap then
			error(`Celer: decoded Data.Any map size {n} exceeds limit {maxMap}`)
		end
		if o + n * 2 > limit then
			error("Celer: buffer underrun")
		end
		nodes += n * 2
		if nodes > maxNodes then
			error(`Celer: decoded Data.Any value has more than {maxNodes} items`)
		end
		local nextDepth = depth + 1
		for _ = 1, n do
			if o >= limit then
				error("Celer: buffer underrun")
			end
			local k, v
			local tag = readu8(buf, o)
			if tag == T_STR then
				local lenOff = o + 1
				if lenOff >= limit then
					error("Celer: buffer underrun")
				end
				local klen = readu8(buf, lenOff)
				local dataOff = o + 2
				if klen == 255 then
					if o + 6 > limit then
						error("Celer: buffer underrun")
					end
					klen = readu32(buf, dataOff)
					dataOff = o + 6
				end
				if klen > maxStr then
					error(`Celer: decoded string length {klen} exceeds limit {maxStr}`)
				end
				local nextOff = dataOff + klen
				if nextOff > limit then
					error("Celer: buffer underrun")
				end
				k = readstring(buf, dataOff, klen)
				o = nextOff
			else
				local keyStart = o
				k, o = decodeInner(buf, o, limit, instances, nextDepth)
				if k == nil then
					if keyStart + 3 <= limit and readu8(buf, keyStart) == T_INST and readu16(buf, keyStart + 1) ~= 0 then
						_, o = decodeInner(buf, o, limit, instances, nextDepth)
						continue
					end
					error("Celer: invalid Data.Any map key")
				elseif k ~= k then
					error("Celer: invalid Data.Any map key")
				end
			end
			v, o = decodeInner(buf, o, limit, instances, nextDepth)
			out[k] = v
		end
		return o
	end

	local function decodeTable(buf: buffer, off: number, limit: number, instances: { any }?, depth: number, tag: number): ({ [any]: any }, number)
		if depth >= maxDepth then
			error(`Celer: Data.Any nesting exceeds {maxDepth} levels`)
		end
		local n, o = readLen(buf, off, limit)
		if tag == T_MAP then
			local out = {}
			return out, decodePairs(buf, o, limit, instances, depth, out, n)
		end
		if n > maxArr then
			error(`Celer: decoded Data.Any array length {n} exceeds limit {maxArr}`)
		end
		-- Every item takes at least one byte; check before charging nodes or allocating.
		if o + n > limit then
			error("Celer: buffer underrun")
		end
		nodes += n
		if nodes > maxNodes then
			error(`Celer: decoded Data.Any value has more than {maxNodes} items`)
		end
		local out = table.create(n)
		o = decodeItems(buf, o, limit, instances, depth, out, n)
		if tag == T_MIXED then
			local rest
			rest, o = readLen(buf, o, limit)
			o = decodePairs(buf, o, limit, instances, depth, out, rest)
		end
		return out, o
	end

	decodeInner = function(buf: buffer, off: number, limit: number, instances: { any }?, depth: number): (any, number)
		if off >= limit then
			error("Celer: buffer underrun")
		end
		local tag = readu8(buf, off)
		off += 1
		if tag == T_U8 then
			if off >= limit then
				error("Celer: buffer underrun")
			end
			return readu8(buf, off), off + 1
		elseif tag == T_STR then
			if off >= limit then
				error("Celer: buffer underrun")
			end
			local len = readu8(buf, off)
			local dataOff = off + 1
			if len == 255 then
				if off + 5 > limit then
					error("Celer: buffer underrun")
				end
				len = readu32(buf, off + 1)
				dataOff = off + 5
			end
			if len > maxStr then
				error(`Celer: decoded string length {len} exceeds limit {maxStr}`)
			end
			local nextOff = dataOff + len
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return readstring(buf, dataOff, len), nextOff
		elseif tag == T_V3 then
			if off + 12 > limit then
				error("Celer: buffer underrun")
			end
			if useVecBuiltin then
				return readvec(buf, off), off + 12
			end
			return Vector3.new(readf32(buf, off), readf32(buf, off + 4), readf32(buf, off + 8)), off + 12
		elseif tag == T_F64 then
			if off + 8 > limit then
				error("Celer: buffer underrun")
			end
			return readf64(buf, off), off + 8
		elseif tag == T_F32 then
			if off + 4 > limit then
				error("Celer: buffer underrun")
			end
			return readf32(buf, off), off + 4
		elseif tag == T_I16 then
			if off + 2 > limit then
				error("Celer: buffer underrun")
			end
			return readi16(buf, off), off + 2
		elseif tag == T_I32 then
			if off + 4 > limit then
				error("Celer: buffer underrun")
			end
			return readi32(buf, off), off + 4
		elseif tag == T_TRUE then
			return true, off
		elseif tag == T_FALSE then
			return false, off
		elseif tag == T_NIL then
			return nil, off
		elseif tag == T_ARRAY or tag == T_MAP or tag == T_MIXED then
			return decodeTable(buf, off, limit, instances, depth, tag)
		end
		local dec = decoders[tag + 1]
		if dec == nil then
			error(`Celer: invalid Data.Any tag {tag}`)
		end
		return dec(buf, off, limit, instances)
	end

	local function decodeRoot(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
		nodes = 1
		if nodes > maxNodes then
			error(`Celer: decoded Data.Any value has more than {maxNodes} items`)
		end
		return decodeInner(buf, off, limit, instances, 0)
	end

	return {
		primKind = "any",
		fixedSize = nil,
		minSize = 1,
		hasInstance = true,
		-- Called by the codec holding Data.Any.
		encode = encodeRoot,
		decode = decodeRoot,
	}
end

-- Data.oneOf -----------------------------------------------------------------

-- The runtime type each schema tag takes.
local TAG_TYPES: { [string]: string } = {
	u8 = "number",
	u16 = "number",
	u32 = "number",
	i8 = "number",
	i16 = "number",
	i32 = "number",
	f16 = "number",
	f32 = "number",
	f64 = "number",
	varu32 = "number",
	vari32 = "number",
	fixed = "number",
	bool = "boolean",
	str = "string",
	bstr = "string",
	buf = "buffer",
	bbuf = "buffer",
	v3 = "Vector3",
	v3f16 = "Vector3",
	v2 = "Vector2",
	v2f16 = "Vector2",
	cf = "CFrame",
	cff16 = "CFrame",
	inst = "Instance",
	enum = "EnumItem",
	color3 = "Color3",
	color3f32 = "Color3",
	brickcolor = "BrickColor",
	udim = "UDim",
	udim2 = "UDim2",
	numrange = "NumberRange",
	rect = "Rect",
	v3i16 = "Vector3int16",
	v2i16 = "Vector2int16",
	r3i16 = "Region3int16",
	faces = "Faces",
	axes = "Axes",
	flags = "table",
	barr = "table",
	bmap = "table",
	tuple = "table",
	union = "table",
}

local INT_RANGES: { [string]: { number } } = {
	u8 = { 0, 255 },
	u16 = { 0, 65535 },
	u32 = { 0, 4294967295 },
	i8 = { -128, 127 },
	i16 = { -32768, 32767 },
	i32 = { -2147483648, 2147483647 },
	varu32 = { 0, 4294967295 },
	vari32 = { -2147483648, 2147483647 },
}

-- Schemas whose codec gives back every value of their type unchanged.
local ALWAYS_EXACT: { [string]: boolean } = {
	f64 = true,
	bool = true,
	v3 = true,
	v2 = true,
	inst = true,
	enum = true,
	color3f32 = true,
	brickcolor = true,
	udim = true,
	udim2 = true,
	numrange = true,
	rect = true,
	v3i16 = true,
	v2i16 = true,
	r3i16 = true,
	faces = true,
	axes = true,
	flags = true,
	barr = true,
	bmap = true,
	tuple = true,
	union = true,
}

-- Number schemas a oneOf writes and reads itself, skipping the codec call.
local RAW_NUMBERS: { [string]: { any } } = {
	u8 = { buffer.writeu8, buffer.readu8, 1 },
	u16 = { buffer.writeu16, buffer.readu16, 2 },
	u32 = { buffer.writeu32, buffer.readu32, 4 },
	i8 = { buffer.writei8, buffer.readi8, 1 },
	i16 = { buffer.writei16, buffer.readi16, 2 },
	i32 = { buffer.writei32, buffer.readi32, 4 },
	f32 = { writef32, readf32, 4 },
	f64 = { writef64, readf64, 8 },
}

local scratch = buffer.create(64)
local noInstances = table.freeze({})

-- Whether `codec` gives `v` back unchanged. Only used for fixed-size schemas
-- without Instances, so the scratch buffer is large enough.
local function roundTrips(codec: any): (any) -> boolean
	local enc = codec.encode
	local dec = codec.decode
	return function(v: any): boolean
		local ok, n = pcall(enc, scratch, 0, v, noInstances)
		if not ok then
			return false
		end
		local ok2, out = pcall(dec, scratch, 0, n, noInstances)
		return ok2 and (out == v or (out ~= out and v ~= v))
	end
end

local function f32Fits(v: number): boolean
	if v ~= v then
		return true
	end
	writef32(scratch, 0, v)
	return readf32(scratch, 0) == v
end

-- An encoder for one runtime type: tries its candidates in declaration order
-- and returns nil when none takes the value.
local function makeTypeEncoder(list: { any }): (buffer, number, any, { any }) -> number?
	local n = #list
	local indices = table.create(n)
	local encs = table.create(n)
	local los = table.create(n)
	local his = table.create(n)
	local fitsFns = table.create(n)
	-- A raw writer, when the value needs no clamping: an integer schema that
	-- has checked its range, or a float schema.
	local writers = table.create(n)
	local sizes = table.create(n)
	local isF32 = table.create(n)
	for j, candidate in list do
		indices[j] = candidate.index
		encs[j] = candidate.encode
		los[j] = if candidate.lo ~= nil then candidate.lo else false
		his[j] = if candidate.hi ~= nil then candidate.hi else false
		fitsFns[j] = candidate.fits or false
		-- An f32 schema that is not the last number schema takes what it keeps.
		isF32[j] = candidate.tag == "f32" and candidate.fits ~= nil
		local raw = RAW_NUMBERS[candidate.tag]
		if raw ~= nil and (candidate.lo ~= nil or candidate.tag == "f32" or candidate.tag == "f64") then
			writers[j] = raw[1]
			sizes[j] = raw[3]
		else
			writers[j] = false
			sizes[j] = 0
		end
	end
	if n == 1 and los[1] == false and fitsFns[1] == false then
		local index, enc, write, size = indices[1], encs[1], writers[1], sizes[1]
		if write ~= false then
			return function(buf: buffer, off: number, v: any): number?
				writeu8(buf, off, index)
				write(buf, off + 1, v)
				return off + 1 + size
			end
		end
		return function(buf: buffer, off: number, v: any, instances: { any }): number?
			writeu8(buf, off, index)
			return enc(buf, off + 1, v, instances)
		end
	end
	return function(buf: buffer, off: number, v: any, instances: { any }): number?
		for j = 1, n do
			local lo = los[j]
			local fits
			if lo ~= false then
				fits = v == floor(v) and v >= lo and v <= his[j]
			elseif isF32[j] then
				-- Tried in `scratch`, not in place: a later variant may be shorter
				-- than five bytes, and the buffer may end right after it.
				writef32(scratch, 0, v)
				if readf32(scratch, 0) == v or v ~= v then
					writeu8(buf, off, indices[j])
					writef32(buf, off + 1, v)
					return off + 5
				end
				fits = false
			else
				local f = fitsFns[j]
				fits = f == false or f(v)
			end
			if fits then
				writeu8(buf, off, indices[j])
				local write = writers[j]
				if write ~= false then
					write(buf, off + 1, v)
					return off + 1 + sizes[j]
				end
				return encs[j](buf, off + 1, v, instances)
			end
		end
		return nil
	end
end

-- `entries`: one per variant, in declaration order, each
-- `{ kind, tag, schema, codec }` from Schema.classify and Codecs.compile.
function Dynamic.compileOneOf(entries: { any }, config: any): any
	local count = #entries
	local anyIndex: number? = nil
	local anyEncode: any = nil

	-- Per runtime type, the candidates in declaration order.
	local byType: { [string]: { any } } = {}
	local reachable = table.create(count, false)
	local function add(typeName: string, candidate: any)
		local list = byType[typeName]
		if list == nil then
			list = {}
			byType[typeName] = list
		end
		table.insert(list, candidate)
	end

	local decoders = table.create(count)
	local readers = table.create(count)
	local readSizes = table.create(count)
	local minSize = math.huge
	local hasInstance = false

	for i = 1, count do
		local e = entries[i]
		local codec = e.codec
		local index = i - 1
		decoders[i] = codec.decode
		local raw = if e.kind == "descriptor" then RAW_NUMBERS[e.tag] else nil
		readers[i] = if raw ~= nil then raw[2] else false
		readSizes[i] = if raw ~= nil then raw[3] else 0
		minSize = math.min(minSize, codec.minSize)
		hasInstance = hasInstance or codec.hasInstance == true
		local kind, tag = e.kind, e.tag
		if kind == "descriptor" and tag == "any" then
			anyIndex = index
			anyEncode = codec.encode
			reachable[i] = true
		elseif kind == "descriptor" and tag == "literal" then
			local set: { [any]: boolean } = {}
			local types: { [string]: boolean } = {}
			for _, value in e.schema.values do
				set[value] = true
				local vt = typeof(value)
				if vt == "vector" then
					vt = "Vector3"
				end
				types[vt] = true
			end
			for typeName in types do
				add(typeName, {
					index = index,
					variant = i,
					encode = codec.encode,
					literal = true,
					fits = function(v: any): boolean
						return set[v] == true
					end,
				})
			end
		else
			local typeName = if kind == "descriptor" then TAG_TYPES[tag] else "table"
			if typeName == nil then
				error(`Celer: Data.oneOf cannot use '{tostring(tag)}' as a variant`, 0)
			end
			local candidate: any = { index = index, variant = i, tag = tag, encode = codec.encode, literal = false }
			local range = INT_RANGES[tag]
			if range ~= nil then
				candidate.lo = range[1]
				candidate.hi = range[2]
			elseif tag == "f32" then
				candidate.fits = f32Fits
			elseif tag == "str" or tag == "bstr" then
				local maxLen = codec.maxStrLen
				candidate.fits = function(v: string): boolean
					return #v <= maxLen
				end
			elseif tag == "buf" or tag == "bbuf" then
				local maxLen = if tag == "bbuf" then e.schema.maxLen else config.MaxBufferLength
				candidate.fits = function(v: buffer): boolean
					return bufLen(v) <= maxLen
				end
			elseif kind == "descriptor" and not ALWAYS_EXACT[tag] then
				candidate.fits = roundTrips(codec)
			end
			add(typeName, candidate)
			if tag == "inst" then
				-- The Instance codec also carries nil.
				add("nil", { index = index, variant = i, encode = codec.encode, literal = false })
			end
		end
	end

	-- Without Data.Any, the last non-literal candidate of each type also takes
	-- values that no candidate carries exactly, with its own rounding and
	-- clamping. With Data.Any, those go to Data.Any instead.
	for _, list in byType do
		if anyIndex == nil then
			for j = #list, 1, -1 do
				local candidate = list[j]
				if not candidate.literal then
					candidate.fits = nil
					candidate.lo = nil
					candidate.hi = nil
					break
				end
			end
		end
		local closed = false
		for _, candidate in list do
			if not closed then
				reachable[candidate.variant] = true
			end
			if candidate.fits == nil and candidate.lo == nil then
				closed = true
			end
		end
	end
	for i = 1, count do
		if not reachable[i] then
			local e = entries[i]
			if e.kind ~= "descriptor" or TAG_TYPES[e.tag] == "table" then
				error(`Celer: Data.oneOf variant {i} can never be chosen: only one table variant is allowed; use Data.union to tell tables apart`, 0)
			end
			error(`Celer: Data.oneOf variant {i} can never be chosen: an earlier variant takes every value it could`, 0)
		end
	end

	local perType: { [string]: (buffer, number, any, { any }) -> number? } = {}
	for typeName, list in byType do
		perType[typeName] = makeTypeEncoder(list)
	end
	-- The encoder looks values up by type(), falling back to typeof() for
	-- userdata. A Roblox Vector3 is a vector, so it needs its own entry.
	perType.vector = perType.Vector3

	return {
		primKind = "oneof",
		fixedSize = nil,
		minSize = 1 + minSize,
		hasInstance = hasInstance,
		encode = function(buf: buffer, off: number, v: any, instances: { any }): number
			local typeName = type(v)
			if typeName == "userdata" then
				typeName = typeof(v)
			end
			local encodeType = perType[typeName]
			if encodeType ~= nil then
				local nextOff = encodeType(buf, off, v, instances)
				if nextOff ~= nil then
					return nextOff
				end
			end
			if anyIndex ~= nil then
				writeu8(buf, off, anyIndex)
				return anyEncode(buf, off + 1, v, instances)
			end
			error(`Celer: no Data.oneOf variant takes the {typeName} {tostring(v)}`)
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
			if off >= limit then
				error("Celer: buffer underrun")
			end
			local index = readu8(buf, off)
			local read = readers[index + 1]
			if read == nil then
				error(`Celer: invalid Data.oneOf tag {index}`)
			elseif read ~= false then
				local nextOff = off + 1 + readSizes[index + 1]
				if nextOff > limit then
					error("Celer: buffer underrun")
				end
				return read(buf, off + 1), nextOff
			end
			return decoders[index + 1](buf, off + 1, limit, instances)
		end,
	}
end

return Dynamic
