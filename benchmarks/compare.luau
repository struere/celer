--!strict
-- Compares two benchmark result CSV files and flags median_ms shifts exceeding a percentage threshold.
-- Usage: lune run benchmarks/compare.luau <base.csv> <curr.csv> [--threshold 5] [--check-stability] [--fail-on-regression]

local fs = require("@lune/fs")
local process = require("@lune/process")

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

local function parseCsv(path: string): ({ string }, { [string]: CsvRow })
	if not fs.isFile(path) then
		error(`File not found: {path}`)
	end
	local content = fs.readFile(path)
	local order: { string } = {}
	local map: { [string]: CsvRow } = {}
	local first = true
	for line in string.gmatch(content, "[^\r\n]+") do
		if first then
			first = false
			continue
		end
		local cols = string.split(line, ",")
		if #cols < 12 then
			continue
		end
		local row: CsvRow = {
			suite = cols[1],
			mode = cols[2],
			test = cols[3],
			frames = tonumber(cols[4]) :: number,
			median_ms = tonumber(cols[5]) :: number,
			p10_ms = tonumber(cols[6]) :: number,
			p90_ms = tonumber(cols[7]) :: number,
			encode_ms = tonumber(cols[8]) :: number,
			decode_ms = tonumber(cols[9]) :: number,
			fps = tonumber(cols[10]) :: number,
			bytes_per_msg = tonumber(cols[11]) :: number,
			alloc_kb_per_frame = tonumber(cols[12]) :: number,
		}
		local key = `{row.suite}\t{row.mode}\t{row.test}`
		order[#order + 1] = key
		map[key] = row
	end
	return order, map
end

local function pctChange(baseVal: number, currVal: number): number
	if baseVal == 0 then
		return if currVal == 0 then 0 else 100
	end
	return ((currVal - baseVal) / baseVal) * 100
end

local basePath: string? = nil
local currPath: string? = nil
local threshold = 5
local checkStability = false
local failOnRegression = false

do
	local i = 1
	while i <= #process.args do
		local arg = process.args[i]
		if arg == "--threshold" then
			i += 1
			threshold = tonumber(process.args[i]) or threshold
		elseif arg == "--check-stability" then
			checkStability = true
		elseif arg == "--fail-on-regression" then
			failOnRegression = true
		elseif string.sub(arg, 1, 2) ~= "--" then
			if basePath == nil then
				basePath = arg
			elseif currPath == nil then
				currPath = arg
			end
		end
		i += 1
	end
end

if basePath == nil or currPath == nil then
	print("Usage: lune run benchmarks/compare.luau <base.csv> <curr.csv> [--threshold 5] [--check-stability] [--fail-on-regression]")
	process.exit(1)
end

local baseOrder, baseMap = parseCsv(basePath :: string)
local _, currMap = parseCsv(currPath :: string)

print(string.format("\n=== Comparing %s vs %s (threshold: %.1f%%) ===", basePath :: string, currPath :: string, threshold))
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

for _, key in baseOrder do
	local b = baseMap[key]
	local c = currMap[key]
	if c == nil then
		print(string.format("%-7s | %-11s | %-20s | %s", b.suite, b.mode, b.test, "MISSING IN CURR"))
		flaggedAny += 1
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

print(`\nTotal flagged (>{threshold}%): {flaggedAny} (slower: {regressedAny})`)

if checkStability and flaggedAny > 0 then
	print("FAIL: stability check found differences exceeding threshold")
	process.exit(1)
end
if failOnRegression and regressedAny > 0 then
	print("FAIL: regression check found slower tests exceeding threshold")
	process.exit(1)
end
