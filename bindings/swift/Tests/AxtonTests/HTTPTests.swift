@testable import Axton
import Foundation
import Synchronization
import Testing

/// The `http` and `timer` effects, run by the real core against a local stub
/// backend.
@Suite struct HTTPTests {
  /// The answer of `/sync/actions` for `Lookup`, built from its request as
  /// the Rust runtime tests build it.
  static func lookupAnswer(_ request: StubRequest) -> StubResponse {
    guard let body = try? JSONValue.parse(request.body) else { return StubResponse(status: 400) }
    let response: JSONValue = .object([
      "protocol": .int(6), "storeId": body["storeId"] ?? .null, "stream": body["stream"] ?? .null,
      "materialization": body["materialization"] ?? .null,
      "requestId": body["requestId"] ?? .null,
      "outcome": .object([
        "kind": .string("succeeded"),
        "result": .array([
          .object(["id": .string("e"), "text": .string("snapshot"), "note": .null])
        ]),
      ]),
      "records": .array([
        .object([
          "key": .object(["model": .string("Entry"), "identity": .object(["id": .string("e")])]),
          "cursor": .null,
          "state": .object(["text": .string("snapshot"), "note": .null]),
        ])
      ]),
    ])
    return StubResponse(
      status: 200, headers: ["Content-Type": "application/json"],
      body: (try? response.encoded()) ?? "")
  }

  static func configuration(_ port: UInt16, directTimeout: Duration = .seconds(30))
    -> ConnectionConfiguration
  {
    ConnectionConfiguration(
      url: URL(string: "http://127.0.0.1:\(port)/base/")!, token: { "tok-1" },
      headers: ["x-app-build": "42"], directTimeout: directTimeout)
  }

  @Test func aQueryIsPostedWithTheCredentialAndHeadersAndItsResultDecoded() async throws {
    let server = try StubServer { request in
      request.path.hasSuffix("/sync/actions")
        ? Self.lookupAnswer(request) : StubResponse(status: 503, body: "later")
    }
    let port = try await server.start()
    defer { server.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a",
      connection: Self.configuration(port))
    #expect(client.connection != nil)

    let result = try await client.invokeQuery("Lookup", version: 1, arguments: [:], store: false) {
      try [Entry](jsonValue: $0)
    }
    #expect(result == [Entry(id: "e", text: "snapshot")])

    let actions = server.requests.filter { $0.path == "/base/sync/actions" }
    #expect(actions.count == 1)
    for request in actions + server.requests.filter({ $0.path == "/base/sync/handshake" }) {
      #expect(request.method == "POST")
      #expect(request.header("authorization") == "Bearer tok-1")
      #expect(request.header("content-type") == "application/json")
      #expect(request.header("x-app-build") == "42")
    }
    #expect(server.requests.contains { $0.path == "/base/sync/handshake" })
    let body = try JSONValue.parse(actions[0].body)
    #expect(body["store"] == .bool(false))
    await client.close()
    #expect(client.connection == nil)
  }

  /// The direct-call deadline is a `timer` effect: when it fires, Rust fails
  /// the call and cancels the stalled `http` effect.
  @Test func aStalledQueryTimesOutThroughTheTimerEffect() async throws {
    let server = try StubServer { request in
      request.path.hasSuffix("/sync/actions") ? nil : StubResponse(status: 503)
    }
    let port = try await server.start()
    defer { server.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a",
      connection: Self.configuration(port, directTimeout: .milliseconds(200)))
    let started = ContinuousClock.now
    let error = await expectCallError("action.execution_unknown") {
      try await within(10, "the deadline") {
        try await client.invokeQuery("Lookup", version: 1, arguments: [:], store: false) { $0 }
      }
    }
    #expect(ContinuousClock.now - started >= .milliseconds(200))
    #expect(error?.execution == .unknown)
    #expect((error?.cause as? TransportFailure)?.message.contains("timed out") == true, "\(String(describing: error))")
    await client.close()
  }

  @Test func anAdmissionRefusalIsReportedAndEndsTheConnection() async throws {
    let server = try StubServer { _ in
      StubResponse(
        status: 403, headers: ["axton-admission": "refused", "Content-Type": "application/json"],
        body: #"{"reason":"update required"}"#)
    }
    let port = try await server.start()
    defer { server.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = AsyncStream<ClientReport>.makeStream()
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a",
      connection: Self.configuration(port), onReport: { reports.continuation.yield($0) })
    let report = try await within(10, "the refusal") {
      for await report in reports.stream {
        if case .admissionRefused = report { return report }
      }
      throw CancellationError()
    }
    guard case .admissionRefused(let status, let body, _) = report else { return }
    #expect(status == 403)
    #expect(body == .object(["reason": .string("update required")]))
    #expect(client.connection == nil)
    await client.close()
  }

  @Test func connectRefusesReservedHeadersAndANonPositiveTimeout() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    for header in ["Authorization", "content-type", "Sec-WebSocket-Key", "Upgrade"] {
      var configuration = Self.configuration(1)
      configuration.headers = [header: "x"]
      await expectAxtonError(.invalidArgument) { try await client.connect(configuration) }
    }
    await expectAxtonError(.invalidArgument) {
      try await client.connect(Self.configuration(1, directTimeout: .zero))
    }
    #expect(client.connection == nil)
    await client.close()
  }

