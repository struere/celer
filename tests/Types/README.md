# Type checks

`valid.luau` must type-check cleanly and every marked line of `invalid.luau`
must be reported. Needs [luau-lsp](https://github.com/JohnnyMorganz/luau-lsp),
Rojo and Roblox's `globalTypes.d.luau`:

Run from this folder (sourcemap paths are relative to it), with the definitions
file from the same release as your `luau-lsp`:

```sh
cd tests/Types
rojo sourcemap typecheck.project.json -o ../../build/sourcemap.json
luau-lsp analyze --sourcemap=../../build/sourcemap.json --definitions=globalTypes.d.luau valid.luau
luau-lsp analyze --sourcemap=../../build/sourcemap.json --definitions=globalTypes.d.luau invalid.luau
```

Last run with luau-lsp 1.70.1.
