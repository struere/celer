--!strict
-- Times the same workload through two Celer source trees, alternating which one
-- goes first, and checks that both send and deliver the same thing. Portable:
-- benchmarks/paired.luau runs it under Lune, tools/studio/paired.py in Studio.
--
-- A workload (see cases.luau) is `make(celer, env)`, which returns
--	run(): { [phase]: seconds }   one timed frame
--	check(): string               one untimed frame: raises if a value arrives
--	                              wrong, returns a fingerprint of what was sent

local Paired = {}

export type Sample = { [string]: number }

-- `celers` holds the two trees' modules, `pairs` the number of measured pairs.
-- Returns, per phase, the raw milliseconds of each pair: { { before, after } }.
function Paired.run(
	make: (any, any) -> any,
	env: any,
	celers: { any },
	pairCount: number,
	warmups: number
): { [string]: { { number } } }
	local sides = { make(celers[1], env), make(celers[2], env) }
	local function check(when: string)
		local before, after = sides[1].check(), sides[2].check()
		assert(before == after, `the two trees sent different packets {when}`)
	end
	check("before timing")

	local phases: { [string]: { { number } } } = {}
	-- A sample repeats the frame until it lasts about this long.
	local reps = 1
	local t0 = os.clock()
	sides[1].run()
	sides[2].run()
	reps = math.clamp(math.ceil(0.002 / math.max((os.clock() - t0) / 2, 1e-6)), 1, 200)

	local function sample(side: any): Sample
		local total: Sample = {}
		for _ = 1, reps do
			for phase, seconds in side.run() do
				total[phase] = (total[phase] or 0) + seconds
			end
		end
		return total
	end

	for i = 1, warmups + pairCount do
		local a: Sample, b: Sample
		if i % 2 == 0 then
			a = sample(sides[1])
			b = sample(sides[2])
		else
			b = sample(sides[2])
			a = sample(sides[1])
		end
		if i > warmups then
			for phase, seconds in a do
				local list = phases[phase]
				if list == nil then
					list = {}
					phases[phase] = list
				end
				table.insert(list, { seconds / reps * 1000, b[phase] / reps * 1000 })
			end
		end
	end
	check("after timing")

	-- Memory allocated by one frame: the 75th percentile of frames in which the
	-- collector did not run.
	local allocated = {}
	for which, side in sides do
		local deltas = {}
		for _ = 1, 15 do
			local start = gcinfo()
			side.run()
			local delta = gcinfo() - start
			if delta >= 0 then
				table.insert(deltas, delta)
			end
		end
		table.sort(deltas)
		allocated[which] = deltas[math.max(1, math.ceil(#deltas * 0.75))] or 0
	end
	phases.allocKB = { allocated }
	return phases
end

function Paired.percentile(values: { number }, p: number): number
	local sorted = table.clone(values)
	table.sort(sorted)
	return sorted[math.clamp(math.ceil(#sorted * p), 1, #sorted)]
end

-- The change from before to after, as a ratio. The trees take turns to go first
-- and going second can cost more, so each order has its own median; with an odd
-- number of pairs one median over both would fall in whichever order has one
-- more.
function Paired.change(pairs: { { number } }): number
	local byOrder: { { number } } = { {}, {} }
	for i, pair in pairs do
		if pair[1] > 0 and pair[2] > 0 then
			table.insert(byOrder[i % 2 + 1], pair[2] / pair[1])
		end
	end
	local logs, orders = 0, 0
	for _, ratios in byOrder do
		if #ratios > 0 then
			logs += math.log(Paired.percentile(ratios, 0.5))
			orders += 1
		end
	end
	return math.exp(logs / math.max(orders, 1))
end

return Paired
