#if canImport(Darwin) || os(Linux) || os(Android)
  import _SQLiteOrbitPlatform

  #if canImport(Darwin)
    // `kevent` names both the event struct and the call that takes it.
    let systemKevent = kevent

    extension UnixDescriptor {
      static func makeKqueue() throws -> Self {
        let descriptor = try Self(kqueue(), from: "kqueue")
        _ = fcntl(descriptor.rawValue, F_SETFD, FD_CLOEXEC)
        return descriptor
      }

      func registerKevent(
        identifier: UInt,
        filter: Int32,
        flags: Int32,
        filterFlags: Int32 = 0
      ) throws {
        var change = kevent(
          ident: identifier,
          filter: Int16(filter),
          flags: UInt16(flags),
          fflags: UInt32(filterFlags),
          data: 0,
          udata: nil
        )
        guard systemKevent(rawValue, &change, 1, nil, 0, nil) == 0 else {
          throw UnixDatagramIPCTransport.SystemError.last("kevent")
        }
      }
    }
  #endif

  enum UnixPlatform {
    /// The `errno` the calling thread's last failed call left behind.
    static var lastErrorCode: Int32 { errno }

    /// The `errno` values shared with higher-level IPC code and tests.
    enum ErrorCode {
      static let noSuchFile: Int32 = ENOENT
      static let notEmpty: Int32 = ENOTEMPTY
      static let fileExists: Int32 = EEXIST
    }

    /// Reads into `buffer`, which must not be empty, retrying a read a signal interrupts.
    static func readBytes(
      from descriptor: Int32,
      into buffer: UnsafeMutableRawBufferPointer
    ) -> Int {
      while true {
        let count = read(descriptor, buffer.baseAddress!, buffer.count)
        if count >= 0 || errno != EINTR { return count }
      }
    }

    /// Which file the path `path` names now, following a symbolic link.
    static func fileIdentity(atPath path: String) -> UnixFileIdentity? {
      UnixFileIdentity { stat(path, &$0) }
    }
  }

  /// Which file a path or descriptor refers to: its device and inode, which no two files that
  /// exist at the same time share.
  struct UnixFileIdentity: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64

    /// Reads the identity `lookUp` fills in, or fails if `lookUp` does not return 0.
    init?(_ lookUp: (inout stat) -> Int32) {
      var status = stat()
      guard lookUp(&status) == 0 else { return nil }
      // Each C library gives `dev_t` and `ino_t` a width and signedness of its own.
      self.device = UInt64(truncatingIfNeeded: status.st_dev)
      self.inode = UInt64(truncatingIfNeeded: status.st_ino)
    }
  }

  extension UnixDatagramIPCTransport.SystemError {
    static func last(_ operation: String) -> Self {
      Self(operation: operation, code: errno)
    }

    static func invalidArgument(_ operation: String) -> Self {
      Self(operation: operation, code: EINVAL)
    }

    static func messageTooLong(_ operation: String) -> Self {
      Self(operation: operation, code: EMSGSIZE)
    }
  }
#endif
