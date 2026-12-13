import CryptoKit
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

/// How the stub answers a WebSocket upgrade.
enum SocketAnswer: Sendable {
  /// Answer with this response instead of switching protocols.
  case refuse(StubResponse)
  /// Switch protocols and hand the socket to the closure.
  case accept(@Sendable (ServerSocket) async -> Void)
}

/// A minimal HTTP/1.1 server on 127.0.0.1 for tests: one request per
/// connection, answered by `handler`; a `nil` answer stalls the request until
/// the client gives up. A WebSocket upgrade goes to `sockets` when it is set.
/// It records every request.
final class StubServer: Sendable {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "axton.stub-server")
  private let handler: @Sendable (StubRequest) async -> StubResponse?
  private let sockets: (@Sendable (StubRequest) async -> SocketAnswer)?
  private let received = Mutex<[StubRequest]>([])

  var requests: [StubRequest] { received.withLock { $0 } }

  init(
    handler: @escaping @Sendable (StubRequest) async -> StubResponse?,
    sockets: (@Sendable (StubRequest) async -> SocketAnswer)? = nil
  ) throws {
    self.handler = handler
    self.sockets = sockets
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
      if let (request, rest) = Self.parse(buffer) {
        self.received.withLock { $0.append(request) }
        if let sockets = self.sockets, request.header("upgrade")?.lowercased() == "websocket" {
          Task {
            switch await sockets(request) {
            case .refuse(let response): self.respond(connection, response)
            case .accept(let run):
              let socket = ServerSocket(connection, queue: self.queue, buffered: rest)
              self.switchProtocols(connection, key: request.header("sec-websocket-key") ?? "") {
                socket.start()
                Task { await run(socket) }
              }
            }
          }
          return
        }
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

  private func switchProtocols(_ connection: NWConnection, key: String, then: @escaping @Sendable () -> Void) {
    let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
    let head =
      "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
      + "Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n"
    connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in then() })
  }

  /// A complete request in `buffer` and the bytes after it, or `nil` while
  /// more is needed.
  private static func parse(_ buffer: Data) -> (StubRequest, Data)? {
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
    let request = StubRequest(
      method: requestLine.first.map(String.init) ?? "",
      path: requestLine.dropFirst().first.map(String.init) ?? "",
      headers: headers,
      body: String(decoding: body.prefix(length), as: UTF8.self))
    return (request, Data(body.dropFirst(length)))
  }
}

/// The server end of one WebSocket (RFC 6455), framed by hand on the
/// connection: text, binary, ping, pong and close frames, unfragmented.
final class ServerSocket: Sendable {
  enum Frame: Sendable, Equatable {
    case text(String)
    case binary(Data)
    case ping(Data)
    case pong(Data)
    /// The peer's close frame: its code, if it sent one, and reason.
    case close(UInt16?, String)
  }

  private let connection: NWConnection
  private let queue: DispatchQueue
  private let buffered: Data
  private let incoming = AsyncStream<Frame>.makeStream()
  private let ended = AsyncStream<Void>.makeStream()
  private let state = Mutex<(frames: [Frame], closeSent: Bool)>(([], false))

  init(_ connection: NWConnection, queue: DispatchQueue, buffered: Data) {
    self.connection = connection
    self.queue = queue
    self.buffered = buffered
  }

  /// Every frame the client sent, in order, until the connection ends.
  var frames: AsyncStream<Frame> { incoming.stream }

  /// What the client sent so far.
  var received: [Frame] { state.withLock { $0.frames } }

  /// The next text frame; `nil` once the connection ended.
  func nextText() async -> String? {
    for await frame in incoming.stream {
      if case .text(let text) = frame { return text }
    }
    return nil
  }

  func start() {
    read(buffered)
  }

  func send(_ text: String) { write(opcode: 0x1, Data(text.utf8)) }
  func send(binary: Data) { write(opcode: 0x2, binary) }
  func ping(_ payload: Data = Data("keepalive".utf8)) { write(opcode: 0x9, payload) }

