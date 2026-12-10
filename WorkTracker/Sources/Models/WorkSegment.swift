import Foundation
import SwiftData

@Model
final class WorkSegment {
    var date: Date
    var startTime: Date
    var endTime: Date
    var durationHours: Double
    var project: Project?
    var note: String = ""
    /// The same entry on every Mac (see `DeviceSync`).
    var syncID: UUID?

    init(date: Date, startTime: Date, endTime: Date, project: Project?, note: String = "") {
        self.date = Calendar.zurich.startOfDay(for: date)
        self.startTime = startTime
        self.endTime = endTime
        self.durationHours = endTime.timeIntervalSince(startTime) / 3600.0
        self.project = project
        self.note = note
        self.syncID = UUID()
    }

    func recalculateDuration() {
        durationHours = endTime.timeIntervalSince(startTime) / 3600.0
    }

    /// Worked hours per Zurich day.
    static func hoursByDay(_ segments: [WorkSegment]) -> [Date: Double] {
        var result: [Date: Double] = [:]
        for segment in segments {
            result[segment.date.startOfDayZurich, default: 0] += segment.durationHours
        }
        return result
    }

    struct ProjectStats: Equatable {
        var count: Int = 0
        var hours: Double = 0
        var lastWorked: Date = .distantPast
    }

    /// Entry count, total hours and latest day per project in one pass (avoids N+1 `project.segments` faults).
    static func statsByProject(_ segments: [WorkSegment]) -> [PersistentIdentifier: ProjectStats] {
        var result: [PersistentIdentifier: ProjectStats] = [:]
        for segment in segments {
            guard let projectID = segment.project?.persistentModelID else { continue }
            var stats = result[projectID] ?? ProjectStats()
            stats.count += 1
            stats.hours += segment.durationHours
            if segment.date > stats.lastWorked { stats.lastWorked = segment.date }
            result[projectID] = stats
        }
        return result
    }

    @MainActor
    static func statsByProject(in context: ModelContext) -> [PersistentIdentifier: ProjectStats] {
        let segments = (try? context.fetch(FetchDescriptor<WorkSegment>())) ?? []
        return statsByProject(segments)
    }
}
