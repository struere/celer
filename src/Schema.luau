--!optimize 2
-- Runtime schema descriptors, validation, canonicalization, and hashing.

local Config = require(script.Parent.Config)

local Schema = {}

-- Private marker key so struct fields (even "type" or "kind") cannot collide with schema metadata.
local SCHEMA_KEY = {}
Schema.KEY = SCHEMA_KEY

local Data = {}
Schema.Data = Data

local PRIMITIVE_TAGS: { [string]: string } = {
	NumberU8 = "u8",
	NumberU16 = "u16",
	NumberU32 = "u32",
	NumberI8 = "i8",
	NumberI16 = "i16",
	NumberI32 = "i32",
	NumberF32 = "f32",
	NumberF64 = "f64",
	Boolean = "bool",
	String = "str",
	Buffer = "buf",
	Vector3F32 = "v3",
	Vector2F32 = "v2",
	CFrameF32 = "cf",
	Instance = "inst",
	EnumItem = "enum",
	Color3 = "color3",
	Color3F32 = "color3f32",
	BrickColor = "brickcolor",
	UDim = "udim",
	UDim2 = "udim2",
	NumberRange = "numrange",
	Rect = "rect",
	Vector3int16 = "v3i16",
	Vector2int16 = "v2i16",
	Region3int16 = "r3i16",
	Faces = "faces",
	Axes = "axes",
	NumberF16 = "f16",
	Vector3F16 = "v3f16",
	Vector2F16 = "v2f16",
	CFrameF16 = "cff16",
}

for name, tag in PRIMITIVE_TAGS do
	Data[name] = table.freeze({
		[SCHEMA_KEY] = tag,
	})
end

local function isDescriptor(value: any): boolean
	return type(value) == "table" and value[SCHEMA_KEY] ~= nil
end

