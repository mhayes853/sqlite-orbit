/// The settings an access may change on a connection, each kept beside the value the connection's
/// configuration gave it.
///
/// A setting counts as changed for as long as the value in effect on the connection differs from
/// its configured one. The handle restores every changed setting when an access ends and again,
/// for whatever could not be restored then, before the next access begins, so no access runs
/// under a setting an earlier one left behind. Only changes made through here are known: a raw
/// `PRAGMA` or a busy handler installed through the raw library is not tracked.
///
/// `query_only` is the exception: it belongs to the kind of access rather than to the access, and
/// nothing puts it back as it ends. On a connection that can write, every access that may write
/// turns it off as it begins, and a read turns it on only before lending something whose writes
/// Orbit cannot refuse itself, such as the raw handle. Changing it makes SQLite expire every
/// statement the connection has compiled, so setting it only when it must change is what lets
/// reads and writes that alternate keep the statements they share.
///
/// The handle keeps this in storage of its own rather than inline, since the handle is only ever
/// borrowed and the settings still have to change.
struct SQLiteConnectionSettings {
  private let selfAddress: UnsafeMutableRawPointer
  private let library: UnsafePointer<SQLiteLibrary>
  private let connection: OpaquePointer
  private let authorizer: SQLiteAuthorizerDispatcher
  private let statements: SQLiteStatementCache
  private var busyHandler: (@Sendable (_ attempt: Int) -> Bool)?

  private static let busyCallback: SQLiteBusyCallback = { userData, attempt in
    guard let userData else { return 0 }
    let settings = userData.assumingMemoryBound(to: SQLiteConnectionSettings.self)
    guard let handler = settings.pointee.busyHandler else { return 0 }
    // SQLite counts from zero, while the handler is documented in terms of attempts made.
    return handler(Int(attempt) + 1) ? 1 : 0
  }

  private let configuredBusyPolicy: SQLiteBusyPolicy
  private let configuredForeignKeys: Bool

  // Wraps every step the body of an access takes, for a driver whose writes can be suspended. The
  // driver's to set, once its connection is open.
  var stepInterceptor: SQLiteStatementStepInterceptor?

  /// The busy policy in effect on the connection.
  private(set) var busyPolicy: SQLiteBusyPolicy

  // A policy holds a closure, so whether the one in effect is the configured one is tracked rather
  // than compared. Reapplying the configured policy when it is already in effect would replace a
  // busy handler a connection setup installed, so it is only reapplied after a change.
  private(set) var isBusyPolicyConfigured = true

  private(set) var isForeignKeysEnabled: Bool
  // A pragma can change the native flag during preparation even if stepping later fails. If
  // recovery also fails, the next access must restore it even when the last known value matches.
  private var needsForeignKeysRestore = false

  // Configured off. A connection that can write turns it on when a read lends the raw handle, and
  // off as any access that may write begins. `nil` once a change has failed, since a pragma can
  // change the native flag while it compiles even when stepping it then fails: the next change
  // sets it whatever it needs.
  private var isQueryOnly: Bool? = false

  init(
    selfAddress: UnsafeMutableRawPointer,
    library: UnsafePointer<SQLiteLibrary>,
    connection: OpaquePointer,
    authorizer: SQLiteAuthorizerDispatcher,
    statements: SQLiteStatementCache,
    configuration: SQLiteConfiguration
  ) {
    self.selfAddress = selfAddress
    self.library = library
    self.connection = connection
    self.authorizer = authorizer
    self.statements = statements
    self.configuredBusyPolicy = configuration.busyPolicy
    self.configuredForeignKeys = configuration.isForeignKeysEnabled
    self.busyPolicy = configuration.busyPolicy
    self.isForeignKeysEnabled = configuration.isForeignKeysEnabled
  }

  /// Applies the configured busy policy, as a connection does once when it is opened.
  mutating func applyConfiguredBusyPolicy() throws {
    try apply(configuredBusyPolicy)
    isBusyPolicyConfigured = true
  }

  /// Applies `policy` until the access ends. The policy in effect is unchanged if applying fails.
  mutating func setBusyPolicy(_ policy: SQLiteBusyPolicy) throws {
    try apply(policy)
    isBusyPolicyConfigured = false
  }

