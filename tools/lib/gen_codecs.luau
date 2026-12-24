--!strict
-- What tools/gen_codecs.luau does: finds every struct in a set of declarations
-- and writes a module of codecs with their field names compiled in, for
-- Celer.Config.CompiledCodecs. src/Codecs/Compiled.luau holds the other end: it
-- compares each codec with the runtime one before using it.

local Check = require("./schema_check")
local Source = require("./celer_source")

-- `canonical` is the Schema.canonicalize text, which the runtime looks it up by.
export type Struct = { canonical: string, keys: { string }, isAllU8: boolean }

local Gen = {}

-- Raise it, with FORMAT in src/Codecs/Compiled.luau, when what a module returns
-- changes.
local FORMAT = 1

-- More field codecs than this stay in their table: a function has 200 locals.
local MAX_HOISTED = 32
-- The most fields Luau gives a table literal a shape for.
local MAX_SHAPE = 32

local KEYWORDS: { [string]: boolean } = {}
for word in
	string.gmatch(
		"and break continue do else elseif end false for function if in local nil not or repeat return then true until while",
		"%a+"
	)
do
	KEYWORDS[word] = true
end

local function isIdent(key: string): boolean
	return string.match(key, "^[A-Za-z_][A-Za-z0-9_]*$") ~= nil and not KEYWORDS[key]
end

-- A string literal on one line, with everything but printable ASCII escaped.
local function quote(text: string): string
	return '"'
		.. string.gsub(text, '[%c"\\\128-\255]', function(char: string): string
			return if char == '"' or char == "\\" then "\\" .. char else string.format("\\%03d", string.byte(char))
		end)
		.. '"'
end

-- `item` followed by this reads or stores the field.
local function access(key: string): string
	return if isIdent(key) then `.{key}` else `[{quote(key)}]`
end

-- Adds every struct inside `schema` that Celer compiles a struct codec for.
local function walk(celer: any, schema: any, found: { [string]: Struct }, seen: { [any]: boolean })
	if seen[schema] then
		return
	end
	seen[schema] = true
	local Schema = celer._Schema
	local kind, a, b = Schema.classify(schema)
	local function visit(inner: any)
		walk(celer, inner, found, seen)
	end

	if kind == "array" then
		visit(a)
	elseif kind == "map" then
		visit(a)
		visit(b)
	elseif kind == "struct" then
		local isAllU8 = true
		for _, key in a do
			local field = schema[key]
			visit(field)
			local fieldKind, tag = Schema.classify(field)
			isAllU8 = isAllU8 and fieldKind == "descriptor" and tag == "u8"
		end
		local canonical = Schema.canonicalize(schema)
		found[canonical] = { canonical = canonical, keys = a, isAllU8 = isAllU8 }
	elseif a == "optional" or a == "refilled" then
		visit(schema.inner)
	elseif a == "barr" then
		visit(schema.elem)
	elseif a == "bmap" then
		visit(schema.key)
		visit(schema.val)
	elseif a == "view" then
		visit(schema.struct)
	elseif a == "columns" then
		-- Columns are not rows: only the fields have codecs.
		for _, key in schema.keys do
			visit(schema.struct[key])
		end
	elseif a == "tuple" then
		for _, item in schema.items do
			visit(item)
		end
	elseif a == "oneof" then
		for _, variant in schema.variants do
			visit(variant)
		end
	elseif a == "union" then
		for _, variant in schema.variants do
			if next(variant) ~= nil then
				visit(variant)
			end
		end
	end
end

-- Every struct in the declarations at `path`, sorted by canonical text.
function Gen.collect(path: string, copy: Source.Copy): { Struct }
	local found: { [string]: Struct } = {}
	local seen: { [any]: boolean } = {}
	Check.collect(path, copy, function(celer: any, schemas: { any })
		for _, schema in schemas do
			walk(celer, schema, found, seen)
		end
	end)
	local structs = {}
	for _, struct in found do
		table.insert(structs, struct)
	end
	table.sort(structs, function(x: Struct, y: Struct): boolean
		return x.canonical < y.canonical
	end)
	return structs
end

type Writer = { lines: { string }, depth: number }

-- Writes one line; `enter` and `leave` change the indentation around it.
local function line(out: Writer, text: string)
	table.insert(out.lines, if text == "" then "" else string.rep("\t", out.depth) .. text)
