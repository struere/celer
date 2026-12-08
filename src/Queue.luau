--!native
--!optimize 2
-- Transactional growable packet queue with rollback, splitting, run-length event headers, and buffer reuse.

local Queue = {}
Queue.__index = Queue

local bufCreate = buffer.create
local bufCopy = buffer.copy
local writeu8 = buffer.writeu8
local writeu16 = buffer.writeu16
local stringFind = string.find

local MAX_CALLS_PER_PACKET = 65535
local MAX_RUN_COUNT = 255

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

function Queue.new(maxPacketSize: number, initialCapacity: number?, largeBufferThreshold: number?, idleReleaseFrames: number?)
	local initCap = math.min(initialCapacity or 256, maxPacketSize)
	if initCap < 8 then
		initCap = math.max(2, maxPacketSize)
	end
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
		_idleFrames = 0,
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
	return true
end

function Queue:sealCurrent()
	if self.callCount == 0 then
		return
	end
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
		size = size,
		callCount = self.callCount,
	}
	self.offset = 2
	self.callCount = 0
end

function Queue:undoLastSeal()
	local sealed = self.sealedPackets
	local count = #sealed
	if count == 0 then
		return
	end
	local entry = sealed[count]
	sealed[count] = nil
	if self.capacity < entry.size then
		self:grow(entry.size)
	end
	bufCopy(self.buf, 0, entry.buf, 0, entry.size)
	self.offset = entry.size
	self.callCount = entry.callCount
	self.instances = entry.instances or {}
	self._runEventId = 0
	self._runCount = 0
	self._runCountOff = 0
end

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
		closeRun(self)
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
	end
end

function Queue:writeVar(eventId: number, reqHeader: number?, encodeFn: (...any) -> number, ...: any)
	local isEvent = reqHeader == nil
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
			local ok, result = pcall(encodeFn, buf, offset + headerBytes, instances, ...)
			if ok and result <= self.maxPacketSize then
				commitRun(self, true, continuing, eventId, offset, result)
				return
			end
			rollbackInstances(instances, savedCount)
		end
	end

	local specSealed = false
	while true do
		local nextSpec, savedOffset, savedInstCount, continuing, headerBytes =
			beginVarRetry(self, isEvent, eventId, specSealed)
		specSealed = nextSpec
		writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
		local ok, res = pcall(encodeFn, self.buf, savedOffset + headerBytes, self.instances, ...)
		if ok then
			if res <= self.maxPacketSize then
				commitRun(self, isEvent, continuing, eventId, savedOffset, res)
				return
			end
			rollbackInstances(self.instances, savedInstCount)
			if self.callCount > 0 and not specSealed then
				self:sealCurrent()
				specSealed = true
			else
				if specSealed then
					self:undoLastSeal()
				end
				error("Celer: payload exceeds maximum packet size")
			end
		else
			rollbackInstances(self.instances, savedInstCount)
			if isOobError(res) then
				if self.capacity < self.maxPacketSize and self:grow(self.capacity * 2) then
					-- Retry with expanded capacity.
				elseif self.callCount > 0 and not specSealed then
					self:sealCurrent()
					specSealed = true
				else
					if specSealed then
						self:undoLastSeal()
					end
					error("Celer: payload exceeds maximum packet size")
				end
			elseif isInstanceLimitError(res) and self.callCount > 0 and not specSealed then
				self:sealCurrent()
				specSealed = true
			else
				if specSealed then
					self:undoLastSeal()
				end
				error(res, 0)
			end
		end
	end
end

-- 1-arg event fast path taking a codec's direct encode(buf, off, val, instances).
function Queue:writeVar1(
	eventId: number,
	encode1: (buffer, number, any, { any }) -> number,
	hasInstance: boolean,
	a1: any
)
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
			local ok, result = pcall(encode1, buf, offset + headerBytes, a1, instances)
			if ok and result <= self.maxPacketSize then
				commitRun(self, true, continuing, eventId, offset, result)
				return
			end
			if hasInstance then
				rollbackInstances(instances, savedCount)
			end
		end
	end

	local specSealed = false
	while true do
		local nextSpec, savedOffset, savedInstCount, continuing, headerBytes =
			beginVarRetry(self, true, eventId, specSealed)
		specSealed = nextSpec
		writeStartHeader(self, self.buf, savedOffset, true, continuing, eventId, nil)
		local ok, res = pcall(encode1, self.buf, savedOffset + headerBytes, a1, self.instances)
		if ok then
			if res <= self.maxPacketSize then
				commitRun(self, true, continuing, eventId, savedOffset, res)
				return
			end
			if hasInstance then
				rollbackInstances(self.instances, savedInstCount)
			end
			if self.callCount > 0 and not specSealed then
				self:sealCurrent()
				specSealed = true
			else
				if specSealed then
					self:undoLastSeal()
				end
				error("Celer: payload exceeds maximum packet size")
			end
		else
			if hasInstance then
				rollbackInstances(self.instances, savedInstCount)
			end
			if isOobError(res) then
				if self.capacity < self.maxPacketSize and self:grow(self.capacity * 2) then
					-- Retry with expanded capacity.
				elseif self.callCount > 0 and not specSealed then
					self:sealCurrent()
					specSealed = true
				else
					if specSealed then
						self:undoLastSeal()
					end
					error("Celer: payload exceeds maximum packet size")
				end
			elseif isInstanceLimitError(res) and self.callCount > 0 and not specSealed then
				self:sealCurrent()
				specSealed = true
			else
				if specSealed then
					self:undoLastSeal()
				end
				error(res, 0)
			end
		end
	end
