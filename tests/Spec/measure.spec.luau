--!strict
-- Celer:measure and Celer:measureSchema: every size against the packets the fake
-- network carries, for every schema family and for random schemas and values; the
-- breakdown against sizes worked out on their own; and nothing sent, changed or
-- kept by measuring.

local FakeNetwork = require("../Harness/FakeNetwork")
local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")
local Enum, Instance, Vector3, Vector2, CFrame = roblox.Enum, roblox.Instance, roblox.Vector3, roblox.Vector2, roblox.CFrame

local function fieldOf(node: any, name: string): any
	for _, field in node.Fields do
		if field.Name == name then
			return field
		end
	end
	error(`no field {name}`)
end

-- Every node holds what its fields do and its own bytes, none of them negative.
local function checkTree(node: any, where: string)
	local sum = node.OwnBytes
	assert(sum >= 0, `{where}: {sum} bytes of its own`)
	for _, field in node.Fields or {} do
		sum += field.Bytes
		checkTree(field, `{where}.{field.Name}`)
	end
	assert(sum == node.Bytes, `{where}: {sum} of {node.Bytes}`)
end

local function checkReport(report: any, label: string)
	assert(report.Success, `{label}: {report.Reason}`)
	assert(report.Values + report.Tags + report.Lengths + report.Keys == report.Bytes, `{label}: kinds do not add up`)
	assert(report.FixedBytes + report.VariableBytes == report.Bytes and report.VariableBytes >= 0, `{label}: fixed and variable`)
	local sum = report.OwnBytes or 0
	for _, field in report.Fields do
		sum += field.Bytes
		checkTree(field, `{label}.{field.Name}`)
	end
	assert(sum == report.Bytes, `{label}: fields give {sum} of {report.Bytes}`)
	assert(type(report:Format()) == "string" and type(report:Format(99)) == "string")
end

