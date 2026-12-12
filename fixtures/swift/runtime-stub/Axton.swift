// A minimal stand-in for the Axton runtime (AXTON-29), written from section 5.1
// of docs/superpowers/specs/2026-12-12-swift-client-interface-design.md.
// It declares exactly the symbols generated code may reference, with the shapes
// of section 4, so the compiler's tests can build the generated Swift without
// the real runtime. Values encode and decode for real; everything that would
// reach Rust traps. It is not the runtime and implements nothing of it.
import Foundation

// MARK: Values (4.1)

public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

public typealias Record = [String: JSONValue]

public struct AxtonError: Error, Sendable, Hashable, CustomStringConvertible {
    public struct Code: RawRepresentable, Sendable, Hashable, ExpressibleByStringLiteral {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(stringLiteral value: String) { rawValue = value }
        public static let invalidRecord: Code = "invalid_record"
    }
    public let code: Code
    public let message: String
    public init(_ code: Code, message: String = "") {
        self.code = code
        self.message = message
    }
    public var description: String { "\(code.rawValue): \(message)" }
}

public protocol RecordValue: Sendable {
    init(jsonValue: JSONValue) throws
    var jsonValue: JSONValue { get }
}

public protocol RecordCodable: RecordValue {
    init(record: Record) throws
    var record: Record { get }
}

extension RecordCodable {
    public init(jsonValue: JSONValue) throws {
        guard case .object(let record) = jsonValue else {
            throw AxtonError(.invalidRecord, message: "expected an object")
        }
        try self.init(record: record)
    }
    public var jsonValue: JSONValue { .object(record) }
}

extension RecordValue where Self: RawRepresentable, RawValue == String {
    public init(jsonValue: JSONValue) throws {
        guard case .string(let raw) = jsonValue, let value = Self(rawValue: raw) else {
            throw AxtonError(.invalidRecord, message: "unknown raw value")
        }
        self = value
    }
    public var jsonValue: JSONValue { .string(rawValue) }
}

private func invalid(_ type: Any.Type) -> AxtonError {
    AxtonError(.invalidRecord, message: "not a \(type)")
}

extension JSONValue: RecordValue {
    public init(jsonValue: JSONValue) { self = jsonValue }
    public var jsonValue: JSONValue { self }
}
extension String: RecordValue {
    public init(jsonValue: JSONValue) throws {
        guard case .string(let v) = jsonValue else { throw invalid(String.self) }
        self = v
    }
    public var jsonValue: JSONValue { .string(self) }
}
extension Int: RecordValue {
    public init(jsonValue: JSONValue) throws {
        guard case .int(let v) = jsonValue else { throw invalid(Int.self) }
        self = v
    }
    public var jsonValue: JSONValue { .int(self) }
}
extension Double: RecordValue {
    public init(jsonValue: JSONValue) throws {
        switch jsonValue {
        case .double(let v): self = v
        case .int(let v): self = Double(v)
        default: throw invalid(Double.self)
        }
    }
    public var jsonValue: JSONValue { .double(self) }
}
extension Bool: RecordValue {
    public init(jsonValue: JSONValue) throws {
        guard case .bool(let v) = jsonValue else { throw invalid(Bool.self) }
        self = v
    }
    public var jsonValue: JSONValue { .bool(self) }
}
extension UUID: RecordValue {
    public init(jsonValue: JSONValue) throws {
        guard case .string(let v) = jsonValue, let id = UUID(uuidString: v) else { throw invalid(UUID.self) }
        self = id
    }
    public var jsonValue: JSONValue { .string(uuidString.lowercased()) }
}
extension Date: RecordValue {
    private static func formatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return f
    }
    public init(jsonValue: JSONValue) throws {
        guard case .string(let v) = jsonValue, let date = Date.formatter().date(from: v) else {
            throw invalid(Date.self)
        }
        self = date
    }
    public var jsonValue: JSONValue {
        .string(Date.formatter().string(from: Date(timeIntervalSince1970: (timeIntervalSince1970 * 1000).rounded() / 1000)))
    }
}
extension Optional: RecordValue where Wrapped: RecordValue {
    public init(jsonValue: JSONValue) throws {
        if case .null = jsonValue { self = .none } else { self = .some(try Wrapped(jsonValue: jsonValue)) }
    }
    public var jsonValue: JSONValue {
        switch self {
        case .none: .null
        case .some(let v): v.jsonValue
        }
    }
}
extension Array: RecordValue where Element: RecordValue {
    public init(jsonValue: JSONValue) throws {
        guard case .array(let items) = jsonValue else { throw invalid(Array.self) }
        self = try items.map { try Element(jsonValue: $0) }
    }
    public var jsonValue: JSONValue { .array(map(\.jsonValue)) }
}
extension Dictionary: RecordValue where Key == String, Value == JSONValue {
    public init(jsonValue: JSONValue) throws {
        guard case .object(let v) = jsonValue else { throw invalid(Record.self) }
        self = v
    }
    public var jsonValue: JSONValue { .object(self) }
}
extension Dictionary where Key == String, Value == JSONValue {
    public func value<T: RecordValue>(_ field: String, as type: T.Type = T.self) throws -> T {
        try T(jsonValue: self[field] ?? .null)
    }
}

extension Date {
    public var axtonPrecision: Date {
        Date(timeIntervalSince1970: (timeIntervalSince1970 * 1000).rounded(.down) / 1000)
    }
}

public enum FieldValue<Wrapped: RecordValue & Hashable>: Sendable, Hashable {
    case omitted
    case null
    case value(Wrapped)
    public static func of(_ optional: Wrapped?) -> Self { optional.map { .value($0) } ?? .null }
    public var wireValue: JSONValue? {
        switch self {
        case .omitted: nil
        case .null: .null
        case .value(let v): v.jsonValue
        }
    }
}

