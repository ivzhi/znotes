import AppKit
import ZNotesCore

extension SettingsSection {
    static var terminal: SettingsSection {
        SettingsSection(id: .terminal, title: L("Терминал", "Terminal", note: "section of the settings window")) { app in
            let lines = TerminalSettings.scrollbackLimits
            return SettingsPane(rows: [
                ShellRow(app),
                ArgumentsRow(app),
                EnvironmentRow(app),
                NumberRow(app, "terminal.scrollbackLines", L("Строк прокрутки", "Scrollback lines"),
                          range: Double(lines.lowerBound)...Double(lines.upperBound), step: 1000, isWhole: true),
                CheckboxRow(app, "terminal.optionAsMeta", L("⌥ работает как Meta", "Use ⌥ as Meta")),
                CheckboxRow(app, "terminal.allowClipboardWrite", L("Разрешить запись в буфер обмена", "Allow writing to the clipboard"),
                            note: L("Программы в терминале смогут менять буфер обмена.",
                                    "Programs in the terminal will be able to change the clipboard.")),
                ExternalTerminalRow(app),
            ])
        }
    }
}

/// What is typed into these fields goes to the shell as it is: macOS must not correct or replace anything.
private final class CodeTextField: NSTextField {
    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        keepAsTyped(currentEditor())
        return true
    }
}

private final class CodeComboBox: NSComboBox {
    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        keepAsTyped(currentEditor())
        return true
    }
}

private func keepAsTyped(_ editor: NSText?) {
    guard let editor = editor as? NSTextView else { return }
    editor.isAutomaticQuoteSubstitutionEnabled = false
    editor.isAutomaticDashSubstitutionEnabled = false
    editor.isAutomaticTextReplacementEnabled = false
    editor.isAutomaticSpellingCorrectionEnabled = false
    editor.isAutomaticTextCompletionEnabled = false
    editor.isContinuousSpellCheckingEnabled = false
}

/// The path of the shell, typed or chosen from the installed ones; empty is the shell of the account.
final class ShellRow: TextRow, NSComboBoxDelegate {
    private let box: NSComboBox = CodeComboBox()

    init(_ app: AppController) {
        super.init(app, "terminal.shell", L("Shell", "Shell"), field: box)
        let system = ShellResolver.userShell()
        box.placeholderString = L("Системный (\(system))", "System (\(system))")
        box.addItems(withObjectValues: ShellResolver.installedShells())
        box.numberOfVisibleItems = 10
        box.completes = false
        box.widthAnchor.constraint(equalToConstant: Self.controlWidth).isActive = true
        box.delegate = self
    }

    override func input(_ text: String) -> Input {
        let path = text.trimmingCharacters(in: .whitespaces)
        if path.isEmpty { return .value(.null) }
        return Self.runs(path) ? .value(.string(path)) : .wrong(Self.wrongPath)
    }

    private static func runs(_ path: String) -> Bool { path.hasPrefix("/") && ShellResolver.defaultIsExecutable(path) }

    private static var wrongPath: String {
        L("Не сохранено. Введите полный путь к программе, которую можно запустить.",
          "Not saved. Enter the full path of a program that can be run.")
    }

    private static func notFound(_ path: String) -> String {
        L("Shell «\(path)» не найден, вкладка терминала не запустится.",
          "Shell “\(path)” was not found; a terminal tab will not start.")
    }

    /// A shell of the file that is not there stays, with a message.
    override func show(_ value: JSONValue, finished: Bool) {
        super.show(value, finished: finished)
        if !isRefused, let path = value.stringValue, !path.isEmpty, !Self.runs(path) { setMessage(Self.notFound(path)) }
    }

    /// A choice from the list counts at once. The text of the box changes after this call.
    func comboBoxSelectionDidChange(_ notification: Notification) {
        guard let path = box.objectValueOfSelectedItem as? String else { return }
        box.stringValue = path
        typed(box)
    }

    override func showEveryText() {
        super.showEveryText()
        refuse(Self.wrongPath)
        setMessage(Self.notFound("/usr/local/bin/fish")) // the longer one of the two
    }
}

/// Several lines in one field: Enter starts a new line, leaving the field writes them. A value that lines cannot show (a
/// line break inside an argument) is only shown.
class LinesRow: TextRow, NSTextFieldDelegate {
    private var height: NSLayoutConstraint!

    init(_ app: AppController, _ id: String, _ title: String, note: String) {
        let field = CodeTextField()
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        super.init(app, id, title, field: field, note: note)
        field.delegate = self
        field.widthAnchor.constraint(equalToConstant: Self.controlWidth).isActive = true
        height = field.heightAnchor.constraint(equalToConstant: 0)
        height.isActive = true
    }

    /// Does the text of a value lead back to it?
    private func canShow(_ value: JSONValue) -> Bool {
        if case .value(let back) = input(text(of: value)) { return back == value }
        return false
    }

