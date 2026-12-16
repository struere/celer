"""Decision rules for Celer's interleaved throughput check. No host access."""
import csv
from math import comb, isfinite, sqrt
from statistics import median

LIMIT = 1.05
MIN_BLOCKS = 12
CODES = {"PASS": 0, "FAIL": 1, "INCONCLUSIVE": 4, "UNSTABLE": 6}
HEADER = "suite mode test frames median_ms p10_ms p90_ms encode_ms decode_ms fps bytes_per_msg alloc_kb_per_frame".split()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def csv_times(path):
    times = {}
    with path.open(encoding="utf-8-sig", newline="") as csv_file:
        rows = csv.reader(csv_file, strict=True)
        require(next(rows, []) == HEADER, f"unexpected header in {path}")
        for fields in rows:
            require(len(fields) == len(HEADER), f"incomplete row in {path}")
            case = tuple(fields[:3])
            ms = float(fields[4])
            require(all(case) and case not in times and isfinite(ms) and ms > 0 and int(fields[3]) > 0,
                    f"invalid or duplicate row {case} in {path}")
            times[case] = ms
    require(times, f"no cases in {path}")
    return times


def parse_worker(output, case):
    rows = [line.split("\t") for line in output.splitlines() if line.strip()]
    require(len(rows) == 1 and len(rows[0]) == len(HEADER) + 1 and rows[0][:4] == ["ROW", *case],
            f"missing, duplicate or mismatched ROW for {case}: {output[-500:]}")
    fields = rows[0][4:]
    values = [float(v) for v in fields]
    require(all(isfinite(v) and v >= 0 for v in values) and 40 <= int(fields[0]) <= 250
            and 0 < values[2] <= values[1] <= values[3] and values[6] > 0 and values[7] > 0,
            f"invalid worker metrics for {case}")
    return values[1]


def audit(folder):
    # Four whole-suite summaries have no independent within-block samples.
    a, b, b2, a2 = (csv_times(folder / f"{name}.csv") for name in ("ab-A", "ab-B", "ba-B", "ba-A"))
    require(a.keys() == b.keys() == a2.keys() == b2.keys(), "different workloads across CSVs")
    drift_a = [a2[k] / a[k] for k in a]
    drift_b = [b2[k] / b[k] for k in b]
    flagged = [sum(outside(v) for v in values) for values in (drift_a, drift_b)]
    for label, shifts, count in zip(("A", "B"), (drift_a, drift_b), flagged):
        print(f"{label} repeat outside +/-5%: {count}/{len(a)}, median {percent(median(shifts))}")
    both = sum(b[k] / a[k] > LIMIT and b2[k] / a2[k] > LIMIT for k in a)
    print(f"Candidate over +5% in both orders: {both}/{len(a)}. No independent blocks in aggregate CSVs.")
    return "UNSTABLE" if any(flagged) else "INCONCLUSIVE"


def outside(value):
    return value < 0.95 or value > LIMIT


def percent(ratio):
    return f"{(ratio - 1) * 100:+.2f}%"


def interval(ratios, comparisons=1):
    """Exact sign-test interval for a median, with two tails of at most 0.025/m."""
    ordered = sorted(ratios)
    n = len(ordered)
    # P(Binomial(n, 1/2) <= k) <= 1 / (40 * comparisons).
    cumulative = 0
    rank = 0
    for k in range(n // 2):
        cumulative += comb(n, k)
        if cumulative * 40 * comparisons > 2**n:
            break
        rank = k
    return {"median": median(ordered), "low": ordered[rank], "high": ordered[-1-rank]}


def analyze(blocks, comparisons):
    # Never treat frames within a worker as independent samples.
    control = interval([r["Z"] / r["A"] for r in blocks])
    effect = interval([r["B"] / sqrt(r["A"] * r["Z"]) for r in blocks], comparisons)
    half = len(blocks) // 2
    drift = {arm: median(r[arm] for r in blocks[half:]) / median(r[arm] for r in blocks[:half])
             for arm in "AZ"}
    if outside(control["median"]):
        status, reason = "UNSTABLE", "identical copies differ by over 5%"
    elif min(drift.values()) > LIMIT or max(drift.values()) < 0.95:
        status, reason = "UNSTABLE", "both copies drifted over 5% between halves"
    elif len(blocks) < MIN_BLOCKS:
        status, reason = "INCONCLUSIVE", "smoke run"
    elif outside(control["low"]) or outside(control["high"]):
        status, reason = "INCONCLUSIVE", "identical-copy interval too wide"
    elif effect["low"] > LIMIT:
        status, reason = "FAIL", "interval above +5%"
    elif effect["high"] < LIMIT:
        status, reason = "PASS", "interval below +5%"
    else:
        status, reason = "INCONCLUSIVE", "interval touches +5%"
    return {"status": status, "reason": reason, "blocks": len(blocks),
            "candidate": effect, "control": control, "baseline_drift": drift}


def overall(rows):
    require(rows, "no results")
    for status in ("UNSTABLE", "FAIL", "INCONCLUSIVE", "PASS"):
        if any(row["status"] == status for row in rows):
            return status
    raise ValueError("unknown result")
