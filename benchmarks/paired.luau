--!strict
-- Compares two Celer source trees on the workloads in lib/cases.luau, each
-- workload and mode in its own process, and prints the median and p10-p90 of
-- paired samples for each phase.
-- Usage: lune run benchmarks/paired.luau <before src> <after src> [--group broadcast|send|typed|receive] [--match text] [--mode interpreted|native] [--pairs 21] [--warmups 7] [--out raw.csv] [--fault first|last|throw]
-- --fault changes only the value each check frame expects to receive, to prove that a wrong value fails the run.
-- Pass the same tree twice for an A/A run, which shows the noise.

local fs = require("@lune/fs")
local process = require("@lune/process")
local roblox = require("@lune/roblox")

local Load = require("./lib/load")
local Paired = require("./lib/paired")
local Pin = require("./lib/pin")
local Cases = require("./lib/cases")

local cases = Cases.list

local options: { [string]: string } = { pairs = "21", warmups = "7", mode = "all", group = "", match = "", fault = "" }
local trees: { string } = {}
do
	local i = 1
	while i <= #process.args do
		local arg = process.args[i]
		if string.sub(arg, 1, 2) == "--" then
			options[string.sub(arg, 3)] = assert(process.args[i + 1], `{arg} needs a value`)
			i += 1
		else
			table.insert(trees, arg)
		end
		i += 1
	end
end
assert(#trees == 2, "usage: lune run benchmarks/paired.luau <before src> <after src> [options]")

if options.worker ~= nil then
	local case = cases[tonumber(options.worker) :: number]
	local env = {
		fault = if options.fault ~= "" then options.fault else nil,
		Vector3 = Load.Vector3,
		part = function(): any
			return roblox.Instance.new("Part")
		end,
		player = function(i: number): any
			return { Name = "Player" .. i }
		end,
	}
	local celers = {}
	for which, root in trees do
		local load = Load.tree(root, options.mode == "native")()
		celers[which] = { Protocol = load("Protocol"), Schema = load("Schema"), Config = load("Config") }
	end
	local phases = Paired.run(case.make, env, celers, tonumber(options.pairs) :: number, tonumber(options.warmups) :: number)
	for phase, samples in phases do
		for _, pair in samples do
			print(string.format("SAMPLE\t%s\t%.6f\t%.6f", phase, pair[1], pair[2]))
		end
	end
	return
end

if Pin.relaunch("benchmarks/paired.luau") then
	return
end

local raw = { "mode,group,case,phase,pair,before_ms,after_ms" }
local PHASES = { "enqueue", "flush", "deliver", "receive" }
for _, mode in if options.mode == "all" then { "interpreted", "native" } else { options.mode } do
	print(`\n{mode}: {trees[1]} -> {trees[2]}, milliseconds a frame, median [p10-p90] of {options.pairs} pairs`)
	for index, case in cases do
		if
			(options.group ~= "" and case.group ~= options.group)
			or string.find(case.name, options.match, 1, true) == nil
		then
			continue
		end
		local args = {
			"run", "benchmarks/paired.luau", trees[1], trees[2],
			"--worker", tostring(index), "--mode", mode, "--pairs", options.pairs, "--warmups", options.warmups,
		}
		if options.fault ~= "" then
			table.insert(args, "--fault")
			table.insert(args, options.fault)
		end
		local result = process.exec("lune", args)
		assert(result.ok, `{mode} {case.group}: {case.name}:\n{result.stderr}`)
		local phases: { [string]: { { number } } } = {}
		for phase, before, after in string.gmatch(result.stdout, "SAMPLE\t(%w+)\t([%d%.]+)\t([%d%.]+)") do
			phases[phase] = phases[phase] or {}
			table.insert(phases[phase], { tonumber(before) :: number, tonumber(after) :: number })
		end
		local alloc = phases.allocKB[1]
		print(string.format("%s: %s (%.0f -> %.0f KB a frame)", case.group, case.name, alloc[1], alloc[2]))
		for _, phase in PHASES do
			local samples = phases[phase]
			if samples == nil then
				continue
			end
			local before, after, ratios = {}, {}, {}
			for i, pair in samples do
				before[i], after[i], ratios[i] = pair[1], pair[2], pair[2] / pair[1]
				table.insert(raw, `{mode},{case.group},"{case.name}",{phase},{i},{pair[1]},{pair[2]}`)
			end
			local p = Paired.percentile
			print(string.format(
				"  %-8s %8.4f [%.4f-%.4f] -> %8.4f [%.4f-%.4f]  %+6.1f%% [%+.1f..%+.1f]",
				phase,
				p(before, 0.5), p(before, 0.1), p(before, 0.9),
				p(after, 0.5), p(after, 0.1), p(after, 0.9),
				(Paired.change(samples) - 1) * 100, (p(ratios, 0.1) - 1) * 100, (p(ratios, 0.9) - 1) * 100
			))
		end
	end
end
if options.out ~= nil then
	fs.writeFile(options.out, table.concat(raw, "\n") .. "\n")
	print(`\nWrote {#raw - 1} raw pairs to {options.out}`)
end
