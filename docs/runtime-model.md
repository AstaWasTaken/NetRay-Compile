# Runtime Model

## Transport Layout

Each generated module pair uses three remotes in `ReplicatedStorage`:

| Remote | Roblox class | Purpose |
| :--- | :--- | :--- |
| `<Scope>_RELIABLE` | `RemoteEvent` | Reliable events |
| `<Scope>_UNRELIABLE` | `UnreliableRemoteEvent` | Unreliable events |
| `<Scope>_FUNCTION` | `RemoteFunction` | Request/response calls |

The server creates missing remotes and rejects incompatible existing classes. The client waits for them. Require the server module from a server script before expecting client calls to work.

`option remote_scope` overrides the CLI/plugin scope fallback. Use distinct scopes for separate protocol instances. The plugin output folder remains `ReplicatedStorage/NetRay`; remote scope does not rename it.

## Queueing and Batching

Client event sends serialize into channel arenas and flush on `RunService.Heartbeat` or `Net.StepReplication()`. Server `Fire`, `FireList` and `FireExcept` messages are queued per recipient and flush at the same time, on both channels. A successful `Fire*` result is not a delivery acknowledgment.

Each flush sends `FireAll` messages first, then targeted messages. On the reliable channel this gives the following order:

- Messages of the **same event** arrive in the order you sent them, even when you mix `FireAll` with targeted sends.
- `FireAll` messages keep their order with each other, and so do targeted messages to one player.
- A `FireAll` of one event and a targeted send of a **different** event can arrive in either order. Use the same kind of send for both if their order matters.

`FireAll` on a compressed event is sent per player, so it counts as a targeted send here.

To keep same-event order, calling `FireAll` while a targeted message of that event is waiting sends the waiting messages immediately. Alternating the two on one event many times per frame therefore batches poorly.

Unreliable messages can still be lost or reordered by the network. A lost packet loses every message batched in it.

Reliable and unreliable channels remain separate. Flush compacts contiguous runs of the same event ID when doing so saves bytes. It does not combine separated runs in a way that reorders messages.

By default a batch holds at most `65535` messages and an unreliable buffer at most `900` bytes; larger queues are split into several sends. There is **no default reliable batch-size, receive-rate, decode-work or polling-queue cap**. The other [optional limits](/options) activate only when configured.

An enabled batch limit splits a queue into several sends. A single oversized event is rejected rather than fragmented. Roblox transport restrictions still apply when NetRay limits are disabled.

## Optional Delta Compression

Compression is off unless a reliable event declares `Compression: Repeat`, `Compression: Fields` or `Compression: Keyed`. Both directions are supported. Unreliable events reject compression at compile time because a missing baseline would make later messages undecodable.

### Repeat

`Repeat` compares the serialized event body with its previous body. An identical body becomes a one-byte repeat marker; a changed body is sent in full with a mode byte. Event IDs and batch headers still occupy space.

The receiver reconstructs the body and delivers every event normally. This is not event deduplication, and the sender still serializes each call before comparing bytes. The marker is not a zero-filled replacement buffer.

### Fields

`Fields` also detects identical bodies. For partial changes, it sends a mask plus changed values when that is smaller than a full body.

The fixed-width layout supports numeric primitives, booleans, `vector`, `cframe`, fixed arrays of numbers or booleans, and named structs made from those types. Each number, boolean, struct member, vector component and CFrame component is compared on its own. A fixed array is compared as a whole.

Variable-sized types are rejected for `Fields`. Use `Repeat` for vector arrays, strings and other supported variable-sized payloads.

### Keyed

`Fields` compares each message with the previous message of the same event. When one event updates many entities in turn, that previous message belongs to another entity and little matches. `Keyed` compares with the last message that had the same **first value** instead:

```rust
event Health {
  From: Server,
  Compression: Keyed,
  Data: (u16, u8, u8),
}
```

The first value, or the first member of a leading struct, must be an integer. It is sent with every message. The other values follow the same rules as `Fields`.

`Keyed` helps when most values stay the same between updates of one entity. When every value changes each time, it adds a mode byte and CPU work without saving data. In a Studio test with 20 entities per frame and one player, measured after Roblox's compression:

| Data | No compression | `Keyed` |
| :-- | --: | --: |
| Position and direction, 3 of 4 entities idle | 27.8 bytes per message | 11.5 |
| Slowly changing stats | 10.3 | 7.0 |
| Position and direction, all moving | 27.9 | 27.3 |
| Four changing `i16` values | 13.3 | 14.1 |

In the first two tests, sending with `FireAll` took about 24 µs of server time per frame instead of 18. Clients also spend more time reading compressed events. Prefer `FireAll` when everyone needs the update: it builds one packet for all players, while `FireList` and `FireExcept` build one for each recipient.

### Baselines and Cost

- Client-to-server baselines reset for each flushed batch. A rejected batch cannot invalidate the next batch's baseline.
- `FireAll` keeps one set of baselines for all players and sends them the same packet. `Fire`, `FireList` and `FireExcept` keep a separate set per recipient.
- A player starts using these baselines once its Client module has loaded and announced itself. Until then, each batch to that player starts with full data. Disconnected players' state is removed.
- When a player joins the shared `FireAll` baselines, they restart, so the next update of each event or key is sent to everyone in full. This happens at most once every 5 seconds. Players waiting for it receive full data in their own packets.
- If a client cannot decode a packet, it forgets its baselines and asks the server for full data, at most once per second. Compressed events that depend on a forgotten baseline are skipped until the full data arrives. Values lost with the failed packet are not resent.
- A cache holds at most 4,096 baselines: one per event, or one per key for `Keyed`. When it is full, it is cleared and full values are sent again, so `Keyed` saves little if more keys than that are in use. An enabled `MaxBatchBytes` also caps cached body bytes.
- Compression rejects passthrough/instance references and recursive payload types.
- Comparing and copying bodies costs CPU and memory. Data that changes frequently may save little or add a mode byte. Measure representative traffic before enabling compression.

These byte savings occur **before Roblox's own transport compression**. Smaller NetRay buffers do not guarantee a proportional reduction in measured network traffic.

## Receiving and Limits

Structural checks reject malformed lengths, truncated buffers and invalid tags even when `Validate = Off`. Arrays have a supported maximum of 65,535 elements. Those decoding rules are separate from optional operational limits.

Server call/byte admission runs before decoding. Per-event rate limits may still need a schema-aware skip to find the next record. Compressed events must reconstruct and validate their bodies before per-event rate rejection so later records retain a valid baseline. Use global receive budgets when the goal is to reduce work before event decoding.

A message whose passthrough arguments fail validation, such as an instance that has not replicated yet, is skipped and the rest of the batch continues. Any other receive error stops the remainder of that invocation; it does not roll back callbacks already delivered. Runtime warnings are throttled to avoid flooding output. Drops and warnings are not an acknowledgment protocol.

## Callbacks and Polling

Events retain their configured single-listener, multi-listener or polling API. Synchronous callbacks should not yield if the application relies on completion order. With compression present, client reliable callbacks run in protected tasks so a yielding handler cannot corrupt subsequent baseline updates. This also applies to uncompressed reliable events in the same generated client module.

Polling queues should be drained regularly. Without an explicit `MaxPollingMessages`, the queue has no operational cap. See the [generated API](/generated-api#handler-model) for iterator arguments and listener disconnection.

## IDs and Compatibility

IDs are assigned in declaration order, independently for reliable events, unreliable events and functions. Their width is selected as `u8` or `u16`.

Regenerate and replace **Server, Client and Types together** using one schema and compiler version. Changing declaration order, field order, bounds, compression or other wire-affecting settings requires matching output on both ends. The format can change between compiler versions, so do not combine output from different versions. There is no version-negotiation handshake.

Keep already-running server/client pairs on their matching build; follow your game's normal deployment process for new builds.

## Stats

`Net.Stats` exposes outgoing queue sizes and drop counters:

```luau
print(Net.Stats.GetReliableQueueSize())
print(Net.Stats.GetUnreliableQueueSize())
print(Net.Stats.GetReliableDropped())
print(Net.Stats.GetUnreliableDropped())
```

They do not count all inbound rejections, prove delivery, or measure bandwidth/CPU usage.
