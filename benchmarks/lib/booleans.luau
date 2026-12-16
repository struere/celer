--!strict
-- The worker of benchmarks/confirm.luau: the native Booleans row of throughput.luau,
-- with one source tree in the process (fresh) or two that take turns (paired).
-- The payload generator, module loader and fake network are cut out of throughput.luau
-- itself and not copied, so the two cannot drift apart. What differs from its worker:
--   * the clock is also read before and after the fake remote hands a packet over, and
--     after the flush, to tell flushing from delivery;
--   * gcinfo() is read before and after each frame, outside the clocks;
--   * a paired process holds two trees, with a fixed number of warmups and pairs;
--   * after timing, an audit listener takes the place of the counting one.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")
local task = require("@lune/task")

local Booleans = {}

Booleans.TEST = "Booleans"
Booleans.CALLS = 250
Booleans.VALUES = 1000
Booleans.AUDIT_FRAMES = 2

local clock = os.clock

-- Everything in throughput.luau above its receive cases, as a function of `require`.
function Booleans.harness(path: string): any
	local source = fs.readFile(path)
	local stop = string.find(source, "local function buildReceiveCase(", 1, true)
	assert(stop, `{path} has no buildReceiveCase: update Booleans.harness`)
	assert(string.find(source, `local PAYLOADS_PER_FRAME = {Booleans.CALLS}`, 1, true), `{path} no longer sends {Booleans.CALLS} calls a frame`)
	local modules: { [string]: any } = {
		["@lune/fs"] = fs,
		["@lune/luau"] = luau,
		["@lune/process"] = process,
		["@lune/roblox"] = roblox,
		["@lune/task"] = task,
		["./lib/pin"] = {},
	}
	local chunk = "return function(require)\n"
		.. string.sub(source, 1, stop - 1)
		.. "\nreturn { makeLoader = makeLoader, makeBenchEnv = makeBenchEnv, buildCoreWorkload = buildCoreWorkload }\nend"
	return (luau.load(chunk, { debugName = path }) :: any)()(function(name: string): any
		return assert(modules[name], `throughput.luau now needs {name}: update Booleans.harness`)
	end)
end

local PICKS = {
	"useStringForU8Decode",
	"useStringForStringArrayEncode",
	"useStringForStringArrayDecode",
	"useLutForU8StructEncode",
	"useStrByteForU8StructDecode",
	"useStringForDictEncode",
	"useStringForDictDecode",
	"useTreeForBoolEncode",
	"useRowsForBoolDecode",
	"useIpairsForVec3Encode",
}

local function picks(celer: any): { [string]: any }
	local found = celer._Codecs.probeResults
	local chosen: { [string]: any } = { u8EncodeMode = found.u8EncodeMode }
	for _, name in PICKS do
		chosen[name] = found[name] == true
	end
	return chosen
end

