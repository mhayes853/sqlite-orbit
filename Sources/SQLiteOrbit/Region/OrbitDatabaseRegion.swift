#if StructuredQueries
  public import StructuredQueries
#endif

/// A set of columns in a database.
///
/// A region can cover no columns, every column in the database, every column in particular
/// tables, or particular columns in those tables. Regions are standalone values: constructing
/// one does not open or inspect a database.
///
/// ```swift
/// let titles = OrbitDatabaseRegion(column: "title", in: "reminders")
/// let tags = OrbitDatabaseRegion(table: "tags")
/// let observed = titles.union(tags)
/// ```
public struct OrbitDatabaseRegion: Hashable, Sendable, SetAlgebra {
  /// The element type used by `SetAlgebra`.
  ///
  /// Like `OptionSet`, a region's elements are themselves regions. This allows individual column,
  /// whole-table, and composite regions to be inserted and removed through the same interface.
  public typealias Element = Self

  struct TableIdentifier: Hashable, Sendable {
    let schema: SQLiteSchemaName
    let name: String

    init(schema: SQLiteSchemaName, name: String) {
      self.schema = schema
      self.name = name.asciiLowercased
    }
  }

  struct TableRegion: Hashable, Sendable {
    /// Whether a column not listed in `exceptions` belongs to the region.
    let includesUnspecifiedColumns: Bool
    /// Columns whose membership is the inverse of `includesUnspecifiedColumns`.
    private(set) var exceptions: Set<String>

    static let empty = Self(includesUnspecifiedColumns: false, exceptions: [])
    static let full = Self(includesUnspecifiedColumns: true, exceptions: [])

    static func columns(_ columns: Set<String>) -> Self {
      Self(includesUnspecifiedColumns: false, exceptions: columns)
    }

    func contains(column: String) -> Bool {
      includesUnspecifiedColumns != exceptions.contains(column)
    }

    /// Adds a column, already lowercased, to the region, for building one a column at a time.
    mutating func insert(column: String) {
      guard !includesUnspecifiedColumns else { return }
      exceptions.insert(column)
    }

    mutating func formUnion(_ other: Self) {
      if self == .empty {
        self = other
        return
      }
      switch (includesUnspecifiedColumns, other.includesUnspecifiedColumns) {
      case (false, false):
        exceptions.formUnion(other.exceptions)
      case (true, false):
        exceptions.subtract(other.exceptions)
      case (false, true):
        self = Self(
          includesUnspecifiedColumns: true,
          exceptions: other.exceptions.subtracting(exceptions)
        )
      case (true, true):
        exceptions.formIntersection(other.exceptions)
      }
    }

    func isSubset(of other: Self) -> Bool {
      switch (includesUnspecifiedColumns, other.includesUnspecifiedColumns) {
      case (false, false): exceptions.isSubset(of: other.exceptions)
      case (false, true): exceptions.isDisjoint(with: other.exceptions)
      case (true, false): false
      case (true, true): other.exceptions.isSubset(of: exceptions)
      }
    }

    func isDisjoint(with other: Self) -> Bool {
      switch (includesUnspecifiedColumns, other.includesUnspecifiedColumns) {
      case (false, false): exceptions.isDisjoint(with: other.exceptions)
      case (false, true): exceptions.isSubset(of: other.exceptions)
      case (true, false): other.exceptions.isSubset(of: exceptions)
      case (true, true): false  // Both include every column outside their finite exclusions.
      }
    }

    func union(_ other: Self) -> Self {
      var result = self
      result.formUnion(other)
      return result
    }

    // Every column this lacks. The exceptions are the same ones, with their meaning inverted.
    private var complement: Self {
      Self(includesUnspecifiedColumns: !includesUnspecifiedColumns, exceptions: exceptions)
    }

    func intersection(_ other: Self) -> Self {
      complement.union(other.complement).complement
    }

    func subtracting(_ other: Self) -> Self {
      complement.union(other).complement
    }

