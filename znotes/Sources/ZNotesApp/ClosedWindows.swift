import AppKit
import ZNotesCore

/// A window the user closed. Its tabs live on in memory (with their undo history) and are written to the session like
/// those of an open window, until the window comes back.
final class ClosedWindow {
    private var state: WindowState
    private(set) var documents: [Document]
    private var activeID: UUID?

    init(state: WindowState, documents: [Document]) {
        self.state = state
        self.documents = documents
        activeID = documents.indices.contains(state.activeTabIndex) ? documents[state.activeTabIndex].id : nil
    }

    var isWorthKeeping: Bool { documents.contains { !$0.isEmptyUntitled } }

    /// As the session keeps it: the tabs that are still here.
    var sessionState: WindowState {
        var s = state
        s.tabs = MainWindowController.tabStates(documents)
        s.activeTabIndex = documents.firstIndex { $0.id == activeID } ?? min(max(0, state.activeTabIndex), max(0, documents.count - 1))
        return s
    }

    /// Folders of its tree have other paths now.
    func follow(_ paths: [String: String]) { state.follow(paths) }

    fileprivate func remove(_ doc: Document) { documents.removeAll { $0 === doc } }
}

/// Closed tabs and windows in the order of closing. A document is in one place only: an open window, a closed window or
/// here as a closed tab.
struct ClosedItems {
    private enum Item {
        case tab(Document)
        case window(ClosedWindow)
    }

    /// Only for tabs: the tabs of a window were not given up by the user, so windows are never dropped.
    static let tabLimit = 30
    private var items: [Item] = []

    var isEmpty: Bool { items.isEmpty }
    var documents: [Document] {
        items.flatMap { item in
            switch item {
            case .tab(let doc): [doc]
            case .window(let window): window.documents
            }
        }
    }
    /// The last closed one at the end.
    var windows: [ClosedWindow] { items.compactMap { if case .window(let w) = $0 { w } else { nil } } }

    mutating func add(_ doc: Document) {
        guard !doc.isEmptyUntitled else { return }
        items.append(.tab(doc))
        let isTab = { (i: Item) in if case .tab = i { true } else { false } }
        if items.filter(isTab).count > Self.tabLimit, let oldest = items.firstIndex(where: isTab) { items.remove(at: oldest) }
    }

    mutating func add(_ window: ClosedWindow) {
        if window.isWorthKeeping { items.append(.window(window)) }
    }

    /// The tab for ⌘⇧T: the last closed one; of a window, its tabs from left to right without the empty ones.
    mutating func popTab() -> Document? {
        switch items.last {
        case .tab(let doc):
            items.removeLast()
            return doc
        case .window(let window):
            guard let doc = window.documents.first(where: { !$0.isEmptyUntitled }) else { items.removeLast(); return popTab() }
            take(doc, from: window)
            return doc
        case nil:
            return nil
        }
    }

    /// The first tab of a closed window that fits.
    mutating func takeFromWindow(where fits: (Document) -> Bool) -> Document? {
        for window in windows.reversed() {
            guard let doc = window.documents.first(where: fits) else { continue }
            take(doc, from: window)
            return doc
        }
        return nil
    }

    mutating func takeWindows() -> [ClosedWindow] {
        let all = windows
        items.removeAll { if case .window = $0 { true } else { false } }
        return all
    }

    private mutating func take(_ doc: Document, from window: ClosedWindow) {
        window.remove(doc)
        if !window.isWorthKeeping { items.removeAll { if case .window(let w) = $0 { w === window } else { false } } }
    }
}
