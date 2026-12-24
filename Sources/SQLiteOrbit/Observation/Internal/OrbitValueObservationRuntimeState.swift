/// Whether a subscriber is still subscribed, shared by every copy of it.
///
/// A publication takes its recipients from the registry and a scheduler can run their callbacks
/// long afterwards, so cancellation has to be recognized again at the moment a callback would run.
final class OrbitValueObservationSubscriberLifetime: Sendable {
  private let isCancelled = Lock(false)

  var isSubscribed: Bool { self.isCancelled.withLock { !$0 } }

  func cancel() {
    self.isCancelled.withLock { $0 = true }
  }
}

struct OrbitValueObservationSubscriber<Value: Sendable>: Sendable {
  let lifetime = OrbitValueObservationSubscriberLifetime()
  let scheduler: any OrbitValueObservationScheduler
  let onError: @Sendable (any Error) -> Void
  let onUpdate: @Sendable (OrbitValueObservationUpdate<Value>) -> Void

  func receive(
    _ event: OrbitValueObservationPublicationEvent<Value>,
    from isolation: isolated (any Actor)?
  ) {
    guard self.lifetime.isSubscribed else { return }
    self.scheduler.schedule(from: isolation) {
      [lifetime, onError, onUpdate] in
      guard lifetime.isSubscribed else { return }
      switch event {
      case .noEmission(let source):
        onUpdate(.noEmission(source: source))
      case .outcome(.success(let change)):
        onUpdate(.emitted(change))
      case .outcome(.failure(let error)):
        onError(error)
      }
    }
  }
}

enum OrbitValueObservationPublicationEvent<Value: Sendable>: Sendable {
  case noEmission(source: OrbitValueObservationSource)
  case outcome(Result<OrbitValueObservationChange<Value>, any Error>)
}

struct OrbitValueObservationPublication<Value: Sendable>: Sendable {
  let event: OrbitValueObservationPublicationEvent<Value>
  let subscribers: [OrbitValueObservationSubscriber<Value>]
}

/// A fetch a coordinator handed out: the revision it was issued at, which tells whether it is
/// still current when it completes, and the source its value is reported with.
struct OrbitValueObservationFetchRequest: Sendable {
  let revision: UInt64
  let source: OrbitValueObservationSource
}

struct OrbitValueObservationReadCoordinator: Sendable {
  private(set) var initialFetchCompleted = false
  /// Counts the invalidations raised so far, so that a refetch controller's caller can tell
  /// whether anything new arrived while the controller ran.
  private(set) var revision: UInt64 = 0
  private var readIsInFlight = false
  private var requiredSource: OrbitValueObservationSource?

  var hasPendingFetch: Bool { requiredSource != nil && !readIsInFlight }

  mutating func completeInitialFetch() {
    self.initialFetchCompleted = true
  }

  mutating func requireInitial() -> Bool {
    guard !initialFetchCompleted, !readIsInFlight, requiredSource == nil else { return false }
    requiredSource = .initial
    return true
  }

  mutating func requireInitialRead() -> OrbitValueObservationFetchRequest? {
    requireInitial() ? takeRequestIfPossible() : nil
  }

  mutating func require(source: OrbitValueObservationSource) {
    revision &+= 1
    requiredSource = source
  }

  mutating func requireRead(source: OrbitValueObservationSource)
    -> OrbitValueObservationFetchRequest?
  {
    require(source: source)
    return takeRequestIfPossible()
  }

  mutating func discardInFlightRead() {
    self.revision &+= 1
  }

  mutating func supersedePendingRead() {
    self.revision &+= 1
    requiredSource = nil
  }

  mutating func completeRead(_ request: OrbitValueObservationFetchRequest) -> Bool {
    self.readIsInFlight = false
    return isCurrent(request)
  }

  mutating func takeRequestIfPossible() -> OrbitValueObservationFetchRequest? {
    guard let request = beginFetch() else { return nil }
    requiredSource = nil
    return request
  }

  mutating func beginFetch() -> OrbitValueObservationFetchRequest? {
    guard let requiredSource, !readIsInFlight else { return nil }
    readIsInFlight = true
    return OrbitValueObservationFetchRequest(revision: revision, source: requiredSource)
  }

  func isCurrent(_ request: OrbitValueObservationFetchRequest) -> Bool {
    request.revision == revision
  }

  mutating func finishFetch(published: Bool) {
    readIsInFlight = false
    if published { requiredSource = nil }
  }
}

