-- Run from the repository root: lune run tools/tests/release.spec.luau
local fs = require("@lune/fs")
local roblox = require("@lune/roblox")

local Release = require("../lib/release")
local Toolchain = require("../lib/toolchain")

local DIR = Toolchain.scratch("build/tool-tests/release")
fs.writeDir(`{DIR}/src/Sub`)
fs.writeFile(`{DIR}/src/init.luau`, "return 1\r\n")
fs.writeFile(`{DIR}/src/Sub/Leaf.luau`, "return 2\n")
fs.writeFile(`{DIR}/src/b.spec.luau`, "")
fs.writeFile(`{DIR}/src/Sub/a.spec.luau`, "")

local specs = Release.specs(`{DIR}/src`)
assert(table.concat(specs, " ") == `{DIR}/src/Sub/a.spec.luau {DIR}/src/b.spec.luau`, "specs are found at any depth")
assert(not pcall(Release.expectedTree, `{DIR}/src`, "Pkg"), "an unexpected kind of file is refused")
fs.removeFile(`{DIR}/src/b.spec.luau`)
fs.removeFile(`{DIR}/src/Sub/a.spec.luau`)

local expected = Release.expectedTree(`{DIR}/src`, "Pkg")

local function script(name: string, source: string, parent: any?): any
	local module = roblox.Instance.new("ModuleScript") :: any
	module.Name = name
	module.Source = source
	module.Parent = parent
	return module
end

local function failures(mutate: (root: any, sub: any, leaf: any) -> ()): string
	local root = script("Pkg", "return 1\n")
	local sub = roblox.Instance.new("Folder") :: any
	sub.Name = "Sub"
	sub.Parent = root
	local leaf = script("Leaf", "return 2\n", sub)
	mutate(root, sub, leaf)
	local path = `{DIR}/model.rbxm`
	fs.writeFile(path, roblox.serializeModel({ root }))
	return table.concat(Release.compareModel(path, expected), "\n")
end

local function fails(text: string, mutate: (root: any, sub: any, leaf: any) -> ())
	local found = failures(mutate)
	assert(string.find(found, text, 1, true), `expected "{text}" in:\n{found}`)
end

assert(failures(function() end) == "", "a matching model passes")
fails("Pkg/Sub/Leaf: source differs", function(_, _, leaf)
	leaf.Source = "return 3\n"
end)
fails("Pkg/Sub/Leaf: missing", function(_, _, leaf)
	leaf.Parent = nil
end)
fails("Pkg/Stale: not in the source tree", function(root)
	script("Stale", "return 0\n", root)
end)
fails("Pkg/Sub: is a ModuleScript", function(root, sub, leaf)
	sub.Parent = nil
	leaf.Parent = script("Sub", "", root)
end)
fails("appears twice", function(_, sub)
	script("Leaf", "return 2\n", sub)
end)

-- The pins the pipeline enforces.
assert(string.match(Toolchain.pinned("lune"), "^%d+%.%d+%.%d+$"), "lune is pinned")
assert(string.match(Toolchain.pinned("luau-lsp"), "^%d+%.%d+%.%d+$"), "luau-lsp is pinned")
assert(not pcall(Toolchain.pinned, "absent-tool"), "an unpinned tool is refused")

-- CI installs the same versions.
local ci = fs.readFile(".github/workflows/ci.yml")
for variable, tool in { LUNE = "lune", DARKLUA = "darklua", ARGON = "argon", LUAU_LSP = "luau-lsp" } do
	local version = string.match(ci, `\n%s*{variable}_VERSION: "([^"]+)"`)
	assert(version == Toolchain.pinned(tool), `.github/workflows/ci.yml {variable}_VERSION must match rokit.toml`)
end

-- Release version strings stay aligned across source, README, SCHEMA_CHECK, and CHANGELOG.
local initSrc = fs.readFile("src/init.luau")
local version = assert(string.match(initSrc, 'VERSION%s*=%s*"([^"]+)"'), "src/init.luau must define VERSION")
local readme = fs.readFile("README.md")
assert(string.find(readme, `releases/tag/v{version}`, 1, true), `README.md release link must reference v{version}`)
local schemaCheckDoc = fs.readFile("docs/SCHEMA_CHECK.md")
assert(string.find(schemaCheckDoc, `Celer {version}`, 1, true), `docs/SCHEMA_CHECK.md sample output must show Celer {version}`)
local changelog = (string.gsub(fs.readFile("CHANGELOG.md"), "\r\n", "\n"))
local topHeading = assert(string.match(changelog, "\n(## [^\n]+)"), "CHANGELOG.md must have a top section heading")
if topHeading ~= "## Unreleased" then
	assert(
		string.sub(topHeading, 1, #version + 6) == `## {version} - `,
		`CHANGELOG.md top section '{topHeading}' must match '## {version} - ...'`
	)
end

fs.removeDir(DIR)
print("release spec passed")
