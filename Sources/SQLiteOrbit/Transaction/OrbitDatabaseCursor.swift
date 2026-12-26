#if StructuredQueries
  public import StructuredQueriesSQLite
#endif

/// A cursor over raw rows returned by a database statement.
///
/// Cursors are tied to the transaction that created them. They must be consumed before the
/// transaction access operation returns, and the current row must not be retained after advancing
/// the cursor.
///
/// ```swift
/// try await database.read { transaction in
///   var cursor = try transaction.rowCursor("SELECT title FROM reminders")
///   try cursor.forEach { row in
///     print(row[0].textValue ?? "")
///   }
/// }
/// ```
public protocol OrbitDatabaseRowCursor: ~Copyable, ~Escapable {
  /// The row this cursor lends.
  associatedtype Row: ~Copyable, ~Escapable, OrbitDatabaseRow

  /// Advances the cursor and lends the next row, or returns `nil` when exhausted.
  ///
  /// - Returns: The next row, valid only until the cursor advances again.
  /// - Throws: A ``SQLiteError`` when the statement fails while producing the row.
  @_lifetime(&self)
  mutating func next() throws -> Row?

  /// Calls `body` for every remaining row in the cursor.
  ///
  /// - Parameter body: Receives each row in turn.
  /// - Throws: Whatever `body` throws, or a ``SQLiteError`` when the statement fails.
  @_lifetime(self: copy self)
  mutating func forEach(_ body: (inout Row) throws -> Void) throws
}

extension OrbitDatabaseRowCursor where Self: ~Copyable & ~Escapable {
  /// Calls `body` for every remaining row in the cursor.
  ///
  /// - Parameter body: Receives each row in turn.
  /// - Throws: Whatever `body` throws, or a ``SQLiteError`` when the statement fails.
  @inlinable
  @_lifetime(self: copy self)
  public mutating func forEach(_ body: (inout Row) throws -> Void) throws {
    while var row = try next() {
      try body(&row)
    }
  }

  // Steps to the end, discarding every row, as a statement run only for its effect is.
  // Inlined, so that a run made for every inserted row does not move its cursor to get here.
  @inlinable
  @inline(__always)
  consuming func runToCompletion() throws {
    while try next() != nil {}
  }
}

// Swift 6.3 deinitializes the uninitialized result of a throwing call when the caller binds a
// nonescapable value returned indirectly, as a generic one is, to a local, so a cursor whose
// statement failed to prepare would be torn down as garbage. Handing the result straight to this
// function as an argument never binds it, and the function binds the cursor only once it exists.
@inlinable
func withOrbitCursor<Cursor: OrbitDatabaseRowCursor & ~Copyable & ~Escapable, Result>(
  _ cursor: consuming Cursor,
  _ body: (inout Cursor) throws -> Result
) rethrows -> Result {
  var cursor = cursor
  return try body(&cursor)
}

/// A cursor over decoded values returned by a database statement.
///
/// Rows are decoded and produced one at a time, so a query whose results do not fit in memory can
/// still be walked. The lazy adapters below — ``map(_:)``, ``filter(_:)``, ``prefix(_:)`` and the
/// rest — compose without materializing anything, and the terminal operations such as
/// ``collect()`` and ``count()`` consume the cursor.
///
/// ```swift
/// try await database.read { transaction in
///   var cursor = try Reminder.all.fetchCursor(transaction)
///     .filter { !$0.isCompleted }
///     .map(\.title)
///   return try cursor.collect()
/// }
/// ```
public protocol OrbitDatabaseCursor<Element>: ~Copyable, ~Escapable {
  /// The value this cursor produces for each row.
  associatedtype Element

  /// Advances the cursor and returns the next value, or `nil` when exhausted.
  ///
  /// - Returns: The next value, or `nil` once every row has been produced.
  /// - Throws: A ``SQLiteError`` when the statement fails, or a decoding error for a row that
  ///   cannot produce ``Element``.
  mutating func next() throws -> Element?

  /// Advances past the next value without producing it.
  ///
  /// ``count()`` is built on this. The default calls ``next()`` and discards the value. Implement
  /// it when a value can be passed over for less than it costs to produce, as a cursor over rows
  /// can by stepping the statement without decoding the row.
  ///
  /// - Returns: `false` once every row has been produced, exactly when ``next()`` would return
  ///   `nil`.
  /// - Throws: A ``SQLiteError`` when the statement fails. An error only producing the value would
  ///   throw, such as one from decoding it, need not be.
  mutating func skip() throws -> Bool

