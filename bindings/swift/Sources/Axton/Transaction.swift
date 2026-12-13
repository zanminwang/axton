import Synchronization

/// What the current task is inside of, bound while a transaction body or a
/// savepoint body runs (design §3.10). Child tasks and `Task { }` inherit it;
/// `Task.detached` does not.
struct TransactionContext: Sendable {
  /// One open savepoint of a transaction, as a task sees it.
  struct Frame: Sendable {
    let id: UInt64
    let scope: String
  }

  @TaskLocal static var current = TransactionContext()

  /// The tokens of every transaction whose body this task runs in. A client
  /// refuses a call only when its own open token is here.
  var owned: Set<UInt64> = []
  /// The innermost body: a `Transaction` used from another one's body is a
  /// foreign transaction scope.
  var owner: UInt64?
  /// The innermost savepoint per transaction token.
  var frames: [UInt64: Frame] = [:]
}

/// Process-wide unique tokens for transactions and savepoint frames, so a
/// stale task-local can never match a later transaction.
private let tokens = Atomic<UInt64>(0)

private func nextToken() -> UInt64 {
  tokens.wrappingAdd(1, ordering: .relaxed).newValue
}

/// One `transaction` task as its caller drives it: the runtime's `callback`
/// effect and the task's completion, posted from dispatch and taken in order
/// by the caller. Its wait is not cancellable: a transaction always reports
/// its real outcome (design §3.7).
final class TransactionRun: Sendable {
  enum Event: Sendable {
    case callback(effectId: String, transactionId: String)
    case completed(Result<JSONValue, any Error>)
  }

  private struct State {
    var events: [Event] = []
    var waiter: CheckedContinuation<Event, Never>?
  }

  private let state = Mutex(State())
  private let callbackTransaction = Mutex<String?>(nil)

  /// The runtime's id of this transaction, once its `callback` was posted.
  var transactionId: String? { callbackTransaction.withLock { $0 } }

  func post(_ event: Event) {
    if case .callback(_, let transactionId) = event {
      callbackTransaction.withLock { $0 = transactionId }
    }
    let waiter = state.withLock { state -> CheckedContinuation<Event, Never>? in
      guard let waiter = state.waiter.take() else {
        state.events.append(event)
        return nil
      }
      return waiter
    }
    waiter?.resume(returning: event)
  }

  func next() async -> Event {
    await withCheckedContinuation { continuation in
      let ready = state.withLock { state -> Event? in
        guard !state.events.isEmpty else {
          state.waiter = continuation
          return nil
        }
        return state.events.removeFirst()
      }
      if let ready { continuation.resume(returning: ready) }
    }
  }
}

extension Client {
  /// Run `body` in one local transaction. Returns its result after the commit
  /// is confirmed; an error thrown by `body`, or a failed operation in it,
  /// rolls the transaction back and is rethrown.
  ///
  /// `body` runs in the calling task, so it inherits its task-locals and its
  /// cancellation. If the caller is cancelled and `body` then throws, the
  /// transaction rolls back and the error is rethrown; if `body` returns, the
  /// commit proceeds. Inside `body`, calls on this client throw
  /// `.transactionActive`: use `tx`. A `Task.detached` started in `body` does
  /// not inherit that rule and would wait for the commit.
  public func transaction<T: Sendable>(
    _ body: @escaping @Sendable (Transaction) async throws -> T
  ) async throws -> T {
    try admit()
    try Task.checkCancellation()
    let run = TransactionRun()
    try await bridge.startTransaction(run)
    var outcome: Result<T, any Error>?
    while true {
      switch await run.next() {
      case .callback(let effectId, let transactionId):
        guard outcome == nil, await bridge.claimCallback(effectId) else { continue }
        let result = await runBody(body, transactionId: transactionId)
        outcome = result
        switch result {
        case .success:
          await bridge.callbackResult(effectId, transactionId: transactionId, ok: true, error: nil)
        case .failure(let error):
          await bridge.callbackResult(
            effectId, transactionId: transactionId, ok: false, error: String(describing: error))
        }
      case .completed(let completion):
        // The body's own error, not the runtime's rendering of it.
        if case .failure(let thrown)? = outcome { throw thrown }
        _ = try completion.get()
        guard case .success(let value)? = outcome else {
          throw AxtonError(.unclassified, message: "transaction completed without running its body")
        }
        return value
      }
    }
  }

