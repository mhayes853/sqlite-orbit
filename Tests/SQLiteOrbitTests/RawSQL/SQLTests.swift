import SQLiteOrbit
import Testing

// Everything here has to compile identically with every trait on and off: it is the check that
// the `StructuredQueries` and `Foundation` traits only add to the raw SQL API.
@Suite
struct SQLTests {
  @Test
  func aLiteralWithoutInterpolationsBindsNothing() throws {
    let sql: SQL = "SELECT count(*) FROM reminders"
    #expect(sql.text == "SELECT count(*) FROM reminders")
    #expect(sql.bindings.isEmpty)
    #expect(try sql.validatedParts() == [.text(sql.text)])
  }

  @Test
  func writtenTextIsUsedAsItIsWithItsBindings() throws {
    let sql = SQL(text: "SELECT 'it''s' WHERE id = ?", bindings: [.integer(1)])
    #expect(sql.text == "SELECT 'it''s' WHERE id = ?")
    #expect(sql.bindings == [.integer(1)])
    #expect(sql == "SELECT 'it''s' WHERE id = \(1)")
    #expect(SQL(text: "SELECT 1") == "SELECT 1")
    #expect(try sql.validatedParts() == [.statement(text: sql.text, bindings: sql.bindings)])
    #expect(try SQL(parts: sql.validatedParts()) == sql)
  }

