--!native
--!optimize 2
-- Array and map codecs with specialized fast paths sharing identical wire formats.

local Collections = {}

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local readu16 = buffer.readu16
local writeu16 = buffer.writeu16
local readu32 = buffer.readu32
local writeu32 = buffer.writeu32
local readf32 = buffer.readf32
local writef32 = buffer.writef32
local readstring = buffer.readstring
local writestring = buffer.writestring

local tableCreate = table.create
local tableClone = table.clone
local tableClear = table.clear
local tableMove = table.move
local tableUnpack = table.unpack
local stringByte = string.byte
local stringPack = string.pack
local stringUnpack = string.unpack
local stringRep = string.rep
local stringChar = string.char
local clamp = math.clamp
local band = bit32.band
local btest = bit32.btest
local rshift = bit32.rshift
local extract = bit32.extract
local stringFind = string.find

-- string.char builds results up to 512 bytes on the stack; larger slices
-- spill into a heap buffer every call (1,024 B/msg garbage on Numbers, -5.6 FPS in Studio).
local U8_CHAR_SLICE = 512
local U8_DECODE_SLICE = 4096
local STR_SLICE = 512
local DICT_PAIR_SLICE = 256

local U8_SCRATCH: { any }? = nil
local STR_SCRATCH: { any }? = nil

local function failBool(v: any)
	error(`Celer: expected boolean in boolean array, got {typeof(v)}`)
end

local function slowClampU8(v: any): number
	if type(v) ~= "number" then
		error(`Celer: expected number value in map, got {typeof(v)}`)
	end
	if v ~= v then
		return 0
	end
	return clamp(v, 0, 255)
end

-- Flat 12-bit lookup table (4096 * 12 booleans in one table, zero child tables).
-- Lazy so @native and client-only runtimes never allocate it.
local BOOL_FLAT12: { boolean }? = nil
local function getBoolFlat12(): { boolean }
	if BOOL_FLAT12 == nil then
		local flat = tableCreate(4096 * 12)
		local idx = 1
		for v = 0, 4095 do
			flat[idx] = btest(v, 1)
			flat[idx + 1] = btest(v, 2)
			flat[idx + 2] = btest(v, 4)
			flat[idx + 3] = btest(v, 8)
			flat[idx + 4] = btest(v, 16)
			flat[idx + 5] = btest(v, 32)
			flat[idx + 6] = btest(v, 64)
			flat[idx + 7] = btest(v, 128)
			flat[idx + 8] = btest(v, 256)
			flat[idx + 9] = btest(v, 512)
			flat[idx + 10] = btest(v, 1024)
			flat[idx + 11] = btest(v, 2048)
			idx += 12
		end
		BOOL_FLAT12 = flat
	end
	return BOOL_FLAT12 :: { boolean }
end

local FMT_S1: { [number]: string } = {}
local FMT_S1B: { [number]: string } = {}

local function getFmtS1(n: number): string
	local fmt = FMT_S1[n]
	if fmt == nil then
		fmt = stringRep("s1", n)
		FMT_S1[n] = fmt
	end
	return fmt
end

-- string.pack builds results over 512 bytes by doubling a heap buffer, leaving
-- each smaller one as garbage (about 10 KB per 300-word array). Packing 36
-- strings a time stays under 512 bytes even for 13-byte strings (36 * 14 = 504).
local PACK_CHUNK = 36

local function getFmtS1B(n: number): string
	local fmt = FMT_S1B[n]
	if fmt == nil then
		fmt = stringRep("s1B", n)
		FMT_S1B[n] = fmt
	end
	return fmt
end

-- Empty tables that already have hash capacity, by power-of-two size. Cloning
-- one skips the rehashes a `{}` goes through while a string-keyed map fills.
local SIZED_MAPS: { [number]: { [any]: any } } = {}

local function newStringMap(count: number): { [any]: any }
	local size = 1
	while size < count do
		size *= 2
	end
	local template = SIZED_MAPS[size]
	if template == nil then
		template = {}
		for i = 1, size do
			template[-i] = true
		end
		tableClear(template)
		SIZED_MAPS[size] = template
	end
	return tableClone(template)
end

-- U8_Bk[v] is v shifted into byte k of a u32, for integers 0..255 only: any
-- other value finds nil and the arithmetic raises, so four lookups both check
-- and pack four bytes. No garbage, unlike string.char (1 KB a message on Numbers).
local U8_B0, U8_B1, U8_B2, U8_B3 = tableCreate(256), tableCreate(256), tableCreate(256), tableCreate(256)
for v = 0, 255 do
	U8_B0[v] = v
	U8_B1[v] = v * 256
	U8_B2[v] = v * 65536
	U8_B3[v] = v * 16777216
end

local function compileU8Array(maxArrayLen: number, encodeMode: string, useStringDecode: boolean, takesText: boolean?)
	local allowText = takesText == true

	local function writeClampSlice(buf: buffer, o: number, val: { any }, s: number, e: number): number
		for i = s, e do
			local x = val[i]
			if type(x) ~= "number" then
				error(`Celer: expected number in u8 array, got {typeof(x)}`)
			end
			if x ~= x then
				x = 0
			else
				x = clamp(x, 0, 255)
			end
			writeu8(buf, o, x)
			o += 1
		end
		return o
	end

	-- Writes integers/fractions in (-1, 256) 16 at a time inside pcall so Luau
	-- @native specializes numeric loads and skips per-element type() checks.
	local function writeLoop(buf: buffer, o: number, val: { number }, n: number): number
		local n16 = n - (n % 16)
		for i = 1, n16, 16 do
			local a, b, c, d = val[i], val[i + 1], val[i + 2], val[i + 3]
			local e, f, g, h = val[i + 4], val[i + 5], val[i + 6], val[i + 7]
			if
				a > -1 and a < 256
				and b > -1 and b < 256
				and c > -1 and c < 256
				and d > -1 and d < 256
				and e > -1 and e < 256
				and f > -1 and f < 256
				and g > -1 and g < 256
				and h > -1 and h < 256
			then
				writeu8(buf, o, a)
				writeu8(buf, o + 1, b)
				writeu8(buf, o + 2, c)
				writeu8(buf, o + 3, d)
				writeu8(buf, o + 4, e)
				writeu8(buf, o + 5, f)
				writeu8(buf, o + 6, g)
				writeu8(buf, o + 7, h)
			else
				error("clamp", 0)
			end
			local a2, b2, c2, d2 = val[i + 8], val[i + 9], val[i + 10], val[i + 11]
			local e2, f2, g2, h2 = val[i + 12], val[i + 13], val[i + 14], val[i + 15]
			if
				a2 > -1 and a2 < 256
				and b2 > -1 and b2 < 256
				and c2 > -1 and c2 < 256
				and d2 > -1 and d2 < 256
				and e2 > -1 and e2 < 256
				and f2 > -1 and f2 < 256
				and g2 > -1 and g2 < 256
				and h2 > -1 and h2 < 256
			then
				writeu8(buf, o + 8, a2)
				writeu8(buf, o + 9, b2)
				writeu8(buf, o + 10, c2)
				writeu8(buf, o + 11, d2)
				writeu8(buf, o + 12, e2)
				writeu8(buf, o + 13, f2)
				writeu8(buf, o + 14, g2)
				writeu8(buf, o + 15, h2)
				o += 16
			else
				error("clamp", 0)
			end
		end
		for i = n16 + 1, n do
			local x = val[i]
			if x > -1 and x < 256 then
				writeu8(buf, o, x)
				o += 1
			else
				error("clamp", 0)
			end
		end
		return o
	end

	local function writeLut(buf: buffer, o: number, val: { any }, n: number): number
		local b0, b1, b2, b3 = U8_B0, U8_B1, U8_B2, U8_B3
		local n8 = n - n % 8
		for i = 1, n8, 8 do
			writeu32(buf, o, b0[val[i]] + b1[val[i + 1]] + b2[val[i + 2]] + b3[val[i + 3]])
			writeu32(buf, o + 4, b0[val[i + 4]] + b1[val[i + 5]] + b2[val[i + 6]] + b3[val[i + 7]])
			o += 8
		end
		for i = n8 + 1, n do
			writeu8(buf, o, b0[val[i]] + 0)
			o += 1
		end
		return o
	end

	-- 512-byte slices stay inside string.char's stack buffer; slices after the
	-- first copy to index 1 so table.unpack uses its raw array copy path.
	local function writeChars(buf: buffer, o: number, val: { any }, n: number): number
		local first = if n > U8_CHAR_SLICE then U8_CHAR_SLICE else n
		writestring(buf, o, stringChar(tableUnpack(val, 1, first)), first)
		o += first
		if n > U8_CHAR_SLICE then
			local scratch = U8_SCRATCH
			if scratch == nil then
				scratch = tableCreate(U8_CHAR_SLICE)
				U8_SCRATCH = scratch
			end
			local i = first + 1
			while i <= n do
				local j = i + U8_CHAR_SLICE - 1
				if j > n then
					j = n
				end
				local len = j - i + 1
				tableMove(val, i, j, 1, scratch :: { any })
				writestring(buf, o, stringChar(tableUnpack(scratch :: { any }, 1, len)), len)
				o += len
				i = j + 1
			end
		end
		return o
	end

	local function encodeViaFast(
		buf: buffer,
		o: number,
		val: { any },
		n: number,
		writer: (buffer, number, { any }, number) -> number
	): number
		local ok, res = pcall(writer, buf, o, val, n)
		if ok then
			return res
		end
		if U8_SCRATCH ~= nil then
			tableClear(U8_SCRATCH)
		end
		if type(res) == "string" and stringFind(res, "buffer access out of bounds", 1, true) ~= nil then
			error(res, 0)
		end
		return writeClampSlice(buf, o, val, 1, n)
	end

	local function encodeLoop(buf: buffer, off: number, val: any): number
		if type(val) ~= "table" then
			error(`Celer: expected table for array, got {typeof(val)}`)
		end
		local n = #val
		if n > maxArrayLen then
			error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
		end
		writeu16(buf, off, n)
		local o = off + 2
		if n == 0 then
			return o
		end
		if getmetatable(val) ~= nil then
			if allowText then
				return encodeViaFast(buf, o, val, n, writeChars)
			end
			return writeClampSlice(buf, o, val, 1, n)
		end
		local ok, res = pcall(writeLoop, buf, o, val, n)
		if ok then
			return res
		end
		if type(res) == "string" and stringFind(res, "buffer access out of bounds", 1, true) ~= nil then
			error(res, 0)
		end
		if allowText then
			return encodeViaFast(buf, o, val, n, writeChars)
		end
		return writeClampSlice(buf, o, val, 1, n)
	end

	local writeFast = if encodeMode == "char" then writeChars else writeLut

	-- A value the fast writer refuses (fraction, out of range, not a number) makes
	-- the whole array go again through the clamping loop, which reports wrong types.
	local function encodeFast(buf: buffer, off: number, val: any): number
		if type(val) ~= "table" then
			error(`Celer: expected table for array, got {typeof(val)}`)
		end
		local n = #val
		if n > maxArrayLen then
			error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
		end
		writeu16(buf, off, n)
		local o = off + 2
		if n == 0 then
			return o
		end
		if encodeMode == "lut" and allowText then
			local ok, res = pcall(writeLut, buf, o, val, n)
			if ok then
				return res
			end
			if type(res) == "string" and stringFind(res, "buffer access out of bounds", 1, true) ~= nil then
				error(res, 0)
			end
			return encodeViaFast(buf, o, val, n, writeChars)
		end
		return encodeViaFast(buf, o, val, n, writeFast)
	end

	local function decodeLoop(buf: buffer, off: number, limit: number): ({ number }, number)
		if off + 2 > limit then
			error("Celer: buffer underrun")
		end
		local count = readu16(buf, off)
		if count > maxArrayLen then
			error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
		end
		local o = off + 2
		local nextOff = o + count
		if nextOff > limit then
			error("Celer: buffer underrun")
		end
		if count == 0 then
			return {}, o
		end
		local out: { number } = tableCreate(count)
		local n8 = count - (count % 8)
		for i = 1, n8, 8 do
			local w0 = readu32(buf, o)
			local w1 = readu32(buf, o + 4)
			out[i] = extract(w0, 0, 8)
			out[i + 1] = extract(w0, 8, 8)
			out[i + 2] = extract(w0, 16, 8)
			out[i + 3] = extract(w0, 24, 8)
			out[i + 4] = extract(w1, 0, 8)
			out[i + 5] = extract(w1, 8, 8)
			out[i + 6] = extract(w1, 16, 8)
			out[i + 7] = extract(w1, 24, 8)
			o += 8
		end
		for i = n8 + 1, count do
			out[i] = readu8(buf, o)
			o += 1
		end
		return out, nextOff
	end

	local function decodeString(buf: buffer, off: number, limit: number): ({ number }, number)
		if off + 2 > limit then
			error("Celer: buffer underrun")
		end
		local count = readu16(buf, off)
		if count > maxArrayLen then
			error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
		end
		local o = off + 2
		local nextOff = o + count
		if nextOff > limit then
			error("Celer: buffer underrun")
		end
		if count == 0 then
			return {}, o
		end
		if count <= U8_DECODE_SLICE then
			local raw = readstring(buf, o, count)
			return { stringByte(raw, 1, count) }, nextOff
		end
		local out = tableCreate(count)
		local remaining = count
		local dst = 1
		while remaining > 0 do
			local chunk = if remaining > U8_DECODE_SLICE then U8_DECODE_SLICE else remaining
			local raw = readstring(buf, o, chunk)
			local t = { stringByte(raw, 1, chunk) }
			tableMove(t, 1, chunk, dst, out)
			o += chunk
			dst += chunk
			remaining -= chunk
		end
		return out, nextOff
	end

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = false,
		sizeFn = function(val: any): (number?, boolean?)
			if type(val) == "table" then
				local n = #val
				if n <= maxArrayLen then
					return 2 + n, getmetatable(val) == nil
				end
			end
			return nil, nil
		end,
		encode = if encodeMode == "loop" then encodeLoop else encodeFast,
		decode = if useStringDecode then decodeString else decodeLoop,
	}