  /// Run the body with this client's transaction bound, then close the
  /// handle: its commands must all have settled before the result is sent.
  private func runBody<T: Sendable>(
    _ body: @Sendable (Transaction) async throws -> T, transactionId: String
  ) async -> Result<T, any Error> {
    let tx = Transaction(bridge: bridge, id: transactionId, token: nextToken())
    bridge.openTransaction.withLock { $0 = tx.token }
    defer { bridge.openTransaction.withLock { if $0 == tx.token { $0 = nil } } }
    var context = TransactionContext.current
    context.owned.insert(tx.token)
    context.owner = tx.token
    do {
      let value = try await TransactionContext.$current.withValue(context) { try await body(tx) }
      try await tx.finish()
      return .success(value)
    } catch {
      try? await tx.finish()
      return .failure(error)
    }
  }

  /// Refuse a call inside this client's own transaction body: it would wait
  /// behind the transaction that waits for the body.
  func admit() throws {
    if bridge.insideOpenTransaction {
      throw AxtonError(.transactionActive, message: AxtonError.Code.transactionActive.rawValue)
    }
  }
}

/// The handle a `Client.transaction` body receives. Valid until the body
/// returns; later use throws `AxtonError` with code `.transactionClosed`.
///
/// Commands carry the runtime's transaction id and the savepoint scope of the
/// task they are issued from; Rust runs them in order and decides commit or
/// rollback. What stays here is what only Swift sees: which task issued a
/// command, and whether the body awaited what it started.
public final class Transaction: Sendable {
  let bridge: Bridge
  let id: String
  let token: UInt64
  private let state = Mutex(State())

  private struct State {
    var open = true
    /// Commands the runtime has not answered yet.
    var pending = 0
    /// Commands whose caller has not returned yet.
    var unanswered = 0
    var openSavepoints = 0
    /// Failed commands, in order; a savepoint compares their count.
    var failures: [any Error] = []
    /// Misuse the runtime cannot see; it always fails the transaction.
    var structural: (any Error)?
    /// The innermost open savepoint frame.
    var active: UInt64?
    var idle: [CheckedContinuation<Void, Never>] = []
  }

  init(bridge: Bridge, id: String, token: UInt64) {
    self.bridge = bridge
    self.id = id
    self.token = token
  }

  public var rejections: TransactionRejections { TransactionRejections(transaction: self) }
  public var failures: TransactionFailures { TransactionFailures(transaction: self) }

  // MARK: Commands

  private static func misuse(_ message: String) -> AxtonError {
    AxtonError(.unclassified, message: message)
  }

  private static var closed: AxtonError {
    AxtonError(.transactionClosed, message: AxtonError.Code.transactionClosed.rawValue)
  }

  /// Why a command from the current task is refused before it is sent;
  /// otherwise the scope it runs in. Structural misuse also fails the
  /// transaction at its end.
  private func scope(of context: TransactionContext, opening savepoint: UInt64? = nil) throws
    -> String?
  {
    try state.withLock { state throws(AxtonError) -> String? in
      if let owner = context.owner, owner != token {
        let error = Self.misuse("foreign transaction scope")
        if state.structural == nil { state.structural = error }
        throw error
      }
      guard state.open else { throw Self.closed }
      let frame = context.frames[token]
      if let active = state.active, frame?.id != active {
        let error = Self.misuse(savepoint == nil ? "overlapping savepoint work" : "overlapping savepoints")
        state.structural = error
        throw error
      }
      if let savepoint {
        state.active = savepoint
        state.openSavepoints += 1
      } else {
        state.unanswered += 1
      }
      state.pending += 1
      return frame?.scope
    }
  }

  /// Send one command of the body. Reads are `cancellable`: a cancelled
  /// caller stops waiting, and the command still counts until Rust answers.
  func send(_ command: Record, cancellable: Bool, onValue: OnValue? = nil) async throws -> Answer {
    let scope = try scope(of: TransactionContext.current)
    defer { state.withLock { $0.unanswered -= 1 } }
    return try await bridge.transactionCommand(
      id, scope: scope, command, cancellable: cancellable, onValue: onValue,
      onSettle: { [weak self] in self?.settled($0) })
  }

