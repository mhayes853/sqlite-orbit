import Foundation
import Testing

@testable import SQLiteOrbit

@Suite
struct OrbitDatabasePathTests {
  @Test
  func privateDatabasePathsRoundTripThroughSQLitesSpelling() {
    for (sqlitePath, expected) in [
      (":memory:", OrbitDatabasePath.memory),
      ("", OrbitDatabasePath.temporary)
    ] {
      let path = OrbitDatabasePath(sqlitePath)
      #expect(path == expected)
      #expect(path.sqlitePath == sqlitePath)
      #expect(path.isPrivateToConnection)
      #expect(OrbitDatabaseIdentifier.forDatabase(path: path) != .forDatabase(path: path))
      #if Foundation
        #expect(path.fileURL == nil)
      #endif
    }
  }

  @Test
  func aPathThatLooksLikeAURIIsStillJustAFile() {
    let path = OrbitDatabasePath("file::memory:")
    #expect(!path.isPrivateToConnection)
    #expect(path.sqlitePath.hasSuffix("/file::memory:"))
  }

  #if canImport(Darwin) || canImport(Glibc)
    @Test
    func aMissingFileKeepsItsIdentityWhenItIsCreated() throws {
      try withTemporaryDirectory("path-identity") { directory in
        let realDirectory = directory.appending(path: "real", directoryHint: .isDirectory)
        let linkDirectory = directory.appending(path: "link", directoryHint: .isDirectory)
        let real = realDirectory.appending(path: "db.sqlite")
        let link = linkDirectory.appending(path: "db.sqlite")
        try FileManager.default.createDirectory(
          at: realDirectory,
          withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
          at: linkDirectory,
          withDestinationURL: realDirectory
        )

        let beforeCreation = OrbitDatabaseIdentifier.forDatabase(path: OrbitDatabasePath(link.path))
        try Data().write(to: real)

        #expect(beforeCreation == .forDatabase(path: OrbitDatabasePath(link.path)))
        #expect(beforeCreation == .forDatabase(path: OrbitDatabasePath(real.path)))
      }
    }
  #endif
}
