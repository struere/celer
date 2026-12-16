-- The broadcasts of the live run. `copies` is how often a recipient list names
-- the one player there is.
local CALLS = 32
local function perCall(make)
	return function()
		local out = table.create(CALLS)
		for j = 1, CALLS do
			out[j] = make(j)
		end
		return out
	end
end
local function nested(j, target)
	return {
		Id = j,
		Action = "Attack",
		Position = Vector3.new(j, 2, 3),
		Stats = { Health = 100 - j, Speed = 16.5, Tags = { "burning", "slowed" } },
		Hits = { { Damage = 10 + j, Target = target }, { Damage = 25, Critical = true } },
	}
end
local function any(D)
	return D.Any
end

local Values = {
	Integers = {
		schema = any,
		copies = { 1, 8 },
		values = perCall(function(j)
			local list = table.create(100)
			for i = 1, 100 do
				list[i] = (j + 3 * i) % 256
			end
			return list
		end),
	},
	Packed = {
		schema = any,
		copies = { 1, 8 },
		values = perCall(function()
			return table.pack("InputBegan", nil, Vector3.new(1, 2, 3), nil)
		end),
	},
	Maps = {
		schema = any,
		copies = { 1, 8 },
		values = perCall(function(j)
			return nested(j, "Dummy")
		end),
	},
	InstanceMaps = {
		schema = any,
		copies = { 1 },
		values = perCall(function(j)
			return nested(j, workspace)
		end),
	},
	Typed = {
		schema = function(D)
			return D.String
		end,
		copies = { 1, 8 },
		values = perCall(function(j)
			return "player " .. j
		end),
	},
}
return Values
