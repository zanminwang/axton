import Foundation

/// One JSON value as it crosses the Rust boundary. The runtime's parser keeps
/// booleans, integers and other numbers apart: `true` is never `.int(1)`.
/// (`JSONSerialization` returns `NSNumber` for all three.) An integer beyond
/// `Int`'s range parses as `.double`, as in the Dart client, so it is
/// rounded; reading it as an `Int` field throws `.invalidRecord`.
public enum JSONValue: Sendable, Hashable {
  case null
  case bool(Bool)
  case int(Int)
  case double(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])
}

/// One record, identity, filter or argument object in wire form.
public typealias Record = [String: JSONValue]

extension JSONValue {
  /// The value as JSON text. Throws `AxtonError` with code `.invalidArgument`
  /// for a number JSON cannot express (NaN or an infinity).
  func encoded() throws -> String {
    var output = ""
    try JSONText.write(self, to: &output)
    return output
  }

  /// Parse one JSON document. Throws `AxtonError` with code `.invalidRecord`.
  static func parse(_ text: String) throws -> JSONValue {
    var parser = JSONText.Parser(Array(text.utf8))
    return try parser.document()
  }

  /// Parse a drained batch, a JSON array, element by element: an element that
  /// does not parse is one failure and the elements after it still parse. A
  /// broken array ends the list with its failure; an empty batch is `[]`.
  static func parseBatch(_ text: String) -> [Result<JSONValue, any Error>] {
    var parser = JSONText.Parser(Array(text.utf8))
    return parser.batch()
  }

  var objectValue: Record? {
    if case .object(let object) = self { return object }
    return nil
  }

  var arrayValue: [JSONValue]? {
    if case .array(let array) = self { return array }
    return nil
  }

  var stringValue: String? {
    if case .string(let string) = self { return string }
    return nil
  }

  var intValue: Int? {
    if case .int(let int) = self { return int }
    return nil
  }

  var boolValue: Bool? {
    if case .bool(let bool) = self { return bool }
    return nil
  }

  subscript(key: String) -> JSONValue? {
    objectValue?[key]
  }
}

/// A JSON reader and writer that keeps integers, other numbers and booleans
/// apart, which `JSONSerialization` does not.
enum JSONText {
  /// The deepest nesting read or written: 128 arrays or objects, the limit
  /// of the core's parser (`serde_json`), so nothing the core accepts or
  /// emits is refused. Both directions recurse; the limit keeps the stack
  /// well within a secondary thread's 512 KiB, debug builds and Thread
  /// Sanitizer included.
  static let maximumDepth = 128

  static func write(_ value: JSONValue, to output: inout String) throws {
    try write(value, depth: 0, to: &output)
  }

  private static func write(_ value: JSONValue, depth: Int, to output: inout String) throws {
    switch value {
    case .null: output += "null"
    case .bool(let bool): output += bool ? "true" : "false"
    case .int(let int): output += String(int)
    case .double(let double):
      guard double.isFinite else {
        throw AxtonError(.invalidArgument, message: "\(double) is not a JSON number")
      }
      // Swift's shortest round-trip form ("1.0", "1e+20") is valid JSON.
      output += "\(double)"
    case .string(let string): writeString(string, to: &output)
    case .array(let array):
      try checkDepth(depth)
      output += "["
      for (index, element) in array.enumerated() {
        if index > 0 { output += "," }
        try write(element, depth: depth + 1, to: &output)
      }
      output += "]"
    case .object(let object):
      try checkDepth(depth)
      output += "{"
      var first = true
      for (key, element) in object {
        if !first { output += "," }
        first = false
        writeString(key, to: &output)
        output += ":"
        try write(element, depth: depth + 1, to: &output)
      }
      output += "}"
    }
  }

  private static func checkDepth(_ depth: Int) throws {
    guard depth < maximumDepth else {
      throw AxtonError(.invalidArgument, message: "JSON nested deeper than \(maximumDepth)")
    }
  }

  private static let hex: [Character] = Array("0123456789abcdef")

