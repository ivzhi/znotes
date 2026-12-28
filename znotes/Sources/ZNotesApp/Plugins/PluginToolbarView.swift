import AppKit
import ZNotesCore
import ZNotesPluginABI
import ZNotesPlugins

/// Strip above the editor with the active tab's plugin buttons, toggles and dropdowns. A click leaves the keyboard focus
/// where it is. What does not fit is in the menu of the button `»`.
final class PluginToolbarView: NSView {
    static let height: CGFloat = 30
    private static let gap: CGFloat = 2 // as on the bar of the editor
    private static let margin: CGFloat = 6
    private static let overflowWidth: CGFloat = 28
    private(set) var items: [PluginToolbarItem] = []
    var onRun: ((PluginToolbarItem, Int?) -> Void)?
    /// Shortcut of the item's command, if it has one.
    var shortcut: ((PluginToolbarItem) -> String?)?
    private var controls: [NSView] = []
    private let overflowButton = ToolbarButton()
    /// How many leading items are on the strip.
    private var shownCount = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = L("Остальные кнопки", "More buttons")
        overflowButton.isBordered = false
        overflowButton.setButtonType(.momentaryChange)
        overflowButton.refusesFirstResponder = true
        overflowButton.image = NSImage(systemSymbolName: "chevron.right.2", accessibilityDescription: title)
        overflowButton.imagePosition = .imageOnly
        overflowButton.target = self
        overflowButton.action = #selector(showOverflow(_:))
        overflowButton.toolTip = title
        overflowButton.setAccessibilityLabel(title)
        overflowButton.isHidden = true
        addSubview(overflowButton)
        setAccessibilityRole(.toolbar)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func update(_ items: [PluginToolbarItem]) {
        defer { updateToolTips() } // a command may get its shortcut after the item
        guard items != self.items else { return }
        // `ZN_TB_STATE_TITLE_ONLY` stays: the width of the button depends on it.
        func withoutState(_ items: [PluginToolbarItem]) -> [PluginToolbarItem] {
            items.map { var i = $0; i.state &= UInt32(ZN_TB_STATE_TITLE_ONLY); return i }
        }
        // The buttons change their state while the user types and moves the cursor: the views stay.
        let same = withoutState(items) == withoutState(self.items)
        let old = self.items
        self.items = items
        if same {
            for (i, it) in items.enumerated() where it.state != old[i].state { showState(of: it, in: controls[i]) }
            return
        }
        controls.forEach { $0.removeFromSuperview() }
        controls = items.enumerated().map { i, it in
            let v = control(for: it, tag: i)
            showState(of: it, in: v)
            addSubview(v, positioned: .below, relativeTo: overflowButton)
            return v
        }
        needsLayout = true
    }

