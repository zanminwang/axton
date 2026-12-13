import Foundation
import Synchronization

/// The compiled schema, embedded in generated code as JSON text.
public struct Schema: Sendable {
  let json: String
  public init(json: String) {
    self.json = json
  }
}

/// Marks the runtime interface generated code was written against. A runtime
/// that breaks the interface removes `V1`, so stale generated code stops compiling.
public enum GeneratedContract {
  public enum V1 {}
}

/// Host work for one prerequisite task, such as an upload, with the task's
/// schema-declared arguments. The task is cancelled when the client closes or
/// the runtime no longer wants the run. Throw `PrerequisiteRetry` for a
/// transient failure; any other error fails the task with its description.
public typealias PrerequisiteHandler = @Sendable (_ arguments: Record) async throws -> Void

/// One open Store. Every method is safe to call from any task or actor.
public final class Client: Sendable {
  let bridge: Bridge

  /// This Store's durable client identity.
  public let clientId: String

  private init(bridge: Bridge, clientId: String) {
    self.bridge = bridge
    self.clientId = clientId
  }

  /// Set the directory for Store ownership locks before opening any Store.
  /// Needed only for an app group container; the default is
  /// `Library/Application Support/AXTON` in the app's sandbox.
  public static func configureApplicationData(at directory: URL) throws {
    if let error = MobileCarrier.configureApplicationData(directory.path(percentEncoded: false)) {
      throw AxtonError(runtimeMessage: error, details: nil)
    }
  }

  /// Open the Store at `file`, creating it if absent. Works offline. With a
  /// `connection`, connects before returning; if that fails the client is closed.
  /// `stream` is compared exactly, by the server and by the application's
  /// own authorization, so a UUID in it must be in the lowercase form every
  /// other runtime writes: `"User:\(id.uuidString.lowercased())"`, not
  /// `"User:\(id)"`. A Stream that spells a UUID in uppercase is refused
  /// with `.invalidArgument` before anything is opened (a longer token that
  /// merely contains such a run is not a UUID).
  /// `onReport` receives background failures: once per report, in order, off
  /// the main actor, for the client's whole life.
  public static func open(
    at file: URL,
    schema: Schema,
    stream: String,
    connection: ConnectionConfiguration? = nil,
    prerequisites: [String: PrerequisiteHandler] = [:],
    onReport: (@Sendable (ClientReport) -> Void)? = nil
  ) async throws -> Client {
    try await open(
      carrier: MobileCarrier(), at: file, schema: schema, stream: stream, connection: connection,
      prerequisites: prerequisites, onReport: onReport)
  }

  static func open(
    carrier: any Carrier,
    at file: URL,
    schema: Schema,
    stream: String,
    connection: ConnectionConfiguration?,
    prerequisites: [String: PrerequisiteHandler],
    onReport: (@Sendable (ClientReport) -> Void)?
  ) async throws -> Client {
    try checkStream(stream)
    let parsedSchema: JSONValue
    do {
      parsedSchema = try JSONValue.parse(schema.json)
    } catch let error as AxtonError {
      throw AxtonError(.unclassified, message: "invalid schema: \(error.message)")
    }
    var request: Record = [
      "type": .string("open"), "requestId": .string("1"), "path": .string(file.path(percentEncoded: false)),
      "schema": parsedSchema, "stream": .string(stream),
    ]
    if !prerequisites.isEmpty {
      request["prerequisiteHandlers"] = .array(prerequisites.keys.sorted().map(JSONValue.string))
    }
    var handlers: [String: EffectHandler] = ["timer": .timer]
    if !prerequisites.isEmpty { handlers["prerequisite"] = .prerequisite(prerequisites) }

    // Reports are delivered by a task of their own, so `onReport` never runs
    // inside the dispatch loop and none is missed or reordered.
    let (reports, continuation) = AsyncStream<ClientReport>.makeStream()
    Task.detached {
      for await report in reports { onReport?(report) }
    }
    let bridge: Bridge
    let opened: JSONValue
    do {
      (bridge, opened) = try await Bridge.open(
        carrier: carrier, request: try JSONValue.object(request).encoded(), handlers: handlers,
        reports: continuation, stream: stream)
    } catch {
      continuation.finish()
      throw error
    }
    let client = Client(bridge: bridge, clientId: opened["clientId"]?.stringValue ?? "")
    do {
      if let connection { try await client.connect(connection) }
      // `open` is not interrupted; a cancelled caller does not get the client.
      try Task.checkCancellation()
    } catch {
      await client.close()
      throw error
    }
    return client
  }

