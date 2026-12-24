extension OrbitDatabaseRegion {
  /// Returns a lossless binary representation, including table and column exclusions.
  ///
  /// Version 1 starts with a big-endian `UInt16` version and a flags byte whose low bit includes
  /// unspecified tables. An unsigned LEB128 string count precedes length-prefixed UTF-8 strings,
  /// followed by an unsigned LEB128 table count. Each table stores its schema and name indices,
  /// a flags byte whose low bit includes unspecified columns, and a count and list of column
  /// exception indices. All lengths, counts, and indices use minimal unsigned 64-bit LEB128.
  /// Reserved flag bits are zero. String indices are zero-based.
  ///
  /// Strings are deduplicated and ordered by UTF-8 bytes; tables are ordered by schema and name
  /// indices, and columns by their indices. Encoding preserves the region's stored identifier
  /// spellings and is independent of dictionary and set iteration order. Canonically equivalent
  /// Unicode spellings may compare equal as regions while producing different bytes.
  ///
  /// This format has no datagram size limit and never broadens a region to fit one.
  public func serialized() -> [UInt8] {
    // String equality folds canonically equivalent Unicode spellings; byte keys preserve them.
    var names = Set<[UInt8]>()
    for (table, region) in tableRegions {
      names.insert(Array(table.schema.rawValue.utf8))
      names.insert(Array(table.name.utf8))
      names.formUnion(region.exceptions.lazy.map { Array($0.utf8) })
    }
    let strings = names.sorted { $0.lexicographicallyPrecedes($1) }
    let indices = Dictionary(uniqueKeysWithValues: strings.enumerated().map { ($1, $0) })
    let indexedTables =
      tableRegions.map { table, region in
        (
          schema: indices[Array(table.schema.rawValue.utf8)]!,
          name: indices[Array(table.name.utf8)]!,
          region: region
        )
      }
      .sorted { ($0.schema, $0.name) < ($1.schema, $1.name) }

    var bytes: [UInt8] = [0, 1, includesUnspecifiedTables ? 1 : 0]
    OrbitRegionBinaryCoding.appendCount(strings.count, to: &bytes)
    for string in strings {
      OrbitRegionBinaryCoding.appendCount(string.count, to: &bytes)
      bytes.append(contentsOf: string)
    }
    OrbitRegionBinaryCoding.appendCount(indexedTables.count, to: &bytes)
    for table in indexedTables {
      OrbitRegionBinaryCoding.appendCount(table.schema, to: &bytes)
      OrbitRegionBinaryCoding.appendCount(table.name, to: &bytes)
      bytes.append(table.region.includesUnspecifiedColumns ? 1 : 0)
      let columns = table.region.exceptions.map { indices[Array($0.utf8)]! }.sorted()
      OrbitRegionBinaryCoding.appendCount(columns.count, to: &bytes)
      for column in columns { OrbitRegionBinaryCoding.appendCount(column, to: &bytes) }
    }
    return bytes
  }

  /// Decodes exactly one versioned binary region.
  ///
  /// Identifiers use the same ASCII case normalization as the region's other initializers.
  /// Decoding accepts unsorted entries and removes table entries matching the region's default.
  ///
  /// - Parameter bytes: A representation produced by ``serialized()``.
  /// - Throws: `DecodingError.dataCorrupted` for unsupported versions, reserved flags, invalid
  ///   UTF-8 or indices, duplicate table or column entries, invalid or overflowing integers,
  ///   truncated input, or trailing bytes.
  public init(serialized bytes: Span<UInt8>) throws {
    typealias Coding = OrbitRegionBinaryCoding
    guard bytes.count >= 2 else { throw Coding.error("Truncated region version") }
    let version = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
    guard version == 1 else { throw Coding.error("Unsupported region version: \(version)") }
    var offset = 2
    let includesTables = try Coding.readFlag(from: bytes, at: &offset)
    let strings = try Coding.readStringTable(from: bytes, at: &offset)
    let tables = try Coding.readTables(from: bytes, at: &offset, in: strings)
    guard offset == bytes.count else { throw Coding.error("Trailing region bytes") }
    self.init(includesUnspecifiedTables: includesTables, tableRegions: tables)
  }
}

extension OrbitDatabaseRegion: Codable {
  /// Encodes the versioned binary representation as a single byte array.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(serialized())
  }

  /// Decodes a byte array through the same version and validity checks as ``init(serialized:)``.
  public init(from decoder: any Decoder) throws {
    let bytes = try decoder.singleValueContainer().decode([UInt8].self)
    do {
      self = try bytes.withUnsafeBufferPointer {
        try Self(serialized: Span(_unsafeElements: $0))
      }
    } catch DecodingError.dataCorrupted(let context) {
      throw DecodingError.dataCorrupted(
        .init(codingPath: decoder.codingPath, debugDescription: context.debugDescription)
      )
    }
  }
}

private enum OrbitRegionBinaryCoding: OrbitRegionBinaryFormat {
  static func error(_ description: String) -> DecodingError {
    .dataCorrupted(.init(codingPath: [], debugDescription: description))
  }

  static func error(_ failure: OrbitRegionReadFailure) -> DecodingError {
    error(failure.rawValue)
  }

  static func appendCount(_ count: Int, to bytes: inout [UInt8]) {
    var value = UInt64(count)
    while value >= 0x80 {
      bytes.append(UInt8(truncatingIfNeeded: value) | 0x80)
      value >>= 7
    }
    bytes.append(UInt8(value))
  }

  static func readCount(from bytes: Span<UInt8>, at offset: inout Int) throws -> Int {
    var value: UInt64 = 0
    for index in 0..<10 {
      let byte = try readByte(from: bytes, at: &offset)
      guard index < 9 || byte <= 1 else { throw error("Overflowing region integer") }
      value |= UInt64(byte & 0x7F) << (index * 7)
      if byte & 0x80 == 0 {
        guard index == 0 || byte != 0 else { throw error("Nonminimal region integer") }
        guard let count = Int(exactly: value) else {
          throw error("Region integer exceeds platform limits")
        }
        return count
      }
    }
    throw error("Overflowing region integer")
  }
}
