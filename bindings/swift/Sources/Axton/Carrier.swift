import AxtonMobile

/// The C interface of one runtime, behind a seam. Every call is safe from any
/// thread. Strings passed in are borrowed for the call; every string the C
/// functions return is copied and freed here, exactly once.
protocol Carrier: Sendable {
  /// Open a runtime whose wake callback receives `context`. Answers its id,
  /// or 0 with the reason.
  func open(_ request: String, context: UnsafeMutableRawPointer) -> (runtime: UInt64, error: String?)
  /// Admit one envelope; the refusal, if any.
  func submit(_ runtime: UInt64, _ message: String) -> String?
  /// The events published so far, as one JSON array.
  func drain(_ runtime: UInt64) -> String
  /// Stop wakes for good; returns once no wake runs and none will.
  func detach(_ runtime: UInt64)
}

/// The wake context. Rust calls the wake on a runtime thread, possibly under
/// the lock `detach` takes, so it only yields to this stream; it never touches
/// the bridge, never retains or releases one, and so can never be where a
/// client is released (design §4.10, rule 11). The bridge retains this box
/// for Rust with `Unmanaged.passRetained` and releases it after `detach`.
final class WakeBox: Sendable {
  let continuation: AsyncStream<Void>.Continuation

  init(_ continuation: AsyncStream<Void>.Continuation) {
    self.continuation = continuation
  }
}

/// The `axton_wake` callback: one coalescing yield, nothing else.
private let wakeCallback: axton_wake = { _, context in
  guard let context else { return }
  Unmanaged<WakeBox>.fromOpaque(context).takeUnretainedValue().continuation.yield()
}

/// The static library's functions (`bindings/mobile`).
struct MobileCarrier: Carrier {
  /// Copy a string the library returned and free it.
  private static func take(_ output: UnsafeMutablePointer<CChar>?) -> String? {
    guard let output else { return nil }
    defer { axton_mobile_free(output) }
    return String(cString: output)
  }

  func open(_ request: String, context: UnsafeMutableRawPointer) -> (runtime: UInt64, error: String?) {
    var error: UnsafeMutablePointer<CChar>?
    let runtime = axton_mobile_runtime_open(request, wakeCallback, context, &error)
    return (runtime, Self.take(error))
  }

  func submit(_ runtime: UInt64, _ message: String) -> String? {
    var error: UnsafeMutablePointer<CChar>?
    let status = axton_mobile_runtime_submit(runtime, message, &error)
    let refusal = Self.take(error)
    return status == 0 ? nil : (refusal ?? "runtime submit failed")
  }

  func drain(_ runtime: UInt64) -> String {
    Self.take(axton_mobile_runtime_drain(runtime)) ?? "[]"
  }

  func detach(_ runtime: UInt64) {
    axton_mobile_runtime_detach(runtime)
  }

  static func configureApplicationData(_ path: String) -> String? {
    var error: UnsafeMutablePointer<CChar>?
    let status = axton_mobile_runtime_configure_application_data(path, &error)
    let message = take(error)
    return status == 0 ? nil : (message ?? "configure application data failed")
  }
}