    override func show(_ value: JSONValue, finished: Bool) {
        super.show(value, finished: finished)
        let editable = canShow(value)
        field.isEditable = editable
        field.isSelectable = true
        if !editable { setMessage(Self.onlyInFile) }
        fit()
    }

    private static var onlyInFile: String {
        L("Это значение нельзя показать по строкам, оно меняется в settings.json.",
          "This value cannot be shown line by line; change it in settings.json.")
    }

    /// Three lines or more: as high as the text.
    private func fit() {
        let font = field.font!
        let line = (font.ascender - font.descender + font.leading).rounded(.up)
        let text = field.currentEditor()?.string ?? field.stringValue
        let cell = NSTextFieldCell(textCell: text + " ") // a line break at the end starts a line too
        cell.font = font
        cell.wraps = true
        cell.isBezeled = true
        let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: Self.controlWidth, height: 100_000)).height
        height.constant = max(needed, 3 * line + 6).rounded(.up)
    }

    func controlTextDidChange(_ notification: Notification) { fit() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        textView.insertNewlineIgnoringFieldEditor(nil)
        return true
    }

    override func showEveryText() {
        super.showEveryText()
        setMessage(Self.onlyInFile)
    }
}

final class ArgumentsRow: LinesRow {
    init(_ app: AppController) {
        super.init(app, "terminal.shellArgs", L("Аргументы shell", "Shell arguments"),
                   note: L("Каждый аргумент — с новой строки.", "One argument on each line."))
    }

    override func text(of value: JSONValue) -> String {
        guard case .array(let arguments) = value else { return "" }
        return arguments.compactMap(\.stringValue).joined(separator: "\n")
    }

    override func input(_ text: String) -> Input { .value(.array(TerminalSettings.arguments(fromLines: text).map { .string($0) })) }
}

final class EnvironmentRow: LinesRow {
    init(_ app: AppController) {
        super.init(app, "terminal.env", L("Переменные окружения", "Environment variables"),
                   note: L("Каждая пара ИМЯ=значение — с новой строки.", "One NAME=value pair on each line."))
    }

    override func text(of value: JSONValue) -> String {
        guard case .object(let env) = value else { return "" }
        return TerminalSettings.lines(of: env.compactMapValues(\.stringValue))
    }

    override func input(_ text: String) -> Input {
        do {
            return .value(.object(try TerminalSettings.environment(fromLines: text).mapValues { .string($0) }))
        } catch TerminalSettings.EnvironmentLineError.twice(let name) {
            return .wrong(L("Не сохранено. Переменная «\(name)» указана дважды.", "Not saved. Variable “\(name)” is given twice."))
        } catch TerminalSettings.EnvironmentLineError.noName(let line) {
            return .wrong(Self.noName(line))
        } catch {
            return .wrong(error.localizedDescription)
        }
    }

    private static func noName(_ line: String) -> String {
        L("Не сохранено. Нужно ИМЯ=значение: «\(line)».", "Not saved. NAME=value is needed: “\(line)”.")
    }

    override func showEveryText() {
        super.showEveryText()
        refuse(Self.noName("EDITOR"))
    }
}

/// The installed terminals that znotes can open a folder in. Without a key it is Terminal.
final class ExternalTerminalRow: PopUpRow {
    private let installed: [ExternalTerminal]

    init(_ app: AppController) {
        installed = ExternalTerminals.installed(host: app.terminalHost)
        super.init(app, "terminal.externalTerminal", L("Внешний терминал", "External Terminal"), choices: [])
    }

    override func show(_ value: JSONValue, finished: Bool) {
        let current = value.stringValue ?? ""
        let standard = TerminalSettings.defaultExternalTerminal
        var choices: [Choice] = installed.map { (.string($0.bundleID), $0.name) }
        // The standard one is chosen by having no key; a file that names it keeps the name.
        if let i = installed.firstIndex(where: { $0.bundleID == standard }) {
            choices[i].value = current == standard ? value : .null
        } else {
            choices.insert((.null, ExternalTerminals.terminal(bundleID: standard)!.name), at: 0)
        }
        var missing: String?
        var selected = choices.firstIndex { $0.value == value }
        if selected == nil, current.isEmpty { selected = choices.firstIndex { $0.value == .null } }
        if selected == nil {
            let name = ExternalTerminals.terminal(bundleID: current)?.name ?? current
            missing = name
            selected = choices.count
            choices.append((value, L("\(name) (не найден)", "\(name) (not found)")))
        }
        fill(choices, selected: selected!)
        setMessage(missing.map(Self.notFound))
    }

    private static func notFound(_ name: String) -> String {
        L("Терминал «\(name)» не найден.", "Terminal “\(name)” was not found.")
    }

    override func showEveryText() {
        super.showEveryText()
        setMessage(Self.notFound(ExternalTerminals.all.map(\.name).max { $0.count < $1.count }!))
    }
}
