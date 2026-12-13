# Swift client interface

Issue: AXTON-32 (Linear, project "AXTON 支持 Swift 前端"). Status: proposed, not yet reviewed. Slug: `swift-client-interface`.

This document fixes the public Swift interface of the AXTON client before any Swift is written. Two issues start from it: AXTON-28 (the compiler emits Swift) and AXTON-29 (the hand-written Swift client layer). Section 5 is the contract between them; §4.10 lists what the client layer sends to Rust. Background is in the [Swift frontend survey](../../engineering/2026-12-12-swift-frontend-survey.md); neither issue needs to read the Dart client.

Nothing here is implemented. Every Swift declaration below was compiled as a stub ([§9](#9-verification)); behavior statements describe what the Dart client or the Rust core does today, read from source, and what the Swift client must do.

## Contents

1. [Summary of choices](#1-summary-of-choices)
2. [What the Dart client exposes](#2-what-the-dart-client-exposes)
3. [Decisions](#3-decisions)
4. [The Swift interface](#4-the-swift-interface)
5. [Generated code and the runtime](#5-generated-code-and-the-runtime)
6. [Host application and client](#6-host-application-and-client)
7. [Usage](#7-usage)
8. [Open questions and risks](#8-open-questions-and-risks)
9. [Verification](#9-verification)

## 1. Summary of choices

| Question | Choice |
| --- | --- |
| Concurrency | `async`/`await` for every operation, `AsyncSequence` with a typed failure for everything the client emits, an internal actor for the bridge. Closures only where the client calls the app: the token, credential refresh, prerequisite handlers, the transaction body, reports. |
| Models | `struct`: `Sendable`, `Hashable`, `Identifiable`. |
| Isolation | Every public type is `Sendable` and usable from any task. Only `LiveQuery` is `@MainActor`. Swift 6 language mode. |
| SwiftUI | `LiveQuery<Element>`, an `@Observable` class fed by a watch. A view holds it in `@State` and reads `rows`. |
| Errors | Two types: `AxtonError` for local operations, `CallError` for Mutations, Queries and Fetches. Plus Swift's `CancellationError`. |
| Cancellation | Cancelling a task stops reads, waits and watches. A write that was submitted always reports its real outcome. |
| Minimum OS | iOS 18 and macOS 15. Swift tools 6.0. |
| Wire values | A runtime `JSONValue` and a small `RecordValue` protocol. Not `Codable`. `uuid` is `Foundation.UUID`. |
| Omitted or null | A nullable field that can be left out is a `FieldValue`: `.omitted` (the default), `.null` or `.value(x)`. |
| Modules | One package, `AxtonMobile` at `bindings/swift`, with the new product and module `Axton` ([§3.13](#313-package-and-modules)). Generated code is one file, `generated.swift`, compiled into the app. |

## 2. What the Dart client exposes

The package's public surface is the export list of [axton.dart](../../../packages/frontend/dart/lib/axton.dart). Paths below are under `packages/frontend/dart/lib/src/`. "Swift" names the declaration in [§4](#4-the-swift-interface); **not copied** marks a deliberate omission.

### Open, close, reset

| Dart | Defined at | Swift |
| --- | --- | --- |
| `Client.open(path, schema, stream, connection, prerequisites, …)` | [api/client.dart:131][client] | `Client.open(at:schema:stream:connection:prerequisites:onReport:)`. The path is a file `URL`; the schema is JSON text, not a parsed map, because Swift only passes it on to Rust. |
| `Client.open(libraryPath:)` | [api/client.dart:136][client] | **Not copied.** Swift links the core statically; there is no library to locate. |
| `Client.open(carrier:)` | [api/client.dart:137][client] | **Not copied** as public API. It is a test seam; AXTON-29 keeps an internal one. |
| `Client.open(diagnostics:)`, `AxtonDiagnostics`, `AxtonTraceRecord` | [api/client.dart:139][client], [api/diagnostics.dart:6][diagnostics] | **Not copied** in the first version. The trace needs two clock exports that `bindings/mobile` does not have (survey §1, gap 6), and no app needs it yet. |
| `Client.configureApplicationData(path)` | [api/client.dart:25][client] | `Client.configureApplicationData(at:)`. Optional on iOS; needed for an app group container. |
| `clientId` | [api/client.dart:30][client] | `Client.clientId` |
| `close()` | [api/client.dart:636][client] | `Client.close()` |
| `resetStore(discardPending:)` | [api/client.dart:180][client] | `Client.resetStore(discardPending:)` |

### Connection and credentials

| Dart | Defined at | Swift |
| --- | --- | --- |
| `SyncServer(url, token, headers)` and `StoreConnection` (adds `onError`, `refreshAuth`, `directTimeout`) | [bindings/live.dart:35][live], [:51][live] | One struct, `ConnectionConfiguration`. Dart has two types only because `connect` takes the extra options as named arguments. |
| `connect(server, onError:, refreshAuth:, directTimeout:)` | [api/client.dart:422][client] | `Client.connect(_:)` |
| `connection` | [api/client.dart:130][client] | `Client.connection` |
| `RuntimeConnection.pause/resume/wake/close` | [bindings/connection.dart:248-254][connection] | `Connection.pause/resume/wake/close` |
| `onError(Object)` receiving `AdmissionRefused`, `AxtonReport` or a `StateError` | [bindings/connection.dart:66][connection], [:41][connection], [:380][connection] | The `onReport` argument of `Client.open`, receiving the enum `ClientReport`. A closed set instead of `Object`. |
| `refreshAuth`; failing with `AuthenticationExpired` or an `HttpFailure` of status 401 or 403 means "refused", anything else "transient" | [bindings/connection.dart:369][connection], [:33][connection] | `ConnectionConfiguration.refreshCredentials`; throw `CredentialRefused` for "refused". |
| `PrerequisiteHandler(arguments, cancelled)`, `PrerequisiteRetry` | [bindings/connection.dart:111][connection], [:100][connection] | `PrerequisiteHandler`, `PrerequisiteRetry`. Task cancellation replaces the `cancelled` future. |
| `HttpFailure` (a `CallError.cause` carrying a status) | [bindings/live.dart:13][live] | `TransportFailure` |

### Local reads and watches

| Dart | Defined at | Swift |
| --- | --- | --- |
| `ReadPort`: `read`, `querySpec`, `related`, `referencing` | [api/port.dart:4][port] | Protocol `ModelReading`, with `querySpec` named `query`. |
| `Client.query(model, where:)` (filter only) | [api/client.dart:237][client] | **Not copied.** `querySpec` with only a filter is the same read; generated code never calls this one. |
| `readSql(sql, parameters:)` | [api/client.dart:243][client] | `Client.readSQL`, `Transaction.readSQL` |
| `watchDecoded(model, where:, decode:, copy:)` | [api/client.dart:499][client] | `Client.watch(_:where:decode:)`. No `copy`: Dart copies each delivery so that a listener cannot mutate the client's cache; Swift values are copied by assignment. |
| `watch(model, where:)` (untyped rows) | [api/client.dart:488][client] | **Not copied** separately; pass `{ $0 }` as `decode`. |
| `watchSql(sql, parameters:)` | [api/client.dart:524][client] | `Client.watchSQL` |
| Generated `EntryModel.get/query`, relation accessors, `EntryLiveModel.watch/syncState` | [generated.dart:472-480][generated] | Runtime generics `ModelReads`, `ModelReader<M>`, `LiveModel<M>`. Generated Swift only adds relation accessors. |

### Server reads

| Dart | Defined at | Swift |
| --- | --- | --- |
| `invokeQuery(name, version, args, decode, store:)` | [api/client.dart:284][client] | `Client.invokeQuery` |
| `fetchModel(model, version, identity, decode, store:)` | [api/client.dart:307][client] | `Client.fetchModel`, reached as `client.models.entry.fetch(identity)`. Dart and TypeScript spell it `client.fetch.entry(identity)`. |
| `bootstrap()` | [api/client.dart:174][client] | `Client.bootstrap()` |
| `SubscriptionInitialization`, `SubscriptionConnection`, `BootstrapStatus`, `BootstrapPhase`, `BootstrapError` | [api/subscriptions.dart:17-66][subscriptions] | `StreamStatus`, delivered by `Client.watchStatus()`. Dart exports these types but no way to obtain them: the `Subscription` handle that carries them ([:234][subscriptions]) is not exported. Swift exposes the status because an app needs it to show "offline" or "syncing". This is the one addition to the Dart surface. |

### Mutations, Calls, transactions

| Dart | Defined at | Swift |
| --- | --- | --- |
| `SubmitMutationPort.submitMutation(name, version, args, decode)` | [api/port.dart:30][port], [api/client.dart:188][client], [:760][client] | Protocol `MutationSubmitting`, on `Client` and `Transaction` |
| `Call<T>`: `status`, `wait()` returning `CallOutcome` (`CallSuccess` or `CallFailure`) | [api/actions.dart:30][actions], [:16][actions] | `Call<Output>`: `status`, and `value`, which returns the output or throws `CallError`. The outcome sum type is **not copied**: Dart's `wait()` returns some failures and throws others, and Swift's `throws` covers both. |
| `CallError(code, execution, cause)`, `CallStatus` | [api/actions.dart:6][actions], [:3][actions] | `CallError`, `CallStatus` |
| `ActionTransportException` | [bindings/connection.dart:23][connection] | **Not copied.** Dart converts it to `CallError` before the app sees it. |
| `actionCompletions` (every completion as an untyped `{callId, outcome}` map) | [api/client.dart:43][client] | **Not copied** in the first version. Generated code does not use it and the website does not document it. A refusal that arrives after a restart reaches the app through `rejections.watch()`. `Call.id` is exposed so this can be added later without a new concept. |
| `transaction(body)` | [api/client.dart:195][client] | `Client.transaction(_:)` |
| `Transaction`: the four reads, `query`, `readSql`, `submitMutation`, `savepoint(body)` | [api/client.dart:673][client], [:856][client] | `Transaction`, without the filter-only `query`. |

### Status and unsent work

| Dart | Defined at | Swift |
| --- | --- | --- |
| `syncState()` returning an untyped map | [api/client.dart:464][client] | `Client.syncState()` returning `ClientSyncState`, with the whole map kept in `raw`. |
| `recordSyncState(model, identity)`, `SyncState`, `PendingMutation` | [api/client.dart:453][client], [api/sync_state.dart:40][syncstate] | `Client.recordSyncState`, `RecordSyncState`; reached as `client.models.entry.syncState(identity)`. |
| `pendingTasks()` returning untyped maps, `setReadiness(key, state)` | [api/client.dart:467-471][client] | `Client.pendingTasks()` returning `[PrerequisiteTask]`, `Client.setReadiness(_:_:)` |
| `rejections.watch/get/dismiss` | [api/unsent.dart:122][unsent] | `Rejections` |
| `failures.watch/retry/drop` | [api/unsent.dart:149][unsent] | `Failures` |
| `outbound.watchPending()` | [api/unsent.dart:178][unsent] | `Outbound.watchPendingCount()` |
| `tx.rejections.dismiss`, `tx.failures.retry/drop` | [api/unsent.dart:190-212][unsent] | `TransactionRejections`, `TransactionFailures` |
| `RefusedAct`, `FailedAct`, `FailedTask`, `SubmittedAct`, `ActOperation` | [api/unsent.dart:14-119][unsent] | `RefusedMutation`, `FailedMutation`, `FailedMutation.Task`, `SubmittedMutation`, `SubmittedMutation.Operation`. "Act" is an internal word; the documentation says Mutation. |
| `dismissRejection(ordinal)` | [api/client.dart:478][client] | **Not copied.** It sends the same command as `rejections.dismiss`. |
| `drop(ordinal)` (drops and keeps a `dropped` refusal) | [api/client.dart:474][client] | **Not copied.** `failures.drop` is its replacement; the website calls this one "the earlier" form. |

### Errors and values

| Dart | Defined at | Swift |
| --- | --- | --- |
| `StateError` with a message that is really a code (`client_closed`, `transaction_active`, `transaction_closed`, `store_in_use`), and `TaskFailure` with `details.code` | [bindings/bridge.dart:415][bridge] | `AxtonError` with a `code`. |
| `ClientClosedException`, `SubscriptionClosedException`, `BootstrapFailedException`, `BootstrapSupersededException` | [api/subscriptions.dart:145-183][subscriptions] | **Not copied** as types: they are `AxtonError` codes. One type, one `catch`. |
| `AxtonDateTime.toAxtonPrecision()` | [api/date_time.dart:3][datetime] | `Date.axtonPrecision` |
| `Present<T>` (generated) | [generated.dart:6][generated] | `FieldValue<T>`, a runtime type; see [§3.9](#39-omitted-and-null). |
| Backend handler interfaces (`MutationHandlers<Ctx>` and similar, generated) | [generated.dart:713-730][generated] | **Not copied.** Swift is a client-only target. |

[client]: ../../../packages/frontend/dart/lib/src/api/client.dart
[unsent]: ../../../packages/frontend/dart/lib/src/api/unsent.dart
[actions]: ../../../packages/frontend/dart/lib/src/api/actions.dart
[port]: ../../../packages/frontend/dart/lib/src/api/port.dart
[syncstate]: ../../../packages/frontend/dart/lib/src/api/sync_state.dart
[subscriptions]: ../../../packages/frontend/dart/lib/src/api/subscriptions.dart
[datetime]: ../../../packages/frontend/dart/lib/src/api/date_time.dart
[diagnostics]: ../../../packages/frontend/dart/lib/src/api/diagnostics.dart
[connection]: ../../../packages/frontend/dart/lib/src/bindings/connection.dart
[live]: ../../../packages/frontend/dart/lib/src/bindings/live.dart
[bridge]: ../../../packages/frontend/dart/lib/src/bindings/bridge.dart
[generated]: ../../../integration/generated-api/generated.dart

## 3. Decisions

### 3.1 Structured concurrency, not callbacks

Every operation is an `async` function. Everything the client emits over time (watch results, stream status, unsent work) is an `AsyncSequence`. The bridge to Rust, which owns request ids, waiters and the drain loop, is an internal actor; Rust's wake callback only schedules a drain on it.

The reason is the shape of the work. Rust answers every request later with an event, which is what a suspended `async` call models directly. A watch has a clear end (the view goes away), and task cancellation already expresses that; a callback API would need its own "stop" token, as TypeScript's does. Swift 6 also checks `Sendable` across these boundaries, which a callback API would push onto the app.

Closures remain in the five places where the client must call the app: the token, credential refresh, a prerequisite handler, the transaction body and reports. The first four are `async` closures because the client waits for their result. Reports are a plain closure and not a sequence so that none can be missed. It is an argument of `open` and not of the connection, because a client without a connection has reports too (a row that does not decode), and an admission refusal arrives once.

### 3.2 `Client` is a `final class`, not a public `actor`

`Client` is `Sendable` and its methods are `async`, so it behaves like an actor to callers. It is a class so that it can also have synchronous members: `clientId`, `connection`, and the functions that return a `Watch` without awaiting. Its state lives in the internal bridge actor; what a synchronous member reads is kept in a `Mutex`.

### 3.3 Models are structs

A generated Model is a `struct` with stored properties, conforming to `Sendable`, `Hashable` and `Identifiable`.

- A row the client delivers is a snapshot. Rust recomputes a watch result after each commit and the client replaces the array. Nothing would keep a mutable object in step with the database, and the Dart and TypeScript clients have no identity map either.
- Structs cross from the bridge actor to the main actor without copying code or locks.
- SwiftUI's `List` and `ForEach` diff by `id`, so replacing the array still animates inserts and removals.
- Editing a property of a model changes nothing in the database. With a struct that is plain: the app sends a Mutation. With a class it would look like it should work.

Properties are `var` so that an app can build a changed copy for a create or for its own view state.

### 3.4 `Sendable` and isolation

Every public type is `Sendable`. Only `LiveQuery` has an isolation: `@MainActor`, because views read it. Rows are decoded on the bridge actor, off the main actor; `LiveQuery` only assigns the finished array.

Closures the app passes are `@Sendable`. The client calls them from its own tasks, never on the main actor. An app that needs the main actor hops inside the closure.

The package builds in Swift 6 language mode, so these rules are compiler errors and not warnings.

### 3.5 SwiftUI observes a `LiveQuery`

`LiveQuery<Element>` is an `@Observable`, `@MainActor` class with two read-only properties, `rows` and `phase`. A view stores one in `@State`. It starts its watch the first time `rows` or `phase` is read and stops when it is released. The lazy start matters: SwiftUI evaluates a `@State` initial value every time the parent re-creates the view struct and discards all but the first, so creating a `LiveQuery` must cost nothing.

A `LiveQuery` belongs to one query. When the query's arguments change (another day), give the view a new identity with `.id(day)` so that SwiftUI creates a new `LiveQuery`.

Alternatives considered:

- **`ObservableObject` and `@Published`.** Works below iOS 17, but invalidates every reader on any change and needs Combine. With iOS 18 as the minimum there is no reason to prefer it.
- **`.task { for try await rows in watch { … } }` in each view.** Always available, since `Watch` is public, and right for code outside views. As the only way it makes every view repeat the same state and error handling.
- **A property wrapper like SwiftData's `@Query`.** Shorter at the call site, but it needs the client in the SwiftUI environment and a way to name a generated model facade from a wrapper argument. It can be built later on top of `LiveQuery` without changing this interface.
- **`@Observable` model objects** (each row observable on its own). Needs the identity map rejected in §3.3.

### 3.6 Errors

- `AxtonError` is thrown by local operations: open, reads, watches, transactions, Bootstrap, controls. It has a `code`, a `message` and the runtime's `details`. `code` is an open set (a `RawRepresentable` struct with static constants), because Rust defines the codes and adds to them. The client sets `code` from `details.code` when the runtime gave one. Otherwise, if the runtime's message is exactly `client_closed`, `transaction_active` or `transaction_closed`, that is the code (the Dart client matches these messages too). A message that contains `store_in_use` gets `.storeInUse`: the core puts that word in the message and sends no code. Anything else is `.unclassified`.
- `CallError` is thrown by Mutations, Queries and Fetches, and by `Call.value`. It has the backend's or the runtime's `code`, an `execution` (`rejected`: it did not run; `unknown`: it may have), and a `cause`. The codes are those of the website's [client API](../../../website/docs/frontend/client-api.md) page.
- `CancellationError` is thrown when the awaiting task is cancelled (§3.7).

Functions are declared with untyped `throws`. Typed throws would be wrong here: most functions can throw `CancellationError` as well as their own error type.

A call on a closed client throws `AxtonError` with code `.clientClosed`, except `Call.value`, which throws `CallError` with code `client.closed`, as Dart does.

### 3.7 Cancellation

No bridge command withdraws a task that was submitted to Rust (`Command` in [client_bridge/mod.rs](../../../crates/protocols/src/client_bridge/mod.rs) has none). So cancellation only decides whether the Swift caller keeps waiting.

| Operation | When the awaiting task is cancelled |
| --- | --- |
| Local reads, status, `pendingTasks` | Throws `CancellationError`. The read still runs in Rust; its answer is dropped. |
| Writes: `submitMutation`, `resetStore`, `setReadiness`, `dismiss`, `retry`, `drop`, connection controls | Checked before submission only. Once submitted the call returns the real outcome, so the caller always knows whether the write happened. |
| `transaction` | The body's task is cancelled with the caller. If the body then throws, the transaction rolls back and the error is rethrown. If the body returns, the commit proceeds and the result is returned. |
| Query, Fetch | Throws `CancellationError`. The request continues in Rust until it answers or times out; with `store: true` its result may still be stored. |
| `Call.value` | Stops waiting. The Mutation stays queued and is sent. |
| Iterating a `Watch` | Iteration ends and the observer is removed in Rust. |
| `bootstrap()` | Stops waiting. Bootstrap continues. |
| `open` | Not interrupted. If the task was cancelled, the opened client is closed and `CancellationError` is thrown. |

In the other direction, the client cancels the task in which it runs an app closure (token, refresh, prerequisite handler) when Rust cancels the effect or the client closes. A result that arrives after that is ignored.

### 3.8 Wire values are `JSONValue`, not `Codable`

Everything crosses the C boundary as JSON text. The client parses each drained batch once into `JSONValue`, an enum that is `Sendable` and `Hashable`. Generated types convert to and from it through the `RecordValue` protocol and the helper `record.value("field")`.

`Codable` was rejected for three reasons. A watch delivers splices inside an event envelope, so rows must be decoded from an already-parsed tree, and `JSONDecoder` only reads bytes; that means parsing twice or writing a custom `Decoder`. Update types must tell an omitted field from a null one, which synthesized `Codable` cannot. And dates need one fixed format that the runtime should own. The chosen shape is also what the Dart and TypeScript emitters already produce (`toRecord`, `fromRecord`), so the Swift emitter follows the same structure.

`[String: Any]` was rejected because it is not `Sendable`.

Scalar mapping:

| Schema type | Swift | Note |
| --- | --- | --- |
| `string` | `String` | |
| `uuid` | `UUID` | Encoded in lowercase, the form the core stores ([schema.rs](../../../crates/core/src/schema.rs), `ScalarType::Uuid`). Raw SQL compares text, so pass `id.jsonValue` as a parameter, not `uuidString`. |
| `int` | `Int` | The wire allows safe integers only (53 bits). |
| `float` | `Double` | |
| `boolean` | `Bool` | |
| `dateTime` | `Date` | Encoded as UTC ISO 8601 with exactly three fractional digits. A `Date` holds sub-millisecond time, so a value read back equals `written.axtonPrecision`, not `written`. |
| list | `[T]` | |
| enum | `enum E: String` | A raw value the app's enum does not know fails decoding with `.invalidRecord`. |

### 3.9 Omitted and null

Updates and filters must tell "leave this field alone" from "it is null". So must a create whose field has a schema default. Dart wraps values in `Present<T>`.

| Field | Swift type | Call site |
| --- | --- | --- |
| Non-nullable, can be left out | `T?` | `nil` means left out |
| Nullable, can be left out | `FieldValue<T>` | left out (the default), `.null`, `.value("new")`, `.of(optional)` |
| Nullable, must be written (a create without a default) | `T?` | `nil` means null |

A double optional (`String??`) was rejected. Swift promotes a `String?` variable to `String??` silently, so `text: draft` with a `nil` draft would have cleared the field, or filtered for null, with nothing at the call site to show it. With `FieldValue` that line does not compile. `.of(draft)` says that the optional is written as it is.

### 3.10 Transaction ownership uses task-local values

Rust runs the transaction body as a callback while it holds the local write queue. Two rules follow, and Dart enforces both with Zones:

1. Inside the body, an ordinary call on **that** `Client` would wait behind the transaction that is waiting for the body. It must fail at once with `transaction_active`.
2. A command sent through the `Transaction` carries the savepoint scope it was issued from.

The client keeps the token of its open transaction, and binds, while the body runs, a task-local map from client to token. A call is refused only when the task-local token of **this** client equals this client's open token ([client.dart:108-110][client]). Testing only whether a task-local is set would be wrong twice: it would refuse calls on another client, and it would keep refusing a `Task { }` started in the body after the transaction ended.

- Each savepoint binds another task-local value for rule 2.
- A command on a `Transaction` issued inside another transaction's body fails that other transaction ("foreign transaction scope", as in Dart).
- `Call.value` waits for sync, which cannot progress behind the transaction. Inside a body of its own client it throws: `transaction_uncommitted` for a provisional Call, `AxtonError.transactionActive` for a committed one that has not settled ([actions.dart:81-100][actions]).
- A `Watch` is checked when `next()` is called, not when the `Watch` is created.

Child tasks (`async let`, task groups) and `Task { }` inherit task-locals, so they are covered. `Task.detached` does not inherit them: a detached task that calls the client inside the body waits for the commit, and if the body awaits that task, both wait forever. This is the same limit React Native documents, in a narrower form.

A command on a `Transaction` from another transaction's body fails the transaction whose handle was used, as Dart's `_foreignRefusal` does (AXTON-29 part 2 follows Dart here). A `Connection` control inside the body throws `.transactionActive` too; `Connection.close()` there sends `stop` without waiting for it. Inside a cancelled body a new command is refused with `CancellationError` before it is sent (§3.7), but a savepoint's `release` or `rollbackSavepoint` is still sent, so that a body that returns commits.

Because Swift has no un-awaited futures, Dart's "unawaited transaction operation" error mostly disappears. What remains: a `Transaction` command still in flight when the body returns (from a `Task { }` the body did not await) fails the transaction, and a command after the body returned throws `.transactionClosed`. Two savepoints open at the same time on one transaction fail it, as in Dart.

### 3.11 Minimum OS version

iOS 18 and macOS 15. The only consumer, the Most Days app, targets iOS 26, so nothing is gained by supporting older systems, and iOS 18 gives `Mutex` (the `Synchronization` module), `AsyncIteratorProtocol.next(isolation:)` and `AsyncSequence` with a `Failure` type. macOS is a platform so that tests run on the host without a simulator (survey §4). No watchOS, tvOS or visionOS: nothing builds the core for them.

### 3.12 Names

Concept names follow the [writing conventions](../../writing/guides.md): Model, Mutation, Query, Store, Stream, Bootstrap. The generated entry type stays `GeneratedClient`, and generated type names are those of the Dart emitter (`ItemIdentity`, `ItemFilter`, `ItemOrder`, `ItemUpdate`, `ItemCreate`). This is deliberate and not transliteration: the compiler already rejects schemas whose names collide with these derived names, so the check carries over unchanged, and the three languages can share documentation.

### 3.13 Package and modules

AXTON-27 ([#292](https://github.com/zanminwang/axton/pull/292)) added the package `AxtonMobile` at [bindings/swift](../../../bindings/swift/README.md), whose one product and module, `AxtonMobile`, is the C interface. This layer goes into **the same package**: AXTON-29 adds the product and target `Axton` (`Sources/Axton`), which depends on the target `AxtonMobile`. An application adds that one package as `.package(name: "AxtonMobile", path: …)` and depends on `.product(name: "Axton", package: "AxtonMobile")`; it does not import `AxtonMobile`. Without `name:` a path dependency's identity is its directory name (`swift`), which breaks under any other path ([README](../../../bindings/swift/README.md#use-from-an-application)). The package name stays `AxtonMobile`, so the [publishing plan](../../engineering/2026-12-12-swift-package-notes.md#3-how-to-publish) is unchanged.

The manifest today says tools 5.9, iOS 15 and macOS 12. AXTON-29 raises it, when it adds the target, to `swift-tools-version: 6.0` and `platforms: [.iOS(.v18), .macOS(.v15)]`, which also builds the package in Swift 6 language mode. The package README and notes that state the old minimums change with it ([§8](#8-open-questions-and-risks)).

## 4. The Swift interface

Module `Axton`. Bodies are omitted; AXTON-29 writes them. An `init` that the app never calls is omitted too.

### 4.1 Values

```swift
import Foundation

/// One JSON value as it crosses the Rust boundary. The runtime's parser keeps
/// booleans, integers and other numbers apart: `true` is never `.int(1)`.
/// (`JSONSerialization` returns `NSNumber` for all three.)
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

/// One record, identity, filter or argument object in wire form.
public typealias Record = [String: JSONValue]

/// A type with a wire form. The runtime conforms `String`, `Int`, `Double`,
/// `Bool`, `UUID`, `Date`, `JSONValue`, `Record`, `Optional` and `Array`; generated enums and
/// record types conform through the two extensions below.
public protocol RecordValue: Sendable {
    /// Throws `AxtonError` with code `.invalidRecord`.
    init(jsonValue: JSONValue) throws
    var jsonValue: JSONValue { get }
}

/// A type whose wire form is a JSON object: Models, identities, inputs, outputs.
public protocol RecordCodable: RecordValue {
    /// Throws `AxtonError` with code `.invalidRecord`.
    init(record: Record) throws
    var record: Record { get }
}

extension RecordCodable {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}

/// Generated enums: `enum Status: String, RecordValue { case active, archived }`.
extension RecordValue where Self: RawRepresentable, RawValue == String {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}

extension JSONValue: RecordValue {
    public init(jsonValue: JSONValue)
    public var jsonValue: JSONValue { get }
}
extension String: RecordValue {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}
extension Int: RecordValue {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}
/// Decodes `.int` as well: a whole `Float` may arrive without a fraction.
extension Double: RecordValue {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}
extension Bool: RecordValue {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}
/// Encodes as lowercase text, the form the core stores; decodes either case.
extension UUID: RecordValue {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}
/// Encodes as UTC ISO 8601 text with exactly three fractional digits.
extension Date: RecordValue {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}
extension Optional: RecordValue where Wrapped: RecordValue {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}
extension Array: RecordValue where Element: RecordValue {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}

extension Dictionary: RecordValue where Key == String, Value == JSONValue {
    public init(jsonValue: JSONValue) throws
    public var jsonValue: JSONValue { get }
}

extension Dictionary where Key == String, Value == JSONValue {
    /// The decoded value of `field`. An absent field decodes like `null`.
    public func value<T: RecordValue>(_ field: String, as type: T.Type = T.self) throws -> T
}

extension Date {
    /// This instant as AXTON stores it: the sub-millisecond part dropped.
    public var axtonPrecision: Date { get }
}

/// A nullable field that may also be left out: in an update, a filter, or a
/// create whose field has a schema default.
public enum FieldValue<Wrapped: RecordValue & Hashable>: Sendable, Hashable {
    /// Not supplied.
    case omitted
    /// An explicit null.
    case null
    case value(Wrapped)

    /// Write an optional as it is: `.null` for `nil`, `.value` otherwise.
    public static func of(_ optional: Wrapped?) -> Self

    /// `nil` when omitted, so assigning it to a `Record` key leaves the key out.
    public var wireValue: JSONValue? { get }
}
```

### 4.2 Errors

```swift
/// A failed local operation: open, a read, a watch, a transaction, Bootstrap, a control.
public struct AxtonError: Error, Sendable, Hashable, CustomStringConvertible {
    /// An open set: Rust defines most codes.
    public struct Code: RawRepresentable, Sendable, Hashable, ExpressibleByStringLiteral {
        public let rawValue: String
        public init(rawValue: String)
        public init(stringLiteral value: String)

        public static let clientClosed: Code = "client_closed"
        public static let storeInUse: Code = "store_in_use"
        public static let transactionActive: Code = "transaction_active"
        public static let transactionClosed: Code = "transaction_closed"
        public static let subscriptionClosed: Code = "subscription.closed"
        public static let bootstrapSuperseded: Code = "bootstrap.superseded"
        /// Swift-side: a value did not have the shape its type decodes.
        public static let invalidRecord: Code = "invalid_record"
        /// Swift-side: an argument the wire cannot express, or a reserved header.
        public static let invalidArgument: Code = "invalid_argument"
        /// The runtime gave a message but no code.
        public static let unclassified: Code = "unclassified"
    }

    public let code: Code
    public let message: String
    /// The runtime's `taskCompleted` failure object, when there was one.
    public let details: Record

    public init(_ code: Code, message: String = "", details: Record = [:])
    public var description: String { get }
}

/// A failed Mutation, Query or Fetch, or an inability to observe its result.
public struct CallError: Error, Sendable, CustomStringConvertible {
    public enum Execution: String, Sendable {
        /// The backend or the client refused it: it did not run.
        case rejected
        /// It may or may not have run on the backend.
        case unknown
    }

    /// The backend's code, or one of the runtime's (`action.*`, `fetch.*`,
    /// `transaction_uncommitted`, `transaction_rolled_back`, `client.closed`, `dropped`).
    public let code: String
    public let execution: Execution
    public let cause: (any Error)?

    public init(_ code: String, execution: Execution = .unknown, cause: (any Error)? = nil)
    public var description: String { get }
}

/// The transport failure behind a `CallError`, with the HTTP status when there was one.
public struct TransportFailure: Error, Sendable, Hashable {
    public let message: String
    public let status: Int?
}

/// Thrown by a prerequisite handler to say its failure is transient.
public struct PrerequisiteRetry: Error, Sendable {
    public let message: String
    public init(_ message: String = "prerequisite retry")
}
```

### 4.3 Client

```swift
import Foundation

/// The compiled schema, embedded in generated code as JSON text.
public struct Schema: Sendable {
    public init(json: String)
}

/// Marks the runtime interface generated code was written against. A runtime
/// that breaks the interface removes `V1`, so stale generated code stops compiling.
public enum GeneratedContract {
    public enum V1 {}
}

/// Host work for one prerequisite task, such as an upload, with the task's
/// schema-declared arguments. The task is cancelled when the client closes or
/// the runtime no longer wants the run. Throw `PrerequisiteRetry` for a
/// transient failure; any other error fails the task with its description.
public typealias PrerequisiteHandler = @Sendable (_ arguments: Record) async throws -> Void

/// One open Store. Every method is safe to call from any task or actor.
public final class Client: Sendable {
    /// Set the directory for Store ownership locks before opening any Store.
    /// Needed only for an app group container; the default is
    /// `Library/Application Support/AXTON` in the app's sandbox.
    public static func configureApplicationData(at directory: URL) throws

    /// Open the Store at `file`, creating it if absent. Works offline. With a
    /// `connection`, connects before returning; if that fails the client is closed.
    /// `onReport` receives background failures: once per report, in order, off
    /// the main actor, for the client's whole life. `stream` is compared exactly;
    /// one that spells a UUID in uppercase is refused with `.invalidArgument`
    /// (the core refuses it for every client; a longer hex token that merely
    /// contains such a run is not a UUID).
    public static func open(
        at file: URL,
        schema: Schema,
        stream: String,
        connection: ConnectionConfiguration? = nil,
        prerequisites: [String: PrerequisiteHandler] = [:],
        onReport: (@Sendable (ClientReport) -> Void)? = nil
    ) async throws -> Client

    /// This Store's durable client identity.
    public let clientId: String

    /// Stop the connection, end every watch and release the database. Idempotent.
    /// Never waits behind a running transaction body. Always call it: releasing
    /// the last reference is only a safety net.
    public func close() async

    /// Replace the Store's content and delivery incarnation. Refused with
    /// pending work unless `discardPending` is true.
    public func resetStore(discardPending: Bool = false) async throws

    // Connection

    /// Start syncing with `configuration`. Only one connection may be active.
    @discardableResult
    public func connect(_ configuration: ConnectionConfiguration) async throws -> Connection

    /// The active connection, if any.
    public var connection: Connection? { get }

    /// Wait until the bound Stream's Bootstrap has completed. Returns at once,
    /// offline too, when it already has. Waits while offline or while the
    /// connection retries; throws the refusal's code (`.storeBinding`,
    /// `.streamForbidden`, `.protocolUnsupported`, an admission body's `code`,
    /// `.connectionRefused`) when a server refusal - on any request, a Query or
    /// Fetch included - stopped the connection, at once until `connect`, even
    /// when the Bootstrap completed earlier: the status then shows `.failed`
    /// with that code, the rows stay, and `connect` shows `.complete` again.
    public func bootstrap() async throws

    /// The bound Stream's connection and Bootstrap status.
    public func watchStatus() -> Watch<StreamStatus>

    // Writes

    /// Run `body` in one local transaction. Returns its result after the commit
    /// is confirmed; an error thrown by `body`, or a failed operation in it,
    /// rolls the transaction back and is rethrown.
    public func transaction<T: Sendable>(
        _ body: @escaping @Sendable (Transaction) async throws -> T
    ) async throws -> T

    /// A named Query: one fresh backend request. Throws `CallError`.
    public func invokeQuery<Output: Sendable>(
        _ name: String,
        version: Int,
        arguments: Record,
        store: Bool = true,
        decode: @escaping @Sendable (JSONValue) throws -> Output
    ) async throws -> Output

    /// One Model through its Loader, or `nil`. Throws `CallError`.
    public func fetchModel<Output: Sendable>(
        _ model: String,
        version: Int,
        identity: Record,
        store: Bool = true,
        decode: @escaping @Sendable (Record) throws -> Output
    ) async throws -> Output?

    // Watches

    /// The rows of `model` matching the equality `filter`, kept current.
    public func watch<Row: Sendable>(
        _ model: String,
        where filter: Record = [:],
        decode: @escaping @Sendable (Record) throws -> Row
    ) -> Watch<[Row]>

    // Escape hatches

    /// One read-only `SELECT` over Model tables.
    public func readSQL(_ sql: String, parameters: [JSONValue] = []) async throws -> [Record]

    /// `readSQL`, kept current: re-run after a commit that writes a table it reads.
    public func watchSQL(_ sql: String, parameters: [JSONValue] = []) -> Watch<[Record]>

    // Status and unsent work

    /// The client's sync state. A local snapshot, not a network probe.
    public func syncState() async throws -> ClientSyncState

    public func recordSyncState(_ model: String, identity: Record) async throws -> RecordSyncState

    /// The unresolved prerequisite tasks.
    public func pendingTasks() async throws -> [PrerequisiteTask]

    /// Settle a prerequisite task by its opaque key. `.pending` runs its handler again at once.
    public func setReadiness(_ key: String, _ state: PrerequisiteTask.State) async throws

    /// The refusals kept until dismissed.
    public var rejections: Rejections { get }
    /// The queued Mutations blocked on a failed prerequisite task.
    public var failures: Failures { get }
    /// The queue of unsettled Mutations.
    public var outbound: Outbound { get }
}

extension Client: ModelReading {
    public func read(_ model: String, identity: Record) async throws -> Record?
    public func query(_ model: String, _ query: Record) async throws -> [Record]
    public func related(_ model: String, identity: Record, relation: String) async throws -> Record?
    public func referencing(_ model: String, identity: Record, source: String, relation: String) async throws -> [Record]
}

extension Client: MutationSubmitting {
    /// Commits the Mutation's optimism and its queue entry locally, then returns.
    public func submitMutation<Output: Sendable>(
        _ name: String,
        version: Int,
        arguments: Record,
        decode: @escaping @Sendable (JSONValue) throws -> Output
    ) async throws -> Call<Output>
}
```

Behavior that the signatures do not show:

- **`open`** fails with `AxtonError`: `.storeInUse` while another client owns the file, `.unclassified` with the runtime's message for an invalid schema, an unsupported file or unwritable storage. A prerequisite name the schema does not declare fails `open`. When `axton_mobile_runtime_open` returns 0 it throws at once with `error_out`: there is no runtime to wait for.
- **`close`** sends Rust's priority `close` before anything else, so it never waits behind a transaction body. After it, every pending call fails with `.clientClosed`, every `Watch` ends without an error, every `Call.value` throws `client.closed`, and running app closures are cancelled.
- **`connect`** throws `.invalidArgument` for a reserved header or a non-positive `directTimeout`, and the runtime's error when a connection is already active.
- **`bootstrap`** throws `AxtonError`: `.bootstrapSuperseded` when a later run replaced the one this call waited for, `.subscriptionClosed` when `resetStore` closed the registration while it waited, `.clientClosed`, or the stored failure's own code.
- **Inside a transaction body** of this client, its methods throw `.transactionActive`, and so does `next()` on any of its watches. Query and Fetch throw `CallError` with code `transaction_active`.

### 4.4 Watches and `LiveQuery`

```swift
import Observation

/// A value the runtime keeps current: the committed value when iteration
/// starts, then each different value after a local commit.
///
/// Every iterator registers its own observer in Rust when first awaited and
/// removes it when the iterator is dropped or its task is cancelled. Each
/// element is a complete value, so a slow consumer skips to the newest one.
/// The sequence throws if the observer cannot start, and ends when the
/// client closes.
public struct Watch<Element: Sendable>: AsyncSequence, Sendable {
    public typealias Failure = any Error

    public struct AsyncIterator: AsyncIteratorProtocol {
        public mutating func next(
            isolation actor: isolated (any Actor)? = #isolation
        ) async throws(any Error) -> Element?
    }

    public func makeAsyncIterator() -> AsyncIterator
}

/// The state of a `LiveQuery`.
public enum LiveQueryPhase: Sendable {
    /// No result has arrived yet.
    case loading
    case live
    /// The watch could not start or ended with an error; `rows` keeps its last value.
    case failed(any Error)
    /// The client closed.
    case ended
}

/// A watch a SwiftUI view can read. It starts its watch the first time `rows`
/// or `phase` is read and stops it when the object is released.
@MainActor
@Observable
public final class LiveQuery<Element: Sendable> {
    public private(set) var rows: [Element]
    public private(set) var phase: LiveQueryPhase

    public init(_ watch: Watch<[Element]>)

    /// Start the watch again after `.failed`.
    public func restart()
}
```

- The first element is the committed result at the time the observer starts. Rust suppresses identical results.
- `Client.watch` asks Rust for incremental delivery (`"delivery": "splice-v1"`). The client keeps a private array per iterator that holds each row's record and its decoded value, applies every splice to it, and decodes only inserted rows. If a splice does not fit (wrong base version, index out of range), the client asks once for a full snapshot (`watchSnapshot`) and yields nothing until it arrives. The app does not see this.
- A row that fails to decode does not end the watch. The client reports `.invalidRow` once for that row, yields nothing while the array contains it, and resumes with the first change after which every row decodes, so the last good rows stay on screen. If the first result has such a row, nothing is yielded yet. Dart also keeps its cache and asks for one full snapshot, but then ignores patches until a snapshot decodes ([client.dart:571-592][client]); decoding from its own cache spares Swift that stall.
- A later re-run that fails in Rust is reported as `.failure`, and the watch stays.
- `resetStore` does not end Model, SQL or unsent-work watches.
- `LiveQuery` keeps `rows` when its watch fails, sets `phase` to `.failed`, and starts again on `restart()`.

Implemented in AXTON-29 part 2, where this section was silent:

- A `Watch` iterated for the first time after `close()`, or whose registration `close()` interrupts, ends without an error, as every running watch does; it does not throw `.clientClosed`.
- An unsent-work snapshot that does not decode ends that watch with `.invalidRecord`; only Model watches recover through `watchSnapshot`.
- `LiveQuery` conforms to `Observable` through its own `ObservationRegistrar` instead of the `@Observable` macro, so that the `rows` and `phase` getters can start the watch; the public surface is the same. `restart()` does nothing unless `phase` is `.failed`.

### 4.5 Models

```swift
/// A generated Model type.
public protocol Model: RecordCodable, Hashable {
    associatedtype ModelIdentity: RecordCodable & Hashable
    associatedtype ModelFilter: RecordFilter
    associatedtype ModelOrder: RecordOrder

    /// The Model's name in the schema; also its local table name.
    static var modelName: String { get }
    /// The Model's read version in the schema.
    static var modelVersion: Int { get }
    var identity: ModelIdentity { get }
}

/// A generated equality filter. Its record holds only the supplied fields.
public protocol RecordFilter: Sendable {
    var record: Record { get }
}

/// A generated ordering term: `{"field": …, "direction": "ascending" | "descending"}`.
public protocol RecordOrder: Sendable {
    var record: Record { get }
}

/// Local reads, on a `Client` or inside a `Transaction`.
public protocol ModelReading: Sendable {
    func read(_ model: String, identity: Record) async throws -> Record?
    /// `query` is `{"filter": {…}, "orderBy": […], "limit": n}`; every key is optional.
    func query(_ model: String, _ query: Record) async throws -> [Record]
    func related(_ model: String, identity: Record, relation: String) async throws -> Record?
    func referencing(_ model: String, identity: Record, source: String, relation: String) async throws -> [Record]
}

/// Queues a named Mutation, on a `Client` or inside a `Transaction`.
public protocol MutationSubmitting: Sendable {
    func submitMutation<Output: Sendable>(
        _ name: String,
        version: Int,
        arguments: Record,
        decode: @escaping @Sendable (JSONValue) throws -> Output
    ) async throws -> Call<Output>
}

/// Typed local reads of one Model. `ModelReader` and `LiveModel` conform;
/// generated relation accessors extend this protocol.
public protocol ModelReads<M>: Sendable {
    associatedtype M: Model
    var port: any ModelReading { get }
}

extension ModelReads {
    /// The record, or `nil` when it is not in the local database. No network.
    public func get(_ identity: M.ModelIdentity) async throws -> M?

    /// Do not rely on the order of rows without `orderBy`.
    public func query(
        where filter: M.ModelFilter? = nil,
        orderBy: [M.ModelOrder] = [],
        limit: Int? = nil
    ) async throws -> [M]

    /// For generated relation accessors: the record `relation` of `identity` points at.
    public func related<Target: Model>(
        _ relation: String, of identity: M.ModelIdentity, as target: Target.Type = Target.self
    ) async throws -> Target?

    /// For generated relation accessors: the `Source` records whose `relation` points at `identity`.
    public func referencing<Source: Model>(
        _ identity: M.ModelIdentity, relation: String, from source: Source.Type = Source.self
    ) async throws -> [Source]
}

/// One Model inside a transaction: `tx.models.entry`.
public struct ModelReader<M: Model>: ModelReads {
    public let port: any ModelReading
    public init(_ port: any ModelReading)
}

/// One Model on a client: `client.models.entry`.
public struct LiveModel<M: Model>: ModelReads {
    public let client: Client
    public var port: any ModelReading { get }
    public init(_ client: Client)

    /// The matching records now, then after each commit that changes them.
    public func watch(where filter: M.ModelFilter? = nil) -> Watch<[M]>

    /// `watch(where:)` as an object a SwiftUI view reads.
    @MainActor
    public func live(where filter: M.ModelFilter? = nil) -> LiveQuery<M>

    /// This record's pending Mutations and retained rejections. Local only.
    public func syncState(_ identity: M.ModelIdentity) async throws -> RecordSyncState

    /// One record through the backend's Loader, or `nil`. One request per call;
    /// never answered from the local database. Throws `CallError`.
    public func fetch(_ identity: M.ModelIdentity, store: Bool = true) async throws -> M?
}
```

### 4.6 Calls

```swift
public enum CallStatus: Sendable, Hashable {
    case pending, succeeded, failed
}

/// A queued Mutation. The Mutation is durable and is sent whether or not
/// anything keeps or awaits this handle.
public final class Call<Output: Sendable>: Sendable {
    /// Stable across retries and reopen.
    public let id: String

    public var status: CallStatus { get }

    /// The backend's result once the outcome and its local settlement committed.
    ///
    /// Throws `CallError` when the backend refused the Mutation, when it was
    /// dropped, when its transaction has not committed (`transaction_uncommitted`)
    /// or rolled back (`transaction_rolled_back`), or when the client closed
    /// (`client.closed`). Inside a transaction body of its own client, waiting
    /// for a committed, unsettled Call throws `AxtonError.transactionActive`. Throws `CancellationError` when the waiting task is
    /// cancelled; that stops the wait, not the Mutation.
    public var value: Output {
        get async throws
    }
}
```

A `Call` returned by `Client.submitMutation` is committed: its optimism is in the local database and its queue entry is durable. A `Call` returned inside a transaction is provisional until the transaction commits; `value` throws `transaction_uncommitted` before that and `transaction_rolled_back` (execution `rejected`) if the transaction or its savepoint rolled back. `status` is `.failed` after a rollback.

The client holds a `Call` weakly until something awaits `value`. The first wait on a committed, unsettled Call holds it strongly and also asks Rust once (`callCompletion`), because the completion event may already have passed with nobody to receive it ([actions.dart:200-221][actions]).

### 4.7 Transactions

```swift
/// The handle a `Client.transaction` body receives. Valid until the body
/// returns; later use throws `AxtonError` with code `.transactionClosed`.
public final class Transaction: Sendable {
    /// Run `body` in a nested scope. An error thrown by `body`, or a failed
    /// operation in it, rolls back only this scope and is rethrown.
    public func savepoint<T: Sendable>(
        _ body: @Sendable () async throws -> T
    ) async throws -> T

    /// One read-only `SELECT` that sees this transaction's writes.
    public func readSQL(_ sql: String, parameters: [JSONValue] = []) async throws -> [Record]

    public var rejections: TransactionRejections { get }
    public var failures: TransactionFailures { get }
}

extension Transaction: ModelReading {
    public func read(_ model: String, identity: Record) async throws -> Record?
    public func query(_ model: String, _ query: Record) async throws -> [Record]
    public func related(_ model: String, identity: Record, relation: String) async throws -> Record?
    public func referencing(_ model: String, identity: Record, source: String, relation: String) async throws -> [Record]
}

extension Transaction: MutationSubmitting {
    /// Runs the Mutation's optimism in this transaction. The returned `Call`
    /// is provisional until the transaction commits.
    public func submitMutation<Output: Sendable>(
        _ name: String,
        version: Int,
        arguments: Record,
        decode: @escaping @Sendable (JSONValue) throws -> Output
    ) async throws -> Call<Output>
}

/// Resolutions that commit or roll back with the transaction.
public struct TransactionRejections: Sendable {
    public func dismiss(_ id: Int) async throws
}

public struct TransactionFailures: Sendable {
    public func retry(_ taskKeys: [String]) async throws
    public func drop(_ ordinal: Int) async throws
}
```

### 4.8 Connection

```swift
import Foundation

/// Where and how to sync. A value; reusable across clients.
public struct ConnectionConfiguration: Sendable {
    /// The backend's HTTP or HTTPS base URL.
    public var url: URL
    /// Called for every request and socket, so it can return a refreshed credential.
    public var token: @Sendable () async throws -> String
    /// Sent with every request and the WebSocket upgrade. Headers AXTON sets
    /// itself (`Authorization`, `Content-Type`, the WebSocket handshake) are refused.
    public var headers: [String: String]
    /// Called when the backend answers 401. Renew the credential `token`
    /// returns, then return. Throw `CredentialRefused` when the user must sign
    /// in again; any other error is treated as transient.
    public var refreshCredentials: (@Sendable () async throws -> Void)?
    /// The limit for one Query, Fetch or other direct request.
    public var directTimeout: Duration
    public init(
        url: URL,
        token: @escaping @Sendable () async throws -> String,
        headers: [String: String] = [:],
        refreshCredentials: (@Sendable () async throws -> Void)? = nil,
        directTimeout: Duration = .seconds(30)
    )
}

/// Thrown from `refreshCredentials` when the identity provider refused the refresh.
public struct CredentialRefused: Error, Sendable {
    /// 401 or 403.
    public let status: Int
    public init(status: Int = 401)
}

/// Something the client could not handle silently. Sync continues unless stated.
public enum ClientReport: Sendable {
    /// The server refused this client: the backend's `admit`, a 403
    /// (`store.binding`, `stream.forbidden`) or a 426 `protocol.unsupported`
    /// ("update required"), reported once. The connection has stopped and
    /// retries nothing; `bootstrap()` throws the refusal; connect again to try again.
    case admissionRefused(status: Int, body: JSONValue, message: String)
    /// A queued Mutation no longer replays over newer server state. It stays queued.
    case diverged(DivergedRecord)
    /// A watched row did not decode. The watch keeps its last good rows.
    case invalidRow(model: String, row: Record, error: any Error)
    /// A lane failure or protocol violation. The runtime retries with backoff.
    case failure(message: String)
}

public struct DivergedRecord: Sendable, Hashable {
    public let model: String
    public let identity: Record
    public let code: String?
    /// The queued Mutation whose replay failed.
    public let ordinal: Int?
    public let detail: JSONValue
}

/// The controls of one connection.
public final class Connection: Sendable {
    /// Stop background network work. Local reads and writes stay available.
    public func pause() async throws
    /// Resume after `pause` and schedule work.
    public func resume() async throws
    /// Ask the runtime to re-evaluate pending work now, without waiting for its backoff.
    public func wake() async throws
    /// Stop this connection for good. The client stays open. Idempotent.
    public func close() async
}

/// The bound Stream's status, as Rust publishes it.
public struct StreamStatus: Sendable, Hashable {
    public enum Connection: Sendable, Hashable {
        case offline, connecting, catchingUp, live, stopped
    }
    public enum Bootstrap: Sendable, Hashable {
        case notRequested, waitingForInitialization, loading, catchingUp, complete
        case failed(code: String, message: String)
    }

    /// Whether a durable starting boundary exists. Says nothing about the connection.
    public let initialized: Bool
    /// `.live` means delivery is normal, not that all history is loaded.
    public let connection: Connection
    public let bootstrap: Bootstrap
}
```

### 4.9 Status and unsent work

```swift
/// `Client.syncState()`.
public struct ClientSyncState: Sendable, Hashable {
    public let clientId: String
    /// The number of queued, unsettled Mutations.
    public let pending: Int
    /// The received position per Stream; `nil` before the first boundary.
    public let cursors: [String: Int?]
    public let rejections: [RefusedMutation]
    /// The runtime's whole status object, including diagnostic fields.
    public let raw: Record
}

/// One record's pending Mutations and retained rejections.
public struct RecordSyncState: Sendable, Hashable {
    public struct Pending: Sendable, Hashable {
        public enum Phase: Sendable, Hashable {
            /// Not frozen yet.
            case queued
            /// The request is retained for sending or retry.
            case frozen
        }
        public let ordinal: Int
        public let name: String
        public let phase: Phase
        public let prerequisites: [String: PrerequisiteTask.State]
        /// The edit could not be replayed over newer server state.
        public let diverged: Bool
    }
    public struct Rejection: Sendable, Hashable {
        public let ordinal: Int
        public let code: String
    }
    public let pending: [Pending]
    public let rejections: [Rejection]
}

public struct PrerequisiteTask: Sendable, Hashable {
    public enum State: String, Sendable, Hashable {
        case ready, pending, failed
    }
    /// Opaque; pass it back unchanged.
    public let key: String
    public let state: State
    /// The schema's prerequisite name and arguments; `nil` for an opaque key.
    public let name: String?
    public let arguments: Record?
    /// Set for a failed task: the reason the runtime keeps, from the
    /// handler's failure.
    public let error: String?
}

/// A Mutation as it was submitted.
public struct SubmittedMutation: Sendable, Hashable {
    public struct Operation: Sendable, Hashable {
        public enum Kind: String, Sendable, Hashable {
            case create, update, delete
        }
        public let model: String
        /// Arrives on the wire as `op`.
        public let kind: Kind
        public let identity: Record
        public let values: Record?
    }
    public let arguments: Record?
    public let operations: [Operation]
}

/// A Mutation the backend refused, kept until dismissed.
public struct RefusedMutation: Sendable, Hashable, Identifiable {
    public let id: Int
    public let name: String
    public let version: Int
    public let code: String
    public let mutation: SubmittedMutation
}

/// A queued Mutation blocked on at least one failed prerequisite task.
public struct FailedMutation: Sendable, Hashable, Identifiable {
    public struct Task: Sendable, Hashable {
        public let key: String
        public let name: String?
        public let arguments: Record?
        public let error: String
    }
    public let ordinal: Int
    public let name: String
    public let version: Int
    public let mutation: SubmittedMutation
    public let tasks: [Task]
    public var id: Int { ordinal }
}

/// `client.rejections`.
public struct Rejections: Sendable {
    /// Oldest first.
    public func watch() -> Watch<[RefusedMutation]>
    public func get(_ id: Int) async throws -> RefusedMutation?
    /// Remove a refusal. Nothing is retried.
    public func dismiss(_ id: Int) async throws
}

/// `client.failures`.
public struct Failures: Sendable {
    /// Oldest first.
    public func watch() -> Watch<[FailedMutation]>
    /// Make the tasks pending again for every Mutation waiting on them.
    public func retry(_ taskKeys: [String]) async throws
    /// Remove an unsent Mutation and its local changes. Its `Call` fails with code `dropped`.
    public func drop(_ ordinal: Int) async throws
}

/// `client.outbound`.
public struct Outbound: Sendable {
    /// The number of queued, unsettled Mutations.
    public func watchPendingCount() -> Watch<Int>
}
```

### 4.10 Bridge mapping and runtime rules

This is for AXTON-29. The message shapes are defined in Rust, in [client_bridge/mod.rs](../../../crates/protocols/src/client_bridge/mod.rs), with examples in [envelopes.json](../../../fixtures/bridge/envelopes.json); the C functions are in [ffi.rs](../../../bindings/common/src/ffi.rs). What those files do not say is which message each Swift member sends and what a host must do with the answers.

**Open.** Send `{"type":"open","requestId":"1","path","schema","stream","prerequisiteHandlers"}`, with `schema` as a JSON object and `prerequisiteHandlers` as the registered names (omit it when there are none). The `value` of its completion holds `clientId`. When the completion fails, wait for `runtimeClosed`, detach, then throw. When the C function returns 0 there is no runtime: throw `error_out` at once.

**Commands.** A member marked "tx" sends the same command as a `transactionCommand` when called on `Transaction`.

| Swift | Command `kind` and fields | Completion `value` |
| --- | --- | --- |
| `read` (tx) | `read {key: {model, identity}}` | record or `null` |
| `query`, `ModelReads.query` (tx) | `querySpec {model, query}` | records |
| `related`, `referencing` (tx) | `related {key, relation}`, `referencing {key, source, relation}` | record or `null`; records |
| `readSQL` (tx) | `sql {sql, parameters}` | records |
| `submitMutation` (tx) | tx: `submitMutation {name, version, args}`. On `Client`: `submitAction {name, version, args}`, which Rust runs as `submitMutation` in a local transaction of its own (Dart does the same through a transaction callback). | `{callId, ordinal}` |
| `transaction` | `transaction` | none; see below |
| `savepoint` | tx: `savepoint`, then `release {scope}` or `rollbackSavepoint {scope}` | `{scope}` |
| `watch`, `LiveModel.watch` | `watch {model, spec: {filter, delivery: "splice-v1"}}`; then `watchSnapshot {observerId}` after a bad splice, `unwatch {observerId}` on end | `{observerId}` |
| `watchSQL` | `watchSql {sql, parameters}` | `{observerId}` |
| `rejections.watch`, `failures.watch`, `watchPendingCount` | `unsentWatch {view: "rejections" \| "failures" \| "pending"}` | `{observerId}` |
| `watchStatus` | `streamSubscribe {stream}` | `{observerId, state: {stream, subscriptionId, …}}` |
| `bootstrap` | `streamSubscribe`, then `streamBootstrap {stream, subscriptionId}` | none |
| `invokeQuery` | `invoke {name, version, args, store}` | `{outcome}` |
| `fetchModel` | `fetch {model, version, identity, store}` (omit `store` when `true`) | `{outcome}` |
| `Call.value` after the event passed | `callCompletion {callId}` | `{callId, outcome}` or `null` |
| `connect` | `connect {directTimeoutMs, refreshAuth}`; the second says whether `refreshCredentials` is set | none |
| `Connection` controls | `connection {event: "pause" \| "resume" \| "wake" \| "stop"}` | none |
| `syncState`, `recordSyncState` | `status`, `recordStatus {key}` | the status object; `{pending, rejections}` |
| `pendingTasks`, `setReadiness` | `tasks`, `readiness {key, state}` | tasks; none |
| `resetStore` | `resetStore {discardPending}` | none |
| `rejections.get`, `rejections.dismiss` (tx) | `rejectionGet {id}`, `dismiss {ordinal}` with the same number | refusal or `null`; none |
| `failures.retry`, `failures.drop` (tx) | `retryTasks {keys}`, `discard {ordinal}` | none |
| `close` | the `close` input, not a task | ends with `runtimeClosed` |

An `outcome` is `{"status":"succeeded","result"}` or `{"status":"failed","code","execution"}`. A result the decoder cannot read becomes `CallError("action.observation_failed")`. For `invoke`, a task failure with `action.unavailable`, `action.execution_unknown` or `action.observation_failed` becomes a `CallError` with execution `unknown`; its `details.message` and `details.status` become the `TransportFailure` cause. For `fetch`, a `fetch.*` code becomes a `CallError`, `rejected` for `fetch.invalid_options` and `unknown` otherwise.

**Rules.**

1. **Drain.** The wake callback only schedules a drain. Drain until the batch is empty and dispatch in order. The drain loop and every dispatch are synchronous code on the bridge actor, with no `await`: an actor is re-entrant at each suspension, and a second drain or an app call would run between two events. Anything that must wait is started as a task and answers later.
2. **Register while dispatching.** A completion that names a `callId`, `observerId` or savepoint `scope` must be registered before the next event of the same batch is handled. A later event in that batch may already be about it. Resuming a continuation and registering after the `await` is too late. The same holds for `connect`: install the `http`, `socket` and `refreshAuth` handlers while its completion is dispatched, because the first lane effect can follow in the same batch ([connection.dart:218-228][connection]). The `timer` and `prerequisite` handlers are installed at `open`, before the first drain.
3. **Transaction.** Rust answers the `transaction` task with a `callback` effect carrying `transactionId`. Run the body as a child of the task that called `transaction`, so that it inherits task-locals and cancellation. Then send `callbackResult {effectId, transactionId, ok, error}` and wait for the task's completion. When the body threw, rethrow its error, not the completion's. A `cancelEffect` or `close` before the body starts means it never starts.
4. **Calls in a transaction.** `transactionCallState` with `committed` or `rolledBack` settles the provisional state, whether or not anyone holds the `Call`.
5. **Effects.** Answer with `effectResult {effectId, outcome}`; `outcome` is `{ok: true, value}` or `{ok: false, error: {message, status?, refusal?, retry?}}`. `refusal` is the body of an admission refusal, `retry` marks a transient prerequisite failure. An effect with no installed handler is answered at once with `ok: false` and message `unsupported effect`. A `cancelEffect` cancels the work; its answer is not sent.
6. **HTTP.** `POST <base path>/sync/<route>` (`push` goes to `mutations`, `action` to `actions`). On 2xx, `value` is the response body as a string, as the Dart and TypeScript clients send it. Any other answer is a failure with `status`.
7. **WebSocket.** `GET <base path>/sync/live` with `ws` or `wss`. When the socket is open, send `{ok: true, value: {"event":"opened"}}` and then the effect's `subscribe` text. `opened` is required: it is the only thing that makes Rust treat the socket as live ([downlink.rs](../../../crates/client/src/sync/downlink.rs), `SocketEvent::Opened`), so without it `watchStatus()` never reports `.live`. The Dart and TypeScript hosts do not send it. Every result uses the same `effectId`: `{"event":"message","body"}` per frame, `{"event":"overflow"}` after the buffer was dropped, `{"event":"closed"}` when the server ended an open socket with close code 1000 or 1001, and `ok: false` when the socket fails: a refused or failed upgrade, an abrupt drop, any other close code. The last result is `closed`, `overflow` or a failure, and nothing follows it. Rust retries after each of them alike; only the report and the log differ. After `overflow`, close the socket and send nothing more for that effect: Rust forgets the effect and opens a new one, and by the source never sends `cancelEffect` for the old one. `error.status` is only the HTTP status of a refused upgrade: a 401 there asks for a credential refresh, a refusal marked `axton-admission: refused` carries `refusal` (empty: `URLSessionWebSocketTask` does not expose the body). A close code and reason go in the message (`live disconnected: <code> <reason>`), never in `status`. A `cancelEffect` closes the socket with 1001 and nothing more is sent. The client sends no pings of its own, as Dart; it answers the server's.
8. **Reports.** A `report` event's `diagnostic.kind` is `records` (each entry becomes `.diverged`), `error` or `protocol` (`.failure`), or `refused` (`.admissionRefused`; the runtime has already stopped the connection, so mark the `Connection` stopped before calling `onReport`). Call `onReport` outside the dispatch loop, in order.
9. **Watches and status.** Apply every splice to the private array, then hand the consumer only the newest array. For status, keep one registration and fan it out to the `watchStatus` iterators; `streamSubscribe` answers the same observer while the registration lives. `resetStore` closes every registration with a terminal snapshot (`closed: true`) while the client stays open ([observers.rs](../../../crates/client/src/runtime/observers.rs), `rebuilt_observers`). Forget a closed registration, send `streamSubscribe` on every `bootstrap()` as Dart does ([client.dart:174-178][client]), and after `resetStore` completes subscribe again if `watchStatus` iterators exist. They do not see the terminal snapshot; they end when the client closes.
10. **Lifetime.** `close()` sends the `close` input; after `runtimeClosed`, detach, fail every waiter with `.clientClosed` and cancel every effect. A `LiveQuery`'s task must not retain the `LiveQuery`, and starting it from the `rows` getter must not change observed state inside the view update.
11. **Release without `close()`.** `detach` takes the lock under which the wake runs ([actor.rs](../../../bindings/common/src/actor.rs), `detach`), so the wake must never be where the client is released. Ownership:
    - The `context` pointer is a separate box, retained with `Unmanaged.passRetained`, that holds only the continuation of an `AsyncStream<Void>`. The wake callback yields to it and does nothing else: it never loads or releases a reference to the bridge.
    - One drain task iterates that stream and holds the bridge weakly. Effect tasks, timers and everything the bridge stores hold it weakly or not at all.
    - The bridge's `deinit` calls `detach` and, after it returns, releases the box and finishes the stream.
    - A `Client`, `Transaction` or `Watch` holds the bridge strongly; a `Connection` holds it weakly.

    An app closure that captures the client (a prerequisite handler, `onReport`) forms a cycle that only `close()` breaks, which is why `close()` is required and `deinit` is a safety net.

## 5. Generated code and the runtime

AXTON-28 writes the emitter. AXTON-29 writes module `Axton`. The rule that lets them proceed in parallel: **generated code references nothing in `Axton` except the symbols listed in §5.1, and `Axton` assumes nothing about generated code except the protocol conformances in §5.2.** A change to either list is a change to this document first.

### 5.1 Runtime symbols generated code may reference

| Purpose | Symbols |
| --- | --- |
| Contract marker | `GeneratedContract.V1` |
| Values | `JSONValue` and its cases; `Record`; `RecordValue` (`init(jsonValue:)`, `jsonValue`); `RecordCodable` (`init(record:)`, `record`); `Record.value(_:as:)`; `FieldValue` and its `wireValue` |
| Schema | `Schema.init(json:)` |
| Model protocols | `Model` (`ModelIdentity`, `ModelFilter`, `ModelOrder`, `modelName`, `modelVersion`, `identity`); `RecordFilter`; `RecordOrder` |
| Model facades | `ModelReads` and its `related(_:of:as:)` and `referencing(_:relation:from:)`; `ModelReader.init(_:)`; `LiveModel.init(_:)` |
| Ports | `ModelReading`; `MutationSubmitting.submitMutation(_:version:arguments:decode:)` |
| Client | `Client.open(at:schema:stream:connection:prerequisites:onReport:)`; `Client.invokeQuery(_:version:arguments:store:decode:)`; `Client.transaction(_:)` |
| Transaction | `Transaction`; its `rejections` and `failures` |
| Types named in signatures | `Call`, `ConnectionConfiguration`, `PrerequisiteHandler`, `ClientReport`, `TransactionRejections`, `TransactionFailures` |

Everything else in §4 is used by the app directly, through `GeneratedClient.client` (for example `client.client.syncState()`), or through `LiveModel`. Generated code does not wrap it. Dart's `GeneratedClient` forwards about fifteen runtime members one by one ([generated.dart:818-846][generated]); Swift does not, so those members can change without touching the emitter.

Generated code never imports the C module and never calls `Client.read`, `Client.watch`, `Client.fetchModel` or `Client.recordSyncState` itself: `ModelReads` and `LiveModel` do that for every Model.

### 5.2 What generated code must provide

For a schema, `generated.swift` contains the following. The sample in §5.4 shows each.

| Schema element | Generated |
| --- | --- |
| The schema | `public let schema = Axton.Schema(json: #"…"#)`: the same JSON the Dart output embeds, as a raw string literal with enough `#` that no escaping is needed. |
| Enum `E` | `enum E: String, Sendable, Hashable, CaseIterable, Axton.RecordValue`, one case per value. No codec code; the runtime's extension supplies it. |
| Model `M` | `struct M: Axton.Model, Identifiable` with one `var` per field, a memberwise `init`, `init(record:)`, `record`, `identity`, `modelName`, `modelVersion`, and the two typealiases `ModelFilter = MFilter`, `ModelOrder = MOrder`. |
| | `struct MIdentity: Axton.RecordCodable, Hashable` with the identity fields. |
| | `struct MFilter: Axton.RecordFilter`: one property per filterable field, `T?` or, for a nullable field, `FieldValue<T>` ([§3.9](#39-omitted-and-null)), all left out by default; `record` holds only the supplied ones. |
| | `struct MOrder: Axton.RecordOrder` with a nested `Field` enum of the orderable fields and `descending`. |
| | `protocol MCreateInput`, conformed to by `M` and by `struct MCreate`. A field with a schema default may be left out: `T?` if non-nullable, `FieldValue<T>` if nullable. |
| | Update operand types as the Dart emitter derives them (per Model and per Mutation slot): identity fields required, each allowed patch field `T?` or, for a nullable field, `FieldValue<T>`; an encode-only `record`. |
| Relation | An accessor in `extension Axton.ModelReads where M == Source`, calling `related` (forward, returns the target or `nil`) or `referencing` (inverse, returns a list). A singular inverse relation returns `T?`: the Swift output (`crates/compiler/src/emit_swift.rs`) takes the first row of the list, or `nil`; the Dart output (`emit.rs`) throws a `StateError` when there is more than one row. The compiler requires a unique foreign key, so more than one row means the local data broke that rule. Follow-up for the Swift emitter: decide whether to throw as Dart does. One declaration serves `client.models` and `tx.models`. |
| Mutation `N` | `struct NInput: Sendable` with an encode-only `record`; `struct NOutput: Sendable` with a decode-only `init(record:)`, or `Void` when the Mutation has no outputs; a method on `Mutations` that calls `submitMutation` with the name, the version, `input.record` and a decode closure. |
| Query `N` | `NOutput` as above and a method on `Queries` taking the arguments as parameters plus `store: Bool = true`, calling `invokeQuery`. |
| Facades | `LiveModels` (one `Axton.LiveModel<M>` per Model), `TransactionModels` (one `Axton.ModelReader<M>` per Model), `Mutations`, `Queries`, `ApplicationTransaction`, `GeneratedClient`. |

Rules for the emitter:

1. **Qualify every type that is not generated**: `Swift.String`, `Foundation.UUID`, `Foundation.Date`, `Axton.Client`. A Model named `Task`, `Data` or `Client` then compiles. The Model and enum names `Swift`, `Foundation` and `Axton` must be rejected for the Swift target, because they would break the qualification itself; so must `ModelIdentity`, `ModelFilter` and `ModelOrder`, the associated type names of `Axton.Model`.
2. **Escape keywords** with backticks where Swift allows it (`` `default` ``, `` `case` ``, `` `in` ``). The wire name stays the schema name.
3. **Reject field names that collide with members the conformances require**: `record`, `createRecord`, `jsonValue`, `identity`, `hashValue`. (`modelName` and `modelVersion` are static and do not collide.)
4. **`Identifiable`.** If the Model has a field named `id`, that field is the `id`. Otherwise generate `public var id: MIdentity { identity }`.
5. **Deprecated** schema members get `@available(*, deprecated, message: "…")`.
6. **Access.** Declarations are `public`; `record` on encode-only types and `init(record:)` on decode-only types are internal.
7. **Client only.** No backend handler interfaces.
8. **Dates.** Generated code never formats a date. `Date`'s `RecordValue` conformance does.

### 5.3 Versioning the contract

Generated code contains `private typealias _AxtonContract = Axton.GeneratedContract.V1`. When a runtime release breaks §5.1, it removes `V1` and adds `V2`, so generated code from an older compiler fails to compile with one clear error instead of many. Until the first release the contract can change freely by editing this document.

### 5.4 Sample generated code

For a schema with an enum `ItemKind`, a Model `Item` (`id` and `createdAt` with defaults, nullable `text`), a Model `Attachment` with relation `item`, Mutations `AddItem` and `EditItem`, and a Query `FindItems`. `Attachment` is shown in full once so that the per-Model output is visible; the schema literal is shortened.

The sample writes `EditItemInput.item` as `ItemUpdate`. A Mutation slot that restricts the patch fields gets its own operand type, named per the §5.2 table (`EditItemItemUpdate`); the compiler's output (AXTON-28, `fixtures/swift`) is the reference.

```swift
// Generated by axton. Do not edit.
import Axton
import Foundation

private typealias _AxtonContract = Axton.GeneratedContract.V1

/// The compiled schema, as one raw string literal with enough `#` to need no escapes.
public let schema = Axton.Schema(json: #"{"models":[]}"#)

public enum ItemKind: Swift.String, Swift.Sendable, Swift.Hashable, Swift.CaseIterable, Axton.RecordValue {
    case photo, text, voice
}

public struct Item: Axton.Model, Swift.Identifiable {
    public static let modelName = "Item"
    public static let modelVersion = 1
    public typealias ModelFilter = ItemFilter
    public typealias ModelOrder = ItemOrder

    public var id: Foundation.UUID
    public var day: Swift.String
    public var kind: ItemKind
    public var text: Swift.String?
    public var createdAt: Foundation.Date

    public init(id: Foundation.UUID, day: Swift.String, kind: ItemKind, text: Swift.String?, createdAt: Foundation.Date) {
        self.id = id
        self.day = day
        self.kind = kind
        self.text = text
        self.createdAt = createdAt
    }

    public init(record: Axton.Record) throws {
        id = try record.value("id")
        day = try record.value("day")
        kind = try record.value("kind")
        text = try record.value("text")
        createdAt = try record.value("createdAt")
    }

    public var record: Axton.Record {
        [
            "id": id.jsonValue,
            "day": day.jsonValue,
            "kind": kind.jsonValue,
            "text": text.jsonValue,
            "createdAt": createdAt.jsonValue,
        ]
    }

    public var identity: ItemIdentity { ItemIdentity(id: id) }
}

public struct ItemIdentity: Axton.RecordCodable, Swift.Hashable {
    public var id: Foundation.UUID
    public init(id: Foundation.UUID) { self.id = id }
    public init(record: Axton.Record) throws { id = try record.value("id") }
    public var record: Axton.Record { ["id": id.jsonValue] }
}

public struct ItemFilter: Axton.RecordFilter {
    public var id: Foundation.UUID?
    public var day: Swift.String?
    public var kind: ItemKind?
    public var text: Axton.FieldValue<Swift.String>
    public var createdAt: Foundation.Date?

    public init(
        id: Foundation.UUID? = nil, day: Swift.String? = nil, kind: ItemKind? = nil,
        text: Axton.FieldValue<Swift.String> = .omitted, createdAt: Foundation.Date? = nil
    ) {
        self.id = id
        self.day = day
        self.kind = kind
        self.text = text
        self.createdAt = createdAt
    }

    public var record: Axton.Record {
        var record: Axton.Record = [:]
        if let id { record["id"] = id.jsonValue }
        if let day { record["day"] = day.jsonValue }
        if let kind { record["kind"] = kind.jsonValue }
        record["text"] = text.wireValue
        if let createdAt { record["createdAt"] = createdAt.jsonValue }
        return record
    }
}

public struct ItemOrder: Axton.RecordOrder {
    public enum Field: Swift.String, Swift.Sendable { case id, day, text, createdAt }
    public var field: Field
    public var descending: Swift.Bool
    public init(_ field: Field, descending: Swift.Bool = false) {
        self.field = field
        self.descending = descending
    }
    public var record: Axton.Record {
        ["field": .string(field.rawValue), "direction": .string(descending ? "descending" : "ascending")]
    }
}

/// The update operand of a Mutation: identity, then only the fields to change.
public struct ItemUpdate: Swift.Sendable {
    public var id: Foundation.UUID
    public var text: Axton.FieldValue<Swift.String>

    public init(id: Foundation.UUID, text: Axton.FieldValue<Swift.String> = .omitted) {
        self.id = id
        self.text = text
    }

    var record: Axton.Record {
        var record: Axton.Record = ["id": id.jsonValue]
        record["text"] = text.wireValue
        return record
    }
}

/// What a create of Item accepts: a complete `Item`, or an `ItemCreate` that omits fields with schema defaults.
public protocol ItemCreateInput: Swift.Sendable {
    var createRecord: Axton.Record { get }
}

extension Item: ItemCreateInput {
    public var createRecord: Axton.Record { record }
}

public struct ItemCreate: ItemCreateInput {
    public var id: Foundation.UUID?
    public var day: Swift.String
    public var kind: ItemKind
    public var text: Swift.String?
    public var createdAt: Foundation.Date?

    /// `id` and `createdAt` have schema defaults and may be omitted.
    public init(
        id: Foundation.UUID? = nil, day: Swift.String, kind: ItemKind,
        text: Swift.String?, createdAt: Foundation.Date? = nil
    ) {
        self.id = id
        self.day = day
        self.kind = kind
        self.text = text
        self.createdAt = createdAt
    }

    public var createRecord: Axton.Record {
        var record: Axton.Record = ["day": day.jsonValue, "kind": kind.jsonValue, "text": text.jsonValue]
        if let id { record["id"] = id.jsonValue }
        if let createdAt { record["createdAt"] = createdAt.jsonValue }
        return record
    }
}

public struct Attachment: Axton.Model, Swift.Identifiable {
    public static let modelName = "Attachment"
    public static let modelVersion = 1
    public typealias ModelFilter = AttachmentFilter
    public typealias ModelOrder = AttachmentOrder

    public var id: Foundation.UUID
    public var itemId: Foundation.UUID

    public init(id: Foundation.UUID, itemId: Foundation.UUID) {
        self.id = id
        self.itemId = itemId
    }
    public init(record: Axton.Record) throws {
        id = try record.value("id")
        itemId = try record.value("itemId")
    }
    public var record: Axton.Record { ["id": id.jsonValue, "itemId": itemId.jsonValue] }
    public var identity: AttachmentIdentity { AttachmentIdentity(id: id) }
}

public struct AttachmentIdentity: Axton.RecordCodable, Swift.Hashable {
    public var id: Foundation.UUID
    public init(id: Foundation.UUID) { self.id = id }
    public init(record: Axton.Record) throws { id = try record.value("id") }
    public var record: Axton.Record { ["id": id.jsonValue] }
}

public struct AttachmentFilter: Axton.RecordFilter {
    public var id: Foundation.UUID?
    public var itemId: Foundation.UUID?
    public init(id: Foundation.UUID? = nil, itemId: Foundation.UUID? = nil) {
        self.id = id
        self.itemId = itemId
    }
    public var record: Axton.Record {
        var record: Axton.Record = [:]
        if let id { record["id"] = id.jsonValue }
        if let itemId { record["itemId"] = itemId.jsonValue }
        return record
    }
}

public struct AttachmentOrder: Axton.RecordOrder {
    public enum Field: Swift.String, Swift.Sendable { case id, itemId }
    public var field: Field
    public var descending: Swift.Bool
    public init(_ field: Field, descending: Swift.Bool = false) {
        self.field = field
        self.descending = descending
    }
    public var record: Axton.Record {
        ["field": .string(field.rawValue), "direction": .string(descending ? "descending" : "ascending")]
    }
}

// Relation accessors: declared once, available on `client.models` and `tx.models`.

extension Axton.ModelReads where M == Attachment {
    /// `Attachment.item`: the forward relation.
    public func item(_ identity: AttachmentIdentity) async throws -> Item? {
        try await related("item", of: identity)
    }
}

extension Axton.ModelReads where M == Item {
    /// `Item.attachments`: the inverse collection.
    public func attachments(_ identity: ItemIdentity) async throws -> [Attachment] {
        try await referencing(identity, relation: "item")
    }
}

// Mutation and Query types. Inputs only encode; outputs only decode.

public struct AddItemInput: Swift.Sendable {
    public var item: any ItemCreateInput
    public init(item: any ItemCreateInput) { self.item = item }
    var record: Axton.Record { ["item": .object(item.createRecord)] }
}

public struct AddItemOutput: Swift.Sendable {
    public var item: Item
    init(record: Axton.Record) throws { item = try record.value("item") }
}

public struct EditItemInput: Swift.Sendable {
    public var item: ItemUpdate
    public init(item: ItemUpdate) { self.item = item }
    var record: Axton.Record { ["item": .object(item.record)] }
}

public struct FindItemsOutput: Swift.Sendable {
    public var items: [Item]
    init(record: Axton.Record) throws { items = try record.value("items") }
}

public struct LiveModels: Swift.Sendable {
    public let item: Axton.LiveModel<Item>
    public let attachment: Axton.LiveModel<Attachment>
    init(_ client: Axton.Client) {
        item = Axton.LiveModel(client)
        attachment = Axton.LiveModel(client)
    }
}

public struct TransactionModels: Swift.Sendable {
    public let item: Axton.ModelReader<Item>
    public let attachment: Axton.ModelReader<Attachment>
    init(_ port: any Axton.ModelReading) {
        item = Axton.ModelReader(port)
        attachment = Axton.ModelReader(port)
    }
}

public struct Mutations: Swift.Sendable {
    let port: any Axton.MutationSubmitting

    public func addItem(_ input: AddItemInput) async throws -> Axton.Call<AddItemOutput> {
        try await port.submitMutation("AddItem", version: 1, arguments: input.record) { try AddItemOutput(record: Axton.Record(jsonValue: $0)) }
    }

    public func editItem(_ input: EditItemInput) async throws -> Axton.Call<Swift.Void> {
        try await port.submitMutation("EditItem", version: 1, arguments: input.record) { _ in }
    }
}

public struct Queries: Swift.Sendable {
    let client: Axton.Client

    public func findItems(day: Swift.String, store: Swift.Bool = true) async throws -> FindItemsOutput {
        try await client.invokeQuery("FindItems", version: 1, arguments: ["day": day.jsonValue], store: store) {
            try FindItemsOutput(record: Axton.Record(jsonValue: $0))
        }
    }
}

public struct ApplicationTransaction: Swift.Sendable {
    public let transaction: Axton.Transaction
    public var models: TransactionModels { TransactionModels(transaction) }
    public var mutations: Mutations { Mutations(port: transaction) }
    public var rejections: Axton.TransactionRejections { transaction.rejections }
    public var failures: Axton.TransactionFailures { transaction.failures }
}

public struct GeneratedClient: Swift.Sendable {
    public let client: Axton.Client

    public static func open(
        at file: Foundation.URL,
        stream: Swift.String,
        connection: Axton.ConnectionConfiguration? = nil,
        prerequisites: [Swift.String: Axton.PrerequisiteHandler] = [:],
        onReport: (@Sendable (Axton.ClientReport) -> Swift.Void)? = nil
    ) async throws -> GeneratedClient {
        GeneratedClient(client: try await Axton.Client.open(
            at: file, schema: schema, stream: stream, connection: connection, prerequisites: prerequisites,
            onReport: onReport))
    }

    public var models: LiveModels { LiveModels(client) }
    public var mutations: Mutations { Mutations(port: client) }
    public var queries: Queries { Queries(client: client) }

    public func transaction<T: Swift.Sendable>(
        _ body: @escaping @Sendable (ApplicationTransaction) async throws -> T
    ) async throws -> T {
        try await client.transaction { try await body(ApplicationTransaction(transaction: $0)) }
    }
}
```

## 6. Host application and client

The Rust core asks its host to do all I/O as "effects" (survey §1). The Swift client executes them. The app provides only what is specific to it.

### The client does

| Area | What | With |
| --- | --- | --- |
| HTTP | `POST` to `/sync/handshake`, `/sync/mutations`, `/sync/pull`, `/sync/actions`, `/sync/fetch` (effect routes `handshake`, `push`, `pull`, `action`, `fetch`), with `Authorization: Bearer <token>`, `Content-Type: application/json` and the app's headers. 2xx answers the body as text. A response with header `axton-admission: refused` is an admission refusal carrying status and body; otherwise 401 is "authentication expired"; any other status is a failure with that status and the `code` of its JSON body, if any. Rust classifies refusals by status and that code, never by the message ([refusal.rs](../../../crates/client/src/sync/refusal.rs): 403 `store.binding` and `stream.forbidden`, 426 `protocol.unsupported`). | One `URLSession` per connection with an ephemeral configuration: no cookies, no cache. Not a background session. |
| WebSocket | Opens `/sync/live` with the same headers, reports that it opened, sends the subscribe message Rust supplies, delivers text frames to Rust in order. Sets `maximumMessageSize` to 8 MiB (the default is 1 MiB). Buffers at most 128 frames or 8 MiB and reports overflow. These are the Dart client's limits ([live.dart][live], `bufferedFrames`, `bufferedBytes`, `maxFrameLength`). Reports the end of the socket as in [§4.10](#410-bridge-mapping-and-runtime-rules), rule 7. | `URLSessionWebSocketTask` |
| Timers | Answers each `timer {millis}` effect when it fires. All of Rust's deadlines, backoff and prerequisite retries wait on this. | `Task.sleep` on `ContinuousClock`, which keeps counting while the app is suspended, so an overdue timer fires as soon as the app runs again. |
| Credentials | Calls `token` for each request and socket. Calls `refreshCredentials` for a `refreshAuth` effect and reports success, `CredentialRefused` (with its status) or a transient failure. Rust decides when to refresh and what to retry. Two host-side guards: a `refreshAuth` asked only because of a 401 for a credential read before the last successful refresh succeeds without calling the app (one refresh per expiry), and a refresh that starts within 60 s of the previous one's end waits first, 500 ms doubling to 30 s, because Rust asks again at once after every refused resend. | |
| Prerequisites | Runs the handler registered for the task's name, one at a time, and reports success, `PrerequisiteRetry` or failure. | |
| Transaction body | Runs it when Rust issues the `callback` effect and answers with success or the error's description. | |
| Cancellation | Cancels the Swift task of an effect when Rust sends `cancelEffect` or the client closes; drops late answers. | |
| Bridge | Calls the C functions, frees every returned string, drains on wake, routes events to waiters, watches and Calls, detaches on `close` and when a forgotten `Client` is released. | The package from AXTON-27 |
| Retry, reconnect, ordering, timeouts | Nothing. Rust owns them. | |
| App lifecycle | Nothing automatic. Module `Axton` does not import UIKit, so it also works in extensions and in tests on macOS. | |

### The app provides

| What | How |
| --- | --- |
| The database file location | `at:` of `open`. One file per signed-in user is the simple arrangement: a Store is bound to one Stream. |
| The Stream name | `stream:` of `open`, for example `"User:<id>"`. Compared exactly by the server and the app's `authorizeStream`; write a UUID in it in lowercase (`id.uuidString.lowercased()`), since `uuidString` is uppercase. `open` refuses a Stream that spells a UUID in uppercase; the core refuses it for the TypeScript and Dart clients too. |
| The backend URL, the token and how to renew it | `ConnectionConfiguration`. The app stores credentials (Keychain); the client stores none. |
| Extra headers | `headers`, for example platform and build for the backend's `admit`. |
| Uploads and other prerequisite work | `prerequisites:` of `open`. A handler must tolerate running again after a crash. |
| Reaction to reports | `onReport:` of `open`: show "update required" on `.admissionRefused`; log the rest. |
| Foreground and background | Call `connection.resume()` then `wake()` when the scene becomes active. When it enters the background, call `pause()`; to let queued Mutations upload first, hold a `UIApplication` background task and pause when `outbound.watchPendingCount()` reaches zero or the time expires. Without any of this the client still recovers: iOS suspends the process, the socket dies, and on return Rust's timers fire and it reconnects with its normal backoff; `wake()` only removes the wait. |
| App Transport Security | An `http://` backend (local development) needs an ATS exception in the app's `Info.plist`. |
| App groups | `Client.configureApplicationData(at:)` before the first `open`, if the Store lives in a shared container. One owner per file still applies: an extension cannot open a Store the app has open. |

The client does not sync while the app is suspended and does not use background URL sessions or silent pushes. An app that wants background refresh opens its client in a `BGAppRefreshTask` and awaits what it needs there; that is app code.

## 7. Usage

`AppSession` and its methods belong to the application.

```swift
import Axton
import Foundation
import SwiftUI

// Example 1: a SwiftUI list bound to a live query.

struct DayView: View {
    let client: GeneratedClient
    @State private var items: LiveQuery<Item>

    init(client: GeneratedClient, day: String) {
        self.client = client
        _items = State(initialValue: client.models.item.live(where: .init(day: day)))
    }

    var body: some View {
        List(items.rows) { item in
            Text(item.text ?? item.kind.rawValue)
        }
        .overlay {
            if case .loading = items.phase { ProgressView() }
        }
    }
}

// The same watch without `LiveQuery`, for code outside a view.

func logItems(_ client: GeneratedClient, day: String) async throws {
    for try await items in client.models.item.watch(where: .init(day: day)) {
        print(items.count)
    }
    _ = try await client.models.item.attachments(ItemIdentity(id: UUID()))
    _ = try await client.models.item.query(where: .init(text: .null), orderBy: [.init(.createdAt, descending: true)], limit: 20)
}

// Example 2: an optimistic write and its result.

@MainActor
func addNote(_ client: GeneratedClient, day: String, text: String) async {
    let item = ItemCreate(day: day, kind: .text, text: text)
    do {
        // Returns once the row is in the local database: the list already shows it.
        let call = try await client.mutations.addItem(AddItemInput(item: item))
        // Optional: wait for the backend. Offline, this waits until the device is back online.
        let output = try await call.value
        print("saved", output.item.id)
    } catch let error as CallError where error.execution == .rejected {
        // The backend refused it. The optimistic row is already gone from the list.
        print("refused:", error.code)
    } catch {
        print(error)
    }
}

// Example 3: a transaction.

func clearText(_ client: GeneratedClient, id: UUID) async throws {
    let call = try await client.transaction { tx in
        guard let current = try await tx.models.item.get(ItemIdentity(id: id)), current.text != nil else {
            return nil as Call<Void>?
        }
        return try await tx.mutations.editItem(EditItemInput(item: .init(id: id, text: .null)))
    }
    try await call?.value
}

/// A nullable field in an update: set it, clear it, or leave it out.
func editNote(_ client: GeneratedClient, id: UUID, draft: String?) async throws {
    _ = try await client.mutations.editItem(EditItemInput(item: .init(id: id, text: .value("new"))))
    _ = try await client.mutations.editItem(EditItemInput(item: .init(id: id, text: .of(draft))))
    _ = try await client.mutations.editItem(EditItemInput(item: .init(id: id)))
}

// Host wiring.

@MainActor
func openClient(session: AppSession) async throws -> GeneratedClient {
    let file = URL.applicationSupportDirectory.appending(path: "mostdays.sqlite")
    return try await GeneratedClient.open(
        at: file,
        stream: "User:\(session.userID)",
        connection: ConnectionConfiguration(
            url: URL(string: "https://api.example.com")!,
            token: { try await session.accessToken() },
            headers: ["x-app-build": "42"],
            refreshCredentials: { try await session.refresh() }
        ),
        prerequisites: [
            "Uploaded": { arguments in
                let key: String = try arguments.value("key")
                try await session.upload(key)
            }
        ],
        onReport: { report in
            if case .admissionRefused = report { Task { @MainActor in session.requireUpdate() } }
        }
    )
}

struct SyncLifecycle: ViewModifier {
    let client: GeneratedClient
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.onChange(of: scenePhase) { _, phase in
            Task {
                switch phase {
                case .active:
                    try? await client.client.connection?.resume()
                    try? await client.client.connection?.wake()
                case .background:
                    try? await client.client.connection?.pause()
                default: break
                }
            }
        }
    }
}

/// Application-provided.
@MainActor
final class AppSession: Sendable {
    let userID = "alice"
    nonisolated func accessToken() async throws -> String { "" }
    nonisolated func refresh() async throws {}
    nonisolated func upload(_ key: String) async throws {}
    func requireUpdate() {}
}
```

What the three examples rely on:

1. **Live list.** `client.models.item.live(where:)` is created in the view's `init` and starts on first read. The list updates after the app's own writes, after sync delivers another device's changes, and after a refused Mutation's optimism is undone. All three are the same event to the view: a new `rows`.
2. **Optimistic write.** `addItem` returns when the local transaction committed, so the row is on screen before any network. `call.value` is optional. Offline it does not fail; it waits. An app usually does not await it in the UI and shows refusals from `client.client.rejections.watch()` instead, which also covers refusals that arrive after a restart.
3. **Transaction.** The read and the Mutation see one snapshot and commit together. The `Call` the body returns is provisional inside the body and committed once `transaction` returns.

`editNote` shows the three ways to write a nullable field.

## 8. Open questions and risks

Each has a recommendation. None blocks AXTON-28 or AXTON-29 from starting. The minimum OS version ([§3.11](#311-minimum-os-version)) and the `uuid` type ([§3.8](#38-wire-values-are-jsonvalue-not-codable)) are decided.

| # | Question or risk | Recommendation |
| --- | --- | --- |
| 1 | **A refused WebSocket upgrade.** Dart writes the upgrade by hand to read the status, the `axton-admission` header and the body. Whether `URLSessionWebSocketTask` exposes the status and headers of a non-101 answer was not tested; the body is not available. | AXTON-29 tests it first. Expected result: status and headers through `task.response`, no body. Report the refusal with an empty body. If even the status is missing, accept the React Native limit: the refusal arrives with the next HTTP request. Do not write a socket by hand on `Network.framework` for the first version. **Tested (AXTON-29, part 1), macOS 27.2:** as expected. `receive()` fails with `NSURLErrorBadServerResponse` (-1011); afterwards `task.response` is the `HTTPURLResponse` with the status (401, 403) and every header, `axton-admission` included; the body is not exposed. A refused TCP connection has no response. |
| 2 | **`Task.detached` inside a transaction body** escapes the task-local check (§3.10) and can deadlock. | Document it. Do not try to detect it. |
| 3 | **Proving the client layer.** The survey's main risk stands: no shared conformance suite exists. | AXTON-29 writes its unit tests against a fake bridge and fake transport and replays `fixtures/bridge/envelopes.json`, as the Dart package does. The public interface here needs no test seam for that; the seams are internal. |
| 4 | **Decode cost.** Every row crosses as JSON and is decoded into `JSONValue` and then a struct. A day page is tens of rows; a large first Bootstrap is not delivered through watches. | Accept. Measure in AXTON-31 with the example app. Splice delivery already limits decoding to changed rows. |
| 5 | **Whole-array replacement in SwiftUI.** Each change assigns a new array. | Accept. `List` diffs by `id`, and Models are `Hashable`, so unchanged rows are not re-rendered when row views take the model as their input. |
| 6 | **Swift output on by default or opt-in.** The compiler has no target selection and a test asserts the exact output file list (survey §3). | Opt-in flag, output file `generated.swift`. Existing users' output directories do not change. AXTON-28 decides the flag's name. |
| 7 | **Reserved names** (§5.2 rules 1 and 3) reject a few names for Swift that TypeScript and Dart accept. | Apply them only when Swift output is requested, with an error that names the Swift rule. |
| 8 | **Background helper.** Every app will write the same scene-phase code (§6). | Not in module `Axton`. Put it in the example app (AXTON-31); promote it to a small optional `AxtonUI` product if it turns out identical across apps. |
| 9 | **Public transport seam.** An app may need certificate pinning or a custom proxy, which needs its own `URLSession` configuration or delegate. | Not in the first version. Add a `URLSessionConfiguration` parameter to `ConnectionConfiguration` when an app asks. |
| 10 | **`Codable` conformance for Models**, for an app's own caching or debugging. | Not generated. An app can add it in an extension; nothing in AXTON needs it. |
| 11 | **Diagnostics trace and `actionCompletions`** are not in the first version (§2). | Add when needed. Both are additions and break nothing. |
| 12 | **Two SQLite copies.** The core bundles SQLite and exports `sqlite3_*` (survey §1, gap 2). | Outside this interface. AXTON-27 checks it against what the app links. |
| 13 | **The Store's file lock and `close()`.** By the source, `runtimeClosed` is published after the Store's worker thread is joined ([actor.rs](../../../bindings/common/src/actor.rs), end of `run`), so the lock is released when `close()` returns. Not tested. `detach` alone does not wait, so a released-without-close client may still hold the file for a moment. | AXTON-29 tests reopening the same file right after `close()`. If it fails, `close()` must wait for the release. **Tested (AXTON-29, part 1):** released; 100 immediate reopens per run, 20 runs, no `store_in_use`. |
| 14 | **Follow-up to AXTON-27:** the package states tools 5.9, iOS 15 and macOS 12, in `Package.swift`, its README and the package notes. | Change them when AXTON-29 adds the `Axton` target ([§3.13](#313-package-and-modules)). |
| 15 | **Follow-up outside Swift:** the Dart and TypeScript hosts never send `opened`, so by the source their subscription status cannot reach `live`. Not observed running. By the source the Dart host also keeps the socket open after `overflow`, which nothing later cancels. | A separate issue for those two hosts. **AXTON-29, part 3:** the Swift host sends `opened`, reports a normal close as `closed` and closes the socket on `overflow`; the status reaches `.live` in its tests against the real core. |
| 16 | **Refresh without a bound in the core.** After a successful refresh Rust resends at once, and a 401 for the new credential asks for another refresh, with no delay; a backend that refuses every refreshed credential loops. | The Swift host waits before a refresh that follows another within 60 s (500 ms doubling to 30 s), see [§6](#6-host-application-and-client). The core should own this; until then each host needs it. |
| 17 | **No `.authExpired` report.** A refused refresh reaches the app as the `TransportFailure` cause of a failed Query or Fetch (with the status) and as a `.failure` report whose message names the status; `ClientReport` has no case that carries the status. | Accept for the first version; add a case when an app needs to tell a refused credential apart. |

## 9. Verification

**Compiled.** The declarations of §4 (with `fatalError()` bodies), the sample generated code of §5.4 and the examples of §7 were put in a scratch Swift package outside the repository: target `Axton` for §4, target `App` for §5.4 and §7. The code blocks in this document were produced from those source files; §4 has the stub bodies and internal initializers removed, §5.4 and §7 are verbatim.

| Command | Result |
| --- | --- |
| `swift build` (Swift 6.4.2, tools version 6.0, Swift 6 language mode, `platforms: [.iOS(.v18), .macOS(.v15)]`, host macOS 27.2 arm64) | Build complete, no errors, no warnings |
| `swift build --triple arm64-apple-ios18.0-simulator --sdk <iphonesimulator SDK>` | Build complete, no errors |

This proves that the signatures are valid Swift 6, that the `Sendable` and isolation choices are consistent with each other, that generated code can be written against §5.1 alone, and that the examples type-check, including the `FieldValue` call sites, the `@State` `LiveQuery` in a view initializer and the transaction closure. It proves nothing about behavior: no function has a body.

A separate check confirmed that passing a `String?` variable for a nullable field (`ItemUpdate(id: id, text: draft)`) does not compile. The scratch package stands alone: it was not built against the real `AxtonMobile` target.

**Read, not executed.**

- The Dart client: `lib/axton.dart`, the files under `lib/src/api/` (`diagnostics.dart` in part), `lib/src/bindings/connection.dart`, `lib/src/bindings/live.dart` up to line 330, and in `lib/src/bindings/bridge.dart` the library loading, the drain loop, routing, effects, transactions and close (lines 90-300 and 440-978).
- [integration/generated-api/generated.dart][generated], in full, as the example of Dart emitter output.
- The website pages [client-api.md](../../../website/docs/frontend/client-api.md) and [runtime.md](../../../website/docs/frontend/runtime.md), for documented behavior and error codes.
- [client_bridge/mod.rs](../../../crates/protocols/src/client_bridge/mod.rs), for commands, events, effects and the absence of a cancel command; `crates/client/src/sync/status.rs` for the shape of `syncState()`; `sync/downlink.rs`, `runtime/observers.rs`, `runtime/tasks.rs`, `core/src/schema.rs` and `bindings/common/src/actor.rs` for the socket events, registrations, reset, UUIDs and detach.
- The socket effect of the TypeScript host (`client-js/bindings/connection.mts`) and the merged `bindings/swift` package.
- The table and rules of §4.10 come from those sources. They were not compared against `envelopes.json` message by message.

**Not checked. AXTON-29 should test the first two before building on them.**

- What `URLSessionWebSocketTask` exposes on a refused upgrade.
- Whether the Store's file lock is released before `close()` returns.
- `ContinuousClock` across suspension on a device, the task-local scheme under real concurrency, and the ownership design of §4.10 rule 11.
- Any behavior of a Swift client; none exists.
- The rest of the TypeScript client was not read. Where the website describes TypeScript and Dart differently, this design follows Dart.
- Line numbers in §2 to §4 are at commit `41f0ff7f`; the Dart, TypeScript and Rust sources they point to did not change from `fdf3c656`.
