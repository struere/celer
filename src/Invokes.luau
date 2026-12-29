--!native
--!optimize 2
-- Remote function invokes (15-bit request ids, 0x8000 reply bit, eventId 0 sentinel,
-- per-player server pending maps, timeouts, and PlayerRemoving cleanup).

local Config = require(script.Parent.Config)

local Invokes = {}

local readu16 = buffer.readu16
local band = bit32.band
local bor = bit32.bor
local btest = bit32.btest

local MAX_REQ_ID = 32767
local REPLY_BIT = 0x8000

local taskSpawn = if type(task) == "table" and type(task.spawn) == "function" then task.spawn else coroutine.resume :: any
local taskDelay = if type(task) == "table" and type(task.delay) == "function" then task.delay else nil
-- Timers are made on Celer's own thread, so one still runs (and releases its
-- pending entry) after the caller's script is destroyed.
local Signal = require(script.Parent.Signal)
local runOwned = Signal._runOwned
local errorHandler = Signal._errorHandler
local warnFn = Signal._warnFn
local taskCancel = if type(task) == "table" and type(task.cancel) == "function" then task.cancel else nil

-- How a pending invoke ended. Set on the entry before its thread resumes, so
-- Invoke* keeps returning the bare results (nothing on failure) while
-- TryInvoke* can tell the cases apart.
local STATUS_SUCCESS = 1
local STATUS_TIMEOUT = 2
local STATUS_PLAYER_LEFT = 3
local STATUS_REMOTE_FAILED = 4

local FAILURES = {
	[STATUS_TIMEOUT] = table.freeze({ Success = false, Reason = "Timeout" }),
	[STATUS_PLAYER_LEFT] = table.freeze({ Success = false, Reason = "PlayerLeft" }),
	[STATUS_REMOTE_FAILED] = table.freeze({ Success = false, Reason = "RemoteFailed" }),
}

local SuccessMethods = {}
SuccessMethods.__index = SuccessMethods

function SuccessMethods.Unpack(self: any): ...any
	return table.unpack(self, 1, self.Count)
end

local function makeSuccess(...: any): any
	local result = table.pack(...)
	result.Count = result.n
	result.n = nil
	result.Success = true
	return table.freeze(setmetatable(result, SuccessMethods))
end

-- Ends a pending invoke: removes it from its map, stops its timer, records why
-- and resumes the caller with the results (if any).
local function settleEntry(pendingMap: { [number]: any }, reqId: number, entry: any, status: number, ...: any)
	if pendingMap[reqId] == entry then
		pendingMap[reqId] = nil
	end
	if entry.status ~= nil then
		return
	end
	entry.status = status
	if entry.timer ~= nil and taskCancel ~= nil then
		pcall(taskCancel, entry.timer)
	end
	entry.timer = nil
	-- The caller's script may have been destroyed, or the thread cancelled,
	-- while it waited: a dead thread cannot be resumed, and trying would raise
	-- inside packet dispatch.
	if coroutine.status(entry.thread) == "suspended" then
		taskSpawn(entry.thread, ...)
	end
end

local function noopEncode(_buf: buffer, off: number): number
	return off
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

local function getTargetReliableQueue(runtime: any, player: any): any
	local q = if runtime.isServer then runtime._getPlayerQueues(runtime, player).reliable else runtime._clientReliable
	q.maxPacketSize = Config.MaxPacketSize
	return q
end

local function sendFailureSentinel(runtime: any, player: any, reqId: number)
	if runtime.isServer and isPlayerRemoved(runtime, player) then
		return
	end
	local q = getTargetReliableQueue(runtime, player)
	q:writeFixed(0, bor(reqId, REPLY_BIT), 0, false, noopEncode)
	if runtime._hbConn == nil then
		runtime._ensureHeartbeat(runtime)
	end
end

local function allocReqId(pendingMap: { [number]: any }, cursor: number): (number, number)
	local id = cursor
	for _ = 1, MAX_REQ_ID do
		if pendingMap[id] == nil then
			local nextCursor = if id >= MAX_REQ_ID then 1 else id + 1
			return id, nextCursor
		end
		id = if id >= MAX_REQ_ID then 1 else id + 1
	end
	error("Celer: maximum concurrent pending invokes (32767) exceeded")
end

function Invokes.initRuntime(runtime: any)
	runtime._pendingServerInvokes = {}
	runtime._serverReqCursors = {}
	runtime._pendingClientInvokes = {}
	runtime._clientReqCursor = 1
end

function Invokes.onPlayerRemoving(runtime: any, player: any)
	local pendingMap = runtime._pendingServerInvokes[player]
	runtime._pendingServerInvokes[player] = nil
	runtime._serverReqCursors[player] = nil
	if pendingMap ~= nil then
		for reqId, entry in pendingMap do
			settleEntry(pendingMap, reqId, entry, STATUS_PLAYER_LEFT)
		end
	end
