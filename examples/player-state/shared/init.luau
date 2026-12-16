-- ReplicatedStorage.Net: require it on both sides. On a client this waits until
-- the server has registered the events.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Celer = require(ReplicatedStorage:WaitForChild("Celer") :: any)

return require(script.Declarations)(Celer)
