--!native
--!optimize 2
-- Opt-in compact codecs: LEB128 / ZigZag varints and packed named flags.

local Compact = {}

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local btest = bit32.btest
local extract = bit32.extract
local clamp = math.clamp
local floor = math.floor
local ceil = math.ceil

-- Unsigned LEB128 of an integer in 0..2^32-1: 7 bits a byte, low bits first,
-- high bit set on every byte but the last.
local function writeUnsigned(buf: buffer, off: number, v: number): number
	if v < 128 then
		writeu8(buf, off, v)
		return off + 1
	end
	if v < 16384 then
		writeu8(buf, off, v % 128 + 128)
		writeu8(buf, off + 1, v // 128)
		return off + 2
	end
	while v >= 128 do
		writeu8(buf, off, v % 128 + 128)
		off += 1
		v = v // 128
	end
	writeu8(buf, off, v)
	return off + 1
end

-- Accepts only the shortest encoding of a 32-bit value.
local function readUnsigned(buf: buffer, off: number, limit: number): (number, number)
	if off + 1 > limit then
		error("Celer: buffer underrun")
	end
	local b0 = readu8(buf, off)
	if b0 < 128 then
		return b0, off + 1
	end
	if off + 2 > limit then
		error("Celer: buffer underrun")
	end
	local b1 = readu8(buf, off + 1)
	if b1 < 128 then
		if b1 == 0 then
			error("Celer: non-canonical varint")
		end
		return (b0 - 128) + b1 * 128, off + 2
	end
	local value = (b0 - 128) + (b1 - 128) * 128
	local scale = 16384
	for i = 2, 4 do
		local at = off + i
		if at + 1 > limit then
			error("Celer: buffer underrun")
		end
		local byte = readu8(buf, at)
		-- The fifth byte holds bits 28..31 and cannot continue.
		if i == 4 and byte > 15 then
			error("Celer: varint exceeds 32 bits")
		end
		if byte < 128 then
			if byte == 0 then
				error("Celer: non-canonical varint")
			end
			return value + byte * scale, at + 1
		end
		value += (byte - 128) * scale
		scale *= 128
	end
	error("Celer: varint exceeds 32 bits")
end

-- Like the fixed-width integers: clamped, NaN is 0, fractions cut toward zero.
local VAR_U32 = {
	primKind = "varu32",
	fixedSize = nil,
	minSize = 1,
	hasInstance = false,
	encode = function(buf: buffer, off: number, val: any): number
		if type(val) ~= "number" then
			error(`Celer: expected number for varu32, got {typeof(val)}`)
		end
		if val ~= val then
			val = 0
		end
		return writeUnsigned(buf, off, floor(clamp(val, 0, 4294967295)))
	end,
	decode = readUnsigned,
}

local VAR_I32 = {
	primKind = "vari32",
	fixedSize = nil,
	minSize = 1,
	hasInstance = false,
	encode = function(buf: buffer, off: number, val: any): number
		if type(val) ~= "number" then
			error(`Celer: expected number for vari32, got {typeof(val)}`)
		end
		if val ~= val then
			val = 0
		end
		local v = clamp(val, -2147483648, 2147483647)
		v = if v < 0 then ceil(v) else floor(v)
		-- ZigZag: 0, -1, 1, -2, ... become 0, 1, 2, 3, ...
		return writeUnsigned(buf, off, if v < 0 then -v * 2 - 1 else v * 2)
	end,
	decode = function(buf: buffer, off: number, limit: number): (number, number)
		local z, nextOff = readUnsigned(buf, off, limit)
		return if z % 2 == 0 then z // 2 else -(z // 2) - 1, nextOff
	end,
}

local BY_TAG: { [string]: any } = {
	varu32 = VAR_U32,
	vari32 = VAR_I32,
}

function Compact.get(tag: string): any
	return BY_TAG[tag]
end

-- Named booleans packed into ceil(n / 8) bytes: name i is bit (i - 1) % 8 of
-- byte (i - 1) // 8. Unused high bits are zero.
function Compact.compileFlags(names: { string }): any
	local count = #names
	local size = ceil(count / 8)
	local known: { [string]: boolean } = {}
	local bitValue = table.create(count)
	local template: { [string]: boolean } = {}
	for i = 1, count do
		known[names[i]] = true
		bitValue[i] = 2 ^ (i - 1)
		template[names[i]] = false
	end
	local invalidFrom = 2 ^ count

	return {
		fixedSize = size,
		minSize = size,
		hasInstance = false,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) ~= "table" then
				error(`Celer: expected table for flags, got {typeof(val)}`)
			end
			for key in next, val do
				if not known[key] then
					error(`Celer: unknown flag '{tostring(key)}'`)
				end
			end
			local bits = 0
			for i = 1, count do
				local flag = val[names[i]]
				if flag == true then
					bits += bitValue[i]
				elseif flag ~= false and flag ~= nil then
					error(`Celer: expected boolean for flag '{names[i]}', got {typeof(flag)}`)
				end
			end
			for i = 0, size - 1 do
				writeu8(buf, off + i, extract(bits, i * 8, 8))
			end
			return off + size
		end,
		decode = function(buf: buffer, off: number, limit: number): ({ [string]: boolean }, number)
			local nextOff = off + size
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local bits = 0
			for i = 0, size - 1 do
				bits += readu8(buf, off + i) * 256 ^ i
			end
			if bits >= invalidFrom then
				error("Celer: invalid flags padding bits")
			end
			local out = table.clone(template)
			for i = 1, count do
				if btest(bits, bitValue[i]) then
					out[names[i]] = true
				end
			end
			return out, nextOff
		end,
	}
end

return Compact
