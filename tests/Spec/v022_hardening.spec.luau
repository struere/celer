--!strict
-- Covers post-v0.2.1 hardening, bug fixes, stats, config validation, and
-- fast-path edge cases (rate-limited/6-arg shared runs, VarUInt32/VarInt32
-- boundaries, lut auto-text fallback, refilled cleanup/shrink, -0 in Data.Any,
-- Vector3 array plain writes, DAG schema validation, and player checks).

local Loader = require("../Harness/Loader")
local FakeNetwork = require("../Harness/FakeNetwork")
local roblox = require("@lune/roblox")
local Vector3 = roblox.Vector3

local function expectError(fn: () -> (), needle: string, label: string)
	local ok, err = pcall(fn)
	assert(not ok, `{label}: expected error containing '{needle}', but succeeded`)
	assert(string.find(tostring(err), needle, 1, true) ~= nil, `{label}: got '{err}', expected '{needle}'`)
end

local function waitForCollection(weak: { any }): boolean
	for _ = 1, 2500 do
		if next(weak) == nil then
			return true
		end
		local garbage = table.create(100)
		for i = 1, 100 do
			garbage[i] = { string.rep("x", 100), table.create(32, i) }
		end
	end
	return next(weak) == nil
end

-- 1. A1: Invoke error / unencodable reply warnings on both server & client
do
	local warnings: { string } = {}
	local pair = FakeNetwork.createPair({
		warn = function(...: any)
			local parts = {}
			for i = 1, select("#", ...) do
				parts[i] = tostring(select(i, ...))
			end
			warnings[#warnings + 1] = table.concat(parts, " ")
		end,
	})
	local s, c, net = pair.server, pair.client, pair.net
	local askS = s:register("CliErr", s.Data.NumberU8):Response(s.Data.String)
	local askC = c:register("CliErr", c.Data.NumberU8):Response(c.Data.String)
	net.flushDeferred()

	askC.OnClientInvoke = function(n: number): string
		if n == 1 then
			error("client kaboom")
		end
		return 999 :: any -- wrong type for String
	end

	local r1, r2
	net.task.spawn(function()
		r1 = askS:TryInvokeClient(pair.player1, 1)
		r2 = askS:TryInvokeClient(pair.player1, 2)
	end)
	s:flush()
	c:flush()
	s:flush()
	c:flush()
	assert(r1 ~= nil and not r1.Success and r1.Reason == "RemoteFailed", "client handler error -> RemoteFailed")
	assert(r2 ~= nil and not r2.Success and r2.Reason == "RemoteFailed", "client unencodable reply -> RemoteFailed")
	assert(#warnings == 2, `expected 2 client invoke warnings, got {#warnings}`)
	assert(string.find(warnings[1], "CliErr", 1, true) and string.find(warnings[1], "client kaboom", 1, true), "client handler error warned")
	assert(string.find(warnings[2], "CliErr", 1, true) and string.find(warnings[2], "expected string", 1, true), "client unencodable reply warned")
end

-- 2. A2: lut mode with u8TakesText = true falls back to writeChars before clamping,
--    while explicit lut (u8TakesText = false) rejects text.
do
	local Celer = Loader.new():require("src/init.luau")
	local Codecs = Celer._Codecs
	local baseHints = Codecs.getHints(Celer.Config)

	local autoLutHints = table.clone(baseHints)
	autoLutHints.u8EncodeMode = "lut"
	autoLutHints.u8TakesText = true

	local explicitLutHints = table.clone(baseHints)
	explicitLutHints.u8EncodeMode = "lut"
	explicitLutHints.u8TakesText = false

	local arrAuto = Codecs.compile({ Celer.Data.NumberU8 }, Celer.Config, autoLutHints)
	local colAuto = Codecs.compile(Celer.Data.columns({ v = Celer.Data.NumberU8 }), Celer.Config, autoLutHints)
	local arrExp = Codecs.compile({ Celer.Data.NumberU8 }, Celer.Config, explicitLutHints)
	local colExp = Codecs.compile(Celer.Data.columns({ v = Celer.Data.NumberU8 }), Celer.Config, explicitLutHints)

	local mixed: { any } = table.create(520, 7)
	mixed[3] = "65"
	mixed[9] = -0.5
	mixed[12] = 255.9
	mixed[516] = "66"

	local buf = buffer.create(1024)
	local endA = arrAuto.encode(buf, 0, mixed, {})
	local decA = arrAuto.decode(buf, 0, endA, {})
	assert(#decA == 520 and decA[3] == 65 and decA[9] == 0 and decA[12] == 255 and decA[516] == 66, "auto lut u8 array accepts numeric text")

	local endC = colAuto.encode(buf, 0, { v = mixed }, {})
	local decC = colAuto.decode(buf, 0, endC, {})
	assert(#decC.v == 520 and decC.v[3] == 65 and decC.v[9] == 0 and decC.v[12] == 255 and decC.v[516] == 66, "auto lut u8 column accepts numeric text")

	expectError(function()
		arrExp.encode(buf, 0, { 1, 2, "65" }, {})
	end, "expected number", "explicit lut array still rejects text")
	expectError(function()
		colExp.encode(buf, 0, { v = { 1, 2, "65" } }, {})
	end, "expected number", "explicit lut column still rejects text")
end

-- 3. A4: Data.refilled clears reference-type fields on dropped rows & shrinks poolItems
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net

	local refSchema = s.Data.refilled({ { inst = s.Data.Instance, text = s.Data.String, n = s.Data.NumberU8 } })
	local evS = s:register("RefCleanup", refSchema)
	local evC = c:register("RefCleanup", c.Data.refilled({ { inst = c.Data.Instance, text = c.Data.String, n = c.Data.NumberU8 } }))

	local lastCount = 0
	evC.OnClientEvent:Connect(function(rows: { any })
		lastCount = #rows
	end)

	local weakInst: { any } = {}
	coroutine.wrap(function()
		local p = roblox.Instance.new("Part")
		p.Name = "Transient"
		local items = {}
		for i = 1, 10 do
			items[i] = { inst = p, text = `item{i}`, n = i }
		end
		evS:FireClient(pair.player1, items)
		s:flush()
		assert(lastCount == 10, "setup: received 10 rows")
		-- Now send 2 rows; rows 3..10 must clear `inst` so `p` can be collected.
		evS:FireClient(pair.player1, {
			{ inst = roblox.Instance.new("Folder"), text = "a", n = 1 },
			{ inst = roblox.Instance.new("Folder"), text = "b", n = 2 },
		})
		s:flush()
		assert(lastCount == 2, "received 2 rows")
		table.clear(net.sentPackets)
		weakInst = setmetatable({ p }, { __mode = "v" }) :: any
	end)()
	assert(waitForCollection(weakInst), "Data.refilled cleared Instance reference on dropped idle rows")

	-- Spike to 200 rows then send 65 small 2-row packets to trigger high-water pool shrink.
	local pair2 = FakeNetwork.createPair()
	local s2, c2, net2 = pair2.server, pair2.client, pair2.net
	local numSchemaS = s2.Data.refilled({ { a = s2.Data.NumberU8, b = s2.Data.NumberU8 } })
	local numSchemaC = c2.Data.refilled({ { a = c2.Data.NumberU8, b = c2.Data.NumberU8 } })
	local spikeS = s2:register("Spike", numSchemaS)
	local spikeC = c2:register("Spike", numSchemaC)
	local weakRow: { any } = setmetatable({}, { __mode = "v" }) :: any
	local captureRow = true
	local observedLast = 0
	spikeC.OnClientEvent:Connect(function(rows: { any })
		observedLast = #rows
		if captureRow then
			weakRow[1] = rows[190]
			captureRow = false
		end
	end)
	coroutine.wrap(function()
		local big = {}
		for i = 1, 200 do
			big[i] = { a = i % 256, b = (i * 3) % 256 }
		end
		spikeS:FireClient(pair2.player1, big)
		s2:flush()
		assert(observedLast == 200, "received 200-row spike")
		local small = { { a = 1, b = 2 }, { a = 3, b = 4 } }
		for _ = 1, 66 do
			spikeS:FireClient(pair2.player1, small)
			s2:flush()
		end
		assert(observedLast == 2, "received 2-row calls")
		table.clear(net2.sentPackets)
	end)()
	assert(waitForCollection(weakRow), "Data.refilled shrank high-water poolItems after 64+ small calls")

	-- After shrink, another large payload still decodes accurately.
	local big2 = {}
	for i = 1, 150 do
		big2[i] = { a = i % 256, b = (i * 5) % 256 }
	end
	spikeS:FireClient(pair2.player1, big2)
	s2:flush()
	assert(observedLast == 150, "Data.refilled handles new 150-row wave cleanly after shrink")
end

-- 4. A5: Data.Any preserves -0 (1 / -0 == -math.huge) & +0 compact encoding, and bounds array scan
do
	local Celer = Loader.new():require("src/init.luau")
	local codec = Celer._Compiler.compileType(Celer.Data.Any, Celer.Config)
	local buf = buffer.create(1024)

	local ePos = codec.encode(buf, 0, 0, {})
	assert(ePos == 2, "+0 still encodes as 2-byte T_U8")
	local dPos, rPos = codec.decode(buf, 0, ePos, {})
	assert(dPos == 0 and 1 / dPos == math.huge and rPos == ePos, "+0 round-trips")

	local eNeg = codec.encode(buf, 0, -0, {})
	local dNeg, rNeg = codec.decode(buf, 0, eNeg, {})
	assert(dNeg == 0 and 1 / dNeg == -math.huge and rNeg == eNeg, "-0 round-trips with sign bit")

	local payload = { -0, 0, { neg = -0, pos = 0 } }
	local eMix = codec.encode(buf, 0, payload, {})
	local dMix, rMix = codec.decode(buf, 0, eMix, {})
	assert(rMix == eMix and dMix[1] == 0 and 1 / dMix[1] == -math.huge and 1 / dMix[2] == math.huge, "nested list -0 / +0")
	assert(dMix[3].neg == 0 and 1 / dMix[3].neg == -math.huge and 1 / dMix[3].pos == math.huge, "nested map -0 / +0")

	local smallCeler = Loader.new():require("src/init.luau")
	smallCeler.Config.MaxArrayLength = 5
	local smallCodec = smallCeler._Compiler.compileType(smallCeler.Data.Any, smallCeler.Config)
	expectError(function()
		smallCodec.encode(buf, 0, { 1, 2, 3, 4, 5, 6 }, {})
	end, "exceeds limit 5", "Data.Any list past MaxArrayLength")
end

-- 5. A6 / C1: Config unknown-key __newindex guard & register() Config validation
do
	local pair = FakeNetwork.createPair()
	local s = pair.server

	expectError(function()
		(s.Config :: any).TypoField = 123
	end, "unknown Config field", "unknown Config key raises")

	s.Config.ClientRegisterTimeout = 2
	s.Config.ClientRegisterTimeout = nil
	s.Config.MaxBytesPerFrame = 4096
	s.Config.MaxBytesPerFrame = nil

	local badConfigs: { { key: string, val: any, expect: string } } = {
		{ key = "MaxPacketSize", val = 0, expect = "MaxPacketSize" },
		{ key = "MaxPacketSize", val = -5, expect = "MaxPacketSize" },
		{ key = "MaxPacketSize", val = 0 / 0, expect = "MaxPacketSize" },
		{ key = "MaxPacketSize", val = math.huge, expect = "MaxPacketSize" },
		{ key = "MaxUnreliablePacketSize", val = 0, expect = "MaxUnreliablePacketSize" },
		{ key = "MaxCallsPerFrame", val = 0, expect = "MaxCallsPerFrame" },
		{ key = "MaxBytesPerFrame", val = 0, expect = "MaxBytesPerFrame" },
		{ key = "MaxBytesPerFrame", val = -10, expect = "MaxBytesPerFrame" },
		{ key = "DefaultResponseTimeout", val = 0, expect = "DefaultResponseTimeout" },
		{ key = "MaxEarlyQueueSeconds", val = -1, expect = "MaxEarlyQueueSeconds" },
		{ key = "MaxStringLength", val = -1, expect = "MaxStringLength" },
		{ key = "MaxSchemaDepth", val = 0, expect = "MaxSchemaDepth" },
		{ key = "MaxAnyNodes", val = 0, expect = "MaxAnyNodes" },
		{ key = "FastPathMode", val = "bogus", expect = "FastPathMode" },
		{ key = "BoolDecodeMode", val = "bogus", expect = "BoolDecodeMode" },
		{ key = "BoolEncodeMode", val = "bogus", expect = "BoolEncodeMode" },
		{ key = "U8EncodeMode", val = "bogus", expect = "U8EncodeMode" },
		{ key = "KeepSchemas", val = "yes", expect = "KeepSchemas" },
	}
	for idx, tc in badConfigs do
		local prev = (s.Config :: any)[tc.key]
		;(s.Config :: any)[tc.key] = tc.val
		expectError(function()
			s:register(`Bad_{idx}_{tc.key}`, s.Data.NumberU8)
		end, tc.expect, `invalid {tc.key}`)
		assert(s._runtime._eventsByName[`Bad_{idx}_{tc.key}`] == nil, "failed register does not reserve name")
		;(s.Config :: any)[tc.key] = prev
	end

	-- M1: math.huge allowed for unlimited caps/timeouts; MaxEarlyQueueSeconds = 0 allowed; packet/schema limits stay finite
	expectError(function()
		s.Config.MaxUnreliablePacketSize = math.huge
		s:register("InfUnrel", s.Data.NumberU8)
	end, "MaxUnreliablePacketSize", "MaxUnreliablePacketSize rejects math.huge")
	s.Config.MaxUnreliablePacketSize = 900
	expectError(function()
		s.Config.DefaultResponseTimeout = math.huge
		s:register("InfResp", s.Data.NumberU8)
	end, "DefaultResponseTimeout", "DefaultResponseTimeout rejects math.huge")
	s.Config.DefaultResponseTimeout = 10
	expectError(function()
		s.Config.MaxSchemaDepth = math.huge
		s:register("InfDepth", s.Data.NumberU8)
	end, "MaxSchemaDepth", "MaxSchemaDepth rejects math.huge")
	s.Config.MaxSchemaDepth = 32

	local infOkKeys = {
		"MaxStringLength",
		"MaxBufferLength",
		"MaxArrayLength",
		"MaxMapLength",
		"MaxInstancesPerPacket",
		"MaxCallsPerFrame",
		"MaxBytesPerFrame",
		"MaxEarlyQueueSeconds",
		"IdleReleaseFrames",
		"MaxAnyNodes",
	}
	local cfgAny = s.Config :: any
	local savedInf: { [string]: any } = {}
	for _, key in infOkKeys do
		savedInf[key] = cfgAny[key]
		cfgAny[key] = math.huge
	end
	local infEv = s:register("InfOk", s.Data.NumberU8)
	assert(infEv ~= nil, "unlimited math.huge config fields register cleanly")
	s.Config.MaxEarlyQueueSeconds = 0
	local zeroEarlyEv = s:register("ZeroEarlyOk", s.Data.NumberU8)
	assert(zeroEarlyEv ~= nil, "MaxEarlyQueueSeconds = 0 registers cleanly")
	for _, key in infOkKeys do
		cfgAny[key] = savedInf[key]
	end
end

-- 6. A7: Reject non-Player Instances and primitives in FireClient/FireClients/InvokeClient/TryInvokeClient
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local evS = s:register("PlayerCheck", s.Data.NumberU8)
	local fnS = s:register("FnPlayerCheck", s.Data.NumberU8):Response(s.Data.NumberU8)
	local evC = c:register("PlayerCheck", c.Data.NumberU8)
	c:register("FnPlayerCheck", c.Data.NumberU8):Response(c.Data.NumberU8)
	net.flushDeferred()

	local gotCheck = 0
	evC.OnClientEvent:Connect(function()
		gotCheck += 1
	end)

	local part = roblox.Instance.new("Part")
	local parentedFolder = roblox.Instance.new("Folder")
	parentedFolder.Parent = roblox.Instance.new("Model")

	for _, bad in { part :: any, parentedFolder, "Player1", 42, true } do
		expectError(function()
			evS:FireClient(bad, 1)
		end, "FireClient expected a Player", `FireClient rejects {typeof(bad)}`)
		expectError(function()
			evS:FireClients({ bad }, 1)
		end, "FireClients expected a Player", `FireClients rejects {typeof(bad)}`)
		expectError(function()
			fnS:InvokeClient(bad, 1)
		end, "InvokeClient expected a Player", `InvokeClient rejects {typeof(bad)}`)
		expectError(function()
			fnS:TryInvokeClient(bad, 1)
		end, "TryInvokeClient expected a Player", `TryInvokeClient rejects {typeof(bad)}`)
	end
	expectError(function()
		fnS:TryInvokeClient(nil :: any, 1)
	end, "TryInvokeClient expected a Player", "TryInvokeClient nil mentions TryInvokeClient")
	expectError(function()
		evS:FireClients("not a table" :: any, 1)
	end, "expected a table of Players", "FireClients non-table raises")

	-- W2: mixed FireClients list is all-or-nothing (pair.player1 receives nothing when a later target is invalid)
	expectError(function()
		evS:FireClients({ pair.player1, part, pair.player2 }, 7)
	end, "FireClients expected a Player", "mixed FireClients list rejects invalid element")
	s:flush()
	assert(gotCheck == 0, `mixed FireClients wrote nothing, got {gotCheck}`)

	-- Real unparented Player Instance (skipped silently, no queue created, TryInvokeClient -> PlayerLeft)
	local okReal, realUnparented = pcall(roblox.Instance.new, "Player")
	if okReal and realUnparented ~= nil then
		evS:FireClient(realUnparented, 5)
		evS:FireClients({ realUnparented }, 5)
		s:flush()
		assert((s._runtime._playerQueues :: any)[realUnparented] == nil, "unparented Player leaves no queue")
		local tryRes = fnS:TryInvokeClient(realUnparented, 5)
		assert(not tryRes.Success and tryRes.Reason == "PlayerLeft", "TryInvokeClient on unparented Player returns PlayerLeft")
	end

	-- W1: when typeof(game) == "Instance" (live Roblox), fake table players are rejected
	local liveLoader = Loader.new({ game = roblox.Instance.new("Folder") })
	local LiveProtocol = liveLoader:require("src/Protocol.luau")
	local LiveSchema = liveLoader:require("src/Schema.luau")
	local function makeSig()
		return {
			Connect = function() return { Disconnect = function() end } end,
		}
	end
	local function makeRem()
		local attrs: { [string]: any } = {}
		local r: any = { OnServerEvent = makeSig(), OnClientEvent = makeSig() }
		function r:GetAttribute(n: string) return attrs[n] end
		function r:SetAttribute(n: string, v: any) attrs[n] = v end
		function r:GetAttributeChangedSignal() return makeSig() end
		return r
	end
	local relR, unrelR = makeRem(), makeRem()
	local remFolder: any = { FindFirstChild = function(_s: any, k: string) return if k == "Reliable" then relR elseif k == "Unreliable" then unrelR else nil end }
	local remAttrs: { [string]: any } = {}
	function remFolder:GetAttribute(k: string) return remAttrs[k] end
	function remFolder:SetAttribute(k: string, v: any) remAttrs[k] = v end
	remFolder.WaitForChild = remFolder.FindFirstChild
	local container = { FindFirstChild = function(_s: any, k: string) return if k == "CelerRemotes" then remFolder else nil end }
	local fakeLiveGame = {
		GetService = function(_s: any, k: string)
			if k == "RunService" then
				return { IsServer = function() return true end, Heartbeat = makeSig() }
			elseif k == "Players" then
				return { PlayerRemoving = makeSig(), GetPlayers = function() return {} end }
			end
			return container
		end,
	}
	local liveRt = LiveProtocol.createRuntime(fakeLiveGame, container)
	local liveEv = LiveProtocol.register(liveRt, "LiveP", LiveSchema.Data.NumberU8)
	local liveFn = LiveProtocol.register(liveRt, "LiveFn", LiveSchema.Data.NumberU8):Response(LiveSchema.Data.NumberU8)
	local fakeTablePlayer = { Name = "Fake" }
	expectError(function() liveEv:FireClient(fakeTablePlayer, 1) end, "FireClient expected a Player", "live Roblox rejects table in FireClient")
	expectError(function() liveEv:FireClients({ fakeTablePlayer }, 1) end, "FireClients expected a Player", "live Roblox rejects table in FireClients")
	expectError(function() liveFn:InvokeClient(fakeTablePlayer, 1) end, "InvokeClient expected a Player", "live Roblox rejects table in InvokeClient")
	expectError(function() liveFn:TryInvokeClient(fakeTablePlayer, 1) end, "TryInvokeClient expected a Player", "live Roblox rejects table in TryInvokeClient")
end

-- 7. A8 / C3 & C5: Celer:stats() & Config.MaxBytesPerFrame
do
	local pair = FakeNetwork.createPair({ warn = function() end })
	local s, c, net = pair.server, pair.client, pair.net
	s.Config.MaxCallsPerFrame = 3
	s.Config.MaxBytesPerFrame = 25
	c.Config.MaxEarlyReliablePackets = 1
	c.Config.MaxEarlyQueueSeconds = 1

	local initStats = s:stats()
	assert(table.isfrozen(initStats), "stats returns frozen snapshot")
	assert(
		initStats.DecodeErrors == 0
			and initStats.FrameCapDrops == 0
			and initStats.UnknownEventDrops == 0
			and initStats.RateLimited == 0
			and initStats.EarlyDrops == 0
			and initStats.InvokeTimeouts == 0,
		"all stats start at zero"
	)

	local pingS = s:register("StatPing", s.Data.NumberU8):SetRateLimit(1, 10)
	local pingC = c:register("StatPing", c.Data.NumberU8)
	local askS = s:register("StatAsk", s.Data.NumberU8):Response(s.Data.NumberU8)
	local askC = c:register("StatAsk", c.Data.NumberU8):Response(c.Data.NumberU8):SetResponseTimeout(0.5)
	local earlyOnlyS = s:register("EarlyOnly", s.Data.NumberU8)
	local earlyExpS = s:register("EarlyExp", s.Data.NumberU8)
	net.flushDeferred()

	local pingCount = 0
	pingS.OnServerEvent:Connect(function()
		pingCount += 1
	end)
	askS.OnServerInvoke = function()
		net.task.wait(5)
		return 1
	end

	-- DecodeErrors (bad non-buffer, 1-byte packet, zero callCount, truncated payload)
	net.sendRawToServer(pair.player1, false, "not a buffer" :: any, nil)
	net.sendRawToServer(pair.player1, false, buffer.create(1), nil)
	local zeroCalls = buffer.create(2)
	buffer.writeu16(zeroCalls, 0, 0)
	net.sendRawToServer(pair.player1, false, zeroCalls, nil)
	local trunc = buffer.create(3)
	buffer.writeu16(trunc, 0, 1)
	buffer.writeu8(trunc, 2, 1) -- missing runCount for event 1
	net.sendRawToServer(pair.player1, false, trunc, nil)
	assert(s:stats().DecodeErrors == 4, `expected 4 DecodeErrors, got {s:stats().DecodeErrors}`)

	-- UnknownEventDrops
	local unk = buffer.create(4)
	buffer.writeu16(unk, 0, 1)
	buffer.writeu8(unk, 2, 99)
	buffer.writeu8(unk, 3, 1)
	net.sendRawToServer(pair.player1, false, unk, nil)
	assert(s:stats().UnknownEventDrops == 1, "expected 1 UnknownEventDrop")

	-- RateLimited (send 3 calls in one packet when limit is 1; note call 1 counted + call 2,3 denied)
	net.stepHeartbeat()
	for i = 1, 3 do
		pingC:FireServer(i)
	end
	c:flush()
	assert(pingCount == 1 and s:stats().RateLimited == 2, `expected 2 RateLimited, got {s:stats().RateLimited}`)

	-- FrameCapDrops via MaxCallsPerFrame (> 3 in one frame after reset)
	net.stepHeartbeat()
	for i = 1, 4 do
		pingC:FireServer(i)
	end
	c:flush() -- 4 calls in packet -> dropped by MaxCallsPerFrame = 3
	assert(s:stats().FrameCapDrops == 1, "MaxCallsPerFrame drop counted")

	-- FrameCapDrops via MaxBytesPerFrame (= 25): send a 15-byte packet (accepted),
	-- then another 15-byte packet in same frame (dropped! total 30 > 25), then reset & retry.
	net.stepHeartbeat()
	local sGot = 0
	local unrelGot = 0
	local bytesS = s:register("BytesEv", s.Data.Buffer)
	local bytesC = c:register("BytesEv", c.Data.Buffer)
	local unrelBytesS = s:register("BytesEvUnrel", s.Data.Buffer):Unreliable()
	local unrelBytesC = c:register("BytesEvUnrel", c.Data.Buffer):Unreliable()
	bytesS.OnServerEvent:Connect(function()
		sGot += 1
	end)
	unrelBytesS.OnServerEvent:Connect(function()
		unrelGot += 1
	end)
	net.flushDeferred()

	bytesC:FireServer(buffer.create(9)) -- 2 + 2 + 1 + 9 = 14 bytes -> fits 25
	c:flush()
	assert(sGot == 1, "first 14B packet delivered")
	bytesC:FireServer(buffer.create(9)) -- +14 = 28 > 25 -> dropped!
	c:flush()
	assert(sGot == 1 and s:stats().FrameCapDrops == 2, "second 14B packet dropped by MaxBytesPerFrame")

	-- Reliable + unreliable share MaxBytesPerFrame, and byte-dropped packet did NOT burn MaxCallsPerFrame:
	-- previous reliable packet used 1 call & 14B; unreliable BytesEvUnrel with 7B (= 12B) hits 14+12=26 > 25 (dropped!),
	-- then 6B (= 11B) fits 14+11=25 <= 25 and 2/3 calls -> delivered.
	unrelBytesC:FireServer(buffer.create(7))
	c:flush()
	assert(
		unrelGot == 0 and s:stats().FrameCapDrops == 3,
		`reliable+unreliable share MaxBytesPerFrame budget (unrelGot={unrelGot}, drops={s:stats().FrameCapDrops})`
	)
	unrelBytesC:FireServer(buffer.create(6))
	c:flush()
	assert(unrelGot == 1, `byte-dropped packet did not burn MaxCallsPerFrame or shared byte budget (unrelGot={unrelGot})`)

	net.stepHeartbeat()
	bytesC:FireServer(buffer.create(9))
	c:flush()
	assert(sGot == 2, "next frame resets byte cap")

	-- EarlyDrops: overflow (budget 1) + expiry (1s)
	earlyOnlyS:FireClient(pair.player1, 1)
	s:flush()
	earlyExpS:FireClient(pair.player1, 2)
	s:flush() -- evicted immediately by MaxEarlyReliablePackets = 1
	assert(c:stats().EarlyDrops == 1, "early budget drop counted")
	net.advance(1.1) -- expires packet 1
	assert(c:stats().EarlyDrops == 2, "early expiry drop counted")

	-- InvokeTimeouts
	net.task.spawn(function()
		askC:TryInvokeServer(1)
	end)
	c:flush()
	net.advance(0.6)
	assert(c:stats().InvokeTimeouts == 1, "client invoke timeout counted")
	net.advance(5)
end

-- 8. B1 & B2: Rate-limited shared-run / fast path (arities 0, 1, 2, 6) + 6-arg shared-run isolation
do
	local pair = FakeNetwork.createPair({ warn = function() end })
	local s, c, net = pair.server, pair.client, pair.net

	local ev0S = s:register("R0"):SetRateLimit(6, 1)
	local ev0C = c:register("R0")
	local ev1S = s:register("R1", s.Data.NumberU8):SetRateLimit(2, 1)
	local ev1C = c:register("R1", c.Data.NumberU8)
	local ev2S = s:register("R2", s.Data.NumberU8, s.Data.String):SetRateLimit(5, 1)
	local ev2C = c:register("R2", c.Data.NumberU8, c.Data.String)
	local ev6S = s:register("R6", s.Data.NumberU8, s.Data.String, s.Data.Boolean, s.Data.Vector3F32, s.Data.NumberI16, s.Data.NumberF32)
	local ev6C = c:register("R6", c.Data.NumberU8, c.Data.String, c.Data.Boolean, c.Data.Vector3F32, c.Data.NumberI16, c.Data.NumberF32)
	local markS = s:register("Mark", s.Data.NumberU8)
	local markC = c:register("Mark", c.Data.NumberU8)
	net.flushDeferred()

	local c0, c1, c2, c6, marks = 0, {}, {}, {}, {}
	ev0S.OnServerEvent:Connect(function() c0 += 1 end)
	ev1S.OnServerEvent:Connect(function(_, a) c1[#c1 + 1] = a end)
	ev2S.OnServerEvent:Connect(function(_, a, b) c2[#c2 + 1] = `{a}:{b}` end)
	ev6S.OnServerEvent:Connect(function(_, a, b, d, e, f, g)
		c6[#c6 + 1] = { a, b, d, e, f, g }
	end)
	markS.OnServerEvent:Connect(function(_, m) marks[#marks + 1] = m end)

	-- Shared-run rate limit (allowN=6 >= SHARED_RUN) + trailing denied calls + next event in same packet
	for _ = 1, 10 do
		ev0C:FireServer()
	end
	for i = 1, 5 do
		ev1C:FireServer(i) -- allowN=2 < SHARED_RUN
	end
	for i = 1, 8 do
		ev2C:FireServer(i, `k{i}`)
	end
	markC:FireServer(77)
	c:flush()
	assert(c0 == 6, `arity 0 rate-limited shared run allowed 6, got {c0}`)
	assert(#c1 == 2 and c1[1] == 1 and c1[2] == 2, "arity 1 rate limit (< SHARED_RUN) exact")
	assert(#c2 == 5 and c2[5] == "5:k5", "arity 2 rate-limited shared run exact")
	assert(#marks == 1 and marks[1] == 77, "following event decoded past denied calls")
	assert(s:stats().RateLimited == (4 + 3 + 3), "exact RateLimited count across arities")

	-- Window rollover reuses bucket & allows new batch cleanly
	net.advance(1.1)
	net.stepHeartbeat()
	for i = 1, 3 do
		ev1C:FireServer(10 + i)
	end
	c:flush()
	assert(#c1 == 4 and c1[3] == 11 and c1[4] == 12, "bucket rollover allows fresh batch")

	-- Mid-run SetRateLimit(nil) removes cap for remaining calls in same shared run
	local dynS = s:register("DynRL", s.Data.NumberU8):SetRateLimit(5, 10)
	local dynC = c:register("DynRL", c.Data.NumberU8)
	net.flushDeferred()
	local dynGot = {}
	dynS.OnServerEvent:Connect(function(_, n)
		dynGot[#dynGot + 1] = n
		if n == 2 then
			dynS:SetRateLimit(nil)
		end
	end)
	for i = 1, 8 do
		dynC:FireServer(i)
	end
	c:flush()
	assert(#dynGot == 8, `mid-run SetRateLimit(nil) unlocked remaining calls, got {#dynGot}`)

	-- Rate-limited shared run with listener error on call 2 still delivers calls 3..6 and drops 7..8
	local errS = s:register("ErrRL", s.Data.NumberU8):SetRateLimit(6, 10)
	local errC = c:register("ErrRL", c.Data.NumberU8)
	net.flushDeferred()
	local errGot = {}
	errS.OnServerEvent:Connect(function(_, n)
		errGot[#errGot + 1] = n
		if n == 2 or n == 4 then
			net.task.wait(0.01)
		elseif n == 3 then
			error("listener boom")
		end
	end)
	for i = 1, 8 do
		errC:FireServer(i)
	end
	c:flush()
	net.advance(0.05)
	assert(#errGot == 6 and errGot[6] == 6, `rate-limited yield+error delivered 6 calls, got {#errGot}`)

	-- Zero and fractional (< 1) rate limits deny all calls and count each in RateLimited
	local zeroS = s:register("ZeroRL", s.Data.NumberU8):SetRateLimit(0, 10)
	local zeroC = c:register("ZeroRL", c.Data.NumberU8)
	local fracS = s:register("FracRL", s.Data.NumberU8):SetRateLimit(0.5, 10)
	local fracC = c:register("FracRL", c.Data.NumberU8)
	net.flushDeferred()
	local zCount, fCount = 0, 0
	zeroS.OnServerEvent:Connect(function() zCount += 1 end)
	fracS.OnServerEvent:Connect(function() fCount += 1 end)
	local beforeRL = s:stats().RateLimited
	for i = 1, 5 do
		zeroC:FireServer(i)
		fracC:FireServer(i)
	end
	c:flush()
	assert(zCount == 0 and fCount == 0, "0 and <1 rate limits block all calls")
	assert(s:stats().RateLimited == beforeRL + 10, `expected 10 additional RateLimited drops, got {s:stats().RateLimited - beforeRL}`)

	-- B2: 6-arg shared run (both < SHARED_RUN and >= SHARED_RUN, server & client)
	local vTest = Vector3.new(1, 2.5, -3)
	for i = 1, 7 do
		ev6C:FireServer(i, `s{i}`, i % 2 == 0, vTest, -i * 10, i * 0.5)
	end
	c:flush()
	assert(#c6 == 7 and c6[7][1] == 7 and c6[7][2] == "s7" and c6[7][3] == false and c6[7][4] == vTest and c6[7][5] == -70 and c6[7][6] == 3.5, "6-arg server shared run exact")

	local cli6Got = {}
	ev6C.OnClientEvent:Connect(function(a, b, d, e, f, g)
		cli6Got[#cli6Got + 1] = { a, b, d, e, f, g }
		if a == 2 then
			error("client 6-arg boom")
		elseif a == 4 then
			net.task.wait(0.01)
		end
	end)
	for i = 1, 6 do
		ev6S:FireClient(pair.player1, i, `c{i}`, i % 2 == 1, vTest, i * 10, -i * 0.5)
	end
	s:flush()
	net.advance(0.05)
	assert(#cli6Got == 6 and cli6Got[6][1] == 6 and cli6Got[6][2] == "c6", "6-arg client shared run isolated errors & yields")

	-- Rate-limited arities 3, 4, 5 (< and >= SHARED_RUN, trailing denied calls)
	local ev3S = s:register("R3", s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8):SetRateLimit(5, 10)
	local ev3C = c:register("R3", c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8)
	local ev4S = s:register("R4", s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8):SetRateLimit(2, 10)
	local ev4C = c:register("R4", c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8)
	local ev5S = s:register("R5", s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8, s.Data.NumberU8):SetRateLimit(6, 10)
	local ev5C = c:register("R5", c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8, c.Data.NumberU8)
	net.flushDeferred()
	local r3Sum, r4Sum, r5Sum = 0, 0, 0
	ev3S.OnServerEvent:Connect(function(_, a, b, d) r3Sum += a + b + d end)
	ev4S.OnServerEvent:Connect(function(_, a, b, d, e) r4Sum += a + b + d + e end)
	ev5S.OnServerEvent:Connect(function(_, a, b, d, e, f) r5Sum += a + b + d + e + f end)
	for i = 1, 8 do
		ev3C:FireServer(i, 1, 2)
		ev4C:FireServer(i, 1, 2, 3)
		ev5C:FireServer(i, 1, 2, 3, 4)
	end
	c:flush()
	assert(r3Sum == (1 + 2 + 3 + 4 + 5) + 5 * 3, "arity 3 rate-limited run exact")
	assert(r4Sum == (1 + 2) + 2 * 6, "arity 4 rate-limited run exact")
	assert(r5Sum == (1 + 2 + 3 + 4 + 5 + 6) + 6 * 10, "arity 5 rate-limited run exact")

	-- Mid-run disconnect, second listener connect, SetRateLimit replacement, decode error, and synchronous nested receive
	local discS = s:register("DiscRL", s.Data.NumberU8):SetRateLimit(10, 10)
	local discC = c:register("DiscRL", c.Data.NumberU8)
	local addS = s:register("AddRL", s.Data.NumberU8):SetRateLimit(10, 10)
	local addC = c:register("AddRL", c.Data.NumberU8)
	local swapS = s:register("SwapRL", s.Data.NumberU8):SetRateLimit(10, 10)
	local swapC = c:register("SwapRL", c.Data.NumberU8)
	local nestS = s:register("NestRL", s.Data.NumberU8):SetRateLimit(5, 10)
	local nestC = c:register("NestRL", c.Data.NumberU8)
	net.flushDeferred()

	local discLog, addLog1, addLog2, swapLog = {}, {}, {}, {}
	local dConn: any
	dConn = discS.OnServerEvent:Connect(function(_, v)
		discLog[#discLog + 1] = v
		if v == 2 then
			dConn:Disconnect()
		end
	end)
	addS.OnServerEvent:Connect(function(_, v)
		addLog1[#addLog1 + 1] = v
		if v == 2 then
			addS.OnServerEvent:Connect(function(_, v2)
				addLog2[#addLog2 + 1] = v2
			end)
		end
	end)
	swapS.OnServerEvent:Connect(function(_, v)
		swapLog[#swapLog + 1] = v
		if v == 2 then
			swapS:SetRateLimit(2, 10)
		end
	end)
	for i = 1, 6 do
		discC:FireServer(i)
		addC:FireServer(i)
		swapC:FireServer(i)
	end
	c:flush()
	assert(#discLog == 2, `mid-run disconnect stops after call 2, got {#discLog}`)
	assert(#addLog1 == 6 and #addLog2 == 4 and addLog2[1] == 3, "mid-run connect receives calls 3..6")
	assert(#swapLog == 4 and swapLog[4] == 4, `mid-run SetRateLimit(2, 10) applies new 2-call limit to remaining calls, got {#swapLog}`)

	-- Synchronous nested receive inside rate-limited run still obeys rateMax = 5
	local nestGot = {}
	nestS.OnServerEvent:Connect(function(_, v)
		nestGot[#nestGot + 1] = v
		if v == 2 then
			local pkt = buffer.create(9)
			buffer.writeu16(pkt, 0, 4)
			buffer.writeu8(pkt, 2, nestS._id)
			buffer.writeu8(pkt, 3, 4)
			buffer.writeu8(pkt, 4, 91)
			buffer.writeu8(pkt, 5, 92)
			buffer.writeu8(pkt, 6, 93)
			buffer.writeu8(pkt, 7, 94)
			net.sendRawToServer(pair.player1, false, buffer.fromstring(buffer.readstring(pkt, 0, 8)), nil)
		end
	end)
	for i = 1, 6 do
		nestC:FireServer(i)
	end
	c:flush()
	assert(#nestGot == 5, `nested synchronous receive respects rateMax=5 total, got {#nestGot}`)

	-- Decode error partway through a rate-limited run delivers preceding calls
	local errRunS = s:register("DecErrRL", s.Data.NumberU8):SetRateLimit(10, 10)
	local errRunGot = {}
	errRunS.OnServerEvent:Connect(function(_, v)
		errRunGot[#errRunGot + 1] = v
	end)
	local badPkt = buffer.create(9) -- claims 6 calls but only holds 5 payload bytes
	buffer.writeu16(badPkt, 0, 6)
	buffer.writeu8(badPkt, 2, errRunS._id)
	buffer.writeu8(badPkt, 3, 6)
	for i = 1, 5 do
		buffer.writeu8(badPkt, 3 + i, 10 + i)
	end
	net.sendRawToServer(pair.player1, false, badPkt, nil)
	assert(#errRunGot == 5 and errRunGot[5] == 15, `rate-limited run delivered 5 calls before underrun, got {#errRunGot}`)
end

-- 9. B4: Compact VarUInt32 / VarInt32 fast-path boundary round trips & malformed wire errors
do
	local Celer = Loader.new():require("src/init.luau")
	local uVar = Celer._Compiler.compileType(Celer.Data.VarUInt32, Celer.Config)
	local iVar = Celer._Compiler.compileType(Celer.Data.VarInt32, Celer.Config)
	local buf = buffer.create(16)

	local uCases = {
		{ val = 0, len = 1 },
		{ val = 1, len = 1 },
		{ val = 127, len = 1 },
		{ val = 128, len = 2 },
		{ val = 16383, len = 2 },
		{ val = 16384, len = 3 },
		{ val = 2097151, len = 3 },
		{ val = 2097152, len = 4 },
		{ val = 268435455, len = 4 },
		{ val = 268435456, len = 5 },
		{ val = 4294967295, len = 5 },
	}
	for _, tc in uCases do
		local e = uVar.encode(buf, 0, tc.val, {})
		assert(e == tc.len, `VarUInt32 {tc.val} expected {tc.len} bytes, got {e}`)
		local out, r = uVar.decode(buf, 0, e, {})
		assert(out == tc.val and r == e, `VarUInt32 {tc.val} round trip`)
	end

	local iCases = {
		{ val = 0, len = 1 },
		{ val = -1, len = 1 },
		{ val = 63, len = 1 },
		{ val = -64, len = 1 },
		{ val = 64, len = 2 },
		{ val = -65, len = 2 },
		{ val = 8191, len = 2 },
		{ val = -8192, len = 2 },
		{ val = 2147483647, len = 5 },
		{ val = -2147483648, len = 5 },
	}
	for _, tc in iCases do
		local e = iVar.encode(buf, 0, tc.val, {})
		assert(e == tc.len, `VarInt32 {tc.val} expected {tc.len} bytes, got {e}`)
		local out, r = iVar.decode(buf, 0, e, {})
		assert(out == tc.val and r == e, `VarInt32 {tc.val} round trip`)
	end

	-- Non-canonical 2-byte (0x80 0x00) and 3-byte (0x80 0x80 0x00) and >32-bit (0x80..0x10)
	local bad2 = buffer.fromstring("\128\0")
	expectError(function() uVar.decode(bad2, 0, 2, {}) end, "non-canonical", "2-byte non-canonical varint")
	expectError(function() uVar.decode(bad2, 0, 1, {}) end, "underrun", "2nd byte underrun")
	local bad3 = buffer.fromstring("\128\128\0")
	expectError(function() uVar.decode(bad3, 0, 3, {}) end, "non-canonical", "3-byte non-canonical varint")
	local bad5 = buffer.fromstring("\128\128\128\128\16")
	expectError(function() uVar.decode(bad5, 0, 5, {}) end, "exceeds 32 bits", "5th byte overflow")
end

-- 10. C7: Diamond DAG schema validation speed + depth/cycle detection
do
	local Celer = Loader.new():require("src/init.luau")
	local Schema = Celer._Schema

	local node: any = { v = Celer.Data.NumberU8 }
	for _ = 1, 20 do
		node = { left = node, right = node }
	end
	local t0 = os.clock()
	local ok = Schema.isValid(node)
	local elapsed = os.clock() - t0
	assert(ok, "depth-20 diamond DAG is valid")
	assert(elapsed < 0.2, `DAG validation too slow: {elapsed}s`)

	local deep = { a = node }
	for _ = 1, 15 do
		deep = { a = deep }
	end
	assert(not Schema.isValid(deep), "DAG exceeding MaxSchemaDepth is invalid")

	local cyc: any = {}
	cyc.selfRef = cyc
	assert(not Schema.isValid(cyc), "self-cycle invalid")

	local cycA: any = {}
	local cycB: any = { next = cycA }
	cycA.next = cycB
	assert(not Schema.isValid(cycA), "indirect cycle invalid")

	-- Memoized hashSchemas speed on depth-16 diamond DAG & canonical equivalence vs unshared tree
	local h16: any = { v = Celer.Data.NumberU8 }
	for _ = 1, 16 do
		h16 = { left = h16, right = h16 }
	end
	local ht0 = os.clock()
	local hash16 = Schema.hashSchemas({ h16 })
	local htElapsed = os.clock() - ht0
	assert(#hash16 == 8 and htElapsed < 0.75, `depth-16 DAG hashSchemas too slow: {htElapsed}s`)

	local function buildTree(depth: number): any
		if depth == 0 then
			return { v = Celer.Data.NumberU8 }
		end
		return { left = buildTree(depth - 1), right = buildTree(depth - 1) }
	end
	local d6 = { v = Celer.Data.NumberU8 }
	for _ = 1, 6 do
		d6 = { left = d6, right = d6 }
	end
	assert(Schema.hashSchemas({ d6 }) == Schema.hashSchemas({ buildTree(6) }), "diamond DAG hash matches unshared tree exactly")
end

-- 11. P1: Vector3 array plain write & rollback on speculative seal / metatable errors
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	s.Config.MaxPacketSize = 50
	c.Config.MaxPacketSize = 50

	local vecS = s:register("VecArr", { s.Data.Vector3F32 })
	local vecC = c:register("VecArr", { c.Data.Vector3F32 })
	net.flushDeferred()

	local got = {}
	vecC.OnClientEvent:Connect(function(arr: { Vector3 })
		got[#got + 1] = arr
	end)

	local v1, v2 = Vector3.new(1, 2, 3), Vector3.new(-4, 5.5, 6)
	-- Packet header(2) + id/run(2) + len(2) + 2*12B = 30B; next same-size call needs 28B > 20B free -> seals!
	vecS:FireClient(pair.player1, { v1, v2 })
	expectError(function()
		vecS:FireClient(pair.player1, { v1, "bad" :: any }) -- plain table bad element (no metatable)
	end, "expected Vector3", "plain table bad Vector3 element raises")
	expectError(function()
		vecS:FireClient(pair.player1, { v1, v2, "bad" :: any }) -- exceeds 20B remaining, triggers speculative seal + rollback
	end, "expected Vector3", "speculative seal bad Vector3 array raises cleanly")
	vecS:FireClient(pair.player1, { v1, v2 }) -- queue remains usable for subsequent valid sends
	s:flush()
	assert(#got == 2 and #got[1] == 2 and got[1][1] == v1 and got[1][2] == v2 and got[2][2] == v2, "valid Vector3 arrays before & after seal/plain errors arrive intact")
end

-- 12. Data.refilled partial decode failure still clears trailing reference fields on later smaller call
do
	local pair = FakeNetwork.createPair({ warn = function() end })
	local s, c, net = pair.server, pair.client, pair.net
	local refS = s:register("RefPartialErr", s.Data.refilled({ { id = s.Data.NumberU8, target = s.Data.Instance } }))
	local refC = c:register("RefPartialErr", c.Data.refilled({ { id = c.Data.NumberU8, target = c.Data.Instance } }))
	net.flushDeferred()

	local weak = setmetatable({}, { __mode = "v" })
	local lastLen = 0
	refC.OnClientEvent:Connect(function(rows: { any })
		lastLen = #rows
	end)

	coroutine.wrap(function()
		local stalePart = roblox.Instance.new("Part")
		weak.stale = stalePart
		local big = {}
		for i = 1, 20 do
			big[i] = { id = i, target = stalePart }
		end
		refS:FireClient(pair.player1, big)
		s:flush()
		assert(lastLen == 20, "initial 20-row refilled delivered")

		-- Simulate a truncated refilled packet decoding first 2 rows (with temporary Parts) then erroring on row 3
		local tempParts = table.create(2)
		for i = 1, 2 do
			tempParts[i] = roblox.Instance.new("Part")
			weak[`t{i}`] = tempParts[i]
		end
		local raw = buffer.create(12)
		buffer.writeu16(raw, 0, 1)
		buffer.writeu8(raw, 2, refC._id)
		buffer.writeu8(raw, 3, 1)
		buffer.writeu16(raw, 4, 20) -- claims 20 rows, only bytes for 2 rows present -> mid-decode underrun
		buffer.writeu8(raw, 6, 1)
		buffer.writeu16(raw, 7, 1)
		buffer.writeu8(raw, 9, 2)
		buffer.writeu16(raw, 10, 2)
		net.sendRawToClient(false, raw, tempParts)
		table.clear(tempParts)

		-- Subsequent small valid 1-row send must still leave rows 2..20 cleared and collectible
		local freshPart = roblox.Instance.new("Folder")
		refS:FireClient(pair.player1, { { id = 99, target = freshPart } })
		s:flush()
		assert(lastLen == 1, "subsequent 1-row refilled delivered")
		table.clear(net.sentPackets)
	end)()
	assert(waitForCollection(weak), "partial decode failure cleared trailing refilled row references")
end

print("v022_hardening.spec: passed")
