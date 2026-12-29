--!strict
-- Config.CompiledCodecs against the runtime codecs, Data.refilled in both decode
-- modes, and View:each.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local roblox = require("@lune/roblox")

local FakeNetwork = require("../Harness/FakeNetwork")
local Loader = require("../Harness/Loader")
local declare = require("../Fixtures/Codecs/declarations")

local Vector3 = roblox.Vector3
local FIXTURE = "tests/Fixtures/Codecs/generated.luau"
local fixtureSource = fs.readFile(FIXTURE)
local NATIVE = table.find(process.args, "--native") ~= nil

-- A new copy each time: the comparison with the runtime codec is made once per copy.
local function generated(): any
	return luau.load(fixtureSource, { debugName = FIXTURE, codegenEnabled = NATIVE })()
end

local loader = Loader.new()
local Celer = loader:require("src/init.luau")
local Data, Config, Compiler, Schema = Celer.Data, Celer.Config, Celer._Compiler, Celer._Schema
local u8 = Data.NumberU8
local work = buffer.create(65536)

local function configured(changes: { [string]: any }): any
	local config = table.clone(Config)
	for key, value in changes do
		config[key] = value
	end
	return config
end

local function fails(wanted: string, fn: (...any) -> ...any, ...: any): string
	local ok, err = pcall(fn, ...)
	assert(not ok and string.find(tostring(err), wanted, 1, true), `expected "{wanted}", got {if ok then "no error" else err}`)
	return tostring(err)
end

local function same(a: any, b: any): boolean
	if type(a) ~= "table" or type(b) ~= "table" then
		return a == b
	end
	for k, v in a do
		if not same(v, b[k]) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

-- The schemas of the fixture, as `celer` describes them: arguments, then results.
local function schemasOf(celer: any): { [string]: { any } }
	local found: { [string]: { any } } = {}
	declare({
		Data = celer.Data,
		register = function(_self: any, name: string, ...: any): any
			found[name] = { ... }
			return {
				Response = function(_event: any, ...: any)
					found[name .. ":Response"] = { ... }
				end,
			}
		end,
	})
	return found
end

local schemas = schemasOf(Celer)

local function rowOf(names: { string }, seed: number): { [string]: any }
	local row = {}
	for i, name in names do
		row[name] = (seed * 61 + i * 37) % 256
	end
	return row
end
local function rowsOf(names: { string }, count: number): { any }
	local rows = table.create(count)
	for r = 1, count do
		rows[r] = rowOf(names, r)
	end
	return rows
end

local ROW = { "id", "x", "y", "z", "vx", "vy" }
local ODD = { "end", "a b", "1st", "", "q\"\\\n\0{é}`", "type" }
local SEVEN = { "a", "b", "c", "d", "e", "f", "g" }
local THREE = { "r", "g", "b" }
local items = {
	{ name = "axe", count = 3, color = { r = 1, g = 2, b = 3 } },
	{ name = "", count = 65535 },
}
local part = roblox.Instance.new("Part")

local VALUES: { [string]: { any } } = {
	Rows = { rowsOf(ROW, 23) },
	OddRows = { rowsOf(ODD, 12) },
	One = { rowOf(ROW, 4), rowOf(ODD, 5), { r = -4, g = 1.75, b = 999 } },
	Bounded = { rowsOf(ROW, 2), rowsOf(THREE, 5) },
	Seven = { rowsOf(SEVEN, 9) },
	Refilled = { rowsOf(ROW, 17), rowsOf(THREE, 3), items, items[1] },
	Viewed = { rowsOf(ROW, 6), { { pos = Vector3.new(1, 2, 3), hp = 9 } } },
	Nested = {
		{
			["until"] = { tools = items, none = {} },
			pair = { items[2], { deep = { deeper = 0.1 } } },
			pick = { one = "two" },
			mode = "on",
			byKey = { k = { [7] = { w = true } } },
		},
	},
	Shape = {
		{
			{ kind = "dot" },
			{ kind = "box", w = 5, h = 6 },
			{ kind = "six", id = 1, x = 2, y = 3, z = 4, vx = 5, vy = 6 },
			{ kind = "label", text = "hi", at = { r = 1, g = 2, b = 3 } },
		},
	},
	Objects = { { part = part, material = roblox.Enum.Material.Wood } },
	Ten = { { a = 500, b = "b", c = true, d = 1.5, e = 5, f = -6, g = 70000, h = 0.1, i = 9, j = "ten" } },
	Columns = { { at = { { gridX = 1, gridY = -1 }, { gridX = 2, gridY = -2 } }, n = { 3, 4 } } },
	Ask = { "q" },
	["Ask:Response"] = { { ok = true, list = rowsOf(ROW, 5) } },
}

