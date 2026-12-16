--!native
--!optimize 2
-- String-keyed struct codecs with unrolled small field counts and table.clone templates.

local Structs = {}

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local writeu16 = buffer.writeu16
local readu16 = buffer.readu16
local writeu32 = buffer.writeu32
local readstring = buffer.readstring
local writestring = buffer.writestring
local tableClone = table.clone
local tableCreate = table.create
local clamp = math.clamp
local bor = bit32.bor
local lshift = bit32.lshift
local stringByte = string.byte
local stringFind = string.find

local U8_B0 = tableCreate(255)
local U8_B1 = tableCreate(255)
local U8_B2 = tableCreate(255)
local U8_B3 = tableCreate(255)
U8_B0[0] = 0
U8_B1[0] = 0
U8_B2[0] = 0
U8_B3[0] = 0
for i = 1, 255 do
	U8_B0[i] = i
	U8_B1[i] = i * 256
	U8_B2[i] = i * 65536
	U8_B3[i] = i * 16777216
end

local function slowClampU8(v: any, key: string): number
	if type(v) ~= "number" then
		error(`Celer: expected number for u8 field '{key}', got {typeof(v)}`)
	end
	if v ~= v then
		return 0
	end
	return clamp(v, 0, 255)
end

local function compileUnrolledGeneral(
	keys: { string },
	encoders: { any },
	decoders: { any },
	template: { [string]: any },
	fixedSize: number?,
	minSize: number,
	hasInstance: boolean
)
	local n = #keys
	if n == 1 then
		local k1 = keys[1]
		local e1 = encoders[1]
		local d1 = decoders[1]
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			keys = keys,
			template = template,
			isAllU8 = false,
			encode = function(buf: buffer, off: number, val: any, instances: { any }): number
				if type(val) ~= "table" then
					error(`Celer: expected table for struct, got {typeof(val)}`)
				end
				return e1(buf, off, val[k1], instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
				local out = tableClone(template)
				local v1, o1 = d1(buf, off, limit, instances)
				out[k1] = v1
				return out, o1
			end,
		}
	elseif n == 2 then
		local k1, k2 = keys[1], keys[2]
		local e1, e2 = encoders[1], encoders[2]
		local d1, d2 = decoders[1], decoders[2]
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			keys = keys,
			template = template,
			isAllU8 = false,
			encode = function(buf: buffer, off: number, val: any, instances: { any }): number
				if type(val) ~= "table" then
					error(`Celer: expected table for struct, got {typeof(val)}`)
				end
				local o1 = e1(buf, off, val[k1], instances)
				return e2(buf, o1, val[k2], instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
				local out = tableClone(template)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				out[k1] = v1
				out[k2] = v2
				return out, o2
			end,
		}
	elseif n == 3 then
		local k1, k2, k3 = keys[1], keys[2], keys[3]
		local e1, e2, e3 = encoders[1], encoders[2], encoders[3]
		local d1, d2, d3 = decoders[1], decoders[2], decoders[3]
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			keys = keys,
			template = template,
			isAllU8 = false,
			encode = function(buf: buffer, off: number, val: any, instances: { any }): number
				if type(val) ~= "table" then
					error(`Celer: expected table for struct, got {typeof(val)}`)
				end
				local o1 = e1(buf, off, val[k1], instances)
				local o2 = e2(buf, o1, val[k2], instances)
				return e3(buf, o2, val[k3], instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
				local out = tableClone(template)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				out[k1] = v1
				out[k2] = v2
				out[k3] = v3
				return out, o3
			end,
		}
	elseif n == 4 then
		local k1, k2, k3, k4 = keys[1], keys[2], keys[3], keys[4]
		local e1, e2, e3, e4 = encoders[1], encoders[2], encoders[3], encoders[4]
		local d1, d2, d3, d4 = decoders[1], decoders[2], decoders[3], decoders[4]
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			keys = keys,
			template = template,
			isAllU8 = false,
			encode = function(buf: buffer, off: number, val: any, instances: { any }): number
				if type(val) ~= "table" then
					error(`Celer: expected table for struct, got {typeof(val)}`)
				end
				local o = e1(buf, off, val[k1], instances)
				o = e2(buf, o, val[k2], instances)
				o = e3(buf, o, val[k3], instances)
				return e4(buf, o, val[k4], instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
				local out = tableClone(template)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				local v4, o4 = d4(buf, o3, limit, instances)
				out[k1] = v1
				out[k2] = v2
				out[k3] = v3
				out[k4] = v4
				return out, o4
			end,
		}
	end

	-- 5..8 fields unrolled via two-stage 4 + rem or loop-free 5..8 split
	if n <= 8 then
		local k1, k2, k3, k4 = keys[1], keys[2], keys[3], keys[4]
		local k5, k6, k7, k8 = keys[5], keys[6], keys[7], keys[8]
		local e1, e2, e3, e4 = encoders[1], encoders[2], encoders[3], encoders[4]
		local e5, e6, e7, e8 = encoders[5], encoders[6], encoders[7], encoders[8]
		local d1, d2, d3, d4 = decoders[1], decoders[2], decoders[3], decoders[4]
		local d5, d6, d7, d8 = decoders[5], decoders[6], decoders[7], decoders[8]
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			keys = keys,
			template = template,
			isAllU8 = false,
			encode = function(buf: buffer, off: number, val: any, instances: { any }): number
				if type(val) ~= "table" then
					error(`Celer: expected table for struct, got {typeof(val)}`)
				end
				local o = e1(buf, off, val[k1], instances)
				o = e2(buf, o, val[k2], instances)
				o = e3(buf, o, val[k3], instances)
				o = e4(buf, o, val[k4], instances)
				o = e5(buf, o, val[k5], instances)
				if k6 ~= nil then
					o = e6(buf, o, val[k6], instances)
					if k7 ~= nil then
						o = e7(buf, o, val[k7], instances)
						if k8 ~= nil then
							o = e8(buf, o, val[k8], instances)
						end
					end
				end
				return o
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
				local out = tableClone(template)
				local v, o = d1(buf, off, limit, instances)
				out[k1] = v
				v, o = d2(buf, o, limit, instances)
				out[k2] = v
				v, o = d3(buf, o, limit, instances)
				out[k3] = v
				v, o = d4(buf, o, limit, instances)
				out[k4] = v
				v, o = d5(buf, o, limit, instances)
				out[k5] = v
				if k6 ~= nil then
					v, o = d6(buf, o, limit, instances)
					out[k6] = v
					if k7 ~= nil then
						v, o = d7(buf, o, limit, instances)
						out[k7] = v
						if k8 ~= nil then
							v, o = d8(buf, o, limit, instances)
							out[k8] = v
						end
					end
				end
				return out, o
			end,
		}
	end

	-- Generic >8 fields
	return {
		fixedSize = fixedSize,
		minSize = minSize,
		hasInstance = hasInstance,
		keys = keys,
		template = template,
		isAllU8 = false,
		encode = function(buf: buffer, off: number, val: any, instances: { any }): number
			if type(val) ~= "table" then
				error(`Celer: expected table for struct, got {typeof(val)}`)
			end
			local o = off
			for i = 1, n do
				o = encoders[i](buf, o, val[keys[i]], instances)
			end
			return o
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
			local out = tableClone(template)
			local o = off
			for i = 1, n do
				local v
				v, o = decoders[i](buf, o, limit, instances)
				out[keys[i]] = v
			end
			return out, o
		end,
	}