end

-- 4-bit nibble lookup trees (60 tiny tables total): NIBk[a][b][c][d] gives the
-- shifted bitmask for 4 booleans. Lazy so @native runtimes pay zero GC cost.
-- An __index metatable validates non-booleans/nil holes only on cache miss,
-- avoiding per-message pcall while preserving buffer OOB propagation.
local BOOL_SCRATCH256: { any }? = nil

local BOOL_FAIL_MT = {
	__index = function(_self: any, k: any)
		if BOOL_SCRATCH256 ~= nil then
			tableClear(BOOL_SCRATCH256)
		end
		failBool(k)
	end,
}

local function boolTree(depth: number, value: number, bit: number): any
	if depth == 0 then
		return value
	end
	return setmetatable({
		[false] = boolTree(depth - 1, value, bit * 2),
		[true] = boolTree(depth - 1, value + bit, bit * 2),
	}, BOOL_FAIL_MT)
end

local NIB0: any = nil
local NIB1: any = nil
local NIB2: any = nil
local NIB3: any = nil

local function getBoolNibs(): (any, any, any, any, { any })
	if NIB0 == nil then
		NIB0 = boolTree(4, 0, 1)
		NIB1 = boolTree(4, 0, 16)
		NIB2 = boolTree(4, 0, 256)
		NIB3 = boolTree(4, 0, 4096)
		BOOL_SCRATCH256 = tableCreate(256)
	end
	return NIB0, NIB1, NIB2, NIB3, BOOL_SCRATCH256 :: { any }
end

function Collections.releaseProbeTables()
	BOOL_FLAT12 = nil
	NIB0 = nil
	NIB1 = nil
	NIB2 = nil
	NIB3 = nil
	BOOL_SCRATCH256 = nil
	U8_SCRATCH = nil
	STR_SCRATCH = nil
end

-- Encodes 256 booleans (32 bytes) using literal indices t[1..256] (LOP_GETTABLEN).
local function writeBool256(buf: buffer, o: number, t: { any }, n0: any, n1: any, n2: any, n3: any)
	writeu16(buf, o, n0[t[1]][t[2]][t[3]][t[4]] + n1[t[5]][t[6]][t[7]][t[8]] + n2[t[9]][t[10]][t[11]][t[12]] + n3[t[13]][t[14]][t[15]][t[16]])
	writeu16(buf, o + 2, n0[t[17]][t[18]][t[19]][t[20]] + n1[t[21]][t[22]][t[23]][t[24]] + n2[t[25]][t[26]][t[27]][t[28]] + n3[t[29]][t[30]][t[31]][t[32]])
	writeu16(buf, o + 4, n0[t[33]][t[34]][t[35]][t[36]] + n1[t[37]][t[38]][t[39]][t[40]] + n2[t[41]][t[42]][t[43]][t[44]] + n3[t[45]][t[46]][t[47]][t[48]])
	writeu16(buf, o + 6, n0[t[49]][t[50]][t[51]][t[52]] + n1[t[53]][t[54]][t[55]][t[56]] + n2[t[57]][t[58]][t[59]][t[60]] + n3[t[61]][t[62]][t[63]][t[64]])
	writeu16(buf, o + 8, n0[t[65]][t[66]][t[67]][t[68]] + n1[t[69]][t[70]][t[71]][t[72]] + n2[t[73]][t[74]][t[75]][t[76]] + n3[t[77]][t[78]][t[79]][t[80]])
	writeu16(buf, o + 10, n0[t[81]][t[82]][t[83]][t[84]] + n1[t[85]][t[86]][t[87]][t[88]] + n2[t[89]][t[90]][t[91]][t[92]] + n3[t[93]][t[94]][t[95]][t[96]])
	writeu16(buf, o + 12, n0[t[97]][t[98]][t[99]][t[100]] + n1[t[101]][t[102]][t[103]][t[104]] + n2[t[105]][t[106]][t[107]][t[108]] + n3[t[109]][t[110]][t[111]][t[112]])
	writeu16(buf, o + 14, n0[t[113]][t[114]][t[115]][t[116]] + n1[t[117]][t[118]][t[119]][t[120]] + n2[t[121]][t[122]][t[123]][t[124]] + n3[t[125]][t[126]][t[127]][t[128]])
	writeu16(buf, o + 16, n0[t[129]][t[130]][t[131]][t[132]] + n1[t[133]][t[134]][t[135]][t[136]] + n2[t[137]][t[138]][t[139]][t[140]] + n3[t[141]][t[142]][t[143]][t[144]])
	writeu16(buf, o + 18, n0[t[145]][t[146]][t[147]][t[148]] + n1[t[149]][t[150]][t[151]][t[152]] + n2[t[153]][t[154]][t[155]][t[156]] + n3[t[157]][t[158]][t[159]][t[160]])
	writeu16(buf, o + 20, n0[t[161]][t[162]][t[163]][t[164]] + n1[t[165]][t[166]][t[167]][t[168]] + n2[t[169]][t[170]][t[171]][t[172]] + n3[t[173]][t[174]][t[175]][t[176]])
	writeu16(buf, o + 22, n0[t[177]][t[178]][t[179]][t[180]] + n1[t[181]][t[182]][t[183]][t[184]] + n2[t[185]][t[186]][t[187]][t[188]] + n3[t[189]][t[190]][t[191]][t[192]])
	writeu16(buf, o + 24, n0[t[193]][t[194]][t[195]][t[196]] + n1[t[197]][t[198]][t[199]][t[200]] + n2[t[201]][t[202]][t[203]][t[204]] + n3[t[205]][t[206]][t[207]][t[208]])
	writeu16(buf, o + 26, n0[t[209]][t[210]][t[211]][t[212]] + n1[t[213]][t[214]][t[215]][t[216]] + n2[t[217]][t[218]][t[219]][t[220]] + n3[t[221]][t[222]][t[223]][t[224]])
	writeu16(buf, o + 28, n0[t[225]][t[226]][t[227]][t[228]] + n1[t[229]][t[230]][t[231]][t[232]] + n2[t[233]][t[234]][t[235]][t[236]] + n3[t[237]][t[238]][t[239]][t[240]])
	writeu16(buf, o + 30, n0[t[241]][t[242]][t[243]][t[244]] + n1[t[245]][t[246]][t[247]][t[248]] + n2[t[249]][t[250]][t[251]][t[252]] + n3[t[253]][t[254]][t[255]][t[256]])
