// The Swift client in the cross-language integration tests, over the
// round-trip fixture (integration/e2e/fixtures/round-trip): Entry, EditEntry,
// FindEntry, served by a real AXTON server.
//
//   axton-swift-round-trip parity URL DIR       port of integration/e2e/parity_client.dart
//   axton-swift-round-trip round-trip URL DIR   port of integration/e2e/dart_client.dart
//   axton-swift-round-trip demo URL DIR TEXT    read, write, then wait for another device to write TEXT
//   axton-swift-round-trip serve                one JSON command per stdin line (Serve below)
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

/// The Store lock directory is process-wide and set once, before any open.
func configureApplicationData() throws {
  try Client.configureApplicationData(
    at: FileManager.default.temporaryDirectory
      .appendingPathComponent("axton-swift-driver-\(getpid())/application"))
}

func connection(_ url: String, token: @escaping @Sendable () async throws -> String) throws
  -> ConnectionConfiguration
{
  guard let url = URL(string: url) else { throw Failed("bad URL \(url)") }
  return ConnectionConfiguration(url: url, token: token)
}

func row(_ entry: Entry) -> [String: Any] {
  ["id": entry.id, "text": entry.text, "note": entry.note as Any? ?? NSNull()]
}

func json(_ value: Any) throws -> String {
  String(
    decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]),
    as: UTF8.self)
}

// MARK: Ports of the Dart programs

/// `parity_client.dart`: an accepted and a refused edit, then the rows.
func parity(_ url: String, _ directory: String) async throws {
  let client = try await GeneratedClient.open(
    at: URL(fileURLWithPath: "\(directory)/swift-parity"), stream: "User:demo-user",
    connection: try connection(url) { "demo-user" })
  do {
    try await client.client.bootstrap()
    let ok = try await client.mutations.editEntry(
      EditEntryInput(entry: EditEntryEntryUpdate(id: "entry-1", text: " parity ")))
    _ = try await ok.value
    let no = try await client.mutations.editEntry(
      EditEntryInput(entry: EditEntryEntryUpdate(id: "entry-1", text: "reject")))
    do {
      _ = try await no.value
      throw Failed("rejection")
    } catch is CallError {}
    let rows = try await client.models.entry.query().sorted { $0.id < $1.id }.map(row)
    print("PARITY \(try json(rows))")
  } catch {
    await client.client.close()
    throw error
  }
  await client.client.close()
}

/// `dart_client.dart`: the marked Bootstrap, one accepted edit settled locally.
func roundTrip(_ url: String, _ directory: String) async throws {
  let client = try await GeneratedClient.open(
    at: URL(fileURLWithPath: "\(directory)/swift.sqlite"), stream: "User:demo-user",
    connection: try connection(url) { "demo-user" })
  do {
    try await client.client.bootstrap()
    let initial = try await client.models.entry.get(EntryIdentity(id: "entry-1"))
    try check(initial != nil, "marked Bootstrap missing")
    let call = try await client.mutations.editEntry(
      EditEntryInput(entry: EditEntryEntryUpdate(id: "entry-1", text: " from Swift ")))
    let result = try await call.value
    try check(result.entry.text == "from Swift", "canonical receipt")
    try check(
      try await client.models.entry.get(EntryIdentity(id: "entry-1"))?.text == "from Swift",
      "SQLite settlement")
    print("Swift -> Rust -> HTTP -> Rust -> Prisma -> SQLite: passed")
  } catch {
    await client.client.close()
    throw error
  }
  await client.client.close()
}

/// The AXTON-29 "done" line as one program: connect to a real server, read,
/// write, and receive another device's change over the live socket.
func demo(_ url: String, _ directory: String, _ expected: String) async throws {
  let client = try await GeneratedClient.open(
    at: URL(fileURLWithPath: "\(directory)/swift-demo.sqlite"), stream: "User:demo-user",
    connection: try connection(url) { "demo-user" })
  do {
    try await client.client.bootstrap()
    let read = try await client.models.entry.get(EntryIdentity(id: "entry-1"))
    print("read: entry-1 = \(read?.text ?? "nil")")
    let call = try await client.mutations.editEntry(
      EditEntryInput(entry: EditEntryEntryUpdate(id: "entry-1", text: " written by Swift ")))
    print("wrote: optimistic entry-1 = \(try await client.models.entry.get(EntryIdentity(id: "entry-1"))?.text ?? "nil")")
    print("confirmed by the server: entry-1 = \(try await call.value.entry.text)")
    print("waiting for another device to write \"\(expected)\"")
    let deadline = Task {
      try await Task.sleep(for: .seconds(60))
      FileHandle.standardError.write(Data("failed: nothing received in 60 s\n".utf8))
      exit(1)
    }
    for try await rows in client.models.entry.watch() {
      guard let text = rows.first(where: { $0.id == "entry-1" })?.text else { continue }
      if text == expected {
        print("received over the live socket: entry-1 = \(text)")
        break
      }
    }
    deadline.cancel()
  } catch {
    await client.client.close()
    throw error
  }
  await client.client.close()
}

