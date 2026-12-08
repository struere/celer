# Working on Celer

Read `docs/DESIGN.md` before changing code; it holds the plan, the API and the
performance findings the design is built on.

`docs/ROADMAP.md` is the plan of record: work through its phases in order.

## Rules

- **Clean implementation.** Do not copy code from QuickNet, QuickNet²,
  Courier, Blink, Zap, ByteNet or other libraries, even with attribution.
  Ideas and measurements are fine; write the code fresh.
- **Measure, don't assume.** A change made for speed needs a before/after
  number (Lune bench, or Courier's bench in Studio per
  `docs/BENCHMARKING.md`). Record results in `docs/DESIGN.md`.
- **Tests with every change.** Specs live in `tests/Spec/*.spec.luau` and run
  under Lune from the repository root. Load modules with
  `tests/Harness/Loader.luau`, passing fakes for `game`, `task`, `warn` as
  needed. CI also runs every spec against the Darklua-minified `src/`.
- Keep modules under Luau's 200-locals-per-function limit; split codecs
  into their own modules.

## Commands

```sh
rokit install                                   # Lune, Darklua, Argon
find tests -type f -name '*.spec.luau' | sort | xargs -n 1 lune run
darklua process src build/src -c .darklua.json5
argon build default.project.json -o build/Celer.rbxm
```

## Repository

- GitLab: gitlab.com/adiont/iterum/celer, branch `main`. The repository uses
  SHA-256 object IDs.
- Text files are normalized by `.gitattributes` (`* text=auto`).
- Commit messages: an imperative subject under ~70 characters, a blank line,
  then a body explaining what changed and why (with numbers for performance
  work). Ask before pushing, tagging or creating releases.
- Update `CHANGELOG.md` under "Unreleased" for user-visible changes.
