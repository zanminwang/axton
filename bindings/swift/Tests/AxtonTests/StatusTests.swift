@testable import Axton
import Foundation
import Synchronization
import Testing

/// `watchStatus()` and `bootstrap()` against the real core.
@Suite struct StatusTests {
  static func open(_ directory: TemporaryDirectory, carrier: (any Carrier)? = nil) async throws -> Client {
    try await Client.open(carrier: carrier ?? MobileCarrier(), at: directory.file())
  }

  /// Every iterator shares one registration: one `streamSubscribe`, the same
  /// statuses, and leaving one sends no `unwatch` (the runtime cannot remove
  /// a registration).
  @Test func iteratorsShareOneRegistration() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let carrier = RecordingCarrier()
    let client = try await Self.open(directory, carrier: carrier)
    let (first, one) = Collector.consume(client.watchStatus())
    let (second, two) = Collector.consume(client.watchStatus())
    try await eventually(5, "both iterators' first status") { one.values.count == 1 && two.values.count == 1 }
    #expect(one.values == two.values)
    #expect(one.last?.connection == .offline)
    #expect(one.last?.initialized == false)
    #expect(carrier.commands("streamSubscribe").count == 1)
    #expect(await client.bridge.statusIterators == 2)
    second.cancel()
    await second.value
    #expect(two.endedCleanly)
    try await eventually(5, "one iterator left") { await client.bridge.statusIterators == 1 }
    #expect(carrier.commands("unwatch").isEmpty)
    // A third iterator gets the current status at once, without a new subscribe.
    let current = try await within(5, "the current status") {
      var iterator = client.watchStatus().makeAsyncIterator()
      return try await iterator.next()
    }
    #expect(current == one.last)
    try await eventually(5, "the third iterator dropped") { await client.bridge.statusIterators == 1 }
    #expect(carrier.commands("streamSubscribe").count == 1)
    await client.close()
    await first.value
    #expect(one.endedCleanly)
  }

  /// Close ends every iterator without an error; one started after close
  /// ends at once.
  @Test func closeEndsWatchStatus() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    let (task, seen) = Collector.consume(client.watchStatus())
    try await eventually(5, "the first status") { seen.values.count == 1 }
    await client.close()
    await task.value
    #expect(seen.endedCleanly)
    #expect(seen.values.count == 1)
    var late = client.watchStatus().makeAsyncIterator()
    #expect(try await late.next() == nil)
    #expect(await client.bridge.statusIterators == 0)
  }

  /// `resetStore` closes the registration; iterators keep going with the
  /// new one, which a connection then moves to `.live`. They never see the
  /// terminal `.stopped` snapshot.
  @Test func iteratorsContinueAcrossResetStore() async throws {
    let backend = try LiveBackend()
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let carrier = RecordingCarrier()
    let client = try await Self.open(directory, carrier: carrier)
    let (task, seen) = Collector.consume(client.watchStatus())
    try await eventually(5, "the first status") { seen.values.count == 1 }
    try await client.resetStore(discardPending: true)
    try await eventually(5, "subscribed again") { carrier.commands("streamSubscribe").count == 2 }
    try await client.connect(HTTPTests.configuration(port))
    try await SocketTests.waitFor(.live, seen, "live after the reset")
    #expect(!seen.values.contains { $0.connection == .stopped })
    await client.close()
    await task.value
    #expect(seen.endedCleanly)
  }

  /// The first run: connected to an empty backend, `bootstrap()` returns once
  /// the load completed, and the status says so. Reopened offline, it
  /// returns at once.
  @Test func bootstrapCompletesAndThenReturnsAtOnceOffline() async throws {
    let backend = try LiveBackend()
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await SocketTests.connected(directory, port: port)
    let (task, seen) = Collector.consume(client.watchStatus())
    try await within(10, "the bootstrap") { try await client.bootstrap() }
    try await eventually(5, "complete in the status") { seen.last?.bootstrap == .complete }
    #expect(seen.last?.initialized == true)
    #expect(backend.server.requests.contains { $0.path == "/base/sync/pull" })
    await client.close()
    await task.value

    let offline = try await openWhenReleased(directory.file())
    try await within(5, "the bootstrap offline") { try await offline.bootstrap() }
    var iterator = offline.watchStatus().makeAsyncIterator()
    let status = try await iterator.next()
    #expect(status?.bootstrap == .complete && status?.connection == .offline)
    await offline.close()
  }

  /// Offline, `bootstrap()` waits: `close()` fails it with `.clientClosed`,
  /// `resetStore` with `.subscriptionClosed`; a cancelled caller stops
  /// waiting while the load goes on and completes once connected.
  @Test func aWaitingBootstrapEndsWithCloseResetOrCancel() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let carrier = RecordingCarrier()
    var client = try await Self.open(directory, carrier: carrier)
    var waiting = Task { [client] in try await client.bootstrap() }
    try await eventually(5, "the bootstrap waiting") { carrier.commands("streamBootstrap").count == 1 }
    try await client.resetStore(discardPending: true)
    await expectAxtonError(.subscriptionClosed) { try await waiting.value }

    waiting = Task { [client] in try await client.bootstrap() }
    try await eventually(5, "the bootstrap waiting again") { carrier.commands("streamBootstrap").count == 2 }
    await client.close()
    await expectAxtonError(.clientClosed) { try await waiting.value }

    let backend = try LiveBackend()
    let port = try await backend.start()
    defer { backend.stop() }
    let reopened = RecordingCarrier()
    client = try await within(10, "reopen") {
      while true {
        do {
          return try await Self.open(directory, carrier: reopened)
        } catch let error as AxtonError where error.code == .storeInUse {
          try await Task.sleep(for: .milliseconds(2))
        }
      }
    }
    let cancelled = Task { [client] in try await client.bootstrap() }
    try await eventually(5, "the bootstrap waiting") { reopened.commands("streamBootstrap").count == 1 }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    let (task, seen) = Collector.consume(client.watchStatus())
    try await client.connect(HTTPTests.configuration(port))
    try await eventually(10, "the load completed") { seen.last?.bootstrap == .complete }
    // Nothing else asked for it: the cancelled call's run went on.
    #expect(reopened.commands("streamBootstrap").count == 1)
    await client.close()
    await task.value
  }

  /// Inside a transaction body of the same client, `bootstrap()` is refused.
  @Test func bootstrapInsideATransactionIsRefused() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory)
    try await client.transaction { _ in
      await expectAxtonError(.transactionActive) { try await client.bootstrap() }
    }
    await client.close()
  }

  /// Every status the runtime publishes decodes; anything else is refused.
  @Test func statusSnapshotsDecode() throws {
    func snapshot(_ initialization: String, _ connection: String, _ phase: String, error: JSONValue = .null)
      -> Record
    {
      [
        "kind": .string("subscription"), "stream": .string("User:a"), "subscriptionId": .int(1),
        "status": .object([
          "active": .bool(true), "initialization": .string(initialization),
          "connection": .string(connection),
          "bootstrap": .object(["phase": .string(phase), "error": error]),
        ]),
      ]
    }
    let connections: [(String, StreamStatus.Connection)] = [
      ("offline", .offline), ("connecting", .connecting), ("catching-up", .catchingUp), ("live", .live),
      ("stopped", .stopped),
    ]
    for (wire, connection) in connections {
      #expect(try StreamStatus(snapshot: snapshot("ready", wire, "complete")).connection == connection)
    }
    let phases: [(String, StreamStatus.Bootstrap)] = [
      ("not-requested", .notRequested), ("waiting-for-initialization", .waitingForInitialization),
      ("loading", .loading), ("catching-up", .catchingUp), ("complete", .complete),
    ]
    for (wire, phase) in phases {
      #expect(try StreamStatus(snapshot: snapshot("pending", "live", wire)).bootstrap == phase)
    }
    let failed = try StreamStatus(
      snapshot: snapshot(
        "ready", "live", "failed",
        error: .object(["code": .string("bootstrap.page_invalid"), "message": .string("bad page")])))
    #expect(failed.initialized && failed.connection == .live)
    #expect(failed.bootstrap == .failed(code: "bootstrap.page_invalid", message: "bad page"))
    #expect(throws: AxtonError.self) { try StreamStatus(snapshot: snapshot("ready", "sleeping", "complete")) }
    #expect(throws: AxtonError.self) { try StreamStatus(snapshot: snapshot("ready", "live", "done")) }
    #expect(throws: AxtonError.self) { try StreamStatus(snapshot: snapshot("maybe", "live", "complete")) }
  }
}
