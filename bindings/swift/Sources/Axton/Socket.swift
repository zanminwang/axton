import Foundation
import Synchronization

/// One `socket` effect: `GET <base path>/sync/live` as a
/// `URLSessionWebSocketTask`, reported to the core as the results of that
/// one effect (design §4.10, rule 7; `SocketEvent` in
/// `crates/protocols/src/client_bridge/mod.rs`):
///
/// | When | Result |
/// | --- | --- |
/// | the upgrade succeeded | `{ok: true, value: {event: "opened"}}`, then the effect's `subscribe` text is sent |
/// | each text frame (a binary frame as UTF-8) | `{ok: true, value: {event: "message", body}}` |
/// | the frame buffer passed its bound | `{ok: true, value: {event: "overflow"}}`; the socket is closed |
/// | the server ended the socket with close code 1000 or 1001 | `{ok: true, value: {event: "closed"}}` |
/// | the upgrade was refused | `{ok: false, error: {message, status, refusal?}}` |
/// | any other end: another close code, a dropped connection, a failed connect, an invalid frame | `{ok: false, error: {message}}` |
///
/// The last four end the effect: nothing more is sent for it. A socket the
/// runtime cancels (or whose client closes) is closed with 1001 and not
/// reported. The client sends no pings: like the Dart client it relies on
/// the server and the operating system for keepalive; `URLSession` answers
/// the server's pings.
///
/// Frames wait in a bounded buffer while earlier ones are handed to the
/// bridge: at most `bufferedFrames` frames or `bufferedBytes` bytes, the
/// Dart client's limits. Past the bound the buffered frames are dropped and
/// `overflow` is reported; Rust then reconnects and recovers from its cursor.
final class LiveSocket: NSObject, URLSessionWebSocketDelegate, Sendable {
  /// What the socket reports, in order.
  enum Item: Sendable {
    case opened
    case message(String)
    /// The effect's last result.
    case end(EffectOutcome)

    var wire: EffectOutcome {
      switch self {
      case .opened: .success(.object(["event": .string("opened")]))
      case .message(let body): .success(.object(["event": .string("message"), "body": .string(body)]))
      case .end(let outcome): outcome
      }
    }
  }

  struct Limits: Sendable {
    var frameBytes = 8 * 1024 * 1024
    var bufferedFrames = 128
    var bufferedBytes = 8 * 1024 * 1024
  }

  private let subscribe: String
  private let limits: Limits
  private let state = Mutex(State())

  private struct State {
    var task: URLSessionWebSocketTask?
    var opened = false
    /// The effect's last result is queued: nothing more is queued.
    var ended = false
    /// The runtime cancelled the effect: nothing more is delivered.
    var cancelled = false
    var items: [Item] = []
    var frames = 0
    var bytes = 0
    var waiter: CheckedContinuation<Item?, Never>?
  }

  init(subscribe: String, limits: Limits = Limits()) {
    self.subscribe = subscribe
    self.limits = limits
  }

  /// Open the socket and hand every item to `deliver`, in order, one at a
  /// time, until the last one. Cancelling the task closes the socket and
  /// delivers nothing more.
  func run(_ transport: HTTPTransport, deliver: @Sendable (Item) async -> Void) async {
    await withTaskCancellationHandler {
      let reader = Task { await self.read(transport) }
      while let item = await next() {
        await deliver(item)
        if case .end = item { break }
      }
      reader.cancel()
      cancel()
    } onCancel: {
      cancel()
    }
  }

  /// Close the socket and stop delivering. Idempotent.
  func cancel() {
    let (task, waiter) = state.withLock { state in
      // Close once: a second `cancel(with:reason:)` can abort the close.
      let task = state.cancelled ? nil : state.task
      state.cancelled = true
      state.ended = true
      state.items.removeAll()
      return (task, state.waiter.take())
    }
    waiter?.resume(returning: nil)
    task?.cancel(with: .goingAway, reason: nil)
  }

  // MARK: Reading

  private func read(_ transport: HTTPTransport) async {
    guard let url = transport.endpoint("live", websocket: true) else {
      return enqueue(.end(.failure("live failed: invalid URL")))
    }
    let credential: String
    let epoch: UInt64
    do {
      (credential, epoch) = try await transport.credentials.current()
    } catch {
      return enqueue(.end(.failure("live failed: \(error)")))
    }
    let task = transport.session.webSocket(with: transport.request(url, credential: credential)) {
      $0.maximumMessageSize = limits.frameBytes
      $0.delegate = self
    }
    guard let task else { return enqueue(.end(.failure("live failed: connection stopped"))) }
    let cancelled = state.withLock { state in
      state.task = task
      return state.cancelled
    }
    if cancelled {
      task.cancel(with: .goingAway, reason: nil)
      return
    }
    do {
      while true {
        let message = try await Self.receive(task)
        opened(task)
        switch message {
        case .string(let text): received(text, task)
        case .data(let data):
          guard let text = String(validating: data, as: UTF8.self) else {
            task.cancel(with: .unsupportedData, reason: nil)
            return enqueue(.end(.failure("live failed: a binary frame is not UTF-8")))
          }
          received(text, task)
        @unknown default:
          task.cancel(with: .unsupportedData, reason: nil)
          return enqueue(.end(.failure("live failed: unknown frame")))
        }
      }
    } catch {
      let (opened, cancelled) = state.withLock { ($0.opened, $0.cancelled) }
      if cancelled { return }
      let outcome = Self.ending(task, error: error, opened: opened)
      if outcome.status == 401, outcome.refusal == nil { transport.credentials.refused(epoch) }
      enqueue(.end(outcome))
    }
  }

