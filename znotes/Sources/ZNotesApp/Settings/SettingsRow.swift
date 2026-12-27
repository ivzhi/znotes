import AppKit
import ZNotesCore

/// One setting in the settings window: caption, control, "Reset", and below them when the change takes effect and what is
/// wrong. The controls show the value in effect; a change is written at once. Subclasses add the control.
class SettingsRow: NSObject {
    static let controlWidth: CGFloat = 270

    unowned let app: AppController
    let entry: SettingsCatalog.Entry
    let title: String
    /// In a list of settings of several sections or themes.
    var fullName: String { title }
    /// nil: the control has its own title.
    private(set) var caption: NSTextField?
    /// What stands in the column of the controls.
    let view: NSView
    /// The first one is found by the name of the setting and takes the focus back from "Reset".
    let controls: [NSControl]
    private(set) var note: NSTextField?
    let message = SettingsRow.smallText("", color: .systemRed)
    let resetButton = NSButton()

    /// `controls` are in `view`, or it is the only one. `namesControls` is off when they have names of their own.
    init(_ app: AppController, _ id: String, _ title: String, view: NSView, controls: [NSControl], hasCaption: Bool = true,
         namesControls: Bool = true, note: String? = nil) {
        (self.app, self.entry, self.title, self.view, self.controls) = (app, SettingsCatalog.entry(id)!, title, view, controls)
        super.init()
        controls[0].identifier = NSUserInterfaceItemIdentifier(id)
        if hasCaption {
            caption = NSTextField(labelWithString: title)
            caption?.alignment = .right
            for control in controls where namesControls && ((control as? NSButton)?.title.isEmpty != false || control is NSPopUpButton) {
                control.setAccessibilityLabel(title)
            }
        }
        let notes = [note, Self.text(entry.effect)].compactMap { $0 }
        if !notes.isEmpty { self.note = Self.smallText(notes.joined(separator: " "), color: .secondaryLabelColor) }
        message.isHidden = true
        resetButton.title = L("Сбросить", "Reset")
        resetButton.setAccessibilityLabel(L("Сбросить: \(title)", "Reset: \(title)"))
        resetButton.bezelStyle = .rounded
        resetButton.controlSize = .small
        resetButton.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        resetButton.target = self
        resetButton.action = #selector(reset(_:))
    }

    private static func text(_ effect: SettingsCatalog.Effect) -> String? {
        switch effect {
        case .atOnce: nil
        case .newTabs: L("Для новых вкладок.", "For new tabs.", note: "when a change of a setting takes effect")
        case .newFiles: L("Для новых и открываемых файлов.", "For new files and files you open.", note: "when a change of a setting takes effect")
        case .newWindows: L("Для новых окон.", "For new windows.", note: "when a change of a setting takes effect")
        case .nextUse: L("При следующем вызове.", "From the next use.", note: "when a change of a setting takes effect")
        case .restart: L("После перезапуска znotes.", "After a restart of znotes.", note: "when a change of a setting takes effect")
        }
    }

    private static func smallText(_ text: String, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = color
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.preferredMaxLayoutWidth = controlWidth
        return label
    }

    /// Shows the value in effect. A field the user is typing in keeps its text, unless it is `finished`.
    final func sync(_ json: JSONValue? = nil, finished: Bool = false) {
        let json = json ?? SettingsCatalog.json(app.settings)
        show(entry.value(in: json), finished: finished)
        let locked = app.settingsStore.isUnreadable
        for control in controls + [resetButton] where control.isEnabled == locked { control.isEnabled = !locked }
        let changed = entry.isChanged(in: json)
        if resetButton.isHidden == changed { resetButton.isHidden = !changed }
    }

    /// For subclasses.
    func show(_ value: JSONValue, finished: Bool) {}

    func write(_ value: JSONValue) { app.changeSettings([(entry.path, value)]) }

    /// The user has chosen this value.
    final func choose(_ value: JSONValue) {
        if value != entry.value(in: SettingsCatalog.json(app.settings)) { write(value) }
        sync(finished: true)
    }

    /// nil: nothing is wrong.
    final func setMessage(_ text: String?) {
        message.stringValue = text ?? ""
        message.isHidden = text == nil
        // Hiding the view alone would leave an empty row.
        (message.superview as? NSGridView)?.cell(for: message)?.row?.isHidden = text == nil
    }

