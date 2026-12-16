--!native
--!optimize 2
-- Written by Celer's tools/gen_codecs.luau. Do not edit: run it again when the
-- declarations change. Set Celer.Config.CompiledCodecs to this module's result
-- before registering events.

local tableClone = table.clone
local tableCreate = table.create
local readu8 = buffer.readu8
local writeu8 = buffer.writeu8
local readu16 = buffer.readu16
local writeu16 = buffer.writeu16
local writeu32 = buffer.writeu32
local readstring = buffer.readstring
local bor = bit32.bor
local lshift = bit32.lshift
local stringByte = string.byte
local stringFind = string.find

local function slowClampU8(v: any, key: string): number
	if type(v) ~= "number" then
		error(`Celer: expected number for u8 field '{key}', got {typeof(v)}`)
	end
	if v ~= v then
		return 0
	end
	return math.clamp(v, 0, 255)
end

local U8_B0, U8_B1, U8_B2, U8_B3 = tableCreate(255), tableCreate(255), tableCreate(255), tableCreate(255)
for i = 0, 255 do
	U8_B0[i] = i
	U8_B1[i] = i * 256
	U8_B2[i] = i * 65536
	U8_B3[i] = i * 16777216
end

local structs: { [string]: any } = {}

do
	local function build_1(): any
		local template: { [string]: any } = {
			[""] = 0,
			["1st"] = 0,
			["a b"] = 0,
			["end"] = 0,
			["q\"\\\010\000{\195\169}`"] = 0,
			type = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeU8Struct(tagged: { [string]: any }?): any
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local v1 = val[""]
					if not (type(v1) == "number" and v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, "") end
					local v2 = val["1st"]
					if not (type(v2) == "number" and v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, "1st") end
					local v3 = val["a b"]
					if not (type(v3) == "number" and v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, "a b") end
					local v4 = val["end"]
					if not (type(v4) == "number" and v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, "end") end
					local v5 = val["q\"\\\010\000{\195\169}`"]
					if not (type(v5) == "number" and v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, "q\"\\\010\000{\195\169}`") end
					local v6 = val.type
					if not (type(v6) == "number" and v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, "type") end
					writeu8(buf, off, v1)
					writeu8(buf, off + 1, v2)
					writeu8(buf, off + 2, v3)
					writeu8(buf, off + 3, v4)
					writeu8(buf, off + 4, v5)
					writeu8(buf, off + 5, v6)
					return off + 6
				end,
				decode = function(buf: buffer, off: number, limit: number): (any, number)
					if off + 6 > limit then
						error("Celer: buffer underrun")
					end
					local out = tableClone(base)
					out[""] = readu8(buf, off)
					out["1st"] = readu8(buf, off + 1)
					out["a b"] = readu8(buf, off + 2)
					out["end"] = readu8(buf, off + 3)
					out["q\"\\\010\000{\195\169}`"] = readu8(buf, off + 4)
					out.type = readu8(buf, off + 5)
					return out, off + 6
				end,
			}
		end

		local function makeU8Array(maxArrayLen: number, minLen: number, hints: any): any
			local useLut = hints.useLutForU8StructEncode == true
			local function writeRowsNative(buf: buffer, o: number, val: { any }, n: number): number
				writeu16(buf, o, n)
				o += 2
				for i = 1, n do
					local item = val[i]
					local v1 = item[""]
					if not (v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, "") end
					local v2 = item["1st"]
					if not (v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, "1st") end
					local v3 = item["a b"]
					if not (v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, "a b") end
					local v4 = item["end"]
					if not (v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, "end") end
					local v5 = item["q\"\\\010\000{\195\169}`"]
					if not (v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, "q\"\\\010\000{\195\169}`") end
					local v6 = item.type
					if not (v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, "type") end
					writeu32(buf, o, bor(v1, lshift(v2, 8), lshift(v3, 16), lshift(v4, 24)))
					writeu16(buf, o + 4, bor(v5, lshift(v6, 8)))
					o += 6
				end
				return o
			end

			local function writeRowsLut(buf: buffer, o: number, val: { any }, n: number): number
				writeu16(buf, o, n)
				o += 2
				local b0, b1, b2, b3 = U8_B0, U8_B1, U8_B2, U8_B3
				local n4 = n - (n % 4)
				for i = 1, n4, 4 do
					local a, b, c, d = val[i], val[i + 1], val[i + 2], val[i + 3]
					writeu32(buf, o, b0[a[""]] + b1[a["1st"]] + b2[a["a b"]] + b3[a["end"]])
					writeu32(buf, o + 4, b0[a["q\"\\\010\000{\195\169}`"]] + b1[a.type] + b2[b[""]] + b3[b["1st"]])
					writeu32(buf, o + 8, b0[b["a b"]] + b1[b["end"]] + b2[b["q\"\\\010\000{\195\169}`"]] + b3[b.type])
					writeu32(buf, o + 12, b0[c[""]] + b1[c["1st"]] + b2[c["a b"]] + b3[c["end"]])
					writeu32(buf, o + 16, b0[c["q\"\\\010\000{\195\169}`"]] + b1[c.type] + b2[d[""]] + b3[d["1st"]])
					writeu32(buf, o + 20, b0[d["a b"]] + b1[d["end"]] + b2[d["q\"\\\010\000{\195\169}`"]] + b3[d.type])
					o += 24
				end
				for i = n4 + 1, n do
					local a = val[i]
					writeu32(buf, o, b0[a[""]] + b1[a["1st"]] + b2[a["a b"]] + b3[a["end"]])
					writeu16(buf, o + 4, b0[a["q\"\\\010\000{\195\169}`"]] + b1[a.type])
					o += 6
				end
				return o
			end

			local function writeChecked(buf: buffer, o: number, val: { any }, n: number): number
				for i = 1, n do
					local item = val[i]
					if type(item) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(item)}`)
					end
					local v1 = item[""]
					if not (type(v1) == "number" and v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, "") end
					local v2 = item["1st"]
					if not (type(v2) == "number" and v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, "1st") end
					local v3 = item["a b"]
					if not (type(v3) == "number" and v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, "a b") end
					local v4 = item["end"]
					if not (type(v4) == "number" and v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, "end") end
					local v5 = item["q\"\\\010\000{\195\169}`"]
					if not (type(v5) == "number" and v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, "q\"\\\010\000{\195\169}`") end
					local v6 = item.type
					if not (type(v6) == "number" and v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, "type") end
					writeu8(buf, o, v1)
					writeu8(buf, o + 1, v2)
					writeu8(buf, o + 2, v3)
					writeu8(buf, o + 3, v4)
					writeu8(buf, o + 4, v5)
					writeu8(buf, o + 5, v6)
					o += 6
				end
				return o
			end

			local function tryRows(buf: buffer, off: number, val: any, count: number?): (boolean, any)
				local n = count or rawlen(val)
				local ok, last = pcall(if useLut then writeRowsLut else writeRowsNative, buf, off, val, n)
				if ok or (type(last) == "string" and stringFind(last, "buffer access out of bounds", 1, true) ~= nil) then
					return ok, last
				end
				return pcall(writeChecked, buf, off + 2, val, n)
			end

			local function decodeLoop(buf: buffer, off: number, limit: number): ({ any }, number)
				if off + 2 > limit then
					error("Celer: buffer underrun")
				end
				local count = readu16(buf, off)
				if count < minLen then
					error(`Celer: decoded array length {count} is below minimum {minLen}`)
				end
				if count > maxArrayLen then
					error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
				end
				local o = off + 2
				if o + count * 6 > limit then
					error("Celer: buffer underrun")
				end
				local out = tableCreate(count)
				for i = 1, count do
					local row = tableClone(template)
					row[""] = readu8(buf, o)
					row["1st"] = readu8(buf, o + 1)
					row["a b"] = readu8(buf, o + 2)
					row["end"] = readu8(buf, o + 3)
					row["q\"\\\010\000{\195\169}`"] = readu8(buf, o + 4)
					row.type = readu8(buf, o + 5)
					out[i] = row
					o += 6
				end
				return out, o
			end

			local function decodeStrByte(buf: buffer, off: number, limit: number): ({ any }, number)
				if off + 2 > limit then
					error("Celer: buffer underrun")
				end
				local count = readu16(buf, off)
				if count < minLen then
					error(`Celer: decoded array length {count} is below minimum {minLen}`)
				end
				if count > maxArrayLen then
					error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
				end
				local o = off + 2
				if o + count * 6 > limit then
					error("Celer: buffer underrun")
				end
				if count == 0 then
					return {}, o
				end
				local out = tableCreate(count)
				local raw = readstring(buf, o, count * 6)
				local p = 1
				local n5 = count - (count % 5)
				for i = 1, n5, 5 do
					local a1, a2, a3, a4, a5, a6,
						b1, b2, b3, b4, b5, b6,
						c1, c2, c3, c4, c5, c6,
						d1, d2, d3, d4, d5, d6,
						e1, e2, e3, e4, e5, e6 = stringByte(raw, p, p + 29)
					local t1 = tableClone(template)
					t1[""] = a1; t1["1st"] = a2; t1["a b"] = a3; t1["end"] = a4; t1["q\"\\\010\000{\195\169}`"] = a5; t1.type = a6
					out[i] = t1
					local t2 = tableClone(template)
					t2[""] = b1; t2["1st"] = b2; t2["a b"] = b3; t2["end"] = b4; t2["q\"\\\010\000{\195\169}`"] = b5; t2.type = b6
					out[i + 1] = t2
					local t3 = tableClone(template)
					t3[""] = c1; t3["1st"] = c2; t3["a b"] = c3; t3["end"] = c4; t3["q\"\\\010\000{\195\169}`"] = c5; t3.type = c6
					out[i + 2] = t3
					local t4 = tableClone(template)
					t4[""] = d1; t4["1st"] = d2; t4["a b"] = d3; t4["end"] = d4; t4["q\"\\\010\000{\195\169}`"] = d5; t4.type = d6
					out[i + 3] = t4
					local t5 = tableClone(template)
					t5[""] = e1; t5["1st"] = e2; t5["a b"] = e3; t5["end"] = e4; t5["q\"\\\010\000{\195\169}`"] = e5; t5.type = e6
					out[i + 4] = t5
					p += 30
				end
				for i = n5 + 1, count do
					local t = tableClone(template)
					t[""], t["1st"], t["a b"], t["end"], t["q\"\\\010\000{\195\169}`"], t.type = stringByte(raw, p, p + 5)
					out[i] = t
					p += 6
				end
				return out, o + count * 6
			end

			return {
				sizeFn = function(val: any): (number?, boolean?, any)
					if type(val) == "table" then
						local n = #val
						if n >= minLen and n <= maxArrayLen then
							return 2 + n * 6, false, if getmetatable(val) == nil then tryRows else nil
						end
					end
					return nil, nil, nil
				end,
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for array, got {typeof(val)}`)
					end
					local n = #val
					if n < minLen then
						error(`Celer: array length {n} is below minimum {minLen}`)
					end
					if n > maxArrayLen then
						error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
					end
					local ok, last = tryRows(buf, off, val, n)
					if not ok then
						error(last, 0)
					end
					return last
				end,
				decode = if hints.useStrByteForU8StructDecode == true then decodeStrByte else decodeLoop,
			}
		end

		-- `_refKeys` is always empty here: a u8 holds nothing to let go of.
		local function makeU8Refilled(maxLen: number, minLen: number, hints: any, _refKeys: { string }?, _structMin: number?): any
			local useStrByte = hints.useStrByteForU8StructDecode == true
			local out: { any } = {}
			local items: { any } = {}
			local prevCount = 0
			local poolCap = 0
			local shrinkStreak = 0

			local function fillStrByte(buf: buffer, o: number, count: number)
				local raw = readstring(buf, o, count * 6)
				local p = 1
				local n5 = count - (count % 5)
				for i = 1, n5, 5 do
					local a1, a2, a3, a4, a5, a6,
						b1, b2, b3, b4, b5, b6,
						c1, c2, c3, c4, c5, c6,
						d1, d2, d3, d4, d5, d6,
						e1, e2, e3, e4, e5, e6 = stringByte(raw, p, p + 29)
					local t1 = items[i]
					if t1 == nil then t1 = tableClone(template); items[i] = t1 end
					t1[""] = a1; t1["1st"] = a2; t1["a b"] = a3; t1["end"] = a4; t1["q\"\\\010\000{\195\169}`"] = a5; t1.type = a6
					out[i] = t1
					local t2 = items[i + 1]
					if t2 == nil then t2 = tableClone(template); items[i + 1] = t2 end
					t2[""] = b1; t2["1st"] = b2; t2["a b"] = b3; t2["end"] = b4; t2["q\"\\\010\000{\195\169}`"] = b5; t2.type = b6
					out[i + 1] = t2
					local t3 = items[i + 2]
					if t3 == nil then t3 = tableClone(template); items[i + 2] = t3 end
					t3[""] = c1; t3["1st"] = c2; t3["a b"] = c3; t3["end"] = c4; t3["q\"\\\010\000{\195\169}`"] = c5; t3.type = c6
					out[i + 2] = t3
					local t4 = items[i + 3]
					if t4 == nil then t4 = tableClone(template); items[i + 3] = t4 end
					t4[""] = d1; t4["1st"] = d2; t4["a b"] = d3; t4["end"] = d4; t4["q\"\\\010\000{\195\169}`"] = d5; t4.type = d6
					out[i + 3] = t4
					local t5 = items[i + 4]
					if t5 == nil then t5 = tableClone(template); items[i + 4] = t5 end
					t5[""] = e1; t5["1st"] = e2; t5["a b"] = e3; t5["end"] = e4; t5["q\"\\\010\000{\195\169}`"] = e5; t5.type = e6
					out[i + 4] = t5
					p += 30
				end
				for i = n5 + 1, count do
					local t = items[i]
					if t == nil then t = tableClone(template); items[i] = t end
					t[""], t["1st"], t["a b"], t["end"], t["q\"\\\010\000{\195\169}`"], t.type = stringByte(raw, p, p + 5)
					out[i] = t
					p += 6
				end
			end

			return {
				decode = function(buf: buffer, off: number, limit: number): ({ any }, number)
					if off + 2 > limit then
						error("Celer: buffer underrun")
					end
					local count = readu16(buf, off)
					if count < minLen or count > maxLen then
						error(`Celer: decoded array length {count} out of range [{minLen}, {maxLen}]`)
					end
					local o = off + 2
					if o + count * 6 > limit then
						error("Celer: buffer underrun")
					end
					if useStrByte then
						if count > 0 then
							fillStrByte(buf, o, count)
							o += count * 6
						end
					else
						for i = 1, count do
							local row = items[i]
							if row == nil then
								row = tableClone(template)
								items[i] = row
							end
							row[""] = readu8(buf, o)
							row["1st"] = readu8(buf, o + 1)
							row["a b"] = readu8(buf, o + 2)
							row["end"] = readu8(buf, o + 3)
							row["q\"\\\010\000{\195\169}`"] = readu8(buf, o + 4)
							row.type = readu8(buf, o + 5)
							out[i] = row
							o += 6
						end
					end
					for i = count + 1, prevCount do
						out[i] = nil
					end
					prevCount = count
					if count > poolCap then
						poolCap = count
						shrinkStreak = 0
					end
					if poolCap > 64 and count * 4 <= poolCap then
						shrinkStreak += 1
						if shrinkStreak >= 64 then
							local keep = if count * 2 > 64 then count * 2 else 64
							for i = keep + 1, poolCap do
								items[i] = nil
							end
							poolCap = keep
							shrinkStreak = 0
						end
					else
						shrinkStreak = 0
					end
					return out, o
				end,
			}
		end

		return { makeU8Struct = makeU8Struct, makeU8Array = makeU8Array, makeU8Refilled = makeU8Refilled }
	end
	structs["struct(\"\":u8,\"1st\":u8,\"a b\":u8,\"end\":u8,\"q\\\"\\\\\\\010\\000{\195\169}`\":u8,\"type\":u8)"] = build_1()
end

do
	local function build_2(): any
		local template: { [string]: any } = {
			a = 0,
			b = 0,
			c = 0,
			d = 0,
			e = 0,
			f = 0,
			g = 0,
			h = 0,
			i = 0,
			j = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1, e2, e3, e4, e5, e6, e7, e8, e9, e10 = table.unpack(encoders, 1, 10)
			local d1, d2, d3, d4, d5, d6, d7, d8, d9, d10 = table.unpack(decoders, 1, 10)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local o = e1(buf, off, val.a, instances)
					o = e2(buf, o, val.b, instances)
					o = e3(buf, o, val.c, instances)
					o = e4(buf, o, val.d, instances)
					o = e5(buf, o, val.e, instances)
					o = e6(buf, o, val.f, instances)
					o = e7(buf, o, val.g, instances)
					o = e8(buf, o, val.h, instances)
					o = e9(buf, o, val.i, instances)
					return e10(buf, o, val.j, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.a = v
					v, o = d2(buf, o, limit, instances)
					out.b = v
					v, o = d3(buf, o, limit, instances)
					out.c = v
					v, o = d4(buf, o, limit, instances)
					out.d = v
					v, o = d5(buf, o, limit, instances)
					out.e = v
					v, o = d6(buf, o, limit, instances)
					out.f = v
					v, o = d7(buf, o, limit, instances)
					out.g = v
					v, o = d8(buf, o, limit, instances)
					out.h = v
					v, o = d9(buf, o, limit, instances)
					out.i = v
					v, o = d10(buf, o, limit, instances)
					out.j = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"a\":u16,\"b\":str,\"c\":bool,\"d\":f32,\"e\":u8,\"f\":i16,\"g\":varu32,\"h\":f64,\"i\":u8,\"j\":str)"] = build_2()
end

do
	local function build_3(): any
		local template: { [string]: any } = {
			a = 0,
			b = 0,
			c = 0,
			d = 0,
			e = 0,
			f = 0,
			g = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeU8Struct(tagged: { [string]: any }?): any
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local v: any
					v = val.a
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "a") end
					writeu8(buf, off, v)
					v = val.b
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "b") end
					writeu8(buf, off + 1, v)
					v = val.c
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "c") end
					writeu8(buf, off + 2, v)
					v = val.d
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "d") end
					writeu8(buf, off + 3, v)
					v = val.e
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "e") end
					writeu8(buf, off + 4, v)
					v = val.f
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "f") end
					writeu8(buf, off + 5, v)
					v = val.g
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "g") end
					writeu8(buf, off + 6, v)
					return off + 7
				end,
				decode = function(buf: buffer, off: number, limit: number): (any, number)
					if off + 7 > limit then
						error("Celer: buffer underrun")
					end
					local out = tableClone(base)
					out.a = readu8(buf, off)
					out.b = readu8(buf, off + 1)
					out.c = readu8(buf, off + 2)
					out.d = readu8(buf, off + 3)
					out.e = readu8(buf, off + 4)
					out.f = readu8(buf, off + 5)
					out.g = readu8(buf, off + 6)
					return out, off + 7
				end,
			}
		end

		local function makeU8Array(maxArrayLen: number, minLen: number, _hints: any): any
			local function writeChecked(buf: buffer, o: number, val: { any }, n: number): number
				for i = 1, n do
					local item = val[i]
					if type(item) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(item)}`)
					end
					local v: any
					v = item.a
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "a") end
					writeu8(buf, o, v)
					v = item.b
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "b") end
					writeu8(buf, o + 1, v)
					v = item.c
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "c") end
					writeu8(buf, o + 2, v)
					v = item.d
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "d") end
					writeu8(buf, o + 3, v)
					v = item.e
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "e") end
					writeu8(buf, o + 4, v)
					v = item.f
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "f") end
					writeu8(buf, o + 5, v)
					v = item.g
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "g") end
					writeu8(buf, o + 6, v)
					o += 7
				end
				return o
			end

			local function decodeLoop(buf: buffer, off: number, limit: number): ({ any }, number)
				if off + 2 > limit then
					error("Celer: buffer underrun")
				end
				local count = readu16(buf, off)
				if count < minLen then
					error(`Celer: decoded array length {count} is below minimum {minLen}`)
				end
				if count > maxArrayLen then
					error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
				end
				local o = off + 2
				if o + count * 7 > limit then
					error("Celer: buffer underrun")
				end
				local out = tableCreate(count)
				for i = 1, count do
					local row = tableClone(template)
					row.a = readu8(buf, o)
					row.b = readu8(buf, o + 1)
					row.c = readu8(buf, o + 2)
					row.d = readu8(buf, o + 3)
					row.e = readu8(buf, o + 4)
					row.f = readu8(buf, o + 5)
					row.g = readu8(buf, o + 6)
					out[i] = row
					o += 7
				end
				return out, o
			end

			return {
				sizeFn = function(val: any): (number?, boolean?, any)
					if type(val) == "table" then
						local n = #val
						if n >= minLen and n <= maxArrayLen then
							return 2 + n * 7, false, nil
						end
					end
					return nil, nil, nil
				end,
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for array, got {typeof(val)}`)
					end
					local n = #val
					if n < minLen then
						error(`Celer: array length {n} is below minimum {minLen}`)
					end
					if n > maxArrayLen then
						error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
					end
					writeu16(buf, off, n)
					return writeChecked(buf, off + 2, val, n)
				end,
				decode = decodeLoop,
			}
		end

		-- `_refKeys` is always empty here: a u8 holds nothing to let go of.
		local function makeU8Refilled(maxLen: number, minLen: number, _hints: any, _refKeys: { string }?, _structMin: number?): any
			local out: { any } = {}
			local items: { any } = {}
			local prevCount = 0
			local poolCap = 0
			local shrinkStreak = 0
			return {
				decode = function(buf: buffer, off: number, limit: number): ({ any }, number)
					if off + 2 > limit then
						error("Celer: buffer underrun")
					end
					local count = readu16(buf, off)
					if count < minLen or count > maxLen then
						error(`Celer: decoded array length {count} out of range [{minLen}, {maxLen}]`)
					end
					local o = off + 2
					if o + count * 7 > limit then
						error("Celer: buffer underrun")
					end
					for i = 1, count do
						local row = items[i]
						if row == nil then
							row = tableClone(template)
							items[i] = row
						end
						row.a = readu8(buf, o)
						row.b = readu8(buf, o + 1)
						row.c = readu8(buf, o + 2)
						row.d = readu8(buf, o + 3)
						row.e = readu8(buf, o + 4)
						row.f = readu8(buf, o + 5)
						row.g = readu8(buf, o + 6)
						out[i] = row
						o += 7
					end
					for i = count + 1, prevCount do
						out[i] = nil
					end
					prevCount = count
					if count > poolCap then
						poolCap = count
						shrinkStreak = 0
					end
					if poolCap > 64 and count * 4 <= poolCap then
						shrinkStreak += 1
						if shrinkStreak >= 64 then
							local keep = if count * 2 > 64 then count * 2 else 64
							for i = keep + 1, poolCap do
								items[i] = nil
							end
							poolCap = keep
							shrinkStreak = 0
						end
					else
						shrinkStreak = 0
					end
					return out, o
				end,
			}
		end

		return { makeU8Struct = makeU8Struct, makeU8Array = makeU8Array, makeU8Refilled = makeU8Refilled }
	end
	structs["struct(\"a\":u8,\"b\":u8,\"c\":u8,\"d\":u8,\"e\":u8,\"f\":u8,\"g\":u8)"] = build_3()
