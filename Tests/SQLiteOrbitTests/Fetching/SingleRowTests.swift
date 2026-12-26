#if StructuredQueries
  import StructuredQueriesSQLite

  #if BuiltInSQLite
    import Testing

    import SQLiteOrbit

    @Suite
    struct SingleRowTests {
      @MainActor
      @Test(arguments: ["mutation", "identity", "constraint"], [false, true])
      func failedUpdatePreservesDataAndASuccessfulSaveClearsTheError(
        failure: String,
        blocking: Bool
      ) async throws {
        let database = try await settingsDatabase()
        try await database.write { try Settings.defaultValue.save(in: $0) }
        @SingleRow(Settings.self, database: database) var settings
        if failure == "constraint" {
          try await database.write {
            try $0.executeScript(
              "CREATE TRIGGER reject_update BEFORE UPDATE ON settings BEGIN SELECT RAISE(ABORT, 'refused'); END"
            )
          }
        }
        do {
          let mutation: @Sendable (inout Settings) throws -> Void = { value in
            value.theme = "dark"
            if failure == "mutation" { throw TestError() }
            if failure == "identity" { value = Settings(id: 1, theme: "changed", launchCount: 0) }
          }
          if blocking {
            try $settings.updateBlocking(mutation)
          } else {
            try await $settings.update(mutation)
          }
          Issue.record("The update should fail for \(failure)")
        } catch {
          switch failure {
          case "mutation": #expect(error is TestError)
          case "identity": #expect(error is OrbitRowIdentityMismatchError)
          default: #expect((error as? SQLiteError)?.primaryCode == .constraint)
          }
        }
        #expect(!$settings.isSaving)
        #expect($settings.saveError != nil)
        let unchanged = try await database.read { try Settings.find(in: $0) }
        #expect(unchanged == Settings.defaultValue)
        if failure == "constraint" {
          try await database.write { try $0.execute("DROP TRIGGER reject_update") }
        }
        var replacement = Settings.defaultValue
        replacement.theme = "dark"
        if blocking {
          try $settings.updateBlocking { [replacement] in $0 = replacement }
        } else {
          try await $settings.save(replacement)
        }
        #expect(!$settings.isSaving)
        #expect($settings.saveError == nil)
        let persisted = try await database.read { try Settings.find(in: $0) }
        #expect(persisted == replacement)
      }

      @Test
      func anEmptyOrEmptiedTableReadsItsDefaultWithoutInsertingIt() async throws {
        let database = try await settingsDatabase()

        @SingleRow(Settings.self, database: database) var settings

        #expect(settings == .defaultValue)
        #expect(!$settings.isLoading)
        #expect($settings.loadError == nil)
        let count = try await database.read { try Settings.all.fetchCount($0) }
        #expect(count == 0)

        // Saving replaces the default, and deleting the singleton restores it.
        try await $settings.save(Settings(id: 0, theme: "dark", launchCount: 4))
        try await waitUntil { settings.theme == "dark" && settings.launchCount == 4 }
        try await database.write { transaction in
          try Settings.find(0).delete().execute(transaction)
        }
        try await waitUntil { settings == .defaultValue }
      }

      @MainActor
      @Test(arguments: [false, true])
      func updatingAnEmptyTableInsertsAndObservesTheSingleton(blocking: Bool) async throws {
        let database = try await settingsDatabase()

        @SingleRow(Settings.self, database: database) var settings

        let mutation: @Sendable (inout Settings) -> String = { settings in
          let previousTheme = settings.theme
          settings.theme = "dark"
          settings.launchCount += 1
          return previousTheme
        }

        let previousTheme =
          if blocking { try $settings.updateBlocking(mutation) } else {
            try await $settings.update(mutation)
          }
        #expect(previousTheme == "system")
        try await waitUntil { settings.theme == "dark" && settings.launchCount == 1 }
        let persisted = try await database.read { transaction in
          try Settings.all.find(transaction, key: 0)
        }
        #expect(persisted == Settings(id: 0, theme: "dark", launchCount: 1))
        #expect(!$settings.isSaving)
        #expect($settings.saveError == nil)
      }

      @MainActor
      @Test(arguments: [false, true])
      func updatingAStalePropertyPreservesAnotherWritersChanges(blocking: Bool) async throws {
        try await withTestDatabaseFile { file in
          let database = try await settingsDatabase(path: file.path)
          @SingleRow(Settings.self, database: database) var settings
          #expect(settings == .defaultValue)

          // An independent queue commits without notifying this property.
          let peer = try file.queue()
          try await peer.write { try Settings(id: 0, theme: "dark", launchCount: 7).save(in: $0) }
          #expect(settings == .defaultValue)

          if blocking {
            try $settings.updateBlocking { $0.launchCount += 1 }
          } else {
            try await $settings.update { $0.launchCount += 1 }
          }
          let persisted = try await peer.read { try Settings.find(in: $0) }
          #expect(persisted == Settings(id: 0, theme: "dark", launchCount: 8))
        }
      }

      @Test
      func aDifferentPrimaryKeyIsRejectedAndReported() async throws {
        let database = try await settingsDatabase(enforceSingleton: false)

        @SingleRow(Settings.self, database: database) var settings

        await #expect(throws: OrbitRowIdentityMismatchError.self) {
          try await $settings.save(Settings(id: 1, theme: "dark", launchCount: 0))
        }
        #expect($settings.saveError is OrbitRowIdentityMismatchError)
        // The query helper refuses it the same way.
        await #expect(throws: OrbitRowIdentityMismatchError.self) {
          try await database.write { transaction in
            try Settings(id: 1, theme: "dark", launchCount: 0).save(in: transaction)
          }
        }
        let count = try await database.read { try Settings.all.fetchCount($0) }
        #expect(count == 0)
      }
    }

    private func settingsDatabase(
      path: OrbitDatabasePath = .memory,
      enforceSingleton: Bool = true
    ) async throws -> SQLiteQueue {
      let database = try SQLiteQueue(path: path)
      let constraint = enforceSingleton ? " CHECK (id = 0)" : ""
      try await database.write { transaction in
        try transaction.executeScript(
          """
          CREATE TABLE settings (
            id INTEGER PRIMARY KEY\(constraint),
            theme TEXT NOT NULL,
            launchCount INTEGER NOT NULL
          )
          """
        )
      }
      return database
    }

    @Table("settings")
    private struct Settings: Equatable, Sendable, SingleRowTable {
      let id: Int
      var theme: String
      var launchCount: Int

      static let defaultValue = Settings(id: 0, theme: "system", launchCount: 0)
    }
  #endif
#endif