    func symmetricDifference(_ other: Self) -> Self {
      // A column both list is treated alike by both defaults, so it follows the combined one.
      Self(
        includesUnspecifiedColumns: includesUnspecifiedColumns != other.includesUnspecifiedColumns,
        exceptions: exceptions.symmetricDifference(other.exceptions)
      )
    }
  }

  /// Whether columns in a table not listed in `tableRegions` belong to the region.
  let includesUnspecifiedTables: Bool
  /// Table regions that differ from the unspecified-table default.
  private(set) var tableRegions: [TableIdentifier: TableRegion]

  init(
    includesUnspecifiedTables: Bool,
    tableRegions: [TableIdentifier: TableRegion]
  ) {
    let defaultTableRegion: TableRegion = includesUnspecifiedTables ? .full : .empty
    self.includesUnspecifiedTables = includesUnspecifiedTables
    // Checked first, since filtering copies the dictionary even when it keeps every table.
    self.tableRegions =
      tableRegions.values.contains(defaultTableRegion)
      ? tableRegions.filter { $0.value != defaultTableRegion }
      : tableRegions
  }

  /// The empty database region.
  public static let empty = Self()

  /// The region containing every column in the database.
  public static let fullDatabase = Self(includesUnspecifiedTables: true, tableRegions: [:])

  /// Creates the empty database region.
  public init() {
    self.init(includesUnspecifiedTables: false, tableRegions: [:])
  }

  /// Creates the union of a sequence of regions.
  public init<S: Sequence>(_ regions: S) where S.Element == Self {
    // SetAlgebra's default calls insert, which also computes whether each region added columns.
    self = regions.reduce(into: .empty) { $0.formUnion($1) }
  }

  /// Creates a region containing every column in a table.
  ///
  /// - Parameters:
  ///   - table: The table's name.
  ///   - schema: The table's schema. The default is ``SQLiteSchemaName/main``.
  public init(table: String, schema: SQLiteSchemaName = .main) {
    self.init(
      includesUnspecifiedTables: false,
      tableRegions: [TableIdentifier(schema: schema, name: table): .full]
    )
  }

  /// Creates a region containing one column in a table.
  ///
  /// - Parameters:
  ///   - column: The column's name.
  ///   - table: The table's name.
  ///   - schema: The table's schema. The default is ``SQLiteSchemaName/main``.
  public init(column: String, in table: String, schema: SQLiteSchemaName = .main) {
    self.init(columns: CollectionOfOne(column), in: table, schema: schema)
  }

  /// Creates a region containing particular columns in a table.
  ///
  /// An empty sequence creates ``empty``. Repeated column names are ignored.
  ///
  /// - Parameters:
  ///   - columns: The columns to include.
  ///   - table: The table's name.
  ///   - schema: The table's schema. The default is ``SQLiteSchemaName/main``.
  public init<Columns: Sequence>(
    columns: Columns,
    in table: String,
    schema: SQLiteSchemaName = .main
  ) where Columns.Element == String {
    let columns = Set(columns.map(\.asciiLowercased))
    self.init(
      includesUnspecifiedTables: false,
      tableRegions: [TableIdentifier(schema: schema, name: table): .columns(columns)]
    )
  }

  /// Whether the region contains no database columns.
  public var isEmpty: Bool {
    !includesUnspecifiedTables && tableRegions.isEmpty
  }

  /// Whether the region contains every column in the database.
  public var isFullDatabase: Bool {
    includesUnspecifiedTables && tableRegions.isEmpty
  }

  /// The region of a table not listed in `tableRegions`.
  private var unspecifiedTableRegion: TableRegion {
    includesUnspecifiedTables ? .full : .empty
  }

  /// Applies a set operation to every table either region lists, and to the tables neither does.
  private func combining(
    _ other: Self,
    with operation: (TableRegion, TableRegion) -> TableRegion
  ) -> Self {
    var tableRegions = self.tableRegions
    for (table, columns) in self.tableRegions {
      tableRegions[table] = operation(
        columns,
        other.tableRegions[table] ?? other.unspecifiedTableRegion
      )
    }
    for (table, columns) in other.tableRegions where self.tableRegions[table] == nil {
      tableRegions[table] = operation(unspecifiedTableRegion, columns)
    }
    // The initializer drops every table that ends up matching the combined default.
    return Self(
      includesUnspecifiedTables: operation(unspecifiedTableRegion, other.unspecifiedTableRegion)
        .includesUnspecifiedColumns,
      tableRegions: tableRegions
    )
  }

