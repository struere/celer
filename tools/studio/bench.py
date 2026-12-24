"""Run the Studio throughput bench with the current Celer, then put the place back.

    python tools/studio/bench.py --tests Booleans --runs 10 --rounds 12
    python tools/studio/bench.py --libs blinkblox --runs 3 --rounds 4
    python tools/studio/bench.py --also CelerPrev=build/prev/src --libs core --runs 3

The place's own scripts are backed up inside it, the current src/ is swapped in
as Celer, extra source trees can run beside it (--also Name=srcdir, each keeping
its remotes to itself), and everything is restored afterwards. Nothing is saved.
"CelerGenerated" is the current src/ with generated struct codecs; the place's
CelerGeneratedCodecs module holds them, so rebuild the place after regenerating.
Every run and the median are printed; raw console logs go to --out.
"""

import argparse
import collections
import csv
import json
import math
import pathlib
import statistics
import time

from studio import Studio

ROOT = pathlib.Path(__file__).resolve().parents[2]
BENCH = "game.ReplicatedStorage.Bench"

CORE_OTHERS = ["Courier", "QuickNet", "QuickNetSquaredNew"]
BLINKBLOX_OTHERS = [
    "BlinkBlox",
    "Blink",
    "Zap",
    "NetRayCompile",
    "NetRayChecked",
    "ByteNet",
    "Packet",
    "Warp",
    "Satset",
    "Roblox",
]
EXTRA_OTHERS = ["BitNet", "Lync", "PakNet", "Squash", "VoidSentryUltimate"]
# Celer with generated struct codecs: a second copy of src/, not another library.
GENERATED = "CelerGenerated"
ALL_OTHERS = [GENERATED] + CORE_OTHERS + BLINKBLOX_OTHERS + EXTRA_OTHERS
PRESETS = {
    "all": ALL_OTHERS,
    "core": CORE_OTHERS,
    "blinkblox": CORE_OTHERS + BLINKBLOX_OTHERS,
}

BACKUP = f"""local storage = game:GetService("ServerStorage")
local bench = {BENCH}
if storage:FindFirstChild("CelerBenchBackup") then
	return "a backup is already there"
end
local backup = Instance.new("Folder")
backup.Name = "CelerBenchBackup"
for _, name in {{ "celer", "celergenerated" }} do
	local module = bench.Vendor:FindFirstChild(name)
	if module then
		module:Clone().Parent = backup
	end
end
bench.Libraries:Clone().Parent = backup
bench.Config:Clone().Parent = backup
backup.Parent = storage
return "backed up" """

RESTORE = f"""local storage = game:GetService("ServerStorage")
local bench = {BENCH}
local backup = storage:FindFirstChild("CelerBenchBackup")
if not backup then
	return "nothing to restore"
end
for _, name in {{ "Libraries", "Config" }} do
	bench[name]:Destroy()
	backup[name].Parent = bench
end
for _, module in bench.Vendor:GetChildren() do
	if backup:FindFirstChild(module.Name) or module:GetAttribute("CelerBenchCopy") then
		module:Destroy()
	end
end
for _, module in backup:GetChildren() do
	module.Parent = bench.Vendor
end
backup:Destroy()
return "restored" """


def resolve_libs(spec: str, extra_names: list[str]) -> list[str]:
    """Resolve --libs preset or comma-separated list, adding Celer and --also names."""
    if spec in PRESETS:
        base = list(PRESETS[spec])
    else:
        base = [item.strip() for item in spec.split(",") if item.strip()]
    ordered: list[str] = []
    for name in base + list(extra_names):
        if name not in ordered:
            ordered.append(name)
    return ordered


