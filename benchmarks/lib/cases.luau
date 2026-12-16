--!strict
-- Workloads for the paired benchmark (see paired.luau). Portable: needs only
-- what `env` provides, so the same code runs under Lune and in Studio's VM.
--	env.Vector3      Vector3 library
--	env.part()       a new Instance
--	env.player(i)    a stand-in recipient
-- `celer` is { Protocol, Schema, Config } from one source tree. Networking is
-- simulated: packets go from the send function straight to a client runtime, so
-- these timings never include the engine's remotes.

local clock = os.clock

local function makeSignal(): any
	local listeners: { (...any) -> () } = {}
	local sig = {}
	function sig:Connect(fn: (...any) -> ())
		table.insert(listeners, fn)
		return {
			Disconnect = function()
				local at = table.find(listeners, fn)
				if at ~= nil then
					table.remove(listeners, at)
				end
			end,
		}
	end
	function sig:Fire(...: any)
		for _, fn in listeners do
			fn(...)
		end
	end
	return sig
end

local function makeNode(children: { [string]: any }): any
	local attributes: { [string]: any } = {}
	local node: any = {}
	function node:FindFirstChild(name: string): any
		return children[name]
	end
	node.WaitForChild = node.FindFirstChild
	function node:GetAttribute(name: string): any
		return attributes[name]
	end
	function node:SetAttribute(name: string, value: any)
		attributes[name] = value
	end
	function node:GetAttributeChangedSignal(_name: string): any
		return makeSignal()
	end
	return node
end

-- A server with `recipients` players and one client runtime standing in for all
-- of them.
local function makePair(celer: any, env: any, recipients: number): any
	local function remote(): any
		local node = makeNode({})
		node.OnServerEvent = makeSignal()
		node.OnClientEvent = makeSignal()
		return node
	end
	local reliable, unreliable = remote(), remote()
	local container = makeNode({ CelerRemotes = makeNode({ Reliable = reliable, Unreliable = unreliable }) })
	local players = {}
	for i = 1, recipients do
		players[i] = env.player(i)
	end
	local function game(isServer: boolean): any
		local services: { [string]: any } = {
			RunService = {
				Heartbeat = makeSignal(),
				IsServer = function()
					return isServer
				end,
			},
			Players = {
				PlayerRemoving = makeSignal(),
				GetPlayers = function()
					return table.clone(players)
				end,
			},
		}
		return {
			GetService = function(_self: any, name: string): any
				return services[name]
			end,
		}
	end
	local Protocol = celer.Protocol
	local server = Protocol.createRuntime(game(true), container)
	local client = Protocol.createRuntime(game(false), container)

	local pair = { players = players, server = server, client = client, count = 0 }
	local targets: { any }, bufs: { buffer }, lists: { any }, channels: { any } = {}, {}, {}, {}
	local function capture(channel: any): any
		return function(target: any, buf: buffer, insts: any)
			local n = pair.count + 1
			pair.count = n
			targets[n], bufs[n], lists[n], channels[n] = target, buf, insts or false, channel
		end
	end
	server._sendRel = capture(reliable)
	server._sendUnrel = capture(unreliable)
	local function captureClient(channel: any): any
		local add = capture(channel)
		return function(buf: buffer, insts: any)
			add(players[1], buf, insts)
		end
	end
	client._sendRel = captureClient(reliable)
	client._sendUnrel = captureClient(unreliable)

	function pair.flushServer()
		Protocol.flush(server)
	end
	function pair.flushClient()
		Protocol.flush(client)
	end
	-- Hands every captured packet to the other side's receive function.
	function pair.deliver(toServer: boolean)
		for i = 1, pair.count do
			local insts = lists[i] or nil
			if toServer then
				channels[i].OnServerEvent:Fire(targets[i], bufs[i], insts)
			else
				channels[i].OnClientEvent:Fire(bufs[i], insts)
			end
		end
		-- No frame passes here, so reset the server's per-frame call budget.
		table.clear(server._frameCallCounts)
		pair.count = 0
	end
	function pair.fingerprint(): string
		local lines = {}
		for i = 1, pair.count do
			local held = if lists[i] then #lists[i] else 0
			lines[i] = `{table.find(players, targets[i])}:{held}:{buffer.tostring(bufs[i])}`
		end
		-- Players are flushed in hash order, which differs between runtimes.
		table.sort(lines)
		return table.concat(lines, "\n")
	end
	function pair.register(schemas: { any }, isUnreliable: boolean?, name: string?): (any, any)
		local s = Protocol.register(server, name or "Case", table.unpack(schemas))
		if isUnreliable then
			s:Unreliable()
		end
		local c = Protocol.register(client, name or "Case", table.unpack(schemas))
		if isUnreliable then
			c:Unreliable()
		end
		return s, c
	end
	return pair
