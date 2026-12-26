import AppKit
import ZNotesPlugins

/// Strip above the editor with the active tab's plugin buttons, toggles and dropdowns.
final class PluginToolbarView: NSView {
    static let height: CGFloat = 30
    private(set) var items: [PluginToolbarItem] = []
    var onRun: ((PluginToolbarItem, Int?) -> Void)?
    /// Shortcut of the item's command, if it has one.
    var shortcut: ((PluginToolbarItem) -> String?)?
    private var controls: [NSView] = []

    override var isFlipped: Bool { true }

    func update(_ items: [PluginToolbarItem]) {
        defer { updateToolTips() } // a command may get its shortcut after the item
        guard items != self.items else { return }
        self.items = items
        controls.forEach { $0.removeFromSuperview() }
        controls = []
        for (i, it) in items.enumerated() {
            let v: NSView
            switch it.kind {
            case .separator:
                let box = NSBox()
                box.boxType = .separator
                v = box
            case .dropdown:
                let p = NSPopUpButton(frame: .zero, pullsDown: false)
                // One by one: `addItems` drops the first of two options with the same title.
                for option in it.options { p.menu?.addItem(withTitle: option, action: nil, keyEquivalent: "") }
                show(it.selectedOption, of: it, in: p)
                p.controlSize = .small
                p.tag = i
                p.target = self
                p.action = #selector(choose(_:))
                p.isEnabled = it.isEnabled
                v = p
            case .button, .toggle:
                let b: NSButton
                if !it.symbol.isEmpty, let img = NSImage(systemSymbolName: it.symbol, accessibilityDescription: it.title) {
                    b = NSButton(image: img, target: self, action: #selector(click(_:)))
                } else {
                    b = NSButton(title: it.title, target: self, action: #selector(click(_:)))
                }
                b.bezelStyle = .texturedRounded
                b.controlSize = .small
                if it.kind == .toggle { b.setButtonType(.pushOnPushOff); b.state = it.isOn ? .on : .off }
                b.tag = i
                b.isEnabled = it.isEnabled
                b.setAccessibilityIdentifier("plugin-toolbar-\(it.pluginID)-\(it.id)")
                v = b
            }
            addSubview(v)
            controls.append(v)
        }
        needsLayout = true
    }

    /// While no option is chosen, the button has the title of the item.
    private func show(_ option: Int?, of item: PluginToolbarItem, in button: NSPopUpButton) {
        button.selectItem(at: option ?? -1)
        let cell = button.cell as? NSPopUpButtonCell
        cell?.usesItemFromMenu = option != nil
        if option == nil { cell?.menuItem = NSMenuItem(title: item.title, action: nil, keyEquivalent: "") }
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

    override func layout() {
        super.layout()
        var x: CGFloat = 6
        for v in controls {
            let w: CGFloat = (v is NSBox) ? 8 : max(28, v.fittingSize.width + 4)
            v.frame = NSRect(x: x, y: 3, width: w, height: bounds.height - 6)
            x += w + 4
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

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
}
