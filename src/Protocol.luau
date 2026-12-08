--!native
--!optimize 2
-- Event/function registration, remotes, queueing, dispatch, rate limits, and early-call holding.

local Config = require(script.Parent.Config)
local Schema = require(script.Parent.Schema)
local Compiler = require(script.Parent.Compiler)
local Signal = require(script.Parent.Signal)
local Queue = require(script.Parent.Queue)
local Invokes = require(script.Parent.Invokes)

local Protocol = {}

local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local readu16 = buffer.readu16
local readstring = buffer.readstring
local bufCreate = buffer.create
local bufLen = buffer.len

local errorHandler = Signal._errorHandler
local warnFn = Signal._warnFn

local clock = os.clock
local taskDefer = if type(task) == "table" and type(task.defer) == "function" then task.defer else nil
local taskDelay = if type(task) == "table" and type(task.delay) == "function" then task.delay else nil
local taskCancel = if type(task) == "table" and type(task.cancel) == "function" then task.cancel else nil

local ensureHeartbeat: (runtime: any) -> ()

local function escapeAttrName(name: string): string
	return (string.gsub(name, "[^%w]", function(ch: string): string
		return string.format("_%02X", string.byte(ch))
	end))
end

local function isPlayerRemoved(runtime: any, player: any): boolean
	if runtime._removedPlayers[player] then
		return true
	end
	if typeof(player) == "Instance" and player.Parent == nil then
		return true
	end
	return false
end

local function getPlayerQueues(runtime: any, player: any): { reliable: any, unreliable: any }
	local map = runtime._playerQueues
	local entry = map[player]
	if entry == nil then
		entry = {
			reliable = Queue.new(
				Config.MaxPacketSize,
				Config.InitialQueueCapacity,
				Config.LargeBufferThreshold,
				Config.IdleReleaseFrames
			),
			unreliable = Queue.new(
				Config.MaxUnreliablePacketSize,
				math.min(Config.InitialQueueCapacity, Config.MaxUnreliablePacketSize),
				Config.LargeBufferThreshold,
				Config.IdleReleaseFrames
			),
		}
		map[player] = entry
	end
	return entry
end

local function getTargetQueue(runtime: any, player: any, isUnreliable: boolean): any
	local q = if runtime.isServer
		then (if isUnreliable then getPlayerQueues(runtime, player).unreliable else getPlayerQueues(runtime, player).reliable)
		else (if isUnreliable then runtime._clientUnreliable else runtime._clientReliable)
	q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
	return q
end

local function checkRateLimit(ev: any, player: any): boolean
	local maxCalls = ev._rateMax
	if maxCalls == nil then
		return true
	end
	local now = clock()
	local buckets = ev._rateBuckets
	local entry = buckets[player]
	if entry == nil or (now - entry.start) >= ev._rateWindow then
		buckets[player] = { start = now, count = 1 }
		return maxCalls >= 1
	end
	if entry.count >= maxCalls then
		return false
	end
	entry.count += 1
	return true
end

local function encodeBroadcast(runtime: any, isUnreliable: boolean, encodeFn: (...any) -> number, ...: any): (buffer, number)
	local maxSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
	local bBuf = runtime._broadcastBuf
	local bCap = runtime._broadcastCap
	local bInsts = runtime._broadcastInsts
	while true do
		local ok, res = pcall(encodeFn, bBuf, 0, bInsts, ...)
		if ok then
			if res + 4 > maxSize then
				error("Celer: payload exceeds maximum packet size")
			end
			return bBuf, res
		end
		if type(res) == "string" and string.find(res, "buffer access out of bounds", 1, true) ~= nil then
			if bCap >= maxSize then
				error("Celer: payload exceeds maximum packet size")
			end
			local newCap = math.min(bCap * 2, maxSize)
			bBuf = bufCreate(newCap)
			runtime._broadcastBuf = bBuf
			runtime._broadcastCap = newCap
		else
			error(res, 0)
		end
	end
end

