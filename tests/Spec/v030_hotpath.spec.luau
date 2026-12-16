--!strict
-- v0.3.0 hot-path work (track 2): Dict encode/decode polish (A2), unrolled
-- 6-8 argument codecs and non-vararg fixed writers (A3), sizeFn on Data.String
-- and Data.Buffer (A4), and Stats.LastDecodeError (A5).

local FakeNetwork = require("../Harness/FakeNetwork")
local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")
local Instance = roblox.Instance
local Vector3 = roblox.Vector3

local function expectError(fn: () -> (), label: string, pattern: string?)
	local ok, err = pcall(fn)
	assert(not ok, `expected an error for {label}`)
	if pattern ~= nil then
		assert(string.find(tostring(err), pattern, 1, true) ~= nil, `{label}: got "{err}", expected "{pattern}"`)
	end
end

local function packResults(...: any): { [any]: any, n: number }
	return table.pack(...)
end

local function bytesOf(buf: buffer): string
	return buffer.tostring(buf)
end

-- 1. A2: Dict encode and decode, on both fast-path modes.
do
	local encodedBy: { [string]: string } = {}
	local shared: { [string]: number } = { alpha = 1, [""] = 2, mid = 128, z = 255, [string.rep("k", 255)] = 9 }
	for _, mode in { "string", "loop" } do
		local celer = Loader.new():require("src/init.luau")
		celer.Config.FastPathMode = mode
		local D = celer.Data
		local function compile(schema: any): any
			return celer._Compiler.compileType(schema, celer.Config)
		end
		local open = compile({ [D.String] = D.NumberU8 })

		local function roundTrip(codec: any, value: any, size: number?): ({ [string]: number }, number, buffer)
			local buf = buffer.create(size or 65536)
			local last = codec.encode(buf, 0, value, {})
			local out, read = codec.decode(buf, 0, last, {})
			assert(read == last, `{mode}: decode read {read}, encode wrote {last}`)
			return out, last, buf
		end
		local function same(a: { [string]: number }, b: { [string]: number }, label: string)
			for k, v in a do
				assert(b[k] == v, `{mode} {label}: key of length {#k} is {b[k]}, expected {v}`)
			end
			for k in b do
				assert(a[k] ~= nil, `{mode} {label}: unexpected key of length {#k}`)
			end
		end

		-- The empty map and the empty key.
		local empty, emptyEnd = roundTrip(open, {})
		assert(next(empty) == nil and emptyEnd == 2, `{mode}: empty map takes two bytes, took {emptyEnd}`)
		-- An empty key at the very end of a buffer of exactly the encoded size.
		local oneEmpty, oneEnd = roundTrip(open, { [""] = 7 }, 9)
		assert(oneEnd == 9 and oneEmpty[""] == 7, `{mode}: empty key in an exact buffer ({oneEnd})`)
		local mixed = { [""] = 0, a = 1, bb = 255, [string.rep("x", 100)] = 3 }
		same(mixed, (roundTrip(open, mixed)), "empty key among others")

		-- 255-byte keys use the grouped layout (mode byte 0); 256 use the general one.
		local k255 = { [string.rep("a", 255)] = 5, b = 6 }
		local out255, _, buf255 = roundTrip(open, k255)
		assert(buffer.readu8(buf255, 2) == 0, `{mode}: 255-byte key uses the grouped layout`)
		same(k255, out255, "255-byte key")
		local k256 = { [string.rep("a", 256)] = 5, b = 6, [""] = 7 }
		local out256, _, buf256 = roundTrip(open, k256)
		assert(buffer.readu8(buf256, 2) == 1, `{mode}: 256-byte key uses the general layout`)
		same(k256, out256, "256-byte key")
		local k5000 = { [string.rep("q", 5000)] = 1 }
		same(k5000, (roundTrip(open, k5000)), "5000-byte key")

		-- Many entries, past the sizes the string path packs at once.
		for _, count in { 1, 2, 7, 8, 15, 16, 31, 32, 33, 64, 100 } do
			local many: { [string]: number } = {}
			for i = 1, count do
				many[`key{i}`] = (i * 7) % 256
			end
			same(many, (roundTrip(open, many)), `{count} entries`)
		end

		-- A key limit of 5 applies to encoding and decoding.
		local limited = compile(D.map(D.string(5), D.NumberU8, 10))
		local five = { [""] = 1, a = 2, abcde = 3 }
		same(five, (roundTrip(limited, five)), "limit of 5")
		expectError(function()
			roundTrip(limited, { abcdef = 1 })
		end, `{mode}: 6-byte key against a limit of 5`, "exceeds limit")
		local longKey = buffer.create(256)
		local longEnd = open.encode(longKey, 0, { abcdef = 1 }, {})
		expectError(function()
			limited.decode(longKey, 0, longEnd, {})
		end, `{mode}: 6-byte key decoded against a limit of 5`, "exceeds limit")
		local manyKeys: { [string]: number } = {}
		for i = 1, 11 do
			manyKeys[`k{i}`] = i
		end
		expectError(function()
			roundTrip(limited, manyKeys)
		end, `{mode}: 11 entries against a map limit of 10`, "map length")

		-- Wrong keys and values.
		expectError(function()
			roundTrip(open, { [1] = 2 } :: any)
		end, `{mode}: number key`, "expected string key")
		expectError(function()
			roundTrip(open, { [{}] = 2 } :: any)
		end, `{mode}: table key`)
		expectError(function()
			roundTrip(open, { a = "x" } :: any)
		end, `{mode}: string value`, "expected number value")
		expectError(function()
			roundTrip(open, { a = true } :: any)
		end, `{mode}: boolean value`)
		expectError(function()
			roundTrip(open, "no" :: any)
		end, `{mode}: not a table`, "expected table")
		local clamped = roundTrip(open, { a = 300, b = -5, c = 0 / 0, d = 255, e = 0, f = math.huge })
		assert(
			clamped.a == 255 and clamped.b == 0 and clamped.c == 0 and clamped.d == 255 and clamped.e == 0 and clamped.f == 255,
			`{mode}: out-of-range values clamp ({clamped.a}, {clamped.b}, {clamped.c}, {clamped.f})`
		)
		-- A failed encode leaves nothing behind: the next one is complete.
		local after = { fine = 10 }
		same(after, (roundTrip(open, after)), "after a failed encode")

		-- Corrupt data raises instead of reading outside the slice.
		local good = buffer.create(64)
		local goodEnd = open.encode(good, 0, { a = 1 }, {})
		local bad = buffer.create(64)
		buffer.copy(bad, 0, good, 0, goodEnd)
		buffer.writeu8(bad, 7, 200) -- key length runs past the slice
		expectError(function()
			open.decode(bad, 0, 64, {})
		end, `{mode}: key length past the slice`)
		buffer.copy(bad, 0, good, 0, goodEnd)
		buffer.writeu32(bad, 3, 4) -- slice longer than its pairs
		expectError(function()
			open.decode(bad, 0, 64, {})
		end, `{mode}: slice longer than its pairs`)

		encodedBy[mode] = bytesOf((select(3, roundTrip(open, shared))))
	end
	-- Both modes write the same bytes for the same table.
	assert(encodedBy.string == encodedBy.loop, "string and loop modes encode a map to the same bytes")
	print("v030_hotpath.spec: Dict encode and decode passed")
