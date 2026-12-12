@testable import Axton
import Foundation
import Testing

@Suite struct ValueTests {
  @Test func parserKeepsIntegersNumbersAndBooleansApart() throws {
    let value = try JSONValue.parse(#"{"i":1,"d":1.0,"e":1e3,"b":true,"n":null,"neg":-7}"#)
    #expect(value["i"] == .int(1))
    #expect(value["d"] == .double(1.0))
    #expect(value["e"] == .double(1000))
    #expect(value["b"] == .bool(true))
    #expect(value["n"] == .null)
    #expect(value["neg"] == .int(-7))
    #expect(JSONValue.bool(true) != .int(1))
  }

  @Test func stringsRoundTripEscapesAndUnicode() throws {
    let text = "quote \" backslash \\ newline \n tab \t nul \u{0} emoji 😀 é"
    #expect(try JSONValue.parse(try JSONValue.string(text).encoded()) == .string(text))
    #expect(try JSONValue.parse(#""😀 é \/""#) == .string("😀 é /"))
  }

  @Test func documentsRoundTrip() throws {
    let value: JSONValue = .object([
      "array": .array([.int(1), .double(2.5), .string("x"), .null, .bool(false)]),
      "nested": .object(["empty": .object([:]), "list": .array([])]),
    ])
    #expect(try JSONValue.parse(try value.encoded()) == value)
  }

  @Test(arguments: ["", "{", "[1,]", "tru", "\"open", "1 2", "{\"a\" 1}"])
  func malformedJSONIsAnInvalidRecord(_ text: String) {
    do {
      _ = try JSONValue.parse(text)
      Issue.record("parsed \(text)")
    } catch let error as AxtonError {
      #expect(error.code == .invalidRecord)
    } catch {
      Issue.record(error)
    }
  }

  @Test func nonFiniteNumbersAreRefused() {
    do {
      _ = try JSONValue.double(.nan).encoded()
      Issue.record("NaN encoded")
    } catch let error as AxtonError {
      #expect(error.code == .invalidArgument)
    } catch {
      Issue.record(error)
    }
  }

  @Test func datesUseThreeFractionalDigitsInUTCAndReadBackAtAxtonPrecision() throws {
    let written = Date(timeIntervalSince1970: 1_765_500_000.123_456_7)
    #expect(written.jsonValue == .string("2025-12-12T00:40:00.123Z"))
    let read = try Date(jsonValue: written.jsonValue)
    #expect(read == written.axtonPrecision)
    #expect(read != written)
    // An offset is applied and digits past the third are dropped.
    #expect(try Date(jsonValue: .string("2025-12-12T01:40:00.1239+01:00")) == read)
    #expect(Date(timeIntervalSince1970: -0.5).jsonValue == .string("1969-12-31T23:59:59.500Z"))
    #expect(throws: AxtonError.self) { try Date(jsonValue: .string("12 December")) }
  }

  @Test func uuidsEncodeLowercaseAndDecodeEitherCase() throws {
    let uuid = UUID(uuidString: "6BA7B810-9DAD-11D1-80B4-00C04FD430C8")!
    #expect(uuid.jsonValue == .string("6ba7b810-9dad-11d1-80b4-00c04fd430c8"))
    #expect(try UUID(jsonValue: .string("6BA7B810-9DAD-11D1-80B4-00C04FD430C8")) == uuid)
  }

  @Test func recordValuesDecodeAndNameTheField() throws {
    let record: Record = ["n": .int(2), "x": .int(3), "list": .array([.string("a")])]
    #expect(try record.value("n", as: Int.self) == 2)
    #expect(try record.value("x", as: Double.self) == 3, "a whole number decodes as Double")
    #expect(try record.value("absent", as: String?.self) == nil, "absent decodes like null")
    #expect(try record.value("list", as: [String].self) == ["a"])
    do {
      _ = try record.value("n", as: String.self)
      Issue.record("an integer decoded as a string")
    } catch let error as AxtonError {
      #expect(error.code == .invalidRecord)
      #expect(error.message.hasPrefix("n: "))
    }
  }

  enum Kind: String, RecordValue { case photo, text }

  @Test func generatedEnumsDecodeKnownRawValuesOnly() throws {
    #expect(try Kind(jsonValue: .string("photo")) == .photo)
    #expect(Kind.text.jsonValue == .string("text"))
    #expect(throws: AxtonError.self) { try Kind(jsonValue: .string("voice")) }
  }

  @Test func fieldValueTellsOmittedFromNull() {
    var record: Record = [:]
    record["a"] = FieldValue<String>.omitted.wireValue
    record["b"] = FieldValue<String>.null.wireValue
    record["c"] = FieldValue<String>.value("x").wireValue
    record["d"] = FieldValue<String>.of(nil).wireValue
    #expect(record == ["b": .null, "c": .string("x"), "d": .null])
  }

  @Test func axtonErrorClassifiesRuntimeFailures() {
    #expect(
      AxtonError(runtimeMessage: "x", details: ["code": .string("bootstrap.superseded")]).code
        == .bootstrapSuperseded)
    #expect(AxtonError(runtimeMessage: "client_closed", details: nil).code == .clientClosed)
    #expect(AxtonError(runtimeMessage: "store_in_use: locked", details: nil).code == .storeInUse)
    #expect(AxtonError(runtimeMessage: "bad schema", details: nil).code == .unclassified)
  }

