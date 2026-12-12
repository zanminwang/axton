import Foundation

/// A type with a wire form. The runtime conforms `String`, `Int`, `Double`,
/// `Bool`, `UUID`, `Date`, `JSONValue`, `Record`, `Optional` and `Array`; generated enums and
/// record types conform through the two extensions below.
public protocol RecordValue: Sendable {
  /// Throws `AxtonError` with code `.invalidRecord`.
  init(jsonValue: JSONValue) throws
  var jsonValue: JSONValue { get }
}

/// A type whose wire form is a JSON object: Models, identities, inputs, outputs.
public protocol RecordCodable: RecordValue {
  /// Throws `AxtonError` with code `.invalidRecord`.
  init(record: Record) throws
  var record: Record { get }
}

func mismatch(_ value: JSONValue, _ expected: String) -> AxtonError {
  AxtonError(.invalidRecord, message: "expected \(expected), found \(value)")
}

extension RecordCodable {
  public init(jsonValue: JSONValue) throws {
    guard case .object(let record) = jsonValue else { throw mismatch(jsonValue, "an object") }
    try self.init(record: record)
  }

  public var jsonValue: JSONValue { .object(record) }
}

/// Generated enums: `enum Status: String, RecordValue { case active, archived }`.
extension RecordValue where Self: RawRepresentable, RawValue == String {
  public init(jsonValue: JSONValue) throws {
    guard case .string(let raw) = jsonValue else { throw mismatch(jsonValue, "a string") }
    guard let value = Self(rawValue: raw) else {
      throw AxtonError(.invalidRecord, message: "unknown \(Self.self) value \"\(raw)\"")
    }
    self = value
  }

  public var jsonValue: JSONValue { .string(rawValue) }
}

extension JSONValue: RecordValue {
  public init(jsonValue: JSONValue) { self = jsonValue }
  public var jsonValue: JSONValue { self }
}

extension String: RecordValue {
  public init(jsonValue: JSONValue) throws {
    guard case .string(let string) = jsonValue else { throw mismatch(jsonValue, "a string") }
    self = string
  }

  public var jsonValue: JSONValue { .string(self) }
}

extension Int: RecordValue {
  public init(jsonValue: JSONValue) throws {
    guard case .int(let int) = jsonValue else { throw mismatch(jsonValue, "an integer") }
    self = int
  }

  public var jsonValue: JSONValue { .int(self) }
}

/// Decodes `.int` as well: a whole `Float` may arrive without a fraction.
extension Double: RecordValue {
  public init(jsonValue: JSONValue) throws {
    switch jsonValue {
    case .double(let double): self = double
    case .int(let int): self = Double(int)
    default: throw mismatch(jsonValue, "a number")
    }
  }

  public var jsonValue: JSONValue { .double(self) }
}

extension Bool: RecordValue {
  public init(jsonValue: JSONValue) throws {
    guard case .bool(let bool) = jsonValue else { throw mismatch(jsonValue, "a boolean") }
    self = bool
  }

  public var jsonValue: JSONValue { .bool(self) }
}

/// Encodes as lowercase text, the form the core stores; decodes either case.
extension UUID: RecordValue {
  public init(jsonValue: JSONValue) throws {
    guard case .string(let text) = jsonValue, let uuid = UUID(uuidString: text) else {
      throw mismatch(jsonValue, "a UUID")
    }
    self = uuid
  }

  public var jsonValue: JSONValue { .string(uuidString.lowercased()) }
}

/// Encodes as UTC ISO 8601 text with exactly three fractional digits.
extension Date: RecordValue {
  public init(jsonValue: JSONValue) throws {
    guard case .string(let text) = jsonValue, let milliseconds = AxtonDate.parse(text) else {
      throw mismatch(jsonValue, "an ISO 8601 date-time")
    }
    self = AxtonDate.date(milliseconds)
  }

  public var jsonValue: JSONValue { .string(AxtonDate.format(AxtonDate.milliseconds(self))) }
}

extension Optional: RecordValue where Wrapped: RecordValue {
  public init(jsonValue: JSONValue) throws {
    if case .null = jsonValue {
      self = nil
    } else {
      self = try Wrapped(jsonValue: jsonValue)
    }
  }

  public var jsonValue: JSONValue {
    switch self {
    case .none: .null
    case .some(let wrapped): wrapped.jsonValue
    }
  }
}

extension Array: RecordValue where Element: RecordValue {
  public init(jsonValue: JSONValue) throws {
    guard case .array(let array) = jsonValue else { throw mismatch(jsonValue, "an array") }
    self = try array.map(Element.init(jsonValue:))
  }

  public var jsonValue: JSONValue { .array(map(\.jsonValue)) }
}

extension Dictionary: RecordValue where Key == String, Value == JSONValue {
  public init(jsonValue: JSONValue) throws {
    guard case .object(let object) = jsonValue else { throw mismatch(jsonValue, "an object") }
    self = object
  }

  public var jsonValue: JSONValue { .object(self) }
}

extension Dictionary where Key == String, Value == JSONValue {
  /// The decoded value of `field`. An absent field decodes like `null`.
  public func value<T: RecordValue>(_ field: String, as type: T.Type = T.self) throws -> T {
    do {
      return try T(jsonValue: self[field] ?? .null)
    } catch let error as AxtonError {
      throw AxtonError(error.code, message: "\(field): \(error.message)", details: error.details)
    }
  }
}