-- A view has no fields to compare: read it out.
local function plain(value: any): any
	if type(value) == "table" and type(getmetatable(value)) == "table" then
		local rows = {}
		for i = 1, value:len() do
			rows[i] = value:toTable(i)
		end
		return rows
	end
	return value
end

-- 1. Every schema of the fixture: the same bytes and values as the runtime codecs,
-- from the compiled ones, in each fast path mode.
do
	for name in schemas do
		assert(VALUES[name] ~= nil, `no sample for {name}`)
	end
	for _, mode in { "string", "loop", "auto" } do
		-- Counts the use of each entry after the comparison has passed.
		local module = generated()
		local used: { [string]: number } = {}
		for key, entry in module.structs do
			used[key] = 0
			for factory, make in entry do
				entry[factory] = function(...: any): any
					used[key] += 1
					return make(...)
				end
			end
		end
		local runtimeConfig = configured({ FastPathMode = mode })
		local compiledConfig = configured({ FastPathMode = mode, CompiledCodecs = module })
		for _, list in schemas do
			Compiler.compileTuple(list, compiledConfig)
		end
		for key in used do
			used[key] = 0
		end

		for name, list in schemas do
			for i, schema in list do
				local label = `{name} argument {i}, {mode}`
				local value = VALUES[name][i]
				local runtime = Compiler.compileType(schema, runtimeConfig)
				local compiled = Compiler.compileType(schema, compiledConfig)
				for _, field in { "fixedSize", "minSize", "hasInstance" } do
					assert(runtime[field] == compiled[field], `{label}: {field}`)
				end
				assert((runtime.sizeFn == nil) == (compiled.sizeFn == nil), `{label}: sizeFn`)

				local wantedInsts, gotInsts = {}, {}
				local stop = runtime.encode(work, 5, value, wantedInsts)
				local bytes = buffer.readstring(work, 5, stop - 5)
				buffer.fill(work, 0, 0, stop)
				assert(compiled.encode(work, 5, value, gotInsts) == stop, `{label}: size`)
				assert(buffer.readstring(work, 5, stop - 5) == bytes, `{label}: bytes`)
				assert(same(wantedInsts, gotInsts), `{label}: instances`)

				local wanted, wantedOff = runtime.decode(work, 5, stop, wantedInsts)
				local got, gotOff = compiled.decode(work, 5, stop, wantedInsts)
				assert(gotOff == stop and wantedOff == stop, `{label}: offset`)
				assert(same(plain(got), plain(wanted)), `{label}: value`)
				assert(not pcall(compiled.decode, work, 5, stop - 1, wantedInsts), `{label}: truncated`)
			end
		end
		for key, count in used do
			assert(count > 0, `{mode}: the entry of {key} was not used`)
		end
	end
end

-- 2. The same refusals: wrong types, lengths out of range, a missing field.
do
	local compiledConfig = configured({ CompiledCodecs = generated() })
	local function both(schema: any, wanted: string, method: string, ...: any)
		for _, config in { Config, compiledConfig } do
			for _, mode in { "string", "loop" } do
				local modeConfig = table.clone(config)
				modeConfig.FastPathMode = mode
				fails(wanted, Compiler.compileType(schema, modeConfig)[method], ...)
			end
		end
	end
	local rows, bounded, three = schemas.Rows[1], schemas.Bounded[1], schemas.One[3]
	both(three, "Celer: expected table for struct, got number", "encode", work, 0, 5, {})
	both(three, "Celer: expected number for u8 field 'g', got string", "encode", work, 0, { r = 1, g = "x", b = 2 }, {})
	both(three, "Celer: buffer underrun", "decode", work, 0, 2, {})
	both(schemas.Ten[1], "Celer: expected table for struct, got nil", "encode", work, 0, nil, {})
	both(rows, "Celer: expected table for array, got string", "encode", work, 0, "rows", {})
	both(rows, "Celer: expected table for struct, got boolean", "encode", work, 0, { rowOf(ROW, 1), false }, {})
	both(rows, "Celer: expected number for u8 field 'id', got nil", "encode", work, 0, { {} }, {})
	both(schemas.OddRows[1], "Celer: expected number for u8 field 'a b', got nil", "encode", work, 0, { { [""] = 1, ["1st"] = 2 } }, {})
	both(bounded, "Celer: array length 1 is below minimum 2", "encode", work, 0, rowsOf(ROW, 1), {})
	both(bounded, "Celer: array length 13 exceeds limit 12", "encode", work, 0, rowsOf(ROW, 13), {})
	for count, wanted in { [1] = "below minimum 2", [13] = "exceeds limit 12", [12] = "buffer underrun" } :: { [number]: string } do
		buffer.writeu16(work, 0, count)
		both(bounded, wanted, "decode", work, 0, 60, {})
	end
