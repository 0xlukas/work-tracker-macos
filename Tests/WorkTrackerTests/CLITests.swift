import XCTest
import SwiftData
@testable import WorkTracker
@testable import WorkTrackerCLI

final class CLIPeriodTests: XCTestCase {
    /// Friday 23 October 2026, 15:00 in Zurich.
    private let now = Date(timeIntervalSince1970: 1_792_760_400)

    private func range(_ words: String...) throws -> String {
        let range = try CLIPeriod.range(words, now: now)
        return "\(range.from) \(range.to)"
    }

    func testPeriods() throws {
        XCTAssertEqual(CLIPeriod.day(now), "2026-10-23")
        XCTAssertEqual(try CLIPeriod.range([], now: now).from, "2026-10-23", "today by default")
        XCTAssertEqual(try range("yesterday"), "2026-10-22 2026-10-22")
        XCTAssertEqual(try range("week"), "2026-10-19 2026-10-25", "weeks start on Monday")
        XCTAssertEqual(try range("last-week"), "2026-10-12 2026-10-18")
        XCTAssertEqual(try range("month"), "2026-10-01 2026-10-31")
        XCTAssertEqual(try range("last-month"), "2026-09-01 2026-09-30")
        XCTAssertEqual(try range("year"), "2026-01-01 2026-12-31")
        XCTAssertEqual(try range("last-year"), "2025-01-01 2025-12-31")
        XCTAssertEqual(try range("2024"), "2024-01-01 2024-12-31")
        XCTAssertEqual(try range("2024-02"), "2024-02-01 2024-02-29")
        XCTAssertEqual(try range("2026-03-27"), "2026-03-27 2026-03-27")
        XCTAssertEqual(try range("2026-03", "2026-05"), "2026-03-01 2026-05-31")
        XCTAssertEqual(try range("2026-03-01..2026-03-10"), "2026-03-01 2026-03-10")
        XCTAssertThrowsError(try range("2026-02-30"))
        XCTAssertThrowsError(try range("soon"))
        XCTAssertThrowsError(try range("2026-05", "2026-03"))
        XCTAssertThrowsError(try range("a", "b", "c"))
    }

    func testBundleIDOfTheEnclosingApp() throws {
        let folder = try temporaryDirectory(self)
        let contents = folder.appendingPathComponent("Test.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("Helpers"), withIntermediateDirectories: true)
        try (["CFBundleIdentifier": "com.worktracker.app.test"] as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
        let tool = contents.appendingPathComponent("Helpers/worktracker")
        try Data().write(to: tool)
        let link = folder.appendingPathComponent("bin-worktracker")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tool)

        XCTAssertEqual(CLIServer.bundleID(executable: tool, environment: [:]), "com.worktracker.app.test")
        XCTAssertEqual(CLIServer.bundleID(executable: link, environment: [:]), "com.worktracker.app.test", "through the ~/.local/bin link")
        XCTAssertEqual(CLIServer.bundleID(executable: link, environment: ["WORKTRACKER_BUNDLE_ID": "com.example"]), "com.example")
        XCTAssertEqual(CLIServer.bundleID(executable: folder.appendingPathComponent("worktracker"), environment: [:]),
                       "com.worktracker.app", "outside an app: the installed app")
    }
}

/// A TCP socket on 127.0.0.1 that the kernel gave a free port, listening but never
/// answering: connections are accepted into the backlog and requests time out.
private final class SilentListener {
    let socket: Int32
    let port: Int

    init() throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && listen(socket, 8) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard bound else {
            Darwin.close(socket)
            throw XCTSkip("couldn't open a local socket")
        }
        self.socket = socket
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    /// A free port: bind, read it, close.
    static func freePort() throws -> Int {
        let listener = try SilentListener()
        listener.close()
        return listener.port
    }

    func close() { Darwin.close(socket) }
}

/// The command against a real assistant server, on a free port, with its own defaults
/// domain (never a real bundle ID). The listener is this test process, so the check that
/// it's Work Tracker is replaced, except where that check is the point.
@MainActor
final class CLIRoundTripTests: XCTestCase {
    private struct Running {
        let server: AssistantServer
        let context: ModelContext
        let domain: String
    }

    override func setUp() {
        executionTimeAllowance = 60
    }

    /// A defaults domain of this test, removed afterwards.
    private func domain() throws -> (String, UserDefaults) {
        let domain = "WorkTrackerCLITests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: domain) }
        return (domain, defaults)
    }

