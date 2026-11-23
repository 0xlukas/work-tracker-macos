import SwiftUI
import SwiftData
import AppKit

/// The page the main window shows. Kept across launches, and switched from the View menu
/// (⌘1 … ⌘5) as well as the sidebar.
@MainActor
@Observable
final class AppNavigation {
    private static let storageKey = "selectedPage"
    @ObservationIgnored private let defaults: UserDefaults

    var page: NavigationItem {
        didSet { defaults.set(page.rawValue, forKey: Self.storageKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        page = defaults.string(forKey: Self.storageKey).flatMap(NavigationItem.init(rawValue:)) ?? .dailyEntry
    }
}

extension NavigationItem {
    /// ⌘1 … ⌘5, in sidebar order. Calls keeps ⌘5 while it's hidden, so the others never move.
    var shortcut: KeyEquivalent {
        KeyEquivalent(Character(String((NavigationItem.allCases.firstIndex(of: self) ?? 0) + 1)))
    }
}

/// View ▸ Daily Entry … Calls: shows that page in the main window and brings the window
/// forward, opening it again if it was closed.
struct PageCommands: Commands {
    let navigation: AppNavigation
    let preferences: Preferences
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(before: .sidebar) {
            ForEach(NavigationItem.allCases.filter { $0 != .calls || preferences.callTrackingEnabled }) { item in
                Button(tr(item.rawValue)) {
                    navigation.page = item
                    openWindow(id: "main")
                    NSApp.activate()
                }
                .keyboardShortcut(item.shortcut, modifiers: .command)
            }
            Divider()
        }
    }
}

/// The Calls sidebar row, with today's calls as its badge.
struct CallsSidebarLabel: View {
    @Query private var calls: [PhoneCall]
    /// Changes at midnight, so the count starts again without other edits.
    @State private var today = Date().startOfDayZurich

    init() {
        let start = Date().startOfDayZurich
        _calls = Query(filter: #Predicate<PhoneCall> { $0.date >= start })
    }

    var body: some View {
        let count = calls.filter { $0.date >= today }.count
        Label(tr(NavigationItem.calls.rawValue), systemImage: NavigationItem.calls.icon)
            .badge(count)
            .help(count > 0 ? tr("Today") + ": " + tr("%lld calls", count) : "")
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
                today = Date().startOfDayZurich
            }
    }
}