local function classifyInternal(schema: any, depth: number, maxDepth: number): (string, any, any)
	if depth > maxDepth then
		error("Celer: schema exceeds maximum nesting depth (possible cycle)")
	end
	if type(schema) ~= "table" then
		error(`Celer: invalid schema of type '{typeof(schema)}'`)
	end
	local tag = schema[SCHEMA_KEY]
	if tag ~= nil then
		return "descriptor", tag, nil
	end

	local firstKey, firstVal = next(schema)
	if firstKey == nil then
		error("Celer: empty table is not a valid schema")
	end

	-- Single-entry table: check array `{ T }` or map `{ [K] = V }`.
	if next(schema, firstKey) == nil then
		if firstKey == 1 then
			classifyInternal(firstVal, depth + 1, maxDepth)
			return "array", firstVal, nil
		end
		if type(firstKey) == "table" then
			classifyInternal(firstKey, depth + 1, maxDepth)
			classifyInternal(firstVal, depth + 1, maxDepth)
			return "map", firstKey, firstVal
		end
	end

	-- Otherwise all keys must be strings (struct).
	local keys = {}
	for k, v in schema do
		if type(k) ~= "string" then
			error(`Celer: invalid struct key of type '{typeof(k)}' (expected string)`)
		end
		classifyInternal(v, depth + 1, maxDepth)
		keys[#keys + 1] = k
	end
	table.sort(keys)
	return "struct", keys, nil
end

function Schema.isValid(schema: any): boolean
	local ok = pcall(classifyInternal, schema, 0, Config.MaxSchemaDepth)
	return ok
end

function Schema.classify(schema: any, maxDepth: number?): (string, any, any)
	return classifyInternal(schema, 0, maxDepth or Config.MaxSchemaDepth)
end

function Data.optional(inner: any): any
	classifyInternal(inner, 0, Config.MaxSchemaDepth)
	return table.freeze({
		[SCHEMA_KEY] = "optional",
		inner = inner,
	})
end

function Data.literal(...: any): any
	local count = select("#", ...)
	if count == 0 then
		error("Celer: Data.literal requires at least one option")
	end
	if count > 65536 then
		error("Celer: Data.literal supports at most 65536 options")
	end
	local values = table.create(count)
	local seen = {}
	for i = 1, count do
		local val = select(i, ...)
		if val == nil then
			error("Celer: Data.literal options cannot be nil")
		end
		if type(val) == "number" and val ~= val then
			error("Celer: Data.literal options cannot be NaN")
		end
		if seen[val] then
			error(`Celer: duplicate option '{tostring(val)}' in Data.literal`)
		end
		seen[val] = true
		values[i] = val
	end
	return table.freeze({
		[SCHEMA_KEY] = "literal",
		values = table.freeze(values),
	})
end

function Data.fixed(minVal: number, maxVal: number, bits: number?): any
	if type(minVal) ~= "number" or minVal ~= minVal or math.abs(minVal) == math.huge then
		error("Celer: Data.fixed min must be a finite number")
	end
	if type(maxVal) ~= "number" or maxVal ~= maxVal or math.abs(maxVal) == math.huge then
		error("Celer: Data.fixed max must be a finite number")
	end
	if minVal >= maxVal then
		error("Celer: Data.fixed requires min < max")
	end
	local b = if bits == nil then 16 else bits
	if b ~= 8 and b ~= 16 and b ~= 32 then
		error("Celer: Data.fixed bits must be 8, 16, or 32")
	end
	return table.freeze({
		[SCHEMA_KEY] = "fixed",
		min = minVal,
		max = maxVal,
		bits = b,
	})
end

local function canonicalizeInto(schema: any, parts: { string }, depth: number, maxDepth: number)
	local kind, a, b = classifyInternal(schema, depth, maxDepth)
	if kind == "descriptor" then
		if a == "optional" then
			parts[#parts + 1] = "opt("
			canonicalizeInto(schema.inner, parts, depth + 1, maxDepth)
			parts[#parts + 1] = ")"
		elseif a == "literal" then
			parts[#parts + 1] = "lit("
			local values = schema.values
			for i = 1, #values do
				if i > 1 then
					parts[#parts + 1] = ","
				end
				local v = values[i]
				parts[#parts + 1] = type(v)
				parts[#parts + 1] = ":"
				parts[#parts + 1] = tostring(v)
			end
			parts[#parts + 1] = ")"
		elseif a == "fixed" then
			parts[#parts + 1] = string.format("fixed(%.17g,%.17g,%d)", schema.min, schema.max, schema.bits)
		else
			parts[#parts + 1] = a
		end
	elseif kind == "array" then
		parts[#parts + 1] = "arr("
		canonicalizeInto(a, parts, depth + 1, maxDepth)
		parts[#parts + 1] = ")"
	elseif kind == "map" then
		parts[#parts + 1] = "map("
		canonicalizeInto(a, parts, depth + 1, maxDepth)
		parts[#parts + 1] = ","
		canonicalizeInto(b, parts, depth + 1, maxDepth)
		parts[#parts + 1] = ")"
	elseif kind == "struct" then
		parts[#parts + 1] = "struct("
		local keys = a :: { string }
		for i = 1, #keys do
			if i > 1 then
				parts[#parts + 1] = ","
			end
			local k = keys[i]
			parts[#parts + 1] = string.format("%q:", k)
			canonicalizeInto(schema[k], parts, depth + 1, maxDepth)
		end
		parts[#parts + 1] = ")"
	end
end

function Schema.canonicalize(schema: any, maxDepth: number?): string
	local parts = {}
	canonicalizeInto(schema, parts, 0, maxDepth or Config.MaxSchemaDepth)
	return table.concat(parts)
end

-- FNV-1a 32-bit hash over canonical schema tuple string.
local function fnv1a32(str: string): number
	local hash = 0x811C9DC5
	for i = 1, #str do
		hash = bit32.bxor(hash, string.byte(str, i))
		-- Multiply by FNV prime 0x01000193 (16777619) safely in 32-bit arithmetic.
		-- 0x01000193 = 2^24 + 2^8 + 2^7 + 2^4 + 2^1 + 1 = 16777216 + 403
		local lo = bit32.band(hash, 0xFFFF) * 403
		local hi = bit32.band(bit32.rshift(hash, 16) * 403 + hash * 256, 0xFFFF)
		hash = bit32.band(lo + bit32.lshift(hi, 16), 0xFFFFFFFF)
	end
	return hash
end

function Schema.hashSchemas(schemas: { any }, maxDepth: number?): string
	local parts = {}
	local limit = maxDepth or Config.MaxSchemaDepth
	for i = 1, #schemas do
		if i > 1 then
			parts[#parts + 1] = ";"
		end
		canonicalizeInto(schemas[i], parts, 0, limit)
	end
	local canonical = table.concat(parts)
	return string.format("%08x", fnv1a32(canonical))
end

function Schema.isDescriptor(value: any): boolean
	return isDescriptor(value)
end

return Schema
