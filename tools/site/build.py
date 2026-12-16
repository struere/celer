"""Assemble the documentation site's pages into build/site-docs.

The pages are made from files the repository already keeps (README.md, docs/,
CHANGELOG.md and benchmarks/results/baseline.csv), so the site cannot drift from
them. A missing section or benchmark row stops the build. Standard library only.

    python tools/site/build.py
    mkdocs build --strict -f tools/site/mkdocs.yml
"""

import csv
import html
import posixpath
import re
import shutil
import statistics
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "build" / "site-docs"
REPO = "https://gitlab.com/adiont/iterum/celer"

WORKLOADS = {
    "Booleans": "`{ Boolean }`, 1,000 values",
    "Entities": "100 structs of six `u8` fields",
    "Strings": "300 strings of 4-16 letters",
    "Numbers": "`{ NumberU8 }`, 1,000 values",
    "Dict": "200 words, each to a `u8`",
    "Vectors": "100 `Vector3F32`",
}
RECEIVE_MODES = [
    ("Entities (AoS)", "{ Entity }"),
    ("Entities (refilled)", "Data.refilled"),
    ("Entities (view)", "Data.view"),
    ("Entities (view+get)", "Data.view + get"),
    ("Entities (columns)", "Data.columns"),
]
MODES = [("interpreted", "Interpreted", "s1"), ("native", "@native", "s2")]
DISPLAY_NAMES = {"QuickNetSquaredNew": "QuickNet²"}


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8").replace("\r\n", "\n")


def nest_lists(text: str) -> str:
    """Python-Markdown nests list items at four spaces; the sources use two."""
    lines, fenced = [], False
    for line in text.split("\n"):
        if line.lstrip().startswith("```"):
            fenced = not fenced
        indent = len(line) - len(line.lstrip(" "))
        if not fenced and indent and re.match(r"([-*]|\d+\.) ", line.lstrip(" ")):
            line = " " * indent + line
        lines.append(line)
    return "\n".join(lines)


def write(name: str, text: str) -> None:
    (OUT / name).write_text(nest_lists(text).rstrip() + "\n", encoding="utf-8", newline="\n")


def section(text: str, heading: str, source: str) -> str:
    """The body under `heading`, up to the next heading of the same or higher level."""
    level = len(heading) - len(heading.lstrip("#"))
    lines = text.split("\n")
    starts = [i for i, line in enumerate(lines) if line.strip() == heading]
    if not starts:
        starts = [i for i, line in enumerate(lines) if line.startswith(heading)]
    if len(starts) != 1:
        raise SystemExit(f"{source}: expected one section '{heading}', found {len(starts)}")
    body, fenced = [], False
    for line in lines[starts[0] + 1 :]:
        if line.startswith("```"):
            fenced = not fenced
        marks = len(line) - len(line.lstrip("#"))
        if not fenced and 0 < marks <= level and line[marks:].startswith(" "):
            break
        body.append(line)
    return "\n".join(body).strip()


# Repository files with a page of their own, and what to call them where the
# source shows the bare path.
PAGES = {
    "docs/API.md": ("api.md", "the API reference"),
    "docs/DESIGN.md": ("design.md", "the design notes"),
    "docs/SCHEMA_CHECK.md": ("schema-check.md", "the schema check"),
    "docs/UPGRADING.md": ("upgrading.md", "the upgrade guide"),
    "examples/player-state/README.md": ("example.md", "the example"),
    "CHANGELOG.md": ("changelog.md", "the changelog"),
}


def site_links(text: str, folder: str = "") -> str:
    """Point links at the matching site page or at GitLab. They are relative to
    `folder`, where the source file is."""
    site_pages = {page for page, _ in PAGES.values()}

    def swap(match: re.Match) -> str:
        label, target = match.group(1), match.group(2)
        path, _, anchor = target.partition("#")
        if not path or "://" in path or path in site_pages:
            return match.group(0)
        if label == path and path in PAGES:
            label = PAGES[path][1]
        path = posixpath.normpath(posixpath.join(folder, path))
        if path in PAGES:
            url = PAGES[path][0] + (f"#{anchor}" if anchor else "")
        elif not (ROOT / path).exists():
            raise SystemExit(f"a link to {target} from {folder or 'the repository root'} leads nowhere")
        else:
            url = f"{REPO}/-/blob/main/{path}"
        return f"[{label}]({url})"

    return re.sub(r"\[([^\]]+)\]\(([^)]+)\)", swap, text)


