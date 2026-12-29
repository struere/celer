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
local readu16 = buffer.readu16
local bufLen = buffer.len
local btest = bit32.btest

local qWriteSized1 = Queue.writeSized1
local qWriteVar1 = Queue.writeVar1
local qWriteVar = Queue.writeVar
local qAppendCopy = Queue.appendCopy
local qTryFlush = Queue.tryFlush

local spawnListener = Signal._spawn
local errorHandler = Signal._errorHandler
-- Connections and timers Celer keeps for itself are made on its own thread, so
-- they do not die with the script that happened to trigger them.
local runOwned = Signal._runOwned
local warnFn = Signal._warnFn

local clock = os.clock
local taskSpawn = if type(task) == "table" and type(task.spawn) == "function" then task.spawn else coroutine.resume :: any
local taskDefer = if type(task) == "table" and type(task.defer) == "function" then task.defer else nil
local taskDelay = if type(task) == "table" and type(task.delay) == "function" then task.delay else nil
local taskCancel = if type(task) == "table" and type(task.cancel) == "function" then task.cancel else nil

local ensureHeartbeat: (runtime: any) -> ()

local function escapeAttrName(name: string): string
	return (string.gsub(name, "[^%w]", function(ch: string): string
		return string.format("_%02X", string.byte(ch))
	end))
end

local VALID_FAST_PATH_MODES = { auto = true, string = true, loop = true }
local VALID_BOOL_DEC_MODES = { auto = true, rows = true, btest = true }
local VALID_BOOL_ENC_MODES = { auto = true, tree = true, branch = true }
local VALID_U8_ENC_MODES = { auto = true, char = true, lut = true, loop = true }

local function numberProblem(val: any, name: string, minVal: number, strictGreater: boolean?, allowInf: boolean?): string?
	if type(val) ~= "number" or val ~= val or (not allowInf and val == math.huge) then
		return if allowInf
			then `Celer: Config.{name} must be a number`
			else `Celer: Config.{name} must be a finite number`
	end
	if if strictGreater then val <= minVal else val < minVal then
		local req = if strictGreater then `> {minVal}` else `>= {minVal}`
		return `Celer: Config.{name} must be {req}, got {val}`
	end
	return nil
end

local function configProblem(cfg: any): string?
	local problem = numberProblem(cfg.MaxStringLength, "MaxStringLength", 0, false, true)
		or numberProblem(cfg.MaxBufferLength, "MaxBufferLength", 0, false, true)
		or numberProblem(cfg.MaxArrayLength, "MaxArrayLength", 0, false, true)
		or numberProblem(cfg.MaxMapLength, "MaxMapLength", 0, false, true)
		or numberProblem(cfg.MaxInstancesPerPacket, "MaxInstancesPerPacket", 0, false, true)
		or numberProblem(cfg.MaxPacketSize, "MaxPacketSize", 0, true)
		or numberProblem(cfg.MaxUnreliablePacketSize, "MaxUnreliablePacketSize", 0, true)
		or numberProblem(cfg.MaxCallsPerFrame, "MaxCallsPerFrame", 0, true, true)
		or (if cfg.MaxBytesPerFrame ~= nil then numberProblem(cfg.MaxBytesPerFrame, "MaxBytesPerFrame", 0, true, true) else nil)
		or numberProblem(cfg.MaxEarlyQueueSeconds, "MaxEarlyQueueSeconds", 0, false, true)
		or numberProblem(cfg.DefaultResponseTimeout, "DefaultResponseTimeout", 0, true)
		or numberProblem(cfg.InitialQueueCapacity, "InitialQueueCapacity", 0)
		or numberProblem(cfg.LargeBufferThreshold, "LargeBufferThreshold", 0)
		or numberProblem(cfg.IdleReleaseFrames, "IdleReleaseFrames", 0, false, true)
		or numberProblem(cfg.MaxSchemaDepth, "MaxSchemaDepth", 1)
		or numberProblem(cfg.MaxAnyNodes, "MaxAnyNodes", 1, false, true)
	if problem ~= nil then
		return problem
	end
	if not VALID_FAST_PATH_MODES[cfg.FastPathMode] then
		return `Celer: Config.FastPathMode must be "auto", "string", or "loop", got {tostring(cfg.FastPathMode)}`
	end
	if not VALID_BOOL_DEC_MODES[cfg.BoolDecodeMode] then
		return `Celer: Config.BoolDecodeMode must be "auto", "rows", or "btest", got {tostring(cfg.BoolDecodeMode)}`
	end
	if not VALID_BOOL_ENC_MODES[cfg.BoolEncodeMode] then
		return `Celer: Config.BoolEncodeMode must be "auto", "tree", or "branch", got {tostring(cfg.BoolEncodeMode)}`
	end
	if not VALID_U8_ENC_MODES[cfg.U8EncodeMode] then
		return `Celer: Config.U8EncodeMode must be "auto", "char", "lut", or "loop", got {tostring(cfg.U8EncodeMode)}`
	end
	if type(cfg.KeepSchemas) ~= "boolean" then
		return `Celer: Config.KeepSchemas must be a boolean, got {typeof(cfg.KeepSchemas)}`
	end
	if cfg.CompiledCodecs ~= nil and type(cfg.CompiledCodecs) ~= "table" then
		return `Celer: Config.CompiledCodecs must be a table or nil, got {typeof(cfg.CompiledCodecs)}`
	end
	return nil
end

local function playerProblem(player: any, method: string): string?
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

local function clientListProblem(runtime: any, targets: any): string?
	if type(targets) ~= "table" then
		return `Celer: FireClients expected a table of Players, got {typeof(targets)}`
	end
	local queues = runtime._playerQueues
	for i = 1, #targets do
		local p = targets[i]
		if p ~= nil and queues[p] == nil then
			local problem = playerProblem(p, "FireClients")
			if problem ~= nil then
				return problem
			end
		end
	end
	return nil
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

local function makeReliableQueue(runtime: any): any
	return Queue.new(
		Config.MaxPacketSize,
		Config.InitialQueueCapacity,
		Config.LargeBufferThreshold,
		Config.IdleReleaseFrames,
		runtime._onLargeGrowth
	)
end

local function makeUnreliableQueue(runtime: any): any
	return Queue.new(
		Config.MaxUnreliablePacketSize,
		math.min(Config.InitialQueueCapacity, Config.MaxUnreliablePacketSize),
		Config.LargeBufferThreshold,
		Config.IdleReleaseFrames,
		runtime._onLargeGrowth
	)
end

local function makePlayerQueues(runtime: any): { reliable: any, unreliable: any? }
	return {
		reliable = makeReliableQueue(runtime),
		unreliable = nil,
	}
end

local function getPlayerQueues(runtime: any, player: any): { reliable: any, unreliable: any? }
	local map = runtime._playerQueues
	local entry = map[player]
	if entry == nil then
		entry = makePlayerQueues(runtime)
		map[player] = entry
	end
	return entry
end

local function serverQueueForWrite(runtime: any, player: any, isUnreliable: boolean, method: string): (any, string?)
	local pq = runtime._playerQueues[player]
	if pq == nil then
		if runtime._removedPlayers[player] then
			return nil, nil
		end
		local problem = playerProblem(player, method)
		if problem ~= nil then
			return nil, problem
		end
		if typeof(player) == "Instance" and player.Parent == nil then
			return nil, nil
		end
		pq = makePlayerQueues(runtime)
		runtime._playerQueues[player] = pq
	elseif isPlayerRemoved(runtime, player) then
		return nil, nil
	end
	if isUnreliable then
		local q = pq.unreliable
		if q == nil then
			q = makeUnreliableQueue(runtime)
			pq.unreliable = q
		end
		q.maxPacketSize = Config.MaxUnreliablePacketSize
		return q
	end
	local q = pq.reliable
	q.maxPacketSize = Config.MaxPacketSize
	return q
end

local function checkRateLimitAt(runtime: any, ev: any, player: any, now: number): boolean
	local maxCalls = ev._rateMax
	if maxCalls == nil then
		return true
	end
	local buckets = ev._rateBuckets
	local entry = buckets[player]
	if entry == nil or (now - entry.start) >= ev._rateWindow then
		if entry == nil then
			buckets[player] = { start = now, count = 1 }
		else
			entry.start = now
			entry.count = 1
		end
		if maxCalls >= 1 then
			return true
		end
		runtime._stats.RateLimited += 1
		return false
	end
	if entry.count >= maxCalls then
		runtime._stats.RateLimited += 1
		return false
	end
	entry.count += 1
	return true
end

local function prepareRateRun(ev: any, player: any, now: number, runCount: number): (number, any, any)
	local maxCalls = ev._rateMax
	local buckets = ev._rateBuckets
	local entry = buckets[player]
	if entry == nil or (now - entry.start) >= ev._rateWindow then
		if maxCalls < 1 then
			return 0, buckets, nil
		end
		if entry == nil then
			entry = { start = now, count = 0 }
			buckets[player] = entry
		else
			entry.start = now
			entry.count = 0
		end
	elseif maxCalls < 1 or entry.count >= maxCalls then
		return 0, buckets, entry
	end
	local room = math.ceil(maxCalls - entry.count)
	local allowN = if room < runCount then room else runCount
	return allowN, buckets, entry
end

-- Where a call just written to `q` can be copied from, for the next recipient:
-- its argument bytes' length, the Instances held before it, and how many it
-- added. `lastEnd` and `held` are the queue's offset and side-list size before
-- the write. The arguments follow the header of the run this call opened, or the
-- last call of the run it joined. The first call of a packet has an empty side
-- list before it.
local function copySource(q: any, lastEnd: number, held: number, hasInstance: boolean): (number, number, number)
	local srcLen = q.offset - (if q._runCount == 1 then q._runCountOff + 1 else lastEnd)
	local srcBase = if q.callCount == 1 then 0 else held
	local instCount = if hasInstance then #q.instances - srcBase else 0
	return srcLen, srcBase, instCount
