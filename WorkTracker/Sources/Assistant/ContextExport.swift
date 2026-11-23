import Foundation
import SwiftData

/// Everything an AI assistant needs to know about the user's working time, in one
/// document: what "Copy for AI", `worktracker export` and the `get_context` tool return.
///
/// It is put together from the assistant tools' own answers (`AssistantTools.call`), so it
/// shows the same numbers as the app and the other tools, with the same sync IDs. The
/// Markdown explains itself, for a model that knows nothing else about Work Tracker. It is
/// in English whatever the UI language, like the tools.
@MainActor
enum ContextExport {
    /// Days of time entries listed by default (today and the days before it).
    static let defaultEntryDays = 31

    /// The tools' answers the document is made of, as JSON-encodable values.
    static func data(_ tools: AssistantTools, entryDays: Int = defaultEntryDays) throws -> [String: Any] {
        let today = tools.now().startOfDayZurich
        let year = today.zurichYear
        let yearStart = Calendar.zurich.zurichDate(year: year, month: 1, day: 1)
        let nextYearEnd = Calendar.zurich.zurichDate(year: year + 1, month: 12, day: 31)
        func call(_ name: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
            try tools.call(name, ToolArguments(arguments)) as? [String: Any] ?? [:]
        }

        var data: [String: Any] = [
            "generated": ToolFormat.moment(tools.now()),
            "overview": try call("get_overview"),
            "settings": try call("get_settings"),
            "this_year_by_month": try call("get_summary", ["from": ToolFormat.day(yearStart), "to": ToolFormat.day(today),
                                                           "breakdown": "month"]),
            "vacation": try call("get_vacation", ["year": year]),
            "projects": try call("list_projects", ["include_archived": true]),
            "absence_categories": try call("list_absence_categories"),
            "absences": try call("list_absences", ["from": ToolFormat.day(yearStart), "to": ToolFormat.day(nextYearEnd)]),
            "entries": try call("list_entries", ["from": ToolFormat.day(today.addingDays(1 - entryDays)),
                                                 "to": ToolFormat.day(today), "limit": 2000]),
            "days_without_entries": try call("list_days_without_entries"),
        ]
        let nextYearVacation = try call("get_vacation", ["year": year + 1])
        if (nextYearVacation["days"] as? [Any])?.isEmpty == false { data["vacation_next_year"] = nextYearVacation }
        let holidays = (try call("list_holidays", ["year": year])["holidays"] as? [[String: Any]] ?? [])
            + (try call("list_holidays", ["year": year + 1])["holidays"] as? [[String: Any]] ?? [])
        data["upcoming_holidays"] = holidays.filter {
            ($0["date"] as? String ?? "") >= ToolFormat.day(today) && $0["on_a_working_day"] as? Bool == true
        }.prefix(8).map { $0 }
        data["absence_runs"] = try absenceRuns(tools, from: yearStart, through: nextYearEnd)
        if tools.preferences.callTrackingEnabled {
            // Aggregates only: callers are people (the user's clients and colleagues), and
            // topics are free text that can name them. The full call log stays behind the
            // Calls screen's explicit "Copy All Calls for AI".
            func aggregate(_ summary: [String: Any]) -> [String: Any] {
                summary.filter { !["callers", "topics"].contains($0.key) }
            }
            data["calls_this_month"] = aggregate(try call("get_call_summary", ["from": ToolFormat.day(today.startOfMonthZurich),
                                                                               "to": ToolFormat.day(today)]))
            data["calls_this_year"] = aggregate(try call("get_call_summary", ["from": ToolFormat.day(yearStart),
                                                                              "to": ToolFormat.day(today)]))
        }
        return data
    }

    /// Absences as runs of one category, by the rule the calendar export uses: days that
    /// can't take an absence (weekends, days without scheduled hours, full-day holidays)
    /// don't break a run, a scheduled Saturday or a half-day holiday without an absence
    /// does, and half days are runs of their own.
    private static func absenceRuns(_ tools: AssistantTools, from: Date, through to: Date) throws -> [[String: Any]] {
        let absences = try tools.context.fetch(FetchDescriptor<VacationDay>(sortBy: [SortDescriptor(\.date)]))
        let lookup = VacationDay.lookup(absences)
        let calculator = tools.preferences.calculator(absences: lookup)
        var runs: [[String: Any]] = []
        var current: (entry: AbsenceEntry, first: Date, last: Date, days: Double)?
        func close() {
            guard let current else { return }
            runs.append(["from": ToolFormat.day(current.first), "to": ToolFormat.day(current.last),
                         "category": current.entry.category.builtIn?.rawValue ?? current.entry.category.name,
                         "category_name": current.entry.category.name, "half_day": current.entry.isHalfDay,
                         "counted_days": ToolFormat.hours(current.days)])
        }
        for day in lookup.keys.sorted() where day >= from && day <= to && calculator.isAbsenceEligible(day) {
            let entry = lookup[day]!
            let counted = calculator.classify(date: day).absenceDays
            if let run = current, !entry.isHalfDay, !run.entry.isHalfDay, entry.category.id == run.entry.category.id,
               run.last.addingDays(1).daysThrough(day.addingDays(-1)).allSatisfy({ !calculator.isAbsenceEligible($0) }) {
                current?.last = day
                current?.days += counted
            } else {
                close()
                current = (entry, day, day, counted)
            }
        }
        close()
        return runs
    }

