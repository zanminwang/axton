@testable import Axton
import Foundation
import Synchronization
import Testing

/// The application's credential as the backend sees it: only `accepted` is
/// authorised; everything else answers 401.
final class Keychain: Sendable {
  private let state = Mutex<(current: String, refreshes: Int)>(("old", 0))
  let gate = AsyncStream<Void>.makeStream()

  var current: String { state.withLock { $0.current } }
  var refreshes: Int { state.withLock { $0.refreshes } }

  func token() -> String { current }

  /// A refresh that waits for `gate` when `held`, then switches to `new`.
  func refresh(held: Bool) async {
    state.withLock { $0.refreshes += 1 }
    if held { for await _ in gate.stream { break } }
    state.withLock { $0.current = "new" }
  }

  static func authorised(_ request: StubRequest) -> Bool {
    request.header("authorization") == "Bearer new"
  }
}

@Suite struct CredentialTests {
  static func configuration(_ port: UInt16, _ keychain: Keychain, held: Bool = false) -> ConnectionConfiguration {
    var configuration = HTTPTests.configuration(port)
    configuration.token = { keychain.token() }
    configuration.refreshCredentials = { await keychain.refresh(held: held) }
    return configuration
  }

  /// A backend that answers 401 to every request and upgrade without the
  /// refreshed credential.
  static func backend(
    actions: (@Sendable (StubRequest) async -> StubResponse?)? = nil
  ) throws -> LiveBackend {
    try LiveBackend(
      http: { request in
        if request.path.hasSuffix("/sync/actions"), let actions, let answer = await actions(request) {
          return answer
        }
        if Keychain.authorised(request) { return nil }
        return StubResponse(status: 401)
      },
      upgrade: { Keychain.authorised($0) ? nil : StubResponse(status: 401) })
  }

  /// The effect results the bridge answered 401.
  static func expired(_ carrier: RecordingCarrier) -> Int {
    carrier.submitted.filter { $0["type"] == .string("effectResult") && $0["outcome"]?["error"]?["status"] == .int(401) }
      .count
  }

  /// The sync lane's handshake and a Query both answer 401 before the
  /// refresh completes: the application refreshes once, both requests then
  /// go through with the new credential, and the socket opens with it.
  ///
  /// Whether the core asks for one `refreshAuth` or two depends on when the
  /// second 401 reaches it relative to the first refresh's end; either way
  /// the host calls the application once (a second ask for a credential read
  /// before that refresh succeeds without calling it). So the application's
  /// calls are counted, not the effects.
  @Test func concurrentExpiriesShareOneRefresh() async throws {
    let backend = try Self.backend()
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let keychain = Keychain()
    let carrier = RecordingCarrier()
    let client = try await Client.open(
      carrier: carrier, at: directory.file(), connection: Self.configuration(port, keychain, held: true))
    let (task, seen) = Collector.consume(client.watchStatus())
    let query = Task {
      try await client.invokeQuery("Lookup", version: 1, arguments: [:], store: false) { try [Entry](jsonValue: $0) }
    }
    try await eventually(10, "both lanes refused, the application refreshing") {
      Self.expired(carrier) == 2 && keychain.refreshes == 1
    }
    keychain.gate.continuation.yield()
    #expect(try await within(10, "the query") { try await query.value } == [Entry(id: "e", text: "snapshot")])
    try await SocketTests.waitFor(.live, seen, "live with the new credential")
    #expect(keychain.refreshes == 1)
    #expect(backend.upgrades.allSatisfy(Keychain.authorised))
    await client.close()
    try await task.value("task to end")
  }