end

-- Zero-pcall 1-arg path when the exact encoded byte size can be computed up front (no Instances).
function Queue:writeSized1(
	eventId: number,
	sizeFn: (any) -> number?,
	encode1: (buffer, number, any, { any }) -> number,
	a1: any
)
	local sz = sizeFn(a1)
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

	if not specSealed then
		self.offset = encode1(buf, savedOffset + headerBytes, a1, self.instances)
		self.callCount += 1
		if continuing then
			self._runCount += 1
		else
			self._runEventId = eventId
			self._runCount = 1
			self._runCountOff = savedOffset + 1
		end
		return
	end

	local ok, res = pcall(encode1, buf, savedOffset + headerBytes, a1, self.instances)
	if not ok then
		self:undoLastSeal()
		error(res, 0)
	end
	commitRun(self, true, continuing, eventId, savedOffset, res)
end

function Queue:writeFixed(
	eventId: number,
	reqHeader: number?,
	fixedSize: number,
	hasInstance: boolean,
	encodeFn: (...any) -> number,
	...: any
)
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
	local savedInstCount = #self.instances
	local needed = savedOffset + callSize
	if needed > self.capacity then
		self:grow(needed)
	end

	writeStartHeader(self, self.buf, savedOffset, isEvent, continuing, eventId, reqHeader)
	if not specSealed and not hasInstance then
		-- Zero-pcall fast path when we did not seal and schema cannot mutate instances.
		local newOff = encodeFn(self.buf, savedOffset + headerBytes, self.instances, ...)
		commitRun(self, isEvent, continuing, eventId, savedOffset, newOff)
		return
	end

	local ok, res = pcall(encodeFn, self.buf, savedOffset + headerBytes, self.instances, ...)
	if not ok then
		rollbackInstances(self.instances, savedInstCount)
		if isInstanceLimitError(res) and self.callCount > 0 and not specSealed then
			-- Start a new packet with an empty side list and try once more.
			self:sealCurrent()
			self:writeFixed(eventId, reqHeader, fixedSize, hasInstance, encodeFn, ...)
			return
		end
		if specSealed then
			self:undoLastSeal()
		end
		error(res, 0)
	end
	commitRun(self, isEvent, continuing, eventId, savedOffset, res)
end

-- Appends a pre-encoded event argument slice `[srcOff .. srcOff + len - 1]` (without event header) and no Instances.
function Queue:appendRaw(eventId: number, srcBuf: buffer, srcOff: number, len: number)
	if 4 + len > self.maxPacketSize then
		error("Celer: payload exceeds maximum packet size")
	end
	local continuing = self._runEventId == eventId and self._runCount < MAX_RUN_COUNT
	local headerBytes = if continuing then 0 else 2
	if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + headerBytes + len > self.maxPacketSize) then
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
	commitRun(self, true, continuing, eventId, savedOffset, needed)
end

function Queue:flush(sendFn: (...any) -> (), target: any): boolean
	local sealed = self.sealedPackets
	local sealedCount = #sealed
	if self.callCount == 0 and sealedCount == 0 then
		self._idleFrames += 1
		if self._idleFrames >= self.idleReleaseFrames then
			-- Release oversized buffers after idle frames.
			if self.capacity > self.largeBufferThreshold then
				local resetCap = self.initialCapacity
				self.buf = bufCreate(resetCap)
				self.capacity = resetCap
			end
			if self._reusablePacketSize > self.largeBufferThreshold then
				self._reusablePacket = nil
				self._reusablePacketSize = 0
			end
		end
		return false
	end
	self._idleFrames = 0

	if sealedCount > 0 then
		for i = 1, sealedCount do
			local entry = sealed[i]
			sealed[i] = nil
			if target ~= nil then
				sendFn(target, entry.buf, entry.instances)
			else
				sendFn(entry.buf, entry.instances)
			end
		end
	end

	if self.callCount > 0 then
		closeRun(self)
		local size = self.offset
		writeu16(self.buf, 0, self.callCount)
		local pkt = self._reusablePacket
		if pkt == nil or self._reusablePacketSize ~= size then
			pkt = bufCreate(size)
			self._reusablePacket = pkt
			self._reusablePacketSize = size
		end
		bufCopy(pkt, 0, self.buf, 0, size)
		local insts: { any }? = nil
		if #self.instances > 0 then
			insts = self.instances
			self.instances = {}
		end
		self.offset = 2
		self.callCount = 0
		if target ~= nil then
			sendFn(target, pkt, insts)
		else
			sendFn(pkt, insts)
		end
	end

	return true
end

return Queue