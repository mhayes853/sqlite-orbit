#if StructuredQueries
  import StructuredQueriesSQLite

  #if canImport(SwiftUI)
    import struct SwiftUI.State
  #endif

  /// The observed value and write state shared by every copy of a mutable row property.
  ///
  /// Fetching remains in `OrbitFetchStorage`, so mutable rows have exactly the same lazy observation,
  /// request identity, database resolution, and SwiftUI reconciliation as the read-only properties.
  /// This layer adds only state belonging to writes.
  final class OrbitRowStorage<Value: Sendable>: Sendable {
    private struct WriteState {
      var savesInFlight = 0
      var saveError: (any Error)?
    }

    let fetch: OrbitFetchStorage<Value>

    private let writes = Lock(WriteState())
    // Separate from the observers of the fetch, which a change to the write state does not concern.
    let writeObservers = OrbitFetchObservers()

    init(fetch: OrbitFetchStorage<Value>) {
      self.fetch = fetch
    }

    var value: Value { fetch.value }
    var reader: OrbitFetchReader<Value> { OrbitFetchReader(fetch) }
    var isLoading: Bool { fetch.isLoading }
    var loadError: (any Error)? { fetch.loadError }

    var isSaving: Bool {
      writeObservers.access()
      return writes.withLock { $0.savesInFlight != 0 }
    }

    var saveError: (any Error)? {
      writeObservers.access()
      return writes.withLock { $0.saveError }
    }

    func load() async throws {
      try await fetch.load()
    }

    /// Runs one write against the same database the fetch side resolved.
    func write<Result: Sendable>(
      _ operation: @escaping @Sendable (borrowing SQLiteWriteTransaction) throws -> Result
    ) async throws -> Result {
      beginWrite()
      do {
        let result = try await fetch.databaseForWriting().write(operation)
        finishWrite()
        return result
      } catch {
        finishWrite(error: error)
        throw error
      }
    }

    /// Runs one blocking write against the same database the fetch side resolved.
    ///
    /// This exists for synchronous interfaces such as a SwiftUI `Binding` setter. Callers must obey
    /// ``OrbitDatabaseWriter/writeBlocking(_:)``'s requirement not to invoke it from a task.
    func writeBlocking<Result: Sendable>(
      _ operation: sending (borrowing SQLiteWriteTransaction) throws -> Result
    ) throws -> Result {
      beginWrite()
      do {
        let result = try fetch.databaseForWriting().writeBlocking(operation)
        finishWrite()
        return result
      } catch {
        finishWrite(error: error)
        throw error
      }
    }

    /// Reports a write that failed before it reached the database.
    func rejectWrite(_ error: any Error) {
      beginWrite()
      finishWrite(error: error)
    }

    private func beginWrite() {
      writeObservers.withMutation {
        writes.withLock {
          $0.savesInFlight += 1
          $0.saveError = nil
        }
      }
      writeObservers.notify()
    }

    private func finishWrite(error: (any Error)? = nil) {
      writeObservers.withMutation {
        writes.withLock {
          $0.savesInFlight -= 1
          if let error {
            $0.saveError = error
          }
        }
      }
      writeObservers.notify()
    }
  }

  #if canImport(SwiftUI)
    extension OrbitRowStorage {
      /// Reconciles the storage a SwiftUI view kept with the row property it was rebuilt with.
      ///
      /// This is the whole of `Row` and `SingleRow`'s `DynamicProperty.update()`, because the two
      /// differ only in the row they read and write, never in how SwiftUI keeps them alive.
      ///
      /// - Parameters:
      ///   - declared: The storage of the property SwiftUI built for this render.
      ///   - database: The database the environment offers this render, if it offers one.
      ///   - fetchGeneration: A counter stored in the view, bumped once per change to the row.
      ///   - writeGeneration: A counter stored in the view, bumped once per change to the saving
      ///     state.
      func update(
        declared: OrbitRowStorage<Value>,
        database: (any OrbitObservableDatabaseWriter)?,
        fetchGeneration: SwiftUI.State<Int>,
        writeGeneration: SwiftUI.State<Int>
      ) {
        fetch.update(declared: declared.fetch, database: database, generation: fetchGeneration)
        guard #unavailable(iOS 17, macOS 14, tvOS 17, watchOS 10) else { return }
        writeObservers.redraw(bumping: writeGeneration)
      }
    }
  #endif
#endif