  /// Calls `body` for every remaining value in the cursor.
  ///
  /// - Parameter body: Receives each value in turn.
  /// - Throws: Whatever `body` throws, or whatever ``next()`` throws.
  @_lifetime(self: copy self)
  mutating func forEach(_ body: (inout Element) throws -> Void) throws
}

extension OrbitDatabaseCursor where Self: ~Copyable & ~Escapable {
  /// Advances past the next value by producing and discarding it.
  ///
  /// - Returns: `false` once every row has been produced.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public mutating func skip() throws -> Bool {
    try next() != nil
  }

  /// Calls `body` for every remaining value in the cursor.
  ///
  /// - Parameter body: Receives each value in turn.
  /// - Throws: Whatever `body` throws, or whatever ``next()`` throws.
  @inlinable
  @_lifetime(self: copy self)
  public mutating func forEach(_ body: (inout Element) throws -> Void) throws {
    while var value = try next() {
      try body(&value)
    }
  }
}

/// A cursor that lazily transforms each value from a base cursor.
///
/// Created by ``OrbitDatabaseCursor/map(_:)``.
///
/// ```swift
/// var titles = try Reminder.all.fetchCursor(transaction).map(\.title)
/// ```
public struct OrbitDatabaseMapCursor<Base: OrbitDatabaseCursor, Output>:
  OrbitDatabaseCursor, ~Copyable, ~Escapable
where Base: ~Copyable & ~Escapable {
  /// The value this cursor produces for each row.
  public typealias Element = Output

  @usableFromInline
  internal var base: Base
  @usableFromInline
  internal let transform: (Base.Element) throws -> Output

  @_lifetime(copy base)
  @usableFromInline
  internal init(
    base: consuming Base,
    transform: @escaping (Base.Element) throws -> Output
  ) {
    self.base = base
    self.transform = transform
  }

  /// Advances the cursor and returns the next value, or `nil` when exhausted.
  @inlinable
  public mutating func next() throws -> Output? {
    guard let value = try base.next() else { return nil }
    return try transform(value)
  }

  /// Advances past the next value without transforming it.
  @inlinable
  public mutating func skip() throws -> Bool {
    try base.skip()
  }
}

/// A cursor that lazily filters values from a base cursor.
///
/// Created by ``OrbitDatabaseCursor/filter(_:)``.
///
/// ```swift
/// var pending = try Reminder.all.fetchCursor(transaction).filter { !$0.isCompleted }
/// ```
public struct OrbitDatabaseFilterCursor<Base: OrbitDatabaseCursor>:
  OrbitDatabaseCursor, ~Copyable, ~Escapable
where Base: ~Copyable & ~Escapable {
  /// The value this cursor produces for each row.
  public typealias Element = Base.Element

  @usableFromInline
  internal var base: Base
  @usableFromInline
  internal let predicate: (Base.Element) throws -> Bool

  @_lifetime(copy base)
  @usableFromInline
  internal init(
    base: consuming Base,
    predicate: @escaping (Base.Element) throws -> Bool
  ) {
    self.base = base
    self.predicate = predicate
  }

  /// Advances the cursor and returns the next value, or `nil` when exhausted.
  @inlinable
  public mutating func next() throws -> Base.Element? {
    while let value = try base.next() {
      if try predicate(value) {
        return value
      }
    }
    return nil
  }
}

/// A cursor that lazily transforms and drops `nil` values from a base cursor.
///
/// Created by ``OrbitDatabaseCursor/compactMap(_:)``.
///
/// ```swift
/// var ids = try Reminder.all.fetchCursor(transaction).compactMap { Int($0.title) }
/// ```
public struct OrbitDatabaseCompactMapCursor<Base: OrbitDatabaseCursor, Output>:
  OrbitDatabaseCursor, ~Copyable, ~Escapable
where Base: ~Copyable & ~Escapable {
  /// The value this cursor produces for each row.
  public typealias Element = Output

  @usableFromInline
  internal var base: Base
  @usableFromInline
  internal let transform: (Base.Element) throws -> Output?

  @_lifetime(copy base)
  @usableFromInline
  internal init(
    base: consuming Base,
    transform: @escaping (Base.Element) throws -> Output?
  ) {
    self.base = base
    self.transform = transform
  }

  /// Advances the cursor and returns the next value, or `nil` when exhausted.
  @inlinable
  public mutating func next() throws -> Output? {
    while let value = try base.next() {
      if let output = try transform(value) {
        return output
      }
    }
    return nil
  }
}

