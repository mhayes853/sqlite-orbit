/// A binary encoding of a region: a table of strings, and tables that refer to the strings by index.
///
/// The encodings differ in how they spell a count, and in the errors they report. What they share
/// is written and read here.
protocol OrbitRegionBinaryFormat {
  associatedtype Failure: Error

  static func appendCount(_ count: Int, to bytes: inout [UInt8])
  static func readCount(from bytes: Span<UInt8>, at offset: inout Int) throws -> Int
  static func error(_ failure: OrbitRegionReadFailure) -> Failure
}

/// Why the bytes of a region cannot be read.
enum OrbitRegionReadFailure: String {
  case truncated = "Truncated region"
  case reservedFlags = "Reserved region flag bits are set"
  case invalidUTF8 = "Invalid UTF-8 identifier"
  case stringIndexOutOfRange = "Region string index is out of range"
  case duplicateTable = "Duplicate table entry"
  case duplicateColumn = "Duplicate column entry"
}

extension OrbitRegionBinaryFormat {
  static func appendStringTable(
    _ strings: some Collection<some Collection<UInt8>>,
    to bytes: inout [UInt8]
  ) {
    appendCount(strings.count, to: &bytes)
    for string in strings {
      appendCount(string.count, to: &bytes)
      bytes.append(contentsOf: string)
    }
  }

  /// Appends a region's tables, in the order of the indices `index` gives their strings, so that
  /// the encoding does not depend on the order of a dictionary or set.
  static func appendTables(
    _ tables: [OrbitDatabaseRegion.TableIdentifier: OrbitDatabaseRegion.TableRegion],
    to bytes: inout [UInt8],
    index: (String) -> Int
  ) {
    let indexed = tables.map { (index($0.schema.rawValue), index($0.name), $1) }
    appendCount(indexed.count, to: &bytes)
    for (schema, name, region) in indexed.sorted(by: { ($0.0, $0.1) < ($1.0, $1.1) }) {
      appendCount(schema, to: &bytes)
      appendCount(name, to: &bytes)
      bytes.append(region.includesUnspecifiedColumns ? 1 : 0)
      appendCount(region.exceptions.count, to: &bytes)
      for column in region.exceptions.map(index).sorted() { appendCount(column, to: &bytes) }
    }
  }

  static func readByte(from bytes: Span<UInt8>, at offset: inout Int) throws -> UInt8 {
    guard offset < bytes.count else { throw error(.truncated) }
    defer { offset += 1 }
    return bytes[offset]
  }

  static func readFlag(from bytes: Span<UInt8>, at offset: inout Int) throws -> Bool {
    switch try readByte(from: bytes, at: &offset) {
    case 0: false
    case 1: true
    default: throw error(.reservedFlags)
    }
  }

  /// Reads a string table, validating each string's UTF-8 once.
  static func readStringTable(from bytes: Span<UInt8>, at offset: inout Int) throws -> [String] {
    // Nothing is allocated from a count, which is unchecked input: a table that claims more
    // strings than there are bytes for fails at the first one missing.
    var strings: [String] = []
    for _ in 0..<(try readCount(from: bytes, at: &offset)) {
      let length = try readCount(from: bytes, at: &offset)
      guard length <= bytes.count - offset else { throw error(.truncated) }
      let string = bytes.extracting(offset..<(offset + length))
        .withUnsafeBufferPointer { buffer -> String? in
          // `String(decoding:as:)` repairs malformed sequences rather than rejecting them, so the
          // round trip is what rejects them. `String(validating:as:)` says this in one call, but
          // only on platforms newer than the ones this package supports.
          let decoded = String(decoding: buffer, as: UTF8.self)
          return decoded.utf8.elementsEqual(buffer) ? decoded : nil
        }
      guard let string else { throw error(.invalidUTF8) }
      strings.append(string)
      offset += length
    }
    return strings
  }

  static func readString(
    from bytes: Span<UInt8>,
    at offset: inout Int,
    in strings: [String]
  ) throws -> String {
    let index = try readCount(from: bytes, at: &offset)
    guard index < strings.count else { throw error(.stringIndexOutOfRange) }
    return strings[index]
  }

  /// Reads a region's tables, whose strings are indices into `strings`.
  static func readTables(
    from bytes: Span<UInt8>,
    at offset: inout Int,
    in strings: [String]
  ) throws -> [OrbitDatabaseRegion.TableIdentifier: OrbitDatabaseRegion.TableRegion] {
    var tables: [OrbitDatabaseRegion.TableIdentifier: OrbitDatabaseRegion.TableRegion] = [:]
    for _ in 0..<(try readCount(from: bytes, at: &offset)) {
      let schema = try readString(from: bytes, at: &offset, in: strings)
      let name = try readString(from: bytes, at: &offset, in: strings)
      let table = OrbitDatabaseRegion.TableIdentifier(schema: SQLiteSchemaName(schema), name: name)
      guard tables[table] == nil else { throw error(.duplicateTable) }
      let includesUnspecifiedColumns = try readFlag(from: bytes, at: &offset)
      var columns: Set<String> = []
      for _ in 0..<(try readCount(from: bytes, at: &offset)) {
        let column = try readString(from: bytes, at: &offset, in: strings).asciiLowercased
        guard columns.insert(column).inserted else { throw error(.duplicateColumn) }
      }
      tables[table] = OrbitDatabaseRegion.TableRegion(
        includesUnspecifiedColumns: includesUnspecifiedColumns,
        exceptions: columns
      )
    }
    return tables
  }
}
