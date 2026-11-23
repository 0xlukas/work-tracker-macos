import Foundation
import Darwin

// `worktracker`: Work Tracker from the command line.
//
// The app is the only one that writes its SwiftData store, so the command doesn't open the
// database: it asks the running app through the assistant server (Settings ▸ Assistants),
// the same MCP tools Claude Code uses, so its numbers match the app's. It reads the
// server's port and key from the app's preferences; nothing needs setting up.

/// Where the app's assistant server is and whether it's on, from the app's preferences.
struct CLIServer: Equatable, Sendable {
    static let installedBundleID = "com.worktracker.app"
    static let defaultPort = 47615

    var bundleID: String
    var isEnabled: Bool
    var port: Int
    var token: String

    var endpoint: URL { URL(string: "http://127.0.0.1:\(port)/mcp")! }

    /// The keys `AssistantServer` keeps in the app's defaults.
    static func read(bundleID: String) -> CLIServer {
        let domain = bundleID as CFString
        CFPreferencesAppSynchronize(domain)
        func value(_ key: String) -> Any? { CFPreferencesCopyAppValue(key as CFString, domain) }
        let stored = (value("assistantServerPort") as? NSNumber)?.intValue ?? 0
        return CLIServer(bundleID: bundleID,
                         isEnabled: (value("assistantServerEnabled") as? NSNumber)?.boolValue ?? false,
                         port: (1024...65535).contains(stored) ? stored : defaultPort,
                         token: value("assistantServerToken") as? String ?? "")
    }

    /// The app this command belongs to: the one it's inside (`…/WorkTracker.app/Contents/
    /// Helpers/worktracker`, also through a symlink), so a test build's command talks to
    /// that test build. `WORKTRACKER_BUNDLE_ID` overrides it; otherwise the installed app.
    static func bundleID(executable: URL?, environment: [String: String]) -> String {
        if let id = environment["WORKTRACKER_BUNDLE_ID"], !id.isEmpty { return id }
        if let contents = executable?.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent(),
           contents.lastPathComponent == "Contents",
           let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")),
           let id = info["CFBundleIdentifier"] as? String {
            return id
        }
        return installedBundleID
    }
}

/// A command that can't be carried out; `code` is the exit status.
struct CLIError: Error, Equatable {
    var message: String
    var code: Int32 = 1
}

/// Which process listens on a port, and whether it's Work Tracker of the expected bundle.
/// The key only goes to the app it belongs to, never to whatever else took the port.
///
/// This guards against misdirection (another program on the port), not against a
/// malicious program of the same user: the key sits in the user's own defaults, so such
/// a program could read it directly.
enum CLIListener {
    enum Lookup: Equatable {
        /// PIDs listening where a connection to 127.0.0.1:port arrives.
        case listening([Int32])
        case nobody
        /// lsof couldn't be run or didn't finish in time.
        case failed(String)
    }

    /// TCP listeners on `127.0.0.1:port` or `*:port`, from lsof. Only processes of this
    /// user are visible, which is fine: Work Tracker runs as this user.
    static func lookup(port: Int, timeout: Duration) -> Lookup {
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpn"]
        let output = Pipe(), errors = Pipe()
        lsof.standardOutput = output
        lsof.standardError = errors
        let finished = DispatchSemaphore(value: 0)
        lsof.terminationHandler = { _ in finished.signal() }
        do { try lsof.run() } catch { return .failed("lsof couldn't run: \(error.localizedDescription)") }
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        // Wait first, so a stuck lsof can't hold the read up: its few lines for one port
        // fit in the pipe's buffer.
        guard finished.wait(timeout: .now() + max(seconds, 0.1)) == .success else {
            lsof.terminate()
            return .failed("lsof didn't finish in time")
        }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let problem = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return parse(text, port: port, status: lsof.terminationStatus, errors: problem)
    }