end

do
	local function build_4(): any
		local template: { [string]: any } = {
			at = 0,
			text = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1, e2 = table.unpack(encoders, 1, 2)
			local d1, d2 = table.unpack(decoders, 1, 2)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local o = e1(buf, off, val.at, instances)
					return e2(buf, o, val.text, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.at = v
					v, o = d2(buf, o, limit, instances)
					out.text = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"at\":struct(\"b\":u8,\"g\":u8,\"r\":u8),\"text\":str)"] = build_4()
end

do
	local function build_5(): any
		local template: { [string]: any } = {
			b = 0,
			g = 0,
			r = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeU8Struct(tagged: { [string]: any }?): any
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local v: any
					v = val.b
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "b") end
					writeu8(buf, off, v)
					v = val.g
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "g") end
					writeu8(buf, off + 1, v)
					v = val.r
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "r") end
					writeu8(buf, off + 2, v)
					return off + 3
				end,
				decode = function(buf: buffer, off: number, limit: number): (any, number)
					if off + 3 > limit then
						error("Celer: buffer underrun")
					end
					local out = tableClone(base)
					out.b = readu8(buf, off)
					out.g = readu8(buf, off + 1)
					out.r = readu8(buf, off + 2)
					return out, off + 3
				end,
			}
		end

		local function makeU8Array(maxArrayLen: number, minLen: number, _hints: any): any
			local function writeChecked(buf: buffer, o: number, val: { any }, n: number): number
				for i = 1, n do
					local item = val[i]
					if type(item) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(item)}`)
					end
					local v: any
					v = item.b
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "b") end
					writeu8(buf, o, v)
					v = item.g
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "g") end
					writeu8(buf, o + 1, v)
					v = item.r
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "r") end
					writeu8(buf, o + 2, v)
					o += 3
				end
				return o
			end

			local function decodeLoop(buf: buffer, off: number, limit: number): ({ any }, number)
				if off + 2 > limit then
					error("Celer: buffer underrun")
				end
				local count = readu16(buf, off)
				if count < minLen then
					error(`Celer: decoded array length {count} is below minimum {minLen}`)
				end
				if count > maxArrayLen then
					error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
				end
				local o = off + 2
				if o + count * 3 > limit then
					error("Celer: buffer underrun")
				end
				local out = tableCreate(count)
				for i = 1, count do
					local row = tableClone(template)
					row.b = readu8(buf, o)
					row.g = readu8(buf, o + 1)
					row.r = readu8(buf, o + 2)
					out[i] = row
					o += 3
				end
				return out, o
			end

			return {
				sizeFn = function(val: any): (number?, boolean?, any)
					if type(val) == "table" then
						local n = #val
						if n >= minLen and n <= maxArrayLen then
							return 2 + n * 3, false, nil
						end
					end
					return nil, nil, nil
				end,
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for array, got {typeof(val)}`)
					end
					local n = #val
					if n < minLen then
						error(`Celer: array length {n} is below minimum {minLen}`)
					end
					if n > maxArrayLen then
						error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
					end
					writeu16(buf, off, n)
					return writeChecked(buf, off + 2, val, n)
				end,
				decode = decodeLoop,
			}
		end

		-- `_refKeys` is always empty here: a u8 holds nothing to let go of.
		local function makeU8Refilled(maxLen: number, minLen: number, _hints: any, _refKeys: { string }?, _structMin: number?): any
			local out: { any } = {}
			local items: { any } = {}
			local prevCount = 0
			local poolCap = 0
			local shrinkStreak = 0
			return {
				decode = function(buf: buffer, off: number, limit: number): ({ any }, number)
					if off + 2 > limit then
						error("Celer: buffer underrun")
					end
					local count = readu16(buf, off)
					if count < minLen or count > maxLen then
						error(`Celer: decoded array length {count} out of range [{minLen}, {maxLen}]`)
					end
					local o = off + 2
					if o + count * 3 > limit then
						error("Celer: buffer underrun")
					end
					for i = 1, count do
						local row = items[i]
						if row == nil then
							row = tableClone(template)
							items[i] = row
						end
						row.b = readu8(buf, o)
						row.g = readu8(buf, o + 1)
						row.r = readu8(buf, o + 2)
						out[i] = row
						o += 3
					end
					for i = count + 1, prevCount do
						out[i] = nil
					end
					prevCount = count
					if count > poolCap then
						poolCap = count
						shrinkStreak = 0
					end
					if poolCap > 64 and count * 4 <= poolCap then
						shrinkStreak += 1
						if shrinkStreak >= 64 then
							local keep = if count * 2 > 64 then count * 2 else 64
							for i = keep + 1, poolCap do
								items[i] = nil
							end
							poolCap = keep
							shrinkStreak = 0
						end
					else
						shrinkStreak = 0
					end
					return out, o
				end,
			}
		end

		return { makeU8Struct = makeU8Struct, makeU8Array = makeU8Array, makeU8Refilled = makeU8Refilled }
	end
	structs["struct(\"b\":u8,\"g\":u8,\"r\":u8)"] = build_5()
