"""Time Data.Any and Data.oneOf in Studio against typed schemas and QuickNet² Any.

    python tools/studio/any_bench.py --place CelerSignalImmediate.rbxl --quicknet ../quicknet-squared/src

Needs any place open in Studio (Edit mode) with Studio's MCP server enabled. The
current src/ and QuickNet²'s src/ are copied into ReplicatedStorage.AnyBench,
`any_bench.luau` runs in the Edit datamodel (it first checks that every Roblox
datatype comes back exactly), and the folder is removed afterwards. Nothing is
saved.
"""

import argparse
import json
import pathlib
import statistics

from studio import Studio

ROOT = pathlib.Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--place", required=True, help="file name of the open place")
    parser.add_argument("--quicknet", required=True, type=pathlib.Path, help="QuickNet² src/ directory")
    parser.add_argument("--passes", type=int, default=5)
    args = parser.parse_args()

    studio = Studio(args.place)
    studio.luau(
        "local f = game.ReplicatedStorage:FindFirstChild('AnyBench') or Instance.new('Folder')"
        " f.Name = 'AnyBench' f.Parent = game.ReplicatedStorage return 'ok'"
    )
    try:
        studio.push_tree("game.ReplicatedStorage.AnyBench", "Celer", ROOT / "src")
        studio.push_tree("game.ReplicatedStorage.AnyBench", "QN", args.quicknet)
        code = (pathlib.Path(__file__).parent / "any_bench.luau").read_text(encoding="utf-8")
        runs = [json.loads(studio.luau(code)) for _ in range(args.passes)]
    finally:
        studio.luau("local f = game.ReplicatedStorage:FindFirstChild('AnyBench') if f then f:Destroy() end return 'ok'")

    failures = sorted({f for run in runs for f in run["failures"]})
    print("exactness failures:", failures or "none")
    print("microseconds per encode + decode, median of passes (bytes)")
    for name in runs[0]["timings"]:
        row = runs[0]["timings"][name]
        cells = []
        for key, label in (("any", "Data.Any"), ("quicknet", "QuickNet2 Any"), ("typed", "typed")):
            values = [run["timings"][name][key] for run in runs if key in run["timings"][name]]
            if values:
                cells.append(f"{label} {statistics.median(values):.3f} ({row.get(key + 'Bytes')})")
            elif key == "quicknet" and "quicknetError" in row:
                cells.append(f"{label} raised: {row['quicknetError'][:60]}")
        print(f"  {name:16s}", " | ".join(cells))
    for name in runs[0]["oneOf"]:
        values = [run["oneOf"][name][0] for run in runs]
        print(f"  {name:28s} {statistics.median(values):.3f} ({runs[0]['oneOf'][name][1]})")


if __name__ == "__main__":
    main()
