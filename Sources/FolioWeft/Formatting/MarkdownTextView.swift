import AppKit
import FolioWeftCore

final class MarkdownTextView: NSTextView {
    let markdownStorage: NSTextStorage
    let editHistory: UndoManager = {
        let undo = UndoManager()
        undo.groupsByEvent = false
        return undo
    }()
    var typography = EditorTypography.cached(EditorTypography.standard) {
        didSet {
            (layoutManager as? MarkdownLayoutManager)?.rhythm = typography.rhythm
            let baseParagraph = isSourceMode ? typography.codeParagraph : typography.bodyParagraph
            if defaultParagraphStyle != baseParagraph { defaultParagraphStyle = baseParagraph }
            syncTypingAttributes()
        }
    }
    var isSourceMode = false
    var unclosedFenceOpening: Int?
    private(set) var links: [MarkdownProjection.Link] = []
    private var settingMarkedText = false
    var isComposing: Bool { settingMarkedText || hasMarkedText() }
    var followLink: ((NoteLink) -> Void)?
    var resolveWiki: ((Int) -> NoteLink?)?
    var unresolvedWiki: (() -> Void)?
    var quickEditLink: ((NoteLink) -> Void)?
    var editingBoundary: (() -> Void)?
    var checkLinks: (() -> Void)?
    var toggleBox: ((Int) -> Bool)?
    var pasteLink: ((String) -> Bool)?
    var pdfDrop: PDFDrop?
    var literalPaste = false
    var compositionEnded: (() -> Void)?
    var markdownForSelection: (([NSRange]) -> String?)?
    var didCopy: ((NSPasteboard, [NSRange]) -> Void)?
    /// Text copied from another note, with its links rewritten for this one.
    var copiedText: ((NSPasteboard) -> String?)?
    var focusChanged: (() -> Void)?
    var formatCommand: ((MarkdownCommand) -> Void)?
    var controlCommand: ((EditorControls.Command) -> Bool)?
    var formattingStatus: (() -> FormattingStatus)?
    var paintSelection: (() -> Void)?
    private(set) var brush: MarkdownBrush?
    private var sampleRange = NSRange()
    private var paintAnchor: Int?
    var hasPaintTarget: Bool {
        brush != nil && selectedRanges.count == 1 && selectedRange().length > 0 && selectedRange() != sampleRange
    }

    func beginPaint(_ brush: MarkdownBrush) {
        guard !isComposing, selectedRanges.count == 1 else { return }
        suggestions = nil
        self.brush = brush
        sampleRange = selectedRange()
        focusChanged?()
    }

    func cancelPaint() {
        guard brush != nil else { return }
        brush = nil
        paintAnchor = nil
        focusChanged?()
    }
    var moveTableCell: ((Bool) -> Bool)?
    var continueList: (() -> Bool)?
    var suggestions: WikiSuggestions? {
        willSet { suggestions?.close() }
        didSet { if oldValue != nil && suggestions == nil { focusChanged?() } }
    }
    private var headerNewline: String?
    private struct LinkPress {
        let point: NSPoint
        let anchor: Int
        let span: MarkdownProjection.Link
        var dragging = false
    }
    private var linkPress: LinkPress?

    override func draw(_ dirtyRect: NSRect) {
        let layout = layoutManager as? MarkdownLayoutManager
        if !isComposing {
            layout?.preview = .init(selections: selectedRanges.map(\.rangeValue),
                                    size: CGFloat(typography.size),
                                    lineHeight: typography.bodyLineHeight)
        }
        defer { layout?.preview = nil }
        super.draw(dirtyRect)
    }

