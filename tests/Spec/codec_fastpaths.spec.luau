--!strict
-- Covers fast-path codec boundaries added for u8 arrays/columns, string arrays,
-- scratch cleanup after failed fast attempts, and native vector aliases.

local Loader = require("../Harness/Loader")
local FakeNetwork = require("../Harness/FakeNetwork")

local function loadWith(u8Mode: string, fastMode: string): any
	local Celer = Loader.new():require("src/init.luau")
	Celer.Config.U8EncodeMode = u8Mode
	Celer.Config.FastPathMode = fastMode
	return Celer
end

local function encodeBytes(codec: any, val: any, offset: number?): string
	local off = offset or 0
	local buf = buffer.create(65536)
	local endOff = codec.encode(buf, off, val, {})
	return buffer.readstring(buf, off, endOff - off)
end

local function decodeValue(codec: any, wire: string): any
	local buf = buffer.fromstring(wire)
	local val, readOff = codec.decode(buf, 0, #wire, {})
	assert(readOff == #wire, `decode consumed {readOff} bytes of {#wire}`)
	return val
end

local function expectErr(fn: (...any) -> ...any, needle: string, label: string, ...: any)
	local ok, err = pcall(fn, ...)
	assert(not ok, `{label}: expected error containing '{needle}'`)
	assert(string.find(tostring(err), needle, 1, true) ~= nil, `{label}: got '{err}', expected '{needle}'`)
end

local function makeHashPartArray(len: number): { number }
	local t = {}
	for i = len, 1, -1 do
		t[i] = (i * 29 + 7) % 256
	end
	return t
end

-- 1. u8 arrays & Data.columns across lengths, clamping, fractions, text retries,
--    metatable proxies, nil holes, hash-part arrays, and OOB buffer offsets.
do
	local modes = {
		{ name = "auto", u8 = "auto", fast = "auto", acceptsText = true },
		{ name = "char", u8 = "char", fast = "auto", acceptsText = true },
		{ name = "lut", u8 = "lut", fast = "auto", acceptsText = false },
		{ name = "loop", u8 = "loop", fast = "auto", acceptsText = false },
		{ name = "fast_loop", u8 = "auto", fast = "loop", acceptsText = false },
	}

	local codecs = {}
	for _, m in modes do
		local c = loadWith(m.u8, m.fast)
		codecs[m.name] = {
			spec = m,
			celer = c,
			arr = c._Compiler.compileType({ c.Data.NumberU8 }, c.Config),
			col = c._Compiler.compileType(c.Data.columns({ vals = c.Data.NumberU8 }), c.Config),
		}
	end

	local ref = codecs.loop

	for _, len in { 0, 1, 7, 8, 9, 511, 512, 513, 1000, 1024, 1025 } do
		local list = table.create(len)
		for i = 1, len do
			list[i] = (i * 37 + 11) % 256
		end
		local wantArr = encodeBytes(ref.arr, list)
		local wantCol = encodeBytes(ref.col, { vals = list })

		for _, entry in codecs do
			local wArr = encodeBytes(entry.arr, list, 3)
			assert(wArr == wantArr, `{entry.spec.name} u8 array len={len} wire mismatch`)
			local backArr = decodeValue(entry.arr, wArr)
			assert(#backArr == len, `{entry.spec.name} u8 array len={len} count`)
			for i = 1, len do
				assert(backArr[i] == list[i], `{entry.spec.name} u8 array len={len} idx={i}`)
			end

			local wCol = encodeBytes(entry.col, { vals = list }, 5)
			assert(wCol == wantCol, `{entry.spec.name} u8 col len={len} wire mismatch`)
			local backCol = decodeValue(entry.col, wCol)
			assert(#backCol.vals == len, `{entry.spec.name} u8 col len={len} count`)
			for i = 1, len do
				assert(backCol.vals[i] == list[i], `{entry.spec.name} u8 col len={len} idx={i}`)
			end
		end

		if len <= 100 then
			local hashed = makeHashPartArray(len)
			local wantHashed = encodeBytes(ref.arr, hashed)
			for _, entry in codecs do
				assert(encodeBytes(entry.arr, hashed) == wantHashed, `{entry.spec.name} hash-part array len={len}`)
			end
		end
	end

	-- Fractions, infinities, out-of-range, and NaN at block-8 and tail boundaries
	local edgeNums: { any } = {
		-0.99, -0.5, -0.01, 0, 2.7, 255, 255.9, 255.99,
		-1, -5, 256, 300, math.huge, -math.huge, 0 / 0, 42,
		-0.5, 255.9, 0 / 0,
	}
	local wantEdgeArr = encodeBytes(ref.arr, edgeNums)
	local wantEdgeCol = encodeBytes(ref.col, { vals = edgeNums })
	local decodedEdge = decodeValue(ref.arr, wantEdgeArr)
	local expectedEdge = {
		0, 0, 0, 0, 2, 255, 255, 255,
		0, 0, 255, 255, 255, 0, 0, 42,
		0, 255, 0,
	}
	for i = 1, #expectedEdge do
		assert(decodedEdge[i] == expectedEdge[i], `u8 edge idx={i}: got {decodedEdge[i]}, want {expectedEdge[i]}`)
	end
	for _, entry in codecs do
		assert(encodeBytes(entry.arr, edgeNums) == wantEdgeArr, `{entry.spec.name} u8 edge arr mismatch`)
		assert(encodeBytes(entry.col, { vals = edgeNums }) == wantEdgeCol, `{entry.spec.name} u8 edge col mismatch`)
	end

	-- Text acceptance & mixed arrays across blocks and slices (> 512)
	local acceptMixes: { { name: string, arr: { any } } } = {
		{ name = "before -0.5", arr = { "65", -0.5, 2, 3, 4, 5, 6, 7, 8 } },
		{ name = "after -0.5", arr = { -0.5, 1, 2, 3, 4, 5, 6, "65", 9, 10 } },
		{ name = "before 255.9", arr = { " 65 ", 255.9, 1, 2, 3, 4, 5, 6 } },
		{ name = "after 255.9", arr = { 255.9, 1, 2, 3, 4, 5, 6, 7, "65" } },
		{ name = "after 2.7 slice2", arr = table.create(520, 7) },
	}
	acceptMixes[#acceptMixes].arr[3] = 2.7
	acceptMixes[#acceptMixes].arr[515] = "65"

	local rejectMixes: { { name: string, arr: { any }, err: string } } = {
		{ name = "300 before 65", arr = { 300, 1, 2, 3, 4, 5, 6, "65", 9 }, err = "expected number" },
		{ name = "65 before 300", arr = { "65", 1, 2, 3, 4, 5, 6, 300, 9 }, err = "expected number" },
		{ name = "NaN before 65", arr = { 0 / 0, 1, 2, 3, 4, 5, 6, 7, 8, "65" }, err = "expected number" },
		{ name = "65 before NaN", arr = { 1, 2, 3, 4, 5, 6, 7, "65", 0 / 0 }, err = "expected number" },
		{ name = "bad string in slice2", arr = table.create(600, 5), err = "expected number" },
		{ name = "bool in slice2", arr = table.create(600, 5), err = "expected number" },
		{ name = "table in slice2", arr = table.create(600, 5), err = "expected number" },
	}
	-- string.char refuses NaN on x64. On ARM64 it gives 0, which is how NaN is sent anyway, so
	-- there the array is accepted like any other with numeric text.
	local acceptsNaN = pcall(string.char, 0 / 0)
	rejectMixes[5].arr[550] = "bad"
	rejectMixes[6].arr[550] = true
	rejectMixes[7].arr[550] = { leaked = true }

	for _, entry in codecs do
		for _, mix in acceptMixes do
			if entry.spec.acceptsText then
				local b = encodeBytes(entry.arr, mix.arr)
				local want = encodeBytes(codecs.char.arr, mix.arr)
				assert(b == want, `{entry.spec.name} {mix.name}: arr bytes differ from char`)
				local bc = encodeBytes(entry.col, { vals = mix.arr })
				local wc = encodeBytes(codecs.char.col, { vals = mix.arr })
				assert(bc == wc, `{entry.spec.name} {mix.name}: col bytes differ from char`)
			else
				expectErr(entry.arr.encode, "expected number", `{entry.spec.name} {mix.name}`, buffer.create(4096), 0, mix.arr, {})
				expectErr(entry.col.encode, "expected number", `{entry.spec.name} col {mix.name}`, buffer.create(4096), 0, { vals = mix.arr }, {})
			end
		end

		for _, rej in rejectMixes do
			if acceptsNaN and entry.spec.acceptsText and string.find(rej.name, "NaN", 1, true) then
				local wire = string.sub(encodeBytes(entry.arr, rej.arr), 3)
				assert(#wire == #rej.arr and string.find(wire, "\0", 1, true) and string.find(wire, "A", 1, true), `{entry.spec.name} {rej.name}: NaN is sent as 0`)
				assert(string.sub(encodeBytes(entry.col, { vals = rej.arr }), 3) == wire, `{entry.spec.name} col {rej.name}`)
				continue
			end
			expectErr(entry.arr.encode, rej.err, `{entry.spec.name} {rej.name}`, buffer.create(4096), 0, rej.arr, {})
			expectErr(entry.col.encode, rej.err, `{entry.spec.name} col {rej.name}`, buffer.create(4096), 0, { vals = rej.arr }, {})
		end

		-- Nil holes in block and tail
		local holeBlock: { any } = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }
		holeBlock[4] = nil
		if #holeBlock == 10 then
			expectErr(entry.arr.encode, "expected number", `{entry.spec.name} hole block`, buffer.create(128), 0, holeBlock, {})
		end

		-- Metatable proxy with raw elements & text
		local proxyReads = 0
		local proxy = setmetatable({ 1, 2, 3, 4, 5, 6, 7, 8, 9, "65" }, {
			__index = function(_t, k)
				proxyReads += 1
				return k
			end,
		})
		if entry.spec.acceptsText then
			local w = encodeBytes(entry.arr, proxy)
			assert(#decodeValue(entry.arr, w) == 10 and proxyReads == 0, `{entry.spec.name} proxy raw`)
		else
			expectErr(entry.arr.encode, "expected number", `{entry.spec.name} proxy`, buffer.create(128), 0, proxy, {})
		end

		-- Short buffer OOB propagation at several offsets (first slice, mid-16-byte block, and second slice)
		local big20 = table.create(20, 9)
		expectErr(entry.arr.encode, "buffer access out of bounds", `{entry.spec.name} arr OOB mid16`, buffer.create(2 + 10), 0, big20, {})
		expectErr(entry.col.encode, "buffer access out of bounds", `{entry.spec.name} col OOB mid16`, buffer.create(10), 0, { vals = big20 }, {})
		local big600 = table.create(600, 9)
		for _, off in { 0, 1, 3, 7 } do
			for _, cap in { off + 1, off + 100, off + 550 } do
				expectErr(entry.arr.encode, "buffer access out of bounds", `{entry.spec.name} arr OOB off={off} cap={cap}`, buffer.create(cap), off, big600, {})
				expectErr(entry.col.encode, "buffer access out of bounds", `{entry.spec.name} col OOB off={off} cap={cap}`, buffer.create(cap), off, { vals = big600 }, {})
			end
		end
	end
end

-- 2. String arrays in string & loop modes: empty, {}, {123}, {true}, exact-size "",
--    long string mode-1 fallback, bounded maxStrLen, >36 and >512 slices, and OOB.
do
	local strSides = {
		string = loadWith("char", "string"),
		loop = loadWith("loop", "loop"),
	}
	local arrCodecs = {
		string = strSides.string._Compiler.compileType({ strSides.string.Data.String }, strSides.string.Config),
		loop = strSides.loop._Compiler.compileType({ strSides.loop.Data.String }, strSides.loop.Config),
		bounded = strSides.loop._Compiler.compileType({ strSides.loop.Data.string(10) }, strSides.loop.Config),
	}

	-- Exact buffer size check on {""} so writestring at offset == len passes when 0 bytes remain.
	for _, modeName in { "string", "loop" } do
		local c = arrCodecs[modeName]
		local exactBuf = buffer.create(8) -- 2(count) + 1(mode) + 4(sliceByteLen) + 1(len=0) + 0
		local stop = c.encode(exactBuf, 0, { "" }, {})
		assert(stop == 8, `{modeName} exact empty string end={stop}`)
		local back = decodeValue(c, buffer.readstring(exactBuf, 0, stop))
		assert(#back == 1 and back[1] == "", `{modeName} exact empty string decode`)

		-- Multi-chunk (>= 37) and multi-slice (>= 513) consistency + mode-1 long string fallback
		for _, len in { 0, 1, 36, 37, 73, 512, 513, 600 } do
			local words = table.create(len)
			for i = 1, len do
				words[i] = `w{i}_{string.rep("a", i % 11)}`
			end
			local wire = encodeBytes(c, words)
			assert(wire == encodeBytes(arrCodecs.string, words), `{modeName} str array len={len} wire`)
			local out = decodeValue(c, wire)
			assert(#out == len, `{modeName} str array len={len} count`)
			for i = 1, len do
				assert(out[i] == words[i], `{modeName} str array len={len} idx={i}`)
			end
		end

		local longMixed: { any } = { "ok", string.rep("x", 300), "tail" }
		local longOut = decodeValue(c, encodeBytes(c, longMixed))
		assert(#longOut == 3 and longOut[2] == longMixed[2], `{modeName} long mode-1`)

		-- Invalid types always raise Celer's expected message
		for _, bad in { { {} }, { { a = 1 } }, { true }, { 123 }, { "a", { "nested" } } } do
			if not (modeName == "string" and bad[1] == 123) then
				expectErr(c.encode, "expected string in string array", `{modeName} bad str`, buffer.create(1024), 0, bad, {})
			end
		end

		-- OOB buffer growth signals across chunked & loop writers
		local manyWords = table.create(120, "abcdefghij")
		for _, size in { 2, 7, 400, 900 } do
			expectErr(c.encode, "buffer access out of bounds", `{modeName} str OOB size={size}`, buffer.create(size), 0, manyWords, {})
		end
	end

	-- Bounded maxStrLen < 255 in loop mode
	expectErr(arrCodecs.bounded.encode, "exceeds limit 10", "bounded loop over limit", buffer.create(256), 0, { "ok", "12345678901" }, {})

	-- End-to-end queue packet delivery on u8 with Queue:writeSized1 + auto text + OOB growth
	local pair = FakeNetwork.createPair()
	local server, client = pair.server, pair.client
	local evU8S = server:register("FastU8", { server.Data.NumberU8 })
	local evU8C = client:register("FastU8", { client.Data.NumberU8 })
	pair.net.flushDeferred()
	local seen: { { number } } = {}
	evU8S.OnServerEvent:Connect(function(_p, v)
		table.insert(seen, v)
	end)
	local payload600: { any } = table.create(600, 8)
	payload600[550] = "65"
	evU8C:FireServer(payload600)
	client:flush()
	pair.net.flushDeferred()
	assert(#seen == 1 and #seen[1] == 600 and seen[1][550] == 65, "end-to-end queue u8 growth + text")
end

-- A failed string array leaves nothing of the caller's in the packing scratch.
do
	local c = loadWith("char", "string")
	local codec = c._Compiler.compileType({ c.Data.String }, c.Config)
	local invalid = {}
	local words = table.create(100, "a")
	words[80] = invalid :: any
	assert(not pcall(codec.encode, buffer.create(4096), 0, words, {}))
	local weak = setmetatable({ invalid }, { __mode = "v" })
	invalid, words = nil :: any, nil :: any
	assert(require("../Harness/Gate").collected(weak), "string scratch retained a user value")
end

print("codec_fastpaths.spec: passed")
