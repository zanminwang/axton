import Foundation
import Synchronization

/// Where and how to sync. A value; reusable across clients.
public struct ConnectionConfiguration: Sendable {
  /// The backend's HTTP or HTTPS base URL.
  public var url: URL
  /// Called for every request and socket, so it can return a refreshed credential.
  public var token: @Sendable () async throws -> String
  /// Sent with every request and the WebSocket upgrade. Headers AXTON sets
  /// itself (`Authorization`, `Content-Type`, the WebSocket handshake) are refused.
  public var headers: [String: String]
  /// Called when the backend answers 401. Renew the credential `token`
  /// returns, then return. Throw `CredentialRefused` when the user must sign
  /// in again; any other error is treated as transient.
  public var refreshCredentials: (@Sendable () async throws -> Void)?
  /// The limit for one Query, Fetch or other direct request.
  public var directTimeout: Duration

  public init(
    url: URL,
    token: @escaping @Sendable () async throws -> String,
    headers: [String: String] = [:],
    refreshCredentials: (@Sendable () async throws -> Void)? = nil,
    directTimeout: Duration = .seconds(30)
  ) {
    self.url = url
    self.token = token
    self.headers = headers
    self.refreshCredentials = refreshCredentials
    self.directTimeout = directTimeout
  }

  /// Headers AXTON sets itself: the credential, the body and the handshake
  /// (the Dart client's list).
  static func isReserved(_ header: String) -> Bool {
    let name = header.lowercased()
    return ["authorization", "content-type", "content-length", "host", "connection", "upgrade"]
      .contains(name) || name.hasPrefix("sec-websocket-")
  }

  /// `directTimeout` as the wire's whole milliseconds, rounded up, within
  /// 1...2147483647. The bounds are compared before anything is converted:
  /// `seconds * 1000` traps past `Int64.max / 1000`, and `components` itself
  /// traps for a `Duration` beyond `Int64.max` seconds.
  var directTimeoutMilliseconds: Int {
    Self.wireMilliseconds(directTimeout)
  }

  static func wireMilliseconds(_ duration: Duration) -> Int {
    let limit = 2_147_483_647
    guard duration < .milliseconds(limit) else { return limit }
    guard duration > .zero else { return 1 }
    let (seconds, attoseconds) = duration.components
    // 0 <= seconds < 2147484 and 0 <= attoseconds < 10^18 here.
    let millis = seconds * 1000 + (attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
    return Int(max(millis, 1))
  }
}

/// The controls of one connection.
public final class Connection: Sendable {
  private let bridge: WeakReference<Bridge>
  private let stopped = Mutex(false)

  init(_ bridge: Bridge) {
    self.bridge = WeakReference(bridge)
  }

  /// Stop background network work. Local reads and writes stay available.
  public func pause() async throws { try await control("pause") }
  /// Resume after `pause` and schedule work.
  public func resume() async throws { try await control("resume") }
  /// Ask the runtime to re-evaluate pending work now, without waiting for its backoff.
  public func wake() async throws { try await control("wake") }

  /// Stop this connection for good. The client stays open. Idempotent.
  public func close() async {
    guard !markStopped(), let bridge = bridge.value else { return }
    if bridge.insideOpenTransaction {
      // `stop` would wait behind the transaction whose body runs here: send
      // it without waiting; the handle is stopped already.
      await bridge.send(["kind": .string("connection"), "event": .string("stop")])
      await bridge.uninstall(self)
      return
    }
    // A closed runtime already stopped everything.
    _ = try? await bridge.task(["kind": .string("connection"), "event": .string("stop")], cancellable: false)
    await bridge.uninstall(self)
  }

  /// Mark the handle stopped; answers whether it already was.
  @discardableResult
  func markStopped() -> Bool {
    stopped.withLock { stopped in
      defer { stopped = true }
      return stopped
    }
  }

  /// The runtime has no connection id, so a stopped handle's controls stop
  /// here instead of altering a later connection (as in Dart).
  private func control(_ event: String) async throws {
    guard !stopped.withLock({ $0 }) else { return }
    guard let bridge = bridge.value else { throw AxtonError.closed }
    if bridge.insideOpenTransaction {
      throw AxtonError(.transactionActive, message: AxtonError.Code.transactionActive.rawValue)
    }
    _ = try await bridge.task(["kind": .string("connection"), "event": .string(event)], cancellable: false)
  }
}

/// A weak reference that is `Sendable` when its target is.
final class WeakReference<Target: AnyObject & Sendable>: Sendable {
  private let storage: Mutex<Weak>

  private struct Weak: @unchecked Sendable {
    weak var target: Target?
  }

  init(_ target: Target?) {
    storage = Mutex(Weak(target: target))
  }