end

local function compileAllU8Struct(keys: { string }, template: { [string]: any })
	local n = #keys
	if n == 6 then
		local k1, k2, k3, k4, k5, k6 = keys[1], keys[2], keys[3], keys[4], keys[5], keys[6]
		return {
			fixedSize = 6,
			minSize = 6,
			hasInstance = false,
			keys = keys,
			template = template,
			isAllU8 = true,
			encode = function(buf: buffer, off: number, val: any): number
				if type(val) ~= "table" then
					error(`Celer: expected table for struct, got {typeof(val)}`)
				end
				local v1 = val[k1]
				if not (type(v1) == "number" and v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, k1) end
				local v2 = val[k2]
				if not (type(v2) == "number" and v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, k2) end
				local v3 = val[k3]
				if not (type(v3) == "number" and v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, k3) end
				local v4 = val[k4]
				if not (type(v4) == "number" and v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, k4) end
				local v5 = val[k5]
				if not (type(v5) == "number" and v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, k5) end
				local v6 = val[k6]
				if not (type(v6) == "number" and v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, k6) end
				writeu8(buf, off, v1)
				writeu8(buf, off + 1, v2)
				writeu8(buf, off + 2, v3)
				writeu8(buf, off + 3, v4)
				writeu8(buf, off + 4, v5)
				writeu8(buf, off + 5, v6)
				return off + 6
			end,
			decode = function(buf: buffer, off: number, limit: number): (any, number)
				if off + 6 > limit then
					error("Celer: buffer underrun")
				end
				local out = tableClone(template)
				out[k1] = readu8(buf, off)
				out[k2] = readu8(buf, off + 1)
				out[k3] = readu8(buf, off + 2)
				out[k4] = readu8(buf, off + 3)
				out[k5] = readu8(buf, off + 4)
				out[k6] = readu8(buf, off + 5)
				return out, off + 6
			end,
		}
	end

	return {
		fixedSize = n,
		minSize = n,
		hasInstance = false,
		keys = keys,
		template = template,
		isAllU8 = true,
		encode = function(buf: buffer, off: number, val: any): number
			if type(val) ~= "table" then
				error(`Celer: expected table for struct, got {typeof(val)}`)
			end
			for i = 1, n do
				local k = keys[i]
				local v = val[k]
				if not (type(v) == "number" and v >= 0 and v <= 255) then
					v = slowClampU8(v, k)
				end
				writeu8(buf, off + i - 1, v)
			end
			return off + n
		end,
		decode = function(buf: buffer, off: number, limit: number): (any, number)
			local nextOff = off + n
			if nextOff > limit then
				error("Celer: buffer underrun")
			end
			local out = tableClone(template)
			for i = 1, n do
				out[keys[i]] = readu8(buf, off + i - 1)
			end
			return out, nextOff
		end,
	}
