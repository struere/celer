-- Run from the repository root: lune run tools/tests/compare.spec.luau
local fs = require("@lune/fs")
local process = require("@lune/process")

local Toolchain = require("../lib/toolchain")
local DIR = Toolchain.scratch("build/tool-tests/compare")

local HEADER = "suite,mode,test,frames,median_ms,p10_ms,p90_ms,encode_ms,decode_ms,fps,bytes_per_msg,alloc_kb_per_frame"

local function row(test: string, median: string): string
	return `core,native,{test},10,{median},1,2,1,1,100,10,-0.5`
end

local count = 0
local function csv(content: string): string
	count += 1
	local path = `{DIR}/{count}.csv`
	fs.writeFile(path, content)
	return path
end

local function results(...: string): string
	return csv(table.concat({ HEADER, ... }, "\n") .. "\n")
end

local function compare(...: string): (number, string)
	local result = process.exec("lune", { "run", "benchmarks/compare.luau", ... })
	return result.code, result.stdout .. result.stderr
end

local function expect(code: number, text: string?, ...: string)
	local got, output = compare(...)
	assert(got == code, `expected exit {code}, got {got} for {table.concat({ ... }, " ")}\n{output}`)
	if text then
		assert(string.find(output, text, 1, true), `expected "{text}" in:\n{output}`)
	end
end

local gates = { "--check-stability", "--fail-on-regression" }
local base = results(row("A", "1"), row("Entities (AoS)", "2"))

-- Legitimate data: the committed baseline, CRLF with a byte order mark, no final newline.
local committed = "benchmarks/results/baseline.csv"
expect(0, nil, committed, committed, table.unpack(gates))
expect(0, nil, base, csv(`\239\187\191{HEADER}\r\n{row("A", "1")}\r\n{row("Entities (AoS)", "2")}`), table.unpack(gates))

-- Thresholds.
local slower = results(row("A", "1.2"), row("Entities (AoS)", "2"))
local faster = results(row("A", "0.5"), row("Entities (AoS)", "2"))
expect(0, "SLOWER", base, slower)
expect(1, "SLOWER", base, slower, "--fail-on-regression")
expect(0, nil, base, slower, "--fail-on-regression", "--threshold", "25")
expect(0, "FASTER", base, faster, "--fail-on-regression")
expect(1, nil, base, faster, "--check-stability")

-- Missing and added workloads are reported, and gate where asked.
local dropped = results(row("A", "1"))
local extra = results(row("A", "1"), row("Entities (AoS)", "2"), row("New", "1"))
expect(0, "MISSING IN CURR", base, dropped)
expect(1, "MISSING IN CURR", base, dropped, "--fail-on-regression")
expect(1, "MISSING IN CURR", base, dropped, "--check-stability")
expect(0, "ADDED IN CURR", base, extra, "--fail-on-regression")
expect(1, "ADDED IN CURR", base, extra, "--check-stability")

-- Bad data is refused in either position.
local good = row("A", "1")
local broken = {
	{ "", "file is empty" },
	{ HEADER .. "\n", "no result rows" },
	{ good .. "\n", "expected the header" },
	{ `{HEADER},extra\n{good},1\n`, "expected the header" },
	{ `{HEADER}\n{good}\n\n{row("B", "1")}\n`, "empty row" },
	{ `{HEADER}\n{good}\n\n`, "empty row" },
	{ `{HEADER}\ncore,native,A,10\n`, "expected 12 columns" },
	{ `{HEADER}\n{good},1\n`, "expected 12 columns" },
	{ `{HEADER}\ncore,,A,10,1,1,2,1,1,100,10,0\n`, "mode is empty" },
	{ `{HEADER}\n{row("A", "")}\n`, "not a finite number" },
	{ `{HEADER}\n{row("A", "fast")}\n`, "not a finite number" },
	{ `{HEADER}\n{row("A", "nan")}\n`, "not a finite number" },
	{ `{HEADER}\n{row("A", "inf")}\n`, "not a finite number" },
	{ `{HEADER}\n{row("A", "1e999")}\n`, "not a finite number" },
	{ `{HEADER}\n{row("A", "-1")}\n`, "is negative" },
	{ `{HEADER}\n{good}\n{row("A", "2")}\n`, "duplicate workload" },
}
for _, case in broken do
	local path = csv(case[1])
	expect(2, case[2], path, base)
	expect(2, case[2], base, path)
end

-- Bad command lines.
expect(2, "expected 2 CSV files")
expect(2, "expected 2 CSV files", base)
expect(2, "expected 2 CSV files", base, base, base)
expect(2, "file not found", base, `{DIR}/absent.csv`)
expect(2, "unknown option", base, base, "--fail-on-regresion")
expect(2, "unknown option", base, base, "-t")
expect(2, "given twice", base, base, "--check-stability", "--check-stability")
expect(2, "--threshold needs", base, base, "--threshold")
expect(2, "--threshold needs", base, base, "--threshold", "five")
expect(2, "--threshold needs", base, base, "--threshold", "nan")
expect(2, "--threshold needs", base, base, "--threshold", "-1")

fs.removeDir(DIR)
print("compare spec passed")
