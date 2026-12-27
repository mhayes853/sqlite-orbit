import SQLiteOrbit
import Testing

// Everything here has to compile identically with every trait on and off: it is the check that
// the `StructuredQueries` and `Foundation` traits only add to the raw SQL API.
@Suite
struct SQLTests {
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
  func quotedIdentifiersEscapeQuotesAndRawTextIsVerbatim() {
    let direction = "DESC"
    let sql: SQL =
      "SELECT * FROM \(quote: #"The "best" table"#) ORDER BY \(quote: "title") \(raw: direction)"
    #expect(sql.text == #"SELECT * FROM "The ""best"" table" ORDER BY "title" DESC"#)
    #expect(sql.bindings.isEmpty)
  }

  @Test
  func appendingAndAddingKeepParametersInOrder() {
    var sql: SQL = "SELECT * FROM reminders WHERE id = \(1)"
    sql += " OR id = \(2)"
    sql += ""
    sql += " OR id = \(3)"
    let combined = sql + " LIMIT \(4)"
    #expect(combined.text == "SELECT * FROM reminders WHERE id = ? OR id = ? OR id = ? LIMIT ?")
    #expect(combined.bindings == [.integer(1), .integer(2), .integer(3), .integer(4)])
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
  func andDropsEmptyConditions() {
    let condition: SQL = "a = \(1)"
    #expect((condition && "") == condition)
    #expect(("" && condition) == condition)
    #expect((SQL(parts: []) && condition) == condition)
    #expect((("" as SQL) && "") == "")
    let conditions: [SQL] = ["a = \(1)", "", "b = \(2)"]
    #expect(conditions.reduce("", &&) == "(a = \(1)) AND (b = \(2))")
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
  func equalityComparesTextAndBindings() throws {
    let first: SQL = "SELECT \(1)"
    let different: SQL = "SELECT \(2)"
    #expect(first != different)
    let raw = SQL(text: "SELECT ?", bindings: [1])
    let partitioned = SQL(parts: [.text("SEL"), .text("ECT "), .binding(1)])
    #expect(Set([first, different, raw, partitioned]).count == 2)
    #expect(try raw.validatedParts() == [.statement(text: raw.text, bindings: raw.bindings)])
    #expect(try SQL(parts: raw.validatedParts()) == first)
  }

  @Test
  func equalityIgnoresWhereTextAndBindingsAreSplit() {
    let first = SQL(parts: [.text("SEL"), .text("ECT "), .binding(1)])
    let second = SQL(parts: [.text("SE"), .text("LECT "), .binding(1)])
    #expect(first == second)

    let lhs = SQL(parts: [
      .statement(text: "SELECT ?", bindings: [1]),
      .statement(text: ", ?", bindings: [2])
    ])
    let rhs = SQL(parts: [
      .statement(text: "SELECT ?", bindings: []),
      .statement(text: ", ?", bindings: [1, 2])
    ])
    #expect(lhs == rhs)
    #expect(lhs != SQL(text: lhs.text, bindings: [2, 1]))
  }

  @Test
  func equalityDistinguishesFailedBindingsFromNullEvenWithIdenticalParts() {
    let failed: SQL = "SELECT \(FailingValue())"
    let null: SQL = "SELECT \(OrbitDatabaseValue.null)"
    #expect(failed != null)
    #expect(failed == "SELECT \(FailingValue())")
  }

  @Test
  func hashingIgnoresBoundariesBetweenInterpolatedAndPreboundValues() {
    let mixed = SQL(parts: [
      .text("SELECT "), .binding(1),
      .statement(text: ", ?, ?", bindings: [.null, .blob([0, 255])]),
      .text(", "), .binding("é")
    ])
    let raw = SQL(
      text: "SELECT ?, ?, ?, ?",
      bindings: [1, .null, .blob([0, 255]), "e\u{301}"]
    )
    #expect(mixed == raw)
    #expect(mixed.hashValue == raw.hashValue)
    #expect(Set([mixed, raw]).count == 1)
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
