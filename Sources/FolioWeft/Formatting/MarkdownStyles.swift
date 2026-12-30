import AppKit

/// Differential Markdown styling pass for `MarkdownTextView`.
/// Builds desired attributes in an offscreen buffer and patches only changed
/// attribute runs in `NSTextStorage` so untouched lines never trigger layout churn.
extension MarkdownTextView {
    nonisolated static let taskBox = NSAttributedString.Key("FolioWeftTaskBox")

    private static let managedAttributeKeys: [NSAttributedString.Key] = [
        .font, .foregroundColor, .backgroundColor, .paragraphStyle,
        .strikethroughStyle, .strikethroughColor, .underlineStyle,
        .link, .cursor, .baselineOffset, .kern, taskBox,
    ]

    private static let differentialLimit = 65_536

    func styleMarkdown(_ projection: MarkdownProjection, sourceMode: Bool, repaint: NSRange? = nil, freshText: Bool = false) {
        let storage = markdownStorage
        isSourceMode = sourceMode
        if !sourceMode, let lastBlock = projection.syntax?.blocks.last, !lastBlock.closed {
            unclosedFenceOpening = projection.visibleRange(for: lastBlock.opening).location
        } else {
            unclosedFenceOpening = nil
        }
        trackLinks(in: projection)
        let help = sourceMode ? "Command-click to open a vault link." : "Click to open a vault link."
        if accessibilityHelp() != help { setAccessibilityHelp(help) }

        let baseParagraph = sourceMode ? typography.codeParagraph : typography.bodyParagraph
        if defaultParagraphStyle != baseParagraph { defaultParagraphStyle = baseParagraph }

        guard storage.length > 0 else {
            syncTypingAttributes()
            return
        }

        let full = NSRange(location: 0, length: storage.length)
        let dirty: NSRange
        if let repaint {
            let clamped = NSIntersectionRange(repaint, full)
            guard clamped.length > 0 else {
                syncTypingAttributes()
                return
            }
            dirty = (projection.visible as NSString).lineRange(for: clamped)
        } else {
            dirty = full
        }

        if !freshText {
            let visible = projection.visible as NSString
            let baseAttributes = sourceMode ? typography.sourceAttributes : typography.bodyAttributes
            if dirty.length <= Self.differentialLimit {
                styleDifferentially(projection, sourceMode: sourceMode, in: dirty, visible: visible,
                                    baseAttributes: baseAttributes, storage: storage)
            } else {
                // Chunk large non-fresh repaints on line/table boundaries so untouched
                // screens never incur NSTextStorage attribute invalidations.
                var position = dirty.location
                let dirtyEnd = NSMaxRange(dirty)
                while position < dirtyEnd {
                    let targetEnd = min(dirtyEnd, position + Self.differentialLimit)
                    var chunk = visible.lineRange(for: NSRange(location: position, length: max(1, targetEnd - position)))
                    if !sourceMode {
                        chunk = PreviewTable.surrounding(chunk, in: visible)
                    }
                    chunk = NSIntersectionRange(chunk, dirty)
                    if chunk.location < position {
                        chunk = NSRange(location: position, length: max(1, NSMaxRange(chunk) - position))
                    }
                    styleDifferentially(projection, sourceMode: sourceMode, in: chunk, visible: visible,
                                        baseAttributes: baseAttributes, storage: storage)
                    position = NSMaxRange(chunk)
                }
            }
        } else {
            let baseAttributes = sourceMode ? typography.sourceAttributes : typography.bodyAttributes
            storage.beginEditing()
            storage.setAttributes(baseAttributes, range: dirty)
            applyStyles(projection, sourceMode: sourceMode, in: dirty, to: storage, origin: 0)
            storage.endEditing()
        }
        syncTypingAttributes()
    }

