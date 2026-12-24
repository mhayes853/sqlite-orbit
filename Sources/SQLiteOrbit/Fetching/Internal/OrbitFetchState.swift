#if canImport(SwiftUI)
  import SwiftUI
#endif

/// The storage behind a fetch property, which knows how to survive the re-creation of the view that
/// declared the property.
protocol OrbitFetchStateStorage: AnyObject, Sendable {
  #if canImport(SwiftUI)
    /// Reconciles the storage a SwiftUI view kept with the property it was rebuilt with.
    ///
    /// Every fetch property's `DynamicProperty.update()` is this, because a property wrapper only
    /// differs from its neighbours in what it projects, never in how SwiftUI keeps it alive.
    ///
    /// - Parameters:
    ///   - declared: The storage of the property SwiftUI built for this render.
    ///   - database: The database the environment offers this render, if it offers one.
    ///   - generation: A counter stored in the view, bumped once per change.
    func update(
      declared: Self,
      database: (any OrbitObservableDatabaseWriter)?,
      generation: SwiftUI.State<Int>
    )
  #endif
}

/// Keeps the storage of a fetch property alive across the renders of a SwiftUI view.
@propertyWrapper
struct OrbitFetchState<Storage: OrbitFetchStateStorage>: Sendable {
  #if canImport(SwiftUI)
    private let declared: Storage
    @State private var storage: Storage
    @State private var generation = 0
    @Environment(\.orbitDatabase) private var environmentDatabase
    private var defaultDatabase = OrbitDefaultDatabaseSource()

    var wrappedValue: Storage { storage }
  #else
    let wrappedValue: Storage
  #endif

  init(wrappedValue: Storage) {
    #if canImport(SwiftUI)
      declared = wrappedValue
      _storage = State(wrappedValue: wrappedValue)
    #else
      self.wrappedValue = wrappedValue
    #endif
  }
}

#if canImport(SwiftUI)
  extension OrbitFetchState: DynamicProperty {
    func reconcile() {
      storage.update(
        declared: declared,
        database: environmentDatabase ?? defaultDatabase.currentIfConfigured,
        generation: _generation
      )
    }
  }
#endif
