@testable import Axton
import Foundation
import Testing

/// Expect `body` to throw an `AxtonError` with `code`.
func expectAxtonError<T: Sendable>(
  _ code: AxtonError.Code, within seconds: Double = 10, sourceLocation: SourceLocation = #_sourceLocation,
  _ body: @escaping @Sendable () async throws -> T
) async {
  do {
    _ = try await within(seconds, "AxtonError \(code.rawValue)", body)
    Issue.record("expected AxtonError \(code.rawValue)", sourceLocation: sourceLocation)
  } catch let error as AxtonError {
    #expect(error.code == code, "\(error)", sourceLocation: sourceLocation)
  } catch {
    Issue.record("expected AxtonError \(code.rawValue), got \(error)", sourceLocation: sourceLocation)
  }
}

/// Expect `body` to throw a `CallError` with `code`; answers it.
@discardableResult
func expectCallError<T: Sendable>(
  _ code: String, within seconds: Double = 10, sourceLocation: SourceLocation = #_sourceLocation,
  _ body: @escaping @Sendable () async throws -> T
) async -> CallError? {
  do {
    _ = try await within(seconds, "CallError \(code)", body)
    Issue.record("expected CallError \(code)", sourceLocation: sourceLocation)
  } catch let error as CallError {
    #expect(error.code == code, "\(error)", sourceLocation: sourceLocation)
    return error
  } catch {
    Issue.record("expected CallError \(code), got \(error)", sourceLocation: sourceLocation)
  }
  return nil
}

/// The client against the real Rust core, through the XCFramework.
@Suite struct ClientTests {
  @Test func opensWritesReadsBackClosesAndReopens() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    #expect(!client.clientId.isEmpty)

    let call = try await client.put(Entry(id: "e1", text: "hello", note: "n"))
    #expect(call.status == .pending)
    _ = try await client.put(Entry(id: "e2", text: "world"))

