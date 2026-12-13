@testable import Axton
import Foundation
import Synchronization
import Testing

/// What a terminal server refusal does to the awaits that depend on the
/// connection, against the real core: none may wait for ever. A refusal (an
/// admission refusal, a 403 `store.binding` or `stream.forbidden`, a 426
/// `protocol.unsupported`), wherever it first comes back, stops the
/// connection and `bootstrap()` throws it; every other failure is retried,
/// and the wait ends when the server answers again. Every wait here is
/// bounded. The full matrix is `bindings/common/tests/refusal_matrix.rs`.
@Suite struct RefusalTests {
  /// Answers the first `count` requests on `path` with `response`, then lets
  /// the empty backend answer.
  final class Refusing: Sendable {
    let path: String
    let response: StubResponse
    let remaining: Mutex<Int>
    init(_ path: String, _ response: StubResponse, count: Int = .max) {
      self.path = path
      self.response = response
      remaining = Mutex(count)
    }
    func answer(_ request: StubRequest) -> StubResponse? {
      guard request.path.hasSuffix(path) else { return nil }
      let refuse = remaining.withLock { remaining in
        guard remaining > 0 else { return false }
        remaining -= 1
        return true
      }
      return refuse ? response : nil
    }
  }

  final class Refreshes: Sendable {
    let count = Mutex(0)
  }

  static func forbidden(_ code: String) -> StubResponse {
    StubResponse(status: 403, headers: ["Content-Type": "application/json"], body: #"{"code":"\#(code)"}"#)
  }

  static func open(
    _ directory: TemporaryDirectory, _ port: UInt16, _ reports: Reports,
    refresh: (@Sendable () async throws -> Void)? = nil
  ) async throws -> Client {
    var configuration = HTTPTests.configuration(port)
    configuration.refreshCredentials = refresh
    return try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a", connection: configuration,
      onReport: { reports.add($0) })
  }

  static func refusals(_ reports: Reports) -> [(status: Int, body: JSONValue)] {
    reports.all.compactMap {
      if case .admissionRefused(let status, let body, _) = $0 { (status, body) } else { nil }
    }
  }

  /// The integrator's case: the server answers 403 `store.binding` (the
  /// Store belongs to another user or Stream). `bootstrap()` throws it,
  /// `watchStatus()` shows it, the app hears it once, a second call throws at
  /// once, and connecting again waits for the load as usual.
  @Test func a403BindingFailsBootstrapAndStatusUntilConnectedAgain() async throws {
    let refusing = Refusing("/sync/handshake", Self.forbidden("store.binding"), count: 1)
    let backend = try LiveBackend(http: { refusing.answer($0) })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    let client = try await Self.open(directory, port, reports)
    let (task, seen) = Collector.consume(client.watchStatus())
    await expectAxtonError(.storeBinding) { try await client.bootstrap() }
    try await eventually(5, "the refusal in the status") {
      if case .failed("store.binding", _) = seen.last?.bootstrap { true } else { false }
    }
    let refusals = Self.refusals(reports)
    #expect(refusals.count == 1)
    #expect(refusals.first?.status == 403 && refusals.first?.body["code"] == .string("store.binding"))
    await expectAxtonError(.storeBinding, within: 2) { try await client.bootstrap() }
    #expect(backend.handshakes == 1, "the connection stopped: nothing was retried")

    try await client.connect(HTTPTests.configuration(port))
    try await within(10, "the bootstrap after connecting again") { try await client.bootstrap() }
    try await eventually(5, "complete in the status") { seen.last?.bootstrap == .complete }
    await client.close()
    try await task.value("the iterator to end on close")
  }

  /// A 403 on the pull, after a handshake that succeeded: `stream.forbidden`.
  @Test func a403OnThePullFailsBootstrapWithItsCode() async throws {
    let refusing = Refusing("/sync/pull", Self.forbidden("stream.forbidden"))
    let backend = try LiveBackend(http: { refusing.answer($0) })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Self.open(directory, port, Reports())
    await expectAxtonError(.streamForbidden) { try await client.bootstrap() }
    await client.close()
  }

  /// A 403 on the push lane stops the connection too: the waiting Bootstrap
  /// fails with it. The Mutation stays queued for a later connection; its
  /// `Call` waits as it would offline.
  @Test func a403OnThePushFailsBootstrapAndKeepsTheMutationQueued() async throws {
    let refusing = Refusing("/sync/mutations", Self.forbidden("store.binding"))
    // The pull stalls, so the Bootstrap is still waiting when the push is refused.
    let backend = try LiveBackend(http: { request in
      if request.path.hasSuffix("/sync/pull") {
        try? await Task.sleep(for: .seconds(30))
        return StubResponse(status: 503)
      }
      return refusing.answer(request)
    })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    let client = try await Self.open(directory, port, reports)
    let waiting = Task { [client] in try await client.bootstrap() }
    let call = try await client.put(Entry(id: "e1", text: "a"))
    await expectAxtonError(.storeBinding) { try await waiting.value }
    #expect(Self.refusals(reports).count == 1)
    #expect(try await client.syncState().pending == 1)
    let value = Task { try await call.value }
    try await Task.sleep(for: .milliseconds(300))
    #expect(try await client.syncState().pending == 1)
    await client.close()
    await expectCallError("client.closed") { try await value.value }
  }

