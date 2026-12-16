--!strict
-- Second look at a native Booleans warning from throughput.luau and compare.luau: does
-- the change slow the work itself by more than 5%, or only show in separate processes?
-- Usage: lune run benchmarks/confirm.luau <before src> <after src> --out <new folder> --seed <number>
--          [--blocks 12] [--warmups 12] [--pairs 40] [--rounds 48]
--        lune run benchmarks/confirm.luau --read <folder>      checks and reads a finished run again
-- Two studies, both native and on the default heap:
--   paired  both trees in one process, taking turns, in both load orders, against an
--           identical copy, the change, and two slowed copies of it. --blocks 0 skips it.
--   fresh   one tree a process, two blocks of --rounds, read by C0's rule. --rounds 0 skips it.
--           Alone it never gets past inconclusive.
-- Both trees are copied into the folder first and run from there, next to every raw
-- result, summary.json and verdict.md. docs/BENCHMARKING.md says how to read them.
-- Exit codes: 0 below the threshold, 1 regression, 2 bad arguments, 3 could not pin,
-- 4 inconclusive, 5 invalid (a failed check: what there is stays in the folder).
-- It never changes what the gate said.

local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local stdio = require("@lune/stdio")

local Booleans = require("./lib/booleans")
local Confirm = require("./lib/confirm")
local Pin = require("./lib/pin")

if process.args[1] == "--worker" then
	print("RESULT\t" .. serde.encode("json", Booleans.run(serde.decode("json", process.args[2]))))
	return
end

local USAGE = "usage: lune run benchmarks/confirm.luau <before src> <after src> --out <new folder> --seed <number> [--blocks 12] [--warmups 12] [--pairs 40] [--rounds 48]\n       lune run benchmarks/confirm.luau --read <folder>"

local function usage(problem: string): never
	stdio.ewrite(`confirm: {problem}\n{USAGE}\n`)
	return process.exit(Confirm.EXIT.usage)
end

local options: { [string]: string } = {}
local roots: { string } = {}
do
	local known = { out = true, seed = true, blocks = true, warmups = true, pairs = true, rounds = true, read = true }
	local i = 1
	while i <= #process.args do
		local arg = process.args[i]
		local name = string.match(arg, "^%-%-(.+)$")
		if name then
			if not known[name] then
				usage(`unknown option {arg}`)
			elseif options[name] then
				usage(`{arg} given twice`)
			elseif process.args[i + 1] == nil then
				usage(`{arg} needs a value`)
			end
			options[name] = process.args[i + 1]
			i += 1
		else
			table.insert(roots, arg)
		end
		i += 1
	end
end

local function slashes(path: string): string
	return (string.gsub(string.gsub(path, "\\", "/"), "/+$", ""))
end

local function absolute(path: string): string
	path = slashes(path)
	if string.match(path, "^/") or string.match(path, "^%a:/") then
		return path
	end
	return `{slashes(process.cwd)}/{path}`
end

local function number(name: string, default: number?, least: number): number
	local given = options[name]
	local value = if given == nil then default else tonumber(given)
	if value == nil or value % 1 ~= 0 or value < least or value > 2 ^ 31 then
		return usage(`--{name} needs a whole number of {least} or more`)
	end
	return value
end

-- The files a worker runs, and the launcher that pins it.
local HARNESS = { "confirm.luau", "throughput.luau", "pinned.ps1", "lib/booleans.luau", "lib/confirm.luau", "lib/pin.luau" }

local function hashes(out: string, plan: any): (any, any)
	local sources, harness = {}, {}
	for label in plan.sources do
		sources[label] = Confirm.hashTree(`{out}/trees/{label}/src`)
	end
	for _, name in HARNESS do
		harness[name] = serde.hash("sha256", fs.readFile(`{out}/harness/benchmarks/{name}`))
	end
	return sources, harness
end