# ---------------------------------------------------------------- charts


def bar_row(label: str, value: float, scale: float, series: str, shown: str, tip: str, focusable: bool = True) -> str:
    share = max(0.0, min(1.0, value / scale))
    tabindex = ' tabindex="0"' if focusable else ""
    return (
        f'<div class="viz-row"{tabindex} data-tip="{html.escape(tip, quote=True)}">'
        f'<span class="viz-label">{html.escape(label)}</span>'
        f'<span class="viz-track"><span class="viz-bar {series}" style="--share:{share:.4f}"></span>'
        f'<span class="viz-value">{html.escape(shown)}</span></span></div>'
    )


def demote_headings(text: str, levels: int = 1) -> str:
    """Shift Markdown ATX headings down outside fenced code blocks."""
    out, fenced = [], False
    for line in text.split("\n"):
        if line.lstrip().startswith("```"):
            fenced = not fenced
        if not fenced:
            match = re.match(r"^(#{1,5}) (.+)$", line)
            if match:
                hashes = "#" * min(6, len(match.group(1)) + levels)
                line = f"{hashes} {match.group(2)}"
        out.append(line)
    return "\n".join(out)


def group(title: str, rows: list) -> str:
    return f'<div class="viz-group"><div class="viz-title">{html.escape(title)}</div>{"".join(rows)}</div>'


def chart(groups: list, label: str, legend: list = None, grid: bool = False, wide: bool = False) -> str:
    keys = ""
    if legend:
        keys = "".join(f'<span><i class="{series}"></i>{html.escape(name)}</span>' for name, series in legend)
        keys = f'<div class="viz-legend">{keys}</div>'
    classes = ["viz"]
    if grid:
        classes.append("viz-grid")
    if wide:
        classes.append("viz-wide")
    layout = " ".join(classes)
    # One line, so Markdown passes the block through untouched.
    return f'<div class="{layout}" role="group" aria-label="{html.escape(label, quote=True)}">{keys}{"".join(groups)}</div>'


# ---------------------------------------------------------------- data


def load_baseline() -> dict:
    rows = {}
    with open(ROOT / "benchmarks" / "results" / "baseline.csv", newline="", encoding="utf-8") as file:
        for row in csv.DictReader(file):
            rows[(row["suite"], row["mode"], row["test"])] = row
    return rows


def load_rivals() -> list:
    with open(ROOT / "benchmarks" / "results" / "rivals.csv", newline="", encoding="utf-8") as file:
        rows = list(csv.DictReader(file))
    if not rows:
        raise SystemExit("benchmarks/results/rivals.csv: no rows found")
    return rows


def display_lib(name: str) -> str:
    return DISPLAY_NAMES.get(name, name)


def rivals_charts(rivals: list, mode: str, mode_label: str, label: str) -> str:
    groups = []
    for test in WORKLOADS:
        subset = [
            r
            for r in rivals
            if r["test"] == test and r["mode"] == mode and r["status"] == "ok" and r["lib"] != "Roblox"
        ]
        subset.sort(key=lambda r: float(r["total_ms"]))
        scale = max(float(r["total_ms"]) for r in subset)
        bars = []
        for r in subset:
            name = display_lib(r["lib"])
            val = float(r["total_ms"])
            series = "s1" if r["lib"] == "Celer" else "muted"
            tip = (
                f"{name}, {test} ({mode_label}): {val:.2f} ms/frame "
                f"(Fire {float(r['fire_ms']):.2f}, Flush {float(r['flush_ms']):.2f}, "
                f"Decode {float(r['decode_ms']):.2f}; {float(r['bytes_per_msg']):.0f} B/msg)"
            )
            bars.append(bar_row(name, val, scale, series, f"{val:.2f}", tip, focusable=False))
        groups.append(group(test, bars))
    return chart(groups, label, legend=[("Celer", "s1"), ("Other libraries", "muted")], grid=True, wide=True)


