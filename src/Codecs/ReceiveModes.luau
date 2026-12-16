--!native
--!optimize 2
-- Opt-in low-allocation receive mode codecs: Data.columns, Data.refilled, and Data.view.

local ReceiveModes = {}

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

local tableClone = table.clone
local tableCreate = table.create
local tableClear = table.clear
local tableMove = table.move
local tableUnpack = table.unpack
local stringChar = string.char
local stringByte = string.byte
local stringPack = string.pack
local stringUnpack = string.unpack
local stringRep = string.rep
local clamp = math.clamp
local btest = bit32.btest
local rshift = bit32.rshift
local extract = bit32.extract
local stringFind = string.find

local U8_CHAR_SLICE = 512
local U8_DECODE_SLICE = 4096
local STR_SLICE = 512
local PACK_CHUNK = 36

local U8_SCRATCH: { any }? = nil
local STR_SCRATCH: { any }? = nil

local VALUE_PRIMS: { [string]: boolean } = {
	u8 = true,
	u16 = true,
	u32 = true,
	i8 = true,
	i16 = true,
	i32 = true,
	f16 = true,
	f32 = true,
	f64 = true,
	bool = true,
	varu32 = true,
	vari32 = true,
}

local BOOL_ROWS: { { boolean } }? = nil
local function getBoolRows(): { { boolean } }
	if BOOL_ROWS == nil then
		local rows: { { boolean } } = {}
		for b = 0, 255 do
			rows[b] = {
				btest(b, 1),
				btest(b, 2),
				btest(b, 4),
				btest(b, 8),
				btest(b, 16),
				btest(b, 32),
				btest(b, 64),
				btest(b, 128),
			}
		end
		BOOL_ROWS = rows
	end
	return BOOL_ROWS :: { { boolean } }
end

local U8_B0: { number }? = nil
local U8_B1: { number }? = nil
local U8_B2: { number }? = nil
local U8_B3: { number }? = nil

local function getU8Luts(): ({ number }, { number }, { number }, { number })
	if U8_B0 == nil then
		local b0, b1, b2, b3 = tableCreate(256), tableCreate(256), tableCreate(256), tableCreate(256)
		for v = 0, 255 do
			b0[v] = v
			b1[v] = v * 256
			b2[v] = v * 65536
			b3[v] = v * 16777216
		end
		U8_B0, U8_B1, U8_B2, U8_B3 = b0, b1, b2, b3
	end
	return U8_B0 :: { number }, U8_B1 :: { number }, U8_B2 :: { number }, U8_B3 :: { number }
end

local FMT_S1: { [number]: string } = {}
local function getFmtS1(n: number): string
	local f = FMT_S1[n]
	if f == nil then
		f = stringRep("s1", n)
		FMT_S1[n] = f
	end
	return f
end

local function writePackedStrings(buf: buffer, o: number, col: { any }, i: number, j: number): number
	local count = j - i + 1
	local first = if count > PACK_CHUNK then PACK_CHUNK else count
	local format = getFmtS1(PACK_CHUNK)
	if i == 1 then
		local p0 = stringPack(if first == PACK_CHUNK then format else getFmtS1(first), tableUnpack(col, 1, first))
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
			tableMove(col, i, i + PACK_CHUNK - 1, 1, scratch :: { any })
			local packed = stringPack(format, tableUnpack(scratch :: { any }, 1, PACK_CHUNK))
			local plen = #packed
			writestring(buf, o, packed, plen)
			o += plen
			i += PACK_CHUNK
		end
		if i <= j then
			local rem = j - i + 1
			tableMove(col, i, j, 1, scratch :: { any })
			local packed = stringPack(getFmtS1(rem), tableUnpack(scratch :: { any }, 1, rem))
			local plen = #packed
			writestring(buf, o, packed, plen)
			o += plen
		end
	end
	return o
end