  /// Stop the connection, end every watch and release the database. Idempotent.
  /// Never waits behind a running transaction body. Always call it: releasing
  /// the last reference is only a safety net.
  public func close() async {
    await bridge.close()
  }

  /// Replace the Store's content and delivery incarnation. Refused with
  /// pending work unless `discardPending` is true.
  public func resetStore(discardPending: Bool = false) async throws {
    _ = try await write(
      ["kind": .string("resetStore"), "discardPending": .bool(discardPending)],
      onValue: { bridge, _ in
        // The reset closed every registration; `watchStatus` subscribes again.
        bridge.storeReset()
        return nil
      })
  }

  // MARK: Connection

  /// Start syncing with `configuration`. Only one connection may be active.
  @discardableResult
  public func connect(_ configuration: ConnectionConfiguration) async throws -> Connection {
    try admit()
    for name in configuration.headers.keys where ConnectionConfiguration.isReserved(name) {
      throw AxtonError(.invalidArgument, message: "reserved header \(name)")
    }
    guard configuration.directTimeout > .zero else {
      throw AxtonError(.invalidArgument, message: "directTimeout must be positive")
    }
    let transport = HTTPTransport(configuration)
    let handle = Connection(bridge)
    do {
      _ = try await bridge.task(
        [
          "kind": .string("connect"),
          "directTimeoutMs": .int(configuration.directTimeoutMilliseconds),
          "refreshAuth": .bool(configuration.refreshCredentials != nil),
        ],
        cancellable: false,
        onValue: { bridge, _ in
          bridge.install(handle, transport)
          return nil
        })
    } catch {
      transport.session.invalidate()
      throw error
    }
    return handle
  }

  /// The active connection, if any.
  public var connection: Connection? {
    bridge.currentConnection.withLock { $0 }
  }

  /// Wait until the bound Stream's Bootstrap has completed. Returns at once,
  /// offline too, when it already has.
  ///
  /// Sends `streamSubscribe` and then `streamBootstrap` for the identity it
  /// answered, as Dart does. The runtime runs the load over the connection
  /// and answers when its run completes; offline, and while the connection
  /// retries a failure, it waits, with no timeout.
  /// Throws `AxtonError`: `.bootstrapSuperseded` when a later run replaced
  /// the one this call waited for, `.subscriptionClosed` when `resetStore`
  /// closed the registration, `.clientClosed`, or the stored failure's own
  /// code. When the server refuses the connection - on any request, a Query
  /// or Fetch included (`.admissionRefused` is reported once and the
  /// connection stops) - it throws the refusal's code: `.storeBinding` (the
  /// Store belongs to another user or Stream), `.streamForbidden`,
  /// `.protocolUnsupported` (the app must be updated), an admission body's
  /// `code`, or `.connectionRefused`. Until `connect` is called again every
  /// call throws it at once, even when the Store's Bootstrap completed
  /// earlier: its rows stay but no longer follow the server, and
  /// `watchStatus()` shows `.failed` with the same code until `connect`.
  /// Cancelling the caller stops the wait; the load continues.
  public func bootstrap() async throws {
    try admit()
    let stream = bridge.stream
    @Sendable func bootstrapCommand(_ subscription: JSONValue) -> Record {
      ["kind": .string("streamBootstrap"), "stream": .string(stream), "subscriptionId": subscription]
    }
    // Once `streamSubscribe` is submitted, `streamBootstrap` follows even if
    // the caller is cancelled meanwhile (§3.7): whichever side sees the
    // cancellation and the answer second sends it, exactly once.
    let handoff = BootstrapHandoff()
    let subscribed = try await withTaskCancellationHandler {
      try await bridge.task(
        ["kind": .string("streamSubscribe"), "stream": .string(stream)], cancellable: true,
        onValue: { bridge, value in
          bridge.adoptStatus(value)
          guard let state = value["state"]?.objectValue, let subscription = state["subscriptionId"],
            case .int = subscription
          else { throw mismatch(value, "{observerId, state: {subscriptionId}}") }
          let send = handoff.state.withLock { handoff -> Bool in
            guard handoff.abandoned else { return false }
            handoff.sent = true
            return true
          }
          // The caller stopped waiting: the load still starts.
          if send { bridge.send(bootstrapCommand(subscription)) }
          return nil
        })
    } onCancel: {
      handoff.state.withLock { $0.abandoned = true }
    }
    guard !handoff.state.withLock({ $0.sent }) else { throw CancellationError() }
    let subscription = subscribed.value["state"]?["subscriptionId"] ?? .null
    _ = try await bridge.task(bootstrapCommand(subscription), cancellable: true, checksCancellation: false)
  }

