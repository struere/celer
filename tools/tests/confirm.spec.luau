-- Run from the repository root: lune run tools/tests/confirm.spec.luau
-- benchmarks/confirm.luau on made-up samples, whose answers are known, and as a process
-- on both kinds of real run: one that completes and one whose tree delivers a wrong value.
-- Nothing here judges a real time.

local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

local Booleans = require("../../benchmarks/lib/booleans")
local Confirm = require("../../benchmarks/lib/confirm")
local Toolchain = require("../lib/toolchain")

local DIR = Toolchain.scratch("build/tool-tests/confirm")

local function raises(fn: () -> any, text: string)
	local ok, err = pcall(fn)
	assert(not ok, `expected an error with "{text}"`)
	assert(string.find(tostring(err), text, 1, true), `expected "{text}" in "{tostring(err)}"`)
end

local function near(a: number, b: number, label: string)
	assert(math.abs(a - b) < 1e-6, `{label}: {a}, not {b}`)
end

-- Made-up studies ------------------------------------------------------------------------

local PAYLOAD = string.rep("01", 500)
local AUDIT = { calls = 500, values = 500000, packets = 2, packetBytes = 63508, packetSha = "same" }
local PICKS = { useTreeForBoolEncode = false, useRowsForBoolDecode = false }

local function planOf(blocks: number, rounds: number): any
	return {
		seed = 7, blocks = blocks, warmups = 12, pairs = 40, rounds = rounds, freshWarmups = 15, freshFrames = 40,
		threshold = 5, calls = 250, payload = PAYLOAD, pinned = "0x5", affinity = "0x5", runtime = "Lune",
		sources = { A0 = string.rep("a", 64), B0 = string.rep("b", 64) }, harness = {},
		jobs = Confirm.jobs(7, blocks, rounds),
	}
end

-- `cost(job, label)` is a tree's frame relative to 2.3 ms, the same in all its frames but
-- for a sliver that keeps every tree's samples different, as real ones are.
local function recordsOf(plan: any, cost: (any, string) -> number): { [string]: any }
	local records = {}
	for at, job in plan.jobs do
		local trees = {}
		for i, label in job.trees do
			local samples: any = { enqueue = {}, flush = {}, deliver = {}, heap0 = {}, heap1 = {} }
			local slow = (1 + (2 * at + i) * 1e-12) * cost(job, label)
			for frame = 1, 40 do
				samples.enqueue[frame], samples.flush[frame], samples.deliver[frame] = 0.4 * slow, 0.1 * slow, 1.8 * slow
				samples.heap0[frame], samples.heap1[frame] = 3000, if frame % 2 == 0 then 5000 else 2000
			end
			trees[i] = {
				label = label, payload = PAYLOAD, server = PICKS, client = PICKS, audit = table.clone(AUDIT), samples = samples,
				allocKB = if job.kind == "fresh" then 4000 else nil,
			}
		end
		records[job.name] = {
			job = job.name, kind = job.kind, warmups = plan.warmups, count = 40, calls = 250,
			runtime = "Lune", pinned = "0x5", affinity = "0x5", trees = trees,
		}
	end
	return records
end

local CONTROLS = { A0 = 1, A1 = 1, B0 = 1, C1 = 1.08, C2 = 1.12 }
local function costs(changed: { [string]: number }): (any, string) -> number
	return function(_job, label)
		return changed[label] or CONTROLS[label]
	end
end

-- The order of a study ----------------------------------------------------------------------

