--!strict
-- Each marked line must be reported by the type checker.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Celer = require(ReplicatedStorage.Celer)
local Data = Celer.Data

local Move = Celer:register("Move", Data.Vector3F32, Data.NumberU8) :: Celer.Event<Vector3, number>
local Ask = Celer:register("Ask", Data.String):Response(Data.Boolean) :: Celer.Function<(string), (boolean)>
local SrvOnly = Celer:register("SrvOnly", Data.NumberU8) :: Celer.ServerEvent<number>
local CliOnly = Celer:register("CliOnly", Data.NumberU8) :: Celer.ClientEvent<number>
local Rows = Celer:register("Rows", Data.view({ id = Data.NumberU8 })) :: Celer.Event<Celer.View<{ id: number }>>

local function wrong(player: Player)
	Move:FireServer("not a vector", 1) -- error: argument type
	Move:FireClient(Vector3.zero, 1) -- error: missing player
	Move.OnClientEvent:Connect(function(_position: string, _flags: number) end) -- error: listener type
	local text: string = Ask:InvokeServer("hi") -- error: response type
	Ask:InvokeServer(5) -- error: argument type
	local _nope = Data.NumberU9 -- error: unknown schema
	Data.flags("jump", 1) -- error: flag names must be strings
	Ask:TryInvokeClient(player, 5) -- error: argument type
	local result = Ask:TryInvokeServer("hi")
	if result.Success then
		local bad: string = result:Unpack() -- error: response type
		print(bad)
	else
		result:Unpack() -- error: failed invokes have no results
	end
	Celer:measureSchema(Data.String, "a"):Format("deep") -- error: depth is a number
	local rep = Celer:measureSchema(Data.String, "a")
	print(rep.Bytes) -- error: Measurement must check Success before reading Bytes
	if rep.Success then
		local r: string = rep.Reason -- error: succeeded Measurement has nil Reason
		print(r)
	else
		print(rep.Bytes) -- error: failed Measurement has no Bytes
	end
	CliOnly:FireClient(player, 1) -- error: ClientEvent has no FireClient
	SrvOnly:FireServer(1) -- error: ServerEvent has no FireServer
	Celer.Config.NoSuchField = 1 -- error: unknown Config field
	Celer.Config.CompiledCodecs = "bad" -- error: CompiledCodecs must be table or nil
	Rows.OnClientEvent:Connect(function(view)
		view:each(1) -- error: field names must be strings
	end)
	print(text, player)
end

return wrong
