import AppKit
import ZNotesCore

enum JSONCommand: Sendable {
    case format, compact, validate
}

extension MenuBuilder {
    static func jsonMenu() -> NSMenuItem {
        let root = NSMenuItem(title: "JSON", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: root.title)
        func add(_ title: String, _ action: Selector, _ mods: NSEvent.ModifierFlags) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "j").keyEquivalentModifierMask = mods
        }
        add(L("Форматировать JSON", "Format JSON"), #selector(ZTextView.formatJSON(_:)), [.command, .control])
        add(L("Сжать JSON", "Compact JSON"), #selector(ZTextView.compactJSON(_:)), [.command, .control, .shift])
        add(L("Проверить JSON", "Validate JSON"), #selector(ZTextView.validateJSON(_:)), [.command, .option])
        menu.addItem(.separator())
        menu.addItem(withTitle: L("Проверять JSON при наборе", "Check JSON While Typing"),
                     action: #selector(ZNotesActions.toggleJSONValidation(_:)), keyEquivalent: "")
        root.submenu = menu
        return root
    }
}

private enum JSONOutcome: Sendable {
    case edits([TextEdit])
    /// The text of the range number `range` is not JSON; nothing is changed.
    case failure(JSONError, range: Int)
}

extension ZTextView {
    @objc func formatJSON(_ sender: Any?) { startJSON(.format) }
    @objc func compactJSON(_ sender: Any?) { startJSON(.compact) }
    @objc func validateJSON(_ sender: Any?) { startJSON(.validate) }

    private func startJSON(_ command: JSONCommand) {
        guard !isRefusedInCell(#selector(formatJSON(_:))), let editor = delegate as? EditorController else { return }
        runJSON(command, runner: .shared(for: editor.document))
    }

    @discardableResult
    func runJSON(_ command: JSONCommand, runner: TextCommandRunner) -> Task<Void, Never> {
        let ranges = commandRanges()
        if ranges.isEmpty {
            if text.length == 0 { runner.showMessage(L("Документ пуст", "The document is empty")) }
            return Task {}
        }
        let indent = options.indent, lineBreak = lineEnding.sequence
        let name: String
        switch command {
        case .format: name = L("Форматировать JSON", "Format JSON")
        case .compact: name = L("Сжать JSON", "Compact JSON")
        case .validate: name = L("Проверить JSON", "Validate JSON")
        }
        return runner.run(
            work: { snapshot -> JSONOutcome in
                let source = snapshot as NSString
                var edits: [TextEdit] = []
                for (number, range) in ranges.enumerated() {
                    try Task.checkCancellation()
                    let part = source.substring(with: range)
                    do {
                        let result: String
                        switch command {
                        case .format: result = try JSONFormatter.format(part, indent: indent, lineBreak: lineBreak)
                        case .compact: result = try JSONFormatter.compact(part)
                        case .validate:
                            try JSONScanner.check(part)
                            continue
                        }
                        // What is laid out already stays untouched: no edit, no step of Undo.
                        if result != part { edits.append(TextEdit(range, result)) }
                    } catch let error as JSONError {
                        return .failure(error, range: number)
                    }
                }
                return .edits(edits)
            },
            failure: { $0.localizedDescription },
            completion: { [weak runner] view, outcome in
                switch outcome {
                case .failure(let error, let number):
                    let problem = JSONProblem(error, from: ranges[number].location, in: view.lineIndex)
                    view.setBlock(nil)
                    view.setSelectedRange(NSRange(location: problem.offset, length: 0))
                    view.scrollRangeToVisible(view.selectedRange())
                    runner?.showMessage(problem.message)
                case .edits(let edits):
                    guard command != .validate else {
                        runner?.showMessage(L("JSON корректен", "The JSON is valid"))
                        return
                    }
                    guard let first = edits.first else { return }
                    // A selected part stays selected; after the whole document the caret is at its start.
                    let whole = ranges.count == 1 && ranges[0].length == view.text.length
                        && view.selectedRange().length == 0
                    let selection = NSRange(location: first.range.location,
                                            length: whole ? 0 : first.replacement.utf16.count)
                    view.setBlock(nil)
                    view.apply(edits, selection: [selection], actionName: name)
                }
            })
    }
}