local function makeServerFires(runtime: any, ev: any)
	local tuple = ev._argsCodec
	local argCount = tuple.argCount
	local encode = tuple.encode
	local fixedSize = tuple.fixedSize
	local hasInstance = tuple.hasInstance
	local isUnreliable = ev._isUnreliable
	local eventId = ev._id
	local Players = runtime._Players
	local codec1 = if argCount == 1 and fixedSize == nil then tuple.codecs[1] else nil
	local enc1 = if codec1 ~= nil then codec1.encode else nil
	local sizeFn1 = if codec1 ~= nil then codec1.sizeFn else nil

	local function writeOne(player: any, ...: any)
		if player == nil then
			error("Celer: FireClient expected a Player, got nil")
		end
		if isPlayerRemoved(runtime, player) then
			return
		end
		local q = getTargetQueue(runtime, player, isUnreliable)
		if fixedSize ~= nil then
			q:writeFixed(eventId, nil, fixedSize, hasInstance, encode, ...)
		else
			q:writeVar(eventId, nil, encode, ...)
		end
		if runtime._hbConn == nil then
			ensureHeartbeat(runtime)
		end
	end

	local function writeOne1(player: any, a1: any)
		if player == nil then
			error("Celer: FireClient expected a Player, got nil")
		end
		if isPlayerRemoved(runtime, player) then
			return
		end
		local q = getTargetQueue(runtime, player, isUnreliable)
		if sizeFn1 ~= nil and not hasInstance then
			q:writeSized1(eventId, sizeFn1, enc1, a1)
		else
			q:writeVar1(eventId, enc1, hasInstance, a1)
		end
		if runtime._hbConn == nil then
			ensureHeartbeat(runtime)
		end
	end

	local function fireTargets(targets: { any }, skipPlayer: any, ...: any)
		local count = #targets
		if count == 0 then
			return
		end
		if hasInstance then
			local wrote = false
			for i = 1, count do
				local p = targets[i]
				if p ~= skipPlayer and p ~= nil and not isPlayerRemoved(runtime, p) then
					local q = getTargetQueue(runtime, p, isUnreliable)
					if fixedSize ~= nil then
						q:writeFixed(eventId, nil, fixedSize, true, encode, ...)
					elseif enc1 ~= nil then
						q:writeVar1(eventId, enc1, true, ...)
					else
						q:writeVar(eventId, nil, encode, ...)
					end
					wrote = true
				end
			end
			if wrote and runtime._hbConn == nil then
				ensureHeartbeat(runtime)
			end
			return
		end

		-- Count valid targets first so 1-target avoids extra copy and 0-target is a no-op.
		local activeCount = 0
		local singleTarget: any = nil
		for i = 1, count do
			local p = targets[i]
			if p ~= skipPlayer and p ~= nil and not isPlayerRemoved(runtime, p) then
				activeCount += 1
				singleTarget = p
			end
		end
		if activeCount == 0 then
			return
		end
		if activeCount == 1 then
			local q = getTargetQueue(runtime, singleTarget, isUnreliable)
			if fixedSize ~= nil then
				q:writeFixed(eventId, nil, fixedSize, false, encode, ...)
			elseif sizeFn1 ~= nil then
				q:writeSized1(eventId, sizeFn1, enc1, ...)
			elseif enc1 ~= nil then
				q:writeVar1(eventId, enc1, false, ...)
			else
				q:writeVar(eventId, nil, encode, ...)
			end
			if runtime._hbConn == nil then
				ensureHeartbeat(runtime)
			end
			return
		end

		local bBuf, bLen = encodeBroadcast(runtime, isUnreliable, encode, ...)
		for i = 1, count do
			local p = targets[i]
			if p ~= skipPlayer and p ~= nil and not isPlayerRemoved(runtime, p) then
				local q = getTargetQueue(runtime, p, isUnreliable)
				q:appendRaw(eventId, bBuf, 0, bLen)
			end
		end
		if runtime._hbConn == nil then
			ensureHeartbeat(runtime)
		end
	end

	if argCount == 0 then
		ev.FireClient = function(_self: any, player: any)
			writeOne(player)
		end
		ev.FireClients = function(_self: any, players: { any })
			fireTargets(players, nil)
		end
		ev.FireAllClients = function(_self: any)
			fireTargets(Players:GetPlayers(), nil)
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any)
			fireTargets(Players:GetPlayers(), exceptPlayer)
		end
	elseif argCount == 1 then
		if fixedSize == nil then
			ev.FireClient = function(_self: any, player: any, a1: any)
				writeOne1(player, a1)
			end
		else
			ev.FireClient = function(_self: any, player: any, a1: any)
				writeOne(player, a1)
			end
		end
		ev.FireClients = function(_self: any, players: { any }, a1: any)
			fireTargets(players, nil, a1)
		end
		ev.FireAllClients = function(_self: any, a1: any)
			fireTargets(Players:GetPlayers(), nil, a1)
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, a1: any)
			fireTargets(Players:GetPlayers(), exceptPlayer, a1)
		end
	elseif argCount == 2 then
		ev.FireClient = function(_self: any, player: any, a1: any, a2: any)
			writeOne(player, a1, a2)
		end
		ev.FireClients = function(_self: any, players: { any }, a1: any, a2: any)
			fireTargets(players, nil, a1, a2)
		end
		ev.FireAllClients = function(_self: any, a1: any, a2: any)
			fireTargets(Players:GetPlayers(), nil, a1, a2)
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, a1: any, a2: any)
			fireTargets(Players:GetPlayers(), exceptPlayer, a1, a2)
		end
	elseif argCount == 3 then
		ev.FireClient = function(_self: any, player: any, a1: any, a2: any, a3: any)
			writeOne(player, a1, a2, a3)
		end
		ev.FireClients = function(_self: any, players: { any }, a1: any, a2: any, a3: any)
			fireTargets(players, nil, a1, a2, a3)
		end
		ev.FireAllClients = function(_self: any, a1: any, a2: any, a3: any)
			fireTargets(Players:GetPlayers(), nil, a1, a2, a3)
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, a1: any, a2: any, a3: any)
			fireTargets(Players:GetPlayers(), exceptPlayer, a1, a2, a3)
		end
	else
		ev.FireClient = function(_self: any, player: any, ...: any)
			writeOne(player, ...)
		end
		ev.FireClients = function(_self: any, players: { any }, ...: any)
			fireTargets(players, nil, ...)
		end
		ev.FireAllClients = function(_self: any, ...: any)
			fireTargets(Players:GetPlayers(), nil, ...)
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, ...: any)
			fireTargets(Players:GetPlayers(), exceptPlayer, ...)
		end
	end
end

