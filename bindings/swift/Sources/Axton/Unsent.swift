/// A queued Mutation blocked on at least one failed prerequisite task.
public struct FailedMutation: Sendable, Hashable, Identifiable {
  public struct Task: Sendable, Hashable {
    public let key: String
    public let name: String?
    public let arguments: Record?
    public let error: String
  }
  public let ordinal: Int
  public let name: String
  public let version: Int
  public let mutation: SubmittedMutation
  public let tasks: [Task]
  public var id: Int { ordinal }

  /// `{ordinal, name, version, act, tasks: [{key, name, arguments, error}]}`.
  init(record: Record) throws {
    ordinal = try record.value("ordinal")
    name = try record.value("name")
    version = try record.value("version")
    mutation = try SubmittedMutation(record: try record.value("act"))
    tasks = try record.value("tasks", as: [Record]?.self).map { tasks in
      try tasks.map {
        Task(
          key: try $0.value("key"), name: try $0.value("name"), arguments: try $0.value("arguments"),
          error: try $0.value("error"))
      }
    } ?? []
  }
}

/// `items` of an unsent-work snapshot, each decoded with `decode`.
private func items<T>(_ snapshot: Record, _ decode: (Record) throws -> T) throws -> [T] {
  try snapshot.value("items", as: [Record].self).map(decode)
}

/// `client.rejections`.
public struct Rejections: Sendable {
  let client: Client

  /// Oldest first.
  public func watch() -> Watch<[RefusedMutation]> {
    client.watchUnsent("rejections") { try items($0, RefusedMutation.init(record:)) }
  }

  public func get(_ id: Int) async throws -> RefusedMutation? {
    let value = try await client.read(["kind": .string("rejectionGet"), "id": .int(id)])
    if case .null = value { return nil }
    guard case .object(let record) = value else { throw mismatch(value, "a refusal") }
    return try RefusedMutation(record: record)
  }

  /// Remove a refusal. Nothing is retried.
  public func dismiss(_ id: Int) async throws {
    _ = try await client.write(["kind": .string("dismiss"), "ordinal": .int(id)])
  }
}

/// `client.failures`.
public struct Failures: Sendable {
  let client: Client

  /// Oldest first.
  public func watch() -> Watch<[FailedMutation]> {
    client.watchUnsent("failures") { try items($0, FailedMutation.init(record:)) }
  }

  /// Make the tasks pending again for every Mutation waiting on them.
  public func retry(_ taskKeys: [String]) async throws {
    _ = try await client.write(["kind": .string("retryTasks"), "keys": .array(taskKeys.map(JSONValue.string))])
  }

  /// Remove an unsent Mutation and its local changes. Its `Call` fails with code `dropped`.
  public func drop(_ ordinal: Int) async throws {
    _ = try await client.write(["kind": .string("discard"), "ordinal": .int(ordinal)])
  }
}

/// `client.outbound`.
public struct Outbound: Sendable {
  let client: Client

  /// The number of queued, unsettled Mutations.
  public func watchPendingCount() -> Watch<Int> {
    client.watchUnsent("pending") { try $0.value("count") }
  }
}

extension Client {
  /// The refusals kept until dismissed.
  public var rejections: Rejections { Rejections(client: self) }
  /// The queued Mutations blocked on a failed prerequisite task.
  public var failures: Failures { Failures(client: self) }
  /// The queue of unsettled Mutations.
  public var outbound: Outbound { Outbound(client: self) }
}
