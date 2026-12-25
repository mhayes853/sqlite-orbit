#if StructuredQueries
  import StructuredQueriesSQLite

  #if canImport(SwiftUI)
    import protocol SwiftUI.DynamicProperty
  #endif

  /// A property that observes and writes the singleton row of a ``SingleRowTable``.
  ///
  /// An empty table reads as its ``SingleRowTable/defaultValue`` without inserting anything. The
  /// first save inserts that value, and later saves update the same primary key:
  ///
  /// ```swift
  /// @SingleRow(Settings.self) var settings
  ///
  /// try await $settings.update {
  ///   $0.notificationsEnabled = false
  /// }
  /// ```
  ///
  /// The database is resolved exactly as it is for the fetch properties: an explicit `database`
  /// argument first, then the SwiftUI environment, then ``OrbitDefaultDatabase``. Each of them is an
  /// ``OrbitObservableDatabaseWriter``, so saves always go to the database the row is read from.
  @propertyWrapper
  public struct SingleRow<Value>: Sendable
  where
    Value: SingleRowTable & Sendable,
    Value.PrimaryKey.QueryOutput: Equatable & Sendable
  {
    private let state: OrbitFetchState<OrbitRowStorage<Value>>

    /// Creates a property observing this table's singleton row.
    ///
    /// - Parameters:
    ///   - type: The single-row table to observe.
    ///   - database: The database to read from and save to, or `nil` to resolve one the way
    ///     ``OrbitDefaultDatabase`` describes.
    ///   - scheduler: Where values are delivered. By default they are delivered as they are
    ///     produced, and the first read happens before the property is first read.
    public init(
      _ type: Value.Type,
      database: (any OrbitObservableDatabaseWriter)? = nil,
      scheduler: some OrbitValueObservationScheduler = .immediate
    ) {
      let storage = OrbitRowStorage(
        fetch: .make(
          value: Value.defaultValue,
          request: OrbitFetchSingleRowRequest<Value>(),
          database: database,
          scheduler: scheduler
        )
      )
      state = OrbitFetchState(storage)
    }

    /// The persisted singleton, or its default when no row has been persisted.
    public var wrappedValue: Value { state.storage.fetch.value }

    /// Returns this property, which exposes its loading and saving operations and state.
    public var projectedValue: Self { self }

    /// A read-only view onto the value.
    public var reader: OrbitFetchReader<Value> { OrbitFetchReader(state.storage.fetch) }

    /// Whether a read is in flight.
    public var isLoading: Bool { state.storage.fetch.isLoading }

    /// The error the most recent read failed with, if it failed.
    public var loadError: (any Error)? { state.storage.fetch.loadError }

    /// Whether one or more saves are in flight.
    public var isSaving: Bool { state.storage.isSaving }

    /// The error the most recent save failed with, if it failed.
    public var saveError: (any Error)? { state.storage.saveError }

    /// Reads the singleton again.
    public func load() async throws {
      try await state.storage.fetch.load()
    }

    /// Persists a complete replacement for the singleton.
    ///
    /// - Throws: ``OrbitRowIdentityMismatchError`` when `value` does not have the default row's
    ///   primary key, or whatever opening or executing the transaction throws.
    public func save(_ value: Value) async throws {
      try await state.storage.write { transaction in
        try value.save(in: transaction)
      }
    }

    /// Mutates the latest persisted singleton inside one write transaction.
    ///
    /// When the table is empty, the mutation starts from ``SingleRowTable/defaultValue`` and inserts
    /// it. Reading immediately before changing it prevents a stale property value from overwriting a
    /// change another writer committed first.
    @discardableResult
    public func update<Result: Sendable>(
      _ mutation: @escaping @Sendable (inout Value) throws -> Result
    ) async throws -> Result {
      try await state.storage.write { transaction in
        try Value.update(in: transaction, mutation)
      }
    }

    /// Persists the singleton before returning, blocking the calling thread.
    ///
    /// Uses the same database and saving state as ``save(_:)``. A failure is both thrown and
    /// recorded in ``saveError``. This is intended for synchronous main-actor callbacks, such as
    /// a binding setter; use ``save(_:)`` from asynchronous code.
    @MainActor
    public func saveBlocking(_ value: Value) throws {
      try state.storage.writeBlocking { transaction in
        try value.save(in: transaction)
      }
    }

    /// Mutates the latest singleton and commits before returning, blocking the calling thread.
    ///
    /// Uses the same database and saving state as ``update(_:)``, including the default value when
    /// no row exists. A failure is both thrown and recorded in ``saveError``. This is intended for
    /// synchronous main-actor callbacks; use ``update(_:)`` from asynchronous code.
    @MainActor
    @discardableResult
    public func updateBlocking<Result: Sendable>(
      _ mutation: @escaping @Sendable (inout Value) throws -> Result
    ) throws -> Result {
      try state.storage.writeBlocking { transaction in
        try Value.update(in: transaction, mutation)
      }
    }
  }

  private struct OrbitFetchSingleRowRequest<Value>: OrbitFetchKeyRequest
  where
    Value: SingleRowTable & Sendable,
    Value.PrimaryKey.QueryOutput: Equatable & Sendable
  {
    func fetch(_ transaction: borrowing SQLiteReadTransaction) throws -> Value {
      try Value.find(in: transaction)
    }
  }

  #if canImport(SwiftUI)
    extension SingleRow: DynamicProperty {
      /// Reconciles the property SwiftUI built for this render with the one that survived the last.
      public func update() {
        state.reconcile()
      }
    }
  #endif
#endif
