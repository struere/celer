--!strict
-- Reads one copy of Celer, from a source folder or a built model (.rbxm or
-- .rbxmx), and runs it with whatever globals the caller passes: the tooling
-- beside this file never depends on which version that is.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")

-- A ModuleScript stand-in. Its children are fields, so `script.Parent.Config`
-- and `script.Codecs` read as they do in Roblox.
export type Node = { [string]: any }
export type Copy = { root: Node, path: string, hash: string }

local Source = {}

-- Kept out of the nodes, where a child could have the same name.
local sources: { [Node]: string } = setmetatable({}, { __mode = "k" }) :: any

local function normalize(source: string): string
	return (string.gsub(source, "\r\n", "\n"))
end

local function node(name: string, parent: Node?, source: string?): Node
	local made: Node = { Name = name, Parent = parent }
	if source ~= nil then
		sources[made] = normalize(source)
	end
	if parent ~= nil then
		parent[name] = made
	end
	return made
end

local function fromFolder(dir: string, name: string, parent: Node?): Node
	local init = `{dir}/init.luau`
	local at = node(name, parent, if fs.isFile(init) then fs.readFile(init) else nil)
	for _, entry in fs.readDir(dir) do
		if fs.isDir(`{dir}/{entry}`) then
			fromFolder(`{dir}/{entry}`, entry, at)
		elseif entry ~= "init.luau" then
			local module = string.match(entry, "^([^%.]+)%.luau$")
			if module ~= nil then
				node(module, at, fs.readFile(`{dir}/{entry}`))
			end
		end
	end
	return at
end

local function fromInstance(instance: any, parent: Node?): Node
	local at = node(instance.Name, parent, if instance.ClassName == "ModuleScript" then instance.Source else nil)
	for _, child in instance:GetChildren() do
		fromInstance(child, at)
	end
	return at
end

-- One hash over every module, the same for a folder and the model built from it.
local function identify(root: Node): string
	local lines = {}
	local function walk(at: Node, path: string)
		if sources[at] ~= nil then
			table.insert(lines, `{path} {serde.hash("sha256", sources[at])}`)
		end
		for key, child in at do
			if key ~= "Parent" and key ~= "Name" then
				walk(child, `{path}/{key}`)
			end
		end
	end
	walk(root, "Celer")
	table.sort(lines)
	return serde.hash("sha256", table.concat(lines, "\n"))
end

function Source.read(path: string): Copy
	local root: Node
	if fs.isDir(path) then
		root = fromFolder(path, "Celer", nil)
	elseif fs.isFile(path) and string.match(path, "%.rbxmx?$") then
		local instances = roblox.deserializeModel(fs.readFile(path))
		if #instances ~= 1 then
			error(`{path} holds {#instances} instances, not one Celer module`, 0)
		end
		root = fromInstance(instances[1], nil)
	else
		error(`no Celer source folder or .rbxm model at {path}`, 0)
	end
	if sources[root] == nil or root.Protocol == nil or root.Schema == nil then
		error(`{path} is not Celer: expected its init, Protocol and Schema modules`, 0)
	end
	return { root = root, path = path, hash = identify(root) }
end

-- The globals a module sees: Roblox's datatypes, then the caller's.
function Source.environment(globals: { [string]: any }): { [string]: any }
	local env: { [string]: any } = {}
	for key, value in roblox :: any do
		env[key] = value
	end
	for key, value in globals do
		env[key] = value
	end
	return env
end

-- Runs a fresh instance of the copy and returns what its init module returns.
function Source.run(copy: Copy, globals: { [string]: any }): any
	local loaded: { [Node]: any } = {}
	local function load(at: Node): any
		if loaded[at] ~= nil then
			return loaded[at]
		end
		local source = sources[at]
		if source == nil then
			error(`{copy.path}: {tostring(at.Name)} is not a module`, 0)
		end
		local env = Source.environment(globals)
		env.script = at
		env.require = load
		loaded[at] = luau.load(source, { debugName = `Celer.{at.Name}`, environment = env })()
		return loaded[at]
	end
	return load(copy.root)
end

return Source
