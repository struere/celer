--!native
--!optimize 2
-- Transactional growable packet queue with rollback, splitting, run-length event headers, and buffer reuse.

local Queue = {}
Queue.__index = Queue

local bufCreate = buffer.create
local bufCopy = buffer.copy
local tableMove = table.move
local writeu8 = buffer.writeu8
local writeu16 = buffer.writeu16
local stringFind = string.find

local MAX_CALLS_PER_PACKET = 65535
local MAX_RUN_COUNT = 255
-- The least a queue starts with, unless its packet limit is smaller.
local MIN_CAPACITY = 8

local function isOobError(err: any): boolean
	return type(err) == "string" and stringFind(err, "buffer access out of bounds", 1, true) ~= nil
end

-- Raised by the Instance codec when the packet's side list is full.
local function isInstanceLimitError(err: any): boolean
	return type(err) == "string" and stringFind(err, "Instance side list limit exceeded", 1, true) ~= nil
end

local function rollbackInstances(instances: { any }, savedCount: number)
	local currentCount = #instances
	if currentCount > savedCount then
		for i = currentCount, savedCount + 1, -1 do
			instances[i] = nil
		end
	end
end

local function closeRun(self: any)
	local rc = self._runCount
	if rc > 0 then
		writeu8(self.buf, self._runCountOff, rc)
		self._runEventId = 0
		self._runCount = 0
		self._runCountOff = 0
	end
end

