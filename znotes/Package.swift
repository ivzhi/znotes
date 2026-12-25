// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "znotes",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "znotes", targets: ["znotes"]),
        // For Swift plugins: protocol + helpers over the C ABI (docs/plugins/swift.md).
        .library(name: "ZNotesPluginKit", targets: ["ZNotesPluginKit"]),
        // Test plugin built as a real dylib (`swift build --product ZNTestPluginSwift`); tests dlopen it.
        .library(name: "ZNTestPluginSwift", type: .dynamic, targets: ["ZNTestPluginSwift"]),
    ],
    dependencies: [
        // Terminal emulator (MIT). Pinned: only ZNotesTerminal imports it.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.21.0"),
    ],
    targets: [
        // Platform-independent core: encodings, line endings, atomic files, session journal.
        // System ICU (libicucore, shipped with macOS, not copied into the app): regex error reasons and positions, plural rules.
        .systemLibrary(name: "CICU", path: "Sources/CICU"),
        .target(name: "ZNotesCore", dependencies: ["CICU"]),
        // Plugin ABI: znotes_plugin.h is the single source of truth for host, Rust SDK and Swift kit.
        .target(name: "ZNotesPluginABI"),
        // Which plugin was running when znotes crashed: crash-surviving mark + signal handler (C: async-signal-safe).
        .target(name: "ZNotesCrashGuard"),
        // Plugin host without AppKit: manifest, installation, loader, host function table, commands.
        .target(name: "ZNotesPlugins", dependencies: ["ZNotesCore", "ZNotesPluginABI", "ZNotesCrashGuard"]),
        // Text storage that shows TextKit a very long line as several paragraphs (Objective-C: see CSoftText.h).
        .target(name: "CSoftText"),
        // AppKit UI: window, in-window menu, tabs, editor, status bar, plugin manager.
        .target(name: "ZNotesApp", dependencies: ["ZNotesCore", "ZNotesTerminal", "ZNotesPlugins", "CSoftText"]),
        // Embedded terminal (PTY + SwiftTerm). The app sees it only through `ConsoleProviding` from ZNotesCore.
        .target(name: "ZNotesTerminal", dependencies: ["ZNotesCore", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .executableTarget(name: "znotes", dependencies: ["ZNotesApp"]),
        .target(name: "ZNotesPluginKit", dependencies: ["ZNotesPluginABI"]),
        .target(name: "ZNTestPluginSwift", dependencies: ["ZNotesPluginKit"], path: "Tests/Fixtures/ZNTestPluginSwift"),
        .testTarget(name: "ZNotesCoreTests", dependencies: ["ZNotesCore"]),
        // Terminal internals that need no window: signal dispositions, process probes, shell termination.
        .testTarget(name: "ZNotesTerminalTests", dependencies: ["ZNotesTerminal", "ZNotesCore"]),
        // Host side of plugins; C fixtures are compiled into dylibs by the tests and loaded with dlopen.
        .testTarget(name: "ZNotesPluginsTests", dependencies: ["ZNotesPlugins", "ZNotesCore", "ZNotesPluginABI", "ZNotesCrashGuard"]),
        // What the Swift kit passes to the host and makes of its events, with a host table of the tests.
        .testTarget(name: "ZNotesPluginKitTests", dependencies: ["ZNotesPluginKit"]),
        // The real AppKit editor (text view, block selection, find bar) driven without launching the app.
        .testTarget(name: "ZNotesAppTests", dependencies: ["ZNotesApp", "ZNotesCore", "ZNotesPlugins", "ZNotesPluginABI", "CSoftText"]),
        // Launches the built `znotes` binary, kills it with SIGKILL and checks session restore.
        .testTarget(name: "ZNotesE2ETests"),
    ]
)
