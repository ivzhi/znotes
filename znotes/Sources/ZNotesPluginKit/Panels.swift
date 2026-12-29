import AppKit

// Panels and scrolling. Rules: docs/plugins/api.md, "Панели" and "Прокрутка".

public extension ZNotesDoc {
    /// From the start of the first visible screen line to the end of the last one.
    func visibleRange() throws -> ZNotesRange {
        var r = ZnRange()
        try ZNotesError.check(host.table.visible_range(host.me, handle, &r))
        return ZNotesRange(start: r.start, length: r.len)
    }

    /// Puts the screen line of `offset` at the top (or the center). Causes `.scroll`, like a scroll by the user.
    func scroll(to offset: UInt32, center: Bool = false) throws {
        try ZNotesError.check(host.table.scroll_to(host.me, handle, offset, center ? 1 : 0))
    }

    /// Creates a hidden panel; one the session remembers as visible is shown with the edge and width the user left.
    /// `size` is the width in points, 0 = the host's default. `ZN_PANEL_COVER` stands in place of the text, without `edge` and
    /// `size`; an older znotes throws `.unsupported`, ask `hasCapability("panels.cover")`.
    func createPanel(id: String, title: String, kind: ZnPanelKind, edge: ZnEdge = ZN_EDGE_RIGHT, size: Double = 0) throws -> ZNotesPanel {
        if kind == ZN_PANEL_COVER, !host.hasCapability("panels.cover") { throw ZNotesError.unsupported }
        let pool = StringPool()
        var d = ZnPanelDesc()
        d.struct_size = UInt32(MemoryLayout<ZnPanelDesc>.size)
        d.kind = kind.rawValue
        d.edge = edge.rawValue
        d.size = size
        d.id = pool.str(id)
        d.title = pool.str(title)
        var h: ZnPanel = 0
        try withExtendedLifetime(pool) { try ZNotesError.check(host.table.panel_create(host.me, handle, &d, &h)) }
        return ZNotesPanel(doc: self, handle: h)
    }
}

/// A panel of one tab; stale after it is destroyed, the tab closes or the plugin is detached from it.
public struct ZNotesPanel: Equatable, Hashable {
    public let doc: ZNotesDoc
    public let handle: ZnPanel

    /// The container, owned by the host: add and remove subviews. nil when the handle is stale or off the main thread.
    public var view: NSView? {
        doc.host.table.panel_native_view(doc.host.me, handle).map { Unmanaged<NSView>.fromOpaque($0).takeUnretainedValue() }
    }

    /// Showing a panel hides the one that was visible in its place: next to the text, or over it (`ZN_PANEL_COVER`).
    public func setVisible(_ visible: Bool) throws {
        try ZNotesError.check(doc.host.table.panel_set_visible(doc.host.me, handle, visible))
    }

    /// Removes the panel and what the session remembers about it (from `deinitialize()` the session keeps it).
    public func destroy() throws { try ZNotesError.check(doc.host.table.panel_destroy(doc.host.me, handle)) }
}
