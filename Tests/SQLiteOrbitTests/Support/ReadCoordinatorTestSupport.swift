@testable import SQLiteOrbit

// The steps an observation takes a read through, spelled as the read coordinator's tests drive
// them: a read is issued as soon as it is required, and is published only if it is still current.
extension OrbitValueObservationReadCoordinator {
  mutating func requireInitialRead() -> OrbitValueObservationFetchRequest? {
    requireInitial() ? takeRequestIfPossible() : nil
  }

  mutating func requireRead(
    source: OrbitValueObservationSource
  ) -> OrbitValueObservationFetchRequest? {
    require(source: source)
    return takeRequestIfPossible()
  }

  mutating func takeRequestIfPossible() -> OrbitValueObservationFetchRequest? {
    beginFetch()
  }

  /// Ends a read, returning whether it was current and so satisfied the requirement.
  mutating func completeRead(_ request: OrbitValueObservationFetchRequest) -> Bool {
    let isCurrent = isCurrent(request)
    finishFetch(published: isCurrent)
    return isCurrent
  }

  /// Invalidates the read in flight without requiring or satisfying anything.
  mutating func discardInFlightRead() {
    revision &+= 1
  }
}
