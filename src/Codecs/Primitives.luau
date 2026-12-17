--!native
--!optimize 2
-- Primitive, Instance, EnumItem, literal, and optional codecs.

local Primitives = {}

export type Codec = {
	encode: (buf: buffer, off: number, val: any, instances: { any }) -> number,
	decode: (buf: buffer, off: number, limit: number, instances: { any }?) -> (any, number),
	fixedSize: number?,
	minSize: number,
	hasInstance: boolean,
	primKind: string?,
}

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local readu16 = buffer.readu16
local writeu16 = buffer.writeu16
local readu32 = buffer.readu32
local writeu32 = buffer.writeu32
local readi8 = buffer.readi8
local writei8 = buffer.writei8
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
local bufCreate = buffer.create
local bufLen = buffer.len

local clamp = math.clamp
local sqrt = math.sqrt
local sin = math.sin
local cos = math.cos
local huge = math.huge

-- Cache EnumType -> stripped name (handles both "Enum.Material" in Lune and "Material" in Roblox).
-- Weak keys: an EnumType is not guaranteed to be the same object each time it is read.
local enumTypeNameCache: { [any]: string } = setmetatable({}, { __mode = "k" }) :: any
local enumObjByName: { [string]: any }? = nil
local enumItemsByName: { [string]: { [string]: EnumItem } } = {}

local function getEnumTypeName(enumType: any): string
	local cached = enumTypeNameCache[enumType]
	if cached ~= nil then
		return cached
	end
	local name = string.gsub(tostring(enumType), "^Enum%.", "")
	enumTypeNameCache[enumType] = name
	return name
end

local function resolveEnumItem(enumName: string, itemName: string): EnumItem
	local byItem = enumItemsByName[enumName]
	if byItem == nil then
		if enumObjByName == nil then
			local map: { [string]: any } = {}
			local ok, list = pcall(function()
				return Enum:GetEnums()
			end)
			if ok and type(list) == "table" then
				for i = 1, #list do
					local enumObj = list[i]
					map[getEnumTypeName(enumObj)] = enumObj
				end
			end
			enumObjByName = map
		end
		local enumObj = (enumObjByName :: { [string]: any })[enumName]
		if enumObj == nil then
			local ok, direct = pcall(function()
				return (Enum :: any)[enumName]
			end)
			if ok and direct ~= nil then
				enumObj = direct
				;(enumObjByName :: { [string]: any })[enumName] = enumObj
			end
		end
		if enumObj == nil then
			error(`Celer: unknown Enum '{enumName}'`)
		end
		local itemMap: { [string]: EnumItem } = {}
		local items = enumObj:GetEnumItems()
		for i = 1, #items do
			local item = items[i]
			itemMap[item.Name] = item
		end
		enumItemsByName[enumName] = itemMap
		byItem = itemMap
	end
	local resolved = byItem[itemName]
	if resolved == nil then
		error(`Celer: unknown EnumItem '{enumName}.{itemName}'`)
	end
	return resolved
end

local function makeIntCodec(
	kind: string,
	size: number,
	minVal: number,
	maxVal: number,
	writeFn: (buffer, number, number) -> (),
	readFn: (buffer, number) -> number
): Codec
	return {
		primKind = kind,
		fixedSize = size,
		minSize = size,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) ~= "number" then
				error(`Celer: expected number for {kind}, got {typeof(val)}`)
			end
			if val ~= val then
				val = 0
			else
				val = clamp(val, minVal, maxVal)
			end
			writeFn(buf, off, val)
			return off + size
		end,
		decode = function(buf: buffer, off: number, limit: number): (number, number)
			local nextOff = off + size
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return readFn(buf, off), nextOff
		end,
	}
end

local function makeFloatCodec(
	kind: string,
	size: number,
	writeFn: (buffer, number, number) -> (),
	readFn: (buffer, number) -> number
): Codec
	return {
		primKind = kind,
		fixedSize = size,
		minSize = size,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) ~= "number" then
				error(`Celer: expected number for {kind}, got {typeof(val)}`)
			end
			writeFn(buf, off, val)
			return off + size
		end,
		decode = function(buf: buffer, off: number, limit: number): (number, number)
			local nextOff = off + size
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return readFn(buf, off), nextOff
		end,
	}
end

