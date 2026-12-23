import AppKit
import ZNotesCore

/// The active task owns the runner, but never keeps a closed tab alive.
@MainActor
final class TextCommandRunner {
    private static let runners = NSMapTable<Document, TextCommandRunner>.weakToWeakObjects()

    static func shared(for document: Document) -> TextCommandRunner {
        if let runner = runners.object(forKey: document) { return runner }
        let runner = TextCommandRunner(document: document)
        runners.setObject(runner, forKey: document)
        return runner
    }

    private weak var document: Document?
    private var progress: NSView?
    private var generation = 0
    private var cancelWorker: (() -> Void)?
    private let choose: @MainActor (NSAlert, NSWindow) async -> NSApplication.ModalResponse
    private let report: @MainActor (NSWindow, String) -> Void

    init(
        document: Document,
        choose: @escaping @MainActor (NSAlert, NSWindow) async -> NSApplication.ModalResponse = { alert, window in
            await alert.beginSheetModal(for: window)
        },
        report: @escaping @MainActor (NSWindow, String) -> Void = { window, message in
            let alert = NSAlert()
            alert.messageText = message
            alert.beginSheetModal(for: window)
        }
    ) {
        self.document = document
        self.report = report
        self.choose = choose
    }

    @discardableResult
    func run(
        ranges: [NSRange],
        actionName: String,
        work: @escaping @Sendable (String) throws -> String,
        failure: @escaping (Error) -> String
    ) -> Task<Void, Never> {
        guard let document, let view = document.editor?.textView else { return Task {} }
        cancel()
        let invocation = generation
        let version = document.contentVersion
        let snapshot = view.string
        let worker = Task.detached(priority: .userInitiated) {
            let source = snapshot as NSString
            let edits = try ranges.map { range in
                try Task.checkCancellation()
                let result = try work(source.substring(with: range))
                return TextEdit(range, TextCodec.normalizeLineEndings(result))
            }
            return (edits, try LongLineGuard.evaluate(text: snapshot, edits: edits))
        }
        cancelWorker = { worker.cancel() }
        let timer = Task {
            try await Task.sleep(for: .milliseconds(300))
            if invocation == generation { showProgress() }
        }
        return Task { [weak view] in
            let result = await worker.result
            timer.cancel()
            guard invocation == generation else { return }
            cancelWorker = nil
            progress?.removeFromSuperview()
            guard isCurrent(version), let view else { return }
            switch result {
            case .success(let (edits, policy)):
                guard let first = edits.first else { return }
                if policy != .replace {
                    guard let window = view.window else { return }
                    let response = await choose(prompt(policy), window)
                    guard invocation == generation, isCurrent(version) else { return }
                    let copy =
                        policy == .ask ? NSApplication.ModalResponse.alertSecondButtonReturn : .alertFirstButtonReturn
                    if response == copy {
                        view.pasteboard.clearContents()
                        view.pasteboard.setString(edits.map(\.replacement).joined(separator: "\n"), forType: .string)
                        return
                    }
                    guard policy == .ask, response == .alertFirstButtonReturn else { return }
                }
                let selection = NSRange(location: first.range.location, length: first.replacement.utf16.count)
                view.setBlock(nil)
                view.apply(edits, selection: [selection], actionName: actionName)
            case .failure(let error): showMessage(failure(error))
            }
        }
    }

    private func isCurrent(_ version: Int) -> Bool {
        guard let document else { return false }
        guard document.contentVersion == version else {
            showMessage(L("Текст изменился. Результат не применён.", "Text changed. Result discarded."))
            return false
        }
        return true
    }

    private func prompt(_ policy: LongLineGuard) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = L("Результат содержит длинную строку", "The result contains a long line")
        if policy == .ask {
            alert.informativeText = L(
                "После замены ввод и восстановление сессии могут замедлиться.",
                "Replacing the text may slow typing and session restore.")
            alert.addButton(withTitle: L("Заменить", "Replace"))
        } else {
            alert.informativeText = L(
                "Строка длиннее миллиона символов может вызвать зависание редактора. Доступно только копирование.",
                "A line over one million characters may freeze the editor. Only copying is available.")
        }
        alert.addButton(withTitle: L("Скопировать в буфер", "Copy to Clipboard"))
        alert.addButton(withTitle: L("Отмена", "Cancel")).keyEquivalent = "\u{1b}"
        return alert
    }

    @objc func cancel() {
        generation += 1
        cancelWorker?()
        cancelWorker = nil
        progress?.removeFromSuperview()
    }

    private func showMessage(_ message: String) {
        if let window = document?.editor?.textView.window { report(window, message) }
    }

    private func showProgress() {
        guard let scroll = document?.editor?.scrollView else { return }
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let button = NSButton(title: L("Отменить", "Cancel"), target: self, action: #selector(cancel))
        button.keyEquivalent = "."
        button.keyEquivalentModifierMask = [.command]
        let stack = NSStackView(views: [spinner, button])
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -20),
        ])
        progress = stack
    }
}