  /// A savepoint's `release` or `rollbackSavepoint`, sent in `scope` without
  /// the refusal checks and even from a cancelled task. Refused once the
  /// handle closed: checked and counted under one lock, so either `finish()`
  /// waits for it or it is never sent. The bridge also refuses any command
  /// after the transaction's result, so nothing reaches Rust after it.
  private func queue(_ command: Record, scope: String?) async throws -> Answer {
    try state.withLock { state throws(AxtonError) in
      guard state.open else { throw Self.closed }
      state.pending += 1
    }
    return try await bridge.transactionCommand(
      id, scope: scope, command, cancellable: false, checksCancellation: false,
      onSettle: { [weak self] in self?.settled($0) })
  }

  private func settled(_ result: Result<JSONValue, any Error>) {
    let idle = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      state.pending -= 1
      if case .failure(let error) = result { state.failures.append(error) }
      guard state.pending == 0 else { return [] }
      defer { state.idle.removeAll() }
      return state.idle
    }
    for waiter in idle { waiter.resume() }
  }

  /// Wait until the runtime answered every command sent so far.
  private func settledAll() async {
    await withCheckedContinuation { continuation in
      let ready = state.withLock { state -> Bool in
        guard state.pending > 0 else { return true }
        state.idle.append(continuation)
        return false
      }
      if ready { continuation.resume() }
    }
  }

  /// The body returned or threw: close the handle and wait for its commands.
  /// A command the body did not await fails the transaction, even if the
  /// runtime already ran it: only Swift knows it was not awaited.
  func finish() async throws {
    let outstanding = state.withLock { state -> Bool in
      state.open = false
      return state.unanswered > 0 || state.openSavepoints > 0
    }
    await settledAll()
    if let structural = state.withLock({ $0.structural }) { throw structural }
    if outstanding { throw Self.misuse("unawaited transaction operation") }
  }

  // MARK: Savepoints

  /// Run `body` in a nested scope. An error thrown by `body`, or a failed
  /// operation in it, rolls back only this scope and is rethrown.
  public func savepoint<T: Sendable>(
    _ body: @Sendable () async throws -> T
  ) async throws -> T {
    let context = TransactionContext.current
    let parent = context.frames[token]
    let frame = nextToken()
    let parentScope = try scope(of: context, opening: frame)
    let mark = state.withLock { $0.failures.count }
    defer {
      state.withLock { state in
        if state.active == frame { state.active = parent?.id }
        state.openSavepoints -= 1
      }
    }
    // `scope(of:opening:)` counted the savepoint command as pending.
    let opened = try await bridge.transactionCommand(
      id, scope: parentScope, ["kind": .string("savepoint")], cancellable: false,
      onSettle: { [weak self] in self?.settled($0) })
    guard let scope = opened.value["scope"]?.stringValue else {
      throw mismatch(opened.value, "{scope}")
    }
    var inner = context
    inner.frames[token] = TransactionContext.Frame(id: frame, scope: scope)
    do {
      guard state.withLock({ $0.open }) else { throw Self.closed }
      let result = try await TransactionContext.$current.withValue(inner) { try await body() }
      await settledAll()
      try state.withLock { state throws(any Error) in
        guard state.open else { throw Self.closed }
        if state.active != frame {
          let error = Self.misuse("unawaited nested savepoint")
          state.structural = error
          throw error
        }
        // A command that failed in this scope rolls it back even when the
        // body caught it.
        if state.failures.count > mark { throw state.failures[mark] }
        if let structural = state.structural { throw structural }
      }
      _ = try await queue(["kind": .string("release"), "scope": .string(scope)], scope: scope)
      return result
    } catch {
      await settledAll()
      let rollBack = try state.withLock { state throws(any Error) -> Bool in
        guard state.open, state.structural == nil else { return false }
        if state.active != frame {
          let error = Self.misuse("unawaited nested savepoint")
          state.structural = error
          throw error
        }
        return true
      }
      if rollBack {
        // A handle that closed meanwhile rolls back with the transaction.
        do {
          _ = try await queue(["kind": .string("rollbackSavepoint"), "scope": .string(scope)], scope: scope)
        } catch let closed as AxtonError where closed.code == .transactionClosed {
          throw error
        }
        state.withLock { state in
          if state.failures.count > mark { state.failures.removeSubrange(mark...) }
        }
      }
      throw error
    }
  }

  // MARK: Reads and writes

  /// One read-only `SELECT` that sees this transaction's writes.
  public func readSQL(_ sql: String, parameters: [JSONValue] = []) async throws -> [Record] {
    try records(
      await read(["kind": .string("sql"), "sql": .string(sql), "parameters": .array(parameters)]))
  }

  func read(_ command: Record) async throws -> JSONValue {
    try await send(command, cancellable: true).value
  }

  func write(_ command: Record) async throws {
    _ = try await send(command, cancellable: false)
  }

  private func records(_ value: JSONValue) throws -> [Record] {
    guard case .array(let rows) = value else { throw mismatch(value, "an array of records") }
    return try rows.map { row in
      guard case .object(let record) = row else { throw mismatch(row, "a record") }
      return record
    }
  }

  /// Test seam: commands the runtime has not answered.
  var pendingCommands: Int { state.withLock { $0.pending } }
}