/// A cursor that lazily skips a fixed number of values from a base cursor.
///
/// Created by ``OrbitDatabaseCursor/dropFirst(_:)``.
///
/// ```swift
/// var afterTheFirstTen = try Reminder.all.fetchCursor(transaction).dropFirst(10)
/// ```
public struct OrbitDatabaseDropFirstCursor<Base: OrbitDatabaseCursor>:
  OrbitDatabaseCursor, ~Copyable, ~Escapable
where Base: ~Copyable & ~Escapable {
  /// The value this cursor produces for each row.
  public typealias Element = Base.Element

  @usableFromInline
  internal var base: Base
  @usableFromInline
  internal var remaining: Int

  @_lifetime(copy base)
  @usableFromInline
  internal init(base: consuming Base, count: Int) {
    self.base = base
    precondition(count >= 0, "Cannot drop a negative number of elements from a cursor")
    self.remaining = count
  }

  /// Advances the cursor and returns the next value, or `nil` when exhausted.
  @inlinable
  public mutating func next() throws -> Base.Element? {
    while remaining > 0 {
      guard try base.next() != nil else {
        remaining = 0
        return nil
      }
      remaining -= 1
    }
    return try base.next()
  }
}

/// A cursor that lazily skips values while a predicate succeeds.
///
/// Created by ``OrbitDatabaseCursor/drop(while:)``.
///
/// ```swift
/// var fromTheFirstPending = try Reminder.all.fetchCursor(transaction)
///   .drop(while: \.isCompleted)
/// ```
public struct OrbitDatabaseDropWhileCursor<Base: OrbitDatabaseCursor>:
  OrbitDatabaseCursor, ~Copyable, ~Escapable
where Base: ~Copyable & ~Escapable {
  /// The value this cursor produces for each row.
  public typealias Element = Base.Element

  @usableFromInline
  internal var base: Base
  @usableFromInline
  internal var isDropping = true
  @usableFromInline
  internal let predicate: (Base.Element) throws -> Bool

  @_lifetime(copy base)
  @usableFromInline
  internal init(
    base: consuming Base,
    predicate: @escaping (Base.Element) throws -> Bool
  ) {
    self.base = base
    self.predicate = predicate
  }

  /// Advances the cursor and returns the next value, or `nil` when exhausted.
  @inlinable
  public mutating func next() throws -> Base.Element? {
    while isDropping {
      guard let value = try base.next() else {
        isDropping = false
        return nil
      }
      if try predicate(value) {
        continue
      }
      isDropping = false
      return value
    }
    return try base.next()
  }
}

/// A cursor that lazily limits iteration to a fixed number of values.
///
/// Created by ``OrbitDatabaseCursor/prefix(_:)``.
///
/// ```swift
/// var firstTen = try Reminder.all.fetchCursor(transaction).prefix(10)
/// ```
public struct OrbitDatabasePrefixCursor<Base: OrbitDatabaseCursor>:
  OrbitDatabaseCursor, ~Copyable, ~Escapable
where Base: ~Copyable & ~Escapable {
  /// The value this cursor produces for each row.
  public typealias Element = Base.Element

  @usableFromInline
  internal var base: Base
  @usableFromInline
  internal var remaining: Int

  @_lifetime(copy base)
  @usableFromInline
  internal init(base: consuming Base, count: Int) {
    self.base = base
    precondition(count >= 0, "Cannot take a prefix of negative length from a cursor")
    self.remaining = count
  }

  /// Advances the cursor and returns the next value, or `nil` when exhausted.
  @inlinable
  public mutating func next() throws -> Base.Element? {
    guard remaining > 0 else { return nil }
    guard let value = try base.next() else {
      remaining = 0
      return nil
    }
    remaining -= 1
    return value
  }

  /// Advances past the next value without producing it, or returns `false` when exhausted.
  @inlinable
  public mutating func skip() throws -> Bool {
    guard remaining > 0 else { return false }
    guard try base.skip() else {
      remaining = 0
      return false
    }
    remaining -= 1
    return true
  }
}

/// A cursor that lazily limits iteration while a predicate succeeds.
///
/// Created by ``OrbitDatabaseCursor/prefix(while:)``.
///
/// ```swift
/// var leadingCompleted = try Reminder.all.fetchCursor(transaction)
///   .prefix(while: \.isCompleted)
/// ```
public struct OrbitDatabasePrefixWhileCursor<Base: OrbitDatabaseCursor>:
  OrbitDatabaseCursor, ~Copyable, ~Escapable