-- Reading a value can run user code (for example a struct's __index).
-- Keep the open packet and its Instance list private until the attempt ends,
-- even if the encoder raises or needs another attempt in a larger buffer.
local function tryEncode(self: any, fn: (...any) -> ...any, ...: any): (boolean, any)
	self._encoding = true
	local ok, result = pcall(fn, ...)
	self._encoding = false
	return ok, result
end

local function checkWritable(self: any)
	if self._encoding then
		error("Celer: cannot write to the same queue while encoding a call")
	end
end

-- `onLargeGrowth` runs when the working buffer grows past the threshold, before
-- the call that needed it is written: that call may still raise, and its caller
-- must keep flushing until the buffer is released either way.
function Queue.new(
	maxPacketSize: number,
	initialCapacity: number?,
	largeBufferThreshold: number?,
	idleReleaseFrames: number?,
	onLargeGrowth: (() -> ())?
)
	-- The call count takes two bytes, even under a limit no call fits in.
	local initCap = math.max(2, math.min(math.max(initialCapacity or 256, MIN_CAPACITY), maxPacketSize))
	return setmetatable({
		buf = bufCreate(initCap),
		capacity = initCap,
		offset = 2,
		callCount = 0,
		instances = {},
		sealedPackets = {},
		maxPacketSize = maxPacketSize,
		initialCapacity = initCap,
		largeBufferThreshold = largeBufferThreshold or 4096,
		idleReleaseFrames = math.max(1, idleReleaseFrames or 2),
		onLargeGrowth = onLargeGrowth,
		_encoding = false,
		_idleFrames = 0,
		-- Idle long enough, with nothing to send or release when last flushed.
		-- Only a call can end that without clearing this, so a flush may pass
		-- over a settled queue with no calls.
		_settled = false,
		_reusablePacket = nil :: buffer?,
		_reusablePacketSize = 0,
		_runEventId = 0,
		_runCount = 0,
		_runCountOff = 0,
	}, Queue)
end

function Queue:grow(minCap: number)
	local newCap = self.capacity * 2
	if newCap < minCap then
		newCap = minCap
	end
	if newCap > self.maxPacketSize then
		newCap = self.maxPacketSize
	end
	if newCap <= self.capacity then
		return false
	end
	local newBuf = bufCreate(newCap)
	bufCopy(newBuf, 0, self.buf, 0, self.offset)
	self.buf = newBuf
	self.capacity = newCap
	if newCap > self.largeBufferThreshold then
		self._settled = false
		if self.onLargeGrowth ~= nil then
			local ok, reason = tryEncode(self, self.onLargeGrowth)
			if not ok then
				error(reason, 0)
			end
		end
	end
	return true
end

function Queue:sealCurrent()
	if self.callCount == 0 then
		return
	end
	local runCountOff = self._runCountOff
	closeRun(self)
	local size = self.offset
	writeu16(self.buf, 0, self.callCount)
	local pkt = bufCreate(size)
	bufCopy(pkt, 0, self.buf, 0, size)
	local insts: { any }? = nil
	if #self.instances > 0 then
		insts = self.instances
		self.instances = {}
	end
	local sealed = self.sealedPackets
	sealed[#sealed + 1] = {
		buf = pkt,
		instances = insts,
		callCount = self.callCount,
		-- closeRun wrote the run's count beside its event id. Only the
		-- position is needed to reopen it if the next write fails.
		runCountOff = runCountOff,
	}
	self.offset = 2
	self.callCount = 0
	self._settled = false
end

-- Reopens the last sealed packet as it was, so the next call can still join its
-- last run. Drops whatever the packet after it holds.
function Queue:undoLastSeal()
	local sealed = self.sealedPackets
	local count = #sealed
	if count == 0 then
		return
	end
	local entry = sealed[count]
	sealed[count] = nil
	local size = buffer.len(entry.buf)
	if self.capacity < size then
		self:grow(size)
	end
	bufCopy(self.buf, 0, entry.buf, 0, size)
	self.offset = size
	self.callCount = entry.callCount
	self.instances = entry.instances or {}
	local runCountOff = entry.runCountOff
	self._runCountOff = runCountOff
	self._runEventId = if runCountOff > 0 then buffer.readu8(entry.buf, runCountOff - 1) else 0
	self._runCount = if runCountOff > 0 then buffer.readu8(entry.buf, runCountOff) else 0
end

-- Answers a failed attempt to encode a call, so the next attempt differs from it:
-- grows the buffer, or seals the packet so the call starts a new one. Returns
-- whether a packet is now sealed for this call alone. When neither can help,
-- undoes that seal and raises. The caller has rolled the side list back.
local function makeRoom(self: any, ok: boolean, res: any, specSealed: boolean): boolean
	local instanceLimit = not ok and isInstanceLimitError(res)
	if not ok and not instanceLimit then
		if not isOobError(res) then
			if specSealed then
				self:undoLastSeal()
			end
			error(res, 0)
		elseif self.capacity < self.maxPacketSize and self:grow(self.capacity * 2) then
			return specSealed
		end
	end
	if self.callCount > 0 and not specSealed then
		self:sealCurrent()
		return true
	end
	if specSealed then
		self:undoLastSeal()
	end
	if instanceLimit then
		error(res, 0)
	end
	error("Celer: payload exceeds maximum packet size")
end

-- Changes no queue state: the call may still fail, and the open run must then go
-- on. Writing that run's count early is harmless, as closing it writes it again.
local function writeStartHeader(self: any, buf: buffer, off: number, isEvent: boolean, continuing: boolean, eventId: number, reqHeader: number?)
	if isEvent then
		if not continuing then
			if self._runCount > 0 then
				writeu8(buf, self._runCountOff, self._runCount)
			end
			writeu8(buf, off, eventId)
			writeu8(buf, off + 1, 1)
		end
	else
		writeu8(buf, off, eventId)
		writeu16(buf, off + 1, reqHeader :: number)
	end
end

local function beginVarRetry(
	self: any,
	isEvent: boolean,
	eventId: number,
	specSealed: boolean
): (boolean, number, number, boolean, number)
	if self.callCount >= MAX_CALLS_PER_PACKET then
		if specSealed then
			error("Celer: internal packet seal state error")
		end
		self:sealCurrent()
		specSealed = true
	end
	local continuing = isEvent and self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
	local headerBytes = if isEvent then (if continuing then 0 else 2) else 3
	local savedOffset = self.offset
	if savedOffset + headerBytes > self.maxPacketSize then
		if self.callCount > 0 and not specSealed then
			self:sealCurrent()
			specSealed = true
			continuing = false
			headerBytes = if isEvent then 2 else 3
			savedOffset = self.offset
		end
		if savedOffset + headerBytes > self.maxPacketSize then
			if specSealed then
				self:undoLastSeal()
			end
			error("Celer: payload exceeds maximum packet size")
		end
	end
	if savedOffset + headerBytes > self.capacity then
		self:grow(savedOffset + headerBytes)
	end
	local savedInstCount = #self.instances
	return specSealed, savedOffset, savedInstCount, continuing, headerBytes
end

local function commitRun(self: any, isEvent: boolean, continuing: boolean, eventId: number, savedOffset: number, endOffset: number)
	self.offset = endOffset
	self.callCount += 1
	if isEvent then
		if continuing then
			self._runCount += 1
		else
			self._runEventId = eventId
			self._runCount = 1
			self._runCountOff = savedOffset + 1
		end
	else
		closeRun(self)
	end
end

function Queue:writeVar(eventId: number, reqHeader: number?, encodeFn: (...any) -> number, ...: any)
	checkWritable(self)
	local isEvent = reqHeader == nil
	local specSealed = false
	if isEvent and self.callCount < MAX_CALLS_PER_PACKET then
		local offset = self.offset
		local continuing = self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
		local headerBytes = if continuing then 0 else 2
		if offset + headerBytes <= self.capacity then
			local buf = self.buf
			local instances = self.instances
			local savedCount = #instances
			if not continuing then
				if self._runCount > 0 then
					writeu8(buf, self._runCountOff, self._runCount)
				end
				writeu8(buf, offset, eventId)
				writeu8(buf, offset + 1, 1)
			end
			self._encoding = true
			local ok, result = pcall(encodeFn, buf, offset + headerBytes, instances, ...)
			self._encoding = false
			if ok and result <= self.maxPacketSize then
				commitRun(self, true, continuing, eventId, offset, result)
				return
			end
			rollbackInstances(instances, savedCount)
			specSealed = makeRoom(self, ok, result, false)
		end
	end

	while true do
		local nextSpec, savedOffset, savedInstCount, continuing, headerBytes =
			beginVarRetry(self, isEvent, eventId, specSealed)
		specSealed = nextSpec
		writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
		local ok, res = tryEncode(self, encodeFn, self.buf, savedOffset + headerBytes, self.instances, ...)
		if ok and res <= self.maxPacketSize then
			commitRun(self, isEvent, continuing, eventId, savedOffset, res)
			return
		end
		rollbackInstances(self.instances, savedInstCount)
		specSealed = makeRoom(self, ok, res, specSealed)
	end
end

-- 1-arg event fast path taking a codec's direct encode(buf, off, val, instances).
function Queue:writeVar1(
	eventId: number,
	encode1: (buffer, number, any, { any }) -> number,
	hasInstance: boolean,
	a1: any
)
	checkWritable(self)
	local specSealed = false
	if self.callCount < MAX_CALLS_PER_PACKET then
		local offset = self.offset
		local continuing = self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
		local headerBytes = if continuing then 0 else 2
		if offset + headerBytes <= self.capacity then
			local buf = self.buf
			local instances = self.instances
			local savedCount = if hasInstance then #instances else 0
			if not continuing then
				if self._runCount > 0 then
					writeu8(buf, self._runCountOff, self._runCount)
				end
				writeu8(buf, offset, eventId)
				writeu8(buf, offset + 1, 1)
			end
			self._encoding = true
			local ok, result = pcall(encode1, buf, offset + headerBytes, a1, instances)
			self._encoding = false
			if ok and result <= self.maxPacketSize then
				commitRun(self, true, continuing, eventId, offset, result)
				return
			end
			if hasInstance then
				rollbackInstances(instances, savedCount)
			end
			specSealed = makeRoom(self, ok, result, false)
		end
	end

	while true do
		local nextSpec, savedOffset, savedInstCount, continuing, headerBytes =
			beginVarRetry(self, true, eventId, specSealed)
		specSealed = nextSpec
		writeStartHeader(self, self.buf, savedOffset, true, continuing, eventId, nil)
		local ok, res = tryEncode(self, encode1, self.buf, savedOffset + headerBytes, a1, self.instances)
		if ok and res <= self.maxPacketSize then
			commitRun(self, true, continuing, eventId, savedOffset, res)
			return
		end
		if hasInstance then
			rollbackInstances(self.instances, savedInstCount)
		end
		specSealed = makeRoom(self, ok, res, specSealed)
	end
end

-- An optional protected writer returns pcall's result and never raises.
type TrySized = (buffer, number, any) -> (boolean, any)

-- One-argument path when the exact size is known before writing (no Instances).
function Queue:writeSized1(
	eventId: number,
	sizeFn: (any) -> (number?, boolean?, TrySized?),
	encode1: (buffer, number, any, { any }) -> number,
	a1: any
)
	checkWritable(self)
	local sz, plain, trySized = sizeFn(a1)
	if sz == nil then
		self:writeVar1(eventId, encode1, false, a1)
		return
	end
	if 4 + sz > self.maxPacketSize then
		error("Celer: payload exceeds maximum packet size")
	end

	local continuing = self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
	local headerBytes = if continuing then 0 else 2
	local callSize = headerBytes + sz
	local specSealed = false
	if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + callSize > self.maxPacketSize) then
		self:sealCurrent()
		specSealed = true
		continuing = false
		headerBytes = 2
		callSize = 2 + sz
	end

	local savedOffset = self.offset
	local needed = savedOffset + callSize
	if needed > self.capacity then
		self:grow(needed)
	end

	local buf = self.buf
	if not continuing then
		if self._runCount > 0 then
			writeu8(buf, self._runCountOff, self._runCount)
		end
		writeu8(buf, savedOffset, eventId)
		writeu8(buf, savedOffset + 1, 1)
	end

	-- Only flat primitive arrays without a metatable opt out of protection.
	if plain and not specSealed then
		local finish = encode1(buf, savedOffset + headerBytes, a1, self.instances)
		commitRun(self, true, continuing, eventId, savedOffset, finish)
		return
	end
	local ok, res
	if trySized then
		-- The codec already protects all user accesses and returns its status.
		self._encoding = true
		ok, res = trySized(buf, savedOffset + headerBytes, a1)
		self._encoding = false
	else
		ok, res = tryEncode(self, encode1, buf, savedOffset + headerBytes, a1, self.instances)
	end
	if not ok then
		if specSealed then
			self:undoLastSeal()
		end
		if isOobError(res) then
			self:writeVar1(eventId, encode1, false, a1)
			return
		end
		error(res, 0)
	end
	if res > self.maxPacketSize then
		if specSealed then
			self:undoLastSeal()
		end
		self:writeVar1(eventId, encode1, false, a1)
		return
	end
	commitRun(self, true, continuing, eventId, savedOffset, res)
