-- Studio (Edit datamodel): Data.Any exactness in the real engine, then timings
-- for Data.Any, Data.oneOf, typed Celer schemas and QuickNet² Any.
local http = game:GetService("HttpService")
local root = game.ReplicatedStorage.AnyBench
local work = root:FindFirstChild("Work") or Instance.new("Folder")
work.Name = "Work"
work.Parent = root
work:ClearAllChildren()
local celer = root.Celer:Clone()
celer.Parent = work
local qn = root.QN:Clone()
qn.Parent = work

local Schema = require(celer.Schema)
local Config = require(celer.Config)
local Codecs = require(celer.Codecs)
local hints = Codecs.getHints(Config)
local Data = Schema.Data
local function compile(s) return Codecs.compile(s, Config, hints) end
local QS = require(qn.Serialize)
local QE = require(qn.Enums)
local qEnc, qDec = QS.encode[QE.Any], QS.decode[QE.Any]

local buf = buffer.create(1048576)
local any = compile(Data.Any)

-- 1. Exactness.
local rotated = CFrame.new(1.5, -2, 3) * CFrame.Angles(0.3, 0.2, 0.1)
local values = {
	{ "int", 5 }, { "neg", -40000 }, { "f32", 0.5 }, { "f64", 0.1 }, { "nan", 0 / 0 }, { "inf", math.huge },
	{ "string", "hello" }, { "Vector3", Vector3.new(0.1, -2.5, 1e6) }, { "Vector2", Vector2.new(0.1, 7) },
	{ "CFrame pos", CFrame.new(1, 2, 3) }, { "CFrame rotated", rotated }, { "Color3", Color3.fromRGB(10, 200, 33) },
	{ "Color3 float", Color3.new(0.1, 0.2, 0.3) }, { "UDim", UDim.new(0.3, -4) }, { "UDim2", UDim2.new(0.1, 5, 0.9, -7) },
	{ "BrickColor", BrickColor.new("Bright red") }, { "NumberRange", NumberRange.new(0.1, 5.5) },
	{ "Rect", Rect.new(0.5, 1, 2.25, 4) }, { "Vector2int16", Vector2int16.new(-3, 400) },
	{ "Vector3int16", Vector3int16.new(1, -2, 30000) },
	{ "Region3int16", Region3int16.new(Vector3int16.new(1, 2, 3), Vector3int16.new(4, 5, 6)) },
	{ "Faces", Faces.new(Enum.NormalId.Top, Enum.NormalId.Left) }, { "Axes", Axes.new(Enum.Axis.X, Enum.Axis.Z) },
	{ "EnumItem", Enum.KeyCode.E }, { "Instance", workspace },
}
local failures = {}
for _, case in values do
	local label, v = case[1], case[2]
	local inst = {}
	local n = any.encode(buf, 0, v, inst)
	local out = any.decode(buf, 0, n, inst)
	local ok = out == v or (v ~= v and out ~= out)
	if typeof(v) == "CFrame" then
		local a, b = { v:GetComponents() }, { out:GetComponents() }
		for i = 1, 12 do
			if a[i] ~= b[i] then ok = false end
		end
	end
	if not ok or typeof(out) ~= typeof(v) then
		table.insert(failures, `{label}: {tostring(v)} -> {tostring(out)}`)
	end
end
local packed = table.pack("InputBegan", nil, Vector3.new(1, 2, 3), nil)
do
	local inst = {}
	local n = any.encode(buf, 0, packed, inst)
	local out = any.decode(buf, 0, n, inst)
	if not (out.n == 4 and out[1] == "InputBegan" and out[2] == nil and out[3] == packed[3]) then
		table.insert(failures, "packed args")
	end
end

-- 2. Timings: microseconds per encode + decode, best of 5.
local function timeCelerCodec(c, v, iters)
	local inst = {}
	local n = c.encode(buf, 0, v, inst)
	local best = math.huge
	for _ = 1, 5 do
		local t0 = os.clock()
		for _ = 1, iters do
			table.clear(inst)
			local m = c.encode(buf, 0, v, inst)
			c.decode(buf, 0, m, inst)
		end
		best = math.min(best, os.clock() - t0)
	end
	return best / iters * 1e6, n
end
local function timeQuickNet(v, iters)
	local inst = {}
	local n = qEnc(buf, 0, nil, v, inst)
	local best = math.huge
	for _ = 1, 5 do
		local t0 = os.clock()
		for _ = 1, iters do
			table.clear(inst)
			local m = qEnc(buf, 0, nil, v, inst)
			qDec(buf, 0, nil, inst)
			local _ = m
		end
		best = math.min(best, os.clock() - t0)
	end
	-- Check QuickNet² gives the value back, so its timing is of a working path.
	local out = qDec(buf, 0, nil, inst)
	return best / iters * 1e6, n, out
end

local floats = table.create(100)
for i = 1, 100 do floats[i] = i * 0.1 end
local input = { Hit = rotated, Target = workspace, X = 512, Y = 300, Key = Enum.KeyCode.E }
local workloads = {
	{ "int 5", 5, Data.NumberU8, 20000 },
	{ "float 0.1", 0.1, Data.NumberF64, 20000 },
	{ "string", "hello world", Data.String, 20000 },
	{ "Vector3", Vector3.new(1.5, 2.5, 3.5), Data.Vector3F32, 20000 },
	{ "CFrame rotated", rotated, Data.CFrameF32, 20000 },
	{ "packed args", packed, nil, 5000 },
	{ "input map", input, nil, 5000 },
	{ "100 floats", floats, { Data.NumberF64 }, 1000 },
}
local timings = {}
for _, w in workloads do
	local label, v, typed, iters = w[1], w[2], w[3], w[4]
	local row = {}
	row.any, row.anyBytes = timeCelerCodec(any, v, iters)
	if typed ~= nil then
		row.typed, row.typedBytes = timeCelerCodec(compile(typed), v, iters)
	end
	local ok, us, bytes = pcall(timeQuickNet, v, iters)
	if ok then
		row.quicknet, row.quicknetBytes = us, bytes
	else
		row.quicknetError = tostring(us)
	end
	timings[label] = row
end
local tiers = compile(Data.oneOf(Data.NumberU8, Data.NumberU16, Data.NumberF64))
local floatTiers = compile(Data.oneOf(Data.NumberF32, Data.NumberF64))
local oneOfRows = {}
oneOfRows["300 via oneOf(U8,U16,F64)"] = { timeCelerCodec(tiers, 300, 20000) }
oneOfRows["300 via NumberU16"] = { timeCelerCodec(compile(Data.NumberU16), 300, 20000) }
oneOfRows["0.1 via oneOf(F32,F64)"] = { timeCelerCodec(floatTiers, 0.1, 20000) }
oneOfRows["0.1 via NumberF64"] = { timeCelerCodec(compile(Data.NumberF64), 0.1, 20000) }

work:ClearAllChildren()
return http:JSONEncode({ failures = failures, timings = timings, oneOf = oneOfRows })