def configure(
    studio: Studio, names: list[str], tests: list[str], rounds: int, run_libs: list[str], fires: int = 0
) -> None:
    """Add adapters for extra copies and say what to run."""
    studio.luau(
        f"""local bench = {BENCH}
local libraries = bench.Libraries
local source = libraries.Celer.Source
local needle = 'require("../Vendor/celer")'
assert(string.find(source, needle, 1, true), "the Celer adapter has changed")

local function adapterFor(vendor)
	local at = string.find(source, needle, 1, true)
	-- Keep the copy's remotes inside its own module, so copies do not collide.
	local require_ = "require((function()\\n\\tlocal module = script.Parent.Parent.Vendor." .. vendor
		.. "\\n\\tmodule:SetAttribute(\\"CelerLocalRemotes\\", true)\\n\\treturn module\\nend)())"
	return string.sub(source, 1, at - 1) .. require_ .. string.sub(source, at + #needle)
end

local listing = libraries.Source
for _, name in data.names do
	if name ~= "Celer" then
		local adapter = Instance.new("ModuleScript")
		adapter.Name = name
		adapter.Source = adapterFor(string.lower(name))
		adapter.Parent = libraries
		local entry = 'Celer = {{ Vendor = "celer" }},'
		local from, to = string.find(listing, entry, 1, true)
		assert(from, "the library list has changed")
		listing = string.sub(listing, 1, to) .. "\\n\\t" .. name .. ' = {{ Vendor = "' .. string.lower(name) .. '" }},'
			.. string.sub(listing, to + 1)
	end
end
libraries.Source = listing

local copySet = {{}}
for _, name in data.names do
	copySet[name] = true
end
for _, name in data.run do
	if not copySet[name] then
		local block = string.match(listing, "%f[%a_]" .. name .. "%s*=%s*(%b{{}})")
		assert(block, "Bench place is missing library '" .. name .. "' in Libraries; rebuild bench-courier.rbxl (rojo build bench.project.json -o ../../bench-courier.rbxl)")
		local vendor = string.match(block, 'Vendor%s*=%s*"([^"]+)"')
		if vendor then
			assert(bench.Vendor:FindFirstChild(vendor), "Bench place is missing Vendor." .. vendor .. " for '" .. name .. "'; rebuild bench-courier.rbxl")
		end
	end
end

local quoted = {{}}
for _, name in data.run do
	table.insert(quoted, '"' .. name .. '"')
end
local config = bench.Config.Source
local replaced
config, replaced = string.gsub(config, "Libraries = %b{{}},", function()
	local out = "Libraries = {{ " .. table.concat(quoted, ", ") .. " }},"
	if #data.tests > 0 then
		out ..= '\\n\\tTests = {{ "' .. table.concat(data.tests, '", "') .. '" }},'
	end
	return out
end, 1)
assert(replaced == 1, "Config has no Libraries list")
config, replaced = string.gsub(config, "Rounds = %d+,", "Rounds = " .. data.rounds .. ",", 1)
assert(replaced == 1, "Config has no Rounds")
if data.fires > 0 then
	config, replaced = string.gsub(config, "FiresPerFrame = %d+,", "FiresPerFrame = " .. data.fires .. ",", 1)
	assert(replaced == 1, "Config has no FiresPerFrame")
end
bench.Config.Source = config
return "configured" """,
        {"names": names, "run": run_libs, "tests": tests, "rounds": rounds, "fires": fires},
    )


def play(studio: Studio, minutes: float) -> str:
    """Play until the results are printed, and return the console."""
    studio.tool("start_stop_play", is_start=True)
    text = ""
    try:
        deadline = time.time() + minutes * 60
        time.sleep(30)
        while time.time() < deadline:
            text = studio.tool("get_console_output")
            if "Throughput results" in text:
                break
            time.sleep(8)
    finally:
        studio.tool("start_stop_play", is_start=False)
    return text


def parse(text: str) -> dict:
    """{(test, library): row_dict} from the harness's Throughput tables."""
    results, test = {}, None
    for raw in text[text.index("Throughput results") :].splitlines():
        line = raw.strip()
        if not line.startswith("|"):
            continue
        inner = line[1:-1] if line.endswith("|") else line[1:]
        cells = [cell.strip() for cell in inner.split("|")]
        if len(cells) >= 8 and cells[1] == "FPS":
            test = cells[0]
        elif line.startswith("|Memory"):
            test = None
        elif test and len(cells) >= 8:
            if all(c and set(c) <= {"-", ":"} for c in cells[:8]):
                continue
            lib = cells[0]
            wrong_data = lib.endswith(" (wrong data)")
            if wrong_data:
                lib = lib[: -len(" (wrong data)")]
            if cells[1] == "unsupported":
                results[(test, lib)] = {
                    "fps": None,
                    "unsupported": True,
                    "wrong_data": wrong_data,
                    "bytes_per_msg": "",
                    "lost": "",
                    "alloc": "",
                    "heap_mb": "",
                }
            elif cells[1].isdigit() or cells[1] == "-":
                results[(test, lib)] = {
                    "fps": int(cells[1]) if cells[1].isdigit() else None,
                    "unsupported": False,
                    "wrong_data": wrong_data,
                    "bytes_per_msg": cells[3],
                    "lost": cells[5],
                    "alloc": cells[6],
                    "heap_mb": cells[7],
                }
    return results


