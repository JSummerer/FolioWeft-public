import AppKit
import FolioWeftCore
import SwiftUI

/// A sibling of the scroll view remains accessible alongside the text area.
/// It never becomes a window, grabs the keyboard or inserts a provisional link.
@MainActor
final class WikiSuggestions: NSObject {
    let start: Int
    private var choices: WikiChoices?
    private var items: [MarkdownLinkTarget] = []
    private var selected = 0
    private var moved = false
    private var panel: NSHostingView<SuggestionRows>?
    private var apply: ((MarkdownLinkTarget) -> Void)?
    private var caret = NSRange()
    private weak var editor: MarkdownTextView?
    private var anchor = NSRect.zero

    var isShowing: Bool { panel?.isHidden == false }

    init(start: Int) { self.start = start }

    func inventory(_ files: () -> Set<VaultPath>) -> WikiChoices {
        if let choices { return choices }
        let initial = WikiChoices(files: files())
        choices = initial
        return initial
    }

    // Keep the address and cached file list while waiting for the parser.
    // A row from a previous query must never be shown or selectable.
    func suspend() {
        panel?.isHidden = true
        apply = nil
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
        panel?.removeFromSuperview()
        panel = nil
        apply = nil
    }

    @objc private func reposition() {
        guard let editor, let panel, !panel.isHidden, let host = panel.superview else { return }
        let frame = host.convert(anchor, from: editor).integral
        if !host.bounds.contains(frame) {
            editor.suggestions = nil
        } else {
            panel.frame = frame
        }
    }

    func show(_ options: [MarkdownLinkTarget], in editor: MarkdownTextView,
              accept: @escaping (MarkdownLinkTarget) -> Void) {
        let visible = editor.visibleRect
        let insertion = editor.selectedRange()
        guard visible.width >= 200, let window = editor.window, let scroll = editor.enclosingScrollView,
              let host = scroll.superview else { close(); return }
        let screen = editor.firstRect(forCharacterRange: insertion, actualRange: nil)
        let rect = editor.convert(window.convertFromScreen(screen), from: nil)
        let below = visible.maxY - rect.maxY
        let above = rect.minY - visible.minY
        let limit = max(0, Int((max(below, above) - 22) / 30))
        let results = Array(options.prefix(limit))
        guard !results.isEmpty, visible.minY <= rect.midY, rect.midY <= visible.maxY else { close(); return }
        if results != items || caret != insertion {
            selected = 0
            moved = false
        }
        items = results
        apply = accept
        caret = insertion
        let width = min(330, visible.width - 18)
        let height = CGFloat(items.count * 30 + 12)
        let x = min(max(visible.minX + 9, rect.minX - 10), visible.maxX - width - 9)
        let y = below >= height + 6 ? rect.maxY + 5 : rect.minY - height - 5
        let view = panel ?? NSHostingView(rootView: rows)
        anchor = NSRect(x: x, y: y, width: width, height: height)
        if panel == nil {
            self.editor = editor
            panel = view
            host.addSubview(view)
            NotificationCenter.default.addObserver(self, selector: #selector(reposition),
                                                   name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        } else {
            view.rootView = rows
        }
        view.isHidden = false
        reposition()
    }

    private var rows: SuggestionRows {
        SuggestionRows(items: items, selected: selected, moved: moved) { [weak self] item in self?.apply?(item) }
    }

    func handle(_ action: Selector, editor: MarkdownTextView) -> Bool {
        guard let panel, !panel.isHidden, editor.selectedRange() == caret, anchor.intersects(editor.visibleRect),
              editor.window?.firstResponder === editor, editor.window?.isKeyWindow == true,
              editor.window?.attachedSheet == nil, !editor.isComposing else { return false }
        switch action {
        case #selector(NSResponder.cancelOperation(_:)):
            editor.suggestions = nil
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            let delta = action == #selector(NSResponder.moveUp(_:)) ? -1 : 1
            selected = (selected + delta + items.count) % items.count
            moved = true
            panel.rootView = rows
        case #selector(NSResponder.insertTab(_:)):
            apply?(items[selected])
        case #selector(NSResponder.insertNewline(_:)) where moved:
            apply?(items[selected])
        default: return false
        }
        return true
    }
}

private struct SuggestionRows: View {
    let items: [MarkdownLinkTarget]
    let selected: Int
    let moved: Bool
    let choose: (MarkdownLinkTarget) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                Button { choose(item) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: item.symbol).frame(width: 17).foregroundStyle(WorkspaceTheme.accent)
                        Text(item.label).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                        if case .file(let file) = item, let folder = file.parent {
                            Text(folder.value).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if selected == index {
                            Image(systemName: moved ? "return" : "arrow.right.to.line")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 30)
                    .background(index == selected ? WorkspaceTheme.accent.opacity(0.14) : .clear,
                                in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help(item.title + " · Tab to insert, Esc to dismiss")
                .accessibilityLabel("Link to " + item.title)
                .accessibilityAddTraits(index == selected ? .isSelected : [])
                .accessibilityIdentifier("wiki-" + item.identifier)
            }
        }
        .padding(6)
        .background(WorkspaceTheme.canvas, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).stroke(WorkspaceTheme.line) }
    }
}