end

-- 3. A schema the module does not hold uses the runtime codec, also around and
-- inside structs it does hold. Without a module nothing is canonicalized.
do
	local compiledConfig = configured({ CompiledCodecs = generated() })
	local other = { fresh = { schemas.One[3] }, n = Data.NumberU16 }
	local codec = Compiler.compileType(other, compiledConfig)
	local value = { fresh = rowsOf(THREE, 4), n = 9 }
	local stop = codec.encode(work, 0, value, {})
	assert(same((codec.decode(work, 0, stop, {})), value), "fallback")
	local empty = configured({ CompiledCodecs = { _format = 1, structs = {} } })
	assert(Compiler.compileType(other, empty).encode(work, 0, value, {}) == stop, "a module without structs")

	local calls = 0
	local canonicalize = Schema.canonicalize
	Schema.canonicalize = function(...: any): any
		calls += 1
		return canonicalize(...)
	end
	for _, list in schemas do
		Compiler.compileTuple(list, Config)
	end
	assert(calls == 0, `{calls} schemas canonicalized without CompiledCodecs`)
	Compiler.compileType(other, compiledConfig)
	assert(calls > 0, "canonicalized with it")
	Schema.canonicalize = canonicalize

	local bare = Loader.new()
	local BareCeler = bare:require("src/init.luau")
	BareCeler._Compiler.compileType({ { a = BareCeler.Data.NumberU8 } }, BareCeler.Config)
	assert(bare.cache["src/Codecs/Compiled.luau"] == nil, "Compiled.luau is loaded only when it is needed")
end

-- 4. A module that is not one, and entries that do not do what the runtime does.
do
	local function with(module: any): any
		return configured({ CompiledCodecs = module })
	end
	for _, module in { {}, { _format = 2, structs = {} }, { _format = 1 }, { structs = {} }, { _format = 1, structs = 5 } } :: { any } do
		fails("tools/gen_codecs.luau", Compiler.compileType, schemas.One[3], with(module))
	end

	local rowKey, threeKey = Schema.canonicalize(schemas.One[1]), Schema.canonicalize(schemas.One[3])
	local itemKey = Schema.canonicalize(schemas.Refilled[4])
	local tenKey = Schema.canonicalize(schemas.Ten[1])
	-- A checked module can replace an entry under the same schema key.
	do
		local module = generated()
		local config = with(module)
		Compiler.compileType(schemas.One[1], config)
		local original = module.structs[rowKey]
		module.structs[rowKey] = {}
		fails("does not match the runtime codec", Compiler.compileType, schemas.One[1], config)
		module.structs[rowKey] = original
		Compiler.compileType(schemas.One[1], config)
	end
	local function tampered(schema: any, change: (structs: any) -> ())
		local module = generated()
		change(module.structs)
		local config = with(module)
		-- Not remembered as checked: it fails again.
		for _ = 1, 2 do
			local err = fails("does not match the runtime codec", Compiler.compileType, schema, config)
			assert(string.find(err, "tools/gen_codecs.luau", 1, true), err)
		end
	end
	-- Replaces what `factory` makes: `change` gets its result.
	local function wrap(entry: any, factory: string, change: (made: any) -> ())
		local make = entry[factory]
		entry[factory] = function(...: any): any
			local made = make(...)
			change(made)
			return made
		end
	end

	tampered(schemas.One[3], function(structs)
		structs[threeKey] = {}
	end)
	tampered(schemas.One[3], function(structs)
		structs[threeKey] = 5
	end)
	tampered(schemas.One[1], function(structs)
		structs[rowKey] = structs[threeKey]
	end)
	tampered(schemas.Ten[1], function(structs)
		structs[tenKey] = structs[itemKey]
	end)
	tampered(schemas.Ten[1], function(structs)
		local make = structs[tenKey].makeStruct
		structs[tenKey].makeStruct = function(encoders: any, decoders: any, template: any): any
			local swapped = table.clone(decoders)
			swapped[3], swapped[4] = swapped[4], swapped[3]
			return make(encoders, swapped, template)
		end
	end)
	tampered(schemas.Ten[1], function(structs)
		-- Without the template a union variant would lose its tag.
		local make = structs[tenKey].makeStruct
		structs[tenKey].makeStruct = function(encoders: any, decoders: any): any
			return make(encoders, decoders)
		end
	end)
	for _, factory in { "makeU8Struct", "makeU8Array", "makeU8Refilled" } do
		tampered(schemas.Rows[1], function(structs)
			wrap(structs[rowKey], factory, function(made)
				local decode = made.decode
				made.decode = function(...: any): any
					local value, off = decode(...)
					local row = if factory == "makeU8Struct" then value else value[7]
					if row ~= nil then
						row.x = (row.x + 1) % 256
					end
					return value, off
				end
			end)
		end)
	end
	tampered(schemas.Rows[1], function(structs)
		wrap(structs[rowKey], "makeU8Array", function(made)
			-- Reads past the end of the packet, with a valid result otherwise.
			local decode = made.decode
			made.decode = function(buf: buffer, off: number): any
				return decode(buf, off, buffer.len(buf))
			end
		end)
	end)
	tampered(schemas.Rows[1], function(structs)
		wrap(structs[rowKey], "makeU8Array", function(made)
			local sizeFn = made.sizeFn
			made.sizeFn = function(value: any): any
				local size, unused, write = sizeFn(value)
				return size and size + 1, unused, write
			end
		end)
	end)

	-- One bad entry does not stop the others.
	local module = generated()
	module.structs[tenKey] = {}
	Compiler.compileType(schemas.Rows[1], with(module))
