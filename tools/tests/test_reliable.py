"""Deterministic checks for reliable.luau. No timings, subprocesses or CPU load."""
from collections import Counter
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "benchmarks/lib"))

import benchmark_host as host
import reliable as run
import reliable_stats as stats


CASE = ["core", "native", "Numbers"]
PLAN = dict(version=1, cases=[CASE], seed=12345, blocks=12, max_cpu=35, cpus=8,
            max_wait=2, retries=1, affinity="0x55", executable="lune")


def fake_worker(tree, case, executable):
    return {"affinity": "0x55", "cpu": [18, 19], "stdout":
            "\t".join(["ROW", *case, "40", "1", "0.8", "1.1", "0.4", "0.6", "1000", "10", "0"])}


def simulate(plan=PLAN, worker=fake_worker, quiet=10, probes=20):
    log = StringIO()
    with (patch.object(host, "worker", side_effect=worker) as launch,
          patch.object(host, "probe_ms", side_effect=probes if isinstance(probes, list) else None,
                       return_value=probes),
          patch.object(host, "quiet_sample", side_effect=quiet if isinstance(quiet, list) else None,
                       return_value=quiet),
          redirect_stdout(StringIO())):
        run.collect(plan, Path("trees"), log)
    return [json.loads(line) for line in log.getvalue().splitlines()], launch.call_count


class Decisions(unittest.TestCase):
    def check(self, expected, values, controls=None):
        rows = [{"A": 1, "B": b, "Z": z} for b, z in zip(values, controls or [1] * len(values))]
        self.assertEqual(stats.analyze(rows, 1)["status"], expected)

    def test_statistics(self):
        self.check("PASS", [1.04] * 12)
        self.check("FAIL", [1.06] * 12)
        self.check("INCONCLUSIVE", [1.05] * 12)
        self.check("INCONCLUSIVE", [1.00, 1.11] * 6)
        self.check("INCONCLUSIVE", [1.00] * 12, [1.1, 0.9] * 6)
        self.check("INCONCLUSIVE", [0.8] * 6)
        self.check("UNSTABLE", [1.4] * 12, [1.06] * 12)
        self.check("UNSTABLE", [0.8] * 12, [0.94] * 12)
        self.assertEqual(stats.interval(range(12)), dict(low=2, median=5.5, high=9))
        self.assertEqual(stats.interval(range(12), 24), dict(low=0, median=5.5, high=11))

    def test_baseline_trend_overrides_a_clear_result(self):
        blocks = [dict(A=x, Z=x, B=0.8*x) for x in [1]*6 + [1.08]*6]
        self.assertEqual(stats.analyze(blocks, 1)["status"], "UNSTABLE")
        cases = [{"status": s} for s in ("PASS", "INCONCLUSIVE", "FAIL", "UNSTABLE")]
        for k in range(4):
            self.assertEqual(stats.overall(cases[:k+1]), cases[k]["status"])

    def test_order_balance(self):
        cases = list(stats.csv_times(ROOT / "benchmarks/results/baseline.csv"))
        self.assertEqual(len(cases), 24)
        orders = list(run.schedule(dict(PLAN, cases=cases)))
        self.assertEqual(len(orders), 12*24)
        for case in cases:
            counts = Counter(o for k, o in orders if k == case)
            self.assertEqual(len(counts), 6)
            self.assertEqual(set(counts.values()), {2})

    def test_legacy_csv_cannot_pass(self):
        with tempfile.TemporaryDirectory() as folder, redirect_stdout(StringIO()):
            root = Path(folder)
            text = ",".join(stats.HEADER) + '\ncore,native,"a,b",40,1.00,1,1,1,1,1,1,1\n'
            for name in ["ab-A", "ab-B", "ba-B", "ba-A"]:
                (root / f"{name}.csv").write_text(text)
            self.assertEqual(stats.audit(root), "INCONCLUSIVE")
            for change in ["1.10", "0.91"]:
                (root / "ba-A.csv").write_text(text.replace("1.00", change))
                self.assertEqual(stats.audit(root), "UNSTABLE")
            for bad in [text.replace("1.00", "nan"), text.replace("a,b", "c"), text + text.splitlines()[1]]:
                (root / "ba-A.csv").write_text(bad)
                with self.assertRaises(ValueError):
                    stats.audit(root)