  @Test func directTimeoutRoundsUpToWholeMilliseconds() {
    func millis(_ timeout: Duration) -> Int {
      ConnectionConfiguration(url: URL(string: "http://x")!, token: { "" }, directTimeout: timeout)
        .directTimeoutMilliseconds
    }
    #expect(millis(.microseconds(1)) == 1)
    #expect(millis(.milliseconds(1500)) == 1500)
    #expect(millis(.nanoseconds(1_500_001)) == 2)
    #expect(millis(.seconds(10_000_000)) == 2_147_483_647)
  }

  /// No `Duration` traps: the seconds are bounded before they are multiplied.
  @Test func directTimeoutIsClampedAtItsLimitsWithoutTrapping() {
    let limit = 2_147_483_647
    #expect(ConnectionConfiguration.wireMilliseconds(.seconds(Int64.max)) == limit)
    #expect(ConnectionConfiguration.wireMilliseconds(.seconds(2_147_484)) == limit)
    #expect(ConnectionConfiguration.wireMilliseconds(.seconds(2_147_483)) == 2_147_483_000)
    #expect(
      ConnectionConfiguration.wireMilliseconds(.seconds(2_147_483) + .nanoseconds(1))
        == 2_147_483_001)
    #expect(ConnectionConfiguration.wireMilliseconds(.milliseconds(limit)) == limit)
    // Beyond `Int64.max` seconds, where `Duration.components` itself traps.
    #expect(ConnectionConfiguration.wireMilliseconds(.seconds(Int64.max) * 2) == limit)
    #expect(ConnectionConfiguration.wireMilliseconds(.seconds(Int64.min) * 2) == 1)
    #expect(ConnectionConfiguration.wireMilliseconds(.seconds(Int64.min)) == 1)
    #expect(ConnectionConfiguration.wireMilliseconds(.nanoseconds(-1)) == 1)
    #expect(ConnectionConfiguration.wireMilliseconds(.zero) == 1)
  }

  /// A timer's `millis` is a `u64`; past `Int.max` it parses as `.double`.
  @Test func timerMillisecondsCoverTheWholeU64Range() throws {
    #expect(Bridge.timerMilliseconds(.int(250)) == 250)
    #expect(Bridge.timerMilliseconds(.int(-5)) == 0)
    #expect(Bridge.timerMilliseconds(try JSONValue.parse("18446744073709551615")) == Int.max)
    #expect(Bridge.timerMilliseconds(.double(-1e300)) == 0)
    #expect(Bridge.timerMilliseconds(.double(1e300)) == Int.max)
    #expect(Bridge.timerMilliseconds(nil) == 0)
    // And the longest wait neither traps nor fires.
    _ = Duration.milliseconds(Int.max)
  }

  /// As Dart's `jsonDecode`: an integer outside `Int` parses as `.double`,
  /// so an `Int` field holding one fails to decode instead of rounding.
  @Test func integersBeyondIntParseAsDoublesAndFailAsInts() throws {
    #expect(try JSONValue.parse("9223372036854775807") == .int(Int.max))
    #expect(try JSONValue.parse("-9223372036854775808") == .int(Int.min))
    #expect(try JSONValue.parse("9223372036854775808") == .double(9_223_372_036_854_775_808))
    #expect(try JSONValue.parse("-9223372036854775809") == .double(-9_223_372_036_854_775_808))
    let record = try JSONValue.parse(#"{"count":18446744073709551615}"#)
    do {
      _ = try Int(jsonValue: record["count"]!)
      Issue.record("decoded an Int beyond Int.max")
    } catch let error as AxtonError {
      #expect(error.code == .invalidRecord)
    }
  }

  /// Dates outside what the four-digit wire form can write are clamped to its
  /// ends, never trapping, and NaN becomes the lower end.
  @Test func datesBeyondTheWireRangeAreClampedNotTrapped() throws {
    let latest = JSONValue.string("9999-12-31T23:59:59.999Z")
    let earliest = JSONValue.string("0000-01-01T00:00:00.000Z")
    #expect(Date(timeIntervalSince1970: 1e300).jsonValue == latest)
    #expect(Date(timeIntervalSince1970: -1e300).jsonValue == earliest)
    #expect(Date(timeIntervalSince1970: .infinity).jsonValue == latest)
    #expect(Date(timeIntervalSince1970: .nan).jsonValue == earliest)
    #expect(Date.distantFuture.jsonValue == .string("4001-01-01T00:00:00.000Z"))
    #expect(try Date(jsonValue: latest) == Date(timeIntervalSince1970: 253_402_300_799.999).axtonPrecision)
  }

  /// Every calendar boundary, against what the Rust core stores for the same
  /// text (`chrono` 0.4.45: `parse_from_rfc3339`, then UTC with millisecond
  /// digits). The arithmetic is integer and proleptic Gregorian; `timegm`
  /// answered -1 before 1900, so 1899-12-31 read back as 1969-12-31T23:59:59.
  /// Dart's `DateTime.parse` agrees on every valid date; it rolls an invalid
  /// day or month over (2023-02-29 as 03-01) where the core and this client
  /// refuse it.
  static let dateCases: [(String, String?)] = [
    ("0000-01-01T00:00:00Z", "0000-01-01T00:00:00.000Z"),
    ("0000-01-01T00:00:00.000Z", "0000-01-01T00:00:00.000Z"),
    ("0001-01-01T00:00:00Z", "0001-01-01T00:00:00.000Z"),
    ("0001-01-01T00:30:00+01:00", "0000-12-31T23:30:00.000Z"),
    ("1899-12-31T00:00:00Z", "1899-12-31T00:00:00.000Z"),
    ("1899-12-31T23:59:59.999Z", "1899-12-31T23:59:59.999Z"),
    ("1899-12-31T23:30:00-01:00", "1900-01-01T00:30:00.000Z"),
    ("1900-01-01T00:00:00Z", "1900-01-01T00:00:00.000Z"),
    ("1900-02-28T12:00:00Z", "1900-02-28T12:00:00.000Z"),
    ("1900-02-29T00:00:00Z", nil),
    ("1969-12-31T23:59:59Z", "1969-12-31T23:59:59.000Z"),
    ("1969-12-31T23:59:59.5Z", "1969-12-31T23:59:59.500Z"),
    ("1970-01-01T00:00:00Z", "1970-01-01T00:00:00.000Z"),
    ("1970-01-01T00:00:00.001+00:00", "1970-01-01T00:00:00.001Z"),
    ("2000-02-29T12:00:00+05:30", "2000-02-29T06:30:00.000Z"),
    ("2023-02-29T00:00:00Z", nil),
    ("2024-02-29T23:59:59.999-08:00", "2024-03-01T07:59:59.999Z"),
    ("2025-12-12T00:40:00.1234567Z", "2025-12-12T00:40:00.123Z"),
    ("9999-12-31T23:59:59.999Z", "9999-12-31T23:59:59.999Z"),
    ("9999-12-31T23:59:59.9999Z", "9999-12-31T23:59:59.999Z"),
    ("2000-13-01T00:00:00Z", nil),
  ]

  @Test func datesMatchTheCoreAtEveryBoundary() throws {
    for (text, stored) in Self.dateCases {
      guard let stored else {
        #expect(AxtonDate.parse(text) == nil, "\(text)")
        #expect(throws: AxtonError.self) { try Date(jsonValue: .string(text)) }
        continue
      }
      let date = try Date(jsonValue: .string(text))
      #expect(date.jsonValue == .string(stored), "\(text)")
      // What the core stores reads back to the same instant and text.
      #expect(try Date(jsonValue: .string(stored)) == date, "\(stored)")
      #expect(AxtonDate.parse(stored).map(AxtonDate.format) == stored)
    }
  }

  /// Integer day arithmetic round-trips every day of the wire range, and
  /// consecutive days are consecutive dates.
  @Test func dayArithmeticRoundTripsEveryDayOfTheWireRange() {
    let first = AxtonDate.days(year: 0, month: 1, day: 1)
    let last = AxtonDate.days(year: 9999, month: 12, day: 31)
    #expect(first == -719_528)
    #expect(last == 2_932_896)
    #expect(AxtonDate.days(year: 1970, month: 1, day: 1) == 0)
    #expect(AxtonDate.days(year: 1900, month: 1, day: 1) == -25_567)
    var wrong: [Int64] = []
    var previous = AxtonDate.civil(fromDays: first)
    for day in (first + 1)...last {
      let civil = AxtonDate.civil(fromDays: day)
      let next =
        previous.day < AxtonDate.daysInMonth(year: previous.year, month: previous.month)
        ? (previous.year, previous.month, previous.day + 1)
        : previous.month < 12 ? (previous.year, previous.month + 1, 1) : (previous.year + 1, 1, 1)
      if civil != next || AxtonDate.days(year: civil.year, month: civil.month, day: civil.day) != day {
        wrong.append(day)
      }
      previous = civil
    }
    #expect(wrong.isEmpty, "\(wrong.prefix(5))")
  }

  /// Every millisecond survives read-then-write unchanged: text → `Date` →
  /// text, and a `Date` made from seconds since 1970 → text. Exhaustive over
  /// whole seconds on both sides of 1900, 1960, 1970, 1980, 2001 and 2100,
  /// then 200,000 seeded random milliseconds across 0001–9999.
  @Test func everyMillisecondRoundTripsUnchanged() throws {
    var wrong: [String] = []
    func check(_ millis: Int64) {
      let text = AxtonDate.format(millis)
      guard let parsed = AxtonDate.parse(text), parsed == millis else {
        wrong.append("parse \(text)")
        return
      }
      let read = AxtonDate.date(parsed)
      if AxtonDate.milliseconds(read) != millis { wrong.append("read \(text)") }
      if AxtonDate.milliseconds(read.axtonPrecision) != millis { wrong.append("precision \(text)") }
      let made = Date(timeIntervalSince1970: Double(millis) / 1000)
      if AxtonDate.milliseconds(made) != millis { wrong.append("made \(text)") }
    }
    for year: Int64 in [1900, 1960, 1970, 1980, 2001, 2100] {
      let start = AxtonDate.days(year: year, month: 1, day: 1) * 86_400_000
      for millis in (start - 3000)..<(start + 3000) { check(millis) }
    }
    var generator = SplitMix64(seed: 0xA87_7029)
    let first = AxtonDate.days(year: 1, month: 1, day: 1) * 86_400_000
    let last = AxtonDate.range.upperBound
    for _ in 0..<200_000 {
      check(first + Int64(generator.next() % UInt64(last - first + 1)))
    }
    #expect(wrong.isEmpty, "\(wrong.count) wrong, first \(wrong.prefix(5))")
  }

  /// The parser's nesting limit is real: 128 levels parse and encode, 129
  /// do not, without exhausting the stack (debug builds and TSan included).
  @Test func nestingIsLimitedTo128LevelsBothWays() async throws {
    func nested(_ depth: Int) -> String {
      String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
    }
    // On a cooperative-pool thread, whose stack is smaller than the main one.
    try await Task.detached {
      let deepest = try JSONValue.parse(nested(128))
      #expect(try deepest.encoded() == nested(128))
      #expect(throws: AxtonError.self) { try JSONValue.parse(nested(129)) }
      #expect(throws: AxtonError.self) { try JSONValue.parse(nested(100_000)) }
      #expect(throws: AxtonError.self) { try JSONValue.array([deepest]).encoded() }
      #expect(JSONValue.parseBatch("[" + nested(127) + "]").count == 1)
      if case .failure = JSONValue.parseBatch("[" + nested(128) + "]").first {
      } else {
        Issue.record("a 129-level batch parsed")
      }
    }.value
  }

  /// A drained batch parses event by event.
  @Test func aBatchParsesEachEventOnItsOwn() throws {
    func shape(_ text: String) -> [String] {
      JSONValue.parseBatch(text).map {
        switch $0 {
        case .success(let value): (try? value.encoded()) ?? "?"
        case .failure: "error"
        }
      }
    }
    #expect(shape("[]") == [])
    #expect(shape(" [ ] ") == [])
    #expect(
      shape(#"[{"a":1}, {"b":tru}, {"c":"x,]\"}"}, [1e], 2]"#)
        == [#"{"a":1}"#, "error", #"{"c":"x,]\"}"}"#, "error", "2"])
    #expect(shape(#"[{"a":1},{"b":"open"#) == [#"{"a":1}"#, "error"])
    #expect(shape(#"[{"a":1}] x"#) == [#"{"a":1}"#, "error"])
    #expect(shape(#"{"a":1}"#) == ["error"])
    #expect(shape("") == ["error"])
  }
}

/// A seeded generator, so a failing sample can be reproduced.
struct SplitMix64: RandomNumberGenerator {
  private var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
