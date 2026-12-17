--!strict
-- Codec probes: the codec families are timed once, when Celer is required, and
-- never again; the config can force an answer; Roblox keeps one set of answers
-- per VM; and a probe leaves no boolean tables behind to be mistaken for the
-- tables of a codec that already exists.
--
-- The probes were once timed per family when a schema first needed them, which
-- made a game of scalars free. `docs/DESIGN.md` ("The probes stay at load")
-- records why that was withdrawn: every full run of the Lune gate failed.

local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")

-- A clock that counts how often it is read: probes are all that reads it.
local function countingOs(): (any, () -> number)
	local reads = 0
	local fake = {
		clock = function(): number
			reads += 1
			return os.clock()
		end,
	}
	return fake, function(): number
		local n = reads
		reads = 0
		return n
	end
end

local FAMILIES: { [string]: { string } } = {
	u8 = { "u8EncodeMode", "useStringForU8Decode", "useStringForU8Array" },
	strings = { "useStringForStringArray", "useStringForStringArrayEncode", "useStringForStringArrayDecode" },
	structs = { "useStringForU8StructArray", "useLutForU8StructEncode", "useStrByteForU8StructDecode" },
	dict = { "useStringForDictEncode", "useStringForDictDecode" },
	bools = { "useRowsForBoolDecode", "useTreeForBoolEncode" },
	vectors = { "useIpairsForVec3Encode" },
}

local function assertAnswered(results: any, label: string)
	for family, names in FAMILIES do
		for _, name in names do
			local want = if name == "u8EncodeMode" then "string" else "boolean"
			assert(type(results[name]) == want, `{label}: {family} {name} is {tostring(results[name])}`)
		end
	end
	assert(type(results.hasVector3Builtin) == "boolean", `{label}: hasVector3Builtin`)
	assert(type(results.timings) == "table", `{label}: timings`)
	for _, name in { "u8Array", "stringArray", "u8StructArray", "dictEncode", "dictDecode", "boolDecode", "boolEncode" } do
		assert(type(results.timings[name]) == "table", `{label}: timing {name}`)
	end
	assert(results.timings.boolDecode.rows > 0 and results.timings.boolDecode.btest > 0, `{label}: boolean timings`)
	assert(
		results.useStringForU8Decode == (results.u8EncodeMode ~= "loop"),
		`{label}: useStringForU8Decode ({tostring(results.useStringForU8Decode)}) mismatch for u8EncodeMode {results.u8EncodeMode}`
	)
end

-- 1. Requiring Celer times every family; nothing times anything again.
do
	local fakeOs, reads = countingOs()
	local Celer = Loader.new({ os = fakeOs }):require("src/init.luau")
	assert(reads() > 0, "loading Celer timed nothing")
	local results = Celer._Codecs.probeResults
	assertAnswered(results, "loaded")
	local D = Celer.Data
	for _, schema in
		{
			D.NumberU8, { D.NumberU8 }, { D.String }, { { a = D.NumberU8, b = D.NumberU8 } },
			{ [D.String] = D.NumberU8 }, { D.Boolean }, { D.Vector3F32 }, D.Any,
			D.columns({ a = D.NumberU8, b = D.Boolean, c = D.String }),
		}
	do
		Celer._Compiler.compileType(schema, Celer.Config)
	end
	assert(reads() == 0, "compiling a schema timed again")
	assert(Celer._Codecs.probeResults == results, "the answers were replaced")
end

-- 2. What the config decides is not left to the probe, and wins over what was timed.
do
	local Celer = Loader.new():require("src/init.luau")
	local Config, D = Celer.Config, Celer.Data
	local all = D.tuple(
		{ D.NumberU8 },
		{ D.String },
		{ { a = D.NumberU8 } },
		{ [D.String] = D.NumberU8 },
		{ D.Vector3F32 },
		{ D.Boolean }
	)
	Config.BoolDecodeMode = "rows"
	Config.BoolEncodeMode = "branch"
	for _, mode in { "string", "loop" } do
		Config.FastPathMode = mode
		Celer._Compiler.compileType(all, Config)
		local hints = Celer._Codecs.getHints(Config)
		assert(hints.u8EncodeMode == (if mode == "string" then "char" else "loop"), `{mode}: u8 encoding`)
		for _, name in { "useStringForU8Decode", "useStringForDictDecode", "useIpairsForVec3Encode", "useLutForU8StructEncode" } do
			assert(hints[name] == (mode == "string"), `{mode}: {name}`)
		end
		assert(hints.useRowsForBoolDecode == true and hints.useTreeForBoolEncode == false, "boolean overrides")
	end
	Config.U8EncodeMode = "lut"
	assert(Celer._Codecs.getHints(Config).u8EncodeMode == "lut", "U8EncodeMode wins over FastPathMode")

	Config.FastPathMode = "auto"
	Config.BoolEncodeMode = "auto"
	local hints = Celer._Codecs.getHints(Config)
	local results = Celer._Codecs.probeResults
	assert(hints.u8EncodeMode == "lut" and hints.useRowsForBoolDecode == true, "overrides still win")
	assert(hints.useTreeForBoolEncode == results.useTreeForBoolEncode, "the probe answers the rest")
	assert(hints.useStringForDictDecode == results.useStringForDictDecode, "the probe answers the rest")
	assert(hints.noSuchHint == nil and results.noSuchHint == nil, "unknown names")
end

