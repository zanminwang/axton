# AXTON for Swift

One Swift package, `AxtonMobile`, with two modules:

| Target | Kind | Content |
| --- | --- | --- |
| `Axton` | Swift module, product `Axton` | The client an application imports: open, close and reset a Store, local reads, watches (`Watch`, `watchSQL`) and `LiveQuery`, Mutations and their `Call`s, transactions and savepoints, unsent work (`rejections`, `failures`, `outbound`), Queries, Fetches, the connection (HTTP, WebSocket and timer effects, credential refresh), `watchStatus()` and `bootstrap()`, prerequisite handlers. The interface is the [Swift client interface design](../../docs/superpowers/specs/2026-12-12-swift-client-interface-design.md) |
| `AxtonMobile` | Swift module, product `AxtonMobile` | `@_exported import AxtonMobileFFI`, plus the system libraries the Rust library needs. No client logic |
| `AxtonMobileFFI` | Binary target | `AxtonMobileFFI.xcframework`: the Rust client runtime ([bindings/mobile](../mobile/include/axton_mobile.h)) as static libraries for macOS arm64, the iOS simulator (arm64) and iOS devices, with the C header and a module map |

The carrier contract is described in [Frontend Bindings](../../docs/engineering/architecture/frontend-sdk/bindings.md). The Rust core does no networking: `Axton` executes the effects it asks for (HTTP, the WebSocket, timers, credential refresh, prerequisite handlers) and answers them.

Swift tools 6.0 (Swift 6 language mode), iOS 18 and macOS 15. No third-party dependencies.

## Build

