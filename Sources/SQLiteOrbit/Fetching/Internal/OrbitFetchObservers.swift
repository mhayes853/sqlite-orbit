#if canImport(Observation)
  import Observation
#endif
#if canImport(SwiftUI)
  import SwiftUI
#endif

/// Everything watching one part of a fetch property's state: the Observation framework, handlers
/// registered by hand, and a SwiftUI view on a platform without the Observation framework.
final class OrbitFetchObservers: Sendable {
  private struct State {
    var handlers = IdentifiedRegistry<@Sendable () -> Void>()
    var redraw: (@Sendable () -> Void)?
  }

  private let state = Lock(State())
  // Observation arrived after the platforms this package supports, so its registrar is behind a
  // token that only exists where the framework does. Without it, reads and mutations are ordinary
  // ones, and a property keeps working with no automatic invalidation.
  #if canImport(Observation)
    private let token: (any Sendable)?
  #endif

  init() {
    #if canImport(Observation)
      if #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) {
        self.token = Token()
      } else {
        self.token = nil
      }
    #endif
  }

  /// Whether nothing asked to be notified. Scopes tracked by the Observation framework do not
  /// count.
  var isEmpty: Bool { state.withLock { $0.handlers.isEmpty && $0.redraw == nil } }

  /// Records that the current tracked scope, if any, read the state.
  func access() {
    #if canImport(Observation)
      guard
        #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *),
        let token = self.token as? Token
      else { return }
      token.registrar.access(token, keyPath: \.field)
    #endif
  }

  /// Runs `mutation`, telling every tracked scope that read the state that it changed. Handlers
  /// are left for ``notify()``.
  ///
  /// - Parameter mutation: The change to perform.
  /// - Returns: Whatever `mutation` returns.
  func withMutation<Result>(_ mutation: () throws -> Result) rethrows -> Result {
    #if canImport(Observation)
      guard
        #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *),
        let token = self.token as? Token
      else { return try mutation() }
      return try token.registrar.withMutation(of: token, keyPath: \.field, mutation)
    #else
      return try mutation()
    #endif
  }

  /// Registers `handler` to run after each change, wherever the change was published.
  ///
  /// - Returns: A subscription that unregisters `handler` when cancelled or released.
  func add(_ handler: @escaping @Sendable () -> Void) -> OrbitSubscription {
    let identifier = state.withLock { $0.handlers.insert(handler) }
    return OrbitSubscription { [weak self] in
      _ = self?.state.withLock { $0.handlers.remove(identifier) }
    }
  }

  func notify() {
    let (handlers, redraw) = state.withLock { ($0.handlers.all, $0.redraw) }
    for handler in handlers { handler() }
    redraw?()
  }

  #if canImport(SwiftUI)
    /// Redraws a SwiftUI view after each change, replacing the view redrawn until now.
    ///
    /// Only a platform without the Observation framework needs this. Elsewhere, reading the state
    /// from a view body is enough.
    ///
    /// - Parameter generation: A counter stored in the view, bumped once per change.
    func redraw(bumping generation: SwiftUI.State<Int>) {
      // Reading the state is what enrolls the view in its changes.
      _ = generation.wrappedValue
      // `State` is not `Sendable`, and the closure that bumps it can be called from anywhere.
      // Bumping it on the main actor is what makes carrying it there safe, which is a fact about
      // this one closure rather than about `State`.
      nonisolated(unsafe) let generation = generation
      let redraw: @Sendable () -> Void = {
        Task { @MainActor in generation.wrappedValue &+= 1 }
      }
      state.withLock { $0.redraw = redraw }
    }
  #endif
}

#if canImport(Observation)
  /// The observed subject standing in for one part of a property's state.
  ///
  /// Its `field` is never read for its value: the registrar only needs a key path to identify what
  /// was accessed.
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  private final class Token: Observable, Sendable {
    let registrar = ObservationRegistrar()

    var field: Int { 0 }
  }
#endif