end

-- Encodes 1..31 whole bytes from t[1..rem*8], using LOP_GETTABLEN on 4-byte groups.
local function writeBoolSmall(buf: buffer, o: number, t: { any }, rem: number, n0: any, n1: any, n2: any, n3: any)
	if rem >= 4 then
		writeu16(buf, o, n0[t[1]][t[2]][t[3]][t[4]] + n1[t[5]][t[6]][t[7]][t[8]] + n2[t[9]][t[10]][t[11]][t[12]] + n3[t[13]][t[14]][t[15]][t[16]])
		writeu16(buf, o + 2, n0[t[17]][t[18]][t[19]][t[20]] + n1[t[21]][t[22]][t[23]][t[24]] + n2[t[25]][t[26]][t[27]][t[28]] + n3[t[29]][t[30]][t[31]][t[32]])
		if rem >= 8 then
			writeu16(buf, o + 4, n0[t[33]][t[34]][t[35]][t[36]] + n1[t[37]][t[38]][t[39]][t[40]] + n2[t[41]][t[42]][t[43]][t[44]] + n3[t[45]][t[46]][t[47]][t[48]])
			writeu16(buf, o + 6, n0[t[49]][t[50]][t[51]][t[52]] + n1[t[53]][t[54]][t[55]][t[56]] + n2[t[57]][t[58]][t[59]][t[60]] + n3[t[61]][t[62]][t[63]][t[64]])
			if rem >= 12 then
				writeu16(buf, o + 8, n0[t[65]][t[66]][t[67]][t[68]] + n1[t[69]][t[70]][t[71]][t[72]] + n2[t[73]][t[74]][t[75]][t[76]] + n3[t[77]][t[78]][t[79]][t[80]])
				writeu16(buf, o + 10, n0[t[81]][t[82]][t[83]][t[84]] + n1[t[85]][t[86]][t[87]][t[88]] + n2[t[89]][t[90]][t[91]][t[92]] + n3[t[93]][t[94]][t[95]][t[96]])
				if rem >= 16 then
					writeu16(buf, o + 12, n0[t[97]][t[98]][t[99]][t[100]] + n1[t[101]][t[102]][t[103]][t[104]] + n2[t[105]][t[106]][t[107]][t[108]] + n3[t[109]][t[110]][t[111]][t[112]])
					writeu16(buf, o + 14, n0[t[113]][t[114]][t[115]][t[116]] + n1[t[117]][t[118]][t[119]][t[120]] + n2[t[121]][t[122]][t[123]][t[124]] + n3[t[125]][t[126]][t[127]][t[128]])
					if rem >= 20 then
						writeu16(buf, o + 16, n0[t[129]][t[130]][t[131]][t[132]] + n1[t[133]][t[134]][t[135]][t[136]] + n2[t[137]][t[138]][t[139]][t[140]] + n3[t[141]][t[142]][t[143]][t[144]])
						writeu16(buf, o + 18, n0[t[145]][t[146]][t[147]][t[148]] + n1[t[149]][t[150]][t[151]][t[152]] + n2[t[153]][t[154]][t[155]][t[156]] + n3[t[157]][t[158]][t[159]][t[160]])
						if rem >= 24 then
							writeu16(buf, o + 20, n0[t[161]][t[162]][t[163]][t[164]] + n1[t[165]][t[166]][t[167]][t[168]] + n2[t[169]][t[170]][t[171]][t[172]] + n3[t[173]][t[174]][t[175]][t[176]])
							writeu16(buf, o + 22, n0[t[177]][t[178]][t[179]][t[180]] + n1[t[181]][t[182]][t[183]][t[184]] + n2[t[185]][t[186]][t[187]][t[188]] + n3[t[189]][t[190]][t[191]][t[192]])
							if rem >= 28 then
								writeu16(buf, o + 24, n0[t[193]][t[194]][t[195]][t[196]] + n1[t[197]][t[198]][t[199]][t[200]] + n2[t[201]][t[202]][t[203]][t[204]] + n3[t[205]][t[206]][t[207]][t[208]])
								writeu16(buf, o + 26, n0[t[209]][t[210]][t[211]][t[212]] + n1[t[213]][t[214]][t[215]][t[216]] + n2[t[217]][t[218]][t[219]][t[220]] + n3[t[221]][t[222]][t[223]][t[224]])
							end
						end
					end
				end
			end
		end
	end
	local tail = rem % 4
	if tail > 0 then
		local done = rem - tail
		local to = o + done
		local i = done * 8 + 1
		if tail >= 2 then
			writeu16(
				buf,
				to,
				n0[t[i]][t[i + 1]][t[i + 2]][t[i + 3]]
					+ n1[t[i + 4]][t[i + 5]][t[i + 6]][t[i + 7]]
					+ n2[t[i + 8]][t[i + 9]][t[i + 10]][t[i + 11]]
					+ n3[t[i + 12]][t[i + 13]][t[i + 14]][t[i + 15]]
			)
			to += 2
			i += 16
			tail -= 2
		end
		if tail == 1 then
			writeu8(buf, to, n0[t[i]][t[i + 1]][t[i + 2]][t[i + 3]] + n1[t[i + 4]][t[i + 5]][t[i + 6]][t[i + 7]])
		end
	end
end

-- Encodes `count` whole bytes via 4-bit L1-resident nibble trees and 256-bool GETTABLEN chunks.
local function writeBoolBytesByTree(
	buf: buffer,
	o: number,
	val: { any },
	count: number,
	n0: any,
	n1: any,
	n2: any,
	n3: any,
	scratch: { any }
)
	if count >= 32 then
		writeBool256(buf, o, val, n0, n1, n2, n3)
		o += 32
		local rem = count - 32
		local i = 257
		while rem >= 32 do
			tableMove(val, i, i + 255, 1, scratch)
			writeBool256(buf, o, scratch, n0, n1, n2, n3)
			o += 32
			i += 256
			rem -= 32
		end
		if rem > 0 then
			tableMove(val, i, i + rem * 8 - 1, 1, scratch)
			writeBoolSmall(buf, o, scratch, rem, n0, n1, n2, n3)
		end
	elseif count > 0 then
		writeBoolSmall(buf, o, val, count, n0, n1, n2, n3)
	end
end

local function writeBoolBytesBranching(buf: buffer, o: number, val: { any }, count: number)
	local idx = 1
	for _ = 1, count do
		local b0 = val[idx]
		local b1 = val[idx + 1]
		local b2 = val[idx + 2]
		local b3 = val[idx + 3]
		local b4 = val[idx + 4]
		local b5 = val[idx + 5]
		local b6 = val[idx + 6]
		local b7 = val[idx + 7]
		local byte = 0
		if b0 == true then byte += 1 elseif b0 ~= false then failBool(b0) end
		if b1 == true then byte += 2 elseif b1 ~= false then failBool(b1) end
		if b2 == true then byte += 4 elseif b2 ~= false then failBool(b2) end
		if b3 == true then byte += 8 elseif b3 ~= false then failBool(b3) end
		if b4 == true then byte += 16 elseif b4 ~= false then failBool(b4) end
		if b5 == true then byte += 32 elseif b5 ~= false then failBool(b5) end
		if b6 == true then byte += 64 elseif b6 ~= false then failBool(b6) end
		if b7 == true then byte += 128 elseif b7 ~= false then failBool(b7) end
		writeu8(buf, o, byte)
		o += 1
		idx += 8
	end
end

