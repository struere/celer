--!native
--!optimize 2
-- Linked-list Signal implementation with pooled async coroutines.

local Signal = {}
Signal.__index = Signal

local Connection = {}
Connection.__index = Connection

local hasTask = type(task) == "table" and type(task.spawn) == "function"
local taskSpawn: (any, ...any) -> thread = if hasTask then task.spawn else coroutine.resume :: any
local hasDebugTraceback = type(debug) == "table" and type(debug.traceback) == "function"
local warnFn: (...any) -> () = if type(warn) == "function" then warn else print

local function errorHandler(err: any): string
	if hasDebugTraceback then
		return debug.traceback(tostring(err), 2)
	end
	return tostring(err)
end

local freeThread: thread? = nil

local function runPooled(fn: (...any) -> (), ...: any)
	local selfThread = coroutine.running()
	local ok, err = xpcall(fn, errorHandler, ...)
	if not ok then
		warnFn("Celer listener error:\n" .. tostring(err))
	end
	freeThread = selfThread
end

local function pooledWorker()
	while true do
		runPooled(coroutine.yield())
	end
end

local function spawnAsync(fn: (...any) -> (), ...: any)
	local thread = freeThread
	if thread == nil then
		thread = coroutine.create(pooledWorker)
		coroutine.resume(thread)
	else
		freeThread = nil
	end
	taskSpawn(thread, fn, ...)
end

local function updateSingleFn(sig: any)
	local head = sig._head
	if head ~= nil and head._next == nil and head._mode == 0 and head.Connected then
		sig._singleFn = head._fn
	else
		sig._singleFn = nil
	end
end

function Connection:Disconnect()
	if not self.Connected then
		return
	end
	self.Connected = false
	local sig = self._signal
	local prev = self._prev
	local nextNode = self._next
	if prev ~= nil then
		prev._next = nextNode
	elseif sig._head == self then
		sig._head = nextNode
	end
	if nextNode ~= nil then
		nextNode._prev = prev
	elseif sig._tail == self then
		sig._tail = prev
	end
	self._prev = nil
	self._next = nil
	self._signal = nil
	if sig ~= nil then
		updateSingleFn(sig)
	end
end

local function appendNode(self: any, fn: any, mode: number): any
	local node = setmetatable({
		_signal = self,
		_fn = fn,
		_mode = mode,
		_prev = self._tail,
		_next = nil,
		Connected = true,
	}, Connection)
	local tail = self._tail
	if tail ~= nil then
		tail._next = node
	else
		self._head = node
	end
	self._tail = node
	updateSingleFn(self)
	return node
end

function Signal.new()
	return setmetatable({
		_head = nil,
		_tail = nil,
		_singleFn = nil,
	}, Signal)
end

function Signal:Connect(fn: (...any) -> ())
	if type(fn) ~= "function" then
		error(`Celer: Connect expected function, got {typeof(fn)}`)
	end
	return appendNode(self, fn, 0)
end

function Signal:ConnectAsync(fn: (...any) -> ())
	if type(fn) ~= "function" then
		error(`Celer: ConnectAsync expected function, got {typeof(fn)}`)
	end
	return appendNode(self, fn, 1)
end

function Signal:Once(fn: (...any) -> ())
	if type(fn) ~= "function" then
		error(`Celer: Once expected function, got {typeof(fn)}`)
	end
	return appendNode(self, fn, 2)
end

function Signal:Wait()
	local running = coroutine.running()
	appendNode(self, running, 3)
	return coroutine.yield()
end

function Signal:Fire(...: any)
	local node = self._head
	while node ~= nil do
		local nextNode = node._next
		if node.Connected then
			local mode = node._mode
			local fn = node._fn
			if mode == 0 then
				local ok, err = xpcall(fn, errorHandler, ...)
				if not ok then
					warnFn("Celer listener error:\n" .. tostring(err))
				end
			elseif mode == 1 then
				spawnAsync(fn, ...)
			elseif mode == 2 then
				node:Disconnect()
				local ok, err = xpcall(fn, errorHandler, ...)
				if not ok then
					warnFn("Celer listener error:\n" .. tostring(err))
				end
			else
				node:Disconnect()
				taskSpawn(fn, ...)
			end
		end
		node = nextNode
	end
end

function Signal:DisconnectAll()
	local node = self._head
	while node ~= nil do
		local nextNode = node._next
		node.Connected = false
		node._prev = nil
		node._next = nil
		node._signal = nil
		node = nextNode
	end
	self._head = nil
	self._tail = nil
	self._singleFn = nil
end

Signal._errorHandler = errorHandler
Signal._warnFn = warnFn

return Signal
