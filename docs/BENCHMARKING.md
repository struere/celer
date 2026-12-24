# Benchmarking Celer

## Studio benchmark (19 libraries)

Courier's repository (`github.com/XoifaiI/Courier`, MIT) provides a multi-library
throughput bench (`bench-courier.rbxl` in the sibling `celer-bench/` directory,
kept outside the Celer repository so no third-party library source enters `celer/`).

### Benchmark libraries and lifted limits

To ensure **0% packet loss** under 250–1,000 payloads/frame, traffic-refusal caps
are lifted identically across every library (verified via `fetch.sh` assertions):

- **Core:** `Celer` (`Config.MaxPacketSize = 2_000_000`, `MaxCallsPerFrame = 65535`),
  `Courier` (`d9f8f7d`, `MaxFrameBytes = 16_777_216`), `QuickNet` (`edba9a2`,
  `MaxPacketSize = 2_000_000`, `MaxCallsPerFrame = 65535`, rate limit disabled),
  `QuickNetSquaredNew` (`QuickNet² 0.6.2`).
- **BlinkBlox `Benchmarks.md` additions:** `BlinkBlox` (`v1.6.3`, raised
  `MaxPacketSize`/`MaxEventsPerPacket`/`InboundBytesPerSecond`/`InboundBurst`),
  `Blink` (`v0.18.9`), `Zap` (`v0.6.29`), `NetRayCompile` (`v0.2.1`,
  `DecodeStruct = Table`, default `Validate = Off`), `NetRayChecked` (`v0.2.1`,
  `DecodeStruct = Table`, `Validate = Full` + raised receive/decode budgets),
  `ByteNet` (`92addc1` / v0.4.3; supports `Booleans`, `Entities`, `Numbers`,
  `Vectors`), `Packet` (`1.7.0`, 8,000-byte server cap lifted), `Warp`
  (`1.1.0-pre8`, 8,000-byte server cap lifted, `Schema.vector3f32`), `Satset`
  (`v0.6.0`, token bucket set to `math.huge` in `Libraries/Satset.luau`),
  `Roblox` (raw `RemoteEvent`).
- **Courier extras:** `BitNet` (`f16394b`), `Lync` (`3dbcbd3`), `PakNet`
  (`v0.9.0` + `Pack v0.12.1`), `Squash` (`v5.0.0`), `VoidSentryUltimate` (`V1.2.0`).

### Setup from scratch

1. Clone Courier and check out `d9f8f7d` (`87133dc`+ replaced the six throughput
   tests). If rebuilding `courier/compiler` on Rust 1.96.1, replace
   `set.isolate_lowest_one()` in `crates/compiler/layout/packing.rs` with
   `set & set.wrapping_neg()`.
2. In `celer-bench/courier/bench/`, run `"C:\Program Files\Git\bin\bash.exe" fetch.sh`
   (Git Bash, so Windows compiler executables run natively), copy `celer/src` into
   `vendor/celer`, and rebuild the place:

   ```sh
   rojo build bench.project.json -o ../../bench-courier.rbxl
   ```

3. Open `bench-courier.rbxl` in Roblox Studio with Studio's MCP server enabled, or
   press Play directly after selecting `Libraries` in `Bench/Config.luau`.

### Driving Studio from the command line

```sh
python tools/studio/bench.py --libs all --runs 3 --rounds 4 --csv build/studio.csv
python tools/studio/bench.py --libs blinkblox --tests Booleans,Entities --runs 3
python tools/studio/bench.py --libs core --tests Numbers,Vectors --fires 1000 --runs 10
python tools/studio/bench.py --libs core --also Before=build/before/src --runs 3
python tools/studio/micro.py now=src before=build/before/src --tests Strings
```

`bench.py` accepts `--libs` presets (`all`, `blinkblox`, `core`) or a
comma-separated library list, verifies every requested library is present in the
place, swaps in `src/`, scales its timeout with library/round counts, flags any
non-zero `Lost` or `(wrong data)` rows, optionally writes `--csv`, and restores
the place without saving it.

### Reading Studio results

- FPS is the whole frame, both sides, in one Studio process; noise is about ±10%.
  Run at least three times and compare medians.