local function compileBoolArray(maxArrayLen: number, useRows: boolean, useTree: boolean)
	local t12: { boolean }? = nil
	local n0, n1, n2, n3: any = nil, nil, nil, nil
	local scratch: { any } = nil :: any

	local function encodeTree(buf: buffer, off: number, val: any): number
		if type(val) ~= "table" then
			error(`Celer: expected table for array, got {typeof(val)}`)
		end
		local n = #val
		if n > maxArrayLen then
			error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
		end
		writeu16(buf, off, n)
		local o = off + 2
		local fullBytes = rshift(n, 3)
		if fullBytes > 0 then
			if n0 == nil then
				n0, n1, n2, n3, scratch = getBoolNibs()
			end
			if fullBytes > 32 and o + fullBytes > buffer.len(buf) then
				-- A write can run out of room before it validates the rest of the
				-- copied chunk. Drop those references before the queue retries.
				local ok, problem = pcall(writeBoolBytesByTree, buf, o, val, fullBytes, n0, n1, n2, n3, scratch)
				if not ok then
					tableClear(scratch)
					error(problem, 0)
				end
			else
				writeBoolBytesByTree(buf, o, val, fullBytes, n0, n1, n2, n3, scratch)
			end
			o += fullBytes
		end
		local idx = fullBytes * 8 + 1
		local rem = n - idx + 1
		if rem > 0 then
			local byte = 0
			local bit = 1
			for i = idx, n do
				local v = val[i]
				if v == true then
					byte += bit
				elseif v ~= false then
					failBool(v)
				end
				bit *= 2
			end
			writeu8(buf, o, byte)
			o += 1
		end
		return o
	end

	local function encodeBranch(buf: buffer, off: number, val: any): number
		if type(val) ~= "table" then
			error(`Celer: expected table for array, got {typeof(val)}`)
		end
		local n = #val
		if n > maxArrayLen then
			error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
		end
		writeu16(buf, off, n)
		local o = off + 2
		local fullBytes = rshift(n, 3)
		if fullBytes > 0 then
			writeBoolBytesBranching(buf, o, val, fullBytes)
			o += fullBytes
		end
		local idx = fullBytes * 8 + 1
		local rem = n - idx + 1
		if rem > 0 then
			local byte = 0
			local bit = 1
			for i = idx, n do
				local v = val[i]
				if v == true then
					byte += bit
				elseif v ~= false then
					failBool(v)
				end
				bit *= 2
			end
			writeu8(buf, o, byte)
			o += 1
		end
		return o
	end

	local function decodeRows(buf: buffer, off: number, limit: number): ({ boolean }, number)
		if off + 2 > limit then
			error("Celer: buffer underrun")
		end
		local count = readu16(buf, off)
		if count > maxArrayLen then
			error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
		end
		local o = off + 2
		local byteCount = rshift(count + 7, 3)
		local nextOff = o + byteCount
		if nextOff > limit then
			error("Celer: buffer underrun")
		end
		if count == 0 then
			return {}, o
		end
		local flat = t12
		if flat == nil then
			flat = getBoolFlat12()
			t12 = flat
		end
		local tm = tableMove
		local out: { boolean } = tableCreate(count)
		local dst = 1
		-- Overlapping 4 x readu32 reads 96 bits (12 bytes) per step while staying within nextOff.
		local blocks12 = if byteCount >= 13 then (byteCount - 1) // 12 else 0
		for _ = 1, blocks12 do
			local w0 = readu32(buf, o)
			local w1 = readu32(buf, o + 3)
			local w2 = readu32(buf, o + 6)
			local w3 = readu32(buf, o + 9)
			local p0 = extract(w0, 0, 12) * 12
			local p1 = extract(w0, 12, 12) * 12
			local p2 = extract(w1, 0, 12) * 12
			local p3 = extract(w1, 12, 12) * 12
			local p4 = extract(w2, 0, 12) * 12
			local p5 = extract(w2, 12, 12) * 12
			local p6 = extract(w3, 0, 12) * 12
			local p7 = extract(w3, 12, 12) * 12
			tm(flat, p0 + 1, p0 + 12, dst, out)
			tm(flat, p1 + 1, p1 + 12, dst + 12, out)
			tm(flat, p2 + 1, p2 + 12, dst + 24, out)
			tm(flat, p3 + 1, p3 + 12, dst + 36, out)
			tm(flat, p4 + 1, p4 + 12, dst + 48, out)
			tm(flat, p5 + 1, p5 + 12, dst + 60, out)
			tm(flat, p6 + 1, p6 + 12, dst + 72, out)
			tm(flat, p7 + 1, p7 + 12, dst + 84, out)
			o += 12
			dst += 96
		end
		local rem = count - dst + 1
		local blocks6 = rem // 48
		for _ = 1, blocks6 do
			local lo = readu32(buf, o)
			local hi = readu16(buf, o + 4)
			local p0 = extract(lo, 0, 12) * 12
			local p1 = extract(lo, 12, 12) * 12
			local p2 = (rshift(lo, 24) + band(hi, 15) * 256) * 12
			local p3 = rshift(hi, 4) * 12
			tm(flat, p0 + 1, p0 + 12, dst, out)
			tm(flat, p1 + 1, p1 + 12, dst + 12, out)
			tm(flat, p2 + 1, p2 + 12, dst + 24, out)
			tm(flat, p3 + 1, p3 + 12, dst + 36, out)
			o += 6
			dst += 48
		end
		rem -= blocks6 * 48
		if rem >= 24 then
			local lo = readu16(buf, o)
			local hi = readu8(buf, o + 2)
			local p0 = band(lo, 4095) * 12
			local p1 = (rshift(lo, 12) + hi * 16) * 12
			tm(flat, p0 + 1, p0 + 12, dst, out)
			tm(flat, p1 + 1, p1 + 12, dst + 12, out)
			o += 3
			dst += 24
			rem -= 24
		end
		if rem >= 12 then
			local w = readu16(buf, o)
			local p0 = band(w, 4095) * 12
			tm(flat, p0 + 1, p0 + 12, dst, out)
			dst += 12
			rem -= 12
			if rem > 0 then
				local v = if rem > 4 then (rshift(w, 12) + readu8(buf, o + 2) * 16) else rshift(w, 12)
				local p1 = v * 12
				tm(flat, p1 + 1, p1 + rem, dst, out)
			end
		elseif rem > 0 then
			local v = if rem <= 8 then readu8(buf, o) else band(readu16(buf, o), 4095)
			local p = v * 12
			tm(flat, p + 1, p + rem, dst, out)
		end
		return out, nextOff
	end

	local function decodeBtest(buf: buffer, off: number, limit: number): ({ boolean }, number)
		if off + 2 > limit then
			error("Celer: buffer underrun")
		end
		local count = readu16(buf, off)
		if count > maxArrayLen then
			error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
		end
		local o = off + 2
		local byteCount = rshift(count + 7, 3)
		local nextOff = o + byteCount
		if nextOff > limit then
			error("Celer: buffer underrun")
		end
		local out: { boolean } = tableCreate(count)
		local fullWords = rshift(count, 5)
		local dst = 1
		for _ = 1, fullWords do
			local w = readu32(buf, o)
			out[dst] = btest(w, 1)
			out[dst + 1] = btest(w, 2)
			out[dst + 2] = btest(w, 4)
			out[dst + 3] = btest(w, 8)
			out[dst + 4] = btest(w, 16)
			out[dst + 5] = btest(w, 32)
			out[dst + 6] = btest(w, 64)
			out[dst + 7] = btest(w, 128)
			out[dst + 8] = btest(w, 256)
			out[dst + 9] = btest(w, 512)
			out[dst + 10] = btest(w, 1024)
			out[dst + 11] = btest(w, 2048)
			out[dst + 12] = btest(w, 4096)
			out[dst + 13] = btest(w, 8192)
			out[dst + 14] = btest(w, 16384)
			out[dst + 15] = btest(w, 32768)
			out[dst + 16] = btest(w, 65536)
			out[dst + 17] = btest(w, 131072)
			out[dst + 18] = btest(w, 262144)
			out[dst + 19] = btest(w, 524288)
			out[dst + 20] = btest(w, 1048576)
			out[dst + 21] = btest(w, 2097152)
			out[dst + 22] = btest(w, 4194304)
			out[dst + 23] = btest(w, 8388608)
			out[dst + 24] = btest(w, 16777216)
			out[dst + 25] = btest(w, 33554432)
			out[dst + 26] = btest(w, 67108864)
			out[dst + 27] = btest(w, 134217728)
			out[dst + 28] = btest(w, 268435456)
			out[dst + 29] = btest(w, 536870912)
			out[dst + 30] = btest(w, 1073741824)
			out[dst + 31] = btest(w, 2147483648)
			o += 4
			dst += 32
		end
		local fullBytes = rshift(count - dst + 1, 3)
		for _ = 1, fullBytes do
			local b = readu8(buf, o)
			out[dst] = btest(b, 1)
			out[dst + 1] = btest(b, 2)
			out[dst + 2] = btest(b, 4)
			out[dst + 3] = btest(b, 8)
			out[dst + 4] = btest(b, 16)
			out[dst + 5] = btest(b, 32)
			out[dst + 6] = btest(b, 64)
			out[dst + 7] = btest(b, 128)
			o += 1
			dst += 8
		end
		local rem = count - dst + 1
		if rem > 0 then
			local b = readu8(buf, o)
			local mask = 1
			for _ = 1, rem do
				out[dst] = btest(b, mask)
				dst += 1
				mask *= 2
			end
		end
		return out, nextOff
	end

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = false,
		sizeFn = function(val: any): (number?, boolean?)
			if type(val) == "table" then
				local n = #val
				if n <= maxArrayLen then
					return 2 + rshift(n + 7, 3), getmetatable(val) == nil
				end
			end
			return nil, nil
		end,
		encode = if useTree then encodeTree else encodeBranch,
		decode = if useRows then decodeRows else decodeBtest,
	}
end

-- Writes val[i..j] as "s1" strings at `o` and returns the end. Chunks after i = 1
-- copy to index 1 so table.unpack stays on its raw array copy path.
local function writePackedStrings(buf: buffer, o: number, val: { any }, i: number, j: number): number
	local count = j - i + 1
	local first = if count > PACK_CHUNK then PACK_CHUNK else count
	local format = getFmtS1(PACK_CHUNK)
	if i == 1 then
		local p0 = stringPack(if first == PACK_CHUNK then format else getFmtS1(first), tableUnpack(val, 1, first))
		local plen0 = #p0
		writestring(buf, o, p0, plen0)
		o += plen0
		i += first
	end
	if i <= j then
		local scratch = STR_SCRATCH
		if scratch == nil then
			scratch = tableCreate(PACK_CHUNK)
			STR_SCRATCH = scratch
		end
		while i + PACK_CHUNK - 1 <= j do
			tableMove(val, i, i + PACK_CHUNK - 1, 1, scratch :: { any })
			local packed = stringPack(format, tableUnpack(scratch :: { any }, 1, PACK_CHUNK))
			local plen = #packed
			writestring(buf, o, packed, plen)
			o += plen
			i += PACK_CHUNK
		end
		if i <= j then
			local rem = j - i + 1
			tableMove(val, i, j, 1, scratch :: { any })
			local packed = stringPack(getFmtS1(rem), tableUnpack(scratch :: { any }, 1, rem))
			local plen = #packed
			writestring(buf, o, packed, plen)
			o += plen
		end
	end
	return o
