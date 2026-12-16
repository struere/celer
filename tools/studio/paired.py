"""Compare two Celer source trees in Studio, on the workloads of benchmarks/paired.luau.

    python tools/studio/paired.py build --before build/before/src
    (open build/paired/CelerPaired.rbxl in Studio, with its MCP server enabled)
    python tools/studio/paired.py edit --group broadcast --out build/studio-edit.csv
    python tools/studio/paired.py startup --out build/studio-startup.csv
    python tools/studio/paired.py live --out build/studio-live.csv
    python tools/studio/paired.py fresh --out build/studio-fresh.csv

`build` makes a place that holds both trees and nothing else of yours. `edit` and
`startup` run in the Edit datamodel with simulated networking; `live` presses
Play and sends to one real client through real remotes, then stops. `fresh`
presses Play once per sample and loads only one tree, so what one tree leaves in
memory cannot help the other. Keep these kinds of numbers apart. Every run first says how much faster a --!native
module is there: about 1 means native code is off. Nothing is saved.
"""

import argparse
import csv
import json
import math
import pathlib
import subprocess
import time

from studio import Studio

ROOT = pathlib.Path(__file__).resolve().parents[2]
HERE = pathlib.Path(__file__).resolve().parent / "paired"
OUT = ROOT / "build" / "paired"
PLACE = "CelerPaired.rbxl"


def percentile(values, p):
    ordered = sorted(values)
    return ordered[min(len(ordered), max(1, math.ceil(len(ordered) * p))) - 1]


def spread(values):
    return f"{percentile(values, 0.5):8.4f} [{percentile(values, 0.1):.4f}-{percentile(values, 0.9):.4f}]"


def compare(label, pairs):
    """`pairs`: [before, after] milliseconds, one per round."""
    before, after = [a for a, _ in pairs], [b for _, b in pairs]
    # One median per order, as in benchmarks/lib/paired.luau.
    orders = [[math.log(b / a) for a, b in pairs[start::2] if a > 0 and b > 0] for start in (0, 1)]
    medians = [percentile(order, 0.5) for order in orders if order]
    change = (math.exp(sum(medians) / len(medians)) - 1) * 100 if medians else 0
    print(f"  {label:16s} {spread(before)} -> {spread(after)}  {change:+6.1f}%")


def build(args):
    def module(path):
        return {"$path": str(pathlib.Path(path).resolve())}

    def celer(path):
        return {**module(path), "$attributes": {"CelerLocalRemotes": True}}

    lib = ROOT / "benchmarks" / "lib"
    tree = {
        "$className": "DataModel",
        "ReplicatedStorage": {
            "$className": "ReplicatedStorage",
            "Before": celer(args.before),
            "After": celer(args.after),
            "Control": {"$className": "RemoteEvent"},
            "Bench": {
                "$className": "Folder",
                "Cases": module(lib / "cases.luau"),
                "Paired": module(lib / "paired.luau"),
                "Startup": module(lib / "startup.luau"),
                "NativeCheck": {**module(HERE / "NativeCheck.luau"), "Native": module(HERE / "Native.luau")},
                "LiveValues": module(HERE / "LiveValues.luau"),
            },
        },
        "ServerScriptService": {
            "$className": "ServerScriptService",
            "Live": module(HERE / "Live.server.luau"),
            "Fresh": module(HERE / "Fresh.server.luau"),
        },
        "StarterPlayer": {
            "$className": "StarterPlayer",
            "StarterPlayerScripts": {"$className": "StarterPlayerScripts", "Live": module(HERE / "Live.client.luau")},
        },
    }
    OUT.mkdir(parents=True, exist_ok=True)
    project = OUT / "paired.project.json"
    project.write_text(json.dumps({"name": "CelerPaired", "tree": tree}), encoding="utf-8")
    subprocess.run(["rojo", "build", str(project), "-o", str(OUT / PLACE)], check=True)
    print((OUT / PLACE).resolve())


class Edit:
    def __init__(self, place):
        self.studio = Studio(place)
        self.code = (HERE / "Edit.luau").read_text(encoding="utf-8")
        print(f"native speedup here: {self.run(what='native')['native']:.2f}x")

    def run(self, **data):
        return json.loads(self.studio.luau(self.code, data))


def write(path, header, rows):
    if path:
        with open(path, "w", newline="", encoding="utf-8") as file:
            writer = csv.writer(file, lineterminator="\n")
            writer.writerow(header)
            writer.writerows(rows)
        print(f"wrote {len(rows)} raw rows to {path}")


def edit(args):
    vm = Edit(args.place)
    rows = []
    for index, case in enumerate(vm.run(what="list"), 1):
        if (args.group and case["group"] != args.group) or args.match not in case["name"]:
            continue
        phases = vm.run(what="case", index=index, pairs=args.pairs, warmups=args.warmups)
        alloc = phases.pop("allocKB")[0]
        print(f"{case['group']}: {case['name']} ({alloc[0]:.0f} -> {alloc[1]:.0f} KB a frame)")
        for phase in ("enqueue", "flush", "deliver", "receive"):
            if phase in phases:
                compare(phase, phases[phase])
                rows += [[case["group"], case["name"], phase, i, *pair] for i, pair in enumerate(phases[phase], 1)]
    write(args.out, ["group", "case", "phase", "pair", "before_ms", "after_ms"], rows)