class Monitoring(unittest.TestCase):
    def test_busy_then_quiet_and_probe_recovery(self):
        self.assertEqual(host.busy((10, 40), (85, 140)), 25)
        with self.assertRaises(ValueError):
            host.busy((1, 1), (1, 1))
        attempts, calls = simulate(quiet=[99] + [5]*13, probes=[20, 20, 31] + [20]*22)
        self.assertEqual([len(a["checks"]) for a in attempts[:2]], [2, 2])
        self.assertEqual(calls, 36)
        self.assertEqual(run.summarize(PLAN, iter(attempts))["status"], "PASS")

    def test_bad_worker_load_replays_the_whole_triple(self):
        def noisy(tree, case, executable):
            sample = fake_worker(tree, case, executable)
            if not seen:
                sample["cpu"] = [90]
                sample["stdout"] = sample["stdout"].replace("\t1\t0.8\t1.1", "\t8\t0.8\t8.1")
            seen.append(tree)
            return sample

        seen = []
        attempts, calls = simulate(worker=noisy)
        self.assertEqual(calls, 39)
        self.assertEqual(seen[:3], seen[3:6])
        result = run.summarize(PLAN, iter(attempts))
        self.assertEqual(result["rejected_attempts"], 1)
        self.assertEqual(result["reasons"], {"system CPU over limit": 1})
        self.assertEqual(result["rows"][0]["candidate"]["median"], 1)

    def test_slow_candidate_alone_never_causes_retries(self):
        def slow(tree, case, executable):
            sample = fake_worker(tree, case, executable)
            if tree.name == "B":
                sample["stdout"] = sample["stdout"].replace("\t1\t0.8\t1.1", "\t8\t0.8\t8.1")
            return sample
        attempts, calls = simulate(worker=slow)
        self.assertEqual(calls, 36)
        self.assertEqual(run.summarize(PLAN, iter(attempts))["status"], "FAIL")

    def test_wait_budget_and_speed_budget(self):
        with patch.object(run.time, "monotonic", side_effect=[0, 1, 2]):
            attempts, calls = simulate(quiet=98)
        self.assertEqual(calls, 0)
        self.assertEqual(run.summarize(PLAN, iter(attempts))["status"], "UNSTABLE")
        attempts, calls = simulate(probes=[20, 25, 20, 25])
        self.assertEqual(calls, 6)
        self.assertEqual(run.summarize(PLAN, iter(attempts))["status"], "UNSTABLE")

    def test_invalid_attempts(self):
        attempts, _ = simulate()
        for bad in [attempts[1:], attempts[:-1], attempts*2]:
            with self.assertRaises(ValueError):
                run.summarize(PLAN, iter(bad))
        sample = attempts[0]["workers"][0]
        for updates in [{"affinity": "off"}, {"cpu": []}, {"stdout": sample["stdout"]*2},
                        {"stdout": "unexpected warning\n" + sample["stdout"]},
                        {"stdout": sample["stdout"].replace("Numbers", "Dict")},
                        {"stdout": sample["stdout"].replace("0.8", "nan")}]:
            with self.assertRaises(ValueError), patch.dict(sample, updates):
                run.summarize(PLAN, iter(attempts))

    def test_replay_and_snapshot_integrity(self):
        with tempfile.TemporaryDirectory() as folder:
            src = Path(folder) / "src"
            src.mkdir()
            (src / "init.luau").write_text("return {}")
            out = Path(folder) / "results"
            with self.assertRaises(ValueError):
                run.snapshot(src / "nested", src, src)
            trees = run.snapshot(out, src, src)
            with self.assertRaises(FileExistsError):
                run.snapshot(out, src, src)
            config, log = out / "plan.json", out / "attempts.jsonl"
            config.write_text(json.dumps(dict(PLAN, trees=trees)))
            attempts, _ = simulate()
            raw = "".join(json.dumps(a) + "\n" for a in attempts)
            log.write_text(raw)
            (out / "sha256").write_text(run.digest(config) + "\n" + run.digest(log) + "\n")
            self.assertEqual(run.read_run(out)["status"], "PASS")
            log.write_text(raw + "\n")
            with self.assertRaises(ValueError):
                run.read_run(out)
            log.write_text(raw)
            (out / "trees/B/src/init.luau").write_text("return 1")
            with self.assertRaises(ValueError):
                run.read_run(out)


if __name__ == "__main__":
    unittest.main()