end

do
	local function build_6(): any
		local template: { [string]: any } = {
			byKey = 0,
			mode = 0,
			pair = 0,
			pick = 0,
			["until"] = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1, e2, e3, e4, e5 = table.unpack(encoders, 1, 5)
			local d1, d2, d3, d4, d5 = table.unpack(decoders, 1, 5)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local o = e1(buf, off, val.byKey, instances)
					o = e2(buf, o, val.mode, instances)
					o = e3(buf, o, val.pair, instances)
					o = e4(buf, o, val.pick, instances)
					return e5(buf, o, val["until"], instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.byKey = v
					v, o = d2(buf, o, limit, instances)
					out.mode = v
					v, o = d3(buf, o, limit, instances)
					out.pair = v
					v, o = d4(buf, o, limit, instances)
					out.pick = v
					v, o = d5(buf, o, limit, instances)
					out["until"] = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"byKey\":map(str,map(u8,struct(\"w\":bool))),\"mode\":lit(string:\"off\",string:\"on\"),\"pair\":tuple(struct(\"color\":opt(struct(\"b\":u8,\"g\":u8,\"r\":u8)),\"count\":u16,\"name\":str),struct(\"deep\":struct(\"deeper\":f64))),\"pick\":oneof(u8,struct(\"one\":str)),\"until\":map(str(8),arr(struct(\"color\":opt(struct(\"b\":u8,\"g\":u8,\"r\":u8)),\"count\":u16,\"name\":str)),10))"] = build_6()
end

do
	local function build_7(): any
		local template: { [string]: any } = {
			color = 0,
			count = 0,
			name = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1, e2, e3 = table.unpack(encoders, 1, 3)
			local d1, d2, d3 = table.unpack(decoders, 1, 3)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local o = e1(buf, off, val.color, instances)
					o = e2(buf, o, val.count, instances)
					return e3(buf, o, val.name, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.color = v
					v, o = d2(buf, o, limit, instances)
					out.count = v
					v, o = d3(buf, o, limit, instances)
					out.name = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"color\":opt(struct(\"b\":u8,\"g\":u8,\"r\":u8)),\"count\":u16,\"name\":str)"] = build_7()
end

do
	local function build_8(): any
		local template: { [string]: any } = {
			deep = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1 = table.unpack(encoders, 1, 1)
			local d1 = table.unpack(decoders, 1, 1)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					return e1(buf, off, val.deep, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.deep = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"deep\":struct(\"deeper\":f64))"] = build_8()
end

do
	local function build_9(): any
		local template: { [string]: any } = {
			deeper = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1 = table.unpack(encoders, 1, 1)
			local d1 = table.unpack(decoders, 1, 1)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					return e1(buf, off, val.deeper, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.deeper = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"deeper\":f64)"] = build_9()
end

do
	local function build_10(): any
		local template: { [string]: any } = {
			gridX = 0,
			gridY = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1, e2 = table.unpack(encoders, 1, 2)
			local d1, d2 = table.unpack(decoders, 1, 2)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local o = e1(buf, off, val.gridX, instances)
					return e2(buf, o, val.gridY, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.gridX = v
					v, o = d2(buf, o, limit, instances)
					out.gridY = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"gridX\":i16,\"gridY\":i16)"] = build_10()
end

do
	local function build_11(): any
		local template: { [string]: any } = {
			h = 0,
			w = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeU8Struct(tagged: { [string]: any }?): any
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local v: any
					v = val.h
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "h") end
					writeu8(buf, off, v)
					v = val.w
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "w") end
					writeu8(buf, off + 1, v)
					return off + 2
				end,
				decode = function(buf: buffer, off: number, limit: number): (any, number)
					if off + 2 > limit then
						error("Celer: buffer underrun")
					end
					local out = tableClone(base)
					out.h = readu8(buf, off)
					out.w = readu8(buf, off + 1)
					return out, off + 2
				end,
			}
		end

		local function makeU8Array(maxArrayLen: number, minLen: number, _hints: any): any
			local function writeChecked(buf: buffer, o: number, val: { any }, n: number): number
				for i = 1, n do
					local item = val[i]
					if type(item) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(item)}`)
					end
					local v: any
					v = item.h
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "h") end
					writeu8(buf, o, v)
					v = item.w
					if not (type(v) == "number" and v >= 0 and v <= 255) then v = slowClampU8(v, "w") end
					writeu8(buf, o + 1, v)
					o += 2
				end
				return o
			end

			local function decodeLoop(buf: buffer, off: number, limit: number): ({ any }, number)
				if off + 2 > limit then
					error("Celer: buffer underrun")
				end
				local count = readu16(buf, off)
				if count < minLen then
					error(`Celer: decoded array length {count} is below minimum {minLen}`)
				end
				if count > maxArrayLen then
					error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
				end
				local o = off + 2
				if o + count * 2 > limit then
					error("Celer: buffer underrun")
				end
				local out = tableCreate(count)
				for i = 1, count do
					local row = tableClone(template)
					row.h = readu8(buf, o)
					row.w = readu8(buf, o + 1)
					out[i] = row
					o += 2
				end
				return out, o
			end

			return {
				sizeFn = function(val: any): (number?, boolean?, any)
					if type(val) == "table" then
						local n = #val
						if n >= minLen and n <= maxArrayLen then
							return 2 + n * 2, false, nil
						end
					end
					return nil, nil, nil
				end,
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for array, got {typeof(val)}`)
					end
					local n = #val
					if n < minLen then
						error(`Celer: array length {n} is below minimum {minLen}`)
					end
					if n > maxArrayLen then
						error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
					end
					writeu16(buf, off, n)
					return writeChecked(buf, off + 2, val, n)
				end,
				decode = decodeLoop,
			}
		end

		-- `_refKeys` is always empty here: a u8 holds nothing to let go of.
		local function makeU8Refilled(maxLen: number, minLen: number, _hints: any, _refKeys: { string }?, _structMin: number?): any
			local out: { any } = {}
			local items: { any } = {}
			local prevCount = 0
			local poolCap = 0
			local shrinkStreak = 0
			return {
				decode = function(buf: buffer, off: number, limit: number): ({ any }, number)
					if off + 2 > limit then
						error("Celer: buffer underrun")
					end
					local count = readu16(buf, off)
					if count < minLen or count > maxLen then
						error(`Celer: decoded array length {count} out of range [{minLen}, {maxLen}]`)
					end
					local o = off + 2
					if o + count * 2 > limit then
						error("Celer: buffer underrun")
					end
					for i = 1, count do
						local row = items[i]
						if row == nil then
							row = tableClone(template)
							items[i] = row
						end
						row.h = readu8(buf, o)
						row.w = readu8(buf, o + 1)
						out[i] = row
						o += 2
					end
					for i = count + 1, prevCount do
						out[i] = nil
					end
					prevCount = count
					if count > poolCap then
						poolCap = count
						shrinkStreak = 0
					end
					if poolCap > 64 and count * 4 <= poolCap then
						shrinkStreak += 1
						if shrinkStreak >= 64 then
							local keep = if count * 2 > 64 then count * 2 else 64
							for i = keep + 1, poolCap do
								items[i] = nil
							end
							poolCap = keep
							shrinkStreak = 0
						end
					else
						shrinkStreak = 0
					end
					return out, o
				end,
			}
		end

		return { makeU8Struct = makeU8Struct, makeU8Array = makeU8Array, makeU8Refilled = makeU8Refilled }
	end
	structs["struct(\"h\":u8,\"w\":u8)"] = build_11()
