import Foundation

// `worktracker`: see CLI.swift. Lives in WorkTracker.app/Contents/Helpers; the installers
// link it into ~/.local/bin.

let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
let bundleID = CLIServer.bundleID(executable: executable, environment: ProcessInfo.processInfo.environment)
let appInfo = NSDictionary(contentsOf: executable.resolvingSymlinksInPath()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist"))
let cli = CLI(transport: CLITransport(bundleID: bundleID),
              version: appInfo?["CFBundleShortVersionString"] as? String ?? "dev")
exit(await cli.run(Array(CommandLine.arguments.dropFirst())))