  var value: Target? { storage.withLock { $0.target } }
}

/// One connection's `URLSession`, invalidated once.
///
/// Creating a task on an invalidated session raises an Objective-C exception,
/// which no Swift `catch` stops. So a request is created and started under
/// the same lock that `invalidate()` sets its flag under: one that comes
/// later fails as cancelled, and one that came first is cancelled by
/// `invalidateAndCancel()`. Effect tasks may outlive the bridge and the
/// connection (a token call still running, say); they never touch the
/// `URLSession` directly.
final class HTTPSession: Sendable {
  private let session: URLSession
  private let invalidated = Mutex(false)

  init(_ configuration: URLSessionConfiguration) {
    session = URLSession(configuration: configuration)
  }

  /// End the session: requests in flight are cancelled, later ones refused.
  /// Idempotent.
  func invalidate() {
    let first = invalidated.withLock { invalidated in
      defer { invalidated = true }
      return !invalidated
    }
    if first { session.invalidateAndCancel() }
  }

  /// Send `request`. Cancelling the calling task cancels it. Throws
  /// `URLError(.cancelled)` once the session is invalidated.
  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let started = Mutex<(task: URLSessionDataTask?, cancelled: Bool)>((nil, false))
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let task = invalidated.withLock { invalidated -> URLSessionDataTask? in
          guard !invalidated else { return nil }
          let task = session.dataTask(with: request) { data, response, error in
            if let error {
              continuation.resume(throwing: error)
            } else if let data, let response {
              continuation.resume(returning: (data, response))
            } else {
              continuation.resume(throwing: URLError(.badServerResponse))
            }
          }
          task.resume()
          return task
        }
        guard let task else {
          continuation.resume(throwing: URLError(.cancelled))
          return
        }
        let cancelled = started.withLock { started in
          started.task = task
          return started.cancelled
        }
        if cancelled { task.cancel() }
      }
    } onCancel: {
      let task = started.withLock { started in
        started.cancelled = true
        return started.task
      }
      task?.cancel()
    }
  }
}

/// The `http` effect: `POST <base path>/sync/<route>` on one ephemeral
/// `URLSession` per connection (design §4.10, rule 6; §6).
struct HTTPTransport: Sendable {
  let base: URL
  let token: @Sendable () async throws -> String
  let headers: [String: String]
  let session: HTTPSession

  init(_ configuration: ConnectionConfiguration) {
    base = configuration.url
    token = configuration.token
    headers = configuration.headers
    let sessionConfiguration = URLSessionConfiguration.ephemeral
    sessionConfiguration.httpCookieAcceptPolicy = .never
    sessionConfiguration.httpShouldSetCookies = false
    sessionConfiguration.httpCookieStorage = nil
    sessionConfiguration.urlCache = nil
    sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
    session = HTTPSession(sessionConfiguration)
  }

  /// The endpoint for `path` under the base URL's path, `http(s)` or `ws(s)`.
  func endpoint(_ path: String, websocket: Bool = false) -> URL? {
    guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
      return nil
    }
    let secure = components.scheme == "https" || components.scheme == "wss"
    components.scheme = websocket ? (secure ? "wss" : "ws") : (secure ? "https" : "http")
    var prefix = components.path
    while prefix.hasSuffix("/") { prefix.removeLast() }
    components.path = "\(prefix)/sync/\(path)"
    return components.url
  }

  /// The route's path, or `nil` for a route this client does not know; such
  /// a route is refused rather than posted elsewhere.
  static func path(_ route: String) -> String? {
    switch route {
    case "handshake": "handshake"
    case "push": "mutations"
    case "pull": "pull"
    case "action": "actions"
    case "fetch": "fetch"
    default: nil
    }
  }

  /// One request. 2xx answers the body as text. An answer marked
  /// `axton-admission: refused` fails with its status and body as the
  /// refusal, a 401 as "authentication expired", any other status with that
  /// status; a transport error has no status. Cancelling the task cancels the
  /// token call and the request.
  func post(route: String, body: String) async -> EffectOutcome {
    guard let path = Self.path(route), let url = endpoint(path) else {
      return .failure("unknown route \(route)")
    }
    do {
      let credential = try await token()
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
      request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = Data(body.utf8)
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else {
        return .failure("\(route) failed: not an HTTP response")
      }
      let text = String(decoding: data, as: UTF8.self)
      let status = http.statusCode
      if (200..<300).contains(status) { return .success(.string(text)) }
      if http.value(forHTTPHeaderField: "axton-admission") == "refused" {
        return .failure("\(route) failed: \(status) \(text)", status: status, refusal: text)
      }
      if status == 401 { return .failure("authentication expired", status: 401) }
      return .failure("\(route) failed: \(status) \(text)", status: status)
    } catch {
      return .failure(String(describing: error))
    }
  }
}