    /// lsof's `-Fpn` output: `p<pid>` then `n<address>` per socket. lsof exits with 1 and
    /// prints nothing when no socket matches.
    static func parse(_ output: String, port: Int, status: Int32, errors: String = "") -> Lookup {
        var pids: [Int32] = [], pid: Int32?
        for line in output.split(separator: "\n") {
            if line.hasPrefix("p") { pid = Int32(line.dropFirst()) }
            if line.hasPrefix("n"), let pid, ["127.0.0.1:\(port)", "*:\(port)"].contains(String(line.dropFirst())),
               !pids.contains(pid) {
                pids.append(pid)
            }
        }
        if !pids.isEmpty { return .listening(pids) }
        if status == 0 || (status == 1 && errors.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { return .nobody }
        return .failed("lsof failed (\(status)): \(errors.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    static func executable(pid: Int32) -> URL? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    /// The bundle ID of the app an executable belongs to (`X.app/Contents/MacOS/<name>`).
    static func bundleID(ofExecutable url: URL) -> String? {
        let contents = url.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents", contents.deletingLastPathComponent().pathExtension == "app",
              let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")) else { return nil }
        return info["CFBundleIdentifier"] as? String
    }

    enum Check: Equatable {
        case ok
        /// Nothing listens: the app isn't running.
        case nobody
        /// Another program has the port, or it couldn't be checked; the message says which.
        case refused(String)
    }

    static func check(port: Int, bundleID: String, timeout: Duration = .seconds(5)) -> Check {
        switch lookup(port: port, timeout: timeout) {
        case .nobody:
            return .nobody
        case .failed(let reason):
            return .refused("Couldn't check which program listens on port \(port) (\(reason)), so the command didn't send it the key.")
        case .listening(let pids):
            for pid in pids {
                let executable = executable(pid: pid)
                guard let executable, self.bundleID(ofExecutable: executable) == bundleID else {
                    return .refused("Port \(port) belongs to \(executable?.path ?? "process \(pid)"), not the Work Tracker this command belongs to (\(bundleID)), so the command didn't send it the key.")
                }
            }
            return .ok
        }
    }
}

/// Refuses redirects: the assistant server never sends one, and the key must not follow one.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// Sends one message to the app's assistant server, within one deadline that covers
/// finding the listener, connecting, the request and waiting between tries. It tries
/// again only while the message can't have reached the app (nobody listening, connection
/// refused, or a 401 from a key renewed meanwhile, which the server answers before
/// running anything). Once the message may have been sent, a timeout or a broken
/// connection reports that the outcome is unknown instead of sending it again.
struct CLITransport: Sendable {
    enum Answer: Equatable {
        case body(Data)
        /// A notification, accepted without an answer.
        case accepted
    }

    let bundleID: String
    var deadline: Duration = .seconds(20)
    var retryDelay: Duration = .milliseconds(500)
    var checkListener: @Sendable (_ port: Int, _ bundleID: String, _ timeout: Duration) -> CLIListener.Check = {
        CLIListener.check(port: $0, bundleID: $1, timeout: $2)
    }

    func send(_ body: Data) async throws -> Answer {
        let clock = ContinuousClock(), end = clock.now + deadline
        func remaining() -> Duration { end - clock.now }
        func waitOrGiveUp() async throws {
            guard remaining() > retryDelay else { throw CLIServer.notRunningError(bundleID) }
            try? await Task.sleep(for: retryDelay)
        }
        var keyRetries = 0
        while true {
            let server = CLIServer.read(bundleID: bundleID)
            guard server.isEnabled else { throw CLIServer.offError(bundleID) }
            guard !server.token.isEmpty else {
                throw CLIError(message: "Work Tracker has no assistant key yet: it makes one when the assistant server first starts. Open Work Tracker (open -b \(bundleID)) with Settings ▸ Assistants on, then try again.", code: 3)
            }
            switch checkListener(server.port, bundleID, remaining()) {
            case .ok: break
            case .refused(let message): throw CLIError(message: message, code: 3)
            case .nobody:
                try await waitOrGiveUp()
                continue
            }
            let budget = remaining()
            guard budget > .zero else { throw CLIServer.notRunningError(bundleID) }
            let seconds = Double(budget.components.seconds) + Double(budget.components.attoseconds) / 1e18

            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = seconds
            configuration.timeoutIntervalForResource = seconds
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            var request = URLRequest(url: server.endpoint, timeoutInterval: seconds)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(server.token)", forHTTPHeaderField: "Authorization")
            request.httpBody = body
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: request, delegate: NoRedirects())
            } catch let error as URLError where error.code == .cannotConnectToHost {
                // Refused: the app quit (or is restarting) since the check. Nothing was sent.
                try await waitOrGiveUp()
                continue
            } catch {
                throw CLIError(message: "Work Tracker's answer didn't arrive (\(error.localizedDescription)), so it's unknown whether the request was carried out. Check in Work Tracker (or with a read) before trying again.", code: 3)
            }
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200: return .body(data)
            case 202: return .accepted
            case 401 where keyRetries < 2 && remaining() > .milliseconds(200):
                // Refused before anything ran: the key was just renewed; read it again.
                keyRetries += 1
                try? await Task.sleep(for: .milliseconds(200))
            case 401: throw CLIError(message: "Work Tracker refused the key. Quit and reopen Work Tracker, then try again.", code: 3)
            case let status: throw CLIError(message: "Work Tracker answered with HTTP \(status).", code: 3)
            }
        }
    }
}

