--!native
--!optimize 2
-- Compiles single schemas and argument/response tuples into dedicated codecs.

local Config = require(script.Parent.Config)
local Codecs = require(script.Parent.Codecs)

local Compiler = {}

export type CompiledTuple = {
	argCount: number,
	fixedSize: number?,
	minSize: number,
	hasInstance: boolean,
	encode: (...any) -> number,
	decode: (buf: buffer, off: number, limit: number, instances: { any }?) -> (...any),
	codecs: { any },
}

-- Six to eight arguments are unrolled like fewer, in their own function so that
-- compileTuple stays well inside the limit on locals.
local function compileUnrolled6to8(
	argCount: number,
	codecs: { any },
	fixedSize: number?,
	minSize: number,
	hasInstance: boolean
): CompiledTuple
	if argCount == 6 then
		local e1, e2, e3, e4, e5, e6 =
			codecs[1].encode, codecs[2].encode, codecs[3].encode, codecs[4].encode, codecs[5].encode, codecs[6].encode
		local d1, d2, d3, d4, d5, d6 =
			codecs[1].decode, codecs[2].decode, codecs[3].decode, codecs[4].decode, codecs[5].decode, codecs[6].decode
		return {
			argCount = 6,
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			codecs = codecs,
			encode = function(
				buf: buffer,
				off: number,
				instances: { any },
				a1: any,
				a2: any,
				a3: any,
				a4: any,
				a5: any,
				a6: any
			): number
				local o1 = e1(buf, off, a1, instances)
				local o2 = e2(buf, o1, a2, instances)
				local o3 = e3(buf, o2, a3, instances)
				local o4 = e4(buf, o3, a4, instances)
				local o5 = e5(buf, o4, a5, instances)
				return e6(buf, o5, a6, instances)
			end,
			decode = function(
				buf: buffer,
				off: number,
				limit: number,
				instances: { any }?
			): (number, any, any, any, any, any, any)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				local v4, o4 = d4(buf, o3, limit, instances)
				local v5, o5 = d5(buf, o4, limit, instances)
				local v6, o6 = d6(buf, o5, limit, instances)
				return o6, v1, v2, v3, v4, v5, v6
			end,
		}
	elseif argCount == 7 then
		local e1, e2, e3, e4, e5, e6, e7 =
			codecs[1].encode, codecs[2].encode, codecs[3].encode, codecs[4].encode, codecs[5].encode, codecs[6].encode, codecs[7].encode
		local d1, d2, d3, d4, d5, d6, d7 =
			codecs[1].decode, codecs[2].decode, codecs[3].decode, codecs[4].decode, codecs[5].decode, codecs[6].decode, codecs[7].decode
		return {
			argCount = 7,
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			codecs = codecs,
			encode = function(
				buf: buffer,
				off: number,
				instances: { any },
				a1: any,
				a2: any,
				a3: any,
				a4: any,
				a5: any,
				a6: any,
				a7: any
			): number
				local o1 = e1(buf, off, a1, instances)
				local o2 = e2(buf, o1, a2, instances)
				local o3 = e3(buf, o2, a3, instances)
				local o4 = e4(buf, o3, a4, instances)
				local o5 = e5(buf, o4, a5, instances)
				local o6 = e6(buf, o5, a6, instances)
				return e7(buf, o6, a7, instances)
			end,
			decode = function(
				buf: buffer,
				off: number,
				limit: number,
				instances: { any }?
			): (number, any, any, any, any, any, any, any)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				local v4, o4 = d4(buf, o3, limit, instances)
				local v5, o5 = d5(buf, o4, limit, instances)
				local v6, o6 = d6(buf, o5, limit, instances)
				local v7, o7 = d7(buf, o6, limit, instances)
				return o7, v1, v2, v3, v4, v5, v6, v7
			end,
		}
	elseif argCount == 8 then
		local e1, e2, e3, e4, e5, e6, e7, e8 =
			codecs[1].encode, codecs[2].encode, codecs[3].encode, codecs[4].encode, codecs[5].encode, codecs[6].encode, codecs[7].encode, codecs[8].encode
		local d1, d2, d3, d4, d5, d6, d7, d8 =
			codecs[1].decode, codecs[2].decode, codecs[3].decode, codecs[4].decode, codecs[5].decode, codecs[6].decode, codecs[7].decode, codecs[8].decode
		return {
			argCount = 8,
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			codecs = codecs,
			encode = function(
				buf: buffer,
				off: number,
				instances: { any },
				a1: any,
				a2: any,
				a3: any,
				a4: any,
				a5: any,
				a6: any,
				a7: any,
				a8: any
			): number
				local o1 = e1(buf, off, a1, instances)
				local o2 = e2(buf, o1, a2, instances)
				local o3 = e3(buf, o2, a3, instances)
				local o4 = e4(buf, o3, a4, instances)
				local o5 = e5(buf, o4, a5, instances)
				local o6 = e6(buf, o5, a6, instances)
				local o7 = e7(buf, o6, a7, instances)
				return e8(buf, o7, a8, instances)
			end,
			decode = function(
				buf: buffer,
				off: number,
				limit: number,
				instances: { any }?
			): (number, any, any, any, any, any, any, any, any)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				local v4, o4 = d4(buf, o3, limit, instances)
				local v5, o5 = d5(buf, o4, limit, instances)
				local v6, o6 = d6(buf, o5, limit, instances)
				local v7, o7 = d7(buf, o6, limit, instances)
				local v8, o8 = d8(buf, o7, limit, instances)
				return o8, v1, v2, v3, v4, v5, v6, v7, v8
			end,
		}
	end
	error("Celer: unrolled codecs cover six to eight arguments")