// MARK: serve

/// Writes whole lines to stdout, one at a time.
final class Output: Sendable {
  private let lock = Mutex(())
  func send(_ object: [String: Any]) {
    guard let line = try? json(object) else { return }
    lock.withLock { _ in
      FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
  }
}

/// The JSON-lines protocol of integration/e2e/clients/harness.mjs, which the
/// TypeScript driver (integration/e2e/clients/ts-driver.mts) speaks too. A
/// request is `{id, op, …}`; the answer is `{id, ok: true, value}` or `{id,
/// ok: false, error: {kind, code, message}}`. Requests run concurrently, so a
/// `wait` can be outstanding while other requests are answered. Watches send
/// `{event: "rows", rows}` and `{event: "status", …}` lines.
actor Serve {
  let output = Output()
  var client: GeneratedClient?
  var calls: [String: Call<EditEntryOutput>] = [:]
  var watches: [Task<Void, Never>] = []
  let credential = Credential()

  /// The token the client sends, and the application's refresh: re-read
  /// the credential file the server's auth issues.
  final class Credential: Sendable {
    let state = Mutex<(file: String?, token: String, refreshes: Int)>((nil, "", 0))
    var token: String { state.withLock { $0.token } }
    func refresh() throws {
      let file = state.withLock { $0.file }
      guard let file else { return }
      let token = try String(contentsOfFile: file, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      state.withLock {
        $0.token = token
        $0.refreshes += 1
      }
    }
  }

  func open(_ request: [String: Any]) async throws -> Any {
    let path = try string(request, "path")
    let token = request["token"] as? String ?? "demo-user"
    let file = request["credentialFile"] as? String
    credential.state.withLock { $0 = (file, token, 0) }
    if file != nil { try credential.refresh(); credential.state.withLock { $0.refreshes = 0 } }
    var configuration: ConnectionConfiguration?
    if let url = request["url"] as? String {
      let credential = credential
      configuration = try connection(url) { credential.token }
      if file != nil { configuration?.refreshCredentials = { try credential.refresh() } }
    }
    client = try await GeneratedClient.open(
      at: URL(fileURLWithPath: path), stream: request["stream"] as? String ?? "User:demo-user",
      connection: configuration)
    return [:]
  }

  func opened() throws -> GeneratedClient {
    guard let client else { throw Failed("not open") }
    return client
  }

  func handle(_ request: [String: Any]) async throws -> Any {
    let op = try string(request, "op")
    switch op {
    case "open": return try await open(request)
    case "bootstrap":
      try await opened().client.bootstrap()
      return [:]
    case "get":
      return try await opened().models.entry.get(EntryIdentity(id: try string(request, "key"))).map(row)
        ?? NSNull()
    case "query":
      return try await opened().models.entry.query().sorted { $0.id < $1.id }.map(row)
    case "find":
      // The server's `FindEntry` Query, not stored: a direct call.
      return try await opened().queries.findEntry(id: try string(request, "key"), store: false).entry.map(row)
        ?? NSNull()
    case "edit":
      let call = try await opened().mutations.editEntry(
        EditEntryInput(
          entry: EditEntryEntryUpdate(id: try string(request, "key"), text: try string(request, "text"))))
      calls[try string(request, "handle")] = call
      return [:]
    case "wait":
      guard let call = calls[try string(request, "handle")] else { throw Failed("no such call") }
      return ["text": try await call.value.entry.text]
    case "transaction":
      // `edits` in one transaction; `abort` throws after them, rolling back.
      let edits = (request["edits"] as? [[String: String]]) ?? []
      let abort = request["abort"] as? Bool ?? false
      let client = try opened()
      let made = try await client.transaction { tx in
        var made: [(String, Call<EditEntryOutput>)] = []
        for edit in edits {
          made.append(
            (
              edit["handle"] ?? "",
              try await tx.mutations.editEntry(
                EditEntryInput(entry: EditEntryEntryUpdate(id: edit["key"] ?? "", text: edit["text"] ?? "")))
            ))
        }
        if abort { throw Failed("aborted by the scenario") }
        return made
      }
      for (handle, call) in made { calls[handle] = call }
      return [:]
    case "pending":
      return try await opened().client.syncState().pending
    case "pause":
      try await opened().client.connection?.pause()
      return [:]
    case "resume":
      try await opened().client.connection?.resume()
      return [:]
    case "watch":
      let watch = try opened().models.entry.watch()
      let output = output
      watches.append(
        Task {
          do {
            for try await rows in watch {
              output.send(["event": "rows", "rows": rows.sorted { $0.id < $1.id }.map(row)])
            }
          } catch {}
        })
      return [:]
    case "watchStatus":
      let statuses = try opened().client.watchStatus()
      let output = output
      watches.append(
        Task {
          do {
            for try await status in statuses { output.send(["event": "status"].merging(describe(status)) { $1 }) }
          } catch {}
        })
      return [:]
    case "refreshes":
      return credential.state.withLock { $0.refreshes }
    case "close":
      for watch in watches { watch.cancel() }
      watches.removeAll()
      await client?.client.close()
      client = nil
      return [:]
    default:
      throw Failed("unknown op \(op)")
    }
  }

  func closeAll() async {
    _ = try? await handle(["op": "close"])
  }

  nonisolated func describe(_ status: StreamStatus) -> [String: Any] {
    let connection: String =
      switch status.connection {
      case .offline: "offline"
      case .connecting: "connecting"
      case .catchingUp: "catching-up"
      case .live: "live"
      case .stopped: "stopped"
      }
    let bootstrap: String =
      switch status.bootstrap {
      case .notRequested: "not-requested"
      case .waitingForInitialization: "waiting-for-initialization"
      case .loading: "loading"
      case .catchingUp: "catching-up"
      case .complete: "complete"
      case .failed(let code, _): "failed:\(code)"
      }
    return ["connection": connection, "bootstrap": bootstrap, "initialized": status.initialized]
  }

  func answer(_ line: String) async {
    guard let data = line.data(using: .utf8),
      let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let id = request["id"]
    else {
      output.send(["ok": false, "error": ["kind": "protocol", "message": "unreadable request \(line)"]])
      return
    }
    do {
      let value = try await handle(request)
      output.send(["id": id, "ok": true, "value": value])
    } catch let error as CallError {
      output.send(["id": id, "ok": false, "error": ["kind": "CallError", "code": error.code]])
    } catch let error as AxtonError {
      output.send([
        "id": id, "ok": false, "error": ["kind": "AxtonError", "code": error.code.rawValue, "message": error.message],
      ])
    } catch {
      output.send(["id": id, "ok": false, "error": ["kind": "other", "message": "\(error)"]])
    }
  }
}

func string(_ request: [String: Any], _ key: String) throws -> String {
  guard let value = request[key] as? String else { throw Failed("missing \(key)") }
  return value
}

/// Read requests until stdin ends; each runs in its own task.
func serve() async throws {
  let server = Serve()
  server.output.send(["event": "ready"])
  var running: [Task<Void, Never>] = []
  for try await line in FileHandle.standardInput.bytes.lines {
    running.append(Task { await server.answer(line) })
  }
  for task in running { await task.value }
  await server.closeAll()
}

let arguments = CommandLine.arguments.dropFirst()
do {
  try configureApplicationData()
  switch arguments.first {
  case "parity" where arguments.count == 3:
    try await parity(arguments[arguments.startIndex + 1], arguments[arguments.startIndex + 2])
  case "round-trip" where arguments.count == 3:
    try await roundTrip(arguments[arguments.startIndex + 1], arguments[arguments.startIndex + 2])
  case "demo" where arguments.count == 4:
    let rest = Array(arguments.dropFirst())
    try await demo(rest[0], rest[1], rest[2])
  case "serve" where arguments.count == 1:
    try await serve()
  default:
    FileHandle.standardError.write(Data("usage: axton-swift-round-trip parity|round-trip URL DIR | demo URL DIR TEXT | serve\n".utf8))
    exit(2)
  }
} catch {
  FileHandle.standardError.write(Data("failed: \(error)\n".utf8))
  exit(1)
}