  @Test func connectionControlsAndCloseAreIdempotent() async throws {
    let server = try StubServer { _ in StubResponse(status: 503) }
    let port = try await server.start()
    defer { server.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    let connection = try await client.connect(Self.configuration(port))
    #expect(client.connection === connection)
    await expectAxtonError(.unclassified) { try await client.connect(Self.configuration(port)) }
    try await connection.pause()
    try await connection.resume()
    try await connection.wake()
    await connection.close()
    await connection.close()
    #expect(client.connection == nil)
    // A stopped handle's controls do nothing.
    try await connection.wake()
    // A new connection can start.
    let second = try await client.connect(Self.configuration(port))
    #expect(client.connection === second)
    await client.close()
  }

  /// Design §8, risk 1, kept as a test for the WebSocket unit: after a refused
  /// upgrade `URLSessionWebSocketTask` exposes the status and headers through
  /// `response`, not the body.
  @Test func aRefusedWebSocketUpgradeExposesStatusAndHeadersButNoBody() async throws {
    let server = try StubServer { _ in
      StubResponse(
        status: 403, headers: ["axton-admission": "refused", "Content-Type": "application/json"],
        body: #"{"reason":"update required"}"#)
    }
    let port = try await server.start()
    defer { server.stop() }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/sync/live")!)
    request.setValue("Bearer t", forHTTPHeaderField: "Authorization")
    request.setValue("42", forHTTPHeaderField: "x-app-build")
    let task = session.webSocketTask(with: request)
    task.resume()
    do {
      _ = try await within(10, "the refusal") { try await task.receive() }
      Issue.record("a refused upgrade delivered a message")
    } catch let error as URLError {
      #expect(error.code == .badServerResponse)
    }
    let response = try #require(task.response as? HTTPURLResponse)
    #expect(response.statusCode == 403)
    #expect(response.value(forHTTPHeaderField: "axton-admission") == "refused")
    #expect(task.closeReason == nil)
    // The upgrade carried the credential and the application's headers.
    let upgrade = try #require(server.requests.first)
    #expect(upgrade.method == "GET" && upgrade.header("upgrade") == "websocket")
    #expect(upgrade.header("authorization") == "Bearer t")
    #expect(upgrade.header("x-app-build") == "42")
  }

  /// The transport's answers, without the core: status, admission refusal,
  /// 401, transport failure and an unknown route.
  @Test func theHTTPEffectMapsEachAnswer() async throws {
    let server = try StubServer { request in
      switch request.path {
      case "/sync/handshake": StubResponse(status: 200, body: "ok body")
      case "/sync/pull": StubResponse(status: 401, body: "expired")
      case "/sync/mutations": StubResponse(status: 500, body: "boom")
      case "/sync/fetch":
        StubResponse(status: 426, headers: ["axton-admission": "refused"], body: #"{"min":2}"#)
      default: StubResponse(status: 404)
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let transport = HTTPTransport(
      ConnectionConfiguration(url: URL(string: "http://127.0.0.1:\(port)")!, token: { "t" }))
    defer { transport.session.invalidateAndCancel() }

    let ok = await transport.post(route: "handshake", body: "{}")
    #expect(ok.wire == .object(["ok": .bool(true), "value": .string("ok body")]))
    let expired = await transport.post(route: "pull", body: "{}")
    #expect(!expired.ok && expired.status == 401 && expired.refusal == nil)
    let failed = await transport.post(route: "push", body: "{}")
    #expect(!failed.ok && failed.status == 500 && failed.message.contains("boom"))
    let refused = await transport.post(route: "fetch", body: "{}")
    #expect(!refused.ok && refused.status == 426 && refused.refusal == #"{"min":2}"#)
    let unknown = await transport.post(route: "elsewhere", body: "{}")
    #expect(!unknown.ok && unknown.status == nil && unknown.message == "unknown route elsewhere")
    #expect(!server.requests.contains { $0.path.contains("elsewhere") })

    let unreachable = HTTPTransport(
      ConnectionConfiguration(url: URL(string: "http://127.0.0.1:1")!, token: { "t" }))
    let down = await unreachable.post(route: "pull", body: "{}")
    #expect(!down.ok && down.status == nil)
    unreachable.session.invalidateAndCancel()
  }
}
