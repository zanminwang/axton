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

  /// 1970-01-01 in milliseconds after 2001-01-01, `Date`'s own reference.
  private static let referenceOffset: Int64 = 978_307_200_000

  /// A date outside `range` (`Date.distantFuture` is inside) is clamped to
  /// its nearest end, so converting never traps; NaN, which `Date` can hold,
  /// becomes the lower end.
  ///
  /// A `Date` holds a `Double` of seconds since 2001, so the conversion
  /// works from that value, and the 1970 offset is added as an integer. A
  /// whole millisecond comes back within a rounding error of itself: one ulp
  /// of the seconds since 2001 when `date(_:)` made it, two of the seconds
  /// since 1970 when `Date(timeIntervalSince1970:)` did. A value that close to
  /// a whole millisecond is that millisecond; anything else is truncated.
  /// Every millisecond of the wire range round-trips either way.
  static func milliseconds(_ date: Date) -> Int64 {
    let seconds = date.timeIntervalSinceReferenceDate
    let exact = seconds * 1000
    let nearest = exact.rounded()
    let since1970 = seconds + Double(referenceOffset / 1000)
    let tolerance = max(seconds.ulp, since1970.ulp * 2) * 1000 + exact.ulp
    let millis = abs(exact - nearest) <= tolerance ? nearest : exact.rounded(.down)
    let lower = Double(range.lowerBound - referenceOffset)
    let upper = Double(range.upperBound - referenceOffset)
    guard millis >= lower else { return range.lowerBound }
    guard millis <= upper else { return range.upperBound }
    return Int64(millis) + referenceOffset
  }

  /// `milliseconds` since 1970, as the `Date` nearest to it: one rounding,
  /// from an exact integer.
  static func date(_ milliseconds: Int64) -> Date {
    Date(timeIntervalSinceReferenceDate: Double(milliseconds - referenceOffset) / 1000)
  }

  /// Formats `milliseconds`, which `milliseconds(_:)` keeps within `range`.
  /// Calendar arithmetic is integer, proleptic Gregorian (no `gmtime`, whose
  /// range is the platform's).
  static func format(_ milliseconds: Int64) -> String {
    let (seconds, millis) = floorDivide(milliseconds, 1000)
    let (days, secondOfDay) = floorDivide(seconds, 86_400)
    let (year, month, day) = civil(fromDays: days)
    func pad(_ value: Int64, _ width: Int) -> String {
      let text = String(value)
      return String(repeating: "0", count: max(0, width - text.count)) + text
    }
    return
      "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))"
      + "T\(pad(secondOfDay / 3600, 2)):\(pad(secondOfDay / 60 % 60, 2)):\(pad(secondOfDay % 60, 2))"
      + ".\(pad(millis, 3))Z"
  }

  private static func floorDivide(_ value: Int64, _ divisor: Int64) -> (Int64, Int64) {
    let quotient = value / divisor
    let remainder = value % divisor
    return remainder < 0 ? (quotient - 1, remainder + divisor) : (quotient, remainder)
  }

  /// Days since 1970-01-01 of a proleptic Gregorian date (H. Hinnant's
  /// `days_from_civil`).
  static func days(year: Int64, month: Int64, day: Int64) -> Int64 {
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yearOfEra = y - era * 400
    let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    return era * 146_097 + dayOfEra - 719_468
  }

  /// The inverse of `days(year:month:day:)` (`civil_from_days`).
  static func civil(fromDays days: Int64) -> (year: Int64, month: Int64, day: Int64) {
    let z = days + 719_468
    let era = (z >= 0 ? z : z - 146_096) / 146_097
    let dayOfEra = z - era * 146_097
    let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
    let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
    let shifted = (5 * dayOfYear + 2) / 153
    let day = dayOfYear - (153 * shifted + 2) / 5 + 1
    let month = shifted < 10 ? shifted + 3 : shifted - 9
    return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
  }

  static func daysInMonth(year: Int64, month: Int64) -> Int64 {
    switch month {
    case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
    case 4, 6, 9, 11: 30
    default: 31
    }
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
      guard let hours = digits(2), expect(":"), let minutes = digits(2), hours < 24, minutes < 60
      else { return nil }
      offset = sign * (hours * 3600 + minutes * 60)
    } else {
      return nil
    }
    guard index == bytes.count, (1...12).contains(month),
      (1...daysInMonth(year: Int64(year), month: Int64(month))).contains(Int64(day)), hour < 24,
      minute < 60, second < 61
    else { return nil }
    let dayCount = days(year: Int64(year), month: Int64(month), day: Int64(day))
    let seconds = dayCount * 86_400 + Int64(hour * 3600 + minute * 60 + second) - Int64(offset)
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