  /// The bound Stream's connection and Bootstrap status: the current status,
  /// then each different one. Every iterator shares one runtime
  /// registration. It ends when the client closes; after `resetStore` it
  /// continues with the new registration's status.
  public func watchStatus() -> Watch<StreamStatus> {
    Watch(bridge: bridge) { bridge, sink in bridge.attachStatus(sink) }
  }

  // MARK: Writes

  /// A named Query: one fresh backend request. Throws `CallError`.
  public func invokeQuery<Output: Sendable>(
    _ name: String,
    version: Int,
    arguments: Record,
    store: Bool = true,
    decode: @escaping @Sendable (JSONValue) throws -> Output
  ) async throws -> Output {
    // Inside this client's transaction body the request would wait behind it.
    guard !bridge.insideOpenTransaction else { throw Self.transactionActiveCall }
    let answer: Answer
    do {
      answer = try await bridge.task(
        [
          "kind": .string("invoke"), "name": .string(name), "version": .int(version),
          "args": .object(arguments), "store": .bool(store),
        ], cancellable: true)
    } catch let error as AxtonError {
      throw Self.directError(error)
    }
    return try Self.decodeOutcome(answer.value["outcome"] ?? .null, decode)
  }

  /// One Model through its Loader, or `nil`. Throws `CallError`.
  public func fetchModel<Output: Sendable>(
    _ model: String,
    version: Int,
    identity: Record,
    store: Bool = true,
    decode: @escaping @Sendable (Record) throws -> Output
  ) async throws -> Output? {
    var command: Record = [
      "kind": .string("fetch"), "model": .string(model), "version": .int(version),
      "identity": .object(identity),
    ]
    if !store { command["store"] = .bool(false) }
    guard !bridge.insideOpenTransaction else { throw Self.transactionActiveCall }
    let answer: Answer
    do {
      answer = try await bridge.task(command, cancellable: true)
    } catch let error as AxtonError {
      if error.code.rawValue.hasPrefix("fetch.") {
        throw CallError(
          error.code.rawValue,
          execution: error.code.rawValue == "fetch.invalid_options" ? .rejected : .unknown,
          cause: Self.transportFailure(error.details) ?? error)
      }
      throw error
    }
    return try Self.decodeOutcome(answer.value["outcome"] ?? .null) { result -> Output? in
      if case .null = result { return nil }
      guard case .object(let record) = result else { throw mismatch(result, "a record") }
      return try decode(record)
    }
  }

  /// A Query or Fetch inside this client's transaction body: refused, not run.
  private static let transactionActiveCall = CallError(
    AxtonError.Code.transactionActive.rawValue, execution: .rejected)

  /// Codes of a direct call that failed after it may have been sent.
  private static let unknownExecution: Set<String> = [
    "action.unavailable", "action.execution_unknown", "action.observation_failed",
  ]

  /// An `invoke` task failure as the caller sees it: one of the runtime's
  /// direct-call codes becomes a `CallError` whose execution is unknown, with
  /// the transport failure as its cause; anything else stays an `AxtonError`.
  private static func directError(_ error: AxtonError) -> any Error {
    // Offline, the core fails the task with the bare code as its message
    // (`action.unavailable`) and no `details`.
    let code = unknownExecution.contains(error.code.rawValue) ? error.code.rawValue : error.message
    guard unknownExecution.contains(code) else { return error }
    return CallError(code, execution: .unknown, cause: transportFailure(error.details))
  }

