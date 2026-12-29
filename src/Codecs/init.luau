--!native
--!optimize 2
-- Load-time runtime probes and schema-to-codec factory dispatch.

local Schema = require(script.Parent.Schema)
local Primitives = require(script.Primitives)
local Roblox = require(script.Roblox)
local Quantized = require(script.Quantized)
local Structs = require(script.Structs)
local Collections = require(script.Collections)
local ReceiveModes = require(script.ReceiveModes)
local Compact = require(script.Compact)
local Dynamic = require(script.Dynamic)

local clock = os.clock

local Codecs = {}

local function detectVector3Builtin(): boolean
	local w = (buffer :: any).writevectorf32x3
	local r = (buffer :: any).readvectorf32x3
	if type(w) ~= "function" or type(r) ~= "function" then
		return false
	end
	local b = buffer.create(12)
	local sample = Vector3.new(1.5, -2.25, 3.75)
	local ok = pcall(function()
		w(b, 0, sample)
		local out = r(b, 0)
		assert((type(out) == "vector" or typeof(out) == "Vector3") and out == sample)
	end)
	return ok
end

local function timePair(_iters: number, fnA: () -> (), fnB: () -> ()): (number, number)
	fnA()
	fnB()
	local bestA = math.huge
	local bestB = math.huge
	for _ = 1, 7 do
		local t0 = clock()
		for _ = 1, 10 do
			fnA()
		end
		local dA = clock() - t0
		if dA < bestA then
			bestA = dA
		end
		local t1 = clock()
		for _ = 1, 10 do
			fnB()
		end
		local dB = clock() - t1
		if dB < bestB then
			bestB = dB
		end
	end
	return bestA, bestB
end

