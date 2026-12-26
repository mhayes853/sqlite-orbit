/// A database IPC transport that delivers messages in-process, for testing and mocking.
///
/// Transports constructed against the same ``Network`` are peers, the way two
/// ``UnixDatagramIPCTransport``s pointed at the same coordination directory are peers:
/// each discovers the others' subscriptions and a broadcast reaches every peer but the sender.
/// Delivery calls a peer's handlers directly instead of going through any OS resource, so peers can
/// live in the same process and a test needs no filesystem or socket cleanup.
///
/// Delivery is filtered at the sender. Each peer advertises, for each database, the union of its
/// subscriptions' regions, and a commit is only delivered to the peers whose union it overlaps,
/// and within one of them only to the handlers whose own region it overlaps.
///
/// ```swift
/// let network = InMemoryIPCTransport.Network()
/// let database = OrbitIPCDatabase(
///   writer: try SQLitePool(path: .file(url)),
///   identifier: OrbitDatabaseIdentifier(rawValue: "reminders"),
///   transport: InMemoryIPCTransport(network: network)
/// )
/// let peer = InMemoryIPCTransport(network: network)
/// let subscription = try peer.subscribe(to: database.id) { _ in refresh() }
/// ```
public final class InMemoryIPCTransport: OrbitIPCTransport, Sendable {
  /// The medium that peer transports discover each other and exchange messages through.
  ///
  /// Construct one `Network` per simulated set of coordinating processes and hand it to every
  /// transport that should see the others' messages. Transports on different networks, or with no
  /// network in common, cannot see each other.
  ///
  /// ```swift
  /// let network = InMemoryIPCTransport.Network()
  /// let sender = InMemoryIPCTransport(network: network)
  /// let receiver = InMemoryIPCTransport(network: network)
  /// ```
  public final class Network: Sendable {
    private struct Registration: Sendable {
      weak var owner: (any AnyObject & Sendable)?
      var handler: OrbitIPCHandler
    }

    private let registrations = Lock(KeyedHandlerRegistry<OrbitDatabaseIdentifier, Registration>())

    /// Creates an empty network.
    public init() {}

    /// Registers a handler on behalf of `owner`, which never receives what it sends itself.
    func subscribe(
      _ owner: any AnyObject & Sendable,
      to databaseIdentifier: OrbitDatabaseIdentifier,
      region: OrbitDatabaseRegion,
      onMessage: @escaping @Sendable (OrbitIPCMessage) -> Void
    ) -> OrbitRegionSubscription {
      let handler = OrbitIPCHandler(region: region, onMessage: onMessage)
      let identifier = self.registrations.withLock {
        $0.insert(Registration(owner: owner, handler: handler), for: databaseIdentifier).identifier
      }
      return OrbitRegionSubscription(region: region) { region in
        _ = self.registrations.withLock {
          $0.update(identifier, for: databaseIdentifier) { $0.handler.region = region }
        }
      } onCancel: {
        _ = self.registrations.withLock { $0.remove(identifier, for: databaseIdentifier) }
      }
    }

    /// Calls every handler concerned with `message` but those of `sender`, on this thread.
    func send(_ message: OrbitIPCMessage, from sender: AnyObject) {
      let database = message.databaseIdentifier
      for identifier in self.registrations.withLock({ $0.identifiers(for: database) }) {
        // Looked up again just before its call, so that a handler an earlier one cancelled is not
        // called, and called without the lock, since it may subscribe, cancel, or send.
        guard
          let recipient = self.registrations.withLock({ $0.handler(identifier, for: database) }),
          recipient.owner !== sender, message.concerns(recipient.handler.region)
        else { continue }
        recipient.handler.onMessage(message)
      }
    }

    /// The union of the regions of `owner`'s handlers for a database, or `nil` if it has none.
    fileprivate func region(
      of owner: AnyObject,
      for databaseIdentifier: OrbitDatabaseIdentifier
    ) -> OrbitDatabaseRegion? {
      let owned = self.registrations.withLock {
        $0.handlers(for: databaseIdentifier).filter { $0.owner === owner }
      }
      return owned.isEmpty ? nil : owned.reduce(into: .empty) { $0.formUnion($1.handler.region) }
    }
  }

  private let network: Network
  // Serializes this transport's handlers the way a dedicated receive queue would.
  private let deliveryLock = Lock(())

  /// Creates a transport on `network`, or on a private network of its own if none is given.
  ///
  /// A transport created without an explicit network has no peers: pass the same `Network` to every
  /// transport that should discover this one.
  ///
  /// - Parameter network: The medium this transport discovers peers through.
  public init(network: Network = Network()) {
    self.network = network
  }

  /// Subscribes to messages concerning `databaseIdentifier` and `region`.
  ///
  /// The first subscription for a database makes this transport discoverable to its peers for that
  /// database, and cancelling the last one makes it undiscoverable again. A peer only sends this
  /// transport a commit that overlaps one of its subscriptions' regions, and updating a region
  /// changes what peers send before ``OrbitRegionSubscription/updateRegion(_:)`` returns.
  ///
  /// ```swift
  /// let subscription = try transport.subscribe(
  ///   to: database.id,
  ///   region: OrbitDatabaseRegion(Reminder.self)
  /// ) { _ in refreshReminders() }
  /// ```
  ///
  /// - Parameters:
  ///   - databaseIdentifier: The database whose messages to receive.
  ///   - region: The region whose commits to receive.
  ///   - onMessage: Receives each message concerning that database and region.
  /// - Returns: A subscription that stops delivery when cancelled or released, and through which
  ///   its region can change.
  public func subscribe(
    to databaseIdentifier: OrbitDatabaseIdentifier,
    region: OrbitDatabaseRegion,
    onMessage: @escaping @Sendable (OrbitIPCMessage) -> Void
  ) throws -> OrbitRegionSubscription {
    self.network.subscribe(self, to: databaseIdentifier, region: region) { [weak self] message in
      self?.deliveryLock.withLock { _ in onMessage(message) }
    }
  }

  /// The region this transport advertises to its peers for a database, or `nil` if it is not
  /// discoverable for that database.
  func advertisedRegion(for databaseIdentifier: OrbitDatabaseIdentifier) -> OrbitDatabaseRegion? {
    self.network.region(of: self, for: databaseIdentifier)
  }

  /// Delivers `message` to every peer on this transport's network concerned with it, but not to
  /// itself.
  ///
  /// Handlers run before this method returns, so a test can assert on what a peer received without
  /// waiting.
  ///
  /// ```swift
  /// try await transport.send(
  ///   .transactionDidCommit(.init(databaseIdentifier: database.id, region: .fullDatabase))
  /// )
  /// ```
  ///
  /// - Parameter message: The message to broadcast.
  public func send(_ message: OrbitIPCMessage) async throws {
    self.network.send(message, from: self)
  }
}