-- 1. Every family, against what is really sent.
do
	local pair = FakeNetwork.createPair()
	local client, server, net = pair.client, pair.server, pair.net
	client.Config.KeepSchemas = true
	local part, folder = Instance.new("Part"), Instance.new("Folder")
	local function repeated(n: number, make: (number) -> any): { any }
		local out = {}
		for i = 1, n do
			out[i] = make(i)
		end
		return out
	end
	local long, text255 = string.rep("x", 300), string.rep("y", 255)
	local function casesFor(D: any): { { any } }
		return {
			{ "numbers", { D.NumberU8, D.NumberU16, D.NumberU32, D.NumberI8, D.NumberI16, D.NumberI32, D.NumberF16, D.NumberF32, D.NumberF64 }, { 1, 2, 3, 4, 5, 6, 7, 8, 9 } },
			{ "varints", { D.VarUInt32, D.VarUInt32, D.VarInt32, D.VarInt32 }, { 5, 4294967295, -1, 300 } },
			{ "datatypes", { D.Boolean, D.Vector3F32, D.Vector2F32, D.CFrameF32, D.Vector3F16, D.Vector2F16, D.CFrameF16 }, { true, Vector3.one, Vector2.one, CFrame.new(1, 2, 3), Vector3.one, Vector2.one, CFrame.new(1, 2, 3) } },
			{ "colors", { D.Color3, D.Color3F32, D.BrickColor, D.UDim, D.UDim2, D.NumberRange, D.Rect }, { roblox.Color3.new(1, 0, 0), roblox.Color3.new(0, 1, 0), roblox.BrickColor.new("Bright red"), roblox.UDim.new(1, 2), roblox.UDim2.new(1, 2, 3, 4), roblox.NumberRange.new(1, 2), roblox.Rect.new(1, 2, 3, 4) } },
			{ "enum", { D.EnumItem, { D.EnumItem } }, { Enum.KeyCode.E, { Enum.KeyCode.E, Enum.Material.Wood } } },
			{ "limited", { D.string(10), D.buffer(400), D.fixed(0, 1, 8), D.literal("a", "b"), D.flags("a", "b", "c") }, { "abc", buffer.create(300), 0.5, "b", { a = true, b = false, c = true } } },
			{ "text", { D.String, D.String, D.String, D.Buffer }, { "", text255, long, buffer.create(5) } },
			{ "u8s", { { D.NumberU8 } }, { repeated(300, function(i) return i % 256 end) } },
			{ "bools", { { D.Boolean }, { D.Boolean }, { D.Boolean } }, { {}, repeated(9, function(i) return i % 2 == 0 end), repeated(600, function(i) return i % 3 == 0 end) } },
			{ "strings", { { D.String }, { D.String }, { D.string(5) } }, { {}, { "a", "bb", "", "dddd" }, { "x", "yy" } } },
			{ "strings 255", { { D.String } }, { { text255, "a", text255 } } },
			{ "strings long", { { D.String } }, { { long, "a", text255 } } },
			{ "strings many", { { D.String } }, { repeated(1100, function(i) return "s" .. i % 7 end) } },
			{ "vectors", { { D.Vector3F32 }, { D.CFrameF32 } }, { { Vector3.one, Vector3.zero }, { CFrame.new() } } },
			{ "rows", { { { id = D.NumberU8, hp = D.NumberU8 } }, { { name = D.String, at = D.Vector3F32 } } }, { repeated(20, function(i) return { id = i, hp = i } end), { { name = "a", at = Vector3.one }, { name = "bc", at = Vector3.one } } } },
			{ "dict", { { [D.String] = D.NumberU8 }, { [D.String] = D.NumberU8 }, { [D.String] = D.NumberU8 }, { [D.String] = D.NumberU8 } }, { {}, { a = 1, bb = 2, ccc = 3 }, { [long] = 1, b = 2 }, { [text255] = 4, c = 5 } } },
			{ "dict limited", { { [D.string(8)] = D.NumberU8 }, D.map(D.String, D.NumberU8, 4) }, { { a = 1 }, { b = 2 } } },
			{ "maps", { { [D.NumberU16] = D.String }, { [D.String] = { D.NumberU16 } }, { [D.String] = D.NumberU16 } }, { { [5] = "a", [600] = "bb" }, { k = { 1, 2 }, l = {} }, { x = 4 } } },
			{ "optional", { D.optional(D.String), D.optional(D.String), { a = D.optional(D.NumberF64), b = D.optional({ D.Boolean }) } }, { nil :: any, "x", { b = { true, false } } }, 3 },
			{ "tuple", { D.tuple(D.NumberU8, D.String), D.array({ D.NumberU8 }, 4, 1) }, { { 1, "a" }, { { 1 }, { 2, 3 } } } },
			{ "union", { D.union("k", { A = { n = D.NumberU8, s = D.String }, B = {} }), D.union("k", { A = { n = D.NumberU8 }, B = {} }) }, { { k = "A", n = 1, s = "q" }, { k = "B" } } },
			{ "oneOf", { { D.oneOf(D.NumberU8, D.String, { D.NumberU8 }, D.Any) } }, { { 1, "a", { 1, 2 }, true, 5000, Vector3.one } } },
			{ "any", { D.Any, D.Any, D.Any, D.Any, D.Any, D.Any, D.Any }, { nil :: any, true, 300, 0.1, long, { 1, 2, { a = "x", [5] = "y" } }, { 1, "b", n = 2, k = { {} } } }, 7 },
			{ "any types", { D.Any }, { { 70000, 0.5, buffer.create(3), Vector3.one, Vector2.one, CFrame.new(1, 2, 3), CFrame.Angles(1, 2, 3), roblox.Color3.new(1, 1, 1), Enum.KeyCode.E, part, roblox.UDim.new(1, 1), roblox.UDim2.new(1, 1, 1, 1), roblox.BrickColor.new("Bright red"), roblox.NumberRange.new(1, 2), roblox.Rect.new(1, 2, 3, 4), roblox.Ray.new(Vector3.one, Vector3.one), roblox.NumberSequence.new(1), roblox.ColorSequence.new(roblox.Color3.new(1, 1, 1)) } } },
			{ "any enums", { D.any({ enums = { Enum.KeyCode }, unsupported = "nil" }) }, { { Enum.KeyCode.E, Enum.Material.Wood, print, [print] = 1 } } },
			{ "any many keys", { D.Any }, { (function() local t = {} for i = 1, 400 do t["key" .. i] = i end return t end)() } },
			{ "any long key", { D.Any }, { { [long] = 1, [text255] = 2 } } },
			{ "instances", { D.Instance, D.optional(D.Instance), { D.Instance }, D.Instance }, { part, folder, { part, folder, part } }, 4 },
			{ "columns", { D.columns({ id = D.NumberU8, name = D.String, on = D.Boolean, at = D.Vector3F32, x = D.NumberF32, o = D.optional(D.NumberU8) }) }, { { id = { 1, 2, 3 }, name = { "a", "bb", "" }, on = { true, false, true }, at = { Vector3.one, Vector3.one, Vector3.one }, x = { 1, 2, 3 }, o = { 1, 2, 3 } } } },
			{ "columns empty", { D.columns({ name = D.String, on = D.Boolean }) }, { { name = {}, on = {} } } },
			{ "columns long", { D.columns({ name = D.String, n = D.NumberU8 }) }, { { name = repeated(1030, function(i) return if i == 2 then long else "n" end), n = repeated(1030, function() return 1 end) } } },
			{ "columns many", { D.columns({ name = D.String }) }, { { name = repeated(1030, function(i) return "n" .. i end) } } },
			{ "refilled", { D.refilled({ { a = D.NumberU8, b = D.String } }), D.refilled({ a = D.NumberU8 }) }, { { { a = 1, b = "q" }, { a = 1, b = "qq" } }, { a = 1 } } },
			{ "view", { D.view({ a = D.NumberU8, b = D.NumberF32 }) }, { { { a = 1, b = 2.5 }, { a = 1, b = 2.5 } } } },
			{ "nothing", {}, {} },
		}
	end
	local cases = casesFor(client.Data)
	for _, case in casesFor(server.Data) do
		server:register(case[1], table.unpack(case[2]))
	end
	for _, case in cases do
		local name, schemas, values, n = case[1], case[2], case[3], case[4] or #case[3]
		local event = client:register(name, table.unpack(schemas))
		net.flushDeferred()
		local report = client:measure(event, table.unpack(values, 1, n))
		checkReport(report, name)
		local before = #net.sentPackets
		client:flush()
		assert(#net.sentPackets == before, `{name}: measuring sent a packet`)
		event:FireServer(table.unpack(values, 1, n))
		client:flush()
		assert(#net.sentPackets == before + 1, name)
		local packet = net.sentPackets[before + 1]
		local framing = report.Framing
		assert(framing.Packet + framing.Call + report.Bytes == buffer.len(packet.buf), `{name}: {report.Bytes} measured, packet of {buffer.len(packet.buf)}`)
		local held = packet.instances
		assert(report.InstanceCount == if held then #held else 0, `{name}: Instances`)
		assert(framing.Fits and framing.Limit == client.Config.MaxPacketSize)

		-- Each argument on its own costs the same as in the call.
		assert(#report.Fields == #schemas)
		for i, schema in schemas do
			local alone = client:measureSchema(schema, values[i])
			checkReport(alone, name)
			assert(alone.Framing == nil)
			assert(alone.Bytes == report.Fields[i].Bytes, `{name}: argument {i}`)
		end
	end
end

-- 2. Random schemas and values: exact, and the same as the packet.
do
	local seed = 3
	local function random(n: number): number
		seed = (seed * 1103515245 + 12345) % 2147483648
		return seed // 65536 % n
	end
	local pair = FakeNetwork.createPair()
	local client, server, net = pair.client, pair.server, pair.net
	client.Config.KeepSchemas = true
	local part = Instance.new("Part")
	local function word(): string
		return string.rep(string.char(97 + random(26)), if random(30) == 0 then 250 + random(20) else random(6))
	end
	local function generate(D: any): ({ any }, { () -> any })
		seed = 3
		local leaves: { { any } } = {
			{ D.NumberU8, function() return random(256) end },
			{ D.NumberF32, function() return random(100) / 4 end },
			{ D.Boolean, function() return random(2) == 0 end },
			{ D.String, word },
			{ D.VarUInt32, function() return random(32768) * random(32768) end },
			{ D.EnumItem, function() return Enum.KeyCode.E end },
			{ D.Vector3F32, function() return Vector3.one end },
			{ D.Instance, function() return if random(2) == 0 then part else nil end },
			{ D.Any, function() return ({ 1, "word", true, { 1, 2, k = word() }, { a = { b = 300 } } } :: { any })[random(5) + 1] end },
		}
		local function make(depth: number): (any, () -> any)
			local pick = if depth >= 3 then random(9) else random(18)
			if pick < 9 then
				local leaf = leaves[pick + 1]
				return leaf[1], leaf[2]
			end
			local inner, value = make(depth + 1)
			local function list(): { any }
				local out = {}
				for i = 1, random(12) do
					-- A list holds no nils.
					repeat
						out[i] = value()
					until out[i] ~= nil
				end
				return out
			end
			if pick == 9 or pick == 10 then
				return { inner }, list
			elseif pick == 11 then
				return D.optional(inner), function() return if random(3) == 0 then nil else value() end
			elseif pick == 12 or pick == 13 then
				local other, otherValue = make(depth + 1)
				return { first = inner, second = other }, function() return { first = value(), second = otherValue() } end
			elseif pick == 14 then
				return { [D.String] = inner }, function()
					local out = {}
					for _ = 1, random(6) do
						out[word()] = value()
					end
					return out
				end
			elseif pick == 16 then
				return D.union("kind", { A = { v = inner }, B = {} }), function()
					return if random(2) == 0 then { kind = "B" } else { kind = "A", v = value() }
				end
			end
			return D.columns({ c = inner, d = D.NumberU8 }), function()
				local c = list()
				local d = table.create(#c, 7)
				return { c = c, d = d }
			end
		end
		local schemas, makers = {}, {}
		for i = 1, 240 do
			schemas[i], makers[i] = make(0)
		end
		return schemas, makers
	end
	-- The same schemas for both sides.
	for i, schema in (generate(server.Data)) do
		server:register("R" .. i, schema)
	end
	local schemas, makers = generate(client.Data)
	for i = 1, 240 do
		local event = client:register("R" .. i, schemas[i])
		net.flushDeferred()
		for _ = 1, 12 do
			local value = makers[i]()
			local report = client:measure(event, value)
			checkReport(report, "random " .. i)
			event:FireServer(value)
			client:flush()
			local packet = net.sentPackets[#net.sentPackets]
			assert(report.Bytes + 4 == buffer.len(packet.buf), `random {i}`)
			assert(report.InstanceCount == if packet.instances then #packet.instances else 0)
		end
	end
end

-- 3. The breakdown, against numbers worked out by hand.
do
	local Celer = Loader.new():require("src/init.luau")
	local D = Celer.Data
	local function measure(schema: any, value: any): any
		local report = Celer:measureSchema(schema, value)
		checkReport(report, "by hand")
		return report
	end
	local function kinds(report: any, values: number, tags: number, lengths: number, keys: number)
		assert(
			report.Values == values and report.Tags == tags and report.Lengths == lengths and report.Keys == keys,
			`values {report.Values}, tags {report.Tags}, lengths {report.Lengths}, keys {report.Keys}`
		)
	end
	local r = measure({ name = D.String, at = D.optional(D.Vector3F32), ids = { D.NumberU16 } }, { name = "hello", ids = { 1, 2, 3 } })
	kinds(r, 5 + 6, 1, 1 + 2, 0)
	assert(fieldOf(r, "name").Bytes == 6 and fieldOf(r, "at").Bytes == 1 and fieldOf(r, "ids").Bytes == 8)
	assert(fieldOf(r, "ids").OwnBytes == 2 and fieldOf(fieldOf(r, "ids"), "[]").Count == 3)
	assert(fieldOf(r, "name").Type == "String" and fieldOf(r, "at").Type == "optional Vector3F32")
	assert(r.FixedBytes == 1 + 1 + 2 and r.VariableBytes == 11)

	-- One bit a Boolean; one mode byte and one length for a string array.
	kinds(measure({ D.Boolean }, table.create(17, true)), 3, 0, 2, 0)
	kinds(measure({ D.String }, { "a", "bb", "ccc" }), 6, 0, 2 + 1 + 4 + 3, 0)
	kinds(measure({ D.String }, table.create(513, "a")), 513, 0, 2 + 1 + 8 + 513, 0)
	kinds(measure({ [D.String] = D.NumberU8 }, { ab = 1, cde = 2 }), 2, 0, 2 + 1 + 4, 3 + 4)
	kinds(measure({ [D.NumberU16] = D.NumberU8 }, { [9] = 1 }), 1, 0, 2, 2)
	kinds(measure(D.union("k", { A = { x = D.NumberU8 }, B = {} }), { k = "A", x = 1 }), 1, 1, 0, 0)
	r = measure(D.columns({ name = D.String, on = D.Boolean }), { name = { "a", "bb" }, on = { true, false } })
	kinds(r, 3 + 1, 0, 2 + 1 + 4 + 2, 0)
	assert(fieldOf(r, "name").Bytes == 10 and fieldOf(r, "name").Count == 2 and fieldOf(r, "on").Bytes == 1 and r.OwnBytes == 2)

	-- Data.Any: a tag each, and keys sent as strings every time.
	r = measure(D.Any, { { id = 1, name = "x" }, { id = 2, name = "y" } })
	kinds(r, 1 + 1 + 1 + 1, 1 + 2 + 4, 1 + 2 + 2, 2 * (2 + 2) + 2 * (2 + 4))
	local item = fieldOf(r, "[]")
	assert(item.Count == 2 and fieldOf(item, "id").Bytes == 2 * (4 + 2) and fieldOf(item, "name").Bytes == 2 * (6 + 3))
	assert(fieldOf(item, "name").Count == 2 and #r.Strings == 2)
	assert(r.Strings[1].Text == "name" and r.Strings[1].Count == 2 and r.Strings[1].Bytes == 10)
	assert(r.Strings[2].Text == "id" and r.Strings[2].Bytes == 6)

	-- Taking one field out of a Data.Any saves exactly what it was said to cost.
	local value: any = { alpha = { 1, 2, 3 }, beta = "text", gamma = { x = { y = 1 } }, [7] = true, d = Vector3.one }
	local whole = measure(D.Any, value)
	for _, name in { "alpha", "beta", "gamma", "d" } do
		local without = table.clone(value)
		without[name] = nil
		assert(whole.Bytes - measure(D.Any, without).Bytes == fieldOf(whole, name).Bytes, name)
	end
	assert(fieldOf(whole, "[other keys]").Bytes == 2 + 1)
	-- A key that looks like one of the profiler's own names stays apart.
	local odd = measure(D.Any, { 1, 2, ["[]"] = "x" })
	assert(#odd.Fields == 2 and odd.Fields[1].Name == "[]" and odd.Fields[2].Name == "[]")

	-- Names come out readable whatever the value holds, and no list is endless.
	local strange: any = { ["a\n\0b"] = 1 }
	for i = 1, 1000 do
		strange["k" .. i] = i
	end
	r = measure(D.Any, strange)
	assert(#r.Fields == 257 and fieldOf(r, "[other keys]").Count == 1001 - 256)
	assert(string.find(measure(D.Any, { ["a\n\0b"] = 1 }):Format(), "a??b (Any)", 1, true))
	assert(select(2, string.gsub(measure(D.Any, value):Format(0), "\n", "")) < select(2, string.gsub(measure(D.Any, value):Format(1), "\n", "")))
	local many = {}
	for i = 1, 100 do
		many[i], many[i + 100] = "s" .. i, "s" .. i
	end
	assert(#measure({ D.String }, many).Strings == 32)

	-- Data.Any buffers, sequences, Fonts and listed enums count Tags/Lengths/Values accurately.
	kinds(measure(D.Any, buffer.fromstring("abc")), 3, 1, 1, 0)
	local family = "rbxasset://fonts/families/SourceSansPro.json"
	local font = roblox.Font.new(family, Enum.FontWeight.Bold, Enum.FontStyle.Italic)
	local fontReport = measure(D.Any, { font, font })
	kinds(fontReport, 2 * (#family + 3), 1 + 2, 1 + 2, 0)
	assert(
		#fontReport.Strings == 1
			and fontReport.Strings[1].Text == family
			and fontReport.Strings[1].Count == 2
			and fontReport.Strings[1].Bytes == 2 * (1 + #family),
		"repeated Font family string counted"
	)
	local numSeq = roblox.NumberSequence.new(1)
	kinds(measure(D.Any, numSeq), #numSeq.Keypoints * 12, 1, 1, 0)
	local colorSeq = roblox.ColorSequence.new(roblox.Color3.new(1, 1, 1))
	kinds(measure(D.Any, colorSeq), #colorSeq.Keypoints * 16, 1, 1, 0)
	kinds(measure(D.any({ enums = { Enum.KeyCode } }), Enum.KeyCode.E), 2, 1, 0, 0)
end

-- 4. Values that cannot be sent say why, as sending does; wrong use raises.
do
	local pair = FakeNetwork.createPair()
	local client, server, net = pair.client, pair.server, pair.net
	client.Config.MaxPacketSize, client.Config.MaxUnreliablePacketSize = 500, 100
	local function register(celer: any): any
		local D = celer.Data
		return {
			text = celer:register("Text", D.string(10)),
			any = celer:register("Any", D.Any),
			big = celer:register("Big", D.String),
			fast = celer:register("Fast", D.String):Unreliable(),
			ask = celer:register("Ask", D.String):Response(D.String),
			two = celer:register("Two", D.NumberU8, D.String),
		}
	end
	register(server)
	local c = register(client)
	net.flushDeferred()
	local deep: any = {}
	deep[1] = deep
	for _, case in { { c.text, "12345678901" }, { c.text, 5 }, { c.any, print }, { c.any, deep }, { c.two, "x" } } :: { any } do
		local report = client:measure(case[1], case[2])
		local ok, err = pcall(function()
			case[1]:FireServer(case[2])
		end)
		assert(not ok and not report.Success, "one of the two worked")
		assert(report.Reason == err, `{report.Reason} / {err}`)
		assert(report.Bytes == nil and string.find(report:Format(), "cannot be sent", 1, true))
	end
	client:flush()
	assert(#net.sentPackets == 0)

	-- The packet limit: Fits is right to the byte, for events, functions and
	-- unreliable events, and the size is still reported past it.
	for _, case in { { c.big, 500, 2 }, { c.fast, 100, 2 }, { c.ask, 500, 3 } } :: { any } do
		for extra = -1, 1 do
			local limit = case[2]
			local overhead = 2 + case[3] + (if limit - 5 > 255 then 5 else 1)
			local value = string.rep("z", limit - overhead + extra)
			local report = client:measure(case[1], value)
			assert(report.Success and report.Framing.Call == case[3] and report.Framing.Limit == limit)
			assert(report.Framing.Packet + report.Framing.Call + report.Bytes == limit + extra)
			assert(report.Framing.Fits == (extra <= 0), `{extra}`)
			local ok, message = true, nil :: any
			net.task.spawn(function()
				ok, message = pcall(function()
					if case[1] == c.ask then
						case[1]:InvokeServer(value)
					else
						case[1]:FireServer(value)
					end
				end)
			end)
			assert(ok == report.Framing.Fits or (case[1] == c.ask and extra <= 0), `{extra}: {message}`)
			assert((string.find(report:Format(), "MORE THAN", 1, true) ~= nil) == not report.Framing.Fits)
		end
	end
	client:flush()
	local sizes = {}
	for _, packet in net.sentPackets do
		table.insert(sizes, buffer.len(packet.buf))
	end
	table.sort(sizes)
	assert(table.concat(sizes, ",") == "99,100,499,499,500,500", table.concat(sizes, ","))

	-- Without KeepSchemas the arguments are known, what is in them is not.
	local report = client:measure("Two", 1, "abc")
	assert(report.Bytes == 5 and report.Fields[1].Bytes == 1 and report.Fields[2].Bytes == 4 and report.Fields[2].Fields == nil)
	assert(report.Values == nil and report.Strings == nil and c.two._schemas == nil)
	assert(type(report:Format()) == "string")

	for _, bad in { "Nobody", 5, {}, { _name = "Two" } } :: { any } do
		assert(not pcall(function()
			client:measure(bad, 1)
		end))
	end
	assert(not pcall(function()
		client:measureSchema({}, 1)
	end))
	assert(not pcall(function()
		client:measureSchema(nil, 1)
	end))
end

-- 5. A value larger than the first buffer; a schema table edited after it was
-- registered; limits raised for one event only.
do
	local pair = FakeNetwork.createPair()
	local client, server, net = pair.client, pair.server, pair.net
	local Config = client.Config
	Config.KeepSchemas, Config.MaxStringLength = true, 1000000
	server.Config.MaxStringLength = 1000000
	local schema = { a = client.Data.String, b = client.Data.NumberU8 }
	server:register("Held", server.Data.Any)
	local held = client:register("Held", client.Data.Any)
	server:register("Edited", { a = server.Data.String, b = server.Data.NumberU8 })
	local event = client:register("Edited", schema)
	net.flushDeferred()
	Config.MaxStringLength = 5
	local saved = Config.MaxBufferLength
	Config.MaxBufferLength = 5
	checkReport(client:measure(held, { buffer.create(100), "longer than five" }), "under the limits it was registered with")
	Config.MaxBufferLength = saved
	local report = client:measure(event, { a = string.rep("q", 300000), b = 1 })
	checkReport(report, "large")
	assert(report.Bytes == 300006 and not report.Framing.Fits)
	assert(fieldOf(report.Fields[1], "a").Bytes == 300005)
	schema.b = client.Data.NumberF64
	report = client:measure(event, { a = "q", b = 1 })
	assert(report.Success and report.Bytes == 3 and report.Values == nil, "a schema that is not the registered one was used")
	schema.b = client.Data.NumberU8
	checkReport(client:measure(event, { a = "q", b = 1 }), "restored")
end

-- 6. Measuring reads a value once, changes nothing and leaves nothing behind.
do
	local pair = FakeNetwork.createPair()
	local client, server, net = pair.client, pair.server, pair.net
	client.Config.KeepSchemas = true
	local function register(celer: any): any
		local D = celer.Data
		return {
			rows = celer:register("Rows", D.refilled({ { a = D.NumberU8 } })),
			any = celer:register("Any", D.Any, D.Instance),
		}
	end
	local s, c = register(server), register(client)
	net.flushDeferred()

	-- The rows a listener holds are not touched by measuring another call.
	local rows
	s.rows.OnServerEvent:Connect(function(_, list)
		rows = list
		server:measure(s.rows, { { a = 77 }, { a = 78 } })
		assert(list[1].a == 1, "measuring wrote into received rows")
	end)
	c.rows:FireServer({ { a = 1 } })
	client:flush()
	assert(rows ~= nil)

	local queue = client._runtime._clientReliable
	c.any:FireServer({ 1 }, Instance.new("Part"))
	local offset, calls, held = queue.offset, queue.callCount, #queue.instances
	local value = table.freeze({ list = table.freeze({ 1, 2 }), n = 2 })
	for _ = 1, 20 do
		assert(client:measure(c.any, value, Instance.new("Part")).InstanceCount == 1)
		assert(not client:measure(c.any, print).Success)
	end
	assert(queue.offset == offset and queue.callCount == calls and #queue.instances == held, "the queue changed")
	local reads = 0
	local watched = setmetatable({}, {
		__index = function(_, _key)
			reads += 1
			c.any:FireServer("from inside")
			return 5
		end,
	})
	assert(client:measureSchema({ x = client.Data.NumberU8, y = client.Data.NumberU8 }, watched).Bytes == 2)
	assert(reads == 2, `read {reads} times`)
	assert(client._Codecs.compile(client.Data.Any, client.Config, client._Codecs.getHints(client.Config)) == c.any._argsCodec.codecs[1], "measuring replaced the shared Data.Any codec")
	client:flush()
	assert(#net.sentPackets == 2)
end

-- 7. Nothing is loaded until it is used, and Celer:measure needs a runtime.
do
	local loader = Loader.new()
	local Celer = loader:require("src/init.luau")
	assert(loader.cache["src/Measure"] == nil and loader.cache["src/Measure.luau"] == nil)
	for path in loader.cache do
		assert(string.find(path, "Measure", 1, true) == nil, "loaded before it was used")
	end
	assert(Celer:measureSchema(Celer.Data.NumberU8, 5).Bytes == 1)
	local found = false
	for path in loader.cache do
		found = found or string.find(path, "Measure", 1, true) ~= nil
	end
	assert(found, "the check above looks in the right place")
	assert(not pcall(function()
		Celer:measure("x")
	end))
end

print("measure.spec passed")