local function runLoadProbe()
	local hasV3 = detectVector3Builtin()
	local probeBuf = buffer.create(16384)
	local cfg = {
		MaxStringLength = 65535,
		MaxBufferLength = 65535,
		MaxArrayLength = 65535,
		MaxMapLength = 65535,
		MaxInstancesPerPacket = 65535,
	}
	local strHints = {
		hasVector3Builtin = hasV3,
		u8EncodeMode = "char",
		useStringForU8Decode = true,
		useStringForU8Array = true,
		useStringForStringArray = true,
		useStringForStringArrayEncode = true,
		useStringForStringArrayDecode = true,
		useLutForU8StructEncode = true,
		useStrByteForU8StructDecode = true,
		useStringForDictEncode = true,
		useStringForDictDecode = true,
		useRowsForBoolDecode = true,
		useTreeForBoolEncode = true,
		useIpairsForVec3Encode = true,
	}
	local loopHints = {
		hasVector3Builtin = hasV3,
		u8EncodeMode = "loop",
		useStringForU8Decode = false,
		useStringForU8Array = false,
		useStringForStringArray = false,
		useStringForStringArrayEncode = false,
		useStringForStringArrayDecode = false,
		useLutForU8StructEncode = false,
		useStrByteForU8StructDecode = false,
		useStringForDictEncode = false,
		useStringForDictDecode = false,
		useRowsForBoolDecode = false,
		useTreeForBoolEncode = false,
		useIpairsForVec3Encode = false,
	}

	local u8Prim = Primitives.get("u8", cfg, strHints) :: any
	local strPrim = Primitives.get("str", cfg, strHints) :: any
	local boolPrim = Primitives.get("bool", cfg, strHints) :: any

	-- 1. u8 array probe: string.char slices, the lookup-table encoder and the
	-- clamping loop over 16 different 1000-byte arrays, a whole pass per
	-- measurement, best of five after one warm-up pass.
	local lutHints = table.clone(strHints)
	lutHints.u8EncodeMode = "lut"
	local u8ArrChar = Collections.compileArray(u8Prim, cfg, strHints, Structs)
	local u8ArrLut = Collections.compileArray(u8Prim, cfg, lutHints, Structs)
	local u8ArrLoop = Collections.compileArray(u8Prim, cfg, loopHints, Structs)
	local u8Samples = table.create(16)
	local u8Seed = 54321
	for s = 1, 16 do
		local sample = table.create(1000)
		for i = 1, 1000 do
			u8Seed = (u8Seed * 1103515245 + 12345) % 2147483648
			sample[i] = u8Seed % 256
		end
		u8Samples[s] = sample
	end
	-- Two values change in every array before each pass, so each 512-value slice
	-- is new: string.char would otherwise find last pass's strings still interned
	-- and allocate nothing, which hides the garbage it makes in a real game.
	local function touchU8Samples()
		for s = 1, 16 do
			local sample = u8Samples[s]
			sample[1] = (sample[1] + 1) % 256
			sample[513] = (sample[513] + 1) % 256
		end
	end
	local dtU8EncChar, dtU8EncLut, dtU8EncLoop = math.huge, math.huge, math.huge
	for round = 0, 5 do
		touchU8Samples()
		local t0 = clock()
		for s = 1, 16 do
			u8ArrChar.encode(probeBuf, 0, u8Samples[s])
		end
		local t1 = clock()
		local t2 = clock()
		for s = 1, 16 do
			u8ArrLut.encode(probeBuf, 0, u8Samples[s])
		end
		local t3 = clock()
		for s = 1, 16 do
			u8ArrLoop.encode(probeBuf, 0, u8Samples[s])
		end
		local t4 = clock()
		if round > 0 then
			dtU8EncChar = math.min(dtU8EncChar, t1 - t0)
			dtU8EncLut = math.min(dtU8EncLut, t3 - t2)
			dtU8EncLoop = math.min(dtU8EncLoop, t4 - t3)
		end
	end
	local u8Limit = u8ArrChar.encode(probeBuf, 0, u8Samples[1])
	local u8DecNonce = 0
	local dtU8DecStr, dtU8DecLoop = timePair(20, function()
		u8DecNonce = (u8DecNonce + 1) % 256
		buffer.writeu8(probeBuf, 2, u8DecNonce)
		u8ArrChar.decode(probeBuf, 0, u8Limit)
	end, function()
		u8ArrLoop.decode(probeBuf, 0, u8Limit)
	end)

	-- 2. string array probe (encode and decode separately so encode GC never disables unpack decode)
	local strArrStr = Collections.compileArray(strPrim, cfg, strHints, Structs)
	local strArrLoop = Collections.compileArray(strPrim, cfg, loopHints, Structs)
	local strSample = table.create(200)
	for i = 1, 200 do
		strSample[i] = `item_{i}_data`
	end
	local strLimit = strArrStr.encode(probeBuf, 0, strSample, {})
	local dtStrEncPack, dtStrEncLoop = timePair(20, function()
		strArrStr.encode(probeBuf, 0, strSample, {})
	end, function()
		strArrLoop.encode(probeBuf, 0, strSample, {})
	end)
	local dtStrDecPack, dtStrDecLoop = timePair(20, function()
		strArrStr.decode(probeBuf, 0, strLimit)
	end, function()
		strArrLoop.decode(probeBuf, 0, strLimit)
	end)

	-- 3. u8 struct array probe (6 fields x 100), encode and decode separately
	local entityStruct = Structs.compile(
		{ "a", "b", "c", "d", "e", "f" },
		{ u8Prim, u8Prim, u8Prim, u8Prim, u8Prim, u8Prim }
	)
	local entArrStr = Collections.compileArray(entityStruct, cfg, strHints, Structs)
	local entArrLoop = Collections.compileArray(entityStruct, cfg, loopHints, Structs)
	local entSample = table.create(100)
	for i = 1, 100 do
		entSample[i] = { a = (i * 3) % 256, b = (i * 5) % 256, c = (i * 7) % 256, d = (i * 11) % 256, e = (i * 13) % 256, f = (i * 17) % 256 }
	end
	local entLimit = entArrStr.encode(probeBuf, 0, entSample, {})
	local dtEntEncStr, dtEntEncLoop = timePair(20, function()
		entArrStr.encode(probeBuf, 0, entSample, {})
	end, function()
		entArrLoop.encode(probeBuf, 0, entSample, {})
	end)
	local entRaw = buffer.readstring(probeBuf, 2, 600)
	local readu8 = buffer.readu8
	local stringByte = string.byte
	local sink = 0
	local dtEntDecStr, dtEntDecLoop = timePair(20, function()
		local acc = 0
		for p = 1, 600, 30 do
			local a1, a2, a3, a4, a5, a6,
				b1, b2, b3, b4, b5, b6,
				c1, c2, c3, c4, c5, c6,
				d1, d2, d3, d4, d5, d6,
				e1, e2, e3, e4, e5, e6 = stringByte(entRaw, p, p + 29)
			acc += a1 + a2 + a3 + a4 + a5 + a6
				+ b1 + b2 + b3 + b4 + b5 + b6
				+ c1 + c2 + c3 + c4 + c5 + c6
				+ d1 + d2 + d3 + d4 + d5 + d6
				+ e1 + e2 + e3 + e4 + e5 + e6
		end
		sink = acc
	end, function()
		local acc = 0
		for o = 2, 596, 6 do
			acc += readu8(probeBuf, o) + readu8(probeBuf, o + 1) + readu8(probeBuf, o + 2)
				+ readu8(probeBuf, o + 3) + readu8(probeBuf, o + 4) + readu8(probeBuf, o + 5)
		end
		sink = acc
	end)
	if sink < 0 then
		error("unreachable")
	end

	-- 4. string -> u8 dict probe
	local dictStr = Collections.compileMap(strPrim, u8Prim, cfg, strHints)
	local dictLoop = Collections.compileMap(strPrim, u8Prim, cfg, loopHints)
	local dictSample: { [string]: number } = {}
	for i = 1, 200 do
		dictSample[`key_{i}`] = i % 256
	end
	local dictLimit = dictStr.encode(probeBuf, 0, dictSample, {})
	local dtDictEncStr, dtDictEncLoop = timePair(20, function()
		dictStr.encode(probeBuf, 0, dictSample, {})
	end, function()
		dictLoop.encode(probeBuf, 0, dictSample, {})
	end)
	local dtDictDecStr, dtDictDecLoop = timePair(20, function()
		dictStr.decode(probeBuf, 0, dictLimit)
	end, function()
		dictLoop.decode(probeBuf, 0, dictLimit)
	end)

	-- 5. bool decode and encode probes over many different random arrays:
	-- repeating one pattern lets branch prediction lie, and alternating order
	-- avoids first-pass cache/GC bias.
	local boolRows = Collections.compileArray(boolPrim, cfg, strHints, Structs)
	local boolBtest = Collections.compileArray(boolPrim, cfg, loopHints, Structs)
	local boolSamples = table.create(32)
	local boolBufs = table.create(32)
	local boolLimits = table.create(32)
	local seed = 12345
	for s = 1, 32 do
		local sample = table.create(1000)
		for i = 1, 1000 do
			seed = (seed * 1103515245 + 12345) % 2147483648
			sample[i] = seed >= 1073741824
		end
		boolSamples[s] = sample
		local b = buffer.create(256)
		boolLimits[s] = boolRows.encode(b, 0, sample, {})
		boolBufs[s] = b
	end
	boolRows.decode(boolBufs[1], 0, boolLimits[1])
	boolBtest.decode(boolBufs[1], 0, boolLimits[1])
	local dtBoolRows, dtBoolBtest = math.huge, math.huge
	for round = 0, 7 do
		local tRows, tBtest
		if round % 2 == 1 then
			local t0 = clock()
			for s = 1, 32 do
				boolRows.decode(boolBufs[s], 0, boolLimits[s])
			end
			local t1 = clock()
			for s = 1, 32 do
				boolBtest.decode(boolBufs[s], 0, boolLimits[s])
			end
			local t2 = clock()
			tRows = t1 - t0
			tBtest = t2 - t1
		else
			local t0 = clock()
			for s = 1, 32 do
				boolBtest.decode(boolBufs[s], 0, boolLimits[s])
			end
			local t1 = clock()
			for s = 1, 32 do
				boolRows.decode(boolBufs[s], 0, boolLimits[s])
			end
			local t2 = clock()
			tBtest = t1 - t0
			tRows = t2 - t1
		end
		if round > 0 then
			dtBoolRows = math.min(dtBoolRows, tRows)
			dtBoolBtest = math.min(dtBoolBtest, tBtest)
		end
	end

	-- 6. bool encode probe across all 32 random arrays: a whole pass per
	-- measurement, best of seven, after one warm-up pass.
	local dtBoolTree, dtBoolBranch = math.huge, math.huge
	for round = 0, 7 do
		local tTree, tBranch
		if round % 2 == 1 then
			local t0 = clock()
			for s = 1, 32 do
				boolRows.encode(probeBuf, 0, boolSamples[s], {})
			end
			local t1 = clock()
			for s = 1, 32 do
				boolBtest.encode(probeBuf, 0, boolSamples[s], {})
			end
			local t2 = clock()
			tTree = t1 - t0
			tBranch = t2 - t1
		else
			local t0 = clock()
			for s = 1, 32 do
				boolBtest.encode(probeBuf, 0, boolSamples[s], {})
			end
			local t1 = clock()
			for s = 1, 32 do
				boolRows.encode(probeBuf, 0, boolSamples[s], {})
			end
			local t2 = clock()
			tBranch = t1 - t0
			tTree = t2 - t1
		end
		if round > 0 then
			dtBoolTree = math.min(dtBoolTree, tTree)
			dtBoolBranch = math.min(dtBoolBranch, tBranch)
		end
	end

	-- 7. Vector3 array encode probe (ipairs + acc += v fast path vs typed unroll-4).
	local useIpairsVec3 = false
	local dtVecIpairs, dtVecU4 = 0, 0
	if not hasV3 and type(Vector3) ~= "nil" then
		local v3Prim = Primitives.get("v3", cfg, strHints) :: any
		local vecArrIpairs = Collections.compileArray(v3Prim, cfg, strHints, Structs)
		local vecArrU4 = Collections.compileArray(v3Prim, cfg, loopHints, Structs)
		local vecSample = table.create(100)
		for i = 1, 100 do
			vecSample[i] = Vector3.new(i * 1.25, -i * 0.5, i * 0.25)
		end
		dtVecIpairs, dtVecU4 = timePair(20, function()
			vecArrIpairs.encode(probeBuf, 0, vecSample)
		end, function()
			vecArrU4.encode(probeBuf, 0, vecSample)
		end)
		useIpairsVec3 = dtVecIpairs < dtVecU4 * 0.97
	end

	-- Apply 0.95x margin to single-string u8Array and 0.75x to multi-allocating pack paths (see dict decode below).
	-- The garbage-free writers win ties: loop/lut must beat char by 20% to replace it.
	local u8EncMode = if dtU8EncLut < dtU8EncLoop * 0.95 then "lut" else "loop"
	local dtU8EncBest = if u8EncMode == "lut" then dtU8EncLut else dtU8EncLoop
	if dtU8EncChar < dtU8EncBest * 0.95 or (dtU8EncChar > 0 and dtU8EncBest > dtU8EncChar * 0.80) then
		u8EncMode = "char"
		dtU8EncBest = dtU8EncChar
	end
	-- Native codegen selects the plain u8 loop encoder; keep the loop decoder with it
	-- rather than letting the short probe race flip native loads to string.byte.
	local useStrU8Dec = u8EncMode ~= "loop"
	local useLutEnt = dtEntEncStr < dtEntEncLoop * 0.90
	local useStrDecEnt = dtEntDecStr < dtEntDecLoop * 0.70
	local useRowsBool = dtBoolRows < dtBoolBtest * 0.90
	local useTreeBool = dtBoolTree < dtBoolBranch * 0.9
	local useStrArrEnc = dtStrEncPack < dtStrEncLoop * 0.90
	local useStrArrDec = dtStrDecPack < dtStrDecLoop * 0.95
	Collections.releaseProbeTables()
	return {
		hasVector3Builtin = hasV3,
		u8EncodeMode = u8EncMode,
		useStringForU8Decode = useStrU8Dec,
		useStringForU8Array = u8EncMode ~= "loop" or useStrU8Dec,
		useStringForStringArray = useStrArrEnc or useStrArrDec,
		useStringForStringArrayEncode = useStrArrEnc,
		useStringForStringArrayDecode = useStrArrDec,
		useStringForU8StructArray = useLutEnt,
		useLutForU8StructEncode = useLutEnt,
		useStrByteForU8StructDecode = useStrDecEnt,
		-- Packing a map allocates a string per slice (about 4% faster interpreted
		-- for 75% more garbage end to end, so keep the high bar); unpacking only
		-- reads a copy of the slice.
		useStringForDictEncode = dtDictEncStr < dtDictEncLoop * 0.75,
		useStringForDictDecode = dtDictDecStr < dtDictDecLoop * 0.95,
		useRowsForBoolDecode = useRowsBool,
		useTreeForBoolEncode = useTreeBool,
		useIpairsForVec3Encode = useIpairsVec3,
		timings = {
			u8Array = { string = dtU8EncBest + dtU8DecStr, loop = dtU8EncLoop + dtU8DecLoop },
			u8Encode = { char = dtU8EncChar, lut = dtU8EncLut, loop = dtU8EncLoop },
			u8Decode = { string = dtU8DecStr, loop = dtU8DecLoop },
			stringArray = { string = dtStrEncPack + dtStrDecPack, loop = dtStrEncLoop + dtStrDecLoop },
			stringArrayEncode = { string = dtStrEncPack, loop = dtStrEncLoop },
			stringArrayDecode = { string = dtStrDecPack, loop = dtStrDecLoop },
			u8StructArray = { string = dtEntEncStr, loop = dtEntEncLoop },
			u8StructEncode = { lut = dtEntEncStr, native = dtEntEncLoop },
			u8StructDecode = { strbyte = dtEntDecStr, loop = dtEntDecLoop },
			dictEncode = { string = dtDictEncStr, loop = dtDictEncLoop },
			dictDecode = { string = dtDictDecStr, loop = dtDictDecLoop },
			boolDecode = { rows = dtBoolRows, btest = dtBoolBtest },
			boolEncode = { tree = dtBoolTree, branch = dtBoolBranch },
			vec3Encode = { ipairs = dtVecIpairs, unroll4 = dtVecU4 },
		},
	}
