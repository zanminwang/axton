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
}
