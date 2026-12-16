--!optimize 2
-- Default runtime configuration for Celer.

export type Config = {
	MaxStringLength: number,
	MaxBufferLength: number,
	MaxArrayLength: number,
	MaxMapLength: number,
	MaxInstancesPerPacket: number,
	MaxPacketSize: number,
	MaxUnreliablePacketSize: number,
	MaxCallsPerFrame: number,
	MaxBytesPerFrame: number?,
	MaxEarlyQueueSeconds: number,
	-- Client early-call budgets, each applied to its own channel. Packets past
	-- either budget are dropped, newest first.
	MaxEarlyReliablePackets: number,
	MaxEarlyReliableBytes: number,
	MaxEarlyUnreliablePackets: number,
	MaxEarlyUnreliableBytes: number,
	-- Seconds a client register waits for the server's event id; nil waits forever.
	ClientRegisterTimeout: number?,
	DefaultResponseTimeout: number,
	InitialQueueCapacity: number,
	LargeBufferThreshold: number,
	IdleReleaseFrames: number,
	FastPathMode: "auto" | "string" | "loop",
	BoolDecodeMode: "auto" | "rows" | "btest",
	BoolEncodeMode: "auto" | "tree" | "branch",
	U8EncodeMode: "auto" | "char" | "lut" | "loop",
	MaxSchemaDepth: number,
	-- Values one Data.Any argument may hold, counting tables and their contents.
	MaxAnyNodes: number,
	-- Keeps every schema registered from here on, so that Celer:measure can name the
	-- fields inside an argument.
	KeepSchemas: boolean,
	-- What a module written by tools/gen_codecs.luau returns: struct codecs with
	-- their field names compiled in. Schemas it does not hold use the runtime codecs.
	-- The wire format is the same, so each side may set it or not.
	CompiledCodecs: { [string]: any }?,
}

local Config: Config = {
	MaxStringLength = 16384,
	MaxBufferLength = 32768,
	MaxArrayLength = 8192,
	MaxMapLength = 4096,
	MaxInstancesPerPacket = 256,
	MaxPacketSize = 65536,
	MaxUnreliablePacketSize = 900,
	MaxCallsPerFrame = 1024,
	MaxBytesPerFrame = nil,
	MaxEarlyQueueSeconds = 10,
	MaxEarlyReliablePackets = 512,
	MaxEarlyReliableBytes = 4194304,
	MaxEarlyUnreliablePackets = 256,
	MaxEarlyUnreliableBytes = 262144,
	ClientRegisterTimeout = nil,
	DefaultResponseTimeout = 10,
	InitialQueueCapacity = 256,
	LargeBufferThreshold = 4096,
	IdleReleaseFrames = 2,
	FastPathMode = "auto",
	BoolDecodeMode = "auto",
	BoolEncodeMode = "auto",
	U8EncodeMode = "auto",
	MaxSchemaDepth = 32,
	MaxAnyNodes = 8192,
	KeepSchemas = false,
	CompiledCodecs = nil,
}

local VALID_KEYS: { [any]: boolean } = {
	MaxStringLength = true,
	MaxBufferLength = true,
	MaxArrayLength = true,
	MaxMapLength = true,
	MaxInstancesPerPacket = true,
	MaxPacketSize = true,
	MaxUnreliablePacketSize = true,
	MaxCallsPerFrame = true,
	MaxBytesPerFrame = true,
	MaxEarlyQueueSeconds = true,
	MaxEarlyReliablePackets = true,
	MaxEarlyReliableBytes = true,
	MaxEarlyUnreliablePackets = true,
	MaxEarlyUnreliableBytes = true,
	ClientRegisterTimeout = true,
	DefaultResponseTimeout = true,
	InitialQueueCapacity = true,
	LargeBufferThreshold = true,
	IdleReleaseFrames = true,
	FastPathMode = true,
	BoolDecodeMode = true,
	BoolEncodeMode = true,
	U8EncodeMode = true,
	MaxSchemaDepth = true,
	MaxAnyNodes = true,
	KeepSchemas = true,
	CompiledCodecs = true,
}

setmetatable(Config :: any, {
	__newindex = function(t: any, key: any, value: any)
		if not VALID_KEYS[key] then
			error(`Celer: unknown Config field '{tostring(key)}'`, 2)
		end
		rawset(t, key, value)
	end,
})

return Config