extension Date {
  /// This instant as AXTON stores it: the sub-millisecond part dropped.
  public var axtonPrecision: Date { AxtonDate.date(AxtonDate.milliseconds(self)) }
}

/// Dates as whole milliseconds since 1970, the precision AXTON stores. Both
/// directions go through the same integer, so a value read back equals the
/// written value's `axtonPrecision` exactly.
enum AxtonDate {
  /// 0000-01-01T00:00:00.000Z and 9999-12-31T23:59:59.999Z: the instants the
  /// four-digit wire form can write.
  static let range: ClosedRange<Int64> = -62_167_219_200_000...253_402_300_799_999

  /// A date outside `range` (`Date.distantFuture` is inside) is clamped to
  /// its nearest end, so converting never traps; NaN, which `Date` can hold,
  /// becomes the lower end.
  static func milliseconds(_ date: Date) -> Int64 {
    let millis = (date.timeIntervalSince1970 * 1000).rounded(.down)
    guard millis >= Double(range.lowerBound) else { return range.lowerBound }
    guard millis <= Double(range.upperBound) else { return range.upperBound }
    return Int64(millis)
  }

  static func date(_ milliseconds: Int64) -> Date {
    Date(timeIntervalSince1970: Double(milliseconds) / 1000)
  }

  static func format(_ milliseconds: Int64) -> String {
    let (seconds, millis) = floorDivide(milliseconds, 1000)
    var time = time_t(seconds)
    var parts = tm()
    gmtime_r(&time, &parts)
    func pad(_ value: Int32, _ width: Int) -> String {
      let text = String(value)
      return String(repeating: "0", count: max(0, width - text.count)) + text
    }
    return
      "\(pad(parts.tm_year + 1900, 4))-\(pad(parts.tm_mon + 1, 2))-\(pad(parts.tm_mday, 2))"
      + "T\(pad(parts.tm_hour, 2)):\(pad(parts.tm_min, 2)):\(pad(parts.tm_sec, 2))"
      + ".\(pad(Int32(millis), 3))Z"
  }

  private static func floorDivide(_ value: Int64, _ divisor: Int64) -> (Int64, Int64) {
    let quotient = value / divisor
    let remainder = value % divisor
    return remainder < 0 ? (quotient - 1, remainder + divisor) : (quotient, remainder)
  }

  /// `YYYY-MM-DDTHH:MM:SS[.fraction](Z|±HH:MM)`, as milliseconds; digits past
  /// the third fractional one are dropped.
  static func parse(_ text: String) -> Int64? {
    let bytes = Array(text.utf8)
    var index = 0
    func digits(_ count: Int) -> Int? {
      guard index + count <= bytes.count else { return nil }
      var value = 0
      for _ in 0..<count {
        let byte = bytes[index]
        guard byte >= 48, byte <= 57 else { return nil }
        value = value * 10 + Int(byte - 48)
        index += 1
      }
      return value
    }
    func expect(_ characters: String) -> Bool {
      guard index < bytes.count, characters.utf8.contains(bytes[index]) else { return false }
      index += 1
      return true
    }
    guard let year = digits(4), expect("-"), let month = digits(2), expect("-"),
      let day = digits(2), expect("Tt "), let hour = digits(2), expect(":"),
      let minute = digits(2), expect(":"), let second = digits(2)
    else { return nil }
    var millis = 0
    if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
      index += 1
      var scale = 100
      var any = false
      while index < bytes.count, bytes[index] >= 48, bytes[index] <= 57 {
        millis += Int(bytes[index] - 48) * scale
        scale /= 10
        index += 1
        any = true
      }
      guard any else { return nil }
    }
    var offset = 0
    if expect("Zz") {
    } else if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
      let sign = bytes[index] == UInt8(ascii: "-") ? -1 : 1
      index += 1
      guard let hours = digits(2), expect(":"), let minutes = digits(2) else { return nil }
      offset = sign * (hours * 3600 + minutes * 60)
    } else {
      return nil
    }
    guard index == bytes.count, (1...12).contains(month), (1...31).contains(day), hour < 24,
      minute < 60, second < 61
    else { return nil }
    var parts = tm()
    parts.tm_year = Int32(year - 1900)
    parts.tm_mon = Int32(month - 1)
    parts.tm_mday = Int32(day)
    parts.tm_hour = Int32(hour)
    parts.tm_min = Int32(minute)
    parts.tm_sec = Int32(second)
    let seconds = Int64(timegm(&parts)) - Int64(offset)
    return seconds * 1000 + Int64(millis)
  }
}

/// A nullable field that may also be left out: in an update, a filter, or a
/// create whose field has a schema default.
public enum FieldValue<Wrapped: RecordValue & Hashable>: Sendable, Hashable {
  /// Not supplied.
  case omitted
  /// An explicit null.
  case null
  case value(Wrapped)

  /// Write an optional as it is: `.null` for `nil`, `.value` otherwise.
  public static func of(_ optional: Wrapped?) -> Self {
    optional.map(Self.value) ?? .null
  }

  /// `nil` when omitted, so assigning it to a `Record` key leaves the key out.
  public var wireValue: JSONValue? {
    switch self {
    case .omitted: nil
    case .null: .null
    case .value(let wrapped): wrapped.jsonValue
    }
  }
}