end

-- 5. Through the runtime: one side with compiled codecs, the other without.
do
	for _, compiledSide in { "server", "client" } do
		local pair = FakeNetwork.createPair()
		local server, client, net = pair.server, pair.client, pair.net
		local side = if compiledSide == "server" then server else client
		for _, bad in { "codecs", 5, true } :: { any } do
			side.Config.CompiledCodecs = bad
			fails("Celer: Config.CompiledCodecs must be a table or nil", side.register, side, "Bad", side.Data.NumberU8)
		end
		side.Config.CompiledCodecs = generated()
		local s, c = {}, {}
		for name, list in schemasOf(server) do
			if not string.find(name, ":", 1, true) then
				s[name] = server:register(name, table.unpack(list))
			end
		end
		for name, list in schemasOf(client) do
			if not string.find(name, ":", 1, true) then
				c[name] = client:register(name, table.unpack(list))
			end
		end
		net.flushDeferred()
		local checked = 0
		for name in s do
			local got: any = nil
			s[name].OnServerEvent:Connect(function(_, ...)
				got = { ... }
			end)
			c[name]:FireServer(table.unpack(VALUES[name]))
			client:flush()
			assert(got ~= nil, `{compiledSide}: {name} did not arrive`)
			if name ~= "One" then -- its third argument is clamped
				for i, value in VALUES[name] do
					assert(same(plain(got[i]), value), `{compiledSide}: {name} argument {i}`)
				end
			end
			checked += 1
		end
		assert(checked == 13, `{checked} events`)
	end
end

print("v030_structs_views.spec: compiled codecs passed")

