--!strict
-- Seeded fuzzing of the server's receive function with random and mutated
-- packets. It must never raise out of the remote handler, never deliver a value
-- past the configured caps (or allocate far beyond them), and never resume an
-- invoke that is waiting on another player.

local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")
local Instance = roblox.Instance
local Vector3 = roblox.Vector3
local CFrame = roblox.CFrame
local Enum = roblox.Enum

local CASES_PER_MODE = 4000
local SEED = 0x5EED1234
-- One packet may not grow the heap by more than this (KB).
local MAX_GROWTH_KB = 16 * 1024

local function makeRng(seed: number)
	local state = seed
	local function u32(): number
		state = bit32.bxor(state, bit32.lshift(state, 13))
		state = bit32.bxor(state, bit32.rshift(state, 17))
		state = bit32.bxor(state, bit32.lshift(state, 5))
		return state
	end
	return u32, function(lo: number, hi: number): number
		return lo + u32() % (hi - lo + 1)
	end
end

local function runMode(fastMode: string, boolMode: string)
	local warnings = 0
	local pair = FakeNetwork.createPair({
		warn = function()
			warnings += 1
		end,
	})
	local s, c, net = pair.server, pair.client, pair.net
	for _, side in { s, c } do
		side.Config.FastPathMode = fastMode
		side.Config.BoolDecodeMode = boolMode
		side.Config.MaxStringLength = 300
		side.Config.MaxBufferLength = 300
		side.Config.MaxArrayLength = 64
		side.Config.MaxMapLength = 32
	end
	local caps = s.Config

	local violations: { string } = {}
	local delivered = 0

	-- Walks a decoded value and records anything larger than the caps allow.
	local function check(value: any, depth: number)
		local kind = type(value)
		if kind == "string" then
			if #value > caps.MaxStringLength then
				violations[#violations + 1] = `string of {#value} bytes`
			end
		elseif typeof(value) == "buffer" then
			if buffer.len(value) > caps.MaxBufferLength then
				violations[#violations + 1] = `buffer of {buffer.len(value)} bytes`
			end
		elseif kind == "table" and getmetatable(value) ~= nil and type(value.len) == "function" then
			-- A Data.view: it reads the received packet in place.
			if value:len() > caps.MaxArrayLength then
				violations[#violations + 1] = `view of {value:len()} rows`
			end
		elseif kind == "table" and depth < 6 then
			local count = 0
			for k, v in value do
				count += 1
				check(k, depth + 1)
				check(v, depth + 1)
			end
			if count > caps.MaxArrayLength then
				violations[#violations + 1] = `table with {count} entries`
			end
		end
	end

	local function listener(_player: any, ...: any)
		delivered += 1
		for i = 1, select("#", ...) do
			check((select(i, ...)), 0)
		end
	end

	-- name, schema builder, sample arguments
	local definitions: { { any } } = {
		{ "U8s", function(D: any) return { { D.NumberU8 } } end, { { 1, 2, 3, 250 } } },
		{ "Bools", function(D: any) return { { D.Boolean } } end, { { true, false, true, true, false, true, false, false, true } } },
		{ "Strs", function(D: any) return { { D.String } } end, { { "a", "bb", "", "dddd" } } },
		{ "Long", function(D: any) return { { D.String } } end, { { string.rep("z", 280), "y" } } },
		{ "Dict", function(D: any) return { { [D.String] = D.NumberU8 } } end, { { alpha = 1, beta = 2, gamma = 3 } } },
		{ "Map", function(D: any) return { { [D.NumberU16] = D.Vector3F32 } } end, { { [3] = Vector3.new(1, 2, 3) } } },
		{ "Ents", function(D: any) return { { { id = D.NumberU8, x = D.NumberU8 } } } end, { { { id = 1, x = 2 }, { id = 3, x = 4 } } } },
		{ "Nest", function(D: any) return { { { name = D.String, tags = { D.NumberU16 }, at = D.optional(D.CFrameF32) } } } end, { { { name = "n", tags = { 1, 2 }, at = CFrame.new(1, 2, 3) } } } },
		{ "Deep", function(D: any) return { { { D.NumberU8 } } } end, { { { 1 }, { 2, 3 }, {} } } },
		{ "Union", function(D: any) return { D.union("kind", { A = { n = D.NumberU8 }, B = {} }) } end, { { kind = "A", n = 5 } } },
		{ "Inst", function(D: any) return { D.Instance, D.optional(D.Instance) } end, { Instance.new("Folder"), Instance.new("Folder") } },
		{ "Insts", function(D: any) return { { D.Instance } } end, { { Instance.new("Folder"), Instance.new("Folder") } } },
		{ "Cols", function(D: any) return { D.columns({ id = D.NumberU8, p = D.Vector3F32 }) } end, { { id = { 1, 2 }, p = { Vector3.new(1, 1, 1), Vector3.new(2, 2, 2) } } } },
		{ "Refill", function(D: any) return { D.refilled({ { a = D.NumberU8, b = D.String } }) } end, { { { a = 1, b = "q" } } } },
		{ "View", function(D: any) return { D.view({ a = D.NumberU8, b = D.NumberF32 }) } end, { { { a = 1, b = 2.5 } } } },
		{ "Mixed", function(D: any) return { D.Buffer, D.String, D.EnumItem, D.literal("a", "b"), D.NumberF16, D.Vector2F32 } end, { buffer.fromstring("bytes"), "text", Enum.Material.Plastic, "b", 1.5, roblox.Vector2.new(1, 2) } },
		{ "Tuple", function(D: any) return { D.tuple(D.NumberU8, D.String), D.fixed(0, 1, 8) } end, { { 4, "t" }, 0.5 } },
		{ "Nothing", function(_D: any) return {} end, {} },
	}

	local serverEvents = {}
	local clientEvents = {}
	for i, def in definitions do
		local name = def[1]
		local sEv = s:register(name, table.unpack(def[2](s.Data)))
		serverEvents[i] = sEv
		clientEvents[i] = c:register(name, table.unpack(def[2](c.Data)))
		sEv.OnServerEvent:Connect(listener)
	end

	local askS = s:register("Ask", s.Data.String):Response(s.Data.String)
	local askC = c:register("Ask", c.Data.String):Response(c.Data.String)
	local looseS = s:register("Loose", { s.Data.NumberU8 }):Unreliable()
	local looseC = c:register("Loose", { c.Data.NumberU8 }):Unreliable()
	askS.OnServerInvoke = function(_player: any, text: string)
		listener(nil, text)
		return "ok"
	end
	askC.OnClientInvoke = function(text: string)
		return text
	end
	looseS.OnServerEvent:Connect(listener)
	net.flushDeferred()

	-- Capture one valid packet per event to mutate.
	local corpus: { { buf: buffer, insts: any, unreliable: boolean } } = {}
	local function capture()
		c:flush()
		for _, packet in net.sentPackets do
			if packet.direction == "C2S" then
				corpus[#corpus + 1] = { buf = packet.buf, insts = packet.instances, unreliable = packet.channel == "Unreliable" }
			end
		end
		table.clear(net.sentPackets)
	end
	for i, def in definitions do
		local before = delivered
		clientEvents[i]:FireServer(table.unpack(def[3]))
		capture()
		assert(delivered == before + 1, `corpus call '{def[1]}' must be delivered`)
	end
	looseC:FireServer({ 1, 2, 3 })
	capture()
	coroutine.wrap(function()
		assert(askC:InvokeServer("hi") == "ok")
	end)()
	capture()
	net.stepHeartbeat()
	table.clear(net.sentPackets)
	assert(#violations == 0, `valid corpus broke caps: {table.concat(violations, ", ")}`)

	-- An invoke waiting on player1 that no other player may resume.
	local victimResumed = false
	local victimResult: any = nil
	askS:SetResponseTimeout(1e9)
	askC.OnClientInvoke = function()
		coroutine.yield() -- player1 never answers on its own
		return "late"
	end
	coroutine.wrap(function()
		victimResult = askS:InvokeClient(pair.player1, "secret")
		victimResumed = true
	end)()
	s:flush()
	local attacker = net.addPlayer("Attacker", false)

	local u32, int = makeRng(SEED)
	local askId = askS._id

	local function randomInstances(): any
		local pick = int(0, 6)
		if pick == 0 then
			return nil
		elseif pick == 1 then
			return "not a table"
		elseif pick == 2 then
			return { 1, "two", true, {} }
		elseif pick == 3 then
			return { [1] = Instance.new("Folder"), [1000000] = attacker }
		elseif pick == 4 then
			return setmetatable({}, { __index = function() return 5 end })
		elseif pick == 5 then
			return { x = Instance.new("Folder") }
		end
		return { Instance.new("Folder"), Instance.new("Folder"), Instance.new("Folder") }
	end

	-- Replies and failure sentinels aimed at the victim's request id.
	local function spoofPacket(): buffer
		local calls = int(1, 8)
		local out = buffer.create(2 + calls * 12)
		buffer.writeu16(out, 0, calls)
		local o = 2
		for _ = 1, calls do
			local reqId = if int(0, 1) == 0 then 1 else int(0, 32767)
			if int(0, 1) == 0 then
				buffer.writeu8(out, o, 0) -- failure sentinel
				buffer.writeu16(out, o + 1, bit32.bor(reqId, 0x8000))
				o += 3
			else
				buffer.writeu8(out, o, askId)
				buffer.writeu16(out, o + 1, bit32.bor(reqId, 0x8000))
				buffer.writeu8(out, o + 3, 2)
				buffer.writestring(out, o + 4, "no")
				o += 6
			end
		end
		local trimmed = buffer.create(o)
		buffer.copy(trimmed, 0, out, 0, o)
		return trimmed
	end

	local function mutate(src: buffer): buffer
		local len = buffer.len(src)
		if len < 2 then
			return src
		end
		local pick = int(0, 7)
		if pick == 0 then -- truncate
			local out = buffer.create(int(0, len))
			buffer.copy(out, 0, src, 0, buffer.len(out))
			return out
		elseif pick == 1 then -- append garbage
			local out = buffer.create(len + int(1, 64))
			buffer.copy(out, 0, src)
			for i = len, buffer.len(out) - 1 do
				buffer.writeu8(out, i, int(0, 255))
			end
			return out
		end
		local out = buffer.create(len)
		buffer.copy(out, 0, src)
		if pick == 2 then -- flip bytes
			for _ = 1, int(1, 6) do
				buffer.writeu8(out, int(0, len - 1), int(0, 255))
			end
		elseif pick == 3 then -- wrong call count
			buffer.writeu16(out, 0, int(0, 65535))
		elseif pick == 4 and len >= 4 then -- huge u16 length or count
			buffer.writeu16(out, int(2, len - 2), if int(0, 1) == 0 then 65535 else int(60, 40000))
		elseif pick == 5 and len >= 6 then -- huge u32 length
			buffer.writeu32(out, int(2, len - 4), if int(0, 1) == 0 then 0xFFFFFFFF else u32())
		elseif pick == 6 and len >= 3 then -- another event id, or the sentinel
			buffer.writeu8(out, 2, int(0, 30))
		else -- splice a second packet's calls onto this one
			local other = corpus[int(1, #corpus)].buf
			local joined = buffer.create(len + buffer.len(other) - 2)
			buffer.copy(joined, 0, src)
			buffer.copy(joined, len, other, 2)
			buffer.writeu16(joined, 0, 2)
			return joined
		end
		return out
	end

	for case = 1, CASES_PER_MODE do
		local packet: any
		local insts: any
		local unreliable = false
		local pick = int(0, 9)
		if pick == 0 then
			packet = buffer.create(int(0, 200))
			for i = 0, buffer.len(packet) - 1 do
				buffer.writeu8(packet, i, int(0, 255))
			end
			insts = randomInstances()
			unreliable = int(0, 3) == 0
		elseif pick == 1 then
			packet = spoofPacket()
			unreliable = int(0, 7) == 0
		elseif pick == 2 then
			local junk: { any } = { "str", 5, true, {}, buffer.create(0), buffer.create(1), buffer.create(70000) }
			packet = junk[int(1, #junk)]
			insts = randomInstances()
		else
			local entry = corpus[int(1, #corpus)]
			packet = mutate(entry.buf)
			if int(0, 1) == 0 then
				packet = mutate(packet)
			end
			insts = if int(0, 2) == 0 then randomInstances() else entry.insts
			unreliable = if int(0, 9) == 0 then not entry.unreliable else entry.unreliable
		end

		local before = gcinfo()
		local ok, err = pcall(net.sendRawToServer, attacker, unreliable, packet, insts)
		local growth = gcinfo() - before
		assert(ok, `case {case} (seed {SEED}, {fastMode}) raised out of the remote handler: {err}`)
		assert(growth < MAX_GROWTH_KB, `case {case} (seed {SEED}, {fastMode}) grew the heap by {growth} KB`)
		assert(not victimResumed, `case {case} (seed {SEED}, {fastMode}) resumed another player's invoke`)
		assert(#violations == 0, `case {case} (seed {SEED}, {fastMode}) broke a cap: {violations[1]}`)

		if case % 8 == 0 then
			net.stepHeartbeat()
			table.clear(net.sentPackets)
		end
	end

	-- The runtime still works afterwards, and the victim's own reply still counts.
	net.stepHeartbeat()
	local before = delivered
	clientEvents[1]:FireServer({ 9 })
	c:flush()
	assert(delivered == before + 1, "server still delivers valid calls after fuzzing")

	local reply = buffer.create(2 + 7)
	buffer.writeu16(reply, 0, 1)
	buffer.writeu8(reply, 2, askId)
	buffer.writeu16(reply, 3, 0x8001)
	buffer.writeu8(reply, 5, 3)
	buffer.writestring(reply, 6, "yes")
	net.sendRawToServer(pair.player1, false, reply, nil)
	assert(victimResumed and victimResult == "yes", "player1's own reply resumes the invoke")
	assert(delivered > CASES_PER_MODE / 50, `fuzzing should still reach listeners, got {delivered}`)
	return delivered, warnings
end

for _, mode in { { "string", "rows" }, { "loop", "btest" } } do
	local delivered, warnings = runMode(mode[1], mode[2])
	assert(warnings == 0, `{mode[1]}: {warnings} listener warnings during fuzzing`)
	print(`fuzz.spec: {mode[1]} mode survived {CASES_PER_MODE} cases ({delivered} calls reached listeners)`)
end

print("fuzz.spec: all receive path fuzz tests passed")