local function slowClampU8(v: any, label: string): number
	if type(v) ~= "number" then
		error(`Celer: expected number for {label}, got {typeof(v)}`)
	end
	if v ~= v then
		return 0
	end
	return clamp(v, 0, 255)
end

local function failBool(v: any)
	error(`Celer: expected boolean in boolean column, got {typeof(v)}`)
end

local function makeColumnField(key: string, elemCodec: any, config: any, hints: any)
	local primKind = elemCodec.primKind

	if primKind == "u8" then
		local encodeMode = hints.u8EncodeMode or (if hints.useStringForU8Array then "char" else "loop")
		local allowText = hints.u8TakesText == true
		local useStrDec = if hints.useStringForU8Decode ~= nil
			then hints.useStringForU8Decode
			else (hints.useStringForU8Array == true)
		local function writeSlice(buf: buffer, o: number, col: { any }, s: number, e: number): number
			for i = s, e do
				local x = col[i]
				if not (type(x) == "number" and x >= 0 and x <= 255) then
					x = slowClampU8(x, key)
				end
				writeu8(buf, o, x)
				o += 1
			end
			return o
		end
		local function writeLoop(buf: buffer, o: number, col: { number }, count: number): number
			local n16 = count - (count % 16)
			for i = 1, n16, 16 do
				local a, b, c, d = col[i], col[i + 1], col[i + 2], col[i + 3]
				local e, f, g, h = col[i + 4], col[i + 5], col[i + 6], col[i + 7]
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
				local a2, b2, c2, d2 = col[i + 8], col[i + 9], col[i + 10], col[i + 11]
				local e2, f2, g2, h2 = col[i + 12], col[i + 13], col[i + 14], col[i + 15]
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
			for i = n16 + 1, count do
				local x = col[i]
				if x > -1 and x < 256 then
					writeu8(buf, o, x)
					o += 1
				else
					error("clamp", 0)
				end
			end
			return o
		end
		local function writeLut(buf: buffer, o: number, col: { any }, count: number): number
			local b0, b1, b2, b3 = getU8Luts()
			local n8 = count - count % 8
			for i = 1, n8, 8 do
				writeu32(buf, o, b0[col[i]] + b1[col[i + 1]] + b2[col[i + 2]] + b3[col[i + 3]])
				writeu32(buf, o + 4, b0[col[i + 4]] + b1[col[i + 5]] + b2[col[i + 6]] + b3[col[i + 7]])
				o += 8
			end
			for i = n8 + 1, count do
				writeu8(buf, o, b0[col[i]] + 0)
				o += 1
			end
			return o
		end
		local function writeChars(buf: buffer, o: number, col: { any }, count: number): number
			local first = if count > U8_CHAR_SLICE then U8_CHAR_SLICE else count
			writestring(buf, o, stringChar(tableUnpack(col, 1, first)), first)
			o += first
			if count > U8_CHAR_SLICE then
				local scratch = U8_SCRATCH
				if scratch == nil then
					scratch = tableCreate(U8_CHAR_SLICE)
					U8_SCRATCH = scratch
				end
				local i = first + 1
				while i <= count do
					local j = i + U8_CHAR_SLICE - 1
					if j > count then
						j = count
					end
					local slen = j - i + 1
					tableMove(col, i, j, 1, scratch :: { any })
					writestring(buf, o, stringChar(tableUnpack(scratch :: { any }, 1, slen)), slen)
					o += slen
					i = j + 1
				end
			end
			return o
		end
		local function encodeViaFast(
			buf: buffer,
			off: number,
			col: { any },
			count: number,
			writer: (buffer, number, { any }, number) -> number
		): number
			local ok, res = pcall(writer, buf, off, col, count)
			if ok then
				return res
			end
			if U8_SCRATCH ~= nil then
				tableClear(U8_SCRATCH)
			end
			if type(res) == "string" and stringFind(res, "buffer access out of bounds", 1, true) ~= nil then
				error(res, 0)
			end
			return writeSlice(buf, off, col, 1, count)
		end
		local writeFast = if encodeMode == "char" then writeChars else writeLut
		return {
			hasInstance = false,
			minBytes = function(count: number): number
				return count
			end,
			encode = function(buf: buffer, off: number, col: { any }, count: number): number
				if count == 0 then
					return off
				end
				if encodeMode == "loop" then
					if getmetatable(col :: any) ~= nil then
						if allowText then
							return encodeViaFast(buf, off, col, count, writeChars)
						end
						return writeSlice(buf, off, col, 1, count)
					end
					local ok, res = pcall(writeLoop, buf, off, col :: any, count)
					if ok then
						return res
					end
					if type(res) == "string" and stringFind(res, "buffer access out of bounds", 1, true) ~= nil then
						error(res, 0)
					end
					if allowText then
						return encodeViaFast(buf, off, col, count, writeChars)
					end
					return writeSlice(buf, off, col, 1, count)
				end
				if encodeMode == "lut" and allowText then
					local ok, res = pcall(writeLut, buf, off, col, count)
					if ok then
						return res
					end
					if type(res) == "string" and stringFind(res, "buffer access out of bounds", 1, true) ~= nil then
						error(res, 0)
					end
					return encodeViaFast(buf, off, col, count, writeChars)
				end
				return encodeViaFast(buf, off, col, count, writeFast)
			end,
			decode = function(buf: buffer, off: number, limit: number, count: number): ({ number }, number)
				local nextOff = off + count
				if nextOff > limit then
					error("Celer: buffer underrun")
				end
				if count == 0 then
					return {}, off
				end
				if useStrDec and count <= U8_DECODE_SLICE then
					return { stringByte(readstring(buf, off, count), 1, count) }, nextOff
				elseif useStrDec then
					local out = tableCreate(count)
					local o = off
					local rem = count
					local dst = 1
					while rem > 0 do
						local chunk = if rem > U8_DECODE_SLICE then U8_DECODE_SLICE else rem
						local t = { stringByte(readstring(buf, o, chunk), 1, chunk) }
						tableMove(t, 1, chunk, dst, out)
						o += chunk
						dst += chunk
						rem -= chunk
					end
					return out, nextOff
				end
				local out: { number } = tableCreate(count)
				local o = off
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
			end,
		}
	elseif primKind == "bool" then
		local useRows = hints.useRowsForBoolDecode == true
		local boolRows: { { boolean } }? = nil
		return {
			hasInstance = false,
			minBytes = function(count: number): number
				return rshift(count + 7, 3)
			end,
			encode = function(buf: buffer, off: number, col: { any }, count: number): number
				local o = off
				local fullBytes = rshift(count, 3)
				local idx = 1
				for _ = 1, fullBytes do
					local b0, b1, b2, b3 = col[idx], col[idx + 1], col[idx + 2], col[idx + 3]
					local b4, b5, b6, b7 = col[idx + 4], col[idx + 5], col[idx + 6], col[idx + 7]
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
				local rem = count - idx + 1
				if rem > 0 then
					local byte = 0
					local bit = 1
					for i = idx, count do
						local v = col[i]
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
			end,
			decode = function(buf: buffer, off: number, limit: number, count: number): ({ boolean }, number)
				local byteCount = rshift(count + 7, 3)
				local nextOff = off + byteCount
				if nextOff > limit then
					error("Celer: buffer underrun")
				end
				local out = tableCreate(count)
				local o = off
				local fullBytes = rshift(count, 3)
				local dst = 1
				if useRows then
					local rows = boolRows
					if rows == nil then
						rows = getBoolRows()
						boolRows = rows
					end
					for _ = 1, fullBytes do
						tableMove(rows[readu8(buf, o)], 1, 8, dst, out)
						o += 1
						dst += 8
					end
					local rem = count - dst + 1
					if rem > 0 then
						tableMove(rows[readu8(buf, o)], 1, rem, dst, out)
					end
				else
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
				end
				return out, nextOff
			end,
		}
	elseif primKind == "v3" then
		local useBuiltin = hints.hasVector3Builtin == true
		if useBuiltin then
			local writevec = (buffer :: any).writevectorf32x3
			local readvec = (buffer :: any).readvectorf32x3
			return {
				hasInstance = false,
				minBytes = function(count: number): number
					return count * 12
				end,
				encode = function(buf: buffer, off: number, col: { any }, count: number): number
					local o = off
					for i = 1, count do
						local v = col[i]
						if type(v) ~= "vector" and typeof(v) ~= "Vector3" then
							error(`Celer: expected Vector3 in column '{key}', got {typeof(v)}`)
						end
						writevec(buf, o, v)
						o += 12
					end
					return o
				end,
				decode = function(buf: buffer, off: number, limit: number, count: number): ({ Vector3 }, number)
					local nextOff = off + count * 12
					if nextOff > limit then
						error("Celer: buffer underrun")
					end
					local out = tableCreate(count)
					local o = off
					for i = 1, count do
						out[i] = readvec(buf, o)
						o += 12
					end
					return out, o
				end,
			}
		end

		local function writeSlowColVec(buf: buffer, o: number, v: any)
			if typeof(v) ~= "Vector3" then
				error(`Celer: expected Vector3 in column '{key}', got {typeof(v)}`)
			end
			writef32(buf, o, v.X)
			writef32(buf, o + 4, v.Y)
			writef32(buf, o + 8, v.Z)
		end

		return {
			hasInstance = false,
			minBytes = function(count: number): number
				return count * 12
			end,
			encode = function(buf: buffer, off: number, col: { any }, count: number): number
				local o = off
				local n4 = count - (count % 4)
				for i = 1, n4, 4 do
					local v1: vector = col[i]
					local v2: vector = col[i + 1]
					local v3: vector = col[i + 2]
					local v4: vector = col[i + 3]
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
						writeSlowColVec(buf, o, v1)
						writeSlowColVec(buf, o + 12, v2)
						writeSlowColVec(buf, o + 24, v3)
						writeSlowColVec(buf, o + 36, v4)
					end
					o += 48
				end
				for i = n4 + 1, count do
					local v: vector = col[i]
					if type(v) == "vector" then
						writef32(buf, o, v.X)
						writef32(buf, o + 4, v.Y)
						writef32(buf, o + 8, v.Z)
					else
						writeSlowColVec(buf, o, v)
					end
					o += 12
				end
				return o
			end,
			decode = function(buf: buffer, off: number, limit: number, count: number): ({ Vector3 }, number)
				local nextOff = off + count * 12
				if nextOff > limit then
					error("Celer: buffer underrun")
				end
				local out = tableCreate(count)
				local o = off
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
	elseif primKind == "str" then
		local maxStrLen = elemCodec.maxStrLen or config.MaxStringLength
		local useStrEnc = if hints.useStringForStringArrayEncode ~= nil
			then hints.useStringForStringArrayEncode
			else (hints.useStringForStringArray == true)
		local useStrDec = if hints.useStringForStringArrayDecode ~= nil
			then hints.useStringForStringArrayDecode
			else (hints.useStringForStringArray == true)
		local strEnc = elemCodec.encode
		local strDec = elemCodec.decode
		return {
			hasInstance = false,
			minBytes = function(count: number): number
				return if count > 0 then 1 + count else 0
			end,
			encode = function(buf: buffer, off: number, col: { any }, count: number, instances: { any }): number
				if count == 0 then
					return off
				end
				local o = off
				if useStrEnc and maxStrLen >= 255 and count <= STR_SLICE then
					local okPack, result = pcall(writePackedStrings, buf, o + 5, col, 1, count)
					if okPack then
						writeu8(buf, o, 0)
						writeu32(buf, o + 1, result - o - 5)
						return result
					end
					if STR_SCRATCH ~= nil then
						tableClear(STR_SCRATCH)
					end
					if type(result) == "string" and stringFind(result, "buffer access out of bounds", 1, true) ~= nil then
						error(result, 0)
					end
				end
				local shortCap = if maxStrLen < 255 then maxStrLen else 255
				local allShort = true
				for i = 1, count do
					local s = col[i]
					if type(s) ~= "string" then
						error(`Celer: expected string in column '{key}', got {typeof(s)}`)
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
					while i <= count do
						local j = i + STR_SLICE - 1
						if j > count then
							j = count
						end
						if useStrEnc then
							local lenOff = o
							o += 4
							local sStart = o
							o = writePackedStrings(buf, o, col, i, j)
							writeu32(buf, lenOff, o - sStart)
						else
							local lenOff = o
							o += 4
							local sStart = o
							for k = i, j do
								local s = col[k]
								local slen = #s
								writeu8(buf, o, slen)
								if slen > 0 then
									writestring(buf, o + 1, s, slen)
								end
								o += 1 + slen
							end
							writeu32(buf, lenOff, o - sStart)
						end
						i = j + 1
					end
					return o
				end
				writeu8(buf, o, 1)
				o += 1
				for i = 1, count do
					o = strEnc(buf, o, col[i], instances)
				end
				return o
			end,
			decode = function(buf: buffer, off: number, limit: number, count: number, instances: { any }?): ({ string }, number)
				if count == 0 then
					return {}, off
				end
				if off + 1 > limit then
					error("Celer: buffer underrun")
				end
				local mode = readu8(buf, off)
				local o = off + 1
				if mode == 0 then
					if o + count > limit then
						error("Celer: buffer underrun")
					end
					if useStrDec and count <= STR_SLICE then
						if o + 4 > limit then
							error("Celer: buffer underrun")
						end
						local sliceByteLen = readu32(buf, o)
						o += 4
						if sliceByteLen > limit - o or sliceByteLen < count or sliceByteLen > count * 256 then
							error("Celer: invalid string column slice length")
						end
						local out = { stringUnpack(getFmtS1(count), readstring(buf, o, sliceByteLen)) }
						o += sliceByteLen
						if out[count + 1] ~= sliceByteLen + 1 then
							error("Celer: corrupt string column slice")
						end
						out[count + 1] = nil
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
						local sliceLen = math.min(STR_SLICE, count - idx + 1)
						if o + 4 > limit then
							error("Celer: buffer underrun")
						end
						local sliceByteLen = readu32(buf, o)
						o += 4
						if sliceByteLen > limit - o or sliceByteLen < sliceLen or sliceByteLen > sliceLen * 256 then
							error("Celer: invalid string column slice length")
						end
						if useStrDec then
							local tmp = { stringUnpack(getFmtS1(sliceLen), readstring(buf, o, sliceByteLen)) }
							o += sliceByteLen
							if tmp[sliceLen + 1] ~= sliceByteLen + 1 then
								error("Celer: corrupt string column slice")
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
									error("Celer: corrupt string column slice")
								end
								local slen = readu8(buf, o)
								if slen > maxStrLen or o + 1 + slen > sliceEnd then
									error("Celer: corrupt string column slice")
								end
								out[idx] = if slen > 0 then readstring(buf, o + 1, slen) else ""
								o += 1 + slen
								idx += 1
							end
							if o ~= sliceEnd then
								error("Celer: corrupt string column slice")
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
				error(`Celer: invalid string column mode {mode}`)
			end,
		}
	end

	local enc = elemCodec.encode
	local dec = elemCodec.decode
	local elemMin = elemCodec.minSize
	return {
		hasInstance = elemCodec.hasInstance,
		minBytes = function(count: number): number
			return count * elemMin
		end,
		encode = function(buf: buffer, off: number, col: { any }, count: number, instances: { any }): number
			local o = off
			for i = 1, count do
				o = enc(buf, o, col[i], instances)
			end
			return o
		end,
		decode = function(buf: buffer, off: number, limit: number, count: number, instances: { any }?): ({ any }, number)
			if off + count * elemMin > limit then
				error("Celer: buffer underrun")
			end
			local out = tableCreate(count)
			local o = off
			for i = 1, count do
				local v
				v, o = dec(buf, o, limit, instances)
				out[i] = v
			end
			return out, o
		end,
	}
end

function ReceiveModes.compileColumns(
	keys: { string },
	fieldCodecs: { any },
	maxLenOverride: number?,
	config: any,
	hints: any
)
	local fCount = #keys
	local maxArrayLen = math.min(maxLenOverride or config.MaxArrayLength, 65535)
	local columns = tableCreate(fCount)
	local colTemplate: { [string]: any } = {}
	local hasInstance = false

	for i = 1, fCount do
		local k = keys[i]
		local colField = makeColumnField(k, fieldCodecs[i], config, hints)
		columns[i] = colField
		colTemplate[k] = 0
		if colField.hasInstance then
			hasInstance = true
		end
	end

	local function totalMinBytes(count: number): number
		local total = 0
		for i = 1, fCount do
			total += columns[i].minBytes(count)
		end
		return total
	end

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = hasInstance,
		encode = function(buf: buffer, off: number, val: any, instances: { any }): number
			if type(val) ~= "table" then
				error(`Celer: expected table for columns, got {typeof(val)}`)
			end
			local firstCol = val[keys[1]]
			if type(firstCol) ~= "table" then
				error(`Celer: expected array for column '{keys[1]}', got {typeof(firstCol)}`)
			end
			local count = #firstCol
			if count > maxArrayLen then
				error(`Celer: columns length {count} exceeds limit {maxArrayLen}`)
			end
			for i = 2, fCount do
				local k = keys[i]
				local c = val[k]
				if type(c) ~= "table" then
					error(`Celer: expected array for column '{k}', got {typeof(c)}`)
				end
				if #c ~= count then
					error(`Celer: column '{k}' length {#c} does not match '{keys[1]}' length {count}`)
				end
			end

			writeu16(buf, off, count)
			local o = off + 2
			for i = 1, fCount do
				o = columns[i].encode(buf, o, val[keys[i]], count, instances)
			end
			return o
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ [string]: { any } }, number)
			if off + 2 > limit then
				error("Celer: buffer underrun")
			end
			local count = readu16(buf, off)
			if count > maxArrayLen then
				error(`Celer: decoded columns length {count} exceeds limit {maxArrayLen}`)
			end
			local o = off + 2
			if o + totalMinBytes(count) > limit then
				error("Celer: buffer underrun")
			end
			local out = tableClone(colTemplate)
			for i = 1, fCount do
				local col
				col, o = columns[i].decode(buf, o, limit, count, instances)
				out[keys[i]] = col
			end
			return out, o
		end,
	}
