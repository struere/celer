--!strict
-- The parts of benchmarks/confirm.luau that time nothing: the order of a study, the
-- slower control copies, the checks on what workers saved, and the reading of it.
-- tools/tests/confirm.spec.luau tests them on made-up samples.

local fs = require("@lune/fs")
local serde = require("@lune/serde")

local Confirm = {}

Confirm.THRESHOLD = 5 -- percent, as compare.luau
Confirm.DRAWS = 10000
-- A study below these sizes is a smoke run and never gets a verdict.
Confirm.MINIMUM = { blocks = 12, warmups = 12, pairs = 40, rounds = 48 }
Confirm.AUDIT_FRAMES = 2

Confirm.BASE, Confirm.SAME, Confirm.AFTER = "A0", "A1", "B0"
Confirm.ARMS = { "A1", "B0", "C1", "C2" }
Confirm.SLOWER = { "C1", "C2" }
Confirm.NAMES = {
	A0 = "before",
	A1 = "identical copy of before",
	B0 = "after",
	C1 = "after + 1 extra copy a decode",
	C2 = "after + 2 extra copies a decode",
}
-- What confirm.luau exits with. 3 is pinned.ps1's "could not pin".
Confirm.EXIT = { below = 0, regression = 1, usage = 2, inconclusive = 4, invalid = 5 }

-- Sources --------------------------------------------------------------------------

-- SHA-256 over every .luau file under `root`, name and contents, in an order that does
-- not depend on the system. Equals the hashes in docs/NATIVE_BOOLEANS.md.
function Confirm.hashTree(root: string): string
	local files: { string } = {}
	local function walk(path: string, name: string)
		for _, entry in fs.readDir(path) do
			if fs.isDir(`{path}/{entry}`) then
				walk(`{path}/{entry}`, `{name}/{entry}`)
			elseif string.sub(entry, -5) == ".luau" then
				table.insert(files, `{name}/{entry}`)
			end
		end
	end
	walk(root, "src")
	local function key(name: string): string
		return (string.gsub(string.lower(name), "/", "\0"))
	end
	table.sort(files, function(a, b)
		return key(a) < key(b)
	end)
	local parts = {}
	for _, name in files do
		table.insert(parts, name)
		table.insert(parts, fs.readFile(root .. string.sub(name, 4)))
	end
	return serde.hash("sha256", table.concat(parts))
end

-- Puts `statement` before both returns of a decoded Boolean array.
local function patchDecoder(source: string, statement: string): string
	local where = "Codecs/Collections.luau: the decoders of compileBoolArray have changed, update Confirm.slower in benchmarks/lib/confirm.luau"
	local start = string.find(source, "local function compileBoolArray(", 1, true)
	assert(start, where)
	local stop = string.find(source, "decode = if useRows then", start, true)
	assert(stop, where)
	local body = string.sub(source, start, stop - 1)
	local patched, count = string.gsub(body, "return out, nextOff", (string.gsub(`{statement}\n\t\treturn out, nextOff`, "%%", "%%%%")))
	assert(count == 2, where)
	local made, once = string.gsub(patched, "local t12:", "local temp = tableCreate(1000)\n\tlocal t12:", 1)
	assert(once == 1, where)
	return string.sub(source, 1, start - 1) .. made .. string.sub(source, stop)
end

-- Collections.luau with `copies` extra copies of every decoded array of 1,000 Booleans
-- into a scratch table. What is delivered stays the same.
function Confirm.slower(source: string, copies: number): string
	return patchDecoder(source, `if count==1000 then for _=1,{copies} do tableMove(out,1,count,1,temp) end end`)
end

-- The same place, with the first value turned round: the audit must refuse it. This
-- proves both that the audit sees a wrong value and that the patched decoders are used.
function Confirm.corrupted(source: string): string
	return patchDecoder(source, "if count==1000 then out[1] = not out[1] end")
end

-- Order ------------------------------------------------------------------------------

-- A seeded stream of integers below n. Luau's own generator may change between versions.
function Confirm.random(seed: number, purpose: string): (number) -> number
	local state = tonumber(string.sub(serde.hash("sha256", `{seed}:{purpose}`), 1, 8), 16) :: number
	if state == 0 then
		state = 1
	end
	return function(n: number): number
		state = bit32.bxor(state, bit32.lshift(state, 13))
		state = bit32.bxor(state, bit32.rshift(state, 17))
		state = bit32.bxor(state, bit32.lshift(state, 5))
		return math.floor(state / 4294967296 * n) + 1
	end
