// Port of integration/action-runtime-dart/action_e2e_datetime.dart: Date
// values keep AXTON's millisecond precision through the optimistic write, the
// durable queue, the canonical result and the typed result; an omitted and a
// null optional operand queue identically. Then whole-number Floats
// (AXTON-37): a `Double` of 0, 1, -1 or 1e15 in a Model input, a list and an
// argument settles, and the server's rows read back as the same doubles.
//
//   axton-swift-action-dates URL PATH
import Axton
import Foundation
import Synchronization

struct Failed: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

func check(_ value: Bool, _ message: String) throws {
  if !value { throw Failed(message) }
}

let id = UUID(uuidString: "123e4567-e89b-42d3-a456-426614174190")!

/// 2026-09-28 `hour`:00:00 with the given nanoseconds, in `zone`.
func instant(hour: Int, nanosecond: Int, zone: TimeZone) throws -> Date {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = zone
  let parts = DateComponents(
    year: 2026, month: 9, day: 28, hour: hour, minute: hour == 12 ? 34 : 0, second: hour == 12 ? 56 : 0,
    nanosecond: nanosecond)
  guard let date = calendar.date(from: parts) else { throw Failed("bad date") }
  return date
}

/// The wire form of a date: UTC, millisecond precision.
func wire(_ date: Date) -> String {
  if case .string(let text) = date.axtonPrecision.jsonValue { return text }
  return ""
}

/// `call.value`, or a failure naming the act after ten seconds instead of a hang.
func settled<T: Sendable>(_ label: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
  try await withThrowingTaskGroup(of: T.self) { group in
    group.addTask { try await body() }
    group.addTask {
      try await Task.sleep(for: .seconds(10))
      throw Failed("\(label) never settled")
    }
    defer { group.cancelAll() }
    return try await group.next()!
  }
}

func wholeNumberFloats(_ client: GeneratedClient) async throws {
  for x in [0.0, 1.0, -1.0, 1e15, -0.0, 0.5] {
    let id = "swift-pin-\(x)"
    let expected = x == 0 ? 0.0 : x
    let call = try await client.mutations.placePin(
      PlacePinInput(pin: PinCreate(id: id, x: x, ys: [x, 0.5, 2]), at: x))
    let result = try await settled("PlacePin x=\(x)") { try await call.value }
    try check(
      result.pin.x == expected && result.pin.x.sign == expected.sign && result.at == expected
        && result.pin.ys == [expected, 0.5, 2],
      "PlacePin x=\(x) result")
    let read = try await client.models.pin.get(PinIdentity(id: id))
    try check(
      read?.x == expected && read?.x.sign == expected.sign && read?.ys == [expected, 0.5, 2],
      "Pin x=\(x) reads back")
  }
  let move = try await client.mutations.movePin(
    MovePinInput(pin: MovePinPinUpdate(id: "swift-pin-0.5", x: 1, ys: [0, 1])))
  let moved = try await settled("MovePin x=1") { try await move.value }
  try check(moved.pin.x == 1 && moved.pin.ys == [0, 1], "MovePin result")
  print("Swift whole-number Floats: passed")
}

