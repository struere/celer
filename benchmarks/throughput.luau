--!strict
-- Lune throughput benchmark for the six Courier workloads, receive modes, and 5-arg zero-alloc dispatch.
-- Runs each configuration in a fresh subprocess for isolated heap/GC measurements.
-- Usage: lune run benchmarks/throughput.luau [--rounds N] [--frames N] [--warmup N] [--suite all|core|receive|fivearg] [--mode all|interpreted|native] [--fastpath auto|string|loop] [--heap MB] [--out results.csv]
-- On Windows it pins itself and its workers to the performance cores (lib/pin.luau). Start `--worker` from a script of
-- your own through benchmarks/pinned.ps1, or Windows will move long runs to the efficiency cores.
-- A worker holds little memory, so the collector runs often and how often depends
-- on what loading left behind. `--heap 64` keeps that many MB alive, as a game
-- does: use it when a change moves decoding that it does not touch.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local task = require("@lune/task")

local Pin = require("./lib/pin")

local DEFAULT_ROUNDS = 11
local DEFAULT_WARMUP_FRAMES = 15
local DEFAULT_MEASURE_FRAMES = 40
local PAYLOADS_PER_FRAME = 250

-- Shim Vector3 as Luau's native vector primitive so Vectors mirrors Roblox Vector3 layout instead of Lune userdata FFI.
local NativeVector3 = {
	new = vector.create,
	zero = vector.zero,
	one = vector.one,
}

-- Lightweight module loader that forwards `codegenEnabled` for interpreted vs @native runs.
local function makeLoader(globals: { [string]: any }, codegenEnabled: boolean)
	local cache: { [string]: any } = {}
	local nodes: { [string]: any } = {}

	local function moduleFile(path: string): string?
		if fs.isFile(path .. ".luau") then
			return path .. ".luau"
		elseif fs.isFile(path .. "/init.luau") then
			return path .. "/init.luau"
		end
		return nil
	end

	local function nodeFor(dir: string, name: string, parent: any): any
		local path = if dir == "" then name else `{dir}/{name}`
		if nodes[path] then
			return nodes[path]
		end
		local node = setmetatable({ Name = name, Parent = parent, __path = path }, {
			__tostring = function()
				return name
			end,
		})
		nodes[path] = node
		if fs.isDir(path) then
			for _, entry in fs.readDir(path) do
				local childName = string.gsub(entry, "%.luau$", "")
				if childName ~= "init" and (entry ~= childName or fs.isDir(`{path}/{entry}`)) then
					node[childName] = nodeFor(path, childName, node)
				end
			end
		end
		return node
	end

	local function requirePath(path: string): any
		local cached = cache[path]
		if cached ~= nil then
			return cached
		end
		-- Roblox compiles `Vector3.new` to a vector builtin; do the same here so the
		-- bench does not pay a table lookup and C call that a real client skips.
		local source = string.gsub(fs.readFile(path), "Vector3%.new%(", "vector.create(")
		local dir, file = string.match(path, "^(.*)/([^/]+)$")
		dir = dir or ""
		file = file or path
		local moduleName = string.gsub(file :: string, "%.luau$", "")

		local function folderNode(folder: string): any
			local parentDir, folderName = string.match(folder, "^(.*)/([^/]+)$")
			local parent = if parentDir then folderNode(parentDir) else nil
			return nodeFor(parentDir or "", folderName or folder, parent)
		end

		local scriptNode = if moduleName == "init"
			then folderNode(dir :: string)
			else folderNode(dir :: string)[moduleName]

		local customRequire = function(target: any): any
			if type(target) == "table" and target.__path then
				local resolved = moduleFile(target.__path)
				assert(resolved, `no module at {target.__path}`)
				return requirePath(resolved :: string)
			end
			error(`unsupported require {tostring(target)}`)
		end

		-- Wrap in a factory function WITHOUT passing `environment` to `luau.load`,
		-- keeping LUAU_SAFEENV active so Luau fastcalls and @native codegen actually run.
		local directive = if codegenEnabled then "--!native\n--!optimize 2\n" else "--!optimize 2\n"
		local wrapped = directive
			.. "return function(script, require, game, task, Instance, Vector3, Vector2, CFrame, Enum, Color3, BrickColor, UDim, UDim2, NumberRange, Rect, Vector3int16, Vector2int16, Region3int16, Faces, Axes)\n"
			.. source
			.. "\nend"

		local factory = luau.load(wrapped, {
			debugName = path,
			codegenEnabled = codegenEnabled,
		})()
		local res = factory(
			scriptNode,
			customRequire,
			globals.game,
			globals.task,
			globals.Instance or roblox.Instance,
			NativeVector3,
			roblox.Vector2,
			roblox.CFrame,
			roblox.Enum,
			roblox.Color3,
			roblox.BrickColor,
			roblox.UDim,
			roblox.UDim2,
			roblox.NumberRange,
			roblox.Rect,
			roblox.Vector3int16,
			roblox.Vector2int16,
			roblox.Region3int16,
			roblox.Faces,
			roblox.Axes
		)
		cache[path] = res
		return res
	end

	return {
		require = function(_self: any, path: string): any
			return requirePath(path)
		end,
	}