    private func styleDifferentially(
        _ projection: MarkdownProjection, sourceMode: Bool, in region: NSRange,
        visible: NSString, baseAttributes: [NSAttributedString.Key: Any], storage: NSTextStorage
    ) {
        guard region.length > 0 else { return }
        let slice = visible.substring(with: region)
        let desired = NSMutableAttributedString(string: slice, attributes: baseAttributes)
        applyStyles(projection, sourceMode: sourceMode, in: region, to: desired, origin: region.location)
        if !slice.utf8.allSatisfy({ $0 < 128 }) {
            desired.fixFontAttribute(in: NSRange(location: 0, length: desired.length))
        }
        applyDiff(desired, to: storage, at: region.location)
    }

    static var linkAttributes: [NSAttributedString.Key: Any] {
        [.foregroundColor: WorkspaceTheme.accentNS, .underlineStyle: NSUnderlineStyle.single.rawValue]
    }

    private func applyStyles(
        _ projection: MarkdownProjection, sourceMode: Bool, in dirty: NSRange,
        to target: NSMutableAttributedString, origin: Int
    ) {
        let bodyStart = projection.visibleBodyStart
        if bodyStart > 0 {
            let header = NSIntersectionRange(dirty, NSRange(location: 0, length: bodyStart))
            if header.length > 0 {
                target.addAttribute(.foregroundColor, value: WorkspaceTheme.mutedNS,
                                    range: NSRange(location: header.location - origin, length: header.length))
            }
        }
        if !sourceMode, bodyStart < NSMaxRange(dirty) {
            let tables = styleBody(projection, in: dirty, target: target, origin: origin)
            styleInline(projection, in: dirty, target: target, origin: origin)
            for table in tables { align(table, target: target, origin: origin) }
        }
        let source = projection.source as NSString
        var linkIndex = lowerBound(links, for: dirty.location) { NSMaxRange($0.visibleRange) }
        let dirtyEnd = NSMaxRange(dirty)
        while linkIndex < links.count {
            let span = links[linkIndex]
            linkIndex += 1
            if span.visibleRange.location >= dirtyEnd { break }
            let clipped = NSIntersectionRange(dirty, span.visibleRange)
            guard clipped.length > 0 else { continue }
            let local = NSRange(location: clipped.location - origin, length: clipped.length)
            target.addAttributes(Self.linkAttributes, range: local)
            if span.isRendered {
                // Link help and assistive technology should expose the actual
                // reference. Resolution still goes through the vault on click.
                target.addAttribute(.link, value: source.substring(with: span.sourceRange), range: local)
            }
        }
    }

    private func applyDiff(_ desired: NSAttributedString, to storage: NSTextStorage, at origin: Int) {
        let length = desired.length
        var offset = 0
        var editing = false
        while offset < length {
            var desiredRange = NSRange()
            var currentRange = NSRange()
            let desiredAttrs = desired.attributes(at: offset, effectiveRange: &desiredRange)
            let currentAttrs = storage.attributes(at: origin + offset, effectiveRange: &currentRange)
            let desiredEnd = min(NSMaxRange(desiredRange), length)
            let currentEnd = min(NSMaxRange(currentRange) - origin, length)
            let end = min(desiredEnd, currentEnd)
            let step = max(1, end - offset)
            let targetRange = NSRange(location: origin + offset, length: step)

            for key in Self.managedAttributeKeys {
                let next = desiredAttrs[key]
                let prev = currentAttrs[key]
                if Self.attributeValuesEqual(prev, next) { continue }
                if !editing {
                    storage.beginEditing()
                    editing = true
                }
                if let next {
                    storage.addAttribute(key, value: next, range: targetRange)
                } else {
                    storage.removeAttribute(key, range: targetRange)
                }
            }
            offset += step
        }
        if editing { storage.endEditing() }
    }

