# Changelog

## v0.4.0 (2026-12-03)

### Notes

- **SDS-Repair**: nim-sds implements the repair extension of the SDS spec ([#60](https://github.com/logos-messaging/nim-sds/pull/60)).
- **Persistence**: SDS state persists through a snapshot-based, async interface, which libsds exposes to native hosts as callbacks.
- **C API**: nim-ffi v0.3 generates the libsds API. Symbols, request encoding and error responses all change (see breaking changes).
- **Build**: Nimble builds the library, and a dependent builds libsds from the installed package with its own target and policy flags.

### Breaking changes

- C API: exported symbols are renamed from `Sds*` to `sds_*` ([#81](https://github.com/logos-messaging/nim-sds/pull/81)). The typed `sds_ctx_*` wrappers take C structs and the `sds_*` exports take CBOR; `sds_add_event_listener` / `sds_remove_event_listener` replace `sds_set_event_callback` ([#105](https://github.com/logos-messaging/nim-sds/pull/105)).
- C API: libsds returns every error as a JSON object with a stable `code` and a `message`. In the Nim API, `SdsErrorCode` replaces `ReliabilityError` ([#133](https://github.com/logos-messaging/nim-sds/pull/133)).
- Nim API: `participantId` is required to create a `ReliabilityManager` ([#67](https://github.com/logos-messaging/nim-sds/pull/67)).
- Events: `onMessageSent` / `message_sent` now fire only on an acknowledgement. A message that expires unacknowledged fires the new `onMessageExpired` / `message_expired` ([#120](https://github.com/logos-messaging/nim-sds/pull/120)).
- Sync: `tick()` generates periodic sync messages and returns them for the host to publish ([#121](https://github.com/logos-messaging/nim-sds/pull/121)).
- Defaults: the bloom filter shrinks to 500 items at a 0.01 error rate (was 10000 at 0.001), and the message history to 500 (was 1000). A message carries about 600 B of filter instead of 18.75 KB ([#112](https://github.com/logos-messaging/nim-sds/pull/112)).
- Build: the per-platform build tasks are removed. A caller compiles `library/libsds.nim` with plain `nim c` and passes the target and policy flags ([#115](https://github.com/logos-messaging/nim-sds/pull/115)).

### Changes

- Persistence: snapshot-based async interface ([#66](https://github.com/logos-messaging/nim-sds/pull/66), [#69](https://github.com/logos-messaging/nim-sds/pull/69), [#72](https://github.com/logos-messaging/nim-sds/pull/72), [#73](https://github.com/logos-messaging/nim-sds/pull/73)); `sds_set_persistence_callback` exposes it to native hosts ([#116](https://github.com/logos-messaging/nim-sds/pull/116)); corrupt persisted channel state returns `channel_load_corrupt` and keeps the stored data, so the host decides how to recover ([#127](https://github.com/logos-messaging/nim-sds/pull/127))
- Authorization: an optional authorizer, set with `sds_set_authorizer`, authorizes an incoming message before SDS processes its reliability metadata ([#124](https://github.com/logos-messaging/nim-sds/pull/124))
- Bloom filter: raise a configured error rate below 1e-6 to 1e-6, with a warning ([#130](https://github.com/logos-messaging/nim-sds/pull/130)); reject a received filter with an invalid bit count, hash count or capacity, which could crash the receiver ([#128](https://github.com/logos-messaging/nim-sds/pull/128))
- Protobuf: nim-protobuf-serialization replaces the nim-libp2p protobuf codec, which drops libp2p and its dependencies ([#77](https://github.com/logos-messaging/nim-sds/pull/77))
- FFI: bump nim-ffi to `d98f7714`, which makes the request payload cap opt-in and accepts payloads over 8 MiB ([#109](https://github.com/logos-messaging/nim-sds/pull/109))
- iOS: keep Nim runtime symbols ([#84](https://github.com/logos-messaging/nim-sds/pull/84)) and Nim common symbols ([#114](https://github.com/logos-messaging/nim-sds/pull/114)) out of the static library's exports
- Android: force the use of `epoll` ([#46](https://github.com/logos-messaging/nim-sds/pull/46))
- Build: build with Nimble ([#52](https://github.com/logos-messaging/nim-sds/pull/52)); resolve `import sds` for Nimble consumers ([#79](https://github.com/logos-messaging/nim-sds/pull/79)); let a Nimble dependent build libsds from the installed package ([#93](https://github.com/logos-messaging/nim-sds/pull/93)); accept any Nim from 2.2.6 on ([#101](https://github.com/logos-messaging/nim-sds/pull/101)); Nix builds the same sources as Nimble ([#97](https://github.com/logos-messaging/nim-sds/pull/97))
- Refactor: align the code with the logos-delivery style ([#62](https://github.com/logos-messaging/nim-sds/pull/62))

Releases before v0.4.0 are not tracked here. See the [release tags](https://github.com/logos-messaging/nim-sds/tags).