end

-- The first attempt to encode a fixed-size call raised `err`. Rolls its
-- Instances back; a full side list gets one more try at the start of a new
-- packet. Commits that call, or undoes any seal made for it and raises.
local function failFixed(
	self: any,
	isEvent: boolean,
	eventId: number,
	reqHeader: number?,
	hasInstance: boolean,
	encodeFn: (...any) -> number,
	err: any,
	savedInstCount: number,
	specSealed: boolean,
	...: any
)
	if hasInstance then
		rollbackInstances(self.instances, savedInstCount)
	end
	if isInstanceLimitError(err) and self.callCount > 0 and not specSealed then
		-- Start a new packet with an empty side list and try once more. The
		-- buffer had room for the call after the others, so it has here.
		self:sealCurrent()
		specSealed = true
		local savedOffset = self.offset
		writeStartHeader(self, self.buf, savedOffset, isEvent, false, eventId, reqHeader)
		local ok, res = tryEncode(self, encodeFn, self.buf, savedOffset + (if isEvent then 2 else 3), self.instances, ...)
		if ok then
			commitRun(self, isEvent, false, eventId, savedOffset, res)
			return
		end
		-- A flush inside the retry may have sent the seal, leaving
		-- undoLastSeal with no earlier side list to restore.
		rollbackInstances(self.instances, 0)
		err = res
	end
	if specSealed then
		self:undoLastSeal()
	end
	error(err, 0)
