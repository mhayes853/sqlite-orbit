#if canImport(Darwin) || os(Linux) || os(Android)
  struct UnixDatagramPeer: Hashable, Sendable {
    let endpointName: String
    let socketPath: String
  }

  typealias UnixDatagramEndpoint = UnixDatagramEndpointRegistry

  /// An endpoint's place in the coordination directory endpoints find each other through, together
  /// with its bound socket, connected peer sockets, and receive thread.
  ///
  /// Every endpoint binds a socket in `v1/s/`, and advertises its interest in a database with a
  /// marker in `v1/d/<coordination key>/`, named after the endpoint. A marker holds the region the
  /// endpoint's subscriptions for that database cover. Markers are replaced whole by renaming a
  /// temporary file over them, and a temporary file's name starts with a dot, which no endpoint
  /// name does, so a listing never mistakes one for a marker.
  ///
  /// A send never waits. A peer whose receive queue is full is owed the message's region instead:
  /// the regions of every commit it could not take are merged, one region per database, and a
  /// later commit to a peer that is owed anything joins what it is owed without being attempted.
  /// Once the peer has room, which Linux reports and Darwin polls for on a backoff, the thread
  /// sends it one commit per database it is owed, in as few datagrams as fit them.
  ///
  /// What peers advertise for the databases this endpoint sends to is read from their markers and
  /// kept until a watch on the coordination directory reports a change. A peer found dead is
  /// pruned from the directory: its socket's path, and its marker and temporary file in every
  /// database's directory. A database's directory is removed once the last marker in it is.
  ///
  /// Once started, the endpoint's thread also watches the directories holding this endpoint's own
  /// files. If any are removed from under it, the registry recreates missing directories, rebinds
  /// the socket at the same path (while still reading the previous socket), rewrites missing
  /// markers, and reports the repair so subscribers can treat advertised databases as changed.
  final class UnixDatagramEndpointRegistry: Sendable {
    /// What became of a message at the peers it was sent to.
    struct Delivery: Sendable {
      /// How many peers the message was sent to.
      var peerCount = 0

      /// How many peers took the message.
      var delivered = 0

      /// How many peers had no room for the message, and are owed its region instead.
      var deferred = 0

      /// How many live peers the message could not be sent to at all.
      var failed = 0

      /// The peers that turned out to be dead, which are counted in none of the above.
      var stale: [UnixDatagramPeer] = []
    }

    /// The longest a peer the queue cannot say has room waits between attempts.
    static let maximumRetryDelay = Duration.seconds(1)

    private struct State {
      var watcher: UnixDirectoryWatcher?
      var peerRegions: [String: [String: OrbitDatabaseRegion]] = [:]
    }

    /// What the registry keeps about its own files in the coordination directory.
    ///
    /// Everything that writes or removes them does so under the lock that holds this, so a repair
    /// never writes back a marker older than the one being written, or one being withdrawn.
    private struct OwnFiles {
      var advertised: [String: OrbitDatabaseRegion] = [:]
      var isStarted = false
      var isShutDown = false
      var watcher: UnixDirectoryWatcher?
      var watched: [FilePath: UnixFileIdentity] = [:]
      var repairCount = 0
      var hasRepaired = false
    }

    /// A peer this endpoint keeps a connected socket for.
    ///
    /// Only touched while holding `endpointState`.
    private final class Peer: @unchecked Sendable {
      let peer: UnixDatagramPeer
      var socket: UnixDatagramSocket
      var coordinationKeys: Set<String> = []
      var owed: [OrbitDatabaseIdentifier: OrbitDatabaseRegion] = [:]
      var isWatched = false
      var retryAt: ContinuousClock.Instant?
      var retryDelay = Duration.milliseconds(1)

      init(peer: UnixDatagramPeer, socket: consuming UnixDatagramSocket) {
        self.peer = peer
        self.socket = socket
      }

      func addToOwed(_ message: OrbitIPCMessage) {
        switch message {
        case .transactionDidCommit(let commit):
          self.owed[commit.databaseIdentifier, default: .empty].formUnion(commit.region)
        }
      }

      func backOff() {
        guard !self.isWatched else { return }
        self.retryAt = .now.advanced(by: self.retryDelay)
        self.retryDelay = min(self.retryDelay * 2, UnixDatagramEndpointRegistry.maximumRetryDelay)
      }
    }

    /// A socket the endpoint receives on. Held as a reference so the receive thread can drain a
    /// socket that `rebind()` retired without holding `endpointState`.
    private final class BoundSocket: Sendable {
      let socket: UnixDatagramSocket

      init(_ socket: consuming UnixDatagramSocket) {
        self.socket = socket
      }
    }

    private struct EndpointState {
      var isStopped = false
      var peers: [String: Peer] = [:]
      var socket: BoundSocket
      var replaced: BoundSocket?
      var retired: [BoundSocket] = []
    }

    let endpointName: String
    let socketPath: String
    private let maximumDatagramByteCount: Int
    private let receiveBufferByteCount: Int
    private let queue: UnixEventQueue
    private let endpointState: Lock<EndpointState>
    private let directory: OrbitCoordinationDirectory
    private let watchesDirectories: Bool
    private let refreshInterval: Duration
    private let nextRefresh: Lock<ContinuousClock.Instant>
    private let state = Lock(State())
    private let own = Lock(OwnFiles())

    /// Creates the coordination directory's layout in `directory`, if it is not there yet, and
    /// binds this endpoint's socket in it.
    init(
      directory: OrbitCoordinationDirectory,
      endpointName: String,
      maximumDatagramByteCount: Int,
      receiveBufferByteCount: Int,
      watchesDirectories: Bool = true,
      refreshInterval: Duration = UnixDatagramIPCTransport.Configuration.defaultRefreshInterval
    ) throws {
      for directory in [directory.socketsDirectory, directory.databasesDirectory] {
        try FileSystem.createDirectory(atPath: directory)
      }
      let socketPath = directory.socketsDirectory.appending("\(endpointName).sock").string
      let socket = try UnixDatagramSocket.bind(
        path: socketPath,
        receiveBufferByteCount: receiveBufferByteCount
      )
      let queue: UnixEventQueue
      do {
        queue = try UnixEventQueue()
        try queue.watchReadable(socket.descriptor.rawValue)
      } catch {
        FileSystem.removeFile(atPath: FilePath(socketPath))
        throw error
      }
      self.endpointName = endpointName
      self.socketPath = socketPath
      self.maximumDatagramByteCount = maximumDatagramByteCount
      self.receiveBufferByteCount = receiveBufferByteCount
      self.queue = queue
      self.endpointState = Lock(EndpointState(socket: BoundSocket(socket)))
      self.directory = directory
      self.watchesDirectories = watchesDirectories
      self.refreshInterval = refreshInterval
      self.nextRefresh = Lock(.now.advanced(by: refreshInterval))
    }

    /// Starts the endpoint's thread, which runs until ``shutdown()``, and from then on keeps this
    /// endpoint's files in the coordination directory, putting back any that are removed.
    func start(
      receive: @escaping @Sendable (Span<UInt8>) -> Void,
      onRepair: @escaping @Sendable () -> Void = {}
    ) {
      DetachedThread.spawn(name: "Orbit IPC") {
        self.run(receive: receive, onRepair: onRepair)
      }
      self.own.withLock { own in
        own.isStarted = true
        self.repair(&own)
      }
    }

    /// Withdraws every marker this endpoint wrote and removes its socket's path, then stops its
    /// thread. Safe to call from the thread itself.
    func shutdown() {
      let watcher = self.own.withLock { own -> UnixDirectoryWatcher? in
        own.isShutDown = true
        for coordinationKey in own.advertised.keys {
          try? self.removeMarker(coordinationKey)
        }
        own.advertised.removeAll()
        FileSystem.removeFile(atPath: FilePath(self.socketPath))
        // The thread stops waiting on the watch before it closes.
        if let watcher = own.watcher {
          self.queue.unwatchReadable(watcher.descriptor)
        }
        return own.watcher.take()
      }
      _ = watcher
      self.endpointState.withLock { $0.isStopped = true }
      self.queue.wake()
    }

    /// Advertises `region` for a database, replacing whatever this endpoint advertised for it.
    func advertise(_ region: OrbitDatabaseRegion, coordinationKey: String) throws {
      try self.own.withLock { own in
        guard own.advertised[coordinationKey] != region else { return }
        let isMissing = own.advertised[coordinationKey] != nil && !self.hasMarker(coordinationKey)
        try self.writeMarker(region, coordinationKey: coordinationKey)
        if isMissing {
          self.notePutBack(&own)
        }
        guard own.advertised.updateValue(region, forKey: coordinationKey) == nil else { return }
        self.repair(&own)
      }
    }

    /// Writes this endpoint's marker for a database.
    private func writeMarker(_ region: OrbitDatabaseRegion, coordinationKey: String) throws {
      let marker = UnixDatagramWireProtocol.encodeMarker(region)
      for attempt in 1...Self.maximumAdvertiseAttemptCount {
        do {
          // Renamed over the marker, so a peer never reads one half written.
          let directory = try self.createDatabaseDirectory(coordinationKey: coordinationKey)
          let temporary = directory.appending(".\(self.endpointName).tmp")
          try FileSystem.writeFile(marker, atPath: temporary)
          guard
            FileSystem.renameFile(
              atPath: temporary,
              toPath: self.marker(coordinationKey)
            )
          else { throw UnixDatagramIPCTransport.SystemError.last("rename") }
          return
        } catch let error
          where attempt < Self.maximumAdvertiseAttemptCount && Self.isMissingFile(error)
        {
          continue
        }
      }
    }

    private static let maximumAdvertiseAttemptCount = 3

    private static func isMissingFile(_ error: any Error) -> Bool {
      (error as? UnixDatagramIPCTransport.SystemError)?.code == UnixPlatform.ErrorCode.noSuchFile
    }

    /// Removes this endpoint's marker for a database, if it has one.
    func withdraw(coordinationKey: String) throws {
      try self.own.withLock { own in
        guard own.advertised[coordinationKey] != nil else { return }
        try self.removeMarker(coordinationKey)
        own.advertised[coordinationKey] = nil
        self.repair(&own)
      }
    }

    /// Sends `entry` to every peer but this endpoint advertising a region its message concerns,
    /// without waiting for any of them, and prunes the peers that turn out to be dead.
    func send(_ entry: UnixDatagramWireEntry) throws -> Delivery {
      self.refreshIfDue()
      let advertisements = try self.peerRegions(for: entry.message.databaseIdentifier)
      let peers = self.peers(concernedWith: entry.message, in: advertisements)
      let coordinationKey = entry.message.databaseIdentifier.coordinationKey
      let delivery = self.endpointState.withLock { state -> Delivery in
        self.retain(advertisements.keys, advertising: coordinationKey, in: &state)
        var delivery = Delivery(peerCount: peers.count)
        for peer in peers {
          let name = peer.endpointName
          // A socket connected just now has already shown that something is bound at the path.
          let isNew = state.peers[name] == nil
          if isNew {
            do {
              guard let socket = try UnixDatagramSocket.connect(to: peer.socketPath) else {
                delivery.stale.append(peer)
                continue
              }
              state.peers[name] = Peer(peer: peer, socket: socket)
            } catch {
              delivery.failed += 1
              continue
            }
          }
          let known = state.peers[name]!
          known.coordinationKeys.insert(coordinationKey)

          let isOwed = !known.owed.isEmpty
          known.addToOwed(entry.message)
          guard !isOwed else {
            delivery.deferred += 1
            continue
          }
          switch self.flush(known, [entry], mayReconnect: !isNew) {
          case .sent:
            delivery.delivered += 1
          case .full:
            delivery.deferred += 1
            self.queue.wake()
          case .peerGone:
            delivery.stale.append(self.forget(name, in: &state))
          case .failed:
            delivery.failed += 1
          }
        }
        return delivery
      }
      for peer in delivery.stale {
        self.prune(peer)
      }
      return delivery
    }

    /// What each peer whose receive queue was full is owed, by endpoint name.
    var owedRegions: [String: [OrbitDatabaseIdentifier: OrbitDatabaseRegion]] {
      self.endpointState.withLock { state in
        state.peers.compactMapValues { $0.owed.isEmpty ? nil : $0.owed }
      }
    }

    /// The region this endpoint advertises for a database, or `nil` if it advertises nothing.
    func advertisedRegion(coordinationKey: String) -> OrbitDatabaseRegion? {
      self.own.withLock { $0.advertised[coordinationKey] }
    }

    /// How many of this endpoint's files have been put back since it started.
    var repairCount: Int {
      self.own.withLock { $0.repairCount }
    }

    /// The peers ``send(_:)`` would send `message` to now.
    func peers(concernedWith message: OrbitIPCMessage) throws -> [UnixDatagramPeer] {
      try self.peers(concernedWith: message, in: self.peerRegions(for: message.databaseIdentifier))
    }

    /// Creates the directory a database's markers go in, if it is not there yet.
    func createDatabaseDirectory(coordinationKey: String) throws -> FilePath {
      let directory = self.databaseDirectory(coordinationKey)
      try FileSystem.createDirectory(atPath: directory)
      return directory
    }

    /// What every endpoint advertising a database advertises now.
    func peerRegions(
      for databaseIdentifier: OrbitDatabaseIdentifier
    ) throws -> [String: OrbitDatabaseRegion] {
      let coordinationKey = databaseIdentifier.coordinationKey
      return try self.state.withLock { state in
        if state.watcher?.drainChanges() == true {
          state.watcher = nil
          state.peerRegions.removeAll()
        }
        if let peerRegions = state.peerRegions[coordinationKey] {
          return peerRegions
        }
        if state.watcher == nil, self.watchesDirectories {
          state.watcher = try? UnixDirectoryWatcher()
        }
        let directory = try self.createDatabaseDirectory(coordinationKey: coordinationKey)
        let isWatched = (try? state.watcher?.watch(directory.string)) != nil
        let peerRegions = try self.advertisements(coordinationKey: coordinationKey)
        if isWatched {
          state.peerRegions[coordinationKey] = peerRegions
        }
        return peerRegions
      }
    }

    func peer(named endpointName: String) -> UnixDatagramPeer {
      UnixDatagramPeer(
        endpointName: endpointName,
        socketPath: self.directory.socketsDirectory.appending("\(endpointName).sock").string
      )
    }

    /// Removes everything of a dead peer's from the coordination directory: its socket's path, and
    /// its marker and temporary file in every database's directory.
    func prune(_ peer: UnixDatagramPeer) {
      FileSystem.removeFile(atPath: FilePath(peer.socketPath))
      let coordinationKeys =
        FileSystem.contentsOfDirectoryIfReadable(atPath: self.directory.databasesDirectory)
      for coordinationKey in coordinationKeys {
        let directory = self.databaseDirectory(coordinationKey)
        let removedMarker = FileSystem.removeFile(
          atPath: directory.appending(peer.endpointName)
        )
        let removedTemporary = FileSystem.removeFile(
          atPath: directory.appending(".\(peer.endpointName).tmp")
        )
        if removedMarker || removedTemporary {
          self.reclaimDatabaseDirectory(coordinationKey)
        }
      }
    }

    // MARK: - Sending & Peer Sockets

    private func flush(
      _ peer: Peer,
      _ entries: [UnixDatagramWireEntry],
      mayReconnect: Bool
    ) -> UnixDatagramSocket.SendOutcome {
      var entries = entries[...]
      var mayReconnect = mayReconnect
      var outcome = UnixDatagramSocket.SendOutcome.sent
      while !entries.isEmpty {
        var batch = UnixDatagramWireBatch()
        for entry in entries {
          guard batch.byteCount(appending: entry) <= self.maximumDatagramByteCount else { break }
          batch.append(entry)
        }

        outcome = self.send(batch.encoded(), to: peer, mayReconnect: &mayReconnect)
        switch outcome {
        case .sent:
          peer.retryDelay = .milliseconds(1)
        case .full:
          if !peer.isWatched {
            peer.isWatched = self.queue.watchWritable(peer.socket.descriptor.rawValue)
          }
          peer.backOff()
          return outcome
        case .peerGone:
          return outcome
        case .failed:
          break
        }
        for entry in batch.entries {
          peer.owed[entry.message.databaseIdentifier] = nil
        }
        entries.removeFirst(batch.entries.count)
      }
      peer.owed.removeAll()
      self.unwatch(peer)
      return outcome
    }

    private func entries(owedTo peer: Peer) -> [UnixDatagramWireEntry] {
      peer.owed
        .sorted { $0.key.rawValue < $1.key.rawValue }
        .compactMap { database, region in
          try? UnixDatagramWireEntry(
            .transactionDidCommit(.init(databaseIdentifier: database, region: region)),
            fittingIn: self.maximumDatagramByteCount
          )
        }
    }

    private func send(
      _ datagram: [UInt8],
      to peer: Peer,
      mayReconnect: inout Bool
    ) -> UnixDatagramSocket.SendOutcome {
      let outcome = peer.socket.send(datagram)
      guard outcome == .peerGone, mayReconnect else { return outcome }
      mayReconnect = false
      do {
        guard let socket = try UnixDatagramSocket.connect(to: peer.peer.socketPath) else {
          return .peerGone
        }
        if peer.isWatched {
          self.queue.unwatchWritable(peer.socket.descriptor.rawValue)
        }
        peer.socket = socket
        if peer.isWatched {
          peer.isWatched = self.queue.watchWritable(peer.socket.descriptor.rawValue)
        }
      } catch let error as UnixDatagramIPCTransport.SystemError {
        return .failed(error)
      } catch {
        return .failed(.last("connect"))
      }
      return peer.socket.send(datagram)
    }

    private func unwatch(_ peer: Peer) {
      if peer.isWatched {
        self.queue.unwatchWritable(peer.socket.descriptor.rawValue)
      }
      peer.isWatched = false
      peer.retryAt = nil
      peer.retryDelay = .milliseconds(1)
    }

    private func forget(_ name: String, in state: inout EndpointState) -> UnixDatagramPeer {
      let peer = state.peers.removeValue(forKey: name)!
      self.unwatch(peer)
      return peer.peer
    }

    private func retain(
      _ advertisers: some Collection<String>,
      advertising coordinationKey: String,
      in state: inout EndpointState
    ) {
      let advertised = Set(advertisers)
      for (name, peer) in state.peers
      where peer.coordinationKeys.contains(coordinationKey) && !advertised.contains(name) {
        peer.coordinationKeys.remove(coordinationKey)
        peer.owed = peer.owed.filter { $0.key.coordinationKey != coordinationKey }
        if peer.coordinationKeys.isEmpty {
          _ = self.forget(name, in: &state)
        } else if peer.owed.isEmpty {
          self.unwatch(peer)
        }
      }
    }

    // MARK: - Receive Thread

    private func run(
      receive: (Span<UInt8>) -> Void,
      onRepair: () -> Void
    ) {
      let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(
        capacity: self.maximumDatagramByteCount + 1
      )
      defer { buffer.deallocate() }
      while true {
        let (isStopped, deadline) = self.endpointState.withLock {
          ($0.isStopped, $0.peers.values.lazy.compactMap(\.retryAt).min())
        }
        guard !isStopped else { return }
        var writable: [Int32] = []
        var changed = false
        self.queue.wait(until: deadline) { event in
          switch event {
          case .readable(let descriptor):
            let socket = self.endpointState.withLock { state -> BoundSocket? in
              if state.socket.socket.descriptor.rawValue == descriptor { return state.socket }
              if let replaced = state.replaced, replaced.socket.descriptor.rawValue == descriptor {
                return replaced
              }
              return nil
            }
            if let socket {
              self.drain(socket, into: buffer, receive: receive)
            } else {
              changed = true
            }
          case .writable(let descriptor):
            writable.append(descriptor)
          }
        }
        if self.repairIfChanged(directoryChanged: changed) {
          onRepair()
        }
        let retired = self.endpointState.withLock { state in
          defer { state.retired.removeAll() }
          return state.retired
        }
        for socket in retired {
          self.drain(socket, into: buffer, receive: receive)
        }
        let stale = self.endpointState.withLock { state in
          let now = ContinuousClock.now
          let due = state.peers.filter { _, peer in
            writable.contains(peer.socket.descriptor.rawValue)
              || peer.retryAt.map({ $0 <= now }) == true
          }
          return due.compactMap { name, peer in
            let outcome = self.flush(peer, self.entries(owedTo: peer), mayReconnect: true)
            return outcome == .peerGone ? self.forget(name, in: &state) : nil
          }
        }
        for peer in stale {
          self.prune(peer)
        }
      }
    }

    private func drain(
      _ socket: BoundSocket,
      into buffer: UnsafeMutableBufferPointer<UInt8>,
      receive: (Span<UInt8>) -> Void
    ) {
      while !self.endpointState.withLock({ $0.isStopped }),
        let count = socket.socket.receive(into: buffer)
      {
        guard count <= self.maximumDatagramByteCount else { continue }
        self.refreshIfDue()
        receive(Span(_unsafeElements: UnsafeBufferPointer(rebasing: buffer[..<count])))
      }
    }

    private func rebind() throws {
      let socket = BoundSocket(
        try UnixDatagramSocket.bind(
          path: self.socketPath,
          receiveBufferByteCount: self.receiveBufferByteCount
        )
      )
      try self.queue.watchReadable(socket.socket.descriptor.rawValue)
      let retired = self.endpointState.withLock { state in
        let retired = state.replaced
        state.replaced = state.socket
        state.socket = socket
        if let retired {
          state.retired.append(retired)
        }
        return retired
      }
      guard let retired else { return }
      self.queue.unwatchReadable(retired.socket.descriptor.rawValue)
      self.queue.wake()
    }

    // MARK: - Coordination Directory

    private func advertisements(coordinationKey: String) throws -> [String: OrbitDatabaseRegion] {
      let directory = self.databaseDirectory(coordinationKey)
      let names: [String]
      do {
        names = try FileSystem.contentsOfDirectory(atPath: directory)
      } catch let error where Self.isMissingFile(error) {
        return [:]
      }
      var advertisements: [String: OrbitDatabaseRegion] = [:]
      for name in names where !name.hasPrefix(".") {
        let marker: [UInt8]
        do {
          marker = try FileSystem.contentsOfFile(atPath: directory.appending(name))
        } catch let error where Self.isMissingFile(error) {
          continue
        } catch {
          marker = []
        }
        advertisements[name] =
          (try? marker
            .withUnsafeBufferPointer {
              try UnixDatagramWireProtocol.decodeMarker(Span(_unsafeElements: $0))
            }) ?? .fullDatabase
      }
      return advertisements
    }

    private func peers(
      concernedWith message: OrbitIPCMessage,
      in advertisements: [String: OrbitDatabaseRegion]
    ) -> [UnixDatagramPeer] {
      advertisements.compactMap { name, region in
        guard name != self.endpointName, message.concerns(region) else { return nil }
        return self.peer(named: name)
      }
    }

    private func marker(_ coordinationKey: String) -> FilePath {
      self.databaseDirectory(coordinationKey).appending(self.endpointName)
    }

    private func reclaimDatabaseDirectory(_ coordinationKey: String) {
      _ = FileSystem.removeDirectory(atPath: self.databaseDirectory(coordinationKey))
    }

    // MARK: - Keeping This Endpoint's Files

    private func repairIfChanged(directoryChanged: Bool) -> Bool {
      self.own.withLock { own in
        if directoryChanged, own.watcher?.drainChanges() == true, !self.isIntact(own) {
          self.repair(&own)
        }
        defer { own.hasRepaired = false }
        return own.hasRepaired && !own.isShutDown
      }
    }

    private func notePutBack(_ own: inout OwnFiles) {
      own.repairCount += 1
      own.hasRepaired = true
      self.queue.wake()
    }

    private func isIntact(_ own: OwnFiles) -> Bool {
      self.isSocketInPlace && own.advertised.keys.allSatisfy(self.hasMarker)
        && own.watched.allSatisfy { UnixPlatform.fileIdentity(atPath: $0.key.string) == $0.value }
    }

    private var isSocketInPlace: Bool {
      let boundFile = self.endpointState.withLock { $0.socket.socket.boundFile }
      return UnixPlatform.fileIdentity(atPath: self.socketPath) == boundFile
    }

    private func hasMarker(_ coordinationKey: String) -> Bool {
      UnixPlatform.fileIdentity(atPath: self.marker(coordinationKey).string) != nil
    }

    private func repair(_ own: inout OwnFiles) {
      guard own.isStarted, !own.isShutDown else { return }
      for _ in 0..<Self.maximumRepairAttemptCount {
        let watcher = try? UnixDirectoryWatcher()
        var watched: [FilePath: UnixFileIdentity] = [:]
        let directories =
          [self.directory.path, self.directory.versionDirectory, self.directory.socketsDirectory]
          + own.advertised.keys.sorted().map(self.databaseDirectory)
        for directory in directories {
          try? FileSystem.createDirectory(atPath: directory)
          guard let watcher, let identity = UnixPlatform.fileIdentity(atPath: directory.string),
            (try? watcher.watch(directory.string)) != nil
          else { continue }
          watched[directory] = identity
        }

        if !self.isSocketInPlace, (try? self.rebind()) != nil {
          self.notePutBack(&own)
        }
        for (coordinationKey, region) in own.advertised where !self.hasMarker(coordinationKey) {
          if (try? self.writeMarker(region, coordinationKey: coordinationKey)) != nil {
            self.notePutBack(&own)
          }
        }

        // The watch this replaces closes once the thread no longer waits on it.
        let newDescriptor = watcher?.descriptor
        if newDescriptor == nil || (try? self.queue.watchReadable(newDescriptor!)) != nil {
          if let previous = own.watcher {
            self.queue.unwatchReadable(previous.descriptor)
          }
          own.watcher = watcher
          own.watched = watched
        }
        _ = own.watcher?.drainChanges()
        if self.isIntact(own) { return }
      }
    }

    private static let maximumRepairAttemptCount = 3

    private func refreshIfDue() {
      let isDue = self.nextRefresh.withLock { next in
        let now = ContinuousClock.now
        guard now >= next else { return false }
        next = now.advanced(by: self.refreshInterval)
        return true
      }
      guard isDue else { return }
      self.own.withLock { own in
        var paths = [FilePath(self.socketPath), self.directory.socketsDirectory]
        for coordinationKey in own.advertised.keys {
          paths.append(self.marker(coordinationKey))
          paths.append(self.databaseDirectory(coordinationKey))
        }
        for path in paths {
          _ = FileSystem.touchFile(atPath: path)
        }
      }
    }

    private func removeMarker(_ coordinationKey: String) throws {
      guard
        FileSystem.removeFile(atPath: self.marker(coordinationKey))
          || UnixPlatform.lastErrorCode == UnixPlatform.ErrorCode.noSuchFile
      else { throw UnixDatagramIPCTransport.SystemError.last("unlink") }
      self.reclaimDatabaseDirectory(coordinationKey)
    }

    private func databaseDirectory(_ coordinationKey: String) -> FilePath {
      self.directory.databasesDirectory.appending(coordinationKey)
    }
  }
#endif