end

-- `compiled` is this struct's checked entry in Config.CompiledCodecs, if it has one
-- (see Compiled.luau). It replaces only `encode` and `decode`.
function Structs.compile(
	keys: { string },
	fieldCodecs: { any },
	tagField: string?,
	tagValue: string?,
	compiled: any?
): any
	local n = #keys
	local encoders = tableCreate(n)
	local decoders = tableCreate(n)
	local template: { [string]: any } = {}
	local fixedSize: number? = 0
	local minSize = 0
	local hasInstance = false
	local isAllU8 = true

	if tagField ~= nil then
		template[tagField] = tagValue
	end

	for i = 1, n do
		local c = fieldCodecs[i]
		encoders[i] = c.encode
		decoders[i] = c.decode
		template[keys[i]] = 0
		if fixedSize ~= nil and c.fixedSize ~= nil then
			fixedSize += c.fixedSize
		else
			fixedSize = nil
		end
		minSize += c.minSize
		if c.hasInstance then
			hasInstance = true
		end
		if c.primKind ~= "u8" then
			isAllU8 = false
		end
	end

	if compiled ~= nil then
		local made = if isAllU8
			then compiled.makeU8Struct(template)
			else compiled.makeStruct(encoders, decoders, template)
		return {
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			keys = keys,
			template = template,
			isAllU8 = isAllU8,
			compiled = compiled,
			encode = made.encode,
			decode = made.decode,
		}
	end
	if isAllU8 then
		return compileAllU8Struct(keys, template)
	end
	return compileUnrolledGeneral(keys, encoders, decoders, template, fixedSize, minSize, hasInstance)
end