    @objc private func reset(_ sender: Any?) {
        let window = view.window, hadFocus = window?.firstResponder === resetButton
        write(entry.defaultValue)
        sync(finished: true)
        if hadFocus { window?.makeFirstResponder(controls[0]) } // the button is gone
    }

    /// For tests of the texts: the longest a row can get.
    func showEveryText() {
        resetButton.isHidden = false
    }
}

final class CheckboxRow: SettingsRow {
    private let box: NSButton

    init(_ app: AppController, _ id: String, _ title: String, note: String? = nil) {
        box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        super.init(app, id, title, view: box, controls: [box], hasCaption: false, note: note)
        // A title longer than the column goes on in the next line.
        if box.intrinsicContentSize.width > Self.controlWidth, let cell = box.cell {
            cell.wraps = true
            cell.lineBreakMode = .byWordWrapping
            let height = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: Self.controlWidth, height: 1000)).height
            box.widthAnchor.constraint(equalToConstant: Self.controlWidth).isActive = true
            box.heightAnchor.constraint(equalToConstant: height.rounded(.up)).isActive = true
        }
        box.target = self
        box.action = #selector(clicked(_:))
    }

    override func show(_ value: JSONValue, finished: Bool) { box.state = value.boolValue == true ? .on : .off }

    @objc private func clicked(_ sender: Any?) { choose(.bool(box.state == .on)) }
}

/// Several checkboxes that make one list of words.
final class CheckboxListRow: SettingsRow {
    private let boxes: [(value: String, box: NSButton)]

    init(_ app: AppController, _ id: String, _ title: String, choices: [(value: String, title: String)]) {
        boxes = choices.map { ($0.value, NSButton(checkboxWithTitle: $0.title, target: nil, action: nil)) }
        let stack = NSStackView(views: boxes.map(\.box))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        super.init(app, id, title, view: stack, controls: boxes.map(\.box))
        for (_, box) in boxes {
            box.setAccessibilityHelp(title)
            box.target = self
            box.action = #selector(clicked(_:))
        }
    }

    override func show(_ value: JSONValue, finished: Bool) {
        guard case .array(let on) = value else { return }
        for (value, box) in boxes { box.state = on.contains(.string(value)) ? .on : .off }
    }

    @objc private func clicked(_ sender: Any?) { choose(.array(boxes.filter { $0.box.state == .on }.map { .string($0.value) })) }
}

class PopUpRow: SettingsRow {
    typealias Choice = (value: JSONValue, title: String)
    let popUp = NSPopUpButton()
    private let choices: [Choice]

    init(_ app: AppController, _ id: String, _ title: String, choices: [Choice], note: String? = nil) {
        self.choices = choices
        super.init(app, id, title, view: popUp, controls: [popUp], note: note)
        popUp.target = self
        popUp.action = #selector(chosen(_:))
        popUp.widthAnchor.constraint(equalToConstant: Self.controlWidth).isActive = true
    }

    override func show(_ value: JSONValue, finished: Bool) { fill(choices, selected: choices.firstIndex { $0.value == value } ?? 0) }

    final func fill(_ choices: [Choice], selected: Int) {
        let shown = popUp.itemArray.map { $0.representedObject as? JSONValue }
        if shown != choices.map(\.value) || popUp.itemTitles != choices.map(\.title) {
            popUp.removeAllItems()
            for choice in choices {
                // Not `addItem(withTitle:)`: it drops an earlier item with the same title.
                let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
                item.representedObject = choice.value
                popUp.menu?.addItem(item)
            }
        }
        popUp.selectItem(at: selected)
    }

    @objc private func chosen(_ sender: Any?) {
        if let value = popUp.selectedItem?.representedObject as? JSONValue { choose(value) }
    }
}

/// A setting typed into a field. It is written on Enter or when the field is left. Something wrong is not written: the field
/// keeps it, marked, until it is corrected or the setting changes in another way. Subclasses say what the text means.
class TextRow: SettingsRow {
    enum Input { case value(JSONValue), wrong(String) }

    let field: NSTextField
    /// What `show` has put into the field: any other text there was typed by the user.
    private var shown = ""
    /// The value in effect when the text in the field was refused.
    private var refusedOver: JSONValue?
    final var isRefused: Bool { refusedOver != nil }

