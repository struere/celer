--!strict
-- Celer v0.3.1 Data.Any hardening, upfront container node accounting, and
-- pure-Luau encoder/decoder parity regressions.

local Loader = require("../Harness/Loader")
local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")

local Vector3 = roblox.Vector3
local Vector2 = roblox.Vector2
local Color3 = roblox.Color3
local UDim = roblox.UDim
local UDim2 = roblox.UDim2
local BrickColor = roblox.BrickColor
local NumberRange = roblox.NumberRange
local Rect = roblox.Rect
local Vector2int16 = roblox.Vector2int16
local Vector3int16 = roblox.Vector3int16
local Region3int16 = roblox.Region3int16
local Faces = roblox.Faces
local Axes = roblox.Axes
local Enum = roblox.Enum

local Celer = Loader.new():require("src/init.luau")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Codecs = Celer._Codecs
local Roblox = Loader.new():require("src/Codecs/Roblox.luau")
local Primitives = Loader.new():require("src/Codecs/Primitives.luau")

local work = buffer.create(2 * 1024 * 1024)

local function expectError(fn: () -> (), label: string, fragment: string?)
	local ok, err = pcall(fn)
	assert(not ok, `expected error for {label}`)
	if fragment ~= nil then
		assert(string.find(tostring(err), fragment, 1, true), `{label}: unexpected error {err}`)
	end
end

local function compileAny(config: any?, opts: any?): any
	return Compiler.compileType(if opts ~= nil then Data.any(opts) else Data.Any, config or Celer.Config)
end

local function readBytes(buf: buffer, len: number): string
	return buffer.readstring(buf, 0, len)
end

-- 1. Nested-list preallocation DoS regression (Opus 8,384-byte attack).
-- Before v0.3.1, 31 nested T_ARRAY headers each claimed ~8,192 elements using the
-- same remaining packet bytes and allocated ~4.1 MB of table arrays before failing.
do
	local any = compileAny()
	local maxNodes = Celer.Config.MaxAnyNodes -- 8192
	local levels = 31
	local header = buffer.create(9000)
	local o = 0
	for lvl = 0, levels - 1 do
		local claim = maxNodes - lvl
		buffer.writeu8(header, o, 27) -- T_ARRAY
		buffer.writeu8(header, o + 1, 255) -- long length
		buffer.writeu32(header, o + 2, claim)
		o += 6
	end
	local payloadLen = 8384
	assert(o + maxNodes <= payloadLen, "crafted packet has enough trailing bytes to pass underrun")

	-- Warm up error path outside measurement, then assert heap stays strictly bounded.
	expectError(function()
		any.decode(header, 0, payloadLen, {})
	end, "nested list amplification warmup", "more than 8192")

	local memBefore = collectgarbage("count")
	local ok, err = pcall(any.decode, header, 0, payloadLen, {})
	local deltaKB = collectgarbage("count") - memBefore
	assert(not ok and string.find(tostring(err), "more than 8192", 1, true), `expected MaxAnyNodes error, got {err}`)
	assert(deltaKB < 512, `nested T_ARRAY preallocation delta too high: {deltaKB} KB`)

	-- Two-level variant where level 0 alone is <= maxNodes (4,096) and level 1 pushes past 8,192.
	local buf2 = buffer.create(8384)
	buffer.writeu8(buf2, 0, 27) -- T_ARRAY
	buffer.writeu8(buf2, 1, 255)
	buffer.writeu32(buf2, 2, 4096)
	buffer.writeu8(buf2, 6, 27) -- T_ARRAY at element 1
	buffer.writeu8(buf2, 7, 255)
	buffer.writeu32(buf2, 8, 4096) -- 1 + 4096 + 4096 = 8193 > 8192
	local m2 = collectgarbage("count")
	local ok2, err2 = pcall(any.decode, buf2, 0, 8384, {})
	local d2 = collectgarbage("count") - m2
	assert(not ok2 and string.find(tostring(err2), "more than 8192", 1, true), `expected 2-level MaxAnyNodes error, got {err2}`)
	assert(d2 < 512, `2-level T_ARRAY preallocation delta too high: {d2} KB`)
