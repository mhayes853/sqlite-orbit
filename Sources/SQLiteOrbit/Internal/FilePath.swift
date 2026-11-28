/// A file path, and the string operations on it, which touch no file unless they say so.
///
/// These spell out what the package used to ask of Foundation's file `URL`, so that a path is
/// standardized, split and joined exactly as it was, and every process agrees on it however it
/// was built. Where Darwin's Foundation and the others' differ, each platform keeps its own
/// Foundation's answer, which is what identities computed before were made from.
///
/// On Windows a path's root is a drive, `C:/`, or a share, `//server/share`, as well as `/`, and a
/// backslash separates components as a slash does. A standardized path is spelled as Foundation
/// spells a file URL's path there, `C:/Users/me/db.sqlite`, but it is made absolute by Windows
/// itself rather than by Foundation, which loses the drive of a path such as `/tmp`, and the
/// second slash of a share.
///
/// A path is compared as the string it is, so two spellings of one file are different paths
/// until ``standardized()`` makes them one.
///
/// ```swift
/// let directory: FilePath = "/tmp/sqlite-orbit"
/// let lock = directory.appending("open-locks").appending("db.lock")
/// ```
struct FilePath: Hashable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
  /// The path, as the C library is handed it.
  var string: String

  /// Creates a path from its string.
  init(_ string: String) {
    self.string = string
  }

  init(stringLiteral string: String) {
    self.string = string
  }

  var description: String {
    self.string
  }

  /// Whether the path is the empty string.
  var isEmpty: Bool {
    self.string.isEmpty
  }

  /// Whether the path begins at the root: with a slash, or on Windows with a drive and a
  /// separator, or with a share.
  var isAbsolute: Bool {
    #if os(Windows)
      let utf8 = Array(self.string.utf8)
      return utf8.count >= 2 && Self.isSeparator(utf8[0]) && Self.isSeparator(utf8[1])
        || utf8.count >= 3 && Self.hasDrive(utf8) && Self.isSeparator(utf8[2])
    #else
      self.string.utf8.first == Self.slash
    #endif
  }

  /// How many bytes at the start of the path are its root: none for a relative path, `/`, and on
  /// Windows a drive with the separator after it, `C:/`, a drive alone for a path relative to that
  /// drive's current directory, `C:`, or a share, `//server/share`.
  ///
  /// A root is never shortened by removing trailing separators or components.
  private var rootByteCount: Int {
    let utf8 = Array(self.string.utf8)
    #if os(Windows)
      if Self.hasDrive(utf8) {
        return utf8.count >= 3 && Self.isSeparator(utf8[2]) ? 3 : 2
      }
      if utf8.count >= 2, Self.isSeparator(utf8[0]), Self.isSeparator(utf8[1]) {
        // The server's name, then the share's, each running to the next separator.
        var end = 2
        for _ in 0..<2 {
          while end < utf8.count, Self.isSeparator(utf8[end]) { end += 1 }
          while end < utf8.count, !Self.isSeparator(utf8[end]) { end += 1 }
        }
        return end
      }
    #endif
    return utf8.first.map(Self.isSeparator) == true ? 1 : 0
  }

  /// The path's root, as ``rootByteCount`` measures it.
  private var root: Self {
    Self(String(decoding: self.string.utf8.prefix(self.rootByteCount), as: UTF8.self))
  }

  // MARK: - Components

  /// The path with `component` appended and one slash between them, as a file `URL` appends a
  /// path component to a directory.
  func appending(_ component: String) -> Self {
    Self(
      self.string.utf8.last.map(Self.isSeparator) == true
        ? self.string + component : self.string + "/" + component
    )
  }

  /// The path's last component, or the root, such as `/`, for the root.
  ///
  /// Trailing slashes are ignored, as a file `URL`'s `lastPathComponent` ignores them.
  var lastComponent: String {
    let path = self.removingTrailingSlashes()
    let utf8 = Array(path.string.utf8)
    let rootByteCount = path.rootByteCount
    guard utf8.count > rootByteCount else { return path.string }
    let start = utf8.lastIndex(where: Self.isSeparator).map { max($0 + 1, rootByteCount) }
    return String(decoding: utf8[(start ?? rootByteCount)...], as: UTF8.self)
  }

  /// The path with its last component removed, as a file `URL`'s `deletingLastPathComponent()`
  /// then `path` spell it: the parent of `/a/b` is `/a`, the root is its own parent, and so is a
  /// path whose last component is `..`, which is not removed. The parent of a relative path of
  /// one component is the empty path.
  func removingLastComponent() -> Self {
    let path = self.removingTrailingSlashes()
    let utf8 = Array(path.string.utf8)
    let rootByteCount = path.rootByteCount
    guard utf8.count > rootByteCount, path.lastComponent != ".." else { return path }
    guard let index = utf8.lastIndex(where: Self.isSeparator), index >= rootByteCount else {
      return path.root
    }
    return Self(String(decoding: utf8[..<index], as: UTF8.self))
  }

  /// Whether the path is `prefix` or is inside it: `prefix` followed by a slash.
  func starts(with prefix: Self) -> Bool {
    let utf8 = self.string.utf8
    guard utf8.starts(with: prefix.string.utf8) else { return false }
    let end = utf8.index(utf8.startIndex, offsetBy: prefix.string.utf8.count)
    return end == utf8.endIndex || Self.isSeparator(utf8[end])
  }

  // MARK: - Lexical Normalization

  /// The path with trailing slashes removed, leaving its root, such as `/`, alone.
  func removingTrailingSlashes() -> Self {
    let utf8 = Array(self.string.utf8)
    let rootByteCount = self.rootByteCount
    var end = utf8.count
    while end > rootByteCount, Self.isSeparator(utf8[end - 1]) { end -= 1 }
    return end == utf8.count ? self : Self(String(decoding: utf8[..<end], as: UTF8.self))
  }

  /// The path with each run of slashes replaced with one.
  func compressingSlashes() -> Self {
    var previousWasSlash = false
    let utf8 = self.string.utf8.filter { byte in
      defer { previousWasSlash = byte == Self.slash }
      return !(previousWasSlash && byte == Self.slash)
    }
    return Self(String(decoding: utf8, as: UTF8.self))
  }

  /// The absolute path with its `.` and `..` segments removed by the rules of RFC 3986, section
  /// 5.2.4, as a file `URL` removes them: a `..` removes the segment before it, empty ones
  /// included, and a `..` at the root is dropped.
  func removingDotSegments() -> Self {
    var segments: [ArraySlice<UInt8>] = []
    var endsInDirectory = false
    for segment in self.segments.dropFirst() {
      endsInDirectory = segment.elementsEqual(Self.dot) || segment.elementsEqual(Self.dotDot)
      if segment.elementsEqual(Self.dot) {
        continue
      } else if segment.elementsEqual(Self.dotDot) {
        _ = segments.popLast()
      } else {
        segments.append(segment)
      }
    }
    var utf8: [UInt8] = []
    for segment in segments {
      utf8.append(Self.slash)
      utf8.append(contentsOf: segment)
    }
    if utf8.isEmpty || endsInDirectory {
      utf8.append(Self.slash)
    }
    return Self(String(decoding: utf8, as: UTF8.self))
  }

  /// Whether the path has a component that is exactly `..`.
  var hasDotDotComponent: Bool {
    self.segments.contains { $0.elementsEqual(Self.dotDot) }
  }

  /// The path split at every slash, bytewise, so a combining character after a slash never hides
  /// it, empty segments included.
  private var segments: [ArraySlice<UInt8>] {
    Array(self.string.utf8).split(separator: Self.slash, omittingEmptySubsequences: false)
  }

  private static let slash = UInt8(ascii: "/")
  private static let backslash = UInt8(ascii: "\\")
  private static let dot = [UInt8(ascii: ".")]
  private static let dotDot = [UInt8(ascii: "."), UInt8(ascii: ".")]

  /// Whether `byte` separates two components: a slash, or on Windows a backslash too.
  private static func isSeparator(_ byte: UInt8) -> Bool {
    #if os(Windows)
      byte == slash || byte == backslash
    #else
      byte == slash
    #endif
  }

  #if os(Windows)
    /// Whether `utf8` begins with a drive, an ASCII letter and a colon.
    private static func hasDrive(_ utf8: [UInt8]) -> Bool {
      utf8.count >= 2 && utf8[1] == UInt8(ascii: ":")
        && (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(utf8[0] | 0x20)
    }
  #endif

  // MARK: - Standardizing

  #if os(Windows)
    /// The path made absolute and standardized as Windows makes it absolute when it opens a file,
    /// with `GetFullPathNameW`, then spelled as ``init(windowsPath:)`` spells it:
    ///
    /// - A relative path starts from the current directory, one relative to a drive from that
    ///   drive's current directory, and one beginning with a single separator from the current
    ///   drive's root.
    /// - Runs of separators become one, trailing separators go, and so do the `.` and `..`
    ///   segments, by their text alone: a `..` past the root is dropped.
    /// - A slash before a drive, as in `/C:/db`, which a file URL's path can begin with, goes.
    /// - A tilde is an ordinary component, as Foundation has it on Windows.
    ///
    /// The path is returned unchanged if Windows cannot make it absolute.
    func standardized() -> Self {
      var utf8 = Array((self.isEmpty ? "." : self.string).utf8)
      if utf8.count >= 3, Self.isSeparator(utf8[0]), Self.hasDrive(Array(utf8.dropFirst())) {
        utf8.removeFirst()
      }
      let path = Self(String(decoding: utf8, as: UTF8.self))
      return FileSystem.fullPath(path).map { Self(windowsPath: $0.string) } ?? self
    }

    /// The path made absolute, as ``standardized()`` makes it, which on Windows is all one step.
    func absolute() -> Self {
      self.standardized()
    }

    /// Standardizes this absolute path, as ``standardized()`` does.
    func standardizingAbsolutePath() -> Self {
      self.standardized()
    }

    /// A path Windows returned, spelled as Foundation spells a file URL's path there: with
    /// slashes for separators, one between each component, none after the last but the root's,
    /// and without the `\\?\` prefix that lifts the length limit, which a resolved path has.
    ///
    /// ```swift
    /// FilePath(windowsPath: #"\\?\C:\Users\me\"#)  // C:/Users/me
    /// FilePath(windowsPath: #"\\?\UNC\server\share\db"#)  // //server/share/db
    /// ```
    init(windowsPath: String) {
      var utf8 = windowsPath.utf8.map { $0 == Self.backslash ? Self.slash : $0 }
      let verbatim = Array("//?/".utf8)
      if utf8.starts(with: verbatim) {
        let rest = Array(utf8.dropFirst(verbatim.count))
        let share = Array("UNC/".utf8)
        if rest.starts(with: share) {
          utf8 = [Self.slash, Self.slash] + rest.dropFirst(share.count)
        } else if Self.hasDrive(rest) {
          utf8 = rest
        }
      }
      let path = Self(String(decoding: utf8, as: UTF8.self))
      let rootByteCount = path.rootByteCount
      var previousWasSeparator = utf8.prefix(rootByteCount).last == Self.slash
      let rest = utf8.dropFirst(rootByteCount).filter { byte in
        defer { previousWasSeparator = byte == Self.slash }
        return !(previousWasSeparator && byte == Self.slash)
      }
      self = Self(String(decoding: utf8.prefix(rootByteCount) + rest, as: UTF8.self))
        .removingTrailingSlashes()
    }
  #else
    /// The path made absolute and standardized, preserving the platform's original Foundation
    /// file-URL spelling:
    ///
    /// - The path is made absolute as ``absolute()`` makes it, so a tilde at its start is expanded
    ///   outside Darwin and is an ordinary component on Darwin.
    /// - Runs of slashes become one, and trailing slashes go.
    /// - A path that still has a `..` component has its symbolic links resolved, if every
    ///   component of it exists, so each `..` names the parent it does on disk. A `..` after a link
    ///   to a file cannot be resolved, so it is removed as text instead.
    /// - Its `.` and `..` segments are removed, and a path beginning `/private/`,
    ///   `/private/var/automount/` or `/var/automount/` loses that prefix if what is left exists and
    ///   is not in one of the system's top-level directories.
    ///
    /// A relative path is returned unchanged where the current directory cannot be read.
    func standardized() -> Self {
      let path = self.absolute()
      guard path.isAbsolute else { return path }
      return path.standardizingAbsolutePath().removingTrailingSlashes()
    }

    /// The path made absolute with the platform's original Foundation file-URL spelling:
    /// a relative one is resolved against the current
    /// directory, its `.` and `..` segments removed as it is, and trailing slashes go.
    ///
    /// Outside Darwin, a path beginning with a tilde starts from a home directory, as
    /// `expandingTilde()` has it. Darwin takes the tilde for an ordinary component, so `~/db` is
    /// `db` in a directory named `~` in the current directory.
    ///
    /// A relative path is returned unchanged where the current directory cannot be read.
    func absolute() -> Self {
      #if canImport(Darwin)
        var path = self.isEmpty ? "." : self
      #else
        var path = self.isEmpty ? "." : self.expandingTilde()
      #endif
      if !path.isAbsolute {
        guard let currentDirectory = FileSystem.currentDirectory else { return path }
        path = currentDirectory.appending(path.string).removingDotSegments()
      }
      return path.removingTrailingSlashes()
    }

    #if !canImport(Darwin)
      /// The path with a leading `~` replaced by the current user's home directory, and a leading
      /// `~user` by that user's, as Foundation's `expandingTildeInPath` has it. A path naming a user
      /// there is no such user for is returned unchanged.
      func expandingTilde() -> Self {
        let utf8 = self.string.utf8
        guard utf8.first == UInt8(ascii: "~") else { return self }
        let firstSlash = utf8.firstIndex(of: Self.slash) ?? utf8.endIndex
        let afterTilde = utf8.index(after: utf8.startIndex)
        let home: Self
        if firstSlash == afterTilde {
          home = FileSystem.homeDirectory
        } else {
          let user = String(decoding: utf8[afterTilde..<firstSlash], as: UTF8.self)
          guard let userHome = FileSystem.homeDirectory(forUser: user) else { return self }
          home = userHome
        }
        return Self(home.string + String(decoding: utf8[firstSlash...], as: UTF8.self))
      }
    #endif

    /// Standardizes this absolute path as Foundation's `standardizingPath` does, and as its
    /// `resolvingSymlinksInPath()` does once the links are resolved:
    /// runs of slashes become one, trailing slashes go, a `..` is resolved through symbolic links
    /// where every component exists, `.` and `..` segments are removed, and a `/private/`,
    /// `/private/var/automount/` or `/var/automount/` prefix goes if what is left exists and is not
    /// in one of the system's top-level directories.
    func standardizingAbsolutePath() -> Self {
      var result = self.compressingSlashes().removingTrailingSlashes()
      if result.hasDotDotComponent, let resolved = FileSystem.resolvingSymbolicLinks(result) {
        result = resolved
      }
      return result.removingDotSegments().strippingAutomountPrefix()
    }
  #endif

  /// Resolves every symbolic link in the path if its components all exist, then standardizes
  /// it, as Foundation's `resolvingSymlinksInPath()` does on every platform: with
  /// ``standardizingAbsolutePath()``, which strips a `/private/` prefix there is a file without,
  /// as `/private/var/folders/...` becomes `/var/folders/...` on Darwin. A path that cannot be
  /// resolved is standardized as it is.
  func resolvingSymbolicLinks() -> Self {
    (FileSystem.resolvingSymbolicLinks(self) ?? self).standardizingAbsolutePath()
  }

  private static let automountPrefixes = ["/private/var/automount/", "/var/automount/", "/private/"]

  private static let automountExclusions: [Self] = [
    "/Applications", "/Library", "/System", "/Users", "/Volumes", "/bin", "/cores", "/dev", "/opt",
    "/private", "/sbin", "/usr"
  ]

  private func strippingAutomountPrefix() -> Self {
    let utf8 = self.string.utf8
    guard let prefix = Self.automountPrefixes.first(where: { utf8.starts(with: $0.utf8) }) else {
      return self
    }
    // The slash that ends the prefix begins what is left.
    let remainder = Self(String(decoding: utf8.dropFirst(prefix.utf8.count - 1), as: UTF8.self))
    guard !Self.automountExclusions.contains(where: { remainder.starts(with: $0) }),
      FileSystem.fileExists(atPath: remainder)
    else { return self }
    return remainder
  }
}
