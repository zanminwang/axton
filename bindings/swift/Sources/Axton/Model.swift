/// A generated Model type.
public protocol Model: RecordCodable, Hashable {
  associatedtype ModelIdentity: RecordCodable & Hashable
  associatedtype ModelFilter: RecordFilter
  associatedtype ModelOrder: RecordOrder

  /// The Model's name in the schema; also its local table name.
  static var modelName: String { get }
  /// The Model's read version in the schema.
  static var modelVersion: Int { get }
  var identity: ModelIdentity { get }
}

/// A generated equality filter. Its record holds only the supplied fields.
public protocol RecordFilter: Sendable {
  var record: Record { get }
}

/// A generated ordering term: `{"field": …, "direction": "ascending" | "descending"}`.
public protocol RecordOrder: Sendable {
  var record: Record { get }
}

/// Local reads, on a `Client` or inside a `Transaction`.
public protocol ModelReading: Sendable {
  func read(_ model: String, identity: Record) async throws -> Record?
  /// `query` is `{"filter": {…}, "orderBy": […], "limit": n}`; every key is optional.
  func query(_ model: String, _ query: Record) async throws -> [Record]
  func related(_ model: String, identity: Record, relation: String) async throws -> Record?
  func referencing(_ model: String, identity: Record, source: String, relation: String)
    async throws -> [Record]
}

/// Queues a named Mutation, on a `Client` or inside a `Transaction`.
public protocol MutationSubmitting: Sendable {
  func submitMutation<Output: Sendable>(
    _ name: String,
    version: Int,
    arguments: Record,
    decode: @escaping @Sendable (JSONValue) throws -> Output
  ) async throws -> Call<Output>
}

/// Typed local reads of one Model. `ModelReader` and `LiveModel` conform;
/// generated relation accessors extend this protocol.
public protocol ModelReads<M>: Sendable {
  associatedtype M: Model
  var port: any ModelReading { get }
}

extension ModelReads {
  /// The record, or `nil` when it is not in the local database. No network.
  public func get(_ identity: M.ModelIdentity) async throws -> M? {
    try await port.read(M.modelName, identity: identity.record).map(M.init(record:))
  }

  /// Do not rely on the order of rows without `orderBy`.
  public func query(
    where filter: M.ModelFilter? = nil,
    orderBy: [M.ModelOrder] = [],
    limit: Int? = nil
  ) async throws -> [M] {
    var query: Record = [:]
    if let filter { query["filter"] = .object(filter.record) }
    if !orderBy.isEmpty { query["orderBy"] = .array(orderBy.map { .object($0.record) }) }
    if let limit { query["limit"] = .int(limit) }
    return try await port.query(M.modelName, query).map(M.init(record:))
  }

  /// For generated relation accessors: the record `relation` of `identity` points at.
  public func related<Target: Model>(
    _ relation: String, of identity: M.ModelIdentity, as target: Target.Type = Target.self
  ) async throws -> Target? {
    try await port.related(M.modelName, identity: identity.record, relation: relation)
      .map(Target.init(record:))
  }

  /// For generated relation accessors: the `Source` records whose `relation` points at `identity`.
  public func referencing<Source: Model>(
    _ identity: M.ModelIdentity, relation: String, from source: Source.Type = Source.self
  ) async throws -> [Source] {
    try await port.referencing(
      M.modelName, identity: identity.record, source: Source.modelName, relation: relation
    ).map(Source.init(record:))
  }
}

/// One Model inside a transaction: `tx.models.entry`.
public struct ModelReader<M: Model>: ModelReads {
  public let port: any ModelReading
  public init(_ port: any ModelReading) {
    self.port = port
  }
}

/// One Model on a client: `client.models.entry`.
///
/// `watch(where:)` and `live(where:)` arrive with watches (a later unit).
public struct LiveModel<M: Model>: ModelReads {
  public let client: Client
  public var port: any ModelReading { client }
  public init(_ client: Client) {
    self.client = client
  }

  /// This record's pending Mutations and retained rejections. Local only.
  public func syncState(_ identity: M.ModelIdentity) async throws -> RecordSyncState {
    try await client.recordSyncState(M.modelName, identity: identity.record)
  }

  /// One record through the backend's Loader, or `nil`. One request per call;
  /// never answered from the local database. Throws `CallError`.
  public func fetch(_ identity: M.ModelIdentity, store: Bool = true) async throws -> M? {
    try await client.fetchModel(
      M.modelName, version: M.modelVersion, identity: identity.record, store: store,
      decode: M.init(record:))
  }
}