do
	local jobs = Confirm.jobs(11, 12, 48)
	assert(#jobs == 12 * 4 * 2 + 2 * 48 * 3, `{#jobs} workers`)
	assert(Confirm.same(jobs, Confirm.jobs(11, 12, 48)), "one seed gives one order")
	assert(not Confirm.same(jobs, Confirm.jobs(12, 12, 48)), "another seed gives another order")
	local names, position, followed, reversedFirst, orders = {}, {}, {}, {}, {}
	for i, job in jobs do
		assert(not names[job.name], "names are unique")
		names[job.name] = true
		if job.kind == "paired" then
			assert(job.trees[if job.reversed then 2 else 1] == "A0" and job.trees[if job.reversed then 1 else 2] == job.arm, "load order")
			if i % 2 == 1 then
				local at = `{job.arm} at {(i - 1) // 2 % 4 + 1}`
				position[at] = (position[at] or 0) + 1
				reversedFirst[job.arm] = (reversedFirst[job.arm] or 0) + (if job.reversed then 1 else 0)
				assert(jobs[i + 1].arm == job.arm and jobs[i + 1].reversed ~= job.reversed and jobs[i + 1].block == job.block, "both load orders in each block")
				if (i - 1) // 2 % 4 > 0 then
					local pair = `{jobs[i - 1].arm}{job.arm}`
					followed[pair] = (followed[pair] or 0) + 1
				end
			end
		elseif (i - 97) % 3 == 0 then
			local key = `{job.block} {jobs[i].arm}{jobs[i + 1].arm}{jobs[i + 2].arm}`
			orders[key] = (orders[key] or 0) + 1
		end
	end
	local function all(counts: any, entries: number, value: number, label: string)
		local n = 0
		for key, count in counts do
			n += 1
			assert(count == value, `{label}: {key} came up {count} times, not {value}`)
		end
		assert(n == entries, `{label}: {n} entries`)
	end
	all(position, 16, 3, "each comparison in each place")
	all(followed, 12, 3, "each comparison after each other")
	all(reversedFirst, 4, 6, "which load order runs first")
	all(orders, 12, 8, "each order of three in each fresh block")
end

-- The payload ----------------------------------------------------------------------------------

do
	-- xorshift32 written out again, from the seed throughput.luau names.
	local state, bits = 0xC31E7001, {}
	for i = 1, 1000 do
		state = bit32.bxor(state, bit32.lshift(state, 13))
		state = bit32.bxor(state, bit32.rshift(state, 17))
		state = bit32.bxor(state, bit32.lshift(state, 5))
		bits[i] = tostring(state % 2)
	end
	local _, payload = Booleans.harness("benchmarks/throughput.luau").buildCoreWorkload({}, "Booleans")
	assert(Booleans.fingerprint(payload) == table.concat(bits), "not throughput.luau's Booleans")
end

-- Ratios, load orders, aggregation ----------------------------------------------------------------

do
	local plan = planOf(12, 0)
	-- B0 costs 10% more in whichever place it loads, and going second costs 1% more. The
	-- ratio has to stay after over before, and the geometric mean has to cancel the 1%.
	local records = recordsOf(plan, function(job, label)
		return CONTROLS[label] * (if label == "B0" then 1.1 else 1) * (if label == job.trees[2] then 1.01 else 1)
	end)
	local changes = Confirm.changes(plan.jobs, records, "B0")
	for block = 1, 12 do
		near(changes.total.forward[block], (1.1 * 1.01 - 1) * 100, "before loaded first")
		near(changes.total.reversed[block], (1.1 / 1.01 - 1) * 100, "before loaded second")
		near(changes.total.both[block], 10, "both orders")
		near(changes.deliver.both[block], 10, "a component")
	end
	local described = Confirm.describe(records[plan.jobs[1].name].trees[1])
	near(described.enqueue + described.flush + described.deliver, described.total, "the total holds every phase")
	assert(described.drops == 0.5 and described.peakKB == 5000, "heap readings")

	local read = Confirm.read(plan, plan.jobs, records)
	assert(read.verdict == "regression" and read.paired.controlsPass, read.meaning)
	near(read.paired.arms.B0.total.estimate, 10, "the estimate")

	-- The median is over blocks: two wild ones out of twelve do not move it, and an even
	-- number of blocks takes the middle of two.
	local uneven = recordsOf(plan, function(job, label)
		return if label ~= "B0" then CONTROLS[label] elseif job.block <= 2 then 3 elseif job.block <= 7 then 1.02 else 1.01
	end)
	near(Confirm.read(plan, plan.jobs, uneven).paired.arms.B0.total.estimate, 2, "the median of blocks")
end

-- Intervals -------------------------------------------------------------------------------------

do
	local flat = Confirm.interval({ 3, 3, 3, 3 }, 1)
	assert(flat.estimate == 3 and flat.low == 3 and flat.high == 3, "no spread, no width")
	local values = {}
	for i = 1, 12 do
		values[i] = i
	end
	local one, again = Confirm.interval(values, 5), Confirm.interval(values, 5)
	assert(Confirm.same(one, again), "seeded")
	-- A bootstrapped median of 12 has an exact distribution: at most 2.5% of it lies under
	-- 3.5, and P(median <= 4) is over 5%. So the bounds are near 3.5 and, mirrored, 9.5.
	assert(one.estimate == 6.5 and one.low >= 3 and one.low <= 4 and one.high >= 9 and one.high <= 10, `{one.low} {one.high}`)
	assert(Confirm.DRAWS >= 10000, "too few draws")
	near(Confirm.percentile({ 4, 1, 3, 2 }, 0.5), 2.5, "median of an even count")
	near(Confirm.percentile({ 1, 2, 3, 4, 5 }, 0.95), 4.8, "p95")
end

-- Labels, exactly at the threshold ------------------------------------------------------------------

do
	local function label(low: number, high: number): string
		return Confirm.label({ estimate = (low + high) / 2, low = low, high = high }, 5)
	end
	assert(label(5.001, 9) == "regression")
	assert(label(-3, 4.999) == "below")
	assert(label(5, 9) == "inconclusive", "touching from above")
	assert(label(1, 5) == "inconclusive", "touching from below")
	assert(label(4, 6) == "inconclusive")
	local rounded = (math.sqrt(1.05 * 1.05) - 1) * 100
	assert(label(rounded, 9) == "inconclusive" and label(1, rounded) == "inconclusive", "5% with rounding is still 5%")

	local function verdict(change: { [string]: number }): any
		local plan = planOf(12, 0)
		return Confirm.read(plan, plan.jobs, recordsOf(plan, costs(change)))
	end
	assert(verdict({}).verdict == "below")
	assert(verdict({ B0 = 1.04 }).verdict == "below")
	assert(verdict({ B0 = 1.05 }).verdict == "inconclusive", "exactly 5%")
	assert(verdict({ B0 = 1.06 }).verdict == "regression")
	assert(verdict({ B0 = 0.5 }).verdict == "below")
	-- A verdict needs working controls, whatever B0 says.
	for _, change in { { B0 = 1.2, C1 = 1 }, { B0 = 1, C2 = 1 }, { B0 = 1.2, A1 = 1.06 }, { B0 = 1, A1 = 0.94 } } do
		local read = verdict(change)
		assert(read.verdict == "inconclusive" and not read.paired.controlsPass, "failed controls")
	end
	-- A smaller loss is still reported.
	local plan = planOf(12, 0)
	local read = Confirm.read(plan, plan.jobs, recordsOf(plan, costs({ B0 = 1.03 })))
	assert(string.find(Confirm.report(plan, read), "still a measured loss of +3.00%", 1, true), "a loss under the threshold")
end

-- Load orders that conflict: well apart, on both sides of the threshold.
do
	local plan = planOf(12, 0)
	local read = Confirm.read(plan, plan.jobs, recordsOf(plan, function(job, label)
		return CONTROLS[label] * (if label == "B0" then (if job.reversed then 1.0 else 1.08) else 1)
	end))
	assert(read.paired.arms.B0.label == "below" and read.paired.arms.B0.ordersConflict and read.verdict == "inconclusive", "orders")
	local function conflict(forward: number, reversed: number, low: number, high: number): boolean
		return Confirm.ordersConflict(forward, reversed, { estimate = reversed - forward, low = low, high = high }, 5)
	end
	assert(not conflict(4, 6, -1, 5), "a difference that may be 0")
	assert(conflict(4, 6, 1, 3), "a real one across the threshold")
	assert(not conflict(0, 4, 3, 5), "a real one below it")
	assert(conflict(-3, 3, 5, 7), "more than 5 points apart")
end

-- Small studies never pass.
do
	local plan = planOf(4, 0)
	local read = Confirm.read(plan, plan.jobs, recordsOf(plan, costs({})))
	assert(read.paired.arms.B0.label == "below" and read.verdict == "inconclusive", "a smoke run")
end

-- C0, and the two checks together ----------------------------------------------------------------------

do
	local function i(estimate: number, low: number): any
		return { estimate = estimate, low = low, high = estimate + 5 }
	end
	assert(Confirm.c0({ i(7.5, 2.3), i(6.8, 2.3) }, { i(4.7, -1.7), i(-2.1, -4.9) }) == "regression", "GP3's blocks")
	assert(Confirm.c0({ i(5.5, -3), i(4.3, -4.6) }, { i(2.7, -2.9), i(0.9, -3.6) }) == "inconclusive", "the registration fixes' blocks")
	assert(Confirm.c0({ i(-0.6, -3.4), i(1, -1.2) }, { i(1.1, -2), i(0.6, -3) }) == "clean", "their Numbers row")
	assert(Confirm.c0({ i(7, 2), i(7, 2) }, { i(4, 1), i(4, 1) }) == "inconclusive", "a loss its copy shares")
	assert(Confirm.c0({ i(3, 0.1), i(3, 0.1) }, { i(0, -1), i(0, -1) }) == "regression", "exactly 3%")

	for _, row in {
		{ "below", "clean", "below" }, { "below", "regression", "inconclusive" }, { "below", "inconclusive", "inconclusive" },
		{ "below", "none", "below" }, { "regression", "clean", "regression" }, { "inconclusive", "clean", "inconclusive" },
		{ "none", "regression", "inconclusive" }, { "none", "clean", "inconclusive" }, { "none", "none", "invalid" },
	} do
		local function given(label: string): string?
			return if label == "none" then nil else label
		end
		assert((Confirm.decide(given(row[1]), given(row[2]))) == row[3], table.concat(row, " "))
	end

	-- End to end: a cost in fresh processes alone leaves the release decision open.
	local plan = planOf(12, 48)
	local read = Confirm.read(plan, plan.jobs, recordsOf(plan, function(job, label)
		return CONTROLS[label] * (if label == "B0" and job.kind == "fresh" then 1.2 else 1)
	end))
	assert(read.paired.label == "below" and read.fresh.label == "regression" and read.verdict == "inconclusive", read.meaning)
	near(read.fresh.blocks[1].after.estimate, 20, "the fresh change")
	assert(string.find(Confirm.report(plan, read), "can hide that cost", 1, true), "the report says why")
end

-- Data that cannot be trusted -------------------------------------------------------------------------------

local BROKEN: { { any } } = {
	{ "is missing", function(records, name) records[name] = nil end },
	{ "is not in the plan", function(records, name) records["999-extra"] = records[name] end },
	{ "repeats the samples of", function(records, name, plan)
		records[name].trees[1].samples = records[plan.jobs[1].name].trees[1].samples
	end },
	{ "the result is of", function(records, name) records[name].job = "another" end },
	{ "ran on 0xffff, not 0x5", function(records, name) records[name].affinity = "0xffff" end },
	{ "ran on nil, not 0x5", function(records, name) records[name].affinity = nil end },
	{ "CELER_PINNED", function(records, name) records[name].pinned = "off" end },
	{ "another payload", function(records, name) records[name].trees[1].payload = string.rep("1", 1000) end },
	{ "other packets", function(records, name) records[name].trees[2].audit.packetSha = "changed" end },
	{ "the audit covered 499 calls", function(records, name) records[name].trees[1].audit.calls = 499 end },
	{ "was not audited", function(records, name) records[name].trees[1].audit = nil end },
	{ "where", function(records, name)
		local trees = records[name].trees
		trees[1], trees[2] = trees[2], trees[1]
	end },
	{ "41 enqueue samples, not 40", function(records, name) table.insert(records[name].trees[1].samples.enqueue, 1) end },
	{ "39 deliver samples, not 40", function(records, name) table.remove(records[name].trees[2].samples.deliver) end },
	{ "deliver 3 is 0", function(records, name) records[name].trees[1].samples.deliver[3] = 0 end },
	{ "flush 3 is -1", function(records, name) records[name].trees[1].samples.flush[3] = -1 end },
	{ "enqueue 3 is nan", function(records, name) records[name].trees[1].samples.enqueue[3] = 0 / 0 end },
	{ "enqueue 3 is inf", function(records, name) records[name].trees[1].samples.enqueue[3] = math.huge end },
	{ "another number of warmups", function(records, name) records[name].warmups = 11 end },
	{ "ran on Lune 9", function(records, name) records[name].runtime = "Lune 9" end },
}
for _, case in BROKEN do
	local plan = planOf(12, 0)
	local records = recordsOf(plan, costs({}))
	case[2](records, plan.jobs[40].name, plan)
	raises(function()
		return Confirm.read(plan, plan.jobs, records)
	end, case[1])
end

-- The control copies -------------------------------------------------------------------------------------------

do
	local path = "src/Codecs/Collections.luau"
	local source = fs.readFile(path)
	local slower = Confirm.slower(source, 2)
	assert(select(2, string.gsub(slower, "for _=1,2 do tableMove%(out,1,count,1,temp%)", "")) == 2, "both decoders are slowed")
	raises(function()
		return Confirm.slower(string.gsub(source, "compileBoolArray", "compileFlags"), 1)
	end, "update Confirm.slower")
	assert(fs.readFile(path) == source, "src/ is left alone")
end

-- The command ------------------------------------------------------------------------------------------------------

local function command(...: string): (number, string)
	local result = process.exec("lune", { "run", "benchmarks/confirm.luau", ... }, { env = { CELER_PINNED = "" } })
	return result.code, result.stdout .. result.stderr
end

local function expect(code: number, text: string, ...: string)
	local got, output = command(...)
	assert(got == code, `expected exit {code}, got {got} for {table.concat({ ... }, " ")}\n{output}`)
	assert(string.find(output, text, 1, true), `expected "{text}" in:\n{output}`)
end

expect(2, "expected two source trees", "src", "--out", `{DIR}/x`, "--seed", "1")
expect(2, "--out and --seed are required", "src", "src")
expect(2, "has no init.luau", "src", "no-such-tree", "--out", `{DIR}/x`, "--seed", "1")
expect(2, "unknown option", "src", "src", "--out", `{DIR}/x`, "--seed", "1", "--threshold", "9")
expect(2, "multiple of 6", "src", "src", "--out", `{DIR}/x`, "--seed", "1", "--rounds", "7")
expect(2, "never overwritten", "src", "src", "--out", DIR, "--seed", "1")
assert(not fs.isDir(`{DIR}/x`), "a refused command writes nothing")

if process.os == "windows" then
	local off = process.exec("lune", { "run", "benchmarks/confirm.luau", "src", "src", "--out", `{DIR}/x`, "--seed", "1" }, { env = { CELER_PINNED = "off" } })
	assert(off.code == 5 and string.find(off.stderr, "nothing was timed", 1, true), `an unpinned run: {off.stdout}{off.stderr}`)
end

-- A real run, too small for a verdict. It completes, saves everything and reads again.
local live = `{DIR}/live`
expect(4, "a smoke run", "src", "src", "--out", live, "--seed", "3", "--blocks", "1", "--warmups", "1", "--pairs", "2", "--rounds", "0")
assert(#fs.readDir(`{live}/raw`) == 8 and fs.isFile(`{live}/summary.json`) and fs.isFile(`{live}/verdict.md`), "what a run leaves")
expect(4, "a smoke run", "--read", live)

-- A tree that delivers a wrong value fails its worker, and the failure is kept. Both the
-- packets and the number of calls stay right, so only the audit can tell.
do
	local wrong = `{DIR}/wrong-src`
	fs.copy("src", wrong)
	local path = `{wrong}/Codecs/Collections.luau`
	fs.writeFile(path, Confirm.corrupted(fs.readFile(path)))
	local failed = `{DIR}/failed`
	expect(5, "value 1 arrived changed", "src", wrong, "--out", failed, "--seed", "3", "--blocks", "0", "--rounds", "6")
	local summary = serde.decode("json", fs.readFile(`{failed}/summary.json`))
	assert(summary.verdict == "invalid" and string.find(summary.problem, "arrived changed", 1, true), "the reason is kept")
	local kept = fs.readDir(`{failed}/raw`)
	table.sort(kept)
	local last = serde.decode("json", fs.readFile(`{failed}/raw/{kept[#kept]}`))
	assert(last.code ~= 0 and string.find(last.stderr, "arrived changed", 1, true), "the worker's own words are kept")
	expect(5, "the run was invalid", "--read", failed)
end

-- A change after the run, to a result or to what was run, is refused.
do
	local function tampered(name: string, text: string, change: (string) -> ())
		local copy = `{DIR}/{name}`
		fs.copy(live, copy)
		change(copy)
		expect(5, text, "--read", copy)
	end
	local file = fs.readDir(`{live}/raw`)[1]
	tampered("edited", "raw/ changed since the run", function(at)
		fs.writeFile(`{at}/raw/{file}`, fs.readFile(`{at}/raw/{file}`) .. " ")
	end)
	tampered("removed", "raw/ changed since the run", function(at)
		fs.removeFile(`{at}/raw/{file}`)
	end)
	tampered("source", "trees/B0 changed", function(at)
		fs.writeFile(`{at}/trees/B0/src/Config.luau`, "return {}")
	end)
	tampered("harness", "throughput.luau changed", function(at)
		fs.writeFile(`{at}/harness/benchmarks/throughput.luau`, "")
	end)
	-- Without a summary to compare with, a missing worker is still noticed.
	tampered("unfinished", "is missing", function(at)
		fs.removeFile(`{at}/summary.json`)
		fs.removeFile(`{at}/raw/{file}`)
	end)
end

-- Full-size studies with known answers, through the command's own exit codes.
for _, case in { { "passes", 0, 1.01, "BELOW" }, { "slower", 1, 1.09, "REGRESSION" }, { "at", 4, 1.05, "INCONCLUSIVE" } } do
	local at = `{DIR}/{case[1]}`
	fs.writeDir(`{at}/raw`)
	fs.copy(`{live}/trees`, `{at}/trees`)
	fs.copy(`{live}/harness`, `{at}/harness`)
	local real = serde.decode("json", fs.readFile(`{live}/plan.json`))
	local plan = planOf(12, 48)
	plan.sources, plan.harness = real.sources, real.harness
	fs.writeFile(`{at}/plan.json`, serde.encode("json", plan))
	for name, record in recordsOf(plan, costs({ B0 = case[3] })) do
		fs.writeFile(`{at}/raw/{name}.json`, serde.encode("json", { name = name, code = 0, stdout = "", stderr = "", result = record }))
	end
	expect(case[2], `**{case[4]}.**`, "--read", at)
end

fs.removeDir(DIR)
print("confirm.spec: passed")