function Structs.compileUnion(tagField: string, names: { string }, variantCodecs: { any })
	local count = #names
	local nameToIdx: { [string]: number } = {}
	local encoders: { [number]: any } = {}
	local decoders: { [number]: any } = {}
	local unitTemplates: { [number]: any } = {}

	local sharedFixed: number? = nil
	local firstFixed = true
	local minVariantSize = math.huge
	local hasInstance = false

	for i = 1, count do
		local idx = i - 1
		local vName = names[i]
		nameToIdx[vName] = idx
		local vc = variantCodecs[i]
		if vc == false then
			unitTemplates[idx] = { [tagField] = vName }
			if firstFixed then
				sharedFixed = 0
				firstFixed = false
			elseif sharedFixed ~= 0 then
				sharedFixed = nil
			end
			minVariantSize = 0
		else
			encoders[idx] = vc.encode
			decoders[idx] = vc.decode
			if firstFixed then
				sharedFixed = vc.fixedSize
				firstFixed = false
			elseif sharedFixed ~= vc.fixedSize then
				sharedFixed = nil
			end
			if vc.minSize < minVariantSize then
				minVariantSize = vc.minSize
			end
			if vc.hasInstance then
				hasInstance = true
			end
		end
	end

	return {
		fixedSize = if sharedFixed ~= nil then 1 + sharedFixed else nil,
		minSize = 1 + (if minVariantSize == math.huge then 0 else minVariantSize),
		hasInstance = hasInstance,
		encode = function(buf: buffer, off: number, val: any, instances: { any }): number
			if type(val) ~= "table" then
				error(`Celer: expected table for union, got {typeof(val)}`)
			end
			local tag = val[tagField]
			local idx = nameToIdx[tag]
			if idx == nil then
				error(`Celer: unknown union variant '{tostring(tag)}' for tag '{tagField}'`)
			end
			writeu8(buf, off, idx)
			local enc = encoders[idx]
			if enc == nil then
				return off + 1
			end
			return enc(buf, off + 1, val, instances)
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
			if off + 1 > limit then
				error("Celer: buffer underrun")
			end
			local idx = readu8(buf, off)
			local dec = decoders[idx]
			if dec ~= nil then
				return dec(buf, off + 1, limit, instances)
			end
			local ut = unitTemplates[idx]
			if ut ~= nil then
				return tableClone(ut), off + 1
			end
			error(`Celer: invalid union tag index {idx}`)
		end,
	}
end

