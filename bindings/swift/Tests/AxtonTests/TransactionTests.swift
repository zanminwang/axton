@testable import Axton
import Foundation
import Synchronization
import Testing

extension Transaction {
  /// `PutEntry` inside the transaction.
  func put(_ entry: Entry) async throws -> Call<Void> {
    try await submitMutation("PutEntry", version: 1, arguments: ["entry": entry.jsonValue]) { _ in }
  }
}

struct BodyFailed: Error, Equatable {
  let tag: String
}

/// A one-shot signal a test can wait on and release from another task.
final class Gate: Sendable {
  private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

  func open() {
    let waiters = state.withLock { state in
      state.open = true
      defer { state.waiters.removeAll() }
      return state.waiters
    }
    for waiter in waiters { waiter.resume() }
  }

  var isOpen: Bool { state.withLock { $0.open } }

  func wait() async {
    await withCheckedContinuation { continuation in
      let open = state.withLock { state in
        if !state.open { state.waiters.append(continuation) }
        return state.open
      }
      if open { continuation.resume() }
    }
  }
}

/// A value one task sets and another reads. A class, because Swift 6.2 refuses
/// a local `Mutex` captured by both tasks.
final class Held<Value: Sendable>: Sendable {
  private let state = Mutex<Value?>(nil)
  var value: Value? { state.withLock { $0 } }
  func set(_ value: Value) { state.withLock { $0 = value } }
}

/// Transactions against the real core.
@Suite struct TransactionTests {
  static func open(_ directory: TemporaryDirectory, _ name: String = "store.db") async throws -> Client {
    try await Client.open(at: directory.file(name), schema: entrySchema, stream: "User:a")
  }