  static func writeString(_ string: String, to output: inout String) {
    output += "\""
    for scalar in string.unicodeScalars {
      switch scalar {
      case "\"": output += "\\\""
      case "\\": output += "\\\\"
      case "\n": output += "\\n"
      case "\r": output += "\\r"
      case "\t": output += "\\t"
      case _ where scalar.value < 0x20:
        output += "\\u00"
        output.append(hex[Int(scalar.value >> 4)])
        output.append(hex[Int(scalar.value & 0xF)])
      default: output.unicodeScalars.append(scalar)
      }
    }
    output += "\""
  }

  struct Parser {
    private let bytes: [UInt8]
    private var index = 0

    init(_ bytes: [UInt8]) {
      self.bytes = bytes
    }

    mutating func document() throws -> JSONValue {
      let value = try self.value(depth: 0)
      skipWhitespace()
      guard index == bytes.count else { throw failure("trailing characters") }
      return value
    }

    mutating func batch() -> [Result<JSONValue, any Error>] {
      var elements: [Result<JSONValue, any Error>] = []
      skipWhitespace()
      guard index < bytes.count, bytes[index] == UInt8(ascii: "[") else {
        return [.failure(failure("a batch is an array"))]
      }
      index += 1
      skipWhitespace()
      if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
        index += 1
      } else {
        while true {
          skipWhitespace()
          let start = index
          do {
            elements.append(.success(try value(depth: 1)))
          } catch {
            elements.append(.failure(error))
            index = start
            guard skipElement() else { return elements }
          }
          skipWhitespace()
          guard index < bytes.count else {
            elements.append(.failure(failure("unexpected end")))
            return elements
          }
          if bytes[index] == UInt8(ascii: ",") {
            index += 1
          } else if bytes[index] == UInt8(ascii: "]") {
            index += 1
            break
          } else {
            elements.append(.failure(failure("expected ',' or ']'")))
            return elements
          }
        }
      }
      skipWhitespace()
      if index != bytes.count { elements.append(.failure(failure("trailing characters"))) }
      return elements
    }

    /// Move past one array element whatever it holds, to the `,` or `]` that
    /// ends it. False when the text ends first.
    private mutating func skipElement() -> Bool {
      var depth = 0
      var quoted = false
      while index < bytes.count {
        let byte = bytes[index]
        if quoted {
          if byte == UInt8(ascii: "\\") {
            index += 2
            continue
          }
          if byte == UInt8(ascii: "\"") { quoted = false }
        } else {
          switch byte {
          case UInt8(ascii: "\""): quoted = true
          case UInt8(ascii: "["), UInt8(ascii: "{"): depth += 1
          case UInt8(ascii: "]"), UInt8(ascii: "}"):
            if depth == 0 { return true }
            depth -= 1
          case UInt8(ascii: ","):
            if depth == 0 { return true }
          default: break
          }
        }
        index += 1
      }
      return false
    }

    private func failure(_ what: String) -> AxtonError {
      AxtonError(.invalidRecord, message: "invalid JSON at byte \(index): \(what)")
    }

    private mutating func skipWhitespace() {
      while index < bytes.count {
        switch bytes[index] {
        case 0x20, 0x09, 0x0A, 0x0D: index += 1
        default: return
        }
      }
    }