    var isSelectionVisible: Bool {
        guard let layoutManager, let textContainer else { return false }
        let rect = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: textContainer)
        let visible = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let selection = selectedRange()
        return visible.encloses(selection) || visible.overlapsInterior(of: selection)
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        focusChanged?()
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result {
            cancelPaint()
            suggestions = nil
            editingBoundary?()
        }
        focusChanged?()
        return result
    }

    override func insertNewline(_ sender: Any?) {
        guard !isComposing, selectedRanges.count == 1 else { super.insertNewline(sender); return }
        let selection = selectedRange()
        let text = markdownStorage.mutableString
        let caret = NSRange(location: selection.location, length: 0)
        var start = 0, end = 0, contents = 0
        text.getLineStart(&start, end: &end, contentsEnd: &contents, for: caret)
        // A structural Return must validate the current source. Plain prose
        // can take the native edit path even while a large parse is pending.
        let structural = selection.length == 0 && NSApp.currentEvent?.modifierFlags.contains(.shift) != true
            && mayContinue(text, from: start, at: caret.location, until: contents)

        // AppKit inserts LF by default. Keep the current line ending, or
        // inherit the preceding one on the last line (including a hidden header).
        if contents == end, start > 0 {
            text.getLineStart(nil, end: &end, contentsEnd: &contents, for: NSRange(location: start - 1, length: 0))
        }
        let newline = contents < end ? text.substring(with: NSRange(location: contents, length: end - contents))
                                     : headerNewline ?? "\n"
        if structural, continueList?() == true { return }
        if newline != "\n" {
            insertText(newline, replacementRange: selectedRange())
            return
        }
        super.insertNewline(sender)
    }

    private func mayContinue(_ text: NSString, from start: Int, at caret: Int, until end: Int) -> Bool {
        // A closing delimiter (including padded inline code), a quote,
        // a list item or an indented continuation can change Return.
        if caret < end, [32, 42, 61, 95, 96, 126].contains(text.character(at: caret)) { return true }
        guard start < end else { return false }
        let first = text.character(at: start)
        return [9, 32, 42, 43, 45, 62].contains(first) || (48...57).contains(first)
    }

    // AppKit still asks for a native manager while preparing an edit when
    // allowsUndo is false. Use only our source-coordinate history.
    override var undoManager: UndoManager? { nil }

    init() {
        let storage = NSTextStorage()
        let layout = MarkdownLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        markdownStorage = storage
        super.init(frame: .zero, textContainer: container)
        layout.rhythm = typography.rhythm
        isEditable = true
        isSelectable = true
        isRichText = false
        importsGraphics = false
        // Undo is tracked in Markdown coordinates so it survives a change of view.
        allowsUndo = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = .width
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        textContainerInset = NSSize(width: EditorTypography.inset, height: 22)
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        backgroundColor = WorkspaceTheme.canvasNS
        insertionPointColor = WorkspaceTheme.accentNS
        linkTextAttributes = Self.linkAttributes
        font = typography.bodyFont
        textColor = WorkspaceTheme.textNS
        defaultParagraphStyle = typography.bodyParagraph
        typingAttributes = typography.bodyAttributes
        setAccessibilityLabel("Markdown Editor")
        setAccessibilityIdentifier("markdown-editor")
    }

    required init?(coder: NSCoder) { nil }

    // The standard Edit menu uses these responder-chain actions. Each tab
    // has its own history instead of using the window's default manager.
    @objc func undo(_ sender: Any?) {
        guard !isComposing else { return }
        cancelPaint()
        editHistory.undo()
    }

    @objc func redo(_ sender: Any?) {
        guard !isComposing else { return }
        cancelPaint()
        editHistory.redo()
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        undoActionAvailable(item.action) ?? super.validateMenuItem(item)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        undoActionAvailable(item.action) ?? super.validateUserInterfaceItem(item)
    }

    private func undoActionAvailable(_ action: Selector?) -> Bool? {
        switch action {
        case #selector(undo(_:)): editHistory.canUndo
        case #selector(redo(_:)): editHistory.canRedo
        default: nil
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, !isComposing,
              window?.isKeyWindow == true, window?.attachedSheet == nil, NSApp.modalWindow == nil else {
            return super.performKeyEquivalent(with: event)
        }

        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control, .function])
        let letter = event.charactersIgnoringModifiers?.lowercased()
        if let action = EditorControls.command(letter, modifiers: modifiers) {
            if event.isARepeat, !action.repeats { return true }
            if controlCommand?(action) == true { return true }
        }
        if let command = MarkdownCommand.matching(event), let formatCommand {
            if !event.isARepeat { formatCommand(command) }
            return true
        }
        guard letter == "z" else { return super.performKeyEquivalent(with: event) }
        switch modifiers {
        case .command where editHistory.canUndo:
            undo(nil)
            return true
        case [.command, .shift] where editHistory.canRedo:
            redo(nil)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    func resolve(_ span: MarkdownProjection.Link) -> NoteLink? {
        switch span.reference {
        case .file(let link): link
        case .wiki: resolveWiki?(span.sourceRange.location)
        }
    }

    func open(_ span: MarkdownProjection.Link) {
        guard let link = resolve(span) else { unresolvedWiki?(); return }
        followLink?(link)
    }

    func link(atCharacter index: Int) -> MarkdownProjection.Link? {
        var low = 0, high = links.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(links[mid].visibleRange) <= index { low = mid + 1 }
            else { high = mid }
        }
        guard low < links.count, NSLocationInRange(index, links[low].visibleRange) else { return nil }
        return links[low]
    }

    func link(at point: NSPoint) -> MarkdownProjection.Link? {
        guard let index = character(at: point) else { return nil }
        return link(atCharacter: index)
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !stillSelecting { syncTypingAttributes() }
    }

    func syncTypingAttributes() {
        guard !isComposing else { return }
        let base = isSourceMode ? typography.sourceAttributes : typography.bodyAttributes
        let length = markdownStorage.length
        guard length > 0 else {
            typingAttributes = base
            return
        }
        let caret = min(max(selectedRange().location, 0), length)
        let text = markdownStorage.mutableString

        if isSourceMode {
            var attrs = base
            let sample = caret < length ? caret : length - 1
            if let color = markdownStorage.attribute(.foregroundColor, at: sample, effectiveRange: nil) as? NSColor,
               color == WorkspaceTheme.mutedNS {
                attrs[.foregroundColor] = WorkspaceTheme.mutedNS
            }
            typingAttributes = attrs
            return
        }

        let lastUnit = text.character(at: length - 1)
        if caret == length && (lastUnit == 10 || lastUnit == 13 || lastUnit == 0x0085 || lastUnit == 0x2029) {
            let prevPara = markdownStorage.attribute(.paragraphStyle, at: length - 1, effectiveRange: nil) as? NSParagraphStyle
            if prevPara === typography.codeParagraph, let openLocation = unclosedFenceOpening {
                let prevLine = text.lineRange(for: NSRange(location: length - 1, length: 0))
                let trimmed = text.substring(with: prevLine).trimmingCharacters(in: .whitespacesAndNewlines)
                let closesFence = prevLine.location > openLocation && trimmed.count >= 3
                    && (trimmed.allSatisfy({ $0 == "`" }) || trimmed.allSatisfy({ $0 == "~" }))
                typingAttributes = closesFence ? base : typography.sourceAttributes
            } else {
                typingAttributes = base
            }
            return
        }

        let lineRange = text.lineRange(for: NSRange(location: min(caret, length - 1), length: 0))
        let lineParagraph = (markdownStorage.attribute(.paragraphStyle, at: lineRange.location, effectiveRange: nil) as? NSParagraphStyle)
            ?? typography.bodyParagraph
        if lineParagraph === typography.codeParagraph {
            typingAttributes = typography.sourceAttributes
            return
        }

        var attrs: [NSAttributedString.Key: Any] = [
            .paragraphStyle: lineParagraph,
            .foregroundColor: WorkspaceTheme.textNS,
            .font: typography.headingFont(forLineHeight: lineParagraph.minimumLineHeight) ?? typography.bodyFont,
        ]

        func isNonInheritableMarker(_ sampled: [NSAttributedString.Key: Any]) -> Bool {
            if let font = sampled[.font] as? NSFont,
               font == typography.markupFont || font == typography.boxFont {
                return true
            }
            if sampled[Self.taskBox] != nil || sampled[.link] != nil || sampled[.underlineStyle] != nil
                || sampled[.strikethroughColor] != nil {
                return true
            }
            if let color = sampled[.foregroundColor] as? NSColor, color == typography.tableRuleColor {
                return true
            }
            return false
        }

        func inherit(from sampled: [NSAttributedString.Key: Any]) {
            if let font = sampled[.font] as? NSFont, typography.isStandardFont(font) {
                attrs[.font] = font
            }
            if let color = sampled[.foregroundColor] as? NSColor, color != WorkspaceTheme.accentNS {
                attrs[.foregroundColor] = color
            }
            if let background = sampled[.backgroundColor] {
                attrs[.backgroundColor] = background
            }
            if let strike = sampled[.strikethroughStyle] {
                attrs[.strikethroughStyle] = strike
            }
        }

        let primaryIndex = caret > lineRange.location ? caret - 1 : (caret < NSMaxRange(lineRange) ? caret : nil)
        if let index = primaryIndex {
            let sampled = markdownStorage.attributes(at: index, effectiveRange: nil)
            if !isNonInheritableMarker(sampled) {
                inherit(from: sampled)
            } else if index == caret - 1, caret < NSMaxRange(lineRange) {
                let next = markdownStorage.attributes(at: caret, effectiveRange: nil)
                if !isNonInheritableMarker(next) {
                    inherit(from: next)
                }
            }
        }

        if lineParagraph == typography.quoteParagraph,
           attrs[.foregroundColor] as? NSColor == WorkspaceTheme.textNS {
            attrs[.foregroundColor] = WorkspaceTheme.mutedNS
        }
        typingAttributes = attrs
    }

    override func mouseDown(with event: NSEvent) {
        suggestions = nil
        linkPress = nil
        editingBoundary?()
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if brush != nil, !isComposing, modifiers.isEmpty, window?.firstResponder === self {
            // While painting, drag selects even over a link or a checkbox.
            // No edit is triggered by keyboard selection or AX focus changes.
            let anchor = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            guard anchor <= markdownStorage.length else { cancelPaint(); return }
            paintAnchor = anchor
            setSelectedRange(NSRange(location: anchor, length: 0))
            return
        }
        if modifiers != .shift { cancelPaint() }
        if !isComposing, modifiers == .command || modifiers.isEmpty {
            checkLinks?()
            let point = convert(event.locationInWindow, from: nil)
            if let index = character(at: point) {
                var marker = NSRange()
                if modifiers.isEmpty,
                   markdownStorage.attribute(Self.taskBox, at: index, effectiveRange: &marker) != nil {
                    window?.makeFirstResponder(self)
                    if toggleBox?(NSMaxRange(marker) - 2) == true { return }
                }
                if let span = link(atCharacter: index),
                   modifiers == .command || span.isRendered {
                    if modifiers == .command { open(span) }
                    else {
                        // AppKit would drag the link as a URL. Let the writer
                        // select its text instead. Only a click follows it.
                        linkPress = LinkPress(point: event.locationInWindow,
                                              anchor: characterIndexForInsertion(at: point), span: span)
                    }
                    return
                }
            }
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if let paintAnchor {
            autoscroll(with: event)
            select(from: paintAnchor, to: event, continuing: true)
            return
        }
        guard let press = linkPress else { super.mouseDragged(with: event); return }
        if !press.dragging {
            let point = event.locationInWindow
            guard hypot(point.x - press.point.x, point.y - press.point.y) >= 3 else { return }
            window?.makeFirstResponder(self)
            linkPress?.dragging = true
        }
        autoscroll(with: event)
        select(from: press.anchor, to: event, continuing: true)
    }

    override func mouseUp(with event: NSEvent) {
        if let anchor = paintAnchor {
            paintAnchor = nil
            select(from: anchor, to: event, continuing: false)
            if hasPaintTarget { paintSelection?() }
            return
        }
        guard let press = linkPress else { super.mouseUp(with: event); return }
        linkPress = nil
        if press.dragging {
            select(from: press.anchor, to: event, continuing: false)
        } else if let index = character(at: convert(event.locationInWindow, from: nil)),
                  NSLocationInRange(index, press.span.visibleRange) {
            open(press.span)
        }
    }

    private func select(from anchor: Int, to event: NSEvent, continuing: Bool) {
        let end = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        guard anchor <= markdownStorage.length, end <= markdownStorage.length else { return }
        setSelectedRange(NSRange(location: min(anchor, end), length: abs(end - anchor)),
                         affinity: end < anchor ? .upstream : .downstream, stillSelecting: continuing)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        suggestions = nil
        cancelPaint()
        settingMarkedText = true
        defer { settingMarkedText = false }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func unmarkText() {
        let hadMarkedText = hasMarkedText()
        super.unmarkText()
        if hadMarkedText {
            syncTypingAttributes()
            compositionEnded?()
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let hadMarkedText = hasMarkedText()
        let before = selectedRange()
        super.insertText(string, replacementRange: replacementRange)
        if hadMarkedText && !hasMarkedText() { compositionEnded?() }
        guard !hadMarkedText, !isComposing, window?.firstResponder === self,
              NSApp.currentEvent?.type == .keyDown, NSApp.currentEvent?.modifierFlags.contains(.command) == false,
              (string as? String ?? (string as? NSAttributedString)?.string) == "[",
              selectedRanges.count == 1, before.length == 0, before.location > 0,
              selectedRange().location == before.location + 1,
              markdownStorage.mutableString.character(at: before.location - 1) == 91 else { return }
        suggestions = WikiSuggestions(start: before.location - 1)
    }

    override func doCommand(by selector: Selector) {
        if brush != nil, selector == #selector(NSResponder.cancelOperation(_:)) {
            cancelPaint()
            return
        }
        if let suggestions {
            if suggestions.handle(selector, editor: self) { return }
            if selector != #selector(NSResponder.deleteBackward(_:)) { self.suggestions = nil }
        }
        let backwards = selector == #selector(NSResponder.insertBacktab(_:))
        if (backwards || selector == #selector(NSResponder.insertTab(_:))),
           !isComposing, brush == nil, selectedRanges.count == 1, moveTableCell?(backwards) == true { return }
        super.doCommand(by: selector)
    }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let ranges = selectedRanges.map(\.rangeValue)
        if type == .string, let markdown = markdownForSelection?(ranges) {
            didCopy?(pasteboard, ranges)
            return pasteboard.setString(markdown, forType: type)
        }
        return super.writeSelection(to: pasteboard, type: type)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        literalPaste = true
        defer { literalPaste = false }
        super.pasteAsPlainText(sender)
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        suggestions = nil
        if !literalPaste, !isComposing, selectedRange().length > 0, type == .string,
           let text = pasteboard.string(forType: type), text.prefix(4).lowercased() == "http",
           pasteLink?(text) == true { return true }
        if !literalPaste, type == .string, let text = copiedText?(pasteboard) {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            if board.setString(text, forType: type) { return super.readSelection(from: board, type: type) }
        }
        return super.readSelection(from: pasteboard, type: type)
    }

    private func pdfs(in drag: NSDraggingInfo?) -> [URL]? {
        guard pdfDrop != nil, let drag else { return nil }
        return PDFDrop.files(on: drag.draggingPasteboard)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let pdfDrop, pdfs(in: sender) != nil else { return super.draggingEntered(sender) }
        return pdfDrop.hover(true) ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let pdfDrop, pdfs(in: sender) != nil else { return super.draggingUpdated(sender) }
        return pdfDrop.hover(true) ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        _ = pdfDrop?.hover(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        pdfs(in: sender) != nil || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let pdfDrop, let files = pdfs(in: sender) else { return super.performDragOperation(sender) }
        let ready = pdfDrop.hover(true)
        _ = pdfDrop.hover(false)
        if ready { pdfDrop.add(files) }
        return ready
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if pdfs(in: sender) == nil { super.concludeDragOperation(sender) }
    }

    private func character(at point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer else { return nil }
        let origin = textContainerOrigin
        let location = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layoutManager.glyphIndex(for: location, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs,
              layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1),
                                         in: textContainer).contains(location)
        else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        return index < markdownStorage.length ? index : nil
    }

    func trackLinks(in projection: MarkdownProjection) {
        linkPress = nil
        if projection.syntax == nil { suggestions?.suspend() }
        links = projection.links
        if projection.syntax != nil {
            headerNewline = projection.hiddenPrefix > 0
                ? projection.source.first(where: \.isNewline).map(String.init) : nil
        }
    }
}
