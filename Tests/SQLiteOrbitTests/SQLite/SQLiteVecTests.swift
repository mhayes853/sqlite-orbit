#if Vectors && BuiltInSQLite && !Turso
  import Testing
  @testable import SQLiteOrbit

  @Suite(.libraryHooks)
  struct SQLiteVecTests {
    @Test(arguments: SQLiteTestDriver.allCases)
    func configuredConnectionsCanQueryVectorsAndRollBack(_ driver: SQLiteTestDriver) async throws {
      try await driver.withDatabase(
        configuration: vecConfiguration(),
        schema: "CREATE VIRTUAL TABLE embeddings USING vec0(embedding float[3])"
      ) { database in
        let version = try await database.read {
          try $0.fetchOne("SELECT vec_version()", as: String.self)
        }
        #expect(try #require(version).hasPrefix("v0."))

        try await database.write {
          try $0.executeScript(
            """
            INSERT INTO embeddings(rowid, embedding) VALUES
              (1, vec_f32('[0,0,0]')),
              (2, vec_f32('[1,0,0]')),
              (3, vec_f32('[2,0,0]'));
            """
          )
        }
        let nearest = try await database.read {
          try $0.fetchAll(
            """
            SELECT rowid FROM embeddings
            WHERE embedding MATCH vec_f32('[0.1,0,0]') AND k = 2
            ORDER BY distance
            """,
            as: Int64.self
          )
        }
        #expect(nearest == [1, 2])

        await #expect(throws: TestError()) {
          try await database.write {
            try $0.execute("INSERT INTO embeddings VALUES (4, vec_f32('[4,0,0]'))")
            throw TestError()
          }
        }
        #expect(
          try await database.read {
            try $0.fetchOne("SELECT count(*) FROM embeddings", as: Int64.self)
          } == 3
        )
      }
    }

    #if StructuredQueries
      @Test
      func structuredQueriesReadTheLoadedVecBuild() async throws {
        let database = try SQLiteQueue(path: .memory, configuration: vecConfiguration())
        let (version, debug, expected) = try await database.read { transaction in
          (
            try #sql("SELECT \(Vec.version())", as: String.self).fetchOne(transaction),
            try #sql("SELECT \(Vec.debug())", as: String.self).fetchOne(transaction),
            try transaction.fetchOne("SELECT vec_version()", as: String.self)
          )
        }
        #expect(version == expected)
        #expect(try #require(debug).contains("Version: "))
      }
    #endif

    @Test
    func everyPoolConnectionHasVecBeforeUserSetupAndAfterReopening() async throws {
      let setups = TestCounter()
      var configuration = try vecConfiguration()
      configuration.setups.append(
        SQLiteSetup { connection in
          // Vec must already be present in both the writer and each reader.
          try connection.execute("SELECT vec_version()")
          setups.increment()
        }
      )
      try await withTestDatabaseFile { file in
        for _ in 0..<2 {
          let pool = try file.pool(configuration: configuration, readerCount: 3)
          // Readers open as reads need them, so three reads held at once open all three.
          let gate = TestGate()
          let reads = (0..<3)
            .map { _ in
              Task {
                try await pool.read { transaction in
                  try gate.enter()
                  return try transaction.fetchOne("SELECT vec_length('[1,2,3]')", as: Int64.self)
                }
              }
            }
          try await gate.waitUntilEntered(3)
          gate.open()
          for read in reads { #expect(try await read.value == 3) }
        }
      }
      #expect(setups.value == 8)
    }

    @Test
    func unsupportedRuntimeFailsDuringRegistrationEvenWithASystemName() throws {
      let opens = TestCounter()
      var configuration = SQLiteConfiguration.default
      configuration.library.name = "system SQLite"
      configuration.library.extensions = nil
      configuration.library.connections.open = LibraryHooks.open { _, _, _, _ in
        opens.increment()
        return SQLiteResultCode.ok.rawValue
      }
      #expect(
        throws: SQLiteFeatureUnavailableError(libraryName: "system SQLite", feature: .sqliteVec)
      ) {
        try configuration.registerSQLiteVec()
      }
      #expect(opens.value == 0)
    }

    @Test
    func registrationIsExplicitAndUsesTheSelectedLibrary() throws {
      let opens = TestCounter()
      let registrations = TestCounter()
      var configuration = SQLiteConfiguration.default
      configuration.library.extensions = SQLiteLibrary.Extensions(
        autoExtensions: SQLiteLibrary.AutoExtensions(
          register: LibraryHooks.registerAutoExtension { _ in
            registrations.increment()
            return SQLiteResultCode.busy.rawValue
          },
          cancel: { _ in 0 }
        )
      )
      configuration.library.connections.open = LibraryHooks.open { _, _, _, _ in
        opens.increment()
        return SQLiteResultCode.ok.rawValue
      }
      configuration = SQLiteConfiguration(library: configuration.library)
      #expect(configuration.setups.isEmpty)
      #expect(registrations.value == 0)
      let error = #expect(throws: SQLiteError.self) {
        try configuration.registerSQLiteVec()
      }
      #expect(error?.code == .busy)
      #expect(registrations.value == 1)
      #expect(opens.value == 0)
    }

    #if !canImport(Darwin)
      @Test
      func initializerRejectsAMissingAPITableWithoutCallingVec() throws {
        var configuration = SQLiteConfiguration.default
        configuration.library.extensions = SQLiteLibrary.Extensions(
          autoExtensions: SQLiteLibrary.AutoExtensions(
            register: { initializer in
              let callback = unsafeBitCast(initializer, to: SQLiteExtensionInitializer.self)
              return callback(nil, nil, nil)
            },
            cancel: { _ in 0 }
          )
        )
        let error = #expect(throws: SQLiteError.self) {
          try configuration.registerSQLiteVec()
        }
        #expect(error?.code == .error)
      }

      @Test
      func initializerRejectsASecondLibraryAndLeavesTheFirstWorking() throws {
        let database = try SQLiteQueue(path: .memory, configuration: vecConfiguration())
        var other = SQLiteConfiguration.default
        other.library.extensions = SQLiteLibrary.Extensions(
          autoExtensions: SQLiteLibrary.AutoExtensions(
            register: { initializer in
              // Another library's API table, with every entry present. None may be called.
              let table = UnsafeMutableRawPointer.allocate(byteCount: 8192, alignment: 16)
              defer { table.deallocate() }
              table.initializeMemory(as: UInt8.self, repeating: 1, count: 8192)
              let callback = unsafeBitCast(initializer, to: SQLiteExtensionInitializer.self)
              return callback(nil, nil, UnsafeRawPointer(table))
            },
            cancel: { _ in 0 }
          )
        )
        let error = #expect(throws: SQLiteError.self) { try other.registerSQLiteVec() }
        #expect(error?.code == .error)
        #expect(
          try database.readBlocking {
            try $0.fetchOne("SELECT vec_length('[1,2,3]')", as: Int64.self)
          } == 3
        )
      }
    #endif

    #if canImport(Darwin) && SystemSQLite
      @Test
      func appleSystemInitializationDoesNotDependOnItsDiagnosticName() throws {
        var configuration = SQLiteConfiguration.default
        configuration.library.name = "renamed system library"
        #expect(configuration.library.extensions?.autoExtensions == nil)
        try configuration.registerSQLiteVec()
        let database = try SQLiteQueue(path: ":memory:", configuration: configuration)
        #expect(
          try database.readBlocking {
            try $0.fetchOne("SELECT vec_length('[1,2,3]')", as: Int64.self)
          } == 3
        )
      }
    #endif
  }

  func vecConfiguration() throws -> SQLiteConfiguration {
    var configuration = SQLiteConfiguration.default
    try configuration.registerSQLiteVec()
    return configuration
  }
#endif