struct OrbitValueObservationSubscriberRegistry<Value: Sendable>: Sendable {
  typealias Registration = Result<
    (
      identifier: UInt64,
      latest: OrbitValueObservationChange<Value>?,
      noEmissionSource: OrbitValueObservationSource?,
      isFirstEver: Bool
    ), any Error
  >

  private var subscribers = IdentifiedRegistry<OrbitValueObservationSubscriber<Value>>()
  private var didStart = false
  private var latest: OrbitValueObservationChange<Value>?
  private var noEmissionSource: OrbitValueObservationSource?

  private(set) var terminalError: (any Error)?

  mutating func add(_ subscriber: OrbitValueObservationSubscriber<Value>) -> Registration {
    if let terminalError = self.terminalError { return .failure(terminalError) }
    let isFirstEver = !self.didStart
    self.didStart = true
    return .success(
      (
        identifier: self.subscribers.insert(subscriber),
        latest: self.latest,
        noEmissionSource: self.noEmissionSource,
        isFirstEver: isFirstEver
      )
    )
  }

  /// Unsubscribes a subscriber, so that a publication already on its way to it is dropped.
  ///
  /// - Returns: Whether that left the observation with no subscribers at all.
  mutating func remove(_ identifier: UInt64) -> Bool {
    guard let subscriber = self.subscribers.removeValue(identifier) else { return false }
    subscriber.lifetime.cancel()
    return self.subscribers.isEmpty
  }

  mutating func publish(
    _ change: OrbitValueObservationChange<Value>
  ) -> [OrbitValueObservationSubscriber<Value>] {
    self.latest = change
    self.noEmissionSource = nil
    return self.subscribers.all
  }

  mutating func publishNoEmission(
    source: OrbitValueObservationSource
  ) -> [OrbitValueObservationSubscriber<Value>] {
    if latest == nil { noEmissionSource = source }
    return subscribers.all
  }

  mutating func fail(_ error: any Error) -> [OrbitValueObservationSubscriber<Value>] {
    self.terminalError = error
    return self.subscribers.removeAll()
  }
}

typealias OrbitValueObservationDeliveryQueue<Value: Sendable> =
  DeliveryQueue<OrbitValueObservationPublication<Value>>

/// The first caller to enqueue starts delivery. It keeps that responsibility until the queue
/// is empty, including items enqueued by a callback during delivery.
struct DeliveryQueue<Element: Sendable>: Sendable {
  private var pending: [Element] = []
  private var isDelivering = false

  mutating func enqueue(_ element: Element) -> Bool {
    pending.append(element)
    guard !isDelivering else { return false }
    isDelivering = true
    return true
  }

  mutating func next() -> Element? {
    guard !pending.isEmpty else {
      isDelivering = false
      return nil
    }
    return pending.removeFirst()
  }
}

/// The region an observation has registered with its database, and, for each fetch in flight, the
/// part of it the database has honored since the fetch began.
///
/// A database may skip commits outside the registered region, so a fetch that read beyond its
/// floor may have missed a commit made after its snapshot. The region is kept conservatively: an
/// update that narrows it counts as soon as it is decided, since the database may honor it at any
/// moment, and one that widens it counts only once the database has applied it.
struct OrbitValueObservationAdvertisement: Sendable {
  private(set) var region: OrbitDatabaseRegion
  private var floors = [UInt64: OrbitDatabaseRegion]()
  private var nextFetch: UInt64 = 0

  init(region: OrbitDatabaseRegion) {
    self.region = region
  }

  /// Starts tracking a fetch, which must happen before its snapshot.
  mutating func beginFetch() -> UInt64 {
    defer { nextFetch &+= 1 }
    floors[nextFetch] = region
    return nextFetch
  }

  /// Stops tracking a fetch, returning the region honored for all of its duration.
  mutating func endFetch(_ fetch: UInt64) -> OrbitDatabaseRegion {
    floors.removeValue(forKey: fetch) ?? .empty
  }

  /// Decides to register `target`, returning it, or `nil` if it is registered already.
  mutating func beginUpdate(to target: OrbitDatabaseRegion) -> OrbitDatabaseRegion? {
    guard target != region else { return nil }
    region.formIntersection(target)
    for fetch in floors.keys {
      floors[fetch]?.formIntersection(target)
    }
    return target
  }

  /// Records that the database applied `target`.
  mutating func finishUpdate(to target: OrbitDatabaseRegion) {
    region = target
  }
}