end

function Compiler.compileType(schema: any, configOverride: any?): any
	local cfg = configOverride or Config
	local hints = Codecs.getHints(cfg)
	return Codecs.compile(schema, cfg, hints)
end

function Compiler.compileTuple(schemas: { any }, configOverride: any?): CompiledTuple
	local cfg = configOverride or Config
	local hints = Codecs.getHints(cfg)
	local argCount = #schemas
	local codecs = table.create(argCount)
	local fixedSize: number? = 0
	local minSize = 0
	local hasInstance = false

	for i = 1, argCount do
		local c = Codecs.compile(schemas[i], cfg, hints)
		codecs[i] = c
		if fixedSize ~= nil and c.fixedSize ~= nil then
			fixedSize += c.fixedSize
		else
			fixedSize = nil
		end
		minSize += c.minSize
		if c.hasInstance then
			hasInstance = true
		end
	end

	if argCount == 0 then
		return {
			argCount = 0,
			fixedSize = 0,
			minSize = 0,
			hasInstance = false,
			codecs = codecs,
			encode = function(_buf: buffer, off: number): number
				return off
			end,
			decode = function(_buf: buffer, off: number): number
				return off
			end,
		}
	elseif argCount == 1 then
		local e1 = codecs[1].encode
		local d1 = codecs[1].decode
		return {
			argCount = 1,
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			codecs = codecs,
			encode = function(buf: buffer, off: number, instances: { any }, a1: any): number
				return e1(buf, off, a1, instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (number, any)
				local v1, o1 = d1(buf, off, limit, instances)
				return o1, v1
			end,
		}
	elseif argCount == 2 then
		local e1, e2 = codecs[1].encode, codecs[2].encode
		local d1, d2 = codecs[1].decode, codecs[2].decode
		return {
			argCount = 2,
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			codecs = codecs,
			encode = function(buf: buffer, off: number, instances: { any }, a1: any, a2: any): number
				local o1 = e1(buf, off, a1, instances)
				return e2(buf, o1, a2, instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (number, any, any)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				return o2, v1, v2
			end,
		}
	elseif argCount == 3 then
		local e1, e2, e3 = codecs[1].encode, codecs[2].encode, codecs[3].encode
		local d1, d2, d3 = codecs[1].decode, codecs[2].decode, codecs[3].decode
		return {
			argCount = 3,
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			codecs = codecs,
			encode = function(buf: buffer, off: number, instances: { any }, a1: any, a2: any, a3: any): number
				local o1 = e1(buf, off, a1, instances)
				local o2 = e2(buf, o1, a2, instances)
				return e3(buf, o2, a3, instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (number, any, any, any)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				return o3, v1, v2, v3
			end,
		}
	elseif argCount == 4 then
		local e1, e2, e3, e4 = codecs[1].encode, codecs[2].encode, codecs[3].encode, codecs[4].encode
		local d1, d2, d3, d4 = codecs[1].decode, codecs[2].decode, codecs[3].decode, codecs[4].decode
		return {
			argCount = 4,
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			codecs = codecs,
			encode = function(buf: buffer, off: number, instances: { any }, a1: any, a2: any, a3: any, a4: any): number
				local o1 = e1(buf, off, a1, instances)
				local o2 = e2(buf, o1, a2, instances)
				local o3 = e3(buf, o2, a3, instances)
				return e4(buf, o3, a4, instances)
			end,
			decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (number, any, any, any, any)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				local v4, o4 = d4(buf, o3, limit, instances)
				return o4, v1, v2, v3, v4
			end,
		}
	elseif argCount == 5 then
		local e1, e2, e3, e4, e5 =
			codecs[1].encode, codecs[2].encode, codecs[3].encode, codecs[4].encode, codecs[5].encode
		local d1, d2, d3, d4, d5 =
			codecs[1].decode, codecs[2].decode, codecs[3].decode, codecs[4].decode, codecs[5].decode
		return {
			argCount = 5,
			fixedSize = fixedSize,
			minSize = minSize,
			hasInstance = hasInstance,
			codecs = codecs,
			encode = function(
				buf: buffer,
				off: number,
				instances: { any },
				a1: any,
				a2: any,
				a3: any,
				a4: any,
				a5: any
			): number
				local o1 = e1(buf, off, a1, instances)
				local o2 = e2(buf, o1, a2, instances)
				local o3 = e3(buf, o2, a3, instances)
				local o4 = e4(buf, o3, a4, instances)
				return e5(buf, o4, a5, instances)
			end,
			decode = function(
				buf: buffer,
				off: number,
				limit: number,
				instances: { any }?
			): (number, any, any, any, any, any)
				local v1, o1 = d1(buf, off, limit, instances)
				local v2, o2 = d2(buf, o1, limit, instances)
				local v3, o3 = d3(buf, o2, limit, instances)
				local v4, o4 = d4(buf, o3, limit, instances)
				local v5, o5 = d5(buf, o4, limit, instances)
				return o5, v1, v2, v3, v4, v5
			end,
		}
	elseif argCount <= 8 then
		return compileUnrolled6to8(argCount, codecs, fixedSize, minSize, hasInstance)
	end

	local encoders = table.create(argCount)
	local decoders = table.create(argCount)
	for i = 1, argCount do
		encoders[i] = codecs[i].encode
		decoders[i] = codecs[i].decode
	end
	local scratch = table.create(argCount)
	local function unpackAndClear(o: number, ...: any): (number, ...any)
		table.clear(scratch)
		return o, ...
	end

	return {
		argCount = argCount,
		fixedSize = fixedSize,
		minSize = minSize,
		hasInstance = hasInstance,
		codecs = codecs,
		encode = function(buf: buffer, off: number, instances: { any }, ...: any): number
			local o = off
			for i = 1, argCount do
				local v = select(i, ...)
				o = encoders[i](buf, o, v, instances)
			end
			return o
		end,
		decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (number, ...any)
			local o = off
			for i = 1, argCount do
				local v
				v, o = decoders[i](buf, o, limit, instances)
				scratch[i] = v
			end
			return unpackAndClear(o, table.unpack(scratch, 1, argCount))
		end,
	}
end

return Compiler
