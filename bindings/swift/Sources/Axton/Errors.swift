/// A failed local operation: open, a read, a watch, a transaction, Bootstrap, a control.
public struct AxtonError: Error, Sendable, Hashable, CustomStringConvertible {
  /// An open set: Rust defines most codes.
  public struct Code: RawRepresentable, Sendable, Hashable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public static let clientClosed: Code = "client_closed"
    public static let storeInUse: Code = "store_in_use"
    public static let transactionActive: Code = "transaction_active"
    public static let transactionClosed: Code = "transaction_closed"
    public static let subscriptionClosed: Code = "subscription.closed"
    public static let bootstrapSuperseded: Code = "bootstrap.superseded"
    /// The server refused the connection: the Store belongs to another user
    /// or Stream (`bootstrap()` while the connection is stopped by it).
    public static let storeBinding: Code = "store.binding"
    /// The server refused the connection: the Stream is not the signed-in user's.
    public static let streamForbidden: Code = "stream.forbidden"
    /// The server does not support this client's protocol: the application
    /// must be updated (show "update required"; reconnecting cannot help).
    public static let protocolUnsupported: Code = "protocol.unsupported"
    /// The server refused the connection and named no code.
    public static let connectionRefused: Code = "connection.refused"
    /// Swift-side: a value did not have the shape its type decodes.
    public static let invalidRecord: Code = "invalid_record"
    /// Swift-side: an argument the wire cannot express, or a reserved header.
    public static let invalidArgument: Code = "invalid_argument"
    /// The runtime gave a message but no code.
    public static let unclassified: Code = "unclassified"
  }

  public let code: Code
  public let message: String
  /// The runtime's `taskCompleted` failure object, when there was one.
  public let details: Record

  public init(_ code: Code, message: String = "", details: Record = [:]) {
    self.code = code
    self.message = message
    self.details = details
  }

  public var description: String {
    message.isEmpty || message == code.rawValue
      ? "AxtonError(\(code.rawValue))" : "AxtonError(\(code.rawValue): \(message))"
  }

  /// Messages the runtime sends as codes without `details` (the Dart client
  /// matches the same ones).
  private static let messageCodes: Set<String> = [
    Code.clientClosed.rawValue, Code.transactionActive.rawValue, Code.transactionClosed.rawValue,
  ]

  /// A failure the runtime reported, classified as §3.6 of the design says:
  /// `details.code` first, then a message that is itself a code, then
  /// `store_in_use` anywhere in the message, else `.unclassified`.
  init(runtimeMessage message: String, details: Record?) {
    let code: Code
    if let given = details?["code"]?.stringValue {
      code = Code(rawValue: given)
    } else if Self.messageCodes.contains(message) {
      code = Code(rawValue: message)
    } else if message.contains(Code.storeInUse.rawValue) {
      code = .storeInUse
    } else {
      code = .unclassified
    }
    self.init(code, message: message, details: details ?? [:])
  }

  static let closed = AxtonError(.clientClosed, message: Code.clientClosed.rawValue)
}

/// A failed Mutation, Query or Fetch, or an inability to observe its result.
public struct CallError: Error, Sendable, CustomStringConvertible {
  public enum Execution: String, Sendable {
    /// The backend or the client refused it: it did not run.
    case rejected
    /// It may or may not have run on the backend.
    case unknown
  }

  /// The backend's code, or one of the runtime's (`action.*`, `fetch.*`,
  /// `transaction_uncommitted`, `transaction_rolled_back`, `client.closed`, `dropped`).
  public let code: String
  public let execution: Execution
  public let cause: (any Error)?

  public init(_ code: String, execution: Execution = .unknown, cause: (any Error)? = nil) {
    self.code = code
    self.execution = execution
    self.cause = cause
  }

  public var description: String {
    let base = "CallError(\(code), execution: \(execution.rawValue)"
    return cause.map { "\(base), cause: \($0))" } ?? "\(base))"
  }
}

/// The transport failure behind a `CallError`, with the HTTP status when there was one.
public struct TransportFailure: Error, Sendable, Hashable {
  public let message: String
  public let status: Int?

  init(message: String, status: Int?) {
    self.message = message
    self.status = status
  }
}

/// Thrown by a prerequisite handler to say its failure is transient.
public struct PrerequisiteRetry: Error, Sendable {
  public let message: String
  public init(_ message: String = "prerequisite retry") {
    self.message = message
  }
}

/// Thrown from `refreshCredentials` when the identity provider refused the refresh.
public struct CredentialRefused: Error, Sendable {
  /// 401 or 403.
  public let status: Int
  public init(status: Int = 401) {
    self.status = status
  }
}
