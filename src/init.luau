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
	optional: (inner: Schema) -> Schema,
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
	readInto: (self: View<T>, index: number, into: T) -> T,
	toTable: (self: View<T>, index: number) -> T,
}

-- Schema.Data is filled by a loop, so its fields are declared here for checking
-- and autocomplete.
local data: Data = Schema.Data :: any

local Celer = {
	VERSION = "0.1.2",
	Data = data,
}

Celer.Config = Config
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
