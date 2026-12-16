--!strict
-- Tests for Milestone 2 opt-in low-allocation receive modes:
-- Data.columns, Data.refilled, and Data.view (including cross-side hash/wire parity).

local Loader = require("../Harness/Loader")
local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")
local Vector3 = roblox.Vector3

local Celer = Loader.new():require("src/init.luau")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Schema = Celer._Schema

local function expectError(fn: () -> (), label: string)
	local ok = pcall(fn)
	assert(not ok, `expected error for {label}`)
end

-- 1. Data.columns (all-u8 Entities, mixed types, empty, error cases)
do
	local buf = buffer.create(16384)
	local entCols = Data.columns({
		id = Data.NumberU8,
		x = Data.NumberU8,
		y = Data.NumberU8,
		z = Data.NumberU8,
		vx = Data.NumberU8,
		vy = Data.NumberU8,
	})
	local codec = Compiler.compileType(entCols, Celer.Config)
	local payload = {
		id = { 1, 2, 3 },
		x = { 10, 20, 30 },
		y = { 40, 50, 60 },
		z = { 70, 80, 90 },
		vx = { 100, 110, 120 },
		vy = { 130, 140, 150 },
	}
	local endOff = codec.encode(buf, 0, payload, {})
	assert(endOff == 2 + 3 * 6, "columns wire size")
	local out, readOff = codec.decode(buf, 0, endOff, {})
	assert(readOff == endOff and #out.id == 3 and out.id[2] == 2 and out.vy[3] == 150, "u8 columns decode")

	-- Empty columns
	local eEmpty = codec.encode(buf, 0, { id = {}, x = {}, y = {}, z = {}, vx = {}, vy = {} }, {})
	local oEmpty, rEmpty = codec.decode(buf, 0, eEmpty, {})
	assert(rEmpty == eEmpty and #oEmpty.id == 0 and #oEmpty.vy == 0, "empty columns")

	-- Mixed types (Vector3F32, Boolean, String, NumberU16)
	local mixedCols = Data.columns({
		active = Data.Boolean,
		name = Data.String,
		pos = Data.Vector3F32,
		hp = Data.NumberU16,
	}, 10)
	local mc = Compiler.compileType(mixedCols, Celer.Config)
	local mIn = {
		active = { true, false, true, false, true, false, true, false, true },
		name = { "a", "bb", "ccc", "d", "ee", "f", "g", "hh", "iii" },
		pos = {
			Vector3.new(1, 2, 3), Vector3.new(4, 5, 6), Vector3.new(7, 8, 9),
			Vector3.new(10, 11, 12), Vector3.new(13, 14, 15), Vector3.new(16, 17, 18),
			Vector3.new(19, 20, 21), Vector3.new(22, 23, 24), Vector3.new(25, 26, 27),
		},
		hp = { 100, 200, 300, 400, 500, 600, 700, 800, 900 },
	}
	local eM = mc.encode(buf, 0, mIn, {})
	local oM, rM = mc.decode(buf, 0, eM, {})
	assert(rM == eM and oM.active[9] == true and oM.name[3] == "ccc" and oM.pos[5] == Vector3.new(13, 14, 15) and oM.hp[9] == 900,
		"mixed columns decode")

	-- Mismatched column length & maxLen limit
	expectError(function()
		mc.encode(buf, 0, { active = { true }, name = { "a", "b" }, pos = { Vector3.new() }, hp = { 1 } }, {})
	end, "mismatched column length")
	expectError(function()
		Compiler.compileType(Data.columns({ x = Data.NumberU8 }, 2), Celer.Config).encode(buf, 0, { x = { 1, 2, 3 } }, {})
	end, "columns maxLen encode")
	expectError(function()
		local tmp = buffer.create(4)
		buffer.writeu16(tmp, 0, 500)
		mc.decode(tmp, 0, 4, {})
	end, "columns hostile truncated buffer")
end

-- 2. Data.refilled (array of structs + single struct + cross-side FakeNetwork)
do
	local buf = buffer.create(4096)
	local entStruct = { id = Data.NumberU8, x = Data.NumberU8, y = Data.NumberU8, z = Data.NumberU8, vx = Data.NumberU8, vy = Data.NumberU8 }
	local refilledArrSchema = Data.refilled({ entStruct })
	assert(Schema.hashSchemas({ { entStruct } }) == Schema.hashSchemas({ refilledArrSchema }), "refilled array schema hash parity")

	local codec = Compiler.compileType(refilledArrSchema, Celer.Config)
	local e1 = codec.encode(buf, 0, {
		{ id = 1, x = 2, y = 3, z = 4, vx = 5, vy = 6 },
		{ id = 7, x = 8, y = 9, z = 10, vx = 11, vy = 12 },
		{ id = 13, x = 14, y = 15, z = 16, vx = 17, vy = 18 },
	}, {})
	local out1 = codec.decode(buf, 0, e1, {})
	local item1Ref = out1[1]
	assert(#out1 == 3 and out1[2].id == 7 and out1[3].vy == 18, "refilled array first decode")

	-- Second decode with smaller length (3 -> 1) reuses out1 and item1Ref and clears trailing items
	local e2 = codec.encode(buf, 0, { { id = 99, x = 1, y = 2, z = 3, vx = 4, vy = 5 } }, {})
	local out2 = codec.decode(buf, 0, e2, {})
	assert(out2 == out1 and out2[1] == item1Ref, "refilled reuses table identities")
	assert(#out2 == 1 and out2[1].id == 99 and out2[2] == nil and out2[3] == nil, "refilled clears shrunk tail")

	-- Single refilled struct
	local singleSchema = Data.refilled({ a = Data.NumberU16, b = Data.String })
	assert(Schema.hashSchemas({ { a = Data.NumberU16, b = Data.String } }) == Schema.hashSchemas({ singleSchema }), "refilled struct hash parity")
	local sc = Compiler.compileType(singleSchema, Celer.Config)
	local se1 = sc.encode(buf, 0, { a = 10, b = "one" }, {})
	local so1 = sc.decode(buf, 0, se1, {})
	local se2 = sc.encode(buf, 0, { a = 20, b = "two" }, {})
	local so2 = sc.decode(buf, 0, se2, {})
	assert(so1 == so2 and so2.a == 20 and so2.b == "two", "refilled single struct reuses table")

	-- Cross-side FakeNetwork: client sends normal `{ entStruct }`, server receives `Data.refilled({ entStruct })`
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local function makeEnt(D: any)
		return { id = D.NumberU8, x = D.NumberU8, y = D.NumberU8, z = D.NumberU8, vx = D.NumberU8, vy = D.NumberU8 }
	end
	local evS = s:register("RefillNet", s.Data.refilled({ makeEnt(s.Data) }))
	local evC = c:register("RefillNet", { makeEnt(c.Data) })
	net.flushDeferred()

	local capturedRef, capturedCount, capturedId
	evS.OnServerEvent:Connect(function(_, list)
		capturedRef = list
		capturedCount = #list
		capturedId = list[1].id
	end)
	evC:FireServer({ { id = 55, x = 1, y = 2, z = 3, vx = 4, vy = 5 } })
	c:flush()
	local firstTable = capturedRef
	assert(capturedCount == 1 and capturedId == 55, "FakeNetwork refilled 1st call")
	evC:FireServer({ { id = 88, x = 9, y = 8, z = 7, vx = 6, vy = 5 } })
	c:flush()
	assert(capturedRef == firstTable and capturedId == 88, "FakeNetwork refilled 2nd call reuses table")
end

-- 3. Data.view (zero-alloc read-only view, get/readInto/toTable, bounds, cross-side FakeNetwork)
do
	local buf = buffer.create(4096)
	local entStruct = { id = Data.NumberU8, x = Data.NumberU8, y = Data.NumberU8, z = Data.NumberU8, vx = Data.NumberU8, vy = Data.NumberU8 }
	local viewSchema = Data.view(entStruct)
	assert(Schema.hashSchemas({ { entStruct } }) == Schema.hashSchemas({ viewSchema }), "view schema hash parity")

	local vc = Compiler.compileType(viewSchema, Celer.Config)
	local endOff = vc.encode(buf, 0, {
		{ id = 10, x = 20, y = 30, z = 40, vx = 50, vy = 60 },
		{ id = 11, x = 21, y = 31, z = 41, vx = 51, vy = 61 },
	}, {})
	local view, readOff = vc.decode(buf, 0, endOff, {})
	assert(readOff == endOff and view:len() == 2, "view len")
	assert(view:get(1, "id") == 10 and view:get(2, "vy") == 61, "view get")

	local dst = {}
	view:readInto(2, dst)
	assert(dst.id == 11 and dst.x == 21 and dst.vy == 61, "view readInto")
	local mat = view:toTable(1)
	assert(mat.id == 10 and mat.z == 40 and mat.vy == 60, "view toTable")

	expectError(function() view:get(0, "id") end, "view index 0")
	expectError(function() view:get(3, "id") end, "view index out of range")
	expectError(function() view:get(1, "nope") end, "view unknown field")
	expectError(function()
		Compiler.compileType(Data.view({ name = Data.String }), Celer.Config)
	end, "view rejects variable-size struct")
	expectError(function()
		local bad = buffer.create(4)
		buffer.writeu16(bad, 0, 50)
		vc.decode(bad, 0, 4, {})
	end, "view hostile truncated buffer")

	-- Mixed fixed-size struct view (Vector3F32 + NumberU16)
	local mixedView = Compiler.compileType(Data.view({ pos = Data.Vector3F32, hp = Data.NumberU16 }), Celer.Config)
	local em = mixedView.encode(buf, 0, { { pos = Vector3.new(1, 2, 3), hp = 500 } }, {})
	local mv = mixedView.decode(buf, 0, em, {})
	assert(mv:get(1, "hp") == 500 and mv:get(1, "pos") == Vector3.new(1, 2, 3), "mixed fixed struct view")

	-- `get` agrees with the decoded array and `readInto` for every field of
	-- all-u8 and mixed rows, wherever the rows start in the packet.
	local u8 = Data.NumberU8
	local layouts: { { [string]: any } } = {
		{ only = u8 },
		{ b = u8, a = u8 },
		{ id = u8, x = u8, y = u8, z = u8, vx = u8, vy = u8 },
		{ g = u8, f = u8, e = u8, d = u8, c = u8, b = u8, a = u8 },
		{ a = u8, b = Data.NumberU16, c = u8 },
		{ a = u8, on = Data.Boolean },
	}
	for which, fields in layouts do
		local rows = {}
		for i = 1, 40 do
			rows[i] = {}
			for name, field in fields do
				local value = (i * 37 + string.byte(name) * 11) % 256
				rows[i][name] = if field == Data.Boolean then value % 2 == 0 else value
			end
		end
		local asView = Compiler.compileType(Data.view(fields), Celer.Config)
		local asArray = Compiler.compileType({ fields }, Celer.Config)
		for _, start in { 0, 1, 13 } do
			local stop = asView.encode(buf, start, rows, {})
			local rowView, viewStop = asView.decode(buf, start, stop, {})
			local decoded, arrayStop = asArray.decode(buf, start, stop, {})
			assert(viewStop == stop and arrayStop == stop and rowView:len() == 40, `layout {which}: length`)
			local scratch = {}
			for i = 1, 40 do
				rowView:readInto(i, scratch)
				for name in fields do
					local value = rowView:get(i, name)
					assert(value == rows[i][name] and value == decoded[i][name] and value == scratch[name], `layout {which}: row {i} {name}`)
					assert(select("#", rowView:get(i, name)) == 1, "get returns one value")
				end
			end
			local known = next(fields) :: string
			for _, bad in { 0, 41, -1, 1.5, 0 / 0, math.huge, "1", false } :: { any } do
				local ok, err = pcall(rowView.get, rowView, bad, known)
				assert(
					not ok and string.find(tostring(err), `Celer: view index {tostring(bad)} out of bounds 1..40`, 1, true) ~= nil,
					`layout {which}: index {tostring(bad)}: {err}`
				)
			end
			for _, bad in { "nope", "", 1, "get" } :: { any } do
				local ok, err = pcall(rowView.get, rowView, 1, bad)
				assert(
					not ok and string.find(tostring(err), `Celer: unknown field '{bad}' on view`, 1, true) ~= nil,
					`layout {which}: field {bad}: {err}`
				)
			end
		end
	end

	-- Fields with invalid bytes are still refused, when they are read.
	local flagged = Compiler.compileType(Data.view({ a = u8, on = Data.Boolean }), Celer.Config)
	local flagEnd = flagged.encode(buf, 0, { { a = 1, on = true } }, {})
	buffer.writeu8(buf, 3, 2)
	local flagView = flagged.decode(buf, 0, flagEnd, {})
	assert(flagView:get(1, "a") == 1, "the field before the invalid byte")
	expectError(function() flagView:get(1, "on") end, "an invalid boolean byte")

	-- Cross-side FakeNetwork: client sends `{ entStruct }`, server receives `Data.view(entStruct)`
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local function makeEnt(D: any)
		return { id = D.NumberU8, x = D.NumberU8, y = D.NumberU8, z = D.NumberU8, vx = D.NumberU8, vy = D.NumberU8 }
	end
	local evS = s:register("ViewNet", s.Data.view(makeEnt(s.Data)))
	local evC = c:register("ViewNet", { makeEnt(c.Data) })
	net.flushDeferred()

	local sumX = 0
	evS.OnServerEvent:Connect(function(_, v)
		for i = 1, v:len() do
			sumX += v:get(i, "x")
		end
	end)
	evC:FireServer({
		{ id = 1, x = 15, y = 0, z = 0, vx = 0, vy = 0 },
		{ id = 2, x = 25, y = 0, z = 0, vx = 0, vy = 0 },
	})
	c:flush()
	assert(sumX == 40, "FakeNetwork view read sum")
end

print("receive_modes.spec: all Milestone 2 receive mode tests passed")

-- A refilled array whose decode fails partway must not leave rows behind for the
-- next call: the pool is per event, so they would reach another sender's array.
do
	local Celer = Loader.new():require("src/init.luau")
	local D = Celer.Data
	local plain = Celer._Compiler.compileType({ { id = D.NumberU8, name = D.String } }, Celer.Config)
	local refilled = Celer._Compiler.compileType(D.refilled({ { id = D.NumberU8, name = D.String } }), Celer.Config)

	local function encode(count: number): (buffer, number)
		local rows = {}
		for i = 1, count do
			rows[i] = { id = i, name = "n" }
		end
		local buf = buffer.create(1024)
		return buf, plain.encode(buf, 0, rows, {})
	end

	local one, oneLen = encode(1)
	assert(#refilled.decode(one, 0, oneLen, {}) == 1, "one row")
	local five, fiveLen = encode(5)
	assert(not pcall(refilled.decode, five, 0, fiveLen - 1, {}), "truncated decode fails")
	local out = refilled.decode(one, 0, oneLen, {})
	assert(#out == 1 and out[2] == nil and out[4] == nil, `stale rows after a failed decode: #{#out}`)
	print("receive_modes.spec: failed refilled decode leaves no rows behind")
end

-- 4. Data.columns u8 modes (lut/char/loop > 512), string chunks (> 36 and > 512, bounded limit),
--    and Data.refilled / Data.view sizeFn forwarding (including mutating __len).
do
	local buf = buffer.create(65536)
	local u8ColSchema = Data.columns({ n = Data.NumberU8 })
	local u8In = { n = table.create(600) }
	for i = 1, 600 do
		u8In.n[i] = i % 256
	end
	local wireByMode = {}
	for _, u8Mode in { "lut", "char", "loop" } do
		for _, fastMode in { "string", "loop" } do
			Celer.Config.U8EncodeMode = u8Mode
			Celer.Config.FastPathMode = fastMode
			local c = Compiler.compileType(u8ColSchema, Celer.Config)
			local last = c.encode(buf, 0, u8In, {})
			local w = buffer.readstring(buf, 0, last)
			wireByMode[u8Mode .. ":" .. fastMode] = w
			local decoded, readOff = c.decode(buf, 0, last, {})
			assert(readOff == last and #decoded.n == 600, `columns u8 {u8Mode}/{fastMode} count`)
			for i = 1, 600 do
				assert(decoded.n[i] == u8In.n[i], `columns u8 {u8Mode}/{fastMode} idx {i}`)
			end
			expectError(function()
				c.encode(buf, 0, { n = { "bad" } }, {})
			end, `columns u8 {u8Mode}/{fastMode} invalid element`)
		end
	end
	for _, w in wireByMode do
		assert(w == wireByMode["loop:loop"], "columns u8 wire parity across modes")
	end

	-- String column > 36 and > 512 items across string/loop modes + bounded string(5) hostile decode
	local strColSchema = Data.columns({ s = Data.String })
	local strIn = { s = table.create(600) }
	for i = 1, 600 do
		strIn.s[i] = `word_{i}`
	end
	local strWires = {}
	for _, fastMode in { "string", "loop" } do
		Celer.Config.FastPathMode = fastMode
		local sc = Compiler.compileType(strColSchema, Celer.Config)
		local last = sc.encode(buf, 0, strIn, {})
		strWires[fastMode] = buffer.readstring(buf, 0, last)
		local decoded, readOff = sc.decode(buf, 0, last, {})
		assert(readOff == last and #decoded.s == 600, `columns str {fastMode} count`)
		for i = 1, 600 do
			assert(decoded.s[i] == strIn.s[i], `columns str {fastMode} idx {i}`)
		end
	end
	assert(strWires.string == strWires.loop, "columns str wire parity")

	Celer.Config.FastPathMode = "string"
	local boundedCol = Compiler.compileType(Data.columns({ s = Data.string(5) }), Celer.Config)
	local unboundedCol = Compiler.compileType(Data.columns({ s = Data.String }), Celer.Config)
	local badLast = unboundedCol.encode(buf, 0, { s = { "ok", "too_long" } }, {})
	expectError(function()
		boundedCol.decode(buf, 0, badLast, {})
	end, "bounded string column enforces maxStrLen < 255 on decode")

	Celer.Config.U8EncodeMode = "auto"
	Celer.Config.FastPathMode = "auto"

	-- sizeFn forwarded on compileRefilledArray and compileView for 6-u8 structs
	local entRow = { id = Data.NumberU8, x = Data.NumberU8, y = Data.NumberU8, z = Data.NumberU8, vx = Data.NumberU8, vy = Data.NumberU8 }
	local refCodec = Compiler.compileType(Data.refilled({ entRow }), Celer.Config)
	local viewCodec = Compiler.compileType(Data.view(entRow), Celer.Config)
	assert(refCodec.sizeFn ~= nil and viewCodec.sizeFn ~= nil, "refilled and view forward sizeFn")

	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local function mkEnt(D: any)
		return { id = D.NumberU8, x = D.NumberU8, y = D.NumberU8, z = D.NumberU8, vx = D.NumberU8, vy = D.NumberU8 }
	end
	local sRef = s:register("SizedRef", s.Data.refilled({ mkEnt(s.Data) }))
	local cRef = c:register("SizedRef", c.Data.refilled({ mkEnt(c.Data) }))
	local sView = s:register("SizedView", s.Data.view(mkEnt(s.Data)))
	local cView = c:register("SizedView", c.Data.view(mkEnt(c.Data)))
	net.flushDeferred()
	local gotRefCount, gotViewCount = 0, 0
	sRef.OnServerEvent:Connect(function(_, list) gotRefCount = #list end)
	sView.OnServerEvent:Connect(function(_, vw) gotViewCount = vw:len() end)
	local sampleRows = {}
	for i = 1, 10 do
		sampleRows[i] = { id = i, x = 1, y = 2, z = 3, vx = 4, vy = 5 }
	end
	local reads = 0
	local mutRows = setmetatable(table.clone(sampleRows), {
		__len = function()
			reads += 1
			return if reads == 1 then 1 else 10
		end,
	})
	cRef:FireServer(mutRows)
	reads = 0
	cView:FireServer(mutRows)
	c:flush()
	assert(gotRefCount == 10 and gotViewCount == 10, "refilled and view send cleanly through Queue writeSized1")
end