  /// Start the closing handshake with `code` and `reason`; the connection
  /// ends after the client answers it.
  func close(_ code: UInt16 = 1000, reason: String = "") {
    state.withLock { $0.closeSent = true }
    write(opcode: 0x8, Data([UInt8(code >> 8), UInt8(code & 0xff)]) + Data(reason.utf8))
  }

  /// End the TCP connection, after what was sent, without a close frame.
  func drop() {
    connection.send(
      content: nil, contentContext: .finalMessage, isComplete: true,
      completion: .contentProcessed { [connection] _ in connection.cancel() })
  }

  /// Wait until the connection ended, from either side.
  func waitForEnd() async {
    for await _ in ended.stream {}
  }

  private func write(opcode: UInt8, _ payload: Data) {
    var frame = Data([0x80 | opcode])
    if payload.count < 126 {
      frame.append(UInt8(payload.count))
    } else if payload.count <= 0xffff {
      frame.append(126)
      frame.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xff)])
    } else {
      frame.append(127)
      for shift in stride(from: 56, through: 0, by: -8) { frame.append(UInt8((payload.count >> shift) & 0xff)) }
    }
    connection.send(content: frame + payload, completion: .contentProcessed { _ in })
  }

  private func finish() {
    incoming.continuation.finish()
    ended.continuation.finish()
    connection.cancel()
  }

  /// Handle every whole frame in `buffer`; then, unless the connection
  /// already ended (`last`) or a close frame did, read more.
  private func read(_ buffer: Data, last: Bool = false) {
    var buffer = buffer
    while let (frame, used) = Self.frame(buffer) {
      buffer = Data(buffer.dropFirst(used))
      state.withLock { $0.frames.append(frame) }
      incoming.continuation.yield(frame)
      switch frame {
      case .ping(let payload): write(opcode: 0xA, payload)
      case .close(let code, _):
        let answered = state.withLock { $0.closeSent }
        if !answered {
          // Echo the client's close, then end the connection.
          let payload = code.map { Data([UInt8($0 >> 8), UInt8($0 & 0xff)]) } ?? Data()
          var frame = Data([0x88, UInt8(payload.count)])
          frame.append(payload)
          connection.send(content: frame, completion: .contentProcessed { [self] _ in finish() })
        } else {
          finish()
        }
        return
      default: break
      }
    }
    if last { return finish() }
    let rest = buffer
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
      [self] data, _, complete, error in
      var next = rest
      if let data { next.append(data) }
      // The last bytes can carry a frame, the client's close among them.
      read(next, last: complete || error != nil)
    }
  }

  /// One client frame at the start of `buffer` and its length, or `nil`
  /// while more is needed. Client frames are masked.
  private static func frame(_ buffer: Data) -> (Frame, Int)? {
    let bytes = [UInt8](buffer)
    guard bytes.count >= 2 else { return nil }
    let opcode = bytes[0] & 0x0f
    var length = Int(bytes[1] & 0x7f)
    var offset = 2
    if length == 126 {
      guard bytes.count >= 4 else { return nil }
      length = Int(bytes[2]) << 8 | Int(bytes[3])
      offset = 4
    } else if length == 127 {
      guard bytes.count >= 10 else { return nil }
      length = bytes[2..<10].reduce(0) { $0 << 8 | Int($1) }
      offset = 10
    }
    let masked = bytes[1] & 0x80 != 0
    let mask = masked ? Array(bytes[offset..<min(offset + 4, bytes.count)]) : []
    if masked { offset += 4 }
    guard bytes.count >= offset + length else { return nil }
    var payload = Array(bytes[offset..<(offset + length)])
    if masked { for index in payload.indices { payload[index] ^= mask[index % 4] } }
    let data = Data(payload)
    let frame: Frame
    switch opcode {
    case 0x1: frame = .text(String(decoding: data, as: UTF8.self))
    case 0x2: frame = .binary(data)
    case 0x8:
      let code = data.count >= 2 ? UInt16(data[data.startIndex]) << 8 | UInt16(data[data.startIndex + 1]) : nil
      frame = .close(code, String(decoding: data.dropFirst(2), as: UTF8.self))
    case 0x9: frame = .ping(data)
    case 0xA: frame = .pong(data)
    default: frame = .binary(data)
    }
    return (frame, offset + length)
  }
}
