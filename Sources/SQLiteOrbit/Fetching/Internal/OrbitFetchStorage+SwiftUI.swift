#if canImport(SwiftUI)
  import SwiftUI

  extension OrbitFetchStorage {
    func update(
      declared: OrbitFetchStorage<Value>,
      database: (any OrbitObservableDatabaseWriter)?,
      generation: SwiftUI.State<Int>
    ) {
      if self !== declared {
        adoptIfNeeded(from: declared)
      }
      // After adoption, because a changed declaration arrives with a source resolved the way the
      // property was written, which the environment is still entitled to replace.
      attachIfNeeded(database: database)
      guard #unavailable(iOS 17, macOS 14, tvOS 17, watchOS 10) else { return }
      startIfNeeded()
      observers.redraw(bumping: generation)
    }
  }
#endif
