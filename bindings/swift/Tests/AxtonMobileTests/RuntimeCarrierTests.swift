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

/// No wake delivered the awaited event before the deadline.
private struct WakeTimeout: Error {}

final class RuntimeCarrierTests: XCTestCase {
  /// Non-null strings the C functions handed to the test, counted where each
  /// call returns.
  private var returned = 0
  /// Strings the test passed to `axton_mobile_free`, counted there.
  private var freed = 0

  /// Records a string a C call returned, if any. Every call that returns one
  /// goes through this at its call site.
  private func received(_ output: UnsafeMutablePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    if output != nil { returned += 1 }
    return output
  }

  /// Copies a returned string and frees it.
  private func consume(_ output: UnsafeMutablePointer<CChar>?) -> String? {
    guard let output else { return nil }
    let text = String(cString: output)
    axton_mobile_free(output)
    freed += 1
    return text
  }

  private func drain(_ runtime: UInt64) throws -> [[String: Any]] {
    let output = received(axton_mobile_runtime_drain(runtime))
    let text = try XCTUnwrap(consume(output))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
  }

  /// Takes events on every wake until one matches; answers it. Throws after 20
  /// seconds without a match, however many wakes arrive.
  private func wait(
    _ runtime: UInt64, _ wakes: Wakes, _ events: inout [[String: Any]],
    where matches: ([String: Any]) -> Bool
  ) throws -> [String: Any] {
    let deadline = DispatchTime.now() + 20
    while true {
      if let index = events.firstIndex(where: matches) {
        return events.remove(at: index)
      }
      guard DispatchTime.now() < deadline, wakes.signal.wait(timeout: deadline) == .success else {
        XCTFail("no matching event within 20 s; unmatched events: \(events)")
        throw WakeTimeout()
      }
      events += try drain(runtime)
    }
  }

  private func submit(_ runtime: UInt64, _ message: String) -> (Int32, String?) {
    var error: UnsafeMutablePointer<CChar>?
    let status = axton_mobile_runtime_submit(runtime, message, &error)
    let output = received(error)
    return (status, consume(output))
  }

  func testOpensAStoreRunsAStatusTaskClosesAndDetaches() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("axton-swift-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    // The directory is fixed once per process, and `swift test` runs every
    // test target in one process: the `Axton` tests use the same path.
    let application = FileManager.default.temporaryDirectory
      .appendingPathComponent("axton-swift-tests-\(getpid())/application")
    var configureError: UnsafeMutablePointer<CChar>?
    XCTAssertEqual(
      axton_mobile_runtime_configure_application_data(application.path, &configureError), 0)
    XCTAssertNil(consume(received(configureError)))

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
    var openError: UnsafeMutablePointer<CChar>?
    let runtime = axton_mobile_runtime_open(
      String(decoding: request, as: UTF8.self), wake, context.toOpaque(), &openError)
    // Also runs when a wait below throws. Detach may be repeated; no wake can
    // run after it returned, so the context can go.
    defer {
      axton_mobile_runtime_detach(runtime)
      context.release()
    }
    XCTAssertNil(consume(received(openError)))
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

    // A closed runtime refuses work with an error string, which is freed too.
    let (closed, message) = submit(runtime, #"{"type":"close"}"#)
    XCTAssertEqual(closed, 1)
    XCTAssertEqual(message, "client_closed")

    XCTAssertGreaterThan(returned, 0)
    XCTAssertEqual(freed, returned, "every returned string is freed")
  }
}
