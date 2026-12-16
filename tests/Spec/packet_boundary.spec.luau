--!strict
-- Encoding right up to the end of a packet: calls that exactly fill one, calls
-- one byte too long, and how often the queue encodes a call that does not fit.

local FakeNetwork = require("../Harness/FakeNetwork")
local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")
local Instance = roblox.Instance

local Celer = Loader.new():require("src/init.luau")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Queue = Celer._Queue

local TOO_BIG = "payload exceeds maximum packet size"

local function expectError(fn: () -> (), label: string, pattern: string)
	local ok, err = pcall(fn)
	assert(not ok, `expected an error for {label}`)
	assert(string.find(tostring(err), pattern, 1, true) ~= nil, `{label}: got "{err}", expected "{pattern}"`)
end

-- 1. A Data.oneOf whose f32 variant does not fit is followed by a one-byte one,
-- right at the 900-byte cap of an unreliable packet.
do
	local pair = FakeNetwork.createPair()
	local server, client, net = pair.server, pair.client, pair.net
	local function schemas(D: any): (any, any)
		return D.Buffer, D.oneOf(D.NumberF32, D.literal(0.1), D.NumberF64)
	end
	local evS = server:register("Boundary", schemas(server.Data)):Unreliable()
	local evC = client:register("Boundary", schemas(client.Data)):Unreliable()
	net.flushDeferred()
	local got: { { any } } = {}
	evS.OnServerEvent:Connect(function(_player: any, buf: buffer, value: number)
		table.insert(got, { buf, value })
	end)

	for _, warm in { false, true } do
		for length = 886, 890 do
			table.clear(got)
			local sent = buffer.create(length)
			buffer.fill(sent, 0, length % 256)
			if warm then
				-- A call already queued must arrive whatever happens to the next.
				evC:FireServer(buffer.create(1), 0.5)
				if length <= 889 then
					evC:FireServer(sent, 0.1)
				else
					expectError(function()
						evC:FireServer(sent, 0.1)
					end, `{length} bytes after a call`, TOO_BIG)
				end
				client:flush()
				assert(buffer.len(got[1][1]) == 1 and got[1][2] == 0.5, "the earlier call arrives")
				table.remove(got, 1)
			elseif length <= 889 then
				evC:FireServer(sent, 0.1)
				client:flush()
			else
				expectError(function()
					evC:FireServer(sent, 0.1)
				end, `{length} bytes`, TOO_BIG)
				client:flush()
			end
			if length <= 889 then
				local last = net.sentPackets[#net.sentPackets]
				assert(buffer.len(last.buf) == length + 11, `{length}: packet of {buffer.len(last.buf)} bytes`)
				assert(#got == 1 and got[1][2] == 0.1, `{length}: delivered`)
				assert(buffer.tostring(got[1][1]) == buffer.tostring(sent), `{length}: contents`)
			else
				assert(#got == 0, `{length}: not delivered`)
			end
			-- The next send is unaffected.
			table.clear(got)
			evC:FireServer(buffer.create(3), 0.1)
			client:flush()
			assert(#got == 1 and buffer.len(got[1][1]) == 3 and got[1][2] == 0.1, `{length}: the next send`)
		end
	end
end

-- 2. Every number choice encodes into a buffer of exactly its own size, at any
-- offset, writing nothing outside it, and picks the same variant as it does
-- with room to spare.
do
	local nan = 0 / 0
	local values = { 0, -0, 1, 0.5, 0.1, -0.1, 255, 256, 65535, 65504, 1e-8, 2 ^ 24 + 1, 1e300, -1e300, math.huge, -math.huge, nan }
	local choices: { [string]: any } = {
		["f32, literal, f64"] = Data.oneOf(Data.NumberF32, Data.literal(0.1), Data.NumberF64),
		["f32, f64"] = Data.oneOf(Data.NumberF32, Data.NumberF64),
		["f32, fixed"] = Data.oneOf(Data.NumberF32, Data.fixed(-1, 1, 8)),
		["f16, f32, literal, any"] = Data.oneOf(Data.NumberF16, Data.NumberF32, Data.literal(0.1), Data.Any),
		["u8, f32, f64"] = Data.oneOf(Data.NumberU8, Data.NumberF32, Data.NumberF64),
		["u8, u16, any"] = Data.oneOf(Data.NumberU8, Data.NumberU16, Data.Any),
		["f32, string"] = Data.oneOf(Data.NumberF32, Data.String),
		["any"] = Data.Any,
	}
	local roomy = buffer.create(128)
	for label, schema in choices do
		local codec = Compiler.compileType(schema, Celer.Config)
		for _, value in values do
			local okRoomy, size = pcall(codec.encode, roomy, 0, value, {})
			assert(okRoomy, `{label}: {value}: {size}`)
			local want = buffer.readstring(roomy, 0, size)
			for _, offset in { 0, 1, 7 } do
				-- Exactly enough room: bytes before the call keep their guard.
				local exact = buffer.create(offset + size)
				buffer.fill(exact, 0, 0xA5)
				local ok, stop = pcall(codec.encode, exact, offset, value, {})
				assert(ok and stop == offset + size, `{label}: {value} at {offset}: {stop}`)
				assert(buffer.readstring(exact, offset, size) == want, `{label}: {value} at {offset}: other bytes`)
				assert(buffer.readstring(exact, 0, offset) == string.rep("\xA5", offset), `{label}: wrote before its offset`)
				-- One byte short: raises the error the queue answers by growing.
				if size > 0 then
					local okShort, err = pcall(codec.encode, buffer.create(offset + size - 1), offset, value, {})
					assert(not okShort and string.find(tostring(err), "out of bounds", 1, true) ~= nil, `{label}: {value} short: {err}`)
				end
			end
			local back = buffer.create(size)
			buffer.writestring(back, 0, want)
			local _, stop = codec.decode(back, 0, size, {})
			assert(stop == size, `{label}: {value}: decodes to its own end`)
		end
	end
	-- The first variant that keeps a value takes it.
	local picks = Compiler.compileType(choices["f32, literal, f64"], Celer.Config)
	for value, index in { [0.5] = 0, [0.1] = 1, [0.2] = 2, [1e300] = 2, [math.huge] = 0 } do
		picks.encode(roomy, 0, value, {})
		assert(buffer.readu8(roomy, 0) == index, `{value} took variant {buffer.readu8(roomy, 0)}, not {index}`)
	end
end

-- A codec for strings that appends `held` Instances first and counts calls.
local attempts: { number } = {}
local function counted(held: number?): (buffer, number, any, { any }) -> number
	return function(buf: buffer, off: number, v: any, instances: { any }): number
		table.insert(attempts, off)
		for _ = 1, held or 0 do
			table.insert(instances, "instance")
		end
		if type(v) ~= "string" then
			error("expected string")
		end
		buffer.writeu16(buf, off, #v)
		buffer.writestring(buf, off + 2, v)
		return off + 2 + #v
	end
end
local function expectAttempts(want: { number }, label: string)
	local got = table.concat(attempts, ",")
	assert(got == table.concat(want, ","), `{label}: encoded at {got}, expected {table.concat(want, ",")}`)
	table.clear(attempts)
end
local function packets(q: any): { { calls: number, size: number, held: number, bytes: string } }
	local out = {}
	q:flush(function(buf: buffer, instances: { any }?)
		table.insert(out, {
			calls = buffer.readu16(buf, 0),
			size = buffer.len(buf),
			held = #(instances or {}),
			bytes = buffer.tostring(buf),
		})
	end, nil)
	return out
end

-- 3. A call that does not fit is encoded again only after something changed:
-- once per buffer growth and once for a new packet.
for _, write in {
	{
		"writeVar1",
		function(q: any, id: number, held: number, v: any)
			q:writeVar1(id, counted(held), true, v)
		end,
	},
	{
		"writeVar",
		function(q: any, id: number, held: number, v: any)
			local encode = counted(held)
			q:writeVar(id, nil, function(buf: buffer, off: number, instances: { any }, value: any): number
				return encode(buf, off, value, instances)
			end, v)
		end,
	},
} :: { { any } } do
	local label, send = write[1], write[2]
	-- Growth: 64 -> 128 -> 256.
	local q = Queue.new(900, 64, 4096)
	send(q, 1, 1, string.rep("a", 200))
	expectAttempts({ 4, 4, 4 }, `{label}: growth`)
	-- The same event again goes on in the same run: one growth to 512.
	send(q, 1, 1, string.rep("b", 200))
	expectAttempts({ 206, 206 }, `{label}: growth in a run`)
	-- 408 bytes are used, so 600 more do not fit the packet: grown to 900 once,
	-- then started over in a new packet.
	send(q, 1, 1, string.rep("c", 600))
	expectAttempts({ 408, 408, 4 }, `{label}: a new packet`)
	-- With the buffer at the cap, one failure is enough to start a new packet.
	send(q, 1, 1, string.rep("d", 600))
	expectAttempts({ 606, 4 }, `{label}: a new packet from a full buffer`)
	-- A value that fails for good is not tried again, and changes nothing.
	expectError(function()
		send(q, 1, 1, 5)
	end, `{label}: bad value`, "expected string")
	expectAttempts({ 606 }, `{label}: bad value`)
	expectError(function()
		send(q, 2, 1, 5)
	end, `{label}: bad value, another event`, "expected string")
	expectAttempts({ 608 }, `{label}: bad value, another event`)
	assert(q.callCount == 1 and #q.instances == 1 and q.offset == 606, `{label}: state after a bad value`)
	-- Too big for any packet: the packet sealed for it is put back.
	expectError(function()
		send(q, 1, 1, string.rep("e", 900))
	end, `{label}: too big`, TOO_BIG)
	expectAttempts({ 606, 4 }, `{label}: too big`)
	assert(q.callCount == 1 and #q.instances == 1 and q.offset == 606 and #q.sealedPackets == 2, `{label}: state after a refused call`)
	send(q, 1, 1, "f")
	table.clear(attempts)

	local sent = packets(q)
	assert(#sent == 3, `{label}: {#sent} packets`)
	assert(sent[1].calls == 2 and sent[1].size == 408 and sent[1].held == 2, `{label}: packet 1`)
	assert(sent[2].calls == 1 and sent[2].size == 606 and sent[2].held == 1, `{label}: packet 2`)
	assert(sent[3].calls == 2 and sent[3].size == 609 and sent[3].held == 2, `{label}: packet 3`)
	assert(string.sub(sent[1].bytes, 1, 4) == "\2\0\1\2", `{label}: packet 1 holds one run of two calls`)
	-- The refused call leaves the run open. The next value needs no new header.
	assert(string.sub(sent[3].bytes, 1, 4) == "\2\0\1\2", `{label}: packet 3 holds one run of two calls`)
	assert(string.sub(sent[3].bytes, 607) == "\1\0f", `{label}: packet 3's second call`)
end

-- 4. A bad call in a fresh packet, after one that filled the last: the error is
-- the codec's own, and the earlier call still goes out.
do
	local q = Queue.new(900, 900, 4096)
	q:writeVar1(1, counted(), false, string.rep("a", 890))
	table.clear(attempts)
	expectError(function()
		q:writeVar1(1, counted(), false, 5)
	end, "a bad value after a full packet", "expected string")
	local sent = packets(q)
	assert(#sent == 1 and sent[1].calls == 1 and sent[1].size == 896, "the earlier call")
	table.clear(attempts)
end

-- 5. Through the public API: an invalid call after a valid one raises and
-- leaves the valid one alone, for every way arguments are encoded.
do
	local pair = FakeNetwork.createPair()
	local server, client, net = pair.server, pair.client, pair.net
	local held = Instance.new("Part")
	local cases: { { any } } = {
		{ "Fixed", function(D: any) return { D.NumberU16 } end, { 7 }, { "x" } },
		{ "FixedInstance", function(D: any) return { D.Instance, D.NumberU8 } end, { held, 1 }, { held, "x" } },
		{ "Sized", function(D: any) return { { D.NumberU8 } } end, { { 1, 2 } }, { { 1, "x" } } },
		{ "One", function(D: any) return { D.String } end, { "ok" }, { 5 } },
		{ "Tuple", function(D: any) return { D.Any, D.String } end, { { held, 1 }, "ok" }, { { held, 1 }, 5 } },
		{ "Any", function(D: any) return { D.Any } end, { { a = held } }, { { a = held, b = print } } },
	}
	for _, case in cases do
		local name, schema, good, bad = case[1], case[2], case[3], case[4]
		local evS = server:register(name, table.unpack(schema(server.Data)))
		local evC = client:register(name, table.unpack(schema(client.Data)))
		net.flushDeferred()
		local got = 0
		evS.OnServerEvent:Connect(function()
			got += 1
		end)
		evC:FireServer(table.unpack(good))
		assert(not pcall(evC.FireServer, evC, table.unpack(bad)), `{name}: a bad call raises`)
		evC:FireServer(table.unpack(good))
		client:flush()
		local last = net.sentPackets[#net.sentPackets]
		assert(got == 2, `{name}: {got} valid calls arrived`)
		assert(#(last.instances or {}) % 2 == 0 and #(last.instances or {}) <= 2, `{name}: the bad call left an Instance behind`)
	end
end

print("packet_boundary.spec: passed")