    init(_ app: AppController, _ id: String, _ title: String, field: NSTextField, view: NSView? = nil, controls: [NSControl] = [],
         note: String? = nil) {
        self.field = field
        super.init(app, id, title, view: view ?? field, controls: [field] + controls, note: note)
        field.target = self
        field.action = #selector(typed(_:))
        field.cell?.sendsActionOnEndEditing = true
    }

    /// The text of a value.
    func text(of value: JSONValue) -> String { value.stringValue ?? "" }

    func input(_ text: String) -> Input { .value(.string(text)) }

    override func show(_ value: JSONValue, finished: Bool) {
        if refusedOver == value, !finished { return }
        refusedOver = nil
        field.textColor = .controlTextColor
        field.setAccessibilityHelp(nil)
        setMessage(nil)
        if !finished, let typed = field.currentEditor()?.string, typed != shown { return }
        shown = text(of: value)
        if field.stringValue != shown { field.stringValue = shown }
    }

    @objc final func typed(_ sender: Any?) {
        guard field.stringValue != shown, !app.settingsStore.isUnreadable else { return sync(finished: true) }
        switch input(field.stringValue) {
        case .value(let value): choose(value)
        case .wrong(let why): refuse(why)
        }
    }

    final func refuse(_ why: String) {
        refusedOver = entry.value(in: SettingsCatalog.json(app.settings))
        field.textColor = .systemRed
        field.setAccessibilityHelp(why)
        setMessage(why)
    }
}

/// A number with its limits.
final class NumberRow: TextRow {
    let stepper = NSStepper()
    private let range: ClosedRange<Double>
    private let isWhole: Bool
    /// The setting may be empty; then this is used.
    private let valueWhenEmpty: ((AppSettings) -> Double)?

    init(_ app: AppController, _ id: String, _ title: String, range: ClosedRange<Double>, step: Double = 1, isWhole: Bool,
         valueWhenEmpty: ((AppSettings) -> Double)? = nil, note: String? = nil) {
        (self.range, self.isWhole, self.valueWhenEmpty) = (range, isWhole, valueWhenEmpty)
        let field = NSTextField()
        let limits = NSTextField(labelWithString: "\(Self.format(range.lowerBound))–\(Self.format(range.upperBound))")
        limits.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [field, stepper, limits])
        stack.spacing = 4
        super.init(app, id, title, field: field, view: stack, controls: [stepper], note: note)
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 60).isActive = true
        stepper.minValue = range.lowerBound
        stepper.maxValue = range.upperBound
        stepper.increment = step
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(stepped(_:))
    }

    private static func format(_ n: Double) -> String {
        Int(exactly: n).map(String.init) ?? String(n).replacingOccurrences(of: ".", with: L10n.locale.decimalSeparator ?? ".")
    }

    override func text(of value: JSONValue) -> String { value.doubleValue.map(Self.format) ?? "" }

    override func show(_ value: JSONValue, finished: Bool) {
        let whenEmpty = valueWhenEmpty?(app.settings)
        stepper.doubleValue = value.doubleValue ?? whenEmpty ?? range.lowerBound
        field.placeholderString = whenEmpty.map(Self.format)
        super.show(value, finished: finished)
    }

    /// Both `13,5` and `13.5`, whatever the language is. A whole number is digits only: `1,000` is not one.
    override func input(_ text: String) -> Input {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.isEmpty, valueWhenEmpty != nil { return .value(.null) }
        let n = isWhole && !text.allSatisfy({ ("0"..."9").contains($0) }) ? nil : Double(text.replacingOccurrences(of: ",", with: "."))
        guard let n, range.contains(n) else { return .wrong(wrongNumber) }
        return .value(.number(n))
    }

    private var wrongNumber: String {
        let (low, high) = (Self.format(range.lowerBound), Self.format(range.upperBound))
        return isWhole
            ? L("Не сохранено. Введите целое число от \(low) до \(high).", "Not saved. Enter a whole number from \(low) to \(high).")
            : L("Не сохранено. Введите число от \(low) до \(high).", "Not saved. Enter a number from \(low) to \(high).")
    }

    @objc private func stepped(_ sender: Any?) { choose(.number(stepper.doubleValue)) }

    override func showEveryText() {
        super.showEveryText()
        refuse(wrongNumber)
    }
}
