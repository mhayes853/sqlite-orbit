#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#elseif canImport(Android)
  import Android
#elseif canImport(WASILibc)
  import WASILibc
#elseif os(Windows)
  import WinSDK
#endif

/// What the package needs to know of the file system and the process's place in it, asked of the
/// C library rather than of Foundation's `FileManager`.
///
/// Each answer is the one `FileManager` gives, so a process built without Foundation agrees with
/// one built with it on where a database is and where its coordination directory is.
enum FileSystem {
  /// The directory for temporary files, ending in a slash, as `FileManager.default`'s
  /// `temporaryDirectory` spells it.
  ///
  /// - Darwin: the per-user temporary directory, `_CS_DARWIN_USER_TEMP_DIR`, then `TMPDIR`, then
  ///   `/tmp/`.
  /// - Linux: `TMPDIR`, then `/tmp/`.
  /// - Android: `TMPDIR`, then `/data/local/tmp/`, which is where Bionic keeps temporary files.
  /// - WASI: `/tmp/`.
  /// - Windows: what `GetTempPathW` returns, `TMP`, `TEMP` or `USERPROFILE` then the Windows
  ///   directory, with each short 8.3 name in it lengthened, as Foundation has it there.
  ///
  /// `TMPDIR` is not read by a process running with privileges it did not start with.
  static var temporaryDirectory: FilePath {
    #if canImport(Darwin)
      // No value, or a failure, which can be for want of space to create the directory, falls
      // through to `TMPDIR`.
      let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
      if length > 0 {
        var buffer = [CChar](repeating: 0, count: length)
        let path = buffer.withUnsafeMutableBufferPointer { buffer -> FilePath? in
          guard confstr(_CS_DARWIN_USER_TEMP_DIR, buffer.baseAddress, buffer.count) > 0 else {
            return nil
          }
          return FilePath(String(cString: buffer.baseAddress!))
        }
        if let path {
          return path
        }
      }
    #endif
    #if os(Windows)
      guard let directory = wideString({ GetTempPathW($1, $0) }) else {
        return "C:/Windows/Temp/"
      }
      let long = withWidePath(FilePath(directory)) { directory in
        wideString { GetLongPathNameW(directory, $0, $1) }
      }
      // Appending nothing puts back the separator at the end, which the spelling drops.
      return FilePath(windowsPath: long ?? directory).appending("")
    #elseif !os(WASI)
      return temporaryDirectory(environmentValue: environmentValue(securelyNamed: "TMPDIR"))
    #else
      return temporaryDirectory(environmentValue: nil)
    #endif
  }

  #if !os(Windows)
    /// The temporary directory `TMPDIR` names, given a slash at its end if it has none, or the
    /// platform's own if `TMPDIR` is not set, as Foundation has it outside Darwin.
    ///
    /// - Parameter value: The value of `TMPDIR`, or `nil` if it is not set.
    static func temporaryDirectory(environmentValue value: String?) -> FilePath {
      if let value {
        return FilePath(value.utf8.last == UInt8(ascii: "/") ? value : value + "/")
      }
      #if os(Android)
        return "/data/local/tmp/"
      #else
        return "/tmp/"
      #endif
    }
  #endif

  /// The process's current directory, or `nil` if it cannot be read.
  static var currentDirectory: FilePath? {
    #if os(Windows)
      return wideString { GetCurrentDirectoryW($1, $0) }.map(FilePath.init(windowsPath:))
    #else
      var capacity = 1024
      while true {
        var buffer = [CChar](repeating: 0, count: capacity)
        let path = buffer.withUnsafeMutableBufferPointer { buffer -> FilePath? in
          guard getcwd(buffer.baseAddress, buffer.count) != nil else { return nil }
          return FilePath(String(cString: buffer.baseAddress!))
        }
        if let path {
          return path
        }
        guard errno == ERANGE else { return nil }
        capacity *= 2
      }
    #endif
  }

  // Darwin's and Windows' Foundation take a tilde at the start of a file path for an ordinary
  // component, where the others expand it, so only they need to know where a home directory is.
  #if !canImport(Darwin) && !os(Windows)
    /// The current user's home directory, which a path beginning `~/` starts from, found as
    /// Foundation finds it: `CFFIXED_USER_HOME`, then the user database's entry for the user, then
    /// `HOME`, then `/var/empty`.
    ///
    /// A process whose effective user is root is taken to be its real user, as Foundation does.
    static var homeDirectory: FilePath {
      if let home = environmentValue(securelyNamed: "CFFIXED_USER_HOME") {
        return standardizedHome(home)
      }
      #if !os(WASI)
        var uid = geteuid()
        if uid == 0 {
          uid = getuid()
        }
        if let home = userEntryHome({ getpwuid_r(uid, $0, $1, $2, $3) }) {
          return standardizedHome(home)
        }
      #endif
      if let home = getenv("HOME") {
        return standardizedHome(String(cString: home))
      }
      return "/var/empty"
    }

