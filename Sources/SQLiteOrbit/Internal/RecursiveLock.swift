// Only `TursoOpenLock` needs a lock its holder can take again, so this is built only with it. The
// platforms Turso is built for all have pthreads.
#if Turso
  import _SQLiteOrbitPlatform

  /// A lock that the thread holding it can take again.
  ///
  /// Prefer `Lock`, which guards a value. This guards a call that may come back to itself, and
  /// so cannot promise exclusive access to anything.
  struct RecursiveLock: ~Copyable {
    // Allocated rather than stored inline because a pthread mutex must not move once it is
    // initialized.
    private let mutex: UnsafeMutablePointer<pthread_mutex_t>

    init() {
      self.mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
      self.mutex.initialize(to: pthread_mutex_t())
      var attributes = pthread_mutexattr_t()
      precondition(pthread_mutexattr_init(&attributes) == 0, "pthread_mutexattr_init failed")
      defer { _ = pthread_mutexattr_destroy(&attributes) }
      precondition(
        pthread_mutexattr_settype(&attributes, Int32(PTHREAD_MUTEX_RECURSIVE)) == 0,
        "pthread_mutexattr_settype failed"
      )
      precondition(pthread_mutex_init(mutex, &attributes) == 0, "pthread_mutex_init failed")
    }

    deinit {
      _ = pthread_mutex_destroy(mutex)
      mutex.deinitialize(count: 1)
      mutex.deallocate()
    }

    /// Runs `body` holding the lock, waiting for any other thread that holds it.
    borrowing func withLock<Result: ~Copyable>(
      _ body: () throws -> Result
    ) rethrows -> Result {
      let locked = pthread_mutex_lock(mutex)
      precondition(locked == 0, "pthread_mutex_lock failed with \(locked)")
      defer {
        let unlocked = pthread_mutex_unlock(mutex)
        precondition(unlocked == 0, "pthread_mutex_unlock failed with \(unlocked)")
      }
      return try body()
    }
  }

  extension RecursiveLock: @unchecked Sendable {}
#endif
