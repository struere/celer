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

-- Public types. Luau cannot derive argument types from schema values, so annotate
-- at registration:
--	local Move = Celer:register("Move", Data.Vector3F32, Data.NumberU8) :: Celer.Event<Vector3, number>
--	local Ask = Celer:register("Ask", Data.String):Response(Data.Boolean) :: Celer.Function<(string), (boolean)>

export type Connection = {
	Connected: boolean,
	Disconnect: (self: Connection) -> (),
}

export type Signal<A...> = {
	Connect: (self: Signal<A...>, callback: (A...) -> ()) -> Connection,
	ConnectAsync: (self: Signal<A...>, callback: (A...) -> ()) -> Connection,
	Once: (self: Signal<A...>, callback: (A...) -> ()) -> Connection,
	Wait: (self: Signal<A...>) -> A...,
}

export type Config = Config.Config

export type Stats = {
	DecodeErrors: number,
	LastDecodeError: string?,
	FrameCapDrops: number,
	UnknownEventDrops: number,
	RateLimited: number,
	EarlyDrops: number,
	InvokeTimeouts: number,
}

export type ServerEvent<A...> = {
	OnServerEvent: Signal<(Player, A...)>,
	FireClient: (self: ServerEvent<A...>, player: Player, A...) -> (),
	FireClients: (self: ServerEvent<A...>, players: { Player }, A...) -> (),
	FireAllClients: (self: ServerEvent<A...>, A...) -> (),
	FireAllExcept: (self: ServerEvent<A...>, except: Player, A...) -> (),
	SetRateLimit: (self: ServerEvent<A...>, maxCalls: number?, windowSeconds: number?) -> ServerEvent<A...>,
	Unreliable: (self: ServerEvent<A...>) -> ServerEvent<A...>,
}

export type ClientEvent<A...> = {
	OnClientEvent: Signal<A...>,
	FireServer: (self: ClientEvent<A...>, A...) -> (),
	Unreliable: (self: ClientEvent<A...>) -> ClientEvent<A...>,
}

export type Event<A...> = {
	-- server
	OnServerEvent: Signal<(Player, A...)>,
	FireClient: (self: Event<A...>, player: Player, A...) -> (),
	FireClients: (self: Event<A...>, players: { Player }, A...) -> (),
	FireAllClients: (self: Event<A...>, A...) -> (),
	FireAllExcept: (self: Event<A...>, except: Player, A...) -> (),
	SetRateLimit: (self: Event<A...>, maxCalls: number?, windowSeconds: number?) -> Event<A...>,
	-- client
	OnClientEvent: Signal<A...>,
	FireServer: (self: Event<A...>, A...) -> (),
	-- both
	Unreliable: (self: Event<A...>) -> Event<A...>,
}

-- Why a TryInvoke failed: no reply in time, the invoked player left (server
-- only), or the other side could not answer (callback error or missing,
-- unencodable result, event refused for a schema mismatch).
export type InvokeFailure = "Timeout" | "PlayerLeft" | "RemoteFailed"

-- A TryInvoke that got a reply. `Count` is the number of results (fixed by the
-- Response schema, nils included); `Unpack` returns them.
export type InvokeSuccess<R...> = {
	Success: true,
	Count: number,
	Unpack: (self: InvokeSuccess<R...>) -> R...,
}

export type InvokeFailed = {
	Success: false,
	Reason: InvokeFailure,
}

-- Check `Success` before using the results:
--	local result = Ask:TryInvokeServer("hi")
--	if result.Success then print(result:Unpack()) else warn(result.Reason) end
export type InvokeResult<R...> = InvokeSuccess<R...> | InvokeFailed

export type ServerFunction<A..., R...> = {
	OnServerInvoke: ((player: Player, A...) -> R...)?,
	InvokeClient: (self: ServerFunction<A..., R...>, player: Player, A...) -> R...,
	TryInvokeClient: (self: ServerFunction<A..., R...>, player: Player, A...) -> InvokeResult<R...>,
	SetRateLimit: (self: ServerFunction<A..., R...>, maxCalls: number?, windowSeconds: number?) -> ServerFunction<A..., R...>,
	SetResponseTimeout: (self: ServerFunction<A..., R...>, seconds: number) -> ServerFunction<A..., R...>,
}

