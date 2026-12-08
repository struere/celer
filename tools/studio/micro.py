"""Time Celer's real codecs inside Studio's VM, for one or more source trees.

    python tools/studio/micro.py now=src before=build/prev/src --tests Strings,Dict

Only the codec modules are required, so no networking starts. Each test encodes
and decodes 250 messages from 64 payloads shaped like the bench's. Variants are
alternated and the best of three medians is printed, in milliseconds.
"""

import json
import sys

from studio import Studio

TESTS = ["Booleans", "Entities", "Strings", "Numbers", "Dict", "Vectors"]

BODY = r"""
local root = game:GetService("ServerStorage").CelerMicro[data.label]:Clone()
local Compiler, Config, Schema = require(root.Compiler), require(root.Config), require(root.Schema)
local D = Schema.Data
local rng = Random.new(0)
local function word(a, b)
	local t = {}
	for i = 1, rng:NextInteger(a, b) do t[i] = string.char(96 + rng:NextInteger(1, 26)) end
	return table.concat(t)
end
local function list(n, make) local t = table.create(n) for i = 1, n do t[i] = make() end return t end
local byte = function() return rng:NextInteger(0, 255) end
local makers = {
	Booleans = { { D.Boolean }, function() return list(1000, function() return rng:NextInteger(0, 1) == 1 end) end },
	Entities = { { { id = D.NumberU8, x = D.NumberU8, y = D.NumberU8, z = D.NumberU8, orientation = D.NumberU8, animation = D.NumberU8 } },
		function() return list(100, function() return { id = byte(), x = byte(), y = byte(), z = byte(), orientation = byte(), animation = byte() } end) end },
	Strings = { { D.String }, function() return list(300, function() return word(4, 16) end) end },
	Numbers = { { D.NumberU8 }, function() return list(1000, byte) end },
	Dict = { { [D.String] = D.NumberU8 }, function() local t, n = {}, 0 while n < 200 do local k = word(4, 12) if t[k] == nil then t[k] = byte() n += 1 end end return t end },
	Vectors = { { D.Vector3F32 }, function() return list(100, function() return Vector3.new(rng:NextNumber() * 100, rng:NextNumber() * 100, rng:NextNumber() * 100) end) end },
}
local schema, make = makers[data.test][1], makers[data.test][2]
local pool = list(64, make)
local codec = Compiler.compileType(schema, Config)
local buf = buffer.create(2_000_000)
local function encode()
	local o = 0
	for i = 1, 250 do o = codec.encode(buf, o, pool[(i % 64) + 1], {}) end
	return o
end
local limit = encode()
local function decode()
	local o = 0
	for _ = 1, 250 do local _value; _value, o = codec.decode(buf, o, limit, {}) end
end
local enc, dec = {}, {}
decode()
for r = 1, 9 do
	local t0 = os.clock()
	encode()
	local t1 = os.clock()
	decode()
	enc[r], dec[r] = (t1 - t0) * 1000, (os.clock() - t1) * 1000
end
table.sort(enc)
table.sort(dec)
root:Destroy()
return `{enc[5]} {dec[5]}`
"""


def main() -> None:
    args = sys.argv[1:]
    tests = TESTS
    if "--tests" in args:
        at = args.index("--tests")
        tests = args[at + 1].split(",")
        del args[at : at + 2]
    if not args:
        raise SystemExit(__doc__)
    variants = [item.split("=", 1) for item in args]

    studio = Studio()
    folder = 'game:GetService("ServerStorage").CelerMicro'
    clear = f"""local old = game:GetService("ServerStorage"):FindFirstChild("CelerMicro")
if old then old:Destroy() end
"""
    studio.luau(clear + """local new = Instance.new("Folder")
new.Name = "CelerMicro"
new.Parent = game:GetService("ServerStorage")
return "ok" """)
    try:
        for label, source in variants:
            studio.push_tree(folder, label, source)
        for test in tests:
            times = {label: [] for label, _ in variants}
            for turn in range(3):
                for label, _ in variants if turn % 2 == 0 else variants[::-1]:
                    reply = studio.luau(BODY, {"label": label, "test": test})
                    times[label].append(tuple(map(float, reply.split())))
            base = None
            for label, _ in variants:
                enc = min(t[0] for t in times[label])
                dec = min(t[1] for t in times[label])
                base = base or (enc, dec)
                print(
                    f"{test:9} {label:12} encode {enc:7.3f} ({(enc / base[0] - 1) * 100:+5.1f}%)"
                    f"   decode {dec:7.3f} ({(dec / base[1] - 1) * 100:+5.1f}%)",
                    flush=True,
                )
    finally:
        studio.luau(clear + 'return "ok"')


if __name__ == "__main__":
    main()
