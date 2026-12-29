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
	VarUInt32 = "varu32",
	VarInt32 = "vari32",
}

for name, tag in PRIMITIVE_TAGS do
	Data[name] = table.freeze({
		[SCHEMA_KEY] = tag,
	})
end

-- Any value Data.Any can carry, each with its own type tag.
Data.Any = table.freeze({
	[SCHEMA_KEY] = "any",
})

local MAX_LISTED_ENUMS = 64

-- Data.Any with options. `enums` lists Enum objects (Enum.KeyCode, ...) whose
-- items are sent as 3 bytes, a tag and the item's Value, instead of by name.
-- Both sides must list the same enums in the same order: the list is part of
-- the schema.
-- `unsupported = "nil"` sends a value Data.Any has no form for (a function, a
-- thread, a datatype such as SecurityCapabilities) as nil, and leaves out a
-- table pair whose key is one, as a RemoteEvent does, instead of raising. It
-- changes only what the sender writes, so it is not part of the schema.
local UNSUPPORTED_MODES = { error = true, ["nil"] = true }

function Data.any(options: { enums: { any }?, unsupported: ("error" | "nil")? }): any
	if type(options) ~= "table" then
		error("Celer: Data.any expects an options table", 2)
	end
	for key in options do
		if key ~= "enums" and key ~= "unsupported" then
			error(`Celer: unknown Data.any option '{tostring(key)}'`, 2)
		end
	end
	local unsupported = options.unsupported
	if unsupported ~= nil and not UNSUPPORTED_MODES[unsupported] then
		error(`Celer: Data.any unsupported must be "error" or "nil", got {tostring(unsupported)}`, 2)
	end
	local sendNil = unsupported == "nil"
	local enums = options.enums
	if enums == nil then
		if not sendNil then
			return Data.Any
		end
		return table.freeze({
			[SCHEMA_KEY] = "any",
			unsupportedNil = true,
		})
	end
	if type(enums) ~= "table" or #enums == 0 or #enums > MAX_LISTED_ENUMS then
		error(`Celer: Data.any enums must be a list of 1..{MAX_LISTED_ENUMS} Enums`, 2)
	end
	local count = 0
	for _ in enums do
		count += 1
	end
	if count ~= #enums then
		error("Celer: Data.any enums must be a list without gaps", 2)
	end
	local objects = table.create(count)
	local names = table.create(count)
	local seen: { [string]: boolean } = {}
	for i = 1, count do
		local enumObject = enums[i]
		if typeof(enumObject) ~= "Enum" then
			error(`Celer: Data.any enums[{i}] must be an Enum such as Enum.KeyCode, got {typeof(enumObject)}`, 2)
		end
		local name = (string.gsub(tostring(enumObject), "^Enum%.", ""))
		if seen[name] then
			error(`Celer: Data.any lists Enum.{name} twice`, 2)
		end
		seen[name] = true
		objects[i] = enumObject
		names[i] = name
	end
	return table.freeze({
		[SCHEMA_KEY] = "any",
		enums = table.freeze(objects),
		enumNames = table.freeze(names),
		unsupportedNil = if sendNil then true else nil,
	})
end

local function isDescriptor(value: any): boolean
	return type(value) == "table" and value[SCHEMA_KEY] ~= nil
end