-- 6. Data.refilled, with string.byte batches and with readu8, from the runtime and
-- from a compiled module.
for _, compiledCodecs in { false, true } do
	for _, mode in { "string", "loop" } do
		local label = `{mode}{if compiledCodecs then ", compiled" else ""}`
		-- Counts string.byte, which only the batches use.
		local bytes = 0
		local counted = table.clone(string) :: any
		counted.byte = function(...: any): ...number
			bytes += 1
			return string.byte(...)
		end
		local RefillCeler = Loader.new({ string = counted }):require("src/init.luau")
		local RefillData = RefillCeler.Data
		local v = RefillData.NumberU8
		local config = table.clone(RefillCeler.Config)
		config.FastPathMode = mode
		if compiledCodecs then
			config.CompiledCodecs = luau.load(fixtureSource, { environment = { string = counted } })()
		end
		local row = { id = v, x = v, y = v, z = v, vx = v, vy = v }
		local codec = RefillCeler._Compiler.compileType(RefillData.refilled({ row }), config)
		local function decode(count: number): any
			local stop = codec.encode(work, 3, rowsOf(ROW, count), {})
			bytes = 0
			local out, off = codec.decode(work, 3, stop, {})
			assert(off == stop, `{label}: offset of {count} rows`)
			assert(same(out, rowsOf(ROW, count)), `{label}: {count} rows`)
			-- One call for five rows, then one for each row left.
			local calls = if mode == "string" then count // 5 + count % 5 else 0
			assert(bytes == calls, `{label}: {bytes} string.byte calls for {count} rows, expected {calls}`)
			return out
		end

		local out = decode(0)
		for count = 0, 23 do
			assert(decode(count) == out, `{label}: the same array`)
		end
		local firsts = table.clone(out)
		for count = 23, 0, -1 do
			decode(count)
			for i = 1, 25 do
				assert(out[i] == if i <= count then firsts[i] else nil, `{label}: row {i} of {count}`)
			end
		end

		-- What a listener does to the array and its rows does not last.
		decode(12)
		out[3] = { id = "replaced" }
		out[7] = nil
		out[12].x = "changed"
		decode(12)
		for i = 1, 12 do
			assert(out[i] == firsts[i], `{label}: row {i} is back`)
		end

		-- Too short, too many: nothing changes, and the next call is right.
		local stop = codec.encode(work, 3, rowsOf(ROW, 14), {})
		fails("Celer: buffer underrun", codec.decode, work, 3, stop - 1, {})
		fails("Celer: buffer underrun", codec.decode, work, 3, 4, {})
		assert(same(out, rowsOf(ROW, 12)), `{label}: after a refused decode`)
		decode(4)

		-- Tables kept for a long array go after 64 short ones in a row.
		decode(200)
		local long = table.clone(out)
		for _ = 1, 63 do
			decode(1)
		end
		decode(200)
		assert(out[200] == long[200], `{label}: kept for 63 short arrays`)
		for _ = 1, 64 do
			decode(1)
		end
		decode(200)
		assert(out[64] == long[64] and out[65] ~= long[65] and out[200] ~= long[200], `{label}: 64 kept, the rest released`)

		-- Rows with references: cleared when the array shrinks or a decode fails.
		local mixed = {
			name = RefillData.String,
			count = RefillData.NumberU16,
			color = RefillData.optional({ r = v, g = v, b = v }),
		}
		local mixedCodec = RefillCeler._Compiler.compileType(RefillData.refilled({ mixed }), config)
		local function mixedRows(count: number): { any }
			local rows = {}
			for i = 1, count do
				rows[i] = { name = `n{i}`, count = i, color = if i % 2 == 0 then { r = 1, g = 2, b = 3 } else nil }
			end
			return rows
		end
		local function decodeMixed(count: number, cut: number): any
			local last = mixedCodec.encode(work, 0, mixedRows(count), {})
			return (mixedCodec.decode(work, 0, last - cut, {}))
		end
		local mixedOut = decodeMixed(6, 0)
		assert(same(mixedOut, mixedRows(6)), `{label}: mixed rows`)
		local sixth = mixedOut[6]
		decodeMixed(1, 0)
		assert(sixth.name == nil and sixth.color == nil and sixth.count == 6, `{label}: references of a dropped row`)
		fails("Celer: buffer underrun", decodeMixed, 9, 1)
		local left = decodeMixed(2, 0)
		assert(left == mixedOut and same(left, mixedRows(2)) and left[3] == nil, `{label}: rows after a failed decode`)
	end
end

print("v030_structs_views.spec: refilled passed")