  /// The next message, through the completion-handler API. The async
  /// `receive()` answers Swift task cancellation with a plain `cancel()`,
  /// which aborts the connection before the close frame that
  /// `cancel(with:reason:)` queued is written; the socket is only ever
  /// closed with a code here.
  private static func receive(_ task: URLSessionWebSocketTask) async throws
    -> URLSessionWebSocketTask.Message
  {
    try await withCheckedThrowingContinuation { continuation in
      task.receive { continuation.resume(with: $0) }
    }
  }

  /// The last result of a socket whose `receive` failed with `error`.
  static func ending(_ task: URLSessionWebSocketTask, error: any Error, opened: Bool) -> EffectOutcome {
    guard opened else {
      // A refused upgrade: `receive` fails with `badServerResponse`, and the
      // status and headers are in `response`; the body is not exposed
      // (design §8, row 1).
      guard let response = task.response as? HTTPURLResponse, response.statusCode != 101 else {
        return .failure("live failed: \(error.localizedDescription)")
      }
      let status = response.statusCode
      if response.value(forHTTPHeaderField: "axton-admission") == "refused" {
        return .failure("live refused: \(status)", status: status, refusal: "")
      }
      if status == 401 { return .failure("authentication expired", status: 401) }
      return .failure("live failed: \(status)", status: status)
    }
    switch task.closeCode {
    case .normalClosure, .goingAway:
      return .success(.object(["event": .string("closed")]))
    case .invalid:
      return .failure("live disconnected: \(error.localizedDescription)")
    case let code:
      let reason = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
      return .failure("live disconnected: \(code.rawValue) \(reason)")
    }
  }

  /// One frame: queued, or past the bound, the buffer is dropped, `overflow`
  /// queued and the socket closed. A frame over `frameBytes` never arrives:
  /// `maximumMessageSize` fails the socket.
  private func received(_ text: String, _ task: URLSessionWebSocketTask) {
    let size = text.utf8.count
    let overflowed = state.withLock { state -> Bool in
      guard !state.ended else { return false }
      if state.frames >= limits.bufferedFrames || state.bytes + size > limits.bufferedBytes {
        state.items.removeAll { if case .message = $0 { true } else { false } }
        state.frames = 0
        state.bytes = 0
        return true
      }
      return false
    }
    if overflowed {
      task.cancel(with: .goingAway, reason: nil)
      enqueue(.end(.success(.object(["event": .string("overflow")]))))
    } else {
      enqueue(.message(text))
    }
  }

  /// The upgrade succeeded: report it, then send the subscription. Runs on
  /// the delegate's open or, if that came later, on the first frame.
  private func opened(_ task: URLSessionWebSocketTask) {
    let first = state.withLock { state -> Bool in
      guard !state.opened, !state.ended else { return false }
      state.opened = true
      return true
    }
    guard first else { return }
    enqueue(.opened)
    task.send(.string(subscribe)) { _ in
      // A failed send fails `receive` too, which reports the end.
    }
  }

  func urlSession(
    _ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?
  ) {
    opened(webSocketTask)
  }

  // MARK: The queue

  private func enqueue(_ item: Item) {
    let waiter = state.withLock { state -> CheckedContinuation<Item?, Never>? in
      guard !state.ended else { return nil }
      if case .end = item { state.ended = true }
      if let waiter = state.waiter.take() { return waiter }
      state.items.append(item)
      if case .message(let text) = item {
        state.frames += 1
        state.bytes += text.utf8.count
      }
      return nil
    }
    waiter?.resume(returning: item)
  }

  /// The next item, waiting for one; `nil` once cancelled.
  private func next() async -> Item? {
    await withCheckedContinuation { continuation in
      let ready = state.withLock { state -> Item?? in
        if state.cancelled { return .some(nil) }
        guard !state.items.isEmpty else {
          state.waiter = continuation
          return nil
        }
        let item = state.items.removeFirst()
        if case .message(let text) = item {
          state.frames -= 1
          state.bytes -= text.utf8.count
        }
        return .some(item)
      }
      if let ready { continuation.resume(returning: ready) }
    }
  }
}