end

local function same(a: any, b: any): boolean
	if type(a) ~= "table" or type(b) ~= "table" then
		return a == b
	end
	for k, v in a do
		if not same(v, b[k]) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

-- Listener errors are caught and warned about by Signal, so an assert inside a
-- listener cannot fail a run. An audit records, during the untimed `check`
-- frames, how many values arrived intact and the first that did not; the caller
-- raises after delivery. Nothing here runs in the timed frames.
local function newAudit()
	local audit = { validated = 0, failure = nil :: string? }
	function audit.begin()
		audit.validated, audit.failure = 0, nil
	end
	function audit.fail(message: string)
		if audit.failure == nil then
			audit.failure = message
		end
	end
	-- Never raises: a comparison that throws is a failure like any other.
	function audit.observe(index: number, actual: any, expected: any)
		local ok, equal = pcall(same, actual, expected)
		if not ok then
			audit.fail(`value {index}: comparing it raised: {equal}`)
		elseif not equal then
			audit.fail(`value {index} arrived changed`)
		else
			audit.validated += 1
		end
	end
	-- `count` is how many values the frame must have validated.
	function audit.finish(count: number)
		assert(audit.failure == nil, audit.failure)
		assert(audit.validated == count, `only {audit.validated} of {count} values were validated`)
	end
	return audit
end

-- Faults for the negative tests: they change what a check frame expects to
-- receive and nothing that is sent, so packets and call counts stay identical.
local function perturb(value: any): any
	local kind = type(value)
	if kind == "number" then
		return value + 1
	elseif kind == "string" then
		return value .. "!"
	elseif kind == "boolean" then
		return not value
	elseif kind == "table" then
		local copy = table.clone(value)
		local key = next(value)
		if key == nil then
			copy.fault = true
		else
			copy[key] = perturb(value[key])
		end
		return copy
	end
	return {}
end
local faults: { [string]: ({ any }, number) -> { any } } = {
	-- An early mismatch, then good values.
	first = function(list: { any }, _count: number): { any }
		local copy = table.clone(list)
		copy[1] = perturb(list[1])
		return copy
	end,
	last = function(list: { any }, count: number): { any }
		local copy = table.clone(list)
		copy[count] = perturb(list[count])
		return copy
	end,
	-- A comparison that raises; only table values can, others just differ.
	throw = function(list: { any }, _count: number): { any }
		local copy = table.clone(list)
		copy[1] = setmetatable({}, {
			__index = function()
				error("FAULT_COMPARISON_RAISED")
			end,
		})
		return copy
	end,
}
-- What a check frame expects: `list`, or the fault `env.fault` names applied to it.
local function expectation(env: any, list: { any }, count: number): { any }
	if env.fault == nil then
		return list
	end
	return assert(faults[env.fault], `unknown fault {env.fault}`)(list, count)
end

export type Case = { group: string, name: string, make: (any, any) -> any }
local cases: { Case } = {}
local function add(group: string, name: string, make: (any, any) -> any)
	table.insert(cases, { group = group, name = name, make = make })
end

-- Broadcasts: 32 FireAllClients calls a frame -----------------------------------

local CALLS = 32

