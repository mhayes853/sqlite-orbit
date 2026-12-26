#if BuiltInSQLite
  import Foundation
  import Testing

  @testable import SQLiteOrbit

  @Suite
  struct SQLiteDatabaseMetadataTests {
    @Test
    func aPoolReportsTheConfigurationItWasGivenRatherThanTheWALModeItSwitchesTo() async throws {
      try await withTestDatabaseFile("metadata") { file in
        var configuration = SQLiteConfiguration.default
        configuration.setups = [.sql("PRAGMA cache_size = 100")]
        let pool = try file.pool(configuration: configuration, readerCount: 3)
        let mode = try await pool.readWithoutTransaction { connection in
          try connection.fetchOne("SELECT * FROM pragma_journal_mode") { $0[0].textValue ?? "" }
        }

        #expect(mode == "wal")
        #expect(pool.metadata.path == file.path)
        #expect(pool.metadata.configuration.journalMode == nil)
        #expect(pool.metadata.configuration.setups.count == 1)
        #expect(pool.metadata.readerCount == 3)
        #expect(try await pool.read { $0.configuration.setups.count } == 1)
        #expect(try await pool.write { $0.configuration.setups.count } == 1)
        #expect(try await pool.writeWithoutTransaction { $0.configuration.setups.count } == 1)
      }
    }

    @Test
    func anIPCDatabaseForwardsQueueMetadata() throws {
      var configuration = SQLiteConfiguration.default
      configuration.setups = [.sql("PRAGMA cache_size = 100")]
      let queue = try SQLiteQueue(path: .memory, configuration: configuration)
      let database = OrbitIPCDatabase(writer: queue, transport: InMemoryIPCTransport())

      let metadata = try #require(database.metadata)
      #expect(metadata.path == .memory)
      #expect(metadata.configuration.setups.count == 1)
      #expect(metadata.readerCount == 1)
    }

    @Test
    func anIPCDatabaseOverACustomWriterHasNoMetadata() throws {
      let writer = AnnouncingTestDatabase(try SQLiteQueue(path: .memory))
      let database = OrbitIPCDatabase(writer: writer, transport: InMemoryIPCTransport())

      #expect(database.metadata == nil)
    }
  }
#endif
