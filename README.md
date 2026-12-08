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

## Listeners

`OnServerEvent` and `OnClientEvent` expose `Connect`, `ConnectAsync`, `Once`,
and `Wait`:

- **`Connect` / `Once`**: listeners run inline in call order, each wrapped in
  `xpcall` so an error warns with a traceback without skipping other
  listeners or dropping the rest of the packet. `Connect` is blocking: if a
  `Connect` listener yields, it suspends remaining listeners and subsequent
  calls in that packet until it resumes, preserving delivery order.
- **`ConnectAsync`**: runs each invocation on a pooled coroutine so yielding
  handlers never stall other listeners or later calls in the packet.
- **`Wait`**: yields the calling thread until the next fire and returns all
  decoded arguments.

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
