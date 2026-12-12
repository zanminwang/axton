@testable import Axton
import Foundation
import Observation
import Synchronization
import Testing

/// Poll on the main actor until `condition` holds.
@MainActor
func eventuallyOnMain(_ seconds: Double, _ what: String, _ condition: () -> Bool) async throws {
  let deadline = ContinuousClock.now + .seconds(seconds)
  while !condition() {
    guard ContinuousClock.now < deadline else { throw Timeout(what: what) }
    try await Task.sleep(for: .milliseconds(5))
  }
}

@MainActor
@Suite struct LiveQueryTests {
  /// Creating one costs nothing: no observer until `rows` or `phase` is
  /// read. Reading starts it without changing what was read.
  @Test func startsOnFirstReadAndFollowsChanges() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    _ = try await client.put(Entry(id: "e1", text: "t"))
    let live = LiveModel<Entry>(client).live()
    try await Task.sleep(for: .milliseconds(50))
    #expect(!live.isStarted)
    #expect(await client.bridge.registeredObservers == 0)

    // The first read starts it and sees the initial state, unchanged.
    #expect(live.rows.isEmpty)
    if case .loading = live.phase {} else { Issue.record("expected .loading, got \(live.phase)") }
    try await eventuallyOnMain(5, "the first rows") { live.rows.map(\.id) == ["e1"] }
    if case .live = live.phase {} else { Issue.record("expected .live, got \(live.phase)") }

    // Observation tracking sees the next change.
    let changed = Mutex(false)
    withObservationTracking {
      _ = live.rows
    } onChange: {
      changed.withLock { $0 = true }
    }
    _ = try await client.put(Entry(id: "e2", text: "t"))
    try await eventuallyOnMain(5, "the change observed") { changed.withLock { $0 } }
    try await eventuallyOnMain(5, "the new rows") { live.rows.map(\.id) == ["e1", "e2"] }
    await client.close()
    try await eventuallyOnMain(5, "ended") {
      if case .ended = live.phase { true } else { false }
    }
    #expect(live.rows.map(\.id) == ["e1", "e2"])
  }

  /// Its task does not retain it: releasing it frees it and removes the
  /// observer in Rust.
  @Test func releasingItStopsTheWatch() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    var live: LiveQuery<Entry>? = LiveModel<Entry>(client).live()
    let weak = WeakMain(live!)
    _ = live!.rows
    try await eventually(5, "registered") { await client.bridge.registeredObservers == 1 }
    try await eventuallyOnMain(5, "live") {
      if case .live = live!.phase { true } else { false }
    }
    live = nil
    #expect(weak.value == nil, "the task retained the LiveQuery")
    try await eventually(5, "unwatched") { await client.bridge.registeredObservers == 0 }
    await client.close()
  }

  /// A watch that cannot start fails the phase and keeps the rows;
  /// `restart()` tries again.
  @Test func aFailedWatchKeepsRowsAndRestarts() async throws {
    let carrier = ScriptedCarrier()
    let client = try await ScriptedWatchTests.open(carrier)
    let live = LiveQuery(client.watchSQL("SELECT 1"))
    _ = live.phase
    try await eventually(5, "the first watch") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"2","ok":true,"value":{"observerId":"1"}},"#
        + #"{"type":"observerChanged","observerId":"1","snapshot":{"kind":"watch","rows":[{"n":1}]}},"#
        + #"{"type":"observerChanged","observerId":"1","snapshot":{"kind":"watch","rows":"broken"}}]"#)
    try await eventuallyOnMain(5, "failed") {
      if case .failed = live.phase { true } else { false }
    }
    #expect(live.rows == [["n": .int(1)]])
    live.restart()
    if case .loading = live.phase {} else { Issue.record("restart did not reset the phase") }
    let watchSQL: @Sendable () -> [JSONValue] = {
      carrier.submissions(ofType: "task").filter { $0["command"]?["kind"] == .string("watchSql") }
    }
    try await eventually(5, "watched again") { watchSQL().count == 2 }
    // The broken observer was removed in Rust.
    #expect(carrier.submissions(ofType: "task").contains { $0["command"]?["kind"] == .string("unwatch") })
    let watches = watchSQL()
    let second = watches[1]["requestId"]?.stringValue ?? ""
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"\#(second)","ok":true,"value":{"observerId":"2"}},"#
        + #"{"type":"observerChanged","observerId":"2","snapshot":{"kind":"watch","rows":[{"n":2}]}}]"#)
    try await eventuallyOnMain(5, "live again") { live.rows == [["n": .int(2)]] }
    await client.close()
  }
}

/// A weak reference to a main-actor object.
@MainActor
final class WeakMain<T: AnyObject> {
  weak var value: T?
  init(_ value: T) { self.value = value }
}