local function broadcastCase(recipients: number, schema: (any) -> any, values: (any) -> { any }, uneven: boolean?): (any, any) -> any
	return function(celer: any, env: any): any
		local pair = makePair(celer, env, recipients)
		local server, client = pair.register({ schema(celer.Schema.Data) })
		local data = values(env)
		local extra = env.part()
		local received, expected = 0, nil :: any
		local audit = newAudit()
		client.OnClientEvent:Connect(function(value: any)
			received += 1
			if expected ~= nil then
				local index = (received - 1) % CALLS + 1
				audit.observe(index, value, expected[index])
			end
		end)
		local linkServer, linkClient
		if uneven then
			linkServer = celer.Protocol.register(pair.server, "Link", celer.Schema.Data.Instance)
			linkClient = celer.Protocol.register(pair.client, "Link", celer.Schema.Data.Instance)
			linkClient.OnClientEvent:Connect(function() end)
		end
		local function enqueue()
			if uneven then
				-- Each player's side list starts at its own length.
				for i, player in pair.players do
					for _ = 1, i do
						linkServer:FireClient(player, extra)
					end
				end
			end
			for i = 1, CALLS do
				server:FireAllClients(data[i])
			end
		end
		-- Grow a 0.1.2 tree's broadcast buffer in steps, past the size at which
		-- its typed broadcasts never return.
		local text = celer.Protocol.register(pair.server, "Text", celer.Schema.Data.String)
		celer.Protocol.register(pair.client, "Text", celer.Schema.Data.String)
		for step = 1, 7 do
			text:FireAllClients(string.rep("x", 200 * 2 ^ (step - 1)))
		end
		pair.flushServer()
		pair.deliver(false)

		return {
			run = function(): { [string]: number }
				received = 0
				local t0 = clock()
				enqueue()
				local t1 = clock()
				pair.flushServer()
				local t2 = clock()
				pair.deliver(false)
				local t3 = clock()
				assert(received == CALLS * recipients, "calls were lost")
				return { enqueue = t1 - t0, flush = t2 - t1, deliver = t3 - t2 }
			end,
			check = function(): string
				received, expected = 0, expectation(env, data, CALLS)
				audit.begin()
				enqueue()
				pair.flushServer()
				local sent = pair.fingerprint()
				pair.deliver(false)
				expected = nil
				assert(received == CALLS * recipients, "calls were lost")
				audit.finish(CALLS * recipients)
				return sent
			end,
		}
	end
end

local function perCall(make: (any, number) -> any): (any) -> { any }
	return function(env: any): { any }
		local out = table.create(CALLS)
		for j = 1, CALLS do
			out[j] = make(env, j)
		end
		return out
	end
end

local integerLists = perCall(function(_env: any, j: number): any
	local list = table.create(100)
	for i = 1, 100 do
		list[i] = (j + 3 * i) % 256
	end
	return list
end)
local packedArguments = perCall(function(env: any): any
	return table.pack("InputBegan", nil, env.Vector3.new(1, 2, 3), nil)
end)
local function nestedMap(env: any, j: number, target: any): any
	return {
		Id = j,
		Action = "Attack",
		Position = env.Vector3.new(j, 2, 3),
		Stats = { Health = 100 - j, Speed = 16.5, Tags = { "burning", "slowed" } },
		Hits = { { Damage = 10 + j, Target = target }, { Damage = 25, Critical = true } },
	}
end
local plainMaps = perCall(function(env: any, j: number): any
	return nestedMap(env, j, "Dummy")
end)
local instanceMaps = perCall(function(env: any, j: number): any
	return nestedMap(env, j, env.part())
end)
local function any(D: any): any
	return D.Any
end

for _, n in { 1, 8, 32 } do
	add("broadcast", `Any integers x{n}`, broadcastCase(n, any, integerLists))
	add("broadcast", `Any packed arguments x{n}`, broadcastCase(n, any, packedArguments))
	add("broadcast", `Any nested maps x{n}`, broadcastCase(n, any, plainMaps))
	add("broadcast", `Any maps with Instances x{n}`, broadcastCase(n, any, instanceMaps))
	add("broadcast", `Any maps with Instances, uneven x{n}`, broadcastCase(n, any, instanceMaps, true))
	add("broadcast", `typed integers x{n}`, broadcastCase(n, function(D: any): any
		return { D.NumberU8 }
	end, integerLists))
	add("broadcast", `typed string x{n}`, broadcastCase(n, function(D: any): any
		return D.String
	end, perCall(function(_env: any, j: number): any
		return "player " .. j
	end)))
	add("broadcast", `typed number x{n}`, broadcastCase(n, function(D: any): any
		return D.NumberU8
	end, perCall(function(_env: any, j: number): any
		return j
	end)))
end

-- Client sends: ordinary calls, and calls that keep filling packets ---------------

local function sendCase(schemas: (any) -> { any }, isUnreliable: boolean, calls: number, args: (any) -> { any }): (any, any) -> any
	return function(celer: any, env: any): any
		local pair = makePair(celer, env, 1)
		local server, client = pair.register(schemas(celer.Schema.Data), isUnreliable)
		local values = args(env)
		local count = #values
		local received, checking = 0, false
		local audit = newAudit()
		local expected: { any } = values
		server.OnServerEvent:Connect(function(_player: any, ...: any)
			received += 1
			if checking then
				if select("#", ...) ~= count then
					audit.fail(`call {received} arrived with {select("#", ...)} arguments, not {count}`)
				end
				audit.observe(received, { ... }, expected)
			end
		end)
		local one = values[1]
		local function enqueue()
			if count == 1 then
				for _ = 1, calls do
					client:FireServer(one)
				end
			else
				for _ = 1, calls do
					client:FireServer(table.unpack(values, 1, count))
				end
			end
		end
		return {
			run = function(): { [string]: number }
				received = 0
				local t0 = clock()
				enqueue()
				local t1 = clock()
				pair.flushClient()
				local t2 = clock()
				pair.deliver(true)
				local t3 = clock()
				assert(received == calls, "calls were lost")
				return { enqueue = t1 - t0, flush = t2 - t1, deliver = t3 - t2 }
			end,
			check = function(): string
				received, expected = 0, expectation(env, values, count)
				audit.begin()
				checking = true
				enqueue()
				pair.flushClient()
				local sent = pair.fingerprint()
				pair.deliver(true)
				checking = false
				assert(received == calls, "calls were lost")
				audit.finish(calls)
				return sent
			end,
		}
	end
