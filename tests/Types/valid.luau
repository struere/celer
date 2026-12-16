--!strict
-- Correct use of the public types. Must produce no errors.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Celer = require(ReplicatedStorage.Celer)
local Data = Celer.Data

local Move = Celer:register("Move", Data.Vector3F32, Data.NumberU8) :: Celer.Event<Vector3, number>
local Ask = Celer:register("Ask", Data.String):Response(Data.Boolean) :: Celer.Function<(string), (boolean)>
local Input = Celer:register("Input", Data.VarUInt32, Data.VarInt32, Data.flags("jump", "sprint"))
	:: Celer.Event<number, number, { [string]: boolean }>
local Bridge = Celer:register("Bridge", Data.Any, Data.oneOf(Data.NumberU8, Data.string(16), Data.Any)) :: Celer.Event<any, any>
local Forward = Celer:register("Forward", Data.any({ enums = { Enum.KeyCode }, unsupported = "nil" })) :: Celer.Event<any>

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
	local result = Ask:TryInvokeClient(player, "hi")
	if result.Success then
		local value: boolean = result:Unpack()
		print(result.Count, value)
	else
		local reason: Celer.InvokeFailure = result.Reason
		warn(reason)
	end
end

local function client()
	local connection = Move.OnClientEvent:Connect(function(position: Vector3, flags: number)
		print(position.Y + flags)
	end)
	connection:Disconnect()
	Move:FireServer(Vector3.zero, 2)
	Input:FireServer(120, -3, { jump = true })
	local position, flags = Move.OnClientEvent:Wait()
	print(position.Z + flags)
	Ask:SetResponseTimeout(5)
	local ok: boolean = Ask:InvokeServer("hi")
	print(ok)
	local result: Celer.InvokeResult<boolean> = Ask:TryInvokeServer("hi")
	if result.Success then print(result:Unpack()) end
	Celer:flush()
end

local function measure()
	local report = Celer:measure(Move, Vector3.zero, 1)
	if report.Success then
		local bytes: number = report.Bytes
		for _, field in report.Fields do
			print(field.Name, field.Bytes + field.OwnBytes, field.Count)
		end
		if report.Framing and not report.Framing.Fits then
			warn(bytes, report.Framing.Limit)
		end
		print(report:Format(), report:Format(1))
	else
		warn(report.Reason)
	end
	local other: Celer.Measurement = Celer:measureSchema({ Data.String }, { "a", "b" })
	print(Celer:measure("Move", Vector3.zero, 1).Bytes, other.InstanceCount, other.Type, other.OwnBytes)
	Celer.Config.KeepSchemas = true
end

return { server, client, measure }
