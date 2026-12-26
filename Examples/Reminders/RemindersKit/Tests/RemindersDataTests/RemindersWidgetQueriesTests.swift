import Foundation
import SQLiteOrbit
import Testing

@testable import RemindersData

@Suite
struct RemindersWidgetQueriesTests {
  @Test
  func recentRemindersAreNewestFirstAndIncomplete() async throws {
    let database = try SQLiteQueue.reminders()
    let list = RemindersList(id: UUID(), title: "Personal")
    let older = Reminder(
      id: UUID(),
      createdAt: Date(timeIntervalSince1970: 1),
      remindersListID: list.id,
      title: "Older"
    )
    let newest = Reminder(
      id: UUID(),
      createdAt: Date(timeIntervalSince1970: 3),
      remindersListID: list.id,
      title: "Newest"
    )
    let completed = Reminder(
      id: UUID(),
      createdAt: Date(timeIntervalSince1970: 4),
      remindersListID: list.id,
      status: .completed,
      title: "Completed"
    )

    try await database.write { transaction in
      try RemindersList.insert { list }.execute(transaction)
      try Reminder.insert { [older, newest, completed] }.execute(transaction)
    }

    let reminders = try await database.read {
      try WidgetReminder.recent(limit: 2).fetchAll($0)
    }

    #expect(reminders.map(\.reminder.title) == ["Newest", "Older"])
    #expect(reminders.map(\.remindersList.id) == [list.id, list.id])
  }
}