end

-- The probe takes about 75 ms in Studio. A place that loads several copies of
-- Celer (one per player, say) runs it once per VM: the first copy keeps its
-- results in `shared` for the rest. Bump the version when the probe's fields
-- change. Outside Roblox every copy probes, so tests stay independent.
local PROBE_KEY = "__CelerLoadProbe4"

local function loadProbe(): any
	local store = if typeof(game) == "Instance" and type(shared) == "table" then shared else nil
	if store ~= nil then
		local cached = rawget(store, PROBE_KEY)
		if
			type(cached) == "table"
			and type(cached.u8EncodeMode) == "string"
			and cached.hasVector3Builtin == detectVector3Builtin()
		then
			return cached
		end
	end
	local results = runLoadProbe()
	if store ~= nil then
		rawset(store, PROBE_KEY, table.freeze(results))
	end
	return results
end

local probeResults = loadProbe()
Codecs.probeResults = probeResults

function Codecs.getHints(config: any)
	local fastMode = config.FastPathMode
	local boolMode = config.BoolDecodeMode
	local useStrOverride: boolean? = nil
	if fastMode == "string" then
		useStrOverride = true
	elseif fastMode == "loop" then
		useStrOverride = false
	end

	local useRows = probeResults.useRowsForBoolDecode
	if boolMode == "rows" then
		useRows = true
	elseif boolMode == "btest" then
		useRows = false
	end

	local useTree = probeResults.useTreeForBoolEncode
	if config.BoolEncodeMode == "tree" then
		useTree = true
	elseif config.BoolEncodeMode == "branch" then
		useTree = false
	end

	local u8Mode = config.U8EncodeMode
	local hasU8Override = u8Mode ~= nil and u8Mode ~= "auto"

	return {
		useTreeForBoolEncode = useTree,
		hasVector3Builtin = probeResults.hasVector3Builtin,
		u8EncodeMode = if hasU8Override
			then u8Mode
			elseif useStrOverride == true then "char"
			elseif useStrOverride == false then "loop"
			else probeResults.u8EncodeMode,
		u8TakesText = not hasU8Override and useStrOverride == nil,
		useStringForU8Decode = if useStrOverride ~= nil then useStrOverride else probeResults.useStringForU8Decode,
		useStringForU8Array = if useStrOverride ~= nil then useStrOverride else probeResults.useStringForU8Array,
		useStringForStringArray = if useStrOverride ~= nil then useStrOverride else probeResults.useStringForStringArray,
		useStringForStringArrayEncode = if useStrOverride ~= nil then useStrOverride else probeResults.useStringForStringArrayEncode,
		useStringForStringArrayDecode = if useStrOverride ~= nil then useStrOverride else probeResults.useStringForStringArrayDecode,
		useLutForU8StructEncode = if useStrOverride ~= nil then useStrOverride else probeResults.useLutForU8StructEncode,
		useStrByteForU8StructDecode = if useStrOverride ~= nil then useStrOverride else probeResults.useStrByteForU8StructDecode,
		useStringForDictEncode = if useStrOverride ~= nil then useStrOverride else probeResults.useStringForDictEncode,
		useStringForDictDecode = if useStrOverride ~= nil then useStrOverride else probeResults.useStringForDictDecode,
		useRowsForBoolDecode = useRows,
		useIpairsForVec3Encode = if useStrOverride ~= nil then useStrOverride else probeResults.useIpairsForVec3Encode,
		compiledCodecs = config.CompiledCodecs,
	}
