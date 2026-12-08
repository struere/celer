"""Run the Studio throughput bench with the current Celer, then put the place back.

    python tools/studio/bench.py --tests Booleans --runs 10 --rounds 12
    python tools/studio/bench.py --also CelerPrev=build/prev/src --runs 3

The place's own scripts are backed up inside it, the current src/ is swapped in
as Celer, extra source trees can run beside it (--also Name=srcdir, each keeping
its remotes to itself), and everything is restored afterwards. Nothing is saved.
Every run and the median are printed; raw console logs go to --out.
"""

import argparse
import collections
import pathlib
import statistics
import time

from studio import Studio

ROOT = pathlib.Path(__file__).resolve().parents[2]
BENCH = "game.ReplicatedStorage.Bench"
OTHERS = "Courier,QuickNet,QuickNetSquaredNew"

BACKUP = f"""local storage = game:GetService("ServerStorage")
local bench = {BENCH}
if storage:FindFirstChild("CelerBenchBackup") then
	return "a backup is already there"
end
local backup = Instance.new("Folder")
backup.Name = "CelerBenchBackup"
bench.Vendor.celer:Clone().Parent = backup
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
	if module.Name == "celer" or module:GetAttribute("CelerBenchCopy") then
		module:Destroy()
	end
end
backup.celer.Parent = bench.Vendor
backup:Destroy()
return "restored" """


def configure(studio: Studio, names: list, tests: list, rounds: int) -> None:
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
bench.Config.Source = config
return "configured" """,
        {"names": names, "run": OTHERS.split(",") + names, "tests": tests, "rounds": rounds},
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
    """{(test, library): fps} from the harness's tables; None where it had no samples."""
    results, test = {}, None
    for line in text[text.index("Throughput results") :].splitlines():
        cells = line.strip().strip("|").split("|")
        if len(cells) >= 8 and cells[1] == "FPS":
            test = cells[0]
        elif line.startswith("|Memory"):
            test = None
        elif test and len(cells) >= 8 and (cells[1].isdigit() or cells[1] == "-"):
            results[(test, cells[0])] = int(cells[1]) if cells[1].isdigit() else None
    return results


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tests", default="", help="comma separated; default all six")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--rounds", type=int, default=4, help="rounds inside each run; 1 can leave a library unsampled")
    parser.add_argument("--also", action="append", default=[], metavar="Name=srcdir")
    parser.add_argument("--out", default=str(ROOT / "build" / "studio"))
    args = parser.parse_args()

    copies = dict(item.split("=", 1) for item in args.also)
    names = ["Celer"] + list(copies)
    tests = [t for t in args.tests.split(",") if t]
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    studio = Studio()
    # A run that was interrupted may have left its copy in the place.
    print(studio.luau(RESTORE))
    print(studio.luau(BACKUP))
    runs = collections.defaultdict(list)
    try:
        studio.luau(f"{BENCH}.Vendor.celer:Destroy() return 'ok'")
        studio.push_tree(f"{BENCH}.Vendor", "celer", ROOT / "src")
        for name, source in copies.items():
            studio.push_tree(f"{BENCH}.Vendor", name.lower(), source)
            studio.luau(f'{BENCH}.Vendor.{name.lower()}:SetAttribute("CelerBenchCopy", true) return "ok"')
        configure(studio, names, tests, args.rounds)
        for number in range(1, args.runs + 1):
            text = play(studio, minutes=20)
            (out / f"run{number}.txt").write_text(text, encoding="utf-8")
            if "Throughput results" not in text:
                raise SystemExit(f"run {number} gave no results; see {out / f'run{number}.txt'}")
            for key, fps in parse(text).items():
                runs[key].append(fps)
            print(f"run {number} of {args.runs} done", flush=True)
    finally:
        print(studio.luau(RESTORE))

    for test in sorted({test for test, _ in runs}):
        print(f"\n{test}")
        rows = []
        for (t, library), values in runs.items():
            if t == test:
                sampled = [v for v in values if v is not None]
                rows.append((statistics.median(sampled) if sampled else 0, library, values))
        for median, library, values in sorted(rows, reverse=True):
            shown = f"{median:6.1f}" if median else "  none"
            print(f"  {library:20} median {shown}   runs {['no samples' if v is None else v for v in values]}")


if __name__ == "__main__":
    main()
