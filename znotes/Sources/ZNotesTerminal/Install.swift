import AppKit
import ZNotesCore

/// Registers the terminal backend. The only entry point of this module that the app calls.
public enum TerminalModule {
    public static func install() {
        Console.backend = ConsoleBackend(
            makePanel: { ConsolePanelController(context: $0) },
            terminateAll: { ConsoleRegistry.shared.terminateAll() },
            busyDescriptions: { ConsoleRegistry.shared.busyDescriptions() })
    }
}
