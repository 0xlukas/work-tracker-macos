import Foundation
import SwiftData

/// An absence as the calculator sees it: which category (with its counting rule) and
/// whether only half the day was taken.
struct AbsenceEntry: Equatable {
    let category: CategoryDetails
    let isHalfDay: Bool

    init(category: CategoryDetails, isHalfDay: Bool) {
        self.category = category
        self.isHalfDay = isHalfDay
    }

    init(type: AbsenceType, isHalfDay: Bool) {
        self.init(category: type.details, isHalfDay: isHalfDay)
    }
}

struct DaySummary {
    let date: Date
    /// Contract hours for this weekday before holidays and absences.
    let scheduledHours: Double
    let expectedHours: Double
    /// Public holiday on this (week)day, if any.
    let holiday: Holiday?
    /// The absence that counts on this day. Nil on days without scheduled work and on
    /// full-day holidays, where an absence changes nothing.
    let absence: AbsenceEntry?
    /// 0, 0.5 or 1 — half on half-day holidays or for half-day absences.
    let absenceDays: Double
    /// Vacation days beyond the year's allowance; these get no time credit.
    let uncreditedDays: Double

    var isWeekend: Bool { date.isWeekend }
    var isHalfDayHoliday: Bool { holiday?.type == .halfDay }
    var isFullDayHoliday: Bool { holiday?.type == .fullDay }
    var category: CategoryDetails? { absence?.category }
    var isHalfDayAbsence: Bool { absence != nil && absenceDays == 0.5 }
    var isOverAllowance: Bool { uncreditedDays > 0 }
}

struct CategoryTotal: Identifiable {
    let category: CategoryDetails
    var days: Double
    var id: String { category.id }
}

struct PeriodSummary {
    var expectedHours: Double = 0
    var actualHours: Double = 0
    var balance: Double { actualHours - expectedHours }
    /// Days with any expected work.
    var workingDays = 0
    /// Full-day holidays on scheduled working days.
    var holidayDays = 0
    var halfDayHolidays = 0
    /// Days of every category that occurred, built-ins first, then custom by name.
    var categoryTotals: [CategoryTotal] = []
    /// All days counted against the vacation allowance (built-in and custom).
    var vacationDays: Double = 0

    static let empty = PeriodSummary()

    func days(for type: AbsenceType) -> Double {
        categoryTotals.first { $0.category.builtIn == type }?.days ?? 0
    }

    var sickDays: Double { days(for: .sick) }
    var serviceDays: Double { days(for: .service) }
    var customCategoryTotals: [CategoryTotal] { categoryTotals.filter { $0.category.builtIn == nil } }
}

/// Vacation allowance for one calendar year.
struct VacationBudget: Equatable {
    let entitlement: Double
    let carriedIn: Double
    let used: Double
    var available: Double { entitlement + carriedIn }
    var remaining: Double { available - used }
}

struct MonthSummary: Identifiable {
    let year: Int
    let month: Int
    let expectedHours: Double
    let actualHours: Double
    var balance: Double { actualHours - expectedHours }

    var id: String { "\(year)-\(month)" }

    var monthName: String {
        Localization.standaloneMonthSymbols[month - 1]
    }
}

struct ProjectHours: Identifiable {
    let project: Project
    let hours: Double
    var id: PersistentIdentifier { project.persistentModelID }
}

/// Expected hours per day from the work schedule, Zurich public holidays and absences.
/// Build one per screen update — it precomputes the vacation allowance for every year.
struct WorkHoursCalculator {
    let absences: [Date: AbsenceEntry]
    let schedule: WorkSchedule
    let allowance: VacationAllowance

    private let holidays = HolidayCalendar.shared
    /// Vacation days (0.5/1) beyond the allowance, by day.
    private var uncredited: [Date: Double] = [:]
    private var budgets: [Int: VacationBudget] = [:]

    init(absences: [Date: AbsenceEntry], schedule: WorkSchedule = .standard,
         allowance: VacationAllowance = VacationAllowance()) {
        self.absences = absences
        self.schedule = schedule
        self.allowance = allowance
        computeAllowance()
    }

