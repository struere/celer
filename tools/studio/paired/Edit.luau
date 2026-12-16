-- Runs in the Edit datamodel through Studio's MCP server; paired.py prepends
-- `data`, which says what to run, and reads the JSON this returns.
local http = game:GetService("HttpService")
local rs = game:GetService("ReplicatedStorage")
local Cases, Paired, Startup = require(rs.Bench.Cases), require(rs.Bench.Paired), require(rs.Bench.Startup)

local env = {
	Vector3 = Vector3,
	part = function()
		return Instance.new("Part")
	end,
	player = function(i)
		return { Name = "Player" .. i }
	end,
}

-- Forgets the probe results that copies keep for one another.
local function clearProbes()
	for key in shared do
		if type(key) == "string" and string.find(key, "^__CelerLoadProbe") then
			shared[key] = nil
		end
	end
end

local function load(which)
	local copy = rs[which]:Clone()
	local celer = { Protocol = require(copy.Protocol), Schema = require(copy.Schema), Config = require(copy.Config), Codecs = require(copy.Codecs) }
	copy:Destroy()
	return celer
end

local out = {}
if data.what == "list" then
	for i, case in Cases.list do
		out[i] = { group = case.group, name = case.name }
	end
elseif data.what == "native" then
	out = { native = require(rs.Bench.NativeCheck).speedup() }
elseif data.what == "case" then
	local case = Cases.list[data.index]
	out = Paired.run(case.make, env, { load("Before"), load("After") }, data.pairs, data.warmups)
elseif data.what == "startup" then
	local events = Startup.events(data.workload, env)
	for i = 0, data.pairs do
		local pair = {}
		for turn = 1, 2 do
			local which = if i % 2 == 0 then turn else 3 - turn
			clearProbes()
			pair[which] = Startup.run(function()
				return load(if which == 1 then "Before" else "After")
			end, Cases.makePair, env, events)
			task.wait()
		end
		if i > 0 then
			out[i] = pair
		end
	end
elseif data.what == "copies" then
	-- Five copies in a row, as when every player's scripts load their own.
	for which, name in { "Before", "After" } do
		clearProbes()
		out[which] = {}
		for i = 1, 5 do
			out[which][i] = Startup.run(function()
				return load(name)
			end, Cases.makePair, env, Startup.events("all families", env))
		end
		task.wait(0.2)
	end
elseif data.what == "picks" then
	local names = {
		"u8EncodeMode", "useStringForU8Decode", "useStringForStringArrayEncode", "useStringForStringArrayDecode",
		"useLutForU8StructEncode", "useStrByteForU8StructDecode", "useStringForDictEncode", "useStringForDictDecode",
		"useRowsForBoolDecode", "useTreeForBoolEncode", "useIpairsForVec3Encode",
	}
	for turn = 1, 2 do
		local which = if data.swap then 3 - turn else turn
		clearProbes()
		local results, ms = load(if which == 1 then "Before" else "After").Codecs.probeResults, {}
		local picks = {}
		for i, field in names do
			local t0 = os.clock()
			picks[i] = `{field}={results[field]}`
			ms[i] = (os.clock() - t0) * 1000
		end
		local ratios = {}
		for timing, pair in {
			u8Encode = { "char", "loop" }, u8Decode = { "string", "loop" }, stringArrayEncode = { "string", "loop" },
			stringArrayDecode = { "string", "loop" }, u8StructEncode = { "lut", "native" }, u8StructDecode = { "strbyte", "loop" },
			dictEncode = { "string", "loop" }, dictDecode = { "string", "loop" }, boolDecode = { "rows", "btest" },
			boolEncode = { "tree", "branch" }, vec3Encode = { "ipairs", "unroll4" },
		} do
			local times = results.timings[timing]
			ratios[timing] = times[pair[1]] / times[pair[2]]
		end
		out[which] = { picks = picks, ms = ms, ratios = ratios }
		task.wait()
	end
end
clearProbes()
return http:JSONEncode(out)