end

function ReceiveModes.compileRefilledStruct(keys: { string }, fieldCodecs: { any }, baseStructCodec: any)
	local fCount = #keys
	local template = baseStructCodec.template
	local poolObj = tableClone(template)
	local encoders = tableCreate(fCount)
	local decoders = tableCreate(fCount)
	for i = 1, fCount do
		encoders[i] = fieldCodecs[i].encode
		decoders[i] = fieldCodecs[i].decode
	end
	local isAllU8 = baseStructCodec.isAllU8
	local k1: string, k2: string, k3: string, k4: string, k5: string, k6: string =
		keys[1], keys[2], keys[3], keys[4], keys[5], keys[6]

	return {
		fixedSize = baseStructCodec.fixedSize,
		minSize = baseStructCodec.minSize,
		hasInstance = baseStructCodec.hasInstance,
		encode = baseStructCodec.encode,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
			if isAllU8 and fCount == 6 then
				local nextOff = off + 6
				if nextOff > limit then
					error("Celer: buffer underrun")
				end
				poolObj[k1] = readu8(buf, off)
				poolObj[k2] = readu8(buf, off + 1)
				poolObj[k3] = readu8(buf, off + 2)
				poolObj[k4] = readu8(buf, off + 3)
				poolObj[k5] = readu8(buf, off + 4)
				poolObj[k6] = readu8(buf, off + 5)
				return poolObj, nextOff
			end
			local o = off
			for i = 1, fCount do
				local v
				v, o = decoders[i](buf, o, limit, instances)
				poolObj[keys[i]] = v
			end
			return poolObj, o
		end,
	}
