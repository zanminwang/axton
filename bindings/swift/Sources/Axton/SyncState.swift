/// `Client.syncState()`.
public struct ClientSyncState: Sendable, Hashable {
  public let clientId: String
  /// The number of queued, unsettled Mutations.
  public let pending: Int
  /// The received position per Stream; `nil` before the first boundary.
  public let cursors: [String: Int?]
  public let rejections: [RefusedMutation]
  /// The runtime's whole status object, including diagnostic fields.
  public let raw: Record

  init(raw: Record) throws {
    clientId = try raw.value("clientId")
    pending = try raw.value("pending")
    let cursors: Record = try raw.value("cursors")
    self.cursors = try cursors.mapValues { try Int?(jsonValue: $0) }
    rejections = try raw.value("rejections", as: [Record].self).map(RefusedMutation.init(record:))
    self.raw = raw
  }
}

/// One record's pending Mutations and retained rejections.
public struct RecordSyncState: Sendable, Hashable {
  public struct Pending: Sendable, Hashable {
    public enum Phase: Sendable, Hashable {
      /// Not frozen yet.
      case queued
      /// The request is retained for sending or retry.
      case frozen
    }
    public let ordinal: Int
    public let name: String
    public let phase: Phase
    public let prerequisites: [String: PrerequisiteTask.State]
    /// The edit could not be replayed over newer server state.
    public let diverged: Bool
  }
  public struct Rejection: Sendable, Hashable {
    public let ordinal: Int
    public let code: String
  }
  public let pending: [Pending]
  public let rejections: [Rejection]

  /// `{pending: [{ordinal, name, phase, diverged, prerequisites: [{key,
  /// state, error?}]}], rejections: [{ordinal, code, …}]}`.
  init(record: Record) throws {
    pending = try record.value("pending", as: [Record].self).map { entry in
      let phase: String = try entry.value("phase")
      var prerequisites: [String: PrerequisiteTask.State] = [:]
      for task in try entry.value("prerequisites", as: [Record].self) {
        prerequisites[try task.value("key")] = try enumValue(task, "state")
      }
      return Pending(
        ordinal: try entry.value("ordinal"), name: try entry.value("name"),
        phase: phase == "frozen" ? .frozen : .queued, prerequisites: prerequisites,
        diverged: try entry.value("diverged", as: Bool?.self) ?? false)
    }
    rejections = try record.value("rejections", as: [Record].self).map {
      Rejection(ordinal: try $0.value("ordinal"), code: try $0.value("code"))
    }
  }
}

public struct PrerequisiteTask: Sendable, Hashable {
  public enum State: String, Sendable, Hashable {
    case ready, pending, failed
  }
  /// Opaque; pass it back unchanged.
  public let key: String
  public let state: State
  /// The schema's prerequisite name and arguments; `nil` for an opaque key.
  public let name: String?
  public let arguments: Record?
  /// Set for a failed task.
  public let error: String?

  init(record: Record) throws {
    key = try record.value("key")
    state = try enumValue(record, "state")
    name = try record.value("name")
    arguments = try record.value("arguments")
    error = try record.value("error")
  }
}

/// A Mutation as it was submitted.
public struct SubmittedMutation: Sendable, Hashable {
  public struct Operation: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
      case create, update, delete
    }
    public let model: String
    public let kind: Kind
    public let identity: Record
    public let values: Record?
  }
  public let arguments: Record?
  public let operations: [Operation]

  /// `{args, operations: [{model, op, identity, values?}]}`: the wire calls
  /// the kind `op`.
  init(record: Record) throws {
    arguments = try record.value("args")
    operations = try record.value("operations", as: [Record].self).map {
      Operation(
        model: try $0.value("model"), kind: try enumValue($0, "op"), identity: try $0.value("identity"),
        values: try $0.value("values"))
    }
  }
}

/// A Mutation the backend refused, kept until dismissed.
public struct RefusedMutation: Sendable, Hashable, Identifiable {
  public let id: Int
  public let name: String
  public let version: Int
  public let code: String
  public let mutation: SubmittedMutation

  /// `{id, name, version, code, act}`.
  init(record: Record) throws {
    id = try record.value("id")
    name = try record.value("name")
    version = try record.value("version")
    code = try record.value("code")
    mutation = try SubmittedMutation(record: try record.value("act"))
  }
}

/// A string field decoded as one of an enum's raw values.
func enumValue<E: RawRepresentable>(_ record: Record, _ field: String) throws -> E
where E.RawValue == String {
  let raw: String = try record.value(field)
  guard let value = E(rawValue: raw) else {
    throw AxtonError(.invalidRecord, message: "\(field): unknown value \"\(raw)\"")
  }
  return value
}
