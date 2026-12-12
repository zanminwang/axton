import Foundation
import Synchronization

/// The answer of one task: its value, and what its `onValue` made while the
/// completion was dispatched.
struct Answer: Sendable {
  let value: JSONValue
  let attachment: (any Sendable)?
}

/// Runs with a successful value while its completion is dispatched, before
/// any later event of the same batch: where a Call, an observer or a
/// connection's effect handlers are registered (design §4.10, rule 2). What
/// it returns travels to the caller with the value; what it throws fails the
/// task.
typealias OnValue = @Sendable (isolated Bridge, JSONValue) throws -> (any Sendable)?

/// One effect's answer: `{ok: true, value}` or `{ok: false, error}`.
struct EffectOutcome: Sendable {
  let ok: Bool
  let value: JSONValue?
  let message: String
  let status: Int?
  let refusal: String?
  let retry: Bool

  static func success(_ value: JSONValue? = nil) -> EffectOutcome {
    EffectOutcome(ok: true, value: value, message: "", status: nil, refusal: nil, retry: false)
  }

  static func failure(
    _ message: String, status: Int? = nil, refusal: String? = nil, retry: Bool = false
  ) -> EffectOutcome {
    EffectOutcome(
      ok: false, value: nil, message: message, status: status, refusal: refusal, retry: retry)
  }

  var wire: JSONValue {
    if ok {
      var outcome: Record = ["ok": .bool(true)]
      if let value { outcome["value"] = value }
      return .object(outcome)
    }
    var error: Record = ["message": .string(message)]
    if let status { error["status"] = .int(status) }
    if let refusal { error["refusal"] = .string(refusal) }
    if retry { error["retry"] = .bool(true) }
    return .object(["ok": .bool(false), "error": .object(error)])
  }
}

/// How the client executes one effect kind.
enum EffectHandler: Sendable {
  case timer
  case http(HTTPTransport)
  case prerequisite([String: PrerequisiteHandler])
}