    /// The home directory of the user named `user`, which a path beginning `~user/` starts from, or
    /// `nil` if there is no such user.
    static func homeDirectory(forUser user: String) -> FilePath? {
      #if os(WASI)
        return nil
      #else
        if let home = environmentValue(securelyNamed: "CFFIXED_USER_HOME") {
          return standardizedHome(home)
        }
        return userEntryHome { getpwnam_r(user, $0, $1, $2, $3) }.map(standardizedHome)
      #endif
    }

    #if !os(WASI)
      /// The home directory in the user database entry `lookUp` finds, as `getpwuid_r` or
      /// `getpwnam_r` finds one.
      private static func userEntryHome(
        _ lookUp: (
          UnsafeMutablePointer<passwd>,
          UnsafeMutablePointer<CChar>,
          Int,
          UnsafeMutablePointer<UnsafeMutablePointer<passwd>?>
        ) -> Int32
      ) -> String? {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16 * 1024)
        let status = buffer.withUnsafeMutableBufferPointer { buffer in
          lookUp(&entry, buffer.baseAddress!, buffer.count, &result)
        }
        guard status == 0, result != nil else { return nil }
        // Bionic declares `pw_dir` as possibly null.
        let directory: UnsafeMutablePointer<CChar>? = entry.pw_dir
        return directory.map { String(cString: $0) }
      }
    #endif

    private static func standardizedHome(_ path: String) -> FilePath {
      let path = FilePath(path).expandingTilde()
      return path.isAbsolute ? path.standardizingAbsolutePath() : path
    }
  #endif

  /// Whether a file is at `path`, following a symbolic link to what it names.
  static func fileExists(atPath path: FilePath) -> Bool {
    #if os(Windows)
      return withHandle(atPath: path) { _ in true } ?? false
    #else
      return status(atPath: path, followingSymbolicLink: true) != nil
    #endif
  }

  /// What is at a path itself, rather than what a symbolic link there names.
  enum Entry {
    /// A symbolic link.
    case symbolicLink

    /// Anything else: a file, a directory, a socket.
    case other
  }

  /// What is at `path` itself, a symbolic link included whatever it names, or `nil` if nothing
  /// is there.
  ///
  /// Windows reports no symbolic links, so the canonical identity of a file there is the path
  /// Windows resolves it to, and a dangling link is not followed.
  static func entry(atPath path: FilePath) -> Entry? {
    #if os(Windows)
      // `INVALID_FILE_ATTRIBUTES`, a cast macro Swift does not import.
      let attributes = withWidePath(path) { GetFileAttributesW($0) }
      return attributes == DWORD.max ? nil : .other
    #else
      guard let status = status(atPath: path, followingSymbolicLink: false) else { return nil }
      return mode_t(status.st_mode) & S_IFMT == S_IFLNK ? .symbolicLink : .other
    #endif
  }

  /// What the symbolic link at `path` holds, or `nil` if there is no symbolic link there.
  static func symbolicLinkDestination(atPath path: FilePath) -> FilePath? {
    #if os(Windows)
      return nil
    #else
      var capacity = 1024
      while true {
        // What `readlink` returned, which is negative if it failed, and whether that all fit.
        var count = -1
        var didFit = false
        let destination = String(unsafeUninitializedCapacity: capacity) { buffer in
          count = buffer.withMemoryRebound(to: CChar.self) {
            readlink(path.string, $0.baseAddress!, $0.count)
          }
          didFit = count >= 0 && count < buffer.count
          return didFit ? count : 0
        }
        guard count >= 0 else { return nil }
        if didFit {
          return FilePath(destination)
        }
        // It may not all have fit.
        capacity *= 2
      }
    #endif
  }

  #if !os(Windows)
    /// The status of what is at `path`, or of what a symbolic link there names if
    /// `followingSymbolicLink`, or `nil` if it cannot be looked up, as when nothing is there.
    private static func status(atPath path: FilePath, followingSymbolicLink: Bool) -> stat? {
      var status = stat()
      let result =
        followingSymbolicLink ? stat(path.string, &status) : lstat(path.string, &status)
      return result == 0 ? status : nil
    }
  #endif

  /// The absolute path with every symbolic link in it resolved, or `nil` if any of its
  /// components does not exist.
  ///
  /// It is what Foundation reads a path through when it resolves symbolic links: on Darwin, the
  /// path the kernel has for the file, or failing that each component resolved in turn, and
  /// `realpath` elsewhere. On Windows it is the path `GetFinalPathNameByHandleW` has for the file,
  /// which also spells each component as the file system does, whatever case it was given in.
  static func resolvingSymbolicLinks(_ path: FilePath) -> FilePath? {
    #if os(Windows)
      let resolved = withHandle(atPath: path) { handle in
        wideString {
          GetFinalPathNameByHandleW(handle, $0, $1, DWORD(FILE_NAME_NORMALIZED | VOLUME_NAME_DOS))
        }
      }
      return resolved?.map(FilePath.init(windowsPath:))
    #elseif canImport(Darwin)
      if path.isAbsolute, let fullPath = kernelFullPath(path) {
        return fullPath
      }
      return resolvingSymbolicLinksByComponent(path)
    #else
      guard let resolved = realpath(path.string, nil) else { return nil }
      defer { free(resolved) }
      return FilePath(String(cString: resolved))
    #endif
  }

  #if canImport(Darwin)
    /// The path with each symbolic link replaced by its destination, one component at a time, as
    /// Darwin's Foundation resolves it when the kernel has no full path for it.
    ///
    /// Every component must exist. Darwin's `realpath` differs here: it takes a `..` after a link
    /// to a file as the file's directory, where this fails as Foundation does.
    private static func resolvingSymbolicLinksByComponent(_ path: FilePath) -> FilePath? {
      let slash = UInt8(ascii: "/")
      var utf8 = Array(path.string.utf8)
      var scan = 0
      var linkCount = 0
      while true {
        // Where the component began, at the slash before it, which a relative link keeps.
        let componentStart = scan
        while scan < utf8.count, utf8[scan] == slash { scan += 1 }
        while scan < utf8.count, utf8[scan] != slash { scan += 1 }
        let prefix = FilePath(String(decoding: utf8[..<scan], as: UTF8.self))
        guard let entry = entry(atPath: prefix) else { return nil }
        if entry == .symbolicLink, let destination = symbolicLinkDestination(atPath: prefix),
          !destination.isEmpty
        {
          // Darwin's `MAXSYMLINKS`.
          guard linkCount <= 32 else { return nil }
          linkCount += 1
          let isAbsolute = destination.isAbsolute
          utf8 =
            Array(utf8[..<(isAbsolute ? 0 : componentStart + 1)]) + Array(destination.string.utf8)
            + Array(utf8[scan...])
          scan = isAbsolute ? 0 : componentStart
        } else if scan == utf8.count {
          return FilePath(String(decoding: utf8, as: UTF8.self))
        }
      }
    }

    /// The path the kernel has for the file at `path`, following a symbolic link at its end.
    private static func kernelFullPath(_ path: FilePath) -> FilePath? {
      var attributes = attrlist()
      attributes.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
      attributes.commonattr = attrgroup_t(ATTR_CMN_FULLPATH)
      // The returned length, then the attribute's reference to its data, then the data.
      let lengthSize = MemoryLayout<UInt32>.size
      let byteCount = lengthSize + MemoryLayout<attrreference_t>.size + Int(PATH_MAX)
      let buffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 8)
      defer { buffer.deallocate() }
      guard getattrlist(path.string, &attributes, buffer, byteCount, 0) == 0 else { return nil }
      let reference = (buffer + lengthSize).loadUnaligned(as: attrreference_t.self)
      guard reference.attr_length > 0 else { return nil }
      // The offset counts from the reference itself.
      let data = buffer + lengthSize + Int(reference.attr_dataoffset)
      return FilePath(String(cString: data.assumingMemoryBound(to: CChar.self)))
    }
  #endif

  /// Removes the file at `path`, returning whether there was one to remove.
  ///
  /// A failure leaves `errno` as `unlink` left it, as `ENOENT` when nothing is there, or on Windows
  /// the last error as `DeleteFileW` left it.
  @discardableResult
  static func removeFile(atPath path: FilePath) -> Bool {
    #if os(Windows)
      return withWidePath(path) { DeleteFileW($0) }
    #else
      return unlink(path.string) == 0
    #endif
  }

  #if !os(Windows)
    /// The value of an environment variable, unless the process runs with privileges it did not
    /// start with, where the environment cannot be trusted.
    private static func environmentValue(securelyNamed name: String) -> String? {
      #if canImport(Glibc)
        // What `secure_getenv`, which Swift's Glibc module leaves out, checks for a process that
        // is not being audited: that it runs as the user and group that started it.
        guard getuid() == geteuid(), getgid() == getegid() else { return nil }
      #elseif !canImport(Android) && !os(WASI)
        guard issetugid() == 0 else { return nil }
      #endif
      return getenv(name).map { String(cString: $0) }
    }
  #endif

  #if os(Windows)
    /// `path` made absolute as Windows makes it absolute when it opens a file, with
    /// `GetFullPathNameW`, which reads no file: the current directory and each drive's are all it
    /// consults. It is returned as Windows spells it, with backslashes.
    static func fullPath(_ path: FilePath) -> FilePath? {
      withWidePath(path) { path in
        wideString { GetFullPathNameW(path, $1, $0, nil) }.map { FilePath($0) }
      }
    }

    /// Calls `body` with `path` as the null-terminated UTF-16 string the wide Win32 functions take.
    private static func withWidePath<Result>(
      _ path: FilePath,
      _ body: (UnsafePointer<WCHAR>) -> Result
    ) -> Result {
      path.string.withCString(encodedAs: UTF16.self, body)
    }

    /// Calls `body` with a handle to what is at `path`, a directory included, following a
    /// symbolic link at its end, or returns `nil` if it cannot be opened. The handle reads and
    /// writes nothing, and shares the file with everyone else, so it never gets in their way.
    private static func withHandle<Result>(
      atPath path: FilePath,
      _ body: (HANDLE) -> Result
    ) -> Result? {
      let handle = withWidePath(path) {
        CreateFileW(
          $0,
          0,
          DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
          nil,
          DWORD(OPEN_EXISTING),
          // What lets a directory be opened at all.
          DWORD(FILE_FLAG_BACKUP_SEMANTICS),
          nil
        )
      }
      guard let handle, handle != INVALID_HANDLE_VALUE else { return nil }
      defer { CloseHandle(handle) }
      return body(handle)
    }

    /// The string a Win32 function writes into a buffer it is given, or `nil` if it fails.
    ///
    /// `fill` is handed a buffer and its capacity in UTF-16 units. It returns, as these functions
    /// do, the length it wrote without its terminating zero, the capacity it needs with that zero
    /// if the buffer is too small, or zero if it failed. A buffer too small is grown and `fill`
    /// called again, since what it reads can grow between calls.
    private static func wideString(
      _ fill: (UnsafeMutablePointer<WCHAR>, DWORD) -> DWORD
    ) -> String? {
      var capacity = DWORD(MAX_PATH)
      while true {
        var buffer = [WCHAR](repeating: 0, count: Int(capacity))
        let length = buffer.withUnsafeMutableBufferPointer { fill($0.baseAddress!, capacity) }
        guard length > 0 else { return nil }
        if length < capacity {
          return String(decoding: buffer[..<Int(length)], as: UTF16.self)
        }
        capacity = length
      }
    }
  #endif
}