end

local function makeServerFires(runtime: any, ev: any)
	local tuple = ev._argsCodec
	local argCount = tuple.argCount
	local encode = tuple.encode
	local fixedSize = tuple.fixedSize
	local qWriteFixed = if fixedSize ~= nil then Queue.fixedWriter(tuple) else nil
	local hasInstance = tuple.hasInstance
	local isUnreliable = ev._isUnreliable
	local eventId = ev._id
	local Players = runtime._Players
	local codec1 = if argCount == 1 and fixedSize == nil then tuple.codecs[1] else nil
	local enc1 = if codec1 ~= nil then codec1.encode else nil
	local sizeFn1 = if codec1 ~= nil then codec1.sizeFn else nil
	-- A fixed-size event of up to five arguments has a writer that takes them as
	-- parameters, so its fires never pack them into a vararg.
	local directFixed = fixedSize ~= nil and argCount <= 5

	local function writeOne(player: any, ...: any): ...string?
		if player == nil then
			return "Celer: FireClient expected a Player, got nil"
		end
		local q, problem = serverQueueForWrite(runtime, player, isUnreliable, "FireClient")
		if q == nil then
			return problem
		end
		if fixedSize ~= nil then
			qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, ...)
		else
			qWriteVar(q, eventId, nil, encode, ...)
		end
		if runtime._hbConn == nil then
			ensureHeartbeat(runtime)
		end
	end

	local function writeOneFixed(player: any, a1: any, a2: any, a3: any, a4: any, a5: any): ...string?
		if player == nil then
			return "Celer: FireClient expected a Player, got nil"
		end
		local q, problem = serverQueueForWrite(runtime, player, isUnreliable, "FireClient")
		if q == nil then
			return problem
		end
		qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, a1, a2, a3, a4, a5)
		if runtime._hbConn == nil then
			ensureHeartbeat(runtime)
		end
	end

	local function writeOne1(player: any, a1: any): ...string?
		if player == nil then
			return "Celer: FireClient expected a Player, got nil"
		end
		local q, problem = serverQueueForWrite(runtime, player, isUnreliable, "FireClient")
		if q == nil then
			return problem
		end
		if sizeFn1 ~= nil and not hasInstance then
			qWriteSized1(q, eventId, sizeFn1, enc1, a1)
		else
			qWriteVar1(q, eventId, enc1, hasInstance, a1)
		end
		if runtime._hbConn == nil then
			ensureHeartbeat(runtime)
		end
	end

	-- Encodes the call into the first recipient's queue; the others copy its
	-- argument bytes, so a broadcast encodes once. A call holding Instances is
	-- encoded again for a recipient whose side list would number them
	-- differently. Nothing is kept between calls.
	local function fireTargets(targets: { any }, skipPlayer: any, ...: any): ...string?
		if type(targets) ~= "table" then
			return `Celer: FireClients expected a table of Players, got {typeof(targets)}`
		end
		local srcBuf: buffer? = nil
		local srcOff, srcLen = 0, 0
		local srcInsts: any = nil
		local srcBase, instCount = 0, 0
		local count = #targets
		local wrote = false
		for i = 1, count do
			local p = targets[i]
			if p ~= skipPlayer and p ~= nil then
				local q, problem = serverQueueForWrite(runtime, p, isUnreliable, "FireClients")
				if q == nil then
					if problem ~= nil then
						return problem
					end
					continue
				end
				if srcBuf == nil or not qAppendCopy(q, eventId, srcBuf, srcOff, srcLen, srcInsts, srcBase, instCount) then
					local lastEnd, held = q.offset, #q.instances
					if fixedSize ~= nil then
						qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, ...)
					elseif sizeFn1 ~= nil and not hasInstance then
						qWriteSized1(q, eventId, sizeFn1, enc1, ...)
					elseif enc1 ~= nil then
						qWriteVar1(q, eventId, enc1, hasInstance, ...)
					else
						qWriteVar(q, eventId, nil, encode, ...)
					end
					if not wrote then
						wrote = true
						if runtime._hbConn == nil then
							ensureHeartbeat(runtime)
						end
					end
					if i == count then
						break -- Nobody is left to copy it for.
					end
					srcLen, srcBase, instCount = copySource(q, lastEnd, held, hasInstance)
				end
				-- Copy from the newest one: `targets` may name a player twice, and
				-- a queue's older bytes can move when it is written again.
				srcBuf = q.buf
				srcOff = q.offset - srcLen
				srcInsts = q.instances
			end
		end
	end

	-- fireTargets for a fixed-size event of up to five arguments, which a
	-- writer takes as parameters. The rest of the loop is the same.
	local function fireTargetsFixed(targets: { any }, skipPlayer: any, a1: any, a2: any, a3: any, a4: any, a5: any): ...string?
		if type(targets) ~= "table" then
			return `Celer: FireClients expected a table of Players, got {typeof(targets)}`
		end
		local srcBuf: buffer? = nil
		local srcOff, srcLen = 0, 0
		local srcInsts: any = nil
		local srcBase, instCount = 0, 0
		local count = #targets
		local wrote = false
		for i = 1, count do
			local p = targets[i]
			if p ~= skipPlayer and p ~= nil then
				local q, problem = serverQueueForWrite(runtime, p, isUnreliable, "FireClients")
				if q == nil then
					if problem ~= nil then
						return problem
					end
					continue
				end
				if srcBuf == nil or not qAppendCopy(q, eventId, srcBuf, srcOff, srcLen, srcInsts, srcBase, instCount) then
					local lastEnd, held = q.offset, #q.instances
					qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, a1, a2, a3, a4, a5)
					if not wrote then
						wrote = true
						if runtime._hbConn == nil then
							ensureHeartbeat(runtime)
						end
					end
					if i == count then
						break -- Nobody is left to copy it for.
					end
					srcLen, srcBase, instCount = copySource(q, lastEnd, held, hasInstance)
				end
				-- Copy from the newest one: `targets` may name a player twice, and
				-- a queue's older bytes can move when it is written again.
				srcBuf = q.buf
				srcOff = q.offset - srcLen
				srcInsts = q.instances
			end
		end
	end

	-- The helpers the fires below call: those that take the arguments as
	-- parameters where the event allows it.
	local write = if directFixed then writeOneFixed else writeOne
	local fire = if directFixed then fireTargetsFixed else fireTargets

	if argCount == 0 then
		ev.FireClient = function(_self: any, player: any)
			local problem = write(player)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireClients = function(_self: any, players: { any })
			local problem = clientListProblem(runtime, players) or fire(players, nil)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllClients = function(_self: any)
			local problem = fire(Players:GetPlayers(), nil)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any)
			local problem = fire(Players:GetPlayers(), exceptPlayer)
			if problem ~= nil then
				error(problem, 2)
			end
		end
	elseif argCount == 1 then
		if fixedSize == nil then
			ev.FireClient = function(_self: any, player: any, a1: any)
				local problem = writeOne1(player, a1)
				if problem ~= nil then
					error(problem, 2)
				end
			end
		else
			ev.FireClient = function(_self: any, player: any, a1: any)
				local problem = write(player, a1)
				if problem ~= nil then
					error(problem, 2)
				end
			end
		end
		ev.FireClients = function(_self: any, players: { any }, a1: any)
			local problem = clientListProblem(runtime, players) or fire(players, nil, a1)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllClients = function(_self: any, a1: any)
			local problem = fire(Players:GetPlayers(), nil, a1)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, a1: any)
			local problem = fire(Players:GetPlayers(), exceptPlayer, a1)
			if problem ~= nil then
				error(problem, 2)
			end
		end
	elseif argCount == 2 then
		ev.FireClient = function(_self: any, player: any, a1: any, a2: any)
			local problem = write(player, a1, a2)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireClients = function(_self: any, players: { any }, a1: any, a2: any)
			local problem = clientListProblem(runtime, players) or fire(players, nil, a1, a2)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllClients = function(_self: any, a1: any, a2: any)
			local problem = fire(Players:GetPlayers(), nil, a1, a2)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, a1: any, a2: any)
			local problem = fire(Players:GetPlayers(), exceptPlayer, a1, a2)
			if problem ~= nil then
				error(problem, 2)
			end
		end
	elseif argCount == 3 then
		ev.FireClient = function(_self: any, player: any, a1: any, a2: any, a3: any)
			local problem = write(player, a1, a2, a3)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireClients = function(_self: any, players: { any }, a1: any, a2: any, a3: any)
			local problem = clientListProblem(runtime, players) or fire(players, nil, a1, a2, a3)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllClients = function(_self: any, a1: any, a2: any, a3: any)
			local problem = fire(Players:GetPlayers(), nil, a1, a2, a3)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, a1: any, a2: any, a3: any)
			local problem = fire(Players:GetPlayers(), exceptPlayer, a1, a2, a3)
			if problem ~= nil then
				error(problem, 2)
			end
		end
	elseif directFixed and argCount == 4 then
		ev.FireClient = function(_self: any, player: any, a1: any, a2: any, a3: any, a4: any)
			local problem = writeOneFixed(player, a1, a2, a3, a4)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireClients = function(_self: any, players: { any }, a1: any, a2: any, a3: any, a4: any)
			local problem = clientListProblem(runtime, players) or fireTargetsFixed(players, nil, a1, a2, a3, a4)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllClients = function(_self: any, a1: any, a2: any, a3: any, a4: any)
			local problem = fireTargetsFixed(Players:GetPlayers(), nil, a1, a2, a3, a4)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, a1: any, a2: any, a3: any, a4: any)
			local problem = fireTargetsFixed(Players:GetPlayers(), exceptPlayer, a1, a2, a3, a4)
			if problem ~= nil then
				error(problem, 2)
			end
		end
	elseif directFixed and argCount == 5 then
		ev.FireClient = function(_self: any, player: any, a1: any, a2: any, a3: any, a4: any, a5: any)
			local problem = writeOneFixed(player, a1, a2, a3, a4, a5)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireClients = function(_self: any, players: { any }, a1: any, a2: any, a3: any, a4: any, a5: any)
			local problem = clientListProblem(runtime, players) or fireTargetsFixed(players, nil, a1, a2, a3, a4, a5)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllClients = function(_self: any, a1: any, a2: any, a3: any, a4: any, a5: any)
			local problem = fireTargetsFixed(Players:GetPlayers(), nil, a1, a2, a3, a4, a5)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, a1: any, a2: any, a3: any, a4: any, a5: any)
			local problem = fireTargetsFixed(Players:GetPlayers(), exceptPlayer, a1, a2, a3, a4, a5)
			if problem ~= nil then
				error(problem, 2)
			end
		end
	else
		ev.FireClient = function(_self: any, player: any, ...: any)
			local problem = writeOne(player, ...)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireClients = function(_self: any, players: { any }, ...: any)
			local problem = clientListProblem(runtime, players) or fireTargets(players, nil, ...)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllClients = function(_self: any, ...: any)
			local problem = fireTargets(Players:GetPlayers(), nil, ...)
			if problem ~= nil then
				error(problem, 2)
			end
		end
		ev.FireAllExcept = function(_self: any, exceptPlayer: any, ...: any)
			local problem = fireTargets(Players:GetPlayers(), exceptPlayer, ...)
			if problem ~= nil then
				error(problem, 2)
			end
		end
	end
