--!native
--!optimize 2
-- Quantized numeric, float16 (IEEE-754 binary16), and fixed-point codecs.

local Quantized = {}

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local readu16 = buffer.readu16
local writeu16 = buffer.writeu16
local readu32 = buffer.readu32
local writeu32 = buffer.writeu32

local abs = math.abs
local clamp = math.clamp
local cos = math.cos
local floor = math.floor
local frexp = math.frexp
local huge = math.huge
local ldexp = math.ldexp
local sin = math.sin
local sqrt = math.sqrt
local band = bit32.band
local btest = bit32.btest
local lshift = bit32.lshift
local rshift = bit32.rshift

local function packF16(v: number): number
	if v ~= v then
		return 0x7E00
	end
	local sign = if v < 0 or (v == 0 and 1 / v < 0) then 0x8000 else 0
	local av = abs(v)
	if av == 0 then
		return sign
	end
	if av == huge then
		return sign + 0x7C00
	end
	local m, e = frexp(av)
	local biasedExp = e + 14
	if biasedExp >= 31 then
		return sign + 0x7C00
	end
	if biasedExp <= 0 then
		local mant = floor(ldexp(av, 24) + 0.5)
		if mant >= 1024 then
			return sign + 0x0400
		end
		return sign + mant
	end
	local mant = floor((m * 2 - 1) * 1024 + 0.5)
	if mant >= 1024 then
		mant = 0
		biasedExp += 1
		if biasedExp >= 31 then
			return sign + 0x7C00
		end
	end
	return sign + lshift(biasedExp, 10) + mant
end

local function unpackF16(bits: number): number
	local sign = if btest(bits, 0x8000) then -1 else 1
	local exp = band(rshift(bits, 10), 0x1F)
	local mant = band(bits, 0x03FF)
	if exp == 0 then
		if mant == 0 then
			return sign * 0
		end
		return sign * ldexp(mant, -24)
	elseif exp == 31 then
		if mant == 0 then
			return sign * huge
		end
		return 0 / 0
	end
	return sign * ldexp(1024 + mant, exp - 25)
end

local CODECS = {
	f16 = {
		primKind = "f16",
		fixedSize = 2,
		minSize = 2,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) ~= "number" then
				error(`Celer: expected number for NumberF16, got {typeof(val)}`)
			end
			writeu16(buf, off, packF16(val))
			return off + 2
		end,
		decode = function(buf: buffer, off: number, limit: number): (number, number)
			local nextOff = off + 2
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return unpackF16(readu16(buf, off)), nextOff
		end,
	},
	v3f16 = {
		primKind = "v3f16",
		fixedSize = 6,
		minSize = 6,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) == "vector" then
				local v: vector = val :: any
				writeu16(buf, off, packF16(v.x))
				writeu16(buf, off + 2, packF16(v.y))
				writeu16(buf, off + 4, packF16(v.z))
				return off + 6
			end
			if typeof(val) ~= "Vector3" then
				error(`Celer: expected Vector3 for Vector3F16, got {typeof(val)}`)
			end
			writeu16(buf, off, packF16(val.X))
			writeu16(buf, off + 2, packF16(val.Y))
			writeu16(buf, off + 4, packF16(val.Z))
			return off + 6
		end,
		decode = function(buf: buffer, off: number, limit: number): (Vector3, number)
			local nextOff = off + 6
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Vector3.new(
				unpackF16(readu16(buf, off)),
				unpackF16(readu16(buf, off + 2)),
				unpackF16(readu16(buf, off + 4))
			), nextOff
		end,
	},
	v2f16 = {
		primKind = "v2f16",
		fixedSize = 4,
		minSize = 4,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "Vector2" then
				error(`Celer: expected Vector2 for Vector2F16, got {typeof(val)}`)
			end
			writeu16(buf, off, packF16(val.X))
			writeu16(buf, off + 2, packF16(val.Y))
			return off + 4
		end,
		decode = function(buf: buffer, off: number, limit: number): (Vector2, number)
			local nextOff = off + 4
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return Vector2.new(unpackF16(readu16(buf, off)), unpackF16(readu16(buf, off + 2))), nextOff
		end,
	},
	cff16 = {
		primKind = "cff16",
		fixedSize = 12,
		minSize = 12,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if typeof(val) ~= "CFrame" then
				error(`Celer: expected CFrame for CFrameF16, got {typeof(val)}`)
			end
			local pos = val.Position
			local axis, angle = val:ToAxisAngle()
			writeu16(buf, off, packF16(pos.X))
			writeu16(buf, off + 2, packF16(pos.Y))
			writeu16(buf, off + 4, packF16(pos.Z))
			writeu16(buf, off + 6, packF16(axis.X * angle))
			writeu16(buf, off + 8, packF16(axis.Y * angle))
			writeu16(buf, off + 10, packF16(axis.Z * angle))
			return off + 12
		end,
		decode = function(buf: buffer, off: number, limit: number): (CFrame, number)
			local nextOff = off + 12
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local x = unpackF16(readu16(buf, off))
			local y = unpackF16(readu16(buf, off + 2))
			local z = unpackF16(readu16(buf, off + 4))
			local rx = unpackF16(readu16(buf, off + 6))
			local ry = unpackF16(readu16(buf, off + 8))
			local rz = unpackF16(readu16(buf, off + 10))
			local angle = sqrt(rx * rx + ry * ry + rz * rz)
			if angle > 1e-7 and angle == angle and angle < huge then
				local halfAngle = angle * 0.5
				local scale = sin(halfAngle) / angle
				return CFrame.new(x, y, z, rx * scale, ry * scale, rz * scale, cos(halfAngle)), nextOff
			end
			return CFrame.new(x, y, z), nextOff
		end,
	},
}

function Quantized.get(tag: string): any
	return CODECS[tag]
end

function Quantized.compileFixed(minVal: number, maxVal: number, bits: number): any
	local size: number
	local maxInt: number
	local writeFn: (buffer, number, number) -> ()
	local readFn: (buffer, number) -> number
	if bits == 8 then
		size = 1
		maxInt = 255
		writeFn = writeu8
		readFn = readu8
	elseif bits == 16 then
		size = 2
		maxInt = 65535
		writeFn = writeu16
		readFn = readu16
	elseif bits == 32 then
		size = 4
		maxInt = 4294967295
		writeFn = writeu32
		readFn = readu32
	else
		error(`Celer: Data.fixed bits must be 8, 16, or 32, got {tostring(bits)}`)
	end

	local span = maxVal - minVal
	local scale = maxInt / span
	local invScale = span / maxInt
	if span ~= span or span <= 0 or span == math.huge or scale == math.huge or invScale == 0 then
		error("Celer: Data.fixed range cannot be represented finitely")
	end

	return {
		fixedSize = size,
		minSize = size,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) ~= "number" then
				error(`Celer: expected number for fixed({minVal}, {maxVal}, {bits}), got {typeof(val)}`)
			end
			if val ~= val then
				val = minVal
			else
				val = clamp(val, minVal, maxVal)
			end
			local q = floor((val - minVal) * scale + 0.5)
			writeFn(buf, off, q)
			return off + size
		end,
		decode = function(buf: buffer, off: number, limit: number): (number, number)
			local nextOff = off + size
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			return minVal + readFn(buf, off) * invScale, nextOff
		end,
	}
end

return Quantized