end

-- Fails every invoke waiting on `ev` (used when the client refuses the event:
-- its replies can no longer be decoded).
function Invokes.failEvent(runtime: any, ev: any)
	if runtime.isServer or ev._id == nil then
		return
	end
	local pendingMap = runtime._pendingClientInvokes
	local matched = {}
	for reqId, entry in pendingMap do
		if entry.eventId == ev._id then
			matched[reqId] = entry
		end
	end
	for reqId, entry in matched do
		settleEntry(pendingMap, reqId, entry, STATUS_REMOTE_FAILED)
	end
end

function Invokes.handleFailureSentinel(runtime: any, player: any, buf: buffer, offset: number, limit: number): number
	if offset + 2 > limit then
		error("Celer: failure sentinel underrun")
	end
	local reqHeader = readu16(buf, offset)
	local nextOff = offset + 2
	if btest(reqHeader, REPLY_BIT) then
		local reqId = band(reqHeader, 0x7FFF)
		local pendingMap = if runtime.isServer
			then runtime._pendingServerInvokes[player]
			else runtime._pendingClientInvokes
		if pendingMap ~= nil then
			local entry = pendingMap[reqId]
			if entry ~= nil then
				settleEntry(pendingMap, reqId, entry, STATUS_REMOTE_FAILED)
			end
		end
	end
	return nextOff
end

local function invokePlayerProblem(runtime: any, player: any, method: string): string?
	if player == nil then
		return `Celer: {method} expected a Player, got nil`
	end
	if runtime._removedPlayers[player] then
		return nil
	end
	local t = typeof(player)
	if t == "Instance" then
		if not player:IsA("Player") then
			return `Celer: {method} expected a Player, got {player.ClassName}`
		end
	elseif t ~= "table" or typeof(game) == "Instance" then
		return `Celer: {method} expected a Player, got {t}`
	end
	return nil
end

local function finishReply(
	runtime: any,
	ev: any,
	player: any,
	reqId: number,
	ok: boolean,
	...: any
)
	if not ok then
		local err = ...
		warnFn(`Celer: invoke handler error for '{ev._name}':\n{tostring(err)}`)
		sendFailureSentinel(runtime, player, reqId)
		return
	end
	if runtime.isServer and isPlayerRemoved(runtime, player) then
		return
	end

	local respCodec = ev._respCodec
	local q = getTargetReliableQueue(runtime, player)
	local replyHeader = bor(reqId, REPLY_BIT)
	local fixedSize = respCodec.fixedSize
	local hasInstance = respCodec.hasInstance
	local enc = respCodec.encode
	local eventId = ev._id

	local encOk: boolean, encErr: any
	if fixedSize ~= nil then
		encOk, encErr = pcall(q.writeFixed, q, eventId, replyHeader, fixedSize, hasInstance, enc, ...)
	else
		encOk, encErr = pcall(q.writeVar, q, eventId, replyHeader, enc, ...)
	end
	if not encOk then
		warnFn(`Celer: failed to encode invoke reply for '{ev._name}': {tostring(encErr)}`)
		sendFailureSentinel(runtime, player, reqId)
	elseif runtime._hbConn == nil then
		runtime._ensureHeartbeat(runtime)
	end
end

local function runRequestHandler(runtime: any, ev: any, player: any, reqId: number, handler: (...any) -> ...any, ...: any)
	if runtime.isServer then
		finishReply(runtime, ev, player, reqId, xpcall(handler, errorHandler, player, ...))
	else
		finishReply(runtime, ev, player, reqId, xpcall(handler, errorHandler, ...))
	end
end

local function completePendingReply(
	runtime: any,
	ev: any,
	player: any,
	reqId: number,
	...: any
)
	local pendingMap = if runtime.isServer
		then runtime._pendingServerInvokes[player]
		else runtime._pendingClientInvokes
	if pendingMap == nil then
		return
	end
	local entry = pendingMap[reqId]
	if entry ~= nil and entry.eventId == ev._id then
		settleEntry(pendingMap, reqId, entry, STATUS_SUCCESS, ...)
	end
end

local function replyTail(runtime: any, ev: any, player: any, reqId: number, o: number, ...: any): number
	completePendingReply(runtime, ev, player, reqId, ...)
	return o
end

local function reqTail(runtime: any, ev: any, player: any, reqId: number, handler: (...any) -> ...any, o: number, ...: any): number
	taskSpawn(runRequestHandler, runtime, ev, player, reqId, handler, ...)
	return o
end

