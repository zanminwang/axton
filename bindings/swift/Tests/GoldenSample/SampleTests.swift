// The compiler's committed output for fixtures/swift/sample (generated.swift,
// linked from fixtures/swift/golden/sample.swift), run against the real
// runtime and Rust core: the facades generated code builds are the ones the
// runtime serves.
import Axton
import Foundation
import Synchronization
import Testing

@Suite struct GeneratedSampleTests {
  static func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "axton-golden-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Process-wide, once: the same path the other test targets use.
  static let applicationData: Void = {
    try! Axton.Client.configureApplicationData(
      at: FileManager.default.temporaryDirectory
        .appendingPathComponent("axton-swift-tests-\(getpid())/application"))
  }()

  @Test func generatedFacadesWorkAgainstTheCore() async throws {
    _ = Self.applicationData
    let directory = try Self.directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = try await GeneratedClient.open(at: directory.appendingPathComponent("s.db"), stream: "User:a")

    // A create with defaults, through `Mutations`, seen by a typed watch.
    var watch = client.models.item.watch(where: ItemFilter(day: "d")).makeAsyncIterator()
    #expect(try await next(&watch) == [])
    let call = try await client.mutations.addItem(AddItemInput(item: ItemCreate(day: "d", kind: .text, text: "hi")))
    #expect(call.status == .pending)
    let rows = try #require(try await next(&watch))
    #expect(rows.map(\.text) == ["hi"])
    let item = try #require(rows.first)
    #expect(try await client.models.item.get(item.identity) == item)
    #expect(try await client.models.item.query(where: ItemFilter(text: .null)) == [])

    // A transaction through the generated facade: read, then an update.
    let edit = try await client.transaction { tx in
      let current = try #require(try await tx.models.item.get(item.identity))
      #expect(current.text == "hi")
      return try await tx.mutations.editItem(EditItemInput(item: EditItemItemUpdate(id: item.id, text: .null)))
    }
    #expect(edit.status == .pending)
    #expect(try await next(&watch)?.first?.text == nil)
    #expect(try await client.models.item.query(where: ItemFilter(text: .null)).map(\.id) == [item.id])
    #expect(try await client.models.item.attachments(item.identity) == [])

    // A Query needs a connection: offline it fails as a CallError whose
    // execution is unknown.
    do {
      _ = try await client.queries.findItems(day: "d")
      Issue.record("a Query ran offline")
    } catch let error as CallError {
      #expect(error.code == "action.unavailable" && error.execution == .unknown)
    }
    await client.client.close()
    #expect(try await next(&watch) == nil)
  }
}

/// The iterator's next element, failing after ten seconds instead of
/// hanging: the wait is raced in tasks of its own, so even an await that
/// ignores cancellation cannot hold the run.
private func next<I: AsyncIteratorProtocol & SendableMetatype>(_ iterator: inout I) async throws -> I.Element?
where I.Element: Sendable {
  let box = IteratorBox(iterator)
  defer { iterator = box.iterator }
  return try await withCheckedThrowingContinuation { continuation in
    let waiter = Waiter(continuation)
    let work = Task { waiter.resume(with: await box.next()) }
    Task {
      try? await Task.sleep(for: .seconds(10))
      if waiter.resume(with: .failure(Timeout())) { work.cancel() }
    }
  }
}

private struct Timeout: Error, CustomStringConvertible {
  var description: String { "timed out: the watch's next value" }
}

private final class Waiter<T: Sendable>: Sendable {
  private let continuation: Mutex<CheckedContinuation<T, any Error>?>
  init(_ continuation: CheckedContinuation<T, any Error>) { self.continuation = Mutex(continuation) }
  @discardableResult
  func resume(with result: Result<T, any Error>) -> Bool {
    guard let continuation = continuation.withLock({ $0.take() }) else { return false }
    continuation.resume(with: result)
    return true
  }
}

/// Carries an iterator into the racing task; only one caller uses it at a time.
private final class IteratorBox<I: AsyncIteratorProtocol>: @unchecked Sendable {
  var iterator: I
  init(_ iterator: I) { self.iterator = iterator }
  func next() async -> Result<I.Element?, any Error> {
    do { return .success(try await iterator.next()) } catch { return .failure(error) }
  }
}