end

local function makeClientFire(runtime: any, ev: any)
	local tuple = ev._argsCodec
	local argCount = tuple.argCount
	local encode = tuple.encode
	local fixedSize = tuple.fixedSize
	local qWriteFixed = if fixedSize ~= nil then Queue.fixedWriter(tuple) else nil
	local hasInstance = tuple.hasInstance
	local isUnreliable = ev._isUnreliable
	local eventId = ev._id
	local q = if isUnreliable then runtime._clientUnreliable else runtime._clientReliable

	if argCount == 0 then
		if fixedSize ~= nil then
			ev.FireServer = function(_self: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			ev.FireServer = function(_self: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteVar(q, eventId, nil, encode)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		end
	elseif argCount == 1 then
		if fixedSize ~= nil then
			ev.FireServer = function(_self: any, a1: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, a1)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			local codec1 = tuple.codecs[1]
			local enc1 = codec1.encode
			local sizeFn1 = codec1.sizeFn
			if sizeFn1 ~= nil and not hasInstance then
				ev.FireServer = function(_self: any, a1: any)
					q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
					qWriteSized1(q, eventId, sizeFn1, enc1, a1)
					if runtime._hbConn == nil then ensureHeartbeat(runtime) end
				end
			else
				ev.FireServer = function(_self: any, a1: any)
					q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
					qWriteVar1(q, eventId, enc1, hasInstance, a1)
					if runtime._hbConn == nil then ensureHeartbeat(runtime) end
				end
			end
		end
	elseif argCount == 2 then
		if fixedSize ~= nil then
			ev.FireServer = function(_self: any, a1: any, a2: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, a1, a2)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			ev.FireServer = function(_self: any, a1: any, a2: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteVar(q, eventId, nil, encode, a1, a2)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		end
	elseif argCount == 3 then
		if fixedSize ~= nil then
			ev.FireServer = function(_self: any, a1: any, a2: any, a3: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, a1, a2, a3)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			ev.FireServer = function(_self: any, a1: any, a2: any, a3: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteVar(q, eventId, nil, encode, a1, a2, a3)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		end
	else
		if fixedSize ~= nil and argCount == 4 then
			ev.FireServer = function(_self: any, a1: any, a2: any, a3: any, a4: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, a1, a2, a3, a4)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		elseif fixedSize ~= nil and argCount == 5 then
			ev.FireServer = function(_self: any, a1: any, a2: any, a3: any, a4: any, a5: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, a1, a2, a3, a4, a5)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		elseif fixedSize ~= nil then
			ev.FireServer = function(_self: any, ...: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteFixed(q, eventId, nil, fixedSize, hasInstance, encode, ...)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		else
			ev.FireServer = function(_self: any, ...: any)
				q.maxPacketSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
				qWriteVar(q, eventId, nil, encode, ...)
				if runtime._hbConn == nil then ensureHeartbeat(runtime) end
			end
		end
	end
end

local scheduleEarlyExpiry: (runtime: any) -> ()
local scheduleClientDrain: (runtime: any) -> ()

-- Client early-call holding. Each channel keeps its held packets in arrival
-- order (`seq`, stamped when the packet is received), with a packet and a
-- retained-byte budget. Only the head can be in flight (being drained); it is
-- never reordered, evicted for budget, or counted twice. Every removal goes
-- through `removeEarlyAt` so the byte count stays exact.

local EARLY_DEFAULTS = {
	MaxEarlyReliablePackets = 512,
	MaxEarlyReliableBytes = 4194304,
	MaxEarlyUnreliablePackets = 256,
	MaxEarlyUnreliableBytes = 262144,
}

-- A budget must be a finite, non-negative number; anything else falls back to
-- the default so a bad Config value cannot make the queue unbounded.
local function earlyBudget(key: string): number
	local value = (Config :: any)[key]
	if type(value) == "number" and value >= 0 and value < math.huge then
		return math.floor(value)
	end
	return EARLY_DEFAULTS[key]
end

local function earlyLimits(isUnreliable: boolean): (number, number)
	if isUnreliable then
		return earlyBudget("MaxEarlyUnreliablePackets"), earlyBudget("MaxEarlyUnreliableBytes")
	end
	return earlyBudget("MaxEarlyReliablePackets"), earlyBudget("MaxEarlyReliableBytes")
end

local function newEarlyState(queue: { any })
	return {
		queue = queue,
		bytes = 0, -- buffer bytes retained by `queue`
		draining = false,
		drainToken = 0,
		seq = 0, -- last arrival number handed out
		dropped = 0, -- packets refused for budget
		warned = false,
		-- Seconds this channel has spent with a held packet draining, and when
		-- the current drain began (nil when none is). See `heldAge`.
		pausedTotal = 0,
		pauseStart = nil :: number?,
	}
end

local function earlyState(runtime: any, isUnreliable: boolean): any
	return if isUnreliable then runtime._earlyUnrelState else runtime._earlyRelState
end

local function removeEarlyAt(st: any, index: number)
	local entry = table.remove(st.queue, index)
	if entry ~= nil then
		st.bytes -= entry.bytes
		entry.buf = nil
		entry.instances = nil
	end
	if #st.queue == 0 then
		st.bytes = 0
	end
end

-- Packets left the queue by draining or expiry (not for budget): warn again
-- next time it overflows.
local function noteEarlyProgress(st: any)
	if #st.queue == 0 then
		st.warned = false
	end
end

-- Held packets age while they wait for a registration. While a held packet
-- drains, its listeners may yield; time spent waiting on them does not count,
-- up to one more MaxEarlyQueueSeconds, so every held packet still expires.
local function pausedClock(st: any, now: number): number
	local since = st.pauseStart
	return if since ~= nil then st.pausedTotal + (now - since) else st.pausedTotal
end

local function heldAge(st: any, entry: any, now: number): number
	local credit = math.min(pausedClock(st, now) - entry.pausedAt, Config.MaxEarlyQueueSeconds)
	return (now - entry.receivedAt) - credit
end

local function endEarlyPause(st: any, now: number)
	local since = st.pauseStart
	if since ~= nil then
		st.pausedTotal += now - since
		st.pauseStart = nil
	end
end

local function holdEarlyPacket(
	runtime: any,
	isUnreliable: boolean,
	buf: buffer,
	callStartOffset: number,
	remainingCalls: number,
	instances: { any }?,
	receivedAt: number?,
	seq: number
)
	local st = earlyState(runtime, isUnreliable)
	local eq = st.queue
	local size = bufLen(buf)
	local entry = {
		buf = buf,
		offset = callStartOffset,
		remainingCalls = remainingCalls,
		instances = instances,
		receivedAt = receivedAt or clock(),
		seq = seq,
		bytes = size,
		pausedAt = 0, -- the channel's paused clock when held
		inFlight = false,
		detached = false,
	}
	entry.pausedAt = pausedClock(st, entry.receivedAt)
	-- The rest of a packet whose dispatch yielded can be held after later
	-- packets were; put it back in arrival order, but never before the head
	-- being drained.
	local pos = #eq + 1
	while pos > 1 do
		local prev = eq[pos - 1]
		if prev.seq < seq or prev.inFlight then
			break
		end
		pos -= 1
	end
	table.insert(eq, pos, entry)
	st.bytes += size

	-- Over budget: drop the newest packets until this one fits, or until this
	-- one is dropped itself (packets accepted earlier are not evicted for it).
	local maxPackets, maxBytes = earlyLimits(isUnreliable)
	while #eq > maxPackets or st.bytes > maxBytes do
		local last = eq[#eq]
		if last == nil or last.inFlight then
			break
		end
		removeEarlyAt(st, #eq)
		st.dropped += 1
		runtime._stats.EarlyDrops += 1
		if not st.warned then
			st.warned = true
			warnFn(
				`Celer: early-call queue for the {if isUnreliable then "unreliable" else "reliable"} channel is full ({maxPackets} packets, {maxBytes} bytes); dropping newer packets until it drains`
			)
		end
		if last == entry then
			break
		end
	end
	if #eq > 0 then
		scheduleEarlyExpiry(runtime)
	end
end

-- Handing a call to a listener thread costs more than decoding a small one, so
-- a run of calls shares one thread while its listener returns without yielding:
-- the idle worker would have been the same thread each time anyway. `run0`,
-- `run1` and `runN` (two arguments or more) are that thread's loop.
--
-- `st.left` is set once the dispatcher has moved on, which it does when the
-- listener yields: that thread then belongs to the one call it is in, and stops
-- when the call is over. The packet is read from `st`, where it can be let go,
-- so a suspended listener does not keep it alive. Synchronous runs recycle one
-- cleared state table (`freeSt`) for zero per-run allocation.
local SHARED_RUN = 4 -- Shorter runs do not earn back the shared-run setup (M4/SR1).
local freeSt: any = nil

local function run0(st: any)
	local fn, sig, player, isServer, limit, runCount, dec = st.fn, st.sig, st.player, st.isServer, st.limit, st.runCount, st.dec
	local o = st.offset
	for idx = 2, runCount + 1 do
		o = dec(st.buf, o, limit, st.instances)
		st.idx, st.offset, st.inListener = idx, o, true
		if isServer then fn(player) else fn() end
		if st.left then return end
		st.inListener = false
		if sig._singleFn ~= fn then return end
	end
end

local function run0Rate(st: any)
	local fn, sig, player, isServer, limit, allowN, dec = st.fn, st.sig, st.player, st.isServer, st.limit, st.runCount, st.dec
	local ev, buckets, entry = st.ev, st.buckets, st.entry
	local rateMax = ev._rateMax :: number
	local o = st.offset
	for idx = 2, allowN + 1 do
		o = dec(st.buf, o, limit, st.instances)
		entry.count += 1
		st.idx, st.offset, st.inListener = idx, o, true
		if isServer then fn(player) else fn() end
		if st.left then return end
		st.inListener = false
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then return end
	end
end

local function run1(st: any)
	local fn, sig, player, isServer, limit, runCount, dec = st.fn, st.sig, st.player, st.isServer, st.limit, st.runCount, st.dec
	local o = st.offset
	for idx = 2, runCount + 1 do
		local v1
		v1, o = dec(st.buf, o, limit, st.instances)
		st.idx, st.offset, st.inListener = idx, o, true
		if isServer then fn(player, v1) else fn(v1) end
		if st.left then return end
		st.inListener = false
		if sig._singleFn ~= fn then return end
	end
end

local function run1Rate(st: any)
	local fn, sig, player, isServer, limit, allowN, dec = st.fn, st.sig, st.player, st.isServer, st.limit, st.runCount, st.dec
	local ev, buckets, entry = st.ev, st.buckets, st.entry
	local rateMax = ev._rateMax :: number
	local o = st.offset
	for idx = 2, allowN + 1 do
		local v1
		v1, o = dec(st.buf, o, limit, st.instances)
		entry.count += 1
		st.idx, st.offset, st.inListener = idx, o, true
		if isServer then fn(player, v1) else fn(v1) end
		if st.left then return end
		st.inListener = false
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then return end
	end
end

local function callN(st: any, fn: any, player: any, isServer: boolean, idx: number, o: number, ...: any): number
	st.idx, st.offset, st.inListener = idx, o, true
	if isServer then fn(player, ...) else fn(...) end
	return o
end

local function runN(st: any)
	local fn, sig, player, isServer, limit, runCount, dec = st.fn, st.sig, st.player, st.isServer, st.limit, st.runCount, st.dec
	local o = st.offset
	for idx = 2, runCount + 1 do
		o = callN(st, fn, player, isServer, idx, dec(st.buf, o, limit, st.instances))
		if st.left then return end
		st.inListener = false
		if sig._singleFn ~= fn then return end
	end
end

local function callNRate(st: any, entry: any, fn: any, player: any, isServer: boolean, idx: number, o: number, ...: any): number
	entry.count += 1
	st.idx, st.offset, st.inListener = idx, o, true
	if isServer then fn(player, ...) else fn(...) end
	return o
end

local function runNRate(st: any)
	local fn, sig, player, isServer, limit, allowN, dec = st.fn, st.sig, st.player, st.isServer, st.limit, st.runCount, st.dec
	local ev, buckets, entry = st.ev, st.buckets, st.entry
	local rateMax = ev._rateMax :: number
	local o = st.offset
	for idx = 2, allowN + 1 do
		o = callNRate(st, entry, fn, player, isServer, idx, dec(st.buf, o, limit, st.instances))
		if st.left then return end
		st.inListener = false
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then return end
	end
end

local function runShared(run: (any) -> (), st: any)
	local ok, err = xpcall(run, errorHandler, st)
	st.done = true
	if ok then
		return
	elseif st.inListener then
		warnFn("Signal listener error:\n" .. tostring(err))
	else
		st.decodeError = err
	end
end

-- Returns the next call index and offset: past the run, or where the listener
-- yielded, raised or changed the listener set. A decode error propagates.
local function shareRun(
	run: (any) -> (),
	isServer: boolean,
	sig: any,
	player: any,
	buf: buffer,
	o: number,
	limit: number,
	instances: { any }?,
	runCount: number,
	dec: any,
	ev: any?,
	buckets: any?,
	entry: any?
): (number, number)
	local st = freeSt
	if st ~= nil then
		freeSt = nil
		st.fn = sig._singleFn
		st.sig = sig
		st.player = player
		st.isServer = isServer
		st.buf = buf :: buffer?
		st.limit = limit
		st.instances = instances
		st.runCount = runCount
		st.dec = dec
		st.ev = ev
		st.buckets = buckets
		st.entry = entry
		st.idx = 1
		st.offset = o
		st.inListener = false
		st.left = false
		st.done = false
		st.decodeError = nil :: any
	else
		st = {
			fn = sig._singleFn,
			sig = sig,
			player = player,
			isServer = isServer,
			buf = buf :: buffer?,
			limit = limit,
			instances = instances,
			runCount = runCount,
			dec = dec,
			ev = ev,
			buckets = buckets,
			entry = entry,
			idx = 1,
			offset = o,
			inListener = false,
			left = false,
			done = false,
			decodeError = nil :: any,
		}
	end
	spawnListener(runShared, run, st)
	st.left = true
	st.buf = nil
	st.instances = nil
	st.ev = nil
	st.buckets = nil
	st.entry = nil
	local idx, endOff, decErr = st.idx, st.offset, st.decodeError
	if st.done then
		st.fn = nil
		st.sig = nil
		st.player = nil
		st.dec = nil
		st.decodeError = nil
		freeSt = st
	end
	if decErr ~= nil then
		error(decErr, 0)
	end
	return idx, endOff
end

-- One-listener fast path, with no Fire walk: long runs share a thread (above),
-- other calls, and the rest of a run whose listener yielded or raised, are each
-- started on an idle worker (Signal._spawn). A listener runs its synchronous
-- part before the next call decodes, so `Data.refilled` rows are right on
-- entry. When the listener set changes during a call, the rest of the run
-- falls back to `_deliver`. Returns the next call index and offset; a decode
-- error propagates and drops the rest of the packet, as before.
local function fast0(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, runCount: number, dec: any): (number, number)
	local idx = 1
	if runCount >= SHARED_RUN then
		idx, o = shareRun(run0, isServer, sig, player, buf, o, limit, instances, runCount, dec)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= runCount do
		o = dec(buf, o, limit, instances)
		idx += 1
		if isServer then spawnListener(fn, player) else spawnListener(fn) end
		if sig._singleFn ~= fn then break end
	end
	return idx, o
end

local function fast0Rate(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, allowN: number, dec: any, ev: any, buckets: any, entry: any): (number, number)
	local idx = 1
	local rateMax = ev._rateMax :: number
	if allowN >= SHARED_RUN then
		idx, o = shareRun(run0Rate, isServer, sig, player, buf, o, limit, instances, allowN, dec, ev, buckets, entry)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= allowN and ev._rateBuckets == buckets and buckets[player] == entry and entry.count < rateMax do
		o = dec(buf, o, limit, instances)
		entry.count += 1
		idx += 1
		if isServer then spawnListener(fn, player) else spawnListener(fn) end
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then break end
	end
	return idx, o
end

local function fast1(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, runCount: number, dec: any): (number, number)
	local idx = 1
	if runCount >= SHARED_RUN then
		idx, o = shareRun(run1, isServer, sig, player, buf, o, limit, instances, runCount, dec)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= runCount do
		local v1
		v1, o = dec(buf, o, limit, instances)
		idx += 1
		if isServer then spawnListener(fn, player, v1) else spawnListener(fn, v1) end
		if sig._singleFn ~= fn then break end
	end
	return idx, o
end

local function fast1Rate(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, allowN: number, dec: any, ev: any, buckets: any, entry: any): (number, number)
	local idx = 1
	local rateMax = ev._rateMax :: number
	if allowN >= SHARED_RUN then
		idx, o = shareRun(run1Rate, isServer, sig, player, buf, o, limit, instances, allowN, dec, ev, buckets, entry)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= allowN and ev._rateBuckets == buckets and buckets[player] == entry and entry.count < rateMax do
		local v1
		v1, o = dec(buf, o, limit, instances)
		entry.count += 1
		idx += 1
		if isServer then spawnListener(fn, player, v1) else spawnListener(fn, v1) end
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then break end
	end
	return idx, o
end

local function fast2(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, runCount: number, dec: any): (number, number)
	local idx = 1
	if runCount >= SHARED_RUN then
		idx, o = shareRun(runN, isServer, sig, player, buf, o, limit, instances, runCount, dec)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= runCount do
		local v1, v2
		o, v1, v2 = dec(buf, o, limit, instances)
		idx += 1
		if isServer then spawnListener(fn, player, v1, v2) else spawnListener(fn, v1, v2) end
		if sig._singleFn ~= fn then break end
	end
	return idx, o
end

local function fast2Rate(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, allowN: number, dec: any, ev: any, buckets: any, entry: any): (number, number)
	local idx = 1
	local rateMax = ev._rateMax :: number
	if allowN >= SHARED_RUN then
		idx, o = shareRun(runNRate, isServer, sig, player, buf, o, limit, instances, allowN, dec, ev, buckets, entry)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= allowN and ev._rateBuckets == buckets and buckets[player] == entry and entry.count < rateMax do
		local v1, v2
		o, v1, v2 = dec(buf, o, limit, instances)
		entry.count += 1
		idx += 1
		if isServer then spawnListener(fn, player, v1, v2) else spawnListener(fn, v1, v2) end
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then break end
	end
	return idx, o
end

local function fast3(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, runCount: number, dec: any): (number, number)
	local idx = 1
	if runCount >= SHARED_RUN then
		idx, o = shareRun(runN, isServer, sig, player, buf, o, limit, instances, runCount, dec)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= runCount do
		local v1, v2, v3
		o, v1, v2, v3 = dec(buf, o, limit, instances)
		idx += 1
		if isServer then spawnListener(fn, player, v1, v2, v3) else spawnListener(fn, v1, v2, v3) end
		if sig._singleFn ~= fn then break end
	end
	return idx, o
end

local function fast3Rate(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, allowN: number, dec: any, ev: any, buckets: any, entry: any): (number, number)
	local idx = 1
	local rateMax = ev._rateMax :: number
	if allowN >= SHARED_RUN then
		idx, o = shareRun(runNRate, isServer, sig, player, buf, o, limit, instances, allowN, dec, ev, buckets, entry)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= allowN and ev._rateBuckets == buckets and buckets[player] == entry and entry.count < rateMax do
		local v1, v2, v3
		o, v1, v2, v3 = dec(buf, o, limit, instances)
		entry.count += 1
		idx += 1
		if isServer then spawnListener(fn, player, v1, v2, v3) else spawnListener(fn, v1, v2, v3) end
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then break end
	end
	return idx, o
end

local function fast4(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, runCount: number, dec: any): (number, number)
	local idx = 1
	if runCount >= SHARED_RUN then
		idx, o = shareRun(runN, isServer, sig, player, buf, o, limit, instances, runCount, dec)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= runCount do
		local v1, v2, v3, v4
		o, v1, v2, v3, v4 = dec(buf, o, limit, instances)
		idx += 1
		if isServer then spawnListener(fn, player, v1, v2, v3, v4) else spawnListener(fn, v1, v2, v3, v4) end
		if sig._singleFn ~= fn then break end
	end
	return idx, o
end

local function fast4Rate(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, allowN: number, dec: any, ev: any, buckets: any, entry: any): (number, number)
	local idx = 1
	local rateMax = ev._rateMax :: number
	if allowN >= SHARED_RUN then
		idx, o = shareRun(runNRate, isServer, sig, player, buf, o, limit, instances, allowN, dec, ev, buckets, entry)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= allowN and ev._rateBuckets == buckets and buckets[player] == entry and entry.count < rateMax do
		local v1, v2, v3, v4
		o, v1, v2, v3, v4 = dec(buf, o, limit, instances)
		entry.count += 1
		idx += 1
		if isServer then spawnListener(fn, player, v1, v2, v3, v4) else spawnListener(fn, v1, v2, v3, v4) end
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then break end
	end
	return idx, o
end

local function fast5(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, runCount: number, dec: any): (number, number)
	local idx = 1
	if runCount >= SHARED_RUN then
		idx, o = shareRun(runN, isServer, sig, player, buf, o, limit, instances, runCount, dec)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= runCount do
		local v1, v2, v3, v4, v5
		o, v1, v2, v3, v4, v5 = dec(buf, o, limit, instances)
		idx += 1
		if isServer then spawnListener(fn, player, v1, v2, v3, v4, v5) else spawnListener(fn, v1, v2, v3, v4, v5) end
		if sig._singleFn ~= fn then break end
	end
	return idx, o
end

local function fast5Rate(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, allowN: number, dec: any, ev: any, buckets: any, entry: any): (number, number)
	local idx = 1
	local rateMax = ev._rateMax :: number
	if allowN >= SHARED_RUN then
		idx, o = shareRun(runNRate, isServer, sig, player, buf, o, limit, instances, allowN, dec, ev, buckets, entry)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= allowN and ev._rateBuckets == buckets and buckets[player] == entry and entry.count < rateMax do
		local v1, v2, v3, v4, v5
		o, v1, v2, v3, v4, v5 = dec(buf, o, limit, instances)
		entry.count += 1
		idx += 1
		if isServer then spawnListener(fn, player, v1, v2, v3, v4, v5) else spawnListener(fn, v1, v2, v3, v4, v5) end
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then break end
	end
	return idx, o
end

local function spawnVarServer(fn: any, player: any, o: number, ...: any): number
	spawnListener(fn, player, ...)
	return o
end

local function spawnVarClient(fn: any, o: number, ...: any): number
	spawnListener(fn, ...)
	return o
end

local function fastVar(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, runCount: number, dec: any): (number, number)
	local idx = 1
	if runCount >= SHARED_RUN then
		idx, o = shareRun(runN, isServer, sig, player, buf, o, limit, instances, runCount, dec)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= runCount do
		idx += 1
		if isServer then
			o = spawnVarServer(fn, player, dec(buf, o, limit, instances))
		else
			o = spawnVarClient(fn, dec(buf, o, limit, instances))
		end
		if sig._singleFn ~= fn then break end
	end
	return idx, o
end

local function fastVarRate(isServer: boolean, sig: any, player: any, buf: buffer, o: number, limit: number, instances: { any }?, allowN: number, dec: any, ev: any, buckets: any, entry: any): (number, number)
	local idx = 1
	local rateMax = ev._rateMax :: number
	if allowN >= SHARED_RUN then
		idx, o = shareRun(runNRate, isServer, sig, player, buf, o, limit, instances, allowN, dec, ev, buckets, entry)
	end
	local fn = sig._singleFn
	while fn ~= nil and idx <= allowN and ev._rateBuckets == buckets and buckets[player] == entry and entry.count < rateMax do
		if isServer then
			o = spawnVarServer(fn, player, dec(buf, o, limit, instances))
		else
			o = spawnVarClient(fn, dec(buf, o, limit, instances))
		end
		entry.count += 1
		idx += 1
		if sig._singleFn ~= fn or ev._rateBuckets ~= buckets or buckets[player] ~= entry or entry.count >= rateMax then break end
	end
	return idx, o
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
			local now: number? = if hasRate then clock() else nil
			local idx = 1
			if sig._singleFn ~= nil then
				if not hasRate then
					idx, offset = fast0(isServer, sig, player, buf, offset, limit, instances, runCount, dec)
				else
					local allowN, buckets, entry = prepareRateRun(ev, player, now :: number, runCount)
					if allowN > 0 then
						idx, offset = fast0Rate(isServer, sig, player, buf, offset, limit, instances, allowN, dec, ev, buckets, entry)
					end
				end
			end
			for _ = idx, runCount do
				local allowed = true
				if isServer and ev._rateMax ~= nil then
					if now == nil then now = clock() end
					allowed = checkRateLimitAt(runtime, ev, player, now :: number)
				end
				offset = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:_deliver(player) else sig:_deliver() end
				end
			end
			return offset
		end
	elseif argCount == 1 then
		local one = codec.codecs[1].decode
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local now: number? = if hasRate then clock() else nil
			local idx = 1
			if sig._singleFn ~= nil then
				if not hasRate then
					idx, offset = fast1(isServer, sig, player, buf, offset, limit, instances, runCount, one)
				else
					local allowN, buckets, entry = prepareRateRun(ev, player, now :: number, runCount)
					if allowN > 0 then
						idx, offset = fast1Rate(isServer, sig, player, buf, offset, limit, instances, allowN, one, ev, buckets, entry)
					end
				end
			end
			for _ = idx, runCount do
				local allowed = true
				if isServer and ev._rateMax ~= nil then
					if now == nil then now = clock() end
					allowed = checkRateLimitAt(runtime, ev, player, now :: number)
				end
				local a1
				a1, offset = one(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:_deliver(player, a1) else sig:_deliver(a1) end
				end
			end
			return offset
		end
	elseif argCount == 2 then
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local now: number? = if hasRate then clock() else nil
			local idx = 1
			if sig._singleFn ~= nil then
				if not hasRate then
					idx, offset = fast2(isServer, sig, player, buf, offset, limit, instances, runCount, dec)
				else
					local allowN, buckets, entry = prepareRateRun(ev, player, now :: number, runCount)
					if allowN > 0 then
						idx, offset = fast2Rate(isServer, sig, player, buf, offset, limit, instances, allowN, dec, ev, buckets, entry)
					end
				end
			end
			for _ = idx, runCount do
				local allowed = true
				if isServer and ev._rateMax ~= nil then
					if now == nil then now = clock() end
					allowed = checkRateLimitAt(runtime, ev, player, now :: number)
				end
				local a1, a2
				offset, a1, a2 = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:_deliver(player, a1, a2) else sig:_deliver(a1, a2) end
				end
			end
			return offset
		end
	elseif argCount == 3 then
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local now: number? = if hasRate then clock() else nil
			local idx = 1
			if sig._singleFn ~= nil then
				if not hasRate then
					idx, offset = fast3(isServer, sig, player, buf, offset, limit, instances, runCount, dec)
				else
					local allowN, buckets, entry = prepareRateRun(ev, player, now :: number, runCount)
					if allowN > 0 then
						idx, offset = fast3Rate(isServer, sig, player, buf, offset, limit, instances, allowN, dec, ev, buckets, entry)
					end
				end
			end
			for _ = idx, runCount do
				local allowed = true
				if isServer and ev._rateMax ~= nil then
					if now == nil then now = clock() end
					allowed = checkRateLimitAt(runtime, ev, player, now :: number)
				end
				local a1, a2, a3
				offset, a1, a2, a3 = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:_deliver(player, a1, a2, a3) else sig:_deliver(a1, a2, a3) end
				end
			end
			return offset
		end
	elseif argCount == 4 then
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local now: number? = if hasRate then clock() else nil
			local idx = 1
			if sig._singleFn ~= nil then
				if not hasRate then
					idx, offset = fast4(isServer, sig, player, buf, offset, limit, instances, runCount, dec)
				else
					local allowN, buckets, entry = prepareRateRun(ev, player, now :: number, runCount)
					if allowN > 0 then
						idx, offset = fast4Rate(isServer, sig, player, buf, offset, limit, instances, allowN, dec, ev, buckets, entry)
					end
				end
			end
			for _ = idx, runCount do
				local allowed = true
				if isServer and ev._rateMax ~= nil then
					if now == nil then now = clock() end
					allowed = checkRateLimitAt(runtime, ev, player, now :: number)
				end
				local a1, a2, a3, a4
				offset, a1, a2, a3, a4 = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:_deliver(player, a1, a2, a3, a4) else sig:_deliver(a1, a2, a3, a4) end
				end
			end
			return offset
		end
	elseif argCount == 5 then
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local now: number? = if hasRate then clock() else nil
			local idx = 1
			if sig._singleFn ~= nil then
				if not hasRate then
					idx, offset = fast5(isServer, sig, player, buf, offset, limit, instances, runCount, dec)
				else
					local allowN, buckets, entry = prepareRateRun(ev, player, now :: number, runCount)
					if allowN > 0 then
						idx, offset = fast5Rate(isServer, sig, player, buf, offset, limit, instances, allowN, dec, ev, buckets, entry)
					end
				end
			end
			for _ = idx, runCount do
				local allowed = true
				if isServer and ev._rateMax ~= nil then
					if now == nil then now = clock() end
					allowed = checkRateLimitAt(runtime, ev, player, now :: number)
				end
				local a1, a2, a3, a4, a5
				offset, a1, a2, a3, a4, a5 = dec(buf, offset, limit, instances)
				if allowed and sig._head ~= nil then
					if isServer then sig:_deliver(player, a1, a2, a3, a4, a5) else sig:_deliver(a1, a2, a3, a4, a5) end
				end
			end
			return offset
		end
	else
		local function fireServerTail(player: any, o: number, ...: any): number
			sig:_deliver(player, ...)
			return o
		end
		local function fireClientTail(o: number, ...: any): number
			sig:_deliver(...)
			return o
		end
		ev._dispatchBatch = function(player: any, buf: buffer, offset: number, limit: number, instances: { any }?, runCount: number): number
			local hasRate = isServer and ev._rateMax ~= nil
			local now: number? = if hasRate then clock() else nil
			local idx = 1
			if sig._singleFn ~= nil then
				if not hasRate then
					idx, offset = fastVar(isServer, sig, player, buf, offset, limit, instances, runCount, dec)
				else
					local allowN, buckets, entry = prepareRateRun(ev, player, now :: number, runCount)
					if allowN > 0 then
						idx, offset = fastVarRate(isServer, sig, player, buf, offset, limit, instances, allowN, dec, ev, buckets, entry)
					end
				end
			end
			for _ = idx, runCount do
				local allowed = true
				if isServer and ev._rateMax ~= nil then
					if now == nil then now = clock() end
					allowed = checkRateLimitAt(runtime, ev, player, now :: number)
				end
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
	instances: { any }?,
	cancel: any?
): (number?, number?)
	local eventsById = runtime._eventsById
	local isServer = runtime.isServer
	local offset = startOffset
	local remaining = callCount

	while remaining > 0 do
		-- A held packet whose listener yielded past its expiry is dropped: stop at
		-- the next call boundary so it cannot run behind later packets.
		if cancel ~= nil and cancel.detached then
			return nil, nil
		end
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
				runtime._stats.UnknownEventDrops += 1
				return nil, nil
			end
			return callStart, remaining
		end

		if ev._isUnreliable ~= isUnreliable then
			error("Celer: channel mismatch for event id")
		end

		if ev._isFunction then
			remaining -= 1
			local allowed = true
			if isServer and ev._rateMax ~= nil then
				if offset + 2 > limit then
					error("Celer: function header underrun")
				end
				-- Replies to InvokeClient do not count against the client's request rate limit.
				if not btest(readu16(buf, offset), 0x8000) then
					allowed = checkRateLimitAt(runtime, ev, player, clock())
				end
			end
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
			if cancel == nil then
				offset = ev._dispatchBatch(player, buf, offset, limit, instances, runCount)
			else
				-- Draining a held packet: one call at a time, so an expiry during a
				-- yielding listener stops the rest of the run too.
				for _ = 1, runCount do
					if cancel.detached then
						return nil, nil
					end
					offset = ev._dispatchBatch(player, buf, offset, limit, instances, 1)
				end
			end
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
	isEarlyDrain: boolean,
	seq: number,
	cancel: any?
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
		instances,
		cancel
	)
	if not ok then
		-- Wire/decode error: drop remainder of packet silently.
		runtime._stats.DecodeErrors += 1
		runtime._stats.LastDecodeError = tostring(heldOffset)
		return nil, nil
	end

	if heldOffset ~= nil and heldRemaining ~= nil and not isEarlyDrain then
		holdEarlyPacket(runtime, isUnreliable, buf, heldOffset, heldRemaining, instances, clock(), seq)
	end
	return heldOffset, heldRemaining
end

-- Runs held packets in order until one stops at an unregistered event again.
-- Event listeners now start on their own threads, so a yielding listener no
-- longer suspends the drain; the in-flight handling below is kept for any
-- dispatch that does suspend (a listener's synchronous part may still register
-- or receive more packets) and for a drain interrupted by an error. While in
-- flight the head stays in the queue and other drains wait for it. New
-- packets queue behind it only if something else is held (see receivePacket).
local function drainChannelEarly(runtime: any, isUnreliable: boolean)
	local st = earlyState(runtime, isUnreliable)
	if st.draining then
		return
	end
	st.draining = true
	local token = st.drainToken + 1
	st.drainToken = token
	local eq = st.queue
	while #eq > 0 do
		local entry = eq[1]
		local now = clock()
		if heldAge(st, entry, now) >= Config.MaxEarlyQueueSeconds then
			removeEarlyAt(st, 1)
			runtime._stats.EarlyDrops += 1
			continue
		end
		entry.inFlight = true
		st.pauseStart = now
		-- Listeners and invoke handlers start on their own threads, so this
		-- dispatch is not expected to suspend. If it ever does, the armed timer
		-- detaches the head once it has been in flight for a whole window.
		if runtime._expiryThread == nil then
			scheduleEarlyExpiry(runtime)
		end
		local heldOff, heldRem = dispatchCalls(
			runtime,
			isUnreliable,
			nil,
			entry.buf,
			entry.offset,
			entry.remainingCalls,
			bufLen(entry.buf),
			entry.instances,
			true,
			entry.seq,
			entry
		)
		entry.inFlight = false
		if entry.detached or st.drainToken ~= token then
			-- Expired while a listener yielded; whoever detached it ended the
			-- pause and owns the queue now.
			return
		end
		endEarlyPause(st, clock())
		if heldOff ~= nil and heldRem ~= nil then
			entry.offset = heldOff
			entry.remainingCalls = heldRem
			break
		end
		local index = table.find(eq, entry)
		if index ~= nil then
			removeEarlyAt(st, index)
		end
	end
	st.draining = false
	noteEarlyProgress(st)
end

-- Whether a held packet would stop at once on an event that is not registered
-- yet. A truncated one counts as runnable: dispatching it drops it.
local function earlyBlocked(runtime: any, entry: any): boolean
	local buf = entry.buf
	local offset = entry.offset
	if offset + 1 > bufLen(buf) then
		return false
	end
	local eventId = readu8(buf, offset)
	return eventId ~= 0 and runtime._eventsById[eventId] == nil
end

-- Drops expired packets from the front of both queues and returns the time
-- until the next one expires. A head still in flight after a whole window
-- (its listener yielded that long) is detached when the packet behind it
-- could run, so it is not stalled by a listener that never resumes; the rest
-- of the head's packet is dropped. Otherwise (alone, or followed by a packet
-- still waiting on a registration) it holds nothing up and is left to
-- finish, and the packet behind it ages on its own. A registration re-runs
-- this through scheduleClientDrain.
local function earliestExpiryDelay(runtime: any): number?
	local now = clock()
	local maxAge = Config.MaxEarlyQueueSeconds
	local minRem: number? = nil
	for _, isUnreliable in { false, true } do
		local st = earlyState(runtime, isUnreliable)
		local eq = st.queue
		local removed = false
		while #eq > 0 do
			local head = eq[1]
			if head.inFlight then
				local behind = eq[2]
				if behind == nil then
					break
				end
				if earlyBlocked(runtime, behind) then
					local age = heldAge(st, behind, now)
					if age >= maxAge then
						removeEarlyAt(st, 2)
						runtime._stats.EarlyDrops += 1
						removed = true
						continue
					end
					local rem = maxAge - age
					if minRem == nil or rem < minRem then
						minRem = rem
					end
					break
				end
			end
			local age = if head.inFlight then now - (st.pauseStart or now) else heldAge(st, head, now)
			if age >= maxAge then
				if head.inFlight then
					head.detached = true
					endEarlyPause(st, now)
					st.draining = false
					st.drainToken += 1
					if scheduleClientDrain ~= nil then
						scheduleClientDrain(runtime)
					end
				end
				removeEarlyAt(st, 1)
				runtime._stats.EarlyDrops += 1
				removed = true
			else
				local rem = maxAge - age
				if minRem == nil or rem < minRem then
					minRem = rem
				end
				break
			end
		end
		if removed then
			noteEarlyProgress(st)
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
	runtime._expiryThread = runOwned(taskDelay, rem, function()
		runtime._expiryThread = nil
		earliestExpiryDelay(runtime)
		drainChannelEarly(runtime, false)
		drainChannelEarly(runtime, true)
		scheduleEarlyExpiry(runtime)
	end)
end

-- A client event whose definition does not match the server's. It keeps its id,
-- so packets that reach it are dropped instead of being held as early calls (or
-- decoded with the wrong schema), and using it raises the same message. Invokes
-- already waiting on it end as remote failures: no reply to them can be decoded.
local function refuse(runtime: any, ev: any, message: string)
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
	ev.TryInvokeServer = reject
	ev.Response = reject
	ev.Unreliable = reject
	Invokes.failEvent(runtime, ev)
end

scheduleClientDrain = function(runtime: any)
	if runtime._drainScheduled or taskDefer == nil then
		return
	end
	runtime._drainScheduled = true
	runOwned(taskDefer, function()
		runtime._drainScheduled = false
		-- Validate chained modifiers (:Unreliable / :Response) against server attributes.
		local mismatches: { string } = {}
		-- A name is reserved while register() awaits its ID. Only resolved
		-- registrations have had a chance to chain their modifiers.
		for _, ev in runtime._eventsById do
			if not ev._validatedMods then
				ev._validatedMods = true
				local uAttr = runtime._reliable:GetAttribute("U_" .. ev._escaped)
				local rAttr = runtime._reliable:GetAttribute("R_" .. ev._escaped)
				local message: string? = nil
				if uAttr == true and not ev._isUnreliable then
					message = `Celer: event '{ev._name}' is marked Unreliable on the server`
				elseif uAttr ~= true and ev._isUnreliable then
					message = `Celer: event '{ev._name}' is not marked Unreliable on the server`
				elseif rAttr ~= nil and not ev._isFunction then
					message = `Celer: event '{ev._name}' has Response on the server`
				elseif rAttr == nil and ev._isFunction then
					message = `Celer: event '{ev._name}' is not a function on the server`
				elseif rAttr ~= nil and rAttr ~= ev._respHash then
					message = `Celer: response schema mismatch for '{ev._name}' (server {tostring(rAttr)}, client {ev._respHash})`
				end
				if message ~= nil then
					refuse(runtime, ev, message)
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
		runtime._stats.DecodeErrors += 1
		runtime._stats.LastDecodeError = `Celer: expected a buffer packet, got {typeof(buf)}`
		return
	end
	local len = bufLen(buf)
	local maxSize = if isUnreliable then Config.MaxUnreliablePacketSize else Config.MaxPacketSize
	if len < 2 or len > maxSize then
		runtime._stats.DecodeErrors += 1
		runtime._stats.LastDecodeError = `Celer: packet size {len} outside 2 to {maxSize} bytes`
		return
	end
	local callCount = readu16(buf, 0)
	if callCount == 0 then
		runtime._stats.DecodeErrors += 1
		runtime._stats.LastDecodeError = "Celer: packet declares zero calls"
		return
	end
	local instList: { any }? = if type(instances) == "table" then instances else nil

	if runtime.isServer then
		if player == nil or isPlayerRemoved(runtime, player) then
			return
		end
		local used = runtime._frameCallCounts[player] or 0
		if used + callCount > Config.MaxCallsPerFrame then
			runtime._stats.FrameCapDrops += 1
			return
		end
		local maxBytes = Config.MaxBytesPerFrame
		if maxBytes ~= nil then
			local usedBytes = runtime._frameByteCounts[player] or 0
			if usedBytes + len > maxBytes then
				runtime._stats.FrameCapDrops += 1
				return
			end
			runtime._frameByteCounts[player] = usedBytes + len
		end
		runtime._frameCallCounts[player] = used + callCount
		runtime._hadInbound = true
		if runtime._hbConn == nil then
			ensureHeartbeat(runtime)
		end
		dispatchCalls(runtime, isUnreliable, player, buf, 2, callCount, len, instList, false, 0, nil)
		return
	end

	local st = earlyState(runtime, isUnreliable)
	local seq = st.seq + 1
	st.seq = seq
	-- Hold it behind packets waiting on a registration. A held packet that is
	-- only running (its listener yielded mid-drain) does not hold up new ones,
	-- just as a direct dispatch whose listener yields does not.
	local eq = st.queue
	local n = #eq
	if n > 1 or (n == 1 and not eq[1].inFlight) then
		holdEarlyPacket(runtime, isUnreliable, buf, 2, callCount, instList, clock(), seq)
		return
	end
	dispatchCalls(runtime, isUnreliable, nil, buf, 2, callCount, len, instList, false, seq, nil)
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
		_frameByteCounts = {},
		_stats = {
			DecodeErrors = 0,
			LastDecodeError = nil,
			FrameCapDrops = 0,
			UnknownEventDrops = 0,
			RateLimited = 0,
			EarlyDrops = 0,
			InvokeTimeouts = 0,
		},
		_removedPlayers = setmetatable({}, { __mode = "k" }),
		_getPlayerQueues = getPlayerQueues,
		_earlyReliable = {},
		_earlyUnreliable = {},
		_drainScheduled = false,
		_expiryThread = nil,
		_hbConn = nil,
		_hadInbound = false,
		_ensureHeartbeat = ensureHeartbeat,
		_onLargeGrowth = nil,
		-- A client's queues are made by its first register, which is when Config
		-- is settled. They are never replaced: each FireServer holds its queue.
		_clientReliable = nil,
		_clientUnreliable = nil,
	}
	runtime._onLargeGrowth = function()
		ensureHeartbeat(runtime)
	end

	runtime._earlyRelState = newEarlyState(runtime._earlyReliable)
	runtime._earlyUnrelState = newEarlyState(runtime._earlyUnreliable)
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
	runtime._frameByteCounts[player] = nil
	for _, ev in runtime._eventsByName do
		if ev._rateBuckets ~= nil then
			ev._rateBuckets[player] = nil
		end
	end
	Invokes.onPlayerRemoving(runtime, player)
end

function Protocol.stats(runtime: any): any
	return table.freeze(table.clone(runtime._stats))
end

function Protocol.flush(runtime: any): boolean
	local sendRel = runtime._sendRel
	local sendUnrel = runtime._sendUnrel
	local didFlush = false
	local failure = nil
	if runtime.isServer then
		for player, pq in runtime._playerQueues do
			local reliable, unreliable = pq.reliable, pq.unreliable
			local needRel = not reliable._settled or reliable.callCount > 0 or #reliable.sealedPackets > 0
			local needUnrel = unreliable ~= nil and (not unreliable._settled or unreliable.callCount > 0 or #unreliable.sealedPackets > 0)
			if not needRel and not needUnrel then
				continue
			end
			if not isPlayerRemoved(runtime, player) then
				local rel, relError = false, nil
				if needRel then
					rel, relError = qTryFlush(reliable, sendRel, player)
				end
				local unrel, unrelError = false, nil
				if needUnrel then
					unrel, unrelError = qTryFlush(unreliable, sendUnrel, player)
				end
				didFlush = didFlush or rel or unrel
				failure = failure or relError or unrelError
			end
		end
	elseif runtime._clientReliable ~= nil then
		local cr = runtime._clientReliable
		local cu = runtime._clientUnreliable
		local rel, relError = false, nil
		if not cr._settled or cr.callCount > 0 or #cr.sealedPackets > 0 then
			rel, relError = qTryFlush(cr, sendRel, nil)
		end
		local unrel, unrelError = false, nil
		if not cu._settled or cu.callCount > 0 or #cu.sealedPackets > 0 then
			unrel, unrelError = qTryFlush(cu, sendUnrel, nil)
		end
		didFlush = rel or unrel
		failure = relError or unrelError
	end
	if failure then
		error(failure.reason, 0)
	end
	return didFlush
end

-- Whether a queue that `flush` visits still has a large buffer to release.
local function holdsExcess(runtime: any): boolean
	if runtime.isServer then
		for player, pq in runtime._playerQueues do
			if (pq.reliable:holdsExcess() or (pq.unreliable ~= nil and pq.unreliable:holdsExcess())) and not isPlayerRemoved(runtime, player) then
				return true
			end
		end
		return false
	end
	return runtime._clientReliable:holdsExcess() or runtime._clientUnreliable:holdsExcess()
end

ensureHeartbeat = function(runtime: any)
	if runtime._hbConn ~= nil then
		return
	end
	local isServer = runtime.isServer
	local idleFrames = 0
	local stepSignal = runtime._RunService.PostSimulation or runtime._RunService.Heartbeat
	runtime._hbConn = runOwned(stepSignal.Connect, stepSignal, function()
		local hadInbound = false
		if isServer then
			hadInbound = runtime._hadInbound
			runtime._hadInbound = false
			table.clear(runtime._frameCallCounts)
			table.clear(runtime._frameByteCounts)
		end
		local didFlush = Protocol.flush(runtime)
		if didFlush or hadInbound then
			idleFrames = 0
		else
			idleFrames += 1
			-- A queue counts its own idle frames, from the Config it was made with
			-- and from its own last send, so ask it before stopping.
			if idleFrames >= math.max(1, Config.IdleReleaseFrames) and not holdsExcess(runtime) then
				local conn = runtime._hbConn
				if conn ~= nil then
					runtime._hbConn = nil
					conn:Disconnect()
				end
			end
		end
	end)
end

-- Waits for the server to publish an event's id. With Config.ClientRegisterTimeout
-- set, gives up after that many seconds; the attribute listener and the timer
-- are gone either way.
local function waitForEventId(runtime: any, rel: any, idAttr: string, name: string, ev: any): any
	local timeout = Config.ClientRegisterTimeout
	if timeout ~= nil and (type(timeout) ~= "number" or timeout ~= timeout or timeout <= 0) then
		error("Celer: Config.ClientRegisterTimeout must be a positive number of seconds or nil", 0)
	end
	local changed = rel:GetAttributeChangedSignal(idAttr)
	if timeout == nil or timeout == math.huge or taskDelay == nil then
		local id = rel:GetAttribute(idAttr)
		while id == nil do
			changed:Wait()
			id = rel:GetAttribute(idAttr)
		end
		return id
	end

	local thread = coroutine.running()
	local settled = false
	local conn: any = nil
	local timer: any = nil
	local function cleanup()
		if settled then
			return
		end
		settled = true
		if conn ~= nil then
			conn:Disconnect()
			conn = nil
		end
		if timer ~= nil and taskCancel ~= nil then
			pcall(taskCancel, timer)
		end
		timer = nil
		if runtime._eventsByName[name] == ev then
			runtime._eventsByName[name] = nil
		end
	end
	ev._cancelWait = cleanup
	-- The caller's thread may have been cancelled while it waited.
	local function resume(found: boolean)
		if coroutine.status(thread) == "suspended" then
			taskSpawn(thread, found)
		elseif runtime._eventsByName[name] == ev then
			runtime._eventsByName[name] = nil
		end
	end
	conn = runOwned(changed.Connect, changed, function()
		if settled or rel:GetAttribute(idAttr) == nil then
			return
		end
		settled = true
		if conn ~= nil then
			conn:Disconnect()
			conn = nil
		end
		if timer ~= nil and taskCancel ~= nil then
			pcall(taskCancel, timer)
		end
		timer = nil
		resume(true)
	end)
	timer = runOwned(taskDelay, timeout, function()
		timer = nil
		if settled then
			return
		end
		settled = true
		if conn ~= nil then
			conn:Disconnect()
			conn = nil
		end
		resume(rel:GetAttribute(idAttr) ~= nil)
	end)
	local found = coroutine.yield()
	ev._cancelWait = nil
	if found then
		return rel:GetAttribute(idAttr)
	end
	error(`Celer: timed out after {timeout} seconds waiting for the server to register '{name}'`, 0)
end

local function compileSchemas(schemas: { any }): (any, string)
	local codec = Compiler.compileTuple(schemas, Config)
	return codec, Schema.hashSchemas(schemas, Config.MaxSchemaDepth)
end

function Protocol.tryRegister(runtime: any, name: string, ...: any): (any, string?)
	local problem = configProblem(Config)
	if problem ~= nil then
		return nil, problem
	end
	if type(name) ~= "string" or #name == 0 then
		return nil, "Celer: event name must be a non-empty string"
	end
	local held = runtime._eventsByName[name]
	-- A register cancelled while it waited for the server leaves its name free.
	if held ~= nil then
		if held._waiter == nil or coroutine.status(held._waiter) ~= "dead" then
			return nil, `Celer: event '{name}' is already registered`
		end
		if held._cancelWait ~= nil then
			held._cancelWait()
			held._cancelWait = nil
		end
	end
	local escaped = escapeAttrName(name)
	if #escaped + 2 > 100 then
		return nil, `Celer: escaped attribute name for '{name}' exceeds 100 characters`
	end

	local schemas = { ... }
	local compiled, argsCodec, argsHash = pcall(compileSchemas, schemas)
	if not compiled then
		return nil, argsCodec
	end
	local isServer = runtime.isServer
	if not isServer and runtime._clientReliable == nil then
		runtime._clientReliable = makeReliableQueue(runtime)
		runtime._clientUnreliable = makeUnreliableQueue(runtime)
	end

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
	if Config.KeepSchemas then
		ev._schemas = schemas
	end

	function ev:Unreliable()
		if self._isFunction then
			error(`Celer: event '{self._name}' cannot be Unreliable after Response`, 2)
		end
		if isServer then
			if not self._isUnreliable then
				self._isUnreliable = true
				runtime._reliable:SetAttribute("U_" .. self._escaped, true)
				makeServerFires(runtime, self)
			end
		else
			-- A client that waited for the id can resume before the server's
			-- modifier arrives; the deferred check then compares it, as it
			-- does for Response.
			local pending = self._waited and not self._validatedMods
			if not pending and runtime._reliable:GetAttribute("U_" .. self._escaped) ~= true then
				error(`Celer: event '{self._name}' is not marked Unreliable on the server`, 2)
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
		if type(maxCalls) ~= "number" or maxCalls ~= maxCalls or maxCalls < 0 then
			error("Celer: SetRateLimit maxCalls must be a non-negative number", 2)
		end
		local win = if windowSeconds == nil then 1 else windowSeconds
		if type(win) ~= "number" or win ~= win or win <= 0 or win == math.huge then
			error("Celer: SetRateLimit windowSeconds must be positive", 2)
		end
		self._rateMax = maxCalls
		self._rateWindow = win
		self._rateBuckets = setmetatable({}, { __mode = "k" })
		return self
	end

	function ev:Response(...: any)
		if self._isUnreliable then
			error(`Celer: function '{self._name}' cannot be Unreliable`, 2)
		end
		if self._isFunction then
			error(`Celer: Response has already been configured on '{self._name}'`, 2)
		end
		local respSchemas = { ... }
		local compiled, respCodec, respHash = pcall(compileSchemas, respSchemas)
		if not compiled then
			error(respCodec, 2)
		end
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
				refuse(runtime, self, message)
				scheduleClientDrain(runtime)
				error(message, 2)
			end
		end
		Invokes.attachMethods(runtime, self)
		self._dispatch = Invokes.makeDispatch(runtime, self)
		return self
	end

	function ev:SetResponseTimeout(seconds: number)
		if type(seconds) ~= "number" or seconds ~= seconds or seconds <= 0 or seconds == math.huge then
			error("Celer: SetResponseTimeout seconds must be a positive number", 2)
		end
		self._responseTimeout = seconds
		return self
	end

	if isServer then
		local id = runtime._nextEventId
		if id > 255 then
			return nil, "Celer: maximum 255 registered events exceeded"
		end
		runtime._nextEventId = id + 1
		ev._id = id
		ev.OnServerEvent = Signal.new("Roblox")
		makeEventDispatch(runtime, ev)
		runtime._eventsByName[name] = ev
		runtime._eventsById[id] = ev
		makeServerFires(runtime, ev)
		-- Publish hash before id so clients waking on id immediately see the hash.
		runtime._reliable:SetAttribute("H_" .. escaped, argsHash)
		runtime._reliable:SetAttribute("I_" .. escaped, id)
		return ev, nil
	end

	ev.OnClientEvent = Signal.new("Roblox")
	makeEventDispatch(runtime, ev)
	runtime._eventsByName[name] = ev

	local rel = runtime._reliable
	local idAttr = "I_" .. escaped
	local id = rel:GetAttribute(idAttr)
	if id == nil then
		ev._waited = true
		ev._waiter = coroutine.running()
		local ok, result = pcall(waitForEventId, runtime, rel, idAttr, name, ev)
		ev._waiter = nil
		ev._cancelWait = nil
		if not ok then
			-- Leave nothing behind, so the same name can be registered again.
			if runtime._eventsByName[name] == ev then
				runtime._eventsByName[name] = nil
			end
			return nil, result
		end
		id = result
	end
	if type(id) ~= "number" or id < 1 or id > 255 or id ~= math.floor(id) then
		if runtime._eventsByName[name] == ev then
			runtime._eventsByName[name] = nil
		end
		return nil, `Celer: invalid server event id for '{name}'`
	end
	local serverHash = rel:GetAttribute("H_" .. escaped)
	if serverHash ~= argsHash then
		local message = `Celer: schema mismatch for event '{name}' (server {tostring(serverHash)}, client {argsHash})`
		if runtime._eventsByName[name] == ev then
			runtime._eventsByName[name] = nil
		end
		refuse(runtime, ev, message)
		runtime._eventsById[id] = ev
		scheduleClientDrain(runtime)
		return nil, message
	end

	ev._id = id
	runtime._eventsById[id] = ev
	makeClientFire(runtime, ev)
	scheduleClientDrain(runtime)
	return ev, nil
end

function Protocol.register(runtime: any, name: string, ...: any): any
	local ev, problem = Protocol.tryRegister(runtime, name, ...)
	if problem ~= nil then
		error(problem, 2)
	end
	return ev
end

return Protocol
