import AppKit
import ZNotesCore

/// Text of the date calculator that depends on the interface language (the digits follow the region instead).
enum DateText {
    /// The date with the month as a word, so a mistake in the order of day and month is seen at once.
    static func long(_ date: CivilDate, order: DateInputStyle.Order) -> String {
        let months = [
            L("января", "January"), L("февраля", "February"), L("марта", "March"), L("апреля", "April"),
            L("мая", "May"), L("июня", "June"), L("июля", "July"), L("августа", "August"),
            L("сентября", "September"), L("октября", "October"), L("ноября", "November"), L("декабря", "December"),
        ]
        let month = months[date.month - 1]
        // Russian always puts the day first; English follows the region.
        if order == .monthDayYear {
            return L("\(date.day) \(month) \(date.year)", "\(month) \(date.day), \(date.year)")
        }
        return L("\(date.day) \(month) \(date.year)", "\(date.day) \(month) \(date.year)")
    }

    static func placeholder(_ style: DateInputStyle) -> String {
        style.arrange(day: L("дд", "dd", note: "day in the hint of a date field"), month: L("мм", "mm", note: "month in the hint of a date field"), year: L("гггг", "yyyy", note: "year in the hint of a date field"))
    }
}

/// Esc in a text field goes to the field's delegate, not up the responder chain: close the window here.
private func closeOnEscape(_ control: NSControl, _ sel: Selector) -> Bool {
    guard sel == #selector(NSResponder.cancelOperation(_:)) else { return false }
    control.window?.performClose(nil)
    return true
}

/// One date: a text field, a calendar button, a "Today" button and the recognised date (or the error) under them.
final class DateInputView: NSStackView, NSTextFieldDelegate {
    let field = NSTextField()
    let calendarButton = NSButton()
    let todayButton = NSButton()
    let noteLabel = NSTextField(labelWithString: "")
    private(set) var picker: NSDatePicker?
    private var popover: NSPopover?
    private let name: String
    private let style: DateInputStyle
    private let today: () -> CivilDate
    var onChange: (() -> Void)?

    /// Gregorian in GMT: only the year, month and day of the picker's value are used.
    private static let pickerCalendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "GMT")!
        return c
    }()

    var date: CivilDate? { style.parse(field.stringValue) }

    init(name: String, style: DateInputStyle, today: @escaping () -> CivilDate) {
        self.name = name
        self.style = style
        self.today = today
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 4

        let title = NSTextField(labelWithString: name)
        title.font = .boldSystemFont(ofSize: 12)
        field.placeholderString = DateText.placeholder(style)
        field.delegate = self
        field.usesSingleLineMode = true
        field.setAccessibilityLabel(name)
        field.widthAnchor.constraint(equalToConstant: 160).isActive = true
        calendarButton.image = NSImage(systemSymbolName: "calendar", accessibilityDescription: nil)
        calendarButton.bezelStyle = .rounded
        calendarButton.target = self
        calendarButton.action = #selector(showCalendar(_:))
        calendarButton.toolTip = L("Выбрать в календаре", "Pick in a calendar")
        calendarButton.setAccessibilityLabel(name + ": " + L("календарь", "calendar"))
        todayButton.title = L("Сегодня", "Today")
        todayButton.bezelStyle = .rounded
        todayButton.controlSize = .small
        todayButton.target = self
        todayButton.action = #selector(setToday(_:))
        todayButton.setAccessibilityLabel(name + ": " + L("сегодня", "today"))
        noteLabel.font = .systemFont(ofSize: 11)
        // The column keeps its width whatever the note says.
        widthAnchor.constraint(equalToConstant: 224).isActive = true

        let row = NSStackView(views: [field, calendarButton])
        row.spacing = 6
        [title, row, todayButton, noteLabel].forEach(addArrangedSubview)
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ date: CivilDate) {
        field.stringValue = style.format(date)
        update()
        onChange?()
    }

    /// The month in words, or why there is no date. An unfinished input is reported only after leaving the field.
    private func update(editing: Bool = false) {
        let empty = field.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        if let date {
            noteLabel.stringValue = DateText.long(date, order: style.order)
            noteLabel.textColor = .secondaryLabelColor
        } else if empty || editing && !style.isComplete(field.stringValue) {
            noteLabel.stringValue = " "
        } else {
            noteLabel.stringValue = L("⚠︎ Такой даты нет. Формат: ", "⚠︎ No such date. Format: ") + DateText.placeholder(style)
            noteLabel.textColor = .systemRed
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        update(editing: true)
        onChange?()
    }

    /// Leaving the field rewrites a recognised date in the region's form with a four-digit year.
    func controlTextDidEndEditing(_ obj: Notification) {
        if let date { field.stringValue = style.format(date) }
        update()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        closeOnEscape(control, sel)
    }

    @objc private func setToday(_ sender: Any?) { set(today()) }

    @objc private func showCalendar(_ sender: NSButton) {
        let picker = makePicker()
        let controller = NSViewController()
        let view = NSView()
        picker.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(picker)
        NSLayoutConstraint.activate([
            picker.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            picker.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            picker.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            picker.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
        ])
        controller.view = view
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
        self.popover = popover
    }

    /// The calendar, set to the field's date (or today).
    func makePicker() -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .clockAndCalendar
        picker.datePickerElements = .yearMonthDay
        picker.calendar = Self.pickerCalendar
        picker.timeZone = Self.pickerCalendar.timeZone
        let d = date ?? today()
        picker.dateValue = Self.pickerCalendar.date(from: DateComponents(year: d.year, month: d.month, day: d.day)) ?? Date()
        picker.target = self
        picker.action = #selector(picked(_:))
        picker.setAccessibilityLabel(name + ": " + L("календарь", "calendar"))
        self.picker = picker
        return picker
    }

    @objc private func picked(_ sender: NSDatePicker) {
        let c = Self.pickerCalendar.dateComponents([.year, .month, .day], from: sender.dateValue)
        guard let date = CivilDate(year: c.year!, month: c.month!, day: c.day!) else { return }
        set(date)
        // A click chooses the day; with the keyboard the calendar stays open until Esc.
        if NSApp.currentEvent?.type == .leftMouseUp || NSApp.currentEvent?.type == .leftMouseDown { popover?.close() }
    }
}