  /// Returns a region containing everything in either region.
  ///
  /// - Parameter other: The other region.
  public func union(_ other: Self) -> Self {
    var result = self
    result.formUnion(other)
    return result
  }

  /// Adds everything in `other` to this region.
  ///
  /// - Parameter other: The region to add.
  public mutating func formUnion(_ other: Self) {
    if other.isEmpty || isFullDatabase { return }
    if isEmpty || other.isFullDatabase {
      self = other
      return
    }
    if self == other { return }
    if includesUnspecifiedTables || other.includesUnspecifiedTables {
      self = combining(other, with: { $0.union($1) })
      return
    }

    // Recorded accesses name specific tables. Only those in the incoming region can change,
    // and merging nonempty table regions can never produce an empty entry to remove.
    for (table, columns) in other.tableRegions {
      tableRegions[table, default: .empty].formUnion(columns)
    }
  }

  /// Returns a region containing only what is present in both regions.
  ///
  /// - Parameter other: The other region.
  public func intersection(_ other: Self) -> Self {
    if self == other || other.isFullDatabase { return self }
    if isFullDatabase { return other }
    if isEmpty || other.isEmpty { return .empty }
    return combining(other, with: { $0.intersection($1) })
  }

  /// Keeps only what is also present in `other`.
  ///
  /// - Parameter other: The region to intersect with this one.
  public mutating func formIntersection(_ other: Self) {
    self = intersection(other)
  }

  /// Returns a region containing everything present in exactly one of the two regions.
  ///
  /// - Parameter other: The other region.
  public func symmetricDifference(_ other: Self) -> Self {
    if self == other { return .empty }
    if isEmpty { return other }
    if other.isEmpty { return self }
    return combining(other, with: { $0.symmetricDifference($1) })
  }

  /// Replaces this region with the elements present in exactly one of the two regions.
  ///
  /// - Parameter other: The other region.
  public mutating func formSymmetricDifference(_ other: Self) {
    self = symmetricDifference(other)
  }

  /// Returns a region after removing everything in `other`.
  ///
  /// The result can contain exclusions, such as every column in a table except a particular
  /// column, or every table in the database except a particular table.
  ///
  /// - Parameter other: The region to remove.
  public func subtracting(_ other: Self) -> Self {
    if self == other || isEmpty || other.isFullDatabase { return .empty }
    if other.isEmpty { return self }
    return combining(other, with: { $0.subtracting($1) })
  }

  /// Removes everything in `other` from this region.
  ///
  /// - Parameter other: The region to remove.
  public mutating func subtract(_ other: Self) {
    self = subtracting(other)
  }

  /// Returns whether this region contains all of `other`.
  ///
  /// Every region contains ``empty``, and only ``fullDatabase`` contains the full database.
  ///
  /// - Parameter other: The region whose containment is tested.
  public func contains(_ other: Self) -> Bool {
    other.isSubset(of: self)
  }

  /// Returns whether every column in this region belongs to the other region.
  public func isSubset(of other: Self) -> Bool {
    if isEmpty || other.isFullDatabase { return true }
    if other.isEmpty || isFullDatabase { return false }
    if includesUnspecifiedTables {
      guard other.includesUnspecifiedTables else { return false }
      // Only tables the other region restricts can have a column it lacks.
      return other.tableRegions.allSatisfy { table, columns in
        (tableRegions[table] ?? .full).isSubset(of: columns)
      }
    }
    return tableRegions.allSatisfy { table, columns in
      columns.isSubset(of: other.tableRegions[table] ?? other.unspecifiedTableRegion)
    }
  }

