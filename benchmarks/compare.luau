--!strict
-- Compares two benchmark result CSV files and flags median_ms shifts exceeding a percentage threshold.
-- Usage: lune run benchmarks/compare.luau <base.csv> <curr.csv> [--threshold 5] [--check-stability] [--fail-on-regression]
-- --fail-on-regression fails on a slower workload or one missing from curr.
-- --check-stability fails on any shift past the threshold or differing workload sets.
-- Exit codes: 0 passed, 1 a requested check failed, 2 bad arguments or CSV.

local fs = require("@lune/fs")
local process = require("@lune/process")
local stdio = require("@lune/stdio")

type CsvRow = {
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

local USAGE =
	"Usage: lune run benchmarks/compare.luau <base.csv> <curr.csv> [--threshold 5] [--check-stability] [--fail-on-regression]"

-- The columns benchmarks/throughput.luau writes.
local COLUMNS = {
	"suite",
	"mode",
	"test",
	"frames",
	"median_ms",
	"p10_ms",
	"p90_ms",
	"encode_ms",
	"decode_ms",
	"fps",
	"bytes_per_msg",
	"alloc_kb_per_frame",
}
local HEADER = table.concat(COLUMNS, ",")

local function fail(message: string): never
	stdio.ewrite(`compare: {message}\n`)
	return process.exit(2)
end

local function isFinite(n: number): boolean
	return n == n and math.abs(n) ~= math.huge
end

local function parseCsv(path: string): ({ string }, { [string]: CsvRow })
	if not fs.isFile(path) then
		fail(`file not found: {path}`)
	end
	-- Spreadsheet editors may add a byte order mark and CRLF endings.
	local content = string.gsub(fs.readFile(path), "^\239\187\191", "")
	local lines = string.split(content, "\n")
	for i, line in lines do
		lines[i] = (string.gsub(line, "\r$", ""))
	end
	if lines[#lines] == "" then
		table.remove(lines)
	end
	if #lines == 0 then
		fail(`{path}: file is empty`)
	end
	if lines[1] ~= HEADER then
		fail(`{path}:1: expected the header "{HEADER}"`)
	end
	if #lines == 1 then
		fail(`{path}: no result rows`)
	end

	local order: { string } = {}
	local map: { [string]: CsvRow } = {}
	for number = 2, #lines do
		local where = `{path}:{number}`
		local cols = string.split(lines[number], ",")
		if lines[number] == "" then
			fail(`{where}: empty row`)
		end
		if #cols ~= #COLUMNS then
			fail(`{where}: expected {#COLUMNS} columns, found {#cols}`)
		end
		for i = 1, 3 do
			if not string.match(cols[i], "%S") then
				fail(`{where}: {COLUMNS[i]} is empty`)
			end
		end
		local row: { [string]: any } = { suite = cols[1], mode = cols[2], test = cols[3] }
		for i = 4, #COLUMNS do
			local name = COLUMNS[i]
			local value = tonumber(cols[i])
			if value == nil or not isFinite(value) then
				fail(`{where}: {name} is not a finite number: "{cols[i]}"`)
			end
			-- Allocation is a heap delta and may dip below zero; the rest cannot.
			if value < 0 and name ~= "alloc_kb_per_frame" then
				fail(`{where}: {name} is negative: {cols[i]}`)
			end
			row[name] = value
		end
		local key = `{cols[1]}\t{cols[2]}\t{cols[3]}`
		if map[key] then
			fail(`{where}: duplicate workload {cols[1]} / {cols[2]} / {cols[3]}`)
		end
		order[#order + 1] = key
		map[key] = row :: any
	end
	return order, map
end

local function pctChange(baseVal: number, currVal: number): number
	if baseVal == 0 then
		return if currVal == 0 then 0 else 100
	end
	return ((currVal - baseVal) / baseVal) * 100
end

local paths: { string } = {}
local threshold = 5
local checkStability = false
local failOnRegression = false

do
	local seen: { [string]: boolean } = {}
	local i = 1
	while i <= #process.args do
		local arg = process.args[i]
		if string.sub(arg, 1, 1) == "-" then
			if seen[arg] then
				fail(`{arg} given twice\n{USAGE}`)
			end
			seen[arg] = true
		end
		if arg == "--threshold" then
			i += 1
			local given = process.args[i]
			local value = if given then tonumber(given) else nil
			if value == nil or not isFinite(value) or value < 0 then
				fail(`--threshold needs a number of 0 or more, got {given or "nothing"}\n{USAGE}`)
			end
			threshold = value
		elseif arg == "--check-stability" then
			checkStability = true
		elseif arg == "--fail-on-regression" then
			failOnRegression = true
		elseif string.sub(arg, 1, 1) == "-" then
			fail(`unknown option {arg}\n{USAGE}`)
		else
			table.insert(paths, arg)
		end
		i += 1
	end
end

if #paths ~= 2 then
	fail(`expected 2 CSV files, got {#paths}\n{USAGE}`)
end
local basePath, currPath = paths[1], paths[2]

local baseOrder, baseMap = parseCsv(basePath)
local currOrder, currMap = parseCsv(currPath)

print(string.format("\n=== Comparing %s vs %s (threshold: %.1f%%) ===", basePath, currPath, threshold))
print(string.format(
	"%-7s | %-11s | %-20s | %8s | %8s | %8s | %8s | %8s | %9s | %s",
	"Suite",
	"Mode",
	"Test",
	"Base(ms)",
	"Curr(ms)",
	"Med%",
	"Enc%",
	"Dec%",
	"Alloc(d)",
	"Status"
))
print(string.rep("-", 112))

local flaggedAny = 0
local regressedAny = 0
local missing = 0
local added = 0

for _, key in baseOrder do
	local b = baseMap[key]
	local c = currMap[key]
	if c == nil then
		print(string.format("%-7s | %-11s | %-20s | %s", b.suite, b.mode, b.test, "MISSING IN CURR"))
		missing += 1
		continue
	end

	local medPct = pctChange(b.median_ms, c.median_ms)
	local encPct = pctChange(b.encode_ms, c.encode_ms)
	local decPct = pctChange(b.decode_ms, c.decode_ms)
	local allocDiff = c.alloc_kb_per_frame - b.alloc_kb_per_frame

	local status = "OK"
	if medPct > threshold then
		status = string.format("SLOWER (>%.1f%%)", threshold)
		flaggedAny += 1
		regressedAny += 1
	elseif medPct < -threshold then
		status = string.format("FASTER (>%.1f%%)", threshold)
		flaggedAny += 1
	end

	print(string.format(
		"%-7s | %-11s | %-20s | %8.3f | %8.3f | %+7.2f%% | %+7.2f%% | %+7.2f%% | %+8.1f | %s",
		b.suite,
		b.mode,
		b.test,
		b.median_ms,
		c.median_ms,
		medPct,
		encPct,
		decPct,
		allocDiff,
		status
	))
end

for _, key in currOrder do
	if baseMap[key] == nil then
		local c = currMap[key]
		print(string.format("%-7s | %-11s | %-20s | %s", c.suite, c.mode, c.test, "ADDED IN CURR"))
		added += 1
	end
end

print(`\nTotal flagged (>{threshold}%): {flaggedAny} (slower: {regressedAny})`)
print(`Workloads missing from curr: {missing}, added in curr: {added}`)

local failed = false
if checkStability and (flaggedAny > 0 or missing > 0 or added > 0) then
	print("FAIL: stability check found differences exceeding threshold or differing workload sets")
	failed = true
end
if failOnRegression and (regressedAny > 0 or missing > 0) then
	print("FAIL: regression check found slower or missing tests")
	failed = true
end
if failed then
	process.exit(1)
end
