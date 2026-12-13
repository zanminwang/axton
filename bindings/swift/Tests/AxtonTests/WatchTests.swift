@testable import Axton
import Foundation
import Synchronization
import Testing

/// Everything one consumer of a sequence saw: its elements and how it ended.
final class Collector<Element: Sendable>: Sendable {
  private struct State {
    var values: [Element] = []
    var ended: Result<Void, any Error>?
  }
  private let state = Mutex(State())

  var values: [Element] { state.withLock { $0.values } }
  var last: Element? { state.withLock { $0.values.last } }
  var ended: Result<Void, any Error>? { state.withLock { $0.ended } }
  var endedCleanly: Bool {
    if case .success? = ended { return true }
    return false
  }

  func add(_ value: Element) { state.withLock { $0.values.append(value) } }
  func end(_ result: Result<Void, any Error>) { state.withLock { $0.ended = result } }

  /// Iterate `sequence` in a task of its own, `pause` after each element.
  static func consume<S: AsyncSequence & Sendable>(
    _ sequence: S, pause: Duration = .zero
  ) -> (Task<Void, Never>, Collector<Element>) where S.Element == Element {
    let collector = Collector<Element>()
    let task = Task {
      do {
        for try await value in sequence {
          collector.add(value)
          if pause > .zero { try? await Task.sleep(for: pause) }
        }
        collector.end(.success(()))
      } catch {
        collector.end(.failure(error))
      }
    }
    return (task, collector)
  }
}

/// All `.invalidRow` reports, collected from `onReport`.
final class Reports: Sendable {
  private let state = Mutex<[ClientReport]>([])
  var all: [ClientReport] { state.withLock { $0 } }
  var invalidRows: [Record] {
    all.compactMap { if case .invalidRow(_, let row, _) = $0 { row } else { nil } }
  }
  func add(_ report: ClientReport) { state.withLock { $0.append(report) } }
}

extension Client {
  /// Remove a queued `PutEntry` and its optimistic row: a delete, for watches.
  func discard(_ id: String) async throws {
    let record = try await recordSyncState("Entry", identity: ["id": .string(id)])
    try await failures.drop(record.pending[0].ordinal)
  }
}

