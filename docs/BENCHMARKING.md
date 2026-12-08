# Benchmarking against Courier in Roblox Studio

Courier's repository (github.com/XoifaiI/Courier, MIT) has a throughput bench
that drives several libraries in one Studio place. Celer is compared by adding
it as one more library. Nothing from that repository is copied into Celer;
the bench lives in a separate checkout.

## Setup

1. Clone Courier and check out `d9f8f7d`, the version behind its published
   results (`87133dc` and later replaced the six throughput tests with a
   100-event benchmark):

   ```sh
   git clone https://github.com/XoifaiI/Courier.git courier
   git -C courier worktree add ../courier-bench d9f8f7d
   ```

2. Build Courier's compiler: `cargo build --release` in `compiler/`. On Rust
   1.96.1 it fails on the unstable `isolate_lowest_one`; in
   `crates/compiler/layout/packing.rs` replace `set.isolate_lowest_one()` with
   `set & set.wrapping_neg()` (the same value for a non-zero integer).

3. In `bench/`, generate Courier's modules:

   ```sh
   ../compiler/target/release/courier.exe --runtime 'game:GetService("ReplicatedStorage"):WaitForChild("Courier")' schemas/Bench.courier vendor/net
   ```

   Vendor the other libraries to compare under `bench/vendor/` (QuickNet:
   `breadboardengineer1234/QuickNet` at `edba9a2`, `src/` only, with
   `MaxCallsPerFrame = 65535` and `MaxPacketSize = 2000000` in its Config).

4. Add Celer: copy `src/` to `bench/vendor/celer`, write
   `bench/Libraries/Celer.luau` (set `Celer.Config.MaxPacketSize = 2_000_000`
   and `Celer.Config.MaxCallsPerFrame = 65535` for the stress bench, register
   the six events with the schemas in DESIGN.md's milestone 1, and return
   `Adapter.RemoteEvents(Events)`, as the other adapters there do), and add
   `Celer = { Vendor = "celer" }` to the `ENTRIES` table in
   `bench/Libraries/init.luau`.

5. In `bench/Config.luau` set `Run = "Throughput"`, `Libraries = { ... }`
   with the libraries to compare, and `Rounds` (4-10).

6. `rojo build bench.project.json -o bench.rbxl`, open the place in Studio,
   press Play. The server prints "Throughput results" tables (FPS, bytes per
   message, client bytes allocated per message, memory held).

## Reading results

- FPS is the whole frame, both sides, in one Studio process; noise is about
  ±10%. Run at least three times and compare medians.
- Libraries are all loaded together, so each one's background work runs
  during the others' cells. Compare libraries within one run.
- Check whether `@native` is active (time a tight loop in a module with and
  without it); in our Studio setup it was not, so everything ran interpreted.
- Rebuild and reopen the place after changing any vendored code.

# The Lune benchmark

`lune run benchmarks/throughput.luau` times the same six workloads outside
Studio, interpreted and `@native`. A full run takes about 12 minutes.

```sh
lune run benchmarks/throughput.luau --out build/new.csv
lune run benchmarks/compare.luau benchmarks/results/baseline.csv build/new.csv
```

`--suite core|receive|fivearg`, `--mode interpreted|native` and `--rounds N`
narrow or shorten a run. Close busy programs first. On a CPU with performance
and efficiency cores, pin the run to the performance cores (workers inherit
it); on an 8+4 core Intel part, in PowerShell:

```powershell
(Get-Process -Id $PID).ProcessorAffinity = 0x5555
lune run benchmarks/throughput.luau --out build/new.csv
```

# Driving the Studio bench from the command line

With the bench place built as above, saved as `bench-courier.rbxl`, open in
Studio and Studio's MCP server enabled:

```sh
python tools/studio/bench.py --tests Booleans --runs 10 --rounds 12
python tools/studio/bench.py --also Before=build/before/src --runs 3
python tools/studio/micro.py now=src before=build/before/src --tests Strings
```

`bench.py` backs up the place's scripts, swaps in the current `src/`, plays,
prints every run and the median, and restores the place without saving it.
`--also Name=dir` runs another copy of Celer beside it in the same session,
which is the fair way to compare two builds. `micro.py` times the codecs alone
inside Studio's VM.

Reading the numbers: FPS moves in steps of 4, unchanged code differs by up to 7%
between runs, and Studio caps at 240.