def rivals_tables(rivals: list) -> str:
    by = {(r["test"], r["lib"], r["mode"]): r for r in rivals}
    libs = []
    for r in rivals:
        if r["lib"] != "Roblox" and r["lib"] not in libs:
            libs.append(r["lib"])
    blocks = []
    for test in WORKLOADS:
        def sort_key(lib: str) -> tuple:
            rn = by.get((test, lib, "native"))
            if rn and rn["status"] == "ok":
                return (0, float(rn["total_ms"]))
            return (1, 0.0)

        out = [
            f"#### {test}",
            "",
            "| Library | B/msg | zstd | Interpreted ms (Fire / Flush / Dec) | `@native` ms (Fire / Flush / Dec) |",
            "| --- | ---: | ---: | ---: | ---: |",
        ]
        for lib in sorted(libs, key=sort_key):
            ri = by[(test, lib, "interpreted")]
            rn = by[(test, lib, "native")]
            label = f"**{display_lib(lib)}**" if lib == "Celer" else display_lib(lib)
            if ri["status"] != "ok" and rn["status"] != "ok":
                out.append(f"| {label} | - | - | unsupported | unsupported |")
                continue
            b_msg = f"{float(ri['bytes_per_msg']):,.0f}" if ri["status"] == "ok" else "-"
            z_msg = f"{float(ri['zstd_bytes_per_msg']):,.0f}" if ri["status"] == "ok" else "-"

            def fmt_side(row: dict) -> str:
                if row["status"] != "ok":
                    return "unsupported"
                return (
                    f"**{float(row['total_ms']):.2f}** "
                    f"({float(row['fire_ms']):.2f} / {float(row['flush_ms']):.2f} / {float(row['decode_ms']):.2f})"
                )

            out.append(f"| {label} | {b_msg} | {z_msg} | {fmt_side(ri)} | {fmt_side(rn)} |")
        blocks.append("\n".join(out))
    return "\n\n".join(blocks)


def lune_charts(rows: dict, suite: str, tests: list, label: str) -> str:
    scale = max(float(rows[(suite, mode, test)]["median_ms"]) for test, _ in tests for mode, _, _ in MODES)
    groups = []
    for test, title in tests:
        bars = []
        for mode, name, series in MODES:
            row = rows[(suite, mode, test)]
            value = float(row["median_ms"])
            tip = (
                f"{title}, {name}: median {value:.2f} ms a frame "
                f"(P10-P90 {float(row['p10_ms']):.2f}-{float(row['p90_ms']):.2f})"
            )
            bars.append(bar_row(name, value, scale, series, f"{value:.1f}", tip))
        groups.append(group(title, bars))
    return chart(groups, label, legend=[(name, series) for _, name, series in MODES])