  /// A request that read its credential before a refresh completed, and is
  /// refused for it after: the core asks for a refresh again, which succeeds
  /// without calling the application, and resends with the new credential.
  @Test func aCredentialReadBeforeARefreshIsSentAgainNotRefreshedAgain() async throws {
    let refreshed = AsyncStream<Void>.makeStream()
    let backend = try Self.backend(actions: { request in
      guard !Keychain.authorised(request) else { return nil }
      // Held until the refresh completed, then refused.
      for await _ in refreshed.stream { break }
      return StubResponse(status: 401)
    })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let keychain = Keychain()
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a",
      connection: Self.configuration(port, keychain, held: true))
    let query = Task {
      try await client.invokeQuery("Lookup", version: 1, arguments: [:], store: false) { try [Entry](jsonValue: $0) }
    }
    try await eventually(10, "the query at the backend with the old credential") {
      backend.server.requests.contains { $0.path.hasSuffix("/sync/actions") }
    }
    // The handshake's 401 started the refresh; let it finish.
    try await eventually(10, "the refresh running") { keychain.refreshes == 1 }
    keychain.gate.continuation.yield()
    try await eventually(10, "the new credential") { keychain.current == "new" }
    refreshed.continuation.finish()
    #expect(try await within(10, "the query") { try await query.value } == [Entry(id: "e", text: "snapshot")])
    let actions = backend.server.requests.filter { $0.path.hasSuffix("/sync/actions") }
    #expect(actions.map { $0.header("authorization") } == ["Bearer old", "Bearer new"])
    #expect(keychain.refreshes == 1)
    await client.close()
  }

  /// `CredentialRefused` fails the refresh with its status: a Query waiting
  /// on it fails with that status as its cause, and the failure is reported.
  @Test func aRefusedRefreshFailsWithItsStatus() async throws {
    let backend = try Self.backend()
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    var configuration = HTTPTests.configuration(port)
    configuration.refreshCredentials = { throw CredentialRefused(status: 403) }
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a", connection: configuration,
      onReport: { reports.add($0) })
    let error = await expectCallError("action.execution_unknown") {
      try await within(10, "the query") {
        try await client.invokeQuery("Lookup", version: 1, arguments: [:], store: false) { $0 }
      }
    }
    #expect((error?.cause as? TransportFailure)?.status == 403, "\(String(describing: error))")
    try await eventually(10, "the refusal reported") {
      reports.all.contains { if case .failure(let message) = $0 { message == "credential refused (403)" } else { false } }
    }
    await client.close()
  }

  /// A backend that refuses even the refreshed credential: the core asks
  /// again after every refresh, at once. Each refresh in a row waits longer,
  /// 500 ms doubling. (The wait is recorded and skipped.)
  @Test func refreshesInARowWaitLongerEachTime() async throws {
    let backend = try LiveBackend(http: { _ in StubResponse(status: 401) }, upgrade: { _ in StubResponse(status: 401) })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let delays = Mutex<[Duration]>([])
    let refreshes = Atomic(0)
    var configuration = HTTPTests.configuration(port)
    configuration.refreshCredentials = { refreshes.wrappingAdd(1, ordering: .relaxed) }
    configuration.refreshDelay = { delay in delays.withLock { $0.append(delay) } }
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a", connection: configuration)
    try await eventually(10, "nine refreshes") { refreshes.load(ordering: .relaxed) >= 9 }
    await client.close()
    let waited = delays.withLock { $0 }
    #expect(Array(waited.prefix(8)) == [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30)])
  }

  @Test func theDelayDoublesToItsCap() {
    #expect(Credentials.delay(inARow: 0) == .zero)
    #expect(Credentials.delay(inARow: 1) == .milliseconds(500))
    #expect(Credentials.delay(inARow: 6) == .seconds(16))
    #expect(Credentials.delay(inARow: 7) == .seconds(30))
    #expect(Credentials.delay(inARow: Int.max) == .seconds(30))
  }

  /// A refused upgrade (401) asks for a refresh; the core reconnects and the
  /// socket opens with the new credential.
  @Test func aRefusedUpgradeRefreshesAndReconnects() async throws {
    let backend = try LiveBackend(upgrade: { Keychain.authorised($0) ? nil : StubResponse(status: 401) })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let keychain = Keychain()
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a",
      connection: Self.configuration(port, keychain))
    let (task, seen) = Collector.consume(client.watchStatus())
    try await SocketTests.waitFor(.live, seen, "live after the refresh")
    #expect(keychain.refreshes == 1)
    #expect(backend.upgrades.map { $0.header("authorization") } == ["Bearer old", "Bearer new"])
    await client.close()
    try await task.value("task to end")
  }
}
