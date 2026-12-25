#if canImport(Observation)
  import Observation
#endif

struct ExternalCapture<Output: Sendable>: Sendable {
  let output: Output
  let dependencies: ExternalDependencies?
}

/// Captures the observable properties read by each fetch and keeps the accepted fetch's
/// dependencies active. A dependency change invalidates the observation once.
struct ExternalTracking: ~Copyable, Sendable {
  private let activeDependencies = Lock<ExternalDependencies?>(nil)

  func capture<Output: Sendable>(
    _ fetch: () throws -> Output,
    onChange: @escaping @Sendable () -> Void
  ) throws -> ExternalCapture<Output> {
    #if canImport(Observation)
      if #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) {
        // Mutating this extra dependency consumes the one-shot registrations on cancellation.
        let cancellation = ObservationToken()
        let dependencies = ExternalDependencies(
          onDetach: { cancellation.withMutation {} },
          onChange: onChange
        )
        let accesses = ExternalAccessRecorder()
        let result = withObservationTracking {
          accesses.recording {
            cancellation.access()
            return Result { try fetch() }
          }
        } onChange: { [weak dependencies] in
          dependencies?.didChange()
        }

        // A revision check catches mutations between registering access and reading the value.
        if !accesses.areCurrent { dependencies.didChange() }
        return ExternalCapture(output: try result.get(), dependencies: dependencies)
      }
    #endif
    return ExternalCapture(output: try fetch(), dependencies: nil)
  }

  /// Makes a fetch's captured dependencies authoritative, replacing those from the previous fetch.
  /// Returns false when a dependency changed before the fetch could be accepted.
  func accept(_ dependencies: ExternalDependencies?) -> Bool {
    guard let dependencies else { return true }
    guard dependencies.activate() else {
      dependencies.cancel()
      return false
    }
    let previous = activeDependencies.withLock { active in
      defer { active = dependencies }
      return active
    }
    previous?.cancel()
    return true
  }

  func stop() {
    activeDependencies.withLock { $0.take() }?.cancel()
  }

  deinit { stop() }
}

/// The one-shot dependency set captured by a single fetch.
final class ExternalDependencies: Sendable {
  // A change can invalidate a capture before activation. Cancellation is always final.
  private enum Phase: Comparable, Sendable {
    case captured
    case active
    case invalidated
    case cancelled
  }

  private let phase = Lock(Phase.captured)
  private let onDetach: @Sendable () -> Void
  private let onChange: @Sendable () -> Void

  init(
    onDetach: @escaping @Sendable () -> Void,
    onChange: @escaping @Sendable () -> Void
  ) {
    self.onDetach = onDetach
    self.onChange = onChange
  }

  private func advance(to next: Phase) -> Bool {
    phase.withLock { phase in
      guard phase < next else { return false }
      phase = next
      return true
    }
  }

  func activate() -> Bool { advance(to: .active) }

  func didChange() {
    if advance(to: .invalidated) { onChange() }
  }

  func cancel() {
    if advance(to: .cancelled) { onDetach() }
  }

  deinit { cancel() }
}

// MARK: - Detecting mutations during OrbitExternalValue reads

final class ExternalAccessRecorder: Sendable {
  @TaskLocal private static var current: ExternalAccessRecorder?

  private let checks = Lock<[@Sendable () -> Bool]>([])

  func recording<Result>(_ operation: () throws -> Result) rethrows -> Result {
    try Self.$current.withValue(self, operation: operation)
  }

  static func record(_ makeCheck: () -> @Sendable () -> Bool) {
    guard let recorder = current else { return }
    let check = makeCheck()
    recorder.checks.withLock { $0.append(check) }
  }

  var areCurrent: Bool {
    checks.withLock { $0 }.allSatisfy { $0() }
  }
}
