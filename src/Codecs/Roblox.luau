--!native
--!optimize 2
-- Roblox datatype codecs for Milestone 2.

local Roblox = {}

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local readu16 = buffer.readu16
local writeu16 = buffer.writeu16
local readi16 = buffer.readi16
local writei16 = buffer.writei16
local readi32 = buffer.readi32
local writei32 = buffer.writei32
local readf32 = buffer.readf32
local writef32 = buffer.writef32

local clamp = math.clamp
local floor = math.floor
local btest = bit32.btest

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

local function clampColorByte(v: number): number
	if v ~= v then
		return 0
	end
	return floor(clamp(v, 0, 1) * 255 + 0.5)
end

-- Precompute Faces (64 entries) and Axes (8 entries) lookup tables for zero-alloc decode.
local FACES_LUT: { Faces } = {}
do
	local normalIds = {
		Enum.NormalId.Right,
		Enum.NormalId.Top,
		Enum.NormalId.Back,
		Enum.NormalId.Left,
		Enum.NormalId.Bottom,
		Enum.NormalId.Front,
	}
	for mask = 0, 63 do
		local args = {}
		for bit = 0, 5 do
			if btest(mask, bit32.lshift(1, bit)) then
				args[#args + 1] = normalIds[bit + 1]
			end
		end
		FACES_LUT[mask] = Faces.new(table.unpack(args))
	end
end

local AXES_LUT: { Axes } = {}
do
	local axisItems = {
		Enum.Axis.X,
		Enum.Axis.Y,
		Enum.Axis.Z,
	}
	for mask = 0, 7 do
		local args = {}
		for bit = 0, 2 do
			if btest(mask, bit32.lshift(1, bit)) then
				args[#args + 1] = axisItems[bit + 1]
			end
		end
		AXES_LUT[mask] = Axes.new(table.unpack(args))
	end
end

local CODECS = {
	color3 = {
		primKind = "color3",
		fixedSize = 3,
		minSize = 3,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Color3" then
				error(`Celer: expected Color3, got {typeof(val)}`)
			end
			writeu8(buf, off, clampColorByte(val.R))
			writeu8(buf, off + 1, clampColorByte(val.G))
			writeu8(buf, off + 2, clampColorByte(val.B))
			return off + 3
		end,
		decode = function(buf: buffer, off: number, limit: number): (Color3, number)
			local nextOff = off + 3
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Color3.fromRGB(readu8(buf, off), readu8(buf, off + 1), readu8(buf, off + 2)), nextOff
		end,
	},
	color3f32 = {
		primKind = "color3f32",
		fixedSize = 12,
		minSize = 12,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Color3" then
				error(`Celer: expected Color3, got {typeof(val)}`)
			end
			writef32(buf, off, val.R)
			writef32(buf, off + 4, val.G)
			writef32(buf, off + 8, val.B)
			return off + 12
		end,
		decode = function(buf: buffer, off: number, limit: number): (Color3, number)
			local nextOff = off + 12
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Color3.new(readf32(buf, off), readf32(buf, off + 4), readf32(buf, off + 8)), nextOff
		end,
	},
	brickcolor = {
		primKind = "brickcolor",
		fixedSize = 2,
		minSize = 2,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "BrickColor" then
				error(`Celer: expected BrickColor, got {typeof(val)}`)
			end
			writeu16(buf, off, clamp(val.Number, 0, 65535))
			return off + 2
		end,
		decode = function(buf: buffer, off: number, limit: number): (BrickColor, number)
			local nextOff = off + 2
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return BrickColor.new(readu16(buf, off)), nextOff
		end,
	},
	udim = {
		primKind = "udim",
		fixedSize = 8,
		minSize = 8,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "UDim" then
				error(`Celer: expected UDim, got {typeof(val)}`)
			end
			writef32(buf, off, val.Scale)
			writei32(buf, off + 4, clampI32(val.Offset))
			return off + 8
		end,
		decode = function(buf: buffer, off: number, limit: number): (UDim, number)
			local nextOff = off + 8
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return UDim.new(readf32(buf, off), readi32(buf, off + 4)), nextOff
		end,
	},
	udim2 = {
		primKind = "udim2",
		fixedSize = 16,
		minSize = 16,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "UDim2" then
				error(`Celer: expected UDim2, got {typeof(val)}`)
			end
			local x, y = val.X, val.Y
			writef32(buf, off, x.Scale)
			writei32(buf, off + 4, clampI32(x.Offset))
			writef32(buf, off + 8, y.Scale)
			writei32(buf, off + 12, clampI32(y.Offset))
			return off + 16
		end,
		decode = function(buf: buffer, off: number, limit: number): (UDim2, number)
			local nextOff = off + 16
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return UDim2.new(
				readf32(buf, off),
				readi32(buf, off + 4),
				readf32(buf, off + 8),
				readi32(buf, off + 12)
			), nextOff
		end,
	},
	numrange = {
		primKind = "numrange",
		fixedSize = 8,
		minSize = 8,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "NumberRange" then
				error(`Celer: expected NumberRange, got {typeof(val)}`)
			end
			writef32(buf, off, val.Min)
			writef32(buf, off + 4, val.Max)
			return off + 8
		end,
		decode = function(buf: buffer, off: number, limit: number): (NumberRange, number)
			local nextOff = off + 8
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local minVal = readf32(buf, off)
			local maxVal = readf32(buf, off + 4)
			if minVal ~= minVal or maxVal ~= maxVal or minVal > maxVal then
				error("Celer: invalid NumberRange bounds")
			end
			return NumberRange.new(minVal, maxVal), nextOff
		end,
	},
	rect = {
		primKind = "rect",
		fixedSize = 16,
		minSize = 16,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Rect" then
				error(`Celer: expected Rect, got {typeof(val)}`)
			end
			local minP, maxP = val.Min, val.Max
			writef32(buf, off, minP.X)
			writef32(buf, off + 4, minP.Y)
			writef32(buf, off + 8, maxP.X)
			writef32(buf, off + 12, maxP.Y)
			return off + 16
		end,
		decode = function(buf: buffer, off: number, limit: number): (Rect, number)
			local nextOff = off + 16
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Rect.new(
				readf32(buf, off),
				readf32(buf, off + 4),
				readf32(buf, off + 8),
				readf32(buf, off + 12)
			), nextOff
		end,
	},
	v3i16 = {
		primKind = "v3i16",
		fixedSize = 6,
		minSize = 6,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Vector3int16" then
				error(`Celer: expected Vector3int16, got {typeof(val)}`)
			end
			writei16(buf, off, clampI16(val.X))
			writei16(buf, off + 2, clampI16(val.Y))
			writei16(buf, off + 4, clampI16(val.Z))
			return off + 6
		end,
		decode = function(buf: buffer, off: number, limit: number): (Vector3int16, number)
			local nextOff = off + 6
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Vector3int16.new(readi16(buf, off), readi16(buf, off + 2), readi16(buf, off + 4)), nextOff
		end,
	},
	v2i16 = {
		primKind = "v2i16",
		fixedSize = 4,
		minSize = 4,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Vector2int16" then
				error(`Celer: expected Vector2int16, got {typeof(val)}`)
			end
			writei16(buf, off, clampI16(val.X))
			writei16(buf, off + 2, clampI16(val.Y))
			return off + 4
		end,
		decode = function(buf: buffer, off: number, limit: number): (Vector2int16, number)
			local nextOff = off + 4
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Vector2int16.new(readi16(buf, off), readi16(buf, off + 2)), nextOff
		end,
	},
	r3i16 = {
		primKind = "r3i16",
		fixedSize = 12,
		minSize = 12,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Region3int16" then
				error(`Celer: expected Region3int16, got {typeof(val)}`)
			end
			local minV, maxV = val.Min, val.Max
			writei16(buf, off, clampI16(minV.X))
			writei16(buf, off + 2, clampI16(minV.Y))
			writei16(buf, off + 4, clampI16(minV.Z))
			writei16(buf, off + 6, clampI16(maxV.X))
			writei16(buf, off + 8, clampI16(maxV.Y))
			writei16(buf, off + 10, clampI16(maxV.Z))
			return off + 12
		end,
		decode = function(buf: buffer, off: number, limit: number): (Region3int16, number)
			local nextOff = off + 12
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Region3int16.new(
				Vector3int16.new(readi16(buf, off), readi16(buf, off + 2), readi16(buf, off + 4)),
				Vector3int16.new(readi16(buf, off + 6), readi16(buf, off + 8), readi16(buf, off + 10))
			), nextOff
		end,
	},
	faces = {
		primKind = "faces",
		fixedSize = 1,
		minSize = 1,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Faces" then
				error(`Celer: expected Faces, got {typeof(val)}`)
			end
			local mask = (if val.Right then 1 else 0)
				+ (if val.Top then 2 else 0)
				+ (if val.Back then 4 else 0)
				+ (if val.Left then 8 else 0)
				+ (if val.Bottom then 16 else 0)
				+ (if val.Front then 32 else 0)
			writeu8(buf, off, mask)
			return off + 1
		end,
		decode = function(buf: buffer, off: number, limit: number): (Faces, number)
			local nextOff = off + 1
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local mask = readu8(buf, off)
			local res = FACES_LUT[mask]
			if res == nil then
				error(`Celer: invalid Faces mask {mask}`)
			end
			return res, nextOff
		end,
	},
	axes = {
		primKind = "axes",
		fixedSize = 1,
		minSize = 1,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Axes" then
				error(`Celer: expected Axes, got {typeof(val)}`)
			end
			local mask = (if val.X then 1 else 0)
				+ (if val.Y then 2 else 0)
				+ (if val.Z then 4 else 0)
			writeu8(buf, off, mask)
			return off + 1
		end,
		decode = function(buf: buffer, off: number, limit: number): (Axes, number)
			local nextOff = off + 1
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local mask = readu8(buf, off)
			local res = AXES_LUT[mask]
			if res == nil then
				error(`Celer: invalid Axes mask {mask}`)
			end
			return res, nextOff
		end,
	},
}

function Roblox.get(tag: string): any
	return CODECS[tag]
end

return Roblox