  @Test func aBodyReadsWritesAndCommitsAndItsCallsBecomeDurable() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    _ = try await client.put(Entry(id: "before", text: "t"))
    let (call, seen) = try await client.transaction { tx -> (Call<Void>, Int) in
      let models = ModelReader<Entry>(tx)
      #expect(try await models.get(EntryIdentity(id: "before"))?.text == "t")
      let call = try await tx.put(Entry(id: "inside", text: "u"))
      // The body sees its own write.
      #expect(try await tx.read("Entry", identity: ["id": .string("inside")])?["text"] == .string("u"))
      #expect(try await tx.readSQL(#"SELECT count(*) AS n FROM "Entry""#) == [["n": .int(2)]])
      #expect(try await models.query(orderBy: [EntryOrder(field: "id")]).map(\.id) == ["before", "inside"])
      // Provisional inside the body.
      await expectCallError("transaction_uncommitted") { try await call.value }
      return (call, 1)
    }
    #expect(seen == 1)
    #expect(call.status == .pending)
    #expect(try await client.read("Entry", identity: ["id": .string("inside")]) != nil)
    #expect(try await client.syncState().pending == 2)
    // Committed now: the wait is for the backend, so offline it waits.
    let waiting = Task { try await call.value }
    try await Task.sleep(for: .milliseconds(50))
    await client.close()
    await expectCallError("client.closed") { try await waiting.value }
  }

  /// The body's error is rethrown as it was, and everything rolls back; a
  /// Call it made is rolled back even though nobody waits on it.
  @Test func aThrowingBodyRollsBackAndItsErrorIsRethrown() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    let made = Mutex<Call<Void>?>(nil)
    do {
      _ = try await client.transaction { tx -> Int in
        let call = try await tx.put(Entry(id: "e", text: "t"))
        made.withLock { $0 = call }
        throw BodyFailed(tag: "mine")
      }
      Issue.record("expected the body's error")
    } catch let error as BodyFailed {
      #expect(error == BodyFailed(tag: "mine"))
    }
    let call = try #require(made.withLock { $0 })
    #expect(call.status == .failed)
    let error = await expectCallError("transaction_rolled_back") { try await call.value }
    #expect(error?.execution == .rejected)
    #expect(try await client.read("Entry", identity: ["id": .string("e")]) == nil)
    #expect(try await client.syncState().pending == 0)
    #expect(await client.bridge.registeredCalls == 0)
    await client.close()
  }

  /// A failed command the body caught still fails the commit, with the
  /// runtime's reason.
  @Test func aCaughtFailedCommandFailsTheCommit() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    await #expect(throws: AxtonError.self) {
      try await client.transaction { tx in
        _ = try await tx.put(Entry(id: "e", text: "t"))
        _ = try? await tx.submitMutation("NoSuchMutation", version: 1, arguments: [:]) { _ in }
      }
    }
    #expect(try await client.read("Entry", identity: ["id": .string("e")]) == nil)
    await client.close()
  }

  /// Inside the body, calls on its own client throw `.transactionActive`
  /// (Query and Fetch a `CallError`), so does `next()` on its watches and
  /// a wait on a committed Call; another client is free.
  @Test func callsOnTheSameClientInsideTheBodyAreRefused() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    let other = try await Self.open(directory, "other.db")
    let committed = try await client.put(Entry(id: "c", text: "t"))
    let watch = LiveModel<Entry>(client).watch()
    let outside = Mutex<Task<Record?, any Error>?>(nil)
    try await client.transaction { tx in
      // Bounded: without the refusal this read waits behind its own body.
      await expectAxtonError(.transactionActive) {
        try await within(5, "a read inside the body") {
          try await client.read("Entry", identity: ["id": .string("c")])
        }
      }
      await expectAxtonError(.transactionActive) { try await client.put(Entry(id: "x", text: "t")) }
      await expectAxtonError(.transactionActive) { try await client.syncState() }
      await expectAxtonError(.transactionActive) { try await client.transaction { _ in 1 } }
      await expectAxtonError(.transactionActive) { try await client.failures.retry([]) }
      await expectAxtonError(.transactionActive) { try await committed.value }
      await expectAxtonError(.transactionActive) {
        for try await _ in watch { break }
      }
      let query = await expectCallError("transaction_active") {
        try await client.invokeQuery("Lookup", version: 1, arguments: [:]) { $0 }
      }
      #expect(query?.execution == .rejected)
      await expectCallError("transaction_active") {
        try await LiveModel<Entry>(client).fetch(EntryIdentity(id: "c"))
      }
      // A child task inherits the rule.
      await expectAxtonError(.transactionActive) {
        try await Task { try await client.pendingTasks() }.value("the child task")
      }
      // Another client is not this one.
      _ = try await other.put(Entry(id: "o", text: "t"))
      #expect(try await other.read("Entry", identity: ["id": .string("o")]) != nil)
      // A task started here and run after the body ended is not refused.
      outside.withLock { holder in
        holder = Task {
          try await Task.sleep(for: .milliseconds(100))
          return try await client.read("Entry", identity: ["id": .string("c")])
        }
      }
      _ = try await tx.read("Entry", identity: ["id": .string("c")])
    }
    #expect(try await outside.withLock { $0 }!.value("the outside read") != nil)
    await client.close()
    await other.close()
  }

  /// Nested transactions on two clients: inside the inner body both clients
  /// refuse, and a `Transaction` used from the other's body fails its own
  /// transaction (foreign transaction scope, as in Dart).
  @Test func aTransactionUsedInsideAnotherOnesBodyIsAForeignScope() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let first = try await Self.open(directory)
    let second = try await Self.open(directory, "second.db")
    do {
      try await first.transaction { outer in
        _ = try await outer.put(Entry(id: "outer", text: "t"))
        try await second.transaction { inner in
          await expectAxtonError(.transactionActive) { try await first.syncState() }
          await expectAxtonError(.transactionActive) { try await second.syncState() }
          _ = try await inner.put(Entry(id: "inner", text: "t"))
          do {
            _ = try await outer.read("Entry", identity: ["id": .string("outer")])
            Issue.record("a foreign transaction's command ran")
          } catch let error as AxtonError {
            #expect(error.message == "foreign transaction scope")
          }
        }
      }
      Issue.record("the outer transaction committed after a foreign-scope command")
    } catch let error as AxtonError {
      #expect(error.message == "foreign transaction scope")
    }
    // The inner transaction committed; the outer one rolled back.
    #expect(try await second.read("Entry", identity: ["id": .string("inner")]) != nil)
    #expect(try await first.read("Entry", identity: ["id": .string("outer")]) == nil)
    await first.close()
    await second.close()
  }

  /// A handle used after its body returned throws `.transactionClosed`.
  @Test func aLateCommandIsClosedAndAnUnawaitedOneFailsTheTransaction() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    let escaped = try await client.transaction { tx in tx }
    await expectAxtonError(.transactionClosed) { try await escaped.put(Entry(id: "late", text: "t")) }
    await expectAxtonError(.transactionClosed) { try await escaped.savepoint { 1 } }

    await client.close()
  }

  /// A savepoint that throws rolls back only its own scope and its Calls; a
  /// failed command it caught rolls it back too.
  @Test func savepointsRollBackOnlyTheirScope() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    let calls = try await client.transaction { tx -> [Call<Void>] in
      let outer = try await tx.put(Entry(id: "outer", text: "t"))
      let inner = Mutex<Call<Void>?>(nil)
      do {
        try await tx.savepoint {
          let call = try await tx.put(Entry(id: "inner", text: "t"))
          inner.withLock { $0 = call }
          #expect(try await tx.read("Entry", identity: ["id": .string("inner")]) != nil)
          throw BodyFailed(tag: "inner")
        }
      } catch let error as BodyFailed {
        #expect(error.tag == "inner")
      }
      #expect(try await tx.read("Entry", identity: ["id": .string("inner")]) == nil)
      let kept = try await tx.savepoint { () -> Call<Void> in
        let call = try await tx.put(Entry(id: "nested", text: "t"))
        // A nested savepoint, released.
        try await tx.savepoint { _ = try await tx.put(Entry(id: "deep", text: "t")) }
        return call
      }
      // A caught failure inside a savepoint rolls it back.
      await #expect(throws: AxtonError.self) {
        try await tx.savepoint {
          _ = try await tx.put(Entry(id: "poisoned", text: "t"))
          _ = try? await tx.submitMutation("NoSuchMutation", version: 1, arguments: [:]) { _ in }
        }
      }
      return [outer, inner.withLock { $0 }!, kept]
    }
    #expect(calls.map(\.status) == [.pending, .failed, .pending])
    await expectCallError("transaction_rolled_back") { try await calls[1].value }
    let ids = try await client.readSQL(#"SELECT "id" FROM "Entry" ORDER BY "id""#).map { $0["id"] }
    #expect(ids == [.string("deep"), .string("nested"), .string("outer")])
    await client.close()
  }

  /// Two savepoints open at the same time on one transaction fail it.
  @Test func overlappingSavepointsFailTheTransaction() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    let inFirst = Gate()
    let release = Gate()
    do {
      try await client.transaction { tx in
        await withThrowingTaskGroup(of: Void.self) { group in
          group.addTask {
            try await tx.savepoint {
              inFirst.open()
              await release.wait()
            }
          }
          group.addTask {
            await inFirst.wait()
            defer { release.open() }
            try await tx.savepoint { _ = try await tx.put(Entry(id: "second", text: "t")) }
          }
          // The second savepoint is refused, and the first one then fails
          // with the same structural error.
          var errors: [String] = []
          while let next = await group.nextResult() {
            if case .failure(let error as AxtonError) = next { errors.append(error.message) }
          }
          #expect(errors == ["overlapping savepoints", "overlapping savepoints"])
        }
      }
      Issue.record("overlapping savepoints committed")
    } catch let error as AxtonError {
      #expect(error.message == "overlapping savepoints")
    }
    await client.close()
  }

  /// Cancelling the caller cancels the body: a body that then throws rolls
  /// back and its error is rethrown; one that returns commits.
  @Test func cancellingTheCallerCancelsTheBody() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    let inBody = Gate()
    let rolledBack = Task {
      try await client.transaction { tx in
        _ = try await tx.put(Entry(id: "rolled", text: "t"))
        inBody.open()
        try await Task.sleep(for: .seconds(30))
      }
    }
    await inBody.wait()
    rolledBack.cancel()
    await #expect(throws: CancellationError.self) {
      try await within(5, "the cancelled transaction") { try await rolledBack.value }
    }
    #expect(try await client.read("Entry", identity: ["id": .string("rolled")]) == nil)

    let committing = Task {
      try await client.transaction { tx in
        _ = try await tx.put(Entry(id: "committed", text: "t"))
        withUnsafeCurrentTask { $0?.cancel() }
        // A write is checked for cancellation before it is sent.
        await #expect(throws: CancellationError.self) { try await tx.put(Entry(id: "late", text: "t")) }
        // The body returns anyway: the commit proceeds.
        return Task.isCancelled
      }
    }
    #expect(try await committing.value("the cancelled body's commit") == true)
    #expect(try await client.read("Entry", identity: ["id": .string("committed")]) != nil)

    // A savepoint whose body returns in a cancelled task is still released:
    // closing a scope is not a new write.
    let released = Task {
      try await client.transaction { tx in
        try await tx.savepoint {
          _ = try await tx.put(Entry(id: "in-savepoint", text: "t"))
          withUnsafeCurrentTask { $0?.cancel() }
        }
      }
    }
    try await released.value("the savepoint released in a cancelled task")
    #expect(try await client.read("Entry", identity: ["id": .string("in-savepoint")]) != nil)
    await client.close()
  }

  /// `close()` does not wait behind a running body; the body's commands
  /// then fail, and the transaction throws.
  @Test func closeDuringTheBodyReturnsAndFailsTheTransaction() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    let inBody = Gate()
    let closed = Gate()
    let made = Mutex<Call<Void>?>(nil)
    let transaction = Task {
      try await client.transaction { tx in
        let call = try await tx.put(Entry(id: "e", text: "t"))
        made.withLock { $0 = call }
        inBody.open()
        await closed.wait()
        await expectAxtonError(.clientClosed) { try await tx.read("Entry", identity: ["id": .string("e")]) }
      }
    }
    await inBody.wait()
    try await within(5, "close does not wait for the body") { await client.close() }
    closed.open()
    await expectAxtonError(.clientClosed) { try await transaction.value }
    let call = try #require(made.withLock { $0 })
    #expect(call.status == .failed)
    await expectCallError("transaction_rolled_back") { try await call.value }
    // Reopened: nothing of it committed.
    let reopened = try await Self.open(directory)
    #expect(try await reopened.read("Entry", identity: ["id": .string("e")]) == nil)
    await reopened.close()
  }

  /// Unsent-work resolutions inside a transaction commit with it.
  @Test func resolutionsInATransactionCommitWithIt() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    let call = try await client.put(Entry(id: "e", text: "t"))
    let ordinal = try await client.recordSyncState("Entry", identity: ["id": .string("e")]).pending[0].ordinal
    let waiting = Task { try await call.value }
    // Rolled back: the drop is undone.
    await #expect(throws: BodyFailed.self) {
      try await client.transaction { tx in
        try await tx.failures.drop(ordinal)
        throw BodyFailed(tag: "undo")
      }
    }
    #expect(try await client.syncState().pending == 1)
    try await client.transaction { tx in
      try await tx.failures.retry([])
      try await tx.failures.drop(ordinal)
    }
    await expectCallError("dropped") { try await within(5, "dropped") { try await waiting.value } }
    #expect(try await client.syncState().pending == 0)
    await client.close()
  }

  /// 500 rounds of transactions racing cancellation, close and release
  /// without close: no crash, no hang, every bridge freed, and each
  /// transaction either committed all of its rows or none.
  @Test func transactionsRacingCancelCloseAndReleaseStayConsistent() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    var released: [WeakReference<Bridge>] = []
    for round in 0..<500 {
      let file = directory.file("store-\(round % 8).db")
      var client: Client? = try await openWhenReleased(file)
      let opened = client!
      released.append(WeakReference(opened.bridge))
      let id = "r\(round)"
      let transaction = Task {
        try await opened.transaction { tx in
          _ = try await tx.put(Entry(id: "\(id)-a", text: "t"))
          try await tx.savepoint { _ = try await tx.put(Entry(id: "\(id)-b", text: "t")) }
          _ = try await tx.read("Entry", identity: ["id": .string("\(id)-a")])
        }
      }
      switch round % 4 {
      case 0: transaction.cancel()
      case 1: await opened.close()
      case 2:
        try await Task.sleep(for: .microseconds(round % 5 * 40))
        transaction.cancel()
      default: break
      }
      let result = try await transaction.result("round \(round)'s transaction")
      if round % 4 != 1 {
        let rows = try await opened.readSQL(
          #"SELECT count(*) AS n FROM "Entry" WHERE "id" LIKE ?"#, parameters: [.string("\(id)-%")])
        let count = rows.first?["n"]
        switch result {
        case .success: #expect(count == .int(2), "round \(round)")
        case .failure: #expect(count == .int(0), "round \(round)")
        }
      }
      client = nil
      _ = client
    }
    let all = released
    try await eventually(30, "every bridge freed") { all.allSatisfy { $0.value == nil } }
  }
}