end

-- Chosen once at registration. Takes any number of arguments, for events with
-- more than FIXED_ARITY_MAX; fewer have a writer with the arguments as parameters.
local function makeFixedWriter(scalar: boolean)
	return function(
		self: any,
		eventId: number,
		reqHeader: number?,
		fixedSize: number,
		hasInstance: boolean,
		encodeFn: (...any) -> number,
		...: any
	)
		checkWritable(self)
		local isEvent = reqHeader == nil
		local minHdr = if isEvent then 2 else 3
		if 2 + minHdr + fixedSize > self.maxPacketSize then
			error("Celer: payload exceeds maximum packet size")
		end
		local continuing = isEvent and self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
		local headerBytes = if isEvent then (if continuing then 0 else 2) else 3
		local callSize = headerBytes + fixedSize
		local specSealed = false
		if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + callSize > self.maxPacketSize) then
			self:sealCurrent()
			specSealed = true
			continuing = false
			headerBytes = minHdr
			callSize = minHdr + fixedSize
		end
		local savedOffset = self.offset
		local savedInstCount = if hasInstance then #self.instances else 0
		local needed = savedOffset + callSize
		if needed > self.capacity then
			self:grow(needed)
		end
		writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
		if scalar and not specSealed then
			local finish = encodeFn(self.buf, savedOffset + headerBytes, self.instances, ...)
			commitRun(self, isEvent, continuing, eventId, savedOffset, finish)
			return
		end
		local ok, res = tryEncode(self, encodeFn, self.buf, savedOffset + headerBytes, self.instances, ...)
		if not ok then
			return failFixed(self, isEvent, eventId, reqHeader, hasInstance, encodeFn, res, savedInstCount, specSealed, ...)
		end
		commitRun(self, isEvent, continuing, eventId, savedOffset, res)
	end
