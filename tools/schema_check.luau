--!strict
-- Compares the network declarations of a server and a client before launch:
--   lune run tools/schema_check.luau --server <file> --client <file>
-- Each file is a module returning `function(Celer) ... end` that registers
-- events, the one your game itself uses. See docs/SCHEMA_CHECK.md.
-- Exit codes: 0 compatible, 1 incompatible, 2 wrong arguments or declarations
-- that do not register.

local process = require("@lune/process")
local stdio = require("@lune/stdio")

local Check = require("./lib/schema_check")
local Source = require("./lib/celer_source")

local USAGE = [[
Usage: lune run tools/schema_check.luau --server <declarations.luau> --client <declarations.luau> [options]

  --celer <path>         Celer for both sides: a source folder or a .rbxm model.
                         Default: the src/ beside this tool.
  --server-celer <path>  Celer for the server only.
  --client-celer <path>  Celer for the client only.
  --exact                Also fail on events that only the server declares.

To check an upgrade, the new declarations are one side and the old ones the
other: new server with old client, then old server with new client.
Exit codes: 0 compatible, 1 incompatible, 2 invalid input.]]

local function invalid(message: string): never
	stdio.ewrite(`schema_check: {message}\n`)
	return process.exit(2)
end

-- This file's folder, so that the tool also runs from a game's repository.
local function ownSource(): string
	local here = string.match(debug.info(1, "s"), "([^\"%]%[]+)[/\\]schema_check[^/\\]*$")
	return if here ~= nil then `{here}/../src` else "src"
end

local options: { [string]: string } = {}
local exact = false
local VALUED = { ["--server"] = true, ["--client"] = true, ["--celer"] = true, ["--server-celer"] = true, ["--client-celer"] = true }
do
	local args = process.args
	local i = 1
	while i <= #args do
		local arg = args[i]
		if arg == "--help" then
			print(USAGE)
			process.exit(0)
		elseif arg == "--exact" then
			exact = true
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
	for _, side in { "--server", "--client" } do
		if options[side] == nil then
			invalid(`{side} is required\n{USAGE}`)
		end
	end
end

local function collect(side: string): Check.Declarations
	local celer = options[`{side}-celer`] or options["--celer"] or ownSource()
	local ok, result = pcall(function()
		return Check.collect(options[side], Source.read(celer))
	end)
	if not ok then
		invalid(`the {string.sub(side, 3)} declarations are not usable.\n{result}`)
	end
	return result
end

local report, passed = Check.report(collect("--server"), collect("--client"), exact)
print(report)
process.exit(if passed then 0 else 1)