end

-- 2. A3: 6 to 9 argument codecs round trip, with every kind of argument.
do
	local celer = Loader.new():require("src/init.luau")
	local D = celer.Data
	for n = 0, 10 do
		local schemas: { any } = {}
		local values: { any } = {}
		for i = 1, n do
			local pick = i % 4
			if pick == 1 then
				schemas[i], values[i] = D.NumberU8, i
			elseif pick == 2 then
				schemas[i], values[i] = D.String, `s{i}`
			elseif pick == 3 then
				schemas[i], values[i] = D.optional(D.NumberI16), if i % 2 == 1 then nil else -i
			else
				schemas[i], values[i] = D.Vector3F32, Vector3.new(i, i + 1, i + 2)
			end
		end
		local tuple = celer._Compiler.compileTuple(schemas, celer.Config)
		assert(tuple.argCount == n, "argCount")
		local buf = buffer.create(512)
		local last = tuple.encode(buf, 0, {}, table.unpack(values, 1, n))
		local got = packResults(tuple.decode(buf, 0, last, {}))
		assert(got[1] == last, `{n} args: decode ends at {got[1]}, encode at {last}`)
		assert(got.n == n + 1, `{n} args: decode returns {got.n - 1} values`)
		for i = 1, n do
			assert(got[i + 1] == values[i], `{n} args: argument {i} is {tostring(got[i + 1])}`)
		end
		-- Short and long input are cut or filled like the unrolled sizes always were.
		if n >= 1 and n <= 8 then
			local clone = buffer.create(512)
			local longer = table.clone(values)
			longer[n + 1], longer[n + 2] = "ignored", "also ignored"
			local extra = tuple.encode(clone, 0, {}, table.unpack(longer, 1, n + 2))
			assert(extra == last, `{n} args: extra arguments are ignored`)
		end
	end
	print("v030_hotpath.spec: unrolled codecs passed")
end

-- Events, arities 0 to 9, over the fake network.
local MAX_ARITY = 9

local function fixedSchemas(D: any, n: number): { any }
	local list = {}
	for i = 1, n do
		list[i] = D.NumberU8
	end
	return list
end

-- A string first, then optional numbers: variable size, with nil holes.
local function variableSchemas(D: any, n: number): { any }
	local list = {}
	for i = 1, n do
		list[i] = if i == 1 then D.String else D.optional(D.NumberU8)
	end
	return list
end

local function fixedValues(n: number): { any }
	local list = {}
	for i = 1, n do
		list[i] = i * 10
	end
	return list
end

local function variableValues(n: number): { any }
	local list = {}
	for i = 1, n do
		list[i] = if i == 1 then `s{n}` elseif i % 2 == 0 then nil else i
	end
	return list
end

local function checkArgs(got: { [any]: any, n: number }, offset: number, values: { any }, n: number, label: string)
	assert(got.n == n + offset, `{label}: {got.n - offset} arguments arrived, expected {n}`)
	for i = 1, n do
		assert(got[i + offset] == values[i], `{label}: argument {i} is {tostring(got[i + offset])}, expected {tostring(values[i])}`)
	end
end