end

-- The same for zero to five arguments, without packing them into a vararg or
-- paying an extra helper call on the fast path; a failed call goes through failFixed.
local function makeFixedWriter0(scalar: boolean)
	return function(
		self: any,
		eventId: number,
		reqHeader: number?,
		fixedSize: number,
		hasInstance: boolean,
		encodeFn: (...any) -> number
	)
		checkWritable(self)
		local isEvent = reqHeader == nil
		local minHdr = if isEvent then 2 else 3
		if 2 + minHdr + fixedSize > self.maxPacketSize then
			error("Celer: payload exceeds maximum packet size")
		end
		local continuing = isEvent and self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
		local headerBytes = if isEvent then (if continuing then 0 else 2) else 3
		local callSize = headerBytes + fixedSize
		local specSealed = false
		if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + callSize > self.maxPacketSize) then
			self:sealCurrent()
			specSealed = true
			continuing = false
			headerBytes = minHdr
			callSize = minHdr + fixedSize
		end
		local savedOffset = self.offset
		local savedInstCount = if hasInstance then #self.instances else 0
		local needed = savedOffset + callSize
		if needed > self.capacity then
			self:grow(needed)
		end
		writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
		if scalar and not specSealed then
			local finish = encodeFn(self.buf, savedOffset + headerBytes, self.instances)
			commitRun(self, isEvent, continuing, eventId, savedOffset, finish)
			return
		end
		self._encoding = true
		local ok, res = pcall(encodeFn, self.buf, savedOffset + headerBytes, self.instances)
		self._encoding = false
		if not ok then
			return failFixed(self, isEvent, eventId, reqHeader, hasInstance, encodeFn, res, savedInstCount, specSealed)
		end
		commitRun(self, isEvent, continuing, eventId, savedOffset, res)
	end
end

local function makeFixedWriter1(scalar: boolean)
	return function(
		self: any,
		eventId: number,
		reqHeader: number?,
		fixedSize: number,
		hasInstance: boolean,
		encodeFn: (...any) -> number, a1: any
	)
		checkWritable(self)
		local isEvent = reqHeader == nil
		local minHdr = if isEvent then 2 else 3
		if 2 + minHdr + fixedSize > self.maxPacketSize then
			error("Celer: payload exceeds maximum packet size")
		end
		local continuing = isEvent and self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
		local headerBytes = if isEvent then (if continuing then 0 else 2) else 3
		local callSize = headerBytes + fixedSize
		local specSealed = false
		if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + callSize > self.maxPacketSize) then
			self:sealCurrent()
			specSealed = true
			continuing = false
			headerBytes = minHdr
			callSize = minHdr + fixedSize
		end
		local savedOffset = self.offset
		local savedInstCount = if hasInstance then #self.instances else 0
		local needed = savedOffset + callSize
		if needed > self.capacity then
			self:grow(needed)
		end
		writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
		if scalar and not specSealed then
			local finish = encodeFn(self.buf, savedOffset + headerBytes, self.instances, a1)
			commitRun(self, isEvent, continuing, eventId, savedOffset, finish)
			return
		end
		self._encoding = true
		local ok, res = pcall(encodeFn, self.buf, savedOffset + headerBytes, self.instances, a1)
		self._encoding = false
		if not ok then
			return failFixed(self, isEvent, eventId, reqHeader, hasInstance, encodeFn, res, savedInstCount, specSealed, a1)
		end
		commitRun(self, isEvent, continuing, eventId, savedOffset, res)
	end
end

