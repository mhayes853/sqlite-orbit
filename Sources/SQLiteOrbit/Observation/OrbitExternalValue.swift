#if canImport(Observation)
  import Observation

  /// A thread-safe, observable value whose reads can invalidate an ``OrbitValueObservation``.
  ///
  /// Capture one in an observation's fetch to make the observation depend on something outside
  /// the database, such as a search field or a filter toggle. Whenever the fetch reads it, the
  /// observation records that read alongside the database regions it read, and a later change to
  /// what it read makes the observation fetch again.
  ///
  /// Accessing a member through dynamic member lookup observes only that member, so changing one
  /// field does not refetch an observation that read only another. Accessing ``value`` observes
  /// the value as a whole. Every read and write is synchronized, so the value can be updated from
  /// any thread while observations read it.
  ///
  /// ```swift
  /// struct Filters: Sendable {
  ///   var showsCompleted = false
  ///   var search = ""
  /// }
  ///
  /// let filters = OrbitExternalValue(Filters())
  /// let observation = OrbitValueObservation.tracking { transaction in
  ///   if filters.showsCompleted {
  ///     try Reminder.all.fetchAll(transaction)
  ///   } else {
  ///     try Reminder.where { !$0.isCompleted }.fetchAll(transaction)
  ///   }
  /// }
  ///
  /// filters.showsCompleted = true  // The observation fetches again.
  /// filters.search = "milk"        // It did not read `search`, so it does not.
  /// ```
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  @dynamicMemberLookup
  public final class OrbitExternalValue<Wrapped: Sendable>: Observable, Sendable {
    private typealias MemberPath<Member: Sendable> =
      SendableKeyPath<WritableKeyPath<Wrapped, Member>>
    private typealias ObservedPath = SendableKeyPath<PartialKeyPath<Wrapped>>

    private struct State {
      var value: Wrapped
      var valueVersion: UInt64 = 0
      var replacementVersion: UInt64 = 0
      var memberVersions = [ObservedPath: UInt64]()
    }

    private let registrar = ObservationRegistrar()
    private let state: Lock<State>

    /// Creates an external value holding `value`.
    ///
    /// - Parameter value: The initial value.
    public init(_ value: Wrapped) {
      self.state = Lock(State(value: value))
    }

    /// The complete underlying value.
    ///
    /// Reading this property observes every mutation. Prefer dynamic member lookup when only a
    /// subset of a structured value affects the observation.
    public var value: Wrapped {
      get {
        registrar.access(self, keyPath: \.value)
        let (value, version) = state.withLock { ($0.value, $0.valueVersion) }
        ExternalAccessRecorder.record {
          { [self] in state.withLock { $0.valueVersion == version } }
        }
        return value
      }
      set { update { $0 = newValue } }
      _modify {
        var value = self.value
        defer { self.value = value }
        yield &value
      }
    }

    /// Reads or replaces one observed member of the underlying value.
    public subscript<Member: Sendable>(
      dynamicMember keyPath: WritableKeyPath<Wrapped, Member>
    ) -> Member {
      get {
        let memberPath = MemberPath(keyPath)
        let observedPath = ObservedPath(keyPath)
        let modelPath = (\OrbitExternalValue<Wrapped>.value).appending(path: keyPath)
        registrar.access(self, keyPath: \.replacementEpoch)
        registrar.access(self, keyPath: modelPath)
        let (value, memberVersion, replacementVersion) = state.withLock { state in
          (
            state.value[keyPath: memberPath.value],
            state.memberVersions[observedPath, default: 0],
            state.replacementVersion
          )
        }
        ExternalAccessRecorder.record {
          { [self] in
            state.withLock {
              $0.memberVersions[observedPath, default: 0] == memberVersion
                && $0.replacementVersion == replacementVersion
            }
          }
        }
        return value
      }
      set { update(keyPath) { $0 = newValue } }
      _modify {
        var value = self[dynamicMember: keyPath]
        defer { self[dynamicMember: keyPath] = value }
        yield &value
      }
    }

    /// Atomically mutates the complete underlying value.
    ///
    /// Since the changed members cannot be inferred from an arbitrary operation, this notifies
    /// whole-value observers and all current member observers.
    public func update(
      _ operation: (inout Wrapped) throws -> Void
    ) rethrows {
      registrar.willSet(self, keyPath: \.value)
      registrar.willSet(self, keyPath: \.replacementEpoch)
      defer {
        registrar.didSet(self, keyPath: \.replacementEpoch)
        registrar.didSet(self, keyPath: \.value)
      }
      try state.withLock { state in
        defer {
          state.valueVersion &+= 1
          state.replacementVersion &+= 1
        }
        try operation(&state.value)
      }
    }

    /// Atomically mutates one member of the underlying value.
    public func update<Member: Sendable>(
      _ keyPath: WritableKeyPath<Wrapped, Member>,
      _ operation: (inout Member) throws -> Void
    ) rethrows {
      let memberPath = MemberPath(keyPath)
      let observedPath = ObservedPath(keyPath)
      let modelPath = (\OrbitExternalValue<Wrapped>.value).appending(path: keyPath)
      registrar.willSet(self, keyPath: modelPath)
      registrar.willSet(self, keyPath: \.value)
      defer {
        registrar.didSet(self, keyPath: \.value)
        registrar.didSet(self, keyPath: modelPath)
      }
      try state.withLock { state in
        defer {
          state.valueVersion &+= 1
          state.memberVersions[observedPath, default: 0] &+= 1
        }
        try operation(&state.value[keyPath: memberPath.value])
      }
    }

    // Member reads also observe this key. Only whole-value mutations announce it, which lets a
    // replacement invalidate every member without retaining every key path ever accessed.
    private var replacementEpoch: UInt8 { 0 }
  }
#endif
