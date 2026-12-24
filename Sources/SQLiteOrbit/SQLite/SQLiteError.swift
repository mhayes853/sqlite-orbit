/// An error reported by SQLite.
///
/// Every failure the engine surfaces from a statement is one of these, carrying the code SQLite
/// returned, the message it had for the connection, and the SQL that was running.
///
/// ```swift
/// do {
///   try await database.write { transaction in
///     try transaction.execute("INSERT INTO reminders (id, title) VALUES (1, \("Get milk"))")
///   }
/// } catch let error as SQLiteError where error.primaryCode == .constraint {
///   print(error.message ?? "")
/// }
/// ```
public struct SQLiteError: Error, Hashable, Sendable {
  /// The extended result code, which carries the primary code in its low byte.
  public let code: SQLiteResultCode

  /// The message SQLite associated with the failing connection, when one was available.
  public let message: String?

  /// The SQL being prepared or run when the failure was reported.
  public let sql: String?

  /// Creates an error describing a SQLite failure.
  ///
  /// - Parameters:
  ///   - code: The result code SQLite returned.
  ///   - message: The message SQLite associated with the connection, when there was one.
  ///   - sql: The SQL that was running.
  public init(code: SQLiteResultCode, message: String? = nil, sql: String? = nil) {
    self.code = code
    self.message = message
    self.sql = sql
  }

  /// The primary result code, with any extended result bits removed.
  public var primaryCode: SQLiteResultCode {
    code.primary
  }

  /// Whether the statement failed because another connection held a lock it needed.
  ///
  /// This is the error worth retrying: nothing was wrong with the statement, it simply lost a race
  /// for the database, and the same work may succeed once the other connection finishes. It covers
  /// `SQLITE_BUSY`, which another connection or process causes, and `SQLITE_LOCKED`, which a
  /// conflict within the same connection or with one sharing its cache causes, along with every
  /// extended code of either, such as the `SQLITE_BUSY_SNAPSHOT` a stale WAL read transaction
  /// gets on trying to write.
  ///
  /// ```swift
  /// do {
  ///   try await database.write { try $0.execute("DELETE FROM reminders") }
  /// } catch let error as SQLiteError where error.isBusy {
  ///   // Try again later.
  /// }
  /// ```
  ///
  /// A connection's ``SQLiteConfiguration/busyPolicy`` has already waited before this is thrown,
  /// so a retry that happens at once is unlikely to fare better.
  public var isBusy: Bool {
    primaryCode == .busy || primaryCode == .locked
  }

  /// Whether the statement stopped because it was interrupted with `sqlite3_interrupt`.
  ///
  /// Unlike ``isBusy``, this is not a failure to retry: something asked for the work to stop, and
  /// it did. A database's own accesses already report their task's cancellation as a
  /// `CancellationError` instead, so this is seen from work run through
  /// ``SQLiteTransaction/sqliteConnection`` or a connection interrupted by other means.
  ///
  /// ```swift
  /// catch let error as SQLiteError where error.isInterruption {
  ///   // The work was cancelled, not failed. Report nothing.
  /// }
  /// ```
  public var isInterruption: Bool {
    primaryCode == .interrupt
  }

  @usableFromInline
  static func reported(
    by library: borrowing SQLiteLibrary,
    on connection: OpaquePointer?,
    code: Int32,
    sql: String?
  ) -> SQLiteError {
    let message = library.connections.errorMessage(connection).map { String(cString: $0) }
    // `extended_errcode` carries the same failure with more detail, but only when it is still
    // describing the failure we were handed.
    let extended = library.connections.extendedErrorCode(connection)
    let resolved = (extended & 0xff) == (code & 0xff) ? extended : code
    return SQLiteError(code: SQLiteResultCode(rawValue: resolved), message: message, sql: sql)
  }
}

extension SQLiteLibrary {
  // Throws what the connection reports unless a call into the library returned `expected`. The SQL
  // is only read for the error.
  @inline(__always)
  func check(
    _ code: Int32,
    is expected: SQLiteResultCode = .ok,
    on connection: OpaquePointer,
    sql: @autoclosure () -> String? = nil
  ) throws {
    guard code == expected.rawValue else {
      throw SQLiteError.reported(by: self, on: connection, code: code, sql: sql())
    }
  }

  // Unwraps a group of functions that only some builds of SQLite provide.
  func require<Group>(_ group: Group?, for feature: SQLiteLibraryFeature) throws -> Group {
    guard let group else { throw unavailable(feature) }
    return group
  }

  func unavailable(_ feature: SQLiteLibraryFeature) -> SQLiteFeatureUnavailableError {
    SQLiteFeatureUnavailableError(libraryName: name, feature: feature)
  }
}

extension SQLiteError: CustomStringConvertible {
  /// The code, SQLite's message, and the SQL that was running.
  public var description: String {
    var description = "SQLite error \(code.rawValue)"
    if let message {
      description += ": \(message)"
    }
    if let sql {
      description += " (while running: \(sql))"
    }
    return description
  }
}