func run(_ url: String, _ path: String) async throws {
  try Client.configureApplicationData(
    at: FileManager.default.temporaryDirectory
      .appendingPathComponent("axton-swift-driver-\(getpid())/application"))
  guard let url = URL(string: url) else { throw Failed("bad URL \(url)") }
  // Dart: DateTime.utc(2026, 9, 28, 12, 34, 56, 789, 123)
  let created = try instant(hour: 12, nanosecond: 789_123_000, zone: .gmt)
  // Dart: DateTime(2026, 9, 28, 15, 0, 0, 1, 999), local time
  let moved = try instant(hour: 15, nanosecond: 1_999_000, zone: .current)
  // Dart: DateTime.utc(2026, 9, 28, 16, 0, 0, 2, 500)
  let at = try instant(hour: 16, nanosecond: 2_500_000, zone: .gmt)
  let diagnostics = Mutex<[String]>([])
  func open() async throws -> GeneratedClient {
    try await GeneratedClient.open(
      at: URL(fileURLWithPath: path), stream: "User:alice",
      connection: ConnectionConfiguration(url: url, token: { "alice" }),
      onReport: { report in diagnostics.withLock { $0.append("\(report)") } })
  }
  var client = try await open()
  do {
    try await client.client.bootstrap()
    try await client.client.connection?.pause()
    _ = try await client.mutations.addNote(AddNoteInput(note: NoteCreate(id: id, createdAt: created)))
    try check(
      try await client.models.note.get(NoteIdentity(id: id))?.createdAt == created.axtonPrecision,
      "optimistic millisecond precision")
    _ = try await client.mutations.restamp(RestampInput(at: at))
    // Dart passes `note: null` here; in Swift that is `nil`, which the generated
    // code sends as an explicit null, as the TypeScript and Dart clients do.
    _ = try await client.mutations.restamp(RestampInput(note: nil, at: at))
    _ = try await client.mutations.restamp(
      RestampInput(note: RestampNoteUpdate(id: id, createdAt: moved), at: at))
    let queued = try await client.client.readSQL(
      "SELECT q.name,(SELECT value FROM axton_mutation_queue_operation WHERE mutation_id=q.id AND input_path='note' AND kind='argument') AS note,(SELECT value FROM axton_mutation_queue_operation WHERE mutation_id=q.id AND input_path='at' AND kind='argument') AS at FROM axton_mutation_queue q ORDER BY q.id"
    )
    let names = queued.map { row -> String in
      if case .string(let name)? = row["name"] { return name }
      return "?"
    }
    try check(names.joined(separator: ",") == "AddNote,Restamp,Restamp,Restamp", "frozen action order")
    try check(
      queued.count == 4 && queued[1]["note"] == queued[2]["note"] && queued[1]["at"] == queued[2]["at"],
      "omitted and null canonicalize identically")
    guard case .string(let note)? = queued[1]["note"],
      let decoded = try? JSONSerialization.jsonObject(
        with: Data(note.utf8), options: .fragmentsAllowed),
      decoded is NSNull
    else { throw Failed("optional operand recorded null: \(String(describing: queued[1]["note"]))") }
    await client.client.close()
    client = try await open()
    let end = Date().addingTimeInterval(20)
    while try await client.client.syncState().pending != 0 && Date() < end {
      try await Task.sleep(for: .milliseconds(10))
    }
    if try await client.client.syncState().pending != 0 {
      throw Failed("Date durable queue settled: diagnostics \(diagnostics.withLock { $0 })")
    }
    try check(
      try await client.models.note.get(NoteIdentity(id: id))?.createdAt == moved.axtonPrecision,
      "canonical move equals optimistic instant")
    let call = try await client.mutations.restamp(
      RestampInput(note: RestampNoteUpdate(id: id, createdAt: created), at: at))
    let result = try await call.value
    try check(result.at == at.axtonPrecision, "typed scalar result precision")
    try await wholeNumberFloats(client)
    print("Swift Date precision and omitted operand: passed")
    let facts: [String: String] = [
      "note": id.uuidString.lowercased(), "created": wire(created), "moved": wire(moved), "at": wire(at),
    ]
    print(
      String(
        decoding: try JSONSerialization.data(withJSONObject: facts, options: .sortedKeys), as: UTF8.self))
  } catch {
    await client.client.close()
    throw error
  }
  await client.client.close()
}

let arguments = CommandLine.arguments.dropFirst()
do {
  guard arguments.count == 2, let url = arguments.first, let path = arguments.last else {
    FileHandle.standardError.write(Data("usage: axton-swift-action-dates URL PATH\n".utf8))
    exit(2)
  }
  try await run(url, path)
} catch {
  FileHandle.standardError.write(Data("failed: \(error)\n".utf8))
  exit(1)
}
