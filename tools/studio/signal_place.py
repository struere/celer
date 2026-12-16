"""Build an isolated place for signal parity probes and paired Studio timings.

python tools/studio/signal_place.py --before build/signal-qualification/baseline/src
Open the generated place in Studio and press Play. Rebuild with --mode Deferred
and repeat in that place. Output reports native
and Celer behavior, then seven samples of [return ms, completion ms, threads].
"""

import argparse
import json
import pathlib
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before", required=True, type=pathlib.Path)
    parser.add_argument("--candidate", default=pathlib.Path("src"), type=pathlib.Path)
    parser.add_argument("--mode", choices=["Immediate", "Deferred", "Default"], default="Immediate")
    parser.add_argument("--out", type=pathlib.Path, default=pathlib.Path("build/signal-qualification"))
    args = parser.parse_args()
    tests = pathlib.Path(__file__).resolve().parent / "signals"
    for root in [args.before, args.candidate]:
        if not (root / "Signal.luau").is_file():
            parser.error(f"expected a Celer source tree under {root}")
    args.out.mkdir(parents=True, exist_ok=True)

    def module(path):
        return {"$path": str(path.resolve())}

    tree = {
        "$className": "DataModel",
        "Workspace": {"$className": "Workspace", "$properties": {"SignalBehavior": args.mode}},
        "ReplicatedStorage": {
            "$className": "ReplicatedStorage",
            "Before": {**module(args.before), "$attributes": {"CelerLocalRemotes": True}},
            "Candidate": {**module(args.candidate), "$attributes": {"CelerLocalRemotes": True}},
            "Probe": module(tests / "Probe.luau"),
            "Control": {"$className": "RemoteEvent"},
            "Reference": {"$className": "RemoteEvent"},
        },
        "ServerStorage": {"$className": "ServerStorage", "Owner": module(tests / "Owner.server.luau")},
        "ServerScriptService": {
            "$className": "ServerScriptService",
            "Benchmark": module(tests / "Benchmark.luau"),
            "Run": {**module(tests / "Run.server.luau"), "$attributes": {"ConfiguredMode": args.mode}},
        },
        "StarterPlayer": {
            "$className": "StarterPlayer",
            "StarterPlayerScripts": {
                "$className": "StarterPlayerScripts",
                "Receiver": module(tests / "Receiver.client.luau"),
            },
        },
    }
    project = args.out / f"CelerSignal{args.mode}.project.json"
    place = args.out / f"CelerSignal{args.mode}.rbxl"
    project.write_text(json.dumps({"name": "CelerSignal", "tree": tree}), encoding="utf-8")
    subprocess.run(["rojo", "build", str(project), "-o", str(place)], check=True)
    print(place.resolve())


if __name__ == "__main__":
    main()