- All active libraries are loaded in the same session; compare libraries within
  one run.
- Check whether `@native` is active; in our Studio Play Solo setup everything runs
  interpreted.
- FPS moves in steps of 4 and Studio caps at 240.

### Listener parity and dispatch timings

`tools/studio/signal_place.py` builds a separate place that checks Celer's
listeners against a native `BindableEvent` and RemoteEvent and times old against
new dispatch:

```sh
mkdir -p build/head-src && git archive HEAD src | tar -x -C build/head-src
python tools/studio/signal_place.py --before build/head-src/src --mode Immediate
python tools/studio/signal_place.py --before build/head-src/src --mode Deferred
```

Open each generated place (`build/signal-qualification/CelerSignal<mode>.rbxl`)
and press Play. The output prints `SIGNAL_TRACE` (native against Celer),
`SIGNAL_NETWORK_PASS`, `SIGNAL_WORKERS`, `SIGNAL_OWNERSHIP_PASS`,
`SIGNAL_FLUSH_OWNER` (whether each copy still sends after the script that first
sent is destroyed; `before` is expected to be `false` for releases up to
0.1.2), one `SIGNAL_SAMPLE` line per workload
(seven paired rounds of `[return ms, completion ms, worker threads]`), then
`SIGNAL_PASS` or `SIGNAL_FAIL`.

### `Data.Any` and `Data.oneOf` timings

```sh
python tools/studio/any_bench.py --place CelerSignalImmediate.rbxl --quicknet ../quicknet-squared/src
```

Any place open in Studio works. The script first checks that every Roblox
datatype comes back from `Data.Any` exactly, then times encode plus decode for
`Data.Any`, typed schemas and QuickNet²'s `Any` type, and `Data.oneOf` against a
plain schema.

---

# The Celer Lune benchmark

`lune run benchmarks/throughput.luau` times Celer alone across the six Courier
workloads, receive modes (`Data.columns`, `Data.refilled`, `Data.view`), and 5-arg
zero-alloc dispatch, both interpreted and `@native`. Each case runs in an
isolated process.

```powershell
lune run benchmarks/throughput.luau --out build/new.csv
lune run benchmarks/compare.luau benchmarks/results/baseline.csv build/new.csv
```