The XCFramework is not committed. Build it from the repository root:

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim   # once
bash scripts/build-swift-xcframework.sh
```

The script needs Xcode and the Rust toolchain. It fails if the functions exported by the Rust crate and those declared in the header differ, or if the React Native module's copy of the header (`AxtonNative.h`) declares something else. Each slice exports only the declared `axton_mobile_*` functions; the bundled SQLite and all Rust symbols are local to the library, so an application can link its own SQLite alongside.

## Test

```sh
cd bindings/swift && swift test
swift test --sanitize=thread   # the Swift side under Thread Sanitizer
```

The tests run on macOS against the real Rust core through the XCFramework. `BridgeTests`, `ScriptedWatchTests` and `ScriptedTransactionTests` play the runtime with a scripted `Carrier`, for events the core cannot be made to emit on demand; `ScriptedSocketTests` drive one socket without the core:

| Target | What it covers |
| --- | --- |
| `AxtonMobileTests` | The C functions alone: open, a `status` task, close and detach; every returned string is freed. Fails after 20 seconds if an awaited event does not arrive |
| `AxtonTests` | `JSONValue` and the value conversions; the `Axton` client: open, write, read back, close and reopen; the Store lock released before `close()` returns; release without `close()` in a loop (no deadlock, bridge and wake context freed); a drain storm from many concurrent callers dispatched in admission order; cancellation; `resetStore`; Calls settled by `callCompleted`; prerequisite handlers; the HTTP and timer effects against a local stub backend (`StubServer`, Network.framework), and release without `close()` or a stopped connection while requests run or start (500 and 200 rounds); the WebSocket against the stub's hand-written RFC 6455 server (`ServerSocket`): `opened`, frames in order, normal close (1000, 1001) as `closed`, error closes, abrupt drops and refused upgrades as failures, the frame and buffer limits, pings, cancel, and with the core: `.live` and reconnect after every end, one socket while idle, close of the client or connection, 500 rounds each of release without `close()` with an open socket and of close during messages (`SocketTests`); credential refresh: one refresh for concurrent 401s, a stale 401 resent without calling the app, `CredentialRefused`, the growing delay, a refused upgrade (`CredentialTests`); `watchStatus()` and `bootstrap()`: one shared registration, close, `resetStore`, first run, offline after completion, close, reset and cancel while waiting, cancel before the subscribe is answered (`StatusTests`); server refusals: a 403 `store.binding` or `stream.forbidden`, a 426 `protocol.unsupported` or an admission refusal stops the connection and `bootstrap()` throws it, on the handshake, pull or push lane or a direct Query, and after an earlier Bootstrap completed, until connected again, while 401 after a refused refresh, an application's 403, 404, 409, 410 and 500 are retried and `bootstrap()` completes once the server answers (`RefusalTests`; every refusal against every place it can arrive is `bindings/common/tests/refusal_matrix.rs`); a Stream spelling a UUID in uppercase is refused at open, a longer hex token is not; `Duration`, integer and nesting limits; dates at every calendar boundary, matched against the core; per-event batch parsing, the `callback` answer and a timer due after close (`BridgeTests`); every envelope the bridge builds and every event it reads against the shared `fixtures/bridge/envelopes.json` (`EnvelopeFixtureTests`); watches: first value, splices, filters, slow consumers, cancellation and dropped iterators (one `unwatch` to the runtime), close and `resetStore`, undecodable rows, unsent work, 500 rounds of close during delivery and of release without `close()` (`WatchTests`, `ModelRowsTests`); `LiveQuery`: lazy start, observation, release, failure and restart; transactions: commit, rollback, savepoints, refusals inside the body, foreign scope, unawaited and late commands, nothing sent after the result, cancellation, close during the body, 500 rounds racing cancel, close and release (`TransactionTests`) |
| `GoldenSampleTests`, `GoldenNamesTests`, `GoldenCompilerTests` | The compiler's committed Swift outputs (`fixtures/swift/golden/*.swift`, linked here), each compiled as its own module against `Axton`; the sample's generated client is also run against the core |

Every wait on an event in these targets is bounded: `within`, `eventually`, `Task.value(within:)` and `next(&iterator, …)` in `Support.swift` fail with `timed out: <what>` instead of hanging, even when the awaited thing ignores cancellation.

`swift test` runs every test target in one process, and the Store lock directory is fixed once per process, so both targets configure the same one (`$TMPDIR/axton-swift-tests-<pid>/application`).

## Drivers

The executable targets in `Drivers/` are the Swift client in the repository's cross-language integration suites, on a macOS host. Each links one integration schema's committed generated Swift (`Drivers/<name>/generated.swift`, a link) against `Axton` and talks to a real server:

| Product | Ports | Run by |
| --- | --- | --- |
| `axton-swift-round-trip` | `parity` and `round-trip` (the Dart `parity_client.dart`, `dart_client.dart`); `serve`, the JSON-lines driver of `integration/e2e/clients.test.mjs`; `demo URL DIR TEXT` reads, writes and waits for another device's change | `integration/e2e/run.sh` |
| `axton-swift-sdk-host` | `integration/sdk/client.dart` (A11/A12) | `integration/sdk/run-host.sh` |
| `axton-swift-reopen` | `integration/persistence/client/reopen.dart` | `integration/persistence/client/run.sh` |
| `axton-swift-action-dates` | `integration/action-runtime-dart/action_e2e_datetime.dart` | `integration/action-e2e/run.sh` |

`bash scripts/build-swift-drivers.sh` builds them and prints their directory, which the suites read from `AXTON_SWIFT_BIN`.

## Use from an application

Build the XCFramework first ([Build](#build)), then add the package by local path, naming it:

```swift
// swift-tools-version: 6.0
let package = Package(
  name: "App",
  platforms: [.iOS(.v18)],
  dependencies: [
    .package(name: "AxtonMobile", path: "../axton/bindings/swift"),
  ],
  targets: [
    .target(name: "App", dependencies: [.product(name: "Axton", package: "AxtonMobile")]),
  ]
)
```

`package:` names the dependency's identity, not the manifest's `name`. A path dependency's identity is the last component of its path unless `name:` sets it, so without `name:` it is `swift`, and the target line breaks as soon as the directory is reached under another name (a vendored copy, a symlink, another checkout) or a second dependency also lives in a directory called `swift`. With `name: "AxtonMobile"` the two lines above hold wherever the directory is. Only the path changes.

In Xcode, use File > Add Package Dependencies > Add Local, select this directory, and add the `Axton` product to the app target. The minimum deployment targets are iOS 18 and macOS 15.

A Stream name is compared exactly by the server and by the application's authorization. Write a UUID in it in lowercase, `"User:\(id.uuidString.lowercased())"`: `"\(id)"` and `uuidString` are uppercase, and `Client.open` refuses such a Stream with `invalid_argument` (the core refuses it for the TypeScript and Dart clients too). Model ids need nothing: generated `UUID` fields are sent in lowercase.

Code that uses the C functions directly depends on `AxtonMobile` instead. Every string returned by `axton_mobile_runtime_drain` or through `error_out` must be freed once with `axton_mobile_free`.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| The build fails at link with `Undefined symbols for architecture x86_64: "_axton_mobile_free"`, after a warning `ignoring file '…libaxton_mobile.a(axton_mobile.o)': found architecture 'arm64', required architecture 'x86_64'` | The package is arm64 only; `x86_64` slices are not built. On an Intel Mac it cannot be used. For the iOS simulator on Apple silicon, build arm64 only: set `EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64` in the app target's build settings, or choose a specific simulator instead of "Any iOS Simulator Device" |
| SwiftPM reports that the `AxtonMobileFFI` binary artifact does not exist | Run `scripts/build-swift-xcframework.sh` first; the XCFramework is not committed |
| `Client.open` throws `store_in_use` right after a client was released without `close()` | Releasing the last reference detaches the runtime, which then closes and releases the file shortly after. `close()` waits for that; release does not. Call `close()` |