def startup(args):
    vm = Edit(args.place)
    rows = []
    phases = ["require", "register", "first send", "first receive", "second send", "second receive"]
    for workload in ("scalars", "all families"):
        pairs = vm.run(what="startup", workload=workload, pairs=args.pairs)
        for pair in pairs:
            for times in pair:
                times["longest step"], times["total"] = max(times.values()), sum(times.values())
        print(f"{workload}:")
        for phase in phases + ["longest step", "total"]:
            values = [[times[phase] * 1000 for times in pair] for pair in pairs]
            compare(phase, values)
            rows += [[workload, phase, i, *value] for i, value in enumerate(values, 1)]
    for which, copies in zip(("before", "after"), vm.run(what="copies")):
        print(f"{which}: five copies in a row, ms to register everything:", " ".join(f"{sum(c.values()) * 1000:.1f}" for c in copies))
    picks = [vm.run(what="picks", swap=i % 2 == 1) for i in range(args.loads)]
    for which, name in enumerate(("before", "after")):
        counts = {}
        for run in picks:
            for pick in run[which]["picks"]:
                counts[pick] = counts.get(pick, 0) + 1
        print(f"{name}: picks in {args.loads} loads:", ", ".join(f"{pick} {count}" for pick, count in sorted(counts.items())))
        print(f"{name}: time of the fast path over the plain one:", ", ".join(
            f"{timing} {percentile(ratios, 0.5):.2f} [{min(ratios):.2f}-{max(ratios):.2f}]"
            for timing in sorted(picks[0][which]["ratios"])
            for ratios in [[run[which]["ratios"][timing] for run in picks]]
        ))
    fields = [pick.split("=")[0] for pick in picks[0][1]["picks"]]
    print("after: ms per answer:", ", ".join(
        f"{field} {percentile([run[1]['ms'][i] for run in picks], 0.5):.2f}" for i, field in enumerate(fields)
    ))
    write(args.out, ["workload", "phase", "pair", "before_ms", "after_ms"], rows)


def play(studio, seconds=240):
    """Presses Play, waits for the scripts to finish and returns the console."""
    studio.tool("start_stop_play", is_start=True)
    try:
        deadline = time.time() + seconds
        while True:
            time.sleep(3)
            log = studio.tool("get_console_output")
            if "CELER_LIVE done" in log or time.time() > deadline:
                return log
    finally:
        studio.tool("start_stop_play", is_start=False)


def fresh(args):
    studio = Studio(args.place)
    rows, samples = [], {}
    only = "game:GetService('ReplicatedStorage').Bench:SetAttribute('Only', {}) return 'ok'"
    try:
        for i in range(args.pairs):
            for tree in ("Before", "After") if i % 2 == 0 else ("After", "Before"):
                studio.luau(only.format(f"'{tree}'"))
                log = play(studio, 120)
                failed = [line for line in log.splitlines() if "CELER_FRESH_FAILED" in line]
                if failed:
                    raise SystemExit(f"a value arrived wrong in a fresh session: {failed[-1]}")
                found = [line for line in log.splitlines() if "CELER_FRESH {" in line]
                if not found:
                    raise SystemExit(f"no result from a fresh session:\n{log[-2000:]}")
                result = json.loads(found[-1][found[-1].index("{") :])
                assert result["tree"] == tree, result
                for name, (ms, decode) in result["ms"].items():
                    samples.setdefault(name, {"Before": [], "After": []})[tree].append((ms, decode))
                    rows.append([i + 1, tree, name, ms, decode, result["heapMB"]])
                time.sleep(2)
    finally:
        studio.luau(only.format("nil"))
    for name, trees in samples.items():
        print(name)
        for column, label in enumerate(("frame", "deliver")):
            compare(label, list(zip([s[column] for s in trees["Before"]], [s[column] for s in trees["After"]])))
    print(f"VM heap: {min(r[5] for r in rows):.0f}-{max(r[5] for r in rows):.0f} MB")
    write(args.out, ["session", "tree", "case", "frame_ms", "deliver_ms", "heap_mb"], rows)


def live(args):
    studio = Studio(args.place)
    log = play(studio)
    (OUT / "live.log").write_text(log, encoding="utf-8")
    rows = []
    for line in log.splitlines():
        if "CELER_LIVE" not in line:
            continue
        text = line[line.index("CELER_LIVE") + len("CELER_LIVE ") :]
        if not text.startswith("sample "):
            print(text)
            continue
        name, raw = text[len("sample ") :].split(" [", 1)
        samples, _ = json.JSONDecoder().raw_decode("[" + raw)
        print(name)
        for column, phase in enumerate(("enqueue", "flush")):
            pairs = [[pair[0][column], pair[1][column]] for pair in samples]
            compare(phase, pairs)
            rows += [[name, phase, i, *pair] for i, pair in enumerate(pairs, 1)]
    if "CELER_LIVE done" not in log:
        raise SystemExit(f"the live run did not finish; see {OUT / 'live.log'}")
    write(args.out, ["case", "phase", "pair", "before_ms", "after_ms"], rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(required=True)
    command = commands.add_parser("build")
    command.add_argument("--before", required=True, type=pathlib.Path, help="baseline src/ directory")
    command.add_argument("--after", default=ROOT / "src", type=pathlib.Path)
    command.set_defaults(run=build)
    for run in (edit, startup, live, fresh):
        command = commands.add_parser(run.__name__)
        command.add_argument("--place", default=PLACE, help="name of the open place")
        command.add_argument("--out", help="raw samples, as CSV")
        command.set_defaults(run=run)
        if run is edit:
            command.add_argument("--group", choices=["broadcast", "send", "typed", "receive"])
            command.add_argument("--match", default="")
            command.add_argument("--warmups", type=int, default=7)
        if run is not live:
            command.add_argument("--pairs", type=int, default=8 if run is fresh else 21)
        if run is startup:
            command.add_argument("--loads", type=int, default=12, help="loads to count probe picks over")
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
