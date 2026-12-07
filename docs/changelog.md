---
title: Changelog
---

# Changelog

## v0.2.1 {#v0-2-1}

The binary format has changed. Regenerate Server, Client and Types together, and do not mix them with modules from older versions. Valid schemas do not need changes; see [migration](#migration-v0-2-1).

### Performance

Compared with v0.2.0 in Studio with one player, sending 20 messages per frame. Network use is measured after Roblox's own compression and shown for 1,200 messages per second.

| Event | Network use | Server send time |
| :-- | :-- | :-- |
| Integers with declared ranges | 17.2 → 9.9 KB/s (-42%) | -19% |
| One ID and 8 booleans | 10.7 → 6.2 KB/s (-42%) | -14% |
| Optional values | 11.0 → 8.3 KB/s (-25%) | -7% |
| Position, reliable `FireAll` | 22.1 → 20.8 KB/s (-6%) | -8% |
| Position, reliable `Fire` | 23.3 → 20.8 KB/s (-11%) | -18% |
| Position, unreliable `Fire` | 23.2 → 20.5 KB/s (-12%) | -39% |
| `Compression: Fields`, `FireAll` | 8.8 → 8.0 KB/s (-9%) | -56% |
| Movement, 3 of 4 entities idle: no compression → new `Keyed` | 34.8 → 13.9 KB/s (-60%) | +17% |
| Entity stats: no compression → new `Keyed` | 13.7 → 8.5 KB/s (-38%) | +10% |

With 50 simulated players outside Roblox, `FireAll` with `Compression: Fields` took about 2 µs of server time per message instead of 217 µs (-99%), and reliable `FireList` took 42% less. These figures leave out Roblox's own sending cost. Results depend on your data.

### Added

- `Compression: Keyed` compares each message with the last one that had the same first value, such as a player or entity ID. It suits events that update many entities where most values stay the same. See [Keyed](/runtime-model#keyed).

### Changed

- `Compression: Fields` accepts `vector` and `cframe`, and compares each vector component and struct member separately.
- Integers with a declared range use the smallest type that holds it: `u32(0..100)` is sent as 1 byte instead of 4. With `Validate = Off`, a value outside its range can now arrive as a different number.
- Booleans and `optional` tags in one message share bytes instead of using one each. The [type system notes](/type-system#declared-ranges) list where this applies.
- `FireAll` on a compressed event builds one packet for all players instead of one each, so its cost no longer grows with the player count. `FireList` and `FireExcept` reuse the compressed result between players with the same history. See [baselines and cost](/runtime-model#baselines-and-cost).
- Events with passthrough values no longer send a separate count for each message, saving 9 bytes per message before Roblox compression.
- Mixing `FireAll` with `Fire`, `FireList` or `FireExcept` no longer splits batches. Order is kept within each event, but a `FireAll` and a targeted send of **different** events can now arrive in either order. See [queueing and batching](/runtime-model#queueing-and-batching).
- Unreliable `Fire`, `FireList` and `FireExcept` are now batched per player and sent on the next flush instead of immediately. A failed remote call is counted and warned about instead of throwing from `Fire`.
- Targeted batches write a repeated event ID once, as broadcasts already did.
- `MaxBatchBytes` and `MaxBatchMessages` now limit each player's targeted batch separately instead of all players together.
- `MaxBatchMessages` now defaults to `65535` and `MaxUnreliableBytes` to `900`. Set either to `0` for the previous unlimited behavior. A single unreliable message over 900 bytes is rejected with a warning; set `option MaxUnreliableBytes = 1000;` if you need the extra room.
- `Validate = Off` no longer checks numeric ranges when receiving. Use `Basic`, or check client values in your handlers.
- These are now compile errors: unknown options, duplicate fields/values/variants, reversed or impossible ranges, recursive types, type names that match a built-in, and names containing a banned word.

### Fixed

- Roblox could discard a connected player's rate limits and compression history during garbage collection. This refilled `Rate` and receive budgets early and made compressed events send full values.
- Compressed server events could show wrong values after a client missed a packet, either because it failed to decode or because the client had not loaded yet. Clients now ask the server for full values.
- CFrames with integer rotation, such as `cframe<f32, i16>`, rounded rotation to whole radians. They now keep it to about 0.006° for 16-bit types and 1.4° for 8-bit types. Ranges on integer rotations are compile errors.
- `cframe<f32(0..100)>` applied the position range to rotation as well.
- Messages combining a fixed array with a string, array, map or optional never arrived, and could overwrite the next queued message.
- A tiny forged packet could make the server run an empty event billions of times, even with `Rate` set.
- With `Basic` or `Full`, an instance missing on the receiver discarded the rest of the batch, which could leave compressed events showing wrong values.
- With `Basic` or `Full`, values exactly on an `f16` or `f32` limit, such as `0.1` in `f32(0..0.1)`, were rejected by the receiver.
- With `Basic` or `Full`, senders now check numeric ranges in messages that also contain strings or collections, and inside fixed arrays. Previously only the receiver did, which discarded the batch.
- Passthrough values could arrive as `nil` when other messages in the same batch had none.
- Unreliable batches now count passthrough values toward `MaxUnreliableBytes`. Previously Roblox could drop the whole packet, including events without passthrough values.
- A remote call that threw caused its batch to be sent again with every passthrough value missing.
- Parameter names such as `player`, `len` or `create` no longer break generated code.
- Generated modules no longer contain unused skip and encode functions.

### Migration {#migration-v0-2-1}

1. Regenerate and replace **Server, Client and Types together** with v0.2.1.
2. Fix any new compile errors. They point to schema mistakes that earlier versions accepted.
3. If you use `Validate = Off`, check client numbers in your handlers or switch to `Basic`. Range checks no longer run when receiving.
4. If you send single unreliable messages over 900 bytes, set `option MaxUnreliableBytes = 1000;`.
5. Do not rely on the order between a `FireAll` of one event and a `Fire` of a different event.

## v0.2.0 {#v0-2-0}

### Defaults

Existing schemas do not need additional settings. `Validate = Off`, `TypeBranding = Off`, and `DecodeStruct = Locals` remain unchanged. New batch, receive, decode-work and polling limits default to `0` (disabled). Per-event rate/size limits and delta compression are enabled only when declared.

### Added

- Optional reliable-event `Compression: Repeat` and `Compression: Fields`, with recipient baselines and full-body fallback/reset handling.
- Optional per-event `Rate`, `Burst`, and `Max` properties, plus shared per-player call, byte and message receive budgets.
- Optional limits for batch bytes/messages, decode work, unreliable buffers and polling queues.
- CLI output now includes the original `Schema.idl` and `CompileInfo.txt` alongside the runtime modules. The plugin retains a commented `Schema` reference.

### Changed

- Scoped generated event/function declarations reduce pressure on Luau's active-local limit for larger schemas.
- Reliable server sends to individual recipients are batched while preserving targeted-send/broadcast order.
- Faster Boolean collection packing and fixed-size numeric array/struct decoding, with fewer repeated checks and table-growth operations.
- Exact-length strings/collections omit redundant length prefixes. Ranged lengths encode their offset from the minimum where supported.
- Receive-side structural checks and allocation checks apply even with validation off. Arrays enforce the supported 65,535-element maximum. Operational budgets remain optional.
- Polling iterators return an index before the player/payload arguments.

### Fixed

- Listener disconnection and slot reuse during dispatch, including reentrant handlers.
- Partial serialization failures no longer leave a partially committed outgoing event.
- Compression baseline isolation for recipients, late joins, player removal and rejected client batches.
- Yielding client reliable handlers cannot reorder compression baseline updates.
- Half-float rounding, signed zero, and numeric/vector bounds handling.
- Duplicate API names, reserved root names and invalid parameter names fail compilation.
- Studio output class conflicts stop compilation output without deleting conflicting objects.
- Extracted Unix CLI files are cleaned up after normal success or failure.

### Migration

1. Regenerate and replace **Server, Client and Types together** with v0.2.0. Some binary encodings changed; do not mix versions. There is no wire-version handshake.
2. Add the iterator index to polling loops: client `for _, value in Event.Iter() do`; server `for _, player, value in Event.Iter() do`.
3. Keep existing schemas as they are if no new limits or compression are wanted. Read [options](/options) before opting in.
4. If an application sends arrays larger than 65,535 elements, split them into supported payloads. This type-size ceiling is separate from optional traffic limits.
5. If client reliable handlers yield, do not depend on one handler finishing before the next starts. With compression present, those handlers run in protected tasks.

Performance depends on payload shape, repetition and load. Smaller NetRay buffers are measured before Roblox transport compression; this release does not promise a universal FPS or bandwidth percentage.

## v0.1.1

- Expanded IDL type coverage, event call-mode APIs, parser/analyzer capabilities, and runtime generation performance.

### Added
- New IDL type support: `f16`, `buffer`, `vector`/`vector3`, `cframe`, `brickcolor`, `color3`, `datetime`, `datetimemillis`, `instance(...)`, and `unknown`.
- `set` declarations and tagged enums (`enum Name { ... }` with default `Type` tag, or `enum Name = Tag { ... }` / `enum Name = "tag-name" { ... }`).
- Inline type declarations in schemas (`struct { ... }`, inline `enum { ... }`).
- `fixedarray<T, N>` support plus shorthand forms like `T[N]`.
- Map shorthand support (`{[K]: V}`).
- Extended bounds syntax for numeric/string/collection types (range-style and bracket forms).
- `option remote_scope = ...` support in compiler scope resolution.

### Changed
- Parser/analyzer improvements across type resolution, declaration analysis, and option handling.
- Event call-mode generation updates (`SingleSync`, `ManySync`, `SingleAsync`, `ManyAsync`, `Polling` with `Iter()`).
- Blink-style event/function block parsing is now supported alongside legacy syntax.
- Function `Yield` parsing remains restricted to `SingleSync` in current generator behavior.
- Runtime generation improvements (segmented queue batching, canonical encode/decode paths, stricter validation flow).
- Generator architecture has been split into dedicated modules (`Runtime`, `Emitters`, `EmitTypes`, `Utilities`, `Types`) for maintainability.
- Lower byte usage per payload, including reduced metadata overhead in bounded collections.

### Performance
- Lower bandwidth usage (approximately `~1-2%` for reliable and unreliable paths).
- Decoding speed has improved significantly.
- Encoding speed has improved slightly.
- Lower packet byte usage overall.

## v0.1.0

Initial public baseline for the Roblox Studio plugin workflow.

### Included
- Core IDL schema parsing for `option`, `scope`, `struct`, `enum`, `event`, and `function`.
- Generation of `Server`, `Client`, and `Types` modules under `ReplicatedStorage`.
- Reliable/unreliable event channels and request/response function APIs.
- Validation option levels (`Off`, `Basic`, `Full`) and generated typed Luau API surface.