/// Calls the app's MCP tools over HTTP.
struct CLIClient: Sendable {
    let transport: CLITransport

    init(transport: CLITransport) { self.transport = transport }
    init(bundleID: String) { transport = CLITransport(bundleID: bundleID) }

    /// The tool's text (JSON, or Markdown for get_context). Throws its error message when
    /// the tool refuses.
    func call(_ tool: String, _ arguments: [String: Any] = [:]) async throws -> String {
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": tool, "arguments": arguments]]
        let response = try await send(message)
        if let error = response["error"] as? [String: Any] {
            throw CLIError(message: error["message"] as? String ?? "The app refused the request.")
        }
        let result = response["result"] as? [String: Any] ?? [:]
        let text = (result["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
        if result["isError"] as? Bool == true { throw CLIError(message: text) }
        return text
    }

    /// The tools' names and titles.
    func tools() async throws -> [(name: String, title: String, description: String)] {
        let response = try await send(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let tools = (response["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        return tools.map { ($0["name"] as? String ?? "", $0["title"] as? String ?? "", $0["description"] as? String ?? "") }
    }

    private func send(_ message: [String: Any]) async throws -> [String: Any] {
        guard case .body(let data) = try await transport.send(try JSONSerialization.data(withJSONObject: message)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CLIError(message: "Work Tracker's answer couldn't be read.")
        }
        return object
    }
}

/// `worktracker mcp`: an MCP server over stdio that passes every message to the app's
/// assistant server. Claude Code and Codex start it (scripts/connect-claude.sh), so their
/// settings hold no key: it reads the app's current key for every message, and New Key in
/// Settings ▸ Assistants doesn't lock them out. It never starts the app: when Work Tracker
/// isn't running, the assistant gets an error that says so.
struct CLIBridge: Sendable {
    let transport: CLITransport

    init(transport: CLITransport) { self.transport = transport }
    init(bundleID: String) { transport = CLITransport(bundleID: bundleID) }

    /// The answer to one line from the client, or nil when there's nothing to answer.
    func forward(_ line: String) async -> String? {
        let body = Data(line.utf8)
        guard (try? JSONSerialization.jsonObject(with: body)) != nil else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#
        }
        do {
            switch try await transport.send(body) {
            case .body(let data): return String(decoding: data, as: UTF8.self)
            case .accepted: return nil
            }
        } catch let error as CLIError {
            return failure(for: body, error.message)
        } catch {
            return failure(for: body, error.localizedDescription)
        }
    }

    /// A JSON-RPC error for each request in `body`; notifications get none.
    private func failure(for body: Data, _ message: String) -> String? {
        let object = try? JSONSerialization.jsonObject(with: body)
        let messages = (object as? [[String: Any]]) ?? (object as? [String: Any]).map { [$0] } ?? []
        let errors: [[String: Any]] = messages.compactMap { request in
            guard let id = request["id"], !(id is NSNull) else { return nil }
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32001, "message": message] as [String: Any]]
        }
        guard !errors.isEmpty else { return nil }
        let value: Any = object is [Any] ? errors : errors[0]
        return (try? JSONSerialization.data(withJSONObject: value)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Answers stdin line by line until it closes.
    func run() async {
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if let answer = await forward(line) {
                FileHandle.standardOutput.write(Data((answer + "\n").utf8))
            }
        }
    }
}

extension CLIServer {
    static func offError(_ bundleID: String) -> CLIError {
        CLIError(message: """
            Work Tracker's assistant server is off; the worktracker command reaches the app through it.
            Turn it on in Work Tracker ▸ Settings ▸ Assistants ▸ “Let AI assistants use Work Tracker”,
            then try again. It only listens on this Mac and needs a key, which the command reads
            from the app's settings\(bundleID == installedBundleID ? "" : " (\(bundleID))").
            """, code: 2)
    }

    static func notRunningError(_ bundleID: String) -> CLIError {
        CLIError(message: """
            Work Tracker isn't running (nothing answers on its assistant port). Start it, for example with
              open -b \(bundleID)
            and try again; the assistant server starts with the app.
            """, code: 3)
    }
}

/// Periods for `worktracker summary`, as the days they cover (Zurich time).
enum CLIPeriod {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Zurich")!
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }()

    static func day(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    /// `from`/`to` (YYYY-MM-DD) for: today, yesterday, week, last-week, month, last-month,
    /// year, last-year, YYYY, YYYY-MM, YYYY-MM-DD, or two days (`FROM TO` or `FROM..TO`).
    static func range(_ words: [String], now: Date = Date()) throws -> (from: String, to: String) {
        let words = words.count == 1 && words[0].contains("..")
            ? words[0].components(separatedBy: "..") : words
        if words.count == 2 {
            let from = try range([words[0]], now: now).from, to = try range([words[1]], now: now).to
            guard from <= to else { throw CLIError(message: "\(words[1]) is before \(words[0]).") }
            return (from, to)
        }
        guard words.count <= 1 else { throw CLIError(message: "Give one period, or two days.") }
        let word = words.first?.lowercased() ?? "today"
        let today = calendar.startOfDay(for: now)
        func start(of component: Calendar.Component, _ date: Date) -> Date { calendar.dateInterval(of: component, for: date)!.start }
        func span(_ component: Calendar.Component, back: Int) -> (String, String) {
            let date = calendar.date(byAdding: component, value: -back, to: today)!
            let interval = calendar.dateInterval(of: component, for: date)!
            return (day(interval.start), day(interval.end.addingTimeInterval(-1)))
        }
        switch word {
        case "today": return (day(today), day(today))
        case "yesterday": let date = calendar.date(byAdding: .day, value: -1, to: today)!; return (day(date), day(date))
        case "week", "this-week": return span(.weekOfYear, back: 0)
        case "last-week": return span(.weekOfYear, back: 1)
        case "month", "this-month": return span(.month, back: 0)
        case "last-month": return span(.month, back: 1)
        case "year", "this-year": return span(.year, back: 0)
        case "last-year": return span(.year, back: 1)
        default: break
        }
        let parts = word.split(separator: "-").map(String.init)
        guard (1...3).contains(parts.count), parts[0].count == 4, parts.dropFirst().allSatisfy({ $0.count == 2 }),
              let year = Int(parts[0]) else {
            throw CLIError(message: "'\(word)' isn't a period. Use today, yesterday, week, last-week, month, last-month, year, last-year, YYYY, YYYY-MM, YYYY-MM-DD, or FROM TO.")
        }
        let month = parts.count > 1 ? Int(parts[1]) : 1, dayOfMonth = parts.count > 2 ? Int(parts[2]) : 1
        guard let month, let dayOfMonth, (1...12).contains(month), (1...31).contains(dayOfMonth),
              let date = calendar.date(from: DateComponents(year: year, month: month, day: dayOfMonth)),
              calendar.component(.day, from: date) == dayOfMonth else {
            throw CLIError(message: "'\(word)' isn't a date.")
        }
        switch parts.count {
        case 1: let interval = calendar.dateInterval(of: .year, for: date)!; return (day(interval.start), day(interval.end.addingTimeInterval(-1)))
        case 2: let interval = calendar.dateInterval(of: .month, for: date)!; return (day(interval.start), day(interval.end.addingTimeInterval(-1)))
        default: return (day(date), day(date))
        }
    }
}

/// Turns the tools' JSON into short text for the terminal.
enum CLIText {
    static func object(_ text: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw CLIError(message: "Work Tracker's answer couldn't be read.")
        }
        return object
    }

    static func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }

    /// `7.5 h`, `-1.25 h`.
    static func hours(_ value: Any?, signed: Bool = false) -> String {
        let number = number(value)
        let text = number.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US_POSIX")))
        return (signed && number > 0 ? "+" : "") + text + " h"
    }

    static func days(_ value: Any?) -> String {
        let text = number(value).formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US_POSIX")))
        return text == "1" ? "1 day" : "\(text) days"
    }

    private static func table(_ rows: [[String]]) -> [String] {
        let widths = (0..<(rows.map(\.count).max() ?? 0)).map { column in rows.map { column < $0.count ? $0[column].count : 0 }.max() ?? 0 }
        return rows.map { row in
            row.enumerated().map { column, cell in
                column == 0 ? cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
                    : String(repeating: " ", count: widths[column] - cell.count) + cell
            }.joined(separator: "   ")
        }
    }

    static func status(_ overview: [String: Any]) -> String {
        var lines = ["\(overview["weekday"] as? String ?? "") \(overview["now"] as? String ?? "") (Zurich)", ""]
        var rows = [["", "worked", "expected", "balance"]]
        for (title, key) in [("Today", "today"), ("This week", "this_week"), ("This month", "this_month"), ("This year", "this_year_to_date")] {
            let totals = overview[key] as? [String: Any] ?? [:]
            rows.append([title, hours(totals["worked"]), hours(totals["expected"]), hours(totals["balance"], signed: true)])
        }
        lines += table(rows)
        lines += ["", "All-time balance: \(hours(overview["all_time_balance"], signed: true))"]
        let vacation = overview["vacation"] as? [String: Any] ?? [:]
        let available = number(vacation["entitlement_days"]) + number(vacation["carried_over_days"])
        lines.append("Vacation \(vacation["year"].map { "\($0)" } ?? ""): \(days(vacation["remaining_days"])) left of \(days(available)) (\(days(vacation["used_days"])) used)")
        let timer = overview["timer"] as? [String: Any] ?? [:]
        if timer["running"] as? Bool == true {
            lines.append("Timer: \(timer["project"] as? String ?? "?") since \(timer["started"] as? String ?? "?") (\(hours(timer["elapsed_hours"])))")
        } else {
            lines.append("Timer: off")
        }
        let missing = overview["days_without_entries"] as? [String: Any] ?? [:]
        let count = (missing["count"] as? NSNumber)?.intValue ?? 0
        if count > 0 {
            let recent = (missing["most_recent"] as? [String] ?? []).prefix(5).joined(separator: ", ")
            lines.append("Days without entries: \(count) (\(recent)\(count > 5 ? ", …" : ""))")
        }
        if let sync = overview["sync"] as? [String: Any], sync["enabled"] as? Bool == true {
            var line = "Sync: on" + ((sync["last_sync"] as? String).map { ", last \($0)" } ?? "")
            if let question = sync["paused_until_answered_in_app"] as? String { line += "; waiting for an answer in the app: \(question)" }
            if let error = sync["error"] as? String { line += "; \(error)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    static func summary(_ summary: [String: Any]) -> String {
        var lines = ["\(summary["from"] as? String ?? "") – \(summary["to"] as? String ?? "")"]
        if let note = summary["note"] as? String { lines.append(note) }
        guard summary["worked"] != nil else { return lines.joined(separator: "\n") }
        lines += ["",
                  "Worked     \(hours(summary["worked"]))",
                  "Expected   \(hours(summary["expected"]))",
                  "Balance    \(hours(summary["balance"], signed: true))",
                  "", "Working days: \(summary["working_days"] ?? 0), public holidays: \(summary["public_holidays"] ?? 0), half-day holidays: \(summary["half_day_holidays"] ?? 0)"]
        let absences = summary["absence_days"] as? [[String: Any]] ?? []
        if !absences.isEmpty {
            lines.append("Absences: " + absences.map { "\($0["category_name"] as? String ?? $0["category"] as? String ?? "") \(days($0["days"]))" }.joined(separator: ", "))
        }
        let projects = summary["projects"] as? [[String: Any]] ?? []
        if !projects.isEmpty {
            lines += ["", "Projects:"] + table(projects.map { ["  " + ($0["project"] as? String ?? "–"), hours($0["hours"])] })
        }
        for (key, label) in [("days", "date"), ("weeks", "week_of"), ("months", "month")] {
            guard let rows = summary[key] as? [[String: Any]], !rows.isEmpty else { continue }
            var table = [[label == "week_of" ? "week of" : label, "worked", "expected", "balance", ""]]
            table += rows.map { row in
                var notes: [String] = []
                if let holiday = row["holiday"] as? String { notes.append(holiday) }
                if let absence = row["absence"] as? [String: Any] { notes.append("\(absence["category_name"] as? String ?? absence["category"] as? String ?? "") \(days(absence["days"]))") }
                if row["missing_entries"] as? Bool == true { notes.append("no entries") }
                let date = (row[label] as? String ?? "") + ((row["weekday"] as? String).map { " " + $0.prefix(3) } ?? "")
                return [date, hours(row["worked"]), hours(row["expected"]), hours(row["balance"], signed: true), notes.joined(separator: ", ")]
            }
            lines += [""] + self.table(table).map { $0.trimmingCharacters(in: .whitespaces) }
        }
        return lines.joined(separator: "\n")
    }
}

/// The commands. Returns the exit status; writes to `output` and `errors`.
struct CLI: Sendable {
    var transport: CLITransport
    var version: String
    var now: @Sendable () -> Date = { Date() }
    var output: @Sendable (String) -> Void = { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) }
    var errors: @Sendable (String) -> Void = { FileHandle.standardError.write(Data("worktracker: \($0)\n".utf8)) }
    var readInput: @Sendable () -> String = { String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }

    var usage: String {
        """
        worktracker \(version): Work Tracker from the command line.

          worktracker status                    today, this week, month and year, balances, vacation, timer
          worktracker summary [PERIOD] [--by day|week|month] [--json]
                                                worked, expected and balance for a period (default: today);
                                                PERIOD: today, yesterday, week, last-week, month, last-month,
                                                year, last-year, YYYY, YYYY-MM, YYYY-MM-DD, or FROM TO
          worktracker export [-o FILE] [--json] [--days N]
                                                everything an AI assistant needs, as Markdown (or JSON):
                                                the same as File ▸ Copy for AI
          worktracker tools                     the app's assistant tools
          worktracker call TOOL [JSON|-]        call one tool with JSON arguments (- reads them from stdin)
          worktracker mcp                       MCP server over stdio for Claude Code, Codex, …, passing
                                                everything to the app (scripts/connect-claude.sh sets it up)

        It asks the running app (\(transport.bundleID)) through its assistant server, which
        must be on: Work Tracker ▸ Settings ▸ Assistants. It never opens the database itself.
        """
    }

    func run(_ arguments: [String]) async -> Int32 {
        do {
            try await execute(arguments)
            return 0
        } catch let error as CLIError {
            if !error.message.isEmpty { errors(error.message) }
            return error.code
        } catch {
            errors(error.localizedDescription)
            return 1
        }
    }

    private func execute(_ arguments: [String]) async throws {
        var arguments = arguments
        let command = arguments.isEmpty ? "help" : arguments.removeFirst()
        let client = CLIClient(transport: transport)
        switch command {
        case "status":
            try noMore(arguments)
            output(CLIText.status(try CLIText.object(try await client.call("get_overview"))))

        case "summary":
            var json = false, breakdown: String?, words: [String] = []
            while !arguments.isEmpty {
                let argument = arguments.removeFirst()
                switch argument {
                case "--json": json = true
                case "--by":
                    guard let value = arguments.first, ["day", "week", "month"].contains(value) else {
                        throw CLIError(message: "--by needs day, week or month.")
                    }
                    breakdown = arguments.removeFirst()
                default:
                    guard !argument.hasPrefix("-") || argument.dropFirst().first?.isNumber == true else {
                        throw CLIError(message: "unknown option \(argument)")
                    }
                    words.append(argument)
                }
            }
            let (from, to) = try CLIPeriod.range(words, now: now())
            var toolArguments: [String: Any] = ["from": from, "to": to]
            if let breakdown { toolArguments["breakdown"] = breakdown }
            let text = try await client.call("get_summary", toolArguments)
            output(json ? text : CLIText.summary(try CLIText.object(text)))

        case "export":
            var json = false, file: String?, days: Int?
            while !arguments.isEmpty {
                let argument = arguments.removeFirst()
                switch argument {
                case "--json": json = true
                case "-o", "--output":
                    guard !arguments.isEmpty else { throw CLIError(message: "-o needs a file.") }
                    file = arguments.removeFirst()
                case "--days":
                    guard let value = arguments.first.flatMap(Int.init), (1...400).contains(value) else {
                        throw CLIError(message: "--days needs a number from 1 to 400.")
                    }
                    arguments.removeFirst()
                    days = value
                default: throw CLIError(message: "unknown option \(argument)")
                }
            }
            var toolArguments: [String: Any] = ["format": json ? "json" : "markdown"]
            if let days { toolArguments["entry_days"] = days }
            var text = try await client.call("get_context", toolArguments)
            if json, let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data),
               let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                text = String(decoding: pretty, as: UTF8.self)
            }
            if let file {
                do { try (text.hasSuffix("\n") ? text : text + "\n").write(toFile: file, atomically: true, encoding: .utf8) }
                catch { throw CLIError(message: "can't write \(file): \(error.localizedDescription)") }
            } else {
                output(text.hasSuffix("\n") ? String(text.dropLast()) : text)
            }

        case "tools":
            try noMore(arguments)
            let tools = try await client.tools()
            let width = tools.map(\.name.count).max() ?? 0
            for tool in tools { output(tool.name.padding(toLength: width, withPad: " ", startingAt: 0) + "   " + tool.title) }

        case "call":
            guard !arguments.isEmpty else { throw CLIError(message: "usage: worktracker call TOOL [JSON|-]") }
            let tool = arguments.removeFirst()
            var toolArguments: [String: Any] = [:]
            if let json = arguments.first {
                arguments.removeFirst()
                let text = json == "-" ? readInput() : json
                guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                    throw CLIError(message: "the arguments must be a JSON object, e.g. '{\"from\": \"today\"}'")
                }
                toolArguments = object
            }
            try noMore(arguments)
            output(try await client.call(tool, toolArguments))

        case "mcp":
            try noMore(arguments)
            await CLIBridge(transport: transport).run()

        case "--version", "version":
            output(version)

        case "help", "--help", "-h":
            output(usage)

        default:
            errors("unknown command \(command)")
            output(usage)
            throw CLIError(message: "", code: 64)
        }
    }

    private func noMore(_ arguments: [String]) throws {
        if let extra = arguments.first { throw CLIError(message: "unexpected \(extra)", code: 64) }
    }
}