-- 7. View:each agrees with View:get for any number of fields, in any order.
do
	local layouts: { { fields: { [string]: any }, value: (i: number, name: string) -> any } } = {
		{
			fields = { a = u8, b = u8, c = u8, d = u8, e = u8, f = u8, g = u8, h = u8 },
			value = function(i: number, name: string): any
				return (i * 31 + string.byte(name) * 7) % 256
			end,
		},
		{
			fields = {
				a = Data.Vector3F32, b = Data.NumberF32, c = u8, d = Data.Boolean,
				e = Data.NumberI16, f = Data.NumberU32, g = Data.NumberF64, h = u8,
			},
			value = function(i: number, name: string): any
				return if name == "a"
					then Vector3.new(i, -i, i / 2)
					elseif name == "d" then i % 2 == 0
					else (i + string.byte(name)) % 256
			end,
		},
	}
	local lists = {
		{ "a" }, { "h" }, { "b", "a" }, { "a", "a" }, { "d", "a", "g" }, { "a", "b", "c", "d" },
		{ "e", "d", "c", "b", "a" }, { "f", "a", "e", "b", "d", "c" }, { "a", "a", "a", "h", "h", "h" },
		{ "a", "b", "c", "d", "e", "f", "g" }, { "h", "g", "f", "e", "d", "c", "b", "a", "a" },
	}
	for which, layout in layouts do
		for _, mode in { "string", "loop" } do
			local codec = Compiler.compileType(Data.view(layout.fields), configured({ FastPathMode = mode }))
			local rows = {}
			for i = 1, 20 do
				rows[i] = {}
				for name in layout.fields do
					rows[i][name] = layout.value(i, name)
				end
			end
			for _, start in { 0, 7 } do
				local view = codec.decode(work, start, codec.encode(work, start, rows, {}), {})
				for _, names in lists do
					local label = `layout {which}, {table.concat(names, " ")}`
					-- Twice, and once more while another is under way.
					for _ = 1, 2 do
						local seen = 0
						local other = view:each("b")
						for i, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10 in view:each(table.unpack(names)) do
							seen += 1
							local got = { v1, v2, v3, v4, v5, v6, v7, v8, v9 }
							assert(i == seen and v10 == nil, `{label}: row {i}`)
							for f, name in names do
								assert(got[f] == view:get(seen, name) and got[f] == rows[seen][name], `{label}: row {i} {name}`)
							end
							assert(select("#", other()) == 2, "the other iterator")
						end
						assert(seen == 20, `{label}: {seen} rows`)
					end
					-- The count of results, and nil once it is done, however often asked.
					local next_ = view:each(table.unpack(names))
					for _ = 1, 20 do
						assert(select("#", next_()) == #names + 1, `{label}: results`)
					end
					for _ = 1, 3 do
						assert(next_() == nil, `{label}: past the end`)
					end
				end

				fails("Celer: View:each requires at least one field name", view.each, view)
				for _, bad in { "nope", "", 1, false, "each" } :: { any } do
					fails(`Celer: unknown field '{tostring(bad)}' on view`, view.each, view, bad)
					fails(`Celer: unknown field '{tostring(bad)}' on view`, view.each, view, "a", bad)
					fails(`Celer: unknown field '{tostring(bad)}' on view`, view.each, view, "a", "b", "c", "d", "e", "f", "g", bad)
				end
				fails("Celer: unknown field 'nil' on view", view.each, view, nil)
				fails("Celer: unknown field 'nil' on view", view.each, view, "a", nil)
			end

			local empty = codec.decode(work, 0, codec.encode(work, 0, {}, {}), {})
			for _, names in lists do
				for _ in empty:each(table.unpack(names)) do
					error("an empty view has no rows")
				end
			end
			fails("unknown field 'nope'", empty.each, empty, "nope")

			-- A row makes no garbage: 8,000 tables of any size would take over 400 KB.
			local big = table.create(8000)
			for i = 1, 8000 do
				big[i] = rows[i % 20 + 1]
			end
			local room = buffer.create(400000)
			local bigView = codec.decode(room, 0, codec.encode(room, 0, big, {}), {})
			for _, names in { { "b" }, { "b", "c", "e" }, { "b", "c", "e", "f", "g", "h", "b" } } do
				local before = gcinfo()
				for _ in bigView:each(table.unpack(names)) do
				end
				assert(gcinfo() - before < 40, `layout {which}: {gcinfo() - before} KB for {#names} fields`)
			end
		end
	end

	-- Instances come from the list beside the packet; a missing one is nil and
	-- keeps its place.
	local objects = Compiler.compileType(Data.view({ a = Data.Instance, b = u8 }), Config)
	local insts = {}
	local stop = objects.encode(work, 0, { { a = part, b = 1 }, { b = 2 } }, insts)
	local view = objects.decode(work, 0, stop, insts)
	local nextRow = view:each("a", "b")
	local i1, a1, b1 = nextRow()
	local i2, a2, b2 = nextRow()
	assert(i1 == 1 and a1 == part and b1 == 1 and i2 == 2 and a2 == nil and b2 == 2, "instances")
	local wide = view:each("b", "a", "b", "a")
	wide()
	local row = table.pack(wide())
	assert(row.n == 5 and row[2] == 2 and row[3] == nil and row[4] == 2 and row[5] == nil, "nil in a wide row")
end

print("v030_structs_views.spec: View:each passed")
