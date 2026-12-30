import AppKit

/// Preserve a reading location through rewrapping. Pixel offsets alone lose
/// the paragraph when a note moves to a narrower window. Only bring the
/// selection back into view if the writer could see it before the resize.
final class MarkdownScrollView: NSScrollView {
    struct Location {
        let origin: NSPoint
        let size: NSSize
        let textWidth: CGFloat
        let pointSize: Int
        let firstCharacter: Int?
        let lineOffset: CGFloat
        let length: Int
        let visibleSelection: NSRange?
    }

    private var beforeResize: Location?
    private var layingOut = false

    init() {
        super.init(frame: .zero)
        hasVerticalScroller = true
        autohidesScrollers = true
        borderType = .noBorder
        backgroundColor = WorkspaceTheme.canvasNS
    }

    required init?(coder: NSCoder) { nil }

    // A window can close before the first nonzero layout applies its location.
    var readingLocation: Location? { beforeResize ?? location() }

    func location() -> Location? {
        guard let editor = documentView as? MarkdownTextView, !editor.isComposing,
              contentSize.width > 0, contentSize.height > 0,
              let layout = editor.layoutManager, let container = editor.textContainer else { return nil }
        let origin = contentView.bounds.origin
        let top = origin.y - editor.textContainerOrigin.y
        var character: Int?
        var delta: CGFloat = 0
        if top > 0, editor.markdownStorage.length > 0 {
            let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: top), in: container)
            if glyph < layout.numberOfGlyphs {
                character = layout.characterIndexForGlyph(at: glyph)
                delta = top - layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            }
        }
        let selected = editor.isSelectionVisible ? editor.selectedRange() : nil
        let textWidth = max(0, contentSize.width - 2 * editor.textContainerInset.width)
        return Location(origin: origin, size: contentSize, textWidth: textWidth, pointSize: editor.typography.size,
                        firstCharacter: character, lineOffset: delta,
                        length: editor.markdownStorage.length, visibleSelection: selected)
    }

    func restore(_ location: Location) {
        if contentSize.width <= 0 || contentSize.height <= 0 {
            beforeResize = location
            return
        }
        beforeResize = nil
        guard let editor = documentView as? MarkdownTextView, !editor.isComposing,
              editor.markdownStorage.length == location.length else { return }
        let currentTextWidth = max(0, contentSize.width - 2 * editor.textContainerInset.width)
        let rewrapped = location.textWidth <= 0 || abs(location.textWidth - currentTextWidth) > 1
            || location.pointSize != editor.typography.size
        if rewrapped, let first = location.firstCharacter {
            restoreTop(at: first, offset: location.lineOffset)
        } else {
            scrollDocument(to: location.origin)
        }
        if let selected = location.visibleSelection, editor.selectedRange() == selected,
           rewrapped || location.size.height != contentSize.height || !editor.isSelectionVisible {
            editor.scrollRangeToVisible(selected)
        }
    }

    func restoreTop(at character: Int, offset: CGFloat) {
        guard let editor = documentView as? MarkdownTextView,
              character >= 0, character < editor.markdownStorage.length,
              let layout = editor.layoutManager else { return }
        let glyph = layout.glyphIndexForCharacter(at: character)
        let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let top = editor.textContainerOrigin.y + line.minY + offset
        // Expanding aliases can more than double the document height. Laying
        // out only the anchor leaves the clip view clamped a screen too high.
        if top + contentSize.height > editor.frame.height, let container = editor.textContainer {
            layout.ensureLayout(forBoundingRect: NSRect(x: 0, y: top, width: contentSize.width,
                                                       height: contentSize.height), in: container)
        }
        scrollDocument(to: NSPoint(x: 0, y: top))
    }

    func scrollDocument(to position: NSPoint) {
        let bounds = NSRect(origin: position, size: contentView.bounds.size)
        contentView.scroll(to: contentView.constrainBoundsRect(bounds).origin)
        reflectScrolledClipView(contentView)
    }

    func rememberLocation() {
        if beforeResize == nil && !layingOut { beforeResize = location() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size && window != nil { rememberLocation() }
        super.setFrameSize(newSize)
    }

    override func layout() {
        layingOut = true
        defer { layingOut = false }
        super.layout()
        guard let editor = documentView as? MarkdownTextView else { return }
        let margin = floor(max(EditorTypography.inset, (contentSize.width - editor.typography.width) / 2))
        if editor.textContainerInset.width != margin {
            editor.textContainerInset = NSSize(width: margin, height: 22)
        }
        if editor.minSize.height != contentSize.height {
            editor.minSize = NSSize(width: 0, height: contentSize.height)
        }
        if let beforeResize, contentSize.width > 0, contentSize.height > 0 {
            self.beforeResize = nil
            restore(beforeResize)
        }
    }
}
