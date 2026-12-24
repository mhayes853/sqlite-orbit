#if canImport(Dispatch)
  import Dispatch
  private typealias PoolSemaphore = DispatchSemaphore
#elseif _runtime(_multithreaded)
  // The threaded WASI SDK has pthread conditions but no libdispatch.
  private final class PoolSemaphore: Sendable {
    private let signaled = ConditionLock(false)

    init(value: Int) {
      precondition(value == 0)
    }

    func signal() {
      signaled.withLock { $0 = true }
    }

    func wait() {
      signaled.withLock(until: { $0 }, { _, _ in })
    }
  }
#else
  private final class PoolSemaphore: Sendable {
    init(value: Int) {
      precondition(value == 0)
    }

    func signal() {}

    func wait() {}
  }
#endif

/// A finite snapshot of writers that were still active when another writer finished.
final class SQLitePoolWriterBarrier: OrbitDatabaseWriterBarrier {
  private struct State {
    var remainingWriters: Int
    var continuations: [CheckedContinuation<Void, Never>] = []
  }

  private let state: Lock<State>

  init(writerCount: Int) {
    state = Lock(State(remainingWriters: writerCount))
  }

  var hasActiveWriters: Bool {
    state.withLock { $0.remainingWriters > 0 }
  }

  func wait() async {
    await withCheckedContinuation { continuation in
      let isFinished = state.withLock { state in
        guard state.remainingWriters > 0 else { return true }
        state.continuations.append(continuation)
        return false
      }
      if isFinished { continuation.resume() }
    }
  }

  func writerDidFinish() {
    let continuations = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      precondition(state.remainingWriters > 0)
      state.remainingWriters -= 1
      guard state.remainingWriters == 0 else { return [] }
      defer { state.continuations.removeAll() }
      return state.continuations
    }
    for continuation in continuations { continuation.resume() }
  }
}

/// Lends reader and writer connections to asynchronous tasks and blocking threads from one queue.
///
/// Writers are open from the start. Readers open on demand, up to a maximum: a read that finds no
/// idle reader while fewer are open is granted a slot and opens its reader outside the lock, so
/// that opening one holds up no other access. An asynchronous read opens it on the reader's own
/// executor, never on a cooperative thread; a blocking read opens it on its calling thread.
///
/// ``releaseMemory()`` starts a new reader generation. A reader of an older generation, lent out
/// or still opening at the time, is closed rather than kept when its read ends.
final class SQLitePoolScheduler: Sendable {
  enum Kind: Equatable, Sendable {
    case read
    case concurrentWrite
    case barrierWrite
  }

  struct Lease: Sendable {
    let kind: Kind
    // The reader generation a read was granted in. Placed next to `kind` to keep the lease small.
    let readerGeneration: UInt32
    // `nil` for a read granted room for one more reader, until the read opens it.
    var connection: SQLiteSerialConnection?
    let blockingHolder: ThreadID?
  }

  private final class Waiter: @unchecked Sendable {
    let kind: Kind
    let blockingHolder: ThreadID?
    let semaphore: PoolSemaphore?
    var continuation: CheckedContinuation<Lease, any Error>?
    var outcome: Result<Lease, any Error>?

    init(kind: Kind, blockingHolder: ThreadID?) {
      self.kind = kind
      self.blockingHolder = blockingHolder
      self.semaphore = blockingHolder == nil ? nil : PoolSemaphore(value: 0)
    }

    func settle(_ result: Result<Lease, any Error>) -> Wakeup? {
      if let semaphore {
        outcome = result
        return .blocking(semaphore)
      }
      if let continuation {
        self.continuation = nil
        return .asynchronous(continuation, result)
      }
      outcome = result
      return nil
    }
  }

  private enum Wakeup {
    case blocking(PoolSemaphore)
    case asynchronous(CheckedContinuation<Lease, any Error>, Result<Lease, any Error>)

    func deliver() {
      switch self {
      case .blocking(let semaphore): semaphore.signal()
      case .asynchronous(let continuation, let outcome): continuation.resume(with: outcome)
      }
    }
  }