    // Local acceptance: the rows are there before any network.
    let entries = LiveModel<Entry>(client)
    #expect(try await entries.get(EntryIdentity(id: "e1")) == Entry(id: "e1", text: "hello", note: "n"))
    #expect(try await entries.get(EntryIdentity(id: "missing")) == nil)
    #expect(
      try await entries.query(orderBy: [EntryOrder(field: "id", descending: true)]).map(\.id)
        == ["e2", "e1"])
    #expect(try await entries.query(where: EntryFilter(note: .null)).map(\.id) == ["e2"])
    #expect(try await entries.query(limit: 1).count == 1)
    #expect(
      try await client.readSQL(
        #"SELECT "text" FROM "Entry" WHERE "id" = ?"#, parameters: [.string("e2")])
        == [["text": .string("world")]])

    let state = try await client.syncState()
    #expect(state.clientId == client.clientId)
    #expect(state.pending == 2)
    #expect(state.cursors == ["User:a": Int?.none])
    #expect(state.rejections == [])
    let record = try await entries.syncState(EntryIdentity(id: "e1"))
    #expect(record.pending.map(\.name) == ["PutEntry"])
    #expect(record.pending.first?.phase == .queued)
    #expect(try await client.pendingTasks() == [])

    await client.close()
    await client.close()  // idempotent
    await expectAxtonError(.clientClosed) {
      try await client.read("Entry", identity: ["id": .string("e1")])
    }

    // Reopened at once: identity and queued work are durable.
    let reopened = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    #expect(reopened.clientId == client.clientId)
    #expect(try await LiveModel<Entry>(reopened).get(EntryIdentity(id: "e2"))?.text == "world")
    #expect(try await reopened.syncState().pending == 2)
    await reopened.close()
  }

  /// Design §8 risk 13: is the Store's file lock released before `close()`
  /// returns? Reopen the same file right after, many times, with no retry.
  @Test func closeReleasesTheStoreBeforeReturning() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    for round in 0..<100 {
      let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
      if round == 0 { _ = try await client.put(Entry(id: "e", text: "t")) }
      await client.close()
    }
    let last = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    #expect(try await last.syncState().pending == 1)
    await last.close()
  }

  @Test func aSecondOpenOfTheSameFileIsStoreInUse() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let first = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    await expectAxtonError(.storeInUse) {
      try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    }
    await first.close()
  }

  /// `"User:\(uuid)"` is uppercase, and the server would answer that Stream
  /// 403: the mistake is refused at open, before any file exists. Lowercase
  /// UUID text and uppercase letters that are not a UUID are fine.
  @Test func aStreamSpellingAUUIDInUppercaseIsRefusedBeforeOpening() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let id = UUID(uuidString: "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!
    let mixed = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3C4d"
    for stream in [
      "User:\(id)", "User:\(id.uuidString)", "Pair:\(id.uuidString.lowercased())/\(id)", "User:\(mixed)",
      "user-\(id)",
    ] {
      await expectAxtonError(.invalidArgument) {
        try await Client.open(at: directory.file(), schema: entrySchema, stream: stream)
      }
      #expect(!FileManager.default.fileExists(atPath: directory.file().path))
    }
    // Not UUIDs: no UUID-shaped run, or one inside a longer hex token.
    let accepted = [
      "User:\(id.uuidString.lowercased())", "Team:Design", "Team-A", "User:ABCDEF",
      "Key:\(id.uuidString)AB", "Key:AB\(id.uuidString)", "Key:X\(id.uuidString)",
    ]
    for (index, stream) in accepted.enumerated() {
      let client = try await Client.open(at: directory.file("\(index).db"), schema: entrySchema, stream: stream)
      await client.close()
    }
  }

  @Test func aFailedOpenThrowsTheRuntimesReasonAndReleasesTheFile() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    await expectAxtonError(.unclassified) {
      try await Client.open(
        at: directory.file("missing/dir/store.db"), schema: entrySchema, stream: "User:a")
    }
    await expectAxtonError(.unclassified) {
      try await Client.open(at: directory.file(), schema: Schema(json: "{"), stream: "User:a")
    }
    await expectAxtonError(.unclassified) {
      try await Client.open(
        at: directory.file(), schema: Schema(json: #"{"models":"no"}"#), stream: "User:a")
    }
    await expectAxtonError(.unclassified) {
      try await Client.open(
        at: directory.file(), schema: entrySchema, stream: "User:a",
        prerequisites: ["Undeclared": { _ in }])
    }
    // Every failed open closed its runtime and released the file.
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    await client.close()
  }

  /// Release without `close()`: the bridge's `deinit` detaches, which must
  /// never deadlock with the wake, and frees the wake box; the runtime then
  /// closes and lets the file go. In a loop, so a race shows.
  @Test func releaseWithoutCloseNeitherDeadlocksNorLeaks() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    var released: [(WeakReference<Bridge>, WeakReference<WakeBox>)] = []
    for round in 0..<100 {
      let file = directory.file("store-\(round % 4).db")
      // The previous runtime for this file may still be closing.
      var client: Client? = try await openWhenReleased(file)
      released.append((WeakReference(client!.bridge), client!.bridge.wakeBox))
      _ = try await client!.put(Entry(id: "e\(round)", text: "t"))
      #expect(try await client!.read("Entry", identity: ["id": .string("e\(round)")]) != nil)
      client = nil
    }
    let all = released
    try await eventually(10, "every released bridge and wake box freed") {
      all.allSatisfy { $0.0.value == nil && $0.1.value == nil }
    }
    // Every write survived its runtime's close.
    for slot in 0..<4 {
      let client = try await openWhenReleased(directory.file("store-\(slot).db"))
      #expect(try await client.syncState().pending == 25)
      await client.close()
    }
  }

  /// Many callers at once, many wakes: every completion is dispatched in the
  /// order Rust published it, which for the Store's FIFO worker is the
  /// admission order, and every caller gets its own answer.
  @Test func aDrainStormFromManyConcurrentCallersStaysOrdered() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    await client.bridge.startLog()
    let callers = 32
    let rounds = 25
    try await withThrowingTaskGroup(of: Void.self) { group in
      for caller in 0..<callers {
        group.addTask {
          for round in 0..<rounds {
            let id = "c\(caller)-r\(round)"
            _ = try await client.put(Entry(id: id, text: "\(caller):\(round)"))
            // Read your own write, through two kinds of read.
            let row = try await client.read("Entry", identity: ["id": .string(id)])
            #expect(row?["text"] == .string("\(caller):\(round)"))
            let rows = try await client.query("Entry", ["filter": .object(["id": .string(id)])])
            #expect(rows.count == 1)
          }
        }
      }
      try await group.waitForAll()
    }
    let log = await client.bridge.takeLog()
    #expect(log.submitted.count == callers * rounds * 3)
    #expect(log.completed == log.submitted, "completions dispatched out of admission order")
    #expect(try await client.syncState().pending == callers * rounds)
    let count = try await client.readSQL(#"SELECT count(*) AS n FROM "Entry""#)
    #expect(count.first?["n"] == .int(callers * rounds))
    await client.close()
  }

  @Test func closeFailsWaitersAndCallsWithClientClosed() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    let call = try await client.put(Entry(id: "e", text: "t"))
    // Offline, `value` waits; close ends the wait, not the Mutation.
    let waiting = Task { try await call.value }
    try await Task.sleep(for: .milliseconds(20))
    await client.close()
    await expectCallError("client.closed") { try await waiting.value }
    await expectCallError("client.closed") { try await call.value }
    await expectAxtonError(.clientClosed) { try await client.put(Entry(id: "f", text: "t")) }
    await expectAxtonError(.clientClosed) {
      try await client.invokeQuery("Lookup", version: 1, arguments: [:]) { $0 }
    }
  }

  /// A Call settles from `callCompleted`: dropping the queued Mutation
  /// completes it as `dropped`, and the optimistic row goes.
  @Test func aDroppedMutationsCallFailsWithDropped() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    let call = try await client.put(Entry(id: "e", text: "t"))
    let waiting = Task { try await call.value }
    let record = try await client.recordSyncState("Entry", identity: ["id": .string("e")])
    // `failures.drop` arrives with the unsent-work unit; the command is the same.
    _ = try await client.write([
      "kind": .string("discard"), "ordinal": .int(record.pending[0].ordinal),
    ])
    await expectCallError("dropped") {
      try await within(5, "the dropped call settles") { try await waiting.value }
    }
    #expect(call.status == .failed)
    // A later wait answers at once from the settled state.
    let error = await expectCallError("dropped") { try await call.value }
    #expect(error?.execution == .rejected)
    #expect(try await client.read("Entry", identity: ["id": .string("e")]) == nil)
    await client.close()
  }

  /// The release-vs-wake race: each client is released while answers to
  /// reads its callers abandoned are still arriving, so wakes and drains run
  /// against a bridge that is going away. 1,000 rounds.
  @Test func releaseRacingWakesOfCancelledReadsNeitherDeadlocksNorLeaks() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    var released: [(WeakReference<Bridge>, WeakReference<WakeBox>)] = []
    for round in 0..<1000 {
      var client: Client? = try await openWhenReleased(directory.file("store-\(round % 8).db"))
      let bridge = client!.bridge
      released.append((WeakReference(bridge), bridge.wakeBox))
      let reads = (0..<4).map { _ in
        Task { [bridge] in
          try await bridge.task(
            ["kind": .string("sql"), "sql": .string(#"SELECT count(*) AS n FROM "Entry""#),
             "parameters": .array([])],
            cancellable: true)
        }
      }
      for read in reads { read.cancel() }
      client = nil
      for read in reads { _ = try await read.result("a cancelled read") }
    }
    let all = released
    try await eventually(30, "every released bridge and wake box freed") {
      all.allSatisfy { $0.0.value == nil && $0.1.value == nil }
    }
  }

  /// `open` is not interrupted, but a cancelled caller does not get the
  /// client: it is closed and the file released before `open` throws.
  @Test func cancellingOpenThrowsCancellationAndReleasesTheFile() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let file = directory.file()
    let opening = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await Client.open(at: file, schema: entrySchema, stream: "User:a")
    }
    await #expect(throws: CancellationError.self) { _ = try await opening.value("the cancelled open") }
    // Released before `open` threw: no wait for a closing runtime.
    let client = try await Client.open(at: file, schema: entrySchema, stream: "User:a")
    await client.close()
  }

  /// The registry holds Calls weakly, and a released Call's entry goes.
  @Test func releasingACallRemovesItsRegistryEntry() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    let kept = try await client.put(Entry(id: "kept", text: "t"))
    for index in 0..<50 { _ = try await client.put(Entry(id: "e\(index)", text: "t")) }
    try await eventually(5, "released Calls unregistered") {
      await client.bridge.registeredCalls == 1
    }
    #expect(kept.status == .pending)
    await client.close()
  }

  @Test func resetStoreRefusesPendingWorkUnlessDiscarded() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    _ = try await client.put(Entry(id: "e", text: "t"))
    await #expect(throws: AxtonError.self) { try await client.resetStore() }
    try await client.resetStore(discardPending: true)
    #expect(try await client.read("Entry", identity: ["id": .string("e")]) == nil)
    #expect(try await client.syncState().pending == 0)
    await client.close()
  }
}
