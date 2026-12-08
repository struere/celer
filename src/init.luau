--!native
--!optimize 2
-- Celer: runtime-schema networking for Roblox.
-- MIT License, see LICENSE.

local Config = require(script.Config)
local Schema = require(script.Schema)
local Codecs = require(script.Codecs)
local Compiler = require(script.Compiler)
local Signal = require(script.Signal)
local Queue = require(script.Queue)
local Protocol = require(script.Protocol)

local Celer = {}

Celer.VERSION = "0.0.0"
Celer.Data = Schema.Data
Celer.Config = Config
Celer._Schema = Schema
Celer._Codecs = Codecs
Celer._Compiler = Compiler
Celer._Signal = Signal
Celer._Queue = Queue

local runtime: any = nil
if type(game) ~= "nil" then
	runtime = Protocol.createRuntime(game)
	Celer._runtime = runtime
end

function Celer:register(name: string, ...: any)
	if runtime == nil then
		error("Celer: Roblox DataModel (game) is required to register events")
	end
	return Protocol.register(runtime, name, ...)
end

function Celer:flush()
	if runtime == nil then
		error("Celer: Roblox DataModel (game) is required to flush queues")
	end
	Protocol.flush(runtime)
end

return Celer
