#if StructuredQueries
  import StructuredQueriesSQLite

  // The SwiftUI half of the fetch properties: the `DynamicProperty` conformances, the storage a
  // view keeps across its own re-creation, and the `.animation(_:)` scheduler. None of it can be
  // exercised by reading a property in a test, because all of it is about what SwiftUI does with a
  // property between renders — so these tests render the views and read what came out.
  #if canImport(ViewInspector) && BuiltInSQLite
    import Combine
    import SwiftUI
    import Testing
    import ViewInspector

    @testable import SQLiteOrbit

    private typealias Reminder = RemindersTestFixture.Reminder

    // Hosting is process-wide, and a time limit turns a view that never renders into a failure
    // rather than a test that never returns.
    @MainActor
    @Suite(.serialized, .timeLimit(.minutes(1)))
    struct FetchSwiftUITests {
      @Test
      func rebuildingTheViewWithADifferentQueryObservesTheNewOne() async throws {
        let database = try await remindersDatabase(titles: "Milk", "Eggs")
        let environment = try await remindersDatabase(titles: "Bread")
        let sut = SearchScreen(database: database)

        // The explicit database must win over the environment on both renders.
        try await ViewHosting.host(sut.orbitDatabase(environment)) {
          try await sut.inspection.inspect(after: settle) { view in
            let texts = try view.find(FilteredRemindersList.self).texts()
            #expect(texts == ["Milk"])
            try view.find(button: "Eggs").tap()
          }
          // The child view SwiftUI built for this render describes a different read, so the storage
          // that survived the last one adopts it.
          try await sut.inspection.inspect(after: settle) { view in
            let texts = try view.find(FilteredRemindersList.self).texts()
            #expect(texts == ["Eggs"])
          }
        }
      }

      @Test
      func animatedPropertyDeliversItsRowsToTheView() async throws {
        let database = try await remindersDatabase(titles: "Milk", "Eggs")
        let sut = AnimatedRemindersList(database: database)

        // An animated property has no rows to render synchronously: they can only arrive on the
        // main actor, which is the render this one is a part of.
        try await ViewHosting.host(sut) {
          try await sut.inspection.inspect(after: settle) { view in
            let texts = try view.texts()
            #expect(texts == ["Milk", "Eggs"])
          }
        }
      }

      @Test
      func loadingANewQueryKeepsTheEnvironmentDatabaseAndObservationAcrossRenders() async throws {
        let previous = OrbitDefaultDatabase.currentIfConfigured
        OrbitDefaultDatabase.set(nil)
        defer { OrbitDefaultDatabase.set(previous) }
        let database = try await remindersDatabase(titles: "Milk", "Eggs")
        let sut = EnvironmentRemindersList()

        try await ViewHosting.host(sut.orbitDatabase(database)) {
          var property: FetchAll<Reminder>?
          try await sut.inspection.inspect(after: settle) { view in
            let texts = try view.texts()
            #expect(texts == ["Milk", "Eggs"])
            property = try view.actualView().$reminders
          }
          let fetch = try #require(property)
          let subscription = try await fetch.load(
            Reminder.where { $0.title.eq("Eggs") }.order(by: \.id)
          )
          defer { subscription.cancel() }

          try await sut.inspection.inspect(after: settle) { view in
            let texts = try view.texts()
            #expect(texts == ["Eggs"])
          }
          // The render must keep the explicitly loaded query, even though the declaration still
          // describes every reminder. Later commits must reach that query in the environment database.
          try await insertReminders("Milk", "Eggs", into: database)
          try await sut.inspection.inspect(after: settle) { view in
            let texts = try view.texts()
            #expect(texts == ["Eggs", "Eggs"])
          }
        }
      }
    }

    // MARK: - Views

    /// Every reminder, from whichever database the view is given by its environment.
    @MainActor
    private struct EnvironmentRemindersList: View {
      @FetchAll(Reminder.order(by: \.id)) var reminders
      let inspection = Inspection<Self>()

      var body: some View {
        VStack {
          ForEach(reminders, id: \.id) { reminder in
            Text(reminder.title)
          }
        }
        .onReceive(inspection.notice) { inspection.visit(self, $0) }
      }
    }

    /// The reminders titled `title`, which is what changes when the screen around it re-creates it.
    @MainActor
    private struct FilteredRemindersList: View {
      @FetchAll var reminders: [Reminder]

      init(database: any OrbitObservableDatabase, title: String) {
        _reminders = FetchAll(Reminder.where { $0.title.eq(title) }, database: database)
      }

      var body: some View {
        VStack {
          ForEach(reminders, id: \.id) { reminder in
            Text(reminder.title)
          }
        }
      }
    }

    /// Rebuilds its list with a different query on every tap.
    @MainActor
    private struct SearchScreen: View {
      let database: any OrbitObservableDatabase
      let inspection = Inspection<Self>()
      @State private var title = "Milk"

      var body: some View {
        VStack {
          Button("Eggs") { title = "Eggs" }
          FilteredRemindersList(database: database, title: title)
        }
        .onReceive(inspection.notice) { inspection.visit(self, $0) }
      }
    }

    /// Every reminder, delivered with an animation rather than as the read produces them.
    @MainActor
    private struct AnimatedRemindersList: View {
      @FetchAll var reminders: [Reminder]
      let inspection = Inspection<Self>()

      init(database: any OrbitObservableDatabase) {
        _reminders = FetchAll(
          Reminder.order(by: \.id),
          database: database,
          scheduler: .animation(.default)
        )
      }

      var body: some View {
        VStack {
          ForEach(reminders, id: \.id) { reminder in
            Text(reminder.title)
          }
        }
        .onReceive(inspection.notice) { inspection.visit(self, $0) }
      }
    }

    // MARK: - Support

    /// How long a render is given to happen before a view is inspected.
    ///
    /// A hosted view renders on the run loop rather than the moment it is hosted, and a change
    /// published from a database queue reaches SwiftUI the same way, so every inspection here waits
    /// out a turn of it first.
    private let settle = Duration.milliseconds(100)

    /// The hook ViewInspector needs to reach a view while SwiftUI is rendering it.
    ///
    /// A view holding one publishes itself to the test on `.onReceive(inspection.notice)`, which is
    /// the only place a view built by SwiftUI, with the state SwiftUI gave it, can be read.
    @MainActor
    private final class Inspection<V>: InspectionEmissary {
      let notice = PassthroughSubject<UInt, Never>()
      var callbacks: [UInt: (V) -> Void] = [:]

      func visit(_ view: V, _ line: UInt) {
        if let callback = callbacks.removeValue(forKey: line) {
          callback(view)
        }
      }
    }

    extension InspectableView {
      /// The strings of every `Text` in this view, top to bottom.
      fileprivate func texts() throws -> [String] {
        try findAll(ViewType.Text.self).map { try $0.string() }
      }
    }
  #endif
#endif