  private struct State {
    let maximumReaders: Int
    var idleReaders: [SQLiteSerialConnection] = []
    // Every reader idle, lent out, or being opened, of any generation.
    var readerCount = 0
    var readerGeneration: UInt32 = 0
    var idleWriters: [SQLiteSerialConnection]
    var isBarrierWriteActive = false
    var waiting: [Waiter] = []
    var blockingHolders: [ThreadID] = []
    // A writer can hold only one lease at a time. Its entry exists for that lease alone.
    var writerBarriers: [ObjectIdentifier: [SQLitePoolWriterBarrier]] = [:]
  }

  private let state: Lock<State>
  private let path: OrbitDatabasePath
  private let openReader:
    @Sendable (SQLiteSerialConnection.Executor?) throws -> SQLiteSerialConnection
  /// Every writer, whether idle or lent out.
  let writers: [SQLiteSerialConnection]

  init(
    path: OrbitDatabasePath,
    maximumReaders: Int,
    openReader:
      @escaping @Sendable (SQLiteSerialConnection.Executor?) throws -> SQLiteSerialConnection,
    writers: [SQLiteSerialConnection]
  ) {
    precondition(maximumReaders > 0)
    precondition(!writers.isEmpty)
    self.path = path
    self.state = Lock(State(maximumReaders: maximumReaders, idleWriters: writers))
    self.openReader = openReader
    self.writers = writers
  }

  /// How many readers are open, counting those being opened, and how many of them are idle.
  var readerCounts: (open: Int, idle: Int) {
    state.withLock { ($0.readerCount, $0.idleReaders.count) }
  }

  /// How many accesses are waiting for a connection.
  var waitingAccessCount: Int {
    state.withLock { $0.waiting.count }
  }

  func captureActiveWriters() -> (any OrbitDatabaseWriterBarrier)? {
    state.withLock { state in
      guard !state.writerBarriers.isEmpty else { return nil }
      let barrier = SQLitePoolWriterBarrier(writerCount: state.writerBarriers.count)
      for index in state.writerBarriers.indices {
        state.writerBarriers.values[index].append(barrier)
      }
      return barrier
    }
  }

  // MARK: - Acquiring

  private enum Acquisition {
    case granted(Lease)
    case waiting(Waiter)
  }

  private func request(_ kind: Kind, blockingHolder holder: ThreadID? = nil) -> Acquisition {
    state.withLock { state in
      if let holder {
        precondition(
          !state.blockingHolders.contains(holder),
          """
          A blocking database access cannot be nested inside another one on the same database: \
          the inner access may wait for a connection the outer access still holds. Use the \
          transaction already in hand rather than opening a second one.
          """
        )
        state.blockingHolders.append(holder)
      }
      // A new request cannot pass a queued barrier, and a barrier must wait its own turn.
      if !state.isBarrierWriteActive, Self.canGrant(kind, in: state),
        !state.waiting.contains(where: { kind == .barrierWrite || $0.kind == .barrierWrite })
      {
        return .granted(Self.grantLease(kind: kind, blockingHolder: holder, in: &state))
      }
      let waiter = Waiter(kind: kind, blockingHolder: holder)
      state.waiting.append(waiter)
      return .waiting(waiter)
    }
  }

