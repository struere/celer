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
	FastPathMode: "auto" | "string" | "loop",
	BoolDecodeMode: "auto" | "rows" | "btest",
	MaxSchemaDepth: number,
}

local Config: Config = {
	MaxStringLength = 65535,
	MaxBufferLength = 65535,
	MaxArrayLength = 65535,
	MaxMapLength = 65535,
	MaxInstancesPerPacket = 65535,
	MaxPacketSize = 2_000_000,
	MaxUnreliablePacketSize = 900,
	MaxCallsPerFrame = 65535,
	MaxEarlyQueueSeconds = 10,
	DefaultResponseTimeout = 10,
	InitialQueueCapacity = 256,
	LargeBufferThreshold = 4096,
	FastPathMode = "auto",
	BoolDecodeMode = "auto",
	MaxSchemaDepth = 32,
}

return Config