end

local function compileStringArray(
	maxArrayLen: number,
	maxStrLen: number,
	strCodec: any,
	useStringEncode: boolean,
	useStringDecode: boolean
)
	local strEnc = strCodec.encode
	local strDec = strCodec.decode
	local prevCount = 0
	local prevFmt = ""
	local shortCap = if maxStrLen < 255 then maxStrLen else 255

	local function writeUsualStringLoop(buf: buffer, o: number, val: { any }, n: number): number
		writeu8(buf, o, 0)
		o += 1
		local i = 1
		while i <= n do
			local j = i + STR_SLICE - 1
			if j > n then
				j = n
			end
			local lenOff = o
			o += 4
			local sliceStart = o
			for k = i, j do
				local s = val[k]
				local slen = #s
				if slen > shortCap then
					error("unusual")
				end
				writeu8(buf, o, slen)
				writestring(buf, o + 1, s, slen)
				o += 1 + slen
			end
			writeu32(buf, lenOff, o - sliceStart)
			i = j + 1
		end
		return o
	end

	local function encode(buf: buffer, off: number, val: any, instances: { any }): number
		if type(val) ~= "table" then
			error(`Celer: expected table for array, got {typeof(val)}`)
		end
		local n = #val
		if n > maxArrayLen then
			error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
		end
		writeu16(buf, off, n)
		local o = off + 2
		if n == 0 then
			return o
		end
		if useStringEncode and maxStrLen >= 255 and n <= STR_SLICE then
			-- No type pass, on purpose: string.pack sends a number as its digits,
			-- which is the value meant, and checking costs ~6 us per 300 strings.
			-- Anything it cannot convert fails and is reported by the paths below.
			local okPack, result = pcall(writePackedStrings, buf, o + 5, val, 1, n)
			if okPack then
				writeu8(buf, o, 0)
				writeu32(buf, o + 1, result - o - 5)
				return result
			end
			if STR_SCRATCH ~= nil then
				tableClear(STR_SCRATCH)
			end
			-- The queue grows its buffer on this error, so it has to get out.
			if type(result) == "string" and stringFind(result, "buffer access out of bounds", 1, true) ~= nil then
				error(result, 0)
			end
		end
		if not useStringEncode then
			if getmetatable(val) == nil then
				local okLoop, resLoop = pcall(writeUsualStringLoop, buf, o, val, n)
				if okLoop then
					return resLoop
				end
				if type(resLoop) == "string" and stringFind(resLoop, "buffer access out of bounds", 1, true) ~= nil then
					error(resLoop, 0)
				end
			end
			-- Single-pass mode=0 checked writer; falls back to mode=1 if any string > shortCap.
			local modeOff = o
			writeu8(buf, modeOff, 0)
			o += 1
			local i = 1
			while i <= n do
				local j = i + STR_SLICE - 1
				if j > n then
					j = n
				end
				local lenOff = o
				o += 4
				local sliceStart = o
				for k = i, j do
					local s = val[k]
					if type(s) ~= "string" then
						error(`Celer: expected string in string array, got {typeof(s)}`)
					end
					local slen = #s
					if slen > maxStrLen then
						error(`Celer: string length {slen} exceeds limit {maxStrLen}`)
					end
					if slen > shortCap then
						-- Fallback to mode=1 for long strings.
						writeu8(buf, modeOff, 1)
						local mo = modeOff + 1
						for m = 1, n do
							mo = strEnc(buf, mo, val[m], instances)
						end
						return mo
					end
					writeu8(buf, o, slen)
					if slen > 0 then
						writestring(buf, o + 1, s, slen)
					end
					o += 1 + slen
				end
				writeu32(buf, lenOff, o - sliceStart)
				i = j + 1
			end
			return o
		end
		local allShort = true
		for i = 1, n do
			local s = val[i]
			if type(s) ~= "string" then
				error(`Celer: expected string in string array, got {typeof(s)}`)
			end
			local slen = #s
			if slen > maxStrLen then
				error(`Celer: string length {slen} exceeds limit {maxStrLen}`)
			end
			if slen > shortCap then
				allShort = false
			end
		end

		if allShort then
			writeu8(buf, o, 0)
			o += 1
			local i = 1
			while i <= n do
				local j = i + STR_SLICE - 1
				if j > n then
					j = n
				end
				local start = o + 4
				local last = writePackedStrings(buf, start, val, i, j)
				writeu32(buf, o, last - start)
				o = last
				i = j + 1
			end
			return o
		end

		writeu8(buf, o, 1)
		o += 1
		for i = 1, n do
			o = strEnc(buf, o, val[i], instances)
		end
		return o
	end

	local function decode(buf: buffer, off: number, limit: number, instances: { any }?): ({ string }, number)
		if off + 2 > limit then
			error("Celer: buffer underrun")
		end
		local count = readu16(buf, off)
		if count > maxArrayLen then
			error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
		end
		local o = off + 2
		if count == 0 then
			return {}, o
		end
		if o + 1 > limit then
			error("Celer: buffer underrun")
		end
		local mode = readu8(buf, o)
		o += 1
		if mode == 0 then
			if o + count > limit then
				error("Celer: buffer underrun")
			end
			if useStringDecode and count <= STR_SLICE then
				if o + 4 > limit then
					error("Celer: buffer underrun")
				end
				local sliceByteLen = readu32(buf, o)
				o += 4
				if sliceByteLen > limit - o or sliceByteLen < count or sliceByteLen > count * 256 then
					error("Celer: invalid string slice length")
				end
				local raw = readstring(buf, o, sliceByteLen)
				o += sliceByteLen
				local fmt: string
				if count == prevCount then
					fmt = prevFmt
				else
					fmt = getFmtS1(count)
					prevCount = count
					prevFmt = fmt
				end
				local out = { stringUnpack(fmt, raw) }
				if out[count + 1] ~= sliceByteLen + 1 then
					error("Celer: corrupt string slice")
				end
				out[count + 1] = nil
				-- "s1" cannot exceed 255 bytes, so only a lower limit needs a pass.
				if maxStrLen < 255 then
					for k = 1, count do
						if #out[k] > maxStrLen then
							error("Celer: decoded string exceeds limit")
						end
					end
				end
				return out, o
			end
			local out = tableCreate(count)
			local idx = 1
			while idx <= count do
				local sliceLen = count - idx + 1
				if sliceLen > STR_SLICE then
					sliceLen = STR_SLICE
				end
				if o + 4 > limit then
					error("Celer: buffer underrun")
				end
				local sliceByteLen = readu32(buf, o)
				o += 4
				if sliceByteLen > limit - o or sliceByteLen < sliceLen or sliceByteLen > sliceLen * 256 then
					error("Celer: invalid string slice length")
				end
				if useStringDecode then
					local raw = readstring(buf, o, sliceByteLen)
					o += sliceByteLen
					local tmp = { stringUnpack(getFmtS1(sliceLen), raw) }
					if tmp[sliceLen + 1] ~= sliceByteLen + 1 then
						error("Celer: corrupt string slice")
					end
					if maxStrLen < 255 then
						for k = 1, sliceLen do
							if #tmp[k] > maxStrLen then
								error("Celer: decoded string exceeds limit")
							end
						end
					end
					tableMove(tmp, 1, sliceLen, idx, out)
					idx += sliceLen
				else
					local sliceEnd = o + sliceByteLen
					for _ = 1, sliceLen do
						if o + 1 > sliceEnd then
							error("Celer: corrupt string slice")
						end
						local slen = readu8(buf, o)
						if slen > maxStrLen then
							error("Celer: decoded string exceeds limit")
						end
						local nextS = o + 1 + slen
						if nextS > sliceEnd then
							error("Celer: corrupt string slice")
						end
						out[idx] = if slen > 0 then readstring(buf, o + 1, slen) else ""
						o = nextS
						idx += 1
					end
					if o ~= sliceEnd then
						error("Celer: corrupt string slice")
					end
				end
			end
			return out, o
		elseif mode == 1 then
			if o + count > limit then
				error("Celer: buffer underrun")
			end
			local out = tableCreate(count)
			for i = 1, count do
				local s
				s, o = strDec(buf, o, limit, instances)
				out[i] = s
			end
			return out, o
		end
		error(`Celer: invalid string array mode {mode}`)
	end

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = false,
		encode = encode,
		decode = decode,
	}
end

