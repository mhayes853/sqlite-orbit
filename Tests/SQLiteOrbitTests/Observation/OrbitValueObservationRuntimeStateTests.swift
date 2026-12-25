import Testing

@testable import SQLiteOrbit

@Suite
struct OrbitValueObservationReadCoordinatorTests {
  @Test
  func aBurstOfInvalidationsCoalescesIntoOneFollowUpRead() throws {
    var coordinator = OrbitValueObservationReadCoordinator()
    let requested = coordinator.requireInitial()
    try #require(requested)
    let issued = coordinator.beginFetch()
    let initial = try #require(issued)

    // Nothing else can start while a read is in flight.
    for origin in [OrbitDatabaseTransactionOrigin.local, .external, .external] {
      coordinator.require(source: .transaction(origin))
      let concurrent = coordinator.beginFetch()
      #expect(concurrent == nil)
    }

    #expect(!coordinator.isCurrent(initial))
    coordinator.finishFetch(published: false)
    let reissued = coordinator.beginFetch()
    let followUp = try #require(reissued)
    #expect(followUp.source == .transaction(.external))
    #expect(coordinator.isCurrent(followUp))
    coordinator.finishFetch(published: true)
    let remaining = coordinator.beginFetch()
    #expect(remaining == nil)
  }

  @Test
  func aLocalFetchSupersedesTheReadItRacedWith() throws {
    var coordinator = OrbitValueObservationReadCoordinator()
    coordinator.require(source: .transaction(.external))
    let issued = coordinator.beginFetch()
    let external = try #require(issued)

    // A fetch inside a committing transaction covers the earlier external commit.
    coordinator.supersedePendingRead()
    #expect(!coordinator.isCurrent(external))
    coordinator.finishFetch(published: false)
    let followUp = coordinator.beginFetch()
    #expect(followUp == nil)
  }
}

@Suite
struct OrbitValueObservationSubscriberRegistryTests {
  private func subscriber(
    onChange: @escaping @Sendable (OrbitValueObservationChange<Int>) -> Void = { _ in }
  ) -> OrbitValueObservationSubscriber<Int> {
    OrbitValueObservationSubscriber(
      scheduler: OrbitImmediateValueObservationScheduler(),
      onError: { _ in },
      onUpdate: { update in
        if case .emitted(let change) = update { onChange(change) }
      }
    )
  }

  @Test
  func aSubscriberRegisteringDuringAPublicationIsCaughtUpExactlyOnce() throws {
    var registry = OrbitValueObservationSubscriberRegistry<Int>()
    let early = TestRecorder<Int>()
    let late = TestRecorder<Int>()

    let first = try registry.add(subscriber { early.append($0.value) }).get()
    #expect(first.isFirstEver)
    #expect(first.latest == nil)

    let change = OrbitValueObservationChange(value: 1, source: .initial)
    let owed = registry.publish(change)

    // A subscriber that arrives after the publication is captured but before it is delivered is
    // caught up through its registration instead, so it must not also be in `owed`.
    let lateSubscriber = subscriber { change in late.append(change.value) }
    let registration = try registry.add(lateSubscriber).get()
    #expect(!registration.isFirstEver)
    #expect(owed.count == 1)

    for subscriber in owed { subscriber.receive(.outcome(.success(change)), from: nil) }
    lateSubscriber.receive(.outcome(.success(try #require(registration.latest))), from: nil)

    #expect(early.values == [1])
    #expect(late.values == [1])
  }

  @Test
  func failingOwesTheCurrentSubscribersAndRefusesLaterOnes() {
    var registry = OrbitValueObservationSubscriberRegistry<Int>()
    let registration = registry.add(subscriber())
    guard case .success = registration else {
      Issue.record("the first subscriber was refused")
      return
    }

    let owed = registry.fail(TestError())
    #expect(owed.count == 1)

    let refused = registry.add(subscriber())
    guard case .failure(let error) = refused else {
      Issue.record("a subscriber was admitted after the observation failed")
      return
    }
    #expect(error is TestError)

    // The failed subscribers were released, so a later publication owes nobody.
    let stillOwed = registry.publish(OrbitValueObservationChange(value: 1, source: .initial))
    #expect(stillOwed.isEmpty)
  }

  @Test
  func removalReportsOnlyTheDepartureThatEmptiesTheRegistry() {
    var registry = OrbitValueObservationSubscriberRegistry<Int>()
    let firstRegistration = registry.add(subscriber())
    let secondRegistration = registry.add(subscriber())
    guard
      case .success(let first) = firstRegistration,
      case .success(let second) = secondRegistration
    else {
      Issue.record("a subscriber was refused")
      return
    }

    let afterFirst = registry.remove(first.identifier)
    let afterSecond = registry.remove(second.identifier)
    // A subscription cancelled twice is still one departure.
    let afterRepeat = registry.remove(second.identifier)
    #expect(!afterFirst)
    #expect(afterSecond)
    #expect(!afterRepeat)
  }
}

@Suite
struct OrbitValueObservationDeliveryQueueTests {
  private func publication(_ value: Int) -> OrbitValueObservationPublication<Int> {
    OrbitValueObservationPublication(
      event: .outcome(.success(OrbitValueObservationChange(value: value, source: .initial))),
      subscribers: []
    )
  }

  private func value(of publication: OrbitValueObservationPublication<Int>?) -> Int? {
    guard case .outcome(.success(let change)) = publication?.event else { return nil }
    return change.value
  }

  @Test
  func theQueueHasOneDrainerAndDeliversInOrder() {
    var queue = OrbitValueObservationDeliveryQueue<Int>()
    let firstCallerDrains = queue.enqueue(publication(1))
    let secondCallerDrains = queue.enqueue(publication(2))

    let first = value(of: queue.next())
    let second = value(of: queue.next())
    let exhausted = queue.next()
    #expect(firstCallerDrains)
    #expect(!secondCallerDrains)
    #expect(first == 1)
    #expect(second == 2)
    #expect(exhausted == nil)
    let nextCallerDrains = queue.enqueue(publication(3))
    #expect(nextCallerDrains)
  }
}