    private func control(for it: PluginToolbarItem, tag: Int) -> NSView {
        let name = it.title.isEmpty ? it.id : it.title
        switch it.kind {
        case .separator:
            let box = NSBox()
            box.boxType = .separator
            return box
        case .dropdown:
            let p = NSPopUpButton(frame: .zero, pullsDown: false)
            // One by one: `addItems` drops the first of two options with the same title.
            for option in it.options { p.menu?.addItem(withTitle: option, action: nil, keyEquivalent: "") }
            p.controlSize = .small
            p.tag = tag
            p.target = self
            p.action = #selector(choose(_:))
            p.refusesFirstResponder = true
            p.setAccessibilityLabel(name)
            p.setAccessibilityIdentifier("plugin-toolbar-\(it.pluginID)-\(it.id)")
            return p
        case .button, .toggle:
            let b: NSButton
            if !it.symbol.isEmpty, let img = NSImage(systemSymbolName: it.symbol, accessibilityDescription: name) {
                // As on the bar of the editor: whether it is pressed is seen without a border, too.
                b = ToolbarButton()
                b.image = img
                b.imagePosition = .imageOnly
                b.isBordered = false
                b.setButtonType(it.kind == .toggle ? .pushOnPushOff : .momentaryChange)
                b.target = self
                b.action = #selector(click(_:))
            } else {
                b = NSButton(title: it.title, target: self, action: #selector(click(_:)))
                b.bezelStyle = .texturedRounded
                if it.kind == .toggle { b.setButtonType(.pushOnPushOff) }
            }
            b.controlSize = .small
            b.refusesFirstResponder = true
            b.tag = tag
            b.setAccessibilityLabel(name)
            if it.kind == .toggle { b.setAccessibilityRole(.checkBox) }
            b.setAccessibilityIdentifier("plugin-toolbar-\(it.pluginID)-\(it.id)")
            return b
        }
    }

    private func showState(of it: PluginToolbarItem, in view: NSView) {
        switch view {
        case let p as NSPopUpButton:
            show(it.selectedOption, of: it, in: p)
            p.isEnabled = it.isEnabled
        case let b as NSButton:
            if it.kind == .toggle { b.state = it.isOn ? .on : .off }
            b.isEnabled = it.isEnabled
            b.needsDisplay = true
        default: break
        }
    }

    /// While no option is chosen, the button has the title of the item.
    private func show(_ option: Int?, of item: PluginToolbarItem, in button: NSPopUpButton) {
        let cell = button.cell as? NSPopUpButtonCell
        // Before the choice: that sets the item to draw only when it comes from the menu.
        cell?.usesItemFromMenu = option != nil
        button.selectItem(at: option ?? -1)
        if option == nil { cell?.menuItem = NSMenuItem(title: item.title, action: nil, keyEquivalent: "") }
        button.needsDisplay = true
    }

    private func updateToolTips() {
        for (it, v) in zip(items, controls) where it.kind != .separator {
            let name = it.title.isEmpty ? it.id : it.title
            let tip = shortcut?(it).map { "\(name) (\($0))" } ?? name
            if v.toolTip != tip { v.toolTip = tip }
        }
    }

    /// The button of an item (tests).
    func button(_ id: String) -> NSButton? {
        zip(items, controls).first { $0.0.id == id }?.1 as? NSButton
    }

    /// Items that are only in the menu of `»`.
    var hiddenIDs: [String] {
        layoutSubtreeIfNeeded()
        return items.dropFirst(shownCount).filter { $0.kind != .separator }.map(\.id)
    }

    // MARK: Layout

    private func width(of view: NSView) -> CGFloat {
        switch view {
        case is NSBox: 8
        case is ToolbarButton: Self.overflowWidth
        case let list as NSPopUpButton: Self.width(of: list, item: items[list.tag])
        default: max(28, view.fittingSize.width + 4)
        }
    }

    /// Room for the longest option and for the name: the buttons after the list stay in their places whatever is chosen.
    /// A list that never shows an option needs room for the name only.
    private static func width(of list: NSPopUpButton, item: PluginToolbarItem) -> CGFloat {
        let widest = NSPopUpButton(frame: .zero, pullsDown: false)
        widest.controlSize = list.controlSize
        widest.font = list.font
        // AppKit measures a list by its longest option.
        for title in (item.isTitleOnly ? [] : list.itemTitles) + [item.title] { widest.menu?.addItem(withTitle: title, action: nil, keyEquivalent: "") }
        return max(28, widest.fittingSize.width.rounded(.up))
    }

    override func layout() {
        super.layout()
        let widths = controls.map(width), room = bounds.width - 2 * Self.margin
        /// Of so many leading items, with `»` if some are left.
        func needed(_ count: Int) -> CGFloat {
            let all = widths.prefix(count) + (count < widths.count ? [Self.overflowWidth] : [])
            return all.reduce(0, +) + Self.gap * CGFloat(max(0, all.count - 1))
        }
        shownCount = (0...widths.count).last { needed($0) <= room } ?? 0
        // Nothing to separate from what is in the menu.
        while shownCount < items.count, shownCount > 0, items[shownCount - 1].kind == .separator { shownCount -= 1 }
        var x = Self.margin
        for (i, v) in controls.enumerated() {
            v.isHidden = i >= shownCount
            guard i < shownCount else { continue }
            v.frame = NSRect(x: x, y: 3, width: widths[i], height: bounds.height - 6)
            x += widths[i] + Self.gap
        }
        overflowButton.isHidden = shownCount == items.count
        overflowButton.frame = NSRect(x: x, y: 3, width: Self.overflowWidth, height: bounds.height - 6)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    // MARK: Actions

    @objc private func click(_ sender: NSButton) {
        guard items.indices.contains(sender.tag) else { return }
        let item = items[sender.tag]
        // NSButton flips itself on a click; whether the toggle is on is the plugin's decision (`update`).
        if item.kind == .toggle { sender.state = item.isOn ? .on : .off }
        onRun?(item, nil)
    }

    @objc private func choose(_ sender: NSPopUpButton) {
        guard items.indices.contains(sender.tag) else { return }
        let item = items[sender.tag], option = sender.indexOfSelectedItem
        // What is chosen is the plugin's decision, too.
        show(item.selectedOption, of: item, in: sender)
        onRun?(item, option)
    }

    @objc private func showOverflow(_ sender: NSButton) {
        overflowMenu().popUp(positioning: nil, at: NSPoint(x: sender.frame.minX, y: sender.frame.maxY + 2), in: self)
    }

    /// The items that did not fit. Made when it is opened, so the state is current.
    func overflowMenu() -> NSMenu {
        layoutSubtreeIfNeeded()
        let menu = NSMenu()
        menu.autoenablesItems = false
        for it in items.dropFirst(shownCount) {
            if it.kind == .separator {
                if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
                continue
            }
            let entry = ClosureMenuItem(title: it.title.isEmpty ? it.id : it.title) { [weak self] in self?.onRun?(it, nil) }
            entry.identifier = NSUserInterfaceItemIdentifier(it.id)
            entry.isEnabled = it.isEnabled
            entry.state = it.kind == .toggle && it.isOn ? .on : .off
            if it.kind == .dropdown {
                let options = NSMenu()
                options.autoenablesItems = false
                for (i, title) in it.options.enumerated() {
                    let option = ClosureMenuItem(title: title) { [weak self] in self?.onRun?(it, i) }
                    option.state = it.selectedOption == i ? .on : .off
                    option.isEnabled = it.isEnabled
                    options.addItem(option)
                }
                entry.submenu = options
            }
            menu.addItem(entry)
        }
        return menu
    }
}