    // MARK: - Vacation allowance

    /// Walk each year's vacation days in date order; once the allowance (entitlement plus
    /// any carry-over) is used up, later days stop earning time credit. Every period —
    /// a day, a month or all-time — then sees the same per-day result.
    private mutating func computeAllowance() {
        var byYear: [Int: [(date: Date, days: Double)]] = [:]
        var holidaysByYear: [Int: [Date: Holiday]] = [:]
        for (date, entry) in absences where entry.category.rule == .vacation {
            let day = date.startOfDayZurich
            guard schedule.hours(on: day) > 0 else { continue }
            let year = day.zurichYear
            let yearHolidays = holidaysByYear[year] ?? {
                let loaded = holidays.holidays(inYear: year)
                holidaysByYear[year] = loaded
                return loaded
            }()
            let days: Double
            switch yearHolidays[day]?.type {
            case .fullDay: days = 0
            case .halfDay: days = 0.5
            case nil: days = entry.isHalfDay ? 0.5 : 1
            }
            if days > 0 { byYear[year, default: []].append((day, days)) }
        }

        let first = min(allowance.startYear, byYear.keys.min() ?? allowance.startYear)
        let last = max(allowance.startYear, byYear.keys.max() ?? allowance.startYear, Date().zurichYear + 1)
        var carry = 0.0
        for year in first...last {
            let carriedIn: Double
            if year == allowance.startYear { carriedIn = allowance.openingCarryOver }
            else if year > allowance.startYear && allowance.carryOver { carriedIn = carry }
            else { carriedIn = 0 }

            let available = allowance.entitlement + carriedIn
            var remaining = available
            var used = 0.0
            for item in (byYear[year] ?? []).sorted(by: { $0.date < $1.date }) {
                let credited = min(item.days, max(0, remaining))
                if item.days > credited { uncredited[item.date] = item.days - credited }
                remaining -= item.days
                used += item.days
            }
            budgets[year] = VacationBudget(entitlement: allowance.entitlement, carriedIn: carriedIn, used: used)
            carry = max(0, available - used)
        }
    }

    func vacationBudget(year: Int) -> VacationBudget {
        budgets[year] ?? VacationBudget(entitlement: allowance.entitlement, carriedIn: 0, used: 0)
    }

    // MARK: - Days

    /// Whether an absence can be recorded on `date` (a scheduled day that isn't a full holiday).
    func isAbsenceEligible(_ date: Date) -> Bool {
        let day = date.startOfDayZurich
        return schedule.hours(on: day) > 0 && holidays.holiday(on: day)?.type != .fullDay
    }

    /// Whether no absence-eligible day lies strictly between `after` and `before`.
    func hasNoEligibleDays(between after: Date, and before: Date) -> Bool {
        var cursor = after.startOfDayZurich.addingDays(1)
        let end = before.startOfDayZurich
        while cursor < end {
            if isAbsenceEligible(cursor) { return false }
            cursor = cursor.addingDays(1)
        }
        return true
    }

    private func classifyNormalized(day: Date, scheduled: Double, holiday: Holiday?) -> DaySummary {
        guard scheduled > 0, holiday?.type != .fullDay else {
            return DaySummary(date: day, scheduledHours: scheduled, expectedHours: 0, holiday: holiday,
                              absence: nil, absenceDays: 0, uncreditedDays: 0)
        }

        let base = holiday?.type == .halfDay ? scheduled / 2 : scheduled
        guard let entry = absences[day] else {
            return DaySummary(date: day, scheduledHours: scheduled, expectedHours: base, holiday: holiday,
                              absence: nil, absenceDays: 0, uncreditedDays: 0)
        }

        let days: Double = holiday?.type == .halfDay ? 0.5 : (entry.isHalfDay ? 0.5 : 1)
        let over = entry.category.rule == .vacation ? (uncredited[day] ?? 0) : 0
        let creditedDays: Double
        switch entry.category.rule {
        case .reduceHours: creditedDays = days
        case .vacation: creditedDays = days - over
        case .unchanged: creditedDays = 0
        }
        return DaySummary(date: day, scheduledHours: scheduled,
                          expectedHours: max(0, base - creditedDays * scheduled), holiday: holiday,
                          absence: entry, absenceDays: days, uncreditedDays: over)
    }

