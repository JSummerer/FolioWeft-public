import SwiftUI

/// Keep the linked paragraph or the open PDF in view. Only the initial position
/// is ours. A writer may have arranged a second screen or moved this window.
@MainActor
final class QuickEditPlacement {
    static let columnLimit: CGFloat = 292
    weak var column: NSView?
    weak var linkedFrom: MarkdownEditorHost?
    weak var pending: NSWindow?
    var movedByUser = false

    func arrange(_ quick: NSWindow) {
        pending = quick
        positionIfReady()
    }

    func positionIfReady() {
        guard !movedByUser, let quick = pending else { return }
        if let source = linkedFrom, let reader = source.window, let screen = reader.screen,
           let text = source.writingColumn, !text.isEmpty {
            let frame = reader.convertToScreen(source.convert(text, to: nil))
            let content = reader.convertToScreen(reader.contentLayoutRect)
            let pane = NSRect(x: frame.minX, y: content.minY, width: frame.width, height: content.height)
            pending = nil
            quick.setFrameOrigin(Self.origin(for: quick.frame.size, beside: pane, visible: screen.visibleFrame))
            return
        }
        // The new window can appear before the old split has given space
        // back to the reader. Measure the settled column, in screen points.
        guard let column, let reader = column.window,
              let screen = reader.screen, !column.bounds.isEmpty, column.bounds.width <= Self.columnLimit + 1 else { return }
        let frame = reader.convertToScreen(column.convert(column.bounds, to: nil))
        let pane = NSRect(x: frame.maxX, y: frame.minY, width: reader.frame.maxX - frame.maxX, height: frame.height)
        guard pane.width > 0 else { return }
        pending = nil
        let origin = Self.origin(for: quick.frame.size, beside: pane, visible: screen.visibleFrame)
        quick.setFrameOrigin(origin)
    }

    static func origin(for size: NSSize, beside pane: NSRect, visible screen: NSRect) -> NSPoint {
        let bounds = screen.insetBy(dx: 12, dy: 12)
        let left = pane.minX - bounds.minX
        let right = bounds.maxX - pane.maxX
        let gap: CGFloat = 14
        let preferred = left >= size.width + gap || left >= right
            ? pane.minX - gap - size.width : pane.maxX + gap
        // Leave the tab strip accessible. AppKit screen coordinates start
        // at the bottom, including on a display above or left of the laptop.
        let x = max(bounds.minX, min(preferred, bounds.maxX - size.width))
        let top = max(min(bounds.maxY, bounds.minY + size.height), min(pane.maxY - 48, bounds.maxY))
        return NSPoint(x: x.rounded(), y: (top - size.height).rounded())
    }
}

struct ReaderColumnAnchor: NSViewRepresentable {
    let placement: QuickEditPlacement

    final class Handle: NSView {
        weak var placement: QuickEditPlacement?

        override func layout() {
            super.layout()
            guard placement?.pending != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.placement?.positionIfReady() }
        }
    }

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {
        view.placement = placement
        placement.column = view
        view.needsLayout = true
        DispatchQueue.main.async { [weak placement] in placement?.positionIfReady() }
    }
}
