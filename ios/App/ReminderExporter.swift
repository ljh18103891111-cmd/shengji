import EventKit
import Foundation

enum ReminderExportError: LocalizedError {
    case denied
    case noCalendar

    var errorDescription: String? {
        switch self {
        case .denied: return "请在系统设置中允许声记访问“提醒事项”"
        case .noCalendar: return "未找到默认提醒事项列表"
        }
    }
}

enum ReminderExporter {
    static func addReminder(title: String, notes: String? = nil) async throws {
        let store = EKEventStore()
        let granted = try await store.requestFullAccessToReminders()
        guard granted else { throw ReminderExportError.denied }
        guard let calendar = store.defaultCalendarForNewReminders() else {
            throw ReminderExportError.noCalendar
        }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.notes = notes
        reminder.calendar = calendar
        try store.save(reminder, commit: true)
    }
}
