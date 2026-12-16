--!strict
-- Writes struct codecs with their field names compiled in, for
-- Celer.Config.CompiledCodecs:
--   lune run tools/gen_codecs.luau --declarations <file> --out <file>
-- The declarations file is a module returning `function(Celer) ... end` that
-- registers events, the one tools/schema_check.luau takes.
-- Exit codes: 0 written or up to date, 1 out of date (--check), 2 wrong
-- arguments or declarations that do not register.

local fs = require("@lune/fs")
local process = require("@lune/process")
local stdio = require("@lune/stdio")

local Gen = require("./lib/gen_codecs")
local Source = require("./lib/celer_source")

local USAGE = [[
Usage: lune run tools/gen_codecs.luau --declarations <declarations.luau> --out <output.luau> [options]

  --celer <path>  Celer to register with: a source folder or a .rbxm model.
                  Default: the src/ beside this tool.
  --check         Write nothing; fail when the output file is missing or is not
                  what would be written.
  --help          Show this text.

Exit codes: 0 written or up to date, 1 out of date, 2 invalid input.]]

local function invalid(message: string): never
	stdio.ewrite(`gen_codecs: {message}\n`)
	return process.exit(2)
end

-- This file's folder, so that the tool also runs from a game's repository.
local function ownSource(): string
	local here = string.match(debug.info(1, "s"), "([^\"%]%[]+)[/\\]gen_codecs[^/\\]*$")
	return if here ~= nil then `{here}/../src` else "src"
end

local options: { [string]: string } = {}
local checkOnly = false
local VALUED = { ["--declarations"] = true, ["--out"] = true, ["--celer"] = true }
do
	local args = process.args
	local i = 1
	while i <= #args do
		local arg = args[i]
		if arg == "--help" then
			print(USAGE)
			process.exit(0)
		elseif arg == "--check" then
			checkOnly = true
		elseif VALUED[arg] then
			local value = args[i + 1]
			if value == nil or string.sub(value, 1, 2) == "--" then
				invalid(`{arg} needs a path\n{USAGE}`)
			elseif options[arg] ~= nil then
				invalid(`{arg} was given twice`)
			end
			options[arg] = value
			i += 1
		else
			invalid(`unknown argument {arg}\n{USAGE}`)
		end
		i += 1
	end
	for _, name in { "--declarations", "--out" } do
		if options[name] == nil then
			invalid(`{name} is required\n{USAGE}`)
		end
	end
end

local output = options["--out"]
local ok, result = pcall(function()
	return Gen.collect(options["--declarations"], Source.read(options["--celer"] or ownSource()))
end)
if not ok then
	invalid(`the declarations are not usable.\n{result}`)
end
local source = Gen.generate(result)

if checkOnly then
	local problem = nil
	if not fs.isFile(output) then
		problem = "is missing"
	elseif string.gsub(fs.readFile(output), "\r\n", "\n") ~= source then
		problem = "is out of date"
	end
	if problem ~= nil then
		stdio.ewrite(`gen_codecs: {output} {problem}. Write it with:\n  lune run tools/gen_codecs.luau --declarations {options["--declarations"]} --out {output}\n`)
		process.exit(1)
	end
	print(`{output} is up to date ({#result} structs)`)
else
	local written, problem = pcall(fs.writeFile, output, source)
	if not written then
		invalid(`could not write {output}: {problem}`)
	end
	print(`wrote {output} ({#result} structs)`)
end