end

local function ones(n: number): { number }
	return table.create(n, 1)
end
add("send", "Any input map, reliable", sendCase(function(D: any): { any }
	return { D.Any }
end, false, 100, function(env: any): { any }
	return { nestedMap(env, 5, "Dummy") }
end))
add("send", "Any + String, reliable", sendCase(function(D: any): { any }
	return { D.Any, D.String }
end, false, 100, function(_env: any): { any }
	return { { 1, 2, 3, "four" }, "hello" }
end))
add("send", "Any 100 ones, unreliable (4 a packet)", sendCase(function(D: any): { any }
	return { D.Any }
end, true, 100, function(_env: any): { any }
	return { ones(100) }
end))
add("send", "Any 300 ones, unreliable (1 a packet)", sendCase(function(D: any): { any }
	return { D.Any }
end, true, 100, function(_env: any): { any }
	return { ones(300) }
end))
add("send", "Any 300 ones + String, unreliable (1 a packet)", sendCase(function(D: any): { any }
	return { D.Any, D.String }
end, true, 100, function(_env: any): { any }
	return { ones(300), "x" }
end))
for _, row in { { "0.5", 0.5 }, { "0.1", 0.1 } } do
	add("send", `oneOf(F32, F64) {row[1]}`, sendCase(function(D: any): { any }
		return { D.oneOf(D.NumberF32, D.NumberF64) }
	end, false, 1000, function(_env: any): { any }
		return { row[2] }
	end))
end

-- Typed arrays and maps, whose codecs the probes choose ----------------------------

local function typedCase(schema: (any) -> any, value: (any) -> any): (any, any) -> any
	return sendCase(function(D: any): { any }
		return { schema(D) }
	end, false, 250, function(env: any): { any }
		return { value(env) }
	end)
