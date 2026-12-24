#if StructuredQueries
  import StructuredQueriesSQLite
  import _SQLiteOrbitFoundation

  extension SQLiteRow: OrbitDatabaseStructuredRow {
    /// Decodes the next column of this row.
    ///
    /// - Parameter type: The value to decode.
    /// - Returns: The decoded value.
    /// - Throws: ``OrbitDatabaseColumnDecodingError`` naming the column when its storage class or
    ///   contents cannot produce `type`.
    @inlinable
    @_lifetime(self: copy self)
    public mutating func decode<Value: QueryRepresentable>(
      _ type: Value.Type
    ) throws -> Value.QueryOutput {
      var decoder = makeDecoder()
      // Written back on the throwing path too, so a later decode starts where this one stopped.
      defer { decodeIndex = decoder.currentIndex }
      do {
        return try Value(decoder: &decoder).queryOutput
      } catch let error as QueryDecodingError {
        throw decoder.describe(error)
      }
    }

    /// Decodes the next columns of this row as a tuple, one column per value.
    ///
    /// - Parameter type: The tuple of values to decode.
    /// - Returns: The decoded values.
    /// - Throws: ``OrbitDatabaseColumnDecodingError`` naming the column that could not be decoded.
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    @inlinable
    @_lifetime(self: copy self)
    public mutating func decode<each Value: QueryRepresentable>(
      _ type: (repeat each Value).Type
    ) throws -> (repeat (each Value).QueryOutput) {
      var decoder = makeDecoder()
      defer { decodeIndex = decoder.currentIndex }
      do {
        return try decoder.decodeColumns((repeat each Value).self)
      } catch let error as QueryDecodingError {
        throw decoder.describe(error)
      }
    }

    // A decoder standing on the column the row decodes next. It lives only as long as one decode
    // call, which writes its position back to the row.
    @inlinable
    func makeDecoder() -> SQLiteRowDecoder {
      SQLiteRowDecoder(
        library: library,
        statement: statement,
        reader: columnReader,
        currentIndex: decodeIndex
      )
    }
  }

  @usableFromInline
  struct SQLiteRowDecoder: QueryDecoder {
    @usableFromInline
    let library: UnsafePointer<SQLiteLibrary>

    @usableFromInline
    let statement: OpaquePointer

    // Held without a reference count, like the row's, for the same reason: the cursor owns the
    // reader, and a decoder lives only as long as one decode call on a row of that cursor.
    @usableFromInline
    let reader: Unmanaged<SQLiteRowColumnReader>

    @usableFromInline
    var currentIndex: Int32

    @inlinable
    init(
      library: UnsafePointer<SQLiteLibrary>,
      statement: OpaquePointer,
      reader: Unmanaged<SQLiteRowColumnReader>,
      currentIndex: Int32
    ) {
      self.library = library
      self.statement = statement
      self.reader = reader
      self.currentIndex = currentIndex
    }

    /// Checks the storage class of the column the decoder is standing on and steps past it.
    ///
    /// - Parameters:
    ///   - expected: The storage class the value has to be in.
    ///   - columnType: The type being decoded, which names the type mismatch.
    /// - Returns: The column the value is in, or `nil` when the value is SQL NULL.
    /// - Throws: ``QueryDecodingError/typeMismatch(_:)`` for any other storage class, without
    ///   stepping past the column, so the error can name the one that did not decode.
    @inlinable
    mutating func column(
      _ expected: SQLiteColumnType,
      _ columnType: Any.Type
    ) throws(QueryDecodingError) -> Int32? {
      let column = currentIndex
      switch reader._withUnsafeGuaranteedRef({ $0.columns.type(statement, column) }) {
      case SQLiteColumnType.null.rawValue:
        currentIndex += 1
        return nil
      case expected.rawValue:
        currentIndex += 1
        return column
      default:
        throw QueryDecodingError.typeMismatch(columnType)
      }
    }

    @inlinable
    mutating func decode(_ columnType: [UInt8].Type) throws(QueryDecodingError) -> [UInt8]? {
      guard let column = try column(.blob, columnType) else { return nil }
      return reader._withUnsafeGuaranteedRef { $0.blob(statement, at: column) }
    }

    @inlinable
    mutating func decode(_ columnType: Double.Type) throws(QueryDecodingError) -> Double? {
      guard let column = try column(.float, columnType) else { return nil }
      return reader._withUnsafeGuaranteedRef { $0.columns.double(statement, column) }
    }

    @inlinable
    mutating func decode(_ columnType: Int64.Type) throws(QueryDecodingError) -> Int64? {
      guard let column = try column(.integer, columnType) else { return nil }
      return reader._withUnsafeGuaranteedRef { $0.columns.int64(statement, column) }
    }

    @inlinable
    mutating func decode(_ columnType: UInt64.Type) throws(QueryDecodingError) -> UInt64? {
      try exactInteger(decode(Int64.self))
    }

    @inlinable
    mutating func decode(_ columnType: String.Type) throws(QueryDecodingError) -> String? {
      guard let column = try column(.text, columnType) else { return nil }
      return reader._withUnsafeGuaranteedRef { $0.text(statement, at: column) }
    }

    @inlinable
    mutating func decode(_ columnType: Bool.Type) throws(QueryDecodingError) -> Bool? {
      try decode(Int64.self).map { $0 != 0 }
    }

    @inlinable
    mutating func decode(_ columnType: Int.Type) throws(QueryDecodingError) -> Int? {
      try exactInteger(decode(Int64.self))
    }

    @inlinable
    mutating func decode(_ columnType: Date.Type) throws(QueryDecodingError) -> Date? {
      // A mismatch names `String`, the type the text is read as before it is parsed.
      guard let column = try column(.text, String.self) else { return nil }
      do {
        return try reader._withUnsafeGuaranteedRef {
          try $0.withUTF8(statement, at: column, Date.init(orbitISO8601UTF8:))
        }
      } catch {
        throw QueryDecodingError.other(error)
      }
    }

    @inlinable
    mutating func decode(_ columnType: UUID.Type) throws(QueryDecodingError) -> UUID? {
      guard let column = try column(.text, columnType) else { return nil }
      guard let text = reader._withUnsafeGuaranteedRef({ $0.columns.text(statement, column) })
      else {
        throw QueryDecodingError.other(InvalidOrbitDatabaseUUIDError())
      }
      let byteCount = Int(
        reader._withUnsafeGuaranteedRef { $0.columns.byteCount(statement, column) }
      )
      let utf8 = UnsafeBufferPointer(start: text, count: byteCount)
      if let uuid = UUID(orbitUTF8: utf8) {
        return uuid
      }
      guard let uuid = UUID(uuidString: String(decoding: utf8, as: UTF8.self)) else {
        throw QueryDecodingError.other(InvalidOrbitDatabaseUUIDError())
      }
      return uuid
    }
  }

  // Converts the 64-bit integer SQLite stores to the type a column is decoded as. `Int` is 32 bits
  // wide on arm64_32, which is every Apple Watch this package supports, so a rowid past two billion
  // is reported rather than trapped, as a negative value is for an unsigned type.
  @inlinable
  func exactInteger<Integer: FixedWidthInteger>(
    _ value: Int64?
  ) throws(QueryDecodingError) -> Integer? {
    guard let value else { return nil }
    guard let integer = Integer(exactly: value) else {
      throw QueryDecodingError.other(OrbitDatabaseIntegerOverflowError(value: value))
    }
    return integer
  }

  extension SQLiteRowDecoder {
    @usableFromInline
    func describe(_ error: QueryDecodingError) -> any Error {
      switch error {
      case .missingRequiredColumn:
        return OrbitDatabaseColumnDecodingError(
          library: library,
          statement: statement,
          columnIndex: currentIndex - 1,
          reason: "to not be NULL"
        )
      case .typeMismatch(let columnType):
        return OrbitDatabaseColumnDecodingError(
          library: library,
          statement: statement,
          columnIndex: currentIndex,
          reason:
            "to decode \(columnType), but found "
            + orbitStorageClassName(library.pointee.columns.type(statement, currentIndex))
        )
      case .other(let error):
        return error
      }
    }
  }

  extension OrbitDatabaseColumnDecodingError {
    @usableFromInline
    init(
      library: UnsafePointer<SQLiteLibrary>,
      statement: OpaquePointer,
      columnIndex: Int32,
      reason: String
    ) {
      self.init(
        columnIndex: Int(columnIndex),
        columnName:
          library.pointee.columns.name(statement, columnIndex).map(String.init(cString:)) ?? "?",
        reason: reason,
        sql: library.pointee.statements.inspection.sql(statement).map(String.init(cString:))
      )
    }
  }

  @usableFromInline
  func orbitStorageClassName(_ columnType: Int32) -> String {
    switch SQLiteColumnType(rawValue: columnType) {
    case .blob: "BLOB"
    case .float: "REAL"
    case .integer: "INTEGER"
    case .null: "NULL"
    case .text: "TEXT"
    default: "unknown"
    }
  }
#endif
