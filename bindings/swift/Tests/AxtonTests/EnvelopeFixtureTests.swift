@testable import Axton
import Foundation
import Testing

/// The Swift counterpart of the Dart test "the bridge envelopes match the
/// shared fixtures": `fixtures/bridge/envelopes.json` is the contract every
/// binding builds its inputs from and reads its events with.
@Suite struct EnvelopeFixtureTests {
  private static let fixtures: Record = {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let text = try! String(
      contentsOf: root.appendingPathComponent("fixtures/bridge/envelopes.json"), encoding: .utf8)
    guard case .object(let fixtures) = try! JSONValue.parse(text) else { fatalError("envelopes.json") }
    return fixtures
  }()

  private static func list(_ name: String) -> [Record] {
    (fixtures[name]?.arrayValue ?? []).map { $0.objectValue! }
  }

  /// Every event type the dispatcher (`Bridge.dispatch`) handles.
  private static let handledEvents: Set<String> = [
    "taskCompleted", "effect", "cancelEffect", "callCompleted", "transactionCallState",
    "observerChanged", "report", "runtimeClosed",
  ]

  @Test func theBridgeEnvelopesMatchTheSharedFixtures() throws {
    let inputs = Self.list("inputs")
    #expect(!inputs.isEmpty)
    for input in inputs {
      let type = input["type"]?.stringValue ?? ""
      let built: JSONValue
      switch type {
      case "task":
        built = .object(
          Envelope.task(try input.value("requestId"), try input.value("command")))
      case "transactionCommand":
        built = .object(
          Envelope.transactionCommand(
            try input.value("requestId"), transactionId: try input.value("transactionId"),
            scope: try input.value("scope", as: String?.self), try input.value("command")))
      case "callbackResult":
        built = .object(
          Envelope.callbackResult(
            try input.value("effectId"), transactionId: .string(try input.value("transactionId")),
            ok: try input.value("ok"), error: try input.value("error", as: String?.self)))
      case "effectResult":
        let outcome: Record = try input.value("outcome")
        let error: Record? = try outcome.value("error")
        let effect: EffectOutcome =
          try outcome.value("ok")
          ? .success(outcome["value"])
          : .failure(
            try error!.value("message"), status: try error!.value("status", as: Int?.self),
            refusal: try error!.value("refusal", as: String?.self),
            retry: error!["retry"] == .bool(true))
        built = .object(Envelope.effectResult(try input.value("effectId"), outcome: effect.wire))
      case "close":
        built = try JSONValue.parse(Envelope.close)
      default:
        Issue.record("unknown input type \(type)")
        continue
      }
      #expect(built == .object(input), "input \(input)")
    }
  }

  @Test func everyEventCarriesWhatTheDispatcherReads() throws {
    let events = Self.list("events")
    var seen: Set<String> = []
    for event in events {
      let type = event["type"]?.stringValue ?? ""
      seen.insert(type)
      switch type {
      case "taskCompleted":
        #expect(event["requestId"]?.stringValue != nil)
        let ok = event["ok"]
        #expect(ok == .bool(true) || ok == .bool(false))
        #expect(event["value"] != nil)
        if ok == .bool(false) { #expect(event["error"]?.stringValue != nil) }
        if let details = event["details"] { #expect(details.objectValue?["code"]?.stringValue != nil) }
      case "effect":
        #expect(event["effectId"]?.stringValue != nil)
        let operation = event["operation"]?.objectValue
        let kind = operation?["kind"]?.stringValue
        #expect(kind != nil)
        #expect(kind != "mutationLocal")
        if kind == "callback" {
          #expect(operation?["transactionId"]?.stringValue != nil)
          #expect(operation?["requestId"]?.stringValue != nil)
        }
      case "cancelEffect":
        #expect(event["effectId"]?.stringValue != nil)
      case "callCompleted":
        #expect(event["callId"]?.stringValue != nil)
        #expect(event["outcome"] != nil)
      case "transactionCallState":
        #expect(event["callId"]?.stringValue != nil)
        let state = event["state"]?.stringValue
        #expect(state == "committed" || state == "rolledBack")
      case "observerChanged":
        #expect(event["observerId"]?.stringValue != nil)
        let snapshot = try #require(event["snapshot"]?.objectValue)
        try checkSnapshot(snapshot)
      case "report":
        #expect(event["diagnostic"]?.objectValue?["kind"]?.stringValue != nil)
      case "runtimeClosed":
        break
      default:
        Issue.record("unknown event type \(type)")
      }
    }
    #expect(seen == Self.handledEvents)
  }

  /// The snapshot kinds the bridge routes: what each decoder reads.
  private func checkSnapshot(_ snapshot: Record) throws {
    let closed = snapshot["closed"]
    #expect(closed == nil || closed == .bool(true))
    switch snapshot["kind"]?.stringValue {
    case "watch":
      #expect(snapshot["rows"]?.arrayValue != nil)
    case "subscription":
      // A closed snapshot is dropped by the bridge before decoding; it still decodes.
      _ = try StreamStatus(snapshot: snapshot)
    case "rejections":
      _ = try snapshot.value("items", as: [Record].self).map(RefusedMutation.init(record:))
    case "failures":
      _ = try snapshot.value("items", as: [Record].self).map(FailedMutation.init(record:))
    case "pending":
      let _: Int = try snapshot.value("count")
    case let kind:
      Issue.record("unknown snapshot kind \(kind ?? "nil")")
    }
  }
}