extension Transaction: ModelReading {
  public func read(_ model: String, identity: Record) async throws -> Record? {
    let value = try await read([
      "kind": .string("read"), "key": .object(["model": .string(model), "identity": .object(identity)]),
    ])
    return try Record?(jsonValue: value)
  }

  public func query(_ model: String, _ query: Record) async throws -> [Record] {
    try records(
      await read(["kind": .string("querySpec"), "model": .string(model), "query": .object(query)]))
  }

  public func related(_ model: String, identity: Record, relation: String) async throws -> Record? {
    let value = try await read([
      "kind": .string("related"), "key": .object(["model": .string(model), "identity": .object(identity)]),
      "relation": .string(relation),
    ])
    return try Record?(jsonValue: value)
  }

  public func referencing(
    _ model: String, identity: Record, source: String, relation: String
  ) async throws -> [Record] {
    try records(
      await read([
        "kind": .string("referencing"), "key": .object(["model": .string(model), "identity": .object(identity)]),
        "source": .string(source), "relation": .string(relation),
      ]))
  }
}

extension Transaction: MutationSubmitting {
  /// Runs the Mutation's optimism in this transaction. The returned `Call`
  /// is provisional until the transaction commits.
  public func submitMutation<Output: Sendable>(
    _ name: String,
    version: Int,
    arguments: Record,
    decode: @escaping @Sendable (JSONValue) throws -> Output
  ) async throws -> Call<Output> {
    let answer = try await send(
      [
        "kind": .string("submitMutation"), "name": .string(name), "version": .int(version),
        "args": .object(arguments),
      ],
      cancellable: false,
      onValue: { bridge, value in
        // Registered while the answer is dispatched: the rollback that
        // discards it may follow in the same batch.
        guard let callId = value["callId"]?.stringValue else {
          throw mismatch(value, "{callId, ordinal}")
        }
        let core = CallCore(id: callId, registry: bridge, provisional: true) { try decode($0) }
        bridge.register(core)
        return core
      })
    guard let core = answer.attachment as? CallCore else {
      throw AxtonError(.invalidRecord, message: "submitMutation answered no call")
    }
    return Call(core, bridge: bridge)
  }
}

/// Resolutions that commit or roll back with the transaction.
public struct TransactionRejections: Sendable {
  let transaction: Transaction

  public func dismiss(_ id: Int) async throws {
    try await transaction.write(["kind": .string("dismiss"), "ordinal": .int(id)])
  }
}

public struct TransactionFailures: Sendable {
  let transaction: Transaction

  public func retry(_ taskKeys: [String]) async throws {
    try await transaction.write([
      "kind": .string("retryTasks"), "keys": .array(taskKeys.map(JSONValue.string)),
    ])
  }

  public func drop(_ ordinal: Int) async throws {
    try await transaction.write(["kind": .string("discard"), "ordinal": .int(ordinal)])
  }
}
