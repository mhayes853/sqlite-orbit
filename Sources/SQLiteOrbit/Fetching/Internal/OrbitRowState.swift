#if StructuredQueries
  #if canImport(SwiftUI)
    import SwiftUI
  #endif

  /// Keeps the storage of a mutable row property alive across the renders of a SwiftUI view, as
  /// `OrbitFetchState` does for the read-only properties.
  @propertyWrapper
  struct OrbitRowState<Value: Sendable>: Sendable {
    #if canImport(SwiftUI)
      private let declared: OrbitRowStorage<Value>
      @State private var storage: OrbitRowStorage<Value>
      @State private var fetchGeneration = 0
      @State private var writeGeneration = 0
      @Environment(\.orbitDatabase) private var environmentDatabase
      private var defaultDatabase = OrbitDefaultDatabaseSource()

      var wrappedValue: OrbitRowStorage<Value> { storage }
    #else
      let wrappedValue: OrbitRowStorage<Value>
    #endif

    init(wrappedValue: OrbitRowStorage<Value>) {
      #if canImport(SwiftUI)
        declared = wrappedValue
        _storage = State(wrappedValue: wrappedValue)
      #else
        self.wrappedValue = wrappedValue
      #endif
    }
  }

  #if canImport(SwiftUI)
    extension OrbitRowState: DynamicProperty {
      func reconcile() {
        storage.update(
          declared: declared,
          database: environmentDatabase ?? defaultDatabase.currentIfConfigured,
          fetchGeneration: _fetchGeneration,
          writeGeneration: _writeGeneration
        )
      }
    }
  #endif
#endif