  @Test
  func interpolatedValuesAreBoundAsParameters() {
    let id = 42
    let rowID: Int64 = 7
    let score = 1.5
    let isCompleted = true
    let title = "Robert'); DROP TABLE reminders; --"
    let bytes: [UInt8] = [0xde, 0xad]
    let value = OrbitDatabaseValue.text("value")
    let sql: SQL = """
      INSERT INTO t VALUES (\(id), \(rowID), \(score), \(isCompleted), \(title), \(bytes), \(value))
      """
    #expect(sql.text == "INSERT INTO t VALUES (?, ?, ?, ?, ?, ?, ?)")
    #expect(
      sql.bindings == [
        .integer(42), .integer(7), .real(1.5), .integer(1), .text(title),
        .blob([0xde, 0xad]), .text("value")
      ]
    )
  }

  @Test
  func interpolatedOptionalsBindNullWhenNil() {
    let id: Int? = nil
    let rowID: Int64? = nil
    let score: Double? = nil
    let isCompleted: Bool? = nil
    let title: String? = nil
    let bytes: [UInt8]? = nil
    let value: OrbitDatabaseValue? = nil
    let present: String? = "present"
    let sql: SQL = """
      VALUES (\(id), \(rowID), \(score), \(isCompleted), \(title), \(bytes), \(value), \(present))
      """
    #expect(sql.text == "VALUES (?, ?, ?, ?, ?, ?, ?, ?)")
    #expect(sql.bindings == [.null, .null, .null, .null, .null, .null, .null, .text("present")])
  }

  @Test
  func interpolatedSQLIsSplicedWithItsParametersInOrder() throws {
    let filter: SQL = "list_id = \(3) AND title = \("Milk")"
    let sql: SQL = "SELECT \(1) FROM reminders WHERE \(filter) LIMIT \(10)"
    #expect(sql.text == "SELECT ? FROM reminders WHERE list_id = ? AND title = ? LIMIT ?")
    #expect(sql.bindings == [.integer(1), .integer(3), .text("Milk"), .integer(10)])
    #expect(
      try sql.validatedParts() == [
        .text("SELECT "), .binding(1), .text(" FROM reminders WHERE "),
        .text("list_id = "), .binding(3), .text(" AND title = "), .binding("Milk"),
        .text(" LIMIT "), .binding(10)
      ]
    )
    #expect(try SQL(parts: sql.validatedParts()) == sql)
  }

  @Test
  func rawTextIsSplicedAsItIs() {
    let direction = "DESC"
    let sql: SQL = "SELECT title FROM reminders ORDER BY title \(raw: direction)"
    #expect(sql.text == "SELECT title FROM reminders ORDER BY title DESC")
    #expect(sql.bindings.isEmpty)
  }

  @Test
  func quotedIdentifiersDoubleTheirQuotes() {
    let sql: SQL = "SELECT \(quote: "title") FROM \(quote: #"The "best" table"#)"
    #expect(sql.text == #"SELECT "title" FROM "The ""best"" table""#)
    #expect(sql.bindings.isEmpty)
  }

  @Test
  func appendingAndAddingKeepParametersInOrder() {
    var sql: SQL = "SELECT * FROM reminders WHERE id = \(1)"
    sql.append(" OR id = \(2)")
    let combined = sql + " OR id = \(3)"
    #expect(combined.text == "SELECT * FROM reminders WHERE id = ? OR id = ? OR id = ?")
    #expect(combined.bindings == [.integer(1), .integer(2), .integer(3)])
  }

  @Test
  func joinedPutsTheSeparatorBetweenElements() {
    let conditions: [SQL] = ["a = \(1)", "b = \(2)", "c = \(3)"]
    let joined = conditions.joined(separator: " AND \(true) AND ")
    #expect(joined.text == "a = ? AND ? AND b = ? AND ? AND c = ?")
    #expect(joined.bindings == [.integer(1), .integer(1), .integer(2), .integer(1), .integer(3)])
    #expect(conditions.joined().text == "a = ?b = ?c = ?")
    #expect([SQL]().joined(separator: ", ") == "")
  }

  @Test
  func addingInPlaceAppends() {
    var sql: SQL = "SELECT * FROM reminders WHERE id = \(1)"
    sql += " OR id = \(2)"
    sql += ""
    #expect(sql.text == "SELECT * FROM reminders WHERE id = ? OR id = ?")
    #expect(sql.bindings == [.integer(1), .integer(2)])
  }

  @Test
  func andParenthesizesBothConditions() {
    let either: SQL = "a = \(1) OR b = \(2)"
    let both = either && "c = \(3)"
    #expect(both.text == "(a = ? OR b = ?) AND (c = ?)")
    #expect(both.bindings == [.integer(1), .integer(2), .integer(3)])
  }

  @Test
  func andDropsEmptyConditions() {
    let condition: SQL = "a = \(1)"
    #expect((condition && "") == condition)
    #expect(("" && condition) == condition)
    #expect((SQL(parts: []) && condition) == condition)
    #expect((("" as SQL) && "") == "")
    let conditions: [SQL] = ["a = \(1)", "", "b = \(2)"]
    #expect(conditions.reduce("", &&) == "(a = \(1)) AND (b = \(2))")
    #expect([SQL]().reduce("", &&) == "")
  }

  @Test
  func andKeepsFailedConversionsAndValuesWithoutText() {
    let failing: SQL = "a = \(FailingValue())"
    #expect(throws: FailingValue.Failure.self) { try (failing && "b").validatedParts() }
    #expect(throws: FailingValue.Failure.self) { try ("b" && failing).validatedParts() }
    // A value with no text is a mistake for the database to report, not an absent condition.
    let textless = SQL(text: "", bindings: [1])
    #expect((textless && "b").bindings == [.integer(1)])
  }

  @Test
  func orParenthesizesBothConditionsAndDropsEmptyOnes() {
    let a: SQL = "a = \(1)"
    let b: SQL = "b = \(2)"
    let c: SQL = "c = \(3)"
    #expect((a || b) == "(a = \(1)) OR (b = \(2))")
    #expect((a || b && c).text == "(a = ?) OR ((b = ?) AND (c = ?))")
    #expect(((a || b) && c).text == "((a = ?) OR (b = ?)) AND (c = ?)")
    #expect((a || b && c).bindings == [.integer(1), .integer(2), .integer(3)])
    #expect((a || "") == a)
    #expect(("" || a) == a)
    #expect([a, "", b].reduce("", ||) == (a || b))
  }

  @Test
  func notNegatesTheWholeCondition() {
    let condition: SQL = "a = \(1) OR b = \(2)"
    #expect(!condition == "NOT (a = \(1) OR b = \(2))")
    #expect((!condition && "c").text == "(NOT (a = ? OR b = ?)) AND (c)")
    #expect(!("" as SQL) == "")
  }

  @Test
  func whereSplicesAClauseOnlyForACondition() {
    let filter: SQL = "a = \(1)"
    let filtered: SQL = "SELECT \(0) FROM t \(where: filter && "b = \(2)") LIMIT \(3)"
    #expect(filtered.text == "SELECT ? FROM t WHERE (a = ?) AND (b = ?) LIMIT ?")
    #expect(filtered.bindings == [.integer(0), .integer(1), .integer(2), .integer(3)])
    #expect("SELECT 1 FROM t \(where: "")" as SQL == "SELECT 1 FROM t ")
  }

  @Test
  func equalityComparesTextAndBindings() {
    let first: SQL = "SELECT \(1)"
    let second: SQL = "SELECT \(1)"
    let third: SQL = "SELECT \(2)"
    #expect(first == second)
    #expect(first != third)
    let raw = SQL(text: "SELECT ?", bindings: [1])
    let partitioned = SQL(parts: [.text("SEL"), .text("ECT "), .binding(1)])
    #expect(Set([first, second, third, raw, partitioned]).count == 2)
  }

  @Test
  func debugDescriptionInlinesParametersOutsideQuotes() {
    let sql: SQL = "SELECT '?', \(1), \("it's"), \(nil as String?), \([0x0a] as [UInt8]), \(1.5)"
    #expect(sql.debugDescription == "SELECT '?', 1, 'it''s', NULL, X'0a', 1.5")
  }
}

private struct FailingValue: ConvertibleToOrbitDatabaseValue {
  struct Failure: Error {}

  func orbitDatabaseValue() throws -> OrbitDatabaseValue { throw Failure() }
}

@Suite
struct OrbitDatabaseValueTests {
  @Test
  func accessorsReadOnlyTheirOwnStorageClass() {
    #expect(OrbitDatabaseValue.null.isNull)
    #expect(!OrbitDatabaseValue.integer(0).isNull)

    #expect(OrbitDatabaseValue.integer(3).integerValue == 3)
    #expect(OrbitDatabaseValue.real(3).integerValue == nil)
    #expect(OrbitDatabaseValue.text("3").integerValue == nil)

    #expect(OrbitDatabaseValue.real(2.5).realValue == 2.5)
    #expect(OrbitDatabaseValue.integer(2).realValue == 2)
    #expect(OrbitDatabaseValue.text("2").realValue == nil)

    #expect(OrbitDatabaseValue.text("a").textValue == "a")
    #expect(OrbitDatabaseValue.blob([0x61]).textValue == nil)

    #expect(OrbitDatabaseValue.blob([1, 2]).blobValue == [1, 2])
    #expect(OrbitDatabaseValue.text("").blobValue == nil)
    #expect(OrbitDatabaseValue.null.blobValue == nil)
  }
}
