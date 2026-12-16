--!strict
-- Times the three `u8` array writers (`U8EncodeMode`) on the same calls, over
-- inputs that differ in how many zeros and how much order they hold. The load
-- probe's own sample is three quarters zeros, and which writer is fastest
-- depends on that (docs/CALIBRATION_EXPERIMENTS.md, U1 to U4). A side benchmark:
-- throughput.luau keeps its workloads and its gate.
-- Usage: lune run benchmarks/u8_inputs.luau [src] [--mode native|interpreted] [--seeds training|validation] [--lengths 7,8,9,511,512,513,1000] [--rounds 24] [--loads 20] [--out raw.csv]
-- Choose a design on the training seeds and report the validation ones.
-- A round sends the same arrays through each writer in turn, in every order
-- equally often, with the decoder fixed. Both 512-byte slices of an array change
-- between rounds, so string.char never finds last round's string still interned.

local fs = require("@lune/fs")
local process = require("@lune/process")

local Cases = require("./lib/cases")
local Load = require("./lib/load")
local Paired = require("./lib/paired")
local Pin = require("./lib/pin")

if Pin.relaunch("benchmarks/u8_inputs.luau") then
	return
end

local options: { [string]: string } = {
	mode = "all", seeds = "validation", lengths = "7,8,9,511,512,513,1000", rounds = "24", loads = "20",
}
local src = "src"
do
	local i = 1
	while i <= #process.args do
		local arg = process.args[i]
		if string.sub(arg, 1, 2) == "--" then
			options[string.sub(arg, 3)] = assert(process.args[i + 1], `{arg} needs a value`)
			i += 1
		else
			src = arg
		end
		i += 1
	end
end
local SEEDS = { training = 816391, validation = 2463534242 }
local firstSeed = assert(SEEDS[options.seeds], "--seeds takes training or validation")

-- xorshift32: its low byte is uniform, unlike the probe's generator.
local function newRandom(seed: number): () -> number
	local state = seed
	return function(): number
		state = bit32.bxor(state, bit32.lshift(state, 13))
		state = bit32.bxor(state, bit32.rshift(state, 17))
		state = bit32.bxor(state, bit32.lshift(state, 5))
		return state
	end
end

type Input = { name: string, make: (random: () -> number) -> (i: number) -> number }
local INPUTS: { Input } = {
	{ name = "uniform", make = function(random) return function() return random() % 256 end end },
	{ name = "half zeros", make = function(random) return function() return if random() % 2 == 0 then 0 else random() % 256 end end },
	{ name = "three zeros, one byte", make = function(random) return function(i) return if i % 4 == 0 then random() % 256 else 0 end end },
	{ name = "sparse (1 in 20)", make = function(random) return function() return if random() % 20 == 0 then 1 + random() % 255 else 0 end end },
	{ name = "alternating 0 and 255", make = function(_) return function(i) return if i % 2 == 0 then 255 else 0 end end },
	{
		name = "clustered",
		make = function(random)
			local at = 128
			return function()
				at = math.clamp(at + random() % 7 - 3, 0, 255)
				return at
			end
		end,
	},
	{
		-- A row of six, as games pack them: health, level, team, flag, angle, ammo.
		name = "mixed rows",
		make = function(random)
			return function(i)
				local field = i % 6
				return if field == 0 then random() % 101
					elseif field == 1 then 1 + random() % 60
					elseif field == 2 then random() % 4
					elseif field == 3 then random() % 2
					elseif field == 4 then random() % 256
					else random() % 31
			end
		end,
	},
	{
		name = "the probe's sample",
		make = function(random)
			local state = random() % 2147483648
			return function()
				state = (state * 1103515245 + 12345) % 2147483648
				return state % 256
			end
		end,
	},
}

