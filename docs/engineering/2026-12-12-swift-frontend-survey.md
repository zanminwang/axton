# Swift frontend survey (AXTON-26)

Date: 2026-12-12. Commit surveyed: `0b5e405d` (five commits after `v0.5.8`). Read-only; no source was changed.

This is a dated record for the Linear project "AXTON 支持 Swift 前端" (AXTON-26 to AXTON-31). It is not lasting guidance; the owning documents are linked where they exist.

## Summary

- The C interface exists, is small, and is enough for Swift as it stands. Swift already calls it in this repository (the React Native Expo module).
- The note "the mobile C interface is used by Dart today" is wrong. `bindings/mobile` is used only by React Native. Dart uses `bindings/dart`. Both are thin wrappers over one shared ABI in `bindings/common`.
- The Rust core does not do networking, timers or app callbacks. It asks the host language to do them as "effects". So the Swift client layer is more than a wrapper: it must run HTTP, the WebSocket, timers, credential refresh, prerequisite handlers and transaction callbacks.
- The compiler has no notion of a target. Every compile writes TypeScript and Dart. Adding Swift means a new emitter of roughly the Dart emitter's size, plus a refactor of helpers that switch on a `dart: bool`.
- There is no shared conformance suite. Cross-language checks are TypeScript test drivers that spawn a small Dart program and read one line of its output. AXTON-30 as written assumes something that does not exist.
- Releases build artifacts after the tag is created, so a `Package.swift` at the tagged commit cannot contain the checksum of that release's XCFramework. This needs a decision before packaging work is finished.

## 1. The C interface

### What exists

| Layer | Path | Role |
| --- | --- | --- |
| Shared ABI | [bindings/common/src/ffi.rs](../../bindings/common/src/ffi.rs) | `open`, `submit`, `drain`, `detach`, `free`, `configure_application_data` |
| Actor | [bindings/common/src/actor.rs](../../bindings/common/src/actor.rs) | One thread per open client, a mailbox in, an event outbox out |
| Mobile carrier | [bindings/mobile/src/lib.rs](../../bindings/mobile/src/lib.rs) | Exports the shared ABI as `axton_mobile_*`; `staticlib` + `rlib` |
| Dart carrier | [bindings/dart/src/lib.rs](../../bindings/dart/src/lib.rs) | Exports the same ABI as `axton_runtime_*`, plus a finalizer and two diagnostics clocks; `cdylib` + `staticlib` |
| Message shapes | [crates/protocols/src/client_bridge/mod.rs](../../crates/protocols/src/client_bridge/mod.rs) | Every JSON message in either direction |

Exported symbols of `libaxton_mobile.a` (checked with `nm` on the iOS device build): `axton_mobile_runtime_configure_application_data`, `axton_mobile_runtime_open`, `axton_mobile_runtime_submit`, `axton_mobile_runtime_drain`, `axton_mobile_runtime_detach`, `axton_mobile_free`.

### How data crosses

- Everything is JSON text in NUL-terminated UTF-8. There are no structs and no binary rows (`ffi.rs:4-7`).
- Input strings are borrowed for the call. Every returned string (a drain batch or an `error_out` message) is allocated by Rust and must be freed once with `axton_mobile_free` (`ffi.rs:4-7`, `ffi.rs:136-145`).
- `open` returns a runtime id (0 means refused, reason in `error_out`). The real outcome of the open arrives later as a `taskCompleted` event for the request's `requestId` (`actor.rs:250-254`).
- `submit` only puts a message in the mailbox. The answer arrives later as an event (`ffi.rs:96-113`).
- `drain` returns the events published so far as a JSON array (`ffi.rs:115-121`).
- A panic never crosses the boundary (`catch_unwind` around every entry).

### Threads and callbacks

- Each open client runs on its own Rust thread named `axton-runtime-<id>`, which owns the SQLite file (`actor.rs:294-300`).
- The host passes one C callback, `wake(runtime, context)`. Rust calls it from the runtime thread when events are ready. The callback must only schedule a drain elsewhere; it must not call back into the ABI (`ffi.rs:13-17`).
- `context` must stay valid until `detach` returns. `detach` is safe from any thread, repeatedly, but not from inside the wake callback (`ffi.rs:123-134`).

