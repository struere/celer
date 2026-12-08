--!native
--!optimize 2
-- String-keyed struct codecs with unrolled small field counts and table.clone templates.

local Structs = {}

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local writeu16 = buffer.writeu16
local readu16 = buffer.readu16
local writestring = buffer.writestring
local tableClone = table.clone
local tableCreate = table.create
local tableUnpack = table.unpack
local stringChar = string.char
local clamp = math.clamp

local SLICE_MAX_BYTES = 4096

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

function Structs.compile(keys: { string }, fieldCodecs: { any }, tagField: string?, tagValue: string?)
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
	local useStringWrite = hints.useStringForU8StructArray == true

	local k1, k2, k3, k4, k5, k6 = keys[1], keys[2], keys[3], keys[4], keys[5], keys[6]

	-- Six-field rows without type() calls: the range comparisons already raise on
	-- anything that is not a number, and `encodeLoop` then redoes the array with
	-- the checked loop to report it. About a fifth faster in Studio.
	local function writeUsualRows(buf: buffer, o: number, val: { any }, n: number): number
		for i = 1, n do
			local item = val[i]
			local v1 = item[k1]
			if not (v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, k1) end
			local v2 = item[k2]
			if not (v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, k2) end
			local v3 = item[k3]
			if not (v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, k3) end
			local v4 = item[k4]
			if not (v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, k4) end
			local v5 = item[k5]
			if not (v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, k5) end
			local v6 = item[k6]
			if not (v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, k6) end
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
		if fieldCount == 6 then
			local ok, last = pcall(writeUsualRows, buf, o, val, n)
			if ok then
				return last
			end
			for i = 1, n do
				local item = val[i]
				if type(item) ~= "table" then
					error(`Celer: expected table for struct, got {typeof(item)}`)
				end
				local v1 = item[k1]
				if not (type(v1) == "number" and v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, k1) end
				local v2 = item[k2]
				if not (type(v2) == "number" and v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, k2) end
				local v3 = item[k3]
				if not (type(v3) == "number" and v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, k3) end
				local v4 = item[k4]
				if not (type(v4) == "number" and v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, k4) end
				local v5 = item[k5]
				if not (type(v5) == "number" and v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, k5) end
				local v6 = item[k6]
				if not (type(v6) == "number" and v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, k6) end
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

	local scratch = tableCreate(SLICE_MAX_BYTES)
	local function encodeString(buf: buffer, off: number, val: any): number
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
		local maxPerSlice = math.max(1, math.floor(SLICE_MAX_BYTES / fieldCount))
		local idx = 1
		while idx <= n do
			local endIdx = math.min(n, idx + maxPerSlice - 1)
			local sCount = 0
			local canChar = true
			if fieldCount == 6 then
				for i = idx, endIdx do
					local item = val[i]
					if type(item) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(item)}`)
					end
					local v1 = item[k1]
					if not (type(v1) == "number" and v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, k1) end
					local v2 = item[k2]
					if not (type(v2) == "number" and v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, k2) end
					local v3 = item[k3]
					if not (type(v3) == "number" and v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, k3) end
					local v4 = item[k4]
					if not (type(v4) == "number" and v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, k4) end
					local v5 = item[k5]
					if not (type(v5) == "number" and v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, k5) end
					local v6 = item[k6]
					if not (type(v6) == "number" and v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, k6) end
					scratch[sCount + 1] = v1
					scratch[sCount + 2] = v2
					scratch[sCount + 3] = v3
					scratch[sCount + 4] = v4
					scratch[sCount + 5] = v5
					scratch[sCount + 6] = v6
					sCount += 6
				end
			else
				for i = idx, endIdx do
					local item = val[i]
					if type(item) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(item)}`)
					end
					for f = 1, fieldCount do
						sCount += 1
						local k = keys[f]
						local v = item[k]
						if not (type(v) == "number" and v >= 0 and v <= 255) then
							v = slowClampU8(v, k)
						end
						scratch[sCount] = v
					end
				end
			end
			if canChar and sCount > 0 then
				local chunk = stringChar(tableUnpack(scratch, 1, sCount))
				writestring(buf, o, chunk, sCount)
				o += sCount
			end
			idx = endIdx + 1
		end
		return o
	end

	local function decode(buf: buffer, off: number, limit: number): ({ any }, number)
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
			for i = 1, count do
				local obj = tableClone(template)
				obj[k1] = readu8(buf, o)
				obj[k2] = readu8(buf, o + 1)
				obj[k3] = readu8(buf, o + 2)
				obj[k4] = readu8(buf, o + 3)
				obj[k5] = readu8(buf, o + 4)
				obj[k6] = readu8(buf, o + 5)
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

	return {
		fixedSize = nil,
		minSize = 2,
		hasInstance = false,
		encode = if useStringWrite then encodeString else encodeLoop,
		decode = decode,
	}
end

return Structs