local FIXED_PRIMITIVES: { [string]: Codec } = {
	u8 = makeIntCodec("u8", 1, 0, 255, writeu8, readu8),
	u16 = makeIntCodec("u16", 2, 0, 65535, writeu16, readu16),
	u32 = makeIntCodec("u32", 4, 0, 4294967295, writeu32, readu32),
	i8 = makeIntCodec("i8", 1, -128, 127, writei8, readi8),
	i16 = makeIntCodec("i16", 2, -32768, 32767, writei16, readi16),
	i32 = makeIntCodec("i32", 4, -2147483648, 2147483647, writei32, readi32),
	f32 = makeFloatCodec("f32", 4, writef32, readf32),
	f64 = makeFloatCodec("f64", 8, writef64, readf64),
	bool = {
		primKind = "bool",
		fixedSize = 1,
		minSize = 1,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) ~= "boolean" then
				error(`Celer: expected boolean, got {typeof(val)}`)
			end
			writeu8(buf, off, if val then 1 else 0)
			return off + 1
		end,
		decode = function(buf: buffer, off: number, limit: number): (boolean, number)
			if off + 1 > limit then
				error("Celer: buffer underrun")
			end
			local b = readu8(buf, off)
			if b == 0 then
				return false, off + 1
			elseif b == 1 then
				return true, off + 1
			end
			error(`Celer: invalid boolean byte {b}`)
		end,
	},
	v2 = {
		primKind = "v2",
		fixedSize = 8,
		minSize = 8,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Vector2" then
				error(`Celer: expected Vector2, got {typeof(val)}`)
			end
			writef32(buf, off, val.X)
			writef32(buf, off + 4, val.Y)
			return off + 8
		end,
		decode = function(buf: buffer, off: number, limit: number): (Vector2, number)
			local nextOff = off + 8
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Vector2.new(readf32(buf, off), readf32(buf, off + 4)), nextOff
		end,
	},
	cf = {
		primKind = "cf",
		fixedSize = 24,
		minSize = 24,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "CFrame" then
				error(`Celer: expected CFrame, got {typeof(val)}`)
			end
			local pos = val.Position
			local axis, angle = val:ToAxisAngle()
			writef32(buf, off, pos.X)
			writef32(buf, off + 4, pos.Y)
			writef32(buf, off + 8, pos.Z)
			writef32(buf, off + 12, axis.X * angle)
			writef32(buf, off + 16, axis.Y * angle)
			writef32(buf, off + 20, axis.Z * angle)
			return off + 24
		end,
		decode = function(buf: buffer, off: number, limit: number): (CFrame, number)
			local nextOff = off + 24
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local x = readf32(buf, off)
			local y = readf32(buf, off + 4)
			local z = readf32(buf, off + 8)
			local rx = readf32(buf, off + 12)
			local ry = readf32(buf, off + 16)
			local rz = readf32(buf, off + 20)
			local angle = sqrt(rx * rx + ry * ry + rz * rz)
			if angle > 1e-7 and angle == angle and angle < huge then
				local halfAngle = angle * 0.5
				local scale = sin(halfAngle) / angle
				return CFrame.new(x, y, z, rx * scale, ry * scale, rz * scale, cos(halfAngle)), nextOff
			end
			return CFrame.new(x, y, z), nextOff
		end,
	},
	enum = {
		primKind = "enum",
		fixedSize = nil,
		minSize = 2,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "EnumItem" then
				error(`Celer: expected EnumItem, got {typeof(val)}`)
			end
			local enumName = getEnumTypeName(val.EnumType)
			local itemName = val.Name
			local eLen = #enumName
			local iLen = #itemName
			if eLen > 255 or iLen > 255 then
				error("Celer: EnumItem name exceeds 255 bytes")
			end
			writeu8(buf, off, eLen)
			if eLen > 0 then
				writestring(buf, off + 1, enumName, eLen)
			end
			local itemOff = off + 1 + eLen
			writeu8(buf, itemOff, iLen)
			if iLen > 0 then
				writestring(buf, itemOff + 1, itemName, iLen)
			end
			return itemOff + 1 + iLen
		end,
		decode = function(buf: buffer, off: number, limit: number): (EnumItem, number)
			if off + 1 > limit then
				error("Celer: buffer underrun")
			end
			local eLen = readu8(buf, off)
			local itemOff = off + 1 + eLen
			if itemOff + 1 > limit then
				error("Celer: buffer underrun")
			end
			local enumName = if eLen > 0 then readstring(buf, off + 1, eLen) else ""
			local iLen = readu8(buf, itemOff)
			local nextOff = itemOff + 1 + iLen
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local itemName = if iLen > 0 then readstring(buf, itemOff + 1, iLen) else ""
			return resolveEnumItem(enumName, itemName), nextOff
		end,
	},
}

