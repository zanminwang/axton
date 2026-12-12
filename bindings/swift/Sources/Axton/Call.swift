import Synchronization

public enum CallStatus: Sendable, Hashable {
  case pending, succeeded, failed
}

/// A queued Mutation. The Mutation is durable and is sent whether or not
/// anything keeps or awaits this handle.
public final class Call<Output: Sendable>: Sendable {
  /// Stable across retries and reopen.
  public let id: String
  let core: CallCore
  private let bridge: WeakReference<Bridge>

  init(_ core: CallCore, bridge: Bridge) {
    id = core.id
    self.core = core
    self.bridge = WeakReference(bridge)
  }

  public var status: CallStatus { core.status }

  /// The backend's result once the outcome and its local settlement committed.
  ///
  /// Throws `CallError` when the backend refused the Mutation, when it was
  /// dropped, when its transaction has not committed (`transaction_uncommitted`)
  /// or rolled back (`transaction_rolled_back`), or when the client closed
  /// (`client.closed`). Inside a transaction body of its own client, waiting
  /// for a committed, unsettled Call throws `AxtonError.transactionActive`. Throws `CancellationError` when the waiting task is
  /// cancelled; that stops the wait, not the Mutation.
  public var value: Output {
    get async throws {
      // The decode closure produced an `Output`; nothing else is stored.
      try await core.wait(bridge: bridge.value) as! Output
    }
  }
}

/// The untyped state of one Call, shared by its handle and the bridge's
/// registry. The registry holds it weakly: a Call nobody holds is still sent,
/// and its outcome reaches nobody. Releasing the last handle removes the
/// registry entry.
final class CallCore: Sendable {
  let id: String
  private let decode: @Sendable (JSONValue) throws -> any Sendable
  private let state: Mutex<State>
  private let registry: WeakReference<Bridge>

  /// Where the Call stands against the local transaction that submitted it.
  /// A Call from `Client.submitMutation` is committed when its handle exists;
  /// one from a transaction is provisional until the runtime announces the
  /// commit or the rollback that decides it (`transactionCallState`).
  enum Lifecycle {
    case provisional, committed, rolledBack
  }

  private struct State {
    var lifecycle: Lifecycle
    var outcome: Result<any Sendable, any Error>?
    var status = CallStatus.pending
    var waiters: [Int: CheckedContinuation<any Sendable, any Error>] = [:]
    var nextWaiter = 0
    var asked = false
  }

  init(
    id: String, registry: Bridge?, provisional: Bool = false,
    decode: @escaping @Sendable (JSONValue) throws -> any Sendable
  ) {
    self.id = id
    self.decode = decode
    self.registry = WeakReference(registry)
    state = Mutex(State(lifecycle: provisional ? .provisional : .committed))
  }

  deinit {
    guard registry.value != nil else { return }
    let id = id
    Task { [registry] in await registry.value?.unregister(id) }
  }

  var status: CallStatus { state.withLock { $0.status } }
  var lifecycle: Lifecycle { state.withLock { $0.lifecycle } }

  /// `transactionCallState`: the commit made a provisional Call durable, or
  /// a rollback discarded it, and then it never becomes sendable.
  func transition(rolledBack: Bool) {
    state.withLock { state in
      guard state.lifecycle == .provisional else { return }
      if rolledBack {
        state.lifecycle = .rolledBack
        state.status = .failed
      } else {
        state.lifecycle = .committed
      }
    }
  }

  /// `callCompleted` (or a `callCompletion` answer): `{"status":"succeeded",
  /// "result"}` or `{"status":"failed","code","execution"}`. A result that
  /// does not decode fails with `action.observation_failed`, as in Dart.
  func complete(_ outcome: JSONValue) {
    let settled: Result<any Sendable, any Error>
    let status: CallStatus
    if outcome["status"]?.stringValue == "succeeded" {
      do {
        settled = .success(try decode(outcome["result"] ?? .null))
        status = .succeeded
      } catch {
        settled = .failure(CallError("action.observation_failed", cause: error))
        status = .failed
      }
    } else {
      settled = .failure(
        CallError(
          outcome["code"]?.stringValue ?? "action.failed",
          execution: outcome["execution"]?.stringValue == "unknown" ? .unknown : .rejected))
      status = .failed
    }
    settle(settled, status: status)
  }

  /// The runtime ended. A committed Call's waits end with `client.closed`;
  /// its Mutation is still queued in the Store, so the status stays what it
  /// was. A provisional one can no longer commit: it is rolled back.
  func end() {
    let provisional = state.withLock { $0.lifecycle == .provisional }
    if provisional {
      transition(rolledBack: true)
    } else {
      settle(.failure(CallError("client.closed")), status: nil)
    }
  }

  private func settle(_ outcome: Result<any Sendable, any Error>, status: CallStatus?) {
    let waiters = state.withLock { state -> [CheckedContinuation<any Sendable, any Error>] in
      guard state.outcome == nil else { return [] }
      // An outcome only exists for a Call whose transaction committed.
      if state.lifecycle == .provisional { state.lifecycle = .committed }
      state.outcome = outcome
      if let status { state.status = status }
      defer { state.waiters.removeAll() }
      return Array(state.waiters.values)
    }
    for waiter in waiters { waiter.resume(with: outcome) }
  }

  /// Wait for the outcome. The first wait also asks the runtime once
  /// (`callCompletion`), because the completion event may have passed with
  /// nobody to receive it (design §4.6).
  func wait(bridge: Bridge?) async throws -> any Sendable {
    let (lifecycle, settled) = state.withLock { ($0.lifecycle, $0.outcome) }
    switch lifecycle {
    case .rolledBack: throw CallError("transaction_rolled_back", execution: .rejected)
    case .provisional: throw CallError("transaction_uncommitted")
    case .committed: break
    }
    if let settled { return try settled.get() }
    guard let bridge else { throw CallError("client.closed") }
    // Sync cannot progress behind the transaction whose body waits here.
    if bridge.insideOpenTransaction {
      throw AxtonError(.transactionActive, message: AxtonError.Code.transactionActive.rawValue)
    }
    let ask = state.withLock { state in
      defer { state.asked = true }
      return !state.asked
    }
    if ask {
      let id = id
      Task { [weak self] in
        guard
          let answer = try? await bridge.task(
            ["kind": .string("callCompletion"), "callId": .string(id)], cancellable: false),
          let outcome = answer.value["outcome"]
        else { return }
        self?.complete(outcome)
      }
    }
    let token = state.withLock { state in
      defer { state.nextWaiter += 1 }
      return state.nextWaiter
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let outcome = state.withLock { state -> Result<any Sendable, any Error>? in
          if let outcome = state.outcome { return outcome }
          if Task.isCancelled { return .failure(CancellationError()) }
          state.waiters[token] = continuation
          return nil
        }
        if let outcome { continuation.resume(with: outcome) }
      }
    } onCancel: {
      let waiter = state.withLock { $0.waiters.removeValue(forKey: token) }
      waiter?.resume(throwing: CancellationError())
    }
  }
}