    private mutating func value(depth: Int) throws -> JSONValue {
      skipWhitespace()
      guard index < bytes.count else { throw failure("unexpected end") }
      if bytes[index] == UInt8(ascii: "{") || bytes[index] == UInt8(ascii: "[") {
        guard depth < JSONText.maximumDepth else { throw failure("nested deeper than \(JSONText.maximumDepth)") }
      }
      switch bytes[index] {
      case UInt8(ascii: "{"):
        index += 1
        var object: Record = [:]
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
          index += 1
          return .object(object)
        }
        while true {
          skipWhitespace()
          guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else {
            throw failure("expected a key")
          }
          let key = try string()
          skipWhitespace()
          guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else {
            throw failure("expected ':'")
          }
          index += 1
          object[key] = try value(depth: depth + 1)
          skipWhitespace()
          guard index < bytes.count else { throw failure("unexpected end") }
          if bytes[index] == UInt8(ascii: ",") {
            index += 1
          } else if bytes[index] == UInt8(ascii: "}") {
            index += 1
            return .object(object)
          } else {
            throw failure("expected ',' or '}'")
          }
        }
      case UInt8(ascii: "["):
        index += 1
        var array: [JSONValue] = []
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
          index += 1
          return .array(array)
        }
        while true {
          array.append(try value(depth: depth + 1))
          skipWhitespace()
          guard index < bytes.count else { throw failure("unexpected end") }
          if bytes[index] == UInt8(ascii: ",") {
            index += 1
          } else if bytes[index] == UInt8(ascii: "]") {
            index += 1
            return .array(array)
          } else {
            throw failure("expected ',' or ']'")
          }
        }
      case UInt8(ascii: "\""):
        return .string(try string())
      case UInt8(ascii: "t"):
        try literal("true")
        return .bool(true)
      case UInt8(ascii: "f"):
        try literal("false")
        return .bool(false)
      case UInt8(ascii: "n"):
        try literal("null")
        return .null
      default:
        return try number()
      }
    }

    private mutating func literal(_ word: String) throws {
      let expected = Array(word.utf8)
      guard index + expected.count <= bytes.count,
        bytes[index..<index + expected.count].elementsEqual(expected)
      else { throw failure("unknown literal") }
      index += expected.count
    }

    private mutating func number() throws -> JSONValue {
      let start = index
      var integral = true
      if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
      scan: while index < bytes.count {
        switch bytes[index] {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
          index += 1
        case UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"), UInt8(ascii: "+"),
          UInt8(ascii: "-"):
          integral = false
          index += 1
        default:
          break scan
        }
      }
      guard index > start else { throw failure("unexpected character") }
      let text = String(decoding: bytes[start..<index], as: UTF8.self)
      // An integer outside `Int` becomes `.double`, as Dart's `jsonDecode`
      // does; an `Int` field then fails to decode (`.invalidRecord`) rather
      // than holding a rounded value.
      if integral, let int = Int(text) { return .int(int) }
      guard let double = Double(text), double.isFinite else { throw failure("invalid number") }
      return .double(double)
    }

    private mutating func hexQuad() throws -> UInt32 {
      guard index + 4 <= bytes.count else { throw failure("unexpected end") }
      var value: UInt32 = 0
      for _ in 0..<4 {
        let byte = bytes[index]
        let digit: UInt32
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - UInt8(ascii: "a") + 10)
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - UInt8(ascii: "A") + 10)
        default: throw failure("invalid \\u escape")
        }
        value = value << 4 | digit
        index += 1
      }
      return value
    }

    private mutating func string() throws -> String {
      index += 1  // the opening quote
      var buffer: [UInt8] = []
      while true {
        guard index < bytes.count else { throw failure("unterminated string") }
        let byte = bytes[index]
        index += 1
        switch byte {
        case UInt8(ascii: "\""):
          return String(decoding: buffer, as: UTF8.self)
        case UInt8(ascii: "\\"):
          guard index < bytes.count else { throw failure("unterminated escape") }
          let escape = bytes[index]
          index += 1
          switch escape {
          case UInt8(ascii: "\""): buffer.append(UInt8(ascii: "\""))
          case UInt8(ascii: "\\"): buffer.append(UInt8(ascii: "\\"))
          case UInt8(ascii: "/"): buffer.append(UInt8(ascii: "/"))
          case UInt8(ascii: "b"): buffer.append(0x08)
          case UInt8(ascii: "f"): buffer.append(0x0C)
          case UInt8(ascii: "n"): buffer.append(0x0A)
          case UInt8(ascii: "r"): buffer.append(0x0D)
          case UInt8(ascii: "t"): buffer.append(0x09)
          case UInt8(ascii: "u"):
            var scalar = try hexQuad()
            if (0xD800..<0xDC00).contains(scalar), index + 1 < bytes.count,
              bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u")
            {
              index += 2
              let low = try hexQuad()
              if (0xDC00..<0xE000).contains(low) {
                scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
              } else {
                buffer.append(contentsOf: Array("\u{FFFD}".utf8))
                scalar = low
              }
            }
            let character = Unicode.Scalar(scalar) ?? "\u{FFFD}"
            buffer.append(contentsOf: Array(String(character).utf8))
          default:
            throw failure("invalid escape")
          }
        default:
          buffer.append(byte)
        }
      }
    }
  }
}
