--!optimize 2
-- Celer:measure and Celer:measureSchema: what a value costs on the wire, and where
-- the bytes go. Loaded on first use; nothing here runs, is sent or is kept otherwise.
--
-- The value is encoded once, by the same codecs that send it, into a buffer of its
-- own. The breakdown then walks those bytes, never the value again, and has to end
-- exactly where the codecs did.

local Codecs = require(script.Parent.Codecs)
local Compiler = require(script.Parent.Compiler)
local Config = require(script.Parent.Config)
local Schema = require(script.Parent.Schema)

local Measure = {}

local readu8 = buffer.readu8
local readu16 = buffer.readu16
local readu32 = buffer.readu32
local readstring = buffer.readstring
local min = math.min
local max = math.max

local START_BYTES = 65536
local MAX_START_BYTES = 1048576
local MAX_BYTES = 268435456
-- Fields one node lists; a Data.Any may hold any number of different keys.
local MAX_FIELDS = 256
local MAX_STRINGS = 32
-- Strings per length field in a packed string array (see Codecs/Collections.luau).
local STR_SLICE = 512

-- Data.Any tags (see Codecs/Dynamic.luau).
local T_NIL, T_FALSE, T_TRUE = 0, 1, 2
local T_STR, T_BUF, T_ENUM = 8, 9, 15
local T_ARRAY, T_MAP, T_MIXED = 27, 28, 29
local T_NUMSEQ, T_COLORSEQ, T_FONT = 32, 33, 39
local T_ENUM_LISTED = 64
-- Fixed payload byte sizes (excluding the 1-byte tag) for Data.Any tags.
local ANY_FIXED_BYTES: { [number]: number } = {
	[3] = 1, -- T_U8
	[4] = 2, -- T_I16
	[5] = 4, -- T_I32
	[6] = 4, -- T_F32
	[7] = 8, -- T_F64
	[10] = 12, -- T_V3
	[11] = 8, -- T_V2
	[12] = 12, -- T_CF_POS
	[13] = 48, -- T_CF
	[14] = 12, -- T_COLOR3
	[16] = 2, -- T_INST
	[17] = 8, -- T_UDIM
	[18] = 16, -- T_UDIM2
	[19] = 2, -- T_BRICK
	[20] = 8, -- T_NUMRANGE
	[21] = 16, -- T_RECT
	[22] = 4, -- T_V2I16
	[23] = 6, -- T_V3I16
	[24] = 12, -- T_R3I16
	[25] = 1, -- T_FACES
	[26] = 1, -- T_AXES
	[30] = 24, -- T_RAY
	[31] = 24, -- T_REGION3
	[34] = 12, -- T_NUMSEQ_KEY
	[35] = 16, -- T_COLORSEQ_KEY
	[36] = 24, -- T_PHYSICAL
	[37] = 8, -- T_DATETIME
	[38] = 23, -- T_TWEENINFO
}

-- What a tag is called in `Data`: "u8" is NumberU8.
local dataNames: { [string]: string } = {}
for name, entry in Schema.Data :: any do
	if type(entry) == "table" then
		dataNames[entry[Schema.KEY]] = name
	end
end

-- What has been walked already fitted the sender's limits.
local function loose(): any
	local config = table.clone(Config) :: any
	for _, key in { "MaxStringLength", "MaxBufferLength", "MaxArrayLength", "MaxMapLength", "MaxInstancesPerPacket", "MaxSchemaDepth", "MaxAnyNodes" } do
		config[key] = 2 ^ 31
	end
	return config
end