local function compileVector3Array(maxArrayLen: number, useVecBuiltin: boolean, useIpairsEncode: boolean?)
	local vZero: any = if type(Vector3) ~= "nil" then Vector3.new(0, 0, 0) else nil
	local isNativeVec = type(vZero) == "vector" and type(vector) == "table" and type((vector :: any).magnitude) == "function"
	local plainSafe = useVecBuiltin or not useIpairsEncode or isNativeVec

	local function sizeFn(val: any): (number?, boolean?)
		if type(val) == "table" then
			local n = #val
			if n <= maxArrayLen then
				return 2 + n * 12, plainSafe and getmetatable(val) == nil
			end
		end
		return nil, false
	end

	if useVecBuiltin then
		-- Named without a cast: the compiler makes a fastcall only of a plain
		-- `buffer.x`, and these loops are little else (Studio 0.751: encode -50%,
		-- decode -30%).
		local writevec = buffer.writevectorf32x3
		local readvec = buffer.readvectorf32x3

		-- The builtin refuses anything but a vector, so nothing is checked here.
		local function writeUsualVec3(buf: buffer, off: number, val: { any }, n: number): number
			writeu16(buf, off, n)
			local o = off + 2
			for i = 1, n do
				writevec(buf, o, val[i])
				o += 12
			end
			return o
		end

		return {
			fixedSize = nil,
			minSize = 2,
			hasInstance = false,
			sizeFn = sizeFn,
			encode = function(buf: buffer, off: number, val: any): number
				if type(val) ~= "table" then
					error(`Celer: expected table for array, got {typeof(val)}`)
				end
				local n = #val
				if n > maxArrayLen then
					error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
				end
				local ok, res = pcall(writeUsualVec3, buf, off, val, n)
				if ok then
					return res
				end
				-- Name the element at fault; anything else (no room left, an error
				-- from a metamethod) goes on as it was.
				for i = 1, n do
					local v = val[i]
					if type(v) ~= "vector" then
						error(`Celer: expected Vector3 in array, got {typeof(v)}`)
					end
				end
				error(res, 0)
			end,
			decode = function(buf: buffer, off: number, limit: number): ({ Vector3 }, number)
				if off + 2 > limit then
					error("Celer: buffer underrun")
				end
				local count = readu16(buf, off)
				if count > maxArrayLen then
					error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
				end
				local o = off + 2
				local nextOff = o + count * 12
				if nextOff > limit then
					error("Celer: buffer underrun")
				end
				local out = tableCreate(count)
				local n4 = count - (count % 4)
				for i = 1, n4, 4 do
					out[i] = readvec(buf, o)
					out[i + 1] = readvec(buf, o + 12)
					out[i + 2] = readvec(buf, o + 24)
					out[i + 3] = readvec(buf, o + 36)
					o += 48
				end
				for i = n4 + 1, count do
					out[i] = readvec(buf, o)
					o += 12
				end
				return out, o
			end,
		}
	end

	local function writeSlowVec(buf: buffer, o: number, v: any)
		if typeof(v) ~= "Vector3" then
			error(`Celer: expected Vector3 in array, got {typeof(v)}`)
		end
		writef32(buf, o, v.X)
		writef32(buf, o + 4, v.Y)
		writef32(buf, o + 8, v.Z)
	end

	local function encodeChecked(buf: buffer, off: number, val: any): number
		if type(val) ~= "table" then
			error(`Celer: expected table for array, got {typeof(val)}`)
		end
		local n = #val
		if n > maxArrayLen then
			error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
		end
		writeu16(buf, off, n)
		local o = off + 2
		local n4 = n - (n % 4)
		for i = 1, n4, 4 do
			local v1: vector = val[i]
			local v2: vector = val[i + 1]
			local v3: vector = val[i + 2]
			local v4: vector = val[i + 3]
			if type(v1) == "vector" and type(v2) == "vector" and type(v3) == "vector" and type(v4) == "vector" then
				writef32(buf, o, v1.X)
				writef32(buf, o + 4, v1.Y)
				writef32(buf, o + 8, v1.Z)
				writef32(buf, o + 12, v2.X)
				writef32(buf, o + 16, v2.Y)
				writef32(buf, o + 20, v2.Z)
				writef32(buf, o + 24, v3.X)
				writef32(buf, o + 28, v3.Y)
				writef32(buf, o + 32, v3.Z)
				writef32(buf, o + 36, v4.X)
				writef32(buf, o + 40, v4.Y)
				writef32(buf, o + 44, v4.Z)
			else
				writeSlowVec(buf, o, v1)
				writeSlowVec(buf, o + 12, v2)
				writeSlowVec(buf, o + 24, v3)
				writeSlowVec(buf, o + 36, v4)
			end
			o += 48
		end
		for i = n4 + 1, n do
			local v: vector = val[i]
			if type(v) == "vector" then
				writef32(buf, o, v.X)
				writef32(buf, o + 4, v.Y)
				writef32(buf, o + 8, v.Z)
			else
				writeSlowVec(buf, o, v)
			end
			o += 12
		end
		return o
	end

	local encodeFn: (buffer, number, any) -> number
	if useIpairsEncode then
		-- Speculative ipairs loop verified faster in Studio's interpreter; validate each element
		-- on native vector via vector.magnitude (Luau fastcall, un-spoofable by metatables) or via
		-- Vector3.__add on userdata Vector3, and fall back to encodeChecked on any mismatch.
		local writeUsualVec3: (buffer, number, { any }, number) -> number
		if isNativeVec then
			local magnitude = vector.magnitude
			writeUsualVec3 = function(buf: buffer, off: number, val: { any }, n: number): number
				writeu16(buf, off, n)
				local o = off + 2
				local expectedEnd = o + n * 12
				for _, v in ipairs(val) do
					local _ = magnitude(v)
					writef32(buf, o, v.X)
					writef32(buf, o + 4, v.Y)
					writef32(buf, o + 8, v.Z)
					o += 12
				end
				if o ~= expectedEnd then
					error("unusual")
				end
				return o
			end
		else
			writeUsualVec3 = function(buf: buffer, off: number, val: { any }, n: number): number
				writeu16(buf, off, n)
				local o = off + 2
				local expectedEnd = o + n * 12
				local acc = vZero
				for _, v in ipairs(val) do
					acc += v
					writef32(buf, o, v.X)
					writef32(buf, o + 4, v.Y)
					writef32(buf, o + 8, v.Z)
					o += 12
				end
				if o ~= expectedEnd or typeof(acc) ~= "Vector3" then
					error("unusual")
				end
				return o
			end
		end
		encodeFn = function(buf: buffer, off: number, val: any): number
			if type(val) ~= "table" then
				error(`Celer: expected table for array, got {typeof(val)}`)
			end
			local n = #val
			if n > maxArrayLen then
				error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
			end
			local ok, res = pcall(writeUsualVec3, buf, off, val, n)
			if ok then
				return res
			end
			if type(res) == "string" and stringFind(res, "buffer access out of bounds", 1, true) ~= nil then
				error(res, 0)
			end
			return encodeChecked(buf, off, val)
		end
	else
		encodeFn = encodeChecked
	end

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = false,
		sizeFn = sizeFn,
		encode = encodeFn,
		decode = function(buf: buffer, off: number, limit: number): ({ Vector3 }, number)
			if off + 2 > limit then
				error("Celer: buffer underrun")
			end
			local count = readu16(buf, off)
			if count > maxArrayLen then
				error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
			end
			local o = off + 2
			local nextOff = o + count * 12
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local out = tableCreate(count)
			local n4 = count - (count % 4)
			for i = 1, n4, 4 do
				out[i] = Vector3.new(readf32(buf, o), readf32(buf, o + 4), readf32(buf, o + 8))
				out[i + 1] = Vector3.new(readf32(buf, o + 12), readf32(buf, o + 16), readf32(buf, o + 20))
				out[i + 2] = Vector3.new(readf32(buf, o + 24), readf32(buf, o + 28), readf32(buf, o + 32))
				out[i + 3] = Vector3.new(readf32(buf, o + 36), readf32(buf, o + 40), readf32(buf, o + 44))
				o += 48
			end
			for i = n4 + 1, count do
				out[i] = Vector3.new(readf32(buf, o), readf32(buf, o + 4), readf32(buf, o + 8))
				o += 12
			end
			return out, o
		end,
	}
end

local FMT_S1B_8 = stringRep("s1B", 8)
local FMT_S1B_16 = stringRep("s1B", 16)
local FMT_S1B_32 = stringRep("s1B", 32)