  /// Returns whether the two regions contain any of the same columns.
  ///
  /// - Parameter other: The region to compare with this one.
  public func overlaps(_ other: Self) -> Bool {
    !isDisjoint(with: other)
  }

  /// Returns whether the regions have no columns in common.
  public func isDisjoint(with other: Self) -> Bool {
    if isEmpty || other.isEmpty { return true }
    if isFullDatabase || other.isFullDatabase { return false }
    // Two regions that include unspecified tables share every table neither lists.
    if includesUnspecifiedTables && other.includesUnspecifiedTables { return false }

    // Only tables in the finite region can overlap. When both are finite, scan the smaller one.
    if includesUnspecifiedTables
      || (!other.includesUnspecifiedTables && tableRegions.count > other.tableRegions.count)
    {
      return other.isDisjoint(with: self)
    }
    for (table, columns) in tableRegions {
      let otherColumns = other.tableRegions[table] ?? other.unspecifiedTableRegion
      if !columns.isDisjoint(with: otherColumns) { return false }
    }
    return true
  }

  /// Inserts a region into this region.
  ///
  /// - Parameter newMember: The region to insert.
  /// - Returns: Whether any new columns were inserted, and `newMember` after insertion.
  @discardableResult
  public mutating func insert(_ newMember: Self) -> (inserted: Bool, memberAfterInsert: Self) {
    guard !contains(newMember) else { return (false, newMember) }
    formUnion(newMember)
    return (true, newMember)
  }

  /// Removes a region from this region.
  ///
  /// - Parameter member: The region to remove.
  /// - Returns: The portion of `member` that was present, or `nil` if it was disjoint.
  @discardableResult
  public mutating func remove(_ member: Self) -> Self? {
    let removed = intersection(member)
    guard !removed.isEmpty else { return nil }
    subtract(member)
    return removed
  }

  /// Inserts a region and returns the portion that was previously present.
  ///
  /// - Parameter newMember: The region to insert.
  /// - Returns: The portion previously present, or `nil` if the regions were disjoint.
  @discardableResult
  public mutating func update(with newMember: Self) -> Self? {
    let previous = intersection(newMember)
    formUnion(newMember)
    return previous.isEmpty ? nil : previous
  }
}

// MARK: - Structured Queries

#if StructuredQueries
  extension OrbitDatabaseRegion {
    /// Creates a region containing every column in a typed table.
    ///
    /// The region uses the table's declared `tableName` and `schemaName`. Its default query scope is
    /// not evaluated.
    ///
    /// - Parameter table: The table type.
    public init<TableType: Table>(_ table: TableType.Type) {
      self.init(
        table: TableType.tableName,
        schema: TableType.sqliteSchemaName
      )
    }

    /// Creates a region containing a typed table column.
    ///
    /// - Parameter column: The column to include.
    public init<Column: TableColumnExpression>(_ column: Column) {
      self.init(
        column: column.name,
        in: Column.Root.tableName,
        schema: Column.Root.sqliteSchemaName
      )
    }
  }

  extension Table {
    /// The region containing declared columns in this table.
    ///
    /// ```swift
    /// let visible = Reminder.databaseRegion { ($0.title, $0.isCompleted) }
    /// ```
    ///
    /// A column group contributes all of its columns. Repeated columns are ignored.
    ///
    /// - Parameter columns: Selects one or more columns from this table's definition.
    public static func databaseRegion<each Column: _TableColumnExpression>(
      _ columns: (TableColumns) -> (repeat each Column)
    ) -> OrbitDatabaseRegion {
      var names: [String] = []
      for column in repeat each columns(Self.columns) {
        names.append(contentsOf: column._names)
      }
      return OrbitDatabaseRegion(
        columns: names,
        in: tableName,
        schema: sqliteSchemaName
      )
    }

    /// The schema this table declares, or ``SQLiteSchemaName/main`` when it declares none.
    static var sqliteSchemaName: SQLiteSchemaName {
      schemaName.map(SQLiteSchemaName.init(rawValue:)) ?? .main
    }
  }
#endif