where Base: ~Copyable & ~Escapable {
  /// The value this cursor produces for each row.
  public typealias Element = Base.Element

  @usableFromInline
  internal var base: Base
  @usableFromInline
  internal var isFinished = false
  @usableFromInline
  internal let predicate: (Base.Element) throws -> Bool

  @_lifetime(copy base)
  @usableFromInline
  internal init(
    base: consuming Base,
    predicate: @escaping (Base.Element) throws -> Bool
  ) {
    self.base = base
    self.predicate = predicate
  }

  /// Advances the cursor and returns the next value, or `nil` when exhausted.
  @inlinable
  public mutating func next() throws -> Base.Element? {
    guard !isFinished, let value = try base.next() else {
      isFinished = true
      return nil
    }
    guard try predicate(value) else {
      isFinished = true
      return nil
    }
    return value
  }
}

/// A cursor that pairs each value with its zero-based offset.
///
/// Created by ``OrbitDatabaseCursor/enumerated()``.
///
/// ```swift
/// var numbered = try Reminder.all.fetchCursor(transaction).enumerated()
/// while let (offset, reminder) = try numbered.next() {
///   print(offset, reminder.title)
/// }
/// ```
public struct OrbitDatabaseEnumeratedCursor<Base: OrbitDatabaseCursor>:
  OrbitDatabaseCursor, ~Copyable, ~Escapable
where Base: ~Copyable & ~Escapable {
  /// The value this cursor produces for each row.
  public typealias Element = (offset: Int, element: Base.Element)

  @usableFromInline
  internal var base: Base
  @usableFromInline
  internal var offset = 0

  @_lifetime(copy base)
  @usableFromInline
  internal init(base: consuming Base) {
    self.base = base
  }

  /// Advances the cursor and returns the next value, or `nil` when exhausted.
  @inlinable
  public mutating func next() throws -> (offset: Int, element: Base.Element)? {
    guard let value = try base.next() else { return nil }
    defer { offset += 1 }
    return (offset: offset, element: value)
  }
}

extension OrbitDatabaseCursor where Self: ~Copyable & ~Escapable {
  /// Lazily transforms each value in this cursor.
  ///
  /// Nothing is read from the database until the returned cursor is advanced.
  ///
  /// ```swift
  /// var titles = try Reminder.all.fetchCursor(transaction).map(\.title)
  /// let uppercased = try titles.map { $0.uppercased() }.collect()
  /// ```
  ///
  /// - Parameter transform: Produces the value the returned cursor yields for each value of this
  ///   one.
  /// - Returns: A cursor over the transformed values.
  @_lifetime(copy self)
  @inlinable
  public consuming func map<Output>(
    _ transform: @escaping (Element) throws -> Output
  ) -> OrbitDatabaseMapCursor<Self, Output> {
    OrbitDatabaseMapCursor(base: consume self, transform: transform)
  }

  /// Lazily filters values in this cursor.
  ///
  /// ```swift
  /// var pending = try Reminder.all.fetchCursor(transaction).filter { !$0.isCompleted }
  /// ```
  ///
  /// - Parameter predicate: Answers whether a value is kept.
  /// - Returns: A cursor over the values `predicate` accepted.
  @_lifetime(copy self)
  @inlinable
  public consuming func filter(
    _ predicate: @escaping (Element) throws -> Bool
  ) -> OrbitDatabaseFilterCursor<Self> {
    OrbitDatabaseFilterCursor(base: consume self, predicate: predicate)
  }

  /// Lazily transforms values in this cursor and drops `nil` results.
  ///
  /// ```swift
  /// var dueDates = try Reminder.all.fetchCursor(transaction).compactMap(\.dueDate)
  /// ```
  ///
  /// - Parameter transform: Produces a value to yield, or `nil` to skip this one.
  /// - Returns: A cursor over the non-`nil` transformed values.
  @_lifetime(copy self)
  @inlinable
  public consuming func compactMap<Output>(
    _ transform: @escaping (Element) throws -> Output?
  ) -> OrbitDatabaseCompactMapCursor<Self, Output> {
    OrbitDatabaseCompactMapCursor(base: consume self, transform: transform)
  }

  /// Lazily drops the first `count` values from this cursor.
  ///
  /// - Parameter count: How many values to skip. Must not be negative.
  /// - Returns: A cursor over the values after the first `count`.
  @_lifetime(copy self)
  @inlinable
  public consuming func dropFirst(_ count: Int) -> OrbitDatabaseDropFirstCursor<Self> {
    OrbitDatabaseDropFirstCursor(base: consume self, count: count)
  }

