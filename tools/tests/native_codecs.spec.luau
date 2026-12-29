-- The bit-packing kernel must benefit from native compilation with real codec
-- inputs. Lune quietly falls back to interpreted execution if codegen skips it.
local fs = require("@lune/fs")
local Load = require("../../benchmarks/lib/load")

local hotModules = {
	"init", "Compiler", "Invokes", "Protocol", "Queue",
	"Codecs/init", "Codecs/Collections", "Codecs/Compact", "Codecs/Dynamic",
	"Codecs/Primitives", "Codecs/Quantized", "Codecs/ReceiveModes", "Codecs/Roblox", "Codecs/Structs",
}
for _, name in hotModules do
	local source = fs.readFile(`src/{name}.luau`)
	assert(string.find(source, "^%-%-!native\r?\n"), `{name} needs --!native for Roblox`)
end

local function encode(native: boolean)
	local root = Load.tree("src", native)()
	local config = root("Config")
	config.BoolEncodeMode = "tree"
	return root("Compiler").compileType({ root("Schema").Data.Boolean }, config).encode
end

local values = {}
for i = 1, 37 do
	local flags = table.create(i + 15)
	for j = 1, i + 15 do
		flags[j] = (i * 11 + j * 29) % 17 < 9
	end
	values[i] = flags
end
local a, b = encode(false), encode(true)
local bufa, bufb = buffer.create(16), buffer.create(16)
for i, flags in values do
	assert(a(bufa, i % 3, flags) == b(bufb, i % 3, flags) and buffer.tostring(bufa) == buffer.tostring(bufb),
		`native bit packing differs for {#flags} flags`)
end

local function sample(writer, output)
	local start = os.clock()
	for _ = 1, 400 do
		for i, flags in values do
			writer(output, i % 3, flags)
		end
	end
	return os.clock() - start
end

local slow, fast = math.huge, math.huge
for round = 0, 6 do
	local x, y
	if round % 2 == 0 then
		x, y = sample(a, bufa), sample(b, bufb)
	else
		y, x = sample(b, bufb), sample(a, bufa)
	end
	if round > 0 then
		slow, fast = math.min(slow, x), math.min(fast, y)
	end
end
-- Pinned measurements put the short-array speedup above 2.5x.
local speedup = slow / fast
assert(speedup >= 1.25, string.format("native Boolean bit packing only %.2fx faster; check native code generation", speedup))
print(string.format("native codec spec passed (%.2fx)", speedup))
