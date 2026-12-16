--!strict
-- Compares what two Celer source trees cost at startup (see lib/startup.luau),
-- loading a new copy of each in turn. Modules are compiled beforehand, so this
-- is the time they take to run.
-- Usage: lune run benchmarks/startup.luau <before src> <after src> [--pairs 41] [--mode interpreted|native] [--out raw.csv]

local fs = require("@lune/fs")
local process = require("@lune/process")

local Cases = require("./lib/cases")
local Load = require("./lib/load")
local Paired = require("./lib/paired")
local Pin = require("./lib/pin")
local Startup = require("./lib/startup")

local options: { [string]: string } = { pairs = "41", mode = "all" }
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
assert(#trees == 2, "usage: lune run benchmarks/startup.luau <before src> <after src> [options]")

if Pin.relaunch("benchmarks/startup.luau") then
	return
end

local env = {
	Vector3 = Load.Vector3,
	player = function(i: number): any
		return { Name = "Player" .. i }
	end,
}
local p = Paired.percentile
local raw = { "mode,workload,phase,pair,before_ms,after_ms" }
for _, mode in if options.mode == "all" then { "interpreted", "native" } else { options.mode } do
	local makers = { Load.tree(trees[1], mode == "native"), Load.tree(trees[2], mode == "native") }
	for _, workload in { "scalars", "all families" } do
		local events = Startup.events(workload, env)
		local samples: { [string]: { { number } } } = { total = {}, ["longest step"] = {} }
		for i = 0, tonumber(options.pairs) :: number do
			local results: { [number]: { [string]: number } } = {}
			for turn = 1, 2 do
				local which = if i % 2 == 0 then turn else 3 - turn
				results[which] = Startup.run(function(): any
					local load = makers[which]()
					return { Protocol = load("Protocol"), Schema = load("Schema"), Config = load("Config") }
				end, Cases.makePair, env, events)
			end
			for _, times in results do
				local total, longest = 0, 0
				for _, seconds in times do
					total += seconds
					longest = math.max(longest, seconds)
				end
				times.total, times["longest step"] = total, longest
			end
			if i > 0 then
				for phase, seconds in results[1] do
					samples[phase] = samples[phase] or {}
					samples[phase][i] = { seconds * 1000, results[2][phase] * 1000 }
					table.insert(raw, `{mode},{workload},{phase},{i},{seconds * 1000},{results[2][phase] * 1000}`)
				end
			end
		end
		print(`\n{mode}, {workload}: {trees[1]} -> {trees[2]}, milliseconds, median [p10-p90] of {options.pairs} pairs`)
		local phases = table.clone(Startup.PHASES)
		table.insert(phases, "longest step")
		table.insert(phases, "total")
		for _, phase in phases do
			local before, after = {}, {}
			for i, pair in samples[phase] do
				before[i], after[i] = pair[1], pair[2]
			end
			print(string.format(
				"  %-15s %8.3f [%.3f-%.3f] -> %8.3f [%.3f-%.3f]",
				phase,
				p(before, 0.5), p(before, 0.1), p(before, 0.9),
				p(after, 0.5), p(after, 0.1), p(after, 0.9)
			))
		end
	end
end
if options.out ~= nil then
	fs.writeFile(options.out, table.concat(raw, "\n") .. "\n")
	print(`\nWrote {#raw - 1} raw pairs to {options.out}`)
end
