-- Live half of paired.py: real remotes, one real client. Both source trees send
-- the same broadcasts in turn; the client checks every value.
local rs = game:GetService("ReplicatedStorage")
if rs.Bench:GetAttribute("Only") ~= nil then
	return -- Fresh.server.luau runs instead.
end
local http = game:GetService("HttpService")
local Values = require(rs.Bench.LiveValues)
local control = rs.Control

local PAIRS, WARMUPS = 21, 7
local trees = { require(rs.Before), require(rs.After) }
local events = {}
for which, celer in trees do
	events[which] = {}
	for name, case in Values do
		events[which][name] = celer:register(name, case.schema(celer.Data))
	end
	-- The largest unreliable packet, which 0.1.2 cannot encode.
	events[which].Boundary = celer:register(
		"Boundary",
		celer.Data.Buffer,
		celer.Data.oneOf(celer.Data.NumberF32, celer.Data.literal(0.1), celer.Data.NumberF64)
	):Unreliable()
end
local arrived = {}
for which, set in events do
	arrived[which] = {}
	set.Boundary.OnServerEvent:Connect(function(_player, buf, value)
		if value == 0.1 then
			local length = tostring(buffer.len(buf))
			arrived[which][length] = (arrived[which][length] or 0) + 1
		end
	end)
end

local player
local reports = {}
control.OnServerEvent:Connect(function(from, what, report)
	if what == "ready" then
		player = from
	else
		reports[what] = report
	end
end)
while player == nil do
	task.wait()
end
task.wait(3)
print("CELER_LIVE native", http:JSONEncode({ speedup = require(rs.Bench.NativeCheck).speedup() }))

local sent = { {}, {} }
for name, case in Values do
	for _, copies in case.copies do
		-- A list that names one player several times stands in for more players.
		local recipients = table.create(copies, player)
		local values = case.values()
		local samples = {}
		for i = 1, WARMUPS + PAIRS do
			local sample = {}
			for turn = 1, 2 do
				local which = if i % 2 == 0 then turn else 3 - turn
				local event, celer = events[which][name], trees[which]
				local t0 = os.clock()
				for _, value in values do
					event:FireClients(recipients, value)
				end
				local t1 = os.clock()
				celer:flush()
				local t2 = os.clock()
				sample[which] = { (t1 - t0) * 1000, (t2 - t1) * 1000 }
				sent[which][name] = (sent[which][name] or 0) + #values * copies
				task.wait()
			end
			if i > WARMUPS then
				samples[i - WARMUPS] = sample
			end
		end
		print(`CELER_LIVE sample {name} x{copies}`, http:JSONEncode(samples))
	end
end
task.wait(2)
control:FireClient(player, "report")
while reports.counts == nil or reports.boundary == nil do
	task.wait()
end
task.wait(1)
print("CELER_LIVE delivered", http:JSONEncode({ sent = sent, client = reports.counts }))
print("CELER_LIVE boundary", http:JSONEncode({ arrived = arrived, client = reports.boundary }))

-- What a registration costs once the game is running, per codec family.
local late = {}
local D = trees[2].Data
for _, row in {
	{ "scalar", D.NumberU8 }, { "u8", { D.NumberU8 } }, { "strings", { D.String } }, { "structs", { { a = D.NumberU8 } } },
	{ "dict", { [D.String] = D.NumberU8 } }, { "bools", { D.Boolean } }, { "vectors", { D.Vector3F32 } },
} do
	for _ = 1, 10 do
		game:GetService("RunService").Heartbeat:Wait()
	end
	local t0 = os.clock()
	trees[2]:register("Late " .. row[1], row[2])
	late[row[1]] = (os.clock() - t0) * 1000
end
print("CELER_LIVE late", http:JSONEncode(late))
print("CELER_LIVE done")
