#if SystemSQLite
  import CSQLite3
  @testable import SQLiteOrbit
  import Testing

  @Test
  func systemConstantsMatchTheSQLiteHeaders() {
    #expect(SQLiteResultCode.ok.rawValue == SQLITE_OK)
    #expect(SQLiteResultCode.error.rawValue == SQLITE_ERROR)
    #expect(SQLiteResultCode.busy.rawValue == SQLITE_BUSY)
    #expect(SQLiteResultCode.locked.rawValue == SQLITE_LOCKED)
    #expect(SQLiteResultCode.readOnly.rawValue == SQLITE_READONLY)
    #expect(SQLiteResultCode.interrupt.rawValue == SQLITE_INTERRUPT)
    #expect(SQLiteResultCode.ioError.rawValue == SQLITE_IOERR)
    #expect(SQLiteResultCode.corrupt.rawValue == SQLITE_CORRUPT)
    #expect(SQLiteResultCode.full.rawValue == SQLITE_FULL)
    #expect(SQLiteResultCode.cantOpen.rawValue == SQLITE_CANTOPEN)
    #expect(SQLiteResultCode.constraint.rawValue == SQLITE_CONSTRAINT)
    #expect(SQLiteResultCode.mismatch.rawValue == SQLITE_MISMATCH)
    #expect(SQLiteResultCode.misuse.rawValue == SQLITE_MISUSE)
    #expect(SQLiteResultCode.auth.rawValue == SQLITE_AUTH)
    #expect(SQLiteResultCode.notADatabase.rawValue == SQLITE_NOTADB)
    #expect(SQLiteResultCode.row.rawValue == SQLITE_ROW)
    #expect(SQLiteResultCode.done.rawValue == SQLITE_DONE)

    #expect(SQLiteOpenFlags.readOnly.rawValue == SQLITE_OPEN_READONLY)
    #expect(SQLiteOpenFlags.readWrite.rawValue == SQLITE_OPEN_READWRITE)
    #expect(SQLiteOpenFlags.create.rawValue == SQLITE_OPEN_CREATE)
    #expect(SQLiteOpenFlags.uri.rawValue == SQLITE_OPEN_URI)
    #expect(SQLiteOpenFlags.memory.rawValue == SQLITE_OPEN_MEMORY)
    #expect(SQLiteOpenFlags.noMutex.rawValue == SQLITE_OPEN_NOMUTEX)
    #expect(SQLiteOpenFlags.fullMutex.rawValue == SQLITE_OPEN_FULLMUTEX)
    #expect(SQLiteOpenFlags.sharedCache.rawValue == SQLITE_OPEN_SHAREDCACHE)
    #expect(SQLiteOpenFlags.privateCache.rawValue == SQLITE_OPEN_PRIVATECACHE)

    #expect(SQLitePrepareFlags.persistent.rawValue == UInt32(SQLITE_PREPARE_PERSISTENT))
    #expect(SQLitePrepareFlags.normalize.rawValue == UInt32(SQLITE_PREPARE_NORMALIZE))
    #expect(SQLitePrepareFlags.noVirtualTable.rawValue == UInt32(SQLITE_PREPARE_NO_VTAB))

    #expect(SQLiteColumnType.integer.rawValue == SQLITE_INTEGER)
    #expect(SQLiteColumnType.float.rawValue == SQLITE_FLOAT)
    #expect(SQLiteColumnType.text.rawValue == SQLITE_TEXT)
    #expect(SQLiteColumnType.blob.rawValue == SQLITE_BLOB)
    #expect(SQLiteColumnType.null.rawValue == SQLITE_NULL)

    #expect(SQLiteFunctionFlags.utf8.rawValue == SQLITE_UTF8)
    #expect(SQLiteFunctionFlags.deterministic.rawValue == SQLITE_DETERMINISTIC)
    #expect(SQLiteFunctionFlags.directOnly.rawValue == SQLITE_DIRECTONLY)
    #expect(SQLiteFunctionFlags.innocuous.rawValue == SQLITE_INNOCUOUS)
  }

  @Test
  func resultCodesReportSuccessThroughTheirExtendedBits() {
    #expect(SQLiteResultCode.ok.isSuccess)
    #expect(SQLiteResultCode.row.isSuccess)
    #expect(SQLiteResultCode.done.isSuccess)
    // `SQLITE_OK_LOAD_PERMANENTLY` is 256; `SQLITE_BUSY_SNAPSHOT` is 517.
    #expect(SQLiteResultCode(rawValue: 256).isSuccess)
    #expect(SQLiteResultCode(rawValue: 256).primary == .ok)
    #expect(!SQLiteResultCode.busy.isSuccess)
    #expect(!SQLiteResultCode(rawValue: 517).isSuccess)
    #expect(SQLiteResultCode(rawValue: 517).primary == .busy)
  }
#endif