export type ClientFunction<A..., R...> = {
	OnClientInvoke: ((A...) -> R...)?,
	InvokeServer: (self: ClientFunction<A..., R...>, A...) -> R...,
	TryInvokeServer: (self: ClientFunction<A..., R...>, A...) -> InvokeResult<R...>,
	SetResponseTimeout: (self: ClientFunction<A..., R...>, seconds: number) -> ClientFunction<A..., R...>,
}

export type Function<A..., R...> = {
	-- server
	OnServerInvoke: ((player: Player, A...) -> R...)?,
	InvokeClient: (self: Function<A..., R...>, player: Player, A...) -> R...,
	TryInvokeClient: (self: Function<A..., R...>, player: Player, A...) -> InvokeResult<R...>,
	SetRateLimit: (self: Function<A..., R...>, maxCalls: number?, windowSeconds: number?) -> Function<A..., R...>,
	-- client
	OnClientInvoke: ((A...) -> R...)?,
	InvokeServer: (self: Function<A..., R...>, A...) -> R...,
	TryInvokeServer: (self: Function<A..., R...>, A...) -> InvokeResult<R...>,
	-- both
	SetResponseTimeout: (self: Function<A..., R...>, seconds: number) -> Function<A..., R...>,
}

-- A schema value: a `Data` entry, a constructor result, or a table schema.
export type Schema = any

export type Data = {
	NumberU8: Schema,
	NumberU16: Schema,
	NumberU32: Schema,
	NumberI8: Schema,
	NumberI16: Schema,
	NumberI32: Schema,
	VarUInt32: Schema,
	VarInt32: Schema,
	NumberF16: Schema,
	NumberF32: Schema,
	NumberF64: Schema,
	Boolean: Schema,
	String: Schema,
	Buffer: Schema,
	Instance: Schema,
	EnumItem: Schema,
	Vector2F16: Schema,
	Vector2F32: Schema,
	Vector3F16: Schema,
	Vector3F32: Schema,
	CFrameF16: Schema,
	CFrameF32: Schema,
	Color3: Schema,
	Color3F32: Schema,
	BrickColor: Schema,
	UDim: Schema,
	UDim2: Schema,
	NumberRange: Schema,
	Rect: Schema,
	Vector3int16: Schema,
	Vector2int16: Schema,
	Region3int16: Schema,
	Faces: Schema,
	Axes: Schema,
	Any: Schema,
	optional: (inner: Schema) -> Schema,
	oneOf: (...Schema) -> Schema,
	-- `enums` is checked when called: a { Enum } type would refuse { Enum.KeyCode }.
	any: (options: { enums: { any }?, unsupported: ("error" | "nil")? }) -> Schema,
	literal: (...any) -> Schema,
	flags: (...string) -> Schema,
	fixed: (min: number, max: number, bits: number?) -> Schema,
	string: (maxLength: number) -> Schema,
	buffer: (maxLength: number) -> Schema,
	array: (element: Schema, maxLength: number, minLength: number?) -> Schema,
	map: (key: Schema, value: Schema, maxLength: number) -> Schema,
	tuple: (...Schema) -> Schema,
	union: (tagField: string, variants: { [string]: Schema }) -> Schema,
	columns: (struct: Schema, maxLength: number?) -> Schema,
	refilled: (schema: Schema) -> Schema,
	view: (struct: Schema, maxLength: number?) -> Schema,
}

-- The object a `Data.view` argument decodes to.
export type View<T> = {
	len: (self: View<T>) -> number,
	get: (self: View<T>, index: number, field: string) -> any,
	-- `for i, x, y in view:each("x", "y") do`
	each: (self: View<T>, ...string) -> (() -> (number?, ...any)),
	readInto: (self: View<T>, index: number, into: T) -> T,
	toTable: (self: View<T>, index: number) -> T,
}

