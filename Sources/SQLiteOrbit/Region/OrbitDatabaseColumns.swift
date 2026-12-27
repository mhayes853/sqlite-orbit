/// A set of column names in a table, which can also be every column except particular ones.
///
/// Build a selection once and use it for the regions of any number of tables:
///
/// ```swift
/// let metadata: OrbitDatabaseColumns = ["createdAt", "updatedAt"]
/// let content = OrbitDatabaseColumns.all.subtracting(metadata)
///
/// let observed = OrbitDatabaseRegion(columns: content, in: "reminders")
///   .union(OrbitDatabaseRegion(columns: content, in: "tags"))
/// ```
///
/// The names are standalone values that are never checked against a schema. A selection made by
/// subtracting from ``all`` therefore includes columns a later migration adds, while one that lists
/// names holds only those names. For the same reason, listing every column a table has does not
/// make a selection equal to ``all``.
///
/// Names compare ASCII case-insensitively, as SQLite compares them.
public struct OrbitDatabaseColumns: Hashable, Sendable, SetAlgebra {
  /// Whether a column not listed in `exceptions` belongs to the set.
  private(set) var includesUnspecifiedColumns: Bool
  /// Lowercased columns whose membership is the inverse of `includesUnspecifiedColumns`.
  private(set) var exceptions: Set<String>

  /// Every column, including ones added to a table later.
  public static let all = Self(includesUnspecifiedColumns: true, exceptions: [])

  static let empty = Self()

  /// Creates a set of columns from exceptions that are already lowercased.
  init(includesUnspecifiedColumns: Bool, exceptions: Set<String>) {
    self.includesUnspecifiedColumns = includesUnspecifiedColumns
    self.exceptions = exceptions
  }

  /// Creates a set of no columns.
  public init() {
    self.init(includesUnspecifiedColumns: false, exceptions: [])
  }

  /// Creates a set of particular columns. Repeated names are ignored.
  ///
  /// - Parameter columns: The names of the columns.
  public init<S: Sequence>(_ columns: S) where S.Element == String {
    self.init(
      includesUnspecifiedColumns: false,
      exceptions: Set(columns.lazy.map(\.asciiLowercased))
    )
  }

  /// Returns whether a column belongs to the set.
  ///
  /// - Parameter column: The column's name.
  public func contains(_ column: String) -> Bool {
    includesUnspecifiedColumns != exceptions.contains(column.asciiLowercased)
  }

  /// Adds a column.
  ///
  /// - Parameter column: The column's name.
  /// - Returns: Whether the column was added, and its name: as given when it was added, or
  ///   lowercased when the set already held it.
  @discardableResult
  public mutating func insert(_ column: String) -> (inserted: Bool, memberAfterInsert: String) {
    let name = column.asciiLowercased
    let inserted =
      includesUnspecifiedColumns
      ? exceptions.remove(name) != nil
      : exceptions.insert(name).inserted
    return (inserted, inserted ? column : name)
  }

  /// Adds a column, and returns its lowercased name if the set already held it.
  ///
  /// - Parameter column: The column's name.
  @discardableResult
  public mutating func update(with column: String) -> String? {
    let (inserted, name) = insert(column)
    return inserted ? nil : name
  }

  /// Removes a column, and returns its lowercased name if the set held it.
  ///
  /// - Parameter column: The column's name.
  @discardableResult
  public mutating func remove(_ column: String) -> String? {
    let name = column.asciiLowercased
    let removed =
      includesUnspecifiedColumns
      ? exceptions.insert(name).inserted
      : exceptions.remove(name) != nil
    return removed ? name : nil
  }

  /// Returns the columns in either set.
  public func union(_ other: Self) -> Self {
    var result = self
    result.formUnion(other)
    return result
  }

  /// Adds the columns in another set.
  public mutating func formUnion(_ other: Self) {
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

  // Every column this lacks. The exceptions are the same ones, with their meaning inverted.
  private var complement: Self {
    Self(includesUnspecifiedColumns: !includesUnspecifiedColumns, exceptions: exceptions)
  }

  /// Returns the columns in both sets.
  public func intersection(_ other: Self) -> Self {
    complement.union(other.complement).complement
  }

  /// Keeps only the columns also in another set.
  public mutating func formIntersection(_ other: Self) {
    self = intersection(other)
  }

  /// Returns the columns in this set that are not in another.
  ///
  /// Subtracting from ``all`` leaves every column except the ones subtracted.
  public func subtracting(_ other: Self) -> Self {
    complement.union(other).complement
  }

  /// Removes the columns in another set.
  public mutating func subtract(_ other: Self) {
    self = subtracting(other)
  }

  /// Returns the columns in exactly one of the two sets.
  public func symmetricDifference(_ other: Self) -> Self {
    var result = self
    result.formSymmetricDifference(other)
    return result
  }

  /// Replaces this set with the columns in exactly one of the two sets.
  public mutating func formSymmetricDifference(_ other: Self) {
    // A column both list is treated alike by both defaults, so it follows the combined one.
    includesUnspecifiedColumns = includesUnspecifiedColumns != other.includesUnspecifiedColumns
    exceptions.formSymmetricDifference(other.exceptions)
  }

  /// Returns whether every column in this set is also in another.
  public func isSubset(of other: Self) -> Bool {
    switch (includesUnspecifiedColumns, other.includesUnspecifiedColumns) {
    case (false, false): exceptions.isSubset(of: other.exceptions)
    case (false, true): exceptions.isDisjoint(with: other.exceptions)
    case (true, false): false
    case (true, true): other.exceptions.isSubset(of: exceptions)
    }
  }

  /// Returns whether the two sets have no columns in common.
  public func isDisjoint(with other: Self) -> Bool {
    switch (includesUnspecifiedColumns, other.includesUnspecifiedColumns) {
    case (false, false): exceptions.isDisjoint(with: other.exceptions)
    case (false, true): exceptions.isSubset(of: other.exceptions)
    case (true, false): other.exceptions.isSubset(of: exceptions)
    case (true, true): false  // Both include every column outside their finite exclusions.
    }
  }
}
