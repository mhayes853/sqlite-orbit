#if Turso
  /// Makes the connections that may write to one database file open one at a time.
  ///
  /// Turso aborts the process when two connections race to make the first write to a new file, and
  /// fails or aborts when two race to switch one to MVCC. ``SQLiteConnection`` holds this lock
  /// while it opens, and creates the file's first page before letting go, so neither race can
  /// happen between the connections it opens. Remove it once the bundled Turso has a fix for both:
  /// https://github.com/tursodatabase/turso/issues/12546
  ///
  /// The lock covers this process alone. That is enough, because Turso refuses to open a file for
  /// writing while another process has it open.
  final class TursoOpenLock: Sendable {
    // A lock is kept for as long as the process runs, which costs little for each distinct file.
    private static let locks = Lock<[OrbitDatabaseIdentifier: TursoOpenLock]>([:])

    // A setup runs while its connection opens, and may itself open another to the same file.
    private let lock = RecursiveLock()

    private init() {}

    /// The lock every connection to the file at `path` shares, whichever symbolic links it is
    /// reached through.
    static func shared(for path: OrbitDatabasePath) -> TursoOpenLock {
      let identifier = OrbitDatabaseIdentifier.forDatabase(path: path)
      return locks.withLock { locks in
        if let lock = locks[identifier] { return lock }
        let lock = TursoOpenLock()
        locks[identifier] = lock
        return lock
      }
    }

    /// Runs `body` once no other thread is opening the file.
    func withLock<Result: ~Copyable>(_ body: () throws -> Result) rethrows -> Result {
      try lock.withLock(body)
    }
  }
#endif
