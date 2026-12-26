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
    private let report: @MainActor (NSWindow, String) -> Void

    init(
        document: Document,
        report: @escaping @MainActor (NSWindow, String) -> Void = { window, message in
            let alert = NSAlert()
            alert.messageText = message
            alert.beginSheetModal(for: window)
        }
    ) {
        self.document = document
        self.report = report
    }

    /// Replaces each of `ranges` with what `work` makes of it. They are the selection now: when it is in a cell of a table, the
    /// result goes there by the rules of cells, wherever the cursor is by then.
    @discardableResult
    func run(
        ranges: [NSRange],
        actionName: String,
        work: @escaping @Sendable (String) throws -> String,
        failure: @escaping (Error) -> String
    ) -> Task<Void, Never> {
        let cell = document?.editor?.textView.tableCell
        return run(
            work: { snapshot in
                let source = snapshot as NSString
                return try ranges.map { range in
                    try Task.checkCancellation()
                    let result = try work(source.substring(with: range))
                    return TextEdit(range, result)
                }
            },
            failure: failure,
            completion: { view, edits in
                guard let first = edits.first else { return }
                let selection = NSRange(location: first.range.location, length: first.replacement.utf16.count)
                // The text is still the same, so the cell is where it was.
                if let cell {
                    view.changeCell(first.range, to: first.replacement, actionName: actionName, selects: true, in: cell)
                    return
                }
                view.setBlock(nil)
                view.apply(edits, selection: [selection], actionName: actionName)
            })
    }

    /// Runs `work` on a snapshot of the text in the background. `completion` gets its result on the main thread, but only
    /// while the text is still the one of the snapshot.
    @discardableResult
    func run<Output: Sendable>(
        work: @escaping @Sendable (String) throws -> Output,
        failure: @escaping (Error) -> String,
        completion: @escaping @MainActor (ZTextView, Output) -> Void
    ) -> Task<Void, Never> {
        guard let document, let view = document.editor?.textView else { return Task {} }
        cancel()
        let invocation = generation
        let revision = document.revision
        let snapshot = view.string
        let worker = Task.detached(priority: .userInitiated) { try work(snapshot) }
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
            guard isCurrent(revision), let view else { return }
            switch result {
            case .success(let value): completion(view, value)
            case .failure(let error): showMessage(failure(error))
            }
        }
    }

    @objc func cancel() {
        generation += 1
        cancelWorker?()
        cancelWorker = nil
        progress?.removeFromSuperview()
    }

    /// Not `contentVersion`: unfinished input (a dead key, an input method) changes the text without it, also when it is
    /// cancelled. While it goes on, nothing is applied: that would end it, and its end may move line breaks.
    private func isCurrent(_ revision: UInt64) -> Bool {
        guard let document else { return false }
        guard document.revision == revision, document.editor?.textView.isComposing != true else {
            showMessage(L("Текст изменился. Результат не применён.", "Text changed. Result discarded."))
            return false
        }
        return true
    }

    func showMessage(_ message: String) {
        if let window = document?.editor?.textView.window { report(window, message) }
    }

    private func showProgress() {
        guard let scroll = document?.editor?.scrollView else { return }
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let button = NSButton(title: L("Отменить", "Cancel", context: "stop"), target: self, action: #selector(cancel))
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
