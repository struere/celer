"""Run via lune run benchmarks/reliable.luau. Python 3.10+, standard library only."""
import argparse
import csv
import hashlib
import itertools
import json
import os
from pathlib import Path
import platform
import random
import shutil
import subprocess
import sys
import time

import benchmark_host as host
from reliable_stats import (CODES, analyze, audit, csv_times, overall, parse_worker,
                            percent, require)

ROOT = Path(__file__).resolve().parents[2]
ARMS = "AZB"  # Z is a second, byte-identical copy of A.
SPEED_LIMIT = 1.20
HARNESS = ("benchmarks/throughput.luau", "benchmarks/lib/pin.luau", "rokit.toml")


def schedule(plan):
    rng = random.Random(plan["seed"])
    cases = plan["cases"].copy()
    orders = list(itertools.permutations(ARMS))
    for _ in range(plan["blocks"] // 6):
        batches = [rng.sample(orders, 6) for _ in cases]
        for i in range(6):
            indices = list(range(len(cases)))
            rng.shuffle(indices)
            for j in indices:
                yield cases[j], "".join(batches[j][i])


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fingerprint(folder, pattern="*"):
    h = hashlib.sha256()
    for file in sorted(folder.rglob(pattern)):
        if file.is_file():
            h.update(file.relative_to(folder).as_posix().encode() + b"\0")
            h.update(digest(file).encode())
    return h.hexdigest()


def snapshot(out, before, after):
    for source in (before, after):
        require((source / "init.luau").is_file(), f"missing {source}/init.luau")
        require(not out.is_relative_to(source), "output must be outside both source trees")
    out.mkdir(parents=True)
    trees = out / "trees"
    for arm, source in (("A", before), ("B", after)):
        tree = trees / arm
        original = fingerprint(source, "*.luau")
        for file in source.rglob("*.luau"):
            target = tree / "src" / file.relative_to(source)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(file, target)
        require(fingerprint(tree / "src") == original == fingerprint(source, "*.luau"),
                f"{source} changed while being copied")
        for name in HARNESS:
            (tree / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, tree / name)
    shutil.copytree(trees / "A", trees / "Z")
    require(all(digest(trees / "A" / f) == digest(trees / "B" / f) for f in HARNESS),
            "benchmark files changed during snapshot")
    return {arm: fingerprint(trees / arm) for arm in ARMS}


def prepare(args):
    cases = [list(k) for k in csv_times(ROOT / "benchmarks/results/baseline.csv")
             if (not args.suite or k[0] == args.suite) and (not args.mode or k[1] == args.mode)
             and args.match.lower() in k[2].lower()]
    require(cases, "no workloads matched")
    mask = host.affinity()
    executable = host.lune_binary()
    version = subprocess.check_output([executable, "--version"], text=True).strip()
    hashes = snapshot(args.out.resolve(), args.before.resolve(), args.after.resolve())
    return {"version": 1, "lune": version, "executable": executable, "platform": platform.platform(),
            "affinity": mask, "arguments": sys.argv[1:], "python": platform.python_version(),
            "trees": hashes, "cases": cases, "seed": args.seed, "blocks": args.blocks,
            "max_cpu": args.max_cpu, "max_wait": args.max_wait, "retries": args.retries,
            "cpus": os.cpu_count() or 1}


def speed_ok(reference, value):
    return reference / SPEED_LIMIT <= value <= reference * SPEED_LIMIT


def wait_for_quiet(plan, reference):
    start = time.monotonic()
    samples = []
    while True:
        cpu = host.quiet_sample()
        probe = host.probe_ms() if cpu <= plan["max_cpu"] else None
        samples.append({"cpu": cpu, "probe_ms": probe})
        elapsed = time.monotonic() - start
        ready = probe is not None and (reference is None or speed_ok(reference, probe))
        if ready or elapsed >= plan["max_wait"]:
            if ready and len(samples) > 1:
                print(f"Resuming after {elapsed:.1f}s")
            return {"wait_s": elapsed, "checks": samples, "ready": ready}
        if len(samples) == 1:
            cause = f"CPU {cpu:.1f}%" if probe is None else f"fixed-work probe {probe:.1f} ms"
            print(f"Waiting for a quiet window ({cause})")


def interference(plan, attempt, reference):
    if not attempt["ready"]:
        return "quiet-window timeout"
    # The benchmark itself uses roughly one logical processor while active.
    if max(v for worker in attempt["workers"] for v in worker["cpu"]) > plan["max_cpu"] + 100 / plan["cpus"]:
        return "system CPU over limit"
    before, after = attempt["checks"][-1]["probe_ms"], attempt["after_ms"]
    if not speed_ok(reference, after) or not speed_ok(before, after):
        return "fixed-work speed changed"
    return None


def collect(plan, trees, log):
    reference = None
    total = plan["blocks"] * len(plan["cases"])
    for index, (case, order) in enumerate(schedule(plan), 1):
        for retry in range(plan["retries"] + 1):
            attempt = wait_for_quiet(plan, reference)
            attempt.update(case=case, order=order, workers=[])
            if attempt["ready"]:
                if reference is None:
                    reference = attempt["checks"][-1]["probe_ms"]
                for arm in order:
                    worker = host.worker(trees / arm, case, plan["executable"])
                    parse_worker(worker["stdout"], case)  # errors are fatal even in a noisy block
                    attempt["workers"].append(worker)
                attempt["after_ms"] = host.probe_ms()
            reason = interference(plan, attempt, reference)
            log.write(json.dumps(attempt, allow_nan=False) + "\n")
            log.flush()
            print(f"[{index}/{total}] {'/'.join(case)} {order} {reason or 'recorded'}")
            if not reason:
                break
            if not attempt["ready"] or retry == plan["retries"]:
                return


def checked_attempt(plan, attempt, case, order, reference):
    require((attempt["case"], attempt["order"]) == (case, order), "unexpected workload or order")
    checks = attempt["checks"]
    require(checks and attempt["wait_s"] >= 0, "missing quiet checks")
    for i, sample in enumerate(checks):
        cpu, probe = sample["cpu"], sample["probe_ms"]
        require(0 <= cpu <= 100 and (probe is not None) == (cpu <= plan["max_cpu"]), "bad CPU sample")
        require(probe is None or 0 < probe < float("inf"), "bad fixed-work sample")
        ready = probe is not None and (reference is None or speed_ok(reference, probe))
        require(ready == (i == len(checks) - 1 and attempt["ready"]), "inconsistent quiet checks")
    if not attempt["ready"]:
        require(not attempt["workers"] and attempt["wait_s"] >= plan["max_wait"], "early timeout")
        return reference, {}
    reference = reference or checks[-1]["probe_ms"]
    require(len(attempt["workers"]) == 3 and 0 < attempt["after_ms"] < float("inf"), "incomplete block")
    block = {}
    for arm, worker in zip(order, attempt["workers"]):
        require(worker["affinity"] == plan["affinity"], "worker pin changed")
        require(worker["cpu"] and all(0 <= x <= 100 for x in worker["cpu"]), "bad worker CPU")
        block[arm] = parse_worker(worker["stdout"], case)
    return reference, block


def summarize(plan, attempts):
    rows = {tuple(case): [] for case in plan["cases"]}
    rejections = {}
    paused = 0.0
    reference = stopped = None
    for case, order in schedule(plan):
        for retry in range(plan["retries"] + 1):
            attempt = next(attempts, None)
            require(attempt is not None, "truncated measurement log")
            reference, block = checked_attempt(plan, attempt, case, order, reference)
            if len(attempt["checks"]) > 1 or not attempt["ready"]:
                paused += attempt["wait_s"]
            reason = interference(plan, attempt, reference)
            if not reason:
                rows[tuple(case)].append(block)
                break
            rejections[reason] = rejections.get(reason, 0) + 1
            if not attempt["ready"] or retry == plan["retries"]:
                stopped = f"{'/'.join(case)}: {reason}"
                break
        if stopped:
            break
    require(next(attempts, None) is None, "unexpected extra attempts")
    results = [{"case": case, **analyze(blocks, len(rows))}
               for case, blocks in rows.items() if len(blocks) == plan["blocks"]]
    return {"status": "UNSTABLE" if stopped else overall(results), "stopped": stopped,
            "rejected_attempts": sum(rejections.values()), "reasons": rejections,
            "paused_s": paused, "rows": results,
            "completed_blocks": sum(map(len, rows.values())), "planned_blocks": len(rows) * plan["blocks"]}


def read_run(out):
    plan_path, log = out / "plan.json", out / "attempts.jsonl"
    require((out / "sha256").read_text() == digest(plan_path) + "\n" + digest(log) + "\n",
            "plan or measurement log changed")
    plan = json.loads(plan_path.read_text())
    require(plan["version"] == 1 and plan["trees"]["A"] == plan["trees"]["Z"], "invalid plan")
    for arm in ARMS:
        require(fingerprint(out / "trees" / arm) == plan["trees"][arm], f"tree {arm} changed")
    with log.open(encoding="utf-8") as stream:
        return summarize(plan, (json.loads(line) for line in stream))


def report(result):
    def show(interval):
        return f"{percent(interval['median'])} [{percent(interval['low'])}, {percent(interval['high'])}]"

    for row in result["rows"]:
        print(f"{row['status']:12} {'/'.join(row['case'])}  B {show(row['candidate'])}  "
              f"A'/A {show(row['control'])}  {row['reason']}")
    print(f"{result['completed_blocks']}/{result['planned_blocks']} blocks, "
          f"{result['rejected_attempts']} rejected attempts, {result['paused_s']:.1f}s waiting")
    if result["stopped"]:
        print(result["stopped"])
    if any(tuple(row["case"]) == ("core", "native", "Booleans") for row in result["rows"]):
        print("Native Booleans: fresh processes can miss real losses. Check active work separately "
              "with benchmarks/confirm.luau --rounds 0 (see docs/BENCHMARKING.md).")
    return result["status"]


def main():
    cli = argparse.ArgumentParser(prog="lune run benchmarks/reliable.luau", allow_abbrev=False)
    cli.add_argument("before", nargs="?", type=Path)
    cli.add_argument("after", nargs="?", type=Path)
    cli.add_argument("--out", type=Path, help="fresh result directory")
    cli.add_argument("--suite", choices=["core", "receive", "fivearg"])
    cli.add_argument("--mode", choices=["native", "interpreted"])
    cli.add_argument("--match", default="", help="substring of workload name")
    cli.add_argument("--seed", type=int, default=1)
    cli.add_argument("--blocks", type=int, default=12, help="multiple of six, 6 for smoke only")
    cli.add_argument("--max-cpu", type=float, default=35, help="machine CPU percentage before each block")
    cli.add_argument("--max-wait", type=float, default=120, help="seconds per quiet window")
    cli.add_argument("--retries", type=int, default=2, help="extra attempts per contaminated block")
    offline = cli.add_mutually_exclusive_group()
    offline.add_argument("--read", type=Path, help="recompute from a saved run")
    offline.add_argument("--audit", type=Path, help="check repeated trees in ab-A/ab-B/ba-B/ba-A.csv")
    args = cli.parse_args()
    if args.read or args.audit:
        if len(sys.argv) != 3:
            cli.error("offline modes take only a directory")
        return report(read_run(args.read)) if args.read else audit(args.audit)
    if not (args.before and args.after and args.out):
        cli.error("provide both source trees and --out")
    if (args.blocks < 6 or args.blocks % 6 or not 0 < args.max_cpu < 100
            or args.retries < 0 or not 0 < args.max_wait < float("inf")):
        cli.error("invalid block count, CPU limit, wait or retry budget")
    out = args.out
    plan = prepare(args)
    print(f"{plan['lune']}, affinity {plan['affinity']}, {len(plan['cases'])} cases, "
          f"{args.blocks} blocks each. A and Z are identical. Evidence: {out}")
    plan_path, log = out / "plan.json", out / "attempts.jsonl"
    plan_path.write_text(json.dumps(plan, indent=2), encoding="utf-8")
    with log.open("x", encoding="utf-8") as stream:
        collect(plan, out / "trees", stream)
    (out / "sha256").write_text(digest(plan_path) + "\n" + digest(log) + "\n")
    result = read_run(out)
    (out / "summary.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
    return report(result)


if __name__ == "__main__":
    try:
        verdict = main()
        print(verdict)
        sys.exit(CODES[verdict])
    except host.PinError as error:
        print(f"Pin failed: {error}", file=sys.stderr)
        sys.exit(3)
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, csv.Error, subprocess.SubprocessError) as error:
        print(f"INVALID: {error}", file=sys.stderr)
        sys.exit(5)
