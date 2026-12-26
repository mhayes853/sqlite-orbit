#if BuiltInSQLite && Foundation
  import _SQLiteOrbitFoundation
  import Testing

  @testable import SQLiteOrbit

  #if StructuredQueries
    import StructuredQueriesSQLite
  #endif

  @Suite
  struct RawSQLFoundationTests {
    // 2018-01-29 00:08:00.125 UTC, which has a fractional second to lose.
    private let date = Date(timeIntervalSince1970: 1_517_184_480.125)
    private let uuid = UUID(uuidString: "DEADBEEF-DEAD-BEEF-DEAD-BEEFDEADBEEF")!

    @Test
    func foundationBindingsUseTheirStoredSpellingAndDecodeBack() throws {
      let data = Data([0xde, 0xad])
      let missing: Date? = nil
      let sql: SQL = "VALUES (\(date), \(uuid), \(data), \(missing), \(uuid as UUID?))"
      #expect(sql.text == "VALUES (?, ?, ?, ?, ?)")
      let bindings = sql.bindings
      try #require(
        bindings == [
          .text("2018-01-29 00:08:00.125"),
          .text("deadbeef-dead-beef-dead-beefdeadbeef"),
          .blob([0xde, 0xad]),
          .null,
          .text("deadbeef-dead-beef-dead-beefdeadbeef")
        ]
      )
      #expect(bindings[0].dateValue == date)
      #expect(bindings[1].uuidValue == uuid)
      #expect(bindings[2].dataValue == data)
      #expect(bindings[3].dateValue == nil)
      #expect(bindings[0].uuidValue == nil)
      #expect(bindings[1].dataValue == nil)
    }

    #if StructuredQueries
      @Test
      func sqlBindsDatesAndUUIDsByteForByteAsStructuredQueriesDoes() async throws {
        let raw: SQL = "SELECT \(date), \(uuid)"
        let structured = SQL(fragment: #sql("SELECT \(date), \(uuid)", as: Void.self).query)
        #expect(raw == structured)

        let database = try inMemoryDatabase()
        let stored = try await database.write { transaction in
          try transaction.execute("CREATE TABLE t (source TEXT, date, id)")
          try transaction.execute("INSERT INTO t VALUES ('raw', \(date), \(uuid))")
          try #sql("INSERT INTO t VALUES ('structured', \(date), \(uuid))", as: Void.self)
            .execute(transaction)
          return try transaction.fetchAll("SELECT hex(date), hex(id) FROM t ORDER BY source") {
            ($0[0].textValue ?? "", $0[1].textValue ?? "")
          }
        }
        #expect(stored.count == 2)
        #expect(stored[0] == stored[1])
      }

      @Test
      func fragmentsLowerTheirBindingsAsTheQueryBuilderAlwaysHas() async throws {
        let fragment: QueryFragment =
          "VALUES (\(bind: true), \(bind: 1.5), \(bind: "a"), \(bind: [UInt8]([1])))"
        let sql = SQL(fragment: fragment)
        #expect(sql.text == "VALUES (?, ?, ?, ?)")
        #expect(sql.bindings == [.integer(1), .real(1.5), .text("a"), .blob([1])])
        let parts = try sql.validatedParts()
        #expect(parts.contains(.binding(.text("a"))))
        #expect(SQL(parts: parts) == sql)

        // An unsigned integer past `Int64.max` cannot be stored, which binding reports.
        let overflowing = SQL(fragment: "SELECT \(QueryBinding.uint(.max))")
        #expect(throws: (any Error).self) { try overflowing.validatedParts() }
        let database = try inMemoryDatabase()
        await #expect(throws: (any Error).self) {
          try await database.read { transaction in
            try transaction.fetchOne(overflowing) { $0[0] }
          }
        }
      }
    #endif
  }
#endif