### Message vocabulary

Inputs (host to Rust): `task`, `transactionCommand`, `callbackResult`, `effectResult`, `close` (`client_bridge/mod.rs:46-106`). A `task` carries one of about 35 commands: reads, queries, SQL, watches, `submitAction`, `transaction`, `connect`, `connection`, `invoke`, `fetch`, stream bootstrap, unsent-work controls (`mod.rs:123-335`).

Events (Rust to host): `taskCompleted`, `effect`, `cancelEffect`, `callCompleted`, `transactionCallState`, `observerChanged`, `report`, `trace`, `runtimeClosed` (`mod.rs:575-689`).

Effects the host must execute (`mod.rs:708-750`): `callback` (run the app's transaction body), `http` (POST to one of the sync routes), `socket` (open the live WebSocket and stream frames), `timer`, `refreshAuth`, `prerequisite`.

[fixtures/bridge/envelopes.json](../../fixtures/bridge/envelopes.json) holds 65 example inputs and 35 example events. The contract is described in [Frontend Bindings](architecture/frontend-sdk/bindings.md) and [Client bridge protocol](architecture/protocols/client-bridge.md).

### How it is built for iOS today

- React Native: [build-ios.sh](../../packages/frontend/client-react-native/native-module/scripts/build-ios.sh) runs `cargo build -p axton-mobile --target aarch64-apple-ios-sim` (or `aarch64-apple-ios`) and copies the `.a` into the pod. Only from a repository checkout; the README calls the device slice unverified ([native-module README](../../packages/frontend/client-react-native/native-module/README.md)).
- Flutter: the release workflow builds `axton-dart` dylibs for `ios-arm64`, `ios-arm64-simulator` and `ios-x64-simulator` (`.github/workflows/release-publish.yml`, job `build-ios`; [targets.json](../../scripts/release/targets.json)).
- No release job builds `axton-mobile`. No XCFramework and no `Package.swift` exist anywhere.

### Is it enough for Swift

Yes for the functions. Existing proof: [AxtonNativeModule.swift](../../packages/frontend/client-react-native/native-module/ios/AxtonNativeModule.swift) calls all four runtime functions and frees strings correctly in 127 lines. A standalone Swift program did the same in this survey (see [Verification](#verification)).

Gaps and things to decide:

1. **The header is incomplete.** [axton_mobile.h](../../bindings/mobile/include/axton_mobile.h) does not declare `axton_mobile_runtime_configure_application_data`, which `lib.rs:13` exports. The React Native copy of the header has the same omission.
2. **Bundled SQLite symbols.** The workspace builds SQLite into the library (`Cargo.toml:21`, `rusqlite` feature `bundled`), and the static library exports `sqlite3_*` symbols (seen with `nm`). An app that also links another SQLite (the system library, GRDB with its own build, SQLCipher) can end up with two copies or with calls bound to the wrong one. Not tested here; it must be checked against what the Most Days app links.
3. **Size.** Each release slice of `libaxton_mobile.a` is about 33 MB as an archive. The linked size in an app was not measured.
4. **Application data directory.** Without `configure_application_data`, Rust uses `$HOME/Library/Application Support/AXTON` on iOS and macOS for Store ownership lock files (`crates/sqlite/src`, `application_data_directory`). That works in an iOS sandbox, but app groups or extensions would need the explicit call.
5. **JSON for every row.** Query results and watch updates cross as JSON text. This is the same cost Dart and TypeScript pay; model watches can use incremental `splice-v1` delivery (see the client bridge protocol document).
6. **Which carrier.** `bindings/mobile` is the natural one (static library, already used from Swift). `bindings/dart` additionally exports the diagnostics clock functions; if Swift wants the opt-in performance trace, `bindings/mobile` needs those two exports too.

## 2. What the Dart layer does by itself

Source: [packages/frontend/dart/lib](../../packages/frontend/dart/lib) (about 4,000 lines) with about 7,000 lines of tests in [packages/frontend/dart/test](../../packages/frontend/dart/test). The package [README](../../packages/frontend/dart/README.md) section "How it runs" is the short description.

Rust decides ordering, retries, timeouts, backoff, settlement and every status. The Dart layer does the following, and Swift must do the same.

| Area | What Dart does | Where |
| --- | --- | --- |
| Carrier | Loads the library, copies and frees every returned string, registers one process-wide wake callback that hops to the owning isolate, attaches a finalizer that detaches a forgotten runtime | `lib/src/bindings/bridge.dart:90-300` |
| Open | Sends the `open` request with path, schema and Stream; waits for its `taskCompleted`; on failure waits for `runtimeClosed`, detaches and throws | `bridge.dart:534-590` |
| Request routing | Allocates request ids, keeps a waiter per id, settles it from `taskCompleted`; turns failures into typed errors using the `code` field, not message text | `bridge.dart:299-320`, `589-625`, `778-810` |
| Drain loop | Drains until empty, dispatches events in order, never re-entrant. A handle named by a completion (Call, watch, subscription) is registered while that completion is dispatched, so a later event in the same batch finds it | `bridge.dart:716-776` |
| Effects | Keeps handlers by effect kind, tracks live effects by id, aborts the platform resource on `cancelEffect`, drops late answers | `bridge.dart:319-410` |
| HTTP | POSTs to the handshake, push, pull, action and fetch routes with bearer token and extra headers; maps 401, admission refusal and other non-2xx answers to distinct failures with status | `lib/src/bindings/live.dart:77-185`, `connection.dart:302-340` |
| WebSocket | Opens `/sync/live` with a hand-written upgrade so a refused upgrade's status and body can be read; sends the subscribe message; delivers frames in order with a bounded buffer and reports overflow | `live.dart:185-330`, `connection.dart:340-365` |
| Timers | Answers `timer {millis}`; cancellation clears it. All deadlines and backoff in Rust wait on this | `connection.dart:143-160` |
| Auth refresh | Runs the app's `refreshAuth` once per request from Rust; passes a 401/403 status through | `connection.dart:365-378` |
| Prerequisites | Runs app handlers by name (for example an upload); distinguishes "retry later" from failure | `connection.dart:96-142` |
| Connection handle | `connect`, pause, resume, wake, stop as tasks; routes `report` diagnostics to `onError` as typed errors | `connection.dart:165-300`, `62-95` |
| Reads | `read`, `query`, `querySpec`, `related`, `referencing`, raw SQL | `lib/src/api/client.dart:225-283` |
| Change notification | `watch`, `watchDecoded`, `watchSql`: claims an observer id at task completion, applies versioned splices to a private cache, asks for one full snapshot after a bad patch, unwatches on cancel | `client.dart:488-634`, `lib/src/api/model_watch.dart` |
| Mutations | `submitMutation` returns a `Call`; `Call.wait()` settles from `callCompleted`; a Call made inside a transaction is provisional until `transactionCallState` says committed or rolled back | `client.dart:188-195`, `lib/src/api/actions.dart` |
| Transactions | Runs the app's callback when Rust asks (`callback` effect), sends its commands with the transaction id and savepoint scope, refuses use of the outer client or of an expired or foreign transaction (Dart uses Zones for this), answers `callbackResult` | `client.dart:195-225`, `673-924` |
| Server reads | `invokeQuery`, `fetchModel`, `bootstrap`; maps failure codes to public errors | `client.dart:174-180`, `284-420` |
| Status | `syncState`, `recordSyncState`, pending tasks, subscription and bootstrap status streams | `client.dart:453-480`, `lib/src/api/subscriptions.dart`, `sync_state.dart` |
| Unsent work | Watch and resolve rejections, failures and the pending count; `dismiss`, `retry`, `drop` on client and transaction | `lib/src/api/unsent.dart` |
| Reset, close | `resetStore`; `close` sends the priority `close` first so a hung callback cannot delay it, then every waiter fails with `client_closed` | `client.dart:180-187`, `636-672`, `bridge.dart:671-690`, `889-915` |
| Restart, reconnect | Nothing in Dart. Reopening the same file restores identity and queued work in Rust; reconnect and retry are Rust lanes driven by the timer and socket effects | README, "Bound Store and application directory" |
| Values | Truncates date-times to the engine's precision before encoding | `lib/src/api/date_time.dart` |
| Diagnostics | Opt-in trace records and clock correlation | `lib/src/api/diagnostics.dart` |

The TypeScript Bridge ([packages/frontend/client-js/bindings](../../packages/frontend/client-js/bindings), [api](../../packages/frontend/client-js/api)) is a second full implementation of the same list and is useful as a cross-check. The React Native package documents two limits that show where the hard parts are: no exact ownership of transaction callbacks without async context, and no HTTP status on native WebSocket failures ([client-react-native README](../../packages/frontend/client-react-native/README.md)).

Swift-specific design points that this list forces:

- **Where drains run.** One serial queue or actor per client, fed by the wake callback.
- **Transaction ownership.** Dart uses Zones and Node uses async context. Swift's closest tool is a task-local value. This needs a design, not a port.
- **WebSocket refusal.** Whether `URLSessionWebSocketTask` exposes enough of a refused upgrade (status and the `axton-admission` header) must be tested; otherwise Swift has the same limit as React Native.
- **Streams.** Watches map to `AsyncSequence`; cancellation must send `unwatch`.

## 3. The compiler

Source: [crates/compiler/src](../../crates/compiler/src). Design notes: [architecture/compiler](architecture/compiler/README.md).

### How it works today

- Pipeline: parse `.model` files (`parse.rs`), validate into typed IR (`validate.rs`), build a JSON descriptor (`generate.rs:15-49`), merge history in the CLI (`main.rs:166-207`), then emit.
- **There are no targets.** No enum, flag or config. The CLI writes a fixed list of files on every compile: `schema.json`, `backend.json`, `generated.ts`, `backend.ts`, `client.ts`, `generated.dart` and the history files (`main.rs:216-246`). The only options are history files, `--schema-fence`, `--backend-runtime` and `--client-runtime` (`main.rs:17`).
- **Emitters read JSON, not typed IR.** They take `&serde_json::Value` and index it by string key.
- **No templates.** Output is built with `writeln!` and format strings in [emit.rs](../../crates/compiler/src/emit.rs) (2,168 lines, Dart and TypeScript mixed) and [emit_transactions.rs](../../crates/compiler/src/emit_transactions.rs) (64 lines). Roughly 950 lines are Dart-only and 1,060 TypeScript-only.
- **Shared helpers switch on a boolean.** Type mapping, nullability, decode, encode and watch-copy helpers take `dart: bool` (`emit.rs:44-218`, seven signatures, about 38 call sites). A third language does not fit a boolean.
- **The generated code is a typed facade over the runtime library.** `generated.dart` imports `package:axton/axton.dart` and calls `Client.open`, `read`, `querySpec`, `related`, `referencing`, `watchDecoded`, `recordSyncState`, `submitMutation`, `invokeQuery`, `fetchModel`, `transaction` (see [integration/generated-api/generated.dart](../../integration/generated-api/generated.dart), 847 lines, for a full example). It contains the embedded schema JSON, enums, model classes with record codecs, identity, create, update, filter and order types, per-model read and watch facades, mutation and query facades, and `GeneratedClient`.

### Tests

- Rust tests in [crates/compiler/tests](../../crates/compiler/tests) assert on substrings of emitter output. There are no golden snapshot files. `tests/cli.rs:515` asserts that a compile writes exactly six files.
- Generated code is compiled and run by [integration/generated-api/verify.sh](../../integration/generated-api/verify.sh): `tsc`, `dart analyze`, negative cases that must fail to compile, and `dart test` against the native library. [integration/action-contract](../../integration/action-contract) and [integration/action-runtime-dart](../../integration/action-runtime-dart) add more. All are called from [scripts/test.sh](../../scripts/test.sh).
- Generated files are committed and regenerated in place by the test scripts; nothing fails on drift.

### What adding Swift involves

1. Replace the `dart: bool` helpers with a target enum, or give Swift its own helpers (`emit.rs:44-218`).
2. Write the Swift emitter. Expect 900 to 1,200 lines of Rust for the client side. The backend handler interfaces that Dart also emits are not needed for a client-only target.
3. Add `generated.swift` to the output list (`main.rs:216-246`) and exports (`lib.rs:14`, `generate.rs:4`). Decide whether Swift is always written or opt-in; "always" changes `tests/cli.rs:515` and every existing user's output directory.
4. Handle things the shared code leaves to each language:
   - **Keywords.** Identifiers are any ASCII word (`parse.rs:69-80`) and nothing escapes them. Swift needs backticks for names such as `default`, `in`, `case`, `self`.
   - **Type-name clashes.** Model names such as `Date`, `Data`, `Task`, `Error` would shadow Swift types. The reserved-name lists are Dart- and TypeScript-oriented (`validate.rs:702-765`).
   - **Omitted versus null.** Dart uses a `Present<T>` wrapper for patch and filter fields. Swift needs an equivalent.
   - **Dates.** Encode and decode must truncate to the engine's precision; in Dart that lives in the runtime library.
   - **Schema embedding.** Each language escapes the embedded schema JSON its own way (`emit.rs:2044-2060` for Dart).
5. Tests: substring tests next to the roughly 41 existing `dart(...)` calls, and a harness that type-checks and runs the generated Swift (positive and negative), wired into `scripts/test.sh` for macOS only.
6. Documents: [generate.md](architecture/compiler/generate.md), [schema reference](../../website/docs/schema/reference.md), [CLI README](../../packages/cli/README.md).

The generated Swift can only compile against a Swift runtime library. The names and signatures it calls (the equivalents of `ReadPort`, `SubmitMutationPort`, `Client`, `Transaction`, `Call`) are the interface between AXTON-28 and AXTON-29 and must be fixed before either can finish.

## 4. Tests

Owning documents: [testing strategy](testing/strategy.md), [running tests](testing/running.md), [integration README](../../integration/README.md).

### How they run

- [scripts/test.sh](../../scripts/test.sh) is one linear script. It needs Rust, Node, the Dart SDK, Python and PostgreSQL command-line tools. It does not need Flutter, Xcode projects or a simulator.
- The server in every suite is the generated TypeScript backend on the Node addon, with a disposable PostgreSQL cluster where one is needed.
- CI (`.github/workflows/verify.yml`) runs `scripts/test.sh` on `macos-15` and `ubuntu-24.04`. Nothing in CI uses a simulator.

### There is no shared conformance suite

The scenario suites are TypeScript and exercise the TypeScript client. Dart takes part through small programs that a TypeScript test spawns:

| Suite | Dart's part | How the result is read |
| --- | --- | --- |
| [integration/e2e/parity.test.mjs](../../integration/e2e/parity.test.mjs) | `parity_client.dart` (40 lines) | Prints `PARITY <json>`; compared with the Node client's rows |
| [integration/e2e/round-trip.test.mjs](../../integration/e2e/round-trip.test.mjs) | `dart_client.dart` (41 lines) | Output must match "Dart … passed" |
| [integration/sdk/client.mjs](../../integration/sdk/client.mjs) (`A11/A12`) | `client.dart` (84 lines) | Output must match "Dart actual host: PASS" |
| [integration/action-e2e](../../integration/action-e2e) | `action_e2e_datetime.dart` | Last line is JSON, compared with backend captures |
| [integration/persistence/client](../../integration/persistence/client) | `reopen.dart` next to `reopen.mts` | Same check in both languages |
| [integration/action-contract](../../integration/action-contract) | `positive.dart`, `negative.dart` | Compile-time: analyzer must accept or reject |
| [integration/generated-api](../../integration/generated-api) | `generated_test.dart`, negatives | `dart analyze`, `dart test` |
| Bridge fixture | [runtime_bridge_test.dart](../../packages/frontend/dart/test/runtime_bridge_test.dart) | Rebuilds every input in `fixtures/bridge/envelopes.json` and compares |

The only language-neutral fixture that both client languages read is `fixtures/bridge/envelopes.json`, and it checks message shape, not behaviour. `fixtures/scenarios` contains prose only. The testing documentation lists "shared cross-language scenarios" as future work ([testing/integration/bindings.md](testing/integration/bindings.md), "Next review").

Most of Dart's behavioural coverage (connection, effects, transactions, watches, Calls, unsent work) is in the package's own unit tests with a fake carrier and fake transport, not in a cross-language suite.

### iOS evidence today

- Simulator harnesses exist but are manual: Flutter ([run_ios_simulator_smoke.sh](../../integration/platform/run_ios_simulator_smoke.sh), offline only, hard-codes an iOS 18 runtime) and React Native ([run_react_native_ios_smoke.sh](../../integration/platform/run_react_native_ios_smoke.sh), two simulators, a proxy that cuts the network, kill and relaunch).
- The recorded React Native run is from 2026-09-15 and predates the current runtime carrier; its README says it has not been re-run since ([react-native README](../../integration/platform/react-native/README.md), "Evidence").
- No physical iOS device run is recorded anywhere.

### How Swift can plug in

A Swift package can link the host (`aarch64-apple-darwin`) build of `libaxton_mobile.a`, so `swift test` and Swift command-line programs run on macOS without a simulator (shown in [Verification](#verification)).

1. Copy the Dart pattern: small Swift executables that take a server URL and directory, print one marker or JSON line, spawned by the existing TypeScript tests behind an `AXTON_SWIFT` variable (compare `AXTON_DART` in `integration/sdk/run-host.sh`).
2. An XCTest that replays `fixtures/bridge/envelopes.json`, mirroring `runtime_bridge_test.dart`.
3. Unit tests with a fake carrier and fake transport, mirroring the Dart package tests. This is where reconnect, cancellation, transaction scope and watch recovery are actually proven.
4. A type-check harness for generated Swift, positive and negative.
5. For the real device boundary, a two-simulator harness modelled on the React Native one. It is the only existing design that tests offline, kill and relaunch on iOS.

Swift legs must be skipped on Linux.

## 5. Releases

Owning document: [releasing.md](releasing.md).

- One version for everything, currently 0.5.8 (`Cargo.toml:7`). Release Please opens a release PR; merging it creates the tag `vX.Y.Z` ([release-please-config.json](../../release-please-config.json)). Seventeen tags exist, all of that form.
- The tag triggers `.github/workflows/release-publish.yml`, which builds host, iOS and Android libraries, packs, verifies, attaches everything to the GitHub Release, then publishes to npm (`alpha` tag) and pub.dev. Nothing goes to crates.io.
- The Dart package gets its native library through a build hook that downloads the file for the target from the GitHub Release and checks its SHA-256 ([hook/build.dart](../../packages/frontend/dart/hook/build.dart)). The hashes are written into the staged package at pack time, after the build.
- React Native packages are private and unreleased.
- [scripts/release/manifest.mjs](../../scripts/release/manifest.mjs) refuses any release file it does not expect, so a new asset must be added there and to its tests.
- GitHub Actions has been blocked by billing since November 2026, so none of this pipeline can currently run.

### Where a Swift Package fits

- The tag format `vX.Y.Z` is the usual one for Swift packages. That SwiftPM accepts the `v` prefix was not tested here.
- Nothing at the repository root conflicts with a `Package.swift`. `.gitignore` would need `.build/` and `.swiftpm/`.
- **Checksum problem.** A `binaryTarget(url:checksum:)` must name the checksum of the XCFramework zip. The zip is built after the tag exists, and the pipeline refuses rebuilt bytes on retry. So the tagged commit cannot contain its own checksum. Options:
  1. A separate distribution repository (for example `axton-swift`) that the publish workflow commits to and tags after the assets are attached. Keeps the "one tagged commit" rule; consumers clone a small repository.
  2. Build the XCFramework on the release PR and commit its checksum before the tag. Changes the rule that every artifact is built from the tagged commit.
  3. Source-only package that builds Rust on the consumer's machine. Not practical for app developers.
- A package at the root of this repository makes consumers clone the whole repository (about 108 MiB packed, most of it `integration/performance`). This also favours option 1.
- Before any release exists, a local package using `binaryTarget(path:)` with a locally built XCFramework works and is enough for development and tests.
- The release workflow needs a new job that builds `axton-mobile` static libraries for device and simulator (and macOS if tests should use the same artifact) and assembles the XCFramework.

## Follow-up issues

| Issue | Size | Reason |
| --- | --- | --- |
| AXTON-27 package the core | Small for a local package; medium with release distribution | Building both iOS slices and an XCFramework already works with stock commands. The open work is the header fix, the SQLite symbol check, a build script, and the release decision above |
| AXTON-28 compiler emits Swift | Medium to large | About 1,000 lines of new emitter, a refactor of the boolean-switched helpers, keyword and name-clash handling, tests and a type-check harness |
| AXTON-29 Swift client layer | Large | The Dart equivalent is about 4,000 lines plus 7,000 of tests, and it includes all networking, callbacks and transaction scoping. This is the bulk of the project |
| AXTON-30 conformance | Medium if it mirrors Dart's legs; large if it builds a real shared suite | The suite the issue assumes does not exist |
| AXTON-31 example and release | Medium to large | The existing mobile To-do example is React Native, so the Swift app is new. Release needs new workflow jobs and the distribution decision, and cannot be exercised while CI is blocked |

### What can run in parallel

- AXTON-27 (local package) and AXTON-28 can start together.
- AXTON-29 only needs the local package from AXTON-27, which is a day-sized piece. It does not need to wait for release distribution.
- AXTON-28 and AXTON-29 can run in parallel only after they agree the runtime interface the generated code calls. That interface should be written down first, as a short task of its own or as the first step of AXTON-29.
- AXTON-30's unit-level tests (fake carrier, bridge fixture) belong inside AXTON-29 and should be written with it. Its end-to-end legs need both AXTON-28 and AXTON-29.
- AXTON-31's example app needs AXTON-28 and AXTON-29. Its release part can be designed any time.

### Proposed corrections

- **Project note.** Replace "the mobile side already has a C interface, used by Dart today" with: `bindings/mobile` is the C interface for native iOS, used today by the React Native module; Dart uses `bindings/dart`; both wrap `bindings/common`.
- **AXTON-27.**
  - Name the crate: package `axton-mobile` (`bindings/mobile`) as an XCFramework with device, simulator and macOS slices (macOS so that tests run without a simulator).
  - Add: declare `configure_application_data` in the header; check the bundled SQLite symbols against the app's other SQLite use; measure linked size.
  - Split the scope: local package now; decide the distribution method (separate repository or checksum on the release PR) here, because it decides where `Package.swift` lives. Publishing itself stays in AXTON-31.
  - "CI can build it" cannot be shown while Actions is blocked; say "one local command" and add the workflow job unverified, or defer it.
- **AXTON-28.**
  - It is not independent of AXTON-29: "compilable Swift" needs the Swift runtime interface. Add a dependency on that interface being agreed.
  - Add: the compiler has no target selection; decide whether Swift output is always written or opt-in.
  - Add: keyword escaping and type-name clashes; "omitted versus null"; client-side only (no backend handler interfaces).
  - Add: a harness that type-checks generated Swift, including cases that must fail.
- **AXTON-29.**
  - State that networking is in this layer: HTTP, WebSocket, timers, credential refresh and prerequisite handlers run in Swift on request from Rust. The current text reads as if the core connects by itself.
  - Add the missing items: transactions with savepoints and callback ownership; `Call` handles and their provisional state; server reads (Query, Fetch, Bootstrap); unsent work (rejections, failures, pending); status streams; reset; close; diagnostics (optional).
  - Change the dependency from "waits for packaging" to "needs the local package from AXTON-27".
  - Move the unit-level tests here (fake carrier and transport, bridge fixture replay).
- **AXTON-30.**
  - Correct the premise: there is no conformance suite shared by language clients. Rewrite as "give Swift the same legs Dart has" (parity, round-trip, SDK host smoke, action date-time, persistence reopen, contract negatives), listed in section 4.
  - "Sync, conflict, resume, crash recovery, same as Dart" is not something Dart proves end to end today. If that is wanted for Swift, add a two-simulator harness modelled on the React Native one, as a separate item.
  - "CI is green" cannot be met while Actions is blocked; the realistic bar is `scripts/test.sh` passing locally on macOS with the Swift legs, skipped on Linux.
- **AXTON-31.**
  - Note that the existing mobile To-do example is React Native, not Flutter; the Swift app shares the backend and schema in `examples/todo`, not UI code.
  - Add the release work explicitly: a workflow job for the XCFramework, `manifest.mjs` and `targets.json` entries, the distribution step, and installed-package verification like the Dart one.
  - Add a first run on a physical iPhone. No AXTON artifact has recorded device evidence, and CAP-987 depends on it.
  - A release cannot be published while Actions is blocked. Either unblock billing first or define a manual release path.

## Biggest risk

The size and correctness of the Swift client layer (AXTON-29), with nothing existing that can prove it behaves like the other clients. The core hands networking, timers and callbacks to the host, so this layer holds the code most likely to go wrong on a phone: cancellation, reconnect, transaction ownership, app suspension. The conformance suite that was meant to catch differences does not exist, the only iOS end-to-end evidence is a three-month-old React Native simulator run that predates the current carrier, and no build has been recorded on a physical device. The plan should budget AXTON-29 as the main work and decide early how its behaviour will be checked.

Second: release distribution cannot be tried while GitHub Actions is blocked, and Capso's CAP-987 waits on it. A local-path package lets Capso start before a release exists.

## Verification

Run on macOS 27.2 (arm64), Xcode 27.2, Swift 6.4.2, Rust 1.98.1, at commit `0b5e405d`. Build outputs went to the ignored `target/` directory and a scratch directory outside the repository.

Executed:

| Check | Result |
| --- | --- |
| `cargo test -p axton-mobile --locked` | 2 passed |
| `cargo build -p axton-mobile --release --locked` for `aarch64-apple-darwin`, `aarch64-apple-ios-sim`, `aarch64-apple-ios` (after `rustup target add` for the two iOS targets) | All three built; each `libaxton_mobile.a` about 33 MB |
| `nm -gU` on the iOS device library | The six `axton_mobile_*` symbols listed in section 1; `sqlite3_open*` symbols present |
| `xcodebuild -create-xcframework` with the three libraries and the existing header | XCFramework written with `ios-arm64`, `ios-arm64-simulator`, `macos-arm64` |
| A 60-line Swift command-line program, compiled with `swiftc` against the header through a module map and linked with the macOS library | Opened a Store with `fixtures/schemas/entry.json`, received `taskCompleted` (ok, protocol 6) through the wake callback, ran a `status` task, closed, received `runtimeClosed`, detached; a later submit answered `client_closed` |

Read only, not executed:

- Everything about the Dart and TypeScript layers, the compiler, the integration suites and the release pipeline. `scripts/test.sh` was not run.
- Sections 3 to 5 were surveyed by two read-only helper agents; their main claims (compiler output list, `dart: bool` helpers, the six-file assertion, the Dart legs in parity and SDK tests, the `build-ios` job, tag format) were checked against the files by hand.

Not checked:

- Nothing ran on an iOS simulator or device. The iOS libraries were built and packaged, not loaded.
- No networking from Swift: the smoke program opened a local Store without a connection, so no effect was executed.
- A `Package.swift` consuming the XCFramework, and SwiftPM's handling of `v`-prefixed tags.
- The SQLite symbol clash, linked binary size, and `URLSessionWebSocketTask` behaviour on a refused upgrade.
- CI and the release workflow, which cannot run while GitHub Actions is blocked.
