@testable import Axton
import Foundation
import Synchronization
import Testing

/// A runtime played by the test: it publishes the batches the test scripts
/// and records what the bridge submits. For what the real core cannot be made
/// to emit on demand: a broken event, a callback, a timer racing close.
final class ScriptedCarrier: Carrier {
  private struct State {
    var context: UInt = 0
    var queue: [String] = []
    var submitted: [JSONValue] = []
    var detached = false
  }

  private let state = Mutex(State())

  /// Every envelope the bridge submitted, parsed.
  var submitted: [JSONValue] { state.withLock { $0.submitted } }

  /// Queue one batch and wake the bridge, as Rust does.
  func publish(_ batch: String) {
    state.withLock { state in
      guard !state.detached, let context = UnsafeMutableRawPointer(bitPattern: state.context) else {
        return
      }
      state.queue.append(batch)
      Unmanaged<WakeBox>.fromOpaque(context).takeUnretainedValue().continuation.yield()
    }
  }

  func open(_ request: String, context: UnsafeMutableRawPointer) -> (runtime: UInt64, error: String?) {
    state.withLock { $0.context = UInt(bitPattern: context) }
    publish(#"[{"type":"taskCompleted","requestId":"1","ok":true,"value":{"clientId":"c"}}]"#)
    return (1, nil)
  }

  func submit(_ runtime: UInt64, _ message: String) -> String? {
    // Recorded even after detach, so a late submission shows.
    let closing = state.withLock { state -> Bool? in
      let envelope = (try? JSONValue.parse(message)) ?? .null
      state.submitted.append(envelope)
      guard !state.detached else { return nil }
      return envelope["type"] == .string("close")
    }
    guard let closing else { return "runtime closed" }
    if closing { publish(#"[{"type":"runtimeClosed"}]"#) }
    return nil
  }

  func drain(_ runtime: UInt64) -> String {
    state.withLock { $0.queue.isEmpty ? "[]" : $0.queue.removeFirst() }
  }

  func detach(_ runtime: UInt64) {
    state.withLock { $0.detached = true }
  }

  func submissions(ofType type: String) -> [JSONValue] {
    submitted.filter { $0["type"] == .string(type) }
  }
}

@Suite struct BridgeTests {
  static func open(
    _ carrier: ScriptedCarrier, handlers: [String: EffectHandler] = ["timer": .timer]
  ) async throws -> (Bridge, AsyncStream<ClientReport>) {
    let (reports, continuation) = AsyncStream<ClientReport>.makeStream()
    let (bridge, _) = try await Bridge.open(
      carrier: carrier, request: "{}", handlers: handlers, reports: continuation)
    return (bridge, reports)
  }

  /// One event that does not parse is reported; the events before and after
  /// it in the same batch are still dispatched, in order.
  @Test func anUnparsableEventIsReportedAndTheRestOfItsBatchDispatched() async throws {
    let carrier = ScriptedCarrier()
    let (bridge, reports) = try await Self.open(carrier)
    let task = Task { try await bridge.task(["kind": .string("status")], cancellable: false) }
    try await eventually(5, "the task submitted") { carrier.submissions(ofType: "task").count == 1 }
    carrier.publish(
      #"[{"type":"taskCompleted","requestId":"2","ok":true,"value":7},"#
        + #"{"type":"effect","effectId":"9","operation":{"kind":"timer","millis":1e}},"#
        + #"{"type":"report","diagnostic":{"kind":"error","message":"after"}}]"#)
    #expect(try await within(5, "the task") { try await task.value.value } == .int(7))
    let messages = try await within(5, "two reports") {
      var messages: [String] = []
      for await report in reports {
        if case .failure(let message) = report { messages.append(message) }
        if messages.count == 2 { break }
      }
      return messages
    }
    #expect(messages.first?.hasPrefix("undecodable event: ") == true, "\(messages)")
    #expect(messages.last == "after")
    #expect(await bridge.runningEffects == 0)
    #expect(carrier.submissions(ofType: "effectResult").isEmpty)
    await bridge.close()
  }

  /// No transaction runs in this unit, so a `callback` effect is answered at
  /// once with a failed `callbackResult` the core accepts.
  @Test func aCallbackEffectIsAnsweredWithAFailedCallbackResult() async throws {
    let carrier = ScriptedCarrier()
    let (bridge, _) = try await Self.open(carrier)
    carrier.publish(
      #"[{"type":"effect","effectId":"5","operation":{"kind":"callback","transactionId":"tx7","requestId":"2"}}]"#
    )
    try await eventually(5, "the callback answered") {
      !carrier.submissions(ofType: "callbackResult").isEmpty
    }
    #expect(
      carrier.submissions(ofType: "callbackResult") == [
        .object([
          "type": .string("callbackResult"), "effectId": .string("5"),
          "transactionId": .string("tx7"), "ok": .bool(false),
          "error": .string("no transaction callback"),
        ])
      ])
    await bridge.close()
  }

  /// A timer still pending when the runtime closes never answers; one that
  /// is not cancelled does. The long timer leaves a slow machine time to close.
  @Test func aTimerDueAfterCloseIsNeverAnswered() async throws {
    let carrier = ScriptedCarrier()
    let (bridge, _) = try await Self.open(carrier)
    carrier.publish(
      #"[{"type":"effect","effectId":"7","operation":{"kind":"timer","millis":3000}},"#
        + #"{"type":"effect","effectId":"8","operation":{"kind":"timer","millis":1}}]"#)
    try await eventually(5, "the short timer answered") {
      !carrier.submissions(ofType: "effectResult").isEmpty
    }
    await bridge.close()
    try await Task.sleep(for: .milliseconds(3400))
    let answered = carrier.submissions(ofType: "effectResult").map { $0["effectId"] }
    #expect(answered == [.string("8")])
    #expect(await bridge.detached)
  }

  /// Without a connection there is no `socket` or `refreshAuth` handler:
  /// both are answered at once as unsupported (rule 5).
  @Test func socketAndRefreshEffectsWithoutAConnectionAreUnsupported() async throws {
    let carrier = ScriptedCarrier()
    let (bridge, _) = try await Self.open(carrier)
    carrier.publish(
      #"[{"type":"effect","effectId":"3","operation":{"kind":"socket","subscribe":"{}"}},"#
        + #"{"type":"effect","effectId":"4","operation":{"kind":"refreshAuth"}}]"#)
    try await eventually(5, "both answered") { carrier.submissions(ofType: "effectResult").count == 2 }
    for result in carrier.submissions(ofType: "effectResult") {
      #expect(result["outcome"] == .object(["ok": .bool(false), "error": .object(["message": .string("unsupported effect")])]))
    }
    #expect(await bridge.runningEffects == 0)
    await bridge.close()
  }
}