def lune_table(rows: dict, suite: str, tests: list, first: str) -> str:
    out = [
        f"| {first} | Bytes/msg | Interpreted ms (P10-P90) | Alloc KB | `@native` ms (P10-P90) | Alloc KB |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for test, title in tests:
        cells = []
        for mode, _, _ in MODES:
            row = rows[(suite, mode, test)]
            cells.append(f"{float(row['median_ms']):.2f} ({float(row['p10_ms']):.2f}-{float(row['p90_ms']):.2f})")
            cells.append(f"{float(row['alloc_kb_per_frame']):,.0f}")
        size = float(rows[(suite, "interpreted", test)]["bytes_per_msg"])
        out.append(f"| {title} | {size:,.0f} | {' | '.join(cells)} |")
    return "\n".join(out)


def studio_results(readme: str) -> tuple:
    body = section(readme, "## Performance", "README.md")
    table = [line for line in body.split("\n") if line.startswith("|")]
    header = [cell.strip() for cell in table[0].strip("|").split("|")]
    results = []
    for line in table[2:]:
        cells = [cell.strip() for cell in line.strip("|").split("|")]
        runs = {name: [float(v.strip().strip("*")) for v in cells[i].split(",")] for i, name in enumerate(header) if i > 0}
        results.append((cells[0], runs))
    if len(results) != len(WORKLOADS):
        raise SystemExit(f"README.md: expected {len(WORKLOADS)} rows in the Studio table, found {len(results)}")
    return results, "\n".join(table)


def heavy_stress_charts() -> str:
    workloads = [
        (
            "Numbers (0.1.2, 9 Dec — 1,000/fr)",
            103,
            [
                ("Celer 0.1.2", 102.5, 101.1, 90, 106, "s1"),
                ("QuickNet²", 89, 89.0, 83, 98, "muted"),
                ("Courier", 64, 64.4, 62, 66, "muted"),
            ],
        ),
        (
            "Vectors (0.1.2, 9 Dec — 1,000/fr)",
            140,
            [
                ("QuickNet²", 140, 139.6, 134, 146, "muted"),
                ("Celer 0.1.2", 136, 136.0, 126, 148, "s1"),
                ("Courier", 131, 132.8, 126, 140, "muted"),
            ],
        ),
        (
            "Booleans (0.1.2, Dec — 1,000/fr)",
            86,
            [
                ("Celer 0.1.2", 86, 84.3, 74, 89, "s1"),
                ("Celer 0.1.1", 81, 78.3, 60, 87, "muted"),
                ("QuickNet²", 74, 73.2, 68, 77, "muted"),
                ("Courier", 74, 71.2, 63, 75, "muted"),
                ("QuickNet", 54, 53.8, 48, 57, "muted"),
            ],
        ),
    ]
    groups = []
    for title, scale, entries in workloads:
        bars = []
        for label, med, mean, mn, mx, series in entries:
            tip = f"{label}, {title}: median {med} FPS, mean {mean:.1f} ({mn}–{mx} across 10 runs)"
            bars.append(bar_row(label, med, scale, series, f"{med}", tip))
        groups.append(group(title, bars))
    return chart(
        groups,
        "Uncapped 4× Numbers, Vectors and Booleans throughput in Roblox Studio, median FPS over 10 runs",
        grid=True,
    )


def studio_chart(results: list) -> str:
    groups = []
    for test, runs in results:
        names = sorted(runs, key=lambda name: not name.startswith("Celer"))
        scale = max(statistics.median(values) for values in runs.values())
        bars = []
        for name in names:
            values = runs[name]
            middle = statistics.median(values)
            short = "Celer (0.1.2)" if name.startswith("Celer") else name.replace(" 0.6.2", "")
            series = "s1" if name.startswith("Celer") else "muted"
            shown = f"{middle:g}"
            if len(values) == 1:
                tip = f"{name}, {test}: median {shown} FPS (10 runs)"
            else:
                tip = f"{name}, {test}: runs of {', '.join(f'{v:g}' for v in values)} FPS"
            bars.append(bar_row(short, middle, scale, series, shown, tip))
        groups.append(group(test, bars))
    return chart(groups, "Frames per second in Roblox Studio, by test and library", grid=True)


# ---------------------------------------------------------------- pages


def read_version() -> str:
    match = re.search(r'VERSION\s*=\s*"([^"]+)"', read("src/init.luau"))
    if not match:
        raise SystemExit("src/init.luau: could not find VERSION")
    return match.group(1)


def latest_changelog(changelog: str, version: str) -> str:
    heading = f"## {version} - "
    starts = [i for i, line in enumerate(changelog.split("\n")) if line.startswith(heading)]
    if len(starts) != 1:
        raise SystemExit(f"CHANGELOG.md: expected one heading starting with '{heading}', found {len(starts)}")
    exact = changelog.split("\n")[starts[0]].strip()
    return demote_headings(site_links(section(changelog, exact, "CHANGELOG.md")), 1)


def index_page(readme: str, version: str, changelog: str) -> str:
    return f"""# Celer

Celer is a runtime-schema networking library for Roblox. Events and functions
are declared with Luau schema values, with no code generator. Calls are batched
into one buffer per frame, and the encoder and decoder for each event are built
once, when it is registered.

Release: [v{version}]({REPO}/-/releases/v{version}). [Source on GitLab]({REPO}).

## What you get

- **Events and functions** with a familiar shape: `register`, `FireServer`,
  `FireClient`, `:Response(...)`, `InvokeServer`, and structured `TryInvoke*`
  results.
- **A schema for every argument**: numbers, varints, packed bitflags, strings,
  Roblox datatypes, structs, arrays, maps, `Data.oneOf`, `Data.Any`, and
  quantized values.
- **Receive modes & optional struct codegen** (`Data.refilled`, `Data.columns`,
  `Data.view` with `view:each(...)`, and optional `tools/gen_codecs.luau`
  literal-key struct codecs with no wire-format change).
- **Hostile input handled by construction**: lengths are capped before
  allocating, bad packets are dropped, one player cannot answer another's
  invoke, and `Celer:stats()` (with `LastDecodeError`) / `Config.MaxBytesPerFrame`
  monitor and bound inbound traffic.
- **Payload measurement & directional Luau types** (`Celer:measure`,
  `ServerEvent` / `ClientEvent` / `ServerFunction` / `ClientFunction`).

## What's new in v{version}

{latest_changelog(changelog, version)}

## A first event

{section(readme, "## Quick start", "README.md").split("Calls go out together")[0].strip()}

## Where next

- [Getting started](getting-started.md): install it and switch from QuickNet.
- [Example](example.md): a small working game, to read or to start from.
- [Schema check](schema-check.md): find mismatched events before you start the game.
- [Upgrading](upgrading.md): moving from `0.1.2` or between `0.2.x` releases.
- [API reference](api.md): every method, schema, receive mode and limit.
- [Benchmarks](benchmarks.md): how it compares, and how that was measured.
- [Design](design.md): the architecture, security rules and performance findings.
"""


def getting_started_page(readme: str) -> str:
    parts = ["# Getting started"]
    for heading in (
        "## Install",
        "## Quick start",
        "## Example, schema check and upgrading",
        "## Finding large payloads",
        "## Runtime stats and directional types",
        "## Coming from QuickNet",
        "## Large struct arrays",
    ):
        parts.append(f"{heading}\n\n{section(readme, heading, 'README.md')}")
    return site_links("\n\n".join(parts))


def example_page() -> str:
    """The example's README, then its files as they are."""
    folder = "examples/player-state"
    parts = [site_links(read(f"{folder}/README.md"), folder), "## Source"]
    for name in ("shared/Declarations.luau", "shared/Rules.luau", "server/PlayerState.luau", "client/PlayerView.luau"):
        parts.append(f"### `{name}`\n\n```lua\n{read(f'{folder}/{name}').rstrip()}\n```")
    return "\n\n".join(parts)


def design_page(design: str) -> str:
    design = site_links(design, "docs")
    architecture = section(design, "## Architecture", "docs/DESIGN.md")
    security = section(design, "## Security", "docs/DESIGN.md")
    findings = section(design, "## Performance findings", "docs/DESIGN.md")
    return site_links(f"""# Design

## Architecture

{architecture}

## Security

{security}

## Performance findings

These were measured while optimizing a similar library, and Celer's codecs are
built on them.

{findings}
""")


def benchmarks_page(readme: str, design: str, version: str) -> str:
    rows = load_baseline()
    rivals = load_rivals()
    all_libs = sorted({r["lib"] for r in rivals})
    serialized_libs = [lib for lib in all_libs if lib != "Roblox"]
    round_counts = {int(r["rounds"]) for r in rivals if r["status"] == "ok"}
    frame_counts = {int(r["frames"]) for r in rivals if r["status"] == "ok"}
    if len(round_counts) != 1 or len(frame_counts) != 1:
        raise SystemExit(f"benchmarks/results/rivals.csv: expected consistent rounds/frames, got {round_counts}, {frame_counts}")
    rounds = next(iter(round_counts))
    frames = next(iter(frame_counts))
    total_libs = len(all_libs)
    serialized_count = len(serialized_libs)

    workloads = [(name, name) for name in WORKLOADS]
    studio, studio_table = studio_results(readme)
    described = "\n".join(f"| {name} | {what} |" for name, what in WORKLOADS.items())
    five_interp = rows[("fivearg", "interpreted", "FiveArgs")]
    five_native = rows[("fivearg", "native", "FiveArgs")]
    design = site_links(design, "docs")
    where_frame_goes = section(design, "### Where the frame goes in Studio", "docs/DESIGN.md")
    entities_literal = section(design, "### Entities: literal keys", "docs/DESIGN.md")
    u8_arrays = section(design, "### `u8` arrays: three encoders", "docs/DESIGN.md")
    booleans = section(design, "### Booleans", "docs/DESIGN.md")
    polish = section(design, "### Codec polish, load-probe hardening, and rejected experiments", "docs/DESIGN.md")
    non_entities = demote_headings(section(design, "## Non-Entities codec optimizations (15 December 2026)", "docs/DESIGN.md"), 1)
    v022_notes = demote_headings(section(design, "## Hardening, runtime stats, and dispatch/codec polish (16 December 2026)", "docs/DESIGN.md"), 1)
    v030_notes = demote_headings(section(design, "## Struct codegen, receive-mode, and hot-path optimizations (16 December 2026)", "docs/DESIGN.md"), 1)

    return site_links(f"""# Benchmarks

Six workloads from [Courier](https://github.com/XoifaiI/Courier)'s throughput
bench, 250 messages a frame:

| Test | One message |
| --- | --- |
{described}

## In Roblox Studio (`0.1.2`)

Courier's bench with every library in one place, all running interpreted (`0.2.x`
has not been benchmarked in live Studio yet). **Frames per second, higher is better;
Studio caps at 240 and the bench counts in steps of 4.** Celer `0.1.2` wins Dict
(+13 FPS over QuickNet²) and Strings (+4.5 FPS), beats QuickNet² on Entities
(+4 FPS), and ties QuickNet² on Numbers (212 FPS each, with 0 vs 1,024 bytes per
message client allocation), Vectors (at the cap) and Booleans (within run-to-run
noise of about 9%). Courier leads Entities by 7 FPS and Booleans by 8 FPS because
its generated code writes literal field names into bytecode; the receive modes
below go past that floor. Under 4× load (1,000 messages a frame, below the 240
ceiling, 10 Studio runs), Celer `0.1.2` leads `Numbers` at **102.5** FPS (`101.1`
mean) vs QuickNet² `89` and Courier `64`, a gap that is a tie at 250 messages;
`Vectors` is a tie within noise (Celer `136`, QuickNet² `140`, Courier `131`). At
4× `Booleans` load (an earlier session), Celer `0.1.2` led at **86** FPS (`84.3`
mean) vs Celer `0.1.1` `81`, QuickNet² `74`, Courier `74`, and QuickNet `54`.

Bars show the median of 10 runs in one session (9 December 2026, 4 rounds each, Celer `0.1.2`),
each test on its own scale. Every individual run, mean, and 95% bootstrap confidence
interval is in [docs/DESIGN.md]({REPO}/-/blob/main/docs/DESIGN.md#studio-results).

{studio_chart(studio)}

{studio_table}

{heavy_stress_charts()}

## v{version}, under Lune

Celer `v{version}` alone, outside Roblox: 250 sends, flush, then server decode
and dispatch. **Milliseconds per frame, lower is better**, interpreted (as Roblox
clients run) and with `@native` (as servers can). Median over 11 rounds, each case
in its own process, on an i7-12700F pinned to its performance cores. The machine's
load moves all numbers together, by 10-20% between sessions, so compare runs
made at the same time.

{lune_charts(rows, "core", workloads, f"Celer v{version} Lune benchmark, milliseconds per frame by workload")}

{lune_table(rows, "core", workloads, "Test")}

Allocation is KB per frame for both sides together. Small 5-argument events
(`5 x NumberU8`, `FiveArgs`) cost {float(five_interp['median_ms']):.2f} ms a frame interpreted and {float(five_native['median_ms']):.2f} ms `@native`, with {float(five_native['alloc_kb_per_frame']):.0f} KB allocation.

## Receive modes

A `{{ Struct }}` argument builds a table per element on every call. These avoid
it (100 entities per message). [What each mode hands the listener](api.md#receive-modes).

{lune_charts(rows, "receive", RECEIVE_MODES, "Receive modes, milliseconds per frame")}

{lune_table(rows, "receive", RECEIVE_MODES, "Schema")}

## Multi-library benchmark (LuneBlox, `v0.2.2`)

All {total_libs} libraries compared headlessly on `luneblox` (`v0.2.2`, i7-12700F P-cores,
`250` payloads/frame across {rounds} rounds of {frames} frames, `64 MB` baseline heap,
all traffic limits lifted, `0%` packet loss and payload equality verified).
`v0.3.0` retains this baseline across core workloads while adding optional `CompiledCodecs`,
faster `Data.refilled`, `View:each`, `Dict`, and 5–8 argument improvements documented below.
In `@native`, only modules declaring `--!native` or `@native` compile natively,
matching Roblox servers. Raw `Roblox` (`RemoteEvent`) is excluded from CPU charts
because headless `FireServer` passes table references without Roblox's engine
serialization. **Milliseconds per frame, lower is better.**

### `@native` (server)

{rivals_charts(rivals, "native", "@native", f"{total_libs}-library LuneBlox benchmark, @native milliseconds per frame")}

### Interpreted (client)

{rivals_charts(rivals, "interpreted", "Interpreted", f"{total_libs}-library LuneBlox benchmark, interpreted milliseconds per frame")}

### All {serialized_count} serialized libraries by workload

{rivals_tables(rivals)}

## Studio analysis, recent optimizations, and rejected ideas

### Where the frame goes in Studio

{where_frame_goes}

### Entities: literal keys

{entities_literal}

### `u8` arrays: three encoders

{u8_arrays}

### Booleans

{booleans}

### Codec polish, load-probe hardening, and rejected experiments

{polish}

### Non-Entities codec & shared-run optimizations (`v0.2.1`)

{non_entities}

### Hardening, runtime stats, and dispatch/codec polish (`0.2.2`)

{v022_notes}

### Struct codegen, receive-mode, and hot-path optimizations (`{version}`)

{v030_notes}

## Run them yourself

```sh
lune run benchmarks/throughput.luau --out build/new.csv
lune run benchmarks/compare.luau benchmarks/results/baseline.csv build/new.csv
```

A full run takes about 3 minutes. [How to compare against other libraries in
Studio](docs/BENCHMARKING.md), and how to get steady numbers on a hybrid CPU.
""")


def main() -> None:
    shutil.rmtree(OUT, ignore_errors=True)
    OUT.mkdir(parents=True)
    readme, design, changelog = read("README.md"), read("docs/DESIGN.md"), read("CHANGELOG.md")
    version = read_version()
    write("index.md", index_page(readme, version, changelog))
    write("getting-started.md", getting_started_page(readme))
    write("example.md", example_page())
    write("schema-check.md", site_links(read("docs/SCHEMA_CHECK.md"), "docs"))
    write("upgrading.md", site_links(read("docs/UPGRADING.md"), "docs"))
    write("api.md", site_links(read("docs/API.md"), "docs"))
    write("design.md", design_page(design))
    write("benchmarks.md", benchmarks_page(readme, design, version))
    write("changelog.md", site_links(changelog))
    (OUT / "assets").mkdir()
    shutil.copyfile(ROOT / "tools" / "site" / "bench.css", OUT / "assets" / "bench.css")
    print(f"wrote {len(list(OUT.glob('*.md')))} pages to {OUT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
