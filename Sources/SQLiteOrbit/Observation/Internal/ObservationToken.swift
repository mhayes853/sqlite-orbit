#if canImport(Observation)
  import Observation

  /// A single observable dependency for state stored outside the registrar.
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  final class ObservationToken: Observable, Sendable {
    private let registrar = ObservationRegistrar()
    private var value: Void { () }

    func access() {
      registrar.access(self, keyPath: \.value)
    }

    func withMutation<Result>(_ mutation: () throws -> Result) rethrows -> Result {
      try registrar.withMutation(of: self, keyPath: \.value, mutation)
    }
  }
#endif