/// Watches and unsent work against the real core.
@Suite struct WatchTests {
  @Test func aWatchDeliversTheCommittedRowsThenEachChange() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    _ = try await client.put(Entry(id: "e1", text: "a"))
    let (task, all) = Collector.consume(LiveModel<Entry>(client).watch())
    let (filteredTask, filtered) = Collector.consume(
      LiveModel<Entry>(client).watch(where: EntryFilter(text: "b")))
    try await eventually(5, "the first value") { all.last?.map(\.id) == ["e1"] }
    try await eventually(5, "the filtered first value") { filtered.last?.map(\.id) == [] }
    _ = try await client.put(Entry(id: "e2", text: "b"))
    _ = try await client.put(Entry(id: "e0", text: "c"))
    try await eventually(5, "inserts") { all.last?.map(\.id) == ["e0", "e1", "e2"] }
    try await eventually(5, "the filtered insert") { filtered.last?.map(\.id) == ["e2"] }
    try await client.discard("e1")
    try await eventually(5, "a delete") { all.last?.map(\.id) == ["e0", "e2"] }
    #expect(all.last?.first == Entry(id: "e0", text: "c"))
    // Rust suppresses identical results: a change elsewhere yields nothing here.
    let seen = filtered.values.count
    _ = try await client.put(Entry(id: "e3", text: "d"))
    try await eventually(5, "the unfiltered watch saw it") { all.last?.count == 3 }
    #expect(filtered.values.count == seen)
    task.cancel()
    filteredTask.cancel()
    await client.close()
  }

  /// Cancelling the consuming task ends iteration without an error and
  /// removes the observer in Rust; so does leaving the loop.
  @Test func cancellingOrLeavingTheLoopRemovesTheObserver() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    let (task, seen) = Collector.consume(LiveModel<Entry>(client).watch())
    try await eventually(5, "registered") { await client.bridge.registeredObservers == 1 }
    try await eventually(5, "the first value") { seen.values.count == 1 }
    task.cancel()
    try await task.value("task to end")
    #expect(seen.endedCleanly)
    try await eventually(5, "unwatched") { await client.bridge.registeredObservers == 0 }

    for try await rows in LiveModel<Entry>(client).watch() {
      #expect(rows.isEmpty)
      break
    }
    try await eventually(5, "the dropped iterator unwatched") {
      await client.bridge.registeredObservers == 0
    }
    // Rust publishes nothing more for them, and every request was answered.
    _ = try await client.put(Entry(id: "e", text: "t"))
    try await eventually(5, "every route answered") { await client.bridge.pendingRoutes == 0 }
    #expect(seen.values.count == 1)
    await client.close()
  }

  /// Close ends every watch without an error, and a watch started after
  /// close ends at once.
  @Test func closeEndsWatchesWithoutError() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    let (task, seen) = Collector.consume(LiveModel<Entry>(client).watch())
    let (sqlTask, sql) = Collector.consume(client.watchSQL(#"SELECT "id" FROM "Entry""#))
    let (countTask, count) = Collector.consume(client.outbound.watchPendingCount())
    try await eventually(5, "three registered") { await client.bridge.registeredObservers == 3 }
    await client.close()
    try await task.value("task to end")
    try await sqlTask.value("sqlTask to end")
    try await countTask.value("countTask to end")
    #expect(seen.endedCleanly && sql.endedCleanly && count.endedCleanly)
    var iterator = LiveModel<Entry>(client).watch().makeAsyncIterator()
    #expect(try await next(&iterator, "a watch started after close") == nil)
    #expect(try await next(&iterator, "its next element") == nil)
  }

  /// A row that does not decode is reported once and holds back delivery
  /// while the array contains it; the last good rows stay what was delivered.
  @Test func anUndecodableRowIsReportedOnceAndHoldsBackDelivery() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a", onReport: reports.add)
    struct Bad: Error {}
    let watch = client.watch("Entry") { record -> Entry in
      let entry = try Entry(record: record)
      if entry.text == "bad" { throw Bad() }
      return entry
    }
    let (task, seen) = Collector.consume(watch)
    _ = try await client.put(Entry(id: "g1", text: "good"))
    try await eventually(5, "g1") { seen.last?.map(\.id) == ["g1"] }
    _ = try await client.put(Entry(id: "b", text: "bad"))
    try await eventually(5, "reported") { reports.invalidRows.count == 1 }
    _ = try await client.put(Entry(id: "g2", text: "good"))
    try await eventually(5, "the core published g2") {
      (try? await client.readSQL(#"SELECT "id" FROM "Entry""#).count) == 3
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(seen.last?.map(\.id) == ["g1"])
    try await client.discard("b")
    try await eventually(5, "delivery resumes") { seen.last?.map(\.id) == ["g1", "g2"] }
    #expect(reports.invalidRows == [["id": .string("b"), "text": .string("bad"), "note": .null]])
    // Never a delivery with the bad row, nor one without it while it existed.
    #expect(seen.values.map { $0.map(\.id) }.suffix(2) == [["g1"], ["g1", "g2"]])
    task.cancel()
    await client.close()
  }

  /// A consumer that does not take values gets only the newest one when it
  /// comes back: 200 changes while it is away, at most two deliveries after.
  @Test func aSlowConsumerSkipsToTheNewestValue() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    let watch = LiveModel<Entry>(client).watch()
    let iteration = WatchIteration(bridge: watch.bridge, command: watch.command, start: watch.start)
    #expect(try await within(5, "the first value") { try await iteration.next() } == [])
    for index in 0..<200 { _ = try await client.put(Entry(id: "e\(index)", text: "t")) }
    try await eventually(5, "every request answered") { await client.bridge.pendingRoutes == 0 }
    var deliveries = 0
    var rows: [Entry]? = []
    while rows?.count != 200 {
      rows = try await within(5, "the newest value") { try await iteration.next() }
      deliveries += 1
    }
    #expect(deliveries <= 2, "\(deliveries) deliveries after 200 changes")
    iteration.cancel()
    await client.close()
  }

  @Test func watchSQLRerunsAfterACommitToATableItReads() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    let (task, seen) = Collector.consume(
      client.watchSQL(#"SELECT "id" FROM "Entry" WHERE "text" = ? ORDER BY "id""#, parameters: [.string("x")]))
    try await eventually(5, "the first value") { seen.last == [] }
    _ = try await client.put(Entry(id: "b", text: "x"))
    _ = try await client.put(Entry(id: "a", text: "x"))
    try await eventually(5, "both") { seen.last == [["id": .string("a")], ["id": .string("b")]] }
    task.cancel()
    await client.close()
  }

  /// `resetStore` does not end Model, SQL or unsent-work watches.
  @Test func resetStoreKeepsWatches() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    let (task, seen) = Collector.consume(LiveModel<Entry>(client).watch())
    let (countTask, count) = Collector.consume(client.outbound.watchPendingCount())
    _ = try await client.put(Entry(id: "e", text: "t"))
    try await eventually(5, "the row") { seen.last?.count == 1 }
    try await eventually(5, "one pending") { count.last == 1 }
    try await client.resetStore(discardPending: true)
    try await eventually(5, "emptied") { seen.last?.count == 0 }
    try await eventually(5, "none pending") { count.last == 0 }
    _ = try await client.put(Entry(id: "f", text: "t"))
    try await eventually(5, "still live") { seen.last?.map(\.id) == ["f"] }
    #expect(seen.ended == nil && count.ended == nil)
    task.cancel()
    countTask.cancel()
    await client.close()
  }

  /// Unsent work: the pending count, refusals (none offline) and a Mutation
  /// blocked on a failed prerequisite, retried and dropped.
  @Test func unsentWorkIsWatchedAndResolved() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let attempts = Mutex(0)
    let client = try await Client.open(
      at: directory.file(), schema: prerequisiteSchema, stream: "User:a",
      prerequisites: [
        "RemoteBlob": { _ in
          attempts.withLock { $0 += 1 }
          throw AxtonError(.unclassified, message: "upload failed")
        }
      ])
    let (countTask, count) = Collector.consume(client.outbound.watchPendingCount())
    let (rejectionsTask, rejections) = Collector.consume(client.rejections.watch())
    let (failuresTask, failures) = Collector.consume(client.failures.watch())
    try await eventually(5, "first values") {
      count.last == 0 && rejections.last == [] && failures.last == []
    }
    let call = try await client.put(Entry(id: "e", text: "t", note: "blob"))
    try await eventually(5, "one pending") { count.last == 1 }
    try await eventually(5, "the failed Mutation") { failures.last?.count == 1 }
    let failed = try #require(failures.last?.first)
    #expect(failed.name == "PutEntry" && failed.version == 1 && failed.id == failed.ordinal)
    #expect(failed.mutation.operations.map(\.kind) == [.create])
    #expect(failed.mutation.operations.first?.identity == ["id": .string("e")])
    #expect(failed.tasks.map(\.name) == ["RemoteBlob"])
    #expect(failed.tasks.first?.arguments == ["key": .string("blob")])
    #expect(failed.tasks.first?.error.contains("upload failed") == true)

    try await client.failures.retry(failed.tasks.map(\.key))
    try await eventually(5, "run again") { attempts.withLock { $0 } >= 2 }
    try await eventually(5, "failed again") { failures.last?.count == 1 }

    try await client.failures.drop(failed.ordinal)
    await expectCallError("dropped") { try await within(5, "dropped") { try await call.value } }
    try await eventually(5, "none pending") { count.last == 0 && failures.last == [] }
    #expect(try await client.rejections.get(failed.ordinal) == nil)
    for task in [countTask, rejectionsTask, failuresTask] { task.cancel() }
    await client.close()
  }

  /// Close racing delivery, 500 rounds: every consumer ends without an error
  /// and no observer is left behind.
  @Test func closeDuringDeliveryEndsCleanly() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    for round in 0..<500 {
      let client = try await Client.open(
        at: directory.file("store-\(round % 4).db"), schema: entrySchema, stream: "User:a")
      let (task, seen) = Collector.consume(LiveModel<Entry>(client).watch())
      let writer = Task {
        for index in 0..<5 { _ = try? await client.put(Entry(id: "r\(round)-\(index)", text: "t")) }
      }
      if round % 2 == 0 { try await Task.sleep(for: .microseconds(round % 7 * 50)) }
      await client.close()
      try await writer.value("writer to end")
      try await within(5, "round \(round) ends") { await task.value }
      #expect(seen.endedCleanly, "round \(round): \(String(describing: seen.ended))")
      #expect(await client.bridge.registeredObservers == 0)
    }
  }

  /// Release without close while watches run, 500 rounds: cancelling the
  /// consumer lets the last reference go, and every bridge is freed.
  @Test func releaseWithoutCloseAfterWatchingFreesTheBridge() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    var released: [WeakReference<Bridge>] = []
    for round in 0..<500 {
      var client: Client? = try await openWhenReleased(directory.file("store-\(round % 8).db"))
      released.append(WeakReference(client!.bridge))
      let watch = LiveModel<Entry>(client!).watch()
      let (task, seen) = Collector.consume(watch)
      if round % 2 == 0 {
        try await eventually(5, "a value") { seen.values.count == 1 }
      }
      _ = try await client!.put(Entry(id: "e\(round)", text: "t"))
      client = nil
      task.cancel()
      try await task.value("task to end")
    }
    let all = released
    try await eventually(30, "every released bridge freed") { all.allSatisfy { $0.value == nil } }
  }
}

