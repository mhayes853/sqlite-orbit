#if UUIDV7
  public import UUIDV7

  // These are written out rather than left to the raw representable defaults, since `UUIDV7` is
  // only raw representable, by a Foundation `UUID`, where Foundation can be imported.
  extension UUIDV7: OrbitDatabaseValueConvertible {
    /// The identifier as lowercase text, the way a `UUID` is stored.
    ///
    /// Wrap an identifier in ``OrbitBinaryUUIDV7`` to store it as 16 bytes instead, or in
    /// ``OrbitUppercaseUUIDV7`` to store it as uppercase text.
    ///
    /// ```swift
    /// let query: SQL = "SELECT title FROM reminders WHERE id = \(id)"
    /// ```
    public func orbitDatabaseValue() -> OrbitDatabaseValue {
      .text(UUIDText.lowercased(uuid))
    }

    /// Reads text spelling a version 7 UUID, in either case.
    ///
    /// ```swift
    /// let id = try UUIDV7(orbitDatabaseValue: row[0])
    /// ```
    ///
    /// - Throws: ``OrbitDatabaseValueConversionError`` for any other storage class, or for text
    ///   that does not spell a version 7 UUID.
    public init(orbitDatabaseValue value: OrbitDatabaseValue) throws {
      let text = try value.requiring(value.textValue, for: UUIDV7.self)
      let uuid = try value.requiring(
        UUIDV7(orbitUUIDString: text),
        for: UUIDV7.self,
        "the text is not a version 7 UUID"
      )
      self = uuid
    }

    // Reads the canonical spelling in place, and leaves any other to swift-uuidv7.
    init?(orbitUUIDString string: String) {
      if let bytes = UUIDText.bytes(string) {
        self.init(uuid: bytes)
      } else {
        self.init(uuidString: string)
      }
    }
  }
#endif
