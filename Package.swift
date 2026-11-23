// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "WorkTracker",
    defaultLocalization: "en",
    // macOS 27 only — the UI targets the current Liquid Glass design language and
    // makes no attempt at backwards compatibility.
    platforms: [.macOS("27.0")],
    targets: [
        .executableTarget(
            name: "WorkTracker",
            path: "WorkTracker/Sources",
            resources: [
                .process("Resources")
            ]
        ),
        // `worktracker`, the command-line tool in WorkTracker.app/Contents/Helpers. It asks the
        // running app through its assistant server and never opens the database.
        .executableTarget(name: "WorkTrackerCLI", path: "WorkTracker/CLI"),
        .testTarget(name: "WorkTrackerTests", dependencies: ["WorkTracker", "WorkTrackerCLI"])
    ]
)
