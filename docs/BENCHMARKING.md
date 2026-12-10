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

---

# The Celer Lune benchmark

`lune run benchmarks/throughput.luau` times Celer alone across the six Courier
workloads, receive modes (`Data.columns`, `Data.refilled`, `Data.view`), and 5-arg
zero-alloc dispatch, both interpreted and `@native`. Each case runs in an
isolated process.

```powershell
(Get-Process -Id $PID).ProcessorAffinity = 0x5555
lune run benchmarks/throughput.luau --out build/new.csv
lune run benchmarks/compare.luau benchmarks/results/baseline.csv build/new.csv
```

`--suite core|receive|fivearg`, `--mode interpreted|native`, and `--rounds N`
narrow or shorten a run.

Compare files from the same workloads when checking a change. With
`--fail-on-regression`, a missing baseline workload or a slower median beyond
`--threshold` makes the command fail. Use `--check-stability` to require the
same workload set in both files and flag changes in either direction.

---

# Headless multi-library benchmark (LuneBlox)

To compare all 19 libraries under both interpreted clients and `--!native`
servers outside Studio, `celer-bench/headless/compare.luau` runs every library's
Studio adapter against `Tests.Pools` (1,024 payloads/test) under `luneblox`:

```powershell
(Get-Process -Id $PID).ProcessorAffinity = 0x5555
Set-Location ..\celer-bench\headless
luneblox run compare.luau --libs all --mode all --rounds 3 --warmup 10 --frames 40 --fires 250 --jobs 1 --out ..\..\celer\benchmarks\results\rivals.csv --md results.md
```

Methodological details matching Roblox behavior:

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