-- One part of a measured value. The same field of every array item or map entry
-- is added up, `Count` times in all.
export type MeasuredField = {
	Name: string,
	Type: string,
	Bytes: number,
	Count: number,
	-- Bytes that are in none of `Fields`: tags, lengths and the field's map key.
	OwnBytes: number,
	Fields: { MeasuredField }?,
}

-- Result of `Celer:measure` and `Celer:measureSchema`. Check `Success` to
-- narrow to fields (`MeasurementOk`) or `Reason` (`MeasurementFailed`).
export type MeasurementOk = {
	Success: true,
	Reason: nil,
	Name: string,
	Bytes: number,
	FixedBytes: number,
	VariableBytes: number,
	InstanceCount: number,
	Fields: { MeasuredField },
	-- Where the bytes go; they add up to `Bytes`. nil when the schema is not known.
	Values: number?,
	Tags: number?,
	Lengths: number?,
	Keys: number?,
	Strings: { { Text: string, Count: number, Bytes: number } }?,
	-- nil from `measure`; set by `measureSchema`.
	Type: string?,
	OwnBytes: number?,
	-- nil from `measureSchema`.
	Framing: { Packet: number, Call: number, Limit: number, Fits: boolean }?,
	Format: (self: Measurement, depth: number?) -> string,
}

export type MeasurementFailed = {
	Success: false,
	Reason: string,
	Name: string,
	Format: (self: Measurement, depth: number?) -> string,
}

export type Measurement = MeasurementOk | MeasurementFailed

-- Schema.Data is filled by a loop, so its fields are declared here for checking
-- and autocomplete.
local data: Data = Schema.Data :: any

local cfg: Config = Config :: any

local Celer = {
	VERSION = "0.3.6",
	Data = data,
	Config = cfg,
}
Celer._Schema = Schema
Celer._Codecs = Codecs
Celer._Compiler = Compiler
Celer._Signal = Signal
Celer._Queue = Queue

local runtime: any = nil
if type(game) ~= "nil" then
	-- A package that is cloned (one per player's PlayerGui, say) sets this
	-- attribute on the module before requiring it, on both sides. That copy then
	-- keeps its remotes inside itself instead of in ReplicatedStorage, so copies
	-- do not collide and the remotes go when the copy is destroyed.
	local module: any = script
	local ownRemotes = type(module.GetAttribute) == "function" and module:GetAttribute("CelerLocalRemotes") == true
	runtime = Protocol.createRuntime(game, if ownRemotes then module else nil)
	Celer._runtime = runtime
end

function Celer:register(name: string, ...: Schema): any
	if runtime == nil then
		error("Celer: Roblox DataModel (game) is required to register events", 2)
	end
	local ev, problem = Protocol.tryRegister(runtime, name, ...)
	if problem ~= nil then
		error(problem, 2)
	end
	return ev
end

function Celer:flush()
	if runtime == nil then
		error("Celer: Roblox DataModel (game) is required to flush queues", 2)
	end
	Protocol.flush(runtime)
end

-- What a call would cost on the wire, without sending it. The module is loaded
-- the first time one of these is used.
function Celer:measure(event: any, ...: any): Measurement
	if runtime == nil then
		error("Celer: Roblox DataModel (game) is required to measure events", 2)
	end
	local measurement, problem = (require(script.Measure) :: any).event(runtime, event, ...)
	if problem ~= nil then
		error(problem, 2)
	end
	return measurement
end

function Celer:measureSchema(schema: Schema, value: any): Measurement
	local measure = require(script.Measure) :: any
	local ok, measurement = pcall(measure.schema, schema, value)
	if not ok then
		error(measurement, 2)
	end
	return measurement
end

function Celer:stats(): Stats
	if runtime == nil then
		error("Celer: Roblox DataModel (game) is required to read stats", 2)
	end
	return Protocol.stats(runtime)
end

return Celer
