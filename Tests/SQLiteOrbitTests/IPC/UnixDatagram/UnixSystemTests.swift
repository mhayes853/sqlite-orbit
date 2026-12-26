#if canImport(Darwin) || os(Linux) || os(Android)
  import Foundation
  import Testing

  @testable import SQLiteOrbit

  @Suite
  final class UnixSystemTests {
    let directory: URL

    init() throws {
      self.directory = try makeShortTemporaryDirectory("system")
    }

    deinit {
      try? FileManager.default.removeItem(at: self.directory)
    }

    @Test
    func bindsUnderAHiddenNameAndRenamesIntoPlace() throws {
      let path = directory.appending(path: "a.sock").path
      #expect(
        UnixDatagramSocket.temporaryPath(binding: path)
          == directory.appending(path: ".a.sock").path
      )
      #expect(UnixDatagramSocket.temporaryPath(binding: "a.sock") == ".a.sock")

      let socket = try Self.bind(path)
      #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["a.sock"])
      #expect(socket.boundFile != nil)
      #expect(socket.boundFile == UnixPlatform.fileIdentity(atPath: path))

      // Renaming a socket over a directory fails, and leaves nothing behind.
      let blocked = directory.appending(path: "b.sock", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
      #expect(throws: UnixDatagramIPCTransport.SystemError.self) {
        _ = try Self.bind(blocked.path)
      }
      #expect(
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
          == ["a.sock", "b.sock"]
      )
    }

    @Test
    func bindReplacesADeadSocketAndProbesTellLiveFromDead() throws {
      let path = directory.appending(path: "a.sock").path
      try Self.bindAndClose(path)
      waitUntilNothingIsBound(at: path)
      #expect(FileManager.default.fileExists(atPath: path))
      #expect(UnixDatagramSocket.probe(path) == .dead)

      let socket = try Self.bind(path)
      #expect(UnixDatagramSocket.probe(path) == .alive)
      #expect(socket.boundFile == UnixPlatform.fileIdentity(atPath: path))
      // A probe sends nothing.
      var buffer = [UInt8](repeating: 0, count: 16)
      #expect(buffer.withUnsafeMutableBufferPointer { socket.receive(into: $0) } == nil)

      #expect(UnixDatagramSocket.probe(directory.appending(path: "missing.sock").path) == .dead)
    }

    @Test
    func createsADirectoryAndEveryMissingOneAboveIt() throws {
      let nested = directory.appending(path: "a/b/c").path
      try FileSystem.createDirectory(atPath: FilePath(nested))
      var isDirectory: ObjCBool = false
      #expect(FileManager.default.fileExists(atPath: nested, isDirectory: &isDirectory))
      #expect(isDirectory.boolValue)

      // Already there, with a trailing slash or without.
      try FileSystem.createDirectory(atPath: FilePath(nested))
      try FileSystem.createDirectory(atPath: FilePath(nested + "/"))

      let file = directory.appending(path: "file").path
      #expect(FileManager.default.createFile(atPath: file, contents: nil))
      #expect(
        throws: UnixDatagramIPCTransport.SystemError(
          operation: "mkdir",
          code: UnixPlatform.ErrorCode.fileExists
        )
      ) {
        try FileSystem.createDirectory(atPath: FilePath(file))
      }
      #expect(throws: UnixDatagramIPCTransport.SystemError.self) {
        try FileSystem.createDirectory(atPath: FilePath(file + "/below"))
      }
    }

    @Test
    func writesAndReadsAFileWhole() throws {
      let path = directory.appending(path: "file").path
      #expect(
        throws: UnixDatagramIPCTransport.SystemError(
          operation: "open",
          code: UnixPlatform.ErrorCode.noSuchFile
        )
      ) {
        try FileSystem.contentsOfFile(atPath: FilePath(path))
      }

      let large = (0..<10_000).map { UInt8(truncatingIfNeeded: $0) }
      try FileSystem.writeFile(large, atPath: FilePath(path))
      #expect(try FileSystem.contentsOfFile(atPath: FilePath(path)) == large)
      #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(large))

      // Replaced in place, and cut short rather than overwritten.
      try FileSystem.writeFile([1, 2, 3], atPath: FilePath(path))
      #expect(try FileSystem.contentsOfFile(atPath: FilePath(path)) == [1, 2, 3])
      try FileSystem.writeFile([], atPath: FilePath(path))
      #expect(try FileSystem.contentsOfFile(atPath: FilePath(path)) == [])

      #expect(
        throws: UnixDatagramIPCTransport.SystemError(
          operation: "open",
          code: UnixPlatform.ErrorCode.noSuchFile
        )
      ) {
        try FileSystem.writeFile(
          [1],
          atPath: FilePath(directory.appending(path: "missing/file").path)
        )
      }
    }

    @Test
    func aDirectoryWatcherWakesAnEventQueueWaitingOnIt() throws {
      let watched = directory.appending(path: "watched", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: false)
      let file = watched.appending(path: "file")
      #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
      let watcher = try UnixDirectoryWatcher()
      try watcher.watch(watched.path)
      let queue = try UnixEventQueue()
      try queue.watchReadable(watcher.descriptor)

      #expect(Self.readableDescriptors(queue, within: .milliseconds(20)).isEmpty)

      try FileManager.default.removeItem(at: file)
      #expect(Self.readableDescriptors(queue, within: .seconds(5)) == [watcher.descriptor])
      #expect(watcher.drainChanges())
      #expect(Self.readableDescriptors(queue, within: .milliseconds(20)).isEmpty)

      #expect(FileSystem.removeDirectory(atPath: FilePath(watched.path)))
      #expect(Self.readableDescriptors(queue, within: .seconds(5)) == [watcher.descriptor])
      #expect(watcher.drainChanges())
    }

    /// Waits on `queue` until something is readable or `timeout` passes.
    ///
    /// - Returns: The descriptors reported readable.
    private static func readableDescriptors(
      _ queue: UnixEventQueue,
      within timeout: Duration
    ) -> [Int32] {
      let deadline = ContinuousClock.now + timeout
      var descriptors: [Int32] = []
      // A signal can end a wait early, with nothing to report.
      while descriptors.isEmpty, ContinuousClock.now < deadline {
        queue.wait(until: deadline) { event in
          if case .readable(let descriptor) = event { descriptors.append(descriptor) }
        }
      }
      return descriptors
    }

    private static func bind(_ path: String) throws -> UnixDatagramSocket {
      try UnixDatagramSocket.bind(path: path, receiveBufferByteCount: 64 * 1024)
    }

    /// Binds a socket at `path` and closes it, leaving its file behind as a process that died
    /// would.
    private static func bindAndClose(_ path: String) throws {
      _ = try Self.bind(path).boundFile
    }
  }
#endif