local function makeVector3Codec(useVecBuiltin: boolean): Codec
	if useVecBuiltin then
		-- No cast: only a plain `buffer.x` compiles to a fastcall.
		local writevec = buffer.writevectorf32x3
		local readvec = buffer.readvectorf32x3
		return {
			primKind = "v3",
			fixedSize = 12,
			minSize = 12,
			hasInstance = false,
			encode = function(buf: buffer, off: number, val: any): number
				if type(val) ~= "vector" and typeof(val) ~= "Vector3" then
					error(`Celer: expected Vector3, got {typeof(val)}`)
				end
				writevec(buf, off, val)
				return off + 12
			end,
			decode = function(buf: buffer, off: number, limit: number): (Vector3, number)
				local nextOff = off + 12
				if nextOff > limit then
					error("Celer: buffer underrun")
				end
				return readvec(buf, off), nextOff
			end,
		}
	end
	return {
		primKind = "v3",
		fixedSize = 12,
		minSize = 12,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) == "vector" then
				local v: vector = val :: any
				writef32(buf, off, v.x)
				writef32(buf, off + 4, v.y)
				writef32(buf, off + 8, v.z)
				return off + 12
			end
			if typeof(val) ~= "Vector3" then
				error(`Celer: expected Vector3, got {typeof(val)}`)
			end
			writef32(buf, off, val.X)
			writef32(buf, off + 4, val.Y)
			writef32(buf, off + 8, val.Z)
			return off + 12
		end,
		decode = function(buf: buffer, off: number, limit: number): (Vector3, number)
			local nextOff = off + 12
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Vector3.new(readf32(buf, off), readf32(buf, off + 4), readf32(buf, off + 8)), nextOff
		end,
	}
end

local function makeStringCodec(maxStrLen: number): Codec
	return {
		primKind = "str",
		maxStrLen = maxStrLen,
		fixedSize = nil,
		minSize = 1,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) ~= "string" then
				error(`Celer: expected string, got {typeof(val)}`)
			end
			local len = #val
			if len > maxStrLen then
				error(`Celer: string length {len} exceeds limit {maxStrLen}`)
			end
			if len < 255 then
				writeu8(buf, off, len)
				if len > 0 then
					writestring(buf, off + 1, val, len)
				end
				return off + 1 + len
			end
			writeu8(buf, off, 255)
			writeu32(buf, off + 1, len)
			writestring(buf, off + 5, val, len)
			return off + 5 + len
		end,
		decode = function(buf: buffer, off: number, limit: number): (string, number)
			if off + 1 > limit then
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
			if len > maxStrLen then
				error(`Celer: decoded string length {len} exceeds limit {maxStrLen}`)
			end
			local nextOff = dataOff + len
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			if len == 0 then
				return "", nextOff
			end
			return readstring(buf, dataOff, len), nextOff
		end,
	}
end

local function makeBufferCodec(maxBufLen: number): Codec
	return {
		primKind = "buf",
		fixedSize = nil,
		minSize = 1,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "buffer" then
				error(`Celer: expected buffer, got {typeof(val)}`)
			end
			local len = bufLen(val)
			if len > maxBufLen then
				error(`Celer: buffer length {len} exceeds limit {maxBufLen}`)
			end
			if len < 255 then
				writeu8(buf, off, len)
				if len > 0 then
					bufCopy(buf, off + 1, val, 0, len)
				end
				return off + 1 + len
			end
			writeu8(buf, off, 255)
			writeu32(buf, off + 1, len)
			bufCopy(buf, off + 5, val, 0, len)
			return off + 5 + len
		end,
		decode = function(buf: buffer, off: number, limit: number): (buffer, number)
			if off + 1 > limit then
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
			if len > maxBufLen then
				error(`Celer: decoded buffer length {len} exceeds limit {maxBufLen}`)
			end
			local nextOff = dataOff + len
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local out = bufCreate(len)
			if len > 0 then
				bufCopy(out, 0, buf, dataOff, len)
			end
			return out, nextOff
		end,
	}
