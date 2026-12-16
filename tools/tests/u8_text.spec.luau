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

-- Native codegen checks: automatic u8 accepts mixed text/fractions across
-- blocks & slices, explicit loop/lut refuse text, and String loop fast path
-- handles edge types safely.
do
	local make = Load.tree("src", true)
	local loaded = make()
	local Compiler = loaded("Compiler")
	local Schema = loaded("Schema")
	local Config = loaded("Config")

	local arrAuto = Compiler.compileType({ Schema.Data.NumberU8 }, Config)
	local colAuto = Compiler.compileType(Schema.Data.columns({ vals = Schema.Data.NumberU8 }), Config)

	local mixed: { any } = table.create(520, 7)
	mixed[2] = -0.5
	mixed[7] = 255.9
	mixed[8] = "65"
	mixed[515] = "65"
	local buf = buffer.create(1024)
	local stopA = arrAuto.encode(buf, 0, mixed, {})
	local decA = (arrAuto.decode(buf, 0, stopA, {}))
	assert(#decA == 520 and decA[2] == 0 and decA[7] == 255 and decA[8] == 65 and decA[515] == 65, "native auto mixed arr")

	local stopC = colAuto.encode(buf, 0, { vals = mixed }, {})
	local decC = (colAuto.decode(buf, 0, stopC, {}))
	assert(#decC.vals == 520 and decC.vals[2] == 0 and decC.vals[7] == 255 and decC.vals[8] == 65 and decC.vals[515] == 65, "native auto mixed col")

	for _, explicit in { "loop", "lut" } do
		Config.U8EncodeMode = explicit
		local arrExp = Compiler.compileType({ Schema.Data.NumberU8 }, Config)
		local colExp = Compiler.compileType(Schema.Data.columns({ vals = Schema.Data.NumberU8 }), Config)
		assert(not pcall(arrExp.encode, buf, 0, { 1, 2, 3, 4, 5, 6, 7, 8, "65" }, {}), `native {explicit} arr accepted text`)
		assert(not pcall(colExp.encode, buf, 0, { vals = { 1, 2, 3, 4, 5, 6, 7, 8, "65" } }, {}), `native {explicit} col accepted text`)
	end
	Config.U8EncodeMode = "auto"

	Config.FastPathMode = "loop"
	local strLoop = Compiler.compileType({ Schema.Data.String }, Config)
	local stopS = strLoop.encode(buf, 0, { "", "hi", string.rep("z", 300) }, {})
	local decS = (strLoop.decode(buf, 0, stopS, {}))
	assert(#decS == 3 and decS[1] == "" and #decS[3] == 300, "native string loop empty + long")
	assert(not pcall(strLoop.encode, buf, 0, { {} }, {}), "native string loop table rejected")
	assert(not pcall(strLoop.encode, buf, 0, { 123 }, {}), "native string loop number rejected")
end

print("u8_text.spec: passed")
