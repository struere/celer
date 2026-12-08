--!native
--!optimize 2
-- Celer: runtime-schema networking for Roblox.
-- MIT License, see LICENSE.

local Config = require(script.Config)
local Schema = require(script.Schema)
local Codecs = require(script.Codecs)
local Compiler = require(script.Compiler)

local Celer = {}

Celer.VERSION = "0.0.0"
Celer.Data = Schema.Data
Celer.Config = Config
Celer._Schema = Schema
Celer._Codecs = Codecs
Celer._Compiler = Compiler

return Celer