end

-- Compiled Data.Any codecs, by descriptor: one holds about 9 KB, and a program that
-- forwards untyped values registers the same descriptor many times. A descriptor is
-- frozen when it is made, and the codec keeps nothing of a value after a call, so
-- events can share it. Only the last codec of a descriptor is kept, with every
-- setting it was compiled from; other settings compile a new one, and events keep
-- the one they registered with. Keys are weak and the codec does not refer to its
-- descriptor, so both go when nothing else holds them.
local anyCodecs: { [any]: any } = setmetatable({}, { __mode = "k" }) :: any

local function compileAny(schema: any, config: any, hints: any): any
	local made = anyCodecs[schema]
	if
		made ~= nil
		and made.maxString == config.MaxStringLength
		and made.maxBuffer == config.MaxBufferLength
		and made.maxArray == config.MaxArrayLength
		and made.maxMap == config.MaxMapLength
		and made.maxInstances == config.MaxInstancesPerPacket
		and made.maxDepth == config.MaxSchemaDepth
		and made.maxNodes == config.MaxAnyNodes
		and made.vectorBuiltin == hints.hasVector3Builtin
	then
		return made.codec
	end
	local codec = Dynamic.compileAny(config, hints, schema.enums, schema.unsupportedNil == true)
	if table.isfrozen(schema) then
		anyCodecs[schema] = {
			codec = codec,
			maxString = config.MaxStringLength,
			maxBuffer = config.MaxBufferLength,
			maxArray = config.MaxArrayLength,
			maxMap = config.MaxMapLength,
			maxInstances = config.MaxInstancesPerPacket,
			maxDepth = config.MaxSchemaDepth,
			maxNodes = config.MaxAnyNodes,
			vectorBuiltin = hints.hasVector3Builtin,
		}
	end
	return codec