    static func markdown(_ tools: AssistantTools, entryDays: Int = defaultEntryDays) throws -> String {
        markdown(try data(tools, entryDays: entryDays))
    }

    static func json(_ tools: AssistantTools, entryDays: Int = defaultEntryDays) throws -> Data {
        try JSONSerialization.data(withJSONObject: try data(tools, entryDays: entryDays),
                                   options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    // MARK: - Markdown

    static func markdown(_ data: [String: Any]) -> String {
        let overview = dict(data["overview"]), settings = dict(data["settings"])
        var lines = [
            "# Work Tracker: working time",
            "",
            "Generated \(text(data["generated"])) (Europe/Zurich) from the user's Work Tracker app.",
            "",
            "## About this data",
            "",
            "- Working time is tracked against a Swiss (Zurich) work schedule. Expected hours come from the schedule (hours per weekday), Zurich public holidays and absences; **balance = worked − expected**, so a positive balance is overtime.",
            "- Hours are decimal (7.5 h = 7 h 30 min). Dates are YYYY-MM-DD, times HH:MM in Zurich time.",
            "- Nothing is expected before the tracking start. The all-time balance includes the opening balance (overtime from before tracking).",
            "- Absences: vacation uses the yearly allowance; days beyond the allowance get no time credit. Unpaid leave and custom \"reduce_hours\" categories reduce the expected hours without using vacation. Half days count half.",
            "- \"Days without entries\" are past working days with expected hours but neither time entries nor a full-day absence: probably forgotten.",
            "- IDs are Work Tracker's sync IDs. Work Tracker's MCP tools (update_entry, delete_entries, update_project, …) take them, so an assistant connected to the app can change exactly these records.",
            "- The numbers are computed by the app and exact: use them instead of recounting.",
        ]
        if data["calls_this_year"] != nil {
            lines.append("- Calls are logged by hand (who called, topic, department, a length block and who solved it). They are separate from working time and don't change any balance.")
        }

        // Balances
        lines += ["", "## Balances", "",
                  "Today is \(text(overview["weekday"])) \(String(text(overview["now"]).prefix(10))). Tracking since \(text(overview["tracking_start"])).", "",
                  row(["Period", "Worked", "Expected", "Balance"]), row(["---", "---:", "---:", "---:"])]
        for (title, key) in [("Today", "today"), ("This week", "this_week"), ("This month", "this_month"),
                             ("This year to date", "this_year_to_date")] {
            let totals = dict(overview[key])
            lines.append(row([title, hours(totals["worked"]), hours(totals["expected"]), signed(totals["balance"])]))
        }
        lines += ["",
                  "- **All-time balance: \(signed(overview["all_time_balance"]))** (opening balance \(signed(overview["opening_balance"])))",
                  "- Expected this year in total: \(hours(overview["this_year_expected_in_total"]))"]
        let timer = dict(overview["timer"])
        if timer["running"] as? Bool == true {
            lines.append("- Timer running for \(text(timer["project"])) since \(text(timer["started"])) (\(hours(timer["elapsed_hours"])) so far)")
        } else {
            lines.append("- Timer: not running")
        }
        let sync = dict(overview["sync"])
        if sync["enabled"] as? Bool == true {
            var line = "- Syncs with the user's other Macs" + (sync["last_sync"].map { ", last at \(text($0))" } ?? "")
            if let question = sync["paused_until_answered_in_app"] { line += "; paused until the user answers in the app: \(text(question))" }
            if let error = sync["error"] { line += "; error: \(text(error))" }
            lines.append(line)
        }

        // Months
        let months = dict(data["this_year_by_month"])["months"] as? [[String: Any]] ?? []
        if !months.isEmpty {
            lines += ["", "## This year by month", "", row(["Month", "Worked", "Expected", "Balance"]),
                      row(["---", "---:", "---:", "---:"])]
            lines += months.map { row([text($0["month"]), hours($0["worked"]), hours($0["expected"]), signed($0["balance"])]) }
        }

        // Schedule and settings
        lines += ["", "## Work schedule and settings", "",
                  row(["From", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun", "Week", "Workload"]),
                  row(["---"] + Array(repeating: "---:", count: 9))]
        for period in settings["schedule"] as? [[String: Any]] ?? [] {
            let days = (period["hours"] as? [Any] ?? []).map { number($0) }
            lines.append(row([text(period["effective_from"])] + days + [hours(period["weekly_hours"]), "\(number(period["workload_percent"]))%"]))
        }
        lines += ["",
                  "- Full-time week: \(hours(settings["full_time_weekly_hours"]))",
                  "- Tracking start: \(text(settings["tracking_start"])); opening balance \(signed(settings["opening_balance_hours"]))",
                  "- Vacation: \(number(settings["vacation_entitlement_days"])) days a year; unused days \(settings["carry_over_vacation"] as? Bool == true ? "carry over into the next year" : "don't carry over"); \(number(settings["opening_vacation_carry_over_days"])) days carried into the first tracked year",
                  "- Public holidays: canton of Zurich"]

        // Vacation
        for key in ["vacation", "vacation_next_year"] {
            let vacation = dict(data[key])
            guard !vacation.isEmpty else { continue }
            lines += ["", "## Vacation \(text(vacation["year"]))", "",
                      "- Entitlement \(days(vacation["entitlement_days"])) + carried over \(days(vacation["carried_over_days"])); used \(days(vacation["used_days"])); **remaining \(days(vacation["remaining_days"]))**"]
            let used = vacation["days"] as? [[String: Any]] ?? []
            if !used.isEmpty {
                let list = used.map { "\(text($0["date"]))\(number($0["days"]) == "0.5" ? " (half)" : "")\($0["over_allowance"] as? Bool == true ? " (over the allowance)" : "")" }
                lines.append("- Days: " + list.joined(separator: ", "))
            }
        }

        // Absences
        let runs = data["absence_runs"] as? [[String: Any]] ?? []
        lines += ["", "## Absences this year and next", ""]
        if runs.isEmpty {
            lines.append("None recorded.")
        } else {
            lines += ["Runs of absence days with the same category; days without work in between (weekends, days without scheduled hours, holidays) don't break a run. Half days are listed on their own.", "",
                      row(["From", "To", "Category", "Days counted"]), row(["---", "---", "---", "---:"])]
            lines += runs.map {
                row([text($0["from"]), text($0["to"]), text($0["category_name"]) + ($0["half_day"] as? Bool == true ? " (half day)" : ""),
                     number($0["counted_days"])])
            }
        }
        let categories = (dict(data["absence_categories"])["categories"] as? [[String: Any]] ?? []).filter { $0["built_in"] as? Bool == false }
        if !categories.isEmpty {
            lines += ["", "Custom absence categories:", ""]
            lines += categories.map { "- \(text($0["category"])) (rule \(text($0["rule"]))\($0["archived"] as? Bool == true ? ", archived" : ""); id \(text($0["category_id"])))" }
        }
        let holidays = data["upcoming_holidays"] as? [[String: Any]] ?? []
        if !holidays.isEmpty {
            lines += ["", "Upcoming public holidays on working days: " + holidays.map {
                "\(text($0["name"])) \(text($0["date"]))\($0["half_day"] as? Bool == true ? " (half day)" : "")"
            }.joined(separator: ", ")]
        }

        // Days without entries
        let missing = dict(data["days_without_entries"])
        let missingDays = missing["days"] as? [[String: Any]] ?? []
        lines += ["", "## Days without entries", ""]
        if missingDays.isEmpty {
            lines.append("None: every past working day has entries or an absence.")
        } else {
            lines.append("\(text(missing["count"])) days, most recent first: "
                         + missingDays.prefix(60).map { "\(text($0["date"])) (\(String(text($0["weekday"]).prefix(3))), \(hours($0["expected"])))" }.joined(separator: ", ")
                         + (missingDays.count > 60 ? ", …" : ""))
        }

        // Projects
        let projects = dict(data["projects"])["projects"] as? [[String: Any]] ?? []
        lines += ["", "## Projects", ""]
        if projects.isEmpty {
            lines.append("None yet.")
        } else {
            lines += [row(["Project", "Status", "Entries", "Hours", "Last worked", "ID"]), row(["---", "---", "---:", "---:", "---", "---"])]
            lines += projects.map {
                row([text($0["name"]), $0["archived"] as? Bool == true ? "archived" : ($0["timer_running"] as? Bool == true ? "active, timer running" : "active"),
                     text($0["entries"]), number($0["total_hours"]), text($0["last_worked"] ?? "–"), text($0["id"])])
            }
        }

        // Entries
        let entries = dict(data["entries"])
        let entryRows = entries["entries"] as? [[String: Any]] ?? []
        lines += ["", "## Time entries \(text(entries["from"])) to \(text(entries["to"]))", ""]
        if entryRows.isEmpty {
            lines.append("None in this period.")
        } else {
            lines += ["\(text(entries["count"])) entries, \(hours(entries["total_hours"])) in total.", "",
                      row(["Date", "Start", "End", "Hours", "Project", "Note", "ID"]),
                      row(["---", "---", "---", "---:", "---", "---", "---"])]
            lines += entryRows.map {
                row([text($0["date"]), text($0["start"]), text($0["end"]), number($0["hours"]), text($0["project"]),
                     text($0["note"] ?? ""), text($0["id"])])
            }
            if let note = entries["note"] { lines += ["", text(note)] }
        }

        // Calls
        if let year = data["calls_this_year"] as? [String: Any] {
            let month = dict(data["calls_this_month"])
            lines += ["", "## Calls", "",
                      "Lengths are blocks: short (under 15 min), medium (15 min to 1 h), long (over 1 h); estimated minutes count them as 7.5, 37.5 and 75. \"Solved by me\" counts the calls where the user solved the issue.", "",
                      row(["Period", "Calls", "Short", "Medium", "Long", "Solved by me", "Estimated time"]),
                      row(["---", "---:", "---:", "---:", "---:", "---:", "---:"])]
            for (title, summary) in [("This month", month), ("This year", year)] {
                lines.append(row([title, text(summary["calls"]), text(summary["short"]), text(summary["medium"]),
                                  text(summary["long"]), text(summary["solved_by_me"]), minutes(summary["estimated_minutes"])]))
            }
            let departments = (year["by_department"] as? [[String: Any]] ?? []).filter { $0["department"] is String }
            if !departments.isEmpty {
                lines += ["", "This year by department:", "", row(["Department", "Calls", "Solved by me", "Estimated time"]),
                          row(["---", "---:", "---:", "---:"])]
                lines += departments.map {
                    row([text($0["department"]), text($0["calls"]), text($0["solved_by_me"]), minutes($0["estimated_minutes"])])
                }
            }
            let known = year["departments"] as? [String] ?? []
            if !known.isEmpty { lines += ["", "Departments calls can be logged for: " + known.joined(separator: ", ")] }
            lines += ["", "Callers and topics are left out here, since they name people. The full call log is on the Calls screen (Copy All Calls for AI, which the user chooses explicitly)."]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Formatting

    private static func dict(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }

    private static func text(_ value: Any?) -> String {
        switch value {
        case nil, is NSNull: return "–"
        case let string as String: return string
        case let decimal as Decimal: return NSDecimalNumber(decimal: decimal).stringValue
        default: return "\(value!)"
        }
    }

    /// A number as JSON would show it (7.5, 8, -1.25).
    private static func number(_ value: Any?) -> String {
        switch value {
        case let decimal as Decimal: return NSDecimalNumber(decimal: decimal).stringValue
        case let number as NSNumber: return number.stringValue
        default: return text(value)
        }
    }

    private static func double(_ value: Any?) -> Double {
        switch value {
        case let decimal as Decimal: return NSDecimalNumber(decimal: decimal).doubleValue
        case let number as NSNumber: return number.doubleValue
        default: return 0
        }
    }

    private static func hours(_ value: Any?) -> String { "\(number(value)) h" }

    private static func signed(_ value: Any?) -> String {
        double(value) > 0 ? "+\(number(value)) h" : "\(number(value)) h"
    }

    private static func days(_ value: Any?) -> String {
        let text = number(value)
        return text == "1" ? "1 day" : "\(text) days"
    }

    private static func minutes(_ value: Any?) -> String {
        let total = double(value)
        return total < 60 ? "≈ \(Int(total.rounded())) min" : "≈ \(ToolFormat.hours(total / 60)) h"
    }

    /// A table row; pipes and line breaks in the text would break the table.
    private static func row(_ cells: [String]) -> String {
        "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|").components(separatedBy: .newlines).joined(separator: " ") }
            .joined(separator: " | ") + " |"
    }
}
