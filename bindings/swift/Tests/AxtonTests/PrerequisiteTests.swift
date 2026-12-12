@testable import Axton
import Foundation
import Synchronization
import Testing

/// The `prerequisite` effect, run by the real core.
@Suite struct PrerequisiteTests {
  @Test func aQueuedTaskRunsItsHandlerAndResolves() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let seen = Mutex<[Record]>([])
    let client = try await Client.open(
      at: directory.file(), schema: prerequisiteSchema, stream: "User:a",
      prerequisites: ["RemoteBlob": { arguments in seen.withLock { $0.append(arguments) } }])
    _ = try await client.put(Entry(id: "e", text: "t", note: "asset"))
    try await eventually(5, "the handler ran and the task resolved") {
      (try? await client.pendingTasks().isEmpty) == true && !seen.withLock { $0.isEmpty }
    }
    #expect(seen.withLock { $0 } == [["key": .string("asset")]])
    await client.close()
  }

  @Test func aFailingHandlerFailsTheTaskAndReadinessRunsItAgain() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    struct UploadFailed: Error, CustomStringConvertible { var description: String { "disk full" } }
    let runs = Mutex(0)
    let client = try await Client.open(
      at: directory.file(), schema: prerequisiteSchema, stream: "User:a",
      prerequisites: [
        "RemoteBlob": { _ in
          if runs.withLock({ runs in
            runs += 1
            return runs
          }) == 1 { throw UploadFailed() }
        }
      ])
    _ = try await client.put(Entry(id: "e", text: "t", note: "asset"))
    try await eventually(5, "the task failed") {
      (try? await client.pendingTasks().contains { $0.state == .failed }) == true
    }
    let failed = try await client.pendingTasks().first
    #expect(failed?.error == "disk full")
    #expect(failed?.name == "RemoteBlob")
    #expect(failed?.arguments == ["key": .string("asset")])
    try await client.setReadiness(failed!.key, .pending)
    try await eventually(5, "the second run resolved it") {
      (try? await client.pendingTasks().isEmpty) == true
    }
    #expect(runs.withLock { $0 } == 2)
    await client.close()
  }

  @Test func aRetryKeepsTheTaskPending() async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let runs = Mutex(0)
    let client = try await Client.open(
      at: directory.file(), schema: prerequisiteSchema, stream: "User:a",
      prerequisites: [
        "RemoteBlob": { _ in
          runs.withLock { $0 += 1 }
          throw PrerequisiteRetry("offline")
        }
      ])
    _ = try await client.put(Entry(id: "e", text: "t", note: "asset"))
    try await eventually(5, "the handler ran") { runs.withLock { $0 } >= 1 }
    let tasks = try await client.pendingTasks()
    #expect(tasks.map(\.state) == [.pending])
    await client.close()
  }
}