end

local function makeBenchEnv()
	local function makeSig()
		local fns: { { fn: (...any) -> (), connected: boolean } } = {}
		return {
			Connect = function(_self: any, fn: (...any) -> ())
				local entry = { fn = fn, connected = true }
				fns[#fns + 1] = entry
				return {
					Connected = true,
					Disconnect = function(conn: any)
						conn.Connected = false
						entry.connected = false
					end,
				}
			end,
			Wait = function() end,
			Fire = function(_self: any, ...: any)
				for i = 1, #fns do
					local entry = fns[i]
					if entry.connected then
						entry.fn(...)
					end
				end
			end,
		}
	end

	local function makeNode(name: string)
		local children = {}
		local attrs: { [string]: any } = {}
		local node: any = { Name = name, Parent = nil :: any }
		local mt = {
			__newindex = function(self: any, k: string, v: any)
				if k == "Parent" then
					rawset(self, "_parent", v)
					if v ~= nil and v._children ~= nil then
						v._children[#v._children + 1] = self
					end
					return
				end
				rawset(self, k, v)
			end,
			__index = function(self: any, k: string)
				if k == "Parent" then
					return rawget(self, "_parent")
				end
				return nil
			end,
		}
		node._children = children
		function node:FindFirstChild(n: string)
			for i = 1, #children do
				if children[i].Name == n then
					return children[i]
				end
			end
			return nil
		end
		function node:WaitForChild(n: string)
			return self:FindFirstChild(n)
		end
		function node:SetAttribute(k: string, v: any)
			attrs[k] = v
		end
		function node:GetAttribute(k: string)
			return attrs[k]
		end
		function node:GetAttributeChangedSignal()
			return makeSig()
		end
		return setmetatable(node, mt)
	end

	local repStorage = makeNode("ReplicatedStorage")
	local player = { Name = "BenchPlayer", UserId = 1, Parent = repStorage }
	local playersService = {
		PlayerRemoving = makeSig(),
		GetPlayers = function()
			return { player }
		end,
	}
	local lastPacketBytes = 0
	local fakeInstance = {
		new = function(cls: string)
			if cls == "Folder" then
				return makeNode("Folder")
			elseif cls == "RemoteEvent" or cls == "UnreliableRemoteEvent" then
				local r = makeNode(cls)
				r.OnServerEvent = makeSig()
				r.OnClientEvent = makeSig()
				function r:FireServer(buf: buffer, insts: any)
					lastPacketBytes = buffer.len(buf)
					r.OnServerEvent:Fire(player, buf, insts)
				end
				function r:FireClient(_p: any, buf: buffer, insts: any)
					r.OnClientEvent:Fire(buf, insts)
				end
				return r
			end
			return roblox.Instance.new(cls)
		end,
	}

	local serverHb = makeSig()
	local clientHb = makeSig()
	local function makeGame(isServer: boolean)
		local hb = if isServer then serverHb else clientHb
		local rs = {
			IsServer = function()
				return isServer
			end,
			Heartbeat = hb,
		}
		return {
			GetService = function(_self: any, svc: string)
				if svc == "RunService" then
					return rs
				elseif svc == "Players" then
					return playersService
				elseif svc == "ReplicatedStorage" then
					return repStorage
				end
				error(svc)
			end,
		}
	end

	return {
		serverGame = makeGame(true),
		clientGame = makeGame(false),
		Instance = fakeInstance,
		stepServerHeartbeat = function()
			serverHb:Fire(1 / 60)
		end,
		getLastPacketBytes = function()
			return lastPacketBytes
		end,
	}
end

-- Seeded deterministic xorshift32 PRNG + payload generators matching Courier's workloads.
local function makeRng(seed: number)
	local state = seed
	local function nextU32(): number
		state = bit32.bxor(state, bit32.lshift(state, 13))
		state = bit32.bxor(state, bit32.rshift(state, 17))
		state = bit32.bxor(state, bit32.lshift(state, 5))
		return state
	end
	local function nextInt(lo: number, hi: number): number
		return lo + (nextU32() % (hi - lo + 1))
	end
	local function nextFloat(lo: number, hi: number): number
		return lo + (nextU32() / 4294967295) * (hi - lo)
	end
	local function nextWord(len: number): string
		local chars = table.create(len)
		for i = 1, len do
			chars[i] = 97 + (nextU32() % 26)
		end
		return string.char(table.unpack(chars, 1, len))
	end
	return { nextInt = nextInt, nextFloat = nextFloat, nextWord = nextWord }
end

local function makeEntStruct(D: any)
	return {
		id = D.NumberU8,
		x = D.NumberU8,
		y = D.NumberU8,
		z = D.NumberU8,
		vx = D.NumberU8,
		vy = D.NumberU8,
	}
end

local function generateEntities(rng: any)
	local entities = table.create(100)
	for i = 1, 100 do
		entities[i] = {
			id = rng.nextInt(0, 255),
			x = rng.nextInt(0, 255),
			y = rng.nextInt(0, 255),
			z = rng.nextInt(0, 255),
			vx = rng.nextInt(0, 255),
			vy = rng.nextInt(0, 255),
		}
	end
	return entities
end

local function buildCoreWorkload(Data: any, testName: string): (any, any)
	if testName == "Booleans" then
		local rng = makeRng(0xC31E7001)
		local booleans = table.create(1000)
		for i = 1, 1000 do
			booleans[i] = (rng.nextInt(0, 1) == 1)
		end
		return { Data.Boolean }, booleans
	elseif testName == "Entities" then
		local rng = makeRng(0xC31E7002)
		return { makeEntStruct(Data) }, generateEntities(rng)
	elseif testName == "Strings" then
		local rng = makeRng(0xC31E7003)
		local strings = table.create(300)
		for i = 1, 300 do
			strings[i] = rng.nextWord(rng.nextInt(4, 16))
		end
		return { Data.String }, strings
	elseif testName == "Numbers" then
		local rng = makeRng(0xC31E7004)
		local numbers = table.create(1000)
		for i = 1, 1000 do
			numbers[i] = rng.nextInt(0, 255)
		end
		return { Data.NumberU8 }, numbers
	elseif testName == "Dict" then
		local rng = makeRng(0xC31E7005)
		local dict: { [string]: number } = {}
		local dictCount = 0
		while dictCount < 200 do
			local w = rng.nextWord(rng.nextInt(5, 11))
			if dict[w] == nil then
				dict[w] = rng.nextInt(0, 255)
				dictCount += 1
			end
		end
		return { [Data.String] = Data.NumberU8 }, dict
	elseif testName == "Vectors" then
		local rng = makeRng(0xC31E7006)
		local vectors = table.create(100)
		for i = 1, 100 do
			vectors[i] = NativeVector3.new(rng.nextFloat(-500, 500), rng.nextFloat(-500, 500), rng.nextFloat(-500, 500))
		end
		return { Data.Vector3F32 }, vectors
	end
	error(`Unknown core test '{testName}'`)
end

local function buildReceiveCase(sData: any, cData: any, testName: string): (any, any, any, string)
	local rng = makeRng(0xC31E7002)
	local aosPayload = generateEntities(rng)

	if testName == "Entities (AoS)" then
		return { makeEntStruct(sData) }, { makeEntStruct(cData) }, aosPayload, "none"
	elseif testName == "Entities (refilled)" then
		return sData.refilled({ makeEntStruct(sData) }), { makeEntStruct(cData) }, aosPayload, "none"
	elseif testName == "Entities (view)" then
		return sData.view(makeEntStruct(sData)), { makeEntStruct(cData) }, aosPayload, "none"
	elseif testName == "Entities (view+get)" then
		return sData.view(makeEntStruct(sData)), { makeEntStruct(cData) }, aosPayload, "view"
	elseif testName == "Entities (columns)" then
		local colPayload = {
			id = table.create(100),
			x = table.create(100),
			y = table.create(100),
			z = table.create(100),
			vx = table.create(100),
			vy = table.create(100),
		}
		for i = 1, 100 do
			local row = aosPayload[i]
			colPayload.id[i] = row.id
			colPayload.x[i] = row.x
			colPayload.y[i] = row.y
			colPayload.z[i] = row.z
			colPayload.vx[i] = row.vx
			colPayload.vy[i] = row.vy
		end
		return sData.columns(makeEntStruct(sData)), cData.columns(makeEntStruct(cData)), colPayload, "col"
	end
	error(`Unknown receive test '{testName}'`)
end

local function percentile(sorted: { number }, p: number): number
	local n = #sorted
	if n == 0 then
		return 0
	end
	if n == 1 then
		return sorted[1]
	end
	local pos = 1 + (n - 1) * p
	local lo = math.floor(pos)
	local hi = math.ceil(pos)
	local frac = pos - lo
	return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
end

local function runWorkerCase(
	suite: string,
	modeName: string,
	testName: string,
	measureFrames: number,
	warmupFrames: number,
	runAlloc: boolean,
	fastPath: string,
	heapMB: number
)
	-- 65,536 values of 16 bytes to the megabyte.
	local heap = table.create(heapMB)
	for i = 1, heapMB do
		heap[i] = table.create(65536, i)
	end
	local codegenEnabled = (modeName == "native")
	local env = makeBenchEnv()
	local sLoader = makeLoader({ game = env.serverGame, task = task, Instance = env.Instance }, codegenEnabled)
	local cLoader = makeLoader({ game = env.clientGame, task = task, Instance = env.Instance }, codegenEnabled)

	local Server = sLoader:require("src/init.luau")
	local Client = cLoader:require("src/init.luau")
	Server.Config.MaxPacketSize = 2_000_000
	Client.Config.MaxPacketSize = 2_000_000
	Server.Config.FastPathMode = fastPath
	Client.Config.FastPathMode = fastPath

	local evS: any
	local evC: any
	local received = 0
	local sink = 0
	local payload: any = nil
	local isFiveArg = (suite == "fivearg")

	if suite == "core" then
		local sSchema = buildCoreWorkload(Server.Data, testName)
		local cSchema, cPayload = buildCoreWorkload(Client.Data, testName)
		payload = cPayload
		evS = Server:register(testName, sSchema)
		evC = Client:register(testName, cSchema)
		evS.OnServerEvent:Connect(function()
			received += 1
		end)
	elseif suite == "receive" then
		local sSchema, cSchema, rPayload, readMode = buildReceiveCase(Server.Data, Client.Data, testName)
		payload = rPayload
		evS = Server:register("EntMode", sSchema)
		evC = Client:register("EntMode", cSchema)
		if readMode == "view" then
			evS.OnServerEvent:Connect(function(_p: any, v: any)
				received += 1
				for i = 1, v:len() do
					sink += v:get(i, "x")
				end
			end)
		elseif readMode == "col" then
			evS.OnServerEvent:Connect(function(_p: any, cols: any)
				received += 1
				local xs = cols.x
				for i = 1, #xs do
					sink += xs[i]
				end
			end)
		else
			evS.OnServerEvent:Connect(function()
				received += 1
			end)
		end
	elseif isFiveArg then
		evS = Server:register(
			"FiveArgs",
			Server.Data.NumberU8,
			Server.Data.NumberU8,
			Server.Data.NumberU8,
			Server.Data.NumberU8,
			Server.Data.NumberU8
		)
		evC = Client:register(
			"FiveArgs",
			Client.Data.NumberU8,
			Client.Data.NumberU8,
			Client.Data.NumberU8,
			Client.Data.NumberU8,
			Client.Data.NumberU8
		)
		evS.OnServerEvent:Connect(function(_p: any, _a: number, _b: number, _c: number, _d: number, e: number)
			received += 1
			sink = e
		end)
	else
		error(`Unknown suite '{suite}'`)
	end

	local function fireBurst()
		if isFiveArg then
			for _ = 1, PAYLOADS_PER_FRAME do
				evC:FireServer(10, 20, 30, 40, 50)
			end
		else
			for _ = 1, PAYLOADS_PER_FRAME do
				evC:FireServer(payload)
			end
		end
	end

	local calTimes = table.create(3)
	for cIdx = 1, 3 do
		local t0 = os.clock()
		fireBurst()
		Client:flush()
		env.stepServerHeartbeat()
		calTimes[cIdx] = (os.clock() - t0) * 1000
	end
	table.sort(calTimes)
	local estFrameMs = math.max(calTimes[2], 0.05)
	local effWarmup = math.clamp(math.ceil(150 / estFrameMs), warmupFrames, 100)
	local effFrames = math.clamp(math.ceil(400 / estFrameMs), measureFrames, 250)

	for _ = 1, effWarmup do
		fireBurst()
		Client:flush()
		env.stepServerHeartbeat()
	end
	assert(received == (3 + effWarmup) * PAYLOADS_PER_FRAME and sink >= 0, `warmup mismatch on {testName}`)

	local pktBytes = env.getLastPacketBytes()
	local bytesPerMsg = (pktBytes - 2) / PAYLOADS_PER_FRAME

	local totalTimes = table.create(effFrames)
	local encTimes = table.create(effFrames)
	local decTimes = table.create(effFrames)

	for f = 1, effFrames do
		received = 0
		local t0 = os.clock()
		fireBurst()
		local tEnc = os.clock()
		Client:flush()
		env.stepServerHeartbeat()
		local t1 = os.clock()
		assert(received == PAYLOADS_PER_FRAME, `frame receive mismatch on {testName}`)

		totalTimes[f] = (t1 - t0) * 1000
		encTimes[f] = (tEnc - t0) * 1000
		decTimes[f] = (t1 - tEnc) * 1000
	end

	local function measureAllocKBPerFrame(): number
		local batches = { 1, 5, 25, 250 }
		for _, batch in batches do
			for _ = 1, 5 do
				received = 0
				if isFiveArg then
					for _ = 1, batch do
						evC:FireServer(10, 20, 30, 40, 50)
					end
				else
					for _ = 1, batch do
						evC:FireServer(payload)
					end
				end
				Client:flush()
				env.stepServerHeartbeat()
				assert(received == batch)
			end

			local nonNeg = {}
			for _ = 1, 30 do
				received = 0
				local gc0 = gcinfo()
				if isFiveArg then
					for _ = 1, batch do
						evC:FireServer(10, 20, 30, 40, 50)
					end
				else
					for _ = 1, batch do
						evC:FireServer(payload)
					end
				end
				Client:flush()
				env.stepServerHeartbeat()
				local gc1 = gcinfo()
				assert(received == batch)
				local d = gc1 - gc0
				if d >= 0 then
					nonNeg[#nonNeg + 1] = d
				end
			end

			table.sort(nonNeg)
			local p75 = if #nonNeg > 0 then nonNeg[math.max(1, math.floor(#nonNeg * 0.75 + 0.5))] else 0
			if p75 >= 16 or batch == 250 then
				return p75 * (PAYLOADS_PER_FRAME / batch)
			end
		end
		return 0
	end

	table.sort(totalTimes)
	table.sort(encTimes)
	table.sort(decTimes)

	local medMs = percentile(totalTimes, 0.5)
	local p10Ms = percentile(totalTimes, 0.1)
	local p90Ms = percentile(totalTimes, 0.9)
	local encMs = percentile(encTimes, 0.5)
	local decMs = percentile(decTimes, 0.5)
	local fps = 1000 / medMs
	local allocKB = if runAlloc then measureAllocKBPerFrame() else 0

	print(string.format(
		"ROW\t%s\t%s\t%s\t%d\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.1f\t%.1f\t%.1f",
		suite,
		modeName,
		testName,
		effFrames,
		medMs,
		p10Ms,
		p90Ms,
		encMs,
		decMs,
		fps,
		bytesPerMsg,
		allocKB
	))
end

local function runProbeWorker(modeName: string)
	local codegenEnabled = (modeName == "native")
	local env = makeBenchEnv()
	local sLoader = makeLoader({ game = env.serverGame, task = task, Instance = env.Instance }, codegenEnabled)
	local Server = sLoader:require("src/init.luau")
	local probe = Server._Codecs.probeResults
	print(string.format(
		"PROBE\t%s\thasVector3Builtin=%s | u8Str=%s (%.4f vs %.4f) | strArrStr=%s (%.4f vs %.4f) | entStr=%s (%.4f vs %.4f) | dictEnc=%s (%.4f vs %.4f) | dictDec=%s (%.4f vs %.4f) | boolRows=%s (%.4f vs %.4f)",
		modeName,
		tostring(probe.hasVector3Builtin),
		tostring(probe.useStringForU8Array),
		probe.timings.u8Array.string * 1000,
		probe.timings.u8Array.loop * 1000,
		tostring(probe.useStringForStringArray),
		probe.timings.stringArray.string * 1000,
		probe.timings.stringArray.loop * 1000,
		tostring(probe.useStringForU8StructArray),
		probe.timings.u8StructArray.string * 1000,
		probe.timings.u8StructArray.loop * 1000,
		tostring(probe.useStringForDictEncode),
		probe.timings.dictEncode.string * 1000,
		probe.timings.dictEncode.loop * 1000,
		tostring(probe.useStringForDictDecode),
		probe.timings.dictDecode.string * 1000,
		probe.timings.dictDecode.loop * 1000,
		tostring(probe.useRowsForBoolDecode),
		probe.timings.boolDecode.rows * 1000,
		probe.timings.boolDecode.btest * 1000
	))
	local t = probe.timings
	print(string.format(
		"PROBE2\t%s\tu8Encode=%s (char %.4f, lut %.4f, loop %.4f) | u8Dec=%s (%.4f vs %.4f) | strArrEnc=%s (%.4f vs %.4f) | strArrDec=%s (%.4f vs %.4f) | entDec=%s (%.4f vs %.4f) | boolEnc=%s (%.4f vs %.4f) | vec3Enc=%s (%.4f vs %.4f)",
		modeName,
		tostring(probe.u8EncodeMode),
		t.u8Encode.char * 1000,
		t.u8Encode.lut * 1000,
		t.u8Encode.loop * 1000,
		tostring(probe.useStringForU8Decode),
		t.u8Decode.string * 1000,
		t.u8Decode.loop * 1000,
		tostring(probe.useStringForStringArrayEncode),
		t.stringArrayEncode.string * 1000,
		t.stringArrayEncode.loop * 1000,
		tostring(probe.useStringForStringArrayDecode),
		t.stringArrayDecode.string * 1000,
		t.stringArrayDecode.loop * 1000,
		tostring(probe.useStrByteForU8StructDecode),
		t.u8StructDecode.strbyte * 1000,
		t.u8StructDecode.loop * 1000,
		tostring(probe.useTreeForBoolEncode),
		t.boolEncode.tree * 1000,
		t.boolEncode.branch * 1000,
		tostring(probe.useIpairsForVec3Encode),
		t.vec3Encode.ipairs * 1000,
		t.vec3Encode.unroll4 * 1000
	))
end

-- Check subprocess worker invocations first.
if process.args[1] == "--probe-worker" then
	runProbeWorker(process.args[2] or "interpreted")
	return
elseif process.args[1] == "--worker" then
	local suite = assert(process.args[2], "missing suite")
	local modeName = assert(process.args[3], "missing mode")
	local testName = assert(process.args[4], "missing testName")
	local measureFrames = tonumber(process.args[5]) or DEFAULT_MEASURE_FRAMES
	local warmupFrames = tonumber(process.args[6]) or DEFAULT_WARMUP_FRAMES
	local runAlloc = (process.args[7] ~= "noalloc")
	local fastPath = process.args[8] or "auto"
	local heapMB = tonumber(process.args[9]) or 0
	runWorkerCase(suite, modeName, testName, measureFrames, warmupFrames, runAlloc, fastPath, heapMB)
	return
end

if Pin.relaunch("benchmarks/throughput.luau") then
	return
end

-- Orchestrator mode: parse CLI options and spawn interleaved fresh Lune processes across multiple rounds.
local rounds = DEFAULT_ROUNDS
local measureFrames = DEFAULT_MEASURE_FRAMES
local warmupFrames = DEFAULT_WARMUP_FRAMES
local suiteFilter = "all"
local modeFilter = "all"
local fastPathMode = "auto"
local heapMB = 0
local outCsvPath: string? = nil

do
	local i = 1
	while i <= #process.args do
		local arg = process.args[i]
		if arg == "--rounds" then
			i += 1
			rounds = tonumber(process.args[i]) or rounds
		elseif arg == "--frames" then
			i += 1
			measureFrames = tonumber(process.args[i]) or measureFrames
		elseif arg == "--warmup" then
			i += 1
			warmupFrames = tonumber(process.args[i]) or warmupFrames
		elseif arg == "--suite" then
			i += 1
			suiteFilter = process.args[i] or suiteFilter
		elseif arg == "--mode" then
			i += 1
			modeFilter = process.args[i] or modeFilter
		elseif arg == "--fastpath" then
			i += 1
			fastPathMode = process.args[i] or fastPathMode
		elseif arg == "--heap" then
			i += 1
			heapMB = tonumber(process.args[i]) or heapMB
		elseif arg == "--out" then
			i += 1
			outCsvPath = process.args[i]
		end
		i += 1
	end
end

local SUITES: { { suite: string, tests: { string } } } = {
	{ suite = "core", tests = { "Booleans", "Entities", "Strings", "Numbers", "Dict", "Vectors" } },
	{
		suite = "receive",
		tests = { "Entities (AoS)", "Entities (refilled)", "Entities (view)", "Entities (view+get)", "Entities (columns)" },
	},
	{ suite = "fivearg", tests = { "FiveArgs" } },
}

local modes = if modeFilter == "all" then { "interpreted", "native" } else { modeFilter }

local function execWorker(args: { string }): string
	local res = process.exec("lune", args)
	if not res.ok then
		error(`Benchmark worker failed ({table.concat(args, " ")}):\n{res.stderr}\n{res.stdout}`)
	end
	return res.stdout
end

local function parseLineWithPrefix(stdout: string, prefix: string): { string }?
	for line in string.gmatch(stdout, "[^\r\n]+") do
		if string.sub(line, 1, #prefix + 1) == prefix .. "\t" then
			return string.split(line, "\t")
		end
	end
	return nil
end

print("\n--- Load-time Probe Decisions ---")
for _, modeName in modes do
	local out = execWorker({ "run", "benchmarks/throughput.luau", "--probe-worker", modeName })
	local fields = parseLineWithPrefix(out, "PROBE")
	if fields ~= nil then
		print(`[{fields[2]}] {fields[3]}`)
	end
	local fields2 = parseLineWithPrefix(out, "PROBE2")
	if fields2 ~= nil then
		print(`[{fields2[2]}] {fields2[3]}`)
	end
end

type Row = {
	suite: string,
	mode: string,
	test: string,
	frames: number,
	median_ms: number,
	p10_ms: number,
	p90_ms: number,
	encode_ms: number,
	decode_ms: number,
	fps: number,
	bytes_per_msg: number,
	alloc_kb_per_frame: number,
}

local roundBuckets: { [string]: { Row } } = {}
local activeCases: { { suite: string, mode: string, test: string, key: string } } = {}

for _, suiteGroup in SUITES do
	if suiteFilter ~= "all" and suiteFilter ~= suiteGroup.suite then
		continue
	end
	for _, modeName in modes do
		for _, testName in suiteGroup.tests do
			local key = `{suiteGroup.suite}\t{modeName}\t{testName}`
			roundBuckets[key] = {}
			activeCases[#activeCases + 1] = {
				suite = suiteGroup.suite,
				mode = modeName,
				test = testName,
				key = key,
			}
		end
	end
end

-- Interleave full suite across rounds so transient OS/CPU frequency bursts do not bias an entire test.
for round = 1, rounds do
	local allocFlag = if round == 1 then "alloc" else "noalloc"
	for _, item in activeCases do
		local out = execWorker({
			"run",
			"benchmarks/throughput.luau",
			"--worker",
			item.suite,
			item.mode,
			item.test,
			tostring(measureFrames),
			tostring(warmupFrames),
			allocFlag,
			fastPathMode,
			tostring(heapMB),
		})
		local f = parseLineWithPrefix(out, "ROW")
		if f == nil then
			error(`Missing ROW output for {item.suite}/{item.mode}/{item.test}:\n{out}`)
		end
		local bucket = roundBuckets[item.key]
		bucket[#bucket + 1] = {
			suite = f[2],
			mode = f[3],
			test = f[4],
			frames = tonumber(f[5]) :: number,
			median_ms = tonumber(f[6]) :: number,
			p10_ms = tonumber(f[7]) :: number,
			p90_ms = tonumber(f[8]) :: number,
			encode_ms = tonumber(f[9]) :: number,
			decode_ms = tonumber(f[10]) :: number,
			fps = tonumber(f[11]) :: number,
			bytes_per_msg = tonumber(f[12]) :: number,
			alloc_kb_per_frame = tonumber(f[13]) :: number,
		}
	end
end

local aggregatedMap: { [string]: Row } = {}
for _, item in activeCases do
	local list = roundBuckets[item.key]
	local allocKB = list[1].alloc_kb_per_frame
	local bytesPerMsg = list[1].bytes_per_msg
	table.sort(list, function(a: Row, b: Row): boolean
		return a.median_ms < b.median_ms
	end)
	-- Interference from other processes only ever slows a round down, so average
	-- the fast end: drop the single fastest as a possible fluke, take the next three.
	local lo, hi = 1, #list
	if #list >= 5 then
		lo, hi = 2, 4
	end
	local span = hi - lo + 1
	local sumMed, sumP10, sumP90, sumEnc, sumDec, sumFrames = 0, 0, 0, 0, 0, 0
	for i = lo, hi do
		local r = list[i]
		sumMed += r.median_ms
		sumP10 += r.p10_ms
		sumP90 += r.p90_ms
		sumEnc += r.encode_ms
		sumDec += r.decode_ms
		sumFrames += r.frames
	end
	local avgMed = sumMed / span
	local avgRoundFrames = sumFrames / span
	aggregatedMap[item.key] = {
		suite = item.suite,
		mode = item.mode,
		test = item.test,
		frames = math.floor(rounds * avgRoundFrames + 0.5),
		median_ms = avgMed,
		p10_ms = sumP10 / span,
		p90_ms = sumP90 / span,
		encode_ms = sumEnc / span,
		decode_ms = sumDec / span,
		fps = 1000 / avgMed,
		bytes_per_msg = bytesPerMsg,
		alloc_kb_per_frame = allocKB,
	}
end

local allRows: { Row } = {}

for _, suiteGroup in SUITES do
	if suiteFilter ~= "all" and suiteFilter ~= suiteGroup.suite then
		continue
	end
	for _, modeName in modes do
		local rowsForGroup: { Row } = {}
		for _, testName in suiteGroup.tests do
			local row = aggregatedMap[`{suiteGroup.suite}\t{modeName}\t{testName}`]
			rowsForGroup[#rowsForGroup + 1] = row
			allRows[#allRows + 1] = row
		end

		print(`\n=== {suiteGroup.suite} ({modeName}, {rounds} rounds of {measureFrames}+ frames, {PAYLOADS_PER_FRAME} msgs/fr, isolated process) ===`)
		print(string.format(
			"%-20s | %7s | %15s | %7s | %7s | %7s | %7s | %9s",
			"Test",
			"Med(ms)",
			"P10-P90(ms)",
			"Enc(ms)",
			"Dec(ms)",
			"FPS",
			"B/msg",
			"AllocKB/fr"
		))
		print(string.rep("-", 97))
		for _, r in rowsForGroup do
			local pRange = string.format("%.3f-%.3f", r.p10_ms, r.p90_ms)
			print(string.format(
				"%-20s | %7.3f | %15s | %7.3f | %7.3f | %7.1f | %7.1f | %9.1f",
				r.test,
				r.median_ms,
				pRange,
				r.encode_ms,
				r.decode_ms,
				r.fps,
				r.bytes_per_msg,
				r.alloc_kb_per_frame
			))
		end
	end
end

if outCsvPath ~= nil then
	local parentDir = string.match(outCsvPath, "^(.*)[/\\][^/\\]+$")
	if parentDir ~= nil and parentDir ~= "" and not fs.isDir(parentDir) then
		fs.writeDir(parentDir)
	end
	local lines = {
		"suite,mode,test,frames,median_ms,p10_ms,p90_ms,encode_ms,decode_ms,fps,bytes_per_msg,alloc_kb_per_frame",
	}
	for _, r in allRows do
		lines[#lines + 1] = string.format(
			"%s,%s,%s,%d,%.3f,%.3f,%.3f,%.3f,%.3f,%.1f,%.1f,%.1f",
			r.suite,
			r.mode,
			r.test,
			r.frames,
			r.median_ms,
			r.p10_ms,
			r.p90_ms,
			r.encode_ms,
			r.decode_ms,
			r.fps,
			r.bytes_per_msg,
			r.alloc_kb_per_frame
		)
	end
	fs.writeFile(outCsvPath, table.concat(lines, "\n") .. "\n")
	print(`\nWrote CSV results to {outCsvPath}`)
end