  /// Puts back a policy saved before a scoped change, along with whether it was the configured
  /// one.
  mutating func restoreBusyPolicy(_ policy: SQLiteBusyPolicy, isConfigured: Bool) throws {
    try apply(policy)
    isBusyPolicyConfigured = isConfigured
  }

  private mutating func apply(_ policy: SQLiteBusyPolicy) throws {
    switch policy {
    case .handler(let handler):
      let busyHandlerAPI = try library.pointee.require(library.pointee.busyHandler, for: .busyHandler)
      let previous = busyHandler
      busyHandler = handler
      let code = busyHandlerAPI.install(connection, Self.busyCallback, selfAddress)
      do {
        try library.pointee.check(code, on: connection)
      } catch {
        busyHandler = previous
        throw error
      }
    case .timeout, .waitIndefinitely:
      let milliseconds = policy.timeoutMilliseconds ?? 0
      let code = library.pointee.connections.setBusyTimeout(connection, milliseconds)
      try library.pointee.check(code, on: connection)
    }
    busyPolicy = policy
  }

  mutating func setForeignKeysEnabled(_ isEnabled: Bool) throws {
    guard library.pointee.connections.isAutocommit(connection) != 0 else {
      throw SQLiteError(
        code: .misuse,
        message: "Foreign keys cannot be changed inside a transaction"
      )
    }
    guard isForeignKeysEnabled != isEnabled || needsForeignKeysRestore else { return }
    let previous = isForeignKeysEnabled
    do {
      try executeForeignKeys(isEnabled)
    } catch {
      needsForeignKeysRestore = true
      authorizer.withoutUserAuthorization { try? executeForeignKeys(previous) }
      throw error
    }
  }

  private mutating func executeForeignKeys(_ isEnabled: Bool) throws {
    // Numeric booleans are accepted by both SQLite and Turso. The statement runs the way one the
    // connection executes does, so cached statements compiled under the old setting are dropped.
    try authorizer.requiringExecution {
      try SQLiteConnection.executeScript(
        "PRAGMA foreign_keys = \(isEnabled ? 1 : 0)",
        compiledBy: statements
      )
    }
    isForeignKeysEnabled = isEnabled
    needsForeignKeysRestore = false
  }

  /// Sets `query_only` unless it is known to be set that way already. A failed change leaves it
  /// unknown, so the next call sets it whatever it asks for.
  mutating func ensureQueryOnly(_ isQueryOnly: Bool) throws {
    guard self.isQueryOnly != isQueryOnly else { return }
    self.isQueryOnly = nil
    try authorizer.requiringExecution {
      try statements.execute(isQueryOnly ? .queryOnly : .writable)
    }
    self.isQueryOnly = isQueryOnly
  }

  /// Turns `query_only` on before a read lends something whose writes only it can refuse.
  ///
  /// Turning it on is the driver's own enforcement rather than the application's statement, so
  /// the application's authorization does not apply to it. The pragma is fixed and takes effect as
  /// it compiles, so little but running out of memory, or an interruption while another statement
  /// runs, can stop it. Should it fail, the read goes on without it rather than fail where nothing
  /// can throw, and the next change sets it whatever it needs.
  mutating func ensureQueryOnlyForUncheckedAccess() {
    guard isQueryOnly != true else { return }
    authorizer.withoutUserAuthorization { try? ensureQueryOnly(true) }
  }

  /// Puts every changed setting back to its configured value, except `query_only`, which belongs
  /// to the kind of access rather than to the access.
  ///
  /// Every changed setting is attempted even after one fails, so one failure leaves no more
  /// behind than it has to. A setting that cannot be restored stays changed.
  ///
  /// - Throws: The first failure.
  mutating func restore() throws {
    var failure: (any Error)?
    if !isBusyPolicyConfigured {
      do {
        try applyConfiguredBusyPolicy()
      } catch {
        failure = error
      }
    }
    if isForeignKeysEnabled != configuredForeignKeys || needsForeignKeysRestore {
      do {
        try setForeignKeysEnabled(configuredForeignKeys)
      } catch {
        failure = failure ?? error
      }
    }
    if let failure { throw failure }
  }
}
