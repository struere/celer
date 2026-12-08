# Celer API

## Limits and what happens at them

Set `Celer.Config` before registering events: codecs capture the length limits
when `register` runs. Both sides should use the same values.

| Config field | Default | At the limit |
| --- | ---: | --- |
| `MaxStringLength` | 16,384 bytes | Sending raises at the `Fire`/`Invoke` call; a received packet is cut off there (see below). `Data.string(n)` sets a per-field limit. |
| `MaxBufferLength` | 32,768 bytes | As above. `Data.buffer(n)` per field. |
| `MaxArrayLength` | 8,192 items | As above. `Data.array(T, n)` per field. |
| `MaxMapLength` | 4,096 pairs | As above. `Data.map(K, V, n)` per field. |
| `MaxPacketSize` | 65,536 bytes | **Split.** Queued calls go out as several packets. A single call that cannot fit raises. A larger incoming packet is dropped. |
| `MaxUnreliablePacketSize` | 900 bytes | **Split**, the same way (Roblox drops unreliable payloads over 1,000 bytes). |
| `MaxInstancesPerPacket` | 256 | **Split.** A single call with more raises. |
| `MaxCallsPerFrame` | 1,024 | **Dropped, server side.** Counted per player per server frame. A packet that would pass the limit is dropped whole, without a warning. |
| `MaxEarlyQueueSeconds` | 10 s | Calls held on a client for an event it has not registered are dropped. |
| `DefaultResponseTimeout` | 10 s | The invoke returns nothing. `SetResponseTimeout` overrides it. |
| `MaxSchemaDepth` | 32 | `register` raises. |

`MaxCallsPerFrame` is the one to watch: the sender does not split on it, so a
client that fires more than 1,024 calls in one frame loses that packet, and
packets that arrive together after a lag spike count toward the same frame.
Raise it for traffic like that.

A received packet that is malformed, truncated or over a limit is dropped from
the bad call on, silently. Calls before it in the packet are delivered. Nothing
raises out of the remote handler.

`SetRateLimit(maxCalls, windowSeconds)` limits one event per player on the
server: calls past it are discarded, and a rate-limited invoke returns nothing
to the client.

### Tuning fields

| Config field | Default | Meaning |
| --- | ---: | --- |
| `InitialQueueCapacity` | 256 bytes | Starting size of each send buffer. |
| `LargeBufferThreshold` | 4,096 bytes | Buffers that grew past this are released after an idle frame. |
| `FastPathMode` | `"auto"` | `"string"` or `"loop"` forces a codec path; `"auto"` times both at load. |
| `BoolDecodeMode` | `"auto"` | `"rows"` or `"btest"`, likewise for boolean arrays. |
