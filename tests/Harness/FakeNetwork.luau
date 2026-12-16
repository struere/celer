--!strict
-- Deterministic virtual network, task scheduler, clock, and Roblox service fakes for specs.

local roblox = require("@lune/roblox")
local Loader = require("./Loader")

local FakeNetwork = {}

local function cloneBuf(src: any): any
	if typeof(src) ~= "buffer" then
		return src
	end
	local len = buffer.len(src)
	local copy = buffer.create(len)
	if len > 0 then
		buffer.copy(copy, 0, src, 0, len)
	end
	return copy
end

-- Like an engine signal, every listener runs on its own thread: one that yields
-- holds up neither the other listeners nor the firing thread. Unlike Roblox,
-- which reports a listener error and carries on, an error is raised to the
-- caller of Fire so that a spec cannot miss it.
local function runListener(fn: (...any) -> (), ...: any)
	local thread = coroutine.create(fn)
	local ok, err = coroutine.resume(thread, ...)
	if not ok then
		error(err, 0)
	end
end

local function makeSignal()
	local listeners = {}
	local sig = {}
	function sig:Connect(fn: (...any) -> ())
		local entry = { fn = fn, connected = true }
		listeners[#listeners + 1] = entry
		return {
			Connected = true,
			Disconnect = function(conn: any)
				if not conn.Connected then
					return
				end
				conn.Connected = false
				entry.connected = false
			end,
		}
	end
	function sig:Once(fn: (...any) -> ())
		local conn: any
		conn = self:Connect(function(...: any)
			conn:Disconnect()
			fn(...)
		end)
		return conn
	end
	function sig:Wait()
		local running = coroutine.running()
		local conn: any
		conn = self:Connect(function(...: any)
			conn:Disconnect()
			-- As in Roblox, a thread cancelled while it waited is just gone.
			if coroutine.status(running) == "dead" then
				return
			end
			local ok, err = coroutine.resume(running, ...)
			if not ok then
				error(err, 0)
			end
		end)
		return coroutine.yield()
	end
	function sig:Fire(...: any)
		local snapshot = table.clone(listeners)
		for i = 1, #snapshot do
			local entry = snapshot[i]
			if entry.connected then
				runListener(entry.fn, ...)
			end
		end
	end
	function sig:count(): number
		local active = 0
		for i = 1, #listeners do
			if listeners[i].connected then
				active += 1
			end
		end
		return active
	end
	return sig
end

local function makeNode(name: string, className: string)
	local children: { any } = {}
	local childSignals: { [string]: any } = {}
	local attributes: { [string]: any } = {}
	local attrSignals: { [string]: any } = {}

	local node: any = {
		Name = name,
		ClassName = className,
		Parent = nil :: any,
	}

	local mt = {
		__newindex = function(self: any, key: string, value: any)
			if key == "Parent" then
				local oldParent = rawget(self, "_parent")
				if oldParent ~= nil and oldParent._children ~= nil then
					local oldList = oldParent._children
					for i = #oldList, 1, -1 do
						if oldList[i] == self then
							table.remove(oldList, i)
						end
					end
				end
				rawset(self, "_parent", value)
				if value ~= nil and value._children ~= nil then
					value._children[#value._children + 1] = self
					if value._onChildAdded then
						value._onChildAdded(self)
					end
				end
				return
			end
			rawset(self, key, value)
		end,
		__index = function(self: any, key: string)
			if key == "Parent" then
				return rawget(self, "_parent")
			end
			return nil
		end,
	}

	node._children = children
	node._parent = nil
	node._onChildAdded = function(child: any)
		local sig = childSignals[child.Name]
		if sig ~= nil then
			sig:Fire(child)
		end
	end

	function node:FindFirstChild(childName: string): any
		for i = 1, #children do
			if children[i].Name == childName then
				return children[i]
			end
		end
		return nil
	end

	function node:WaitForChild(childName: string): any
		local found = self:FindFirstChild(childName)
		if found ~= nil then
			return found
		end
		local sig = childSignals[childName]
		if sig == nil then
			sig = makeSignal()
			childSignals[childName] = sig
		end
		return sig:Wait()
	end

	function node:SetAttribute(attrName: string, value: any)
		attributes[attrName] = value
		local sig = attrSignals[attrName]
		if sig ~= nil then
			sig:Fire(value)
		end
	end

	function node:GetAttribute(attrName: string): any
		return attributes[attrName]
	end

	function node:GetAttributeChangedSignal(attrName: string): any
		local sig = attrSignals[attrName]
		if sig == nil then
			sig = makeSignal()
			attrSignals[attrName] = sig
		end
		return sig
	end

	return setmetatable(node, mt)
end

function FakeNetwork.new(options: { deferPackets: boolean?, warn: ((...any) -> ())? }?)
	local opts = options or {}
	local deferPackets = opts.deferPackets == true
	local warnHook = opts.warn

	local now = 0
	local deferredQueue: { { target: any, args: { [number]: any, n: number } } } = {}
	local timers: { { fireAt: number, target: any, args: { [number]: any, n: number }, cancelled: boolean, startAt: number } } = {}

	local fakeOs = {
		clock = function()
			return now
		end,
		time = os.time,
	}

	local function runTarget(target: any, args: { [number]: any, n: number })
		local thread: thread
		if type(target) == "thread" then
			thread = target
		else
			thread = coroutine.create(target)
		end
		local ok, err = coroutine.resume(thread, table.unpack(args, 1, args.n))
		if not ok then
			error(err, 0)
		end
	end

	local fakeTask: any = {}

	function fakeTask.spawn(target: any, ...: any): thread
		local thread: thread
		if type(target) == "thread" then
			thread = target
		else
			thread = coroutine.create(target)
		end
		local ok, err = coroutine.resume(thread, ...)
		if not ok then
			error(err, 0)
		end
		return thread
	end

	function fakeTask.defer(target: any, ...: any)
		deferredQueue[#deferredQueue + 1] = {
			target = target,
			args = table.pack(...),
		}
		return target
	end

	function fakeTask.delay(dt: number, target: any, ...: any)
		local entry = {
			fireAt = now + math.max(0, dt or 0),
			startAt = now,
			target = target,
			args = table.pack(...),
			cancelled = false,
		}
		timers[#timers + 1] = entry
		return entry
	end

	-- Cancels a delay() handle, or a thread as task.cancel does: the thread is
	-- closed and any wait() it was in never resumes.
	function fakeTask.cancel(handle: any)
		if type(handle) == "thread" then
			for i = 1, #timers do
				if timers[i].target == handle then
					timers[i].cancelled = true
				end
			end
			coroutine.close(handle)
		elseif type(handle) == "table" and handle.cancelled ~= nil then
			handle.cancelled = true
			handle.target = nil
			handle.args = nil
		end
	end

	function fakeTask.wait(dt: number?): number
		local running = coroutine.running()
		local delayTime = math.max(0, dt or 0)
		local entry = {
			fireAt = now + delayTime,
			startAt = now,
			target = running,
			args = { n = 0 },
			cancelled = false,
		}
		timers[#timers + 1] = entry
		return coroutine.yield()
	end

	local function flushDeferred()
		while #deferredQueue > 0 do
			local item = table.remove(deferredQueue, 1) :: any
			runTarget(item.target, item.args)
		end
	end

	local function advance(dt: number)
		local targetTime = now + dt
		while true do
			local earliestIdx: number? = nil
			local earliestTime = targetTime + 1
			for i = 1, #timers do
				local t = timers[i]
				if not t.cancelled and t.fireAt <= targetTime and t.fireAt < earliestTime then
					earliestTime = t.fireAt
					earliestIdx = i
				end
			end
			if earliestIdx == nil then
				break
			end
			local item = table.remove(timers, earliestIdx) :: any
			if not item.cancelled then
				now = item.fireAt
				if type(item.target) == "thread" and coroutine.status(item.target) == "dead" then
					-- Closed while it waited.
				elseif type(item.target) == "thread" and item.args.n == 0 then
					local elapsed = now - item.startAt
					local ok, err = coroutine.resume(item.target, elapsed)
					if not ok then
						error(err, 0)
					end
				else
					runTarget(item.target, item.args)
				end
				flushDeferred()
			end
		end
		now = targetTime
		flushDeferred()
	end

	-- Shared fake Roblox services
	local replicatedStorage = makeNode("ReplicatedStorage", "ReplicatedStorage")
	local serverHeartbeat = makeSignal()
	local clientHeartbeat = makeSignal()
	local playerRemoving = makeSignal()
	local playersList: { any } = {}
	local clientPlayersBySocket: { [any]: boolean } = {}

	local playersService: any = {
		Name = "Players",
		ClassName = "Players",
		PlayerRemoving = playerRemoving,
	}
	function playersService:GetPlayers()
		return table.clone(playersList)
	end

	local sentPackets: { any } = {}

	local function attachRemoteBehavior(remote: any, isUnreliable: boolean)
		remote.OnServerEvent = makeSignal()
		remote.OnClientEvent = makeSignal()

		function remote:FireServer(buf: any, instances: any)
			local clonedBuf = cloneBuf(buf)
			local instCopy = if type(instances) == "table" then table.clone(instances) else instances
			local player = playersList[1]
			sentPackets[#sentPackets + 1] = {
				direction = "C2S",
				channel = if isUnreliable then "Unreliable" else "Reliable",
				player = player,
				size = if typeof(clonedBuf) == "buffer" then buffer.len(clonedBuf) else 0,
				buf = clonedBuf,
				instances = instCopy,
			}
			if deferPackets then
				fakeTask.defer(function()
					remote.OnServerEvent:Fire(player, clonedBuf, instCopy)
				end)
			else
				remote.OnServerEvent:Fire(player, clonedBuf, instCopy)
			end
		end

		function remote:FireClient(player: any, buf: any, instances: any)
			local clonedBuf = cloneBuf(buf)
			local instCopy = if type(instances) == "table" then table.clone(instances) else instances
			sentPackets[#sentPackets + 1] = {
				direction = "S2C",
				channel = if isUnreliable then "Unreliable" else "Reliable",
				player = player,
				size = if typeof(clonedBuf) == "buffer" then buffer.len(clonedBuf) else 0,
				buf = clonedBuf,
				instances = instCopy,
			}
			local function deliver()
				if clientPlayersBySocket[player] then
					remote.OnClientEvent:Fire(clonedBuf, instCopy)
				end
			end
			if deferPackets then
				fakeTask.defer(deliver)
			else
				deliver()
			end
		end
	end

	local fakeInstance = {
		new = function(className: string): any
			if className == "Folder" then
				return makeNode("Folder", "Folder")
			elseif className == "RemoteEvent" then
				local r = makeNode("RemoteEvent", "RemoteEvent")
				attachRemoteBehavior(r, false)
				return r
			elseif className == "UnreliableRemoteEvent" then
				local r = makeNode("UnreliableRemoteEvent", "UnreliableRemoteEvent")
				attachRemoteBehavior(r, true)
				return r
			end
			return roblox.Instance.new(className)
		end,
	}

	local function makeGame(isServer: boolean)
		local hb = if isServer then serverHeartbeat else clientHeartbeat
		local runService = {
			IsServer = function()
				return isServer
			end,
			IsClient = function()
				return not isServer
			end,
			Heartbeat = hb,
		}
		return {
			GetService = function(_self: any, serviceName: string): any
				if serviceName == "RunService" then
					return runService
				elseif serviceName == "Players" then
					return playersService
				elseif serviceName == "ReplicatedStorage" then
					return replicatedStorage
				end
				error(`FakeNetwork: unsupported service '{serviceName}'`)
			end,
		}
	end

	local env = {}
	function env.addPlayer(playerName: string, bindToClient: boolean?): any
		local p = makeNode(playerName, "Player")
		p.UserId = #playersList + 1
		p.Parent = playersService
		playersList[#playersList + 1] = p
		if bindToClient ~= false then
			clientPlayersBySocket[p] = true
		end
		return p
	end

	function env.removePlayer(player: any)
		for i = #playersList, 1, -1 do
			if playersList[i] == player then
				table.remove(playersList, i)
			end
		end
		playerRemoving:Fire(player)
		player.Parent = nil
		clientPlayersBySocket[player] = nil
	end

	function env.stepHeartbeat()
		serverHeartbeat:Fire(1 / 60)
		clientHeartbeat:Fire(1 / 60)
		flushDeferred()
	end

	function env.sendRawToServer(player: any, isUnreliable: boolean, buf: any, instances: any)
		local folder = replicatedStorage:FindFirstChild("CelerRemotes")
		local remote = folder:FindFirstChild(if isUnreliable then "Unreliable" else "Reliable")
		remote.OnServerEvent:Fire(player, buf, instances)
	end

	function env.sendRawToClient(isUnreliable: boolean, buf: any, instances: any)
		local folder = replicatedStorage:FindFirstChild("CelerRemotes")
		local remote = folder:FindFirstChild(if isUnreliable then "Unreliable" else "Reliable")
		remote.OnClientEvent:Fire(buf, instances)
	end

	function env.getRemotes(): (any, any)
		local folder = replicatedStorage:FindFirstChild("CelerRemotes")
		return folder:FindFirstChild("Reliable"), folder:FindFirstChild("Unreliable")
	end

	-- Delays and waits that are still going to run.
	function env.armedTimers(): number
		local armed = 0
		for _, entry in timers do
			local dead = type(entry.target) == "thread" and coroutine.status(entry.target) == "dead"
			if not entry.cancelled and not dead then
				armed += 1
			end
		end
		return armed
	end

	function env.serverHeartbeatCount(): number
		return serverHeartbeat:count()
	end

	function env.clientHeartbeatCount(): number
		return clientHeartbeat:count()
	end

	env.task = fakeTask
	env.os = fakeOs
	env.Instance = fakeInstance
	env.advance = advance
	env.flushDeferred = flushDeferred
	env.sentPackets = sentPackets
	env.serverGame = makeGame(true)
	env.clientGame = makeGame(false)

	-- An instance-like node for one copy of a module, shared by both sides as
	-- replication would. Pass { [path] = node } to the loaders.
	function env.createModuleNode(name: string): any
		return makeNode(name, "ModuleScript")
	end

	function env.createServerLoader(hosts: { [string]: any }?): any
		return Loader.new({
			game = env.serverGame,
			task = fakeTask,
			os = fakeOs,
			Instance = fakeInstance,
			warn = warnHook,
		}, hosts)
	end

	function env.createClientLoader(hosts: { [string]: any }?): any
		return Loader.new({
			game = env.clientGame,
			task = fakeTask,
			os = fakeOs,
			Instance = fakeInstance,
			warn = warnHook,
		}, hosts)
	end

	return env
end

function FakeNetwork.createPair(options: { deferPackets: boolean?, warn: ((...any) -> ())? }?)
	local net = FakeNetwork.new(options)
	local p1 = net.addPlayer("Player1", true)
	local serverLoader = net.createServerLoader()
	local server = serverLoader:require("src/init.luau")
	local clientLoader = net.createClientLoader()
	local client = clientLoader:require("src/init.luau")
	return {
		server = server,
		client = client,
		player1 = p1,
		net = net,
		serverLoader = serverLoader,
		clientLoader = clientLoader,
	}
end

return FakeNetwork
