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
	MaxEarlyQueueSeconds: number,
	DefaultResponseTimeout: number,
	InitialQueueCapacity: number,
	LargeBufferThreshold: number,
	IdleReleaseFrames: number,
	FastPathMode: "auto" | "string" | "loop",
	BoolDecodeMode: "auto" | "rows" | "btest",
	BoolEncodeMode: "auto" | "tree" | "branch",
	U8EncodeMode: "auto" | "char" | "lut" | "loop",
	MaxSchemaDepth: number,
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
	MaxEarlyQueueSeconds = 10,
	DefaultResponseTimeout = 10,
	InitialQueueCapacity = 256,
	LargeBufferThreshold = 4096,
	IdleReleaseFrames = 2,
	FastPathMode = "auto",
	BoolDecodeMode = "auto",
	BoolEncodeMode = "auto",
	U8EncodeMode = "auto",
	MaxSchemaDepth = 32,
}

return Config