end

local function makeInstanceCodec(maxInstances: number): Codec
	return {
		primKind = "inst",
		fixedSize = 2,
		minSize = 2,
		hasInstance = true,
		encode = function(buf: buffer, off: number, val: any, instances: { any }): number
			if val == nil then
				writeu16(buf, off, 0)
				return off + 2
			end
			if typeof(val) ~= "Instance" then
				error(`Celer: expected Instance or nil, got {typeof(val)}`)
			end
			local count = #instances
			if count >= maxInstances or count >= 65535 then
				error("Celer: Instance side list limit exceeded")
			end
			local idx = count + 1
			instances[idx] = val
			writeu16(buf, off, idx)
			return off + 2
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (Instance?, number)
			local nextOff = off + 2
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local idx = readu16(buf, off)
			if idx == 0 or type(instances) ~= "table" then
				return nil, nextOff
			end
			local inst = instances[idx]
			if typeof(inst) ~= "Instance" then
				return nil, nextOff
			end
			return inst, nextOff
		end,
	}
end

function Primitives.compileLiteral(values: { any }): Codec
	local count = #values
	local valToIdx: { [any]: number } = {}
	local idxToVal: { [number]: any } = {}
	for i = 1, count do
		local idx = i - 1
		local val = values[i]
		valToIdx[val] = idx
		idxToVal[idx] = val
	end
	if count <= 256 then
		return {
			fixedSize = 1,
			minSize = 1,
			hasInstance = false,
			encode = function(buf: buffer, off: number, val: any): number
				local idx = valToIdx[val]
				if idx == nil then
					error(`Celer: invalid literal value '{tostring(val)}'`)
				end
				writeu8(buf, off, idx)
				return off + 1
			end,
			decode = function(buf: buffer, off: number, limit: number): (any, number)
				if off + 1 > limit then
					error("Celer: buffer underrun")
				end
				local idx = readu8(buf, off)
				local val = idxToVal[idx]
				if val == nil then
					error(`Celer: invalid literal index {idx}`)
				end
				return val, off + 1
			end,
		}
	end
	return {
		fixedSize = 2,
		minSize = 2,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			local idx = valToIdx[val]
			if idx == nil then
				error(`Celer: invalid literal value '{tostring(val)}'`)
			end
			writeu16(buf, off, idx)
			return off + 2
		end,
		decode = function(buf: buffer, off: number, limit: number): (any, number)
			if off + 2 > limit then
				error("Celer: buffer underrun")
			end
			local idx = readu16(buf, off)
			local val = idxToVal[idx]
			if val == nil then
				error(`Celer: invalid literal index {idx}`)
			end
			return val, off + 2
		end,
	}
end

function Primitives.compileOptional(inner: Codec): Codec
	local enc = inner.encode
	local dec = inner.decode
	return {
		fixedSize = nil,
		minSize = 1,
		hasInstance = inner.hasInstance,
		encode = function(buf: buffer, off: number, val: any, instances: { any }): number
			if val == nil then
				writeu8(buf, off, 0)
				return off + 1
			end
			writeu8(buf, off, 1)
			return enc(buf, off + 1, val, instances)
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
			if off + 1 > limit then
				error("Celer: buffer underrun")
			end
			local tag = readu8(buf, off)
			if tag == 0 then
				return nil, off + 1
			elseif tag == 1 then
				return dec(buf, off + 1, limit, instances)
			end
			error(`Celer: invalid optional tag {tag}`)
		end,
	}
end

Primitives.makeStringCodec = makeStringCodec
Primitives.makeBufferCodec = makeBufferCodec

function Primitives.get(tag: string, config: any, hints: any): Codec?
	if tag == "v3" then
		return makeVector3Codec(hints.hasVector3Builtin == true)
	elseif tag == "str" then
		return makeStringCodec(config.MaxStringLength)
	elseif tag == "buf" then
		return makeBufferCodec(config.MaxBufferLength)
	elseif tag == "inst" then
		return makeInstanceCodec(config.MaxInstancesPerPacket)
	end
	return FIXED_PRIMITIVES[tag]
end

return Primitives