  /// The cause the runtime gave a direct failure in its `details`.
  private static func transportFailure(_ details: Record) -> TransportFailure? {
    guard let message = details["message"]?.stringValue else { return nil }
    return TransportFailure(message: message, status: details["status"]?.intValue)
  }

  private static func decodeOutcome<T>(
    _ outcome: JSONValue, _ decode: (JSONValue) throws -> T
  ) throws -> T {
    guard outcome["status"]?.stringValue == "succeeded" else {
      throw CallError(
        outcome["code"]?.stringValue ?? "action.failed",
        execution: outcome["execution"]?.stringValue == "unknown" ? .unknown : .rejected)
    }
    do {
      return try decode(outcome["result"] ?? .null)
    } catch {
      throw CallError("action.observation_failed", cause: error)
    }
  }

  // MARK: Escape hatches

  /// One read-only `SELECT` over Model tables.
  public func readSQL(_ sql: String, parameters: [JSONValue] = []) async throws -> [Record] {
    try records(
      await read(["kind": .string("sql"), "sql": .string(sql), "parameters": .array(parameters)]))
  }

  // MARK: Status and unsent work

  /// The client's sync state. A local snapshot, not a network probe.
  public func syncState() async throws -> ClientSyncState {
    let value = try await read(["kind": .string("status")])
    guard case .object(let raw) = value else { throw mismatch(value, "a status object") }
    return try ClientSyncState(raw: raw)
  }

  public func recordSyncState(_ model: String, identity: Record) async throws -> RecordSyncState {
    let value = try await read([
      "kind": .string("recordStatus"), "key": .object(["model": .string(model), "identity": .object(identity)]),
    ])
    guard case .object(let record) = value else { throw mismatch(value, "a record status") }
    return try RecordSyncState(record: record)
  }

  /// The unresolved prerequisite tasks.
  public func pendingTasks() async throws -> [PrerequisiteTask] {
    try records(await read(["kind": .string("tasks")])).map(PrerequisiteTask.init(record:))
  }

  /// Settle a prerequisite task by its opaque key. `.pending` runs its handler again at once.
  public func setReadiness(_ key: String, _ state: PrerequisiteTask.State) async throws {
    _ = try await write(["kind": .string("readiness"), "key": .string(key), "state": .string(state.rawValue)])
  }

  // MARK: Plumbing

  /// A local read: cancelling the caller stops the wait.
  func read(_ command: Record) async throws -> JSONValue {
    try admit()
    return try await bridge.task(command, cancellable: true).value
  }

  /// A write: once submitted the caller gets its real outcome.
  func write(_ command: Record, onValue: OnValue? = nil) async throws -> Answer {
    try admit()
    return try await bridge.task(command, cancellable: false, onValue: onValue)
  }

  func records(_ value: JSONValue) throws -> [Record] {
    guard case .array(let rows) = value else { throw mismatch(value, "an array of records") }
    return try rows.map { row in
      guard case .object(let record) = row else { throw mismatch(row, "a record") }
      return record
    }
  }
}