end
-- `count` values from `make`, which takes numbers of a fixed sequence.
local function scrambled(count: number, make: (number) -> any): (any) -> any
	return function(_env: any): any
		local out, seed = table.create(count), 12345
		for i = 1, count do
			seed = (seed * 1103515245 + 12345) % 2147483648
			out[i] = make(seed // 256)
		end
		return out
	end
end
add("typed", "1000 booleans", typedCase(function(D: any): any
	return { D.Boolean }
end, scrambled(1000, function(n: number): any
	return n % 2 == 0
end)))
add("typed", "1000 u8", typedCase(function(D: any): any
	return { D.NumberU8 }
end, scrambled(1000, function(n: number): any
	return n % 256
end)))
add("typed", "100 strings", typedCase(function(D: any): any
	return { D.String }
end, scrambled(100, function(n: number): any
	return "item " .. n % 100000
end)))
add("typed", "100 rows of six u8", typedCase(function(D: any): any
	return { { id = D.NumberU8, x = D.NumberU8, y = D.NumberU8, z = D.NumberU8, orientation = D.NumberU8, animation = D.NumberU8 } }
end, scrambled(100, function(n: number): any
	return { id = n % 256, x = n % 251, y = n % 241, z = n % 239, orientation = n % 233, animation = n % 229 }
end)))
add("typed", "100 map entries", typedCase(function(D: any): any
	return { [D.String] = D.NumberU8 }
end, function(_env: any): any
	local out = {}
	for i = 1, 100 do
		out["key " .. i] = i
	end
	return out
end))
add("typed", "100 vectors", typedCase(function(D: any): any
	return { D.Vector3F32 }
end, function(env: any): any
	local out = table.create(100)
	for i = 1, 100 do
		out[i] = env.Vector3.new(i, i / 2, i / 4)
	end
	return out
end))

-- Receiving 250 messages of 100 rows of six u8 fields ---------------------------

local FIELDS = { "animation", "id", "orientation", "x", "y", "z" }
local ROWS, MESSAGES = 100, 250

-- `read(value)` is the listener's work; every mode must give the same sum.
local function receiveCase(schema: (any, any) -> any, columns: boolean, read: (any) -> number): (any, any) -> any
	return function(celer: any, env: any): any
		local pair = makePair(celer, env, 1)
		local D = celer.Schema.Data
		local row: { [string]: any } = {}
		for _, field in FIELDS do
			row[field] = D.NumberU8
		end
		local server, client = pair.register({ schema(D, row) })
		local payload: any = {}
		for i = 1, ROWS do
			payload[i] = {}
			for f, field in FIELDS do
				payload[i][field] = (i * 7 + f * 31) % 256
			end
		end
		if columns then
			local byField = {}
			for _, field in FIELDS do
				byField[field] = {}
				for i = 1, ROWS do
					byField[field][i] = payload[i][field]
				end
			end
			payload = byField
		end
		local received, sum = 0, 0
		server.OnServerEvent:Connect(function(_player: any, value: any)
			received += 1
			sum += read(value)
		end)
		local function frame(): number
			received, sum = 0, 0
			for _ = 1, MESSAGES do
				client:FireServer(payload)
			end
			pair.flushClient()
			local t0 = clock()
			pair.deliver(true)
			local t1 = clock()
			assert(received == MESSAGES, "calls were lost")
			return t1 - t0
		end
		return {
			run = function(): { [string]: number }
				return { receive = frame() }
			end,
			check = function(): string
				frame()
				return tostring(sum)
			end,
		}
	end
end

local function sumRow(row: any): number
	return row.x + row.y + row.z + row.id + row.animation + row.orientation
end
local scratchRow = {}
local READS: { { any } } = {
	-- mode, schema, columns, { none, one field per row, full rows }
	{
		"array",
		function(_D: any, row: any): any
			return { row }
		end,
		false,
		function(rows: any): number
			local sum = 0
			for i = 1, #rows do
				sum += rows[i].x
			end
			return sum
		end,
		function(rows: any): number
			local sum = 0
			for i = 1, #rows do
				sum += sumRow(rows[i])
			end
			return sum
		end,
	},
	{
		"refilled",
		function(D: any, row: any): any
			return D.refilled({ row })
		end,
		false,
		function(rows: any): number
			local sum = 0
			for i = 1, #rows do
				sum += rows[i].x
			end
			return sum
		end,
		function(rows: any): number
			local sum = 0
			for i = 1, #rows do
				sum += sumRow(rows[i])
			end
			return sum
		end,
	},
	{
		"columns",
		function(D: any, row: any): any
			return D.columns(row)
		end,
		true,
		function(cols: any): number
			local sum = 0
			local xs = cols.x
			for i = 1, #xs do
				sum += xs[i]
			end
			return sum
		end,
		function(cols: any): number
			local sum = 0
			local x, y, z, id, animation, orientation = cols.x, cols.y, cols.z, cols.id, cols.animation, cols.orientation
			for i = 1, #x do
				sum += x[i] + y[i] + z[i] + id[i] + animation[i] + orientation[i]
			end
			return sum
		end,
	},
	{
		"view get",
		function(D: any, row: any): any
			return D.view(row)
		end,
		false,
		function(view: any): number
			local sum = 0
			for i = 1, view:len() do
				sum += view:get(i, "x")
			end
			return sum
		end,
		function(view: any): number
			local sum = 0
			for i = 1, view:len() do
				sum += view:get(i, "x") + view:get(i, "y") + view:get(i, "z")
					+ view:get(i, "id") + view:get(i, "animation") + view:get(i, "orientation")
			end
			return sum
		end,
	},
	{
		"view readInto",
		function(D: any, row: any): any
			return D.view(row)
		end,
		false,
		function(view: any): number
			local sum = 0
			for i = 1, view:len() do
				sum += view:readInto(i, scratchRow).x
			end
			return sum
		end,
		function(view: any): number
			local sum = 0
			for i = 1, view:len() do
				sum += sumRow(view:readInto(i, scratchRow))
			end
			return sum
		end,
	},
}
for _, mode in READS do
	if mode[1] ~= "view readInto" then
		add("receive", `{if mode[1] == "view get" then "view" else mode[1]}, no reads`, receiveCase(mode[2], mode[3], function(): number
			return 0
		end))
	end
	add("receive", `{mode[1]}, x of each row`, receiveCase(mode[2], mode[3], mode[4]))
	add("receive", `{mode[1]}, full rows`, receiveCase(mode[2], mode[3], mode[5]))
end

return { list = cases, makePair = makePair, newAudit = newAudit, faults = faults }