/// The client side of one Rust runtime: request ids and their waiters, effect
/// handlers and the effects in flight, the drain loop, and the end of the
/// runtime.
///
/// Every event is dispatched by `drain()`, which is synchronous: an actor is
/// re-entrant at each suspension, so an `await` there would let a second drain
/// or an application call run between two events (design §4.10, rule 1).
/// Whatever must wait is started as a task and answers later through
/// `finish(_:_:)`.
///
/// Ownership (rule 11): Rust's wake context is a separate `WakeBox`; one drain
/// task iterates its stream and holds this actor weakly, as do effect tasks
/// and `Connection` and `Call`. `Client` holds it strongly. When the last
/// `Client` goes without `close()`, `deinit` detaches and only then releases
/// the box.
actor Bridge {
  nonisolated let runtime: UInt64
  private nonisolated let carrier: any Carrier
  private nonisolated let box: Unmanaged<WakeBox>
  private nonisolated let reports: AsyncStream<ClientReport>.Continuation
  /// `Client.connection`, readable without awaiting.
  nonisolated let currentConnection = Mutex<Connection?>(nil)

  /// Request ids: decimal strings from one increasing counter. Open is `1`.
  private var lastRequest = 1
  private var routes: [String: Route] = [:]
  private var handlers: [String: EffectHandler]
  private var effects: [String: Task<Void, Never>] = [:]
  /// Effects deliberately left unanswered until the runtime cancels them:
  /// `socket`, until the live-sync unit (see `effect(_:)`).
  private var held: Set<String> = []
  private var calls: [String: WeakCall] = [:]
  private var connection: (handle: Connection, transport: HTTPTransport)?
  private(set) var detached = false
  private var closeWaiters: [CheckedContinuation<Void, Never>] = []
  /// Test seam: the order requests were admitted and completed in.
  private var log: (submitted: [String], completed: [String])?

  /// Test seam: the wake box, to see that it is freed.
  nonisolated let wakeBox: WeakReference<WakeBox>

  private struct Route {
    let continuation: CheckedContinuation<Answer, any Error>
    let onValue: OnValue?
  }

  private struct WeakCall {
    weak var core: CallCore?
  }

  private init(
    runtime: UInt64, carrier: any Carrier, box: Unmanaged<WakeBox>,
    reports: AsyncStream<ClientReport>.Continuation, handlers: [String: EffectHandler]
  ) {
    self.runtime = runtime
    self.carrier = carrier
    self.box = box
    self.reports = reports
    self.handlers = handlers
    wakeBox = WeakReference(box.takeUnretainedValue())
  }

  deinit {
    // Never inside the wake: the wake holds no reference to this actor.
    carrier.detach(runtime)
    for task in effects.values { task.cancel() }
    if let current = connection {
      current.handle.markStopped()
      current.transport.session.invalidateAndCancel()
    }
    for call in calls.values { call.core?.close() }
    for route in routes.values { route.continuation.resume(throwing: AxtonError.closed) }
    box.takeUnretainedValue().continuation.finish()
    // No wake runs after `detach` returned, so Rust holds no pointer to it.
    box.release()
    reports.finish()
    currentConnection.withLock { $0 = nil }
  }

  /// Open a runtime with `request` (whose `requestId` is `1`) and wait for
  /// its open to complete. `handlers` (timer, prerequisite) are installed
  /// before the first drain. A failed open waits for `runtimeClosed`, which
  /// detaches, and throws its reason; a refused one throws at once.
  static func open(
    carrier: any Carrier, request: String, handlers: [String: EffectHandler],
    reports: AsyncStream<ClientReport>.Continuation
  ) async throws -> (Bridge, JSONValue) {
    let (wakes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let box = Unmanaged.passRetained(WakeBox(continuation))
    let (runtime, error) = carrier.open(request, context: box.toOpaque())
    guard runtime != 0 else {
      continuation.finish()
      box.release()
      throw AxtonError(runtimeMessage: error ?? "runtime open failed", details: nil)
    }
    let bridge = Bridge(
      runtime: runtime, carrier: carrier, box: box, reports: reports, handlers: handlers)
    do {
      let opened = try await bridge.start(wakes)
      return (bridge, opened)
    } catch {
      await bridge.closed()
      throw error
    }
  }

  /// Register the open's route, then start draining.
  private func start(_ wakes: AsyncStream<Void>) async throws -> JSONValue {
    try await withCheckedThrowingContinuation { continuation in
      routes["1"] = Route(continuation: continuation, onValue: nil)
      Task.detached { [weak self] in
        for await _ in wakes {
          guard let bridge = self else { return }
          await bridge.drain()
        }
      }
    }.value
  }

  // MARK: Tasks

  /// Submit `command` as a task and wait for its completion.
  ///
  /// A `cancellable` task (a read) throws `CancellationError` when the
  /// awaiting task is cancelled; the runtime still runs it and its answer is
  /// dropped. Otherwise (a write) cancellation is checked before submission
  /// only, so the caller always learns whether the write happened (§3.7).
  func task(_ command: Record, cancellable: Bool, onValue: OnValue? = nil) async throws -> Answer {
    try await route(cancellable: cancellable, onValue: onValue) { id in
      ["type": .string("task"), "requestId": .string(id), "command": .object(command)]
    }
  }

  private func route(
    cancellable: Bool, onValue: OnValue?, envelope: (String) -> Record
  ) async throws -> Answer {
    guard !detached else { throw AxtonError.closed }
    try Task.checkCancellation()
    lastRequest += 1
    let id = String(lastRequest)
    let message = try JSONValue.object(envelope(id)).encoded()
    guard cancellable else {
      return try await withCheckedThrowingContinuation { continuation in
        admit(id, message, Route(continuation: continuation, onValue: onValue))
      }
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        admit(id, message, Route(continuation: continuation, onValue: onValue))
      }
    } onCancel: {
      Task { await self.abandon(id) }
    }
  }

  /// Register the route before admission; a refusal removes and fails it.
  private func admit(_ id: String, _ message: String, _ route: Route) {
    routes[id] = route
    log?.submitted.append(id)
    if let refusal = carrier.submit(runtime, message),
      let route = routes.removeValue(forKey: id)
    {
      route.continuation.resume(throwing: AxtonError(runtimeMessage: refusal, details: nil))
    }
  }

  /// The awaiting task was cancelled: stop waiting; a later answer is dropped.
  private func abandon(_ id: String) {
    routes.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
  }

  /// Answer one effect, unless it was cancelled or already answered.
  func finish(_ effectId: String, _ outcome: EffectOutcome) {
    guard effects.removeValue(forKey: effectId) != nil else { return }
    submitQuietly(["type": .string("effectResult"), "effectId": .string(effectId), "outcome": outcome.wire])
  }

  /// A refusal here means the runtime is gone, which fences the input anyway.
  private func submitQuietly(_ envelope: Record) {
    guard !detached, let message = try? JSONValue.object(envelope).encoded() else { return }
    _ = carrier.submit(runtime, message)
  }

  // MARK: Close

  /// Send the priority `close` and wait for `runtimeClosed`. Idempotent.
  func close() async {
    guard !detached else { return }
    // A refusal means the runtime is already closing; `runtimeClosed` follows.
    _ = carrier.submit(runtime, #"{"type":"close"}"#)
    await closed()
  }

  /// Wait for `runtimeClosed`.
  private func closed() async {
    guard !detached else { return }
    await withCheckedContinuation { closeWaiters.append($0) }
  }

  // MARK: Registrations

  func register(_ call: CallCore) {
    if detached {
      call.close()
    } else {
      calls[call.id] = WeakCall(core: call)
    }
  }

  /// The last handle of a Call was released: drop its registry entry, unless
  /// a live Call holds the same id again.
  func unregister(_ id: String) {
    if let entry = calls[id], entry.core == nil { calls.removeValue(forKey: id) }
  }

  /// Install a connection's handlers while its `connect` completion is
  /// dispatched, before the first lane effect.
  func install(_ handle: Connection, _ transport: HTTPTransport) {
    connection = (handle, transport)
    handlers["http"] = .http(transport)
    currentConnection.withLock { $0 = handle }
  }

  /// Remove `handle`'s handlers, if they are still installed, and abort the
  /// effects they hold.
  func uninstall(_ handle: Connection) {
    guard let current = connection, current.handle === handle else { return }
    connection = nil
    handlers["http"] = nil
    current.transport.session.invalidateAndCancel()
    currentConnection.withLock { if $0 === handle { $0 = nil } }
  }

  // MARK: Drain and dispatch

  /// Drain until the batch is empty, dispatching every event in order.
  /// Synchronous, so never re-entrant: a wake during it is coalesced into the
  /// stream and drains again afterwards, finding nothing or what came after.
  ///
  /// Events parse one by one: an event that does not parse is reported and
  /// skipped, and the rest of its batch is dispatched. A batch with no
  /// parsable event ends this drain.
  func drain() {
    while !detached {
      let batch = JSONValue.parseBatch(carrier.drain(runtime))
      if batch.isEmpty { return }
      var dispatched = false
      for event in batch {
        if detached { return }
        switch event {
        case .success(let event):
          dispatched = true
          dispatch(event)
        case .failure(let error):
          reports.yield(.failure(message: "undecodable event: \(error)"))
        }
      }
      if !dispatched { return }
    }
  }

  private func dispatch(_ event: JSONValue) {
    guard let event = event.objectValue else { return }
    switch event["type"]?.stringValue {
    case "taskCompleted": complete(event)
    case "effect": effect(event)
    case "cancelEffect":
      if let id = event["effectId"]?.stringValue {
        effects.removeValue(forKey: id)?.cancel()
        held.remove(id)
      }
    case "callCompleted":
      if let id = event["callId"]?.stringValue, let outcome = event["outcome"] {
        calls.removeValue(forKey: id)?.core?.complete(outcome)
      }
    case "report":
      if let diagnostic = event["diagnostic"]?.objectValue { report(diagnostic) }
    case "runtimeClosed": terminate()
    default:
      // `trace` is not requested; `observerChanged` and
      // `transactionCallState` have no registrations yet (later units).
      break
    }
  }

  /// Remove the route, then settle it exactly once.
  private func complete(_ event: Record) {
    guard let id = event["requestId"]?.stringValue, let route = routes.removeValue(forKey: id)
    else { return }
    log?.completed.append(id)
    guard event["ok"] == .bool(true) else {
      route.continuation.resume(
        throwing: AxtonError(
          runtimeMessage: event["error"]?.stringValue ?? "task failed",
          details: event["details"]?.objectValue))
      return
    }
    let value = event["value"] ?? .null
    do {
      let attachment = try route.onValue?(self, value)
      route.continuation.resume(returning: Answer(value: value, attachment: attachment))
    } catch {
      route.continuation.resume(throwing: error)
    }
  }

  private func effect(_ event: Record) {
    guard let id = event["effectId"]?.stringValue, let operation = event["operation"]?.objectValue
    else { return }
    let kind = operation["kind"]?.stringValue ?? ""
    if kind == "callback" {
      // Transactions are a later unit: nothing here submits one, so no
      // callback can be ours.
      submitQuietly([
        "type": .string("callbackResult"), "effectId": .string(id),
        "transactionId": operation["transactionId"] ?? .string(""), "ok": .bool(false),
        "error": .string("no transaction callback"),
      ])
      return
    }
    if kind == "socket" {
      // Until the live-sync unit, no socket opens, and none fails: a failed
      // socket makes the core handshake again, and a successful handshake
      // resets its backoff, so the client would handshake every 500 ms.
      // Unanswered, the core keeps catching up over HTTP, as it does while
      // a socket connects, and cancels it with the connection.
      held.insert(id)
      return
    }
    guard let handler = handlers[kind] else {
      // Rule 5. `refreshAuth` lands here until its unit: the core counts it
      // as a failed request and backs off (250 ms doubling to 30 s).
      submitQuietly([
        "type": .string("effectResult"), "effectId": .string(id),
        "outcome": EffectOutcome.failure("unsupported effect").wire,
      ])
      return
    }
    switch handler {
    case .timer:
      let millis = Self.timerMilliseconds(operation["millis"])
      effects[id] = Task.detached { [weak self] in
        // `ContinuousClock` keeps counting while the app is suspended, so an
        // overdue timer fires as soon as the process runs again.
        do { try await Task.sleep(for: .milliseconds(millis)) } catch { return }
        await self?.finish(id, .success())
      }
    case .http(let transport):
      let route = operation["route"]?.stringValue ?? ""
      let body = operation["body"]?.stringValue ?? ""
      effects[id] = Task.detached { [weak self] in
        let outcome = await transport.post(route: route, body: body)
        if Task.isCancelled { return }
        await self?.finish(id, outcome)
      }
    case .prerequisite(let registered):
      let name = operation["name"]?.stringValue ?? ""
      let arguments = operation["arguments"]?.objectValue ?? [:]
      effects[id] = Task.detached { [weak self] in
        let outcome: EffectOutcome
        if let handler = registered[name] {
          do {
            try await handler(arguments)
            outcome = .success()
          } catch let retry as PrerequisiteRetry {
            outcome = .failure(retry.message, retry: true)
          } catch {
            outcome = .failure(String(describing: error))
          }
        } else {
          outcome = .failure("missing prerequisite handler")
        }
        if Task.isCancelled { return }
        await self?.finish(id, outcome)
      }
    }
  }

  /// A timer's `millis`, a `u64`: one beyond `Int.max` parses as `.double`
  /// and waits `Int.max` ms rather than firing at once. `.milliseconds(Int.max)`
  /// does not trap: `Duration` counts in 128 bits.
  static func timerMilliseconds(_ value: JSONValue?) -> Int {
    switch value {
    case .int(let millis): max(0, millis)
    case .double(let millis): millis >= Double(Int.max) ? Int.max : millis > 0 ? Int(millis) : 0
    default: 0
    }
  }

  /// One `report` diagnostic, delivered in order outside the dispatch loop.
  private func report(_ diagnostic: Record) {
    switch diagnostic["kind"]?.stringValue {
    case "records":
      for entry in diagnostic["reports"]?.arrayValue ?? [] {
        guard let entry = entry.objectValue else { continue }
        reports.yield(
          .diverged(
            DivergedRecord(
              model: entry["model"]?.stringValue ?? "",
              identity: entry["identity"]?.objectValue ?? [:],
              code: entry["code"]?.stringValue,
              ordinal: entry["ordinal"]?.intValue,
              detail: entry["detail"] ?? .null)))
      }
    case "refused":
      // The runtime already stopped the connection: end the handle first.
      if let current = connection {
        current.handle.markStopped()
        uninstall(current.handle)
      }
      reports.yield(
        .admissionRefused(
          status: diagnostic["status"]?.intValue ?? 0, body: diagnostic["body"] ?? .null,
          message: diagnostic["message"]?.stringValue ?? ""))
    default:
      reports.yield(.failure(message: diagnostic["message"]?.stringValue ?? "runtime failure"))
    }
  }

  /// `runtimeClosed`: detach (no wake runs after it), fail what never
  /// completed, cancel every effect and end the streams.
  private func terminate() {
    guard !detached else { return }
    detached = true
    carrier.detach(runtime)
    for task in effects.values { task.cancel() }
    effects.removeAll()
    held.removeAll()
    if let current = connection {
      current.handle.markStopped()
      uninstall(current.handle)
    }
    handlers.removeAll()
    let pending = routes
    routes.removeAll()
    for route in pending.values { route.continuation.resume(throwing: AxtonError.closed) }
    for call in calls.values { call.core?.close() }
    calls.removeAll()
    reports.finish()
    box.takeUnretainedValue().continuation.finish()
    let waiters = closeWaiters
    closeWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
  }

  // MARK: Test seams

  func startLog() { log = ([], []) }
  var heldEffects: Int { held.count }
  var registeredCalls: Int { calls.count }
  func takeLog() -> (submitted: [String], completed: [String]) {
    defer { log = nil }
    return log ?? ([], [])
  }
}
