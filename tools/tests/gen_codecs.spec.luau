--!strict
-- Run from the repository root: lune run tools/tests/gen_codecs.spec.luau
-- tools/gen_codecs.luau as its users run it, and its output in a real Celer, which
-- compares every entry with its own codec before using it. What the codecs do with
-- values is in tests/Spec/v030_structs_views.spec.luau, on a fixture written by
-- this tool.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")

local Gen = require("../lib/gen_codecs")
local Loader = require("../../tests/Harness/Loader")
local Source = require("../lib/celer_source")
local Toolchain = require("../lib/toolchain")

local DIR = Toolchain.scratch("build/tool-tests/gen-codecs")
local FIXTURES = "tests/Fixtures/Codecs"
local current = Source.read("src")

local function has(text: string, wanted: string, label: string)
	assert(string.find(text, wanted, 1, true), `{label}: expected "{wanted}" in:\n{text}`)
end

local function run(args: { string }, cwd: string?): (number, string, string)
	local tool = if cwd then process.cwd .. "/tools/gen_codecs.luau" else "tools/gen_codecs.luau"
	local result = process.exec("lune", { "run", tool, table.unpack(args) }, if cwd then { cwd = cwd } else nil)
	return result.code, result.stdout, result.stderr
end

local files = 0
local function declarations(body: string): string
	files += 1
	local path = `{DIR}/{files}.luau`
	fs.writeFile(path, `return function(Celer)\n\tlocal Data = Celer.Data\n\tlocal u8 = Data.NumberU8\n{body}\nend\n`)
	return path
end

local function canonicals(path: string): { string }
	local list = {}
	for i, struct in Gen.collect(path, current) do
		list[i] = struct.canonical
	end
	return list
end

-- Registers the declarations at `path` with `module` in the config, and returns how
-- many entries it looked up. Every struct must have one.
local function register(path: string, module: any, celer: any): number
	local looked = 0
	local entries = module.structs
	local config = table.clone(celer.Config)
	config.CompiledCodecs = {
		_format = module._format,
		structs = setmetatable({}, {
			__index = function(_, canonical: string): any
				looked += 1
				return entries[canonical] or error(`no entry for {canonical}`)
			end,
		}),
	}
	local function compile(...: any)
		celer._Compiler.compileTuple({ ... }, config)
	end
	luau.load(fs.readFile(path), { debugName = path })()({
		Data = celer.Data,
		register = function(_, _name: string, ...: any): any
			compile(...)
			return {
				Response = function(_, ...: any)
					compile(...)
				end,
			}
		end,
	})
	return looked
end

local Celer = Loader.new():require("src/init.luau")

-- 1. The checked-in fixture is what the tool writes today.
do
	local args = { "--declarations", `{FIXTURES}/declarations.luau`, "--out", `{FIXTURES}/generated.luau` }
	local code, out, err = run({ "--check", table.unpack(args) })
	assert(code == 0, `the fixture is out of date: {err}`)
	has(out, "is up to date", "fixture")
end

