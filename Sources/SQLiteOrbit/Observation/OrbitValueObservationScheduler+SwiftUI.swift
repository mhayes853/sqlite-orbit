#if canImport(SwiftUI)
  import SwiftUI

  /// A main-actor observation scheduler that delivers scheduled callbacks inside a SwiftUI
  /// transaction.
  ///
  /// ```swift
  /// try OrbitValueObservation
  ///   .tracking { try Reminder.all.fetchAll($0) }
  ///   .subscribe(to: database, scheduling: .transaction(Transaction(animation: .snappy))) { _ in
  ///   } onChange: { @MainActor change in reminders = change.value }
  /// ```
  public struct OrbitTransactionValueObservationScheduler<
    Base: OrbitValueObservationMainActorScheduler
  >: OrbitValueObservationMainActorScheduler {
    @MainActor
    private final class Storage {
      let transaction: Transaction

      init(transaction: Transaction) {
        self.transaction = transaction
      }
    }

    private let base: Base
    private let storage: Storage

    /// Wraps `base` so that the callbacks it schedules run inside `transaction`.
    ///
    /// - Parameters:
    ///   - base: The main-actor scheduler that decides where callbacks run.
    ///   - transaction: The SwiftUI transaction each scheduled callback runs inside.
    @MainActor
    fileprivate init(base: Base, transaction: Transaction) {
      self.base = base
      self.storage = Storage(transaction: transaction)
    }

    /// Defers to the base scheduler.
    ///
    /// - Parameter isolation: The actor subscription was started from, if any.
    /// - Returns: Whether the initial value should be produced before subscription returns.
    public func immediateInitialValue(
      from isolation: isolated (any Actor)?
    ) -> Bool {
      base.immediateInitialValue(from: isolation)
    }

    /// Runs `action` inside this scheduler's transaction, wherever the base scheduler runs it.
    ///
    /// - Parameters:
    ///   - isolation: The actor the observation is publishing from, if any.
    ///   - action: The callback to run.
    public func schedule(
      from isolation: isolated (any Actor)?,
      _ action: @escaping @Sendable () -> Void
    ) {
      base.schedule(from: isolation) { [storage] in
        MainActor.assumeIsolated {
          withTransaction(storage.transaction) {
            action()
          }
        }
      }
    }
  }

  extension OrbitValueObservationMainActorScheduler {
    /// Delivers scheduled callbacks inside `transaction`.
    ///
    /// An immediate initial callback bypasses the transaction.
    ///
    /// ```swift
    /// let scheduler = OrbitMainActorValueObservationScheduler.mainActor
    ///   .transaction(Transaction(animation: .easeInOut))
    /// ```
    ///
    /// - Parameter transaction: The SwiftUI transaction each scheduled callback runs inside.
    /// - Returns: A scheduler that wraps this one's deliveries in `transaction`.
    @MainActor
    public func transaction(
      _ transaction: Transaction
    ) -> OrbitTransactionValueObservationScheduler<Self> {
      OrbitTransactionValueObservationScheduler(base: self, transaction: transaction)
    }

    /// Delivers scheduled callbacks with `animation`.
    ///
    /// An immediate initial callback is not animated.
    ///
    /// ```swift
    /// try observation.subscribe(to: database, scheduling: .mainActor.animation()) { _ in
    /// } onChange: { @MainActor change in reminders = change.value }
    /// ```
    ///
    /// - Parameter animation: The animation applied to each scheduled callback.
    /// - Returns: A scheduler that animates this one's deliveries.
    public func animation(
      _ animation: Animation? = .default
    ) -> OrbitAnimatedValueObservationScheduler<Self> {
      OrbitAnimatedValueObservationScheduler(base: self, animation: animation)
    }
  }

  extension OrbitValueObservationScheduler
  where Self == OrbitTransactionValueObservationScheduler<OrbitMainActorValueObservationScheduler> {
    /// Delivers callbacks on the main actor inside `transaction`.
    ///
    /// This is ``OrbitValueObservationScheduler/mainActor`` followed by
    /// ``OrbitValueObservationMainActorScheduler/transaction(_:)``, spelled so that it can be
    /// written with a leading dot wherever a scheduler is expected. An immediate initial callback
    /// bypasses the transaction.
    ///
    /// ```swift
    /// try await $reminders.load(query, scheduler: .transaction(Transaction(animation: .snappy)))
    /// ```
    ///
    /// - Parameter transaction: The SwiftUI transaction each scheduled callback runs inside.
    /// - Returns: A main-actor scheduler that wraps its deliveries in `transaction`.
    @MainActor
    public static func transaction(_ transaction: Transaction) -> Self {
      OrbitMainActorValueObservationScheduler.mainActor.transaction(transaction)
    }
  }

  extension OrbitValueObservationScheduler
  where Self == OrbitAnimatedValueObservationScheduler<OrbitMainActorValueObservationScheduler> {
    /// Delivers callbacks on the main actor with `animation`.
    ///
    /// This is ``OrbitValueObservationScheduler/mainActor`` followed by
    /// ``OrbitValueObservationMainActorScheduler/animation(_:)``, spelled so that it can be
    /// written with a leading dot wherever a scheduler is expected. An immediate initial callback
    /// is not animated.
    ///
    /// ```swift
    /// @FetchAll(Reminder.all, scheduler: .animation(.bouncy)) var reminders
    /// ```
    ///
    /// - Parameter animation: The animation applied to each scheduled callback.
    /// - Returns: A main-actor scheduler that animates its deliveries.
    public static func animation(_ animation: Animation? = .default) -> Self {
      OrbitMainActorValueObservationScheduler.mainActor.animation(animation)
    }
  }

  /// A main-actor scheduler that applies an animation to scheduled callbacks.
  ///
  /// Initial timing follows the base scheduler; an immediate initial value is not animated.
  ///
  /// ```swift
  /// @FetchAll(Reminder.all, scheduler: .animation(.bouncy)) var reminders
  /// ```
  public struct OrbitAnimatedValueObservationScheduler<
    Base: OrbitValueObservationMainActorScheduler
  >:
    OrbitValueObservationMainActorScheduler
  {
    private let base: Base
    private let animation: Animation?

    public init(base: Base, animation: Animation? = .default) {
      self.base = base
      self.animation = animation
    }

    public func immediateInitialValue(from isolation: isolated (any Actor)?) -> Bool {
      base.immediateInitialValue(from: isolation)
    }

    public func schedule(
      from isolation: isolated (any Actor)?,
      _ action: @escaping @Sendable () -> Void
    ) {
      base.schedule(from: isolation) { [animation] in
        MainActor.assumeIsolated { withAnimation(animation, action) }
      }
    }
  }

  extension OrbitAnimatedValueObservationScheduler: Equatable where Base: Equatable {}

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension OrbitAnimatedValueObservationScheduler: Hashable where Base: Hashable {}

#endif
