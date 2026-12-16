local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local Net = require(game:GetService("ReplicatedStorage").Net)
local Rules = require(game:GetService("ReplicatedStorage").Net.Rules)

local state = require(script.PlayerState)(Net, Rules, Players)
RunService.PreSimulation:Connect(state.step)