local function fingerprint(values: { boolean }): string
	local bits = table.create(#values)
	for i, value in values do
		bits[i] = if value == true then "1" elseif value == false then "0" else "?"
	end
	return table.concat(bits)
end
Booleans.fingerprint = fingerprint

-- One tree with its own server, client and network, set up as runWorkerCase does.
local function makeSide(harness: any, root: string): any
	local env = harness.makeBenchEnv()
	local packets, bytes, handed = 0, 0, 0
	local capture: { string }? = nil
	local create = env.Instance.new
	env.Instance.new = function(class: string): any
		local made = create(class)
		if class == "RemoteEvent" or class == "UnreliableRemoteEvent" then
			local fire = made.FireServer
			made.FireServer = function(remote: any, buf: buffer, instances: any)
				packets += 1
				bytes += buffer.len(buf)
				if capture then
					table.insert(capture, buffer.tostring(buf))
				end
				local start = clock()
				fire(remote, buf, instances)
				handed += clock() - start
			end
		end
		return made
	end

	local sLoader = harness.makeLoader({ game = env.serverGame, task = task, Instance = env.Instance }, true)
	local cLoader = harness.makeLoader({ game = env.clientGame, task = task, Instance = env.Instance }, true)
	local Server = sLoader:require(`{root}/init.luau`)
	local Client = cLoader:require(`{root}/init.luau`)
	for _, celer in { Server, Client } do
		celer.Config.MaxPacketSize = 2_000_000
		celer.Config.FastPathMode = "auto"
	end
	local sSchema = harness.buildCoreWorkload(Server.Data, Booleans.TEST)
	local cSchema, payload = harness.buildCoreWorkload(Client.Data, Booleans.TEST)
	local evS = Server:register(Booleans.TEST, sSchema)
	local evC = Client:register(Booleans.TEST, cSchema)
	local received = 0
	local counter = evS.OnServerEvent:Connect(function()
		received += 1
	end)

	local side = { payload = payload, server = picks(Server), client = picks(Client) }

	-- One frame: seconds of enqueue, flush and delivery, and the heap around it in KB.
	function side.frame(): (number, number, number, number, number)
		received, packets, bytes, handed = 0, 0, 0, 0
		local heap0 = gcinfo()
		local t0 = clock()
		for _ = 1, Booleans.CALLS do
			evC:FireServer(payload)
		end
		local t1 = clock()
		Client:flush()
		local t2 = clock()
		env.stepServerHeartbeat()
		local t3 = clock()
		local heap1 = gcinfo()
		if received ~= Booleans.CALLS or packets == 0 then
			error(`{root}: {received} of {Booleans.CALLS} calls arrived in {packets} packets`, 0)
		end
		return t1 - t0, t2 - t1 - handed, handed + (t3 - t2), heap0, heap1
	end

	-- KB allocated a frame, measured as throughput.luau does: bursts small enough for the
	-- collector to stay out of most of them.
	function side.allocation(): number
		for _, batch in { 1, 5, 25, Booleans.CALLS } do
			local grown = {}
			for i = 1, 35 do
				received = 0
				local before = gcinfo()
				for _ = 1, batch do
					evC:FireServer(payload)
				end
				Client:flush()
				env.stepServerHeartbeat()
				local delta = gcinfo() - before
				assert(received == batch, "a call was lost while measuring allocation")
				if i > 5 and delta >= 0 then
					table.insert(grown, delta)
				end
			end
			table.sort(grown)
			local high = if #grown > 0 then grown[math.max(1, math.floor(#grown * 0.75 + 0.5))] else 0
			if high >= 16 or batch == Booleans.CALLS then
				return high * Booleans.CALLS / batch
			end
		end
		return 0
	end

	-- Untimed. Sends frames with an audit listener in place of the counting one, compares
	-- everything after delivery and returns what went over the wire. The listener only
	-- records: Signal catches an error raised in one, so an assert there proves nothing.
	function side.audit(): any
		counter:Disconnect()
		local calls: { { count: number, value: any } } = {}
		local audit = evS.OnServerEvent:Connect(function(...: any)
			table.insert(calls, { count = select("#", ...), value = (select(2, ...)) })
		end)
		local sent: { string } = {}
		capture = sent
		for _ = 1, Booleans.AUDIT_FRAMES do
			for _ = 1, Booleans.CALLS do
				evC:FireServer(payload)
			end
			Client:flush()
			env.stepServerHeartbeat()
		end
		capture = nil
		audit:Disconnect()

		local expected = Booleans.AUDIT_FRAMES * Booleans.CALLS
		if #calls ~= expected then
			error(`{root}: the audit got {#calls} of {expected} calls`, 0)
		end
		local seen: { [any]: boolean } = {}
		local values = 0
		for i, call in calls do
			local value = call.value
			if call.count ~= 2 or type(value) ~= "table" then
				error(`{root}: call {i} arrived with {call.count - 1} arguments, the first a {type(value)}`, 0)
			end
			if seen[value] or value == payload then
				error(`{root}: call {i} shares its table with another call`, 0)
			end
			seen[value] = true
			for k in value do
				if type(k) ~= "number" or payload[k] == nil then
					error(`{root}: call {i} arrived with an extra key {tostring(k)}`, 0)
				end
			end
			for k = 1, Booleans.VALUES do
				if type(value[k]) ~= "boolean" or value[k] ~= payload[k] then
					error(`{root}: call {i}, value {k} arrived changed: {tostring(value[k])}, not {tostring(payload[k])}`, 0)
				end
				values += 1
			end
		end
		local size = 0
		for _, packet in sent do
			size += #packet
		end
		return {
			calls = #calls,
			values = values,
			packets = #sent,
			packetBytes = size,
			packetSha = serde.hash("sha256", table.concat(sent, "|")),
		}
	end

	return side
end

local function newSamples(count: number): any
	return {
		enqueue = table.create(count, 0),
		flush = table.create(count, 0),
		deliver = table.create(count, 0),
		heap0 = table.create(count, 0),
		heap1 = table.create(count, 0),
	}
end

local function record(samples: any, at: number, side: any)
	local enqueue, flush, deliver, heap0, heap1 = side.frame()
	samples.enqueue[at], samples.flush[at], samples.deliver[at] = enqueue * 1000, flush * 1000, deliver * 1000
	samples.heap0[at], samples.heap1[at] = heap0, heap1
end

-- The affinity this very process runs with. Lune cannot ask, so a PowerShell child reads
-- it from its parent; the handle of a process started through Rokit's `lune` would be the
-- shim's, not Lune's. Done after timing: a job limit cannot be lifted from inside.
local function affinity(): string
	if process.os ~= "windows" then
		return `unavailable on {process.os}`
	end
	local result = process.exec("powershell", {
		"-NoProfile", "-NonInteractive", "-Command",
		`$id = ([wmi]"Win32_Process.Handle='$PID'").ParentProcessId; $p = [Diagnostics.Process]::GetProcessById($id); '\{0} 0x\{1:x}' -f $p.ProcessName, [int64]$p.ProcessorAffinity`,
	})
	local name, mask = string.match(result.stdout, "(%S+) (0x%x+)")
	assert(result.ok and name == "lune" and mask, `could not read the affinity: {result.stdout}{result.stderr}`)
	return mask
end

-- `options`: kind "paired" | "fresh" | "audit", throughput (path), trees ({ { label, root } }
-- in load order), warmups and samples (for a fresh worker the minimums, as in throughput.luau).
function Booleans.run(options: any): any
	local harness = Booleans.harness(options.throughput)
	local sides = {}
	for i, tree in options.trees do
		sides[i] = makeSide(harness, tree.root)
	end

	local warmups, count = options.warmups, options.samples
	local samples = {}
	if options.kind == "paired" then
		assert(#sides == 2, "a paired worker takes two trees")
		for i = 1, 2 do
			samples[i] = newSamples(count)
		end
		for pair = 1 - warmups, count do
			local first = if pair % 2 == 1 then 1 else 2
			for _, which in { first, 3 - first } do
				if pair > 0 then
					record(samples[which], pair, sides[which])
				else
					sides[which].frame()
				end
			end
		end
	elseif options.kind == "fresh" then
		-- throughput.luau's own calibration, warmup and frame counts.
		local side = sides[1]
		local first = {}
		for i = 1, 3 do
			local enqueue, flush, deliver = side.frame()
			first[i] = (enqueue + flush + deliver) * 1000
		end
		table.sort(first)
		local estimate = math.max(first[2], 0.05)
		warmups = math.clamp(math.ceil(150 / estimate), warmups, 100)
		count = math.clamp(math.ceil(400 / estimate), count, 250)
		for _ = 1, warmups do
			side.frame()
		end
		samples[1] = newSamples(count)
		for i = 1, count do
			record(samples[1], i, side)
		end
	else
		assert(options.kind == "audit", `unknown worker kind {options.kind}`)
	end

	local trees = {}
	for i, tree in options.trees do
		local side = sides[i]
		trees[i] = {
			label = tree.label,
			payload = fingerprint(side.payload),
			server = side.server,
			client = side.client,
			allocKB = if options.kind == "fresh" then side.allocation() else nil, -- before the audit drops the counter
			audit = side.audit(),
			samples = samples[i],
		}
	end
	return {
		job = options.job,
		kind = options.kind,
		warmups = warmups,
		count = count,
		calls = Booleans.CALLS,
		runtime = _VERSION,
		pinned = process.env.CELER_PINNED or "",
		affinity = affinity(),
		trees = trees,
	}
end

return Booleans