// MARK: Schema and contract (4.3, 5.3)

public struct Schema: Sendable {
    public let json: String
    public init(json: String) { self.json = json }
}

public enum GeneratedContract {
    public enum V1 {}
}

// MARK: Models (4.5)

public protocol Model: RecordCodable, Hashable {
    associatedtype ModelIdentity: RecordCodable & Hashable
    associatedtype ModelFilter: RecordFilter
    associatedtype ModelOrder: RecordOrder
    static var modelName: String { get }
    static var modelVersion: Int { get }
    var identity: ModelIdentity { get }
}

public protocol RecordFilter: Sendable { var record: Record { get } }
public protocol RecordOrder: Sendable { var record: Record { get } }

public protocol ModelReading: Sendable {
    func read(_ model: String, identity: Record) async throws -> Record?
    func query(_ model: String, _ query: Record) async throws -> [Record]
    func related(_ model: String, identity: Record, relation: String) async throws -> Record?
    func referencing(_ model: String, identity: Record, source: String, relation: String) async throws -> [Record]
}

public protocol MutationSubmitting: Sendable {
    func submitMutation<Output: Sendable>(
        _ name: String,
        version: Int,
        arguments: Record,
        decode: @escaping @Sendable (JSONValue) throws -> Output
    ) async throws -> Call<Output>
}

public protocol ModelReads<M>: Sendable {
    associatedtype M: Model
    var port: any ModelReading { get }
}

extension ModelReads {
    public func get(_ identity: M.ModelIdentity) async throws -> M? {
        try await port.read(M.modelName, identity: identity.record).map { try M(record: $0) }
    }
    public func query(where filter: M.ModelFilter? = nil, orderBy: [M.ModelOrder] = [], limit: Int? = nil) async throws -> [M] {
        var spec: Record = ["filter": .object(filter?.record ?? [:]), "orderBy": .array(orderBy.map { .object($0.record) })]
        if let limit { spec["limit"] = .int(limit) }
        return try await port.query(M.modelName, spec).map { try M(record: $0) }
    }
    public func related<Target: Model>(_ relation: String, of identity: M.ModelIdentity, as target: Target.Type = Target.self) async throws -> Target? {
        try await port.related(M.modelName, identity: identity.record, relation: relation).map { try Target(record: $0) }
    }
    public func referencing<Source: Model>(_ identity: M.ModelIdentity, relation: String, from source: Source.Type = Source.self) async throws -> [Source] {
        try await port.referencing(M.modelName, identity: identity.record, source: Source.modelName, relation: relation)
            .map { try Source(record: $0) }
    }
}

public struct ModelReader<M: Model>: ModelReads {
    public let port: any ModelReading
    public init(_ port: any ModelReading) { self.port = port }
}

public struct LiveModel<M: Model>: ModelReads {
    public let client: Client
    public var port: any ModelReading { client }
    public init(_ client: Client) { self.client = client }
}

// MARK: Calls, client, transactions (4.3, 4.6, 4.7)

public final class Call<Output: Sendable>: Sendable {
    public let id: String
    public init(id: String) { self.id = id }
}

public struct ConnectionConfiguration: Sendable { public init() {} }
public struct ClientReport: Sendable { public init() {} }
public typealias PrerequisiteHandler = @Sendable (_ arguments: Record) async throws -> Void

public final class Client: Sendable, ModelReading, MutationSubmitting {
    public static func open(
        at file: URL,
        schema: Schema,
        stream: String,
        connection: ConnectionConfiguration? = nil,
        prerequisites: [String: PrerequisiteHandler] = [:],
        onReport: (@Sendable (ClientReport) -> Void)? = nil
    ) async throws -> Client { fatalError("stub") }

    public func invokeQuery<Output: Sendable>(
        _ name: String,
        version: Int,
        arguments: Record,
        store: Bool,
        decode: @escaping @Sendable (JSONValue) throws -> Output
    ) async throws -> Output { fatalError("stub") }

    public func transaction<T: Sendable>(_ body: @escaping @Sendable (Transaction) async throws -> T) async throws -> T {
        fatalError("stub")
    }

    public func read(_ model: String, identity: Record) async throws -> Record? { fatalError("stub") }
    public func query(_ model: String, _ query: Record) async throws -> [Record] { fatalError("stub") }
    public func related(_ model: String, identity: Record, relation: String) async throws -> Record? { fatalError("stub") }
    public func referencing(_ model: String, identity: Record, source: String, relation: String) async throws -> [Record] {
        fatalError("stub")
    }
    public func submitMutation<Output: Sendable>(
        _ name: String, version: Int, arguments: Record, decode: @escaping @Sendable (JSONValue) throws -> Output
    ) async throws -> Call<Output> { fatalError("stub") }
}

public final class Transaction: Sendable, ModelReading, MutationSubmitting {
    public var rejections: TransactionRejections { TransactionRejections() }
    public var failures: TransactionFailures { TransactionFailures() }
    public func read(_ model: String, identity: Record) async throws -> Record? { fatalError("stub") }
    public func query(_ model: String, _ query: Record) async throws -> [Record] { fatalError("stub") }
    public func related(_ model: String, identity: Record, relation: String) async throws -> Record? { fatalError("stub") }
    public func referencing(_ model: String, identity: Record, source: String, relation: String) async throws -> [Record] {
        fatalError("stub")
    }
    public func submitMutation<Output: Sendable>(
        _ name: String, version: Int, arguments: Record, decode: @escaping @Sendable (JSONValue) throws -> Output
    ) async throws -> Call<Output> { fatalError("stub") }
}

public struct TransactionRejections: Sendable {}
public struct TransactionFailures: Sendable {}