-- 3. In Roblox the first copy in a VM to time the families keeps the answers in
-- `shared` for the others. They cannot change them, and answers that are not
-- whole, or that another machine's builtin would not suit, are timed again.
do
	local function copy(shared: { [string]: any }): (any, number)
		local fakeOs, reads = countingOs()
		local Codecs = Loader.new({
			os = fakeOs,
			shared = shared,
			game = roblox.Instance.new("DataModel"),
		}):require("src/Codecs/init.luau")
		return Codecs, reads()
	end

	local shared: { [string]: any } = {
		__CelerLoadProbe0 = { u8EncodeMode = "other version" },
	}
	local first, firstReads = copy(shared)
	assert(firstReads > 0, "the first copy times")
	assertAnswered(first.probeResults, "first copy")
	assert(shared.__CelerLoadProbe0.u8EncodeMode == "other version", "another version's answers are left alone")
	local kept = shared.__CelerLoadProbe4
	assert(type(kept) == "table" and table.isfrozen(kept), "the answers are kept, and cannot change")
	for name, value in first.probeResults do
		if name ~= "timings" then
			assert(kept[name] == value, `kept {name}`)
		end
	end
	assert(kept.timings.boolDecode.rows == first.probeResults.timings.boolDecode.rows, "timings are kept too")

	local second, secondReads = copy(shared)
	assert(secondReads == 0, "the second copy timed again")
	assert(second.probeResults == kept, "the second copy uses the kept answers")

	for label, junk in
		{
			["not a table"] = "junk",
			["no encoder mode"] = { hasVector3Builtin = first.probeResults.hasVector3Builtin },
			["another machine's builtin"] = {
				u8EncodeMode = "loop",
				hasVector3Builtin = not first.probeResults.hasVector3Builtin,
			},
		}
	do
		local third, thirdReads = copy({ __CelerLoadProbe4 = junk })
		assert(thirdReads > 0, `{label}: should be timed again`)
		assertAnswered(third.probeResults, label)
	end
end

-- 4. A probe leaves the boolean tables of codecs that already exist alone.
do
	local Celer = Loader.new():require("src/init.luau")
	local Config, D = Celer.Config, Celer.Data
	Config.BoolDecodeMode, Config.BoolEncodeMode = "rows", "tree"
	local before = Celer._Compiler.compileType({ D.Boolean }, Config)
	local values = table.create(600, true)
	values[7], values[599] = false, false
	local buf = buffer.create(100)
	local stop = before.encode(buf, 0, values, {})
	-- Another copy of Celer loads, and probes, while `before` is in use.
	Loader.new():require("src/init.luau")
	Config.BoolDecodeMode, Config.BoolEncodeMode = "auto", "auto"
	local after = Celer._Compiler.compileType({ D.Boolean }, Config)
	for _, codec in { before, after } do
		local out = codec.decode(buf, 0, stop, {})
		assert(#out == 600 and out[7] == false and out[8] == true and out[599] == false, "decodes after the probe")
		local again = buffer.create(100)
		assert(codec.encode(again, 0, values, {}) == stop and buffer.tostring(again) == buffer.tostring(buf), "encodes after the probe")
		values[300] = "bad" :: any
		assert(not pcall(codec.encode, again, 0, values, {}), "still refuses a value that is no boolean")
		values[300] = true
	end
end

-- 5. With a clock that never moves, every probe measures in full and nothing
-- looks faster than the plain path, so nothing but the plain path is chosen.
do
	local frozen = Loader.new({
		os = {
			clock = function(): number
				return 0
			end,
		},
	}):require("src/init.luau")
	local results = frozen._Codecs.probeResults
	assert(results.u8EncodeMode == "loop", `u8 encoding: {results.u8EncodeMode}`)
	for _, names in FAMILIES do
		for _, name in names do
			assert(name == "u8EncodeMode" or results[name] == false, `{name} chosen without a measurement`)
		end
	end
	for name, timing in results.timings do
		for path, seconds in timing do
			assert(seconds == 0, `{name}.{path} is {seconds}: a race that never ran`)
		end
	end
	local D, Config = frozen.Data, frozen.Config
	local codec = frozen._Compiler.compileType({ { D.Boolean } }, Config)
	local buf = buffer.create(64)
	local stop = codec.encode(buf, 0, { { true, false, true }, {} }, {})
	local out = codec.decode(buf, 0, stop, {})
	assert(#out == 2 and out[1][1] == true and out[1][2] == false and #out[2] == 0, "codecs chosen without a clock")
end

-- 6. Automatic mode and string.char both accept the text "65" for a byte
-- (automatic falls back to string.char when the loop writer sees a string),
-- while asking for lut or loop by name refuses it wherever it stands: in a
-- group of eight or after the last one.
do
	local Celer = Loader.new():require("src/init.luau")
	local Config = Celer.Config
	local function takes(mode: string, at: number): boolean
		Config.U8EncodeMode = mode
		local codec = Celer._Compiler.compileType({ Celer.Data.NumberU8 }, Config)
		local values: { any } = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }
		values[at] = "65"
		local buf = buffer.create(32)
		local ok, stop = pcall(codec.encode, buf, 0, values, {})
		assert(not ok or (stop == 12 and buffer.readu8(buf, 1 + at) == 65), `{mode}: "65" at {at} became another byte`)
		return ok
	end
	for _, at in { 3, 10 } do
		assert(takes("char", at), `char refused "65" at {at}`)
		assert(takes("auto", at), `auto refused "65" at {at}`)
		assert(not takes("lut", at) and not takes("loop", at), `lut or loop took "65" at {at}`)
	end
end

print("probes.spec: passed")