local function classifyNode(schema: any, depth: number, maxDepth: number): (string, any, any)
	if depth > maxDepth then
		error("Celer: schema exceeds maximum nesting depth (possible cycle)", 0)
	end
	if type(schema) ~= "table" then
		error(`Celer: invalid schema of type '{typeof(schema)}'`, 0)
	end
	local tag = schema[SCHEMA_KEY]
	if tag ~= nil then
		return "descriptor", tag, nil
	end

	local firstKey, firstVal = next(schema)
	if firstKey == nil then
		error("Celer: empty table is not a valid schema", 0)
	end

	-- Single-entry table: check array `{ T }` or map `{ [K] = V }`.
	if next(schema, firstKey) == nil then
		if firstKey == 1 then
			return "array", firstVal, nil
		end
		if type(firstKey) == "table" then
			return "map", firstKey, firstVal
		end
	end

	-- Otherwise all keys must be strings (struct).
	local keys = {}
	for k in schema do
		if type(k) ~= "string" then
			error(`Celer: invalid struct key of type '{typeof(k)}' (expected string)`, 0)
		end
		keys[#keys + 1] = k
	end
	table.sort(keys)
	return "struct", keys, nil
end

local function validateSubtree(
	schema: any,
	depth: number,
	maxDepth: number,
	visiting: { [any]: boolean },
	heights: { [any]: number }
): number
	if depth > maxDepth then
		error("Celer: schema exceeds maximum nesting depth (possible cycle)", 0)
	end
	if type(schema) ~= "table" then
		error(`Celer: invalid schema of type '{typeof(schema)}'`, 0)
	end
	if schema[SCHEMA_KEY] ~= nil then
		return 0
	end
	if visiting[schema] then
		error("Celer: schema exceeds maximum nesting depth (possible cycle)", 0)
	end
	local cached = heights[schema]
	if cached ~= nil then
		if depth + cached > maxDepth then
			error("Celer: schema exceeds maximum nesting depth (possible cycle)", 0)
		end
		return cached
	end

	local firstKey, firstVal = next(schema)
	if firstKey == nil then
		error("Celer: empty table is not a valid schema", 0)
	end

	visiting[schema] = true
	local h = 0
	if next(schema, firstKey) == nil then
		if firstKey == 1 then
			h = 1 + validateSubtree(firstVal, depth + 1, maxDepth, visiting, heights)
		elseif type(firstKey) == "table" then
			local hk = validateSubtree(firstKey, depth + 1, maxDepth, visiting, heights)
			local hv = validateSubtree(firstVal, depth + 1, maxDepth, visiting, heights)
			h = 1 + (if hk > hv then hk else hv)
		end
	end
	if h == 0 then
		local maxChild = 0
		for k, v in schema do
			if type(k) ~= "string" then
				error(`Celer: invalid struct key of type '{typeof(k)}' (expected string)`, 0)
			end
			local ch = validateSubtree(v, depth + 1, maxDepth, visiting, heights)
			if ch > maxChild then
				maxChild = ch
			end
		end
		h = 1 + maxChild
	end
	visiting[schema] = nil
	heights[schema] = h
	return h
end

local function classifyInternal(schema: any, depth: number, maxDepth: number): (string, any, any)
	local kind, a, b = classifyNode(schema, depth, maxDepth)
	if kind == "descriptor" then
		return kind, a, b
	end
	local visiting: { [any]: boolean } = { [schema] = true }
	local heights: { [any]: number } = {}
	if kind == "array" then
		validateSubtree(a, depth + 1, maxDepth, visiting, heights)
	elseif kind == "map" then
		validateSubtree(a, depth + 1, maxDepth, visiting, heights)
		validateSubtree(b, depth + 1, maxDepth, visiting, heights)
	elseif kind == "struct" then
		for _, k in a :: { string } do
			validateSubtree(schema[k], depth + 1, maxDepth, visiting, heights)
		end
	end
	return kind, a, b
end

function Schema.isValid(schema: any): boolean
	local ok = pcall(classifyInternal, schema, 0, Config.MaxSchemaDepth)
	return ok
end

function Schema.classify(schema: any, maxDepth: number?): (string, any, any)
	return classifyInternal(schema, 0, maxDepth or Config.MaxSchemaDepth)
end

function Data.optional(inner: any): any
	local ok, problem = pcall(classifyInternal, inner, 0, Config.MaxSchemaDepth)
	if not ok then
		error(problem, 2)
	end
	return table.freeze({
		[SCHEMA_KEY] = "optional",
		inner = inner,
	})
end

function Data.literal(...: any): any
	local count = select("#", ...)
	if count == 0 then
		error("Celer: Data.literal requires at least one option", 2)
	end
	if count > 65536 then
		error("Celer: Data.literal supports at most 65536 options", 2)
	end
	local values = table.create(count)
	local seen = {}
	for i = 1, count do
		local val = select(i, ...)
		if val == nil then
			error("Celer: Data.literal options cannot be nil", 2)
		end
		if type(val) == "number" and val ~= val then
			error("Celer: Data.literal options cannot be NaN", 2)
		end
		if seen[val] then
			error(`Celer: duplicate option '{tostring(val)}' in Data.literal`, 2)
		end
		seen[val] = true
		values[i] = val
	end
	return table.freeze({
		[SCHEMA_KEY] = "literal",
		values = table.freeze(values),
	})
end

-- Named booleans sent as packed bits; the order of the names is the wire order.
function Data.flags(...: string): any
	local count = select("#", ...)
	if count == 0 or count > 32 then
		error("Celer: Data.flags requires 1..32 names", 2)
	end
	local names = table.create(count)
	local seen: { [string]: boolean } = {}
	for i = 1, count do
		local name: any = select(i, ...)
		if type(name) ~= "string" or name == "" then
			error("Celer: Data.flags names must be non-empty strings", 2)
		end
		if seen[name] then
			error(`Celer: duplicate name '{name}' in Data.flags`, 2)
		end
		seen[name] = true
		names[i] = name
	end
	return table.freeze({
		[SCHEMA_KEY] = "flags",
		names = table.freeze(names),
	})
end

local function isNonNegInt(v: any): boolean
	return type(v) == "number" and v >= 0 and v == math.floor(v) and v ~= math.huge
end

function Data.fixed(minVal: number, maxVal: number, bits: number?): any
	if type(minVal) ~= "number" or minVal ~= minVal or math.abs(minVal) == math.huge then
		error("Celer: Data.fixed min must be a finite number", 2)
	end
	if type(maxVal) ~= "number" or maxVal ~= maxVal or math.abs(maxVal) == math.huge then
		error("Celer: Data.fixed max must be a finite number", 2)
	end
	if minVal >= maxVal then
		error("Celer: Data.fixed requires min < max", 2)
	end
	local b = if bits == nil then 16 else bits
	if b ~= 8 and b ~= 16 and b ~= 32 then
		error("Celer: Data.fixed bits must be 8, 16, or 32", 2)
	end
	local maxInt = if b == 8 then 255 elseif b == 16 then 65535 else 4294967295
	local span = maxVal - minVal
	local scale = maxInt / span
	local invScale = span / maxInt
	if span == math.huge or scale == math.huge or invScale == 0 then
		error("Celer: Data.fixed range cannot be represented finitely", 2)
	end
	return table.freeze({
		[SCHEMA_KEY] = "fixed",
		min = minVal,
		max = maxVal,
		bits = b,
	})
end

function Data.string(maxLen: number): any
	if not isNonNegInt(maxLen) then
		error("Celer: Data.string maxLen must be a non-negative integer", 2)
	end
	return table.freeze({
		[SCHEMA_KEY] = "bstr",
		maxLen = maxLen,
	})
end

function Data.buffer(maxLen: number): any
	if not isNonNegInt(maxLen) then
		error("Celer: Data.buffer maxLen must be a non-negative integer", 2)
	end
	return table.freeze({
		[SCHEMA_KEY] = "bbuf",
		maxLen = maxLen,
	})
end

function Data.array(elemSchema: any, maxLen: number, minLen: number?): any
	local ok, problem = pcall(classifyInternal, elemSchema, 0, Config.MaxSchemaDepth)
	if not ok then
		error(problem, 2)
	end
	if not isNonNegInt(maxLen) or maxLen > 65535 then
		error("Celer: Data.array maxLen must be an integer in 0..65535", 2)
	end
	local minL = if minLen == nil then 0 else minLen
	if not isNonNegInt(minL) or minL > maxLen then
		error("Celer: Data.array minLen must be an integer in 0..maxLen", 2)
	end
	return table.freeze({
		[SCHEMA_KEY] = "barr",
		elem = elemSchema,
		minLen = minL,
		maxLen = maxLen,
	})
end

function Data.map(keySchema: any, valSchema: any, maxLen: number): any
	local ok, problem = pcall(classifyInternal, keySchema, 0, Config.MaxSchemaDepth)
	if not ok then
		error(problem, 2)
	end
	local ok, problem = pcall(classifyInternal, valSchema, 0, Config.MaxSchemaDepth)
	if not ok then
		error(problem, 2)
	end
	if not isNonNegInt(maxLen) or maxLen > 65535 then
		error("Celer: Data.map maxLen must be an integer in 0..65535", 2)
	end
	return table.freeze({
		[SCHEMA_KEY] = "bmap",
		key = keySchema,
		val = valSchema,
		maxLen = maxLen,
	})
end

function Data.tuple(...: any): any
	local count = select("#", ...)
	if count == 0 then
		error("Celer: Data.tuple requires at least one schema", 2)
	end
	local items = table.create(count)
	for i = 1, count do
		local item = select(i, ...)
		local ok, problem = pcall(classifyInternal, item, 0, Config.MaxSchemaDepth)
		if not ok then
			error(problem, 2)
		end
		items[i] = item
	end
	return table.freeze({
		[SCHEMA_KEY] = "tuple",
		items = table.freeze(items),
	})
end

function Data.union(tagField: string, variants: { [string]: any }): any
	if type(tagField) ~= "string" or #tagField == 0 then
		error("Celer: Data.union tagField must be a non-empty string", 2)
	end
	if type(variants) ~= "table" then
		error("Celer: Data.union variants must be a table", 2)
	end
	local names = {}
	local cleanVariants: { [string]: any } = {}
	for vName, vSchema in variants do
		if type(vName) ~= "string" then
			error(`Celer: Data.union variant key must be string, got {typeof(vName)}`, 2)
		end
		if type(vSchema) ~= "table" or vSchema[SCHEMA_KEY] ~= nil then
			error(`Celer: Data.union variant '{vName}' must be a struct table or empty table`, 2)
		end
		for fk, fv in vSchema do
			if type(fk) ~= "string" then
				error(`Celer: Data.union variant '{vName}' has non-string key`, 2)
			end
			if fk == tagField then
				error(`Celer: Data.union variant '{vName}' field collides with tagField '{tagField}'`, 2)
			end
			local ok, problem = pcall(classifyInternal, fv, 1, Config.MaxSchemaDepth)
			if not ok then
				error(problem, 2)
			end
		end
		names[#names + 1] = vName
		cleanVariants[vName] = vSchema
	end
	if #names == 0 or #names > 256 then
		error("Celer: Data.union requires 1..256 variants", 2)
	end
	table.sort(names)
	return table.freeze({
		[SCHEMA_KEY] = "union",
		tagField = tagField,
		names = table.freeze(names),
		variants = table.freeze(cleanVariants),
	})
end

-- Schemas that only make sense around a whole argument, not as one choice.
local NOT_VARIANTS: { [string]: string } = {
	optional = "wrap the whole Data.oneOf in Data.optional instead",
	oneof = "list its variants in this Data.oneOf instead",
	columns = "it is a receive mode for a whole argument",
	refilled = "it is a receive mode for a whole argument",
	view = "it is a receive mode for a whole argument",
}

-- One of several schemas, chosen per value and sent with a 1-byte index. See
-- Codecs/Dynamic.luau for how a value picks its variant.
function Data.oneOf(...: any): any
	local count = select("#", ...)
	if count < 2 or count > 256 then
		error("Celer: Data.oneOf requires 2..256 variants", 2)
	end
	local variants = table.create(count)
	for i = 1, count do
		local variant = select(i, ...)
		local ok, kind, tag = pcall(classifyInternal, variant, 1, Config.MaxSchemaDepth)
		if not ok then
			error(kind, 2)
		end
		if kind == "descriptor" then
			local reason = NOT_VARIANTS[tag]
			if reason ~= nil then
				error(`Celer: Data.oneOf variant {i} cannot be '{tag}': {reason}`, 2)
			end
			if tag == "any" and i ~= count then
				error("Celer: Data.Any must be the last Data.oneOf variant", 2)
			end
		end
		variants[i] = variant
	end
	return table.freeze({
		[SCHEMA_KEY] = "oneof",
		variants = table.freeze(variants),
	})
end

function Data.columns(structSchema: any, maxLen: number?): any
	local ok, kind, keys = pcall(classifyInternal, structSchema, 0, Config.MaxSchemaDepth)
	if not ok then
		error(kind, 2)
	end
	if kind ~= "struct" then
		error("Celer: Data.columns requires a string-keyed struct schema", 2)
	end
	if maxLen ~= nil and (not isNonNegInt(maxLen) or maxLen > 65535) then
		error("Celer: Data.columns maxLen must be an integer in 0..65535", 2)
	end
	return table.freeze({
		[SCHEMA_KEY] = "columns",
		struct = structSchema,
		keys = table.freeze(keys),
		maxLen = maxLen,
	})
end

function Data.refilled(innerSchema: any): any
	local ok, kind, a = pcall(classifyInternal, innerSchema, 0, Config.MaxSchemaDepth)
	if not ok then
		error(kind, 2)
	end
	if kind == "struct" then
		return table.freeze({
			[SCHEMA_KEY] = "refilled",
			inner = innerSchema,
			mode = "struct",
			struct = innerSchema,
		})
	elseif kind == "array" then
		local ok, elemKind = pcall(classifyInternal, a, 1, Config.MaxSchemaDepth)
		if not ok then
			error(elemKind, 2)
		end
		if elemKind ~= "struct" then
			error("Celer: Data.refilled array element must be a struct schema", 2)
		end
		return table.freeze({
			[SCHEMA_KEY] = "refilled",
			inner = innerSchema,
			mode = "array",
			struct = a,
			minLen = 0,
			maxLen = nil,
		})
	elseif kind == "descriptor" and a == "barr" then
		local ok, elemKind = pcall(classifyInternal, innerSchema.elem, 1, Config.MaxSchemaDepth)
		if not ok then
			error(elemKind, 2)
		end
		if elemKind ~= "struct" then
			error("Celer: Data.refilled array element must be a struct schema", 2)
		end
		return table.freeze({
			[SCHEMA_KEY] = "refilled",
			inner = innerSchema,
			mode = "array",
			struct = innerSchema.elem,
			minLen = innerSchema.minLen,
			maxLen = innerSchema.maxLen,
		})
	end
	error("Celer: Data.refilled requires a struct or array-of-struct schema", 2)
end

function Data.view(structSchema: any, maxLen: number?): any
	local ok, kind, keys = pcall(classifyInternal, structSchema, 0, Config.MaxSchemaDepth)
	if not ok then
		error(kind, 2)
	end
	if kind ~= "struct" then
		error("Celer: Data.view requires a fixed-size struct schema", 2)
	end
	if maxLen ~= nil and (not isNonNegInt(maxLen) or maxLen > 65535) then
		error("Celer: Data.view maxLen must be an integer in 0..65535", 2)
	end
	return table.freeze({
		[SCHEMA_KEY] = "view",
		struct = structSchema,
		keys = table.freeze(keys),
		maxLen = maxLen,
	})
end

type CanonEntry = { s: string, h: number }

local function canonicalizeInto(schema: any, parts: { string }, depth: number, maxDepth: number, memo: { [any]: CanonEntry }): number
	if depth > maxDepth then
		error("Celer: schema exceeds maximum nesting depth (possible cycle)", 0)
	end
	if type(schema) == "table" then
		local cached = memo[schema]
		if cached ~= nil then
			if depth + cached.h > maxDepth then
				error("Celer: schema exceeds maximum nesting depth (possible cycle)", 0)
			end
			parts[#parts + 1] = cached.s
			return cached.h
		end
	end
	local kind, a, b = classifyNode(schema, depth, maxDepth)
	local start = #parts + 1
	local h = 0
	if kind == "descriptor" then
		if a == "optional" then
			parts[#parts + 1] = "opt("
			h = 1 + canonicalizeInto(schema.inner, parts, depth + 1, maxDepth, memo)
			parts[#parts + 1] = ")"
		elseif a == "literal" then
			-- Each option as its type and its quoted text, so no option can
			-- look like a separator or another option; in wire order.
			parts[#parts + 1] = "lit("
			local values = schema.values
			for i = 1, #values do
				if i > 1 then
					parts[#parts + 1] = ","
				end
				local v = values[i]
				parts[#parts + 1] = typeof(v)
				parts[#parts + 1] = ":"
				parts[#parts + 1] = string.format("%q", tostring(v))
			end
			parts[#parts + 1] = ")"
		elseif a == "flags" then
			-- Quoted, so no name can look like a separator; in wire order.
			parts[#parts + 1] = "flags("
			local names = schema.names
			for i = 1, #names do
				if i > 1 then
					parts[#parts + 1] = ","
				end
				parts[#parts + 1] = string.format("%q", names[i])
			end
			parts[#parts + 1] = ")"
		elseif a == "fixed" then
			parts[#parts + 1] = string.format("fixed(%.17g,%.17g,%d)", schema.min, schema.max, schema.bits)
		elseif a == "bstr" then
			parts[#parts + 1] = `str({schema.maxLen})`
		elseif a == "bbuf" then
			parts[#parts + 1] = `buf({schema.maxLen})`
		elseif a == "barr" then
			parts[#parts + 1] = "arr("
			h = 1 + canonicalizeInto(schema.elem, parts, depth + 1, maxDepth, memo)
			parts[#parts + 1] = `,{schema.minLen},{schema.maxLen})`
		elseif a == "bmap" then
			parts[#parts + 1] = "map("
			local hk = canonicalizeInto(schema.key, parts, depth + 1, maxDepth, memo)
			parts[#parts + 1] = ","
			local hv = canonicalizeInto(schema.val, parts, depth + 1, maxDepth, memo)
			h = 1 + (if hk > hv then hk else hv)
			parts[#parts + 1] = `,{schema.maxLen})`
		elseif a == "tuple" then
			parts[#parts + 1] = "tuple("
			local items = schema.items
			local maxChild = 0
			for i = 1, #items do
				if i > 1 then
					parts[#parts + 1] = ","
				end
				local ch = canonicalizeInto(items[i], parts, depth + 1, maxDepth, memo)
				if ch > maxChild then
					maxChild = ch
				end
			end
			h = 1 + maxChild
			parts[#parts + 1] = ")"
		elseif a == "union" then
			parts[#parts + 1] = string.format("union(%q", schema.tagField)
			local names = schema.names
			local variants = schema.variants
			local maxChild = 0
			for i = 1, #names do
				local vName = names[i]
				local vSchema = variants[vName]
				parts[#parts + 1] = string.format(",%q:", vName)
				if next(vSchema) == nil then
					parts[#parts + 1] = "unit()"
				else
					local ch = canonicalizeInto(vSchema, parts, depth + 1, maxDepth, memo)
					if ch > maxChild then
						maxChild = ch
					end
				end
			end
			h = 1 + maxChild
			parts[#parts + 1] = ")"
		elseif a == "any" then
			if schema.enumNames == nil then
				parts[#parts + 1] = "any"
			else
				-- Listed enums, in wire order.
				parts[#parts + 1] = "any(enums"
				for _, name in schema.enumNames do
					parts[#parts + 1] = string.format(",%q", name)
				end
				parts[#parts + 1] = ")"
			end
		elseif a == "oneof" then
			-- In wire (declaration) order.
			parts[#parts + 1] = "oneof("
			local variants = schema.variants
			local maxChild = 0
			for i = 1, #variants do
				if i > 1 then
					parts[#parts + 1] = ","
				end
				local ch = canonicalizeInto(variants[i], parts, depth + 1, maxDepth, memo)
				if ch > maxChild then
					maxChild = ch
				end
			end
			h = 1 + maxChild
			parts[#parts + 1] = ")"
		elseif a == "columns" then
			parts[#parts + 1] = "cols("
			h = 1 + canonicalizeInto(schema.struct, parts, depth + 1, maxDepth, memo)
			if schema.maxLen ~= nil then
				parts[#parts + 1] = `,{schema.maxLen}`
			end
			parts[#parts + 1] = ")"
		elseif a == "refilled" then
			-- Wire and schema-hash transparent with its wrapped schema.
			h = canonicalizeInto(schema.inner, parts, depth, maxDepth, memo)
		elseif a == "view" then
			-- Wire and schema-hash transparent with `{ struct }` or `Data.array(struct, maxLen)`.
			parts[#parts + 1] = "arr("
			h = 1 + canonicalizeInto(schema.struct, parts, depth + 1, maxDepth, memo)
			if schema.maxLen ~= nil then
				parts[#parts + 1] = `,0,{schema.maxLen}`
			end
			parts[#parts + 1] = ")"
		else
			parts[#parts + 1] = a
		end
	elseif kind == "array" then
		parts[#parts + 1] = "arr("
		h = 1 + canonicalizeInto(a, parts, depth + 1, maxDepth, memo)
		parts[#parts + 1] = ")"
	elseif kind == "map" then
		parts[#parts + 1] = "map("
		local hk = canonicalizeInto(a, parts, depth + 1, maxDepth, memo)
		parts[#parts + 1] = ","
		local hv = canonicalizeInto(b, parts, depth + 1, maxDepth, memo)
		h = 1 + (if hk > hv then hk else hv)
		parts[#parts + 1] = ")"
	elseif kind == "struct" then
		parts[#parts + 1] = "struct("
		local keys = a :: { string }
		local maxChild = 0
		for i = 1, #keys do
			if i > 1 then
				parts[#parts + 1] = ","
			end
			local k = keys[i]
			parts[#parts + 1] = string.format("%q:", k)
			local ch = canonicalizeInto(schema[k], parts, depth + 1, maxDepth, memo)
			if ch > maxChild then
				maxChild = ch
			end
		end
		h = 1 + maxChild
		parts[#parts + 1] = ")"
	end
	if type(schema) == "table" then
		memo[schema] = { s = table.concat(parts, "", start, #parts), h = h }
	end
	return h
end

function Schema.canonicalize(schema: any, maxDepth: number?): string
	local limit = maxDepth or Config.MaxSchemaDepth
	classifyInternal(schema, 0, limit)
	local parts = {}
	local memo: { [any]: CanonEntry } = {}
	canonicalizeInto(schema, parts, 0, limit, memo)
	return table.concat(parts)
end

local bxor = bit32.bxor
local strByte = string.byte

-- FNV-1a 32-bit hash over canonical schema tuple string.
local function fnv1a32(str: string): number
	local hash = 0x811C9DC5
	for i = 1, #str do
		hash = bxor(hash, strByte(str, i))
		-- 0x01000193 = 2^24 + 403; max sum <= 1.735e12 << 2^53 (exact in IEEE-754 double).
		hash = (hash * 403 + (hash % 256) * 16777216) % 4294967296
	end
	return hash
end

function Schema.hashSchemas(schemas: { any }, maxDepth: number?): string
	local limit = maxDepth or Config.MaxSchemaDepth
	local parts = {}
	local memo: { [any]: CanonEntry } = {}
	for i = 1, #schemas do
		classifyInternal(schemas[i], 0, limit)
		if i > 1 then
			parts[#parts + 1] = ";"
		end
		canonicalizeInto(schemas[i], parts, 0, limit, memo)
	end
	local canonical = table.concat(parts)
	return string.format("%08x", fnv1a32(canonical))
end

function Schema.isDescriptor(value: any): boolean
	return isDescriptor(value)
end

return Schema
