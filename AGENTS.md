# Notes for agents working on Celer

## Pin every benchmark

Never compare times from an unpinned process on Windows. On a CPU with
performance and efficiency cores, Windows moves a process that stays busy for a
second or two to an efficiency core, and Celer's benchmarks then take twice as
long. It looks like a regression in whatever you changed.

- `benchmarks/throughput.luau`, `paired.luau`, `startup.luau`, `confirm.luau` and
  `reliable.luau` pin themselves.
  Run them normally. Do not set `CELER_PINNED=off` for a result you will quote.
- Run your own timing scripts (Python drivers, `lune run` of a scratch file, a
  direct `--worker` call) through the launcher. Everything they start stays
  pinned:

  ```sh
  powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 python build/my-study/workers.py
  ```

- Check the pin instead of assuming it. The launcher stops if it cannot pin, and
  sets `CELER_PINNED` to the mask. A script that records timings should read its
  own affinity back and stop if it differs. Python's untyped
  `ctypes.windll.kernel32.SetProcessAffinityMask(GetCurrentProcess(), mask)`
  returns 0 and changes nothing on 64-bit Windows; a whole study ran unpinned
  because nobody checked.
- A new benchmark script starts with `if Pin.relaunch("benchmarks/<name>.luau")
  then return end` (`benchmarks/lib/pin.luau`), and goes in the list in
  `tools/tests/pinned.spec.luau`.
- Do not start other heavy work (a second benchmark, a build, the test suite)
  while one is timing.

`docs/BENCHMARKING.md` has the commands, and `docs/CALIBRATION_EXPERIMENTS.md`
what has already been tried with the load-time probes.