local WRITERS = { "char", "lut", "loop" }
local ORDERS = { { 1, 2, 3 }, { 3, 2, 1 }, { 2, 3, 1 }, { 1, 3, 2 }, { 3, 1, 2 }, { 2, 1, 3 } }
local WARMUPS = 6
local rounds = tonumber(options.rounds) :: number
assert(rounds % #ORDERS == 0, "--rounds must be a multiple of 6")

local function newWriter(make: () -> (string) -> any, writer: string, native: boolean): (data: { { number } }, check: boolean) -> (number, number, string)
	local load = make()
	local celer = { Protocol = load("Protocol"), Schema = load("Schema"), Config = load("Config") }
	celer.Config.FastPathMode = if native then "loop" else "string"
	celer.Config.U8EncodeMode = writer
	celer.Config.MaxCallsPerFrame = 65535
	local pair = Cases.makePair(celer, { player = function() return {} end }, 1)
	local server, client = pair.register({ { celer.Schema.Data.NumberU8 } }, false)
	local received, wrong = 0, 0
	local expected: { { number } }? = nil
	server.OnServerEvent:Connect(function(_, got: { number })
		received += 1
		if expected ~= nil then
			local want = expected[received]
			local same = #got == #want
			for j = 1, #want do
				same = same and got[j] == want[j]
			end
			wrong += if same then 0 else 1
		end
	end)
	return function(data, check)
		received, wrong = 0, 0
		expected = if check then data else nil
		local t0 = os.clock()
		for i = 1, #data do
			client:FireServer(data[i])
		end
		local t1 = os.clock()
		pair.flushClient()
		local sent = if check then pair.fingerprint() else ""
		pair.deliver(true)
		local t2 = os.clock()
		assert(received == #data and wrong == 0, `{writer}: {received} of {#data} arrays arrived, {wrong} wrong`)
		return (t1 - t0) * 1000, (t2 - t0) * 1000, sent
	end
end

local raw = { "mode,seeds,input,length,round,writer,enqueue_ms,frame_ms" }
for _, mode in if options.mode == "all" then { "interpreted", "native" } else { options.mode } do
	local native = mode == "native"
	local make = Load.tree(src, native)

	local counts: { [string]: number } = {}
	for _ = 1, tonumber(options.loads) :: number do
		local pick = make()("Codecs").probeResults.u8EncodeMode
		counts[pick] = (counts[pick] or 0) + 1
	end
	local picks = {}
	for _, writer in WRITERS do
		table.insert(picks, `{writer} {counts[writer] or 0}`)
	end
	print(`\n{mode}, {src}, {options.seeds} seeds. Automatic choice in {options.loads} loads: {table.concat(picks, ", ")}`)
	print(string.format("%-24s %6s %9s %24s %24s", "input", "length", "char ms", "lut vs char: enq/frame", "loop vs char: enq/frame"))

	local writers = {}
	for i, writer in WRITERS do
		writers[i] = newWriter(make, writer, native)
	end
	for inputIndex, input in INPUTS do
		for _, lengthText in string.split(options.lengths, ",") do
			local length = tonumber(lengthText) :: number
			local random = newRandom(firstSeed + inputIndex * 7919 + length)
			local arrays = table.create(250)
			for j = 1, if length < 100 then 1000 else 250 do
				local nextByte = input.make(random)
				local array = table.create(length)
				for i = 1, length do
					array[i] = nextByte(i)
				end
				arrays[j] = array
			end
			local enqueue: { { number } }, frame: { { number } } = { {}, {}, {} }, { {}, {}, {} }
			for round = 1 - WARMUPS, rounds + 1 do
				for j, array in arrays do
					array[1] = (j + round) % 256
					array[2] = j // 256
					if length > 512 then
						array[513] = (j + 3 * round) % 256
					end
				end
				-- The first and last passes check every byte and compare the packets.
				local check = round == 1 - WARMUPS or round == rounds + 1
				local packets = ""
				for _, which in ORDERS[(round + WARMUPS) % #ORDERS + 1] do
					local enqueueMs, frameMs, sent = writers[which](arrays, check)
					if check then
						assert(packets == "" or packets == sent, `{input.name} {length}: the writers send different packets`)
						packets = sent
					elseif round >= 1 then
						table.insert(enqueue[which], enqueueMs)
						table.insert(frame[which], frameMs)
						table.insert(raw, `{mode},{options.seeds},"{input.name}",{length},{round},{WRITERS[which]},{enqueueMs},{frameMs}`)
					end
				end
			end
			local function change(times: { { number } }, which: number): number
				local ratios = {}
				for i = 1, rounds do
					ratios[i] = times[which][i] / times[1][i]
				end
				return (Paired.percentile(ratios, 0.5) - 1) * 100
			end
			print(string.format(
				"%-24s %6d %9.3f %+11.1f%% %+10.1f%% %+11.1f%% %+10.1f%%",
				input.name, length, Paired.percentile(frame[1], 0.5),
				change(enqueue, 2), change(frame, 2), change(enqueue, 3), change(frame, 3)
			))
		end
	end
end
if options.out ~= nil then
	fs.writeFile(options.out, table.concat(raw, "\n") .. "\n")
	print(`\nWrote {#raw - 1} raw rows to {options.out}`)
end
