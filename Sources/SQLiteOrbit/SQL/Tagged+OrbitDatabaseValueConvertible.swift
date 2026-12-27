#if Tagged
  public import Tagged

  /// A tagged value is stored as its raw value is.
  ///
  /// ```swift
  /// struct Reminder {
  ///   typealias ID = Tagged<Self, Int>
  ///   let id: ID
  /// }
  ///
  /// let query: SQL = "SELECT title FROM reminders WHERE id = \(reminder.id)"
  /// ```
  extension Tagged: ConvertibleToOrbitDatabaseValue
  where RawValue: ConvertibleToOrbitDatabaseValue {}

  /// A tagged value is read as its raw value is.
  ///
  /// ```swift
  /// let ids = try transaction.fetchAll("SELECT id FROM reminders", as: Reminder.ID.self)
  /// ```
  extension Tagged: ConvertibleFromOrbitDatabaseValue
  where RawValue: ConvertibleFromOrbitDatabaseValue {}

  /// A tagged value is read from a row's first column as its raw value is.
  ///
  /// ```swift
  /// let id = try transaction.fetchOne("SELECT max(id) FROM reminders", as: Reminder.ID?.self)
  /// ```
  extension Tagged: ConvertibleFromOrbitDatabaseRow
  where RawValue: ConvertibleFromOrbitDatabaseValue {
    /// Creates a tagged value from a row's first column.
    ///
    /// The column is read as the raw value, so a row that reads that type straight out of
    /// SQLite's buffers, as it does a `UUID`, does so for its tagged form too.
    @inlinable
    public init<Row: OrbitDatabaseRow & ~Copyable & ~Escapable>(
      orbitDatabaseRow row: borrowing Row
    ) throws {
      self.init(rawValue: try row[0, as: RawValue.self])
    }
  }
#endif