def read_probe(studio: Studio) -> dict:
    """Inspect Celer's load-time probe results on the pushed `src/` inside Studio's VM."""
    raw = studio.luau(
        f"""local bench = {BENCH}
local hasShared = type(shared) == "table"
local prev = if hasShared then rawget(shared, "__CelerLoadProbe4") else nil
if hasShared then
	rawset(shared, "__CelerLoadProbe4", nil)
end
local mod = bench.Vendor.celer:Clone()
local Codecs = require(mod.Codecs)
local p = Codecs.probeResults
local out = {{
	vec3ZeroType = type(Vector3.zero),
	vec3ZeroTypeof = typeof(Vector3.zero),
	vectorLibType = type(vector),
	vectorMagnitudeType = if type(vector) == "table" then type((vector :: any).magnitude) else "nil",
	hasVector3Builtin = p.hasVector3Builtin,
	u8EncodeMode = p.u8EncodeMode,
	useStringForU8Decode = p.useStringForU8Decode,
	useStringForU8Array = p.useStringForU8Array,
	useStringForStringArray = p.useStringForStringArray,
	useStringForStringArrayEncode = p.useStringForStringArrayEncode,
	useStringForStringArrayDecode = p.useStringForStringArrayDecode,
	useStringForU8StructArray = p.useStringForU8StructArray,
	useLutForU8StructEncode = p.useLutForU8StructEncode,
	useStrByteForU8StructDecode = p.useStrByteForU8StructDecode,
	useStringForDictEncode = p.useStringForDictEncode,
	useStringForDictDecode = p.useStringForDictDecode,
	useRowsForBoolDecode = p.useRowsForBoolDecode,
	useTreeForBoolEncode = p.useTreeForBoolEncode,
	useIpairsForVec3Encode = p.useIpairsForVec3Encode,
	timings = p.timings,
}}
mod:Destroy()
if hasShared then
	rawset(shared, "__CelerLoadProbe4", prev)
end
return game:GetService("HttpService"):JSONEncode(out)"""
    )
    return json.loads(raw)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tests", default="", help="comma separated; default all six")
    parser.add_argument("--libs", default="all", help="preset (all, core, blinkblox) or comma-separated library names")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--rounds", type=int, default=4, help="rounds inside each run; 1 can leave a library unsampled")
    parser.add_argument("--fires", type=int, default=0, help="messages per frame (FiresPerFrame); 0 keeps the place's value")
    parser.add_argument("--also", action="append", default=[], metavar="Name=srcdir")
    parser.add_argument("--out", default=str(ROOT / "build" / "studio"))
    parser.add_argument("--csv", default="", help="optional path to write parsed CSV rows")
    args = parser.parse_args()

    copies = dict(item.split("=", 1) for item in args.also)
    names = ["Celer"] + list(copies)
    run_libs = resolve_libs(args.libs, names)
    tests = [t for t in args.tests.split(",") if t]
    n_tests = len(tests) if tests else 6
    timeout_minutes = max(20, math.ceil(len(run_libs) * n_tests * args.rounds * 0.25) + 10)
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    studio = Studio()
    # A run that was interrupted may have left its copy in the place.
    print(studio.luau(RESTORE))
    print(studio.luau(BACKUP))
    runs = collections.defaultdict(list)
    csv_rows: list[list[str]] = []
    try:
        studio.luau(f"{BENCH}.Vendor.celer:Destroy() return 'ok'")
        studio.push_tree(f"{BENCH}.Vendor", "celer", ROOT / "src")
        if GENERATED in run_libs:
            studio.luau(
                f"""local module = {BENCH}.Vendor:FindFirstChild("celergenerated")
assert(module, "Bench place is missing Vendor.celergenerated; rebuild bench-courier.rbxl")
module:Destroy()
return "ok" """
            )
            studio.push_tree(f"{BENCH}.Vendor", "celergenerated", ROOT / "src")
        probe = read_probe(studio)
        (out / "probe.json").write_text(json.dumps(probe, indent=2) + "\n", encoding="utf-8")
        v3 = probe["timings"]["vec3Encode"]
        print(
            f"studio probe: vec3={probe['vec3ZeroType']}/{probe['vec3ZeroTypeof']} "
            f"mag={probe['vectorMagnitudeType']} v3builtin={probe['hasVector3Builtin']} "
            f"vec3Ipairs={probe['useIpairsForVec3Encode']} ({v3['ipairs'] * 1000:.3f} vs {v3['unroll4'] * 1000:.3f} ms)"
        )
        print(
            f"studio flags: u8={probe['u8EncodeMode']}/dec={probe['useStringForU8Decode']} "
            f"str={probe['useStringForStringArrayEncode']}/{probe['useStringForStringArrayDecode']} "
            f"ent={probe['useLutForU8StructEncode']}/{probe['useStrByteForU8StructDecode']} "
            f"dict={probe['useStringForDictEncode']}/{probe['useStringForDictDecode']} "
            f"bool={probe['useTreeForBoolEncode']}/{probe['useRowsForBoolDecode']}",
            flush=True,
        )
        for name, source in copies.items():
            studio.push_tree(f"{BENCH}.Vendor", name.lower(), source)
            studio.luau(f'{BENCH}.Vendor.{name.lower()}:SetAttribute("CelerBenchCopy", true) return "ok"')
        configure(studio, names, tests, args.rounds, run_libs, args.fires)
        for number in range(1, args.runs + 1):
            text = play(studio, minutes=timeout_minutes)
            (out / f"run{number}.txt").write_text(text, encoding="utf-8")
            if "Throughput results" not in text:
                raise SystemExit(f"run {number} gave no results; see {out / f'run{number}.txt'}")
            for (test_name, lib_name), entry in parse(text).items():
                runs[(test_name, lib_name)].append(entry)
                status = (
                    "unsupported"
                    if entry["unsupported"]
                    else ("wrong_data" if entry["wrong_data"] else ("ok" if entry["fps"] is not None else "no_samples"))
                )
                csv_rows.append(
                    [
                        str(number),
                        test_name,
                        lib_name,
                        "" if entry["fps"] is None else str(entry["fps"]),
                        entry["bytes_per_msg"],
                        entry["lost"],
                        entry["alloc"],
                        entry["heap_mb"],
                        status,
                    ]
                )
            print(f"run {number} of {args.runs} done", flush=True)
    finally:
        print(studio.luau(RESTORE))

    if args.csv:
        csv_path = pathlib.Path(args.csv)
        csv_path.parent.mkdir(parents=True, exist_ok=True)
        with csv_path.open("w", newline="", encoding="utf-8") as fh:
            writer = csv.writer(fh)
            writer.writerow(
                ["run", "test", "library", "fps", "bytes_per_msg", "lost_pct", "client_alloc_b", "server_heap_mb", "status"]
            )
            writer.writerows(csv_rows)
        print(f"\nWrote CSV results to {csv_path}")

    for test in sorted({test for test, _ in runs}):
        print(f"\n{test}")
        rows = []
        unsupported_libs = []
        for (t, library), entries in runs.items():
            if t != test:
                continue
            if all(e["unsupported"] for e in entries):
                unsupported_libs.append(library)
                continue
            values = [e["fps"] for e in entries]
            sampled = [v for v in values if v is not None]
            med = statistics.median(sampled) if sampled else -1.0
            bytes_vals = [e["bytes_per_msg"] for e in entries if e["bytes_per_msg"]]
            lost_vals = sorted({e["lost"] for e in entries if e["lost"] not in ("", "0.0%")})
            wrong_any = any(e["wrong_data"] for e in entries)
            rows.append((med, library, values, bytes_vals[-1] if bytes_vals else "", lost_vals, wrong_any))
        for median, library, values, b_msg, lost_vals, wrong_any in sorted(rows, key=lambda r: (r[0], r[1]), reverse=True):
            shown = f"{median:6.1f}" if median >= 0 else "  none"
            extra = []
            if b_msg:
                extra.append(f"{b_msg} B/msg")
            if lost_vals:
                extra.append(f"[LOST {','.join(lost_vals)}]")
            if wrong_any:
                extra.append("[WRONG DATA]")
            suffix = ("  " + " ".join(extra)) if extra else ""
            print(f"  {library:20} median {shown}   runs {['no samples' if v is None else v for v in values]}{suffix}")
        if unsupported_libs:
            print(f"  unsupported: {', '.join(sorted(unsupported_libs))}")


if __name__ == "__main__":
    main()
