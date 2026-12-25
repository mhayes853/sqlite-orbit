#if canImport(Darwin) || os(Linux) || os(Android)
  import _SQLiteOrbitPlatform

  /// A nonblocking Unix-domain datagram socket, either bound to the path peers send to or
  /// connected to one peer's.
  struct UnixDatagramSocket: ~Copyable, Sendable {
    /// What became of a datagram offered to a connected socket.
    enum SendOutcome: Equatable {
      case sent
      case full
      case peerGone
      case failed(UnixDatagramIPCTransport.SystemError)
    }

    /// Whether an endpoint is still there, as ``probe(_:)`` finds it.
    enum Liveness: Equatable, Sendable {
      case alive
      case dead
    }

    let descriptor: UnixDescriptor
    let boundFile: UnixFileIdentity?

    /// Creates a socket bound to `path`, binding under a hidden name beside `path` and renaming
    /// into place so peers never observe an unbound socket file.
    static func bind(path: String, receiveBufferByteCount: Int) throws -> Self {
      let temporaryPath = Self.temporaryPath(binding: path)
      let descriptor = try Self.makeDescriptor()
      var bufferBytes = Int32(clamping: receiveBufferByteCount)
      let size = socklen_t(MemoryLayout<Int32>.size)
      guard setsockopt(descriptor.rawValue, SOL_SOCKET, SO_RCVBUF, &bufferBytes, size) == 0 else {
        throw UnixDatagramIPCTransport.SystemError.last("setsockopt")
      }
      FileSystem.removeFile(atPath: FilePath(temporaryPath))
      guard try Self.withAddress(temporaryPath, { systemBind(descriptor.rawValue, $0, $1) }) == 0
      else {
        throw UnixDatagramIPCTransport.SystemError.last("bind")
      }
      do {
        guard let boundFile = UnixPlatform.fileIdentity(atPath: temporaryPath) else {
          throw UnixDatagramIPCTransport.SystemError.last("stat")
        }
        guard FileSystem.renameFile(atPath: FilePath(temporaryPath), toPath: FilePath(path)) else {
          throw UnixDatagramIPCTransport.SystemError.last("rename")
        }
        return Self(descriptor: descriptor, boundFile: boundFile)
      } catch {
        FileSystem.removeFile(atPath: FilePath(temporaryPath))
        throw error
      }
    }

    /// Finds whether a socket is bound at `path` by connecting to it. Only `ENOENT` or
    /// `ECONNREFUSED` counts as dead; every other outcome treats it as alive.
    static func probe(_ path: String) -> Liveness {
      do {
        if case nil = try Self.connect(to: path) { return .dead }
        return .alive
      } catch {
        return .alive
      }
    }

    /// The hidden name ``bind(path:receiveBufferByteCount:)`` binds under before renaming to `path`.
    static func temporaryPath(binding path: String) -> String {
      guard let slash = path.lastIndex(of: "/") else { return ".\(path)" }
      let name = path.index(after: slash)
      return "\(path[..<name]).\(path[name...])"
    }

    /// Creates an unbound socket connected to the one bound at `path`, or `nil` if nothing is
    /// bound there.
    static func connect(to path: String) throws -> Self? {
      let descriptor = try Self.makeDescriptor()
      guard
        try Self.withAddress(path, { systemConnect(descriptor.rawValue, $0, $1) }) == 0
      else {
        let code = errno
        if code == ENOENT || code == ECONNREFUSED { return nil }
        throw UnixDatagramIPCTransport.SystemError(operation: "connect", code: code)
      }
      return Self(descriptor: descriptor, boundFile: nil)
    }

    /// Sends `bytes` as one datagram, on a socket made by ``connect(to:)``.
    func send(_ bytes: [UInt8]) -> SendOutcome {
      let count = bytes.withUnsafeBytes {
        systemSend(self.descriptor.rawValue, $0.baseAddress!, $0.count, Self.sendFlags)
      }
      if count == bytes.count { return .sent }
      guard count < 0 else { return .failed(.messageTooLong("send")) }
      let code = errno
      if code == EWOULDBLOCK || code == ENOBUFS { return .full }
      if Self.peerGoneCodes.contains(code) { return .peerGone }
      return .failed(UnixDatagramIPCTransport.SystemError(operation: "send", code: code))
    }

    /// Receives one datagram into `buffer`, returning its length or `nil` when empty or failed.
    func receive(into buffer: UnsafeMutableBufferPointer<UInt8>) -> Int? {
      let count = recv(self.descriptor.rawValue, buffer.baseAddress!, buffer.count, 0)
      return count >= 0 ? count : nil
    }

    private static let peerGoneCodes: Set<Int32> = [ENOENT, ECONNREFUSED, ECONNRESET, ENOTCONN]

    private static func makeDescriptor() throws -> UnixDescriptor {
      #if canImport(Darwin)
        let descriptor = try UnixDescriptor(socket(AF_UNIX, SOCK_DGRAM, 0), from: "socket")
        var enabled: Int32 = 1
        // Darwin refuses a datagram larger than the sender's send buffer with `EMSGSIZE`, and that
        // buffer starts at 2 KiB, so it is raised past the longest datagram any endpoint accepts.
        var sendBufferByteCount: Int32 = 65_536
        let size = socklen_t(MemoryLayout<Int32>.size)
        guard
          fcntl(descriptor.rawValue, F_SETFL, O_NONBLOCK) == 0,
          fcntl(descriptor.rawValue, F_SETFD, FD_CLOEXEC) == 0,
          setsockopt(descriptor.rawValue, SOL_SOCKET, SO_NOSIGPIPE, &enabled, size) == 0,
          setsockopt(descriptor.rawValue, SOL_SOCKET, SO_SNDBUF, &sendBufferByteCount, size) == 0
        else { throw UnixDatagramIPCTransport.SystemError.last("socket") }
        return descriptor
      #else
        return try UnixDescriptor(socket(AF_UNIX, Self.socketType, 0), from: "socket")
      #endif
    }

    private static func withAddress<Result>(
      _ path: String,
      _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result
    ) throws -> Result {
      var storage = sockaddr_un()
      let bytes = Array(path.utf8) + [0]
      guard !path.utf8.contains(0) else {
        throw UnixDatagramIPCTransport.SystemError.invalidArgument("socket path contains NUL")
      }
      guard bytes.count <= MemoryLayout.size(ofValue: storage.sun_path) else {
        throw UnixDatagramIPCTransport.SystemError(
          operation: "socket path is too long",
          code: ENAMETOOLONG
        )
      }
      storage.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &storage.sun_path) { $0.copyBytes(from: bytes) }
      let length = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + bytes.count)
      #if canImport(Darwin)
        storage.sun_len = UInt8(length)
      #endif
      return withUnsafePointer(to: storage) { storage in
        storage.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
      }
    }

    #if canImport(Darwin)
      private static let sendFlags: Int32 = 0
    #else
      #if canImport(Glibc)
        private static let socketType =
          Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_NONBLOCK.rawValue)
          | Int32(SOCK_CLOEXEC.rawValue)
      #else
        private static let socketType =
          Int32(SOCK_DGRAM) | Int32(SOCK_NONBLOCK) | Int32(SOCK_CLOEXEC)
      #endif
      private static let sendFlags = Int32(MSG_NOSIGNAL)
    #endif
  }

  private func systemBind(
    _ fd: Int32,
    _ addr: UnsafePointer<sockaddr>,
    _ len: socklen_t
  ) -> Int32 { bind(fd, addr, len) }
  private let systemConnect = connect
  private let systemSend = send
#endif