extension Client: ModelReading {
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

extension Client: MutationSubmitting {
  /// Commits the Mutation's optimism and its queue entry locally, then returns.
  ///
  /// Sent as the runtime's `submitAction` task, which runs `submitMutation`
  /// in a local transaction of its own: what the Dart client does through a
  /// transaction callback, in one task.
  public func submitMutation<Output: Sendable>(
    _ name: String,
    version: Int,
    arguments: Record,
    decode: @escaping @Sendable (JSONValue) throws -> Output
  ) async throws -> Call<Output> {
    let answer = try await write(
      [
        "kind": .string("submitAction"), "name": .string(name), "version": .int(version),
        "args": .object(arguments),
      ],
      onValue: { bridge, value in
        // Registered while the completion is dispatched: a `callCompleted`
        // later in the same batch finds it.
        guard let callId = value["callId"]?.stringValue else {
          throw mismatch(value, "{callId, ordinal}")
        }
        let core = CallCore(id: callId, registry: bridge) { try decode($0) }
        bridge.register(core)
        return core
      })
    guard let core = answer.attachment as? CallCore else {
      throw AxtonError(.invalidRecord, message: "submitAction answered no call")
    }
    return Call(core, bridge: bridge)
  }
}

/// Something the client could not handle silently. Sync continues unless stated.
public enum ClientReport: Sendable {
  /// The server refused this client, on whichever request it came back
  /// first: the backend's `admit` (any status), a 403 `store.binding` (the
  /// Store belongs to another user or Stream) or `stream.forbidden` (the
  /// Stream is not the user's), or a 426 `protocol.unsupported` (the server
  /// does not speak this client's protocol: show "update required"). `body`
  /// is the admission refusal's, else `{"code": ...}`. Reported once per
  /// connection; the connection has stopped and retries nothing, and
  /// `bootstrap()` throws the refusal; connect again to try again. Queued
  /// Mutations stay queued and are sent after that `connect`.
  case admissionRefused(status: Int, body: JSONValue, message: String)
  /// A queued Mutation no longer replays over newer server state. It stays queued.
  case diverged(DivergedRecord)
  /// A watched row did not decode. The watch keeps its last good rows and
  /// delivers again after the first change that leaves every row decodable.
  case invalidRow(model: String, row: Record, error: any Error)
  /// A lane failure or protocol violation. The runtime retries with backoff.
  case failure(message: String)
}

public struct DivergedRecord: Sendable, Hashable {
  public let model: String
  public let identity: Record
  public let code: String?
  /// The queued Mutation whose replay failed.
  public let ordinal: Int?
  public let detail: JSONValue
}

/// Refuse a Stream name that spells a UUID in uppercase. Nothing changes the
/// case of a Stream: the server compares it exactly, and so does the
/// application's authorization (`stream === "User:" + viewer`). Every other
/// runtime writes UUIDs in lowercase (RFC 9562; the core stores `uuid` fields
/// so), but `UUID.uuidString` and `"\(uuid)"` are uppercase, and the server
/// would answer such a Stream 403. Rewriting the name would bind the Store to
/// a Stream the caller did not name, so it is refused instead.
///
/// A UUID is five runs of hex digits, 8-4-4-4-12, joined by single hyphens,
/// that no other letter or digit touches; inside a longer token it is not
/// one. The core applies the same rule when any client opens a Store
/// (`check_stream_case`, `crates/client/src/store_file.rs`); this check only
/// answers first, with `.invalidArgument`, before a file is created.
func checkStream(_ stream: String) throws {
  let bytes = Array(stream.utf8)
  func hex(_ b: UInt8) -> Bool { (48...57).contains(b) || (65...70).contains(b) || (97...102).contains(b) }
  func alphanumeric(_ b: UInt8) -> Bool { (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) }
  var runs: [(start: Int, end: Int)] = []
  var i = 0
  while i < bytes.count {
    guard hex(bytes[i]) else { i += 1; continue }
    let start = i
    while i < bytes.count, hex(bytes[i]) { i += 1 }
    runs.append((start, i))
  }
  guard runs.count >= 5 else { return }
  for first in 0...(runs.count - 5) {
    let window = runs[first..<first + 5]
    let lengths = window.map { $0.end - $0.start }
    let joined = zip(window.dropLast(), window.dropFirst()).allSatisfy {
      $1.start == $0.end + 1 && bytes[$0.end] == UInt8(ascii: "-")
    }
    let (from, to) = (window.first!.start, window.last!.end)
    let touched = (from > 0 && alphanumeric(bytes[from - 1])) || (to < bytes.count && alphanumeric(bytes[to]))
    let uuid = bytes[from..<to]
    guard lengths == [8, 4, 4, 4, 12], joined, !touched, uuid.contains(where: { (65...90).contains($0) })
    else { continue }
    throw AxtonError(
      .invalidArgument,
      message: "Stream \"\(stream)\" spells a UUID in uppercase (\(String(decoding: uuid, as: UTF8.self))); "
        + "Streams are compared exactly and UUIDs are lowercase: use uuid.uuidString.lowercased()")
  }
}

/// Who sends a `bootstrap()` call's `streamBootstrap`: the caller, or the
/// `streamSubscribe` answer when the caller was cancelled before it.
private final class BootstrapHandoff: Sendable {
  let state = Mutex<(abandoned: Bool, sent: Bool)>((false, false))
}
