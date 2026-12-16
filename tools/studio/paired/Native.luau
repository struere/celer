--!native
return function(): number
	local sum = 0
	for i = 1, 2_000_000 do
		sum = (sum * 31 + i) % 65521
	end
	return sum
end