  /// Lazily drops values while the predicate succeeds.
  ///
  /// Once a value fails `predicate`, that value and every value after it are yielded, whether or
  /// not they would have passed.
  ///
  /// ```swift
  /// var fromTheFirstPending = try Reminder.all.fetchCursor(transaction)
  ///   .drop(while: \.isCompleted)
  /// ```
  ///
  /// - Parameter predicate: Answers whether a leading value is still being dropped.
  /// - Returns: A cursor beginning at the first value `predicate` rejected.
  @_lifetime(copy self)
  @inlinable
  public consuming func drop(
    while predicate: @escaping (Element) throws -> Bool
  ) -> OrbitDatabaseDropWhileCursor<Self> {
    OrbitDatabaseDropWhileCursor(base: consume self, predicate: predicate)
  }

  /// Lazily limits this cursor to at most `maxLength` values.
  ///
  /// - Parameter maxLength: The greatest number of values to yield. Must not be negative.
  /// - Returns: A cursor over at most `maxLength` values.
  @_lifetime(copy self)
  @inlinable
  public consuming func prefix(_ maxLength: Int) -> OrbitDatabasePrefixCursor<Self> {
    OrbitDatabasePrefixCursor(base: consume self, count: maxLength)
  }

  /// Lazily limits this cursor while the predicate succeeds.
  ///
  /// The cursor ends at the first value `predicate` rejects, which is not yielded.
  ///
  /// - Parameter predicate: Answers whether iteration continues.
  /// - Returns: A cursor over the leading values `predicate` accepted.
  @_lifetime(copy self)
  @inlinable
  public consuming func prefix(
    while predicate: @escaping (Element) throws -> Bool
  ) -> OrbitDatabasePrefixWhileCursor<Self> {
    OrbitDatabasePrefixWhileCursor(base: consume self, predicate: predicate)
  }

  /// Lazily pairs each value with its zero-based offset.
  ///
  /// ```swift
  /// var numbered = try Reminder.all.fetchCursor(transaction).enumerated()
  /// while let (offset, reminder) = try numbered.next() {
  ///   print(offset, reminder.title)
  /// }
  /// ```
  ///
  /// - Returns: A cursor over `(offset:element:)` pairs.
  @_lifetime(copy self)
  @inlinable
  public consuming func enumerated() -> OrbitDatabaseEnumeratedCursor<Self> {
    OrbitDatabaseEnumeratedCursor(base: consume self)
  }