-- 3. A3: FireServer, FireClient, FireClients, FireAllClients and FireAllExcept
-- deliver exactly their arguments, for every count, fixed and variable.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local p1 = pair.player1
	local p2 = net.addPlayer("Player2", false)

	local kinds = {
		{ prefix = "F", schemas = fixedSchemas, values = fixedValues, first = 0 },
		{ prefix = "V", schemas = variableSchemas, values = variableValues, first = 1 },
	}
	local serverEvents: { [string]: any } = {}
	local clientEvents: { [string]: any } = {}
	for _, kind in kinds do
		for n = kind.first, MAX_ARITY do
			local name = `{kind.prefix}{n}`
			serverEvents[name] = s:register(name, table.unpack(kind.schemas(s.Data, n)))
			clientEvents[name] = c:register(name, table.unpack(kind.schemas(c.Data, n)))
		end
	end
	net.flushDeferred()

	local serverLog: { [string]: { any } } = {}
	local clientLog: { [string]: { any } } = {}
	for name, ev in serverEvents do
		serverLog[name] = {}
		ev.OnServerEvent:Connect(function(...: any)
			table.insert(serverLog[name], packResults(...))
		end)
	end
	for name, ev in clientEvents do
		clientLog[name] = {}
		ev.OnClientEvent:Connect(function(...: any)
			table.insert(clientLog[name], packResults(...))
		end)
	end

	local function packetsTo(player: any): { string }
		local out = {}
		for _, pkt in net.sentPackets do
			if pkt.direction == "S2C" and pkt.player == player then
				table.insert(out, bytesOf(pkt.buf))
			end
		end
		return out
	end
	local function same(a: { string }, b: { string }, label: string)
		assert(#a == #b and #a > 0, `{label}: {#a} and {#b} packets`)
		for i = 1, #a do
			assert(a[i] == b[i], `{label}: packet {i} differs between players`)
		end
	end

	for _, kind in kinds do
		for n = kind.first, MAX_ARITY do
			local name = `{kind.prefix}{n}`
			local label = `{name}`
			local values = kind.values(n)

			-- Client to server.
			clientEvents[name]:FireServer(table.unpack(values, 1, n))
			c:flush()
			local log = serverLog[name]
			assert(#log == 1, `{label}: FireServer delivered {#log} calls`)
			assert(log[1][1] == p1, `{label}: FireServer sender`)
			checkArgs(log[1], 1, values, n, `{label} FireServer`)

			-- Server to client.
			local ev = serverEvents[name]
			local seen = clientLog[name]
			local function step(fire: () -> (), expected: number, what: string)
				table.clear(net.sentPackets)
				local before = #seen
				fire()
				s:flush()
				net.flushDeferred()
				assert(#seen - before == expected, `{label}: {what} delivered {#seen - before} calls, expected {expected}`)
				if expected > 0 then
					checkArgs(seen[#seen], 0, values, n, `{label} {what}`)
				end
			end
			step(function()
				ev:FireClient(p1, table.unpack(values, 1, n))
			end, 1, "FireClient")
			step(function()
				ev:FireClients({ p1, p2 }, table.unpack(values, 1, n))
			end, 1, "FireClients")
			same(packetsTo(p1), packetsTo(p2), `{label} FireClients`)
			step(function()
				ev:FireAllClients(table.unpack(values, 1, n))
			end, 1, "FireAllClients")
			same(packetsTo(p1), packetsTo(p2), `{label} FireAllClients`)
			step(function()
				ev:FireAllExcept(p2, table.unpack(values, 1, n))
			end, 1, "FireAllExcept(p2)")
			assert(#packetsTo(p2) == 0, `{label}: FireAllExcept skips its player`)
			step(function()
				ev:FireAllExcept(p1, table.unpack(values, 1, n))
			end, 0, "FireAllExcept(p1)")
			assert(#packetsTo(p2) > 0, `{label}: FireAllExcept reaches the others`)
			-- A recipient listed twice gets two calls.
			step(function()
				ev:FireClients({ p1, p1 }, table.unpack(values, 1, n))
			end, 2, "FireClients twice")
		end
	end
	print("v030_hotpath.spec: fire paths for 0 to 9 arguments passed")
end

-- 4. A3: InvokeServer and InvokeClient for 0 to 9 arguments and results.
do
	local pair = FakeNetwork.createPair()
	local s, c, net = pair.server, pair.client, pair.net
	local p1 = pair.player1
	local serverFns: { any } = {}
	local clientFns: { any } = {}
	for n = 0, MAX_ARITY do
		serverFns[n] = s:register(`Fn{n}`, table.unpack(fixedSchemas(s.Data, n))):Response(table.unpack(fixedSchemas(s.Data, n)))
		clientFns[n] = c:register(`Fn{n}`, table.unpack(fixedSchemas(c.Data, n))):Response(table.unpack(fixedSchemas(c.Data, n)))
	end
	net.flushDeferred()

	for n = 0, MAX_ARITY do
		local values = fixedValues(n)
		serverFns[n].OnServerInvoke = function(player: any, ...: any)
			assert(player == p1, "invoke player")
			return ...
		end
		clientFns[n].OnClientInvoke = function(...: any)
			return ...
		end

		local fromClient, fromServer
		net.task.spawn(function()
			fromClient = packResults(clientFns[n]:InvokeServer(table.unpack(values, 1, n)))
		end)
		c:flush()
		s:flush()
		assert(fromClient ~= nil, `Fn{n}: InvokeServer returned`)
		checkArgs(fromClient, 0, values, n, `Fn{n} InvokeServer`)

		net.task.spawn(function()
			fromServer = packResults(serverFns[n]:InvokeClient(p1, table.unpack(values, 1, n)))
		end)
		s:flush()
		c:flush()
		assert(fromServer ~= nil, `Fn{n}: InvokeClient returned`)
		checkArgs(fromServer, 0, values, n, `Fn{n} InvokeClient`)
	end
	print("v030_hotpath.spec: invokes for 0 to 9 arguments passed")
end

-- 5. A3: a call that fails after sealing the packet for it puts the packet back.
do
	local function fillSize(n: number, shape: string): number
		return if shape == "scalar" then n else 12 * n
	end
	for _, shape in { "scalar", "vector" } do
		for n = 1, 6 do
			for _, direction in { "C2S", "S2C" } do
				local pair = FakeNetwork.createPair()
				local s, c, net = pair.server, pair.client, pair.net
				local p1 = pair.player1
				local size = fillSize(n, shape)
				-- Room for exactly three calls: the fourth starts a new packet.
				local maxSize = 4 + 3 * size
				s.Config.MaxPacketSize = maxSize
				c.Config.MaxPacketSize = maxSize
				local function schemas(D: any): { any }
					local list = {}
					for i = 1, n do
						list[i] = if shape == "scalar" then D.NumberU8 else D.Vector3F32
					end
					return list
				end
				local evS = s:register("Roll", table.unpack(schemas(s.Data)))
				local evC = c:register("Roll", table.unpack(schemas(c.Data)))
				net.flushDeferred()
				local got: { { any } } = {}
				evS.OnServerEvent:Connect(function(_p: any, ...: any)
					table.insert(got, packResults(...))
				end)
				evC.OnClientEvent:Connect(function(...: any)
					table.insert(got, packResults(...))
				end)

				local function good(tag: number): { any }
					local list = {}
					for i = 1, n do
						list[i] = if shape == "scalar" then (tag + i) % 250 else Vector3.new(tag, i, 0)
					end
					return list
				end
				local function badAt(tag: number, position: number): { any }
					local list = good(tag)
					list[position] = "wrong"
					return list
				end
				local function fire(args: { any })
					if direction == "C2S" then
						evC:FireServer(table.unpack(args, 1, n))
					else
						evS:FireClient(p1, table.unpack(args, 1, n))
					end
				end
				local function flush(): number
					table.clear(net.sentPackets)
					if direction == "C2S" then
						c:flush()
					else
						s:flush()
					end
					net.flushDeferred()
					return #net.sentPackets
				end

				local expected: { { any } } = {}
				local function send(tag: number)
					local args = good(tag)
					fire(args)
					table.insert(expected, args)
				end

				-- A bad call in an empty queue, and in one with room.
				for _, position in { 1, n } do
					expectError(function()
						fire(badAt(0, position))
					end, `{shape} {n} {direction}: bad call, empty queue, position {position}`)
					send(1)
					expectError(function()
						fire(badAt(0, position))
					end, `{shape} {n} {direction}: bad call with room, position {position}`)
					-- Fill the packet, then fail the call that needs a new one.
					send(2)
					send(3)
					expectError(function()
						fire(badAt(0, position))
					end, `{shape} {n} {direction}: bad call after a full packet, position {position}`)
					expectError(function()
						fire(badAt(0, position))
					end, `{shape} {n} {direction}: bad call again`)
					send(4)
					send(5)
					local packets = flush()
					assert(packets == 2, `{shape} {n} {direction}: failed calls leave 2 packets for 5 calls, got {packets}`)
					assert(#got == #expected, `{shape} {n} {direction}: {#got} calls arrived, expected {#expected}`)
					for i, args in expected do
						for j = 1, n do
							assert(got[i][j] == args[j], `{shape} {n} {direction}: call {i} argument {j}`)
						end
					end
					table.clear(got)
					table.clear(expected)
				end
			end
		end
	end
	print("v030_hotpath.spec: rollback after a failed seal passed")
end

-- 5b. The same, counting packets.
do
	for _, shape in { "scalar", "vector" } do
		for n = 1, 6 do
			local pair = FakeNetwork.createPair()
			local s, c, net = pair.server, pair.client, pair.net
			local size = if shape == "scalar" then n else 12 * n
			local maxSize = 4 + 3 * size
			c.Config.MaxPacketSize = maxSize
			s.Config.MaxPacketSize = maxSize
			local function schemas(D: any): { any }
				local list = {}
				for i = 1, n do
					list[i] = if shape == "scalar" then D.NumberU8 else D.Vector3F32
				end
				return list
			end
			local evS = s:register("Count", table.unpack(schemas(s.Data)))
			local evC = c:register("Count", table.unpack(schemas(c.Data)))
			net.flushDeferred()
			local count = 0
			evS.OnServerEvent:Connect(function()
				count += 1
			end)
			local function args(tag: number, bad: boolean): { any }
				local list = {}
				for i = 1, n do
					list[i] = if shape == "scalar" then (tag + i) % 250 else Vector3.new(tag, i, 0)
				end
				if bad then
					list[n] = "wrong"
				end
				return list
			end
			table.clear(net.sentPackets)
			for tag = 1, 3 do
				evC:FireServer(table.unpack(args(tag, false), 1, n))
			end
			expectError(function()
				evC:FireServer(table.unpack(args(0, true), 1, n))
			end, `{shape} {n}: wrong type`)
			evC:FireServer(table.unpack(args(4, false), 1, n))
			c:flush()
			assert(count == 4, `{shape} {n}: {count} calls arrived`)
			local sent = 0
			for _, pkt in net.sentPackets do
				if pkt.direction == "C2S" then
					sent += 1
				end
			end
			assert(sent == 2, `{shape} {n}: a failed call between full packets still makes 2 packets, got {sent}`)
		end
	end
	print("v030_hotpath.spec: packet counts after a failed call passed")
end

-- 6. A3: Instance limit retries on fixed events of one to five Instances.
do
	for n = 1, 5 do
		for _, direction in { "C2S", "S2C" } do
			local pair = FakeNetwork.createPair()
			local s, c, net = pair.server, pair.client, pair.net
			local p1 = pair.player1
			-- One call per packet, exactly: n Instances fill the side list.
			s.Config.MaxInstancesPerPacket = n
			c.Config.MaxInstancesPerPacket = n
			local function schemas(D: any): { any }
				local list = {}
				for i = 1, n do
					list[i] = D.Instance
				end
				list[n + 1] = D.NumberU8
				return list
			end
			local evS = s:register("Many", table.unpack(schemas(s.Data)))
			local evC = c:register("Many", table.unpack(schemas(c.Data)))
			local otherS = s:register("Other", s.Data.Instance)
			local otherC = c:register("Other", c.Data.Instance)
			net.flushDeferred()
			local got: { string } = {}
			local function note(...: any)
				local parts = {}
				for i = 1, n do
					parts[i] = (select(i, ...) :: any).Name
				end
				table.insert(got, `{table.concat(parts, ",")}:{select(n + 1, ...)}`)
			end
			evS.OnServerEvent:Connect(function(_p: any, ...: any)
				note(...)
			end)
			evC.OnClientEvent:Connect(function(...: any)
				note(...)
			end)
			local otherGot: { string } = {}
			otherS.OnServerEvent:Connect(function(_p: any, inst: any)
				table.insert(otherGot, inst.Name)
			end)
			otherC.OnClientEvent:Connect(function(inst: any)
				table.insert(otherGot, inst.Name)
			end)

			local function folder(name: string): any
				local f = Instance.new("Folder")
				f.Name = name
				return f
			end
			local function args(tag: number): { any }
				local list = {}
				for i = 1, n do
					list[i] = folder(`i{tag}_{i}`)
				end
				list[n + 1] = tag
				return list
			end
			local function fire(list: { any })
				if direction == "C2S" then
					evC:FireServer(table.unpack(list, 1, n + 1))
				else
					evS:FireClient(p1, table.unpack(list, 1, n + 1))
				end
			end
			local function flush(): number
				table.clear(net.sentPackets)
				if direction == "C2S" then
					c:flush()
				else
					s:flush()
				end
				net.flushDeferred()
				return #net.sentPackets
			end

			for tag = 1, 4 do
				fire(args(tag))
			end
			-- An Instance in place of a number fails after the earlier ones are written.
			local bad = args(9)
			bad[n + 1] = "wrong"
			expectError(function()
				fire(bad)
			end, `{n} {direction}: wrong type after Instances`)
			fire(args(5))
			local packets = flush()
			assert(packets == 5, `{n} {direction}: five calls of {n} Instances need 5 packets, got {packets}`)
			assert(#got == 5, `{n} {direction}: {#got} calls arrived`)
			for i, tag in { 1, 2, 3, 4, 5 } do
				local names = {}
				for j = 1, n do
					names[j] = `i{tag}_{j}`
				end
				assert(got[i] == `{table.concat(names, ",")}:{tag}`, `{n} {direction}: call {i} is {got[i]}`)
			end
			-- A call that can never fit raises and leaves the queue usable.
			if n >= 2 then
				-- Limits are read when an event registers, so this one gets the lower one.
				s.Config.MaxInstancesPerPacket = n - 1
				c.Config.MaxInstancesPerPacket = n - 1
				local neverS = s:register("Never", table.unpack(schemas(s.Data)))
				local neverC = c:register("Never", table.unpack(schemas(c.Data)))
				net.flushDeferred()
				neverS.OnServerEvent:Connect(function()
					table.insert(got, "never")
				end)
				neverC.OnClientEvent:Connect(function()
					table.insert(got, "never")
				end)
				table.clear(got)
				if direction == "C2S" then
					otherC:FireServer(folder("before"))
				else
					otherS:FireClient(p1, folder("before"))
				end
				expectError(function()
					if direction == "C2S" then
						neverC:FireServer(table.unpack(args(7), 1, n + 1))
					else
						neverS:FireClient(p1, table.unpack(args(7), 1, n + 1))
					end
				end, `{n} {direction}: more Instances than a packet allows`, "Instance side list limit exceeded")
				if direction == "C2S" then
					otherC:FireServer(folder("after"))
				else
					otherS:FireClient(p1, folder("after"))
				end
				flush()
				assert(#otherGot == 2 and otherGot[#otherGot - 1] == "before" and otherGot[#otherGot] == "after", `{n} {direction}: queue still works`)
				assert(#got == 0, "the refused call sent nothing")
			end
		end
	end
	print("v030_hotpath.spec: Instance limit retries passed")
end

-- 7-8. End-to-end String and Buffer events (kept after dropping sizeFn due to interpreted regression).
do
	-- An unreliable packet holds 900 bytes.
	local LENGTHS = { 0, 10, 254, 255, 1000 }
	local UNRELIABLE_LENGTHS = { 0, 10, 254, 255, 800 }
	local function asString(value: any): string
		return if type(value) == "string" then value else buffer.tostring(value)
	end
	local function make(kind: string, len: number): any
		if kind == "String" then
			return string.rep(string.char(97 + len % 26), len)
		end
		local b = buffer.create(len)
		buffer.fill(b, 0, len % 251)
		return b
	end

	for _, kind in { "String", "Buffer" } do
		for _, unreliable in { false, true } do
			local pair = FakeNetwork.createPair()
			local s, c, net = pair.server, pair.client, pair.net
			local p1 = pair.player1
			local p2 = net.addPlayer("Player2", false)
			local evS = s:register("Sized", s.Data[kind])
			local evC = c:register("Sized", c.Data[kind])
			if unreliable then
				evS:Unreliable()
				evC:Unreliable()
			end
			net.flushDeferred()
			local atServer: { string } = {}
			local atClient: { string } = {}
			evS.OnServerEvent:Connect(function(_p: any, value: any)
				assert(typeof(value) == (if kind == "String" then "string" else "buffer"), "received type")
				table.insert(atServer, asString(value))
			end)
			evC.OnClientEvent:Connect(function(value: any)
				table.insert(atClient, asString(value))
			end)

			for _, len in if unreliable then UNRELIABLE_LENGTHS else LENGTHS do
				local value = make(kind, len)
				local text = asString(value)
				table.clear(atServer)
				table.clear(atClient)
				evC:FireServer(value)
				c:flush()
				assert(#atServer == 1 and atServer[1] == text, `{kind} {len} FireServer`)
				evS:FireClient(p1, value)
				s:flush()
				net.flushDeferred()
				assert(#atClient == 1 and atClient[1] == text, `{kind} {len} FireClient`)
				evS:FireAllClients(value)
				s:flush()
				net.flushDeferred()
				assert(#atClient == 2 and atClient[2] == text, `{kind} {len} FireAllClients`)
				evS:FireAllExcept(p2, value)
				evS:FireClients({ p1, p2 }, value)
				s:flush()
				net.flushDeferred()
				assert(#atClient == 4 and atClient[4] == text, `{kind} {len} FireAllExcept and FireClients`)
			end

			-- Many calls in a row share one run and arrive in order.
			table.clear(atServer)
			for i = 1, 300 do
				evC:FireServer(make(kind, i % 40))
			end
			c:flush()
			assert(#atServer == 300, `{kind}: 300 calls arrived as {#atServer}`)
			for i = 1, 300 do
				assert(atServer[i] == asString(make(kind, i % 40)), `{kind}: call {i}`)
			end
		end
	end
	print("v030_hotpath.spec: String and Buffer events passed")
end

-- 9. A4: limits, wrong types, and packet size for String and Buffer events.
do
	for _, kind in { "String", "Buffer" } do
		local lower = string.lower(kind)
		local pair = FakeNetwork.createPair()
		local s, c, net = pair.server, pair.client, pair.net
		local p1 = pair.player1
		local maxPacket = 100
		s.Config.MaxPacketSize = maxPacket
		c.Config.MaxPacketSize = maxPacket
		local evS = s:register("Lim", s.Data[lower](10))
		local evC = c:register("Lim", c.Data[lower](10))
		local bigS = s:register("Big", s.Data[kind])
		local bigC = c:register("Big", c.Data[kind])
		net.flushDeferred()
		local function make(len: number): any
			if kind == "String" then
				return string.rep("z", len)
			end
			return buffer.create(len)
		end
		local wrongType: any = if kind == "String" then 5 else "text"
		local gotLim: { number } = {}
		evS.OnServerEvent:Connect(function(_p: any, value: any)
			table.insert(gotLim, if type(value) == "string" then #value else buffer.len(value))
		end)
		evC.OnClientEvent:Connect(function(value: any)
			table.insert(gotLim, if type(value) == "string" then #value else buffer.len(value))
		end)
		local gotBig: { number } = {}
		local function noteBig(value: any)
			table.insert(gotBig, if type(value) == "string" then #value else buffer.len(value))
		end
		bigS.OnServerEvent:Connect(function(_p: any, value: any)
			noteBig(value)
		end)
		bigC.OnClientEvent:Connect(function(value: any)
			noteBig(value)
		end)

		-- Over the length limit, wrong type: the same errors as before, and nothing is queued.
		expectError(function()
			evC:FireServer(make(11))
		end, `{kind}: over limit (FireServer)`, "exceeds limit")
		expectError(function()
			evS:FireClient(p1, make(11))
		end, `{kind}: over limit (FireClient)`, "exceeds limit")
		expectError(function()
			evS:FireAllClients(make(11))
		end, `{kind}: over limit (FireAllClients)`, "exceeds limit")
		expectError(function()
			evC:FireServer(wrongType)
		end, `{kind}: wrong type (FireServer)`, `expected {lower}`)
		expectError(function()
			evS:FireClient(p1, wrongType)
		end, `{kind}: wrong type (FireClient)`, `expected {lower}`)
		expectError(function()
			evS:FireAllClients(wrongType)
		end, `{kind}: wrong type (FireAllClients)`, `expected {lower}`)
		expectError(function()
			evC:FireServer(nil :: any)
		end, `{kind}: nil`, `expected {lower}`)
		c:flush()
		s:flush()
		net.flushDeferred()
		assert(#gotLim == 0, "refused calls sent nothing")
		evC:FireServer(make(10))
		evS:FireClient(p1, make(0))
		c:flush()
		s:flush()
		net.flushDeferred()
		assert(#gotLim == 2, "valid calls still arrive")
		table.clear(gotLim)

		-- Packet size: the call and its 4 bytes of framing fit exactly or raise.
		local biggest = maxPacket - 5 -- count (2) + event header (2) + length byte (1)
		bigC:FireServer(make(biggest))
		c:flush()
		bigS:FireClient(p1, make(biggest))
		s:flush()
		net.flushDeferred()
		assert(#gotBig == 2 and gotBig[1] == biggest and gotBig[2] == biggest, `{kind}: a call that fills a packet`)
		table.clear(gotBig)
		for _, len in { biggest + 1, 300, 5000 } do
			expectError(function()
				bigC:FireServer(make(len))
			end, `{kind} of {len} (FireServer)`, "payload exceeds maximum packet size")
			expectError(function()
				bigS:FireClient(p1, make(len))
			end, `{kind} of {len} (FireClient)`, "payload exceeds maximum packet size")
			expectError(function()
				bigS:FireAllClients(make(len))
			end, `{kind} of {len} (FireAllClients)`, "payload exceeds maximum packet size")
		end

		-- Calls that do not fit one packet together split across several.
		table.clear(net.sentPackets)
		for i = 1, 3 do
			bigC:FireServer(make(60 + i))
		end
		c:flush()
		assert(#gotBig == 3 and gotBig[1] == 61 and gotBig[2] == 62 and gotBig[3] == 63, `{kind}: split calls arrive in order`)
		local sent = 0
		for _, pkt in net.sentPackets do
			if pkt.direction == "C2S" then
				sent += 1
			end
		end
		assert(sent == 3, `{kind}: three 60-byte calls make three packets of {maxPacket}, got {sent}`)
		table.clear(gotBig)
		-- Small and large calls mix: the first two share a packet.
		table.clear(net.sentPackets)
		bigC:FireServer(make(20))
		bigC:FireServer(make(30))
		bigC:FireServer(make(60))
		c:flush()
		assert(#gotBig == 3 and gotBig[1] == 20 and gotBig[2] == 30 and gotBig[3] == 60, `{kind}: mixed calls`)
		sent = 0
		for _, pkt in net.sentPackets do
			if pkt.direction == "C2S" then
				sent += 1
			end
		end
		assert(sent == 2, `{kind}: calls of 20, 30 and 60 make two packets, got {sent}`)
	end
	print("v030_hotpath.spec: String and Buffer limits and packet size passed")
end

-- 10. A5: Stats.LastDecodeError.
do
	local warnings: { string } = {}
	local pair = FakeNetwork.createPair({
		warn = function(...: any)
			table.insert(warnings, tostring((...)))
		end,
	})
	local s, c, net = pair.server, pair.client, pair.net
	local p1 = pair.player1
	s.Config.MaxStringLength = 5
	local evS = s:register("Text", s.Data.String)
	local evC = c:register("Text", c.Data.String)
	local numS = s:register("Num", s.Data.NumberU8)
	local numC = c:register("Num", c.Data.NumberU8)
	net.flushDeferred()
	local gotText: { string } = {}
	local gotNum: { number } = {}
	evS.OnServerEvent:Connect(function(_p: any, text: string)
		table.insert(gotText, text)
	end)
	numS.OnServerEvent:Connect(function(_p: any, n: number)
		table.insert(gotNum, n)
	end)

	local start = s:stats()
	assert(start.DecodeErrors == 0 and start.LastDecodeError == nil, "no decode error at the start")
	assert(table.isfrozen(start), "stats are a frozen snapshot")

	-- A string over the server's limit fails to decode.
	evC:FireServer("too long for five")
	c:flush()
	local first = s:stats()
	assert(first.DecodeErrors == 1, `one decode error, got {first.DecodeErrors}`)
	assert(type(first.LastDecodeError) == "string", "the error is kept")
	assert(string.find(first.LastDecodeError :: string, "exceeds limit 5", 1, true) ~= nil, `limit error: {first.LastDecodeError}`)
	assert(start.LastDecodeError == nil, "an earlier snapshot does not change")
	assert(#gotText == 0, "the call was dropped")

	-- Good packets leave it as it was.
	numC:FireServer(7)
	evC:FireServer("ok")
	c:flush()
	local second = s:stats()
	assert(#gotNum == 1 and gotNum[1] == 7 and gotText[1] == "ok", "good calls arrive")
	assert(second.DecodeErrors == 1 and second.LastDecodeError == first.LastDecodeError, "a good packet keeps the last error")

	-- A packet cut short, then one that is not a buffer.
	local trunc = buffer.create(3)
	buffer.writeu16(trunc, 0, 1)
	buffer.writeu8(trunc, 2, 1)
	net.sendRawToServer(p1, false, trunc, nil)
	local third = s:stats()
	assert(third.DecodeErrors == 2, "the cut packet counts")
	assert(type(third.LastDecodeError) == "string" and third.LastDecodeError ~= first.LastDecodeError, `newest error replaces the last: {third.LastDecodeError}`)
	assert(string.find(third.LastDecodeError :: string, "underrun", 1, true) ~= nil, `underrun: {third.LastDecodeError}`)
	net.sendRawToServer(p1, false, "not a buffer" :: any, nil)
	local fourth = s:stats()
	assert(fourth.DecodeErrors == 3 and type(fourth.LastDecodeError) == "string" and fourth.LastDecodeError ~= third.LastDecodeError, `not a buffer: {fourth.LastDecodeError}`)
	numC:FireServer(8)
	c:flush()
	assert(gotNum[2] == 8, "calls still arrive after errors")
	assert(s:stats().LastDecodeError == fourth.LastDecodeError, "still the newest error")

	-- Another runtime starts clean.
	local other = FakeNetwork.createPair()
	assert(other.server:stats().LastDecodeError == nil and other.client:stats().LastDecodeError == nil, "a new runtime has none")
	assert(c:stats().LastDecodeError == nil and c:stats().DecodeErrors == 0, "the client had no decode errors")
	print("v030_hotpath.spec: LastDecodeError passed")
end

-- 11. A3: the writers that take their arguments as parameters leave a queue
-- exactly as the one that takes a vararg does, through failed calls, seals,
-- Instance limits and growth. `oracle` supplies that vararg writer.
local function differential(celer: any, oracle: any, label: string)
	local newQueue = celer._Queue
	local pool: { any } = {}
	for i = 1, 8 do
		local folder = Instance.new("Folder")
		folder.Name = `pool{i}`
		pool[i] = folder
	end
	local seed = 12345
	local function random(n: number): number
		seed = (seed * 1103515245 + 12345) % 2147483648
		return (seed // 65536) % n
	end
	local function strip(err: any): string
		local text = tostring(err)
		return string.match(text, "Celer:.*") or text
	end
	local function queueState(q: any): string
		local parts = { q.offset, q.callCount, #q.instances, q._runEventId, q._runCount, #q.sealedPackets }
		local list = table.concat(parts :: { any }, ",")
		return list .. ":" .. buffer.tostring(q.buf):sub(1, q.offset)
	end
	local function sameQueues(a: any, b: any, where: string)
		assert(queueState(a) == queueState(b), `{where}: queues differ`)
		for i = 1, #a.instances do
			assert(a.instances[i] == b.instances[i], `{where}: side list differs at {i}`)
		end
		assert(#a.sealedPackets == #b.sealedPackets, `{where}: sealed packet count`)
		for i, packet in a.sealedPackets do
			local other = b.sealedPackets[i]
			assert(buffer.tostring(packet.buf) == buffer.tostring(other.buf), `{where}: sealed packet {i} bytes`)
			assert(packet.callCount == other.callCount and packet.runCountOff == other.runCountOff, `{where}: sealed packet {i} header`)
			assert(#(packet.instances or {}) == #(other.instances or {}), `{where}: sealed packet {i} Instances`)
		end
	end

	local compared = 0
	for _, shape in { "scalar", "vector", "instance" } do
		for k = 0, 5 do
			if shape ~= "scalar" and k == 0 then
				continue
			end
			celer.Config.MaxInstancesPerPacket = 2 * math.max(k, 1)
			local schemas: { any } = {}
			for i = 1, k do
				schemas[i] = if shape == "scalar" then celer.Data.NumberU8 elseif shape == "vector" then celer.Data.Vector3F32 else celer.Data.Instance
			end
			local tuple = celer._Compiler.compileTuple(schemas, celer.Config)
			assert(tuple.fixedSize ~= nil, "fixed")
			local writer = newQueue.fixedWriter(tuple)
			local fixedSize = tuple.fixedSize :: number
			local hasInstance = tuple.hasInstance
			for round = 1, 6 do
				local maxSize = 2 + 3 + fixedSize + random(2 * fixedSize + 4)
				local a = newQueue.new(maxSize, 8)
				local b = oracle.new(maxSize, 8)
				for step = 1, 70 do
					local roll = random(100)
					local isFunction = roll >= 70
					local bad = (roll >= 60 and roll < 70) or roll >= 85
					local args: { any } = {}
					for i = 1, k do
						args[i] = if shape == "scalar" then random(256) elseif shape == "vector" then Vector3.new(step, i, round) else pool[1 + random(#pool)]
					end
					if bad and k > 0 then
						args[1 + random(k)] = "wrong"
					end
					local extra = if random(4) == 0 then 2 else 0
					for i = 1, extra do
						args[k + i] = "extra"
					end
					local eventId = 1 + random(2)
					local request: number? = if isFunction then 1 + random(0x7000) else nil
					local okA, errA = pcall(writer, a, eventId, request, fixedSize, hasInstance, tuple.encode, table.unpack(args, 1, k + extra))
					local okB, errB = pcall(oracle.writeFixed, b, eventId, request, fixedSize, hasInstance, tuple.encode, table.unpack(args, 1, k + extra))
					assert(okA == okB, `{label} {shape} {k} round {round} step {step}: {tostring(errA)} / {tostring(errB)}`)
					if not okA then
						assert(strip(errA) == strip(errB), `{label} {shape} {k} step {step}: "{strip(errA)}" / "{strip(errB)}"`)
					end
					sameQueues(a, b, `{label} {shape} {k} round {round} step {step}`)
					compared += 1
				end
				a:sealCurrent()
				b:sealCurrent()
				sameQueues(a, b, `{label} {shape} {k} round {round} end`)
			end
		end
	end
	celer.Config.MaxInstancesPerPacket = 256
	return compared
end

do
	local celer = Loader.new():require("src/init.luau")
	local compared = differential(celer, celer._Queue, "vararg writer")
	assert(compared > 3000, "enough steps compared")
	print(`v030_hotpath.spec: fixed writers match the vararg writer over {compared} steps`)
end

print("v030_hotpath.spec: passed")
