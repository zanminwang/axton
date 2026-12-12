import AxtonMobile
import Foundation
import XCTest

/// The wake context: counts wakes so the test waits on them, never sleeps.
private final class Wakes {
  let signal = DispatchSemaphore(value: 0)
}

private let wake: axton_wake = { _, context in
  Unmanaged<Wakes>.fromOpaque(context!).takeUnretainedValue().signal.signal()
}

final class RuntimeCarrierTests: XCTestCase {
  /// Strings the C functions returned and the test freed.
  private var returned = 0
  private var freed = 0

  /// Copies and frees a string the C interface returned.
  private func take(_ output: UnsafeMutablePointer<CChar>?) -> String? {
    guard let output else { return nil }
    returned += 1
    defer {
      axton_mobile_free(output)
      freed += 1
    }
    return String(cString: output)
  }

  private func drain(_ runtime: UInt64) throws -> [[String: Any]] {
    let text = try XCTUnwrap(take(axton_mobile_runtime_drain(runtime)))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
  }

  /// Takes events on every wake until one matches; answers it.
  private func wait(
    _ runtime: UInt64, _ wakes: Wakes, _ events: inout [[String: Any]],
    where matches: ([String: Any]) -> Bool
  ) throws -> [String: Any] {
    while true {
      if let index = events.firstIndex(where: matches) {
        return events.remove(at: index)
      }
      XCTAssertEqual(wakes.signal.wait(timeout: .now() + 20), .success, "no wake within 20 s")
      events += try drain(runtime)
    }
  }

  private func submit(_ runtime: UInt64, _ message: String) -> (Int32, String?) {
    var error: UnsafeMutablePointer<CChar>?
    let status = axton_mobile_runtime_submit(runtime, message, &error)
    return (status, take(error))
  }

  func testOpensAStoreRunsAStatusTaskClosesAndDetaches() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("axton-swift-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    var error: UnsafeMutablePointer<CChar>?
    XCTAssertEqual(
      axton_mobile_runtime_configure_application_data(
        directory.appendingPathComponent("application").path, &error), 0)
    XCTAssertNil(take(error))

    // bindings/swift/Tests/AxtonMobileTests -> repository root.
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let schema = try JSONSerialization.jsonObject(
      with: Data(contentsOf: root.appendingPathComponent("fixtures/schemas/entry.json")))
    let request = try JSONSerialization.data(withJSONObject: [
      "type": "open", "requestId": "1",
      "path": directory.appendingPathComponent("db").path,
      "schema": schema, "stream": "User:a",
    ])

    let wakes = Wakes()
    let context = Unmanaged.passRetained(wakes)
    let runtime = axton_mobile_runtime_open(
      String(decoding: request, as: UTF8.self), wake, context.toOpaque(), &error)
    XCTAssertNil(take(error))
    XCTAssertGreaterThan(runtime, 0)

    var events: [[String: Any]] = []
    let opened = try wait(runtime, wakes, &events) {
      $0["type"] as? String == "taskCompleted" && $0["requestId"] as? String == "1"
    }
    XCTAssertEqual(opened["ok"] as? Bool, true, "\(opened)")

    let (admitted, refusal) = submit(
      runtime, #"{"type":"task","requestId":"2","command":{"kind":"status"}}"#)
    XCTAssertEqual(admitted, 0, refusal ?? "")
    let status = try wait(runtime, wakes, &events) {
      $0["type"] as? String == "taskCompleted" && $0["requestId"] as? String == "2"
    }
    XCTAssertEqual(status["ok"] as? Bool, true, "\(status)")
    XCTAssertNotNil(status["value"])

    XCTAssertEqual(submit(runtime, #"{"type":"close"}"#).0, 0)
    _ = try wait(runtime, wakes, &events) { $0["type"] as? String == "runtimeClosed" }
    XCTAssertEqual(try drain(runtime).count, 0)

    axton_mobile_runtime_detach(runtime)
    // No wake can run after detach returned: the context can go.
    context.release()

    // A closed runtime refuses work with an error string, which is freed too.
    let (closed, message) = submit(runtime, #"{"type":"close"}"#)
    XCTAssertEqual(closed, 1)
    XCTAssertEqual(message, "client_closed")

    XCTAssertGreaterThan(returned, 0)
    XCTAssertEqual(freed, returned, "every returned string is freed once")
  }
}