  /// Eagerly collects the remaining values into an array.
  ///
  /// ```swift
  /// let titles = try await database.read { transaction in
  ///   var cursor = try Reminder.select(\.title).fetchCursor(transaction)
  ///   return try cursor.collect()
  /// }
  /// ```
  ///
  /// - Returns: Every remaining value, in the order the statement produced it.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func collect() throws -> [Element] {
    try collect(as: [Element].self)
  }

  /// Eagerly collects the remaining values into a range-replaceable collection.
  ///
  /// ```swift
  /// let titles = try cursor.collect(as: ContiguousArray<String>.self)
  /// ```
  ///
  /// - Parameter type: The collection to build.
  /// - Returns: Every remaining value, in the order the statement produced it.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func collect<C: RangeReplaceableCollection>(
    as type: C.Type
  ) throws -> C where C.Element == Element {
    try reduce(into: C()) { $0.append($1) }
  }

  /// Eagerly collects the remaining values into a set-algebra collection.
  ///
  /// ```swift
  /// let distinctTitles = try cursor.collect(as: Set<String>.self)
  /// ```
  ///
  /// - Parameter type: The collection to build.
  /// - Returns: Every remaining value, with duplicates merged by the collection.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func collect<C: SetAlgebra>(
    as type: C.Type
  ) throws -> C where C.Element == Element {
    try reduce(into: C()) { $0.insert($1) }
  }

  /// Returns whether the cursor has no remaining values.
  ///
  /// - Returns: `true` when the statement produced no further row.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func isEmpty() throws -> Bool {
    try next() == nil
  }

  /// Returns the first remaining value, or `nil` if the cursor is empty.
  ///
  /// Only one row is read, so this is the cheap way to ask for a single result.
  ///
  /// - Returns: The next value, or `nil`.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func first() throws -> Element? {
    try next()
  }

  /// Returns the first remaining value matching a predicate, or `nil` if no value matches.
  ///
  /// Iteration stops at the first match, so the rest of the statement is never stepped.
  ///
  /// - Parameter predicate: Answers whether a value is the one being looked for.
  /// - Returns: The first matching value, or `nil`.
  /// - Throws: Whatever `predicate` or ``next()`` throws.
  @inlinable
  public consuming func first(
    where predicate: (Element) throws -> Bool
  ) throws -> Element? {
    while let value = try next() {
      if try predicate(value) {
        return value
      }
    }
    return nil
  }

  /// Returns whether any remaining value matches a predicate.
  ///
  /// - Parameter predicate: Answers whether a value counts as a match.
  /// - Returns: `true` as soon as a value matches.
  /// - Throws: Whatever `predicate` or ``next()`` throws.
  @inlinable
  public consuming func contains(
    where predicate: (Element) throws -> Bool
  ) throws -> Bool {
    try first(where: predicate) != nil
  }

  /// Returns whether every remaining value matches a predicate.
  ///
  /// - Parameter predicate: Answers whether a value is acceptable.
  /// - Returns: `false` as soon as a value fails, and `true` for an empty cursor.
  /// - Throws: Whatever `predicate` or ``next()`` throws.
  @inlinable
  public consuming func allSatisfy(
    _ predicate: (Element) throws -> Bool
  ) throws -> Bool {
    try !contains { try !predicate($0) }
  }

  /// Returns the number of remaining values.
  ///
  /// Every row is stepped, but none is decoded unless a ``filter(_:)`` or another adapter that has
  /// to look at each value needs it. A row that would not decode is counted like any other, and
  /// the closure given to ``map(_:)`` is not called.
  ///
  /// `SELECT count(*)` is the cheaper question to ask the database when only the count is wanted;
  /// see `SelectStatement.fetchCount(_:)`.
  ///
  /// - Returns: How many values remained.
  /// - Throws: Whatever ``skip()`` throws.
  @inlinable
  public consuming func count() throws -> Int {
    var count = 0
    while try skip() { count += 1 }
    return count
  }

  /// Returns the number of remaining values matching a predicate.
  ///
  /// - Parameter predicate: Answers whether a value is counted.
  /// - Returns: How many remaining values matched.
  /// - Throws: Whatever `predicate` or ``next()`` throws.
  @inlinable
  public consuming func count(
    where predicate: (Element) throws -> Bool
  ) throws -> Int {
    try reduce(into: 0) { if try predicate($1) { $0 += 1 } }
  }

  /// Reduces the remaining values into a single result.
  ///
  /// ```swift
  /// let totalTitleLength = try cursor.reduce(0) { $0 + $1.title.count }
  /// ```
  ///
  /// - Parameters:
  ///   - initialResult: The value the reduction starts from.
  ///   - nextPartialResult: Combines the running result with the next value.
  /// - Returns: The final result.
  /// - Throws: Whatever `nextPartialResult` or ``next()`` throws.
  @inlinable
  public consuming func reduce<Result>(
    _ initialResult: Result,
    _ nextPartialResult: (Result, Element) throws -> Result
  ) throws -> Result {
    try reduce(into: initialResult) { $0 = try nextPartialResult($0, $1) }
  }

  /// Reduces the remaining values into a mutable result.
  ///
  /// ```swift
  /// let byID = try cursor.reduce(into: [Int: Reminder]()) { $0[$1.id] = $1 }
  /// ```
  ///
  /// - Parameters:
  ///   - initialResult: The value the reduction starts from.
  ///   - updateAccumulatingResult: Folds the next value into the running result.
  /// - Returns: The final result.
  /// - Throws: Whatever `updateAccumulatingResult` or ``next()`` throws.
  @inlinable
  public consuming func reduce<Result>(
    into initialResult: Result,
    _ updateAccumulatingResult: (inout Result, Element) throws -> Void
  ) throws -> Result {
    var result = initialResult
    try forEach { value in
      try updateAccumulatingResult(&result, value)
    }
    return result
  }

  /// Returns the minimum remaining value, or `nil` if the cursor is empty.
  ///
  /// - Returns: The smallest remaining value, or `nil`.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func min() throws -> Element? where Element: Comparable {
    try min(by: <)
  }

  /// Returns the maximum remaining value, or `nil` if the cursor is empty.
  ///
  /// - Returns: The largest remaining value, or `nil`.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func max() throws -> Element? where Element: Comparable {
    try max(by: <)
  }

  /// Returns the minimum remaining value according to a comparison predicate.
  ///
  /// - Parameter areInIncreasingOrder: Answers whether its first argument sorts before its second.
  /// - Returns: The smallest remaining value, or `nil` when the cursor is empty.
  /// - Throws: Whatever `areInIncreasingOrder` or ``next()`` throws.
  @inlinable
  public consuming func min(
    by areInIncreasingOrder: (Element, Element) throws -> Bool
  ) throws -> Element? {
    var result: Element?
    try forEach { value in
      guard let current = result else {
        result = value
        return
      }
      if try areInIncreasingOrder(value, current) {
        result = value
      }
    }
    return result
  }

  /// Returns the maximum remaining value according to a comparison predicate.
  ///
  /// - Parameter areInIncreasingOrder: Answers whether its first argument sorts before its second.
  /// - Returns: The largest remaining value, or `nil` when the cursor is empty.
  /// - Throws: Whatever `areInIncreasingOrder` or ``next()`` throws.
  @inlinable
  public consuming func max(
    by areInIncreasingOrder: (Element, Element) throws -> Bool
  ) throws -> Element? {
    // The largest value under an ordering is the smallest under its reverse, and reversing keeps
    // the first of several equal values, exactly as `min` does.
    try min { try areInIncreasingOrder($1, $0) }
  }

  /// Returns the minimum and maximum remaining values, or `nil` if the cursor is empty.
  ///
  /// One pass answers both, which is the point: a cursor cannot be walked twice.
  ///
  /// ```swift
  /// var cursor = try Reminder.select(\.id).fetchCursor(transaction)
  /// let bounds = try cursor.minMax()
  /// ```
  ///
  /// - Returns: The smallest and largest remaining values, or `nil`.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func minMax() throws -> (min: Element, max: Element)?
  where Element: Comparable {
    try minMax(by: <)
  }

  /// Returns the minimum and maximum remaining values according to a comparison predicate.
  ///
  /// - Parameter areInIncreasingOrder: Answers whether its first argument sorts before its second.
  /// - Returns: The smallest and largest remaining values, or `nil` when the cursor is empty.
  /// - Throws: Whatever `areInIncreasingOrder` or ``next()`` throws.
  @inlinable
  public consuming func minMax(
    by areInIncreasingOrder: (Element, Element) throws -> Bool
  ) throws -> (min: Element, max: Element)? {
    var result: (min: Element, max: Element)?
    try forEach { value in
      guard let current = result else {
        result = (min: value, max: value)
        return
      }
      result = (
        min: try areInIncreasingOrder(value, current.min) ? value : current.min,
        max: try areInIncreasingOrder(current.max, value) ? value : current.max
      )
    }
    return result
  }

  /// Returns the `k` largest remaining values, ordered from largest to smallest.
  ///
  /// Fewer than `k` values are returned when the cursor holds fewer than `k` values. Only `k`
  /// values are ever held at once, so this scales to a result set that would not fit in memory.
  ///
  /// ```swift
  /// var cursor = try Reminder.select(\.id).fetchCursor(transaction)
  /// let highestIDs = try cursor.topK(3)
  /// ```
  ///
  /// - Parameter k: How many values to keep. Must not be negative.
  /// - Returns: The `k` largest values, largest first.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func topK(_ k: Int) throws -> [Element] where Element: Comparable {
    try topK(k, by: <)
  }

  /// Returns the `k` largest remaining values according to a comparison predicate, ordered from
  /// largest to smallest.
  ///
  /// Fewer than `k` values are returned when the cursor holds fewer than `k` values.
  ///
  /// - Parameters:
  ///   - k: How many values to keep. Must not be negative.
  ///   - areInIncreasingOrder: Answers whether its first argument sorts before its second.
  /// - Returns: The `k` largest values, largest first.
  /// - Throws: Whatever `areInIncreasingOrder` or ``next()`` throws.
  @inlinable
  public consuming func topK(
    _ k: Int,
    by areInIncreasingOrder: (Element, Element) throws -> Bool
  ) throws -> [Element] {
    precondition(k >= 0, "Cannot take a negative number of top elements from a cursor")
    guard k > 0 else { return [] }

    var maximums: [Element] = []
    try forEach { value in
      try maximums.insert(value, keepingFirst: k, by: { try areInIncreasingOrder($1, $0) })
    }
    return maximums
  }

  /// Returns the `k` smallest and the `k` largest remaining values.
  ///
  /// The `min` values are ordered from smallest to largest and the `max` values from largest to
  /// smallest. Both groups draw from the same values, so they overlap when the cursor holds fewer
  /// than `2 * k` values.
  ///
  /// ```swift
  /// var cursor = try Reminder.select(\.id).fetchCursor(transaction)
  /// let (lowest, highest) = try cursor.minMaxK(3)
  /// ```
  ///
  /// - Parameter k: How many values to keep at each end. Must not be negative.
  /// - Returns: The `k` smallest and the `k` largest values.
  /// - Throws: Whatever ``next()`` throws.
  @inlinable
  public consuming func minMaxK(
    _ k: Int
  ) throws -> (min: [Element], max: [Element]) where Element: Comparable {
    try minMaxK(k, by: <)
  }

  /// Returns the `k` smallest and the `k` largest remaining values according to a comparison
  /// predicate.
  ///
  /// The `min` values are ordered from smallest to largest and the `max` values from largest to
  /// smallest. Both groups draw from the same values, so they overlap when the cursor holds fewer
  /// than `2 * k` values.
  ///
  /// - Parameters:
  ///   - k: How many values to keep at each end. Must not be negative.
  ///   - areInIncreasingOrder: Answers whether its first argument sorts before its second.
  /// - Returns: The `k` smallest and the `k` largest values.
  /// - Throws: Whatever `areInIncreasingOrder` or ``next()`` throws.
  @inlinable
  public consuming func minMaxK(
    _ k: Int,
    by areInIncreasingOrder: (Element, Element) throws -> Bool
  ) throws -> (min: [Element], max: [Element]) {
    precondition(k >= 0, "Cannot take a negative number of extreme elements from a cursor")
    guard k > 0 else { return (min: [], max: []) }

    var minimums: [Element] = []
    var maximums: [Element] = []
    try forEach { value in
      try minimums.insert(value, keepingFirst: k, by: areInIncreasingOrder)
      try maximums.insert(value, keepingFirst: k, by: { try areInIncreasingOrder($1, $0) })
    }
    return (min: minimums, max: maximums)
  }
}

