import AppKit
import ZNotesCore

/// `NSWorkspace`-backed host for `ExternalTerminals`.
struct WorkspaceTerminalHost: ExternalTerminalHost {
    func applicationURL(bundleID: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }

    func openFolder(_ folder: URL, withApplicationAt app: URL) throws {
        // `open -a` semantics through LaunchServices: no Apple Events, so no "Automation" permission prompt.
        let sem = DispatchSemaphore(value: 0)
        var failure: Error?
        let cfg = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: cfg) { _, error in
            failure = error
            sem.signal()
        }
        // The completion runs on a background queue; do not block the main thread for long.
        _ = sem.wait(timeout: .now() + 5)
        if let failure { throw failure }
    }

    func run(executable: URL, arguments: [String]) throws {
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }
}

extension AppController {
    var terminalHost: ExternalTerminalHost { externalTerminalHostOverride ?? WorkspaceTerminalHost() }

    func openInExternalTerminal(folder: URL, in wc: MainWindowController?) {
        let id = settings.terminal.externalTerminal
        do {
            try ExternalTerminals.open(folder: folder, bundleID: id, host: terminalHost)
        } catch ExternalTerminalError.notInstalled(let name) {
            let a = NSAlert()
            a.messageText = L("\(name) не найден, выберите другой в Вид › Терминал › Внешний терминал",
                              "\(name) was not found. Choose another in View › Terminal › External Terminal")
            a.alertStyle = .warning
            a.addButton(withTitle: "OK")
            Alerts.present(id: "externalTerminalMissing", a)
        } catch ExternalTerminalError.unknown(let bundleID) {
            showError(L("Неизвестный внешний терминал «\(bundleID)». Выберите из списка в Вид › Терминал › Внешний терминал.",
                        "Unknown external terminal “\(bundleID)”. Choose one in View › Terminal › External Terminal."), in: wc)
        } catch ExternalTerminalError.failed(let name, let message) {
            showError(L("Не удалось открыть \(name): \(message)", "Could not open \(name): \(message)"), in: wc)
        } catch {
            showError(error.localizedDescription, in: wc)
        }
    }

    // MARK: Menus

    func updateTerminalMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let t = settings.terminal
        if menu.identifier == MenuIDs.terminalShell {
            let user = ShellResolver.userShell()
            let def = NSMenuItem(title: L("Системный (\(user))", "System (\(user))"), action: #selector(selectTerminalShell(_:)), keyEquivalent: "")
            def.target = self
            def.representedObject = ""
            def.state = t.shell == nil ? .on : .off
            menu.addItem(def)
            menu.addItem(.separator())
            for path in ShellResolver.installedShells() {
                let i = NSMenuItem(title: path, action: #selector(selectTerminalShell(_:)), keyEquivalent: "")
                i.target = self
                i.representedObject = path
                i.state = t.shell == path ? .on : .off
                menu.addItem(i)
            }
        } else if menu.identifier == MenuIDs.externalTerminal {
            let current = t.externalTerminal ?? TerminalSettings.defaultExternalTerminal
            for term in ExternalTerminals.installed(host: terminalHost) {
                let i = NSMenuItem(title: term.name, action: #selector(selectExternalTerminal(_:)), keyEquivalent: "")
                i.target = self
                i.representedObject = term.bundleID
                i.state = term.bundleID == current ? .on : .off
                menu.addItem(i)
            }
        }
    }

    @objc func selectTerminalShell(_ sender: Any?) {
        guard let path = (sender as? NSMenuItem)?.representedObject as? String else { return }
        writeTerminalSetting(["shell": path.isEmpty ? nil : path])
    }

    @objc func selectExternalTerminal(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? String else { return }
        writeTerminalSetting(["externalTerminal": id])
    }

    /// Writes `terminal.*` keys into settings.json without touching anything else, then reloads the settings.
    func writeTerminalSetting(_ keys: [String: Any?]) {
        do {
            try SettingsFile.update(section: "terminal", keys: keys)
            reloadSettings()
        } catch {
            reportSettingsWriteError(error)
        }
    }

    /// A settings.json write failed: an unparsable file is left as it is and the user is told; other errors are shown plainly.
    func reportSettingsWriteError(_ error: Error) {
        if case SettingsFile.UpdateError.notParsable(let why) = error {
            let a = NSAlert()
            a.messageText = L("settings.json не читается, файл не изменён", "settings.json cannot be parsed; the file was left unchanged")
            a.informativeText = why
            a.alertStyle = .warning
            a.addButton(withTitle: "OK")
            Alerts.present(id: "settingsParseError", a)
        } else {
            showError(error.localizedDescription, in: keyWindowController)
        }
    }

    // MARK: Quit

    /// Returns false if the user cancelled quitting because something is still running in a console.
    func confirmQuitWithRunningConsoleProcesses() -> Bool {
        let busy = Console.backend?.busyDescriptions() ?? []
        guard !busy.isEmpty else { return true }
        let a = NSAlert()
        a.messageText = L("В терминале идут процессы (\(busy.count)). Выйти?", "Processes are running in the terminal (\(busy.count)). Quit?")
        a.informativeText = busy.joined(separator: "\n") + "\n" + L("При выходе они будут завершены.", "They will be terminated on quit.")
        a.addButton(withTitle: L("Выйти", "Quit"))
        a.addButton(withTitle: L("Отмена", "Cancel"))
        return Alerts.present(id: "quitWithRunningProcesses", a) == .alertFirstButtonReturn
    }
}
