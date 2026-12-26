import SQLiteOrbit
import Testing

@Suite
struct OrbitDatabaseRegionRecorderPublicTests {
  @Test
  func commitPayloadIncludesEarlierChangesAndDoesNotCommitUnrelatedProvisionalChanges() {
    let recorder = OrbitDatabaseRegionRecorder()
    let earlier = OrbitDatabaseRegion(table: "earlier")
    let observed = OrbitDatabaseRegion(table: "observed")
    let rolledBack = OrbitDatabaseRegion(table: "rolled_back")
    let external = OrbitDatabaseRegion(table: "external")

    recorder.databaseDidChange(in: rolledBack)
    recorder.databaseDidRollback()
    #expect(!recorder.hasCommitted)
    #expect(recorder.committedRegion == .empty)
    recorder.databaseDidCommit(OrbitDatabaseCommit(origin: .local, region: .empty))
    #expect(recorder.hasCommitted)
    #expect(recorder.committedRegion == .empty)

    recorder.databaseDidChange(in: observed)
    recorder.databaseDidCommit(OrbitDatabaseCommit(origin: .local, region: earlier.union(observed)))
    recorder.databaseDidCommit(OrbitDatabaseCommit(origin: .external, region: external))

    #expect(recorder.changedRegion == rolledBack.union(observed))
    #expect(recorder.committedRegion == earlier.union(observed).union(external))
    #expect(recorder.hasCommitted)
  }
}
