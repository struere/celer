--!strict
-- The release gate, run the same way locally and in CI:
--   lune run tools/verify.luau            (from the repository root)
-- Tooling specs, source specs and type checks, then Darklua, both Argon models
-- (checked module by module) and every spec again against the minified source.
-- Every spec runs twice, interpreted and as native code.
-- Removes build/Celer.rbxm and build/Celer-source.rbxm first and writes them
-- again only when all of it passes. Each run gets its own staging folder under
-- build/release/.
-- Needs Lune, Darklua, Argon and luau-lsp as pinned in rokit.toml.

local fs = require("@lune/fs")
local process = require("@lune/process")
local task = require("@lune/task")

local Release = require("./lib/release")
local Toolchain = require("./lib/toolchain")

local PROJECT = "default.project.json"
local MODELS = { "Celer-source.rbxm", "Celer.rbxm" }

local PARALLEL = 6

-- Start the longest specs first so their final cases overlap the short specs.
local SPEC_PRIORITY = {
	["tests/Spec/queue_lifecycle.spec.luau"] = 1,
	["tests/Spec/interactions.spec.luau"] = 2,
	["tests/Spec/v030_hotpath.spec.luau"] = 3,
	["tools/tests/confirm.spec.luau"] = 1,
	["tools/tests/schema_check.spec.luau"] = 2,
}

-- These have time limits, so they run one at a time once the pool is empty.
local TIMED_SPECS = {
	["tests/Spec/v022_hardening.spec.luau"] = true,
	["tools/tests/native_codecs.spec.luau"] = true,
	["tools/tests/native_loader.spec.luau"] = true,
}

local function step(title: string)
	print(`\n== {title}`)
end

-- Runs each command in its own process from `cwd`, `parallel` at a time, then reports
-- them in order with every failure.
local function runAll(jobs: { { string } }, cwd: string?, parallel: number)
	assert(#jobs > 0, "no specs found")
	local results: { [number]: Toolchain.Result } = {}
	local started, running, finished = 0, 0, 0
	while finished < #jobs do
		while running < parallel and started < #jobs do
			started += 1
			running += 1
			local index = started
			task.spawn(function()
				local ok, result = pcall(Toolchain.run, "lune", jobs[index], cwd)
				results[index] = if ok
					then result
					else { ok = false, code = -1, stdout = "", stderr = tostring(result) }
				running -= 1
				finished += 1
			end)
		end
		task.wait(0.02)
	end

	local failed = 0
	for index, job in jobs do
		local result, label = results[index], table.concat(job, " ", 2)
		if result.ok then
			print(`ok   {label}`)
		else
			failed += 1
			print(`FAIL {label} (exit {result.code})\n{result.stdout}{result.stderr}`)
		end
	end
	assert(failed == 0, `{failed} of {#jobs} spec run(s) failed`)
end

-- Tooling specs run once; library specs, under tests/, run interpreted and as
-- native code.
local function runSpecs(specs: { string }, cwd: string?)
	table.sort(specs, function(a, b)
		local first, second = SPEC_PRIORITY[a] or math.huge, SPEC_PRIORITY[b] or math.huge
		return if first == second then a < b else first < second
	end)
	local pooled, timed = {}, {}
	for _, spec in specs do
		local jobs = if TIMED_SPECS[spec] then timed else pooled
		table.insert(jobs, { "run", spec })
		if string.sub(spec, 1, 6) == "tests/" then
			table.insert(jobs, { "run", spec, "--native" })
		end
	end
	runAll(pooled, cwd, PARALLEL)
	runAll(timed, cwd, 1)
end

local function buildModel(project: string, source: string, output: string)
	Toolchain.check("argon", { "build", project, "-o", output })
	assert(fs.isFile(output), `argon wrote no {output}`)
	local failures = Release.compareModel(output, Release.expectedTree(source, "Celer"))
	assert(#failures == 0, `{output} does not match {source}:\n  {table.concat(failures, "\n  ")}`)
	print(`ok   {output} matches {source}`)
end

local function main()
	assert(#process.args == 0, "usage: lune run tools/verify.luau")
	assert(fs.isFile("rokit.toml") and fs.isDir("src"), "run from the repository root")

	-- A failed run must not leave an earlier run's models looking current.
	for _, model in MODELS do
		if fs.isFile(`build/{model}`) then
			fs.removeFile(`build/{model}`)
		end
	end

	local STAGE = Toolchain.scratch("build/release")
	print(`Staging in {STAGE}`)

	step("toolchain")
	for _, tool in { "lune", "darklua", "argon" } do
		print(`{tool} {Toolchain.requireVersion(tool)}`)
	end

	-- One pool, so the long tooling specs overlap the source specs.
	step("tooling and source specs")
	local specs = Release.specs("tools/tests")
	local library = Release.specs("tests")
	table.move(library, 1, #library, #specs + 1, specs)
	runSpecs(specs)

	step("type check")
	local typecheck = Toolchain.run("lune", { "run", "tools/typecheck.luau" })
	print(typecheck.stdout .. typecheck.stderr)
	assert(typecheck.ok, "type check failed")

	step("minify")
	Toolchain.check("darklua", { "process", "src", `{STAGE}/src`, "-c", ".darklua.json5" })
	local sources, minified = Release.files("src"), Release.files(`{STAGE}/src`)
	assert(
		table.concat(sources, "\n") == table.concat(minified, "\n"),
		`darklua output does not hold the same files as src/:\n{table.concat(minified, "\n")}`
	)
	print(`ok   {#minified} files`)

	step("models")
	fs.copy(PROJECT, `{STAGE}/{PROJECT}`)
	buildModel(PROJECT, "src", `{STAGE}/Celer-source.rbxm`)
	buildModel(`{STAGE}/{PROJECT}`, `{STAGE}/src`, `{STAGE}/Celer.rbxm`)

	step("minified specs")
	-- The stage holds only the minified src/ and a copy of tests/, so a spec run
	-- from it cannot reach the original source.
	fs.copy("tests", `{STAGE}/tests`)
	local staged = {}
	for _, spec in Release.specs(`{STAGE}/tests`) do
		table.insert(staged, string.sub(spec, #STAGE + 2))
	end
	runSpecs(staged, STAGE)

	for _, model in MODELS do
		fs.move(`{STAGE}/{model}`, `build/{model}`, true)
	end
	fs.removeDir(STAGE)
	print("\nrelease verification passed: build/Celer.rbxm, build/Celer-source.rbxm")
end

local ran, problem = pcall(main)
if not ran then
	print(`\nrelease verification FAILED: {problem}`)
	process.exit(1)
end
