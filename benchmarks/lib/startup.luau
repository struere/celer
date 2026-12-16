--!strict
-- What a game pays before and during Celer's first use: running the modules,
-- registering events, the first call sent and received, and the second, for
-- comparison. Portable, like cases.luau.

local clock = os.clock

local Startup = {}

Startup.PHASES = { "require", "register", "first send", "first receive", "second send", "second receive" }

local function numbers(n: number, limit: number): { number }
	local out = table.create(n)
	for i = 1, n do
		out[i] = (i * 37) % limit
	end
	return out
end

export type Event = { name: string, schema: (any) -> any, value: any }

-- `name` is "scalars" (no array or map a probe decides about) or "all families".
function Startup.events(name: string, env: any): { Event }
	local V = env.Vector3
	local scalars: { Event } = {
		{ name = "Health", schema = function(D: any) return D.NumberU8 end, value = 50 },
		{ name = "Chat", schema = function(D: any) return D.String end, value = "hello" },
		{
			name = "Move",
			schema = function(D: any)
				return { at = D.Vector3F32, yaw = D.NumberF32, grounded = D.Boolean }
			end,
			value = { at = V.new(1, 2, 3), yaw = 0.5, grounded = true },
		},
		{ name = "Input", schema = function(D: any) return D.Any end, value = { Key = "E", Held = true, 1, 2 } },
	}
	if name == "scalars" then
		return scalars
	end
	local flags, names, rows, map, points = {}, {}, {}, {}, {}
	for i = 1, 1000 do
		flags[i] = i % 3 == 0
	end
	for i = 1, 100 do
		names[i] = "player " .. i
		rows[i] = { x = i, y = i + 1, z = i + 2 }
		map["key " .. i] = i
		points[i] = V.new(i, i / 2, i / 4)
	end
	for _, event in
		{
			{ name = "Bytes", schema = function(D: any) return { D.NumberU8 } end, value = numbers(1000, 256) },
			{ name = "Names", schema = function(D: any) return { D.String } end, value = names },
			{
				name = "Rows",
				schema = function(D: any) return { { x = D.NumberU8, y = D.NumberU8, z = D.NumberU8 } } end,
				value = rows,
			},
			{ name = "Map", schema = function(D: any) return { [D.String] = D.NumberU8 } end, value = map },
			{ name = "Flags", schema = function(D: any) return { D.Boolean } end, value = flags },
			{ name = "Points", schema = function(D: any) return { D.Vector3F32 } end, value = points },
		} :: { Event }
	do
		table.insert(scalars, event)
	end
	return scalars
end

-- One start: `load()` runs a new copy of Celer. Returns seconds per phase.
function Startup.run(load: () -> any, makePair: (any, any, number) -> any, env: any, events: { Event }): { [string]: number }
	local times: { [string]: number } = {}
	local last = clock()
	local function mark(phase: string)
		local now = clock()
		times[phase] = now - last
		last = clock()
	end
	local celer = load()
	mark("require")
	local pair = makePair(celer, env, 1)
	local senders, received = {}, 0
	last = clock()
	for i, event in events do
		local server, client = pair.register({ event.schema(celer.Schema.Data) }, false, event.name)
		senders[i] = client
		server.OnServerEvent:Connect(function()
			received += 1
		end)
	end
	mark("register")
	for _, turn in { "first", "second" } do
		for i, event in events do
			senders[i]:FireServer(event.value)
		end
		pair.flushClient()
		mark(turn .. " send")
		pair.deliver(true)
		mark(turn .. " receive")
	end
	assert(received == 2 * #events, "calls were lost")
	return times
end

return Startup
