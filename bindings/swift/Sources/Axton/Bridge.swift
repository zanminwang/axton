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

/// Runs exactly once with a task's outcome as the runtime decided it, even
/// when its caller stopped waiting, and also when the task was never
/// admitted: a transaction's command accounting, a watch's registration, the
/// end of a `transaction` task. Runs while the completion is dispatched.
typealias OnSettle = @Sendable (Result<JSONValue, any Error>) -> Void

/// One effect's answer: `{ok: true, value}` or `{ok: false, error}`.
struct EffectOutcome: Sendable {
  let ok: Bool
  let value: JSONValue?
  let message: String
  let status: Int?
  let refusal: String?
  /// The `code` of a non-2xx answer's JSON body: with `status`, how the
  /// runtime tells a refusal that ends the connection from a failure it
  /// retries (`crates/client/src/sync/refusal.rs`). It never reads `message`.
  let code: String?
  let retry: Bool

  static func success(_ value: JSONValue? = nil) -> EffectOutcome {
    EffectOutcome(
      ok: true, value: value, message: "", status: nil, refusal: nil, code: nil, retry: false)
  }

  static func failure(
    _ message: String, status: Int? = nil, refusal: String? = nil, code: String? = nil,
    retry: Bool = false
  ) -> EffectOutcome {
    EffectOutcome(
      ok: false, value: nil, message: message, status: status, refusal: refusal, code: code,
      retry: retry)
  }

  /// The string `code` of a JSON object body, if it has one.
  static func code(of body: String) -> String? {
    guard case .object(let object)? = try? JSONValue.parse(body),
      case .string(let code)? = object["code"]
    else { return nil }
    return code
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
    if let code { error["code"] = .string(code) }
    if retry { error["retry"] = .bool(true) }
    return .object(["ok": .bool(false), "error": .object(error)])
  }
}

/// Every envelope the client submits to the runtime, in the spelling Rust
/// decodes (`fixtures/bridge/envelopes.json` pins it for every binding).
enum Envelope {
  static func task(_ id: String, _ command: Record) -> Record {
    ["type": .string("task"), "requestId": .string(id), "command": .object(command)]
  }

  static func transactionCommand(
    _ id: String, transactionId: String, scope: String?, _ command: Record
  ) -> Record {
    var envelope: Record = [
      "type": .string("transactionCommand"), "requestId": .string(id),
      "transactionId": .string(transactionId), "command": .object(command),
    ]
    if let scope { envelope["scope"] = .string(scope) }
    return envelope
  }

  static func callbackResult(
    _ effectId: String, transactionId: JSONValue, ok: Bool, error: String?
  ) -> Record {
    var envelope: Record = [
      "type": .string("callbackResult"), "effectId": .string(effectId),
      "transactionId": transactionId, "ok": .bool(ok),
    ]
    if let error { envelope["error"] = .string(error) }
    return envelope
  }

  /// `outcome` is an `EffectOutcome.wire`.
  static func effectResult(_ effectId: String, outcome: JSONValue) -> Record {
    ["type": .string("effectResult"), "effectId": .string(effectId), "outcome": outcome]
  }

  static let close = #"{"type":"close"}"#
}

/// How the client executes one effect kind.
enum EffectHandler: Sendable {
  case timer
  case http(HTTPTransport)
  case socket(HTTPTransport, LiveSocket.Limits)
  case refreshAuth(Credentials)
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
  /// The Stream the Store is bound to.
  nonisolated let stream: String

