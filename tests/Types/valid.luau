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

type Row = { id: number, pos: Vector3 }
local Rows = Celer:register("Rows", Data.view({ id = Data.NumberU8, pos = Data.Vector3F32 })) :: Celer.Event<Celer.View<Row>>

local srvEv = Celer:register("SrvEv", Data.NumberU8) :: Celer.ServerEvent<number>
local cliEv = Celer:register("CliEv", Data.NumberU8) :: Celer.ClientEvent<number>
local srvFn = Celer:register("SrvFn", Data.String):Response(Data.Boolean) :: Celer.ServerFunction<(string), (boolean)>
local cliFn = Celer:register("CliFn", Data.String):Response(Data.Boolean) :: Celer.ClientFunction<(string), (boolean)>

local function server(player: Player)
	Move.OnServerEvent:Connect(function(from: Player, position: Vector3, flags: number)
		print(from.Name, position.X + flags)
	end)
	Move:FireClient(player, Vector3.zero, 1)
	Move:FireClients({ player }, Vector3.zero, 1)
	Move:FireAllClients(Vector3.zero, 1)
	Move:FireAllExcept(player, Vector3.zero, 1)
	Move:SetRateLimit(60, 1)
	srvEv:FireClient(player, 1)
	srvEv.OnServerEvent:Connect(function(from: Player, n: number)
		print(from.Name, n)
	end)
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
	local srvRes = srvFn:TryInvokeClient(player, "hi")
	if srvRes.Success then
		print(srvRes:Unpack())
	end
end

local function client()
	local connection = Move.OnClientEvent:Connect(function(position: Vector3, flags: number)
		print(position.Y + flags)
	end)
	connection:Disconnect()
	Move:FireServer(Vector3.zero, 2)
	cliEv:FireServer(2)
	cliEv.OnClientEvent:Connect(function(n: number)
		print(n)
	end)
	Input:FireServer(120, -3, { jump = true })
	Rows.OnClientEvent:Connect(function(view: Celer.View<Row>)
		for i, id, pos in view:each("id", "pos") do
			print(i, id + 1, (pos :: Vector3).X)
		end
		local nextRow = view:each("id")
		local index: number?, id = nextRow()
		print(index, id, view:toTable(1).pos.X)
	end)
	local position, flags = Move.OnClientEvent:Wait()
	print(position.Z + flags)
	Ask:SetResponseTimeout(5)
	local ok: boolean = Ask:InvokeServer("hi")
	print(ok)
	local result: Celer.InvokeResult<boolean> = Ask:TryInvokeServer("hi")
	if result.Success then print(result:Unpack()) end
	local cliRes = cliFn:TryInvokeServer("hi")
	if cliRes.Success then print(cliRes:Unpack()) end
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
	local named = Celer:measure("Move", Vector3.zero, 1)
	local other: Celer.Measurement = Celer:measureSchema({ Data.String }, { "a", "b" })
	if named.Success and other.Success then
		print(named.Bytes, other.InstanceCount, other.Type, other.OwnBytes)
	end
	local cfg: Celer.Config = Celer.Config
	cfg.KeepSchemas = true
	cfg.MaxBytesPerFrame = nil
	cfg.CompiledCodecs = { _format = 1, structs = {} }
	cfg.CompiledCodecs = nil
	local st: Celer.Stats = Celer:stats()
	local lastError: string? = st.LastDecodeError
	print(lastError, st.DecodeErrors, st.FrameCapDrops, st.UnknownEventDrops, st.RateLimited, st.EarlyDrops, st.InvokeTimeouts)
end

return { server, client, measure }
