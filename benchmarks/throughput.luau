--!strict
-- Lune throughput benchmark for the six Courier workloads (250 sends + decode per frame).
-- Run from repository root: lune run benchmarks/throughput.luau

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local task = require("@lune/task")

local Vector3 = roblox.Vector3

local WARMUP_FRAMES = 10
local MEASURE_FRAMES = 50
local PAYLOADS_PER_FRAME = 250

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
		local source = fs.readFile(path)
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
			roblox.Vector3,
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
		local fns = {}
		return {
			Connect = function(_self: any, fn: (...any) -> ())
				fns[#fns + 1] = fn
				return { Connected = true, Disconnect = function() end }
			end,
			Wait = function() end,
			Fire = function(_self: any, ...: any)
				for i = 1, #fns do
					fns[i](...)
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

-- Seeded deterministic xorshift32 PRNG + payload generators matching Courier's 6 tests.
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

local function buildWorkloads(Data: any)
	local rng = makeRng(0xC31E7001)

	local booleans = table.create(1000)
	for i = 1, 1000 do
		booleans[i] = (rng.nextInt(0, 1) == 1)
	end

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

	local strings = table.create(300)
	for i = 1, 300 do
		strings[i] = rng.nextWord(rng.nextInt(4, 16))
	end

	local numbers = table.create(1000)
	for i = 1, 1000 do
		numbers[i] = rng.nextInt(0, 255)
	end

	local dict: { [string]: number } = {}
	local dictCount = 0
	while dictCount < 200 do
		local w = rng.nextWord(rng.nextInt(5, 11))
		if dict[w] == nil then
			dict[w] = rng.nextInt(0, 255)
			dictCount += 1
		end
	end

	local vectors = table.create(100)
	for i = 1, 100 do
		vectors[i] = Vector3.new(rng.nextFloat(-500, 500), rng.nextFloat(-500, 500), rng.nextFloat(-500, 500))
	end

	return {
		{ name = "Booleans", schema = { Data.Boolean }, payload = booleans },
		{
			name = "Entities",
			schema = {
				{
					id = Data.NumberU8,
					x = Data.NumberU8,
					y = Data.NumberU8,
					z = Data.NumberU8,
					vx = Data.NumberU8,
					vy = Data.NumberU8,
				},
			},
			payload = entities,
		},
		{ name = "Strings", schema = { Data.String }, payload = strings },
		{ name = "Numbers", schema = { Data.NumberU8 }, payload = numbers },
		{ name = "Dict", schema = { [Data.String] = Data.NumberU8 }, payload = dict },
		{ name = "Vectors", schema = { Data.Vector3F32 }, payload = vectors },
	}
end

local function median(values: { number }): number
	local copy = table.clone(values)
	table.sort(copy)
	local mid = math.floor(#copy / 2)
	if #copy % 2 == 1 then
		return copy[mid + 1]
	end
	return (copy[mid] + copy[mid + 1]) * 0.5
end

local function runBenchSuite(codegenEnabled: boolean)
	local env = makeBenchEnv()
	local sLoader = makeLoader({ game = env.serverGame, task = task, Instance = env.Instance }, codegenEnabled)
	local cLoader = makeLoader({ game = env.clientGame, task = task, Instance = env.Instance }, codegenEnabled)

	local Server = sLoader:require("src/init.luau")
	local Client = cLoader:require("src/init.luau")
	Server.Config.MaxPacketSize = 2_000_000
	Client.Config.MaxPacketSize = 2_000_000

	local sWorkloads = buildWorkloads(Server.Data)
	local cWorkloads = buildWorkloads(Client.Data)

	local showAB = false
	for _, arg in process.args do
		if arg == "--ab" then
			showAB = true
		end
	end

	local modes = if showAB
		then {
			{ key = "auto", fast = "auto", bool = "auto" },
			{ key = "str", fast = "string", bool = "rows" },
			{ key = "loop", fast = "loop", bool = "btest" },
		}
		else {
			{ key = "auto", fast = "auto", bool = "auto" },
		}

	local byMode: { [string]: { any } } = {}
	for _, m in modes do
		Server.Config.FastPathMode = m.fast
		Server.Config.BoolDecodeMode = m.bool
		Client.Config.FastPathMode = m.fast
		Client.Config.BoolDecodeMode = m.bool

		local results = {}
		for wIdx = 1, #sWorkloads do
			local sw = sWorkloads[wIdx]
			local cw = cWorkloads[wIdx]
			local evName = `{sw.name}_{m.key}`
			local evS = Server:register(evName, sw.schema)
			local evC = Client:register(evName, cw.schema)

			local received = 0
			evS.OnServerEvent:Connect(function()
				received += 1
			end)

			local payload = cw.payload
			for _ = 1, WARMUP_FRAMES do
				for _ = 1, PAYLOADS_PER_FRAME do
					evC:FireServer(payload)
				end
				Client:flush()
				env.stepServerHeartbeat()
			end
			assert(received == WARMUP_FRAMES * PAYLOADS_PER_FRAME, `warmup receive mismatch on {evName}`)

			local pktBytes = env.getLastPacketBytes()
			local bytesPerMsg = (pktBytes - 2) / PAYLOADS_PER_FRAME

			local frameTimes = table.create(MEASURE_FRAMES)
			local gcBefore = gcinfo()
			for _f = 1, MEASURE_FRAMES do
				received = 0
				local t0 = os.clock()
				for _ = 1, PAYLOADS_PER_FRAME do
					evC:FireServer(payload)
				end
				Client:flush()
				env.stepServerHeartbeat()
				local dt = (os.clock() - t0) * 1000
				assert(received == PAYLOADS_PER_FRAME, `frame receive mismatch on {evName}`)
				frameTimes[_f] = dt
			end
			local gcDeltaKB = (gcinfo() - gcBefore) / MEASURE_FRAMES
			local medMs = median(frameTimes)
			local fps = 1000 / medMs

			results[#results + 1] = {
				name = sw.name,
				medianMs = medMs,
				fps = fps,
				bytesPerMsg = bytesPerMsg,
				gcDeltaKB = gcDeltaKB,
			}
		end
		byMode[m.key] = results
	end

	return byMode.auto, byMode.str, byMode.loop, Server._Codecs.probeResults
end

local function printProbe(label: string, probe: any)
	print(`\n--- Probe ({label}) ---`)
	print(
		string.format(
			"hasVector3Builtin=%s | u8Str=%s (%.4f vs %.4f) | strArrStr=%s (%.4f vs %.4f) | entStr=%s (%.4f vs %.4f) | dictStr=%s (%.4f vs %.4f) | boolRows=%s (%.4f vs %.4f)",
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
			tostring(probe.useStringForDict),
			probe.timings.dict.string * 1000,
			probe.timings.dict.loop * 1000,
			tostring(probe.useRowsForBoolDecode),
			probe.timings.boolDecode.rows * 1000,
			probe.timings.boolDecode.btest * 1000
		)
	)
end

local function printComparison(label: string, autoRes: { any }, strRes: { any }?, loopRes: { any }?)
	print(`\n=== {label} (250 sends + decode / frame, median of {MEASURE_FRAMES} frames) ===`)
	if strRes ~= nil and loopRes ~= nil then
		print(string.format("%-10s | %9s | %7s | %9s | %9s | %9s | %8s", "Test", "auto (ms)", "FPS", "str (ms)", "loop (ms)", "Bytes/msg", "GC KB/fr"))
		print(string.rep("-", 78))
		for i = 1, #autoRes do
			local a, s, l = autoRes[i], strRes[i], loopRes[i]
			print(string.format(
				"%-10s | %9.3f | %7.1f | %9.3f | %9.3f | %9.1f | %8.1f",
				a.name,
				a.medianMs,
				a.fps,
				s.medianMs,
				l.medianMs,
				a.bytesPerMsg,
				a.gcDeltaKB
			))
		end
	else
		print(string.format("%-10s | %9s | %7s | %9s | %8s", "Test", "auto (ms)", "FPS", "Bytes/msg", "GC KB/fr"))
		print(string.rep("-", 55))
		for i = 1, #autoRes do
			local a = autoRes[i]
			print(string.format(
				"%-10s | %9.3f | %7.1f | %9.1f | %8.1f",
				a.name,
				a.medianMs,
				a.fps,
				a.bytesPerMsg,
				a.gcDeltaKB
			))
		end
	end
end

local function runReceiveModeBench(codegenEnabled: boolean)
	local env = makeBenchEnv()
	local sLoader = makeLoader({ game = env.serverGame, task = task, Instance = env.Instance }, codegenEnabled)
	local cLoader = makeLoader({ game = env.clientGame, task = task, Instance = env.Instance }, codegenEnabled)

	local Server = sLoader:require("src/init.luau")
	local Client = cLoader:require("src/init.luau")
	Server.Config.MaxPacketSize = 2_000_000
	Client.Config.MaxPacketSize = 2_000_000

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

	local rng = makeRng(0xE1717100)
	local aosPayload = table.create(100)
	local colPayload = {
		id = table.create(100),
		x = table.create(100),
		y = table.create(100),
		z = table.create(100),
		vx = table.create(100),
		vy = table.create(100),
	}
	for i = 1, 100 do
		local row = {
			id = rng.nextInt(0, 255),
			x = rng.nextInt(0, 255),
			y = rng.nextInt(0, 255),
			z = rng.nextInt(0, 255),
			vx = rng.nextInt(0, 255),
			vy = rng.nextInt(0, 255),
		}
		aosPayload[i] = row
		colPayload.id[i] = row.id
		colPayload.x[i] = row.x
		colPayload.y[i] = row.y
		colPayload.z[i] = row.z
		colPayload.vx[i] = row.vx
		colPayload.vy[i] = row.vy
	end

	local modes = {
		{
			name = "Entities (AoS)",
			sSchema = { makeEntStruct(Server.Data) },
			cSchema = { makeEntStruct(Client.Data) },
			payload = aosPayload,
			readField = false,
			readCol = false,
		},
		{
			name = "Entities (refilled)",
			sSchema = Server.Data.refilled({ makeEntStruct(Server.Data) }),
			cSchema = { makeEntStruct(Client.Data) },
			payload = aosPayload,
			readField = false,
			readCol = false,
		},
		{
			name = "Entities (view)",
			sSchema = Server.Data.view(makeEntStruct(Server.Data)),
			cSchema = { makeEntStruct(Client.Data) },
			payload = aosPayload,
			readField = false,
			readCol = false,
		},
		{
			name = "Entities (view+get)",
			sSchema = Server.Data.view(makeEntStruct(Server.Data)),
			cSchema = { makeEntStruct(Client.Data) },
			payload = aosPayload,
			readField = true,
			readCol = false,
		},
		{
			name = "Entities (columns)",
			sSchema = Server.Data.columns(makeEntStruct(Server.Data)),
			cSchema = Client.Data.columns(makeEntStruct(Client.Data)),
			payload = colPayload,
			readField = false,
			readCol = true,
		},
	}

	local results = {}
	for idx, m in modes do
		local evName = `EntMode_{idx}`
		local evS = Server:register(evName, m.sSchema)
		local evC = Client:register(evName, m.cSchema)

		local received = 0
		local sink = 0
		if m.readField then
			evS.OnServerEvent:Connect(function(_p: any, v: any)
				received += 1
				for i = 1, v:len() do
					sink += v:get(i, "x")
				end
			end)
		elseif m.readCol then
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

		for _ = 1, WARMUP_FRAMES do
			for _ = 1, PAYLOADS_PER_FRAME do
				evC:FireServer(m.payload)
			end
			Client:flush()
			env.stepServerHeartbeat()
		end
		assert(received == WARMUP_FRAMES * PAYLOADS_PER_FRAME and sink >= 0)

		local pktBytes = env.getLastPacketBytes()
		local bytesPerMsg = (pktBytes - 2) / PAYLOADS_PER_FRAME
		local frameTimes = table.create(MEASURE_FRAMES)
		local gcBefore = gcinfo()
		for _f = 1, MEASURE_FRAMES do
			received = 0
			local t0 = os.clock()
			for _ = 1, PAYLOADS_PER_FRAME do
				evC:FireServer(m.payload)
			end
			Client:flush()
			env.stepServerHeartbeat()
			frameTimes[_f] = (os.clock() - t0) * 1000
			assert(received == PAYLOADS_PER_FRAME)
		end
		local gcDeltaKB = (gcinfo() - gcBefore) / MEASURE_FRAMES
		local medMs = median(frameTimes)
		results[#results + 1] = {
			name = m.name,
			medianMs = medMs,
			fps = 1000 / medMs,
			bytesPerMsg = bytesPerMsg,
			gcDeltaKB = gcDeltaKB,
		}
	end
	return results
end

local function printReceiveComparison(label: string, rows: { any })
	print(`\n=== {label} ===`)
	print(string.format("%-20s | %9s | %7s | %9s | %8s", "Mode", "auto (ms)", "FPS", "Bytes/msg", "GC KB/fr"))
	print(string.rep("-", 65))
	for i = 1, #rows do
		local r = rows[i]
		print(string.format("%-20s | %9.3f | %7.1f | %9.1f | %8.1f", r.name, r.medianMs, r.fps, r.bytesPerMsg, r.gcDeltaKB))
	end
end

local interpAuto, interpStr, interpLoop, interpProbe = runBenchSuite(false)
local nativeAuto, nativeStr, nativeLoop, nativeProbe = runBenchSuite(true)

printProbe("Interpreted", interpProbe)
printProbe("Native @native", nativeProbe)
printComparison("Interpreted (codegenEnabled = false)", interpAuto, interpStr, interpLoop)
printComparison("Native @native (codegenEnabled = true)", nativeAuto, nativeStr, nativeLoop)

local interpModes = runReceiveModeBench(false)
local nativeModes = runReceiveModeBench(true)
printReceiveComparison("Entities Receive Modes — Interpreted", interpModes)
printReceiveComparison("Entities Receive Modes — Native @native", nativeModes)