  /// Request ids: decimal strings from one increasing counter. Open is `1`.
  private var lastRequest = 1
  private var routes: [String: Route] = [:]
  private var handlers: [String: EffectHandler]
  private var effects: [String: Task<Void, Never>] = [:]
  private var calls: [String: WeakCall] = [:]
  /// Registered observers by `observerId`: how each turns a snapshot into an
  /// element, and where the element goes.
  private var observers: [String: any ObserverRoute] = [:]
  /// `callback` effects dispatched to a `transaction` caller and not claimed
  /// yet. A `cancelEffect` or the end of the runtime removes one, and then
  /// its body never starts (design §4.10, rule 3).
  private var callbacks: Set<String> = []
  private var connection: (handle: Connection, transport: HTTPTransport)?
  /// The bound Stream's status registration, fanned out to `watchStatus`
  /// iterators (design §4.10, rule 9).
  private var status = StatusRegistration()
  /// Transactions whose result was sent: no command of theirs is sent after
  /// it. Forgotten when the `transaction` task completes; the runtime
  /// refuses later ones itself.
  private var answeredTransactions: Set<String> = []
  /// Test seam: transactions whose result was sent and that have not settled.
  var answeredTransactionCount: Int { answeredTransactions.count }
  /// Test seam: the frame buffer of the next sockets.
  var socketLimits = LiveSocket.Limits()
  private(set) var detached = false
  private var closeWaiters: [CheckedContinuation<Void, Never>] = []
  /// Test seam: the order requests were admitted and completed in.
  private var log: (submitted: [String], completed: [String])?

  /// Test seam: the wake box, to see that it is freed.
  nonisolated let wakeBox: WeakReference<WakeBox>

  /// The token of the transaction whose body runs now, if any: a call on
  /// this client from a task bound to it would wait behind the transaction
  /// that waits for the body (design §3.10).
  nonisolated let openTransaction = Mutex<UInt64?>(nil)

  /// Whether the current task runs inside this client's open transaction body.
  nonisolated var insideOpenTransaction: Bool {
    guard let open = openTransaction.withLock({ $0 }) else { return false }
    return TransactionContext.current.owned.contains(open)
  }

  private struct Route {
    /// The caller's wait; `nil` once it stopped waiting (a cancelled read)
    /// or for work nobody awaits through it.
    var continuation: CheckedContinuation<Answer, any Error>?
    let onValue: OnValue?
    let onSettle: OnSettle?
    /// A `transaction` task: where its `callback` effect goes.
    let run: TransactionRun?

    init(
      continuation: CheckedContinuation<Answer, any Error>?, onValue: OnValue? = nil,
      onSettle: OnSettle? = nil, run: TransactionRun? = nil
    ) {
      self.continuation = continuation
      self.onValue = onValue
      self.onSettle = onSettle
      self.run = run
    }

    /// Settle once: the accounting first, then the caller.
    func settle(_ result: Result<Answer, any Error>) {
      onSettle?(result.map(\.value))
      continuation?.resume(with: result)
    }
  }

  private struct WeakCall {
    weak var core: CallCore?
  }

  private init(
    runtime: UInt64, carrier: any Carrier, box: Unmanaged<WakeBox>,
    reports: AsyncStream<ClientReport>.Continuation, handlers: [String: EffectHandler],
    stream: String
  ) {
    self.runtime = runtime
    self.carrier = carrier
    self.box = box
    self.reports = reports
    self.handlers = handlers
    self.stream = stream
    wakeBox = WeakReference(box.takeUnretainedValue())
  }

  deinit {
    // Never inside the wake: the wake holds no reference to this actor.
    carrier.detach(runtime)
    for task in effects.values { task.cancel() }
    if let current = connection {
      current.handle.markStopped()
      current.transport.session.invalidate()
    }
    for call in calls.values { call.core?.end() }
    for observer in observers.values { observer.end() }
    for sink in status.sinks.values { sink.end() }
    for route in routes.values { route.settle(.failure(AxtonError.closed)) }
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
    reports: AsyncStream<ClientReport>.Continuation, stream: String = ""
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
      runtime: runtime, carrier: carrier, box: box, reports: reports, handlers: handlers,
      stream: stream)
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
      routes["1"] = Route(continuation: continuation)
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
  ///
  /// `checksCancellation: false` submits even for a cancelled caller, who
  /// then stops waiting at once: work that must reach Rust once its first
  /// half did (`bootstrap()`).
  func task(
    _ command: Record, cancellable: Bool, checksCancellation: Bool = true, onValue: OnValue? = nil,
    onSettle: OnSettle? = nil
  ) async throws -> Answer {
    try await route(
      cancellable: cancellable, checksCancellation: checksCancellation, onValue: onValue,
      onSettle: onSettle
    ) { id in
      Envelope.task(id, command)
    }
  }