end

do
	local function build_12(): any
		local template: { [string]: any } = {
			hp = 0,
			pos = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1, e2 = table.unpack(encoders, 1, 2)
			local d1, d2 = table.unpack(decoders, 1, 2)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local o = e1(buf, off, val.hp, instances)
					return e2(buf, o, val.pos, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.hp = v
					v, o = d2(buf, o, limit, instances)
					out.pos = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"hp\":u8,\"pos\":v3)"] = build_12()
end

do
	local function build_13(): any
		local template: { [string]: any } = {
			id = 0,
			vx = 0,
			vy = 0,
			x = 0,
			y = 0,
			z = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeU8Struct(tagged: { [string]: any }?): any
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local v1 = val.id
					if not (type(v1) == "number" and v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, "id") end
					local v2 = val.vx
					if not (type(v2) == "number" and v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, "vx") end
					local v3 = val.vy
					if not (type(v3) == "number" and v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, "vy") end
					local v4 = val.x
					if not (type(v4) == "number" and v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, "x") end
					local v5 = val.y
					if not (type(v5) == "number" and v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, "y") end
					local v6 = val.z
					if not (type(v6) == "number" and v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, "z") end
					writeu8(buf, off, v1)
					writeu8(buf, off + 1, v2)
					writeu8(buf, off + 2, v3)
					writeu8(buf, off + 3, v4)
					writeu8(buf, off + 4, v5)
					writeu8(buf, off + 5, v6)
					return off + 6
				end,
				decode = function(buf: buffer, off: number, limit: number): (any, number)
					if off + 6 > limit then
						error("Celer: buffer underrun")
					end
					local out = tableClone(base)
					out.id = readu8(buf, off)
					out.vx = readu8(buf, off + 1)
					out.vy = readu8(buf, off + 2)
					out.x = readu8(buf, off + 3)
					out.y = readu8(buf, off + 4)
					out.z = readu8(buf, off + 5)
					return out, off + 6
				end,
			}
		end

		local function makeU8Array(maxArrayLen: number, minLen: number, hints: any): any
			local useLut = hints.useLutForU8StructEncode == true
			local function writeRowsNative(buf: buffer, o: number, val: { any }, n: number): number
				writeu16(buf, o, n)
				o += 2
				for i = 1, n do
					local item = val[i]
					local v1 = item.id
					if not (v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, "id") end
					local v2 = item.vx
					if not (v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, "vx") end
					local v3 = item.vy
					if not (v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, "vy") end
					local v4 = item.x
					if not (v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, "x") end
					local v5 = item.y
					if not (v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, "y") end
					local v6 = item.z
					if not (v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, "z") end
					writeu32(buf, o, bor(v1, lshift(v2, 8), lshift(v3, 16), lshift(v4, 24)))
					writeu16(buf, o + 4, bor(v5, lshift(v6, 8)))
					o += 6
				end
				return o
			end

			local function writeRowsLut(buf: buffer, o: number, val: { any }, n: number): number
				writeu16(buf, o, n)
				o += 2
				local b0, b1, b2, b3 = U8_B0, U8_B1, U8_B2, U8_B3
				local n4 = n - (n % 4)
				for i = 1, n4, 4 do
					local a, b, c, d = val[i], val[i + 1], val[i + 2], val[i + 3]
					writeu32(buf, o, b0[a.id] + b1[a.vx] + b2[a.vy] + b3[a.x])
					writeu32(buf, o + 4, b0[a.y] + b1[a.z] + b2[b.id] + b3[b.vx])
					writeu32(buf, o + 8, b0[b.vy] + b1[b.x] + b2[b.y] + b3[b.z])
					writeu32(buf, o + 12, b0[c.id] + b1[c.vx] + b2[c.vy] + b3[c.x])
					writeu32(buf, o + 16, b0[c.y] + b1[c.z] + b2[d.id] + b3[d.vx])
					writeu32(buf, o + 20, b0[d.vy] + b1[d.x] + b2[d.y] + b3[d.z])
					o += 24
				end
				for i = n4 + 1, n do
					local a = val[i]
					writeu32(buf, o, b0[a.id] + b1[a.vx] + b2[a.vy] + b3[a.x])
					writeu16(buf, o + 4, b0[a.y] + b1[a.z])
					o += 6
				end
				return o
			end

			local function writeChecked(buf: buffer, o: number, val: { any }, n: number): number
				for i = 1, n do
					local item = val[i]
					if type(item) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(item)}`)
					end
					local v1 = item.id
					if not (type(v1) == "number" and v1 >= 0 and v1 <= 255) then v1 = slowClampU8(v1, "id") end
					local v2 = item.vx
					if not (type(v2) == "number" and v2 >= 0 and v2 <= 255) then v2 = slowClampU8(v2, "vx") end
					local v3 = item.vy
					if not (type(v3) == "number" and v3 >= 0 and v3 <= 255) then v3 = slowClampU8(v3, "vy") end
					local v4 = item.x
					if not (type(v4) == "number" and v4 >= 0 and v4 <= 255) then v4 = slowClampU8(v4, "x") end
					local v5 = item.y
					if not (type(v5) == "number" and v5 >= 0 and v5 <= 255) then v5 = slowClampU8(v5, "y") end
					local v6 = item.z
					if not (type(v6) == "number" and v6 >= 0 and v6 <= 255) then v6 = slowClampU8(v6, "z") end
					writeu8(buf, o, v1)
					writeu8(buf, o + 1, v2)
					writeu8(buf, o + 2, v3)
					writeu8(buf, o + 3, v4)
					writeu8(buf, o + 4, v5)
					writeu8(buf, o + 5, v6)
					o += 6
				end
				return o
			end

			local function tryRows(buf: buffer, off: number, val: any, count: number?): (boolean, any)
				local n = count or rawlen(val)
				local ok, last = pcall(if useLut then writeRowsLut else writeRowsNative, buf, off, val, n)
				if ok or (type(last) == "string" and stringFind(last, "buffer access out of bounds", 1, true) ~= nil) then
					return ok, last
				end
				return pcall(writeChecked, buf, off + 2, val, n)
			end

			local function decodeLoop(buf: buffer, off: number, limit: number): ({ any }, number)
				if off + 2 > limit then
					error("Celer: buffer underrun")
				end
				local count = readu16(buf, off)
				if count < minLen then
					error(`Celer: decoded array length {count} is below minimum {minLen}`)
				end
				if count > maxArrayLen then
					error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
				end
				local o = off + 2
				if o + count * 6 > limit then
					error("Celer: buffer underrun")
				end
				local out = tableCreate(count)
				for i = 1, count do
					local row = tableClone(template)
					row.id = readu8(buf, o)
					row.vx = readu8(buf, o + 1)
					row.vy = readu8(buf, o + 2)
					row.x = readu8(buf, o + 3)
					row.y = readu8(buf, o + 4)
					row.z = readu8(buf, o + 5)
					out[i] = row
					o += 6
				end
				return out, o
			end

			local function decodeStrByte(buf: buffer, off: number, limit: number): ({ any }, number)
				if off + 2 > limit then
					error("Celer: buffer underrun")
				end
				local count = readu16(buf, off)
				if count < minLen then
					error(`Celer: decoded array length {count} is below minimum {minLen}`)
				end
				if count > maxArrayLen then
					error(`Celer: decoded array length {count} exceeds limit {maxArrayLen}`)
				end
				local o = off + 2
				if o + count * 6 > limit then
					error("Celer: buffer underrun")
				end
				if count == 0 then
					return {}, o
				end
				local out = tableCreate(count)
				local raw = readstring(buf, o, count * 6)
				local p = 1
				local n5 = count - (count % 5)
				for i = 1, n5, 5 do
					local a1, a2, a3, a4, a5, a6,
						b1, b2, b3, b4, b5, b6,
						c1, c2, c3, c4, c5, c6,
						d1, d2, d3, d4, d5, d6,
						e1, e2, e3, e4, e5, e6 = stringByte(raw, p, p + 29)
					local t1 = tableClone(template)
					t1.id = a1; t1.vx = a2; t1.vy = a3; t1.x = a4; t1.y = a5; t1.z = a6
					out[i] = t1
					local t2 = tableClone(template)
					t2.id = b1; t2.vx = b2; t2.vy = b3; t2.x = b4; t2.y = b5; t2.z = b6
					out[i + 1] = t2
					local t3 = tableClone(template)
					t3.id = c1; t3.vx = c2; t3.vy = c3; t3.x = c4; t3.y = c5; t3.z = c6
					out[i + 2] = t3
					local t4 = tableClone(template)
					t4.id = d1; t4.vx = d2; t4.vy = d3; t4.x = d4; t4.y = d5; t4.z = d6
					out[i + 3] = t4
					local t5 = tableClone(template)
					t5.id = e1; t5.vx = e2; t5.vy = e3; t5.x = e4; t5.y = e5; t5.z = e6
					out[i + 4] = t5
					p += 30
				end
				for i = n5 + 1, count do
					local t = tableClone(template)
					t.id, t.vx, t.vy, t.x, t.y, t.z = stringByte(raw, p, p + 5)
					out[i] = t
					p += 6
				end
				return out, o + count * 6
			end

			return {
				sizeFn = function(val: any): (number?, boolean?, any)
					if type(val) == "table" then
						local n = #val
						if n >= minLen and n <= maxArrayLen then
							return 2 + n * 6, false, if getmetatable(val) == nil then tryRows else nil
						end
					end
					return nil, nil, nil
				end,
				encode = function(buf: buffer, off: number, val: any): number
					if type(val) ~= "table" then
						error(`Celer: expected table for array, got {typeof(val)}`)
					end
					local n = #val
					if n < minLen then
						error(`Celer: array length {n} is below minimum {minLen}`)
					end
					if n > maxArrayLen then
						error(`Celer: array length {n} exceeds limit {maxArrayLen}`)
					end
					local ok, last = tryRows(buf, off, val, n)
					if not ok then
						error(last, 0)
					end
					return last
				end,
				decode = if hints.useStrByteForU8StructDecode == true then decodeStrByte else decodeLoop,
			}
		end

		-- `_refKeys` is always empty here: a u8 holds nothing to let go of.
		local function makeU8Refilled(maxLen: number, minLen: number, hints: any, _refKeys: { string }?, _structMin: number?): any
			local useStrByte = hints.useStrByteForU8StructDecode == true
			local out: { any } = {}
			local items: { any } = {}
			local prevCount = 0
			local poolCap = 0
			local shrinkStreak = 0

			local function fillStrByte(buf: buffer, o: number, count: number)
				local raw = readstring(buf, o, count * 6)
				local p = 1
				local n5 = count - (count % 5)
				for i = 1, n5, 5 do
					local a1, a2, a3, a4, a5, a6,
						b1, b2, b3, b4, b5, b6,
						c1, c2, c3, c4, c5, c6,
						d1, d2, d3, d4, d5, d6,
						e1, e2, e3, e4, e5, e6 = stringByte(raw, p, p + 29)
					local t1 = items[i]
					if t1 == nil then t1 = tableClone(template); items[i] = t1 end
					t1.id = a1; t1.vx = a2; t1.vy = a3; t1.x = a4; t1.y = a5; t1.z = a6
					out[i] = t1
					local t2 = items[i + 1]
					if t2 == nil then t2 = tableClone(template); items[i + 1] = t2 end
					t2.id = b1; t2.vx = b2; t2.vy = b3; t2.x = b4; t2.y = b5; t2.z = b6
					out[i + 1] = t2
					local t3 = items[i + 2]
					if t3 == nil then t3 = tableClone(template); items[i + 2] = t3 end
					t3.id = c1; t3.vx = c2; t3.vy = c3; t3.x = c4; t3.y = c5; t3.z = c6
					out[i + 2] = t3
					local t4 = items[i + 3]
					if t4 == nil then t4 = tableClone(template); items[i + 3] = t4 end
					t4.id = d1; t4.vx = d2; t4.vy = d3; t4.x = d4; t4.y = d5; t4.z = d6
					out[i + 3] = t4
					local t5 = items[i + 4]
					if t5 == nil then t5 = tableClone(template); items[i + 4] = t5 end
					t5.id = e1; t5.vx = e2; t5.vy = e3; t5.x = e4; t5.y = e5; t5.z = e6
					out[i + 4] = t5
					p += 30
				end
				for i = n5 + 1, count do
					local t = items[i]
					if t == nil then t = tableClone(template); items[i] = t end
					t.id, t.vx, t.vy, t.x, t.y, t.z = stringByte(raw, p, p + 5)
					out[i] = t
					p += 6
				end
			end

			return {
				decode = function(buf: buffer, off: number, limit: number): ({ any }, number)
					if off + 2 > limit then
						error("Celer: buffer underrun")
					end
					local count = readu16(buf, off)
					if count < minLen or count > maxLen then
						error(`Celer: decoded array length {count} out of range [{minLen}, {maxLen}]`)
					end
					local o = off + 2
					if o + count * 6 > limit then
						error("Celer: buffer underrun")
					end
					if useStrByte then
						if count > 0 then
							fillStrByte(buf, o, count)
							o += count * 6
						end
					else
						for i = 1, count do
							local row = items[i]
							if row == nil then
								row = tableClone(template)
								items[i] = row
							end
							row.id = readu8(buf, o)
							row.vx = readu8(buf, o + 1)
							row.vy = readu8(buf, o + 2)
							row.x = readu8(buf, o + 3)
							row.y = readu8(buf, o + 4)
							row.z = readu8(buf, o + 5)
							out[i] = row
							o += 6
						end
					end
					for i = count + 1, prevCount do
						out[i] = nil
					end
					prevCount = count
					if count > poolCap then
						poolCap = count
						shrinkStreak = 0
					end
					if poolCap > 64 and count * 4 <= poolCap then
						shrinkStreak += 1
						if shrinkStreak >= 64 then
							local keep = if count * 2 > 64 then count * 2 else 64
							for i = keep + 1, poolCap do
								items[i] = nil
							end
							poolCap = keep
							shrinkStreak = 0
						end
					else
						shrinkStreak = 0
					end
					return out, o
				end,
			}
		end

		return { makeU8Struct = makeU8Struct, makeU8Array = makeU8Array, makeU8Refilled = makeU8Refilled }
	end
	structs["struct(\"id\":u8,\"vx\":u8,\"vy\":u8,\"x\":u8,\"y\":u8,\"z\":u8)"] = build_13()
end

do
	local function build_14(): any
		local template: { [string]: any } = {
			list = 0,
			ok = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1, e2 = table.unpack(encoders, 1, 2)
			local d1, d2 = table.unpack(decoders, 1, 2)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local o = e1(buf, off, val.list, instances)
					return e2(buf, o, val.ok, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.list = v
					v, o = d2(buf, o, limit, instances)
					out.ok = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"list\":arr(struct(\"id\":u8,\"vx\":u8,\"vy\":u8,\"x\":u8,\"y\":u8,\"z\":u8)),\"ok\":bool)"] = build_14()
end

do
	local function build_15(): any
		local template: { [string]: any } = {
			material = 0,
			owner = 0,
			part = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1, e2, e3 = table.unpack(encoders, 1, 3)
			local d1, d2, d3 = table.unpack(decoders, 1, 3)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					local o = e1(buf, off, val.material, instances)
					o = e2(buf, o, val.owner, instances)
					return e3(buf, o, val.part, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.material = v
					v, o = d2(buf, o, limit, instances)
					out.owner = v
					v, o = d3(buf, o, limit, instances)
					out.part = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"material\":enum,\"owner\":opt(inst),\"part\":inst)"] = build_15()
end

do
	local function build_16(): any
		local template: { [string]: any } = {
			one = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1 = table.unpack(encoders, 1, 1)
			local d1 = table.unpack(decoders, 1, 1)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					return e1(buf, off, val.one, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.one = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"one\":str)"] = build_16()
end

do
	local function build_17(): any
		local template: { [string]: any } = {
			w = 0,
		}

		-- `tagged` is the template of a union variant, which holds the tag too.
		local function makeStruct(encoders: { any }, decoders: { any }, tagged: { [string]: any }?): any
			local e1 = table.unpack(encoders, 1, 1)
			local d1 = table.unpack(decoders, 1, 1)
			local base = if tagged ~= nil then tagged else template
			return {
				encode = function(buf: buffer, off: number, val: any, instances: { any }): number
					if type(val) ~= "table" then
						error(`Celer: expected table for struct, got {typeof(val)}`)
					end
					return e1(buf, off, val.w, instances)
				end,
				decode = function(buf: buffer, off: number, limit: number, instances: { any }?): (any, number)
					local out = tableClone(base)
					local v, o = d1(buf, off, limit, instances)
					out.w = v
					return out, o
				end,
			}
		end

		return { makeStruct = makeStruct }
	end
	structs["struct(\"w\":bool)"] = build_17()
end

return { _format = 1, structs = structs }
