local rs = game:GetService("ReplicatedStorage")
if rs:WaitForChild("Bench"):GetAttribute("Only") ~= nil then
	return
end
local Values = require(rs.Bench:WaitForChild("LiveValues"))
local control = rs:WaitForChild("Control")

local trees = { require(rs:WaitForChild("Before")), require(rs:WaitForChild("After")) }
local counts = { {}, {} }
local pending = {}
local boundaries = {}
for which, celer in trees do
	for name, case in Values do
		local got = { received = 0, wrong = 0 }
		counts[which][name] = got
		celer:register(name, case.schema(celer.Data)).OnClientEvent:Connect(function(value)
			-- Compared later, outside the frames being timed.
			got.received += 1
			if got.received % 16 == 0 then
				table.insert(pending, { got, name, value })
			end
		end)
	end
	boundaries[which] = celer:register(
		"Boundary",
		celer.Data.Buffer,
		celer.Data.oneOf(celer.Data.NumberF32, celer.Data.literal(0.1), celer.Data.NumberF64)
	):Unreliable()
end

local function same(a, b)
	if type(a) ~= "table" or type(b) ~= "table" then
		return a == b
	end
	for k, v in a do
		if not same(v, b[k]) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

control.OnClientEvent:Connect(function()
	local expected = {}
	for name, case in Values do
		expected[name] = case.values()
	end
	local checked = 0
	for _, entry in pending do
		local got, name, value = entry[1], entry[2], entry[3]
		-- Copies of one call arrive together, so look the value up by content.
		local found = false
		for _, want in expected[name] do
			if same(value, want) then
				found = true
				break
			end
		end
		checked += 1
		if not found then
			got.wrong += 1
		end
		if checked % 50 == 0 then
			task.wait()
		end
	end
	local boundary = { {}, {} }
	for _ = 1, 5 do
		for which, celer in trees do
			for length = 886, 890 do
				local ok, err = pcall(function()
					boundaries[which]:FireServer(buffer.create(length), 0.1)
				end)
				celer:flush()
				boundary[which][tostring(length)] = if ok then "sent" else tostring(err)
				task.wait(0.05)
			end
		end
	end
	control:FireServer("counts", counts)
	control:FireServer("boundary", boundary)
end)
control:FireServer("ready")