local function makeFixedWriter2(scalar: boolean)
	return function(
		self: any,
		eventId: number,
		reqHeader: number?,
		fixedSize: number,
		hasInstance: boolean,
		encodeFn: (...any) -> number, a1: any, a2: any
	)
		checkWritable(self)
		local isEvent = reqHeader == nil
		local minHdr = if isEvent then 2 else 3
		if 2 + minHdr + fixedSize > self.maxPacketSize then
			error("Celer: payload exceeds maximum packet size")
		end
		local continuing = isEvent and self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
		local headerBytes = if isEvent then (if continuing then 0 else 2) else 3
		local callSize = headerBytes + fixedSize
		local specSealed = false
		if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + callSize > self.maxPacketSize) then
			self:sealCurrent()
			specSealed = true
			continuing = false
			headerBytes = minHdr
			callSize = minHdr + fixedSize
		end
		local savedOffset = self.offset
		local savedInstCount = if hasInstance then #self.instances else 0
		local needed = savedOffset + callSize
		if needed > self.capacity then
			self:grow(needed)
		end
		writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
		if scalar and not specSealed then
			local finish = encodeFn(self.buf, savedOffset + headerBytes, self.instances, a1, a2)
			commitRun(self, isEvent, continuing, eventId, savedOffset, finish)
			return
		end
		self._encoding = true
		local ok, res = pcall(encodeFn, self.buf, savedOffset + headerBytes, self.instances, a1, a2)
		self._encoding = false
		if not ok then
			return failFixed(self, isEvent, eventId, reqHeader, hasInstance, encodeFn, res, savedInstCount, specSealed, a1, a2)
		end
		commitRun(self, isEvent, continuing, eventId, savedOffset, res)
	end
end

local function makeFixedWriter3(scalar: boolean)
	return function(
		self: any,
		eventId: number,
		reqHeader: number?,
		fixedSize: number,
		hasInstance: boolean,
		encodeFn: (...any) -> number, a1: any, a2: any, a3: any
	)
		checkWritable(self)
		local isEvent = reqHeader == nil
		local minHdr = if isEvent then 2 else 3
		if 2 + minHdr + fixedSize > self.maxPacketSize then
			error("Celer: payload exceeds maximum packet size")
		end
		local continuing = isEvent and self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
		local headerBytes = if isEvent then (if continuing then 0 else 2) else 3
		local callSize = headerBytes + fixedSize
		local specSealed = false
		if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + callSize > self.maxPacketSize) then
			self:sealCurrent()
			specSealed = true
			continuing = false
			headerBytes = minHdr
			callSize = minHdr + fixedSize
		end
		local savedOffset = self.offset
		local savedInstCount = if hasInstance then #self.instances else 0
		local needed = savedOffset + callSize
		if needed > self.capacity then
			self:grow(needed)
		end
		writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
		if scalar and not specSealed then
			local finish = encodeFn(self.buf, savedOffset + headerBytes, self.instances, a1, a2, a3)
			commitRun(self, isEvent, continuing, eventId, savedOffset, finish)
			return
		end
		self._encoding = true
		local ok, res = pcall(encodeFn, self.buf, savedOffset + headerBytes, self.instances, a1, a2, a3)
		self._encoding = false
		if not ok then
			return failFixed(self, isEvent, eventId, reqHeader, hasInstance, encodeFn, res, savedInstCount, specSealed, a1, a2, a3)
		end
		commitRun(self, isEvent, continuing, eventId, savedOffset, res)
	end
end

local function makeFixedWriter4(scalar: boolean)
	return function(
		self: any,
		eventId: number,
		reqHeader: number?,
		fixedSize: number,
		hasInstance: boolean,
		encodeFn: (...any) -> number, a1: any, a2: any, a3: any, a4: any
	)
		checkWritable(self)
		local isEvent = reqHeader == nil
		local minHdr = if isEvent then 2 else 3
		if 2 + minHdr + fixedSize > self.maxPacketSize then
			error("Celer: payload exceeds maximum packet size")
		end
		local continuing = isEvent and self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
		local headerBytes = if isEvent then (if continuing then 0 else 2) else 3
		local callSize = headerBytes + fixedSize
		local specSealed = false
		if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + callSize > self.maxPacketSize) then
			self:sealCurrent()
			specSealed = true
			continuing = false
			headerBytes = minHdr
			callSize = minHdr + fixedSize
		end
		local savedOffset = self.offset
		local savedInstCount = if hasInstance then #self.instances else 0
		local needed = savedOffset + callSize
		if needed > self.capacity then
			self:grow(needed)
		end
		writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
		if scalar and not specSealed then
			local finish = encodeFn(self.buf, savedOffset + headerBytes, self.instances, a1, a2, a3, a4)
			commitRun(self, isEvent, continuing, eventId, savedOffset, finish)
			return
		end
		self._encoding = true
		local ok, res = pcall(encodeFn, self.buf, savedOffset + headerBytes, self.instances, a1, a2, a3, a4)
		self._encoding = false
		if not ok then
			return failFixed(self, isEvent, eventId, reqHeader, hasInstance, encodeFn, res, savedInstCount, specSealed, a1, a2, a3, a4)
		end
		commitRun(self, isEvent, continuing, eventId, savedOffset, res)
	end
