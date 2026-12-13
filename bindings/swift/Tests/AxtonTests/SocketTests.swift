@testable import Axton
import Foundation
import Synchronization
import Testing

/// The `socket` effect, against a local WebSocket server. `ScriptedSocketTests`
/// read the exact results the bridge sends the runtime; `SocketTests` run the
/// real core over it.
@Suite struct ScriptedSocketTests {
  static let subscribe = #"{"protocol":6,"storeId":"s","stream":"User:a"}"#

  /// A bridge over a scripted runtime with a connection's socket handler.
  static func bridge(
    _ carrier: ScriptedCarrier, port: UInt16, limits: LiveSocket.Limits = LiveSocket.Limits(),
    token: @escaping @Sendable () async throws -> String = { "tok-1" }
  ) async throws -> Bridge {
    var configuration = HTTPTests.configuration(port)
    configuration.token = token
    let transport = HTTPTransport(configuration)
    let (bridge, _) = try await BridgeTests.open(
      carrier, handlers: ["timer": .timer, "socket": .socket(transport, limits)])
    return bridge
  }

  static func open(_ carrier: ScriptedCarrier, effect: String = "3") {
    let operation: JSONValue = .object([
      "type": .string("effect"), "effectId": .string(effect),
      "operation": .object(["kind": .string("socket"), "subscribe": .string(subscribe)]),
    ])
    carrier.publish("[\((try? operation.encoded()) ?? "")]")
  }

  /// The results sent for socket effect `effect`, in order.
  static func results(_ carrier: ScriptedCarrier, _ effect: String = "3") -> [JSONValue] {
    carrier.submissions(ofType: "effectResult").filter { $0["effectId"] == .string(effect) }
      .compactMap { $0["outcome"] }
  }

  static func event(_ name: String, body: String? = nil) -> JSONValue {
    var value: Record = ["event": .string(name)]
    if let body { value["body"] = .string(body) }
    return .object(["ok": .bool(true), "value": .object(value)])
  }

  static func failure(_ result: JSONValue?) -> Record? {
    guard result?["ok"] == .bool(false) else { return nil }
    return result?["error"]?.objectValue
  }