/// Transactions against a runtime the test plays.
@Suite struct ScriptedTransactionTests {
  /// A `cancelEffect` before the body starts means it never starts; the
  /// transaction throws the runtime's reason.
  @Test func aCancelledCallbackNeverRunsItsBody() async throws {
    let carrier = ScriptedCarrier()
    let client = try await ScriptedWatchTests.open(carrier)
    let ran = Mutex(false)
    let transaction = Task {
      try await client.transaction { _ in ran.withLock { $0 = true } }
    }
    try await eventually(5, "the transaction task") { carrier.submissions(ofType: "task").count == 1 }
    #expect(carrier.submissions(ofType: "task")[0]["command"] == .object(["kind": .string("transaction")]))
    carrier.publish(
      #"[{"type":"effect","effectId":"5","operation":{"kind":"callback","transactionId":"tx1","requestId":"2"}},"#
        + #"{"type":"cancelEffect","effectId":"5"},"#
        + #"{"type":"taskCompleted","requestId":"2","ok":false,"value":null,"error":"callback cancelled"}]"#)
    do {
      try await within(5, "the transaction") { try await transaction.value }
      Issue.record("expected the runtime's failure")
    } catch let error as AxtonError {
      #expect(error.message == "callback cancelled")
    }
    #expect(!ran.withLock { $0 })
    #expect(carrier.submissions(ofType: "callbackResult").isEmpty)
    await client.close()
  }

  /// The body runs once, its commands carry the transaction id and the
  /// savepoint scope, the result is sent after they settled, and a
  /// `transactionCallState` settles a Call nobody holds without harm.
  @Test func commandsCarryTheTransactionAndScope() async throws {
    let carrier = ScriptedCarrier()
    let client = try await ScriptedWatchTests.open(carrier)
    let transaction = Task {
      try await client.transaction { tx -> String in
        try await tx.savepoint {
          _ = try await tx.read("Entry", identity: ["id": .string("a")])
        }
        return "done"
      }
    }
    try await eventually(5, "the transaction task") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"effect","effectId":"5","operation":{"kind":"callback","transactionId":"tx1","requestId":"2"}}]"#)
    try await eventually(5, "savepoint") { carrier.submissions(ofType: "transactionCommand").count == 1 }
    carrier.publish(#"[{"type":"taskCompleted","requestId":"3","ok":true,"value":{"scope":"sp1"}}]"#)
    try await eventually(5, "read") { carrier.submissions(ofType: "transactionCommand").count == 2 }
    carrier.publish(#"[{"type":"taskCompleted","requestId":"4","ok":true,"value":null}]"#)
    try await eventually(5, "release") { carrier.submissions(ofType: "transactionCommand").count == 3 }
    #expect(carrier.submissions(ofType: "callbackResult").isEmpty, "the result went before release settled")
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"5","ok":true,"value":null},"#
        + #"{"type":"transactionCallState","callId":"nobody","state":"committed"}]"#)
    try await eventually(5, "the result") { carrier.submissions(ofType: "callbackResult").count == 1 }
    let commands = carrier.submissions(ofType: "transactionCommand")
    #expect(commands.map { $0["transactionId"] } == Array(repeating: .string("tx1"), count: 3))
    #expect(commands.map { $0["scope"] } == [nil, .string("sp1"), .string("sp1")])
    #expect(commands.map { $0["command"]?["kind"] } == [.string("savepoint"), .string("read"), .string("release")])
    #expect(
      carrier.submissions(ofType: "callbackResult")[0]
        == .object([
          "type": .string("callbackResult"), "effectId": .string("5"), "transactionId": .string("tx1"),
          "ok": .bool(true),
        ]))
    carrier.publish(#"[{"type":"taskCompleted","requestId":"2","ok":true,"value":null}]"#)
    #expect(try await within(5, "the result") { try await transaction.value } == "done")
    await client.close()
  }

