#if BuiltInSQLite
  import Foundation
  import Testing

  @testable import SQLiteOrbit

  /// Runs `body` with a pool on a database file of its own, holding the table `items`.
  private func withPool(
    readerCount: Int = 5,
    _ body: (SQLitePool) async throws -> Void
  ) async throws {
    try await withTestDatabaseFile("pool") { file in
      let pool = try file.pool(readerCount: readerCount)
      try await pool.execute(
        sql: "CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT NOT NULL)"
      )
      try await body(pool)
    }
  }

  @Test(arguments: [OrbitDatabasePath.memory, .temporary, ":memory:", ""])
  func poolRejectsDatabasesItCannotPool(path: OrbitDatabasePath) {
    #expect(throws: SQLitePoolUnavailableError.self) {
      _ = try SQLitePool(path: path)
    }
  }

  @Test
  func anObservationOnAPoolSeesConcurrentWrites() async throws {
    try await withPool(readerCount: 2) { pool in
      let observedCounts = TestRecorder<Int>()
      let observedErrors = TestRecorder<String>()
      let observation = OrbitValueObservation<Int>
        .tracking { transaction in
          try transaction.fetchOne("SELECT count(*) FROM items", as: Int.self) ?? 0
        }
      let subscription = try observation.subscribe(
        to: pool,
        scheduling: .immediate,
        onError: { observedErrors.append(String(describing: $0)) },
        onChange: { observedCounts.append($0.value) }
      )
      defer { subscription.cancel() }
      #expect(observedCounts.values == [0])

      try await withThrowingTaskGroup(of: Void.self) { group in
        for id in 1...24 {
          group.addTask {
            try await pool.write { transaction in
              try transaction.execute("INSERT INTO items VALUES (\(id), \("item \(id)"))")
            }
          }
        }
        try await group.waitForAll()
      }

      // Refetches may combine several commits, but the last published value must be current.
      try await waitUntil { observedCounts.last == 24 }
      #expect(try await pool.rowCount(of: "items") == 24)
      #expect(observedCounts.values.dropFirst().allSatisfy { $0 > 0 && $0 <= 24 })
      #expect(observedErrors.values.isEmpty)
    }
  }

  @Test
  func aQueuedWriterRunsBeforeLaterReadersUnderReadPressure() async throws {
    try await withPool(readerCount: 2) { pool in
      let gate = TestGate()

      let blockingReads = (0..<2)
        .map { _ in Task { try await pool.read { _ in try gate.enter() } } }
      try await gate.waitUntilEntered(2)

      let writerRequested = TestCounter()
      let writer = Task {
        writerRequested.increment()
        try await pool.write { transaction in
          try transaction.execute("INSERT INTO items VALUES (\(1), \("writer"))")
        }
      }
      try await writerRequested.waitForCount(1)
      for _ in 0..<100 { await Task.yield() }

      // Keep read pressure behind the writer. Every one of these must observe its commit;
      // granting any of them first would allow a steady read stream to starve the writer
      // indefinitely.
      let trailingRequested = TestCounter()
      let trailingReads = (0..<32)
        .map { _ in
          Task {
            trailingRequested.increment()
            return try await pool.read {
              try $0.fetchOne("SELECT count(*) FROM items", as: Int.self)
            }
          }
        }
      try await trailingRequested.waitForCount(trailingReads.count)
      for _ in 0..<100 { await Task.yield() }

      gate.open()
      for read in blockingReads { try await read.value }
      _ = try await writer.value
      for read in trailingReads {
        #expect(try await read.value == 1)
      }
    }
  }

  @Test
  func cancellingAQueuedWriteLetsTheRequestsBehindItRun() async throws {
    try await withPool { pool in
      let gate = TestGate()

      let read = Task { try await pool.read { _ in try gate.enter() } }
      try await gate.waitUntilEntered()

      let write = Task {
        try await pool.write { transaction in
          try transaction.execute("INSERT INTO items VALUES (\(1), \("never"))")
        }
      }
      let trailingRead = Task {
        try await pool.read { try $0.fetchOne("SELECT count(*) FROM items", as: Int.self) }
      }
      for _ in 0..<100 { await Task.yield() }
      write.cancel()
      await #expect(throws: CancellationError.self) {
        try await write.value
      }

      // The trailing read was queued behind the write and is released by its cancellation,
      // rather than waiting on a write that will never run.
      gate.open()
      try await read.value
      #expect(try await trailingRead.value == 0)
    }
  }
#endif
