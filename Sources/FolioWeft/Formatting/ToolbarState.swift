import Foundation

/// Refresh these cheap actions independently of background Markdown parsing.
struct ToolbarState: Equatable {
    var tab: UUID?
    var undo: String?
    var redo: String?
    var brush: MarkdownBrush?
    var canApply = false

    @MainActor
    init(tab: UUID? = nil, view: MarkdownTextView? = nil) {
        guard let view else { return }
        self.tab = tab
        let history = view.editHistory
        undo = history.canUndo ? history.undoMenuItemTitle : nil
        redo = history.canRedo ? history.redoMenuItemTitle : nil
        brush = view.brush
        canApply = view.hasPaintTarget
    }
}