local function compileStringU8Map(
	maxMapLen: number,
	maxStrLen: number,
	strCodec: any,
	u8Codec: any,
	useStringEncode: boolean,
	useStringDecode: boolean
)
	local strEnc = strCodec.encode
	local strDec = strCodec.decode
	local u8Enc = u8Codec.encode
	local u8Dec = u8Codec.decode
	local scratch: { any } = if useStringEncode then tableCreate(DICT_PAIR_SLICE * 2) else nil :: any

	local shortCap = if maxStrLen < 255 then maxStrLen else 255

	-- The usual case without per-pair type checks: `#` refuses a key that is not a
	-- string or table (and writestring a table), the comparisons a value that is
	-- not a number. Anything unusual raises and `encode` redoes the map checked.
	local function writeUsualMap(buf: buffer, off: number, val: { [any]: any }): number
		-- Locals, so the loop does not read upvalues for every pair.
		local ws, wu8, cap = writestring, writeu8, shortCap
		local o = off + 7
		local count = 0
		for k, v in val do
			local klen = #k
			if klen > cap or not (v >= 0 and v <= 255) then
				error("unusual")
			end
			wu8(buf, o, klen)
			-- One cursor through the pair: length byte, key bytes, value byte.
			-- An empty key writes nothing.
			local p = o + 1
			ws(buf, p, k)
			p += klen
			wu8(buf, p, v)
			o = p + 1
			count += 1
		end
		if count > maxMapLen then
			error("unusual")
		end
		writeu16(buf, off, count)
		if count == 0 then
			return off + 2
		end
		writeu8(buf, off + 2, 0)
		writeu32(buf, off + 3, o - off - 7)
		return o
	end

	local function encode(buf: buffer, off: number, val: any, instances: { any }): number
		if type(val) ~= "table" then
			error(`Celer: expected table for map, got {typeof(val)}`)
		end
		if not useStringEncode then
			local ok, last = pcall(writeUsualMap, buf, off, val)
			if ok then
				return last
			end
			if type(last) == "string" and stringFind(last, "buffer access out of bounds", 1, true) ~= nil then
				error(last, 0)
			end
		end
		local count = 0
		local o = off + 7
		local longKey = false

		if useStringEncode then
			local p = 0
			for k, v in val do
				count += 1
				if count > maxMapLen then
					error(`Celer: map length {count} exceeds limit {maxMapLen}`)
				end
				if type(k) ~= "string" then
					error(`Celer: expected string key in map, got {typeof(k)}`)
				end
				local klen = #k
				if klen > maxStrLen then
					error(`Celer: string key length {klen} exceeds limit {maxStrLen}`)
				end
				if klen > shortCap then
					longKey = true
					break
				end
				if not (type(v) == "number" and v >= 0 and v <= 255) then
					v = slowClampU8(v)
				end
				p += 1
				scratch[p * 2 - 1] = k
				scratch[p * 2] = v
				if p == DICT_PAIR_SLICE then
					local packed = stringPack(getFmtS1B(p), tableUnpack(scratch, 1, p * 2))
					local plen = #packed
					writestring(buf, o, packed, plen)
					o += plen
					p = 0
				end
			end
			if not longKey and p > 0 then
				local packed = stringPack(getFmtS1B(p), tableUnpack(scratch, 1, p * 2))
				local plen = #packed
				writestring(buf, o, packed, plen)
				o += plen
			end
			tableClear(scratch)
		else
			for k, v in val do
				count += 1
				if count > maxMapLen then
					error(`Celer: map length {count} exceeds limit {maxMapLen}`)
				end
				if type(k) ~= "string" then
					error(`Celer: expected string key in map, got {typeof(k)}`)
				end
				local klen = #k
				if klen > maxStrLen then
					error(`Celer: string key length {klen} exceeds limit {maxStrLen}`)
				end
				if klen > shortCap then
					longKey = true
					break
				end
				if not (type(v) == "number" and v >= 0 and v <= 255) then
					v = slowClampU8(v)
				end
				writeu8(buf, o, klen)
				if klen > 0 then
					writestring(buf, o + 1, k, klen)
				end
				writeu8(buf, o + 1 + klen, v)
				o += 2 + klen
			end
		end

		if longKey then
			local total = 0
			local mo = off + 3
			for k, v in val do
				total += 1
				if total > maxMapLen then
					error(`Celer: map length {total} exceeds limit {maxMapLen}`)
				end
				mo = strEnc(buf, mo, k, instances)
				mo = u8Enc(buf, mo, v, instances)
			end
			writeu16(buf, off, total)
			writeu8(buf, off + 2, 1)
			return mo
		end

		if count == 0 then
			writeu16(buf, off, 0)
			return off + 2
		end
		writeu16(buf, off, count)
		writeu8(buf, off + 2, 0)
		writeu32(buf, off + 3, o - off - 7)
		return o
	end

	-- "s1" keys cannot exceed 255 bytes; a lower limit needs the checked loop.
	local unpackDecode = useStringDecode and maxStrLen >= 255

	-- Reads `count` pairs of one slice into `out` and returns the offset after
	-- them. The length byte is at most 255, so a limit of 255 or more never
	-- needs the key length checked; only a lower one uses the checked loop.
	local function readSlicePairsChecked(buf: buffer, off: number, count: number, sliceEnd: number, out: { [string]: number }): number
		local o = off
		for _ = 1, count do
			if o + 2 > sliceEnd then
				error("Celer: corrupt map slice")
			end
			local klen = readu8(buf, o)
			if klen > maxStrLen then
				error("Celer: decoded map key exceeds limit")
			end
			local valOff = o + 1 + klen
			if valOff + 1 > sliceEnd then
				error("Celer: corrupt map slice")
			end
			local k: string = if klen > 0 then readstring(buf, o + 1, klen) else ""
			out[k] = readu8(buf, valOff)
			o = valOff + 1
		end
		return o
	end

	local function readSlicePairs(buf: buffer, off: number, count: number, sliceEnd: number, out: { [string]: number }): number
		local o = off
		for _ = 1, count do
			if o + 2 > sliceEnd then
				error("Celer: corrupt map slice")
			end
			local klen = readu8(buf, o)
			local valOff = o + 1 + klen
			if valOff + 1 > sliceEnd then
				error("Celer: corrupt map slice")
			end
			local k: string = if klen > 0 then readstring(buf, o + 1, klen) else ""
			out[k] = readu8(buf, valOff)
			o = valOff + 1
		end
		return o
	end

	local readPairs = if maxStrLen < 255 then readSlicePairsChecked else readSlicePairs

	local function decode(buf: buffer, off: number, limit: number, instances: { any }?): ({ [string]: number }, number)
		if off + 2 > limit then
			error("Celer: buffer underrun")
		end
		local count = readu16(buf, off)
		if count > maxMapLen then
			error(`Celer: decoded map length {count} exceeds limit {maxMapLen}`)
		end
		local o = off + 2
		if count == 0 then
			return {}, o
		end
		if o + 1 > limit then
			error("Celer: buffer underrun")
		end
		local mode = readu8(buf, o)
		o += 1
		if o + count * 2 > limit then
			error("Celer: buffer underrun")
		end
		if mode == 0 then
			if o + 4 > limit then
				error("Celer: buffer underrun")
			end
			local byteLen = readu32(buf, o)
			o += 4
			if byteLen > limit - o or byteLen < count * 2 or byteLen > count * 257 then
				error("Celer: invalid map slice length")
			end
			local out: { [string]: number } = newStringMap(count)
			if unpackDecode then
				local raw = readstring(buf, o, byteLen)
				o += byteLen
				local pos = 1
				for _ = 1, count // 32 do
					local k1, v1, k2, v2, k3, v3, k4, v4, k5, v5, k6, v6, k7, v7, k8, v8,
						k9, v9, k10, v10, k11, v11, k12, v12, k13, v13, k14, v14, k15, v15, k16, v16,
						k17, v17, k18, v18, k19, v19, k20, v20, k21, v21, k22, v22, k23, v23, k24, v24,
						k25, v25, k26, v26, k27, v27, k28, v28, k29, v29, k30, v30, k31, v31, k32, v32, nextPos =
						stringUnpack(FMT_S1B_32, raw, pos)
					out[k1] = v1; out[k2] = v2; out[k3] = v3; out[k4] = v4
					out[k5] = v5; out[k6] = v6; out[k7] = v7; out[k8] = v8
					out[k9] = v9; out[k10] = v10; out[k11] = v11; out[k12] = v12
					out[k13] = v13; out[k14] = v14; out[k15] = v15; out[k16] = v16
					out[k17] = v17; out[k18] = v18; out[k19] = v19; out[k20] = v20
					out[k21] = v21; out[k22] = v22; out[k23] = v23; out[k24] = v24
					out[k25] = v25; out[k26] = v26; out[k27] = v27; out[k28] = v28
					out[k29] = v29; out[k30] = v30; out[k31] = v31; out[k32] = v32
					pos = nextPos
				end
				local rest = count % 32
				if rest >= 16 then
					local k1, v1, k2, v2, k3, v3, k4, v4, k5, v5, k6, v6, k7, v7, k8, v8,
						k9, v9, k10, v10, k11, v11, k12, v12, k13, v13, k14, v14, k15, v15, k16, v16, nextPos =
						stringUnpack(FMT_S1B_16, raw, pos)
					out[k1] = v1; out[k2] = v2; out[k3] = v3; out[k4] = v4
					out[k5] = v5; out[k6] = v6; out[k7] = v7; out[k8] = v8
					out[k9] = v9; out[k10] = v10; out[k11] = v11; out[k12] = v12
					out[k13] = v13; out[k14] = v14; out[k15] = v15; out[k16] = v16
					pos = nextPos
					rest -= 16
				end
				if rest >= 8 then
					local k1, v1, k2, v2, k3, v3, k4, v4, k5, v5, k6, v6, k7, v7, k8, v8, nextPos =
						stringUnpack(FMT_S1B_8, raw, pos)
					out[k1] = v1; out[k2] = v2; out[k3] = v3; out[k4] = v4
					out[k5] = v5; out[k6] = v6; out[k7] = v7; out[k8] = v8
					pos = nextPos
					rest -= 8
				end
				if rest > 0 then
					local tmp = { stringUnpack(getFmtS1B(rest), raw, pos) }
					for p = 1, rest do
						out[tmp[p * 2 - 1]] = tmp[p * 2]
					end
					pos = tmp[rest * 2 + 1]
				end
				if pos ~= byteLen + 1 then
					error("Celer: corrupt map slice")
				end
			else
				local sliceEnd = o + byteLen
				o = readPairs(buf, o, count, sliceEnd, out)
				if o ~= sliceEnd then
					error("Celer: corrupt map slice")
				end
			end
			return out, o
		elseif mode == 1 then
			local out: { [string]: number } = newStringMap(count)
			for _ = 1, count do
				local k, v
				k, o = strDec(buf, o, limit, instances)
				v, o = u8Dec(buf, o, limit, instances)
				out[k] = v
			end
			return out, o
		end
		error(`Celer: invalid map mode {mode}`)
	end

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = false,
		encode = encode,
		decode = decode,
	}
end

local function wrapMinArrayLen(codec: any, minLen: number): any
	if minLen <= 0 then
		return codec
	end
	local enc = codec.encode
	local dec = codec.decode
	return {
		fixedSize = codec.fixedSize,
		minSize = codec.minSize,
		hasInstance = codec.hasInstance,
		encode = function(buf: buffer, off: number, val: any, instances: { any }): number
			if type(val) ~= "table" then
				error(`Celer: expected table for array, got {typeof(val)}`)
			end
			if #val < minLen then
				error(`Celer: array length {#val} is below minimum {minLen}`)
			end
			return enc(buf, off, val, instances)
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ any }, number)
			if off + 2 <= limit then
				local count = readu16(buf, off)
				if count < minLen then
					error(`Celer: decoded array length {count} is below minimum {minLen}`)
				end
			end
			return dec(buf, off, limit, instances)
		end,
	}
