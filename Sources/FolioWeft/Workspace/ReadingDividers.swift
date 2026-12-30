import AppKit
import SwiftUI

/// SwiftUI owns the panes and AppKit owns divider dragging. Remember only
/// deliberate choices, in points, for the lifetime of this workspace.
struct ReadingDividers: NSViewRepresentable {
    enum Pane: Hashable { case files, connections, pdf(withFiles: Bool) }

    @MainActor
    final class Memory {
        fileprivate var widths: [Pane: CGFloat] = [
            .files: WorkspaceMetrics.files.initial, .connections: WorkspaceMetrics.connections.initial
        ]
        var files: CGFloat { widths[.files] ?? WorkspaceMetrics.files.initial }
    }

    let memory: Memory
    let pane: Pane

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.memory = memory
        view.pane = pane
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {
        if pane != view.pane {
            view.pane = pane
            view.requestRestore()
        }
    }

    final class Anchor: NSView {
        weak var memory: Memory?
        var pane: Pane?
        private weak var split: NSSplitView?
        private var previousWidth: CGFloat = 0
        private var settling = false
        private var choosing = false
        private var restoring = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            split = nil
            guard let window else { return }
            var parent = superview
            while let view = parent, !(view is NSSplitView) { parent = view.superview }
            guard let split = parent as? NSSplitView, split.isVertical else { return }
            self.split = split
            center.addObserver(self, selector: #selector(schedule), name: NSSplitView.didResizeSubviewsNotification,
                               object: split)
            center.addObserver(self, selector: #selector(requestRestore), name: NSWindow.didEndLiveResizeNotification,
                               object: window)
            requestRestore()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            requestRestore()
        }

        @objc func requestRestore() {
            restoring = true
            schedule()
        }

        @objc private func schedule() {
            if NSApp.currentEvent?.type == .leftMouseDragged, window?.inLiveResize == false, !restoring {
                choosing = true
            }
            // Make the last width part of this layout pass. Waiting for the
            // next run loop lets a provisional split reach the screen.
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard !settling else { return }
            guard let split, let window, split.window === window, let memory, let pane else { return }
            let panes = split.arrangedSubviews
            let leading = pane == .files
            guard panes.count == 2, isDescendant(of: panes[leading ? 1 : 0]),
                  split.bounds.width > 0 else { return }
            // Wait for AppKit to lay out both children of this split.
            let span = panes[0].frame.width + panes[1].frame.width + split.dividerThickness
            guard abs(span - split.bounds.width) < 1 else { return }
            let resized = previousWidth != split.bounds.width
            previousWidth = split.bounds.width
            settling = true
            defer { settling = false; choosing = false; restoring = false }
            if choosing && !restoring && !resized {
                memory.widths[pane] = panes[leading ? 0 : 1].frame.width
            } else if (restoring || resized || pane == .connections) && !window.inLiveResize, let width = memory.widths[pane] {
                var target = leading ? width : split.bounds.width - width - split.dividerThickness
                // Loading the graph can resize Connections after the split's
                // own width has settled. Keep the chosen width within the
                // current limits without fighting an intentional drag.
                if pane == .connections {
                    target = min(split.maxPossiblePositionOfDivider(at: 0), max(split.minPossiblePositionOfDivider(at: 0), target))
                }
                let scale = window.backingScaleFactor
                if abs(panes[0].frame.maxX - target) > 1 {
                    split.setPosition((target * scale).rounded() / scale, ofDividerAt: 0)
                }
            }
        }
    }
}
