/// A cancellable registration: a value observation, a transaction observer, or a handler on an
/// interprocess transport.
///
/// Copies share the same cancellation state. The cancellation closure runs at most once, either
/// when ``cancel()`` is first called or when the final copy is released — so holding onto the
/// value returned by a `subscribe` method is what keeps the registration alive.
///
/// ```swift
/// let subscription = try OrbitValueObservation
///   .tracking { try $0.fetchOne("SELECT count(*) FROM reminders") { $0[0].integerValue } }
///   .subscribe(to: database, onError: log) { change in counts.append(change.value) }
/// // ...
/// subscription.cancel()
/// ```
public struct OrbitSubscription: Sendable {
  private let storage: Storage

  /// Creates a subscription that invokes `onCancel` when cancelled.
  ///
  /// ```swift
  /// func subscribe(to identifier: OrbitDatabaseIdentifier) -> OrbitSubscription {
  ///   let token = register(identifier)
  ///   return OrbitSubscription { unregister(token) }
  /// }
  /// ```
  ///
  /// - Parameter onCancel: Runs once, when the subscription is cancelled or fully released.
  public init(onCancel: @escaping @Sendable () -> Void) {
    self.storage = Storage(onCancel: onCancel)
  }

  /// Cancels the subscription. Subsequent calls have no effect.
  public func cancel() {
    self.storage.cancel()
  }

  private final class Storage: Sendable {
    private let onCancel: Lock<(@Sendable () -> Void)?>

    init(onCancel: @escaping @Sendable () -> Void) {
      self.onCancel = Lock(onCancel)
    }

    deinit { self.cancel() }

    func cancel() {
      let action = self.onCancel.withLock { action in
        defer { action = nil }
        return action
      }
      action?()
    }
  }
}

struct IdentifiedRegistry<Value: Sendable>: Sendable {
  private var nextIdentifier: UInt64 = 0
  private var values = [UInt64: Value]()

  var isEmpty: Bool { self.values.isEmpty }
  var all: [Value] { Array(self.values.values) }

  mutating func insert(_ value: Value) -> UInt64 {
    defer { self.nextIdentifier &+= 1 }
    self.values[self.nextIdentifier] = value
    return self.nextIdentifier
  }

  @discardableResult
  mutating func remove(_ identifier: UInt64) -> Bool {
    self.removeValue(identifier) != nil
  }

  @discardableResult
  mutating func removeValue(_ identifier: UInt64) -> Value? {
    self.values.removeValue(forKey: identifier)
  }

  mutating func removeAll() -> [Value] {
    defer { self.values.removeAll() }
    return self.all
  }
}

struct KeyedHandlerRegistry<Key: Hashable & Sendable, Handler: Sendable>: Sendable {
  private var nextIdentifier: UInt64 = 0
  private var groups = [Key: [UInt64: Handler]]()

  var keys: [Key] { Array(self.groups.keys) }

  func handlers(for key: Key) -> [Handler] {
    self.groups[key].map { Array($0.values) } ?? []
  }

  func identifiers(for key: Key) -> [UInt64] { self.groups[key].map { Array($0.keys) } ?? [] }

  func handler(_ identifier: UInt64, for key: Key) -> Handler? { self.groups[key]?[identifier] }

  func contains(_ key: Key) -> Bool { self.groups[key] != nil }

  /// Changes a handler in place.
  ///
  /// - Parameters:
  ///   - identifier: The handler to change.
  ///   - key: The key it was inserted for.
  ///   - body: Changes the handler.
  /// - Returns: Whether the handler was still registered.
  @discardableResult
  mutating func update(
    _ identifier: UInt64,
    for key: Key,
    _ body: (inout Handler) -> Void
  ) -> Bool {
    guard var handler = self.groups[key]?[identifier] else { return false }
    body(&handler)
    self.groups[key]?[identifier] = handler
    return true
  }

  mutating func insert(
    _ handler: Handler,
    for key: Key
  ) -> (identifier: UInt64, isFirstForKey: Bool) {
    let isFirstForKey = self.groups[key] == nil
    let identifier = self.nextIdentifier
    self.nextIdentifier &+= 1
    self.groups[key, default: [:]][identifier] = handler
    return (identifier, isFirstForKey)
  }

  /// Removes a handler.
  ///
  /// - Parameters:
  ///   - identifier: The handler to remove.
  ///   - key: The key it was inserted for.
  /// - Returns: Whether a handler was removed, and whether it was the key's last, which is when
  ///   the key leaves the registry.
  @discardableResult
  mutating func remove(
    _ identifier: UInt64,
    for key: Key
  ) -> (didRemove: Bool, isLastForKey: Bool) {
    guard var group = self.groups[key], group.removeValue(forKey: identifier) != nil else {
      return (false, false)
    }
    guard group.isEmpty else {
      self.groups[key] = group
      return (true, false)
    }
    self.groups.removeValue(forKey: key)
    return (true, true)
  }

  mutating func removeAll() -> [Key] {
    defer { self.groups.removeAll() }
    return self.keys
  }
}