-- Fast array-of-all-u8-struct codec (e.g. Entities: 100 structs of 6 u8 fields).
function Structs.compileU8StructArray(structCodec: any, config: any, hints: any, maxLenOverride: number?)
	local keys: { string } = structCodec.keys
	local fieldCount = #keys
	local template = structCodec.template
	local maxArrayLen = math.min(maxLenOverride or config.MaxArrayLength, 65535)
	if structCodec.compiled ~= nil then
		-- Collections checks the minimum length around this codec.
		local made = structCodec.compiled.makeU8Array(maxArrayLen, 0, hints)
		return {
			fixedSize = nil,
			minSize = 2,
			hasInstance = false,
			sizeFn = made.sizeFn,
			encode = made.encode,
			decode = made.decode,
		}
	end
	local useLutEncode = hints.useLutForU8StructEncode == true
	local useStrByteDecode = hints.useStrByteForU8StructDecode == true

	local k1: string, k2: string, k3: string, k4: string, k5: string, k6: string =
		keys[1], keys[2], keys[3], keys[4], keys[5], keys[6]

	-- Six-field rows without type() calls: bit32 ops truncate floats and raise on
	-- non-numbers, and `encodeLoop` redoes bad rows with the checked loop.
	local function writeUsualRowsNative(buf: buffer, o: number, val: { any }, n: number): number
		writeu16(buf, o, n)
		o += 2
		local lk1: string, lk2: string, lk3: string, lk4: string, lk5: string, lk6: string = k1, k2, k3, k4, k5, k6
		for i = 1, n do
			local item = val[i]
			local v1 = item[lk1]
			if not (v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, lk1) end
			local v2 = item[lk2]
			if not (v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, lk2) end
			local v3 = item[lk3]
			if not (v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, lk3) end
			local v4 = item[lk4]
			if not (v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, lk4) end
			local v5 = item[lk5]
			if not (v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, lk5) end
			local v6 = item[lk6]
			if not (v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, lk6) end
			writeu32(buf, o, bor(v1, lshift(v2, 8), lshift(v3, 16), lshift(v4, 24)))
			writeu16(buf, o + 4, bor(v5, lshift(v6, 8)))
			o += 6
		end
		return o
	end

	-- LUT-packed 6-u8 rows (6 writeu32 per 4 structs): skips clamping comparisons
	-- when all fields are integers 0..255; bad/fractional/OOB values raise and fall back.
	local function writeUsualRowsLut(buf: buffer, o: number, val: { any }, n: number): number
		writeu16(buf, o, n)
		o += 2
		local lk1: string, lk2: string, lk3: string, lk4: string, lk5: string, lk6: string = k1, k2, k3, k4, k5, k6
		local b0, b1, b2, b3 = U8_B0, U8_B1, U8_B2, U8_B3
		local n4 = n - (n % 4)
		for i = 1, n4, 4 do
			local a, b, c, d = val[i], val[i + 1], val[i + 2], val[i + 3]
			writeu32(buf, o, b0[a[lk1]] + b1[a[lk2]] + b2[a[lk3]] + b3[a[lk4]])
			writeu32(buf, o + 4, b0[a[lk5]] + b1[a[lk6]] + b2[b[lk1]] + b3[b[lk2]])
			writeu32(buf, o + 8, b0[b[lk3]] + b1[b[lk4]] + b2[b[lk5]] + b3[b[lk6]])
			writeu32(buf, o + 12, b0[c[lk1]] + b1[c[lk2]] + b2[c[lk3]] + b3[c[lk4]])
			writeu32(buf, o + 16, b0[c[lk5]] + b1[c[lk6]] + b2[d[lk1]] + b3[d[lk2]])
			writeu32(buf, o + 20, b0[d[lk3]] + b1[d[lk4]] + b2[d[lk5]] + b3[d[lk6]])
			o += 24
		end
		for i = n4 + 1, n do
			local a = val[i]
			writeu32(buf, o, b0[a[lk1]] + b1[a[lk2]] + b2[a[lk3]] + b3[a[lk4]])
			writeu16(buf, o + 4, b0[a[lk5]] + b1[a[lk6]])
			o += 6
		end
		return o
	end

	local function writeChecked6(buf: buffer, o: number, val: { any }, n: number): number
		local lk1: string, lk2: string, lk3: string, lk4: string, lk5: string, lk6: string = k1, k2, k3, k4, k5, k6
		for i = 1, n do
			local item = val[i]
			if type(item) ~= "table" then
				error(`Celer: expected table for struct, got {typeof(item)}`)
			end
			local v1 = item[lk1]
			if not (type(v1) == "number" and v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, lk1) end
			local v2 = item[lk2]
			if not (type(v2) == "number" and v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, lk2) end
			local v3 = item[lk3]
			if not (type(v3) == "number" and v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, lk3) end
			local v4 = item[lk4]
			if not (type(v4) == "number" and v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, lk4) end
			local v5 = item[lk5]
			if not (type(v5) == "number" and v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, lk5) end
			local v6 = item[lk6]
			if not (type(v6) == "number" and v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, lk6) end
			writeu8(buf, o, v1)
			writeu8(buf, o + 1, v2)
			writeu8(buf, o + 2, v3)
			writeu8(buf, o + 3, v4)
			writeu8(buf, o + 4, v5)
			writeu8(buf, o + 5, v6)
			o += 6
		end
		return o
	end

	-- A sized write has already validated a plain outer array. The rows
	-- can still have metamethods. Return the status of the existing protected
	-- writes to the queue so it need not nest another pcall around them.
	local function tryRows6(buf: buffer, off: number, val: any, count: number?): (boolean, any)
		local n = count or rawlen(val)
		local ok, last = pcall(if useLutEncode then writeUsualRowsLut else writeUsualRowsNative, buf, off, val, n)
		if ok or (type(last) == "string" and stringFind(last, "buffer access out of bounds", 1, true) ~= nil) then
			return ok, last
		end
		return pcall(writeChecked6, buf, off + 2, val, n)
	end

	local function encode(buf: buffer, off: number, val: any): number
		if type(val) ~= "table" then
			error(`Celer: expected table for array, got {typeof(val)}`)
		end
		local n = #val
		if n > maxArrayLen then
			error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
		end
		if fieldCount == 6 then
			local ok, last = tryRows6(buf, off, val, n)
			if not ok then
				error(last, 0)
			end
			return last
		end
		writeu16(buf, off, n)
		local o = off + 2
		for i = 1, n do
			local item = val[i]
			if type(item) ~= "table" then
				error(`Celer: expected table for struct, got {typeof(item)}`)
			end
			for f = 1, fieldCount do
				local k = keys[f]
				local v = item[k]
				if not (type(v) == "number" and v >= 0 and v <= 255) then
					v = slowClampU8(v, k)
				end
				writeu8(buf, o + f - 1, v)
			end
			o += fieldCount
		end
		return o
	end

	local function decodeStrByte(buf: buffer, off: number, limit: number): ({ any }, number)
		if off + 2 > limit then
			error("Celer: buffer underrun")
		end
		local count = readu16(buf, off)
		if count > maxArrayLen then
			error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
		end
		local o = off + 2
		local totalBytes = count * 6
		if o + totalBytes > limit then
			error("Celer: buffer underrun")
		end
		if count == 0 then
			return {}, o
		end
		local raw = readstring(buf, o, totalBytes)
		local p = 1
		local out = tableCreate(count)
		local lk1: string, lk2: string, lk3: string, lk4: string, lk5: string, lk6: string, ltmpl =
			k1, k2, k3, k4, k5, k6, template
		local n5 = count - (count % 5)
		for i = 1, n5, 5 do
			local a1, a2, a3, a4, a5, a6,
				b1, b2, b3, b4, b5, b6,
				c1, c2, c3, c4, c5, c6,
				d1, d2, d3, d4, d5, d6,
				e1, e2, e3, e4, e5, e6 = stringByte(raw, p, p + 29)
			local t1 = tableClone(ltmpl); t1[lk1] = a1; t1[lk2] = a2; t1[lk3] = a3; t1[lk4] = a4; t1[lk5] = a5; t1[lk6] = a6; out[i] = t1
			local t2 = tableClone(ltmpl); t2[lk1] = b1; t2[lk2] = b2; t2[lk3] = b3; t2[lk4] = b4; t2[lk5] = b5; t2[lk6] = b6; out[i + 1] = t2
			local t3 = tableClone(ltmpl); t3[lk1] = c1; t3[lk2] = c2; t3[lk3] = c3; t3[lk4] = c4; t3[lk5] = c5; t3[lk6] = c6; out[i + 2] = t3
			local t4 = tableClone(ltmpl); t4[lk1] = d1; t4[lk2] = d2; t4[lk3] = d3; t4[lk4] = d4; t4[lk5] = d5; t4[lk6] = d6; out[i + 3] = t4
			local t5 = tableClone(ltmpl); t5[lk1] = e1; t5[lk2] = e2; t5[lk3] = e3; t5[lk4] = e4; t5[lk5] = e5; t5[lk6] = e6; out[i + 4] = t5
			p += 30
		end
		for i = n5 + 1, count do
			local a1, a2, a3, a4, a5, a6 = stringByte(raw, p, p + 5)
			local t1 = tableClone(ltmpl)
			t1[lk1] = a1; t1[lk2] = a2; t1[lk3] = a3; t1[lk4] = a4; t1[lk5] = a5; t1[lk6] = a6
			out[i] = t1
			p += 6
		end
		return out, o + totalBytes
	end

	local function decodeLoop(buf: buffer, off: number, limit: number): ({ any }, number)
		if off + 2 > limit then
			error("Celer: buffer underrun")
		end
		local count = readu16(buf, off)
		if count > maxArrayLen then
			error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
		end
		local o = off + 2
		local totalBytes = count * fieldCount
		if o + totalBytes > limit then
			error("Celer: buffer underrun")
		end
		local out = tableCreate(count)
		if fieldCount == 6 then
			local lk1: string, lk2: string, lk3: string, lk4: string, lk5: string, lk6: string, ltmpl =
				k1, k2, k3, k4, k5, k6, template
			for i = 1, count do
				local obj = tableClone(ltmpl)
				obj[lk1] = readu8(buf, o)
				obj[lk2] = readu8(buf, o + 1)
				obj[lk3] = readu8(buf, o + 2)
				obj[lk4] = readu8(buf, o + 3)
				obj[lk5] = readu8(buf, o + 4)
				obj[lk6] = readu8(buf, o + 5)
				out[i] = obj
				o += 6
			end
			return out, o
		end
		for i = 1, count do
			local obj = tableClone(template)
			for f = 1, fieldCount do
				obj[keys[f]] = readu8(buf, o + f - 1)
			end
			out[i] = obj
			o += fieldCount
		end
		return out, o
	end

	local useStrDec = fieldCount == 6 and useStrByteDecode

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = false,
		sizeFn = function(val: any)
			if type(val) == "table" then
				local n = #val
				if n <= maxArrayLen then
					return 2 + n * fieldCount, false, if fieldCount == 6 and getmetatable(val) == nil then tryRows6 else nil
				end
			end
			return nil, nil, nil
		end,
		encode = encode,
		decode = if useStrDec then decodeStrByte else decodeLoop,
	}
end

return Structs