end

-- 2. Exact MaxAnyNodes boundaries across T_ARRAY, T_MAP, and T_MIXED (encode & decode)
-- plus truncated-buffer precedence ("underrun" before "more than").
do
	local cfg = table.clone(Celer.Config)
	cfg.MaxAnyNodes = 5
	cfg.MaxArrayLength = 100
	cfg.MaxMapLength = 100
	local any = compileAny(cfg)

	-- Root (1) + 4 array items = 5 -> ok; +5 = 6 -> error.
	local n4 = any.encode(work, 0, { 1, 2, 3, 4 }, {})
	local dec4, off4 = any.decode(work, 0, n4, {})
	assert(off4 == n4 and #dec4 == 4 and dec4[4] == 4, "T_ARRAY at exact MaxAnyNodes=5")
	expectError(function()
		any.encode(work, 0, { 1, 2, 3, 4, 5 }, {})
	end, "T_ARRAY encode over budget", "more than 5")

	-- Truncated array claiming 20 items in 2 bytes must still fail with underrun first.
	local shortArr = buffer.fromstring(string.char(27, 20, 3, 1))
	expectError(function()
		any.decode(shortArr, 0, 4, {})
	end, "short T_ARRAY claims more bytes than packet", "underrun")

	-- Map: Root (1) + 2 pairs * 2 = 5 -> ok; 3 pairs -> 7 > 5 -> error.
	local nMap = any.encode(work, 0, { a = 1, b = 2 }, {})
	local decMap, offMap = any.decode(work, 0, nMap, {})
	assert(offMap == nMap and decMap.a == 1 and decMap.b == 2, "T_MAP at exact MaxAnyNodes=5")
	expectError(function()
		any.encode(work, 0, { a = 1, b = 2, c = 3 }, {})
	end, "T_MAP encode over budget", "more than 5")

	local bigMapBuf = buffer.create(64)
	buffer.writeu8(bigMapBuf, 0, 28) -- T_MAP
	buffer.writeu8(bigMapBuf, 1, 3) -- 3 pairs = 6 nodes + 1 = 7 > 5
	for i = 0, 5 do
		buffer.writeu8(bigMapBuf, 2 + i, 1) -- T_TRUE (6 bytes >= 3*2)
	end
	expectError(function()
		any.decode(bigMapBuf, 0, 8, {})
	end, "T_MAP decode over budget", "more than 5")

	-- Mixed: Root (1) + 2 list items + 1 pair * 2 = 5 -> ok; 2 list + 2 pairs = 7 > 5 -> error.
	local nMix = any.encode(work, 0, { 10, 20, tag = "ok" } :: any, {})
	local decMix, offMix = any.decode(work, 0, nMix, {})
	assert(offMix == nMix and decMix[1] == 10 and decMix[2] == 20 and decMix.tag == "ok", "T_MIXED exact budget")
	expectError(function()
		any.encode(work, 0, { 10, 20, a = 1, b = 2 } :: any, {})
	end, "T_MIXED encode over budget", "more than 5")

	-- Hostile T_MIXED exceeding budget inside the trailing map pairs on decode.
	local badMixBuf = buffer.create(64)
	buffer.writeu8(badMixBuf, 0, 29) -- T_MIXED
	buffer.writeu8(badMixBuf, 1, 2) -- 2 list items (nodes = 1 + 2 = 3)
	buffer.writeu8(badMixBuf, 2, 1) -- T_TRUE
	buffer.writeu8(badMixBuf, 3, 2) -- T_FALSE
	buffer.writeu8(badMixBuf, 4, 2) -- 2 map pairs (nodes = 3 + 4 = 7 > 5)
	for i = 0, 3 do
		buffer.writeu8(badMixBuf, 5 + i, 1)
	end
	expectError(function()
		any.decode(badMixBuf, 0, 9, {})
	end, "T_MIXED decode over budget", "more than 5")
end

-- 3. Fused T_U8 / T_STR wire parity (scalars, array items, short/long map keys & values).
do
	local any = compileAny()
	local u8Cases = { 0, 1, 127, 254, 255 }
	for _, n in u8Cases do
		local nEnc = any.encode(work, 0, n, {})
		assert(nEnc == 2 and buffer.readu8(work, 0) == 3 and buffer.readu8(work, 1) == n, `T_U8 wire {n}`)
		local back, off = any.decode(work, 0, nEnc, {})
		assert(off == nEnc and back == n, `T_U8 roundtrip {n}`)
	end

	local strCases = { "", "a", string.rep("z", 254), string.rep("q", 255), string.rep("k", 300) }
	for _, s in strCases do
		local expectedLen = if #s < 255 then 2 + #s else 6 + #s
		local nEnc = any.encode(work, 0, s, {})
		assert(nEnc == expectedLen and buffer.readu8(work, 0) == 8, `T_STR wire len {#s}`)
		local back, off = any.decode(work, 0, nEnc, {})
		assert(off == nEnc and back == s, `T_STR roundtrip len {#s}`)
	end

	-- Long & short string keys inside T_MAP and T_MIXED.
	local mapPayload: { [any]: any } = {
		[""] = 0,
		a = 255,
		[string.rep("m", 254)] = "edge254",
		[string.rep("L", 255)] = "edge255",
		[string.rep("W", 300)] = "edge300",
	}
	local nMap = any.encode(work, 0, mapPayload, {})
	local decMap, offMap = any.decode(work, 0, nMap, {})
	assert(offMap == nMap, "map long/short string keys full consumption")
	for k, v in mapPayload do
		assert(decMap[k] == v, `map value mismatch for len {#k}`)
	end

	-- Decoded map string key limit check & underrun checks inside T_MAP.
	local smallCfg = table.clone(Celer.Config)
	smallCfg.MaxStringLength = 4
	local smallAny = compileAny(smallCfg)
	local overKey = buffer.create(32)
	buffer.writeu8(overKey, 0, 28) -- T_MAP
	buffer.writeu8(overKey, 1, 1) -- 1 pair
	buffer.writeu8(overKey, 2, 8) -- T_STR
	buffer.writeu8(overKey, 3, 5) -- len 5 > 4
	buffer.writestring(overKey, 4, "abcde")
	buffer.writeu8(overKey, 9, 1) -- T_TRUE
	expectError(function()
		smallAny.decode(overKey, 0, 10, {})
	end, "T_MAP key exceeding MaxStringLength", "exceeds limit 4")

	local truncKey = buffer.create(8)
	buffer.writeu8(truncKey, 0, 28)
	buffer.writeu8(truncKey, 1, 1)
	buffer.writeu8(truncKey, 2, 8) -- T_STR
	buffer.writeu8(truncKey, 3, 255) -- expects 4-byte len (needs offset+6 <= limit)
	expectError(function()
		smallAny.decode(truncKey, 0, 5, {})
	end, "T_MAP truncated long string key", "underrun")

	-- Array list + string/non-string mixed keys under encode & decode.
	local mixedIn: { [any]: any } = { 1, 2, 255, name = "hero", [400] = "sparse", [Vector2.new(1, 2)] = true }
	local nMix = any.encode(work, 0, mixedIn, {})
	local decMix, offMix = any.decode(work, 0, nMix, {})
	assert(offMix == nMix and decMix[1] == 1 and decMix[2] == 2 and decMix[3] == 255)
	local foundV2 = false
	for k, v in decMix do
		if typeof(k) == "Vector2" and k == Vector2.new(1, 2) and v == true then
			foundV2 = true
		end
	end
	assert(decMix.name == "hero" and decMix[400] == "sparse" and foundV2, "mixed map keys decoded")
end

-- 4. Direct raw datatype encoders must be byte-for-byte identical to Roblox.lua / Primitives.lua.
do
	local any = compileAny()
	local hints = Codecs.getHints(Celer.Config)
	local refBuf = buffer.create(1024)

	local function checkWireParity(tagByte: number, codec: any, val: any, label: string)
		local nAny = any.encode(work, 0, val, {})
		buffer.writeu8(refBuf, 0, tagByte)
		local nRef = codec.encode(refBuf, 1, val, {})
		assert(nAny == nRef, `{label}: byte len {nAny} ~= {nRef}`)
		assert(readBytes(work, nAny) == readBytes(refBuf, nRef), `{label}: wire mismatch`)
		local back, off = any.decode(work, 0, nAny, {})
		assert(off == nAny and back == val, `{label}: roundtrip mismatch`)
	end

	checkWireParity(11, Primitives.get("v2", Celer.Config, hints), Vector2.new(1.25, -9.5), "Vector2")
	checkWireParity(14, Roblox.get("color3f32"), Color3.new(0.1, 0.5, 0.9), "Color3")
	checkWireParity(17, Roblox.get("udim"), UDim.new(0.25, -14), "UDim")
	checkWireParity(17, Roblox.get("udim"), UDim.new(0.5, 2147483647), "UDim max i32")
	checkWireParity(17, Roblox.get("udim"), UDim.new(-0.5, -2147483648), "UDim min i32")
	checkWireParity(18, Roblox.get("udim2"), UDim2.new(0.5, 20, 1, -30), "UDim2")
	checkWireParity(18, Roblox.get("udim2"), UDim2.new(0, 2147483647, 1, -2147483648), "UDim2 bounds")
	checkWireParity(19, Roblox.get("brickcolor"), BrickColor.new("Bright red"), "BrickColor")
	checkWireParity(20, Roblox.get("numrange"), NumberRange.new(-3.5, 12.25), "NumberRange")
	checkWireParity(21, Roblox.get("rect"), Rect.new(-2, 4, 8, 16), "Rect")
	checkWireParity(22, Roblox.get("v2i16"), Vector2int16.new(-120, 450), "Vector2int16")
	checkWireParity(22, Roblox.get("v2i16"), Vector2int16.new(-32768, 32767), "Vector2int16 bounds")
	checkWireParity(23, Roblox.get("v3i16"), Vector3int16.new(-32768, 200, 32767), "Vector3int16")
	checkWireParity(24, Roblox.get("r3i16"), Region3int16.new(Vector3int16.new(-5, 0, 1), Vector3int16.new(5, 10, 20)), "Region3int16")
	checkWireParity(25, Roblox.get("faces"), Faces.new(Enum.NormalId.Top, Enum.NormalId.Front, Enum.NormalId.Left), "Faces")
	checkWireParity(26, Roblox.get("axes"), Axes.new(Enum.Axis.X, Enum.Axis.Z), "Axes")
	checkWireParity(10, Primitives.get("v3", Celer.Config, hints), Vector3.new(3.5, -7, 12.5), "Vector3")

	local bufCodec = Primitives.makeBufferCodec(Celer.Config.MaxBufferLength)
	for _, s in { "", "ab", string.rep("B", 260) } do
		local raw = buffer.fromstring(s)
		local nAny = any.encode(work, 0, raw, {})
		buffer.writeu8(refBuf, 0, 9)
		local nRef = bufCodec.encode(refBuf, 1, raw, {})
		assert(nAny == nRef and readBytes(work, nAny) == readBytes(refBuf, nRef), `buffer len {#s} parity`)
		local back, off = any.decode(work, 0, nAny, {})
		assert(off == nAny and buffer.readstring(back, 0, buffer.len(back)) == s, `buffer len {#s} roundtrip`)
	end
end

-- 5. Listed and unlisted EnumItem fast paths across repeated encodes + lenient mode.
do
	local any = compileAny()
	local listed = compileAny(nil, { enums = { Enum.KeyCode, Enum.Material } })
	local enumRef = Primitives.get("enum", Celer.Config, Codecs.getHints(Celer.Config))
	local refBuf = buffer.create(256)

	for round = 1, 3 do
		-- First hit fills unlistedEnumWire cache; subsequent rounds read packed wire string.
		local nU = any.encode(work, 0, Enum.Material.Neon, {})
		buffer.writeu8(refBuf, 0, 15)
		local nRef = enumRef.encode(refBuf, 1, Enum.Material.Neon, {})
		assert(nU == nRef and readBytes(work, nU) == readBytes(refBuf, nRef), `unlisted Enum parity round {round}`)
		local out, off = any.decode(work, 0, nU, {})
		assert(off == nU and out == Enum.Material.Neon, `unlisted Enum roundtrip round {round}`)

		-- Listed enums must stay 3 bytes (T_ENUM_LISTED+i .. u16 Value).
		local nL = listed.encode(work, 0, Enum.KeyCode.W, {})
		assert(nL == 3, `listed KeyCode expected 3 bytes, got {nL}`)
		local outL, offL = listed.decode(work, 0, nL, {})
		assert(offL == 3 and outL == Enum.KeyCode.W, `listed KeyCode round {round}`)

		local nM = listed.encode(work, 0, Enum.Material.Plastic, {})
		assert(nM == 3, `listed Material expected 3 bytes, got {nM}`)
		local outM, offM = listed.decode(work, 0, nM, {})
		assert(offM == 3 and outM == Enum.Material.Plastic, `listed Material round {round}`)
	end

	-- Lenient mode with mixed unsupported keys and list entries.
	local lenient = compileAny(nil, { unsupported = "nil" })
	local payload: { [any]: any } = {
		10,
		function() end,
		20,
		keep = "yes",
		[function() end] = "drop-me",
		[coroutine.create(function() end)] = "drop-thread",
		[true] = "keep-bool",
	}
	local nLen = lenient.encode(work, 0, payload, {})
	local decLen, offLen = lenient.decode(work, 0, nLen, {})
	assert(
		offLen == nLen
			and decLen[1] == 10
			and decLen[2] == nil
			and decLen[3] == 20
			and decLen.keep == "yes"
			and decLen[true] == "keep-bool"
	)
	local c = 0
	for _ in decLen do
		c += 1
	end
	assert(c == 4, `expected 4 kept keys, got {c}`)
end

-- 6. End-to-end FakeNetwork sanity check with Data.Any mixed payloads + stats intact.
do
	local net = FakeNetwork.new()
	net.addPlayer("Alice", true)
	local s = Loader.new({ game = net.serverGame, task = net.task, os = net.os, Instance = net.Instance }):require("src/init.luau")
	local c = Loader.new({ game = net.clientGame, task = net.task, os = net.os, Instance = net.Instance }):require("src/init.luau")
	local evS = s:register("DynamicAnyV031", s.Data.any({ enums = { Enum.Material } }))
	local evC = c:register("DynamicAnyV031", c.Data.any({ enums = { Enum.Material } }))
	net.flushDeferred()

	local got: any = nil
	evS.OnServerEvent:Connect(function(_plr, val)
		got = val
	end)
	evC:FireServer({ mat = Enum.Material.Neon, stats = { 1, 2, 255 }, pos = Vector3.new(4, 5, 6) })
	net.stepHeartbeat()
	net.stepHeartbeat()
	assert(got ~= nil and got.mat == Enum.Material.Neon and got.stats[3] == 255 and got.pos == Vector3.new(4, 5, 6), "end-to-end DynamicAny roundtrip")
	assert(s:stats().DecodeErrors == 0, "no decode errors")
end

print("v031_dynamic.spec: passed")