  func acquire(_ kind: Kind) async throws -> Lease {
    try Task.checkCancellation()
    var lease: Lease
    switch request(kind) {
    case .granted(let granted):
      lease = granted
    case .waiting(let waiter):
      lease = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          let settled = state.withLock { _ -> Result<Lease, any Error>? in
            if let outcome = waiter.outcome { return outcome }
            waiter.continuation = continuation
            return nil
          }
          if let settled { continuation.resume(with: settled) }
        }
      } onCancel: {
        cancel(waiter)
      }
    }
    guard lease.connection == nil else { return lease }
    // The slot already counts against the maximum, so opening needs no lock.
    do {
      try Task.checkCancellation()
      lease.connection = try await SQLiteSerialConnection.openOnOwnExecutor(
        path: path,
        openReader
      )
    } catch {
      release(lease)
      throw error
    }
    return lease
  }

  func acquireBlocking(_ kind: Kind) throws -> Lease {
    var lease: Lease
    switch request(kind, blockingHolder: .current) {
    case .granted(let granted):
      lease = granted
    case .waiting(let waiter):
      waiter.semaphore!.wait()
      guard case .success(let granted) = waiter.outcome else {
        preconditionFailure("A blocking pool request was not settled by a grant.")
      }
      lease = granted
    }
    guard lease.connection == nil else { return lease }
    do {
      lease.connection = try openReader(nil)
    } catch {
      release(lease)
      throw error
    }
    return lease
  }

  // MARK: - Releasing

  // A reader of an older generation is not kept: the caller's lease drops the last reference to it
  // after this returns, outside the lock. A read that never opened its reader gives back the slot.
  func release(_ lease: Lease) {
    let released = state.withLock {
      state -> (wakeups: [Wakeup], barriers: [SQLitePoolWriterBarrier]) in
      var barriers: [SQLitePoolWriterBarrier] = []
      switch lease.kind {
      case .read:
        if let reader = lease.connection, lease.readerGeneration == state.readerGeneration {
          state.idleReaders.append(reader)
        } else {
          state.readerCount -= 1
        }
      case .concurrentWrite, .barrierWrite:
        let writer = lease.connection!
        state.idleWriters.append(writer)
        state.isBarrierWriteActive = false
        barriers = state.writerBarriers.removeValue(forKey: ObjectIdentifier(writer))!
      }
      if let blockingHolder = lease.blockingHolder {
        state.blockingHolders.removeAll { $0 == blockingHolder }
      }
      return (Self.grant(&state), barriers)
    }
    // The borrowing closure has completed, including any commit publication it performs.
    for barrier in released.barriers { barrier.writerDidFinish() }
    for wakeup in released.wakeups { wakeup.deliver() }
  }

  // MARK: - Releasing memory

  /// Closes the idle readers now and the others when their reads end, and releases the memory of
  /// every writer once its current access, if any, ends.
  func releaseMemory() async {
    _ = state.withLock { state in
      defer { state.idleReaders.removeAll() }
      state.readerCount -= state.idleReaders.count
      state.readerGeneration &+= 1
      return state.idleReaders
    }
    await withTaskGroup(of: Void.self) { group in
      for writer in writers {
        group.addTask { await writer.releaseMemory() }
      }
    }
  }

  // MARK: - Granting

  private static func canGrant(_ kind: Kind, in state: State) -> Bool {
    switch kind {
    case .read: !state.idleReaders.isEmpty || state.readerCount < state.maximumReaders
    case .concurrentWrite: !state.idleWriters.isEmpty
    case .barrierWrite:
      state.readerCount == state.idleReaders.count && state.writerBarriers.isEmpty
    }
  }

  private static func grantLease(
    kind: Kind,
    blockingHolder: ThreadID?,
    in state: inout State
  ) -> Lease {
    let connection: SQLiteSerialConnection?
    switch kind {
    case .read:
      connection = state.idleReaders.popLast()
      if connection == nil { state.readerCount += 1 }
    case .concurrentWrite, .barrierWrite:
      let writer = state.idleWriters.removeLast()
      state.isBarrierWriteActive = kind == .barrierWrite
      state.writerBarriers[ObjectIdentifier(writer)] = []
      connection = writer
    }
    return Lease(
      kind: kind,
      readerGeneration: state.readerGeneration,
      connection: connection,
      blockingHolder: blockingHolder
    )
  }

  private static func grant(_ state: inout State) -> [Wakeup] {
    var wakeups: [Wakeup] = []
    while !state.isBarrierWriteActive, let index = nextGrant(in: state) {
      let waiter = state.waiting.remove(at: index)
      let lease = grantLease(kind: waiter.kind, blockingHolder: waiter.blockingHolder, in: &state)
      if let wakeup = waiter.settle(.success(lease)) { wakeups.append(wakeup) }
    }
    return wakeups
  }

  private static func nextGrant(in state: State) -> Int? {
    // A barrier can run only at the head of the queue. Nothing behind it may pass it.
    for (index, waiter) in state.waiting.enumerated() {
      if waiter.kind == .barrierWrite {
        return index == 0 && canGrant(.barrierWrite, in: state) ? index : nil
      }
      if canGrant(waiter.kind, in: state) { return index }
    }
    return nil
  }

  private func cancel(_ waiter: Waiter) {
    let wakeups = state.withLock { state -> [Wakeup] in
      guard let index = state.waiting.firstIndex(where: { $0 === waiter }) else { return [] }
      state.waiting.remove(at: index)
      return (waiter.settle(.failure(CancellationError())).map { [$0] } ?? []) + Self.grant(&state)
    }
    for wakeup in wakeups { wakeup.deliver() }
  }
}
