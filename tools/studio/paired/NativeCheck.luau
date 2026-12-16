-- How much faster a --!native module runs than the same code without it: about
-- 1 means native code is not active here.
local function work(): number
	local sum = 0
	for i = 1, 2_000_000 do
		sum = (sum * 31 + i) % 65521
	end
	return sum
end

local NativeCheck = {}
function NativeCheck.speedup(): number
	local native = require(script.Native)
	local best = { math.huge, math.huge }
	for _ = 1, 5 do
		for which, fn in { work, native } do
			local t0 = os.clock()
			fn()
			best[which] = math.min(best[which], os.clock() - t0)
		end
	end
	return best[1] / best[2]
end
return NativeCheck