end

local function makeFixedWriter5(scalar: boolean)
	return function(
		self: any,
		eventId: number,
		reqHeader: number?,
		fixedSize: number,
		hasInstance: boolean,
		encodeFn: (...any) -> number, a1: any, a2: any, a3: any, a4: any, a5: any
	)
		checkWritable(self)
		local isEvent = reqHeader == nil
		local minHdr = if isEvent then 2 else 3
		if 2 + minHdr + fixedSize > self.maxPacketSize then
			error("Celer: payload exceeds maximum packet size")
		end
		local continuing = isEvent and self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
		local headerBytes = if isEvent then (if continuing then 0 else 2) else 3
		local callSize = headerBytes + fixedSize
		local specSealed = false
		if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + callSize > self.maxPacketSize) then
			self:sealCurrent()
			specSealed = true
			continuing = false
			headerBytes = minHdr
			callSize = minHdr + fixedSize
		end
		local savedOffset = self.offset
		local savedInstCount = if hasInstance then #self.instances else 0
		local needed = savedOffset + callSize
		if needed > self.capacity then
			self:grow(needed)
		end
		writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
		if scalar and not specSealed then
			local finish = encodeFn(self.buf, savedOffset + headerBytes, self.instances, a1, a2, a3, a4, a5)
			commitRun(self, isEvent, continuing, eventId, savedOffset, finish)
			return
		end
		self._encoding = true
		local ok, res = pcall(encodeFn, self.buf, savedOffset + headerBytes, self.instances, a1, a2, a3, a4, a5)
		self._encoding = false
		if not ok then
			return failFixed(self, isEvent, eventId, reqHeader, hasInstance, encodeFn, res, savedInstCount, specSealed, a1, a2, a3, a4, a5)
		end
		commitRun(self, isEvent, continuing, eventId, savedOffset, res)
	end
end

Queue.writeFixed = makeFixedWriter(false)
local writeScalar = makeFixedWriter(true)

local FIXED_ARITY_MAX = 5
local fixedWriters = {
	[false] = {
		[0] = makeFixedWriter0(false),
		makeFixedWriter1(false),
		makeFixedWriter2(false),
		makeFixedWriter3(false),
		makeFixedWriter4(false),
		makeFixedWriter5(false),
	},
	[true] = {
		[0] = makeFixedWriter0(true),
		makeFixedWriter1(true),
		makeFixedWriter2(true),
		makeFixedWriter3(true),
		makeFixedWriter4(true),
		makeFixedWriter5(true),
	},
}

local SCALAR = { u8 = true, u16 = true, u32 = true, i8 = true, i16 = true, i32 = true, f32 = true, f64 = true, bool = true }

-- The writer for a call of a fixed size. A tuple of up to FIXED_ARITY_MAX
-- arguments gets one that takes exactly that many; its caller passes them
-- directly, and any more it is given are ignored, as its encoder would.
function Queue.fixedWriter(tuple: any)
	local scalar = true
	for _, codec in tuple.codecs do
		if not SCALAR[codec.primKind] then
			scalar = false
			break
		end
	end
	local argCount = tuple.argCount
	if argCount <= FIXED_ARITY_MAX then
		return fixedWriters[scalar][argCount]
	end
	return if scalar then writeScalar else Queue.writeFixed
end

