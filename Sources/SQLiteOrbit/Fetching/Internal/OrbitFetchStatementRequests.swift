#if StructuredQueries
  import StructuredQueriesSQLite

  struct OrbitFetchAllStatementRequest<Element: Sendable>: OrbitFetchKeyRequest {
    let request: OrbitStatementRequest<[Element]>

    init(_ request: OrbitStatementRequest<[Element]>) { self.request = request }

    func fetch(_ transaction: borrowing SQLiteReadTransaction) throws
      -> OrbitFetchSectionCollection<Element, String?>
    {
      OrbitFetchSectionCollection(elements: try request.fetch(transaction), sectionName: nil)
    }
  }
#endif