local function checkFiles(out: string, plan: any)
	local sources, harness = hashes(out, plan)
	for label, hash in plan.sources do
		if sources[label] ~= hash then
			error(`trees/{label} changed since the run was planned`, 0)
		end
	end
	for name, hash in plan.harness do
		if harness[name] ~= hash then
			error(`harness/benchmarks/{name} changed since the run was planned`, 0)
		end
	end
end

local function rawHashes(out: string): { [string]: string }
	local found = {}
	for _, entry in fs.readDir(`{out}/raw`) do
		found[entry] = serde.hash("sha256", fs.readFile(`{out}/raw/{entry}`))
	end
	return found
end

-- Every saved worker by name. Anything that is not a whole, successful result raises.
local function readRaw(out: string): { [string]: any }
	local records: { [string]: any } = {}
	for _, entry in fs.readDir(`{out}/raw`) do
		local name = string.match(entry, "^(.+)%.json$")
		if name == nil then
			error(`raw/{entry} is not a result file`, 0)
		end
		local ok, saved = pcall(serde.decode, "json", fs.readFile(`{out}/raw/{entry}`))
		if not ok or type(saved) ~= "table" then
			error(`raw/{entry} cannot be read`, 0)
		end
		if saved.code ~= 0 or saved.result == nil then
			error(`{name}: the worker failed with exit {tostring(saved.code)}`, 0)
		end
		records[name :: string] = saved.result
	end
	return records
end

local function finish(result: any): never
	print(`confirm: {string.upper(result.verdict)} (exit {Confirm.EXIT[result.verdict]})`)
	return process.exit(Confirm.EXIT[result.verdict])
end

-- Reading a finished run ------------------------------------------------------------------

if options.read ~= nil then
	if #roots > 0 or next(options, (next(options))) ~= nil then
		usage("--read takes nothing else")
	end
	local out = absolute(options.read)
	if not fs.isFile(`{out}/plan.json`) then
		usage(`{out} holds no plan.json`)
	end
	local ok, result = pcall(function(): any
		local plan = serde.decode("json", fs.readFile(`{out}/plan.json`))
		checkFiles(out, plan)
		if fs.isFile(`{out}/summary.json`) then
			local summary = serde.decode("json", fs.readFile(`{out}/summary.json`))
			if summary.verdict == "invalid" then
				error(`the run was invalid: {summary.problem}`, 0)
			end
			if summary.plan ~= serde.hash("sha256", fs.readFile(`{out}/plan.json`)) then
				error("plan.json changed since the run", 0)
			end
			if not Confirm.same(summary.raw, rawHashes(out)) then
				error("the files in raw/ changed since the run", 0)
			end
		end
		local read = Confirm.read(plan, plan.jobs, readRaw(out))
		print(Confirm.report(plan, read))
		return read
	end)
	if not ok then
		stdio.ewrite(`confirm: INVALID: {result}\n`)
		process.exit(Confirm.EXIT.invalid)
	end
	finish(result)
end

-- A new run ---------------------------------------------------------------------------------

if #roots ~= 2 then
	usage(`expected two source trees, got {#roots}`)
end
for _, root in roots do
	if not fs.isFile(`{root}/init.luau`) then
		usage(`{root} has no init.luau: give the src folder of a Celer tree`)
	end
end
if options.out == nil or options.seed == nil then
	usage("--out and --seed are required")
end
local out = absolute(options.out)
if fs.isFile(out) or fs.isDir(out) then
	usage(`{out} exists: results are never overwritten`)
end
local seed = number("seed", nil, 0)
local blocks = number("blocks", Confirm.MINIMUM.blocks, 0)
local warmups = number("warmups", Confirm.MINIMUM.warmups, 1)
local pairCount = number("pairs", Confirm.MINIMUM.pairs, 2)
local rounds = number("rounds", Confirm.MINIMUM.rounds, 0)
if rounds % 6 ~= 0 then
	usage("--rounds has to be a multiple of 6, so that every order comes up equally often")