-- Appends an event call that another queue with the same packet limit has just
-- encoded: `len` argument bytes at `srcOff` of `srcBuf`, and the `instCount`
-- Instances after the first `srcBase` of `srcInsts`. The bytes hold side-list
-- indices, so a call with Instances can only be reused where it gets the same
-- ones. Otherwise this does nothing and returns false, and the caller encodes
-- the call into this queue. The source may be this queue's own last call.
function Queue:appendCopy(
	eventId: number,
	srcBuf: buffer,
	srcOff: number,
	len: number,
	srcInsts: { any },
	srcBase: number,
	instCount: number
): boolean
	checkWritable(self)
	local continuing = self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
	local headerBytes = if continuing then 0 else 2
	local mustSeal = self.callCount >= MAX_CALLS_PER_PACKET
		or (self.callCount > 0 and self.offset + headerBytes + len > self.maxPacketSize)
	if instCount > 0 and (if mustSeal then 0 else #self.instances) ~= srcBase then
		return false
	end
	if mustSeal then
		self:sealCurrent()
		continuing = false
		headerBytes = 2
	end
	local savedOffset = self.offset
	local needed = savedOffset + headerBytes + len
	if needed > self.capacity then
		self:grow(needed)
	end
	local buf = self.buf
	if not continuing then
		if self._runCount > 0 then
			writeu8(buf, self._runCountOff, self._runCount)
		end
		writeu8(buf, savedOffset, eventId)
		writeu8(buf, savedOffset + 1, 1)
	end
	if len > 0 then
		bufCopy(buf, savedOffset + headerBytes, srcBuf, srcOff, len)
	end
	if instCount > 0 then
		tableMove(srcInsts, srcBase + 1, srcBase + instCount, srcBase + 1, self.instances)
	end
	commitRun(self, true, continuing, eventId, savedOffset, needed)
	return true
end

-- Whether a working buffer or packet is still to be released by idle flushes.
function Queue:holdsExcess(): boolean
	local threshold = self.largeBufferThreshold
	return (self.capacity > threshold and self.capacity > self.initialCapacity) or self._reusablePacketSize > threshold
end

-- Only the transport call is recoverable here. A rejected packet is consumed
-- once, like a successful send. Keep the first error (even nil or false) until
-- the rest of the queues have drained.
type SendFailure = { reason: any }

-- Use a single protected call for a batch of sealed packets. Clearing each
-- entry before delivery also marks how far we got if the transport raises.
local function sendSealed(sendFn: (...any) -> (), target: any, sealed: { any }, first: number, last: number)
	if target ~= nil then
		for i = first, last do
			local entry = sealed[i]
			sealed[i] = nil
			sendFn(target, entry.buf, entry.instances)
		end
	else
		for i = first, last do
			local entry = sealed[i]
			sealed[i] = nil
			sendFn(entry.buf, entry.instances)
		end
	end
end

function Queue:tryFlush(sendFn: (...any) -> (), target: any): (boolean, SendFailure?)
	local sealed = self.sealedPackets
	local sealedCount = #sealed
	-- A nested flush can drain sealed packets, but must neither send nor
	-- shrink the working buffer while an encoder still holds it.
	if self._encoding and sealedCount == 0 then
		return false, nil
	end
	if self.callCount == 0 and sealedCount == 0 then
		self._idleFrames += 1
		if self._idleFrames >= self.idleReleaseFrames then
			-- Release oversized buffers after idle frames. The initial capacity may
			-- itself be over the threshold, so replace only a buffer that grew.
			local resetCap = self.initialCapacity
			if self.capacity > self.largeBufferThreshold and self.capacity > resetCap then
				self.buf = bufCreate(resetCap)
				self.capacity = resetCap
			end
			if self._reusablePacketSize > self.largeBufferThreshold then
				self._reusablePacket = nil
				self._reusablePacketSize = 0
			end
			self._settled = true
		end
		return false, nil
	end
	self._idleFrames = 0
	self._settled = false

	local failure: SendFailure? = nil
	if sealedCount > 0 then
		self.sealedPackets = {}
		local first = 1
		while first <= sealedCount do
			local ok, reason = pcall(sendSealed, sendFn, target, sealed, first, sealedCount)
			if ok then
				break
			end
			failure = failure or { reason = reason }
			repeat
				first += 1
			until first > sealedCount or sealed[first] ~= nil
		end
	end

	if self.callCount > 0 and not self._encoding and #self.sealedPackets == 0 then
		closeRun(self)
		local size = self.offset
		writeu16(self.buf, 0, self.callCount)
		local pkt = self._reusablePacket
		if pkt == nil or self._reusablePacketSize ~= size then
			pkt = bufCreate(size)
			self._reusablePacket = pkt
			self._reusablePacketSize = size
			-- A flush made by the sends above may have settled the queue.
			self._settled = false
		end
		bufCopy(pkt, 0, self.buf, 0, size)
		local insts: { any }? = nil
		if #self.instances > 0 then
			insts = self.instances
			self.instances = {}
		end
		self.offset = 2
		self.callCount = 0
		local ok, reason
		if target ~= nil then
			ok, reason = pcall(sendFn, target, pkt, insts)
		else
			ok, reason = pcall(sendFn, pkt, insts)
		end
		if not ok and not failure then
			failure = { reason = reason }
		end
	end

	return true, failure
end

function Queue:flush(sendFn: (...any) -> (), target: any): boolean
	local sent, failure = self:tryFlush(sendFn, target)
	if failure then
		error(failure.reason, 0)
	end
	return sent
end

return Queue