-- A schema as the walk needs it: what is read, and the schemas inside.
local function makePlan(schema: any, config: any): any
	local kind, a, b = Schema.classify(schema, config.MaxSchemaDepth)
	local function fields(struct: any, keys: { string }?): (any, any)
		local names: { string } = keys or {}
		if keys == nil then
			for k in struct do
				table.insert(names, k)
			end
			table.sort(names)
		end
		local plans = table.create(#names)
		for i, name in names do
			plans[i] = makePlan(struct[name], config)
		end
		return names, plans
	end
	local function list(inner: any): any
		return { op = "array", type = `array of {inner.type}`, inner = inner }
	end
	if kind == "array" then
		return list(makePlan(a, config))
	elseif kind == "map" then
		return { op = "map", type = "map", key = makePlan(a, config), inner = makePlan(b, config) }
	elseif kind == "struct" then
		local names, plans = fields(schema, a)
		return { op = "struct", type = "struct", names = names, plans = plans }
	end

	local tag: string = a
	if tag == "optional" then
		local inner = makePlan(schema.inner, config)
		return { op = "optional", type = `optional {inner.type}`, inner = inner }
	elseif tag == "barr" then
		return list(makePlan(schema.elem, config))
	elseif tag == "view" then
		return list(makePlan(schema.struct, config))
	elseif tag == "refilled" then
		return makePlan(schema.inner, config)
	elseif tag == "bmap" then
		return { op = "map", type = "map", key = makePlan(schema.key, config), inner = makePlan(schema.val, config) }
	elseif tag == "tuple" then
		local names, plans = {}, {}
		for i, item in schema.items do
			names[i], plans[i] = tostring(i), makePlan(item, config)
		end
		return { op = "struct", type = "tuple", names = names, plans = plans }
	elseif tag == "columns" then
		local names, plans = fields(schema.struct, schema.keys)
		return { op = "columns", type = "columns", names = names, plans = plans }
	elseif tag == "union" then
		local plans = {}
		for i, name in schema.names do
			local names, inner = fields(schema.variants[name])
			plans[i] = { op = "struct", type = "variant", names = names, plans = inner }
		end
		return { op = "choice", type = "union", names = schema.names, plans = plans }
	elseif tag == "oneof" then
		local names, plans = {}, {}
		for i, variant in schema.variants do
			plans[i] = makePlan(variant, config)
			names[i] = `{i}: {plans[i].type}`
		end
		return { op = "choice", type = "oneOf", names = names, plans = plans }
	elseif tag == "any" then
		return { op = "any", type = "Any" }
	elseif tag == "str" or tag == "bstr" then
		return { op = "string", type = "String" }
	elseif tag == "buf" or tag == "bbuf" then
		return { op = "buffer", type = "Buffer" }
	elseif tag == "enum" then
		return { op = "enum", type = "EnumItem" }
	elseif tag == "varu32" or tag == "vari32" then
		return { op = "varint", type = dataNames[tag] }
	end
	local codec = Codecs.compile(schema, config, Codecs.getHints(config))
	local size = assert(codec.fixedSize, `Celer: cannot measure '{tag}'`)
	return { op = "fixed", type = dataNames[tag] or tag, tag = tag, size = size }
end

local function newNode(name: string, typeName: string): any
	return { Name = name, Type = typeName, Bytes = 0, Count = 0 }
end

-- The field of `node` called `name`, made when it is new. `class` keeps names from
-- a value apart from the ones used here, such as "[]".
local function field(walk: any, node: any, class: string, name: string, typeName: string): any
	local index = walk.index[node]
	if index == nil then
		index = {}
		walk.index[node] = index
		node.Fields = {}
	end
	local key = class .. name
	local made = index[key]
	if made == nil then
		if #node.Fields >= MAX_FIELDS and class == "key " then
			return field(walk, node, "", "[other keys]", "Any")
		end
		made = newNode(name, typeName)
		index[key] = made
		table.insert(node.Fields, made)
	end
	return made
end

-- Adds `bytes` to one of Values, Tags and Lengths; inside a map key all of it
-- is Keys.
local function count(walk: any, what: string, bytes: number)
	local into = if walk.inKey then "Keys" else what
	walk[into] += bytes
end

local function noteText(walk: any, text: string, bytes: number)
	local held = walk.texts[text]
	if held == nil then
		walk.texts[text] = { Text = text, Count = 1, Bytes = bytes }
	else
		held.Count += 1
		held.Bytes += bytes
	end
end

local body: (walk: any, plan: any, node: any, off: number) -> number

-- One value of `plan` at `off`, counted in `node`.
local function visit(walk: any, plan: any, node: any, off: number): number
	local last = body(walk, plan, node, off)
	node.Bytes += last - off
	node.Count += 1
	return last
end

local function visitKey(walk: any, plan: any, node: any, off: number): number
	local outer = walk.inKey
	walk.inKey = true
	local last = visit(walk, plan, node, off)
	walk.inKey = outer
	return last
end

-- A length of one byte, or 255 and four more.
local function length(walk: any, off: number): (number, number)
	local n = readu8(walk.buf, off)
	if n < 255 then
		count(walk, "Lengths", 1)
		return n, off + 1
	end
	count(walk, "Lengths", 5)
	return readu32(walk.buf, off + 1), off + 5
end

local function text(walk: any, off: number): number
	local n, o = length(walk, off)
	count(walk, "Values", n)
	if n > 0 then
		noteText(walk, readstring(walk.buf, o, n), o + n - off)
	end
	return o + n
end

-- An EnumItem by name: the enum's and the item's, each after a byte of length.
local function enumNames(walk: any, off: number): number
	local buf = walk.buf
	local first = readu8(buf, off)
	local second = readu8(buf, off + 1 + first)
	count(walk, "Lengths", 2)
	count(walk, "Values", first + second)
	noteText(walk, `Enum.{readstring(buf, off + 1, first)}.{readstring(buf, off + 2 + first, second)}`, 2 + first + second)
	return off + 2 + first + second
end

-- `n` strings of an array or column, after its count.
local function strings(walk: any, node: any, n: number, off: number): number
	if n == 0 then
		return off
	end
	count(walk, "Lengths", 1)
	local packed = readu8(walk.buf, off) == 0
	local o = off + 1
	for i = 1, n do
		if packed and i % STR_SLICE == 1 then
			count(walk, "Lengths", 4)
			o += 4
		end
		if packed then
			-- Here 255 is a length like any other.
			local len = readu8(walk.buf, o)
			count(walk, "Lengths", 1)
			count(walk, "Values", len)
			if len > 0 then
				noteText(walk, readstring(walk.buf, o + 1, len), 1 + len)
			end
			node.Bytes += 1 + len
			node.Count += 1
			o += 1 + len
		else
			o = visit(walk, { op = "string" }, node, o)
		end
	end
	return o
end

-- `n` values of one schema, one after another.
local function run(walk: any, plan: any, node: any, n: number, off: number): number
	if plan.tag == "bool" then
		local size = (n + 7) // 8
		count(walk, "Values", size)
		node.Bytes += size
		node.Count += n
		return off + size
	elseif plan.op == "string" then
		return strings(walk, node, n, off)
	end
	for _ = 1, n do
		off = visit(walk, plan, node, off)
	end
	return off
end

local function anyPairs(walk: any, plan: any, node: any, n: number, off: number): number
	for _ = 1, n do
		-- A key is part of what its field costs.
		local start = off
		local child
		if readu8(walk.buf, off) == T_STR then
			local len, o = readu8(walk.buf, off + 1), off + 2
			if len == 255 then
				len, o = readu32(walk.buf, off + 2), off + 6
			end
			child = field(walk, node, "key ", readstring(walk.buf, o, len), "Any")
		else
			child = field(walk, node, "", "[other keys]", "Any")
		end
		off = visitKey(walk, plan, newNode("", ""), off)
		child.Bytes += off - start
		off = visit(walk, plan, child, off)
	end
	return off
end

local function anyBody(walk: any, plan: any, node: any, off: number): number
	local tag = readu8(walk.buf, off)
	count(walk, "Tags", 1)
	local o = off + 1
	if tag == T_NIL or tag == T_FALSE or tag == T_TRUE then
		return o
	end
	local fixed = ANY_FIXED_BYTES[tag]
	if fixed ~= nil then
		count(walk, "Values", fixed)
		return o + fixed
	elseif tag == T_STR then
		return text(walk, o)
	elseif tag == T_BUF then
		local n
		n, o = length(walk, o)
		count(walk, "Values", n)
		return o + n
	elseif tag == T_ENUM then
		return enumNames(walk, o)
	elseif tag >= T_ENUM_LISTED then
		count(walk, "Values", 2)
		return o + 2
	elseif tag == T_NUMSEQ then
		local n = readu8(walk.buf, o)
		count(walk, "Lengths", 1)
		count(walk, "Values", n * 12)
		return o + 1 + n * 12
	elseif tag == T_COLORSEQ then
		local n = readu8(walk.buf, o)
		count(walk, "Lengths", 1)
		count(walk, "Values", n * 16)
		return o + 1 + n * 16
	elseif tag == T_FONT then
		o = text(walk, o)
		count(walk, "Values", 3)
		return o + 3
	elseif tag == T_ARRAY or tag == T_MAP or tag == T_MIXED then
		local n
		n, o = length(walk, o)
		if tag ~= T_MAP then
			if n > 0 then
				local items = field(walk, node, "", "[]", "Any")
				for _ = 1, n do
					o = visit(walk, plan, items, o)
				end
			end
			if tag == T_ARRAY then
				return o
			end
			n, o = length(walk, o)
		end
		return anyPairs(walk, plan, node, n, o)
	end
	error(`Celer: cannot measure Data.Any tag {tag}`)
end

body = function(walk: any, plan: any, node: any, off: number): number
	local buf = walk.buf
	local op = plan.op
	if op == "fixed" then
		count(walk, "Values", plan.size)
		return off + plan.size
	elseif op == "string" then
		return text(walk, off)
	elseif op == "any" then
		return anyBody(walk, plan, node, off)
	elseif op == "struct" then
		for i, name in plan.names do
			local inner = plan.plans[i]
			off = visit(walk, inner, field(walk, node, "", name, inner.type), off)
		end
		return off
	elseif op == "optional" then
		count(walk, "Tags", 1)
		if readu8(buf, off) == 0 then
			return off + 1
		end
		return body(walk, plan.inner, node, off + 1)
	elseif op == "array" then
		local n = readu16(buf, off)
		count(walk, "Lengths", 2)
		if n == 0 then
			return off + 2
		end
		return run(walk, plan.inner, field(walk, node, "", "[]", plan.inner.type), n, off + 2)
	elseif op == "columns" then
		local n = readu16(buf, off)
		count(walk, "Lengths", 2)
		off += 2
		for i, name in plan.names do
			local inner = plan.plans[i]
			local column = field(walk, node, "", name, `column of {inner.type}`)
			local start, bytes = off, column.Bytes
			off = run(walk, inner, column, n, off)
			-- A string column's own lengths are its cost too.
			column.Bytes = bytes + off - start
		end
		return off
	elseif op == "map" then
		local n = readu16(buf, off)
		count(walk, "Lengths", 2)
		off += 2
		if n == 0 then
			return off
		end
		local keys = field(walk, node, "", "[key]", plan.key.type)
		local values = field(walk, node, "", "[value]", plan.inner.type)
		-- Data.String to Data.NumberU8 has a form of its own: a mode byte, and in
		-- mode 0 the size of all pairs, with keys of at most 255 bytes.
		local short = false
		if plan.key.op == "string" and plan.inner.tag == "u8" then
			count(walk, "Lengths", 1)
			short = readu8(buf, off) == 0
			off += 1
			if short then
				count(walk, "Lengths", 4)
				off += 4
			end
		end
		for _ = 1, n do
			if short and readu8(buf, off) == 255 then
				walk.Keys += 256
				noteText(walk, readstring(buf, off + 1, 255), 256)
				keys.Bytes += 256
				keys.Count += 1
				off += 256
			else
				off = visitKey(walk, plan.key, keys, off)
			end
			off = visit(walk, plan.inner, values, off)
		end
		return off
	elseif op == "choice" then
		local index = readu8(buf, off) + 1
		count(walk, "Tags", 1)
		local inner = plan.plans[index]
		return visit(walk, inner, field(walk, node, "", plan.names[index], inner.type), off + 1)
	elseif op == "buffer" then
		local n, o = length(walk, off)
		count(walk, "Values", n)
		return o + n
	elseif op == "enum" then
		return enumNames(walk, off)
	elseif op == "varint" then
		local o = off
		while readu8(buf, o) >= 128 do
			o += 1
		end
		count(walk, "Values", o + 1 - off)
		return o + 1
	end
	error(`Celer: cannot measure '{op}'`)
end

-- What a node costs besides its fields: tags, lengths and the keys it is under.
local function finish(node: any)
	local own = node.Bytes
	if node.Fields ~= nil then
		for _, child in node.Fields do
			finish(child)
			own -= child.Bytes
		end
	end
	node.OwnBytes = own
end

local function plain(name: string): string
	local shown = if #name > 40 then string.sub(name, 1, 37) .. "..." else name
	return (string.gsub(shown, "[%c\128-\255]", "?"))
end

local function describe(node: any, depth: number, indent: string, lines: { string })
	if node.Fields == nil or depth <= 0 then
		return
	end
	local sorted = table.clone(node.Fields)
	table.sort(sorted, function(x, y)
		if x.Bytes ~= y.Bytes then
			return x.Bytes > y.Bytes
		end
		return x.Name < y.Name
	end)
	for _, child in sorted do
		local times = if child.Count == 1 then "" else ` in {child.Count}`
		table.insert(lines, `{indent}{plain(child.Name)} ({child.Type}): {child.Bytes}{times}`)
		describe(child, depth - 1, indent .. "  ", lines)
	end
end

local Report = {}

-- The report as text, with fields down to `depth` levels (3 unless given).
function Report.Format(self: any, depth: number?): string
	if not self.Success then
		return `{self.Name}: cannot be sent: {self.Reason}`
	end
	local lines = {
		`{self.Name}: {self.Bytes} bytes ({self.FixedBytes} in every call, {self.VariableBytes} for this value), {self.InstanceCount} Instances`,
	}
	local framing = self.Framing
	if framing ~= nil then
		local fits = if framing.Fits then "" else `, MORE THAN THE {framing.Limit} THAT FIT IN A PACKET`
		table.insert(lines, `  alone in a packet: {framing.Packet + framing.Call + self.Bytes} bytes{fits}`)
	end
	if self.Values ~= nil then
		table.insert(lines, `  values {self.Values}, tags {self.Tags}, lengths {self.Lengths}, keys {self.Keys}`)
	end
	describe(self, if depth == nil then 3 else depth, "  ", lines)
	for _, entry in self.Strings or {} do
		table.insert(lines, `  repeated {entry.Count} times, {entry.Bytes} bytes: "{plain(entry.Text)}"`)
	end
	return table.concat(lines, "\n")
end
Report.__index = Report

-- Encodes `values` with `codecs`, each in turn. Returns the buffer, the Instances
-- and where each value ends, or nil and the error that sending would raise.
local function encode(codecs: { any }, values: { [number]: any }): (buffer?, any, any)
	local size = max(START_BYTES, min(Config.MaxPacketSize, MAX_START_BYTES))
	while true do
		local buf = buffer.create(size)
		local instances = {}
		local ends = table.create(#codecs)
		local ok, err = pcall(function()
			local o = 0
			for i, codec in codecs do
				o = codec.encode(buf, o, values[i], instances)
				ends[i] = o
			end
		end)
		if ok then
			return buf, instances, ends
		end
		local reason = tostring(err)
		if string.find(reason, "buffer access out of bounds", 1, true) == nil then
			return nil, reason, nil
		elseif size >= MAX_BYTES then
			return nil, `Celer: the value takes more than {MAX_BYTES} bytes`, nil
		end
		-- Like a queue that has to grow, this reads the value again.
		size *= 4
	end
end

-- `schemas` is nil when only the codecs are known; then each value is one field.
local function report(name: string, codecs: { any }, schemas: { any }?, names: { string }, values: { [number]: any }): any
	local buf, instances, ends = encode(codecs, values)
	if buf == nil then
		return setmetatable({ Success = false, Name = name, Reason = instances }, Report)
	end
	local bytes = if #codecs == 0 then 0 else ends[#codecs]
	local fixed = 0
	for _, codec in codecs do
		fixed += codec.minSize
	end
	local root = newNode(name, "arguments")
	local out: any = {
		Success = true,
		Name = name,
		Bytes = bytes,
		FixedBytes = fixed,
		VariableBytes = bytes - fixed,
		InstanceCount = #instances,
		Fields = {},
	}
	if schemas == nil then
		for i, fieldName in names do
			local start = if i == 1 then 0 else ends[i - 1]
			local node = newNode(fieldName, "argument")
			node.Bytes, node.OwnBytes, node.Count = ends[i] - start, ends[i] - start, 1
			out.Fields[i] = node
		end
		return setmetatable(out, Report)
	end

	local config = loose()
	local walk = {
		buf = buf,
		last = bytes,
		instances = instances,
		index = {},
		texts = {},
		inKey = false,
		Values = 0,
		Tags = 0,
		Lengths = 0,
		Keys = 0,
	}
	local off = 0
	for i, schema in schemas do
		local plan = makePlan(schema, config)
		off = visit(walk, plan, field(walk, root, "", names[i], plan.type), off)
		assert(off == ends[i], `Celer: measured {off} bytes of '{name}', but {ends[i]} were written`)
	end
	assert(walk.Values + walk.Tags + walk.Lengths + walk.Keys == bytes, "Celer: measured bytes do not add up")
	root.Bytes = bytes
	finish(root)
	out.Fields = root.Fields or {}
	out.Values, out.Tags, out.Lengths, out.Keys = walk.Values, walk.Tags, walk.Lengths, walk.Keys
	local repeated = {}
	for _, entry in walk.texts do
		if entry.Count > 1 then
			table.insert(repeated, entry)
		end
	end
	table.sort(repeated, function(x, y)
		if x.Bytes ~= y.Bytes then
			return x.Bytes > y.Bytes
		end
		return x.Text < y.Text
	end)
	out.Strings = table.move(repeated, 1, min(#repeated, MAX_STRINGS), 1, {})
	return setmetatable(out, Report)
end

function Measure.schema(schema: any, value: any): any
	local codec = Compiler.compileType(schema, Config)
	local out = report("value", { codec }, { schema }, { "value" }, { value })
	if out.Success then
		-- One value needs no list of arguments around it.
		local node = out.Fields[1]
		out.Type, out.Fields, out.OwnBytes = node.Type, node.Fields or {}, node.OwnBytes
	end
	return out
end

function Measure.event(runtime: any, target: any, ...: any): (any, string?)
	local ev = target
	if type(target) == "string" then
		ev = runtime._eventsByName[target]
		if ev == nil then
			return nil, `Celer: no event '{target}' is registered`
		end
	elseif type(target) ~= "table" or type(target._name) ~= "string" or runtime._eventsByName[target._name] ~= target then
		return nil, "Celer: measure takes an event from Celer:register, or its name"
	end
	local tuple = ev._argsCodec
	local names = table.create(tuple.argCount)
	for i = 1, tuple.argCount do
		names[i] = tostring(i)
	end
	-- Only kept when Config.KeepSchemas was set, and only used as registered: the
	-- caller may have changed its schema table since.
	local schemas = ev._schemas
	if schemas ~= nil then
		local ok, hash = pcall(Schema.hashSchemas, schemas, 2 ^ 31)
		if not ok or hash ~= ev._argsHash then
			schemas = nil
		end
	end
	local out = report(ev._name, tuple.codecs, schemas, names, { ... })
	if out.Success then
		local limit = if ev._isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
		local call = if ev._isFunction then 3 else 2
		out.Framing = { Packet = 2, Call = call, Limit = limit, Fits = 2 + call + out.Bytes <= limit }
	end
	return out, nil
end

return Measure