  /// An admission refusal (`axton-admission: refused`) is a refusal too: the
  /// code is its body's `code`, else `connection.refused`.
  @Test func anAdmissionRefusalFailsBootstrap() async throws {
    for (body, code) in [
      (#"{"code":"build.outdated"}"#, AxtonError.Code("build.outdated")),
      (#"{"minimumBuild":7}"#, .connectionRefused),
    ] {
      let refusing = Refusing(
        "/sync/handshake", StubResponse(status: 426, headers: ["axton-admission": "refused"], body: body))
      let backend = try LiveBackend(http: { refusing.answer($0) })
      let port = try await backend.start()
      defer { backend.stop() }
      let directory = try TemporaryDirectory()
      defer { directory.remove() }
      let client = try await Self.open(directory, port, Reports())
      await expectAxtonError(code) { try await client.bootstrap() }
      await client.close()
    }
  }

  /// The gate's case: an admission refusal that first comes back on a
  /// Query, while the handshake is still out and a Bootstrap waits. The
  /// direct call stops the connection as the lanes would: the Bootstrap
  /// throws, a second one throws at once, the app hears it once.
  @Test(arguments: [
    (StubResponse(status: 426, headers: ["axton-admission": "refused"], body: #"{"code":"build.outdated"}"#),
     AxtonError.Code("build.outdated")),
    (Self.forbidden("store.binding"), .storeBinding),
    (Self.forbidden("stream.forbidden"), .streamForbidden),
  ])
  func aRefusalOnADirectQueryFailsTheWaitingBootstrap(_ refusal: StubResponse, _ code: AxtonError.Code)
    async throws
  {
    let backend = try LiveBackend(http: { request in
      // Every route refuses; the handshake answers after the Query.
      if request.path.hasSuffix("/sync/handshake") { try? await Task.sleep(for: .milliseconds(1500)) }
      return refusal
    })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    let client = try await Self.open(directory, port, reports)
    let waiting = Task { [client] in try await client.bootstrap() }
    try await Task.sleep(for: .milliseconds(50))
    _ = try? await client.invokeQuery("Lookup", version: 1, arguments: [:], store: false) { $0 }
    await expectAxtonError(code, within: 5) { try await waiting.value }
    await expectAxtonError(code, within: 2) { try await client.bootstrap() }
    try await Task.sleep(for: .milliseconds(1800))  // the late handshake answer too
    #expect(Self.refusals(reports).count == 1)
    await client.close()
  }

  /// A 426 `protocol.unsupported` (the engine does not speak this client's
  /// protocol) cannot be fixed by retrying: it is a refusal with its own
  /// code, so the app can say "update required".
  @Test func protocolUnsupportedFailsBootstrapWithItsCode() async throws {
    let backend = try LiveBackend(http: { _ in
      StubResponse(status: 426, headers: ["Content-Type": "application/json"], body: #"{"code":"protocol.unsupported"}"#)
    })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    let client = try await Self.open(directory, port, reports)
    await expectAxtonError(.protocolUnsupported, within: 5) { try await client.bootstrap() }
    #expect(Self.refusals(reports).map(\.status) == [426])
    #expect(backend.handshakes == 1)
    await client.close()
  }

  /// A Store whose Bootstrap completed, later refused (`store.binding` on a
  /// push): `bootstrap()` does not answer success while the connection is
  /// refused, and the status shows the refusal; connecting again shows the
  /// complete run once more.
  @Test func aRefusalAfterTheBootstrapCompletedFailsLaterBootstraps() async throws {
    let refusing = Refusing("/sync/mutations", Self.forbidden("store.binding"), count: 1)
    let backend = try LiveBackend(http: { refusing.answer($0) })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    let client = try await Self.open(directory, port, reports)
    let (task, seen) = Collector.consume(client.watchStatus())
    try await within(10, "the first bootstrap") { try await client.bootstrap() }
    _ = try await client.put(Entry(id: "e1", text: "a"))
    try await eventually(5, "the refusal reported") { Self.refusals(reports).count == 1 }
    await expectAxtonError(.storeBinding, within: 2) { try await client.bootstrap() }
    try await eventually(5, "the refusal in the status") {
      if case .failed("store.binding", _) = seen.last?.bootstrap { true } else { false }
    }
    try await client.connect(HTTPTests.configuration(port))
    try await within(10, "bootstrap after connecting again") { try await client.bootstrap() }
    try await eventually(5, "complete in the status") { seen.last?.bootstrap == .complete }
    #expect(Self.refusals(reports).count == 1)
    await client.close()
    try await task.value("the iterator to end on close")
  }

  /// Every other failure is retried with backoff: `bootstrap()` keeps
  /// waiting, the app hears each failure, and the wait ends once the server
  /// answers again. 401 after a refused credential refresh, an application's
  /// own 403, 404, 409 (`context_mismatch`, a schema the server does not
  /// serve), 410 and 500.
  @Test(arguments: [401, 403, 404, 409, 410, 500])
  func otherFailuresAreRetriedAndBootstrapCompletesOnceTheServerAnswers(_ status: Int) async throws {
    let code = [409: "context_mismatch", 403: "client.owner_mismatch"][status] ?? "x"
    let refusing = Refusing(
      "/sync/handshake", StubResponse(status: status, body: #"{"code":"\#(code)"}"#), count: 2)
    let backend = try LiveBackend(http: { refusing.answer($0) })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    let refreshes = Refreshes()
    let refuse: @Sendable () async throws -> Void = {
      refreshes.count.withLock { $0 += 1 }
      throw CredentialRefused()
    }
    let client = try await Self.open(directory, port, reports, refresh: status == 401 ? refuse : nil)
    let waiting = Task { [client] in try await client.bootstrap() }
    try await eventually(10, "the failures reported") {
      reports.all.count { if case .failure = $0 { true } else { false } } >= 2
    }
    try await waiting.value(within: 15, "the bootstrap once the server answers")
    #expect(Self.refusals(reports).isEmpty)
    #expect(backend.handshakes >= 3)
    if status == 401 { #expect(refreshes.count.withLock { $0 } >= 1) }
    await client.close()
  }
}