end

function ReceiveModes.compileRefilledArray(
	keys: { string },
	fieldCodecs: { any },
	baseStructCodec: any,
	arrayCodec: any,
	maxLen: number,
	minLen: number
)
	local fCount = #keys
	local template = baseStructCodec.template
	local isAllU8 = baseStructCodec.isAllU8
	local structMin = baseStructCodec.minSize
	local decoders = tableCreate(fCount)
	local refKeys: { string } = {}
	for i = 1, fCount do
		decoders[i] = fieldCodecs[i].decode
		if not VALUE_PRIMS[fieldCodecs[i].primKind] then
			refKeys[#refKeys + 1] = keys[i]
		end
	end
	local refCount = #refKeys
	local k1: string, k2: string, k3: string, k4: string, k5: string, k6: string =
		keys[1], keys[2], keys[3], keys[4], keys[5], keys[6]

	local poolOut: { any } = {}
	local poolItems: { any } = {}
	local prevCount = 0
	local poolCap = 0
	local shrinkStreak = 0

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = baseStructCodec.hasInstance,
		sizeFn = arrayCodec.sizeFn,
		encode = arrayCodec.encode,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): ({ any }, number)
			if off + 2 > limit then
				error("Celer: buffer underrun")
			end
			local count = readu16(buf, off)
			if count < minLen or count > maxLen then
				error(`Celer: decoded array length {count} out of range [{minLen}, {maxLen}]`)
			end
			local o = off + 2
			if o + count * structMin > limit then
				error("Celer: buffer underrun")
			end

			-- Remember every row about to be written before writing: if a field
			-- fails to decode, the next call must still clear them.
			if count > prevCount then
				prevCount = count
			end
			if count > poolCap then
				poolCap = count
				shrinkStreak = 0
			end

			if isAllU8 and fCount == 6 then
				for i = 1, count do
					local obj = poolItems[i]
					if obj == nil then
						obj = tableClone(template)
						poolItems[i] = obj
					end
					obj[k1] = readu8(buf, o)
					obj[k2] = readu8(buf, o + 1)
					obj[k3] = readu8(buf, o + 2)
					obj[k4] = readu8(buf, o + 3)
					obj[k5] = readu8(buf, o + 4)
					obj[k6] = readu8(buf, o + 5)
					poolOut[i] = obj
					o += 6
				end
			else
				for i = 1, count do
					local obj = poolItems[i]
					if obj == nil then
						obj = tableClone(template)
						poolItems[i] = obj
					end
					for f = 1, fCount do
						local v
						v, o = decoders[f](buf, o, limit, instances)
						obj[keys[f]] = v
					end
					poolOut[i] = obj
				end
			end

			if prevCount > count then
				for i = count + 1, prevCount do
					poolOut[i] = nil
					if refCount > 0 then
						local old = poolItems[i]
						if old ~= nil then
							for r = 1, refCount do
								old[refKeys[r]] = nil
							end
						end
					end
				end
			end
			prevCount = count
			if poolCap > 64 and count * 4 <= poolCap then
				shrinkStreak += 1
				if shrinkStreak >= 64 then
					local keep = if count * 2 > 64 then count * 2 else 64
					for i = keep + 1, poolCap do
						poolItems[i] = nil
					end
					poolCap = keep
					shrinkStreak = 0
				end
			else
				shrinkStreak = 0
			end
			return poolOut, o
		end,
	}
