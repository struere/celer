--!strict
-- Round-trip and hostile input tests for Milestone 2 Roblox datatypes and quantized codecs.

local Loader = require("../Harness/Loader")
local roblox = require("@lune/roblox")

local Color3 = roblox.Color3
local BrickColor = roblox.BrickColor
local UDim = roblox.UDim
local UDim2 = roblox.UDim2
local NumberRange = roblox.NumberRange
local Rect = roblox.Rect
local Vector3 = roblox.Vector3
local Vector2 = roblox.Vector2
local CFrame = roblox.CFrame
local Vector3int16 = roblox.Vector3int16
local Vector2int16 = roblox.Vector2int16
local Region3int16 = roblox.Region3int16
local Faces = roblox.Faces
local Axes = roblox.Axes
local Enum = roblox.Enum

local Celer = Loader.new():require("src/init.luau")
local Data = Celer.Data
local Compiler = Celer._Compiler
local Schema = Celer._Schema

local function roundTrip(schema: any, value: any): (any, number)
	local codec = Compiler.compileType(schema, Celer.Config)
	local buf = buffer.create(256)
	local endOff = codec.encode(buf, 0, value, {})
	assert(codec.fixedSize == endOff, `expected fixedSize {tostring(codec.fixedSize)}, got {endOff}`)
	local out, readOff = codec.decode(buf, 0, endOff, {})
	assert(readOff == endOff, `decode consumed {readOff}, expected {endOff}`)
	return out, endOff
end

local function approx(a: number, b: number, eps: number?): boolean
	return math.abs(a - b) <= (eps or 1e-4)
end

-- 1. Color3 (3B RGB) & Color3F32 (12B)
do
	local c = Color3.fromRGB(12, 200, 255)
	local outC, sizeC = roundTrip(Data.Color3, c)
	assert(sizeC == 3 and typeof(outC) == "Color3", "Color3 size and typeof")
	assert(approx(outC.R, c.R, 1 / 255) and approx(outC.G, c.G, 1 / 255) and approx(outC.B, c.B, 1 / 255), "Color3 RGB")

	local hdr = Color3.new(1.5, 0.25, -0.5)
	local outF, sizeF = roundTrip(Data.Color3F32, hdr)
	assert(sizeF == 12 and approx(outF.R, 1.5, 1e-6) and approx(outF.G, 0.25, 1e-6) and approx(outF.B, -0.5, 1e-6), "Color3F32 HDR")
end

-- 2. BrickColor
do
	local bc = BrickColor.new(1004)
	local out, size = roundTrip(Data.BrickColor, bc)
	assert(size == 2 and typeof(out) == "BrickColor" and out.Number == bc.Number, "BrickColor")
end

-- 3. UDim & UDim2
do
	local u = UDim.new(0.25, -40)
	local outU, sizeU = roundTrip(Data.UDim, u)
	assert(sizeU == 8 and approx(outU.Scale, 0.25) and outU.Offset == -40, "UDim")

	local u2 = UDim2.new(0.5, 120, -1.25, -900)
	local outU2, sizeU2 = roundTrip(Data.UDim2, u2)
	assert(
		sizeU2 == 16
			and approx(outU2.X.Scale, 0.5)
			and outU2.X.Offset == 120
			and approx(outU2.Y.Scale, -1.25)
			and outU2.Y.Offset == -900,
		"UDim2"
	)
end

-- 4. NumberRange & hostile inverted/NaN wire check
do
	local nr = NumberRange.new(-10.5, 42.25)
	local out, size = roundTrip(Data.NumberRange, nr)
	assert(size == 8 and approx(out.Min, -10.5) and approx(out.Max, 42.25), "NumberRange")

	local codec = Compiler.compileType(Data.NumberRange, Celer.Config)
	local badBuf = buffer.create(8)
	buffer.writef32(badBuf, 0, 10)
	buffer.writef32(badBuf, 4, 2) -- min > max
	local okInv = pcall(codec.decode, badBuf, 0, 8, {})
	assert(not okInv, "hostile NumberRange min > max rejected")

	buffer.writef32(badBuf, 0, 0 / 0)
	buffer.writef32(badBuf, 4, 5)
	local okNan = pcall(codec.decode, badBuf, 0, 8, {})
	assert(not okNan, "hostile NumberRange NaN rejected")
end

-- 5. Rect
do
	local r = Rect.new(-5.5, 1.25, 100.5, 250.75)
	local out, size = roundTrip(Data.Rect, r)
	assert(size == 16 and approx(out.Min.X, -5.5) and approx(out.Min.Y, 1.25) and approx(out.Max.X, 100.5) and approx(out.Max.Y, 250.75), "Rect")
end

-- 6. Vector3int16, Vector2int16, Region3int16
do
	local v3i = Vector3int16.new(-30000, 0, 32767)
	local out3, s3 = roundTrip(Data.Vector3int16, v3i)
	assert(s3 == 6 and out3 == v3i, "Vector3int16")

	local v2i = Vector2int16.new(-1234, 5678)
	local out2, s2 = roundTrip(Data.Vector2int16, v2i)
	assert(s2 == 4 and out2 == v2i, "Vector2int16")

	local reg = Region3int16.new(Vector3int16.new(-10, -20, -30), Vector3int16.new(40, 50, 60))
	local outR, sR = roundTrip(Data.Region3int16, reg)
	assert(sR == 12 and outR.Min == reg.Min and outR.Max == reg.Max, "Region3int16")
end

