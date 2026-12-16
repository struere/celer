--!strict
-- Loads a Celer source tree under Lune for timing, interpreted or @native.
-- `environment` is never passed to luau.load: it turns off fastcalls and native
-- code (see docs/DESIGN.md), so module globals come in as parameters instead.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local roblox = require("@lune/roblox")
local task = require("@lune/task")

local GLOBALS = {
	"Enum",
	"Vector2",
	"CFrame",
	"Color3",
	"BrickColor",
	"UDim",
	"UDim2",
	"NumberRange",
	"Rect",
	"Vector3int16",
	"Vector2int16",
	"Region3int16",
	"Faces",
	"Axes",
}

local Load = {}

-- Luau's own vector, as Roblox represents a Vector3.
Load.Vector3 = { new = vector.create, zero = vector.zero, one = vector.one }

local HEADER = `--!optimize 2\nreturn function(script, require, task, game, Instance, Vector3, {table.concat(GLOBALS, ", ")})\n`

-- Compiles every module under `root` and returns a function that makes a new
-- copy of the tree: `require(path)` with its own module cache. Compiling is done
-- up front, so requiring a module only costs running it.
function Load.tree(root: string, native: boolean): () -> (string) -> any
	local globals = table.create(#GLOBALS)
	for i, name in GLOBALS do
		globals[i] = (roblox :: any)[name]
	end
	local modules: { [string]: any } = {}
	local children: { [string]: { string } } = {}
	local function compile(path: string)
		local isFolder = fs.isDir(path)
		local file = if isFolder then `{path}/init.luau` else `{path}.luau`
		-- Roblox compiles Vector3.new to a vector builtin.
		local source = string.gsub(fs.readFile(file), "Vector3%.new%(", "vector.create(")
		modules[path] = (luau.load(`{HEADER}{source}\nend`, { debugName = file, codegenEnabled = native }) :: any)()
		children[path] = {}
		if isFolder then
			for _, entry in fs.readDir(path) do
				local name = string.gsub(entry, "%.luau$", "")
				if name ~= "init" then
					table.insert(children[path], name)
					compile(`{path}/{name}`)
				end
			end
		end
	end
	compile(root)

	return function(): (string) -> any
		local cache: { [string]: any } = {}
		local function node(path: string, parent: any): any
			local made = { Parent = parent, path = path }
			for _, name in children[path] do
				(made :: any)[name] = node(`{path}/{name}`, made)
			end
			return made
		end
		local top = node(root, nil)
		local function load(target: any): any
			local path = target.path
			if cache[path] == nil then
				cache[path] = modules[path](target, load, task, nil, roblox.Instance, Load.Vector3, table.unpack(globals, 1, #GLOBALS))
			end
			return cache[path]
		end
		return function(name: string): any
			return load(top[name])
		end
	end
end

return Load