local function makeClientFire(runtime: any, ev: any)
	local tuple = ev._argsCodec
	local argCount = tuple.argCount
	local encode = tuple.encode
	local fixedSize = tuple.fixedSize
	local hasInstance = tuple.hasInstance
	local isUnreliable = ev._isUnreliable
	local eventId = ev._id
	local q = if isUnreliable then runtime._clientUnreliable else runtime._clientReliable

	if argCount == 0 then
		if fixedSize ~= nil then
			ev.FireServer = function(_self: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				q:writeFixed(eventId, nil, fixedSize, hasInstance, encode)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			ev.FireServer = function(_self: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				q:writeVar(eventId, nil, encode)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		end
	elseif argCount == 1 then
		if fixedSize ~= nil then
			ev.FireServer = function(_self: any, a1: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				q:writeFixed(eventId, nil, fixedSize, hasInstance, encode, a1)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			local codec1 = tuple.codecs[1]
			local enc1 = codec1.encode
			local sizeFn1 = codec1.sizeFn
			if sizeFn1 ~= nil and not hasInstance then
				ev.FireServer = function(_self: any, a1: any)
					q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
					q:writeSized1(eventId, sizeFn1, enc1, a1)
					if runtime._hbConn == nil then ensureHeartbeat(runtime) end
				end
			else
				ev.FireServer = function(_self: any, a1: any)
					q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
					q:writeVar1(eventId, enc1, hasInstance, a1)
					if runtime._hbConn == nil then ensureHeartbeat(runtime) end
				end
			end
		end
	elseif argCount == 2 then
		if fixedSize ~= nil then
			ev.FireServer = function(_self: any, a1: any, a2: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				q:writeFixed(eventId, nil, fixedSize, hasInstance, encode, a1, a2)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			ev.FireServer = function(_self: any, a1: any, a2: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				q:writeVar(eventId, nil, encode, a1, a2)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		end
	elseif argCount == 3 then
		if fixedSize ~= nil then
			ev.FireServer = function(_self: any, a1: any, a2: any, a3: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				q:writeFixed(eventId, nil, fixedSize, hasInstance, encode, a1, a2, a3)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			ev.FireServer = function(_self: any, a1: any, a2: any, a3: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				q:writeVar(eventId, nil, encode, a1, a2, a3)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		end
	else
		if fixedSize ~= nil then
			ev.FireServer = function(_self: any, ...: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				q:writeFixed(eventId, nil, fixedSize, hasInstance, encode, ...)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			ev.FireServer = function(_self: any, ...: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				q:writeVar(eventId, nil, encode, ...)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		end
	end
end

local scheduleEarlyExpiry: (runtime: any) -> ()

local function holdEarlyPacket(
	runtime: any,
	isUnreliable: boolean,
	buf: buffer,
	callStartOffset: number,
	remainingCalls: number,
	instances: { any }?,
	receivedAt: number?
)
	local eq = if isUnreliable then runtime._earlyUnreliable else runtime._earlyReliable
	eq[#eq + 1] = {
		buf = buf,
		offset = callStartOffset,
		remainingCalls = remainingCalls,
		instances = instances,
		receivedAt = receivedAt or clock(),
	}
	scheduleEarlyExpiry(runtime)
end

-- Pooled batch-dispatch state: avoids per-run closure allocation while staying safe across yields and re-entrancy.
local freeBatchState: any = nil

local function acquireBatchState()
	local st = freeBatchState
	if st ~= nil then
		freeBatchState = st._next
		st._next = nil
		return st
	end
	return {
		_next = nil,
		isServer = false,
		idx = 0,
		offset = 0,
		inListener = false,
		fn = nil :: any,
		sig = nil :: any,
		player = nil :: any,
		buf = nil :: any,
		limit = 0,
		instances = nil :: any,
		runCount = 0,
		dec = nil :: any,
		decRaw = nil :: any,
		raw = nil :: any,
		rawBase = 0,
	}
end

local function releaseBatchState(st: any)
	st.fn = nil
	st.sig = nil
	st.player = nil
	st.buf = nil
	st.instances = nil
	st.dec = nil
	st.decRaw = nil
	st.raw = nil
	st._next = freeBatchState
	freeBatchState = st
end

local function runFast0(st: any)
	local fn, sig, buf, limit, instances, runCount, dec = st.fn, st.sig, st.buf, st.limit, st.instances, st.runCount, st.dec
	local o = st.offset
	if st.isServer then
		local player = st.player
		while st.idx <= runCount do
			o = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn(player)
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	else
		while st.idx <= runCount do
			o = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn()
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	end
end

local function runFast1(st: any)
	local fn, sig, buf, limit, instances, runCount = st.fn, st.sig, st.buf, st.limit, st.instances, st.runCount
	local dec, decRaw, raw, rawBase = st.dec, st.decRaw, st.raw, st.rawBase
	local o = st.offset
	if st.isServer then
		local player = st.player
		if raw ~= nil then
			while st.idx <= runCount do
				local v1
				v1, o = decRaw(buf, o, limit, raw, rawBase)
				st.offset = o
				st.idx += 1
				st.inListener = true
				fn(player, v1)
				st.inListener = false
				if sig._singleFn ~= fn then break end
			end
		else
			while st.idx <= runCount do
				local v1
				v1, o = dec(buf, o, limit, instances)
				st.offset = o
				st.idx += 1
				st.inListener = true
				fn(player, v1)
				st.inListener = false
				if sig._singleFn ~= fn then break end
			end
		end
	else
		if raw ~= nil then
			while st.idx <= runCount do
				local v1
				v1, o = decRaw(buf, o, limit, raw, rawBase)
				st.offset = o
				st.idx += 1
				st.inListener = true
				fn(v1)
				st.inListener = false
				if sig._singleFn ~= fn then break end
			end
		else
			while st.idx <= runCount do
				local v1
				v1, o = dec(buf, o, limit, instances)
				st.offset = o
				st.idx += 1
				st.inListener = true
				fn(v1)
				st.inListener = false
				if sig._singleFn ~= fn then break end
			end
		end
	end
end

local function runFast2(st: any)
	local fn, sig, buf, limit, instances, runCount, dec = st.fn, st.sig, st.buf, st.limit, st.instances, st.runCount, st.dec
	local o = st.offset
	if st.isServer then
		local player = st.player
		while st.idx <= runCount do
			local v1, v2
			o, v1, v2 = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn(player, v1, v2)
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	else
		while st.idx <= runCount do
			local v1, v2
			o, v1, v2 = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn(v1, v2)
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	end
end

local function runFast3(st: any)
	local fn, sig, buf, limit, instances, runCount, dec = st.fn, st.sig, st.buf, st.limit, st.instances, st.runCount, st.dec
	local o = st.offset
	if st.isServer then
		local player = st.player
		while st.idx <= runCount do
			local v1, v2, v3
			o, v1, v2, v3 = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn(player, v1, v2, v3)
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	else
		while st.idx <= runCount do
			local v1, v2, v3
			o, v1, v2, v3 = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn(v1, v2, v3)
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	end
end

local function runFast4(st: any)
	local fn, sig, buf, limit, instances, runCount, dec = st.fn, st.sig, st.buf, st.limit, st.instances, st.runCount, st.dec
	local o = st.offset
	if st.isServer then
		local player = st.player
		while st.idx <= runCount do
			local v1, v2, v3, v4
			o, v1, v2, v3, v4 = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn(player, v1, v2, v3, v4)
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	else
		while st.idx <= runCount do
			local v1, v2, v3, v4
			o, v1, v2, v3, v4 = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn(v1, v2, v3, v4)
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	end
end

local function runFast5(st: any)
	local fn, sig, buf, limit, instances, runCount, dec = st.fn, st.sig, st.buf, st.limit, st.instances, st.runCount, st.dec
	local o = st.offset
	if st.isServer then
		local player = st.player
		while st.idx <= runCount do
			local v1, v2, v3, v4, v5
			o, v1, v2, v3, v4, v5 = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn(player, v1, v2, v3, v4, v5)
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	else
		while st.idx <= runCount do
			local v1, v2, v3, v4, v5
			o, v1, v2, v3, v4, v5 = dec(buf, o, limit, instances)
			st.offset = o
			st.idx += 1
			st.inListener = true
			fn(v1, v2, v3, v4, v5)
			st.inListener = false
			if sig._singleFn ~= fn then break end
		end
	end
end

local function runBatchFast(st: any, runFastFn: (any) -> ()): any
	local sig = st.sig
	local runCount = st.runCount
	while st.idx <= runCount do
		local ok, err = xpcall(runFastFn, errorHandler, st)
		if ok then
			return nil
		end
		if not st.inListener then
			return err
		end
		st.inListener = false
		warnFn("Celer listener error:\n" .. tostring(err))
		if sig._singleFn ~= st.fn then
			return nil
		end
	end
	return nil
end

local function tryFastBatch(
	isServer: boolean,
	sig: any,
	player: any,
	buf: buffer,
	offset: number,
	limit: number,
	instances: { any }?,
	runCount: number,
	dec: any,
	decRaw: any,
	raw: string?,
	rawBase: number,
	runFastFn: (any) -> ()
): (number, number)
	local st = acquireBatchState()
	st.isServer = isServer
	st.idx = 1
	st.offset = offset
	st.inListener = false
	st.fn = sig._singleFn
	st.sig = sig
	st.player = player
	st.buf = buf
	st.limit = limit
	st.instances = instances
	st.runCount = runCount
	st.dec = dec
	st.decRaw = decRaw
	st.raw = raw
	st.rawBase = rawBase
	local decodeErr = runBatchFast(st, runFastFn)
	local nextIdx = st.idx
	local nextOff = st.offset
	releaseBatchState(st)
	if decodeErr ~= nil then
		error(decodeErr, 0)
	end
	return nextIdx, nextOff
end

local function makeEventDispatch(runtime: any, ev: any)
	local codec = ev._argsCodec
	local argCount = codec.argCount
	local dec = codec.decode
	local isServer = runtime.isServer
	local sig = if isServer then ev.OnServerEvent else ev.OnClientEvent

	if argCount == 0 then
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local idx = 1
			if not hasRate and sig._singleFn ~= nil then
				idx, offset = tryFastBatch(isServer, sig, player, buf, offset, limit, instances, runCount, dec, nil, nil, 0, runFast0)
			end
			for _ = idx, runCount do
				local allowed = not hasRate or checkRateLimit(ev, player)
				offset = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:Fire(player) else sig:Fire() end
				end
			end
			return offset
		end
	elseif argCount == 1 then
		local codec1 = codec.codecs[1]
		local one = codec1.decode
		local decRaw = codec1.decodeWithRaw
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local raw: string? = nil
			local rawBase = 0
			if decRaw ~= nil and runCount > 1 and limit > offset then
				raw = readstring(buf, offset, limit - offset)
				rawBase = offset - 1
			end
			local hasRate = isServer and ev._rateMax ~= nil
			local idx = 1
			if not hasRate and sig._singleFn ~= nil then
				idx, offset = tryFastBatch(isServer, sig, player, buf, offset, limit, instances, runCount, one, decRaw, raw, rawBase, runFast1)
			end
			if idx <= runCount then
				if raw ~= nil then
					for _ = idx, runCount do
						local allowed = not hasRate or checkRateLimit(ev, player)
						local a1
						a1, offset = decRaw(buf, offset, limit, raw, rawBase)
						if allowed and sig._head ~= nil then
							if isServer then sig:Fire(player, a1) else sig:Fire(a1) end
						end
					end
				else
					for _ = idx, runCount do
						local allowed = not hasRate or checkRateLimit(ev, player)
						local a1
						a1, offset = one(buf, offset, limit, instances)
						if allowed and sig._head ~= nil then
							if isServer then sig:Fire(player, a1) else sig:Fire(a1) end
						end
					end
				end
			end
			return offset
		end
	elseif argCount == 2 then
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local idx = 1
			if not hasRate and sig._singleFn ~= nil then
				idx, offset = tryFastBatch(isServer, sig, player, buf, offset, limit, instances, runCount, dec, nil, nil, 0, runFast2)
			end
			for _ = idx, runCount do
				local allowed = not hasRate or checkRateLimit(ev, player)
				local a1, a2
				offset, a1, a2 = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:Fire(player, a1, a2) else sig:Fire(a1, a2) end
				end
			end
			return offset
		end
	elseif argCount == 3 then
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local idx = 1
			if not hasRate and sig._singleFn ~= nil then
				idx, offset = tryFastBatch(isServer, sig, player, buf, offset, limit, instances, runCount, dec, nil, nil, 0, runFast3)
			end
			for _ = idx, runCount do
				local allowed = not hasRate or checkRateLimit(ev, player)
				local a1, a2, a3
				offset, a1, a2, a3 = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:Fire(player, a1, a2, a3) else sig:Fire(a1, a2, a3) end
				end
			end
			return offset
		end
	elseif argCount == 4 then
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local idx = 1
			if not hasRate and sig._singleFn ~= nil then
				idx, offset = tryFastBatch(isServer, sig, player, buf, offset, limit, instances, runCount, dec, nil, nil, 0, runFast4)
			end
			for _ = idx, runCount do
				local allowed = not hasRate or checkRateLimit(ev, player)
				local a1, a2, a3, a4
				offset, a1, a2, a3, a4 = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:Fire(player, a1, a2, a3, a4) else sig:Fire(a1, a2, a3, a4) end
				end
			end
			return offset
		end
	elseif argCount == 5 then
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local idx = 1
			if not hasRate and sig._singleFn ~= nil then
				idx, offset = tryFastBatch(isServer, sig, player, buf, offset, limit, instances, runCount, dec, nil, nil, 0, runFast5)
			end
			for _ = idx, runCount do
				local allowed = not hasRate or checkRateLimit(ev, player)
				local a1, a2, a3, a4, a5
				offset, a1, a2, a3, a4, a5 = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:Fire(player, a1, a2, a3, a4, a5) else sig:Fire(a1, a2, a3, a4, a5) end
				end
			end
			return offset
		end
	else
		local function fireServerTail(player: any, o: number, ...: any): number
			sig:Fire(player, ...)
			return o
		end
		local function fireClientTail(o: number, ...: any): number
			sig:Fire(...)
			return o
		end
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			for _ = 1, runCount do
				local allowed = not hasRate or checkRateLimit(ev, player)
				if allowed and sig._head ~= nil then
					if isServer then
						offset = fireServerTail(player, dec(buf, offset, limit, instances))
					else
						offset = fireClientTail(dec(buf, offset, limit, instances))
					end
				else
					offset = dec(buf, offset, limit, instances)
				end
			end
			return offset
		end
	end
end

local function dispatchLoop(
	runtime: any,
	isUnreliable: boolean,
	player: any,
	buf: buffer,
	startOffset: number,
	callCount: number,
	limit: number,
	instances: { any }?
): (number?, number?)
	local eventsById = runtime._eventsById
	local isServer = runtime.isServer
	local offset = startOffset
	local remaining = callCount

	while remaining > 0 do
		local callStart = offset
		if offset + 1 > limit then
			error("Celer: packet call header underrun")
		end
		local eventId = readu8(buf, offset)
		offset += 1

		if eventId == 0 then
			if isUnreliable then
				error("Celer: failure sentinel on unreliable channel")
			end
			remaining -= 1
			offset = Invokes.handleFailureSentinel(runtime, player, buf, offset, limit)
			continue
		end

		local ev = eventsById[eventId]
		if ev == nil then
			if isServer then
				-- Server drops unknown event ids immediately.
				return nil, nil
			end
			return callStart, remaining
		end

		if ev._isUnreliable ~= isUnreliable then
			error("Celer: channel mismatch for event id")
		end

		if ev._isFunction then
			remaining -= 1
			local allowed = not isServer or ev._rateMax == nil or checkRateLimit(ev, player)
			offset = ev._dispatch(player, buf, offset, limit, instances, allowed)
		else
			if offset + 1 > limit then
				error("Celer: event run count underrun")
			end
			local runCount = readu8(buf, offset)
			offset += 1
			if runCount == 0 or runCount > remaining then
				error("Celer: invalid event run count")
			end
			remaining -= runCount
			offset = ev._dispatchBatch(player, buf, offset, limit, instances, runCount)
		end
	end

	return nil, nil
end

local function dispatchCalls(
	runtime: any,
	isUnreliable: boolean,
	player: any,
	buf: buffer,
	startOffset: number,
	callCount: number,
	limit: number,
	instances: { any }?,
	isEarlyDrain: boolean
): (number?, number?)
	local ok, heldOffset, heldRemaining = pcall(
		dispatchLoop,
		runtime,
		isUnreliable,
		player,
		buf,
		startOffset,
		callCount,
		limit,
		instances
	)
	if not ok then
		-- Wire/decode error: drop remainder of packet silently.
		return nil, nil
	end

	if heldOffset ~= nil and heldRemaining ~= nil and not isEarlyDrain then
		holdEarlyPacket(runtime, isUnreliable, buf, heldOffset, heldRemaining, instances, clock())
	end
	return heldOffset, heldRemaining
end

local function drainChannelEarly(runtime: any, isUnreliable: boolean)
	local eq = if isUnreliable then runtime._earlyUnreliable else runtime._earlyReliable
	while #eq > 0 do
		local entry = eq[1]
		if (clock() - entry.receivedAt) >= Config.MaxEarlyQueueSeconds then
			table.remove(eq, 1)
			continue
		end
		local limit = bufLen(entry.buf)
		local heldOff, heldRem = dispatchCalls(
			runtime,
			isUnreliable,
			nil,
			entry.buf,
			entry.offset,
			entry.remainingCalls,
			limit,
			entry.instances,
			true
		)
		if heldOff ~= nil and heldRem ~= nil then
			entry.offset = heldOff
			entry.remainingCalls = heldRem
			return
		end
		table.remove(eq, 1)
	end
end

local function earliestExpiryDelay(runtime: any): number?
	local now = clock()
	local maxAge = Config.MaxEarlyQueueSeconds
	local minRem: number? = nil
	for _, eq in { runtime._earlyReliable, runtime._earlyUnreliable } do
		while #eq > 0 do
			local age = now - eq[1].receivedAt
			if age >= maxAge then
				table.remove(eq, 1)
			else
				local rem = maxAge - age
				if minRem == nil or rem < minRem then
					minRem = rem
				end
				break
			end
		end
	end
	return minRem
end

scheduleEarlyExpiry = function(runtime: any)
	if taskDelay == nil then
		return
	end
	if runtime._expiryThread ~= nil then
		if taskCancel ~= nil then
			pcall(taskCancel, runtime._expiryThread)
		end
		runtime._expiryThread = nil
	end
	local rem = earliestExpiryDelay(runtime)
	if rem == nil then
		return
	end
	runtime._expiryThread = taskDelay(rem, function()
		runtime._expiryThread = nil
		earliestExpiryDelay(runtime)
		drainChannelEarly(runtime, false)
		drainChannelEarly(runtime, true)
		scheduleEarlyExpiry(runtime)
	end)
end

-- A client event whose definition does not match the server's. It keeps its id,
-- so packets that reach it are dropped instead of being held as early calls (or
-- decoded with the wrong schema), and using it raises the same message.
local function refuse(ev: any, message: string)
	ev._validatedMods = true
	ev._dispatch = function()
		error(message, 0)
	end
	ev._dispatchBatch = function()
		error(message, 0)
	end
	local function reject()
		error(message, 2)
	end
	ev.FireServer = reject
	ev.InvokeServer = reject
end

local function scheduleClientDrain(runtime: any)
	if runtime._drainScheduled or taskDefer == nil then
		return
	end
	runtime._drainScheduled = true
	taskDefer(function()
		runtime._drainScheduled = false
		-- Validate chained modifiers (:Unreliable / :Response) against server attributes.
		local mismatches: { string } = {}
		for _, ev in runtime._eventsByName do
			if not ev._validatedMods then
				ev._validatedMods = true
				local uAttr = runtime._reliable:GetAttribute("U_" .. ev._escaped)
				local rAttr = runtime._reliable:GetAttribute("R_" .. ev._escaped)
				local message: string? = nil
				if uAttr == true and not ev._isUnreliable then
					message = `Celer: event '{ev._name}' is marked Unreliable on the server`
				elseif rAttr ~= nil and not ev._isFunction then
					message = `Celer: event '{ev._name}' has Response on the server`
				elseif rAttr == nil and ev._isFunction then
					message = `Celer: event '{ev._name}' is not a function on the server`
				elseif rAttr ~= nil and rAttr ~= ev._respHash then
					message = `Celer: response schema mismatch for '{ev._name}' (server {tostring(rAttr)}, client {ev._respHash})`
				end
				if message ~= nil then
					refuse(ev, message)
					mismatches[#mismatches + 1] = message
				end
			end
		end
		drainChannelEarly(runtime, false)
		drainChannelEarly(runtime, true)
		scheduleEarlyExpiry(runtime)
		-- Raised after draining, so one bad event does not strand the others.
		if #mismatches > 0 then
			error(table.concat(mismatches, "; "), 0)
		end
	end)
end

local function receivePacket(runtime: any, isUnreliable: boolean, player: any, buf: any, instances: any)
	if typeof(buf) ~= "buffer" then
		return
	end
	local len = bufLen(buf)
	local maxSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
	if len < 2 or len > maxSize then
		return
	end
	local callCount = readu16(buf, 0)
	if callCount == 0 then
		return
	end
	local instList: { any }? = if type(instances) == "table" then instances else nil

	if runtime.isServer then
		if player == nil or isPlayerRemoved(runtime, player) then
			return
		end
		local used = runtime._frameCallCounts[player] or 0
		if used + callCount > Config.MaxCallsPerFrame then
			return
		end
		runtime._frameCallCounts[player] = used + callCount
		runtime._hadInbound = true
		if runtime._hbConn == nil then
			ensureHeartbeat(runtime)
		end
		dispatchCalls(runtime, isUnreliable, player, buf, 2, callCount, len, instList, false)
		return
	end

	local eq = if isUnreliable then runtime._earlyUnreliable else runtime._earlyReliable
	if #eq > 0 then
		holdEarlyPacket(runtime, isUnreliable, buf, 2, callCount, instList, clock())
		return
	end
	dispatchCalls(runtime, isUnreliable, nil, buf, 2, callCount, len, instList, false)
end

function Protocol.createRuntime(gameObj: any, remoteParent: any?)
	local RunService = gameObj:GetService("RunService")
	local Players = gameObj:GetService("Players")
	local container: any = remoteParent or gameObj:GetService("ReplicatedStorage")
	local isServer = RunService:IsServer()

	local folder
	local reliable
	local unreliable
	if isServer then
		folder = container:FindFirstChild("CelerRemotes")
		if folder ~= nil and folder:GetAttribute("CelerServerActive") == true then
			error("Celer: a server runtime is already active in this DataModel; require a single shared Celer module, or give each copy its own remotes with the CelerLocalRemotes attribute")
		end
		if folder == nil then
			folder = Instance.new("Folder")
			folder.Name = "CelerRemotes"
			folder.Parent = container
		end
		folder:SetAttribute("CelerServerActive", true)
		reliable = folder:FindFirstChild("Reliable")
		if reliable == nil then
			reliable = Instance.new("RemoteEvent")
			reliable.Name = "Reliable"
			reliable.Parent = folder
		end
		unreliable = folder:FindFirstChild("Unreliable")
		if unreliable == nil then
			unreliable = Instance.new("UnreliableRemoteEvent")
			unreliable.Name = "Unreliable"
			unreliable.Parent = folder
		end
	else
		folder = container:WaitForChild("CelerRemotes")
		if folder:GetAttribute("CelerClientActive") == true then
			error("Celer: a client runtime is already active in this DataModel; require a single shared Celer module, or give each copy its own remotes with the CelerLocalRemotes attribute")
		end
		folder:SetAttribute("CelerClientActive", true)
		reliable = folder:WaitForChild("Reliable")
		unreliable = folder:WaitForChild("Unreliable")
	end

	local runtime: any = {
		isServer = isServer,
		_RunService = RunService,
		_Players = Players,
		_reliable = reliable,
		_unreliable = unreliable,
		_nextEventId = 1,
		_eventsByName = {},
		_eventsById = {},
		_playerQueues = {},
		_frameCallCounts = {},
		_removedPlayers = setmetatable({}, { __mode = "k" }),
		_broadcastBuf = bufCreate(Config.InitialQueueCapacity),
		_broadcastCap = Config.InitialQueueCapacity,
		_broadcastInsts = {},
		_getPlayerQueues = getPlayerQueues,
		_earlyReliable = {},
		_earlyUnreliable = {},
		_drainScheduled = false,
		_expiryThread = nil,
		_hbConn = nil,
		_hadInbound = false,
		_ensureHeartbeat = ensureHeartbeat,
		_clientReliable = if not isServer
			then Queue.new(
				Config.MaxPacketSize,
				Config.InitialQueueCapacity,
				Config.LargeBufferThreshold,
				Config.IdleReleaseFrames
			)
			else nil,
		_clientUnreliable = if not isServer
			then Queue.new(
				Config.MaxUnreliablePacketSize,
				math.min(Config.InitialQueueCapacity, Config.MaxUnreliablePacketSize),
				Config.LargeBufferThreshold,
				Config.IdleReleaseFrames
			)
			else nil,
	}

	Invokes.initRuntime(runtime)

	if isServer then
		runtime._sendRel = function(target: any, pkt: buffer, insts: { any }?)
			if insts ~= nil then
				reliable:FireClient(target, pkt, insts)
			else
				reliable:FireClient(target, pkt)
			end
		end
		runtime._sendUnrel = function(target: any, pkt: buffer, insts: { any }?)
			if insts ~= nil then
				unreliable:FireClient(target, pkt, insts)
			else
				unreliable:FireClient(target, pkt)
			end
		end
		reliable.OnServerEvent:Connect(function(player: any, buf: any, instances: any)
			receivePacket(runtime, false, player, buf, instances)
		end)
		unreliable.OnServerEvent:Connect(function(player: any, buf: any, instances: any)
			receivePacket(runtime, true, player, buf, instances)
		end)
		Players.PlayerRemoving:Connect(function(player: any)
			Protocol.onPlayerRemoving(runtime, player)
		end)
	else
		runtime._sendRel = function(pkt: buffer, insts: { any }?)
			if insts ~= nil then
				reliable:FireServer(pkt, insts)
			else
				reliable:FireServer(pkt)
			end
		end
		runtime._sendUnrel = function(pkt: buffer, insts: { any }?)
			if insts ~= nil then
				unreliable:FireServer(pkt, insts)
			else
				unreliable:FireServer(pkt)
			end
		end
		reliable.OnClientEvent:Connect(function(buf: any, instances: any)
			receivePacket(runtime, false, nil, buf, instances)
		end)
		unreliable.OnClientEvent:Connect(function(buf: any, instances: any)
			receivePacket(runtime, true, nil, buf, instances)
		end)
	end

	return runtime
end

function Protocol.onPlayerRemoving(runtime: any, player: any)
	runtime._removedPlayers[player] = true
	runtime._playerQueues[player] = nil
	runtime._frameCallCounts[player] = nil
	for _, ev in runtime._eventsByName do
		if ev._rateBuckets ~= nil then
			ev._rateBuckets[player] = nil
		end
	end
	Invokes.onPlayerRemoving(runtime, player)
end

function Protocol.flush(runtime: any): boolean
	local sendRel = runtime._sendRel
	local sendUnrel = runtime._sendUnrel
	local didFlush = false
	if runtime.isServer then
		for player, pq in runtime._playerQueues do
			if not isPlayerRemoved(runtime, player) then
				if pq.reliable:flush(sendRel, player) then
					didFlush = true
				end
				if pq.unreliable:flush(sendUnrel, player) then
					didFlush = true
				end
			end
		end
		return didFlush
	end

	if runtime._clientReliable:flush(sendRel, nil) then
		didFlush = true
	end
	if runtime._clientUnreliable:flush(sendUnrel, nil) then
		didFlush = true
	end
	return didFlush
end

ensureHeartbeat = function(runtime: any)
	if runtime._hbConn ~= nil then
		return
	end
	local isServer = runtime.isServer
	local idleFrames = 0
	local stepSignal = runtime._RunService.PostSimulation or runtime._RunService.Heartbeat
	runtime._hbConn = stepSignal:Connect(function()
		local hadInbound = false
		if isServer then
			hadInbound = runtime._hadInbound
			runtime._hadInbound = false
			table.clear(runtime._frameCallCounts)
		end
		local didFlush = Protocol.flush(runtime)
		if didFlush or hadInbound then
			idleFrames = 0
		else
			idleFrames += 1
			if idleFrames >= math.max(1, Config.IdleReleaseFrames) then
				local conn = runtime._hbConn
				if conn ~= nil then
					runtime._hbConn = nil
					conn:Disconnect()
				end
			end
		end
	end)
end

function Protocol.register(runtime: any, name: string, ...: any)
	if type(name) ~= "string" or #name == 0 then
		error("Celer: event name must be a non-empty string")
	end
	if runtime._eventsByName[name] ~= nil then
		error(`Celer: event '{name}' is already registered`)
	end
	local escaped = escapeAttrName(name)
	if #escaped + 2 > 100 then
		error(`Celer: escaped attribute name for '{name}' exceeds 100 characters`)
	end

	local schemas = { ... }
	local argsCodec = Compiler.compileTuple(schemas, Config)
	local argsHash = Schema.hashSchemas(schemas, Config.MaxSchemaDepth)
	local isServer = runtime.isServer

	local ev: any = {
		_name = name,
		_escaped = escaped,
		_argsCodec = argsCodec,
		_argsHash = argsHash,
		_isUnreliable = false,
		_isFunction = false,
		_validatedMods = false,
		_rateMax = nil,
		_rateWindow = nil,
		_rateBuckets = nil,
	}

	function ev:Unreliable()
		if self._isFunction then
			error(`Celer: event '{self._name}' cannot be Unreliable after Response`)
		end
		if isServer then
			if not self._isUnreliable then
				self._isUnreliable = true
				runtime._reliable:SetAttribute("U_" .. self._escaped, true)
				makeServerFires(runtime, self)
			end
		else
			local uAttr = runtime._reliable:GetAttribute("U_" .. self._escaped)
			if uAttr ~= true then
				error(`Celer: event '{self._name}' is not marked Unreliable on the server`)
			end
			if not self._isUnreliable then
				self._isUnreliable = true
				makeClientFire(runtime, self)
			end
		end
		return self
	end

	function ev:SetRateLimit(maxCalls: number?, windowSeconds: number?)
		if maxCalls == nil then
			self._rateMax = nil
			self._rateWindow = nil
			self._rateBuckets = nil
			return self
		end
		if type(maxCalls) ~= "number" or maxCalls < 0 then
			error("Celer: SetRateLimit maxCalls must be a non-negative number")
		end
		local win = if windowSeconds == nil then 1 else windowSeconds
		if type(win) ~= "number" or win <= 0 then
			error("Celer: SetRateLimit windowSeconds must be positive")
		end
		self._rateMax = maxCalls
		self._rateWindow = win
		self._rateBuckets = setmetatable({}, { __mode = "k" })
		return self
	end

	function ev:Response(...: any)
		if self._isUnreliable then
			error(`Celer: function '{self._name}' cannot be Unreliable`)
		end
		if self._isFunction then
			error(`Celer: Response has already been configured on '{self._name}'`)
		end
		local respSchemas = { ... }
		local respCodec = Compiler.compileTuple(respSchemas, Config)
		local respHash = Schema.hashSchemas(respSchemas, Config.MaxSchemaDepth)
		self._isFunction = true
		self._respCodec = respCodec
		self._respHash = respHash
		self._responseTimeout = Config.DefaultResponseTimeout
		if isServer then
			runtime._reliable:SetAttribute("R_" .. self._escaped, respHash)
		else
			local rAttr = runtime._reliable:GetAttribute("R_" .. self._escaped)
			if rAttr ~= nil and rAttr ~= respHash then
				local message = `Celer: response schema mismatch for '{self._name}' (server {tostring(rAttr)}, client {respHash})`
				refuse(self, message)
				scheduleClientDrain(runtime)
				error(message)
			end
		end
		Invokes.attachMethods(runtime, self)
		self._dispatch = Invokes.makeDispatch(runtime, self)
		return self
	end

	function ev:SetResponseTimeout(seconds: number)
		if type(seconds) ~= "number" or seconds <= 0 then
			error("Celer: SetResponseTimeout seconds must be a positive number")
		end
		self._responseTimeout = seconds
		return self
	end

	if isServer then
		local id = runtime._nextEventId
		if id > 255 then
			error("Celer: maximum 255 registered events exceeded")
		end
		runtime._nextEventId = id + 1
		ev._id = id
		ev.OnServerEvent = Signal.new()
		makeEventDispatch(runtime, ev)
		runtime._eventsByName[name] = ev
		runtime._eventsById[id] = ev
		makeServerFires(runtime, ev)
		-- Publish hash before id so clients waking on id immediately see the hash.
		runtime._reliable:SetAttribute("H_" .. escaped, argsHash)
		runtime._reliable:SetAttribute("I_" .. escaped, id)
		return ev
	end

	ev.OnClientEvent = Signal.new()
	makeEventDispatch(runtime, ev)
	runtime._eventsByName[name] = ev

	local rel = runtime._reliable
	local idAttr = "I_" .. escaped
	local id = rel:GetAttribute(idAttr)
	while id == nil do
		rel:GetAttributeChangedSignal(idAttr):Wait()
		id = rel:GetAttribute(idAttr)
	end
	if type(id) ~= "number" or id < 1 or id > 255 or id ~= math.floor(id) then
		runtime._eventsByName[name] = nil
		error(`Celer: invalid server event id for '{name}'`)
	end
	local serverHash = rel:GetAttribute("H_" .. escaped)
	if serverHash ~= argsHash then
		local message = `Celer: schema mismatch for event '{name}' (server {tostring(serverHash)}, client {argsHash})`
		runtime._eventsByName[name] = nil
		refuse(ev, message)
		runtime._eventsById[id] = ev
		scheduleClientDrain(runtime)
		error(message)
	end

	ev._id = id
	runtime._eventsById[id] = ev
	makeClientFire(runtime, ev)
	scheduleClientDrain(runtime)
	return ev
end

return Protocol
