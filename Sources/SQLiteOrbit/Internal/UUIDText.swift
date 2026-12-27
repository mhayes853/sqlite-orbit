/// The canonical spelling of a UUID: 36 characters, hexadecimal digits in groups of 8, 4, 4, 4 and
/// 12 separated by hyphens.
///
/// It works on the 16 raw bytes, so that Foundation's `UUID`, swift-uuidv7's `UUIDV7` and the
/// identifiers made without either share one spelling, and none is copied through a `String` of
/// another case to get it.
enum UUIDText {
  /// The bytes of a UUID, in the order they are written.
  typealias Bytes = (
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
    UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
  )

  /// Spells `bytes` in lowercase.
  static func lowercased(_ bytes: Bytes) -> String {
    withUnsafeBytes(of: bytes) { bytes in
      String(unsafeUninitializedCapacity: 36) { utf8 in
        var offset = 0
        for index in 0..<16 {
          if isGroupStart(index) {
            utf8[offset] = UInt8(ascii: "-")
            offset += 1
          }
          utf8[offset] = LowercaseHexadecimal.digit(bytes[index] >> 4)
          utf8[offset + 1] = LowercaseHexadecimal.digit(bytes[index] & 0x0F)
          offset += 2
        }
        return offset
      }
    }
  }

  /// Reads the canonical spelling, in either case, or returns `nil` for any other text.
  static func bytes(_ utf8: UnsafeBufferPointer<UInt8>) -> Bytes? {
    guard utf8.count == 36 else { return nil }
    var raw: Bytes = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    let isValid = withUnsafeMutableBytes(of: &raw) { bytes in
      var offset = 0
      for index in 0..<16 {
        if isGroupStart(index) {
          guard utf8[offset] == UInt8(ascii: "-") else { return false }
          offset += 1
        }
        guard let high = value(utf8[offset]), let low = value(utf8[offset + 1]) else {
          return false
        }
        bytes[index] = high << 4 | low
        offset += 2
      }
      return true
    }
    return isValid ? raw : nil
  }

  /// Reads the canonical spelling out of a string's own storage.
  static func bytes(_ string: String) -> Bytes? {
    string.utf8.withContiguousStorageIfAvailable { bytes($0) } ?? nil
  }

  private static func isGroupStart(_ index: Int) -> Bool {
    index == 4 || index == 6 || index == 8 || index == 10
  }

  private static func value(_ digit: UInt8) -> UInt8? {
    switch digit {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
    default: nil
    }
  }
}