    func classify(date: Date) -> DaySummary {
        let day = date.startOfDayZurich
        let scheduled = schedule.hours(on: day)
        let holiday = holidays.holiday(on: day)
        return classifyNormalized(day: day, scheduled: scheduled, holiday: holiday)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        default: return 30
        }
    }

    /// Chronological day-walker from `from` through `to` (inclusive). Fetches each year's
    /// holiday table once, advances the active schedule period monotonically, and avoids
    /// redundant `Calendar` normalization/component calls.
    func walkDays(from: Date, through to: Date,
                  _ visit: (DaySummary, _ year: Int, _ month: Int, _ mondayWeekday: Int) -> Void) {
        var day = from.startOfDayZurich
        let end = to.startOfDayZurich
        guard day <= end else { return }

        let cal = Calendar.zurich
        let tz = TimeZone.zurich
        let parts = cal.dateComponents([.year, .month, .day, .weekday], from: day)
        var year = parts.year!
        var month = parts.month!
        var dayOfMonth = parts.day!
        var mondayWeekday = (parts.weekday! + 5) % 7
        var monthLength = Self.daysInMonth(year: year, month: month)
        var yearHolidays = holidays.holidays(inYear: year)

        let periods = schedule.periods
        var periodIndex = periods.lastIndex { $0.effectiveFrom <= day } ?? 0
        var nextPeriodStart: Date? = periodIndex + 1 < periods.count ? periods[periodIndex + 1].effectiveFrom : nil
        var nextDST = tz.nextDaylightSavingTimeTransition(after: day)

        while day <= end {
            while let next = nextPeriodStart, day >= next {
                periodIndex += 1
                nextPeriodStart = periodIndex + 1 < periods.count ? periods[periodIndex + 1].effectiveFrom : nil
            }
            let periodHours = periods[periodIndex].hours
            let scheduled = mondayWeekday < periodHours.count ? periodHours[mondayWeekday] : 0
            let holiday = yearHolidays[day]
            let summary = classifyNormalized(day: day, scheduled: scheduled, holiday: holiday)
            visit(summary, year, month, mondayWeekday)

            let candidate = day.addingTimeInterval(86_400)
            if let dst = nextDST, candidate >= dst {
                day = cal.date(byAdding: .day, value: 1, to: day)!
                nextDST = tz.nextDaylightSavingTimeTransition(after: day)
            } else {
                day = candidate
            }

            mondayWeekday = mondayWeekday == 6 ? 0 : mondayWeekday + 1
            dayOfMonth += 1
            if dayOfMonth > monthLength {
                dayOfMonth = 1
                month += 1
                if month > 12 {
                    month = 1
                    year += 1
                    if day <= end {
                        yearHolidays = holidays.holidays(inYear: year)
                    }
                }
                monthLength = Self.daysInMonth(year: year, month: month)
            }
        }
    }

    /// Accumulator for building a `PeriodSummary` during a `walkDays` pass.
    struct PeriodAccumulator {
        private var summary = PeriodSummary()
        private var totals: [String: CategoryTotal] = [:]

        mutating func add(_ result: DaySummary, worked: Double) {
            summary.expectedHours += result.expectedHours
            summary.actualHours += worked
            if result.expectedHours > 0 { summary.workingDays += 1 }
            if result.scheduledHours > 0 {
                if result.isFullDayHoliday { summary.holidayDays += 1 }
                if result.isHalfDayHoliday { summary.halfDayHolidays += 1 }
            }
            if let absence = result.absence {
                totals[absence.category.id, default: CategoryTotal(category: absence.category, days: 0)].days += result.absenceDays
                if absence.category.rule == .vacation { summary.vacationDays += result.absenceDays }
            }
        }

        func build() -> PeriodSummary {
            var finished = summary
            if !totals.isEmpty {
                finished.categoryTotals = totals.values.sorted { lhs, rhs in
                    switch (lhs.category.builtIn, rhs.category.builtIn) {
                    case let (l?, r?):
                        return AbsenceType.builtIns.firstIndex(of: l)! < AbsenceType.builtIns.firstIndex(of: r)!
                    case (.some, nil): return true
                    case (nil, .some): return false
                    case (nil, nil): return lhs.category.name.localizedStandardCompare(rhs.category.name) == .orderedAscending
                    }
                }
            }
            return finished
        }
    }

    /// A working day with nothing logged: work was expected, no time was entered and no
    /// full-day absence covers it. Full-day absences count as logged even when they grant
    /// no time credit (over the allowance, or "leave expected hours unchanged").
    func isMissingEntries(_ summary: DaySummary, hours: Double) -> Bool {
        summary.expectedHours > 0 && hours <= 0 && !(summary.absence != nil && summary.absenceDays >= 1)
    }

    /// Days in `from…to` (inclusive) with missing entries, most recent first.
    func missingEntryDays(from: Date, to: Date, hours: [Date: Double]) -> [Date] {
        guard from <= to else { return [] }
        var missing: [Date] = []
        walkDays(from: from, through: to) { result, _, _, _ in
            if isMissingEntries(result, hours: hours[result.date] ?? 0) {
                missing.append(result.date)
            }
        }
        return missing.reversed()
    }

    // MARK: - Periods

    /// Totals for `from…to` (inclusive). `hours` is worked hours per Zurich day.
    func periodSummary(from: Date, to: Date, hours: [Date: Double]) -> PeriodSummary {
        var acc = PeriodAccumulator()
        walkDays(from: from, through: to) { result, _, _, _ in
            acc.add(result, worked: hours[result.date] ?? 0)
        }
        return acc.build()
    }

    /// Monthly breakdown clamped to [startDate, endDate].
    /// Months entirely outside the range get 0/0. Partial months are clipped.
    func monthlyBreakdown(year: Int, hours: [Date: Double],
                          startDate: Date? = nil, endDate: Date? = nil) -> [MonthSummary] {
        let cal = Calendar.zurich
        var rangeStart = cal.zurichDate(year: year, month: 1, day: 1)
        var rangeEnd = cal.zurichDate(year: year, month: 12, day: 31)
        if let s = startDate?.startOfDayZurich { rangeStart = max(rangeStart, s) }
        if let e = endDate?.startOfDayZurich { rangeEnd = min(rangeEnd, e) }

        var expected = Array(repeating: 0.0, count: 12)
        var actual = Array(repeating: 0.0, count: 12)
        if rangeStart <= rangeEnd {
            walkDays(from: rangeStart, through: rangeEnd) { result, _, month, _ in
                expected[month - 1] += result.expectedHours
                actual[month - 1] += hours[result.date] ?? 0
            }
        }
        return (1...12).map { month in
            MonthSummary(year: year, month: month, expectedHours: expected[month - 1], actualHours: actual[month - 1])
        }
    }

    /// Hours per project in `from…to`, largest first. Grouped by project identity, so two
    /// projects with the same name stay separate.
    static func projectBreakdown(from: Date, to: Date, segments: [WorkSegment]) -> [ProjectHours] {
        let start = from.startOfDayZurich, end = to.startOfDayZurich
        var totals: [PersistentIdentifier: (project: Project, hours: Double)] = [:]
        for segment in segments {
            guard let project = segment.project else { continue }
            let day = segment.date.startOfDayZurich
            guard day >= start && day <= end else { continue }
            totals[project.persistentModelID, default: (project, 0)].hours += segment.durationHours
        }
        return totals.values
            .map { ProjectHours(project: $0.project, hours: $0.hours) }
            .sorted { $0.hours > $1.hours }
    }
}