function Invokes.dispatchCall(
	runtime: any,
	ev: any,
	player: any,
	buf: buffer,
	offset: number,
	limit: number,
	instances: { any }?,
	allowed: boolean
): number
	if offset + 2 > limit then
		error("Celer: function header underrun")
	end
	local reqHeader = readu16(buf, offset)
	offset += 2
	local reqId = band(reqHeader, 0x7FFF)

	if btest(reqHeader, REPLY_BIT) then
		local respCodec = ev._respCodec
		local argCount = respCodec.argCount
		local dec = respCodec.decode
		if argCount == 0 then
			offset = dec(buf, offset, limit, instances)
			completePendingReply(runtime, ev, player, reqId)
		elseif argCount == 1 then
			local r1
			offset, r1 = dec(buf, offset, limit, instances)
			completePendingReply(runtime, ev, player, reqId, r1)
		elseif argCount == 2 then
			local r1, r2
			offset, r1, r2 = dec(buf, offset, limit, instances)
			completePendingReply(runtime, ev, player, reqId, r1, r2)
		elseif argCount == 3 then
			local r1, r2, r3
			offset, r1, r2, r3 = dec(buf, offset, limit, instances)
			completePendingReply(runtime, ev, player, reqId, r1, r2, r3)
		else
			return replyTail(runtime, ev, player, reqId, dec(buf, offset, limit, instances))
		end
		return offset
	end

	-- Incoming request
	local argsCodec = ev._argsCodec
	local argCount = argsCodec.argCount
	local dec = argsCodec.decode
	local handler = if runtime.isServer then ev.OnServerInvoke else ev.OnClientInvoke
	local canRun = allowed and type(handler) == "function"

	if argCount == 0 then
		offset = dec(buf, offset, limit, instances)
		if canRun then
			taskSpawn(runRequestHandler, runtime, ev, player, reqId, handler)
		else
			sendFailureSentinel(runtime, player, reqId)
		end
	elseif argCount == 1 then
		local a1
		offset, a1 = dec(buf, offset, limit, instances)
		if canRun then
			taskSpawn(runRequestHandler, runtime, ev, player, reqId, handler, a1)
		else
			sendFailureSentinel(runtime, player, reqId)
		end
	elseif argCount == 2 then
		local a1, a2
		offset, a1, a2 = dec(buf, offset, limit, instances)
		if canRun then
			taskSpawn(runRequestHandler, runtime, ev, player, reqId, handler, a1, a2)
		else
			sendFailureSentinel(runtime, player, reqId)
		end
	elseif argCount == 3 then
		local a1, a2, a3
		offset, a1, a2, a3 = dec(buf, offset, limit, instances)
		if canRun then
			taskSpawn(runRequestHandler, runtime, ev, player, reqId, handler, a1, a2, a3)
		else
			sendFailureSentinel(runtime, player, reqId)
		end
	else
		if canRun then
			return reqTail(runtime, ev, player, reqId, handler, dec(buf, offset, limit, instances))
		end
		offset = dec(buf, offset, limit, instances)
		sendFailureSentinel(runtime, player, reqId)
	end
	return offset
end

function Invokes.makeDispatch(runtime: any, ev: any)
	return function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, allowed: boolean): number
		return Invokes.dispatchCall(runtime, ev, player, buf, offset, limit, instances, allowed)
	end
end

-- Sends the request and registers the pending entry; the caller then yields.
-- Returns nil when the target player has already left (nothing is sent).
local function beginInvoke(runtime: any, ev: any, player: any, ...: any): any
	local isServer = runtime.isServer
	if isServer then
		if isPlayerRemoved(runtime, player) then
			return nil
		end
	end

	local pendingMap: { [number]: any }
	local reqId: number
	if isServer then
		pendingMap = runtime._pendingServerInvokes[player]
		if pendingMap == nil then
			pendingMap = {}
			runtime._pendingServerInvokes[player] = pendingMap
		end
		local nextCur
		reqId, nextCur = allocReqId(pendingMap, runtime._serverReqCursors[player] or 1)
		runtime._serverReqCursors[player] = nextCur
	else
		pendingMap = runtime._pendingClientInvokes
		local nextCur
		reqId, nextCur = allocReqId(pendingMap, runtime._clientReqCursor)
		runtime._clientReqCursor = nextCur
	end

	local argsCodec = ev._argsCodec
	local q = getTargetReliableQueue(runtime, player)
	if argsCodec.fixedSize ~= nil then
		q:writeFixed(ev._id, reqId, argsCodec.fixedSize, argsCodec.hasInstance, argsCodec.encode, ...)
	else
		q:writeVar(ev._id, reqId, argsCodec.encode, ...)
	end
	if isServer and (isPlayerRemoved(runtime, player) or runtime._pendingServerInvokes[player] ~= pendingMap) then
		return nil
	end
	if runtime._hbConn == nil then
		runtime._ensureHeartbeat(runtime)
	end

	local entry = {
		thread = coroutine.running(),
		eventId = ev._id,
		timer = nil :: any,
		status = nil :: number?,
	}
	pendingMap[reqId] = entry

	local timeout = ev._responseTimeout or Config.DefaultResponseTimeout
	if taskDelay ~= nil then
		entry.timer = runOwned(taskDelay, timeout, function()
			entry.timer = nil
			if pendingMap[reqId] == entry then
				if entry.status == nil and runtime._stats ~= nil then
					runtime._stats.InvokeTimeouts += 1
				end
				settleEntry(pendingMap, reqId, entry, STATUS_TIMEOUT)
			end
		end)
	end
	return entry
