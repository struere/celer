-- One sample of paired.py's `fresh`: a new server VM that loads only the tree
-- named by the `Only` attribute and times typed workloads with simulated
-- networking, so nothing the other tree did can affect them.
local rs = game:GetService("ReplicatedStorage")
local name = rs.Bench:GetAttribute("Only")
if name == nil then
	return
end
task.wait(3)
local Cases, Paired = require(rs.Bench.Cases), require(rs.Bench.Paired)
local tree = rs[name]
local celer = { Protocol = require(tree.Protocol), Schema = require(tree.Schema), Config = require(tree.Config) }
local env = {
	Vector3 = Vector3,
	part = function()
		return Instance.new("Part")
	end,
	player = function(i)
		return { Name = "Player" .. i }
	end,
}
local ms = {}
for _, case in Cases.list do
	if case.group == "typed" then
		local side = case.make(celer, env)
		-- A wrong value must stop the sample, not just a log line (see Cases).
		local ok, err = pcall(side.check)
		if not ok then
			error(`CELER_FRESH_FAILED {name}: {case.name}: {err}`, 0)
		end
		local frames, delivers = {}, {}
		for i = 1, 60 do
			local phases = side.run()
			if i > 20 then
				table.insert(delivers, phases.deliver * 1000)
				table.insert(frames, (phases.enqueue + phases.flush + phases.deliver) * 1000)
			end
			if i % 10 == 0 then
				task.wait()
			end
		end
		ms[case.name] = { Paired.percentile(frames, 0.5), Paired.percentile(delivers, 0.5) }
	end
end
print("CELER_FRESH", game:GetService("HttpService"):JSONEncode({ tree = name, ms = ms, heapMB = gcinfo() / 1024 }))
print("CELER_LIVE done")