  /// `opened`, then the subscribe frame on the socket, then every frame in
  /// order (a binary one as UTF-8), then `closed` for the server's normal
  /// close, and nothing after it. The upgrade carries the credential and the
  /// application's headers.
  @Test(arguments: [UInt16(1000), 1001])
  func framesArriveInOrderAndANormalCloseIsClosed(_ code: UInt16) async throws {
    let server = try StubServer(handler: { _ in StubResponse(status: 404) }) { _ in
      .accept { socket in
        guard let subscribe = await socket.nextText() else { return }
        socket.send("first \(subscribe)")
        socket.send(binary: Data("second ü".utf8))
        socket.send("third")
        socket.close(code, reason: "bye")
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let carrier = ScriptedCarrier()
    let bridge = try await Self.bridge(carrier, port: port)
    Self.open(carrier)
    try await eventually(10, "the socket's last result") { Self.results(carrier).count == 5 }
    #expect(
      Self.results(carrier) == [
        Self.event("opened"), Self.event("message", body: "first \(Self.subscribe)"),
        Self.event("message", body: "second ü"), Self.event("message", body: "third"),
        Self.event("closed"),
      ])
    let upgrade = try #require(server.requests.first)
    #expect(upgrade.method == "GET" && upgrade.path == "/base/sync/live")
    #expect(upgrade.header("authorization") == "Bearer tok-1")
    #expect(upgrade.header("x-app-build") == "42")
    #expect(await bridge.runningEffects == 0)
    await bridge.close()
    #expect(Self.results(carrier).count == 5)
  }

  /// A close with another code is a failure carrying code and reason in its
  /// message, never in `status`.
  @Test func anErrorCloseIsAFailureWithItsCodeAndReason() async throws {
    let server = try StubServer(handler: { _ in StubResponse(status: 404) }) { _ in
      .accept { socket in
        _ = await socket.nextText()
        socket.close(1011, reason: "oops")
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let carrier = ScriptedCarrier()
    let bridge = try await Self.bridge(carrier, port: port)
    Self.open(carrier)
    try await eventually(10, "the end") { Self.results(carrier).count == 2 }
    #expect(Self.results(carrier).first == Self.event("opened"))
    #expect(Self.failure(Self.results(carrier).last) == ["message": .string("live disconnected: 1011 oops")])
    await bridge.close()
  }

  /// A connection dropped without a close frame is a failure without a status.
  @Test func anAbruptDropIsAFailure() async throws {
    let server = try StubServer(handler: { _ in StubResponse(status: 404) }) { _ in
      .accept { socket in
        _ = await socket.nextText()
        socket.send("one")
        socket.drop()
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let carrier = ScriptedCarrier()
    let bridge = try await Self.bridge(carrier, port: port)
    Self.open(carrier)
    try await eventually(10, "the end") { Self.results(carrier).count == 3 }
    #expect(Array(Self.results(carrier).prefix(2)) == [Self.event("opened"), Self.event("message", body: "one")])
    let error = try #require(Self.failure(Self.results(carrier).last))
    #expect(error["status"] == nil && error["refusal"] == nil)
    #expect(error["message"]?.stringValue?.hasPrefix("live disconnected: ") == true, "\(error)")
    await bridge.close()
  }

  /// A refused upgrade fails with its status: 401 asks for a refresh, an
  /// admission refusal carries an (empty) refusal body, anything else its
  /// status. A server that is not there fails without one.
  @Test func aRefusedOrFailedUpgradeIsAFailure() async throws {
    let answers: [(StubResponse, Record)] = [
      (StubResponse(status: 401), ["message": .string("authentication expired"), "status": .int(401)]),
      (
        StubResponse(status: 403, headers: ["axton-admission": "refused"], body: #"{"min":2}"#),
        ["message": .string("live refused: 403"), "status": .int(403), "refusal": .string("")]
      ),
      (StubResponse(status: 503), ["message": .string("live failed: 503"), "status": .int(503)]),
    ]
    for (answer, expected) in answers {
      let server = try StubServer(handler: { _ in StubResponse(status: 404) }) { _ in .refuse(answer) }
      let port = try await server.start()
      let carrier = ScriptedCarrier()
      let bridge = try await Self.bridge(carrier, port: port)
      Self.open(carrier)
      try await eventually(10, "the refusal") { Self.results(carrier).count == 1 }
      #expect(Self.failure(Self.results(carrier).first) == expected)
      await bridge.close()
      server.stop()
    }
    let carrier = ScriptedCarrier()
    let bridge = try await Self.bridge(carrier, port: 1)
    Self.open(carrier)
    try await eventually(10, "the failure") { Self.results(carrier).count == 1 }
    let error = try #require(Self.failure(Self.results(carrier).first))
    #expect(error["status"] == nil && error["message"]?.stringValue?.hasPrefix("live failed: ") == true)
    await bridge.close()
  }

  /// `cancelEffect` closes the socket with 1001 and nothing more is sent for
  /// it, though the server keeps sending.
  @Test func aCancelledSocketClosesAndReportsNothingMore() async throws {
    let closed = AsyncStream<ServerSocket.Frame>.makeStream()
    let server = try StubServer(handler: { _ in StubResponse(status: 404) }) { _ in
      .accept { socket in
        _ = await socket.nextText()
        socket.send("one")
        for await frame in socket.frames {
          if case .close = frame { closed.continuation.yield(frame) }
          socket.send("late")
        }
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let carrier = ScriptedCarrier()
    let bridge = try await Self.bridge(carrier, port: port)
    Self.open(carrier)
    try await eventually(10, "the first frame") { Self.results(carrier).count == 2 }
    carrier.publish(#"[{"type":"cancelEffect","effectId":"3"}]"#)
    let frame = try await within(10, "the client's close") {
      for await frame in closed.stream { return frame }
      throw CancellationError()
    }
    #expect(frame == .close(1001, ""))
    #expect(await bridge.runningEffects == 0)
    #expect(Self.results(carrier).count == 2)
    await bridge.close()
  }

  /// The server's ping is answered; the client sends no ping of its own
  /// (keepalive as in Dart: none from the client).
  @Test func aPingIsAnswered() async throws {
    let pong = AsyncStream<ServerSocket.Frame>.makeStream()
    let server = try StubServer(handler: { _ in StubResponse(status: 404) }) { _ in
      .accept { socket in
        _ = await socket.nextText()
        socket.ping(Data("are you there".utf8))
        for await frame in socket.frames {
          if case .pong = frame { pong.continuation.yield(frame) }
        }
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let carrier = ScriptedCarrier()
    let bridge = try await Self.bridge(carrier, port: port)
    Self.open(carrier)
    let frame = try await within(10, "the pong") {
      for await frame in pong.stream { return frame }
      throw CancellationError()
    }
    #expect(frame == .pong(Data("are you there".utf8)))
    #expect(Self.results(carrier) == [Self.event("opened")])
    await bridge.close()
  }

  /// A frame over the size limit fails the socket.
  @Test func aFrameOverTheLimitFailsTheSocket() async throws {
    let server = try StubServer(handler: { _ in StubResponse(status: 404) }) { _ in
      .accept { socket in
        _ = await socket.nextText()
        socket.send("small")
        socket.send(String(repeating: "x", count: 4096))
        _ = await socket.nextText()
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let carrier = ScriptedCarrier()
    let bridge = try await Self.bridge(carrier, port: port, limits: .init(frameBytes: 1024))
    Self.open(carrier)
    try await eventually(10, "the end") { Self.results(carrier).count == 3 }
    #expect(Array(Self.results(carrier).prefix(2)) == [Self.event("opened"), Self.event("message", body: "small")])
    #expect(Self.failure(Self.results(carrier).last) != nil)
    await bridge.close()
  }

  /// A credential the application cannot give fails the socket before it
  /// connects.
  @Test func aFailedTokenFailsTheSocket() async throws {
    struct NoToken: Error {}
    let carrier = ScriptedCarrier()
    let bridge = try await Self.bridge(carrier, port: 1, token: { throw NoToken() })
    Self.open(carrier)
    try await eventually(10, "the failure") { Self.results(carrier).count == 1 }
    #expect(Self.failure(Self.results(carrier).first)?["message"]?.stringValue?.hasPrefix("live failed: ") == true)
    await bridge.close()
  }

  /// Frames that arrive while the bridge is busy wait in the buffer; past its
  /// bound they are dropped, `overflow` is the last result and the socket is
  /// closed. Delivery is held at `opened` until the server saw the close.
  @Test func pastTheBufferBoundOverflowIsReportedAndTheSocketClosed() async throws {
    let closed = AsyncStream<ServerSocket.Frame>.makeStream()
    let server = try StubServer(handler: { _ in StubResponse(status: 404) }) { _ in
      .accept { socket in
        _ = await socket.nextText()
        for index in 0..<20 { socket.send("f\(index)") }
        for await frame in socket.frames {
          if case .close = frame { closed.continuation.yield(frame) }
        }
      }
    }
    let port = try await server.start()
    defer { server.stop() }
    let transport = HTTPTransport(HTTPTests.configuration(port))
    defer { transport.session.invalidate() }
    let socket = LiveSocket(subscribe: "{}", limits: .init(bufferedFrames: 4))
    let gate = AsyncStream<Void>.makeStream()
    let delivered = Mutex<[JSONValue]>([])
    let run = Task {
      await socket.run(transport) { item in
        delivered.withLock { $0.append(item.wire.wire) }
        if case .opened = item {
          for await _ in gate.stream { break }
        }
      }
    }
    let frame = try await within(10, "the client's close") {
      for await frame in closed.stream { return frame }
      throw CancellationError()
    }
    #expect(frame == .close(1001, ""))
    gate.continuation.yield()
    gate.continuation.finish()
    _ = try await within(10, "the run") { await run.value }
    #expect(delivered.withLock { $0 } == [Self.event("opened"), Self.event("overflow")])
  }
}

/// The socket run by the real core against `LiveBackend`.
@Suite struct SocketTests {
  /// Open a client at a fresh file, connected to `port`.
  static func connected(
    _ directory: TemporaryDirectory, port: UInt16, reports: Reports? = nil, file: String = "store.db"
  ) async throws -> Client {
    try await Client.open(
      at: directory.file(file), schema: entrySchema, stream: "User:a",
      connection: HTTPTests.configuration(port), onReport: { reports?.add($0) })
  }

  /// Wait until `seen`'s newest status has `connection`.
  static func waitFor(
    _ connection: StreamStatus.Connection, _ seen: Collector<StreamStatus>, _ what: String
  ) async throws {
    try await eventually(10, what) { seen.last?.connection == connection }
  }

  /// The core reaches `.live` only through `opened`; the subscribe frame is
  /// the handshake request. A normal close and an abrupt drop each end the
  /// socket, and the core connects again and is live again.
  @Test func theStatusIsLiveAndReconnectsAfterEveryEnd() async throws {
    let backend = try LiveBackend()
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    let client = try await Self.connected(directory, port: port, reports: reports)
    let (task, seen) = Collector.consume(client.watchStatus())
    let first = try await backend.nextSocket()
    try await Self.waitFor(.live, seen, "live")
    let subscribe = try JSONValue.parse(try #require(backend.subscribeFrames.first))
    #expect(subscribe == .object(["protocol": .int(6), "storeId": subscribe["storeId"]!, "stream": .string("User:a")]))
    #expect(subscribe["storeId"]?.stringValue?.isEmpty == false)

    first.close(1000, reason: "deploy")
    let second = try await backend.nextSocket()
    try await Self.waitFor(.live, seen, "live after a normal close")
    second.drop()
    _ = try await backend.nextSocket()
    try await Self.waitFor(.live, seen, "live after a drop")
    #expect(backend.handshakes == 3)
    let messages = reports.all.compactMap { if case .failure(let message) = $0 { message } else { nil } }
    // The core's own report of `closed`, then the drop as the binding reported it.
    #expect(messages.contains("socket closed or overflow"), "\(messages)")
    #expect(messages.contains { $0.hasPrefix("live disconnected: ") }, "\(messages)")
    await client.close()
    try await task.value("task to end")
    #expect(seen.endedCleanly)
  }

  /// Connected and idle: one handshake and one socket, open the whole time,
  /// no failure reported.
  @Test func anIdleClientKeepsOneSocket() async throws {
    let backend = try LiveBackend()
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let reports = Reports()
    let client = try await Self.connected(directory, port: port, reports: reports)
    _ = try await backend.nextSocket()
    try await Task.sleep(for: .seconds(3))
    #expect(backend.handshakes == 1)
    #expect(backend.upgrades.count == 1)
    #expect(reports.all.isEmpty, "\(reports.all)")
    await client.close()
  }

  /// `close()` and `Connection.close()` end the socket and leave no effect
  /// running. `cancel(with: .goingAway)` is called once either way
  /// (`aCancelledSocketClosesAndReportsNothingMore` sees the 1001 frame), but
  /// URLSession was seen to end the TCP connection without writing that
  /// frame now and then (about one run in seven after `Connection.close()`,
  /// rarer after `close()`), even with the session left valid. So a missing
  /// frame is accepted here; any close frame must be 1001.
  @Test func closingTheClientOrTheConnectionClosesTheSocket() async throws {
    for closesClient in [true, false] {
      let backend = try LiveBackend()
      let port = try await backend.start()
      let directory = try TemporaryDirectory()
      let client = try await Self.connected(directory, port: port)
      let socket = try await backend.nextSocket()
      if closesClient {
        await client.close()
      } else {
        await client.connection?.close()
      }
      try await within(10, "the socket's end") { await socket.waitForEnd() }
      let closes = socket.received.filter { if case .close = $0 { true } else { false } }
      #expect(closes == [.close(1001, "")] || closes.isEmpty, "closes the client: \(closesClient), \(socket.received)")
      #expect(await client.bridge.runningEffects == 0)
      await client.close()
      backend.stop()
      directory.remove()
    }
  }

  /// Release without `close()` while the socket is open, or while frames
  /// stream in: no crash, every bridge freed, every server socket ended.
  /// 500 rounds.
  @Test func releaseWithoutCloseWithAnOpenSocketNeverCrashesOrLeaks() async throws {
    let accepted = Atomic(0)
    let backend = try LiveBackend(afterAcknowledgement: { socket in
      // Every other socket streams frames while the client goes.
      guard accepted.wrappingAdd(1, ordering: .relaxed).oldValue % 2 == 1 else { return }
      for _ in 0..<200 { socket.send(LiveBackend.acknowledgement(#"{"protocol":6,"storeId":"x","stream":"User:a"}"#)) }
    })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    var released: [WeakReference<Bridge>] = []
    for round in 0..<500 {
      let file = directory.file("store-\(round % 8).db")
      var client: Client? = try await within(10, "open \(round)") {
        while true {
          do {
            return try await Client.open(
              at: file, schema: entrySchema, stream: "User:a", connection: HTTPTests.configuration(port))
          } catch let error as AxtonError where error.code == .storeInUse {
            try await Task.sleep(for: .milliseconds(2))
          }
        }
      }
      _ = try await backend.nextSocket()
      released.append(WeakReference(client!.bridge))
      client = nil
    }
    let all = released
    try await eventually(30, "every released bridge freed") { all.allSatisfy { $0.value == nil } }
    let sockets = backend.accepted
    #expect(sockets.count == 500)
    for socket in sockets { try await within(10, "a released socket's end") { await socket.waitForEnd() } }
  }

  /// `close()` at any point while frames stream in ends cleanly: nothing is
  /// sent to the runtime after it, the socket ends. 500 rounds.
  @Test func closeDuringMessagesEndsCleanly() async throws {
    let backend = try LiveBackend(afterAcknowledgement: { socket in
      for _ in 0..<100 { socket.send(LiveBackend.acknowledgement(#"{"protocol":6,"storeId":"x","stream":"User:a"}"#)) }
    })
    let port = try await backend.start()
    defer { backend.stop() }
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    for round in 0..<500 {
      let carrier = RecordingCarrier()
      let client = try await within(10, "open \(round)") {
        while true {
          do {
            return try await Client.open(
              carrier: carrier, at: directory.file("store-\(round % 4).db"),
              connection: HTTPTests.configuration(port))
          } catch let error as AxtonError where error.code == .storeInUse {
            try await Task.sleep(for: .milliseconds(2))
          }
        }
      }
      let socket = try await backend.nextSocket()
      if round % 2 == 1 { try await Task.sleep(for: .microseconds(Int.random(in: 0...2000))) }
      await client.close()
      let after = carrier.submitted.count
      try await within(10, "the socket's end \(round)") { await socket.waitForEnd() }
      #expect(await client.bridge.runningEffects == 0)
      // Nothing reached the runtime after `close()` returned, while the
      // socket ended.
      #expect(carrier.submitted.count == after)
    }
  }
}