  /// A command the body started and did not await fails the transaction:
  /// the result waits for it to settle, then reports the misuse.
  @Test func anUnawaitedCommandFailsTheTransaction() async throws {
    let carrier = ScriptedCarrier()
    let client = try await ScriptedWatchTests.open(carrier)
    let unawaited = Mutex<Task<Record?, any Error>?>(nil)
    let transaction = Task {
      try await client.transaction { tx in
        unawaited.withLock { holder in
          holder = Task { try await tx.read("Entry", identity: ["id": .string("a")]) }
        }
        // Return once the read was sent, without awaiting it.
        try await eventually(5, "the read sent") { carrier.submissions(ofType: "transactionCommand").count == 1 }
      }
    }
    try await eventually(5, "the transaction task") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"effect","effectId":"5","operation":{"kind":"callback","transactionId":"tx1","requestId":"2"}}]"#)
    try await eventually(5, "the read") { carrier.submissions(ofType: "transactionCommand").count == 1 }
    try await Task.sleep(for: .milliseconds(50))
    #expect(carrier.submissions(ofType: "callbackResult").isEmpty, "the result went before the read settled")
    carrier.publish(#"[{"type":"taskCompleted","requestId":"3","ok":true,"value":null}]"#)
    try await eventually(5, "the result") { carrier.submissions(ofType: "callbackResult").count == 1 }
    let result = carrier.submissions(ofType: "callbackResult")[0]
    #expect(result["ok"] == .bool(false))
    #expect(result["error"]?.stringValue?.contains("unawaited transaction operation") == true)
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"2","ok":false,"value":null,"error":"rolled back"}]"#)
    do {
      try await within(5, "the transaction") { try await transaction.value }
      Issue.record("a transaction with an unawaited command committed")
    } catch let error as AxtonError {
      #expect(error.message == "unawaited transaction operation")
    }
    _ = try await unawaited.withLock { $0 }!.result("the unawaited command")
    await client.close()
  }

  /// A savepoint still running in an unawaited task when the body returns:
  /// the transaction's result goes first, and its `release` never reaches
  /// the runtime after it.
  @Test func aSavepointEndingAfterTheResultSendsNothingMore() async throws {
    let carrier = ScriptedCarrier()
    let client = try await ScriptedWatchTests.open(carrier)
    let gate = AsyncStream<Void>.makeStream()
    let savepoint = Held<Task<Void, any Error>>()
    let inBody = Gate()
    let transaction = Task {
      try await client.transaction { tx in
        savepoint.set(
          Task {
            try await tx.savepoint {
              inBody.open()
              for await _ in gate.stream { break }
            }
          })
        // Return while the savepoint's body runs.
        try await eventually(5, "the savepoint's body") { inBody.isOpen }
      }
    }
    try await eventually(5, "the transaction task") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"effect","effectId":"5","operation":{"kind":"callback","transactionId":"tx1","requestId":"2"}}]"#)
    try await eventually(5, "savepoint") { carrier.submissions(ofType: "transactionCommand").count == 1 }
    carrier.publish(#"[{"type":"taskCompleted","requestId":"3","ok":true,"value":{"scope":"sp1"}}]"#)
    try await eventually(5, "the result") { carrier.submissions(ofType: "callbackResult").count == 1 }
    // The savepoint's body ends now, after the result.
    gate.continuation.finish()
    // Not awaited: a release that went out would wait for an answer that
    // never comes.
    let ended = Held<Result<Void, any Error>>()
    Task { ended.set(await savepoint.value!.result) }
    try await eventually(5, "the savepoint ended") { ended.value != nil }
    #expect(throws: AxtonError.self) { try ended.value!.get() }
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"2","ok":false,"value":null,"error":"rolled back"}]"#)
    _ = try await transaction.result("the transaction")
    try await eventually(5, "every route answered") { await client.bridge.pendingRoutes == 0 }
    let types = carrier.submitted.compactMap { $0["type"]?.stringValue }
    #expect(types.last(where: { $0 != "close" }) == "callbackResult", "\(types)")
    #expect(carrier.submissions(ofType: "transactionCommand").count == 1)
    await client.close()
  }

  /// The bridge refuses a command for a transaction whose result it sent,
  /// whoever asks: nothing reaches the runtime after the result.
  @Test func theBridgeSendsNothingForATransactionAfterItsResult() async throws {
    let carrier = ScriptedCarrier()
    let client = try await ScriptedWatchTests.open(carrier)
    let transaction = Task { try await client.transaction { _ in } }
    try await eventually(5, "the transaction task") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"effect","effectId":"5","operation":{"kind":"callback","transactionId":"tx1","requestId":"2"}}]"#)
    try await eventually(5, "the result") { carrier.submissions(ofType: "callbackResult").count == 1 }
    let settled = Mutex<Result<JSONValue, any Error>?>(nil)
    // Not awaited: a command that went out would wait for an answer that
    // never comes.
    let late = Task {
      try await client.bridge.transactionCommand(
        "tx1", scope: "sp1", ["kind": .string("release"), "scope": .string("sp1")], cancellable: false,
        onSettle: { result in settled.withLock { $0 = result } })
    }
    try await eventually(5, "onSettle called") { settled.withLock { $0 } != nil }
    await expectAxtonError(.transactionClosed) { try await late.value }
    #expect(carrier.submissions(ofType: "transactionCommand").isEmpty)
    carrier.publish(#"[{"type":"taskCompleted","requestId":"2","ok":true,"value":null}]"#)
    try await within(5, "the transaction") { try await transaction.value }
    // Once the transaction settled, its id is forgotten.
    try await eventually(5, "the fence lifted") { await client.bridge.answeredTransactionCount == 0 }
    await client.close()
  }

  /// Close before the callback is claimed: the body never starts.
  @Test func closeBeforeTheCallbackStartsNeverRunsTheBody() async throws {
    let carrier = ScriptedCarrier()
    let client = try await ScriptedWatchTests.open(carrier)
    let ran = Mutex(false)
    let transaction = Task {
      try await client.transaction { _ in ran.withLock { $0 = true } }
    }
    try await eventually(5, "the transaction task") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"effect","effectId":"5","operation":{"kind":"callback","transactionId":"tx1","requestId":"2"}},"#
        + #"{"type":"runtimeClosed"}]"#)
    await expectAxtonError(.clientClosed) { try await within(5, "closed") { try await transaction.value } }
    #expect(!ran.withLock { $0 })
    await client.close()
  }
}