elseif blocks == 0 and rounds == 0 then
	usage("--blocks 0 --rounds 0 leaves nothing to run")
elseif pairCount % 2 ~= 0 then
	usage("--pairs has to be even, so that each tree goes first equally often")
end

if Pin.relaunch("benchmarks/confirm.luau") then
	return
end

local pinned = process.env.CELER_PINNED or ""
if process.os == "windows" and not string.match(pinned, "^0x%x+$") then
	stdio.ewrite(`confirm: INVALID: CELER_PINNED is "{pinned}", so nothing was timed\n`)
	process.exit(Confirm.EXIT.invalid)
end

local plan: any = nil

local function save(name: string, value: any)
	fs.writeFile(`{out}/{name}`, serde.encode("json", value, true) .. "\n")
end

-- Runs one worker and saves all it said before judging any of it.
local function run(name: string, kind: string, labels: { string }): any
	local trees = {}
	for i, label in labels do
		-- Alone, a tree is loaded as `src`, as throughput.luau does.
		trees[i] = { label = label, root = if #labels == 1 then "src" else `{label}/src` }
	end
	local request = serde.encode("json", {
		job = name,
		kind = kind,
		trees = trees,
		throughput = `{out}/harness/benchmarks/throughput.luau`,
		warmups = if kind == "paired" then plan.warmups else plan.freshWarmups,
		samples = if kind == "paired" then plan.pairs else plan.freshFrames,
	})
	local started = os.time()
	local done = process.exec("lune", { "run", `{out}/harness/benchmarks/confirm.luau`, "--worker", request }, {
		cwd = if #labels == 1 then `{out}/trees/{labels[1]}` else `{out}/trees`,
	})
	local encoded = string.match(done.stdout, "RESULT\t([^\r\n]+)")
	local result = if encoded then serde.decode("json", encoded) else nil
	-- The result itself goes to `result`; anything else a worker printed stays readable.
	local said = (string.gsub(done.stdout, "RESULT\t[^\r\n]+[\r\n]*", ""))
	local saved = { name = name, started = started, code = done.code, stdout = said, stderr = done.stderr, result = result }
	local path = if kind == "audit" then `{out}/{name}.json` else `{out}/raw/{name}.json`
	assert(not fs.isFile(path), `{name} has already run`)
	fs.writeFile(path, serde.encode("json", saved) .. "\n")
	return saved
end

local ok, result = pcall(function(): any
	local version = string.match(process.exec("lune", { "--version" }).stdout, "%d+%.%d+%.%d+")
	fs.writeDir(`{out}/raw`)
	fs.writeDir(`{out}/harness/benchmarks/lib`)
	for _, name in HARNESS do
		fs.copy(`benchmarks/{name}`, `{out}/harness/benchmarks/{name}`)
	end
	if fs.isFile("rokit.toml") then
		fs.copy("rokit.toml", `{out}/rokit.toml`)
	end
	local labels = { [Confirm.BASE] = roots[1], [Confirm.SAME] = roots[1], [Confirm.AFTER] = roots[2] }
	if blocks > 0 then
		labels.C1, labels.C2, labels.X0 = roots[2], roots[2], roots[2]
	end
	local sources: { [string]: string } = {}
	for label, root in labels do
		fs.writeDir(`{out}/trees/{label}`)
		fs.copy(root, `{out}/trees/{label}/src`)
		sources[label] = Confirm.hashTree(`{out}/trees/{label}/src`)
		assert(sources[label] == Confirm.hashTree(root), `{root} changed while it was copied`)
	end
	if blocks > 0 then
		local function patch(label: string, change: (string) -> string)
			local path = `{out}/trees/{label}/src/Codecs/Collections.luau`
			fs.writeFile(path, change(fs.readFile(path)))
			sources[label] = Confirm.hashTree(`{out}/trees/{label}/src`)
		end
		for copies, label in Confirm.SLOWER do
			patch(label, function(source)
				return Confirm.slower(source, copies)
			end)
		end
		patch("X0", Confirm.corrupted)
	end

	plan = {
		tool = "benchmarks/confirm.luau",
		started = os.date("!%Y-%m-%dT%H:%M:%SZ"),
		arguments = process.args,
		roots = { before = absolute(roots[1]), after = absolute(roots[2]) },
		seed = seed,
		blocks = blocks,
		warmups = warmups,
		pairs = pairCount,
		rounds = rounds,
		freshWarmups = 15, -- throughput.luau's defaults
		freshFrames = 40,
		threshold = Confirm.THRESHOLD,
		draws = Confirm.DRAWS,
		calls = Booleans.CALLS,
		payload = Booleans.fingerprint(select(2, Booleans.harness("benchmarks/throughput.luau").buildCoreWorkload({}, Booleans.TEST))),
		pinned = pinned,
		affinity = if process.os == "windows" then pinned else `unavailable on {process.os}`,
		runtime = _VERSION,
		lune = version,
		system = `{process.os} {process.arch} {process.env.PROCESSOR_IDENTIFIER or ""}`,
		sources = sources,
		jobs = Confirm.jobs(seed, blocks, rounds),
	}
	local _, harness = hashes(out, plan)
	plan.harness = harness
	save("plan.json", plan)
	print(`confirm: {#plan.jobs} workers, pinned to {plan.affinity}, saving to {out}`)

	if blocks > 0 then
		-- A copy that delivers one wrong value has to be refused before anything is timed.
		local said = run("corrupted-control", "audit", { "X0" })
		if said.code == 0 or not string.find(said.stderr, "value 1 arrived changed", 1, true) then
			error(`the copy that delivers a wrong value was not caught (exit {said.code}):\n{said.stderr}`, 0)
		end
		print("confirm: a copy that delivers a wrong value was caught, in the decoder the slower controls change")
	end

	local records: { [string]: any } = {}
	local began = os.clock()
	for i, job in plan.jobs do
		local saved = run(job.name, job.kind, job.trees)
		if saved.code ~= 0 or saved.result == nil then
			error(`{job.name}: the worker failed with exit {saved.code}:\n{saved.stdout}{saved.stderr}`, 0)
		elseif saved.stdout ~= "" or saved.stderr ~= "" then
			error(`{job.name}: the worker printed something unexpected:\n{saved.stdout}{saved.stderr}`, 0)
		end
		records[job.name] = saved.result
		Confirm.checkRecord(plan, job, saved.result, records[plan.jobs[1].name])
		if plan.jobs[i + 1] == nil or plan.jobs[i + 1].block ~= job.block or plan.jobs[i + 1].kind ~= job.kind then
			checkFiles(out, plan)
			print(string.format("confirm: %s block %d done, %d of %d workers, %.0f s", job.kind, job.block, i, #plan.jobs, os.clock() - began))
		end
	end

	-- From the files, so that what is judged is what was saved.
	local read = Confirm.read(plan, plan.jobs, readRaw(out))
	read.plan = serde.hash("sha256", fs.readFile(`{out}/plan.json`))
	read.raw = rawHashes(out)
	read.seconds = os.clock() - began
	save("summary.json", read)
	local report = Confirm.report(plan, read)
	fs.writeFile(`{out}/verdict.md`, report)
	print("\n" .. report)
	return read
end)
if not ok then
	stdio.ewrite(`confirm: INVALID: {result}\n`)
	if fs.isDir(out) then
		save("summary.json", { verdict = "invalid", problem = tostring(result) })
		fs.writeFile(`{out}/verdict.md`, `# Native Booleans: second check\n\n**INVALID.** No conclusion can be drawn.\n\n\`\`\`\n{result}\n\`\`\`\n`)
	end
	process.exit(Confirm.EXIT.invalid)
end
finish(result)