**Pinning.** On Windows, `throughput.luau`, `paired.luau`, `startup.luau`,
`u8_inputs.luau` and `confirm.luau` run themselves and their workers on the performance cores only, through
`benchmarks/pinned.ps1`, which stops if it cannot. Left alone, Windows moves a
process that stays busy for a second or two to an efficiency core, and the same
frame then takes twice as long. Start your own drivers the same way:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 python my-driver.py
```

`--suite core|receive|fivearg`, `--mode interpreted|native`, and `--rounds N`
narrow or shorten a run. A case runs in a process that holds little else, so a
small change in what Celer leaves in memory when it loads can move the decode
times by 5–15%. `--heap MB` keeps that much other memory alive, as a game does;
repeat a regression with it before you blame a codec.

Compare files from the same workloads when checking a change. With
`--fail-on-regression`, a missing baseline workload or a slower median beyond
`--threshold` makes the command fail. Use `--check-stability` to require the
same workload set in both files and flag changes in either direction.

## Comparing two source trees

`throughput.luau` reuses one payload and counts the flush and the dispatch as
decoding. `paired.luau` loads two source trees in one process, sends the same
new payloads through both in turn, and times enqueue, flush and delivery apart.
It checks outside the timed region that every value arrives and that both trees
send the same packets. Listeners only record what they see (`Signal` catches and
warns about a listener that raises, so an assert there cannot fail a run); the
check frame then asserts that every value arrived, that none was wrong and that no
comparison raised. A wrong value makes the worker exit nonzero and the parent
stop with the case's name and the diagnostic. `--fault first|last|throw` changes
only the value a check frame expects, to prove it: packets and call counts stay
the same. `tools/tests/paired_validation.spec.luau` runs that, with a passing
control, as part of `tools/verify.luau`.

```powershell
mkdir build/before; git archive HEAD src | tar -x -C build/before
lune run benchmarks/paired.luau build/before/src src --group broadcast --out build/broadcast.csv
lune run benchmarks/startup.luau build/before/src src --out build/startup.csv
```

`git archive` takes the last commit; copy `src` instead to compare against work
that is not committed. The groups:

- `broadcast`: 32 `FireAllClients` calls to 1, 8 and 32 recipients.
- `send`: single calls, among them calls that leave room for four or only one in
  a packet, and `Data.oneOf`.
- `typed`: the arrays and maps whose codecs the probes choose.
- `receive`: 250 messages of 100 six-`u8` rows, read not at all, one field a row
  and in full, for each receive mode.

`--match text`, `--mode interpreted|native`, `--pairs N` and `--warmups N` narrow
a run. Each row shows the median and p10–p90 of both trees in milliseconds, then
the change. The trees take turns to go first and going second can cost more (30 µs
against 18 for the smallest case on a live Studio server), so the change is the
mean of the two orders' median ratios. Give the same tree twice to see the noise: 21
pairs stay within about 3% on most rows and 8% on those under 0.1 ms.

`startup.luau` times a first require, registration, send and receive, for a
schema of scalars and for one that uses every probed codec family.

`u8_inputs.luau` times the three `u8` array writers over eight kinds of input and
seven lengths, and shows which one automatic mode picks. The load probe's own
sample is mostly zeros, and the best writer depends on that. Choose a design with
`--seeds training` and report `--seeds validation`. Around 512 elements its
24 rounds only resolve about 15%.

```sh
lune run benchmarks/u8_inputs.luau src --mode native --seeds validation --out build/u8.csv
```

Do not judge a change that touches what loading leaves behind (probes, caches,
module-level tables) by one pair of full runs. A fresh worker holds so little that
the collector can settle into one of two cycles (a heap that peaks near 4.2 MB or
near 5.7 MB at 1.2 MB a frame, decoding the same bytes with the same functions up
to 25% apart), and which one depends on how the load went. Record the cycle
(`gcinfo()` before and after each frame, outside the timers), alternate orders, use
tens of workers a side and repeat with `--heap 64`.

## Comparing throughput while using the PC

Use `reliable.luau` for an additional check when load varies. It runs the
same `throughput.luau --worker` cases in short groups on Windows or Linux.
It needs Python 3.10+ (`python` on Windows or `python3` on Linux), with no
extra packages. The existing throughput and release gates stay in force.

From the repository root, give it two source directories and a new output
directory. For a first check of the machine, give it the same tree twice.

```powershell
lune run benchmarks/reliable.luau src src --mode native --match FiveArgs --out build/self-1 --seed 811
lune run benchmarks/reliable.luau build/before/src src --out build/comparison-1 --seed 812
lune run benchmarks/reliable.luau --read build/comparison-1
```

Without filters this covers the 24 rows in `benchmarks/results/baseline.csv`.
Only their names are used. Use `--suite core|receive|fivearg`,
`--mode native|interpreted` and a case-insensitive `--match` substring to
focus on particular rows. Only the selected rows contribute to the outcome.
Choose the sample count, seed and load limits before starting. Each row gets
12 blocks by default (36 fresh workers). `--blocks` accepts multiples of six.
Six is a smoke test and cannot pass or fail.

### What happens during a block

The command freezes the source and worker files. A and Z contain identical
baseline code. B is the candidate. The three run once each per block, in all
six orders equally often, with the order of cases shuffled each round. Each
worker uses the default heap, auto probes, 250 sends a frame, adaptive warmup
and measurement, and the stock delivery-count checks. Allocation timing is off.
Windows uses the usual pinned job and checks the driver and each actual Lune
worker's affinity. Leave other benchmarks and builds until the run finishes.

- Before each block, the driver waits for a 400 ms window at or below
  `--max-cpu 35` percent system CPU. It also times a fixed amount of unrelated
  CPU work outside the worker, taking the median of three probes. A speed
  change by a factor greater than 1.20 from the first quiet probe triggers a
  wait. `--max-wait 120` bounds each wait in seconds.
- During each worker the driver samples system CPU about every 250 ms,
  allowing one logical CPU above the idle-window limit for the benchmark.
  After the block it checks probe speed against both the starting and first
  quiet probes. Excess load or a speed change rejects the **whole** block.
  The same order runs again after a quiet window, with `--retries 2` extra
  attempts at most. Worker errors always stop the run. A slow Celer result
  by itself never triggers a retry.
- These limits are heuristics. The probe can flag clock or scheduling changes
  without identifying the cause. Short bursts, another task on the same core,
  shared caches and changes in garbage collection can still affect the run.
  For a decision near the limit, use an idle machine.

### Reading the result

The observation is one block. The candidate ratio is its worker median divided
by the geometric mean of the two baseline medians. The control ratio is Z/A.
Positive changes mean slower. The report gives the median and a two-sided
sign-test interval using ordered block ratios. Under independent sampling it
targets at least 95% coverage, with Bonferroni correction across the selected
candidate rows. Control intervals are per row. With 12 blocks across all
24 cases the candidate interval spans the full observed range. Plan more
blocks in advance if greater precision is needed.

| Result | Exit | Interpretation |
| --- | --- | --- |
| PASS | 0 | Every selected candidate interval lies below +5% and the control intervals stay within ±5%. |
| FAIL | 1 | A row with adequate controls has its whole interval above +5%. |
| INCONCLUSIVE | 4 | The interval touches +5%, the identical-copy interval is too wide, or the run is too short. |
| UNSTABLE | 6 | Waiting or retries ran out, the control median moved outside ±5%, or both baseline copies drifted over 5% in the same direction between the first and second halves. |

An unstable run takes precedence, followed by any supported failure and then
any inconclusive row. Inspect individual rows as well. Exit 2 means bad usage,
3 means pinning failed, and 5 means invalid data or a worker error.
Keep the complete directory. `plan.json` records settings and hashes,
`attempts.jsonl` includes rejected blocks and quiet checks, and `summary.json`
holds ratios and decisions. `--read` verifies the frozen trees and checksums
and recomputes from the raw attempts.

For an old two-order run, `lune run benchmarks/reliable.luau --audit build/old/data`
reads `ab-A.csv`, `ab-B.csv`, `ba-B.csv` and `ba-A.csv`. It flags a repeated
tree moving outside ±5% as unstable. Four aggregate CSVs alone can only
establish instability or leave the comparison inconclusive.

**Native Booleans needs a separate check.** Fresh processes have missed a
deliberate slowdown even with good identical-code controls. For the active
cost, use the shared-process study below with the saved `trees/A/src` and
`trees/B/src` and `--rounds 0`. Keep the two results separate. A pass here
covers only fresh-process throughput in Lune. These checks do not establish
correctness, Roblox performance or approval for release.

## When the gate flags native Booleans

The flagged row can be a real slowdown, or identical code in another heap state.
`confirm.luau` is a second check for that one row, in native Lune:

1. Keep the failed result and its CSVs. Nothing below cancels it.
2. Put both versions' `src` in folders (see above), close what you can, and run the
   check once, with a seed you have not used:

   ```powershell
   lune run benchmarks/confirm.luau build/before/src src --out build/confirm-1 --seed 41007
   ```

   It takes about 8 minutes. `--rounds 0` runs only the paired half, in 2.
3. Read `build/confirm-1/verdict.md` and go by the exit code:

| Exit | Verdict | What to do |
| ---: | --- | --- |
| 0 | Paired interval wholly below +5%, controls passed, fresh processes clean (or skipped, which the report says) | Report it next to the failed gate. Accepting the change is still a release decision |
| 1 | Paired interval wholly above +5% | The change slows the work itself. Fix it |
| 4 | Inconclusive: the interval reaches +5%, the load orders conflict, a control failed, too few samples, or fresh processes are not clean | The warning stands. Do not run it again for a better answer; change the code or find a new question |
| 5 | Invalid: wrong value, packet, affinity or source, or a missing or repeated worker | Fix the cause, then use a new folder. The old one keeps the evidence |

2 is a bad command line and 3 a failed pin.

**What it does.** The paired study loads both trees in one process and alternates
frames of `throughput.luau`'s own Booleans workload, with each tree loaded first once
in each of 12 blocks. It also runs an identical copy of "before", and copies of
"after" with one and two extra table copies a decode. If those three cannot be told
apart, there is no verdict. A copy that delivers one wrong value has to be refused
before timing starts. The fresh study is C0's rule
([CALIBRATION_EXPERIMENTS.md](CALIBRATION_EXPERIMENTS.md)) on one tree a process, two
blocks of 48 rounds.

**What each half can miss.** Trees that share a process share its heap, so the paired
half can hide a cost of merely being loaded. The fresh half has called a decoder clean
that was 10% slower ([NB4](NATIVE_BOOLEANS.md#nb4--a-command-that-can-answer)), so on
its own it never gets a verdict.

`--read build/confirm-1` checks every saved file again and repeats the reading. To see
what no change looks like, compare a checkout with itself. This needs only the tools in
`rokit.toml`:

```powershell
lune run benchmarks/confirm.luau src src --out build/confirm-self --seed 41008
```

## The same cases in Studio

The cases of `paired.luau` and `startup.luau` also run in Studio:

```powershell
python tools/studio/paired.py build --before build/before/src
# open build/paired/CelerPaired.rbxl in Studio, with its MCP server enabled
python tools/studio/paired.py edit --group broadcast --out build/studio-edit.csv
python tools/studio/paired.py startup --out build/studio-startup.csv
python tools/studio/paired.py live --out build/studio-live.csv
python tools/studio/paired.py fresh --out build/studio-fresh.csv
```

`edit` and `startup` run in the Edit VM with simulated networking. `live` presses
Play and sends through real remotes to one real client, which checks what
arrives. `fresh` presses Play once per sample and loads one tree, so neither tree
can profit from what the other left in memory. Do not mix these numbers with each
other or with Lune's. Every run first prints how much faster a `--!native` module
is there; about 1 means native code is off, as it was in all of ours. Rebuild and
reopen the place after a change to `src`.

---

# Headless multi-library benchmark (LuneBlox)

To compare all 19 libraries under both interpreted clients and `--!native`
servers outside Studio, `celer-bench/headless/compare.luau` runs every library's
Studio adapter against `Tests.Pools` (1,024 payloads/test) under `luneblox`:

```powershell
Set-Location ..\celer-bench\headless
powershell -NoProfile -ExecutionPolicy Bypass -File ..\..\celer\benchmarks\pinned.ps1 luneblox run compare.luau --libs all --mode all --rounds 3 --warmup 10 --frames 40 --fires 250 --jobs 1 --out ..\..\celer\benchmarks\results\rivals.csv --md results.md
```

The runs include `CelerGenerated`: the same `src/` with struct codecs from
`tools/gen_codecs.luau`, beside the libraries that also generate code. It is not
counted as a library. After a change to the generator, write its codecs again (the
Studio place holds a copy, so rebuild that too):

```powershell
lune run tools/gen_codecs.luau --declarations ../celer-bench/courier/bench/schemas/Bench.celer.luau --out ../celer-bench/courier/bench/Libraries/CelerGeneratedCodecs.luau
```

Methodological details matching Roblox behavior:

- **Medians and means:** `total_ms` and its phases are medians over a worker's
  frames, which leave out most garbage collection pauses. `total_mean` includes
  them. Quote both when two libraries are close or allocate differently.
- **Process isolation & heap pacing:** Every `(library, mode, test)` worker runs
  in a fresh `luneblox` process, allocates a 64 MB baseline heap before loading,
  and calls `luau.collect()` before measuring.
- **Selective `--!native`:** In `native` mode, only modules declaring
  `--!native` or `@native` compile with `codegenEnabled = true` (e.g., `Packet`
  declares neither, so both its rows stay interpreted; `BlinkBlox` compiles its
  server natively while its client stays interpreted).
- **Zero-loss verification:** Every measured frame asserts `received == fires`
  (0% loss), and warmup + verification frames check deep payload equality (`Same`).
- **`Roblox` row caveat:** Raw `RemoteEvent:FireServer` in the headless mock
  passes Luau table references straight to `OnServerEvent` without Roblox's C++
  engine serialization, so its CPU time (~0.24 ms) excludes serialization cost
  and its byte size uses `Harness.Size`.
