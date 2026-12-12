@testable import Axton
import CryptoKit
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
    await expectAxtonError(.invalidArgument) {
      try await client.connect(Self.configuration(1, directTimeout: .seconds(Int64.min)))
    }
    #expect(client.connection == nil)
    // The largest timeout is clamped to the wire's limit, not a trap.
    let connection = try await client.connect(
      Self.configuration(1, directTimeout: .seconds(Int64.max)))
    #expect(client.connection === connection)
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

  /// The empty backend of the Dart client's `answerEmptyBackground`
  /// (`packages/frontend/dart/test/fake_transport.dart`): a handshake at head
  /// 0, and an empty delivery page for every pull.
  static func emptyBackground(_ request: StubRequest) -> StubResponse? {
    guard let body = try? JSONValue.parse(request.body) else { return StubResponse(status: 400) }
    let response: JSONValue
    if request.path.hasSuffix("/sync/handshake") {
      response = .object([
        "protocol": body["protocol"] ?? .null, "storeId": body["storeId"] ?? .null,
        "stream": body["stream"] ?? .null, "head": .int(0), "projectionGeneration": .string("1"),
      ])
    } else if request.path.hasSuffix("/sync/pull") {
      response = emptyDeliveryPage(body)
    } else {
      return StubResponse(status: 503, body: "later")
    }
    return StubResponse(
      status: 200, headers: ["Content-Type": "application/json"],
      body: (try? response.encoded()) ?? "")
  }

  static func emptyDeliveryPage(_ body: JSONValue) -> JSONValue {
    let unit: JSONValue = .object([
      "index": .int(0), "through": body["through"] ?? .null, "changes": .array([]),
    ])
    let manifest: JSONValue = .object([
      "through": body["through"] ?? .null, "minimumCursor": .null,
      "digest": .string(domainHash("axton:delivery-unit:5", unit)),
      "parts": .array([
        .string(
          domainHash(
            "axton:delivery-part:5",
            .object(["unit": .int(0), "part": .int(0), "changes": .array([])])))
      ]),
    ])
    var header: Record = [:]
    for key in ["protocol", "storeId", "stream", "materialization"] { header[key] = body[key] ?? .null }
    header["planId"] = .string("transport-\(body["storeId"]?.stringValue ?? "")")
    header["bootstrap"] = body["bootstrap"] ?? .null
    header["after"] = body["after"] ?? .null
    header["through"] = body["through"] ?? .null
    header["observedHead"] = body["through"] ?? .null
    header["expiresAt"] = .int(Int(Date().timeIntervalSince1970 * 1000) + 300_000)
    header["units"] = .array([manifest])
    header["digest"] = .string(domainHash("axton:delivery-plan:5", .object(header)))
    return .object([
      "header": .object(header),
      "parts": .array([
        .object([
          "planId": header["planId"]!, "planDigest": header["digest"]!, "unit": .int(0),
          "part": .int(0), "changes": .array([]),
        ])
      ]),
    ])
  }

  static func domainHash(_ domain: String, _ value: JSONValue) -> String {
    func canonical(_ value: JSONValue) -> String {
      switch value {
      case .object(let object):
        "{" + object.keys.sorted().map { (try! JSONValue.string($0).encoded()) + ":" + canonical(object[$0]!) }
          .joined(separator: ",") + "}"
      case .array(let array): "[" + array.map(canonical).joined(separator: ",") + "]"
      default: try! value.encoded()
      }
    }
    let digest = SHA256.hash(data: Data(domain.utf8) + [0] + Data(canonical(value).utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  /// Until the live-sync unit the `socket` effect stays unanswered. Failing
  /// it made the core handshake again, and each successful handshake reset
  /// the backoff: one handshake every 500 ms while connected.
  @Test func aConnectedIdleClientHandshakesOnceAndHoldsTheSocket() async throws {
    let server = try StubServer { Self.emptyBackground($0) }
    let port = try await server.start()
    defer { server.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let failures = Mutex(0)
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a",
      connection: Self.configuration(port),
      onReport: { report in
        if case .failure = report { failures.withLock { $0 += 1 } }
      })
    try await Task.sleep(for: .seconds(10))
    let paths = server.requests.map(\.path)
    #expect(paths.filter { $0 == "/base/sync/handshake" }.count == 1, "\(paths)")
    #expect(failures.withLock { $0 } == 0)
    #expect(await client.bridge.heldEffects == 1)
    await client.close()
    #expect(await client.bridge.heldEffects == 0)
  }

  /// Reads still waiting on the backend: cancelling their callers ends each
  /// wait with `CancellationError` long before any deadline, and the client
  /// keeps working. Without cancellation the reads would stall for 60 s.
  @Test func cancellingAReadStopsTheWaitAndNothingElse() async throws {
    let server = try StubServer { request in
      request.path.hasSuffix("/sync/actions") ? nil : Self.emptyBackground(request)
    }
    let port = try await server.start()
    defer { server.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(
      at: directory.file(), schema: entrySchema, stream: "User:a",
      connection: Self.configuration(port, directTimeout: .seconds(60)))
    let count = 4
    let reads = (0..<count).map { _ in
      Task { try await client.invokeQuery("Lookup", version: 1, arguments: [:], store: false) { $0 } }
    }
    try await eventually(10, "every read at the backend") {
      server.requests.filter { $0.path == "/base/sync/actions" }.count == count
    }
    for read in reads { read.cancel() }
    let cancelled = try await within(5, "the cancelled reads") {
      var cancelled = 0
      for read in reads {
        do {
          _ = try await read.value
        } catch is CancellationError {
          cancelled += 1
        }
      }
      return cancelled
    }
    #expect(cancelled == count)
    _ = try await client.put(Entry(id: "e", text: "t"))
    #expect(try await client.read("Entry", identity: ["id": .string("e")]) != nil)
    await client.close()
  }

  /// Release without `close()` while the connection's requests are in flight
  /// or about to start. Even rounds: the handshake stalls at the backend, in
  /// flight when the bridge goes. Odd rounds: the token call waits until the
  /// bridge is gone, so the request starts after its session was
  /// invalidated, which raised an Objective-C exception before `HTTPSession`.
  @Test func releaseWithoutCloseWhileRequestsRunOrStartNeverCrashes() async throws {
    let server = try StubServer { _ in nil }
    let port = try await server.start()
    defer { server.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let rounds = 500
    let tokenCalls = Mutex(0)
    let lateRequests = Mutex(0)
    var released: [WeakReference<Bridge>] = []
    for round in 0..<rounds {
      let gone = Mutex<WeakReference<Bridge>?>(nil)
      var configuration = Self.configuration(port)
      if round % 2 == 1 {
        // Ignores cancellation, as a token provider may: the bridge's
        // `deinit` cancels the effect task, and the request still starts.
        configuration.token = {
          tokenCalls.withLock { $0 += 1 }
          while true {
            if let bridge = gone.withLock({ $0 }), bridge.value == nil { break }
            await Task.detached { try? await Task.sleep(for: .milliseconds(1)) }.value
          }
          lateRequests.withLock { $0 += 1 }
          return "tok-1"
        }
      }
      let file = directory.file("store-\(round % 8).db")
      let settings = configuration
      var client: Client? = try await within(10, "open \(round)") {
        while true {
          do {
            return try await Client.open(
              at: file, schema: entrySchema, stream: "User:a", connection: settings)
          } catch let error as AxtonError where error.code == .storeInUse {
            try await Task.sleep(for: .milliseconds(2))
          }
        }
      }
      let bridge = WeakReference(client!.bridge)
      released.append(bridge)
      gone.withLock { $0 = bridge }
      if round % 2 == 0 {
        try await eventually(10, "handshake \(round) at the backend") {
          server.requests.count > round / 2
        }
      } else {
        // The handshake's effect task is in its token call: its request
        // starts only after the release below.
        try await eventually(10, "handshake \(round) asking for its token") {
          tokenCalls.withLock { $0 } > round / 2
        }
      }
      client = nil
    }
    try await eventually(30, "every late request sent after its bridge went") {
      lateRequests.withLock { $0 } == rounds / 2
    }
    try await Task.sleep(for: .milliseconds(200))
    let all = released
    try await eventually(30, "every released bridge freed") { all.allSatisfy { $0.value == nil } }
  }

  /// Stopping a connection invalidates its session while its effects (the
  /// handshake, behind a token call of up to 2 ms) may still be starting
  /// requests; a Query right after must fail or succeed, never crash. 200
  /// rounds on one client. Before `HTTPSession` this aborted the process.
  @Test func stoppingAConnectionWhileRequestsStartNeverCrashes() async throws {
    let server = try StubServer { request in
      request.path.hasSuffix("/sync/actions")
        ? Self.lookupAnswer(request) : Self.emptyBackground(request)
    }
    let port = try await server.start()
    defer { server.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let client = try await Client.open(at: directory.file(), schema: entrySchema, stream: "User:a")
    var configuration = Self.configuration(port, directTimeout: .seconds(2))
    configuration.token = {
      try await Task.sleep(for: .microseconds(Int.random(in: 0...2000)))
      return "tok-1"
    }
    for round in 0..<200 {
      let connection = try await client.connect(configuration)
      let query = { @Sendable in
        Task { try await client.invokeQuery("Lookup", version: 1, arguments: [:], store: false) { $0 } }
      }
      let before = query()
      if round % 2 == 0 { try await Task.sleep(for: .microseconds(Int.random(in: 0...1000))) }
      await connection.close()
      let after = query()
      for task in [before, after] {
        _ = try await within(10, "query \(round)") { await task.result }
      }
    }
    // The client is still usable, and a new connection still answers.
    _ = try await client.connect(Self.configuration(port))
    let rows = try await client.invokeQuery("Lookup", version: 1, arguments: [:], store: false) {
      try [Entry](jsonValue: $0)
    }
    #expect(rows == [Entry(id: "e", text: "snapshot")])
    await client.close()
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
    defer { transport.session.invalidate() }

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
    unreachable.session.invalidate()
  }
}
