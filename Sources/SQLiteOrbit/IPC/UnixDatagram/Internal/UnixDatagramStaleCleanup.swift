#if canImport(Darwin) || os(Linux) || os(Android)
  /// Removes what endpoints that died without shutting down left in the coordination directory.
  ///
  /// An endpoint that is killed leaves its socket's file in `v1/s/`, its markers in
  /// `v1/d/<coordination key>/`, and any lock in `open-locks/` it held. A sender prunes a dead peer
  /// it finds among the markers of a database it sends to, but nothing else ever looks at the
  /// databases nobody sends to, or at a socket with no marker leading to it, so each endpoint
  /// sweeps the whole directory once as it starts.
  ///
  /// An endpoint is dead only once nothing is bound at its socket's path, as
  /// ``UnixDatagramSocket/probe(_:)`` finds it, and never because it has been quiet or its files
  /// are old: a stopped process still holds its socket and must keep its markers. The one
  /// exception is the hidden name a socket is bound under before it is renamed into place, which a
  /// live endpoint holds for no longer than a bind takes, and whose file does not yet have a socket
  /// bound to it for an instant after it appears. One found dead is removed only once it is older
  /// than a grace period, which a bind never lasts.
  ///
  /// Every removal is safe against whatever else is going on in the directory:
  /// - An endpoint that is starting renames its socket into place already bound, and writes its
  ///   markers only after that, so neither is ever found dead.
  /// - Anything already removed, by a peer pruning the same endpoint or another sweep, is skipped.
  /// - A database's directory is only ever removed while it is empty, and an endpoint that finds
  ///   it gone creates it again.
  /// - A live endpoint whose socket's file something else deleted is found dead and loses its
  ///   markers, which is what a sender pruning it would do as well, and it writes them again once
  ///   it notices.
  /// - An endpoint is probed again right before each of its files is removed, never once for all
  ///   of them, so a verdict is never acted on later than the removal it is for. A sweep that
  ///   stalls between two removals, its process stopped or suspended in the background for hours,
  ///   finds an endpoint that has come back in the meantime alive, and leaves the rest of its
  ///   files alone.
  ///
  /// Sweeps are one at a time, under a lock no sweep waits for: whoever finds it held skips its
  /// sweep, as the holder is removing the same things. Nothing ever waits on a sweep, so one that
  /// stalls holds up nothing but the sweeps it makes skip, and one whose process dies lets go of
  /// the lock with it, leaving its lock file for the next sweep to take over and remove, and the
  /// rest of what it would have removed for that sweep to find.
  enum UnixDatagramStaleCleanup {
    /// What a sweep removed.
    struct Summary: Equatable, Sendable {
      /// How many sockets' files were removed, not counting hidden ones.
      var socketCount = 0

      /// How many hidden sockets' files, left by a bind that never finished, were removed.
      var temporarySocketCount = 0

      /// How many markers and temporary marker files were removed.
      var markerCount = 0

      /// How many empty databases' directories were removed.
      var databaseDirectoryCount = 0

      /// How many lock files in `open-locks/` that nobody held were removed.
      var lockCount = 0
    }

    /// How long a hidden socket found dead is kept, in case its bind is still under way.
    static let defaultTemporarySocketGracePeriod: Duration = .seconds(60)

    /// Removes everything of every dead endpoint's from the coordination directory, along with
    /// the empty databases' directories and the lock files nobody holds, unless another sweep is
    /// under way.
    ///
    /// This never fails: whatever cannot be removed, or looked at, is left for the next sweep.
    ///
    /// - Parameters:
    ///   - directory: The coordination directory.
    ///   - endpointName: The name of the endpoint sweeping, whose own files are never touched.
    ///   - temporarySocketGracePeriod: How old a hidden socket found dead must be to be removed.
    ///   - didRemove: Called with the path of each socket's file and marker removed, right after
    ///     it goes. It exists for tests, to stall a sweep between two removals, and does nothing
    ///     otherwise.
    /// - Returns: What was removed, or `nil` if another sweep was under way, or the sweep's lock
    ///   could not be taken, and nothing was removed.
    @discardableResult
    static func sweep(
      directory: OrbitCoordinationDirectory,
      keeping endpointName: String,
      temporarySocketGracePeriod: Duration = Self.defaultTemporarySocketGracePeriod,
      didRemove: (_ path: String) -> Void = { _ in }
    ) -> Summary? {
      try? UnixFileLock.withExclusiveLockIfAvailable(atPath: directory.staleCleanupLock.string) {
        let socketsDirectory = directory.socketsDirectory
        let databasesDirectory = directory.databasesDirectory
        var summary = Summary()

        func isEndpointDead(_ name: String) -> Bool {
          UnixDatagramSocket.probe(socketsDirectory.appending("\(name).sock").string) == .dead
        }

        // Remove dead sockets and abandoned hidden temporary sockets.
        for name in FileSystem.contentsOfDirectoryIfReadable(atPath: socketsDirectory)
        where name.hasSuffix(".sock") {
          let path = socketsDirectory.appending(name)
          let isTemporary = name.hasPrefix(".")
          let target = String(name.dropFirst(isTemporary ? 1 : 0).dropLast(".sock".count))
          guard target != endpointName else { continue }
          let shouldRemove =
            if isTemporary {
              UnixDatagramSocket.probe(path.string) == .dead
                && FileSystem.ageOfFile(atPath: path).map { $0 >= temporarySocketGracePeriod }
                  == true
            } else {
              isEndpointDead(target)
            }
          guard shouldRemove, FileSystem.removeFile(atPath: path) else { continue }
          summary[keyPath: isTemporary ? \Summary.temporarySocketCount : \.socketCount] += 1
          didRemove(path.string)
        }

        // Remove markers of dead endpoints and any database directories left empty.
        for coordinationKey in FileSystem.contentsOfDirectoryIfReadable(atPath: databasesDirectory) {
          let databaseDirectory = databasesDirectory.appending(coordinationKey)
          for name in FileSystem.contentsOfDirectoryIfReadable(atPath: databaseDirectory) {
            guard let target = Self.endpointName(ofMarker: name),
              target != endpointName,
              isEndpointDead(target)
            else { continue }
            let path = databaseDirectory.appending(name)
            if FileSystem.removeFile(atPath: path) {
              summary.markerCount += 1
              didRemove(path.string)
            }
          }
          if FileSystem.removeDirectory(atPath: databaseDirectory) {
            summary.databaseDirectoryCount += 1
          }
        }

        summary.lockCount = OrbitDatabaseOpenLock.removeUnheldLocks(in: directory)
        return summary
      }
    }

    private static func endpointName(ofMarker name: String) -> String? {
      guard name.hasPrefix(".") else { return name }
      guard name.hasSuffix(".tmp") else { return nil }
      let endpointName = name.dropFirst().dropLast(".tmp".count)
      return endpointName.isEmpty ? nil : String(endpointName)
    }
  }
#endif