    private func start() async throws -> Running {
        let (domain, defaults) = try domain()
        defaults.set(try SilentListener.freePort(), forKey: "assistantServerPort")
        let container = try inMemoryContainer()
        let preferences = Preferences(defaults: defaults)
        preferences.trackingStartDate = Date().startOfDayZurich.addingDays(-3)
        let tools = AssistantTools(context: container.mainContext, preferences: preferences, timer: WorkTimer(defaults: defaults))
        let server = AssistantServer(defaults: defaults)
        server.start(handler: MCPHandler(tools: tools))
        server.setEnabled(true)
        addTeardownBlock { @MainActor in server.setEnabled(false) }
        for _ in 0..<100 where !server.isListening { try await Task.sleep(for: .milliseconds(20)) }
        guard server.isListening else {
            XCTFail("the test server isn't listening: \(server.errorMessage ?? "")")
            throw XCTSkip("no server")
        }
        // Keep the container alive as long as the context.
        objc_setAssociatedObject(container.mainContext, "container", container, .OBJC_ASSOCIATION_RETAIN)
        return Running(server: server, context: container.mainContext, domain: domain)
    }

    private func transport(_ domain: String, check: CLIListener.Check = .ok) -> CLITransport {
        CLITransport(bundleID: domain, deadline: .seconds(5), retryDelay: .milliseconds(100),
                     checkListener: { _, _, _ in check })
    }

    private func run(_ transport: CLITransport, _ arguments: String...) async -> (status: Int32, output: String, errors: String) {
        final class Sink: @unchecked Sendable { var output = "", errors = "" }
        let sink = Sink()
        let cli = CLI(transport: transport, version: "test", output: { sink.output += $0 + "\n" }, errors: { sink.errors += $0 + "\n" })
        let status = await cli.run(arguments)
        return (status, sink.output, sink.errors)
    }

    func testReadsTheServerFromTheAppsDefaultsAndCallsIt() async throws {
        let running = try await start()
        let project = Project(name: "Alpha")
        running.context.insert(project)
        let today = Date().startOfDayZurich
        running.context.insert(WorkSegment(date: today, startTime: today.addingTimeInterval(8 * 3600),
                                           endTime: today.addingTimeInterval(9.5 * 3600), project: project))
        try running.context.save()

        let server = CLIServer.read(bundleID: running.domain)
        XCTAssertEqual(server.port, Int(running.server.port))
        XCTAssertEqual(server.token, running.server.token)
        XCTAssertTrue(server.isEnabled)
        let transport = transport(running.domain)

        let status = await run(transport, "status")
        XCTAssertEqual(status.status, 0, status.errors)
        XCTAssertTrue(status.output.contains("Today"), status.output)
        XCTAssertTrue(status.output.contains("1.5 h"), status.output)

        let summary = await run(transport, "summary", "today", "--by", "day")
        XCTAssertEqual(summary.status, 0, summary.errors)
        XCTAssertTrue(summary.output.contains("Alpha"), summary.output)

        let export = await run(transport, "export")
        XCTAssertTrue(export.output.hasPrefix("# Work Tracker: working time"), export.output)
        let json = await run(transport, "export", "--json", "--days", "2")
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(json.output.utf8)) as? [String: Any])