/// Watches against a runtime the test plays: what the core cannot be made to
/// send on demand.
@Suite struct ScriptedWatchTests {
  static func open(_ carrier: ScriptedCarrier) async throws -> Client {
    try await Client.open(
      carrier: carrier, at: URL(fileURLWithPath: "/unused"), schema: entrySchema, stream: "User:a",
      connection: nil, prerequisites: [:], onReport: nil)
  }

  static let rows = #"[{"id":"a","text":"t","note":null},{"id":"b","text":"t","note":null}]"#

  /// A patch that does not fit asks for one full result; patches are ignored
  /// until it arrives, and then delivery resumes from it.
  @Test func aPatchThatDoesNotFitAsksOnceForAFullResult() async throws {
    let carrier = ScriptedCarrier()
    let client = try await Self.open(carrier)
    let watch = LiveModel<Entry>(client).watch()
    let iteration = WatchIteration(bridge: watch.bridge, command: watch.command, start: watch.start)
    let first = Task { try await iteration.next() }
    try await eventually(5, "the watch task") { carrier.submissions(ofType: "task").count == 1 }
    let submitted = carrier.submissions(ofType: "task")[0]
    #expect(submitted["command"]?["spec"]?["delivery"] == .string("splice-v1"))
    #expect(submitted["command"]?["spec"]?["filter"] == .object([:]))
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"2","ok":true,"value":{"observerId":"9"}},"#
        + #"{"type":"observerChanged","observerId":"9","snapshot":{"kind":"watch","protocol":"splice-v1","version":1,"rows":\#(Self.rows)}}]"#
    )
    #expect(try await within(5, "first") { try await first.value }?.map(\.id) == ["a", "b"])
    // Wrong base version, then an out-of-range splice: one `watchSnapshot`.
    carrier.publish(
      #"[{"type":"observerChanged","observerId":"9","snapshot":{"kind":"watch","protocol":"splice-v1","baseVersion":7,"version":8,"splices":[]}},"#
        + #"{"type":"observerChanged","observerId":"9","snapshot":{"kind":"watch","protocol":"splice-v1","baseVersion":1,"version":2,"splices":[{"index":5,"deleteCount":0,"rows":[]}]}}]"#
    )
    try await eventually(5, "a snapshot asked for") {
      carrier.submissions(ofType: "task").count == 2
    }
    let ask = carrier.submissions(ofType: "task")[1]["command"]
    #expect(ask == .object(["kind": .string("watchSnapshot"), "observerId": .string("9")]))
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"3","ok":true,"value":null},"#
        + #"{"type":"observerChanged","observerId":"9","snapshot":{"kind":"watch","protocol":"splice-v1","version":5,"rows":[{"id":"c","text":"t","note":null}]}},"#
        + #"{"type":"observerChanged","observerId":"9","snapshot":{"kind":"watch","protocol":"splice-v1","baseVersion":5,"version":6,"splices":[{"index":0,"deleteCount":0,"rows":[{"id":"0","text":"t","note":null}]},{"index":2,"deleteCount":0,"rows":[{"id":"d","text":"t","note":null}]},{"index":1,"deleteCount":1,"rows":[{"id":"c","text":"u","note":null}]}]}}]"#
    )
    // The batch is dispatched in one drain: once its completion is in, so
    // are both snapshots, and only the newest array waits.
    try await eventually(5, "the batch dispatched") { await client.bridge.pendingRoutes == 0 }
    let second = try await within(5, "after recovery") { try await iteration.next() }
    // Only the newest array is handed over: the full result was replaced.
    #expect(second?.map(\.id) == ["0", "c", "d"])
    #expect(second?.last?.id == "d" && second?.dropFirst().first?.text == "u")
    #expect(carrier.submissions(ofType: "task").count == 2, "asked more than once")
    await client.close()
  }

  /// No delivery after close: an element not yet taken is dropped.
  @Test func nothingIsDeliveredAfterClose() async throws {
    let carrier = ScriptedCarrier()
    let client = try await Self.open(carrier)
    let watch = client.watchSQL("SELECT 1")
    let iteration = WatchIteration(bridge: watch.bridge, command: watch.command, start: watch.start)
    let first = Task { try await iteration.next() }
    try await eventually(5, "the watch task") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"2","ok":true,"value":{"observerId":"4"}},"#
        + #"{"type":"observerChanged","observerId":"4","snapshot":{"kind":"watch","rows":[]}}]"#)
    #expect(try await within(5, "first") { try await first.value } == [])
    carrier.publish(
      #"[{"type":"observerChanged","observerId":"4","snapshot":{"kind":"watch","rows":[{"n":1}]}}]"#)
    await client.close()
    #expect(try await within(5, "the end after close") { try await iteration.next() } == nil)
  }

  /// A terminal snapshot ends the observer; a cancelled registration that the
  /// runtime answers later is unwatched at once.
  @Test func aRegistrationAnsweredAfterCancelIsUnwatched() async throws {
    let carrier = ScriptedCarrier()
    let client = try await Self.open(carrier)
    let watch = client.outbound.watchPendingCount()
    let task = Task {
      for try await _ in watch {}
    }
    try await eventually(5, "the watch task") { carrier.submissions(ofType: "task").count == 1 }
    task.cancel()
    _ = try await task.result("the cancelled watch")
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"2","ok":true,"value":{"observerId":"6"}},"#
        + #"{"type":"observerChanged","observerId":"6","snapshot":{"kind":"pending","count":3}}]"#)
    try await eventually(5, "unwatched") { carrier.submissions(ofType: "task").count == 2 }
    #expect(
      carrier.submissions(ofType: "task")[1]["command"]
        == .object(["kind": .string("unwatch"), "observerId": .string("6")]))
    #expect(await client.bridge.registeredObservers == 0)
    await client.close()
  }

  /// Cancelling a registered watch tells the runtime to drop the observer:
  /// one `unwatch` with its id. Without it Rust would keep publishing to an
  /// observer nobody reads.
  @Test func cancellingAWatchUnwatchesItsObserver() async throws {
    let carrier = ScriptedCarrier()
    let client = try await Self.open(carrier)
    let (task, seen) = Collector.consume(client.outbound.watchPendingCount())
    try await eventually(5, "the watch task") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"2","ok":true,"value":{"observerId":"6"}},"#
        + #"{"type":"observerChanged","observerId":"6","snapshot":{"kind":"pending","count":3}}]"#)
    try await eventually(5, "the first value") { seen.values.count == 1 }
    #expect(carrier.submissions(ofType: "task").count == 1)
    task.cancel()
    try await task.value("task to end")
    try await eventually(5, "unwatched") { carrier.submissions(ofType: "task").count == 2 }
    #expect(
      carrier.submissions(ofType: "task")[1]["command"]
        == .object(["kind": .string("unwatch"), "observerId": .string("6")]))
    await client.close()
  }

  /// A registration the runtime refuses ends iteration with its error.
  @Test func aRefusedRegistrationThrows() async throws {
    let carrier = ScriptedCarrier()
    let client = try await Self.open(carrier)
    let (task, seen) = Collector.consume(client.watchSQL("DELETE FROM x"))
    try await eventually(5, "the watch task") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"2","ok":false,"value":null,"error":"only SELECT"}]"#)
    try await task.value("task to end")
    guard case .failure(let error as AxtonError)? = seen.ended else {
      Issue.record("expected an AxtonError, got \(String(describing: seen.ended))")
      return
    }
    #expect(error.message == "only SELECT")
    await client.close()
  }
}

