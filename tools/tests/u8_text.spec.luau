--!strict
-- Run from the repository root: lune run tools/tests/u8_text.spec.luau
-- With the default settings, a `{ NumberU8 }` array takes a byte given as text
-- ("65") in native and in interpreted code, because string.char wins the load
-- probe in both. A writer that wins instead and refuses text breaks callers who
-- never chose a writer. An experiment did just that in native code, where the
-- other specs do not run (docs/CALIBRATION_EXPERIMENTS.md, U4). A tool spec: it
-- needs benchmarks/lib/load.luau to compile natively.

local Load = require("../../benchmarks/lib/load")

local LOADS = 9
for _, mode in { "interpreted", "native" } do
	local make = Load.tree("src", mode == "native")
	local taken = 0
	for _ = 1, LOADS do
		local load = make()
		local codec = load("Compiler").compileType({ load("Schema").Data.NumberU8 }, load("Config"))
		if pcall(codec.encode, buffer.create(32), 0, { 1, 2, 3, 4, 5, 6, 7, 8, 9, "65" }, {}) then
			taken += 1
		end
	end
	-- The probe is a race: native code picks the plain loop about once in 60 loads.
	assert(taken > LOADS / 2, `{mode}: text bytes taken by {taken} of {LOADS} automatic codecs`)
end

print("u8_text.spec: passed")
