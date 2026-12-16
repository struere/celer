"""Host checks for reliable.luau. All counters and probes run outside Lune."""
import ctypes
import hashlib
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
import time


class PinError(RuntimeError):
    pass


if sys.platform == "win32":
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.GetCurrentProcess.restype = ctypes.c_void_p
    kernel.GetProcessAffinityMask.argtypes = [ctypes.c_void_p] + [ctypes.POINTER(ctypes.c_size_t)] * 2
    kernel.GetSystemTimes.argtypes = [ctypes.POINTER(ctypes.c_uint64)] * 3
    kernel.OpenProcess.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32]
    kernel.OpenProcess.restype = ctypes.c_void_p
    kernel.QueryFullProcessImageNameW.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_wchar_p,
                                                ctypes.POINTER(ctypes.c_uint32)]
    kernel.CloseHandle.argtypes = [ctypes.c_void_p]


def lune_binary():
    # On Windows the first "lune" on PATH may be a Rokit shim. Start the
    # actual runtime that launched this driver so the handle we check is
    # the process doing the work, even if the shim spawns another process.
    if sys.platform != "win32":
        return "lune"
    parent = kernel.OpenProcess(0x1000, False, os.getppid())  # PROCESS_QUERY_LIMITED_INFORMATION
    if not parent:
        raise PinError(str(ctypes.WinError(ctypes.get_last_error())))
    try:
        path = ctypes.create_unicode_buffer(32768)
        length = ctypes.c_uint32(len(path))
        if not kernel.QueryFullProcessImageNameW(parent, 0, path, ctypes.byref(length)):
            raise PinError(str(ctypes.WinError(ctypes.get_last_error())))
        if Path(path.value).name.lower() != "lune.exe":
            raise PinError("start the monitor with lune run benchmarks/reliable.luau")
        return path.value
    finally:
        kernel.CloseHandle(parent)


def affinity(child=None):
    if sys.platform != "win32":
        return None
    mask, system = ctypes.c_size_t(), ctypes.c_size_t()
    handle = kernel.GetCurrentProcess() if child is None else int(child._handle)
    if not kernel.GetProcessAffinityMask(handle, ctypes.byref(mask), ctypes.byref(system)):
        raise PinError(str(ctypes.WinError(ctypes.get_last_error())))
    expected = os.environ.get("CELER_PINNED", "").lower()
    if not mask.value or hex(mask.value) != expected:
        raise PinError(f"expected CELER_PINNED={expected!r}, read {hex(mask.value)}. Use reliable.luau")
    return expected


def counters():
    """Cumulative machine idle and total CPU time, in the same units."""
    if sys.platform == "win32":
        idle, system, user = [ctypes.c_uint64() for _ in range(3)]
        if not kernel.GetSystemTimes(ctypes.byref(idle), ctypes.byref(system), ctypes.byref(user)):
            raise ctypes.WinError(ctypes.get_last_error())
        # GetSystemTimes includes idle in the kernel time.
        return idle.value, system.value + user.value
    if sys.platform.startswith("linux"):
        with Path("/proc/stat").open() as stats:
            ticks = [int(v) for v in stats.readline().split()[1:9]]
        return ticks[3] + ticks[4], sum(ticks)
    raise RuntimeError("CPU monitoring requires Windows or Linux")


def busy(start, end):
    idle, total = end[0] - start[0], end[1] - start[1]
    if total <= 0 or idle < 0 or idle > total:
        raise ValueError("invalid system CPU counters")
    return 100 * (total - idle) / total


def probe_ms():
    # A fixed amount of unrelated CPU work. Wall time catches speed changes
    # and descheduling without relying on a nominal MHz counter.
    samples = []
    for _ in range(3):
        start = time.perf_counter()
        hashlib.pbkdf2_hmac("sha256", b"celer", b"load-probe", 60_000)
        samples.append((time.perf_counter() - start) * 1000)
    return median(samples)


def quiet_sample():
    start = counters()
    time.sleep(0.4)
    return busy(start, counters())


def worker(tree, case, executable):
    """Use exactly the stock warmup, frame limits, auto probes and default heap."""
    command = [executable, "run", "benchmarks/throughput.luau", "--worker", *case,
               "40", "15", "noalloc", "auto", "0"]
    samples = []
    start = counters()
    last = time.monotonic()
    deadline = last + 60
    with subprocess.Popen(command, cwd=tree, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, encoding="utf-8") as child:
        try:
            mask = affinity(child)
            while True:
                try:
                    out, err = child.communicate(timeout=0.25)
                    finished = True
                except subprocess.TimeoutExpired:
                    finished = False
                now = time.monotonic()
                if now > deadline:
                    raise RuntimeError(f"worker timed out on {case}")
                # Ignore a tiny final fragment after a complete sample. Some
                # small cases finish inside one polling interval.
                if now - last >= 0.1 or not samples:
                    end = counters()
                    samples.append(busy(start, end))
                    start, last = end, now
                if finished:
                    break
        except BaseException:
            child.kill()
            raise
    if child.returncode or err.strip():
        raise RuntimeError(f"worker {case} exited {child.returncode}: {out[-500:]} {err[-1200:]}")
    return {"affinity": mask, "cpu": samples, "stdout": out}
