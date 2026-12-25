/// Reuses live observation definitions for equal requests. The observation owns its runtimes,
/// sharing each database's reads while subscribers independently choose callback scheduling.
final class OrbitFetchObservationRegistry: Sendable {
  static let shared = OrbitFetchObservationRegistry()

  private struct WeakObservation: Sendable {
    let value: @Sendable () -> (any Sendable)?
    let entry: ObjectIdentifier
  }

  private final class Entry: Sendable {
    let id: OrbitFetchObservationIdentity

    init(id: OrbitFetchObservationIdentity) { self.id = id }

    deinit { OrbitFetchObservationRegistry.shared.forget(id, entry: ObjectIdentifier(self)) }
  }

  private let observations = Lock<[OrbitFetchObservationIdentity: WeakObservation]>([:])

  func observation<Request: OrbitFetchKeyRequest>(
    for request: Request
  ) -> OrbitValueObservation<Request.Value> {
    let id = OrbitFetchObservationIdentity(request)
    return observations.withLock { observations in
      if let existing = observations[id]?.value() as? OrbitValueObservation<Request.Value> {
        return existing
      }
      // Made under the lock, so it is always the one kept: releasing an unused one would forget
      // its entry, which takes this lock.
      let entry = Entry(id: id)
      let observation = OrbitValueObservation.tracking { [entry] transaction in
        try withExtendedLifetime(entry) { try request.fetch(transaction) }
      }
      let weakCopy = observation.weakCopy
      observations[id] = WeakObservation(value: { weakCopy() }, entry: ObjectIdentifier(entry))
      return observation
    }
  }

  func holdsObservation(for source: OrbitFetchSourceID) -> Bool {
    let lookup = observations.withLock { $0[source.identity]?.value }
    return lookup?() != nil
  }

  private func forget(_ id: OrbitFetchObservationIdentity, entry: ObjectIdentifier) {
    observations.withLock { observations in
      guard observations[id]?.entry == entry else { return }
      observations.removeValue(forKey: id)
    }
  }
}