end

function Collections.compileArray(
	elemCodec: any,
	config: any,
	hints: any,
	structsMod: any,
	maxLenOverride: number?,
	minLenOverride: number?
)
	local maxArrayLen = math.min(maxLenOverride or config.MaxArrayLength, 65535)
	local minArrayLen = minLenOverride or 0
	local primKind = elemCodec.primKind

	if primKind == "u8" then
		local encodeMode: string = hints.u8EncodeMode
			or (if hints.useStringForU8Array == true then "char" else "loop")
		local useU8Dec = if hints.useStringForU8Decode ~= nil
			then hints.useStringForU8Decode == true
			else hints.useStringForU8Array == true
		return wrapMinArrayLen(compileU8Array(maxArrayLen, encodeMode, useU8Dec, hints.u8TakesText == true), minArrayLen)
	elseif primKind == "bool" then
		return wrapMinArrayLen(compileBoolArray(maxArrayLen, hints.useRowsForBoolDecode == true, hints.useTreeForBoolEncode == true), minArrayLen)
	elseif primKind == "str" then
		local strMax = elemCodec.maxStrLen or config.MaxStringLength
		local useStrArrEnc = if hints.useStringForStringArrayEncode ~= nil
			then hints.useStringForStringArrayEncode == true
			else hints.useStringForStringArray == true
		local useStrArrDec = if hints.useStringForStringArrayDecode ~= nil
			then hints.useStringForStringArrayDecode == true
			else hints.useStringForStringArray == true
		return wrapMinArrayLen(
			compileStringArray(maxArrayLen, strMax, elemCodec, useStrArrEnc, useStrArrDec),
			minArrayLen
		)
	elseif primKind == "v3" then
		return wrapMinArrayLen(
			compileVector3Array(maxArrayLen, hints.hasVector3Builtin == true, hints.useIpairsForVec3Encode == true),
			minArrayLen
		)
	elseif elemCodec.isAllU8 and structsMod ~= nil then
		return wrapMinArrayLen(structsMod.compileU8StructArray(elemCodec, config, hints, maxArrayLen), minArrayLen)
	end

	local enc = elemCodec.encode
	local dec = elemCodec.decode
	local elemMin = elemCodec.minSize
	return wrapMinArrayLen({
		fixedSize = nil,
		minSize = 2,
		hasInstance = elemCodec.hasInstance,
		encode = function(buf: buffer, off: number, val: any, instances: { any }): number
			if type(val) ~= "table" then
				error(`Celer: expected table for array, got {typeof(val)}`)
			end
			local n = #val
			if n > maxArrayLen then
				error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
			end
			writeu16(buf, off, n)
			local o = off + 2
			for i = 1, n do
				o = enc(buf, o, val[i], instances)
			end
			return o
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ any }, number)
			if off + 2 > limit then
				error("Celer: buffer underrun")
			end
			local count = readu16(buf, off)
			if count > maxArrayLen then
				error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
			end
			local o = off + 2
			if o + count * elemMin > limit then
				error("Celer: buffer underrun")
			end
			local out = tableCreate(count)
			for i = 1, count do
				local item
				item, o = dec(buf, o, limit, instances)
				out[i] = item
			end
			return out, o
		end,
	}, minArrayLen)
end

function Collections.compileMap(keyCodec: any, valCodec: any, config: any, hints: any, maxLenOverride: number?)
	local maxMapLen = math.min(maxLenOverride or config.MaxMapLength, 65535)
	if keyCodec.primKind == "str" and valCodec.primKind == "u8" then
		local strMax = keyCodec.maxStrLen or config.MaxStringLength
		return compileStringU8Map(
			maxMapLen,
			strMax,
			keyCodec,
			valCodec,
			hints.useStringForDictEncode == true,
			hints.useStringForDictDecode == true
		)
	end

	local encK = keyCodec.encode
	local decK = keyCodec.decode
	local encV = valCodec.encode
	local decV = valCodec.decode
	local pairMin = keyCodec.minSize + valCodec.minSize
	local hasInstance = keyCodec.hasInstance or valCodec.hasInstance
	-- Number keys stay on `{}`: presizing would move them out of the array part
	-- and change the order the receiver iterates them in.
	local stringKeys = keyCodec.primKind == "str"
	local instKeys = keyCodec.primKind == "inst"

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = hasInstance,
		encode = function(buf: buffer, off: number, val: any, instances: { any }): number
			if type(val) ~= "table" then
				error(`Celer: expected table for map, got {typeof(val)}`)
			end
			local count = 0
			local o = off + 2
			for k, v in val do
				count += 1
				if count > maxMapLen then
					error(`Celer: map length {count} exceeds limit {maxMapLen}`)
				end
				o = encK(buf, o, k, instances)
				o = encV(buf, o, v, instances)
			end
			writeu16(buf, off, count)
			return o
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ [any]: any }, number)
			if off + 2 > limit then
				error("Celer: buffer underrun")
			end
			local count = readu16(buf, off)
			if count > maxMapLen then
				error(`Celer: decoded map length {count} exceeds limit {maxMapLen}`)
			end
			local o = off + 2
			if o + count * pairMin > limit then
				error("Celer: buffer underrun")
			end
			local out: { [any]: any } = if stringKeys and count > 0 then newStringMap(count) else {}
			for _ = 1, count do
				local missingInstKey = instKeys and o + 2 <= limit and readu16(buf, o) ~= 0
				local k, v
				k, o = decK(buf, o, limit, instances)
				if k == nil then
					if missingInstKey then
						_, o = decV(buf, o, limit, instances)
						continue
					end
					error("Celer: invalid nil or NaN map key")
				elseif k ~= k then
					error("Celer: invalid nil or NaN map key")
				end
				v, o = decV(buf, o, limit, instances)
				out[k] = v
			end
			return out, o
		end,
	}
end

function Collections.compileTuple(elemCodecs: { any })
	local n = #elemCodecs
	local fixedSize: number? = 0
	local minSize = 0
	local hasInstance = false
	local encoders = tableCreate(n)
	local decoders = tableCreate(n)
	for i = 1, n do
		local c = elemCodecs[i]
		encoders[i] = c.encode
		decoders[i] = c.decode
		if fixedSize ~= nil and c.fixedSize ~= nil then
			fixedSize += c.fixedSize
		else
			fixedSize = nil
		end
		minSize += c.minSize
		if c.hasInstance then
			hasInstance = true
		end
	end

	if n == 1 then
		local e1, d1 = encoders[1], decoders[1]
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			encode = function(buf: buffer, off: number, val: any, instances: { any }): number
				if type(val) ~= "table" then
					error(`Celer: expected table for tuple, got {typeof(val)}`)
				end
				return e1(buf, off, val[1], instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ any }, number)
				local v1, o1 = d1(buf, off, limit, instances)
				return { v1 }, o1
			end,
		}
	elseif n == 2 then
		local e1, e2 = encoders[1], encoders[2]
		local d1, d2 = decoders[1], decoders[2]
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			encode = function(buf: buffer, off: number, val: any, instances: { any }): number
				if type(val) ~= "table" then
					error(`Celer: expected table for tuple, got {typeof(val)}`)
				end
				local o1 = e1(buf, off, val[1], instances)
				return e2(buf, o1, val[2], instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ any }, number)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				return { v1, v2 }, o2
			end,
		}
	elseif n == 3 then
		local e1, e2, e3 = encoders[1], encoders[2], encoders[3]
		local d1, d2, d3 = decoders[1], decoders[2], decoders[3]
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			encode = function(buf: buffer, off: number, val: any, instances: { any }): number
				if type(val) ~= "table" then
					error(`Celer: expected table for tuple, got {typeof(val)}`)
				end
				local o1 = e1(buf, off, val[1], instances)
				local o2 = e2(buf, o1, val[2], instances)
				return e3(buf, o2, val[3], instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ any }, number)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				return { v1, v2, v3 }, o3
			end,
		}
	elseif n == 4 then
		local e1, e2, e3, e4 = encoders[1], encoders[2], encoders[3], encoders[4]
		local d1, d2, d3, d4 = decoders[1], decoders[2], decoders[3], decoders[4]
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			encode = function(buf: buffer, off: number, val: any, instances: { any }): number
				if type(val) ~= "table" then
					error(`Celer: expected table for tuple, got {typeof(val)}`)
				end
				local o1 = e1(buf, off, val[1], instances)
				local o2 = e2(buf, o1, val[2], instances)
				local o3 = e3(buf, o2, val[3], instances)
				return e4(buf, o3, val[4], instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ any }, number)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				local v4, o4 = d4(buf, o3, limit, instances)
				return { v1, v2, v3, v4 }, o4
			end,
		}
	end

	return {
		fixedSize = fixedSize,
		minSize = minSize,
		hasInstance = hasInstance,
		encode = function(buf: buffer, off: number, val: any, instances: { any }): number
			if type(val) ~= "table" then
				error(`Celer: expected table for tuple, got {typeof(val)}`)
			end
			local o = off
			for i = 1, n do
				o = encoders[i](buf, o, val[i], instances)
			end
			return o
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ any }, number)
			local out = tableCreate(n)
			local o = off
			for i = 1, n do
				local v
				v, o = decoders[i](buf, o, limit, instances)
				out[i] = v
			end
			return out, o
		end,
	}
end

return Collections