-- 7. Faces & Axes (round-trip all combinations + reject out-of-range masks)
do
	local fEmpty = Faces.new()
	local fSome = Faces.new(Enum.NormalId.Top, Enum.NormalId.Back, Enum.NormalId.Right)
	local fAll = Faces.new(Enum.NormalId.Right, Enum.NormalId.Top, Enum.NormalId.Back, Enum.NormalId.Left, Enum.NormalId.Bottom, Enum.NormalId.Front)
	for _, f in { fEmpty, fSome, fAll } do
		local out, size = roundTrip(Data.Faces, f)
		assert(
			size == 1
				and out.Right == f.Right
				and out.Top == f.Top
				and out.Back == f.Back
				and out.Left == f.Left
				and out.Bottom == f.Bottom
				and out.Front == f.Front,
			"Faces"
		)
	end

	local aEmpty = Axes.new()
	local aSome = Axes.new(Enum.Axis.X, Enum.Axis.Z)
	local aAll = Axes.new(Enum.Axis.X, Enum.Axis.Y, Enum.Axis.Z)
	for _, a in { aEmpty, aSome, aAll } do
		local out, size = roundTrip(Data.Axes, a)
		assert(size == 1 and out.X == a.X and out.Y == a.Y and out.Z == a.Z, "Axes")
	end

	local badBuf = buffer.create(1)
	buffer.writeu8(badBuf, 0, 64)
	assert(not pcall(Compiler.compileType(Data.Faces, Celer.Config).decode, badBuf, 0, 1, {}), "Faces >= 64 rejected")
	buffer.writeu8(badBuf, 0, 8)
	assert(not pcall(Compiler.compileType(Data.Axes, Celer.Config).decode, badBuf, 0, 1, {}), "Axes >= 8 rejected")
end

-- 8. Float16 (NumberF16, Vector3F16, Vector2F16, CFrameF16)
do
	local f16Cases = { 0, -0, 1, -1, 0.5, 3.5, -100.25, 65504, 2^-14, 2^-20, math.huge, -math.huge }
	for _, v in f16Cases do
		local out, size = roundTrip(Data.NumberF16, v)
		assert(size == 2, "NumberF16 size")
		if v == 0 then
			assert(out == 0 and (1 / out > 0) == (1 / v > 0), "NumberF16 signed zero")
		elseif math.abs(v) == math.huge then
			assert(out == v, "NumberF16 inf")
		else
			assert(math.abs(out - v) <= math.max(2^-24, math.abs(v) * 2^-9), `NumberF16 accuracy for {v}: got {out}`)
		end
	end
	-- Overflow -> +Inf, NaN -> NaN
	assert(roundTrip(Data.NumberF16, 100000) == math.huge, "NumberF16 overflow to Inf")
	local nanOut = roundTrip(Data.NumberF16, 0 / 0)
	assert(nanOut ~= nanOut, "NumberF16 NaN")

	local v3 = Vector3.new(12.5, -45.25, 250)
	local outV3, sV3 = roundTrip(Data.Vector3F16, v3)
	assert(sV3 == 6 and approx(outV3.X, 12.5, 0.05) and approx(outV3.Y, -45.25, 0.1) and approx(outV3.Z, 250, 0.5), "Vector3F16")

	local v2 = Vector2.new(-3.5, 19.25)
	local outV2, sV2 = roundTrip(Data.Vector2F16, v2)
	assert(sV2 == 4 and approx(outV2.X, -3.5, 0.01) and approx(outV2.Y, 19.25, 0.05), "Vector2F16")

	local cf = CFrame.new(10, -20, 30) * CFrame.Angles(0.5, -0.75, 1.25)
	local outCf, sCf = roundTrip(Data.CFrameF16, cf)
	assert(sCf == 12, "CFrameF16 size")
	local cA = { cf:GetComponents() }
	local cB = { outCf:GetComponents() }
	for k = 1, 12 do
		assert(approx(cA[k], cB[k], 0.05), `CFrameF16 component {k}`)
	end
	local cfId = roundTrip(Data.CFrameF16, CFrame.new(0, 0, 0))
	assert(cfId == CFrame.new(0, 0, 0), "CFrameF16 identity")
end

-- 9. Data.fixed(min, max, bits)
do
	local f8 = Data.fixed(0, 100, 8)
	local f16 = Data.fixed(-1, 1, 16)
	local f32 = Data.fixed(-1000, 1000, 32)

	assert(roundTrip(f8, 0) == 0 and roundTrip(f8, 100) == 100, "fixed8 endpoints")
	assert(roundTrip(f8, -50) == 0 and roundTrip(f8, 999) == 100 and roundTrip(f8, 0 / 0) == 0, "fixed8 clamping + NaN")
	assert(approx(roundTrip(f8, 50), 50, 0.5), "fixed8 midpoint")

	assert(approx(roundTrip(f16, 0), 0, 1e-4) and approx(roundTrip(f16, 0.345), 0.345, 1e-4), "fixed16")
	assert(approx(roundTrip(f32, 123.456), 123.456, 1e-5), "fixed32")

	assert(Schema.hashSchemas({ Data.fixed(0, 10, 8) }) ~= Schema.hashSchemas({ Data.fixed(0, 10, 16) }), "fixed bits change schema hash")
	assert(not pcall(Data.fixed, 10, 5, 16), "min >= max rejected")
	assert(not pcall(Data.fixed, 0, 10, 12 :: any), "unsupported bit width rejected")
	assert(not pcall(Data.fixed, -1e308, 1e308, 16), "overflowing Data.fixed range rejected")
	assert(not pcall(Data.fixed, 0, 1e-310, 32), "subnormal Data.fixed range rejected")
end

print("datatypes.spec: all Milestone 2 datatype and quantized codec tests passed")
