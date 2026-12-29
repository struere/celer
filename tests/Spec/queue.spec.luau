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

-- 6. writeSized1 exact-size fast path, OOB grow, sealing, and bad-value rollback
do
	local q = Queue.new(100, 16, 4096, 2)
	local function sz(v: any): number?
		if type(v) == "string" then
			return 1 + #v
		end
		return nil
	end
	local function enc(buf: buffer, off: number, v: any): number
		if type(v) ~= "string" then
			error("expected string")
		end
		local n = #v
		buffer.writeu8(buf, off, n)
		buffer.writestring(buf, off + 1, v, n)
		return off + 1 + n
	end
	q:writeSized1(3, sz, enc, "hello")
	q:writeSized1(3, sz, enc, string.rep("a", 50))
	assert(q.callCount == 2 and q._runCount == 2 and q._runEventId == 3, "writeSized1 grows and batches runs")

	-- Third call overflows 100B packet -> seals previous 2 calls cleanly
	q:writeSized1(3, sz, enc, string.rep("b", 50))
	assert(#q.sealedPackets == 1 and q.callCount == 1 and q._runCount == 1, "writeSized1 seals full packet")

	-- Oversized call checked before sealing
	local okBig = pcall(function()
		q:writeSized1(3, sz, enc, string.rep("c", 97))
	end)
	assert(not okBig and #q.sealedPackets == 1 and q.callCount == 1, "oversized writeSized1 fails cleanly without corrupting queue")

	-- Non-string falls back to writeVar1 and raises exact error without corrupting queue
	local okBad, errBad = pcall(function()
		q:writeSized1(3, sz, enc, 123 :: any)
	end)
	assert(not okBad and string.find(tostring(errBad), "expected string") ~= nil and q.callCount == 1, "writeSized1 fallback raises and preserves state")
end

-- 7. Starting capacity: what was asked for, at least 8 bytes, never over the packet limit,
-- and always room for the two-byte call count.
do
	local cases: { { number } } = {
		-- packet limit, initial capacity, expected
		{ 65536, 1, 8 },
		{ 65536, 2, 8 },
		{ 65536, 4, 8 },
		{ 65536, 7, 8 },
		{ 65536, 8, 8 },
		{ 65536, 9, 9 },
		{ 65536, 16, 16 },
		{ 65536, 65536, 65536 },
		{ 900, 7, 8 },
		{ 900, 8, 8 },
		{ 900, 8192, 900 },
		{ 9, 7, 8 },
		{ 9, 256, 9 },
		{ 8, 7, 8 },
		{ 8, 256, 8 },
		{ 7, 1, 7 },
		{ 7, 7, 7 },
		{ 7, 256, 7 },
		{ 4, 1, 4 },
		{ 4, 256, 4 },
		{ 2, 1, 2 },
		{ 2, 256, 2 },
		{ 1, 1, 2 },
		{ 1, 256, 2 },
	}
	local wrong = {}
	for _, case in cases do
		local limit, initial, want = case[1], case[2], case[3]
		local q = Queue.new(limit, initial, 4096)
		if q.capacity ~= want or q.initialCapacity ~= want or buffer.len(q.buf) ~= want then
			wrong[#wrong + 1] = `limit {limit}, initial {initial}: expected {want}, got {q.capacity}`
		end
	end
	assert(#wrong == 0, `starting capacity:\n  {table.concat(wrong, "\n  ")}`)
	assert(Queue.new(65536).capacity == 256, "default starting capacity")
	assert(Queue.new(100).capacity == 100, "default starting capacity under a smaller limit")
end

-- A call that writes to its own queue while it is being encoded is refused, and
-- the outer call still arrives.
do
	local q = Queue.new(4096, 64, 4096)
	local tuple = Compiler.compileTuple({ Data.NumberU8 }, Celer.Config)
	local refused = 0
	q:writeVar(1, nil, function(...)
		local ok, problem = pcall(q.writeVar, q, 2, nil, tuple.encode, 5)
		assert(not ok and string.find(tostring(problem), "while encoding a call", 1, true), tostring(problem))
		refused += 1
		return tuple.encode(...)
	end, 7)
	assert(refused == 1 and q.callCount == 1, "nested write reached the queue")
end

print("queue.spec: all queue tests passed")
