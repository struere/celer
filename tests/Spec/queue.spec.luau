--!strict
-- Queue tests: grow-and-retry on OOB, ACID rollback (including speculative seal undo),
-- packet splitting (reliable & 900B unreliable), packet reuse, and idle buffer release.

local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")
local Instance = roblox.Instance

local Celer = Loader.new():require("src/init.luau")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Queue = Celer._Queue

-- 1. Grow and retry on OOB without losing prior data or duplicating instances
do
	local q = Queue.new(4096, 16, 4096)
	local tuple = Compiler.compileTuple({ Data.String, Data.Instance }, Celer.Config)
	local part = Instance.new("Part")
	q:writeVar(1, nil, tuple.encode, string.rep("a", 40), part)
	assert(q.callCount == 1, "callCount after OOB grow")
	assert(#q.instances == 1 and q.instances[1] == part, "Instance not duplicated during OOB retry")
	assert(q.capacity >= q.offset and q.offset > 40, "capacity grew")
end

-- 2. Rollback on encode error (offset, callCount, and Instance list restored)
do
	local q = Queue.new(100, 32, 4096)
	local goodTuple = Compiler.compileTuple({ Data.NumberU8, Data.Instance }, Celer.Config)
	local badTuple = Compiler.compileTuple({ Data.Instance, Data.String }, Celer.Config)
	local p1 = Instance.new("Part")
	local p2 = Instance.new("Part")

	q:writeVar(1, nil, goodTuple.encode, 42, p1)
	local savedOff = q.offset
	local savedCalls = q.callCount

	-- badTuple writes p2 into instances first, then fails on non-string arg
	local ok = pcall(function()
		q:writeVar(2, nil, badTuple.encode, p2, 12345 :: any)
	end)
	assert(not ok, "bad encode must error")
	assert(q.offset == savedOff, "offset rolled back on error")
	assert(q.callCount == savedCalls, "callCount rolled back on error")
	assert(#q.instances == 1 and q.instances[1] == p1, "instances rolled back on error")
end

-- 3. Speculative split + rollback undo when oversized second call fails
do
	local q = Queue.new(100, 64, 4096)
	local strTuple = Compiler.compileTuple({ Data.String }, Celer.Config)
	local badInstStr = Compiler.compileTuple({ Data.Instance, Data.String }, Celer.Config)
	local p1 = Instance.new("Part")

	-- Call 1 fits (~64 bytes).
	q:writeVar(1, nil, strTuple.encode, string.rep("x", 60))
	local savedOff = q.offset

	-- Call 2 exceeds remaining 36 bytes AND alone exceeds 100 bytes -> must undo speculative seal!
	local okOversized = pcall(function()
		q:writeVar(2, nil, strTuple.encode, string.rep("y", 110))
	end)
	assert(not okOversized, "oversized call must error")
	assert(#q.sealedPackets == 0, "speculative seal undone after oversized failure")
	assert(q.callCount == 1 and q.offset == savedOff, "call 1 restored intact into active buffer")

	-- Call 2 forces speculative seal via OOB at 100B, then errors on non-string after Instance append!
	local okBadAfterSeal = pcall(function()
		q:writeVar(3, nil, badInstStr.encode, p1, 999 :: any)
	end)
	assert(not okBadAfterSeal, "bad call must error")
	assert(#q.sealedPackets == 0 and q.callCount == 1 and q.offset == savedOff and #q.instances == 0,
		"speculative seal and instance undone on encode failure")
end

-- 4. Packet splitting at 900B unreliable limit with isolated Instance side lists
do
	local q = Queue.new(900, 256, 4096)
	local tuple = Compiler.compileTuple({ Data.String, Data.Instance }, Celer.Config)
	local parts = {}
	for i = 1, 5 do
		parts[i] = Instance.new("Part")
		q:writeVar(1, nil, tuple.encode, string.rep(string.char(64 + i), 300), parts[i])
	end
	local sent = {}
	q:flush(function(pkt: buffer, insts: { any }?)
		sent[#sent + 1] = {
			size = buffer.len(pkt),
			calls = buffer.readu16(pkt, 0),
			insts = insts,
		}
	end, nil)
	assert(#sent == 3, `expected 3 split packets, got {#sent}`)
	assert(sent[1].size <= 900 and sent[1].calls == 2 and #sent[1].insts == 2, "packet 1 split & instances")
	assert(sent[2].size <= 900 and sent[2].calls == 2 and #sent[2].insts == 2, "packet 2 split & instances")
	assert(sent[3].size <= 900 and sent[3].calls == 1 and #sent[3].insts == 1, "packet 3 split & instances")
	assert(sent[3].insts[1] == parts[5], "packet 3 instance matches 5th part")
end

-- 5. Packet buffer reuse across equal-size frames and release after an idle frame
do
	local q = Queue.new(65535, 256, 4096)
	local u8Tuple = Compiler.compileTuple({ Data.NumberU8 }, Celer.Config)

	local pkts = {}
	local function send(pkt: buffer)
		pkts[#pkts + 1] = pkt
	end

	q:writeFixed(1, nil, 1, false, u8Tuple.encode, 10)
	q:flush(send, nil)
	q:writeFixed(1, nil, 1, false, u8Tuple.encode, 20)
	q:flush(send, nil)
	assert(pkts[1] == pkts[2], "equal-size consecutive frames reuse packet buffer")

	-- Grow beyond LargeBufferThreshold (4096)
	local strTuple = Compiler.compileTuple({ Data.String }, Celer.Config)
	q:writeVar(2, nil, strTuple.encode, string.rep("z", 6000))
	local flushed = q:flush(send, nil)
	assert(flushed and q.capacity > 4096 and q._reusablePacketSize > 4096, "large buffer retained right after active frame")

	-- Idle frames keep buffers warm for one frame and release after IdleReleaseFrames (2)
	local idle1 = q:flush(send, nil)
	assert(not idle1, "first idle flush returns false")
	assert(q.capacity > 4096 and q._reusablePacketSize > 4096, "large buffer kept warm across one idle frame")

	local idleFlushed = q:flush(send, nil)
	assert(not idleFlushed, "second idle flush returns false")
	assert(q.capacity == 256, "active buffer shrunk to initialCapacity after idle frames")
	assert(q._reusablePacket == nil and q._reusablePacketSize == 0, "reusable packet cleared after idle frames")
end

print("queue.spec: all queue tests passed")
