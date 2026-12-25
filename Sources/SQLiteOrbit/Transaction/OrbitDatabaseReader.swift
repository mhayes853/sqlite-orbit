/// A native SQLite database that lends read transactions.
///
/// The concrete transaction type deliberately makes this a seam between the package's native
/// queue and pool implementations, not a general-purpose driver abstraction.
///
/// ```swift
/// func countReminders(in database: some OrbitDatabaseReader) async throws -> Int64 {
///   try await database.read { transaction in
///     try transaction.fetchOne("SELECT count(*) FROM reminders") { $0[0].integerValue ?? 0 } ?? 0
///   }
/// }
/// ```
public protocol OrbitDatabaseReader: Sendable {
  /// Runs `body` in a read transaction.
  ///
  /// The transaction sees one consistent snapshot for its whole duration. Which writes that
  /// snapshot includes, and what the read waits for, is the conforming type's to document. The
  /// default implementation is ``readWithoutTransaction(_:)`` with a transaction around `body`, so
  /// the read is admitted the way the type documents for that method.
  ///
  /// - Parameter body: Receives the transaction. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, a ``SQLiteError`` when the transaction cannot be opened, or
  ///   `CancellationError` when the task was cancelled while waiting or running.
  func read<Result: Sendable>(
    _ body: sending (borrowing SQLiteReadTransaction) throws -> Result
  ) async throws -> Result

  /// Runs `body` in a read transaction, blocking the calling thread until it finishes.
  ///
  /// The default implementation is ``readWithoutTransactionBlocking(_:)`` with a transaction
  /// around `body`, so the read is admitted the way the conforming type documents for that method.
  ///
  /// - Important: Never call this from a task, and never from inside another access on this
  ///   database: the nested access may wait for a connection the outer one still holds. Blocking a
  ///   thread of Swift's cooperative pool starves the machinery the rest of the database runs on.
  ///
  /// - Parameter body: Receives the transaction. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, or a ``SQLiteError`` when the transaction cannot be opened.
  func readBlocking<Result: Sendable>(
    _ body: sending (borrowing SQLiteReadTransaction) throws -> Result
  ) throws -> Result

  /// Runs `body` with a connection that reads outside a transaction.
  ///
  /// Each statement runs in its own implicit transaction, so consecutive statements may see
  /// different states of the database. Call ``SQLiteReadConnection/transaction(observer:_:)`` for a
  /// consistent snapshot. A ``SQLiteReadConnection/busyPolicy`` that `body` changes is restored
  /// when the access ends, even when `body` throws. Any other pragma that `body` changes stays
  /// changed on the connection, so restore it before returning.
  ///
  /// ```swift
  /// let integrity = try await database.readWithoutTransaction { connection in
  ///   try connection.fetchAll("PRAGMA integrity_check") { $0[0].textValue ?? "" }
  /// }
  /// ```
  ///
  /// - Parameter body: Receives the connection. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, a ``SQLiteError`` when a statement fails, or
  ///   `CancellationError` when the task was cancelled while waiting or running.
  func readWithoutTransaction<Result: Sendable>(
    _ body: sending (borrowing SQLiteReadConnection) throws -> Result
  ) async throws -> Result

  /// Runs `body` with a connection that reads outside a transaction, blocking the calling thread
  /// until it finishes.
  ///
  /// - Important: Never call this from a task, and never from inside another access on this
  ///   database: the nested access may wait for a connection the outer one still holds. Blocking a
  ///   thread of Swift's cooperative pool starves the machinery the rest of the database runs on.
  ///
  /// ```swift
  /// let integrity = try database.readWithoutTransactionBlocking { connection in
  ///   try connection.fetchAll("PRAGMA integrity_check") { $0[0].textValue ?? "" }
  /// }
  /// ```
  ///
  /// - Parameter body: Receives the connection. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, or a ``SQLiteError`` when a statement fails.
  func readWithoutTransactionBlocking<Result: Sendable>(
    _ body: sending (borrowing SQLiteReadConnection) throws -> Result
  ) throws -> Result
}

extension OrbitDatabaseReader {
  // A transactional access is the non-transactional one with a transaction around `body`, so a
  // conforming type decides how accesses are admitted in one place.
  public func read<Result: Sendable>(
    _ body: sending (borrowing SQLiteReadTransaction) throws -> Result
  ) async throws -> Result {
    try await readWithoutTransaction { try $0.transaction(body) }
  }

  public func readBlocking<Result: Sendable>(
    _ body: sending (borrowing SQLiteReadTransaction) throws -> Result
  ) throws -> Result {
    try readWithoutTransactionBlocking { try $0.transaction(body) }
  }
}

/// A native SQLite database that lends read and write transactions.
///
/// ```swift
/// func complete(_ id: Int, in database: some OrbitDatabaseWriter) async throws {
///   try await database.write { transaction in
///     try transaction.execute("UPDATE reminders SET isCompleted = \(true) WHERE id = \(id)")
///   }
/// }
/// ```
public protocol OrbitDatabaseWriter: OrbitDatabaseReader {
  /// Runs `body` in a barrier write transaction, committing it when `body` returns.
  ///
  /// A `body` that throws rolls the transaction back, so nothing it wrote is kept.
  /// The write waits for earlier accesses through this database writer to finish and prevents
  /// later accesses through it from beginning until the transaction completes. The default
  /// implementation is ``writeWithoutTransaction(_:)`` with a transaction around `body`, so the
  /// write is admitted the way the conforming type documents for that method.
  ///
  /// - Parameter body: Receives the transaction. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, a ``SQLiteError`` when the transaction cannot be opened or
  ///   committed, or `CancellationError` when the task was cancelled while waiting or running.
  func write<Result: Sendable>(
    _ body: sending (borrowing SQLiteWriteTransaction) throws -> Result
  ) async throws -> Result