-- 2. The command line: exit codes, messages, and a run from another folder.
do
	local path = declarations([[
	Celer:register("B", { { x = u8, y = Data.String } })
	Celer:register("A", { on = Data.Boolean }):Response({ left = u8, right = u8 })]])
	local output = `{DIR}/out.luau`
	local args = { "--declarations", path, "--out", output }
	local check = { "--check", table.unpack(args) }

	local code, _, err = run(check)
	assert(code == 1 and not fs.isFile(output), "a missing file fails, and is not written")
	has(err, `{output} is missing`, "missing")
	has(err, "lune run tools/gen_codecs.luau", "how to write it")

	local out
	code, out, err = run(args)
	assert(code == 0, err)
	has(out, `wrote {output} (3 structs)`, "written")
	local source = fs.readFile(output)
	assert(string.sub(source, 1, 25) == "--!native\n--!optimize 2\n-", "directives first")
	assert(run(check) == 0, "up to date")
	fs.writeFile(output, (string.gsub(source, "\n", "\r\n")))
	assert(run(check) == 0, "up to date with CRLF line endings")

	fs.writeFile(output, source .. "-- edited\n")
	code, _, err = run(check)
	assert(code == 1 and fs.readFile(output) == source .. "-- edited\n", "an edited file fails, and is left alone")
	has(err, "is out of date", "edited")
	fs.writeFile(output, source)
	fs.writeFile(path, (string.gsub(fs.readFile(path), "on = Data.Boolean", "on = Data.Boolean, n = u8")))
	assert(run(check) == 1, "changed declarations fail")

	-- From a game's repository, with Celer found beside the tool or given.
	fs.writeDir(`{DIR}/game`)
	fs.copy(`{FIXTURES}/declarations.luau`, `{DIR}/game/declarations.luau`)
	local fixture = string.gsub(fs.readFile(`{FIXTURES}/generated.luau`), "\r\n", "\n")
	for _, extra in { {}, { "--celer", process.cwd .. "/src" } } do
		local gameArgs = { "--declarations", "declarations.luau", "--out", "codecs.luau" }
		code, _, err = run(table.move(extra, 1, #extra, #gameArgs + 1, gameArgs), `{DIR}/game`)
		assert(code == 0, err)
		assert(fs.readFile(`{DIR}/game/codecs.luau`) == fixture, "the same from any folder")
		fs.removeFile(`{DIR}/game/codecs.luau`)
	end

	code, out = run({ "--help" })
	assert(code == 0, "help")
	has(out, "--declarations <declarations.luau> --out <output.luau>", "help")
	for wanted, bad in {
		["--declarations is required"] = { "--out", output },
		["--out is required"] = { "--declarations", path },
		["--out needs a path"] = { "--declarations", path, "--out", "--check" },
		["--out was given twice"] = { "--out", "a", "--out", "b" },
		["unknown argument --output"] = { "--output", output },
		["no declarations file"] = { "--declarations", "nowhere.luau", "--out", output },
		["no Celer source folder"] = { "--declarations", path, "--out", output, "--celer", "nowhere" },
		["it registers no events"] = { "--declarations", declarations(""), "--out", output },
		["invalid schema"] = { "--declarations", declarations('Celer:register("X", 5)'), "--out", output },
	} :: { [string]: { string } } do
		code, _, err = run(bad)
		assert(code == 2, `{wanted}: exit {code}`)
		has(err, wanted, "invalid input")
	end
	assert(fs.readFile(output) == source, "invalid input writes nothing")
end

-- 3. Structs are found wherever Celer compiles a codec for one, once each, and the
-- text depends on neither the order of registration nor the event names.
do
	local bodies = {
		'Celer:register("A", { a = u8 }, { { b = u8 } }, { [Data.String] = { c = u8 } })',
		'Celer:register("B", Data.optional({ d = u8 }), Data.array({ e = u8 }, 4), Data.map(Data.String, { f = u8 }, 4))',
		'Celer:register("C", Data.tuple({ g = u8 }, { h = { i = u8 } }), Data.oneOf(Data.String, { j = u8 }))',
		'Celer:register("D", Data.union("k", { none = {}, some = { l = u8 } }))',
		'Celer:register("E", Data.refilled({ { m = u8 } }), Data.refilled({ n = { o = u8 } }), Data.view({ p = u8 }))',
		'Celer:register("F", Data.columns({ q = { r = u8 } }), Data.String):Response({ s = u8 }, { a = u8 })',
	}
	local path = declarations(table.concat(bodies, "\n"))
	local expected = { "struct(\"h\":struct(\"i\":u8))", "struct(\"n\":struct(\"o\":u8))" }
	for letter in string.gmatch("abcdefgijlmoprs", ".") do
		table.insert(expected, `struct("{letter}":u8)`)
	end
	table.sort(expected)
	local found = canonicals(path)
	assert(table.concat(found, "\n") == table.concat(expected, "\n"), table.concat(found, "\n"))

	local source = Gen.generate(Gen.collect(path, current))
	local reversed = {}
	for i, body in bodies do
		reversed[#bodies + 1 - i] = string.gsub(body, '"([A-F])"', '"Renamed%1"')
	end
	assert(Gen.generate(Gen.collect(declarations(table.concat(reversed, "\n")), current)) == source, "order")
	-- `{ a = u8 }` is in there twice.
	assert(register(path, luau.load(source)(), Celer) == #expected + 1, "each struct is looked up")

	local none = Gen.collect(declarations('Celer:register("X", Data.String)'), current)
	local empty = luau.load(Gen.generate(none))()
	assert(empty._format == 1 and next(empty.structs) == nil, "no structs")
end

-- 4. Field names: literal fields where Luau allows them, strings elsewhere.
do
	local reserved = string.split(
		"and break do else elseif end false for function if in local nil not or repeat return then true until while",
		" "
	)
	local contextual = { "continue", "type", "export", "typeof", "self", "buf", "off", "template", "v", "o", "_", "__index" }
	local strange = { "", " ", "a b", "a-b", "1", "é", "\0", "\n", "\r\n", "\t", "\127", "\255", '"', "'", "\\", "\\n", "%d", "{x}", "`", "]]", "--", "@Q1", ".@1", "@Q2.@3" }
	local names = {}
	for _, list in { reserved, contextual, strange } do
		table.move(list, 1, #list, #names + 1, names)
	end
	local quoted = {}
	for i, name in names do
		local escaped = string.gsub(name, ".", function(char: string): string
			return string.format("\\%03d", string.byte(char))
		end)
		quoted[i] = `["{escaped}"]`
	end
	-- Six at a time as all-u8 rows, which have their own code, then all in one.
	local body = {}
	for first = 1, #names, 6 do
		local fields = {}
		for i = first, first + 5 do
			table.insert(fields, `{quoted[(i - 1) % #names + 1]} = u8`)
		end
		table.insert(body, `Celer:register("R{first}", \{ \{ {table.concat(fields, ", ")} } })`)
	end
	table.insert(body, `Celer:register("All", \{ {table.concat(quoted, " = Data.String, ")} = u8 })`)
	local path = declarations(table.concat(body, "\n"))
	local source = Gen.generate(Gen.collect(path, current))
	assert(not string.find(source, "[^\n\t -~]"), "printable ASCII only")
	for _, name in reserved do
		assert(not string.find(source, `%.{name}%f[%W]`), `.{name} is not valid Luau`)
		has(source, `["{name}"]`, "keyword")
	end
	for _, name in { "type", "export", "self", "_", "__index" } do
		has(source, `.{name} = `, "identifier")
	end
	assert(register(path, luau.load(source)(), Celer) == #body, "names")
end

-- 5. Hundreds of structs, and structs with hundreds of fields: past 200 locals in a
-- module and in a function.
do
	local body = {}
	for group = 1, 10 do
		local schemas = {}
		for i = 1, 30 do
			local fields = { `s{group}_{i} = {if i % 2 == 0 then "u8" else "Data.String"}` }
			for f = 1, i % 7 do
				table.insert(fields, `f{f} = u8`)
			end
			table.insert(schemas, `\{ \{ {table.concat(fields, ", ")} } }`)
		end
		table.insert(body, `Celer:register("G{group}", {table.concat(schemas, ", ")})`)
	end
	local wide = {}
	for _, count in { 31, 32, 33, 250 } do
		for _, last in { "u8", "Data.String" } do
			local fields = {}
			for f = 1, count do
				table.insert(fields, `w{f} = {if f == count then last else "u8"}`)
			end
			table.insert(wide, `\{ \{ {table.concat(fields, ", ")} } }`)
		end
	end
	table.insert(body, `Celer:register("Wide", {table.concat(wide, ", ")})`)
	local path = declarations(table.concat(body, "\n"))
	local source = Gen.generate(Gen.collect(path, current))
	assert(register(path, luau.load(source)(), Celer) == 308, "300 structs and 8 wide ones")
end

-- 5b. New rows of a u8 array are table literals up to the 32 fields Luau has a table
-- shape for, and clones past it.
do
	for count, literal in { [1] = true, [6] = true, [32] = true, [33] = false } :: { [number]: boolean } do
		local fields = {}
		for f = 1, count do
			table.insert(fields, `w{f} = u8`)
		end
		local path = declarations(`Celer:register("Row", \{ \{ {table.concat(fields, ", ")} } })`)
		local source = Gen.generate(Gen.collect(path, current))
		local isLiteral = string.find(source, "out[i] = { w1 = ", 1, true) ~= nil
		assert(isLiteral == literal, `{count} fields: literal rows {isLiteral}`)
		assert(register(path, luau.load(source)(), Celer) == 1, "the rows match the runtime codec")

		-- Six fields have a second decoder, on string.byte: five rows a step, then the rest.
		for _, row in { "out[i] = { w1 = a1, ", "out[i + 1] = { w1 = b1, ", "out[i + 4] = { w1 = e1, " } do
			assert((string.find(source, row, 1, true) ~= nil) == (count == 6), `{count} fields: {row}`)
		end
		local _, entry = next(luau.load(source)().structs)
		for _, useStrByte in { false, true } do
			local codec = entry.makeU8Array(11, 0, { useStrByteForU8StructDecode = useStrByte })
			for rows = 0, 11 do
				local sent = {}
				for i = 1, rows do
					sent[i] = {}
					for f = 1, count do
						sent[i][`w{f}`] = (i * 37 + f * 11) % 256
					end
				end
				local size = 2 + rows * count
				local buf = buffer.create(size)
				assert(codec.encode(buf, 0, sent) == size, "encoded size")
				local got, last = codec.decode(buf, 0, size)
				assert(last == size and #got == rows, `{count} fields, {rows} rows: length`)
				for i, row in sent do
					for key, value in row do
						assert(got[i][key] == value, `{count} fields, {rows} rows: row {i} {key}`)
					end
				end
			end
		end
	end
end

-- 6. Minified by the rules Celer is built with, the generated module and Celer still
-- agree, whichever of the two is.
do
	local minified = `{DIR}/minified`
	Toolchain.check("darklua", { "process", "src", `{minified}/src`, "-c", ".darklua.json5" })
	Toolchain.check("darklua", { "process", `{FIXTURES}/generated.luau`, `{minified}/generated.luau`, "-c", ".darklua.json5" })
	local small = Loader.new():require(`{minified}/src/init.luau`)
	for _, celer in { Celer, small } do
		for _, generated in { `{FIXTURES}/generated.luau`, `{minified}/generated.luau` } do
			local module = luau.load(fs.readFile(generated))()
			assert(register(`{FIXTURES}/declarations.luau`, module, celer) > 0, "minified")
		end
	end
end

fs.removeDir(DIR)
print("gen_codecs.spec: passed")
