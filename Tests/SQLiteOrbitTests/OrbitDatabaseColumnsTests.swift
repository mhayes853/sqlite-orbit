import SQLiteOrbit
import Testing

@Suite
struct OrbitDatabaseColumnsTests {
  @Test
  func namesIgnoreASCIICaseAndRepetition() {
    let columns: OrbitDatabaseColumns = ["title", "isCompleted", "TITLE"]
    #expect(columns == ["iscompleted", "Title"])
    #expect(columns.contains("IsCompleted"))
    #expect(!columns.contains("id"))
    #expect(columns == OrbitDatabaseColumns(["title", "isCompleted"].lazy.map { $0 }))
    #expect(Set([columns, ["TITLE", "ISCOMPLETED"]]).count == 1)
    #expect(OrbitDatabaseColumns().isEmpty)
    #expect(!OrbitDatabaseColumns.all.isEmpty)
  }

  @Test
  func excludedColumnsAreTheOnlyOnesMissing() {
    var columns = OrbitDatabaseColumns.all.subtracting(["updatedAt"])
    #expect(!columns.contains("updatedat"))
    #expect(columns.contains("addedByALaterMigration"))
    #expect(columns != .all)

    #expect(columns.remove("Title") == "title")
    #expect(columns.remove("title") == nil)
    #expect(columns == OrbitDatabaseColumns.all.subtracting(["title", "updatedAt"]))

    let insertion = columns.insert("Title")
    #expect(insertion.inserted)
    #expect(insertion.memberAfterInsert == "Title")
    #expect(!columns.insert("TITLE").inserted)
    #expect(columns.update(with: "TITLE") == "title")
    #expect(columns.update(with: "updatedAt") == nil)
    #expect(columns == .all)
  }

  // Two finite and two inverted defaults over two names cover every way sets can combine, with a
  // third name standing for all the columns neither set lists.
  @Test
  func operationsAgreeWithTheMembershipOfEachColumn() {
    let names = ["a", "b", "unlisted"]
    let finite: [OrbitDatabaseColumns] = [[], ["a"], ["b"], ["a", "b"]]
    let all = finite + finite.map { OrbitDatabaseColumns.all.subtracting($0) }
    func members(_ columns: OrbitDatabaseColumns) -> Set<String> {
      Set(names.filter(columns.contains))
    }
    #expect(Set(all).count == 8)
    for lhs in all {
      for rhs in all {
        let (left, right) = (members(lhs), members(rhs))
        var (union, intersection, difference, exclusive) = (lhs, lhs, lhs, lhs)
        union.formUnion(rhs)
        intersection.formIntersection(rhs)
        difference.subtract(rhs)
        exclusive.formSymmetricDifference(rhs)
        for (result, expected) in [
          (union, left.union(right)), (lhs.union(rhs), left.union(right)),
          (intersection, left.intersection(right)), (difference, left.subtracting(right)),
          (exclusive, left.symmetricDifference(right))
        ] {
          #expect(members(result) == expected)
          // Equal sets are equal values however they were reached.
          #expect(all.filter { $0 == result }.count == 1)
        }
        #expect(lhs.isSubset(of: rhs) == left.isSubset(of: right))
        #expect(lhs.isSuperset(of: rhs) == left.isSuperset(of: right))
        #expect(lhs.isDisjoint(with: rhs) == left.isDisjoint(with: right))
        #expect((lhs == rhs) == (left == right))
      }
    }
  }

  @Test
  func regionsCoverTheSelectedColumns() {
    let reminders = OrbitDatabaseRegion(table: "reminders")
    let title = OrbitDatabaseRegion(column: "title", in: "reminders")
    let content = OrbitDatabaseColumns.all.subtracting(["title"])
    #expect(OrbitDatabaseRegion(columns: .all, in: "reminders") == reminders)
    #expect(OrbitDatabaseRegion(columns: .init(), in: "reminders") == .empty)
    #expect(OrbitDatabaseRegion(columns: ["TITLE"], in: "reminders") == title)
    #expect(OrbitDatabaseRegion(columns: content, in: "reminders") == reminders.subtracting(title))
    #expect(
      OrbitDatabaseRegion(columns: .all.subtracting(["title"]), in: "t", schema: "archive")
        == OrbitDatabaseRegion(table: "t", schema: "archive")
        .subtracting(OrbitDatabaseRegion(column: "title", in: "t", schema: "archive"))
    )
  }
}
