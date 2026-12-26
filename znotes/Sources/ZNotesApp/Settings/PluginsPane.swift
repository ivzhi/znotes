import AppKit
import ZNotesCore

extension SettingsSection {
    /// Plugins have their settings in the plugin manager.
    static var plugins: SettingsSection {
        SettingsSection(id: .plugins, title: L("Плагины", "Plugins")) { app in
            let text = NSTextField(wrappingLabelWithString: L("Плагины и их настройки — в отдельном окне.",
                                                              "Plugins and their settings are in a separate window."))
            text.preferredMaxLayoutWidth = 400
            let button = ActionButton(L("Управление плагинами…", "Manage Plugins…")) { [unowned app] in app.plugins?.showManager() }
            let stack = NSStackView(views: [text, button])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 12
            return SettingsPane(view: stack)
        }
    }
}

private final class ActionButton: NSButton {
    private let run: () -> Void

    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        action = #selector(clicked(_:))
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func clicked(_ sender: Any?) { run() }
}
