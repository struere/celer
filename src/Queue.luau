--!native
--!optimize 2
-- Transactional growable packet queue with rollback, splitting, and buffer reuse.

local Queue = {}
Queue.__index = Queue

local bufCreate = buffer.create
local bufCopy = buffer.copy
local writeu8 = buffer.writeu8
local writeu16 = buffer.writeu16
local stringFind = string.find

local MAX_CALLS_PER_PACKET = 65535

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
end

local function writeHeader(buf: buffer, off: number, eventId: number, reqHeader: number?): number
	writeu8(buf, off, eventId)
	if reqHeader ~= nil then
		writeu16(buf, off + 1, reqHeader)
		return 3
	end
	return 1
end

local function beginVarRetry(self: any, headerBytes: number, specSealed: boolean): (boolean, number, number)
	if self.callCount >= MAX_CALLS_PER_PACKET then
		if specSealed then
			error("Celer: internal packet seal state error")
		end
		self:sealCurrent()
		specSealed = true
	end
	local savedOffset = self.offset
	local savedInstCount = #self.instances
	if savedOffset + headerBytes > self.maxPacketSize then
		if self.callCount > 0 and not specSealed then
			self:sealCurrent()
			specSealed = true
			savedOffset = self.offset
			savedInstCount = #self.instances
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
	return specSealed, savedOffset, savedInstCount
end

function Queue:writeVar(eventId: number, reqHeader: number?, encodeFn: (...any) -> number, ...: any)
	-- The usual call: no request header, room for the event id, and the encode
	-- fits. Anything else (growth, a split, a bad value) is rolled back and goes
	-- round the general loop below.
	local offset = self.offset
	if reqHeader == nil and offset < self.capacity and self.callCount < MAX_CALLS_PER_PACKET then
		local instances = self.instances
		local savedCount = #instances
		writeu8(self.buf, offset, eventId)
		local ok, result = pcall(encodeFn, self.buf, offset + 1, instances, ...)
		if ok and result <= self.maxPacketSize then
			self.offset = result
			self.callCount += 1
			return
		end
		rollbackInstances(instances, savedCount)
	end

	local headerBytes = if reqHeader ~= nil then 3 else 1
	local specSealed = false
	while true do
		local nextSpec, savedOffset, savedInstCount = beginVarRetry(self, headerBytes, specSealed)
		specSealed = nextSpec
		writeHeader(self.buf, savedOffset, eventId, reqHeader)
		local ok, res = pcall(encodeFn, self.buf, savedOffset + headerBytes, self.instances, ...)
		if ok then
			if res <= self.maxPacketSize then
				self.offset = res
				self.callCount += 1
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

function Queue:writeFixed(
	eventId: number,
	reqHeader: number?,
	fixedSize: number,
	hasInstance: boolean,
	encodeFn: (...any) -> number,
	...: any
)
	local headerBytes = if reqHeader ~= nil then 3 else 1
	local callSize = headerBytes + fixedSize
	if 2 + callSize > self.maxPacketSize then
		error("Celer: payload exceeds maximum packet size")
	end

	local specSealed = false
	if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + callSize > self.maxPacketSize) then
		self:sealCurrent()
		specSealed = true
	end

	local savedOffset = self.offset
	local savedInstCount = #self.instances
	local needed = savedOffset + callSize
	if needed > self.capacity then
		self:grow(needed)
	end

	writeHeader(self.buf, savedOffset, eventId, reqHeader)
	if not specSealed and not hasInstance then
		-- Zero-pcall fast path when we did not seal and schema cannot mutate instances.
		local newOff = encodeFn(self.buf, savedOffset + headerBytes, self.instances, ...)
		self.offset = newOff
		self.callCount += 1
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
	self.offset = res
	self.callCount += 1
end

-- Appends a pre-encoded call slice `[srcOff .. srcOff + len - 1]` (already containing event header) without Instances.
function Queue:appendRaw(srcBuf: buffer, srcOff: number, len: number)
	if 2 + len > self.maxPacketSize then
		error("Celer: payload exceeds maximum packet size")
	end
	if self.callCount >= MAX_CALLS_PER_PACKET or (self.callCount > 0 and self.offset + len > self.maxPacketSize) then
		self:sealCurrent()
	end
	local needed = self.offset + len
	if needed > self.capacity then
		self:grow(needed)
	end
	bufCopy(self.buf, self.offset, srcBuf, srcOff, len)
	self.offset = needed
	self.callCount += 1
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