    private static func attributeValuesEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        if lhs == nil && rhs == nil { return true }
        guard let left = lhs as? NSObject, let right = rhs as? NSObject else { return false }
        return left === right || left.isEqual(right)
    }

    private func lowerBound<T>(_ items: [T], for location: Int, end: (T) -> Int) -> Int {
        var low = 0, high = items.count
        while low < high {
            let mid = (low + high) / 2
            if end(items[mid]) <= location { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    private func styleInline(
        _ projection: MarkdownProjection, in dirty: NSRange,
        target: NSMutableAttributedString, origin: Int
    ) {
        guard let syntax = projection.syntax, !syntax.inline.isEmpty else { return }
        let source = projection.sourceRange(for: dirty)
        let sourceEnd = NSMaxRange(source)
        var index = lowerBound(syntax.inline, for: source.location) { NSMaxRange($0.range) }
        while index < syntax.inline.count {
            let span = syntax.inline[index]
            index += 1
            if span.range.location >= sourceEnd { break }
            guard source.overlapsInterior(of: span.range) else { continue }
            let content = NSIntersectionRange(dirty, projection.visibleRange(for: span.content))
            guard content.length > 0 else { continue }
            let localContent = NSRange(location: content.location - origin, length: content.length)
            switch span.command {
            case .bold, .italic:
                let trait: NSFontTraitMask = span.command == .bold ? .boldFontMask : .italicFontMask
                target.enumerateAttribute(.font, in: localContent) { font, run, _ in
                    guard let font = font as? NSFont, font != typography.codeFont else { return }
                    target.addAttribute(.font, value: typography.addingTrait(trait, to: font), range: run)
                }
            case .strike:
                target.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: localContent)
            case .highlight:
                target.addAttribute(.backgroundColor, value: typography.highlightBackground, range: localContent)
            case .code:
                target.addAttributes(typography.inlineCodeAttributes, range: localContent)
            default: break
            }
            for delimiter in [span.opening, span.closing] {
                let visible = NSIntersectionRange(dirty, projection.visibleRange(for: delimiter))
                guard visible.length > 0 else { continue }
                target.addAttributes(typography.markupAttributes,
                                     range: NSRange(location: visible.location - origin, length: visible.length))
            }
        }
    }

    private func styleBody(
        _ projection: MarkdownProjection, in dirty: NSRange,
        target: NSMutableAttributedString, origin: Int
    ) -> [PreviewTable] {
        var tables = [PreviewTable]()
        let text = projection.visible as NSString
        let source = projection.source as NSString
        var position = dirty.location
        let fences = projection.syntax?.fences ?? []
        let dirtyEnd = NSMaxRange(dirty)
        while position < dirtyEnd {
            let range = text.lineRange(for: NSRange(location: position, length: 0))
            position = NSMaxRange(range)
            let localRange = NSRange(location: range.location - origin, length: range.length)
            if !fences.isEmpty, fences.contains(projection.sourceRange(for: range).location) {
                target.addAttributes(typography.codeBlockAttributes, range: localRange)
                continue
            }
            // Skip ordinary prose without parsing its prefix.
            let first = text.character(at: range.location)
            if first == 124 {
                // Inspect the entire block once. Reflow includes adjacent rows.
                if range.location > 0 {
                    let before = text.lineRange(for: NSRange(location: range.location - 1, length: 0))
                    if text.character(at: before.location) == 124 { continue }
                }
                if let table = PreviewTable(projection, at: range.location), dirty.encloses(table.range) {
                    tables.append(table)
                    target.addAttribute(.font, value: typography.semiboldFont, range: localRange)
                    // One tint per logical row keeps wrapped cells together
                    // in Quick Edit. Inline highlights paint over it.
                    for index in stride(from: 3, to: table.rows.count, by: 2) {
                        let row = table.rows[index]
                        let contents = NSUnionRange(row[0], row[row.count - 1])
                        target.addAttribute(.backgroundColor, value: typography.tableStripeBackground,
                                            range: NSRange(location: contents.location - origin, length: contents.length))
                    }
                    position = NSMaxRange(table.range)
                }
                continue
            }
            guard [9, 32, 35, 42, 43, 45, 62].contains(first) || (48...57).contains(first) else { continue }
            // A visible alias starting with a marker is still a link.
            let sourceLine = projection.sourceRange(for: range)
            let line = source.substring(with: sourceLine)
            let inList = projection.syntax?.indentedListText.contains(sourceLine.location) == true
            let block = MarkdownBlock(line, indentedListText: inList)
            // Prefixes are parsed in the file, attributes belong to the view.
            func visiblePrefix() -> NSRange {
                let raw = NSRange(location: sourceLine.location, length: block.prefix.utf16.count)
                let visible = NSIntersectionRange(range, projection.visibleRange(for: raw))
                return visible.length > 0
                    ? NSRange(location: visible.location - origin, length: visible.length)
                    : NSRange(location: 0, length: 0)
            }
            if block.isIndentedCode {
                target.addAttributes(typography.codeBlockAttributes, range: localRange)
            } else if case .heading(let level) = block.kind, let marker = line.firstIndex(of: "#") {
                target.addAttributes([.font: typography.headingFont(level),
                                      .paragraphStyle: typography.headingParagraph(level)], range: localRange)
                let syntax = NSRange(location: localRange.location + marker.utf16Offset(in: line), length: level)
                target.addAttributes([.font: typography.markupFont, .foregroundColor: WorkspaceTheme.mutedNS,
                                      .baselineOffset: typography.headingSyntaxOffset(level)], range: syntax)
            } else if block.quoted, let marker = line.firstIndex(of: ">") {
                target.addAttributes([.foregroundColor: WorkspaceTheme.mutedNS,
                                      .paragraphStyle: typography.quoteParagraph], range: localRange)
                let syntax = NSRange(location: localRange.location + marker.utf16Offset(in: line), length: 1)
                target.addAttribute(.foregroundColor, value: WorkspaceTheme.accentNS, range: syntax)
                if block.isCallout {
                    let tint = CalloutKind(prefix: block.prefix).map { NSColor($0.tint) } ?? WorkspaceTheme.accentNS
                    target.addAttribute(.foregroundColor, value: tint, range: visiblePrefix())
                    target.addAttribute(.font, value: typography.semiboldFont, range: localRange)
                }
            }
            if let marker = block.taskMarker {
                let box = NSRange(location: localRange.location + marker.location, length: marker.length)
                target.addAttributes([.foregroundColor: WorkspaceTheme.accentNS,
                                      .font: marker.length == 5 ? typography.boxFont : typography.codeFont,
                                      .cursor: NSCursor.pointingHand, Self.taskBox: true], range: box)
            }
            if block.isList, !block.quoted, !block.prefix.contains("\t") {
                let prefixRange = visiblePrefix()
                let paragraph: NSParagraphStyle
                if prefixRange.length == block.prefix.utf16.count {
                    let markerLength = block.taskMarker?.length ?? 0
                    paragraph = typography.listParagraph(for: block.prefix, taskMarkerLength: markerLength) {
                        target.attributedSubstring(from: prefixRange).size().width
                    }
                } else {
                    paragraph = typography.listParagraph(headIndent: target.attributedSubstring(from: prefixRange).size().width)
                }
                target.addAttribute(.paragraphStyle, value: paragraph, range: localRange)
            }
        }
        return tables
    }

    /// Distribute the space in each column after measuring the final fonts.
    /// No tabs or padding characters are added to the draft or clipboard.
    private func align(_ table: PreviewTable, target: NSMutableAttributedString, origin: Int) {
        let widths = table.rows.map { cells in
            cells.map { cell in
                target.attributedSubstring(from: NSRange(location: cell.location - origin, length: cell.length)).size().width
            }
        }
        let minimum = min(5.5 * CGFloat(typography.size), typography.width / CGFloat(widths[0].count) - 8)
        let columns = widths[0].indices.map { column in
            max(minimum, (widths.map { $0[column] }.max() ?? 0).rounded(.up))
        }
        for (i, row) in table.rows.enumerated() {
            target.addAttributes(typography.tablePipeAttributes,
                                 range: NSRange(location: row[0].location - 1 - origin, length: 1))
            for (j, cell) in row.enumerated() {
                let localCell = NSRange(location: cell.location - origin, length: cell.length)
                target.addAttributes(typography.tablePipeAttributes,
                                     range: NSRange(location: NSMaxRange(localCell), length: 1))
                if i == 1 {
                    target.addAttributes(typography.tableSeparatorAttributes, range: localCell)
                }
                let space = columns[j] - widths[i][j]
                guard space > 0 else { continue }
                target.addAttribute(.kern, value: space, range: NSRange(location: NSMaxRange(localCell) - 1, length: 1))
            }
        }
    }
}
