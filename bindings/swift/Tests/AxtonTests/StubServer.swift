import Foundation
import Network
import Synchronization

/// One request the stub received.
struct StubRequest: Sendable {
  let method: String
  let path: String
  let headers: [String: String]
  let body: String

  func header(_ name: String) -> String? { headers[name.lowercased()] }
}

struct StubResponse: Sendable {
  var status: Int
  var headers: [String: String] = [:]
  var body: String = ""
}

/// A minimal HTTP/1.1 server on 127.0.0.1 for tests: one request per
/// connection, answered by `handler`; a `nil` answer stalls the request until
/// the client gives up. It records every request.
final class StubServer: Sendable {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "axton.stub-server")
  private let handler: @Sendable (StubRequest) async -> StubResponse?
  private let received = Mutex<[StubRequest]>([])

  var requests: [StubRequest] { received.withLock { $0 } }

  init(handler: @escaping @Sendable (StubRequest) async -> StubResponse?) throws {
    self.handler = handler
    listener = try NWListener(using: .tcp, on: .any)
  }

  /// Start listening and answer the port.
  func start() async throws -> UInt16 {
    let ready = AsyncStream<Result<UInt16, any Error>>.makeStream()
    listener.stateUpdateHandler = { [listener] state in
      switch state {
      case .ready: ready.continuation.yield(.success(listener.port?.rawValue ?? 0))
      case .failed(let error): ready.continuation.yield(.failure(error))
      default: break
      }
    }
    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    listener.start(queue: queue)
    for await state in ready.stream { return try state.get() }
    throw CancellationError()
  }

  func stop() {
    listener.cancel()
  }

  private func accept(_ connection: NWConnection) {
    connection.start(queue: queue)
    read(connection, buffer: Data())
  }

  private func read(_ connection: NWConnection, buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
      [weak self] data, _, complete, error in
      guard let self else { return }
      var buffer = buffer
      if let data { buffer.append(data) }
      if let request = Self.parse(buffer) {
        self.received.withLock { $0.append(request) }
        Task {
          guard let response = await self.handler(request) else { return }
          self.respond(connection, response)
        }
      } else if complete || error != nil {
        connection.cancel()
      } else {
        self.read(connection, buffer: buffer)
      }
    }
  }

  private func respond(_ connection: NWConnection, _ response: StubResponse) {
    let body = Data(response.body.utf8)
    var head = "HTTP/1.1 \(response.status) Stub\r\n"
    for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
    head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
    connection.send(
      content: Data(head.utf8) + body,
      completion: .contentProcessed { _ in connection.cancel() })
  }

  /// A complete request in `buffer`, or `nil` while more is needed.
  private static func parse(_ buffer: Data) -> StubRequest? {
    guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
    var lines = head.components(separatedBy: "\r\n")
    let requestLine = lines.removeFirst().split(separator: " ")
    var headers: [String: String] = [:]
    for line in lines {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].lowercased()] =
        line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    let length = Int(headers["content-length"] ?? "0") ?? 0
    let body = buffer[end.upperBound...]
    guard body.count >= length else { return nil }
    return StubRequest(
      method: requestLine.first.map(String.init) ?? "",
      path: requestLine.dropFirst().first.map(String.init) ?? "",
      headers: headers,
      body: String(decoding: body.prefix(length), as: UTF8.self))
  }
}
