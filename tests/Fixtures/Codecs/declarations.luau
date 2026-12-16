--!strict
-- The schemas in generated.luau, which tools/gen_codecs.luau writes from this
-- file and tools/tests/gen_codecs.spec.luau keeps up to date. Write it with:
--   lune run tools/gen_codecs.luau --declarations tests/Fixtures/Codecs/declarations.luau --out tests/Fixtures/Codecs/generated.luau

return function(Celer: any)
	local Data = Celer.Data
	local u8 = Data.NumberU8
	local row = { id = u8, x = u8, y = u8, z = u8, vx = u8, vy = u8 }
	-- A keyword, and names that are not identifiers.
	local odd = { ["end"] = u8, ["a b"] = u8, ["1st"] = u8, [""] = u8, ["q\"\\\n\0{é}`"] = u8, type = u8 }
	local three = { r = u8, g = u8, b = u8 }
	local item = { name = Data.String, count = Data.NumberU16, color = Data.optional(three) }

	Celer:register("Rows", { row })
	Celer:register("OddRows", { odd })
	Celer:register("One", row, odd, three)
	Celer:register("Bounded", Data.array(row, 12, 2), Data.array(three, 5, 1))
	Celer:register("Seven", { { a = u8, b = u8, c = u8, d = u8, e = u8, f = u8, g = u8 } })
	Celer:register("Refilled", Data.refilled({ row }), Data.refilled(Data.array(three, 100, 1)), Data.refilled({ item }), Data.refilled(item))
	Celer:register("Viewed", Data.view(row), Data.view({ pos = Data.Vector3F32, hp = u8 }, 50))
	Celer:register("Nested", {
		["until"] = Data.map(Data.string(8), { item }, 10),
		pair = Data.tuple(item, { deep = { deeper = Data.NumberF64 } }),
		pick = Data.oneOf(Data.NumberU8, { one = Data.String }),
		mode = Data.literal("off", "on"),
		byKey = { [Data.String] = { [Data.NumberU8] = { w = Data.Boolean } } },
	})
	Celer:register("Shape", {
		Data.union("kind", {
			dot = {},
			box = { w = u8, h = u8 },
			six = row,
			label = { text = Data.String, at = three },
		}),
	})
	Celer:register("Objects", { part = Data.Instance, material = Data.EnumItem, owner = Data.optional(Data.Instance) })
	Celer:register("Ten", {
		a = Data.NumberU16, b = Data.String, c = Data.Boolean, d = Data.NumberF32, e = u8,
		f = Data.NumberI16, g = Data.VarUInt32, h = Data.NumberF64, i = u8, j = Data.String,
	})
	Celer:register("Columns", Data.columns({ at = { gridX = Data.NumberI16, gridY = Data.NumberI16 }, n = u8 }))
	Celer:register("Ask", Data.String):Response({ ok = Data.Boolean, list = { row } })
end