/// The splice receiver on its own.
@Suite struct ModelRowsTests {
  struct Bad: Error {}

  static func decoder() -> ModelRows<String> {
    ModelRows(model: "M") { record in
      let id: String = try record.value("id")
      if id.hasPrefix("bad") { throw Bad() }
      return id
    }
  }

  static func row(_ id: String) -> JSONValue { .object(["id": .string(id)]) }

  static func full(_ version: Int, _ ids: [String]) -> Record {
    [
      "kind": .string("watch"), "protocol": .string("splice-v1"), "version": .int(version),
      "rows": .array(ids.map(row)),
    ]
  }

  static func patch(_ base: Int, _ splices: [(Int, Int, [String])]) -> Record {
    [
      "kind": .string("watch"), "protocol": .string("splice-v1"), "baseVersion": .int(base),
      "version": .int(base + 1),
      "splices": .array(
        splices.map {
          .object(["index": .int($0.0), "deleteCount": .int($0.1), "rows": .array($0.2.map(row))])
        }),
    ]
  }

  static func value(_ decoded: Decoded<[String]>) -> [String]? {
    if case .element(let value) = decoded { value } else { nil }
  }

  @Test func splicesApplyInOrderAndOnlyInsertedRowsDecode() {
    var decoder = Self.decoder()
    var reported: [ClientReport] = []
    #expect(Self.value(decoder.decode(Self.full(1, ["a", "b", "c"])) { reported.append($0) }) == ["a", "b", "c"])
    #expect(
      Self.value(decoder.decode(Self.patch(1, [(1, 1, []), (0, 0, ["0"]), (3, 0, ["d", "e"])])) { reported.append($0) })
        == ["0", "a", "c", "d", "e"])
    #expect(Self.value(decoder.decode(Self.patch(2, [(0, 5, ["x"])])) { reported.append($0) }) == ["x"])
    #expect(reported.isEmpty)
  }

  @Test func aBadPatchRecoversThroughOneFullResult() {
    var decoder = Self.decoder()
    _ = decoder.decode(Self.full(3, ["a"])) { _ in }
    for bad in [
      Self.patch(2, []),  // wrong base
      Self.patch(3, [(2, 0, [])]),  // index beyond the end
      Self.patch(3, [(0, 2, [])]),  // deletes beyond the end
      ["kind": .string("watch"), "protocol": .string("splice-v1"), "baseVersion": .int(3), "version": .int(5),
       "splices": .array([])],  // skips a version
      Self.full(3, ["b"]),  // a full result that is not newer
      ["kind": .string("other"), "rows": .array([])],
    ] as [Record] {
      var copy = decoder
      guard case .resnapshot = copy.decode(bad, report: { _ in }) else {
        Issue.record("\(bad) did not ask for a full result")
        continue
      }
      // Recovering: patches are ignored, and only once is a result asked for.
      guard case .nothing = copy.decode(Self.patch(3, [(0, 0, ["z"])]), report: { _ in }) else {
        Issue.record("a patch was applied while recovering")
        continue
      }
      #expect(Self.value(copy.decode(Self.full(9, ["n"]), report: { _ in })) == ["n"])
      #expect(Self.value(copy.decode(Self.patch(9, [(1, 0, ["o"])]), report: { _ in })) == ["n", "o"])
    }
  }

  @Test func anUndecodableRowIsReportedOnceAcrossPatchesAndFullResults() {
    var decoder = Self.decoder()
    var reported: [Record] = []
    let report: (ClientReport) -> Void = {
      if case .invalidRow(let model, let row, _) = $0, model == "M" { reported.append(row) }
    }
    #expect(Self.value(decoder.decode(Self.full(1, ["a", "bad1"]), report: report)) == nil)
    #expect(Self.value(decoder.decode(Self.patch(1, [(2, 0, ["c"])]), report: report)) == nil)
    // A full result with the same bad row reuses its decode: no second report.
    #expect(Self.value(decoder.decode(Self.full(5, ["a", "bad1", "c"]), report: report)) == nil)
    #expect(Self.value(decoder.decode(Self.patch(5, [(1, 1, [])]), report: report)) == ["a", "c"])
    #expect(reported == [["id": .string("bad1")]])
  }

  @Test func legacyFullSnapshotsAreRows() {
    var decoder = Self.decoder()
    #expect(
      Self.value(decoder.decode(["kind": .string("watch"), "rows": .array([Self.row("a")])], report: { _ in }))
        == ["a"])
    guard case .resnapshot = decoder.decode(
      ["kind": .string("watch"), "rows": .array([]), "version": .int(1)], report: { _ in })
    else {
      Issue.record("a legacy snapshot with a version must be refused")
      return
    }
  }
}
