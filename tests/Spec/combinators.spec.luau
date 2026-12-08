--!strict
-- Tests for bounded constructors (Data.string, Data.buffer, Data.array, Data.map),
-- Data.tuple, and Data.union (encode/decode, limits, hostile tags, schema validation, FakeNetwork).

local Loader = require("../Harness/Loader")
local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")
local Vector3 = roblox.Vector3
local Vector2 = roblox.Vector2
local Instance = roblox.Instance

local function loadWithMode(fastMode: string, boolMode: string)
	local c = Loader.new():require("src/init.luau")
	c.Config.FastPathMode = fastMode
	c.Config.BoolDecodeMode = boolMode
	return c
end

local Celer = loadWithMode("auto", "auto")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Schema = Celer._Schema

local function expectError(fn: () -> (), label: string)
	local ok = pcall(fn)
	assert(not ok, `expected error for {label}`)
end

-- 1. Bounded Data.string(maxLen) & Data.buffer(maxLen)
do
	local s6 = Compiler.compileType(Data.string(6), Celer.Config)
	local b4 = Compiler.compileType(Data.buffer(4), Celer.Config)
	local buf = buffer.create(128)

	local eS = s6.encode(buf, 0, "abcdef", {})
	local decS, rS = s6.decode(buf, 0, eS, {})
	assert(decS == "abcdef" and rS == eS, "bounded string valid")
	expectError(function() s6.encode(buf, 0, "abcdefg", {}) end, "bounded string over limit")

	-- Hostile over-limit decode against Data.string(6)
	local bigStr = Compiler.compileType(Data.String, Celer.Config)
	local eBig = bigStr.encode(buf, 0, "1234567", {})
	expectError(function() s6.decode(buf, 0, eBig, {}) end, "bounded string decode over limit")

	local srcB = buffer.fromstring("1234")
	local eB = b4.encode(buf, 0, srcB, {})
	local decB, rB = b4.decode(buf, 0, eB, {})
	assert(buffer.tostring(decB) == "1234" and rB == eB, "bounded buffer valid")
	expectError(function() b4.encode(buf, 0, buffer.create(5), {}) end, "bounded buffer over limit")

	local bigBuf = Compiler.compileType(Data.Buffer, Celer.Config)
	local eBigB = bigBuf.encode(buf, 0, buffer.create(5), {})
	expectError(function() b4.decode(buf, 0, eBigB, {}) end, "bounded buffer decode over limit")

	-- Explicit > default Config.MaxStringLength works when asked
	local bigExplicit = Compiler.compileType(Data.string(20000), Celer.Config)
	local bigWork = buffer.create(30000)
	local e20k = bigExplicit.encode(bigWork, 0, string.rep("k", 20000), {})
	local out20k = bigExplicit.decode(bigWork, 0, e20k, {})
	assert(#out20k == 20000, "explicit Data.string(20000) exceeds default 16384")
end

-- 2. Bounded Data.array(elem, maxLen, minLen) across specialized and generic types
do
	local buf = buffer.create(2048)
	local cases = {
		{ name = "u8", schema = function(D: any) return D.array(D.NumberU8, 4, 2) end, good = { 10, 20 }, tooFew = { 10 }, tooMany = { 1, 2, 3, 4, 5 } },
		{ name = "bool", schema = function(D: any) return D.array(D.Boolean, 4, 2) end, good = { true, false, true }, tooFew = { true }, tooMany = { true, false, true, false, true } },
		{ name = "str", schema = function(D: any) return D.array(D.string(5), 3, 1) end, good = { "hi", "abcde" }, tooFew = {}, tooMany = { "a", "b", "c", "d" } },
		{ name = "v3", schema = function(D: any) return D.array(D.Vector3F32, 2, 1) end, good = { Vector3.new(1, 2, 3) }, tooFew = {}, tooMany = { Vector3.new(), Vector3.new(), Vector3.new() } },
		{ name = "u8struct", schema = function(D: any) return D.array({ a = D.NumberU8, b = D.NumberU8 }, 2, 1) end, good = { { a = 1, b = 2 } }, tooFew = {}, tooMany = { { a = 1, b = 2 }, { a = 3, b = 4 }, { a = 5, b = 6 } } },
	}
	for _, tc in cases do
		local cStr = loadWithMode("string", "rows")
		local cLoop = loadWithMode("loop", "btest")
		local encStr = cStr._Compiler.compileType(tc.schema(cStr.Data), cStr.Config)
		local decLoop = cLoop._Compiler.compileType(tc.schema(cLoop.Data), cLoop.Config)
		local e = encStr.encode(buf, 0, tc.good, {})
		local out, r = decLoop.decode(buf, 0, e, {})
		assert(r == e and #out == #tc.good, `bounded array parity {tc.name}`)
		expectError(function() encStr.encode(buf, 0, tc.tooFew, {}) end, `tooFew {tc.name}`)
		expectError(function() encStr.encode(buf, 0, tc.tooMany, {}) end, `tooMany {tc.name}`)

		-- Hostile wire count outside [min, max]
		local unbounded = Compiler.compileType({ tc.schema(Data).elem }, Celer.Config)
		local eFew = unbounded.encode(buf, 0, tc.tooFew, {})
		expectError(function() decLoop.decode(buf, 0, eFew, {}) end, `decode tooFew {tc.name}`)
		local eMany = unbounded.encode(buf, 0, tc.tooMany, {})
		expectError(function() decLoop.decode(buf, 0, eMany, {}) end, `decode tooMany {tc.name}`)
	end
end

-- 3. Bounded Data.map(K, V, maxLen)
do
	local buf = buffer.create(1024)
	local bm = Compiler.compileType(Data.map(Data.string(4), Data.NumberU8, 2), Celer.Config)
	local e = bm.encode(buf, 0, { ab = 1, cd = 2 }, {})
	local out, r = bm.decode(buf, 0, e, {})
	assert(r == e and out.ab == 1 and out.cd == 2, "bounded map round trip")
	expectError(function() bm.encode(buf, 0, { a = 1, b = 2, c = 3 }, {}) end, "bounded map encode max")
	expectError(function() bm.encode(buf, 0, { toolong = 1 }, {}) end, "bounded map key max")

	local gm = Compiler.compileType(Data.map(Data.NumberU16, Data.Boolean, 1), Celer.Config)
	local eg = gm.encode(buf, 0, { [10] = true }, {})
	local og = gm.decode(buf, 0, eg, {})
	assert(og[10] == true, "bounded generic map")
	expectError(function() gm.encode(buf, 0, { [1] = true, [2] = false }, {}) end, "bounded generic map max")
end

-- 4. Data.tuple(...) (1, 2, 3, 4, 6 elements)
do
	local buf = buffer.create(512)
	local t1 = Compiler.compileType(Data.tuple(Data.NumberU8), Celer.Config)
	assert(t1.fixedSize == 1, "tuple1 fixedSize")
	local e1 = t1.encode(buf, 0, { 99 }, {})
	local o1 = t1.decode(buf, 0, e1, {})
	assert(o1[1] == 99, "tuple1")

	local t4 = Compiler.compileType(Data.tuple(Data.NumberU8, Data.Boolean, Data.String, Data.Vector2F32), Celer.Config)
	assert(t4.fixedSize == nil, "tuple4 var fixedSize")
	local e4 = t4.encode(buf, 0, { 7, false, "tup", Vector2.new(3, 4) }, {})
	local o4 = t4.decode(buf, 0, e4, {})
	assert(o4[1] == 7 and o4[2] == false and o4[3] == "tup" and o4[4] == Vector2.new(3, 4), "tuple4")

	local t6 = Compiler.compileType(
		Data.tuple(Data.NumberU8, Data.NumberU8, Data.NumberU8, Data.NumberU8, Data.NumberU8, Data.NumberU8),
		Celer.Config
	)
	assert(t6.fixedSize == 6, "tuple6 fixedSize")
	local e6 = t6.encode(buf, 0, { 1, 2, 3, 4, 5, 6 }, {})
	local o6 = t6.decode(buf, 0, e6, {})
	assert(o6[1] == 1 and o6[6] == 6, "tuple6")
end

-- 5. Data.union(tagField, variants)
do
	local Action = Data.union("kind", {
		Idle = {},
		Move = { pos = Data.Vector3F32, speed = Data.NumberF32 },
		Equip = { item = Data.Instance, slot = Data.NumberU8 },
	})
	local codec = Compiler.compileType(Action, Celer.Config)
	local buf = buffer.create(256)

	-- Unit variant
	local eIdle = codec.encode(buf, 0, { kind = "Idle" }, {})
	assert(eIdle == 1, "unit union variant is 1 byte")
	local oIdle, rIdle = codec.decode(buf, 0, eIdle, {})
	assert(rIdle == 1 and oIdle.kind == "Idle", "unit union decode")

	-- Struct variant
	local eMove = codec.encode(buf, 0, { kind = "Move", pos = Vector3.new(1, 2, 3), speed = 16 }, {})
	local oMove, rMove = codec.decode(buf, 0, eMove, {})
	assert(rMove == eMove and oMove.kind == "Move" and oMove.pos == Vector3.new(1, 2, 3) and oMove.speed == 16, "Move union")

	-- Variant with Instance
	local part = Instance.new("Part")
	local insts: { any } = {}
	local eEq = codec.encode(buf, 0, { kind = "Equip", item = part, slot = 2 }, insts)
	local oEq, rEq = codec.decode(buf, 0, eEq, insts)
	assert(rEq == eEq and oEq.kind == "Equip" and oEq.item == part and oEq.slot == 2, "Equip union with Instance")

	-- Hostile tag byte & unknown tag on encode
	expectError(function() codec.encode(buf, 0, { kind = "Fly" }, {}) end, "unknown union variant encode")
	buffer.writeu8(buf, 0, 99)
	expectError(function() codec.decode(buf, 0, 1, {}) end, "invalid union tag byte decode")

	-- Invalid union definitions
	expectError(function() Data.union("", { A = {} }) end, "empty tagField")
	expectError(function() Data.union("kind", {}) end, "empty union variants")
	expectError(function() Data.union("kind", { Bad = { kind = Data.NumberU8 } }) end, "union field colliding with tagField")

	-- Schema hash distinguishes variants
	assert(
		Schema.hashSchemas({ Data.union("kind", { A = {}, B = { x = Data.NumberU8 } }) })
			~= Schema.hashSchemas({ Data.union("kind", { A = {}, B = { x = Data.NumberU16 } }) }),
		"union schema hash changes with variant fields"
	)

	-- End-to-end event over FakeNetwork with union + tuple
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local function makeUnion(D: any)
		return D.union("type", {
			Ping = {},
			Chat = { text = D.string(32) },
		})
	end
	local evS = s:register("Act", makeUnion(s.Data))
	local evC = c:register("Act", makeUnion(c.Data))
	net.flushDeferred()

	local got = {}
	evS.OnServerEvent:Connect(function(_, payload)
		got[#got + 1] = payload
	end)
	evC:FireServer({ type = "Ping" })
	evC:FireServer({ type = "Chat", text = "hello" })
	c:flush()
	assert(#got == 2 and got[1].type == "Ping" and got[2].type == "Chat" and got[2].text == "hello", "FakeNetwork union")
end

print("combinators.spec: all bounded, tuple, and union tests passed")