  /// One command of the open callback transaction `transactionId`, in the
  /// savepoint `scope` (`nil` at its top level). `onSettle` runs once with
  /// the runtime's answer even when a cancelled caller stopped waiting.
  ///
  /// A savepoint's `release` or `rollbackSavepoint` passes
  /// `checksCancellation: false`: closing a scope is bookkeeping a cancelled
  /// body still needs, or the transaction would end with a savepoint open.
  func transactionCommand(
    _ transactionId: String, scope: String?, _ command: Record, cancellable: Bool,
    checksCancellation: Bool = true, onValue: OnValue? = nil, onSettle: OnSettle? = nil
  ) async throws -> Answer {
    guard !answeredTransactions.contains(transactionId) else {
      // The result was sent: a command now would reach Rust after it.
      let error = AxtonError(.transactionClosed, message: AxtonError.Code.transactionClosed.rawValue)
      onSettle?(.failure(error))
      throw error
    }
    return try await route(
      cancellable: cancellable, checksCancellation: checksCancellation, onValue: onValue,
      onSettle: onSettle
    ) { id in
      Envelope.transactionCommand(id, transactionId: transactionId, scope: scope, command)
    }
  }

  private func route(
    cancellable: Bool, checksCancellation: Bool = true, onValue: OnValue?, onSettle: OnSettle?,
    envelope: (String) -> Record
  ) async throws -> Answer {
    let message: (id: String, text: String)
    do {
      guard !detached else { throw AxtonError.closed }
      if checksCancellation { try Task.checkCancellation() }
      lastRequest += 1
      let id = String(lastRequest)
      message = (id, try JSONValue.object(envelope(id)).encoded())
    } catch {
      onSettle?(.failure(error))
      throw error
    }
    guard cancellable else {
      return try await withCheckedThrowingContinuation { continuation in
        admit(
          message.id, message.text,
          Route(continuation: continuation, onValue: onValue, onSettle: onSettle))
      }
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        admit(
          message.id, message.text,
          Route(continuation: continuation, onValue: onValue, onSettle: onSettle))
      }
    } onCancel: {
      Task { await self.abandon(message.id) }
    }
  }

  /// Submit `command` as a task nobody awaits: an `unwatch`, a
  /// `watchSnapshot`. Synchronous, so it can be sent while an event is
  /// dispatched. Answers whether it was admitted.
  @discardableResult
  func send(_ command: Record, onSettle: OnSettle? = nil) -> Bool {
    guard !detached else {
      onSettle?(.failure(AxtonError.closed))
      return false
    }
    lastRequest += 1
    let id = String(lastRequest)
    let envelope = Envelope.task(id, command)
    guard let message = try? JSONValue.object(envelope).encoded() else {
      onSettle?(.failure(AxtonError(.invalidArgument, message: "unencodable command")))
      return false
    }
    return admit(id, message, Route(continuation: nil, onSettle: onSettle))
  }

  /// Register the route before admission; a refusal removes and settles it.
  @discardableResult
  private func admit(_ id: String, _ message: String, _ route: Route) -> Bool {
    routes[id] = route
    log?.submitted.append(id)
    if let refusal = carrier.submit(runtime, message),
      let route = routes.removeValue(forKey: id)
    {
      route.settle(.failure(AxtonError(runtimeMessage: refusal, details: nil)))
      return false
    }
    return true
  }

  /// The awaiting task was cancelled: stop waiting. The route stays until
  /// the runtime answers, so its accounting (`onSettle`) still runs; the
  /// answer itself is dropped.
  private func abandon(_ id: String) {
    routes[id]?.continuation.take()?.resume(throwing: CancellationError())
  }

  // MARK: Transactions

  /// Submit a `transaction` task. Its `callback` effect and its completion
  /// are posted to `run`, which the caller drives (design §4.10, rule 3).
  func startTransaction(_ run: TransactionRun) throws {
    guard !detached else { throw AxtonError.closed }
    lastRequest += 1
    let id = String(lastRequest)
    let message = try JSONValue.object(
      Envelope.task(id, ["kind": .string("transaction")])
    ).encoded()
    let route = Route(
      continuation: nil,
      onSettle: { [weak self] result in
        // Runs inside dispatch, on this bridge, after the result was sent.
        if let transactionId = run.transactionId {
          _ = self?.assumeIsolated { $0.answeredTransactions.remove(transactionId) }
        }
        run.post(.completed(result))
      }, run: run)
    routes[id] = route
    if let refusal = carrier.submit(runtime, message) {
      routes.removeValue(forKey: id)
      throw AxtonError(runtimeMessage: refusal, details: nil)
    }
  }

  /// Take a dispatched `callback` effect for running its body: `false` when
  /// the runtime cancelled it or ended first, and then the body never starts.
  func claimCallback(_ effectId: String) -> Bool {
    !detached && callbacks.remove(effectId) != nil
  }

  /// The body of `effectId` ended: `ok` commits, otherwise the runtime rolls
  /// back and fails the `transaction` task with `error`.
  func callbackResult(_ effectId: String, transactionId: String, ok: Bool, error: String?) {
    answeredTransactions.insert(transactionId)
    submitQuietly(
      Envelope.callbackResult(effectId, transactionId: .string(transactionId), ok: ok, error: error))
  }

  // MARK: Observers

  /// Register an observer: submit `command` (a `watch`, `watchSql` or
  /// `unsentWatch`) and install `observation` while its completion is
  /// dispatched, before the first snapshot of the same batch (rule 2). Nobody
  /// awaits the task: the observation's sink learns how it went.
  func observe<O: ObserverRoute>(_ command: Record, _ observation: O) {
    send(command) { [weak self] result in
      // `onSettle` runs inside dispatch, so this is the bridge's own executor.
      guard case .success(let value) = result else {
        if case .failure(let error) = result { observation.fail(error) }
        return
      }
      guard let id = value["observerId"]?.stringValue else {
        observation.fail(mismatch(value, "{observerId}"))
        return
      }
      // A success is only dispatched while the bridge is alive.
      self?.assumeIsolated { bridge in bridge.install(id, observation) }
    }
  }

  private func install(_ id: String, _ observation: some ObserverRoute) {
    if observation.registered(id) {
      observers[id] = observation
    } else {
      // Its iterator went away while the runtime registered it.
      send(["kind": .string("unwatch"), "observerId": .string(id)])
    }
  }

  /// Stop delivering `observerId` and tell the runtime; a closed runtime
  /// already stopped it. A `watchStatus` iterator only leaves the fan-out:
  /// the runtime keeps the registration, which it cannot unwatch.
  func unwatch(_ observerId: String) {
    if status.sinks.removeValue(forKey: observerId) != nil { return }
    guard observers.removeValue(forKey: observerId) != nil else { return }
    send(["kind": .string("unwatch"), "observerId": .string(observerId)])
  }

  /// One `observerChanged`, applied synchronously: a terminal snapshot ends
  /// its observer; a patch that does not apply asks once for a full one.
  private func observerChanged(_ id: String, _ snapshot: Record) {
    if id == status.observerId {
      statusChanged(snapshot)
      return
    }
    guard var observer = observers.removeValue(forKey: id) else { return }
    if snapshot["closed"] == .bool(true) {
      observer.end()
      return
    }
    switch observer.receive(snapshot, report: { reports.yield($0) }) {
    case .kept:
      observers[id] = observer
    case .resnapshot:
      observers[id] = observer
      send(["kind": .string("watchSnapshot"), "observerId": .string(id)]) { [weak self] result in
        guard case .failure(let error) = result, let self else { return }
        self.assumeIsolated { bridge in bridge.failObserver(id, error) }
      }
    case .failed:
      send(["kind": .string("unwatch"), "observerId": .string(id)])
    }
  }

  private func failObserver(_ id: String, _ error: any Error) {
    guard let observer = observers.removeValue(forKey: id) else { return }
    observer.fail(error)
    send(["kind": .string("unwatch"), "observerId": .string(id)])
  }

  /// Forward a report to `onReport`, in order, outside the dispatch loop.
  func report(_ report: ClientReport) {
    reports.yield(report)
  }

  /// Answer one effect, unless it was cancelled or already answered.
  func finish(_ effectId: String, _ outcome: EffectOutcome) {
    guard effects.removeValue(forKey: effectId) != nil else { return }
    submitQuietly(Envelope.effectResult(effectId, outcome: outcome.wire))
  }

  /// One result of a socket effect; its last one ends the effect. Nothing is
  /// sent once the runtime cancelled it.
  func socketEvent(_ effectId: String, _ item: LiveSocket.Item) {
    if case .end(let outcome) = item { return finish(effectId, outcome) }
    guard effects[effectId] != nil else { return }
    submitQuietly(Envelope.effectResult(effectId, outcome: item.wire.wire))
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
    _ = carrier.submit(runtime, Envelope.close)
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
      call.end()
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
    handlers["socket"] = .socket(transport, socketLimits)
    if transport.credentials.refreshes { handlers["refreshAuth"] = .refreshAuth(transport.credentials) }
    currentConnection.withLock { $0 = handle }
  }

  /// Remove `handle`'s handlers, if they are still installed, and abort the
  /// effects they hold.
  func uninstall(_ handle: Connection) {
    guard let current = connection, current.handle === handle else { return }
    connection = nil
    handlers["http"] = nil
    handlers["socket"] = nil
    handlers["refreshAuth"] = nil
    current.transport.session.invalidate()
    currentConnection.withLock { if $0 === handle { $0 = nil } }
  }

  // MARK: Stream status

  /// The status registration of the bound Stream: one runtime observer,
  /// shared by every `watchStatus` iterator.
  struct StatusRegistration {
    var observerId: String?
    var subscribing = false
    var last: StreamStatus?
    var sinks: [String: WatchSink<StreamStatus>] = [:]
    var lastSink = 0
  }

  /// Add a `watchStatus` iterator: it gets the current status, if known,
  /// then each different one. Subscribes when no registration lives.
  func attachStatus(_ sink: WatchSink<StreamStatus>) {
    guard !detached else { return sink.end() }
    status.lastSink += 1
    let key = "status:\(status.lastSink)"
    guard sink.registered(key) else { return }
    status.sinks[key] = sink
    if let last = status.last { sink.yield(last) }
    subscribeStatus()
  }

  /// Send `streamSubscribe` unless a registration lives or is being made,
  /// or nobody watches.
  private func subscribeStatus() {
    guard status.observerId == nil, !status.subscribing, !status.sinks.isEmpty else { return }
    status.subscribing = true
    send(["kind": .string("streamSubscribe"), "stream": .string(stream)]) { [weak self] result in
      // Inside dispatch, or synchronously in `send`: this bridge's executor.
      self?.assumeIsolated { $0.statusSubscribed(result) }
    }
  }

  private func statusSubscribed(_ result: Result<JSONValue, any Error>) {
    status.subscribing = false
    switch result {
    case .success(let value): adoptStatus(value)
    case .failure(let error):
      let sinks = status.sinks
      status.sinks.removeAll()
      for sink in sinks.values { sink.fail(error) }
    }
  }

  /// A `streamSubscribe` answer: its observer publishes the status from the
  /// next event on. Runs while the answer is dispatched (rule 2).
  func adoptStatus(_ value: JSONValue) {
    if let id = value["observerId"]?.stringValue { status.observerId = id }
  }

  /// `resetStore` closed every registration: forget it, and subscribe again
  /// for the iterators still watching (rule 9).
  func storeReset() {
    status.observerId = nil
    subscribeStatus()
  }

  private func statusChanged(_ snapshot: Record) {
    if snapshot["closed"] == .bool(true) {
      // Removed or rebuilt away; iterators do not see the terminal snapshot.
      status.observerId = nil
      return
    }
    guard let next = try? StreamStatus(snapshot: snapshot) else {
      reports.yield(.failure(message: "undecodable stream status: \(JSONValue.object(snapshot))"))
      return
    }
    guard next != status.last else { return }
    status.last = next
    for sink in status.sinks.values { sink.yield(next) }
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
        callbacks.remove(id)
      }
    case "callCompleted":
      if let id = event["callId"]?.stringValue, let outcome = event["outcome"] {
        calls.removeValue(forKey: id)?.core?.complete(outcome)
      }
    case "transactionCallState":
      // Settles the provisional state whether or not anyone awaits the Call
      // (rule 4); a rolled-back Call never completes, so it leaves the registry.
      if let id = event["callId"]?.stringValue, let state = event["state"]?.stringValue {
        let rolledBack = state == "rolledBack"
        calls[id]?.core?.transition(rolledBack: rolledBack)
        if rolledBack { calls.removeValue(forKey: id) }
      }
    case "observerChanged":
      if let id = event["observerId"]?.stringValue, let snapshot = event["snapshot"]?.objectValue {
        observerChanged(id, snapshot)
      }
    case "report":
      if let diagnostic = event["diagnostic"]?.objectValue { report(diagnostic) }
    case "runtimeClosed": terminate()
    default:
      // `trace` is not requested.
      break
    }
  }

  /// Remove the route, then settle it exactly once.
  private func complete(_ event: Record) {
    guard let id = event["requestId"]?.stringValue, let route = routes.removeValue(forKey: id)
    else { return }
    log?.completed.append(id)
    guard event["ok"] == .bool(true) else {
      route.settle(
        .failure(
          AxtonError(
            runtimeMessage: event["error"]?.stringValue ?? "task failed",
            details: event["details"]?.objectValue)))
      return
    }
    let value = event["value"] ?? .null
    do {
      let attachment = try route.onValue?(self, value)
      route.settle(.success(Answer(value: value, attachment: attachment)))
    } catch {
      route.settle(.failure(error))
    }
  }

  private func effect(_ event: Record) {
    guard let id = event["effectId"]?.stringValue, let operation = event["operation"]?.objectValue
    else { return }
    let kind = operation["kind"]?.stringValue ?? ""
    if kind == "callback" {
      // The body runs in the task that called `transaction`, after this
      // batch; a later event may still cancel it before it starts.
      if let request = operation["requestId"]?.stringValue, let run = routes[request]?.run,
        let transactionId = operation["transactionId"]?.stringValue
      {
        callbacks.insert(id)
        run.post(.callback(effectId: id, transactionId: transactionId))
        return
      }
      submitQuietly(
        Envelope.callbackResult(
          id, transactionId: operation["transactionId"] ?? .string(""), ok: false,
          error: "no transaction callback"))
      return
    }
    guard let handler = handlers[kind] else {
      // Rule 5.
      submitQuietly(
        Envelope.effectResult(id, outcome: EffectOutcome.failure("unsupported effect").wire))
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
    case .socket(let transport, let limits):
      let socket = LiveSocket(subscribe: operation["subscribe"]?.stringValue ?? "", limits: limits)
      let bridge = WeakReference(self)
      effects[id] = Task.detached {
        await socket.run(transport) { item in await bridge.value?.socketEvent(id, item) }
      }
    case .refreshAuth(let credentials):
      effects[id] = Task.detached { [weak self] in
        let outcome = await credentials.refresh()
        if Task.isCancelled { return }
        await self?.finish(id, outcome)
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
    if let current = connection {
      current.handle.markStopped()
      uninstall(current.handle)
    }
    handlers.removeAll()
    callbacks.removeAll()
    let pending = routes
    routes.removeAll()
    for route in pending.values { route.settle(.failure(AxtonError.closed)) }
    for call in calls.values { call.core?.end() }
    calls.removeAll()
    // Every observer's terminal snapshot came before `runtimeClosed`; one
    // still here ends now. Nothing is delivered after this.
    let ended = observers
    observers.removeAll()
    for observer in ended.values { observer.end() }
    let sinks = status.sinks
    status = StatusRegistration()
    for sink in sinks.values { sink.end() }
    reports.finish()
    box.takeUnretainedValue().continuation.finish()
    let waiters = closeWaiters
    closeWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
  }

  // MARK: Test seams

  func startLog() { log = ([], []) }
  var runningEffects: Int { effects.count }
  var statusIterators: Int { status.sinks.count }
  var registeredCalls: Int { calls.count }
  var registeredObservers: Int { observers.count }
  var pendingRoutes: Int { routes.count }
  func takeLog() -> (submitted: [String], completed: [String]) {
    defer { log = nil }
    return log ?? ([], [])
  }
}
