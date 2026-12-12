import Observation
import Synchronization

/// The state of a `LiveQuery`.
public enum LiveQueryPhase: Sendable {
  /// No result has arrived yet.
  case loading
  case live
  /// The watch could not start or ended with an error; `rows` keeps its last value.
  case failed(any Error)
  /// The client closed.
  case ended
}

/// A watch a SwiftUI view can read. It starts its watch the first time `rows`
/// or `phase` is read and stops it when the object is released.
///
/// Creating one costs nothing, so it can be a `@State` initial value that
/// SwiftUI evaluates and discards many times. The start does not change
/// `rows` or `phase`: the first change arrives later, from the watch's task,
/// never inside the view update that read the property. That task holds this
/// object weakly; releasing the object cancels the task, which removes the
/// observer in Rust.
@MainActor
public final class LiveQuery<Element: Sendable>: Observable {
  private let registrar = ObservationRegistrar()
  private let watch: Watch<[Element]>
  private var storedRows: [Element] = []
  private var storedPhase: LiveQueryPhase = .loading
  private var started = false
  private let task = TaskSlot()

  public init(_ watch: Watch<[Element]>) {
    self.watch = watch
  }

  deinit {
    task.cancel()
  }

  public private(set) var rows: [Element] {
    get {
      startIfNeeded()
      registrar.access(self, keyPath: \.rows)
      return storedRows
    }
    set {
      registrar.withMutation(of: self, keyPath: \.rows) { storedRows = newValue }
    }
  }

  public private(set) var phase: LiveQueryPhase {
    get {
      startIfNeeded()
      registrar.access(self, keyPath: \.phase)
      return storedPhase
    }
    set {
      registrar.withMutation(of: self, keyPath: \.phase) { storedPhase = newValue }
    }
  }

  /// Start the watch again after `.failed`. Does nothing in another phase.
  public func restart() {
    guard case .failed = storedPhase else { return }
    started = true
    phase = .loading
    start()
  }

  private func startIfNeeded() {
    guard !started else { return }
    started = true
    start()
  }

  private func start() {
    let watch = watch
    task.replace(
      Task { [weak self] in
        do {
          for try await rows in watch {
            guard let self else { return }
            self.rows = rows
            if case .live = self.storedPhase {} else { self.phase = .live }
          }
          self?.phase = .ended
        } catch is CancellationError {
          // Released: nobody reads it any more.
        } catch {
          self?.phase = .failed(error)
        }
      })
  }

  /// Test seam: whether the watch's task was started.
  var isStarted: Bool { started }
}

/// A task handle a `deinit` may cancel from any thread.
final class TaskSlot: Sendable {
  private let task = Mutex<Task<Void, Never>?>(nil)

  func replace(_ new: Task<Void, Never>) {
    let old = task.withLock { task in
      defer { task = new }
      return task
    }
    old?.cancel()
  }

  func cancel() {
    task.withLock { $0 }?.cancel()
  }
}
