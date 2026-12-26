#if BuiltInSQLite
  import Testing

  @testable import SQLiteOrbit

  @Suite(.libraryHooks)
  struct SQLiteErrorTests {
    @Test(
      arguments: [
        // `SQLITE_BUSY`, then its `_RECOVERY`, `_SNAPSHOT`, and `_TIMEOUT` extended codes.
        5, 261, 517, 773,
        // `SQLITE_LOCKED`, then its `_SHAREDCACHE` and `_VTAB` extended codes.
        6, 262, 518
      ] as [Int32]
    )
    func everyBusyOrLockedCodeIsBusy(_ code: Int32) {
      let error = SQLiteError(code: SQLiteResultCode(rawValue: code))
      #expect(error.isBusy)
      #expect(!error.isInterruption)
    }

    @Test(
      arguments: [
        // `SQLITE_ERROR`, `SQLITE_CONSTRAINT`, and `SQLITE_INTERRUPT`.
        1, 19, 9,
        // `SQLITE_IOERR_LOCK`, which is about a lock yet is an I/O failure rather than contention.
        3850,
        // `SQLITE_CONSTRAINT_UNIQUE`, whose extended bits must not be mistaken for a busy code.
        2067
      ] as [Int32]
    )
    func otherCodesAreNotBusyAndOnlyAnInterruptIsAnInterruption(_ code: Int32) {
      let error = SQLiteError(code: SQLiteResultCode(rawValue: code))
      #expect(!error.isBusy)
      #expect(error.isInterruption == (code == SQLiteResultCode.interrupt.rawValue))
    }
  }
#endif