// MARK: - Structured Queries

#if StructuredQueries
  /// A cursor that decodes each raw row into one Structured Queries value.
  ///
  /// This is what a statement's `fetchCursor(_:)` returns when it projects a single value, so it
  /// is rarely named directly.
  ///
  /// ```swift
  /// try await database.read { transaction in
  ///   var cursor: OrbitDatabaseQueryCursor = try Reminder.all.fetchCursor(transaction)
  ///   while let reminder = try cursor.next() {
  ///     print(reminder.title)
  ///   }
  /// }
  /// ```
  public struct OrbitDatabaseQueryCursor<Base: OrbitDatabaseRowCursor, Value: QueryRepresentable>:
    OrbitDatabaseCursor, ~Copyable, ~Escapable
  where Base: ~Copyable & ~Escapable, Base.Row: OrbitDatabaseStructuredRow {
    /// The value this cursor produces for each row.
    public typealias Element = Value.QueryOutput

    @usableFromInline
    internal var base: Base

    @_lifetime(copy base)
    @usableFromInline
    internal init(base: consuming Base) {
      self.base = base
    }

    /// Advances the cursor and returns the next value, or `nil` when exhausted.
    @inlinable
    public mutating func next() throws -> Value.QueryOutput? {
      guard var row = try base.next() else { return nil }
      return try row.decode(Value.self)
    }

    /// Advances past the next row without decoding it, or returns `false` when exhausted.
    @inlinable
    public mutating func skip() throws -> Bool {
      try base.next() != nil
    }
  }

  /// A cursor that decodes each raw row into a tuple of Structured Queries values.
  ///
  /// This is what a statement's `fetchCursor(_:)` returns when it projects several values, so it
  /// is rarely named directly.
  ///
  /// ```swift
  /// try await database.read { transaction in
  ///   var cursor = try Reminder.select { ($0.id, $0.title) }.fetchCursor(transaction)
  ///   while let (id, title) = try cursor.next() {
  ///     print(id, title)
  ///   }
  /// }
  /// ```
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  public struct OrbitDatabaseTupleQueryCursor<
    Base: OrbitDatabaseRowCursor,
    each Value: QueryRepresentable
  >:
    OrbitDatabaseCursor, ~Copyable, ~Escapable
  where Base: ~Copyable & ~Escapable, Base.Row: OrbitDatabaseStructuredRow {
    /// The value this cursor produces for each row.
    public typealias Element = (repeat (each Value).QueryOutput)

    @usableFromInline
    internal var base: Base

    @_lifetime(copy base)
    @usableFromInline
    internal init(base: consuming Base) {
      self.base = base
    }

    /// Advances the cursor and returns the next value, or `nil` when exhausted.
    @inlinable
    public mutating func next() throws -> (repeat (each Value).QueryOutput)? {
      guard var row = try base.next() else { return nil }
      return try row.decode((repeat each Value).self)
    }

    /// Advances past the next row without decoding it, or returns `false` when exhausted.
    @inlinable
    public mutating func skip() throws -> Bool {
      try base.next() != nil
    }
  }
#endif
