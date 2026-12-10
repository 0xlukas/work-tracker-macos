import SwiftUI
import SwiftData
import Observation

/// Shared cache of past working days since tracking started with nothing logged, most
/// recent first. Today doesn't count until it's over. Recomputes once on data saves,
/// relevant preference changes, and midnight instead of mounting duplicate `@Query`s.
@MainActor
@Observable
final class MissingEntriesCache {
    private(set) var days: [Date] = []

    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var preferences: Preferences?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    func start(container: ModelContainer, preferences: Preferences = .shared) {
        self.container = container
        self.preferences = preferences
        guard observers.isEmpty else {
            refresh()
            return
        }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
            center.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
        ]
        observePreferences()
        refresh()
    }

    func refresh() {
        guard let container, let preferences else { return }
        let start = preferences.trackingStartDate.startOfDayZurich
        let today = Date().startOfDayZurich
        let yesterday = today.addingDays(-1)
        guard start <= yesterday else {
            if !days.isEmpty { days = [] }
            return
        }
        let context = container.mainContext
        let segments = (try? context.fetch(FetchDescriptor<WorkSegment>(
            predicate: #Predicate { $0.date >= start && $0.date < today }
        ))) ?? []
        let absences = (try? context.fetch(FetchDescriptor<VacationDay>(
            predicate: #Predicate { $0.date >= start }
        ))) ?? []
        let calculator = preferences.calculator(absences: VacationDay.lookup(absences))
        let updated = calculator.missingEntryDays(from: start, to: yesterday,
                                                  hours: WorkSegment.hoursByDay(segments))
        if updated != days { days = updated }
    }

    private func observePreferences() {
        guard let preferences else { return }
        withObservationTracking {
            _ = preferences.trackingStartDate
            _ = preferences.schedule
            _ = preferences.vacationEntitlement
            _ = preferences.carryOverVacation
            _ = preferences.openingVacationCarryOver
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.refresh()
                self?.observePreferences()
            }
        }
    }
}

/// "3 days without entries" button in Daily Entry; the menu jumps to one of them.
struct MissingEntriesMenu: View {
    let days: [Date]
    let onSelect: (Date) -> Void

    /// Enough to catch up on; older gaps are reached from the last one listed.
    private let limit = 20

    var body: some View {
        Menu {
            Section(tr("Days Without Entries")) {
                ForEach(days.prefix(limit), id: \.self) { day in
                    Button(day.formatted(.app.weekday(.abbreviated).day().month(.abbreviated).year())) {
                        onSelect(day)
                    }
                }
            }
            if days.count > limit {
                Text(tr("%lld more", days.count - limit))
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                    .accessibilityHidden(true)
                Text(tr("%lld days without entries", days.count))
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(.orange)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .cardSurface(tint: .orange, radius: Surface.rowRadius)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel(tr("%lld days without entries", days.count))
        .help(tr("Working days since tracking started with no time entries or full-day absence"))
    }
}
