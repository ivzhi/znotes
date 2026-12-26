import AppKit
import ZNotesCore

/// The menu behind one button over the tree: the order of files and the columns. The same in every window.
enum TreeViewOptions {
    static func menu(sort: TreeSort, columns: [TreeColumn], target: AnyObject, sortAction: Selector, columnAction: Selector) -> NSMenu {
        let menu = NSMenu()
        func section(_ title: String) {
            // Without an action the item is a title and cannot be chosen.
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        }
        func choice(_ title: String, _ action: Selector, _ value: String, _ on: Bool) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = value
            item.state = on ? .on : .off
        }
        section(L("Сортировать файлы", "Sort Files By"))
        for s in TreeSort.allCases { choice(title(s), sortAction, s.rawValue, s == sort) }
        menu.addItem(.separator())
        section(L("Колонки", "Columns"))
        for c in TreeColumn.allCases { choice(TreeColumns.title(c), columnAction, c.rawValue, columns.contains(c)) }
        return menu
    }

    static func title(_ sort: TreeSort) -> String {
        switch sort {
        case .name: L("По имени", "Name", context: "sort", note: "sort order of files in the folder tree")
        case .created: L("По дате создания", "Date Created", note: "sort order of files in the folder tree")
        case .modified: L("По дате изменения", "Date Modified", note: "sort order of files in the folder tree")
        case .size: L("По размеру", "Size", context: "sort", note: "sort order of files in the folder tree")
        }
    }
}

/// Titles, widths and texts of the columns.
enum TreeColumns {
    /// A column that would leave less to the name is not shown.
    static let minNameWidth: CGFloat = 100
    static var font: NSFont { .monospacedDigitSystemFont(ofSize: 11, weight: .regular) }

    static func title(_ column: TreeColumn) -> String {
        switch column {
        case .created: L("Создан", "Created", note: "column of the folder tree: date of creation of a file")
        case .modified: L("Изменён", "Modified", note: "column of the folder tree: date of the last change of a file")
        case .size: L("Размер", "Size", context: "column", note: "column of the folder tree: size of a file")
        }
    }

    /// Room for the title and for the longest usual value.
    static func width(_ column: TreeColumn, _ dates: TreeDateFormat) -> CGFloat { look(dates).widths[column]! }

    static func width(_ columns: [TreeColumn], _ dates: TreeDateFormat) -> CGFloat { columns.reduce(0) { $0 + width($1, dates) } }

    /// What a format of the dates needs, made when it is first used.
    private struct Look {
        let days: DateFormatter
        var widths: [TreeColumn: CGFloat] = [:]
    }
    nonisolated(unsafe) private static var looks: [TreeDateFormat: Look] = [:]

    private static func look(_ dates: TreeDateFormat) -> Look {
        if let look = looks[dates] { return look }
        // `Locale.current` has the format the user has set in macOS, `L10n.locale` only the region.
        var look = Look(days: dates.formatter(style: DateInputStyle(locale: .current), locale: L10n.locale))
        look.widths = measure(look.days)
        looks[dates] = look
        return look
    }

    private static func measure(_ days: DateFormatter) -> [TreeColumn: CGFloat] {
        let font = TreeColumns.font
        func measure(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        // Two digits for every part of a date, and a long size.
        let date = days.string(from: Date(timeIntervalSince1970: 1_798_000_000))
        let samples: [TreeColumn: String] = [.created: date, .modified: date, .size: sizeText(888_800_000)]
        return Dictionary(uniqueKeysWithValues: samples.map { column, sample in
            (column, (max(measure(sample), measure(title(column))) + 10).rounded(.up))
        })
    }

    /// Those of `columns` that leave the name enough room in a cell of this width; the right ones go first.
    static func fitting(_ columns: [TreeColumn], _ dates: TreeDateFormat, cellWidth: CGFloat) -> [TreeColumn] {
        var shown = columns
        // 26: the icon and the margin of the cell.
        while !shown.isEmpty, cellWidth - 26 - width(shown, dates) < minNameWidth { shown.removeLast() }
        return shown
    }

    /// A folder has no size of its own.
    static func text(_ column: TreeColumn, _ entry: FileEntry, _ dates: TreeDateFormat) -> String {
        switch column {
        case .created: entry.created.map { dateText(Date(timeIntervalSince1970: $0), dates) } ?? ""
        case .modified: entry.modified.map { dateText(Date(timeIntervalSince1970: $0), dates) } ?? ""
        case .size: entry.kind == .file ? sizeText(entry.size) : ""
        }
    }

    /// For the tooltip: the date with its time.
    static func fullText(_ column: TreeColumn, _ entry: FileEntry) -> String {
        guard column != .size, let seconds = column == .created ? entry.created : entry.modified else { return text(column, entry, .system) }
        return formatter(.medium, .short).string(from: Date(timeIntervalSince1970: seconds))
    }

    /// Today: the time, else the date.
    static func dateText(_ date: Date, _ dates: TreeDateFormat, now: Date = Date()) -> String {
        (Calendar.current.isDate(date, inSameDayAs: now) ? times : look(dates).days).string(from: date)
    }

    /// The date also when it is today.
    static func day(_ date: Date, _ dates: TreeDateFormat) -> String { look(dates).days.string(from: date) }

    static func sizeText(_ size: Int64) -> String { size.formatted(.byteCount(style: .file).locale(L10n.locale)) }

    private static func formatter(_ date: DateFormatter.Style, _ time: DateFormatter.Style) -> DateFormatter {
        let f = DateFormatter()
        f.locale = L10n.locale
        f.dateStyle = date
        f.timeStyle = time
        return f
    }
    private static let times = formatter(.none, .short)
}

/// The titles of the columns over the tree, above their values.
final class TreeColumnsHeader: NSView {
    static let height: CGFloat = 17
    var onChange: (() -> Void)?
    private(set) var labels: [NSTextField] = []
    private var columns: [TreeColumn] = []
    private var dates = TreeDateFormat.system
    /// Where the cells of the rows end.
    private var right: CGFloat = 0

    override var isFlipped: Bool { true }

    func show(_ columns: [TreeColumn], _ dates: TreeDateFormat, right: CGFloat) {
        guard columns != self.columns || dates != self.dates || right != self.right else { return }
        if columns != self.columns {
            labels.forEach { $0.removeFromSuperview() }
            labels = columns.map { column in
                let label = NSTextField(labelWithString: TreeColumns.title(column))
                label.font = .systemFont(ofSize: 10, weight: .medium)
                label.textColor = .secondaryLabelColor
                label.alignment = .right
                addSubview(label)
                return label
            }
        }
        let wasHidden = isHidden
        self.columns = columns
        self.dates = dates
        self.right = right
        isHidden = columns.isEmpty
        needsLayout = true
        if wasHidden != isHidden { onChange?() }
    }

    override func layout() {
        super.layout()
        var x = right - 5
        for (column, label) in zip(columns, labels).reversed() {
            let width = TreeColumns.width(column, dates), height = label.intrinsicContentSize.height
            label.frame = NSRect(x: x - width, y: ((bounds.height - height) / 2).rounded(), width: width, height: height)
            x -= width
        }
    }
}
