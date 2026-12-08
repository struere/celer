# Celer

Celer is a runtime-schema networking library for Roblox: events and functions
declared with Luau schemas, batched into one buffer per frame, with codecs
built once per event when it is registered.

Status: pre-release. Nothing is published yet.

## Docs

- [docs/DESIGN.md](docs/DESIGN.md): API, architecture, security and the
  measurements the design is based on.
- [docs/BENCHMARKING.md](docs/BENCHMARKING.md): comparing against Courier
  and others in Roblox Studio.

## Tooling

[Rokit](https://github.com/rojo-rbx/rokit) pins Lune, Darklua and Argon in
`rokit.toml`:

```sh
rokit install
```

## Testing

Specs run under Lune from the repository root:

```sh
find tests -type f -name '*.spec.luau' | sort | xargs -n 1 lune run
```

## Building

```sh
darklua process src build/src -c .darklua.json5
argon build default.project.json -o build/Celer-source.rbxm
```

## License

MIT. See [LICENSE](LICENSE).