end

local function shuffle(list: { any }, random: (number) -> number): { any }
	for i = #list, 2, -1 do
		local j = random(i)
		list[i], list[j] = list[j], list[i]
	end
	return list
end

-- Every arm once in each position and once after each other arm, in four blocks.
local SQUARE = { { 1, 2, 4, 3 }, { 2, 3, 1, 4 }, { 3, 4, 2, 1 }, { 4, 1, 3, 2 } }
local PERMUTATIONS = { { 1, 2, 3 }, { 1, 3, 2 }, { 2, 1, 3 }, { 2, 3, 1 }, { 3, 1, 2 }, { 3, 2, 1 } }

export type Job = {
	name: string,
	kind: string,
	arm: string,
	trees: { string },
	block: number,
	round: number?,
	reversed: boolean?,
}

-- Every worker of a study, in the order it runs.
function Confirm.jobs(seed: number, blocks: number, rounds: number): { Job }
	local jobs: { Job } = {}
	local function add(kind: string, arm: string, trees: { string }, block: number, label: string): Job
		local job: Job = { name = string.format("%03d-%s-%s", #jobs + 1, kind, label), kind = kind, arm = arm, trees = trees, block = block }
		table.insert(jobs, job)
		return job
	end

	local random = Confirm.random(seed, "paired")
	local reversedFirst: { [string]: { boolean } } = {}
	for _, arm in Confirm.ARMS do
		local list = {}
		for block = 1, blocks do
			list[block] = block % 2 == 0
		end
		reversedFirst[arm] = shuffle(list, random)
	end
	local rows: { any }, names: { any } = {}, {}
	for block = 1, blocks do
		if (block - 1) % 4 == 0 then
			rows = shuffle(table.clone(SQUARE), random)
			names = shuffle(table.clone(Confirm.ARMS), random)
		end
		for _, index in rows[(block - 1) % 4 + 1] do
			local arm = names[index]
			local first = reversedFirst[arm][block]
			for _, reversed in { first, not first } do
				local trees = if reversed then { arm, Confirm.BASE } else { Confirm.BASE, arm }
				local job = add("paired", arm, trees, block, string.format("b%02d-%s-%s", block, arm, if reversed then "reversed" else "forward"))
				job.reversed = reversed
			end
		end
	end

	if rounds > 0 then
		random = Confirm.random(seed, "fresh")
		local arms = { Confirm.BASE, Confirm.SAME, Confirm.AFTER }
		for block = 1, 2 do
			local orders: { any } = {}
			for round = 1, rounds do
				if (round - 1) % 6 == 0 then
					orders = shuffle(table.clone(PERMUTATIONS), random)
				end
				for _, index in orders[(round - 1) % 6 + 1] do
					local job = add("fresh", arms[index], { arms[index] }, block, string.format("b%d-r%02d-%s", block, round, arms[index]))
					job.round = round
				end
			end
		end
	end
	return jobs
end

-- Statistics --------------------------------------------------------------------------

function Confirm.percentile(values: { number }, p: number): number
	local sorted = table.clone(values)
	table.sort(sorted)
	local at = 1 + (#sorted - 1) * p
	local low = math.floor(at)
	local high = math.min(low + 1, #sorted)
	return sorted[low] + (sorted[high] - sorted[low]) * (at - low)
end

function Confirm.median(values: { number }): number
	return Confirm.percentile(values, 0.5)
end

local function mean(values: { number }): number
	local sum = 0
	for _, value in values do
		sum += value
	end
	return sum / #values
end

export type Interval = { estimate: number, low: number, high: number }

-- The median of `values`, one per independent block, with a 95% percentile bootstrap
-- interval from resampling whole blocks.
function Confirm.interval(values: { number }, seed: number): Interval
	local random = Confirm.random(seed, "bootstrap")
	local n = #values
	local medians = table.create(Confirm.DRAWS)
	local drawn = table.create(n, 0)
	for i = 1, Confirm.DRAWS do
		for j = 1, n do
			drawn[j] = values[random(n)]
		end
		medians[i] = Confirm.median(drawn)
	end
	table.sort(medians)
	return {
		estimate = Confirm.median(values),
		low = medians[math.ceil(Confirm.DRAWS * 0.025)],
		high = medians[math.ceil(Confirm.DRAWS * 0.975)],
	}
end

-- Ratios of two times come with rounding in the last bit, so "touches" needs a width.
local TOUCH = 1e-9

function Confirm.label(interval: Interval, threshold: number): string
	if interval.low > threshold + TOUCH then
		return "regression"
	elseif interval.high < threshold - TOUCH then
		return "below"
	end
	return "inconclusive"
end

-- How two load orders of the same comparison disagree enough to withhold a verdict.
function Confirm.ordersConflict(forward: number, reversed: number, difference: Interval, threshold: number): boolean
	local real = difference.low > 0 or difference.high < 0
	local sides = (forward > threshold) ~= (reversed > threshold)
	return real and (sides or math.abs(difference.estimate) > 5)
end

-- C0's rule (docs/CALIBRATION_EXPERIMENTS.md), over two independent blocks.
function Confirm.c0(after: { Interval }, same: { Interval }): string
	local function lost(blocks: { Interval }): boolean
		for _, block in blocks do
			if block.estimate < 3 or block.low <= 0 then
				return false
			end
		end
		return true
	end
	if lost(after) and not lost(same) then
		return "regression"
	end
	for _, block in after do
		if block.estimate >= 3 then
			return "inconclusive"
		end
	end
	return "clean"
end

-- Checks --------------------------------------------------------------------------------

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
Confirm.same = same

local PHASES = { "enqueue", "flush", "deliver" }
local HEAP = { "heap0", "heap1" }

-- Raises, naming the worker, unless `record` is what `job` should have produced. `first`
-- is the study's first record, which every other one has to agree with.
function Confirm.checkRecord(plan: any, job: Job, record: any, first: any)
	local function need(ok: any, problem: string)
		if not ok then
			error(`{job.name}: {problem}`, 0)
		end
	end
	need(type(record) == "table" and type(record.trees) == "table", "no result")
	need(record.job == job.name, `the result is of {tostring(record.job)}`)
	need(record.kind == job.kind, `ran as {tostring(record.kind)}`)
	need(record.affinity == plan.affinity, `ran on {tostring(record.affinity)}, not {plan.affinity}`)
	need(record.pinned == plan.pinned, "started with another CELER_PINNED")
	need(record.runtime == plan.runtime, `ran on {tostring(record.runtime)}, not {plan.runtime}`)
	need(record.calls == plan.calls, `{tostring(record.calls)} calls a frame`)
	if job.kind == "paired" then
		need(record.warmups == plan.warmups and record.count == plan.pairs, "another number of warmups or pairs")
	else
		need(type(record.count) == "number" and record.count >= plan.freshFrames, "too few frames")
		need(type(record.trees[1].allocKB) == "number", "no allocation reading")
	end
	need(#record.trees == #job.trees, "another number of trees")
	for i, tree in record.trees do
		need(tree.label == job.trees[i], `loaded {tostring(tree.label)} where {job.trees[i]} belongs`)
		need(tree.payload == plan.payload, `{tree.label} was sent another payload`)
		need(type(tree.server) == "table" and type(tree.client) == "table", `{tree.label} has no codec choices`)
		local audit = tree.audit
		need(type(audit) == "table", `{tree.label} was not audited`)
		need(audit.calls == Confirm.AUDIT_FRAMES * plan.calls and audit.values == audit.calls * #plan.payload, `{tree.label}: the audit covered {tostring(audit.calls)} calls, {tostring(audit.values)} values`)
		local other = first.trees[1].audit
		need(
			audit.packetSha == other.packetSha and audit.packets == other.packets and audit.packetBytes == other.packetBytes,
			`{tree.label} sent other packets than {first.trees[1].label}`
		)
		local samples = tree.samples
		need(type(samples) == "table", `{tree.label} has no samples`)
		for _, name in { PHASES, HEAP } do
			for _, column in name do
				local values = samples[column]
				need(type(values) == "table" and #values == record.count, `{tree.label} has {if type(values) == "table" then #values else "no"} {column} samples, not {record.count}`)
				for at, value in values do
					-- A clock can read the same twice around a flush, but not around 250 calls.
					local lowest = if column == "flush" then 0 else 1e-9
					need(
						type(value) == "number" and value == value and value >= lowest and value < math.huge,
						`{tree.label}: {column} {at} is {tostring(value)}`
					)
				end
			end
		end
	end
end

-- Raises unless `records` ({ [job name]: record }) holds exactly the planned workers.
function Confirm.checkStudy(plan: any, jobs: { Job }, records: { [string]: any })
	if #jobs == 0 then
		error("the plan holds no workers", 0)
	end
	local planned: { [string]: boolean } = {}
	local seen: { [string]: string } = {}
	for _, job in jobs do
		if planned[job.name] then
			error(`{job.name} is planned twice`, 0)
		end
		planned[job.name] = true
		local record = records[job.name]
		if record == nil then
			error(`{job.name} is missing`, 0)
		end
		Confirm.checkRecord(plan, job, record, records[jobs[1].name])
		for _, tree in record.trees do
			local times = serde.hash("sha256", serde.encode("json", { tree.samples.enqueue, tree.samples.deliver }))
			if seen[times] then
				error(`{job.name} repeats the samples of {seen[times]}`, 0)
			end
			seen[times] = job.name
		end
	end
	for name in records do
		if not planned[name] then
			error(`{name} is not in the plan`, 0)
		end
	end
end

-- Reading ---------------------------------------------------------------------------------

local METRICS = { "total", "enqueue", "flush", "deliver" }

local function totals(samples: any): { number }
	local sums = table.create(#samples.enqueue)
	for i, enqueue in samples.enqueue do
		sums[i] = enqueue + samples.flush[i] + samples.deliver[i]
	end
	return sums
end

-- One tree of one process. A drop only says that a frame ended with less in use than it
-- began with. It neither counts nor times the collector's work.
function Confirm.describe(tree: any): any
	local samples = tree.samples
	local total = totals(samples)
	local drops, peak = 0, 0
	for i, before in samples.heap0 do
		local after = samples.heap1[i]
		if after < before then
			drops += 1
		end
		peak = math.max(peak, before, after)
	end
	return {
		total = mean(total),
		enqueue = mean(samples.enqueue),
		flush = mean(samples.flush),
		deliver = mean(samples.deliver),
		median = Confirm.median(total),
		medianEnqueue = Confirm.median(samples.enqueue),
		p95 = Confirm.percentile(total, 0.95),
		drops = drops / #total,
		peakKB = peak,
		allocKB = tree.allocKB,
	}
end

-- How often each pair of Boolean codecs came up, the only choices this workload runs. The
-- raw files hold the others.
local function choices(trees: { any }): { [string]: number }
	local found: { [string]: number } = {}
	for _, tree in trees do
		local key = `encode {if tree.client.useTreeForBoolEncode then "tree" else "branch"}, decode {if tree.server.useRowsForBoolDecode then "rows" else "btest"}`
		found[key] = (found[key] or 0) + 1
	end
	return found
end

local function percent(ratio: number): number
	return (ratio - 1) * 100
end

-- Per block and metric the change of `arm` in percent: one load order at a time and, by
-- geometric mean, both together. Always candidate over baseline, whichever loaded first.
function Confirm.changes(jobs: { Job }, records: { [string]: any }, arm: string): any
	local ratios: { [string]: { [string]: { number } } } = {}
	for _, metric in METRICS do
		ratios[metric] = { forward = {}, reversed = {} }
	end
	local base, test = {}, {}
	for _, job in jobs do
		if job.kind ~= "paired" or job.arm ~= arm then
			continue
		end
		local byLabel = {}
		for _, tree in records[job.name].trees do
			byLabel[tree.label] = Confirm.describe(tree)
		end
		local a, b = byLabel[Confirm.BASE], byLabel[arm]
		table.insert(base, a)
		table.insert(test, b)
		for _, metric in METRICS do
			-- The flush is so short that a clock can read 0 around it.
			ratios[metric][if job.reversed then "reversed" else "forward"][job.block] = if a[metric] > 0 then b[metric] / a[metric] else 1
		end
	end
	local out: any = { base = base, test = test }
	for _, metric in METRICS do
		local both, forward, reversed = {}, {}, {}
		for block, f in ratios[metric].forward do
			local r = ratios[metric].reversed[block]
			forward[block], reversed[block], both[block] = percent(f), percent(r), percent(math.sqrt(f * r))
		end
		out[metric] = { both = both, forward = forward, reversed = reversed }
	end
	return out
end

local function column(rows: { any }, key: string): { number }
	local values = {}
	for _, row in rows do
		if row[key] ~= nil then
			table.insert(values, row[key])
		end
	end
	return values
end

local function middle(rows: { any }): any
	local out = {}
	for _, key in { "total", "enqueue", "flush", "deliver", "median", "medianEnqueue", "p95", "drops", "peakKB", "allocKB" } do
		local values = column(rows, key)
		if #values > 0 then
			out[key] = Confirm.median(values)
		end
	end
	return out
end

local function differences(a: { number }, b: { number }): { number }
	local out = {}
	for i, value in a do
		out[i] = b[i] - value
	end
	return out
end

function Confirm.readPaired(plan: any, jobs: { Job }, records: { [string]: any }): any?
	if plan.blocks == 0 then
		return nil
	end
	local arms: { [string]: any } = {}
	local raw: { [string]: any } = {}
	local reasons: { string } = {}
	for _, arm in Confirm.ARMS do
		local changes = Confirm.changes(jobs, records, arm)
		raw[arm] = changes
		local read: any = { name = Confirm.NAMES[arm], blocks = changes.total.both, base = middle(changes.base), test = middle(changes.test) }
		for _, metric in METRICS do
			read[metric] = Confirm.interval(changes[metric].both, plan.seed)
		end
		read.forward = Confirm.interval(changes.total.forward, plan.seed)
		read.reversed = Confirm.interval(changes.total.reversed, plan.seed)
		read.orderDifference = Confirm.interval(differences(changes.total.forward, changes.total.reversed), plan.seed)
		read.ordersConflict = Confirm.ordersConflict(read.forward.estimate, read.reversed.estimate, read.orderDifference, plan.threshold)
		read.label = Confirm.label(read.total, plan.threshold)
		local trees = {}
		for _, job in jobs do
			if job.kind == "paired" and job.arm == arm then
				for _, tree in records[job.name].trees do
					if tree.label == arm then
						table.insert(trees, tree)
					end
				end
			end
		end
		read.choices = choices(trees)
		arms[arm] = read
	end

	-- The controls: an identical copy has to read as no change, a slower one as slower.
	local copy = arms[Confirm.SAME]
	if copy.total.low <= -plan.threshold or copy.total.high >= plan.threshold then
		table.insert(reasons, `the identical copy is not within {plan.threshold}% either way`)
	end
	if copy.ordersConflict then
		table.insert(reasons, "the identical copy's load orders conflict")
	end
	for _, arm in Confirm.SLOWER do
		local apart = {}
		for block, change in raw[arm].total.both do
			apart[block] = percent((1 + change / 100) / (1 + raw[Confirm.SAME].total.both[block] / 100))
		end
		local gap = Confirm.interval(apart, plan.seed)
		arms[arm].overIdentical = gap
		if gap.low <= 0 then
			table.insert(reasons, `the control "{Confirm.NAMES[arm]}" cannot be told from an identical copy`)
		end
	end
	local controls = #reasons == 0
	if arms[Confirm.AFTER].ordersConflict then
		table.insert(reasons, "the two load orders conflict")
	end
	if plan.blocks < Confirm.MINIMUM.blocks or plan.pairs < Confirm.MINIMUM.pairs or plan.warmups < Confirm.MINIMUM.warmups then
		table.insert(reasons, `a smoke run: a verdict needs {Confirm.MINIMUM.blocks} blocks, {Confirm.MINIMUM.warmups} warmups and {Confirm.MINIMUM.pairs} pairs`)
	end
	local label = arms[Confirm.AFTER].label
	if #reasons > 0 then
		label = "inconclusive"
	elseif label == "inconclusive" then
		table.insert(reasons, `the interval touches or crosses +{plan.threshold}%`)
	end
	return { label = label, reasons = reasons, controlsPass = controls, arms = arms }
end

function Confirm.readFresh(plan: any, jobs: { Job }, records: { [string]: any }): any?
	if plan.rounds == 0 then
		return nil
	end
	local rows: { any } = { {}, {} }
	local all: { [string]: { any } } = {}
	local trees: { [string]: { any } } = {}
	for _, job in jobs do
		if job.kind == "fresh" then
			local tree = records[job.name].trees[1]
			local described = Confirm.describe(tree)
			rows[job.block][job.arm] = rows[job.block][job.arm] or {}
			rows[job.block][job.arm][job.round :: number] = described
			all[job.arm] = all[job.arm] or {}
			trees[job.arm] = trees[job.arm] or {}
			table.insert(all[job.arm], described)
			table.insert(trees[job.arm], tree)
		end
	end
	local function change(block: number, arm: string, key: string): Interval
		local changes = {}
		for round, base in rows[block][Confirm.BASE] do
			changes[round] = percent(rows[block][arm][round][key] / base[key])
		end
		return Confirm.interval(changes, plan.seed + block)
	end
	local blocks = {}
	local after, copy = {}, {}
	for block = 1, 2 do
		after[block], copy[block] = change(block, Confirm.AFTER, "median"), change(block, Confirm.SAME, "median")
		blocks[block] = {
			after = after[block],
			identical = copy[block],
			enqueue = change(block, Confirm.AFTER, "medianEnqueue"),
			deliver = change(block, Confirm.AFTER, "deliver"),
			workerMedians = {},
		}
		for _, arm in { Confirm.BASE, Confirm.SAME, Confirm.AFTER } do
			blocks[block].workerMedians[arm] = column(rows[block][arm], "median")
		end
	end
	local sides = {}
	for arm, list in all do
		sides[arm] = middle(list)
		sides[arm].choices = choices(trees[arm])
	end
	local label = Confirm.c0(after, copy)
	local reasons = {}
	if plan.rounds < Confirm.MINIMUM.rounds then
		label = "inconclusive"
		table.insert(reasons, `a smoke run: C0's rule needs blocks of {Confirm.MINIMUM.rounds} rounds`)
	end
	return { label = label, reasons = reasons, blocks = blocks, sides = sides }
end

-- Both checks and what they allow together. A paired pass never cancels a fresh loss.
function Confirm.decide(paired: string?, fresh: string?): (string, string)
	if paired == nil and fresh == nil then
		return "invalid", "nothing was measured"
	elseif paired == "regression" then
		return "regression", "Slower by more than the threshold in a shared process. That is active work, not only the state of a fresh heap."
	elseif paired == nil then
		-- NB4: C0 read "clean" on a decoder that the paired study measured 10% slower.
		return "inconclusive", `Fresh processes: {fresh} by C0's rule. Without the paired study that says nothing sure about active work, in either direction.`
	elseif paired == "inconclusive" then
		return "inconclusive", "The paired study does not settle it, so the warning stands."
	elseif fresh == "regression" then
		return "inconclusive", "Below the threshold in a shared process, slower in fresh ones. Trees that share a heap also share its collector state and footprint, so the paired study can hide that cost. Release decision left open."
	elseif fresh == "inconclusive" then
		return "inconclusive", "Below the threshold in a shared process, unsettled in fresh ones. Release decision left open."
	elseif fresh == nil then
		return "below", "Below the threshold in a shared process. Fresh processes were not checked, so this says nothing about a cost that only shows there."
	end
	return "below", "Below the threshold in a shared process and clean in fresh ones."
end

function Confirm.read(plan: any, jobs: { Job }, records: { [string]: any }): any
	Confirm.checkStudy(plan, jobs, records)
	local paired = Confirm.readPaired(plan, jobs, records)
	local fresh = Confirm.readFresh(plan, jobs, records)
	local verdict, meaning = Confirm.decide(if paired then paired.label else nil, if fresh then fresh.label else nil)
	return { verdict = verdict, meaning = meaning, paired = paired, fresh = fresh, workers = #jobs }
end

-- Report -------------------------------------------------------------------------------------

local TITLES = { regression = "Regression above", below = "Below the threshold of", inconclusive = "Inconclusive against" }

local function show(interval: Interval): string
	return string.format("%+.2f%% [%+.2f, %+.2f]", interval.estimate, interval.low, interval.high)
end

local function counts(found: { [string]: number }): string
	local list = {}
	for key, count in found do
		table.insert(list, `{key} ({count})`)
	end
	table.sort(list)
	return table.concat(list, "; ")
end

function Confirm.report(plan: any, result: any): string
	local lines: { string } = {}
	local function add(text: string)
		table.insert(lines, text)
	end
	add("# Native Booleans: second check")
	add("")
	add(`**{string.upper(result.verdict)}.** {result.meaning}`)
	add("")
	add("This is native Lune, not Roblox. It does not replace or overturn a failed throughput gate or C0 block.")
	add("")
	add(`- before \`{string.sub(plan.sources.A0, 1, 12)}\`, after \`{string.sub(plan.sources.B0, 1, 12)}\`{if plan.sources.A0 == plan.sources.B0 then " (the same source)" else ""}`)
	add(`- seed {plan.seed}, {result.workers} workers, {plan.runtime}, affinity {plan.affinity}`)
	local paired = result.paired
	if paired then
		add("")
		add(`## Shared process: {TITLES[paired.label]} {plan.threshold}%`)
		add("")
		for _, reason in paired.reasons do
			add(`- Inconclusive because {reason}.`)
		end
		local drift = paired.arms.B0.total
		if paired.label == "below" and drift.low > 0 then
			add(`- It is still a measured loss of {show(drift)}, smaller than the threshold.`)
		end
		add(`- Controls: {if paired.controlsPass then "passed" else "FAILED"}.`)
		add("")
		add(`Change in mean frame time, median of {plan.blocks} blocks with a 95% interval over blocks ({Confirm.DRAWS} draws). A block is two processes, one per load order, of {plan.pairs} pairs each.`)
		add("")
		add("| Against before | Change | Before loaded first | Before loaded second | Frame, ms | p95, ms |")
		add("| --- | ---: | ---: | ---: | ---: | ---: |")
		for _, arm in Confirm.ARMS do
			local read = paired.arms[arm]
			add(string.format(
				"| %s%s | %s | %s | %s | %.3f → %.3f | %.3f → %.3f |",
				read.name, if read.ordersConflict then " (orders conflict)" else "", show(read.total), show(read.forward), show(read.reversed),
				read.base.total, read.test.total, read.base.p95, read.test.p95
			))
		end
		add("")
		add("| Against before | Enqueue | Flush | Delivery | Delivery, ms |")
		add("| --- | ---: | ---: | ---: | ---: |")
		for _, arm in Confirm.ARMS do
			local read = paired.arms[arm]
			add(string.format("| %s | %s | %s | %s | %.3f → %.3f |", read.name, show(read.enqueue), show(read.flush), show(read.deliver), read.base.deliver, read.test.deliver))
		end
		add("")
		add(`Codec choices of "after": {counts(paired.arms.B0.choices)}.`)
	end
	local fresh = result.fresh
	if fresh then
		add("")
		add(`## Fresh processes, default heap: {fresh.label} by C0's rule`)
		add("")
		for _, reason in fresh.reasons do
			add(`- Inconclusive because {reason}.`)
			add("")
		end
		add(`Change in a worker's median frame, median of {plan.rounds} rounds a block with a 95% interval.`)
		add("")
		add("| Block | After | Identical copy | Enqueue | Delivery, mean |")
		add("| --- | ---: | ---: | ---: | ---: |")
		for i, block in fresh.blocks do
			add(`| {i} | {show(block.after)} | {show(block.identical)} | {show(block.enqueue)} | {show(block.deliver)} |`)
		end
		add("")
		add("| Median worker | Frame, ms | p95, ms | Enqueue, ms | Delivery, ms | Allocated a frame, KB | Frames ending lower | Peak heap, KB |")
		add("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
		for _, arm in { Confirm.BASE, Confirm.SAME, Confirm.AFTER } do
			local side = fresh.sides[arm]
			add(string.format(
				"| %s | %.3f | %.3f | %.3f | %.3f | %s | %.0f%% | %.0f |",
				Confirm.NAMES[arm], side.median, side.p95, side.enqueue, side.deliver,
				string.format("%.0f", side.allocKB), side.drops * 100, side.peakKB
			))
		end
		add("")
		add("A frame that ends with a lower `gcinfo()` hints at the collector. It does not count or time collections.")
	else
		add("")
		add("## Fresh processes: not run")
	end
	return table.concat(lines, "\n") .. "\n"
end

return Confirm