end

local function performInvoke(runtime: any, ev: any, player: any, ...: any)
	if beginInvoke(runtime, ev, player, ...) == nil then
		return
	end
	return coroutine.yield()
end

local function finishTry(entry: any, ...: any): any
	local status = entry.status
	if status == STATUS_SUCCESS then
		return makeSuccess(...)
	end
	return FAILURES[status] or FAILURES[STATUS_REMOTE_FAILED]
end

local function performTryInvoke(runtime: any, ev: any, player: any, ...: any): any
	local entry = beginInvoke(runtime, ev, player, ...)
	if entry == nil then
		return FAILURES[STATUS_PLAYER_LEFT]
	end
	return finishTry(entry, coroutine.yield())
end

function Invokes.attachMethods(runtime: any, ev: any)
	local argCount = ev._argsCodec.argCount
	if runtime.isServer then
		ev.OnServerInvoke = nil
		ev.FireClient = nil
		ev.FireClients = nil
		ev.FireAllClients = nil
		ev.FireAllExcept = nil
		if argCount == 0 then
			ev.InvokeClient = function(self: any, player: any)
				local problem = invokePlayerProblem(runtime, player, "InvokeClient")
				if problem ~= nil then
					error(problem, 2)
				end
				return performInvoke(runtime, self, player)
			end
		elseif argCount == 1 then
			ev.InvokeClient = function(self: any, player: any, a1: any)
				local problem = invokePlayerProblem(runtime, player, "InvokeClient")
				if problem ~= nil then
					error(problem, 2)
				end
				return performInvoke(runtime, self, player, a1)
			end
		elseif argCount == 2 then
			ev.InvokeClient = function(self: any, player: any, a1: any, a2: any)
				local problem = invokePlayerProblem(runtime, player, "InvokeClient")
				if problem ~= nil then
					error(problem, 2)
				end
				return performInvoke(runtime, self, player, a1, a2)
			end
		elseif argCount == 3 then
			ev.InvokeClient = function(self: any, player: any, a1: any, a2: any, a3: any)
				local problem = invokePlayerProblem(runtime, player, "InvokeClient")
				if problem ~= nil then
					error(problem, 2)
				end
				return performInvoke(runtime, self, player, a1, a2, a3)
			end
		else
			ev.InvokeClient = function(self: any, player: any, ...: any)
				local problem = invokePlayerProblem(runtime, player, "InvokeClient")
				if problem ~= nil then
					error(problem, 2)
				end
				return performInvoke(runtime, self, player, ...)
			end
		end
		ev.TryInvokeClient = function(self: any, player: any, ...: any)
			local problem = invokePlayerProblem(runtime, player, "TryInvokeClient")
			if problem ~= nil then
				error(problem, 2)
			end
			return performTryInvoke(runtime, self, player, ...)
		end
		return
	end

	ev.OnClientInvoke = nil
	ev.FireServer = nil
	if argCount == 0 then
		ev.InvokeServer = function(self: any)
			return performInvoke(runtime, self, nil)
		end
	elseif argCount == 1 then
		ev.InvokeServer = function(self: any, a1: any)
			return performInvoke(runtime, self, nil, a1)
		end
	elseif argCount == 2 then
		ev.InvokeServer = function(self: any, a1: any, a2: any)
			return performInvoke(runtime, self, nil, a1, a2)
		end
	elseif argCount == 3 then
		ev.InvokeServer = function(self: any, a1: any, a2: any, a3: any)
			return performInvoke(runtime, self, nil, a1, a2, a3)
		end
	else
		ev.InvokeServer = function(self: any, ...: any)
			return performInvoke(runtime, self, nil, ...)
		end
	end
	ev.TryInvokeServer = function(self: any, ...: any)
		return performTryInvoke(runtime, self, nil, ...)
	end
end

return Invokes