end

-- A struct's codec: the runtime one, or the one Config.CompiledCodecs holds for
-- this schema. Only the latter needs the canonical text, and the module that
-- checks it is loaded the first time it is used.
local function compileStruct(
	struct: any,
	keys: { string },
	fieldCodecs: { any },
	hints: any,
	tagField: string?,
	tagValue: string?
): any
	local compiled = nil
	if hints.compiledCodecs ~= nil then
		local Compiled = require(script.Compiled) :: any
		compiled = Compiled.find(hints.compiledCodecs, Schema.canonicalize(struct, math.huge), keys, fieldCodecs)
	end
	return Structs.compile(keys, fieldCodecs, tagField, tagValue, compiled)
end

function Codecs.compile(schema: any, config: any, hints: any): any
	local kind, a, b = Schema.classify(schema, config.MaxSchemaDepth)
	if kind == "descriptor" then
		if a == "optional" then
			return Primitives.compileOptional(Codecs.compile(schema.inner, config, hints))
		elseif a == "literal" then
			return Primitives.compileLiteral(schema.values)
		elseif a == "flags" then
			return Compact.compileFlags(schema.names)
		elseif a == "fixed" then
			return Quantized.compileFixed(schema.min, schema.max, schema.bits)
		elseif a == "bstr" then
			return Primitives.makeStringCodec(schema.maxLen)
		elseif a == "bbuf" then
			return Primitives.makeBufferCodec(schema.maxLen)
		elseif a == "barr" then
			local elemCodec = Codecs.compile(schema.elem, config, hints)
			return Collections.compileArray(elemCodec, config, hints, Structs, schema.maxLen, schema.minLen)
		elseif a == "bmap" then
			local keyCodec = Codecs.compile(schema.key, config, hints)
			local valCodec = Codecs.compile(schema.val, config, hints)
			return Collections.compileMap(keyCodec, valCodec, config, hints, schema.maxLen)
		elseif a == "tuple" then
			local items = schema.items
			local elemCodecs = table.create(#items)
			for i = 1, #items do
				elemCodecs[i] = Codecs.compile(items[i], config, hints)
			end
			return Collections.compileTuple(elemCodecs)
		elseif a == "union" then
			local tagField = schema.tagField
			local names = schema.names
			local variants = schema.variants
			local compiled = table.create(#names)
			for i = 1, #names do
				local vName = names[i]
				local vSchema = variants[vName]
				if next(vSchema) == nil then
					compiled[i] = false
				else
					local keys = {}
					for k in vSchema do
						keys[#keys + 1] = k
					end
					table.sort(keys)
					local fieldCodecs = table.create(#keys)
					for j = 1, #keys do
						fieldCodecs[j] = Codecs.compile(vSchema[keys[j]], config, hints)
					end
					compiled[i] = compileStruct(vSchema, keys, fieldCodecs, hints, tagField, vName)
				end
			end
			return Structs.compileUnion(tagField, names, compiled)
		elseif a == "any" then
			return compileAny(schema, config, hints)
		elseif a == "oneof" then
			local variants = schema.variants
			local entries = table.create(#variants)
			for i = 1, #variants do
				local variant = variants[i]
				local vKind, vTag = Schema.classify(variant, config.MaxSchemaDepth)
				entries[i] = {
					kind = vKind,
					tag = if vKind == "descriptor" then vTag else nil,
					schema = variant,
					codec = Codecs.compile(variant, config, hints),
				}
			end
			return Dynamic.compileOneOf(entries, config)
		elseif a == "columns" then
			local keys: { string } = schema.keys
			local fieldCodecs = table.create(#keys)
			for i = 1, #keys do
				fieldCodecs[i] = Codecs.compile(schema.struct[keys[i]], config, hints)
			end
			return ReceiveModes.compileColumns(keys, fieldCodecs, schema.maxLen, config, hints)
		elseif a == "refilled" then
			local keys = {}
			for k in schema.struct do
				keys[#keys + 1] = k
			end
			table.sort(keys)
			local fieldCodecs = table.create(#keys)
			for i = 1, #keys do
				fieldCodecs[i] = Codecs.compile(schema.struct[keys[i]], config, hints)
			end
			local baseStruct = compileStruct(schema.struct, keys, fieldCodecs, hints)
			if schema.mode == "struct" then
				return ReceiveModes.compileRefilledStruct(keys, fieldCodecs, baseStruct)
			end
			local maxLen = math.min(schema.maxLen or config.MaxArrayLength, 65535)
			local minLen = schema.minLen or 0
			local arrayCodec = Collections.compileArray(baseStruct, config, hints, Structs, maxLen, minLen)
			return ReceiveModes.compileRefilledArray(keys, fieldCodecs, baseStruct, arrayCodec, maxLen, minLen, hints)
		elseif a == "view" then
			local keys: { string } = schema.keys
			local fieldCodecs = table.create(#keys)
			for i = 1, #keys do
				fieldCodecs[i] = Codecs.compile(schema.struct[keys[i]], config, hints)
			end
			local baseStruct = compileStruct(schema.struct, keys, fieldCodecs, hints)
			local maxLen = math.min(schema.maxLen or config.MaxArrayLength, 65535)
			local arrayCodec = Collections.compileArray(baseStruct, config, hints, Structs, maxLen, 0)
			return ReceiveModes.compileView(keys, fieldCodecs, baseStruct, arrayCodec, maxLen)
		end
		local prim = Primitives.get(a, config, hints)
		if prim ~= nil then
			return prim
		end
		local rbxCodec = Roblox.get(a)
		if rbxCodec ~= nil then
			return rbxCodec
		end
		local compact = Compact.get(a)
		if compact ~= nil then
			return compact
		end
		local qCodec = Quantized.get(a)
		if qCodec ~= nil then
			return qCodec
		end
		error(`Celer: unknown schema primitive '{tostring(a)}'`, 0)
	elseif kind == "array" then
		local elemCodec = Codecs.compile(a, config, hints)
		return Collections.compileArray(elemCodec, config, hints, Structs)
	elseif kind == "map" then
		local keyCodec = Codecs.compile(a, config, hints)
		local valCodec = Codecs.compile(b, config, hints)
		return Collections.compileMap(keyCodec, valCodec, config, hints)
	elseif kind == "struct" then
		local keys = a :: { string }
		local fieldCodecs = table.create(#keys)
		for i = 1, #keys do
			fieldCodecs[i] = Codecs.compile(schema[keys[i]], config, hints)
		end
		return compileStruct(schema, keys, fieldCodecs, hints)
	end
	error(`Celer: unhandled schema kind '{kind}'`, 0)
end

return Codecs