/// A result with its own "Copy" button. `value` is exactly what goes to the clipboard.
final class CopyRow: NSStackView {
    let label = NSTextField(labelWithString: "—")
    let copyButton = NSButton()
    private(set) var value: String?
    var pasteboard: NSPasteboard = .general

    init(title: String) {
        super.init(frame: .zero)
        spacing = 8
        let name = NSTextField(labelWithString: title)
        name.widthAnchor.constraint(equalToConstant: 50).isActive = true
        label.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        label.isSelectable = true
        label.setAccessibilityLabel(title)
        copyButton.title = L("Копировать", "Copy")
        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .small
        copyButton.target = self
        copyButton.action = #selector(copyValue(_:))
        copyButton.setAccessibilityLabel(L("Копировать", "Copy") + ": " + title)
        [name, label, copyButton].forEach(addArrangedSubview)
        show(nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ value: String?, note: String = "") {
        self.value = value
        label.stringValue = value.map { note.isEmpty ? $0 : "\($0)  (\(note))" } ?? "—"
        copyButton.isEnabled = value != nil
    }

    @objc private func copyValue(_ sender: Any?) {
        guard let value else { return }
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}

/// Date calculator (button bar and Search › Date Calculator): the difference between two dates, or a date plus or
/// minus years, months and days. One window per app; its fields live until the app quits. Not modal.
final class DateCalcWindowController: NSWindowController, NSTextFieldDelegate {
    private static var instance: DateCalcWindowController?

    @discardableResult
    static func show() -> DateCalcWindowController {
        let wc = instance ?? DateCalcWindowController(style: DateInputStyle(locale: .current))
        instance = wc
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        return wc
    }

    static var current: DateCalcWindowController? { instance }

    static func currentDay() -> CivilDate {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        return CivilDate(year: c.year!, month: c.month!, day: c.day!)!
    }

    let style: DateInputStyle
    let modeControl = NSSegmentedControl()
    let fromInput: DateInputView
    let toInput: DateInputView
    let inclusiveBox = NSButton(checkboxWithTitle: L("Включить первый и последний день", "Include the first and last day"),
                                target: nil, action: nil)
    let daysRow = CopyRow(title: L("Дни", "Days"))
    let hoursRow = CopyRow(title: L("Часы", "Hours"))
    let reversedLabel = NSTextField(labelWithString: L("«Дата от» позже «Даты до»", "“From” is later than “To”"))

    let startInput: DateInputView
    let operationControl = NSSegmentedControl()
    let yearsField = NSTextField()
    let monthsField = NSTextField()
    let daysField = NSTextField()
    let resultRow = CopyRow(title: L("Дата", "Date"))
    let resultNote = NSTextField(wrappingLabelWithString: " ")

    private var differencePane = NSStackView()
    private var shiftPane = NSStackView()

    init(style: DateInputStyle, today: @escaping () -> CivilDate = DateCalcWindowController.currentDay) {
        self.style = style
        fromInput = DateInputView(name: L("Дата от", "From", note: "the first date of a period"), style: style, today: today)
        toInput = DateInputView(name: L("Дата до", "To", note: "the last date of a period"), style: style, today: today)
        startInput = DateInputView(name: L("Начальная дата", "Start date"), style: style, today: today)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.title = L("Калькулятор дат", "Date Calculator")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        build()
        window.center()
        window.setFrameAutosaveName("znotes.dateCalc")
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Esc closes the window.
    @objc func cancel(_ sender: Any?) { window?.performClose(nil) }

    private func build() {
        guard let content = window?.contentView else { return }
        func segments(_ control: NSSegmentedControl, _ titles: [String], _ label: String) {
            control.segmentCount = titles.count
            control.trackingMode = .selectOne
            for (i, t) in titles.enumerated() { control.setLabel(t, forSegment: i) }
            control.selectedSegment = 0
            control.target = self
            control.action = #selector(changed(_:))
            control.setAccessibilityLabel(label)
        }
        segments(modeControl, [L("Разница дат", "Difference"), L("Прибавить или вычесть", "Add or Subtract")],
                 L("Режим", "Mode"))
        segments(operationControl, [L("Прибавить", "Add"), L("Вычесть", "Subtract")], L("Действие", "Operation"))
        for input in [fromInput, toInput, startInput] { input.onChange = { [weak self] in self?.recalculate() } }
        inclusiveBox.target = self
        inclusiveBox.action = #selector(changed(_:))
        reversedLabel.font = .systemFont(ofSize: 11)
        reversedLabel.textColor = .secondaryLabelColor
        resultNote.font = .systemFont(ofSize: 11)

        func column(_ views: [NSView]) -> NSStackView {
            let s = NSStackView(views: views)
            s.orientation = .vertical
            s.alignment = .leading
            s.spacing = 10
            return s
        }
        let dates = NSStackView(views: [fromInput, toInput])
        dates.alignment = .top
        dates.spacing = 20
        differencePane = column([dates, inclusiveBox, daysRow, hoursRow, reversedLabel])

        var amounts: [NSView] = []
        for (field, title) in [(yearsField, L("Годы", "Years")), (monthsField, L("Месяцы", "Months")), (daysField, L("Дни", "Days"))] {
            field.placeholderString = "0"
            field.delegate = self
            field.usesSingleLineMode = true
            field.setAccessibilityLabel(title)
            field.widthAnchor.constraint(equalToConstant: 70).isActive = true
            amounts.append(column([NSTextField(labelWithString: title), field]))
        }
        let amountRow = NSStackView(views: amounts)
        amountRow.spacing = 12
        shiftPane = column([startInput, operationControl, amountRow, resultRow, resultNote])

        let root = column([modeControl, differencePane, shiftPane])
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
            resultNote.widthAnchor.constraint(equalToConstant: 400),
        ])
        window?.autorecalculatesKeyViewLoop = true
        window?.initialFirstResponder = fromInput.field
        recalculate()
    }

    @objc private func changed(_ sender: Any?) { recalculate() }

    func controlTextDidChange(_ obj: Notification) { recalculate() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        closeOnEscape(control, sel)
    }

    /// Recomputes both modes from the fields and shows the chosen one.
    func recalculate() {
        differencePane.isHidden = modeControl.selectedSegment != 0
        shiftPane.isHidden = modeControl.selectedSegment != 1

        if let from = fromInput.date, let to = toInput.date {
            let d = DateDifference(from: from, to: to, inclusive: inclusiveBox.state == .on)
            daysRow.show(String(d.days))
            hoursRow.show(String(d.hours))
            reversedLabel.isHidden = !d.reversed
        } else {
            daysRow.show(nil)
            hoursRow.show(nil)
            reversedLabel.isHidden = true
        }
        showShifted()
    }

    private func showShifted() {
        func fail(_ message: String) {
            resultRow.show(nil)
            resultNote.stringValue = message
            resultNote.textColor = .systemRed
        }
        /// An empty field is zero; `nil` for anything but digits. A huge number is out of range, not an error.
        func amount(_ field: NSTextField) -> Int? {
            let s = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard s.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return s.isEmpty ? 0 : min(Int(s) ?? .max, CivilDate.amountLimit + 1)
        }
        guard let y = amount(yearsField), let m = amount(monthsField), let d = amount(daysField) else {
            return fail(L("⚠︎ Годы, месяцы и дни — целые числа от нуля.", "⚠︎ Years, months and days are whole numbers from zero."))
        }
        guard let start = startInput.date else {
            resultRow.show(nil)
            resultNote.stringValue = " "
            return
        }
        let sign = operationControl.selectedSegment == 1 ? -1 : 1
        guard let result = start.adding(years: sign * y, months: sign * m, days: sign * d) else {
            return fail(L("⚠︎ Результат вне лет 1–9999.", "⚠︎ The result is outside the years 1–9999."))
        }
        resultRow.show(style.format(result))
        resultNote.stringValue = DateText.long(result, order: style.order)
        resultNote.textColor = .secondaryLabelColor
    }
}