end
local function enter(out: Writer, text: string)
	line(out, text)
	out.depth += 1
end
local function leave(out: Writer, text: string)
	out.depth -= 1
	line(out, text)
end

-- Writes a block of text, where `.@3` reads or stores the third field and `@Q3`
-- is its name as a string.
local function block(out: Writer, keys: { string }, text: string)
	for part in string.gmatch(text, "([^\n]*)\n") do
		-- In one pass, so that a field which is itself named "@Q1" is left alone.
		part = string.gsub(part, "(%.?)@(Q?)(%d)", function(dot: string, name: string, index: string): string?
			local key = keys[tonumber(index) :: number]
			if name == "Q" then
				return dot .. quote(key)
			end
			return if dot == "." then access(key) else nil
		end)
		line(out, part)
	end
end

local function writeTemplate(out: Writer, keys: { string })
	enter(out, "local template: { [string]: any } = {")
	for _, key in keys do
		line(out, `{if isIdent(key) then key else `[{quote(key)}]`} = 0,`)
	end
	leave(out, "}")
end

local function numbered(prefix: string, count: number): string
	local names = table.create(count)
	for i = 1, count do
		names[i] = prefix .. i
	end
	return table.concat(names, ", ")
end

-- A table literal with every field, for the rows of a u8 array: Luau copies its shape
-- in one instruction, where `table.clone` is a call for each row. Wider structs clone
-- a template. So do structs with other fields, whose decoders cost far more than the
-- row (no difference measured).
local function literalRow(keys: { string }, value: (index: number) -> string): string
	local fields = table.create(#keys)
	for i, key in keys do
		fields[i] = `{if isIdent(key) then key else `[{quote(key)}]`} = {value(i)}`
	end
	return `\{ {table.concat(fields, ", ")} }`
end

local function readAt(offset: string): (index: number) -> string
	return function(i: number): string
		return `readu8(buf, {offset}{if i == 1 then "" else ` + {i - 1}`})`
	end
end

local ENCODE = "encode = function(buf: buffer, off: number, val: any, instances: { any }): number"
local DECODE = "decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)"

local function writeStruct(out: Writer, struct: Struct)
	local keys = struct.keys
	local n = #keys
	local hoisted = n <= MAX_HOISTED
	local function codec(which: string, i: number): string
		return if hoisted then `{which}{i}` else `{if which == "e" then "encoders" else "decoders"}[{i}]`
	end

	line(out, "-- `tagged` is the template of a union variant, which holds the tag too.")
	enter(out, "local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any")
	if hoisted then
		for _, side in { { "e", "encoders" }, { "d", "decoders" } } do
			line(out, `local {numbered(side[1], n)} = table.unpack({side[2]}, 1, {n})`)
		end
	end
	line(out, "local base = if tagged ~= nil then tagged else template")
	enter(out, "return {")
	enter(out, ENCODE)
	block(out, keys, [[
if type(val) ~= "table" then
	error(`Celer: expected table for struct, got {typeof(val)}`)
end
]])
	for i, key in keys do
		local from = if i == 1 then "off" else "o"
		local into = if i == n then "return" elseif i == 1 then "local o =" else "o ="
		line(out, `{into} {codec("e", i)}(buf, {from}, val{access(key)}, instances)`)
	end
	leave(out, "end,")
	enter(out, DECODE)
	line(out, "local out = tableClone(base)")
	for i, key in keys do
		line(out, `{if i == 1 then "local " else ""}v, o = {codec("d", i)}(buf, {if i == 1 then "off" else "o"}, limit, instances)`)
		line(out, `out{access(key)} = v`)
	end
	line(out, "return out, o")
	leave(out, "end,")
	leave(out, "}")
	leave(out, "end")
end

-- Writes the bytes of `item` (a checked row) at `o`.
local function writeRowBytes(out: Writer, keys: { string }, item: string, offset: string)
	for i, key in keys do
		line(out, `local v{i} = {item}{access(key)}`)
		line(out, `if not (type(v{i}) == "number" and v{i} >= 0 and v{i} <= 255) then v{i} = slowClampU8(v{i}, {quote(key)}) end`)
	end
	for i in keys do
		line(out, `writeu8(buf, {offset}{if i == 1 then "" else ` + {i - 1}`}, v{i})`)
	end
end

-- The same for any number of fields, one at a time: a function has 200 locals.
local function writeRowBytesInTurn(out: Writer, keys: { string }, item: string, offset: string)
	line(out, "local v: any")
	for i, key in keys do
		line(out, `v = {item}{access(key)}`)
		line(out, `if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, {quote(key)}) end`)
		line(out, `writeu8(buf, {offset}{if i == 1 then "" else ` + {i - 1}`}, v)`)
	end
end

local function readRow(out: Writer, keys: { string }, into: string, offset: string)
	for i, key in keys do
		line(out, `{into}{access(key)} = {readAt(offset)(i)}`)
	end
end

local function writeU8Struct(out: Writer, keys: { string })
	local n = #keys
	line(out, "-- `tagged` is the template of a union variant, which holds the tag too.")
	enter(out, "local function makeU8Struct(tagged: { [string]: any }?): any")
	line(out, "local base = if tagged ~= nil then tagged else template")
	enter(out, "return {")
	enter(out, "encode = function(buf: buffer, off: number, val: any): number")
	block(out, keys, [[
if type(val) ~= "table" then
	error(`Celer: expected table for struct, got {typeof(val)}`)
end
]])
	if n == 6 then
		writeRowBytes(out, keys, "val", "off")
	else
		writeRowBytesInTurn(out, keys, "val", "off")
	end
	line(out, `return off + {n}`)
	leave(out, "end,")
	enter(out, "decode = function(buf: buffer, off: number, limit: number): (any, number)")
	block(out, keys, `if off + {n} > limit then\n\terror("Celer: buffer underrun")\nend\nlocal out = tableClone(base)\n`)
	readRow(out, keys, "out", "off")
	line(out, `return out, off + {n}`)
	leave(out, "end,")
	leave(out, "}")
	leave(out, "end")
end

-- Six fields pack into a u32 and a u16, and the usual rows are written without
-- type checks; a row that raises is written again by the checked loop.
local SIX_ROWS = [[
local function writeRowsNative(buf: buffer, o: number, val: { any }, n: number): number
	writeu16(buf, o, n)
	o += 2
	for i = 1, n do
		local item = val[i]
		local v1 = item.@1
		if not (v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, @Q1) end
		local v2 = item.@2
		if not (v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, @Q2) end
		local v3 = item.@3
		if not (v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, @Q3) end
		local v4 = item.@4
		if not (v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, @Q4) end
		local v5 = item.@5
		if not (v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, @Q5) end
		local v6 = item.@6
		if not (v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, @Q6) end
		writeu32(buf, o, bor(v1, lshift(v2, 8), lshift(v3, 16), lshift(v4, 24)))
		writeu16(buf, o + 4, bor(v5, lshift(v6, 8)))
		o += 6
	end
	return o
end

local function writeRowsLut(buf: buffer, o: number, val: { any }, n: number): number
	writeu16(buf, o, n)
	o += 2
	local b0, b1, b2, b3 = U8_B0, U8_B1, U8_B2, U8_B3
	local n4 = n - (n % 4)
	for i = 1, n4, 4 do
		local a, b, c, d = val[i], val[i + 1], val[i + 2], val[i + 3]
		writeu32(buf, o, b0[a.@1] + b1[a.@2] + b2[a.@3] + b3[a.@4])
		writeu32(buf, o + 4, b0[a.@5] + b1[a.@6] + b2[b.@1] + b3[b.@2])
		writeu32(buf, o + 8, b0[b.@3] + b1[b.@4] + b2[b.@5] + b3[b.@6])
		writeu32(buf, o + 12, b0[c.@1] + b1[c.@2] + b2[c.@3] + b3[c.@4])
		writeu32(buf, o + 16, b0[c.@5] + b1[c.@6] + b2[d.@1] + b3[d.@2])
		writeu32(buf, o + 20, b0[d.@3] + b1[d.@4] + b2[d.@5] + b3[d.@6])
		o += 24
	end
	for i = n4 + 1, n do
		local a = val[i]
		writeu32(buf, o, b0[a.@1] + b1[a.@2] + b2[a.@3] + b3[a.@4])
		writeu16(buf, o + 4, b0[a.@5] + b1[a.@6])
		o += 6
	end
	return o
end
]]

-- Returns the status of its own protected call, so that the queue, which passes
-- it plain outer arrays it has sized, needs none around it.
local SIX_TRY = [[
local function tryRows(buf: buffer, off: number, val: any, count: number?): (boolean, any)
	local n = count or rawlen(val)
	local ok, last = pcall(if useLut then writeRowsLut else writeRowsNative, buf, off, val, n)
	if ok or (type(last) == "string" and stringFind(last, "buffer access out of bounds", 1, true) ~= nil) then
		return ok, last
	end
	return pcall(writeChecked, buf, off + 2, val, n)
end

]]

local ARRAY_ENCODE = [[
encode = function(buf: buffer, off: number, val: any): number
	if type(val) ~= "table" then
		error(`Celer: expected table for array, got {typeof(val)}`)
	end
	local n = #val
	if n < minLen then
		error(`Celer: array length {n} is below minimum {minLen}`)
	end
	if n > maxArrayLen then
		error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
	end
]]

local ARRAY_COUNT = [[
if off + 2 > limit then
	error("Celer: buffer underrun")
end
local count = readu16(buf, off)
if count < minLen then
	error(`Celer: decoded array length {count} is below minimum {minLen}`)
end
if count > maxArrayLen then
	error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
end
local o = off + 2
]]

-- `o` is at the rows: refuses a count the rest of the buffer cannot hold.
local function writeUnderrun(out: Writer, n: number)
	block(out, {}, `if o + count * {n} > limit then\n\terror("Celer: buffer underrun")\nend\n`)
end

-- Five six-field rows to a string.byte call, then the rest. `row(i)` writes what finds
-- the table of row `i`, which goes into `out` and `into`; without it rows are new.
local function writeStrByteRows(out: Writer, keys: { string }, row: ((into: string, index: string) -> ())?)
	block(out, keys, "local raw = readstring(buf, o, count * 6)\nlocal p = 1\nlocal n5 = count - (count % 5)\n")
	enter(out, "for i = 1, n5, 5 do")
	local names = {}
	for _, prefix in { "a", "b", "c", "d", "e" } do
		table.insert(names, numbered(prefix, 6))
	end
	line(out, `local {table.concat(names, ",\n" .. string.rep("\t", out.depth + 1))} = stringByte(raw, p, p + 29)`)
	for r, prefix in { "a", "b", "c", "d", "e" } do
		local index = if r == 1 then "i" else `i + {r - 1}`
		if row == nil then
			line(out, `out[{index}] = {literalRow(keys, function(f)
				return prefix .. f
			end)}`)
			continue
		end
		row(`t{r}`, index)
		local stores = {}
		for f, key in keys do
			stores[f] = `t{r}{access(key)} = {prefix}{f}`
		end
		line(out, table.concat(stores, "; "))
		line(out, `out[{index}] = t{r}`)
	end
	line(out, "p += 30")
	leave(out, "end")
	enter(out, "for i = n5 + 1, count do")
	if row == nil then
		line(out, `local {numbered("a", 6)} = stringByte(raw, p, p + 5)`)
		line(out, `out[i] = {literalRow(keys, function(f)
			return `a{f}`
		end)}`)
		line(out, "p += 6")
	else
		row("t", "i")
		block(out, keys, "t.@1, t.@2, t.@3, t.@4, t.@5, t.@6 = stringByte(raw, p, p + 5)\nout[i] = t\np += 6\n")
	end
	leave(out, "end")
end

local function writeU8Array(out: Writer, keys: { string })
	local n = #keys
	local six = n == 6
	enter(out, `local function makeU8Array(maxArrayLen: number, minLen: number, {if six then "hints" else "_hints"}: any): any`)
	if six then
		line(out, "local useLut = hints.useLutForU8StructEncode == true")
		block(out, keys, SIX_ROWS)
		line(out, "")
	end

	enter(out, "local function writeChecked(buf: buffer, o: number, val: { any }, n: number): number")
	enter(out, "for i = 1, n do")
	block(out, keys, [[
local item = val[i]
if type(item) ~= "table" then
	error(`Celer: expected table for struct, got {typeof(item)}`)
end
]])
	if six then
		writeRowBytes(out, keys, "item", "o")
	else
		writeRowBytesInTurn(out, keys, "item", "o")
	end
	line(out, `o += {n}`)
	leave(out, "end")
	line(out, "return o")
	leave(out, "end")
	line(out, "")
	if six then
		block(out, keys, SIX_TRY)
	end

	enter(out, "local function decodeLoop(buf: buffer, off: number, limit: number): ({ any }, number)")
	block(out, keys, ARRAY_COUNT)
	writeUnderrun(out, n)
	line(out, "local out = tableCreate(count)")
	enter(out, "for i = 1, count do")
	if n <= MAX_SHAPE then
		line(out, `out[i] = {literalRow(keys, readAt("o"))}`)
	else
		line(out, "local row = tableClone(template)")
		readRow(out, keys, "row", "o")
		line(out, "out[i] = row")
	end
	line(out, `o += {n}`)
	leave(out, "end")
	line(out, "return out, o")
	leave(out, "end")
	line(out, "")
	if six then
		enter(out, "local function decodeStrByte(buf: buffer, off: number, limit: number): ({ any }, number)")
		block(out, keys, ARRAY_COUNT)
		writeUnderrun(out, n)
		block(out, keys, "if count == 0 then\n\treturn {}, o\nend\nlocal out = tableCreate(count)\n")
		writeStrByteRows(out, keys)
		line(out, "return out, o + count * 6")
		leave(out, "end")
		line(out, "")
	end

	enter(out, "return {")
	enter(out, "sizeFn = function(val: any): (number?, boolean?, any)")
	enter(out, 'if type(val) == "table" then')
	line(out, "local n = #val")
	enter(out, "if n >= minLen and n <= maxArrayLen then")
	line(out, `return 2 + n * {n}, false, {if six then "if getmetatable(val) == nil then tryRows else nil" else "nil"}`)
	leave(out, "end")
	leave(out, "end")
	line(out, "return nil, nil, nil")
	leave(out, "end,")
	block(out, keys, ARRAY_ENCODE)
	out.depth += 1
	if six then
		block(out, keys, "local ok, last = tryRows(buf, off, val, n)\nif not ok then\n\terror(last, 0)\nend\nreturn last\n")
	else
		block(out, keys, "writeu16(buf, off, n)\nreturn writeChecked(buf, off + 2, val, n)\n")
	end
	leave(out, "end,")
	line(
		out,
		if six
			then "decode = if hints.useStrByteForU8StructDecode == true then decodeStrByte else decodeLoop,"
			else "decode = decodeLoop,"
	)
	leave(out, "}")
	leave(out, "end")
end

local REFILLED_COUNT = [[
if off + 2 > limit then
	error("Celer: buffer underrun")
end
local count = readu16(buf, off)
if count < minLen or count > maxLen then
	error(`Celer: decoded array length {count} out of range [{minLen}, {maxLen}]`)
end
local o = off + 2
]]

-- Drops the rows a shorter array no longer has, and after 64 short arrays in a
-- row the tables kept for them.
local REFILLED_SHRINK = [[
for i = count + 1, prevCount do
	out[i] = nil
end
prevCount = count
if count > poolCap then
	poolCap = count
	shrinkStreak = 0
end
if poolCap > 64 and count * 4 <= poolCap then
	shrinkStreak += 1
	if shrinkStreak >= 64 then
		local keep = if count * 2 > 64 then count * 2 else 64
		for i = keep + 1, poolCap do
			items[i] = nil
		end
		poolCap = keep
		shrinkStreak = 0
	end
else
	shrinkStreak = 0
end
]]

local function writeU8Refilled(out: Writer, keys: { string })
	local n = #keys
	local six = n == 6
	line(out, "-- `_refKeys` is always empty here: a u8 holds nothing to let go of.")
	enter(
		out,
		`local function makeU8Refilled(maxLen: number, minLen: number, {if six then "hints" else "_hints"}: any, _refKeys: \{ string }?, _structMin: number?): any`
	)
	if six then
		line(out, "local useStrByte = hints.useStrByteForU8StructDecode == true")
	end
	block(out, keys, [[
local out: { any } = {}
local items: { any } = {}
local prevCount = 0
local poolCap = 0
local shrinkStreak = 0
]])
	if six then
		line(out, "")
		enter(out, "local function fillStrByte(buf: buffer, o: number, count: number)")
		writeStrByteRows(out, keys, function(into: string, index: string)
			line(out, `local {into} = items[{index}]`)
			line(out, `if {into} == nil then {into} = tableClone(template); items[{index}] = {into} end`)
		end)
		leave(out, "end")
		line(out, "")
	end
	enter(out, "return {")
	enter(out, "decode = function(buf: buffer, off: number, limit: number): ({ any }, number)")
	block(out, keys, REFILLED_COUNT)
	writeUnderrun(out, n)
	if six then
		enter(out, "if useStrByte then")
		block(out, keys, "if count > 0 then\n\tfillStrByte(buf, o, count)\n\to += count * 6\nend\n")
		leave(out, "else")
		out.depth += 1
	end
	enter(out, "for i = 1, count do")
	block(out, keys, "local row = items[i]\nif row == nil then\n\trow = tableClone(template)\n\titems[i] = row\nend\n")
	readRow(out, keys, "row", "o")
	line(out, "out[i] = row")
	line(out, `o += {n}`)
	leave(out, "end")
	if six then
		leave(out, "end")
	end
	block(out, keys, REFILLED_SHRINK)
	line(out, "return out, o")
	leave(out, "end,")
	leave(out, "}")
	leave(out, "end")
end

local HEADER = [[
--!native
--!optimize 2
-- Written by Celer's tools/gen_codecs.luau. Do not edit: run it again when the
-- declarations change. Set Celer.Config.CompiledCodecs to this module's result
-- before registering events.

]]

local U8_HELPER = [[

local function slowClampU8(v: any, key: string): number
	if type(v) ~= "number" then
		error(`Celer: expected number for u8 field '{key}', got {typeof(v)}`)
	end
	if v ~= v then
		return 0
	end
	return math.clamp(v, 0, 255)
end
]]

-- A value that is not an integer in 0..255 finds nil, and the addition raises.
local LUT_HELPER = [[

local U8_B0, U8_B1, U8_B2, U8_B3 = tableCreate(255), tableCreate(255), tableCreate(255), tableCreate(255)
for i = 0, 255 do
	U8_B0[i] = i
	U8_B1[i] = i * 256
	U8_B2[i] = i * 65536
	U8_B3[i] = i * 16777216
end
]]

-- The module's source. The same structs give the same text.
function Gen.generate(structs: { Struct }): string
	local anyU8, anySix = false, false
	for _, struct in structs do
		anyU8 = anyU8 or struct.isAllU8
		anySix = anySix or (struct.isAllU8 and #struct.keys == 6)
	end

	local out: Writer = { lines = {}, depth = 0 }
	block(out, {}, HEADER)
	if #structs > 0 then
		line(out, "local tableClone = table.clone")
	end
	if anyU8 then
		block(out, {}, [[
local tableCreate = table.create
local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local readu16 = buffer.readu16
local writeu16 = buffer.writeu16
]])
	end
	if anySix then
		block(out, {}, [[
local writeu32 = buffer.writeu32
local readstring = buffer.readstring
local bor = bit32.bor
local lshift = bit32.lshift
local stringByte = string.byte
local stringFind = string.find
]])
	end
	if anyU8 then
		block(out, {}, U8_HELPER)
	end
	if anySix then
		block(out, {}, LUT_HELPER)
	end
	line(out, "")
	line(out, "local structs: { [string]: any } = {}")

	for i, struct in structs do
		line(out, "")
		-- The block ends the life of the local: a module has 200 of them too.
		enter(out, "do")
		enter(out, `local function build_{i}(): any`)
		writeTemplate(out, struct.keys)
		line(out, "")
		if struct.isAllU8 then
			writeU8Struct(out, struct.keys)
			line(out, "")
			writeU8Array(out, struct.keys)
			line(out, "")
			writeU8Refilled(out, struct.keys)
			line(out, "")
			line(out, "return { makeU8Struct = makeU8Struct, makeU8Array = makeU8Array, makeU8Refilled = makeU8Refilled }")
		else
			writeStruct(out, struct)
			line(out, "")
			line(out, "return { makeStruct = makeStruct }")
		end
		leave(out, "end")
		line(out, `structs[{quote(struct.canonical)}] = build_{i}()`)
		leave(out, "end")
	end
	line(out, "")
	line(out, `return \{ _format = {FORMAT}, structs = structs }`)
	return table.concat(out.lines, "\n") .. "\n"
end

return Gen