#if canImport(Darwin) || os(Linux) || os(Android)
  // What the coordination directory is kept with, where there are processes to coordinate. Each
  // call returns what the C call returned and leaves `errno` as the C call left it, or throws a
  // ``UnixDatagramIPCTransport/SystemError`` carrying it.
  extension FileSystem {
    /// Renames the file at `source` over the one at `destination`, in one step, so a reader finds
    /// one file or the other and never neither.
    static func renameFile(atPath source: FilePath, toPath destination: FilePath) -> Bool {
      rename(source.string, destination.string) == 0
    }

    /// Sets the access and modification times of the file at `path`, whatever kind it is, to
    /// now, which needs the caller to own it or be able to write to it.
    static func touchFile(atPath path: FilePath) -> Bool {
      utimes(path.string, nil) == 0
    }

    /// Removes the directory at `path` if it is empty.
    ///
    /// A directory that is not empty fails with `ENOTEMPTY`, or on some systems `EEXIST`, and one
    /// that is not there with `ENOENT`.
    static func removeDirectory(atPath path: FilePath) -> Bool {
      rmdir(path.string) == 0
    }

    /// Creates the directory at `path`, and each missing directory above it, as
    /// `FileManager.createDirectory(atPath:withIntermediateDirectories:)` does. A directory
    /// already there, including one another process creates meanwhile, is left as it is.
    ///
    /// - Throws: A ``UnixDatagramIPCTransport/SystemError`` if a directory cannot be created, or if
    ///   something other than a directory is in the way, with `EEXIST`.
    static func createDirectory(atPath path: FilePath) throws {
      if mkdir(path.string, 0o777) == 0 { return }
      switch errno {
      case EEXIST:
        break
      case ENOENT:
        let parent = path.removingLastComponent()
        guard parent != path.removingTrailingSlashes(), !parent.isEmpty else {
          throw UnixDatagramIPCTransport.SystemError.last("mkdir")
        }
        try Self.createDirectory(atPath: parent)
        if mkdir(path.string, 0o777) == 0 { return }
        guard errno == EEXIST else { throw UnixDatagramIPCTransport.SystemError.last("mkdir") }
      default:
        throw UnixDatagramIPCTransport.SystemError.last("mkdir")
      }
      guard let status = status(atPath: path, followingSymbolicLink: true) else {
        throw UnixDatagramIPCTransport.SystemError.last("stat")
      }
      guard mode_t(status.st_mode) & S_IFMT == S_IFDIR else {
        throw UnixDatagramIPCTransport.SystemError(operation: "mkdir", code: EEXIST)
      }
    }

    /// The names of what is in the directory at `path`, in no particular order, leaving out `.`
    /// and `..`.
    ///
    /// - Throws: A ``UnixDatagramIPCTransport/SystemError`` if the directory cannot be read, with
    ///   `ENOENT` if it is not there.
    static func contentsOfDirectory(atPath path: FilePath) throws -> [String] {
      guard let directory = opendir(path.string) else {
        throw UnixDatagramIPCTransport.SystemError.last("opendir")
      }
      defer { closedir(directory) }
      var names: [String] = []
      while true {
        errno = 0
        guard let entry = readdir(directory) else {
          guard errno == 0 else { throw UnixDatagramIPCTransport.SystemError.last("readdir") }
          return names
        }
        let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
          String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        if name != "." && name != ".." {
          names.append(name)
        }
      }
    }

    /// The names of what is in the directory at `path`, as ``contentsOfDirectory(atPath:)`` has
    /// them, or none if it cannot be read, as when it is gone.
    static func contentsOfDirectoryIfReadable(atPath path: FilePath) -> [String] {
      (try? contentsOfDirectory(atPath: path)) ?? []
    }

    /// Everything in the file at `path`.
    ///
    /// - Throws: A ``UnixDatagramIPCTransport/SystemError`` if it cannot be read, with `ENOENT` if
    ///   nothing is there.
    static func contentsOfFile(atPath path: FilePath) throws -> [UInt8] {
      let descriptor = try UnixDescriptor(
        UnixPlatform.openExistingFile(atPath: path.string),
        from: "open"
      )
      var contents: [UInt8] = []
      var buffer = [UInt8](repeating: 0, count: 4096)
      while true {
        let count = buffer.withUnsafeMutableBytes {
          UnixPlatform.readBytes(from: descriptor.rawValue, into: $0)
        }
        guard count >= 0 else { throw UnixDatagramIPCTransport.SystemError.last("read") }
        guard count > 0 else { return contents }
        contents.append(contentsOf: buffer[..<count])
      }
    }

    /// Writes `bytes` to the file at `path`, creating it if it is not there and replacing what it
    /// held if it is, in place, as `Data.write(to:)` does without `.atomic`.
    ///
    /// - Throws: A ``UnixDatagramIPCTransport/SystemError`` if it cannot be written, with `ENOENT`
    ///   if its directory is not there.
    static func writeFile(_ bytes: [UInt8], atPath path: FilePath) throws {
      let descriptor = try UnixDescriptor(
        open(path.string, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o666),
        from: "open"
      )
      var written = 0
      while written < bytes.count {
        let count = bytes.withUnsafeBytes {
          UnixPlatform.writeBytes(
            UnsafeRawBufferPointer(rebasing: $0[written...]),
            to: descriptor.rawValue
          )
        }
        if count < 0 {
          guard errno == EINTR else { throw UnixDatagramIPCTransport.SystemError.last("write") }
          continue
        }
        written += count
      }
    }

    /// How long before now the file at `path` itself, not what a symbolic link there names, was
    /// last modified, by the system's clock, or `nil` if it cannot be looked up.
    ///
    /// A file modified after now, by a clock set back, has a negative age.
    static func ageOfFile(atPath path: FilePath) -> Duration? {
      var now = timespec()
      guard let status = status(atPath: path, followingSymbolicLink: false),
        clock_gettime(CLOCK_REALTIME, &now) == 0
      else { return nil }
      #if canImport(Darwin)
        let modified = status.st_mtimespec
      #else
        let modified = status.st_mtim
      #endif
      return .seconds(Int64(now.tv_sec) - Int64(modified.tv_sec))
        + .nanoseconds(Int64(now.tv_nsec) - Int64(modified.tv_nsec))
    }
  }
#endif
