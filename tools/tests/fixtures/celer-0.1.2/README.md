`Schema.luau` and `Config.luau` exactly as tagged `v0.1.2`, so that
`tools/tests/schema_check.spec.luau` can compute that release's schema hashes
with that release's code, also where Git or the tag is missing (CI). Do not edit
or update them: the spec holds their SHA-256.
