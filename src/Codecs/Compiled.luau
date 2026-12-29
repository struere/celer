--!optimize 2
-- Config.CompiledCodecs: finds a struct's entry in a module that
-- tools/gen_codecs.luau wrote, and compares it with the runtime codec before its
-- first use. Loaded only when CompiledCodecs is set.

local ReceiveModes = require(script.Parent.ReceiveModes)
local Structs = require(script.Parent.Structs)

local Compiled = {}

local FORMAT = 1
local GENERATOR = "tools/gen_codecs.luau"

-- Per CompiledCodecs table, remember the exact entry that passed for each schema.
-- Weak values let replaced factories and their captures go immediately.
local checked: { [any]: { [string]: any } } = setmetatable({}, { __mode = "k" }) :: any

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

local function expect(condition: boolean, what: string)
	if not condition then
		error(what, 0)
	end
end

-- Writes `value` with both codecs and reads it back with both.
local function compare(label: string, size: number, runtime: any, made: any, value: any, instances: { any })
	local wanted, got = buffer.create(size), buffer.create(size)
	-- Not at offset 0, so that an ignored offset shows.
	local stop = runtime.encode(wanted, 3, value, instances)
	expect(made.encode(got, 3, value, instances) == stop, `{label} encodes to another size`)
	expect(buffer.tostring(got) == buffer.tostring(wanted), `{label} encodes to other bytes`)
	if runtime.sizeFn ~= nil then
		local wantedSize, _, wantedWrite = runtime.sizeFn(value)
		local gotSize, _, gotWrite = made.sizeFn(value)
		expect(gotSize == wantedSize and (gotWrite == nil) == (wantedWrite == nil), `{label} gives another size`)
		if gotWrite ~= nil then
			buffer.fill(got, 0, 0)
			local ok, last = gotWrite(got, 3, value)
			expect(ok and last == stop and buffer.tostring(got) == buffer.tostring(wanted), `{label} writes other bytes`)
		end
	end
	local wantedValue, wantedOff = runtime.decode(wanted, 3, stop, instances)
	local gotValue, gotOff = made.decode(wanted, 3, stop, instances)
	expect(gotOff == wantedOff, `{label} decodes to another offset`)
	expect(same(gotValue, wantedValue), `{label} decodes to another value`)
	expect(not pcall(made.decode, wanted, 3, stop - 1, instances), `{label} decodes a truncated buffer`)
end

-- A general entry holds only the order of the fields and their names: the field
-- codecs come from the runtime. So stand-in fields check all of it, whatever the
-- real ones carry (an Instance has no sample value here).
local function checkStruct(entry: any, keys: { string })
	local instances = {}
	local fields, value, size = {}, {}, 8
	for i, key in keys do
		local width = 1 + i % 3
		size += width
		value[key] = i * 7 % 251
		fields[i] = {
			minSize = width,
			encode = function(buf: buffer, off: number, v: number, insts: any): number
				expect(insts == instances, "a field encodes without the instances")
				buffer.writeu8(buf, off, (v + i) % 256)
				return off + width
			end,
			decode = function(buf: buffer, off: number, limit: number, insts: any): (any, number)
				expect(insts == instances, "a field decodes without the instances")
				expect(off + width <= limit, "underrun")
				return i * 256 + buffer.readu8(buf, off), off + width
			end,
		}
	end
	-- A union variant has its tag in the template as well.
	local tag = "tag"
	while value[tag] ~= nil do
		tag ..= "_"
	end
	compare(
		"the struct",
		size,
		Structs.compile(keys, fields, tag, "variant"),
		Structs.compile(keys, fields, tag, "variant", entry),
		value,
		instances
	)
end

local function checkU8(entry: any, keys: { string }, fields: { any })
	local n = #keys
	local instances = {}
	local function rows(count: number, odd: boolean): { any }
		local list = table.create(count)
		for r = 1, count do
			local row = {}
			for i, key in keys do
				row[key] = (r * 61 + i * 37) % 256
			end
			if odd then
				-- Values that are clamped or cut: -9, 300, 12.75 and NaN.
				row[keys[r % n + 1]] = if r % 4 == 0 then -9 elseif r % 4 == 1 then 300 elseif r % 4 == 2 then 12.75 else 0 / 0
			end
			list[r] = row
		end
		return list
	end
	local tag = "tag"
	while table.find(keys, tag) ~= nil do
		tag ..= "_"
	end
	local runtimeRow = Structs.compile(keys, fields)
	local madeRow = Structs.compile(keys, fields, nil, nil, entry)
	-- Nine rows use both the unrolled loops, of four and of five, and their rest.
	local clean, odd, few = rows(9, false), rows(9, true), rows(2, false)
	local size = 8 + 9 * n
	local runtimeTagged = Structs.compile(keys, fields, tag, "variant")
	local madeTagged = Structs.compile(keys, fields, tag, "variant", entry)
	for _, row in odd do
		compare("the struct", size, runtimeTagged, madeTagged, row, instances)
	end
	for _, fast in { true, false } do
		local hints = { useLutForU8StructEncode = fast, useStrByteForU8StructDecode = fast }
		local runtimeArray = Structs.compileU8StructArray(runtimeRow, nil, hints, 9)
		local madeArray = Structs.compileU8StructArray(madeRow, nil, hints, 9)
		local runtimeRefilled = ReceiveModes.compileRefilledArray(keys, fields, runtimeRow, runtimeArray, 9, 0, hints)
		local madeRefilled = ReceiveModes.compileRefilledArray(keys, fields, madeRow, madeArray, 9, 0, hints)
		for _, list in { clean, few, odd, {} } do
			compare("the array", size, runtimeArray, madeArray, list, instances)
			compare("the refilled array", size, runtimeRefilled, madeRefilled, list, instances)
		end
		local long = buffer.create(size + n)
		buffer.writeu16(long, 0, 10)
		expect(not pcall(madeArray.encode, long, 0, rows(10, false)), "the array encodes too many rows")
		expect(not pcall(madeArray.decode, long, 0, 2 + 10 * n), "the array decodes too many rows")
		expect(not pcall(madeRefilled.decode, long, 0, 2 + 10 * n), "the refilled array decodes too many rows")
	end
end

-- The entry for a struct, or nil when the module does not hold its schema.
-- `canonical` is its Schema.canonicalize text; a module that cannot be used raises.
function Compiled.find(module: any, canonical: string, keys: { string }, fieldCodecs: { any }): any
	if module._format ~= FORMAT or type(module.structs) ~= "table" then
		error(`Celer: Config.CompiledCodecs is not a format {FORMAT} module from {GENERATOR} (its _format is {tostring(module._format)}); generate it again`, 0)
	end
	local entry = module.structs[canonical]
	if entry == nil then
		return nil
	end
	local done = checked[module]
	if done == nil then
		done = setmetatable({}, { __mode = "v" }) :: any
		checked[module] = done
	end
	if rawequal(done[canonical], entry) then
		return entry
	end

	local isAllU8 = true
	for _, codec in fieldCodecs do
		isAllU8 = isAllU8 and codec.primKind == "u8"
	end
	local ok, problem = pcall(function()
		if isAllU8 then
			checkU8(entry, keys, fieldCodecs)
		else
			checkStruct(entry, keys)
		end
	end)
	if not ok then
		error(`Celer: Config.CompiledCodecs does not match the runtime codec of {canonical}: {problem}; generate it again with {GENERATOR}`, 0)
	end
	done[canonical] = entry
	return entry
end

return Compiled
