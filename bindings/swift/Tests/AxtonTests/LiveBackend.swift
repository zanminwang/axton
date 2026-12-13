@testable import Axton
import AxtonMobile
import Foundation
import Synchronization

/// A backend in miniature for the live socket: over HTTP the empty backend
/// of `HTTPTests.emptyBackground` (and `Lookup` on `/sync/actions`), and on
/// `/sync/live` what `crates/server/src/live.rs` does first: read the
/// subscribe frame, then send the acknowledgement (the handshake response).
/// Each accepted socket is handed to the test through `accepted`.
final class LiveBackend: Sendable {
  let server: StubServer
  private let seen = Seen()

  private final class Seen: Sendable {
    let sockets = AsyncStream<ServerSocket>.makeStream()
    let all = Mutex<[ServerSocket]>([])
    /// Subscribe frames received, in order.
    let subscriptions = Mutex<[String]>([])
  }

  /// `http` answers a request first; `nil` from it falls back to the empty
  /// backend (it cannot stall a request). `upgrade` may refuse an upgrade; `afterAcknowledgement` runs on
  /// each accepted socket once acknowledged.
  init(
    http: (@Sendable (StubRequest) async -> StubResponse?)? = nil,
    upgrade: (@Sendable (StubRequest) async -> StubResponse?)? = nil,
    afterAcknowledgement: (@Sendable (ServerSocket) async -> Void)? = nil
  ) throws {
    let seen = seen
    server = try StubServer(
      handler: { request in
        if let http, let answer = await http(request) { return answer }
        if request.path.hasSuffix("/sync/actions") { return HTTPTests.lookupAnswer(request) }
        return HTTPTests.emptyBackground(request)
      },
      sockets: { request in
        if let refusal = await upgrade?(request) { return .refuse(refusal) }
        return .accept { socket in
          guard let subscribe = await socket.nextText() else { return }
          seen.subscriptions.withLock { $0.append(subscribe) }
          socket.send(Self.acknowledgement(subscribe))
          seen.all.withLock { $0.append(socket) }
          seen.sockets.continuation.yield(socket)
          await afterAcknowledgement?(socket)
        }
      })
  }

  func start() async throws -> UInt16 { try await server.start() }
  func stop() { server.stop() }

  var subscribeFrames: [String] { seen.subscriptions.withLock { $0 } }
  var accepted: [ServerSocket] { seen.all.withLock { $0 } }
  var upgrades: [StubRequest] { server.requests.filter { $0.header("upgrade") == "websocket" } }
  var handshakes: Int { server.requests.filter { $0.path.hasSuffix("/sync/handshake") }.count }

  /// The next acknowledged socket, within `seconds`.
  func nextSocket(_ seconds: Double = 10) async throws -> ServerSocket {
    let stream = seen.sockets.stream
    return try await within(seconds, "an acknowledged socket") {
      for await socket in stream { return socket }
      throw CancellationError()
    }
  }

  /// The handshake response `live.rs` sends first: the subscribe request's
  /// identity at head 0.
  static func acknowledgement(_ subscribe: String) -> String {
    let request = (try? JSONValue.parse(subscribe)) ?? .null
    let response: JSONValue = .object([
      "protocol": request["protocol"] ?? .null, "storeId": request["storeId"] ?? .null,
      "stream": request["stream"] ?? .null, "head": .int(0), "projectionGeneration": .string("1"),
    ])
    return (try? response.encoded()) ?? ""
  }
}

/// The real runtime, recording what the bridge submits and what it drains.
final class RecordingCarrier: Carrier {
  private let inner = MobileCarrier()
  private let state = Mutex<(submitted: [JSONValue], drained: [JSONValue])>(([], []))

  var submitted: [JSONValue] { state.withLock { $0.submitted } }
  var drained: [JSONValue] { state.withLock { $0.drained } }

  func open(_ request: String, context: UnsafeMutableRawPointer) -> (runtime: UInt64, error: String?) {
    inner.open(request, context: context)
  }

  func submit(_ runtime: UInt64, _ message: String) -> String? {
    state.withLock { $0.submitted.append((try? JSONValue.parse(message)) ?? .null) }
    return inner.submit(runtime, message)
  }

  func drain(_ runtime: UInt64) -> String {
    let batch = inner.drain(runtime)
    if case .array(let events)? = try? JSONValue.parse(batch) {
      state.withLock { $0.drained.append(contentsOf: events) }
    }
    return batch
  }

  func detach(_ runtime: UInt64) { inner.detach(runtime) }

  /// Every submitted task command of `kind`.
  func commands(_ kind: String) -> [Record] {
    submitted.compactMap { envelope in
      guard let command = envelope["command"]?.objectValue, command["kind"] == .string(kind) else {
        return nil
      }
      return command
    }
  }
}

extension Client {
  /// Open over `carrier`, the test seam.
  static func open(
    carrier: any Carrier, at file: URL, connection: ConnectionConfiguration? = nil,
    onReport: (@Sendable (ClientReport) -> Void)? = nil
  ) async throws -> Client {
    try await open(
      carrier: carrier, at: file, schema: entrySchema, stream: "User:a", connection: connection,
      prerequisites: [:], onReport: onReport)
  }
}
