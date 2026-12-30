import AppKit

/// Draw the ordinary task marker in Live Preview without introducing an
/// attachment or changing a single text offset. A caret inside the marker,
/// a selection, or an unfinished edit exposes the literal characters.
/// Also locks canonical line baselines so mixed fonts or fallback glyphs
/// never shift line rhythm while writing.
final class MarkdownLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    struct Preview {
        let selections: [NSRange]
        let size: CGFloat
        let lineHeight: CGFloat
    }

    /// Canonical baseline offsets for each locked line height, avoiding
    /// per-line dictionary hashing and float collisions between body and code.
    struct LineRhythm {
        let bodyLineHeight: CGFloat
        let bodyBaseline: CGFloat
        let codeLineHeight: CGFloat
        let codeBaseline: CGFloat
        let codeParagraph: NSParagraphStyle
        let headings: [(lineHeight: CGFloat, baseline: CGFloat)]

        func baseline(for style: NSParagraphStyle) -> CGFloat? {
            guard style.minimumLineHeight > 0, style.minimumLineHeight == style.maximumLineHeight else { return nil }
            if style === codeParagraph { return codeBaseline }
            let height = style.minimumLineHeight
            if height == bodyLineHeight { return bodyBaseline }
            if height == codeLineHeight { return codeBaseline }
            for heading in headings where heading.lineHeight == height {
                return heading.baseline
            }
            return nil
        }
    }

    // The view supplies this only during its own draw. Other uses of the
    // layout manager, including printing and export, retain plain text.
    var preview: Preview?
    var rhythm: LineRhythm?

    override init() {
        super.init()
        delegate = self
    }

    required init?(coder: NSCoder) { nil }

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        guard let rhythm, let storage = textStorage, glyphRange.length > 0 else { return false }
        let charIndex = characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil).location
        guard charIndex < storage.length,
              let style = storage.attribute(.paragraphStyle, at: charIndex, effectiveRange: nil) as? NSParagraphStyle,
              let canonicalBaseline = rhythm.baseline(for: style) else { return false }

        var topPadding: CGFloat = 0
        if style.paragraphSpacingBefore > 0, charIndex > 0 {
            let previous = storage.mutableString.character(at: charIndex - 1)
            if previous == 10 || previous == 13 || previous == 0x0085 || previous == 0x2029 {
                topPadding = style.paragraphSpacingBefore
            }
        }
        let target = topPadding + canonicalBaseline
        guard abs(baselineOffset.pointee - target) > 0.001 else { return false }
        baselineOffset.pointee = target
        return true
    }

    override func drawGlyphs(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        guard let preview, glyphs.length > 0, let textStorage, let container = textContainers.first else {
            super.drawGlyphs(forGlyphRange: glyphs, at: origin)
            return
        }
        let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var start = glyphs.location
        textStorage.enumerateAttribute(MarkdownTextView.taskBox, in: characters) { value, range, _ in
            guard value != nil, !preview.selections.contains(where: range.overlapsInterior),
                  let checked = Self.checked(in: textStorage, range: range) else { return }
            let marker = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard marker.length > 0, marker.location >= start, NSMaxRange(marker) <= NSMaxRange(glyphs) else { return }
            let rect = self.boundingRect(forGlyphRange: marker, in: container)
            let size = preview.size
            guard rect.width >= size, rect.height < size * 2 else { return }
            self.drawText(from: start, to: marker.location, at: origin)
            let textRect = NSRect(x: rect.minX + origin.x, y: rect.minY + origin.y,
                                  width: rect.width, height: min(rect.height, preview.lineHeight))
            self.drawBox(checked, at: textRect, size: size)
            start = NSMaxRange(marker)
        }
        drawText(from: start, to: NSMaxRange(glyphs), at: origin)
    }

    private func drawText(from start: Int, to end: Int, at origin: NSPoint) {
        guard start < end else { return }
        super.drawGlyphs(forGlyphRange: NSRange(location: start, length: end - start), at: origin)
    }

    private static func checked(in storage: NSTextStorage, range: NSRange) -> Bool? {
        guard range.length == 3 || range.length == 5 else { return nil }
        let raw = storage.mutableString.substring(with: range)
        if range.length == 5 && !["- ", "* ", "+ "].contains(String(raw.prefix(2))) { return nil }
        switch raw.suffix(3) {
        case "[x]", "[X]": return true
        case "[ ]": return false
        default: return nil
        }
    }

    private func drawBox(_ checked: Bool, at rect: NSRect, size: CGFloat) {
        let side = (size - 1).rounded()
        let box = NSRect(x: (rect.midX - side / 2).rounded(), y: (rect.midY - side / 2).rounded(),
                         width: side, height: side)
        let radius = side * 0.26
        let outline = NSBezierPath(roundedRect: box.insetBy(dx: 0.75, dy: 0.75), xRadius: radius, yRadius: radius)
        outline.lineWidth = 1.5
        if !checked {
            WorkspaceTheme.mutedNS.setStroke()
            outline.stroke()
            return
        }
        WorkspaceTheme.accentNS.set()
        outline.fill()
        outline.stroke()
        let tick = NSBezierPath()
        tick.lineWidth = side * 0.13
        tick.lineCapStyle = .round
        tick.lineJoinStyle = .round
        tick.move(to: NSPoint(x: box.minX + side * 0.23, y: box.minY + side * 0.53))
        tick.line(to: NSPoint(x: box.minX + side * 0.43, y: box.minY + side * 0.72))
        tick.line(to: NSPoint(x: box.minX + side * 0.78, y: box.minY + side * 0.28))
        WorkspaceTheme.canvasNS.setStroke()
        tick.stroke()
    }
}
