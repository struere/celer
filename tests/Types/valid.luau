--!strict
-- Correct use of the public types. Must produce no errors.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Celer = require(ReplicatedStorage.Celer)
local Data = Celer.Data

local Move = Celer:register("Move", Data.Vector3F32, Data.NumberU8) :: Celer.Event<Vector3, number>
local Ask = Celer:register("Ask", Data.String):Response(Data.Boolean) :: Celer.Function<(string), (boolean)>

local function server(player: Player)
	Move.OnServerEvent:Connect(function(from: Player, position: Vector3, flags: number)
		print(from.Name, position.X + flags)
	end)
	Move:FireClient(player, Vector3.zero, 1)
	Move:FireClients({ player }, Vector3.zero, 1)
	Move:FireAllClients(Vector3.zero, 1)
	Move:FireAllExcept(player, Vector3.zero, 1)
	Move:SetRateLimit(60, 1)
	Ask.OnServerInvoke = function(_from: Player, text: string): boolean
		return text == "hi"
	end
	local answer: boolean = Ask:InvokeClient(player, "hi")
	print(answer)
end

local function client()
	local connection = Move.OnClientEvent:Connect(function(position: Vector3, flags: number)
		print(position.Y + flags)
	end)
	connection:Disconnect()
	Move:FireServer(Vector3.zero, 2)
	local position, flags = Move.OnClientEvent:Wait()
	print(position.Z + flags)
	Ask:SetResponseTimeout(5)
	local ok: boolean = Ask:InvokeServer("hi")
	print(ok)
	Celer:flush()
end

return { server, client }