        let call = await run(transport, "call", "list_projects", "{}")
        XCTAssertTrue(call.output.contains(#""name":"Alpha""#), call.output)
        let refused = await run(transport, "call", "list_entries", #"{"from": "soon"}"#)
        XCTAssertEqual(refused.status, 1)
        XCTAssertTrue(refused.errors.contains("isn't a date"), refused.errors)

        let tools = await run(transport, "tools")
        XCTAssertTrue(tools.output.contains("get_context"), tools.output)
    }

    func testBridgePassesMessagesThroughWithTheCurrentKey() async throws {
        let running = try await start()
        let bridge = CLIBridge(transport: transport(running.domain))
        let initializeAnswer = await bridge.forward(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        let initialize = try XCTUnwrap(initializeAnswer)
        XCTAssertTrue(initialize.contains(#""serverInfo""#), initialize)
        let notification = await bridge.forward(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertNil(notification, "notifications get no answer")
        let garbage = await bridge.forward("garbage")
        XCTAssertEqual(garbage, #"{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}"#)

        running.server.renewToken()
        let listAnswer = await bridge.forward(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let list = try XCTUnwrap(listAnswer)
        XCTAssertTrue(list.contains("get_context"), "a new key doesn't lock it out: \(list)")

        running.server.setEnabled(false)
        let offAnswer = await bridge.forward(#"[{"jsonrpc":"2.0","id":3,"method":"ping"},{"jsonrpc":"2.0","method":"x"}]"#)
        let off = try XCTUnwrap(offAnswer)
        let errors = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(off.utf8)) as? [[String: Any]])
        XCTAssertEqual(errors.count, 1, "one error per request in a batch")
        XCTAssertTrue(((errors[0]["error"] as? [String: Any])?["message"] as? String)?.contains("Settings ▸ Assistants") == true, off)
    }

    func testOnlySendsTheKeyToWorkTracker() async throws {
        let running = try await start()
        // The real check: this test process isn't a Work Tracker app.
        let check = CLIListener.check(port: Int(running.server.port), bundleID: running.domain)
        guard case .refused(let message) = check else { return XCTFail("\(check)") }
        XCTAssertTrue(message.contains("didn't send"), message)
        let refused = await run(CLITransport(bundleID: running.domain, deadline: .milliseconds(300)), "status")
        XCTAssertEqual(refused.status, 3)
        XCTAssertTrue(refused.errors.contains("didn't send it the key"), refused.errors)

        XCTAssertEqual(CLIListener.bundleID(ofExecutable: URL(fileURLWithPath: "/System/Applications/Calculator.app/Contents/MacOS/Calculator")),
                       "com.apple.calculator")
        XCTAssertNil(CLIListener.bundleID(ofExecutable: URL(fileURLWithPath: "/bin/sh")))
    }

    func testExplainsWhenTheServerIsOffOrNotRunning() async throws {
        let (off, offDefaults) = try domain()
        offDefaults.set(false, forKey: "assistantServerEnabled")
        let offRun = await run(transport(off), "status")
        XCTAssertEqual(offRun.status, 2)
        XCTAssertTrue(offRun.errors.contains("Settings ▸ Assistants"), offRun.errors)

        let (noKey, noKeyDefaults) = try domain()
        noKeyDefaults.set(true, forKey: "assistantServerEnabled")
        let noKeyRun = await run(transport(noKey), "status")
        XCTAssertEqual(noKeyRun.status, 3)
        XCTAssertTrue(noKeyRun.errors.contains("no assistant key yet"), noKeyRun.errors)

        // Nobody listens: retried until the deadline, then "isn't running", never started.
        let (closed, closedDefaults) = try domain()
        closedDefaults.set(true, forKey: "assistantServerEnabled")
        closedDefaults.set("key", forKey: "assistantServerToken")
        closedDefaults.set(try SilentListener.freePort(), forKey: "assistantServerPort")
        let started = ContinuousClock.now
        var closedTransport = transport(closed, check: .nobody)
        closedTransport.deadline = .milliseconds(600)
        let closedRun = await run(closedTransport, "status")
        XCTAssertEqual(closedRun.status, 3, closedRun.errors)
        XCTAssertTrue(closedRun.errors.contains("isn't running") && closedRun.errors.contains("open -b \(closed)"), closedRun.errors)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3), "within the deadline")

        let usage = await run(transport(off), "help")
        XCTAssertEqual(usage.status, 0)
        XCTAssertTrue(usage.output.contains("worktracker export"))
    }

    func testATimeoutIsReportedAsUnknownNotRetried() async throws {
        let silent = try SilentListener()
        defer { silent.close() }
        let (domain, defaults) = try domain()
        defaults.set(true, forKey: "assistantServerEnabled")
        defaults.set("key", forKey: "assistantServerToken")
        defaults.set(silent.port, forKey: "assistantServerPort")
        var transport = transport(domain)
        transport.deadline = .seconds(1)
        let started = ContinuousClock.now
        let result = await run(transport, "call", "log_call", #"{"caller": "X", "length": "short"}"#)
        XCTAssertEqual(result.status, 3)
        XCTAssertTrue(result.errors.contains("unknown whether the request was carried out"), result.errors)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4), "one deadline covers the request too")
    }

    /// The server reads the request and drops the connection without answering: the
    /// transport reports an unknown outcome and never sends the request again.
    func testADroppedResponseIsNotRetried() async throws {
        let server = try DroppingServer()
        defer { server.close() }
        let (domain, defaults) = try domain()
        defaults.set(true, forKey: "assistantServerEnabled")
        defaults.set("key", forKey: "assistantServerToken")
        defaults.set(server.port, forKey: "assistantServerPort")
        let result = await run(transport(domain), "call", "log_call", #"{"caller": "X", "length": "short"}"#)
        XCTAssertEqual(result.status, 3)
        XCTAssertTrue(result.errors.contains("unknown whether the request was carried out"), result.errors)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.requests, 1, "sent exactly once")
    }

    /// The real check accepts a listener inside an app bundle with the expected ID, and
    /// refuses the same listener for another ID.
    func testTheRealCheckAcceptsTheRightApp() async throws {
        let folder = try temporaryDirectory(self)
        let contents = folder.appendingPathComponent("Peer.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try (["CFBundleIdentifier": "com.worktracker.app.peertest"] as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
        // A tiny listener built for the test (copies of Apple's own tools don't run from
        // another path); the linker signs it ad hoc.
        let source = folder.appendingPathComponent("listener.c")
        try """
            #include <arpa/inet.h>
            #include <stdlib.h>
            #include <sys/socket.h>
            #include <unistd.h>
            int main(int argc, char **argv) {
                int s = socket(AF_INET, SOCK_STREAM, 0);
                struct sockaddr_in a = {0};
                a.sin_family = AF_INET;
                a.sin_addr.s_addr = inet_addr("127.0.0.1");
                a.sin_port = htons(atoi(argv[1]));
                if (bind(s, (struct sockaddr *)&a, sizeof a) || listen(s, 1)) return 1;
                sleep(30);
                return 0;
            }
            """.write(to: source, atomically: true, encoding: .utf8)
        let listener = contents.appendingPathComponent("MacOS/listener")
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        compile.arguments = ["-o", listener.path, source.path]
        try compile.run()
        compile.waitUntilExit()
        guard compile.terminationStatus == 0 else { throw XCTSkip("no C compiler") }
        let port = try SilentListener.freePort()
        let process = Process()
        process.executableURL = listener
        process.arguments = ["\(port)"]
        try process.run()
        addTeardownBlock { process.terminate() }
        var check = CLIListener.Check.nobody
        for _ in 0..<50 {
            check = CLIListener.check(port: port, bundleID: "com.worktracker.app.peertest")
            if check != .nobody { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(check, .ok)
        guard case .refused = CLIListener.check(port: port, bundleID: "com.worktracker.app") else {
            return XCTFail("another bundle ID is refused")
        }
    }

    func testParsesLsofForTheExactEndpoint() {
        XCTAssertEqual(CLIListener.parse("p12\nf7\nn*:47617\n", port: 47617, status: 0), .listening([12]))
        XCTAssertEqual(CLIListener.parse("p12\nf7\nn127.0.0.1:47617\np13\nf3\nn[::1]:47617\n", port: 47617, status: 0),
                       .listening([12]), "[::1] doesn't get connections to 127.0.0.1")
        XCTAssertEqual(CLIListener.parse("p12\nf7\nn10.0.0.2:47617\n", port: 47617, status: 0), .nobody)
        XCTAssertEqual(CLIListener.parse("", port: 47617, status: 1), .nobody, "lsof exits 1 when nothing matches")
        guard case .failed = CLIListener.parse("", port: 47617, status: 1, errors: "lsof: WARNING: can't stat") else {
            return XCTFail("an lsof error isn't 'nobody'")
        }
    }
}

/// A local HTTP server that reads one request per connection, counts it and closes the
/// connection without an answer.
private final class DroppingServer: @unchecked Sendable {
    private let listener: SilentListener
    private let lock = NSLock()
    private var count = 0
    var port: Int { listener.port }
    var requests: Int { lock.withLock { count } }

    init() throws {
        listener = try SilentListener()
        let socket = listener.socket
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(socket, nil, nil)
                guard client >= 0 else { return }
                var buffer = [UInt8](repeating: 0, count: 65_536)
                var received = Data()
                // Read the head and the body (Content-Length) before counting the request.
                while true {
                    let read = Darwin.read(client, &buffer, buffer.count)
                    guard read > 0 else { break }
                    received.append(contentsOf: buffer[0..<read])
                    if let head = received.range(of: Data("\r\n\r\n".utf8)) {
                        let text = String(decoding: received[..<head.lowerBound], as: UTF8.self).lowercased()
                        let length = text.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
                            .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                        if received.count - head.upperBound >= length { break }
                    }
                }
                self?.lock.withLock { self?.count += 1 }
                Darwin.close(client)
            }
        }
    }

    func close() { listener.close() }
}