end

function ReceiveModes.compileView(
	keys: { string },
	fieldCodecs: { any },
	baseStructCodec: any,
	arrayCodec: any,
	maxLen: number
)
	local stride = baseStructCodec.fixedSize
	if stride == nil then
		error("Celer: Data.view requires a fixed-size struct schema (all fields must have fixed byte size)")
	end
	local fCount = #keys
	local template = baseStructCodec.template
	local isAllU8 = baseStructCodec.isAllU8
	local fieldOffsets: { [string]: number } = {}
	local fieldDecoders: { [string]: any } = {}
	local orderedOffsets = tableCreate(fCount)
	local orderedDecoders = tableCreate(fCount)

	local curOff = 0
	for i = 1, fCount do
		local k = keys[i]
		local c = fieldCodecs[i]
		fieldOffsets[k] = curOff
		fieldDecoders[k] = c.decode
		orderedOffsets[i] = curOff
		orderedDecoders[i] = c.decode
		curOff += c.fixedSize
	end

	local k1: string, k2: string, k3: string, k4: string, k5: string, k6: string =
		keys[1], keys[2], keys[3], keys[4], keys[5], keys[6]

	local View = {}
	View.__index = View

	function View:len(): number
		return self._count
	end

	if isAllU8 then
		-- Every byte is a valid u8 and `decode` checked the length, so a field is
		-- read without calling its codec.
		function View:get(index: number, fieldName: string): any
			if type(index) ~= "number" or index < 1 or index > self._count or index ~= math.floor(index) then
				error(`Celer: view index {tostring(index)} out of bounds 1..{self._count}`)
			end
			local fOff = fieldOffsets[fieldName]
			if fOff == nil then
				error(`Celer: unknown field '{tostring(fieldName)}' on view`)
			end
			return readu8(self._buf, self._base + (index - 1) * stride + fOff)
		end
	else
		function View:get(index: number, fieldName: string): any
			if type(index) ~= "number" or index < 1 or index > self._count or index ~= math.floor(index) then
				error(`Celer: view index {tostring(index)} out of bounds 1..{self._count}`)
			end
			local fOff = fieldOffsets[fieldName]
			if fOff == nil then
				error(`Celer: unknown field '{tostring(fieldName)}' on view`)
			end
			local val = fieldDecoders[fieldName](self._buf, self._base + (index - 1) * stride + fOff, self._limit, self._insts)
			return val
		end
	end

	function View:readInto(index: number, dst: { [string]: any }): { [string]: any }
		if type(index) ~= "number" or index < 1 or index > self._count or index ~= math.floor(index) then
			error(`Celer: view index {tostring(index)} out of bounds 1..{self._count}`)
		end
		local rowOff = self._base + (index - 1) * stride
		local buf = self._buf
		if isAllU8 and fCount == 6 then
			dst[k1] = readu8(buf, rowOff)
			dst[k2] = readu8(buf, rowOff + 1)
			dst[k3] = readu8(buf, rowOff + 2)
			dst[k4] = readu8(buf, rowOff + 3)
			dst[k5] = readu8(buf, rowOff + 4)
			dst[k6] = readu8(buf, rowOff + 5)
			return dst
		end
		local limit = self._limit
		local insts = self._insts
		for i = 1, fCount do
			local v = orderedDecoders[i](buf, rowOff + orderedOffsets[i], limit, insts)
			dst[keys[i]] = v
		end
		return dst
	end

	function View:toTable(index: number): { [string]: any }
		return self:readInto(index, tableClone(template))
	end

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = baseStructCodec.hasInstance,
		sizeFn = arrayCodec.sizeFn,
		encode = arrayCodec.encode,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
			if off + 2 > limit then
				error("Celer: buffer underrun")
			end
			local count = readu16(buf, off)
			if count > maxLen then
				error(`Celer: decoded view length {count} exceeds limit {maxLen}`)
			end
			local o = off + 2
			local nextOff = o + count * stride
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local view = setmetatable({
				_buf = buf,
				_base = o,
				_count = count,
				_limit = nextOff,
				_insts = instances,
			}, View)
			return view, nextOff
		end,
	}
end

return ReceiveModes