  /// Runs `body` in a barrier write transaction, blocking the calling thread until it finishes.
  ///
  /// The default implementation is ``writeWithoutTransactionBlocking(_:)`` with a transaction
  /// around `body`, so the write is admitted the way the conforming type documents for that
  /// method.
  ///
  /// - Important: Never call this from a task, and never from inside another access on this
  ///   database: the nested access may wait for a connection the outer one still holds. Blocking a
  ///   thread of Swift's cooperative pool starves the machinery the rest of the database runs on.
  ///
  /// - Parameter body: Receives the transaction. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, or a ``SQLiteError`` when the transaction cannot be opened
  ///   or committed.
  func writeBlocking<Result: Sendable>(
    _ body: sending (borrowing SQLiteWriteTransaction) throws -> Result
  ) throws -> Result

  /// Runs `body` with a connection that writes outside a transaction.
  ///
  /// Each statement commits on its own as it finishes, so a `body` that throws leaves every
  /// statement before the failing one committed. Group statements that must commit together with
  /// ``SQLiteWriteConnection/transaction(mode:observer:_:)``. This is for the work a transaction gets in the way
  /// of, such as turning foreign keys off, which has no effect inside one.
  /// The access is a barrier like ``write(_:)``.
  ///
  /// The ``SQLiteWriteConnection/busyPolicy`` and foreign key enforcement that `body` changes
  /// through the connection are restored when the access ends, even when `body` throws. Any other
  /// pragma that `body` changes stays changed on the connection, so restore it before returning.
  ///
  /// ```swift
  /// try await database.writeWithoutTransaction { connection in
  ///   try connection.setForeignKeysEnabled(false)
  ///   try connection.transaction { transaction in
  ///     try transaction.execute("DROP TABLE reminders")
  ///   }
  /// }
  /// ```
  ///
  /// - Parameter body: Receives the connection. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, a ``SQLiteError`` when a statement fails, or
  ///   `CancellationError` when the task was cancelled while waiting or running.
  func writeWithoutTransaction<Result: Sendable>(
    _ body: sending (borrowing SQLiteWriteConnection) throws -> Result
  ) async throws -> Result

  /// Runs `body` with a connection that writes outside a transaction, blocking the calling thread
  /// until it finishes.
  ///
  /// Each statement commits on its own as it finishes. The busy policy and foreign key
  /// enforcement that `body` changes through the connection are restored when the access ends;
  /// any other pragma that `body` changes stays changed on the connection, so restore it before
  /// returning. The access is a barrier like ``writeBlocking(_:)``.
  ///
  /// - Important: Never call this from a task, and never from inside another access on this
  ///   database: the nested access may wait for a connection the outer one still holds. Blocking a
  ///   thread of Swift's cooperative pool starves the machinery the rest of the database runs on.
  ///
  /// ```swift
  /// try database.writeWithoutTransactionBlocking { connection in
  ///   try connection.execute("VACUUM")
  /// }
  /// ```
  ///
  /// - Parameter body: Receives the connection. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, or a ``SQLiteError`` when a statement fails.
  func writeWithoutTransactionBlocking<Result: Sendable>(
    _ body: sending (borrowing SQLiteWriteConnection) throws -> Result
  ) throws -> Result
}

extension OrbitDatabaseWriter {
  public func write<Result: Sendable>(
    _ body: sending (borrowing SQLiteWriteTransaction) throws -> Result
  ) async throws -> Result {
    try await writeWithoutTransaction { try $0.transaction(body) }
  }

  public func writeBlocking<Result: Sendable>(
    _ body: sending (borrowing SQLiteWriteTransaction) throws -> Result
  ) throws -> Result {
    try writeWithoutTransactionBlocking { try $0.transaction(body) }
  }
}

/// A native SQLite database that can run explicitly concurrent write transactions.
///
/// Concurrent writes may overlap reads and other concurrent writes through the same database
/// writer. A conflict between overlapping writes is surfaced as an error; transaction bodies are
/// never replayed implicitly.
public protocol OrbitConcurrentDatabaseWriter: OrbitDatabaseWriter {
  /// Runs `body` in a concurrent write transaction, committing it when `body` returns.
  ///
  /// - Parameter body: Receives the transaction. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, or a ``SQLiteError`` when the transaction cannot be opened
  ///   or committed, including when it conflicts with another concurrent write.
  func concurrentWrite<Result: Sendable>(
    _ body: sending (borrowing SQLiteWriteTransaction) throws -> Result
  ) async throws -> Result

  /// Runs `body` in a concurrent write transaction, blocking the calling thread until it finishes.
  ///
  /// Calls made from different threads may run concurrently.
  ///
  /// - Important: Never call this from a task. Blocking a thread of Swift's cooperative pool
  ///   starves the machinery the rest of the database runs on.
  ///
  /// - Parameter body: Receives the transaction. It cannot escape the call.
  /// - Returns: Whatever `body` returned.
  /// - Throws: Whatever `body` threw, or a ``SQLiteError`` when the transaction cannot be opened
  ///   or committed, including when it conflicts with another concurrent write.
  func concurrentWriteBlocking<Result: Sendable>(
    _ body: sending (borrowing SQLiteWriteTransaction) throws -> Result
  ) throws -> Result
}
