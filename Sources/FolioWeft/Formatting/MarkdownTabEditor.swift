import AppKit
import FolioWeftCore

/// UTF-16 offsets in the saved Markdown. Keep the top line independent of
/// the insertion point, which may be many screens away from the reader.
struct EditorReadingPosition: Codable, Equatable, Sendable {
    let sha256: String
    let sourceMode: Bool
    let firstCharacter: Int?
    let lineOffset: Double
    let caret: Int
}

@MainActor
final class MarkdownTabEditor: NSObject, NSTextViewDelegate {
    private struct Typing {
        enum Kind { case insert, backwardDelete, forwardDelete, composition }
        let kind: Kind
        let nextCaret: Int
    }

    private struct PendingEdit {
        let selections: [NSRange]
        let after: MarkdownProjection
        let edit: MarkdownProjection.Edit?
        let continuesTyping: Bool
        let typing: Typing?
    }

    let scrollView = MarkdownScrollView()
    var lastLocation: MarkdownScrollView.Location?
    var lastFormatting: FormattingStatus?
    let textView = MarkdownTextView()
    var acceptsEdit: ((String) -> Bool)?
    var textChanged: ((String) -> Void)?
    var formattingChanged: (() -> Void)?
    var source: String? { projection?.source }
    var document: NoteDocument? { projection?.syntax?.document }

    private var path: VaultPath?
    private(set) var sourceMode = false
    private(set) var projection: MarkdownProjection? {
        didSet { lastFormatting = nil }
    }
    private var pendingEdit: PendingEdit?
    private var typing: Typing?
    private var typingRevision: MarkdownRevision?
    private var draftEditGroup: UUID?
    private var applyingSnapshot = false
    private var refreshScheduled = false
    private let parser = MarkdownReparser()
    private var parsing: Task<Void, Never>?
    private var reflow: MarkdownReflow?
    // Restore exact source or alias offsets on a round trip with no intervening
    // edit or selection change, even if the other view could only show a caret.
    private var previousModeSelection: [NSRange]?

    override init() {
        super.init()
        textView.delegate = self
        textView.focusChanged = { [weak self] in self?.formattingChanged?() }
        textView.formattingStatus = { [weak self] in FormattingStatus(selection: self?.selection()) }
        textView.editingBoundary = { [weak self] in self?.endTypingGroup() }
        textView.checkLinks = { [weak self] in self?.finishParsing() }
        textView.toggleBox = { [weak self] in self?.toggleBox(at: $0) ?? false }
        textView.moveTableCell = { [weak self] in self?.moveTableCell(backwards: $0) ?? false }
        textView.pasteLink = { [weak self] value in
            guard let self, let selection = self.selection(), let draft = selection.linkForPaste(value),
                  let change = draft.change() else { return false }
            return self.apply(change, to: selection, name: "Paste Link", link: draft)
        }
        textView.compositionEnded = { [weak self] in self?.scheduleRefresh() }
        textView.markdownForSelection = { [weak self] ranges in
            guard let projection = self?.projection else { return nil }
            return ranges.map(projection.sourceText(for:)).joined(separator: "\n")
        }
        scrollView.documentView = textView
    }

    func copied(_ ranges: [NSRange], history: VaultMoves.WorkspaceHistory?) -> CopiedMarkdown? {
        guard let projection, let path,
              let document = document ?? (try? NoteDocument(path: path, bytes: Data(projection.source.utf8))) else { return nil }
        return CopiedMarkdown(ranges.map { projection.sourceRange(for: projection.expandingLinkSelection($0)) }, of: document,
                              history: history)
    }

    /// Nil if the text can be pasted as it is.
    func adapted(_ copied: CopiedMarkdown, history: VaultMoves.WorkspaceHistory?, exists: (VaultPath) -> Bool) -> String? {
        guard let path, let projection, textView.selectedRanges.count == 1 else { return nil }
        let selection = projection.sourceRange(for: projection.expandingLinkSelection(textView.selectedRange()))
        return copied.text(replacing: selection, in: projection.source, of: path, history: history, exists: exists)
    }

    func readingPosition() -> EditorReadingPosition? {
        guard let projection, let path, !textView.isComposing, pendingEdit == nil else { return nil }
        let location = lastLocation ?? scrollView.readingLocation
        let top = location?.firstCharacter.flatMap { character -> Int? in
            guard location?.length == textView.markdownStorage.length else { return nil }
            return projection.sourceRange(for: NSRange(location: character, length: 0)).location
        }
        let caret = NSRange(location: textView.selectedRange().location, length: 0)
        return EditorReadingPosition(
            sha256: SourceObservation(path: path, bytes: Data(projection.source.utf8)).sha256,
            sourceMode: sourceMode, firstCharacter: top, lineOffset: Double(location?.lineOffset ?? 0),
            caret: projection.sourceRange(for: caret).location
        )
    }

    func resume(_ position: EditorReadingPosition) -> MarkdownScrollView.Location? {
        guard let projection, let path, position.sourceMode == sourceMode,
              SourceObservation(path: path, bytes: Data(projection.source.utf8)).sha256 == position.sha256
        else { return nil }
        func visible(_ offset: Int) -> NSRange? {
            let source = NSRange(location: offset, length: 0)
            guard source.valid(in: projection.source) else { return nil }
            let range = projection.visibleRange(for: source)
            return range.valid(in: projection.visible) ? range : nil
        }
        // A restored selection must never cause the next keystroke to replace text.
        if let caret = visible(position.caret) { textView.setSelectedRange(caret) }
        let top = position.firstCharacter.flatMap(visible)?.location
        // No prior window geometry. Always rewrap around the saved character
        // and never scroll the caret into view as a side effect of restoration.
        return MarkdownScrollView.Location(
            origin: .zero, size: .zero, textWidth: 0, pointSize: textView.typography.size, firstCharacter: top,
            lineOffset: abs(position.lineOffset) <= 128 ? position.lineOffset : 0,
            length: textView.markdownStorage.length, visibleSelection: nil
        )
    }

    private func finishParsing() {
        // A key can arrive before AppKit's deferred restyle after typing or paste.
        guard !applyingSnapshot, !textView.isComposing, pendingEdit == nil, let path,
              let projection, projection.syntax == nil,
              textView.markdownStorage.mutableString.isEqual(to: projection.visible) else { return }
        show(MarkdownProjection(projection.source, at: path, sourceMode: sourceMode),
             selecting: sourceSelections, afterTyping: true)
    }

    func selection() -> MarkdownSelection? {
        finishParsing()
        guard !applyingSnapshot, !textView.isComposing, pendingEdit == nil,
              textView.selectedRanges.count == 1, let projection,
              textView.markdownStorage.mutableString.isEqual(to: projection.visible) else { return nil }
        return MarkdownSelection(projection: projection, visible: textView.selectedRange())
    }

    func wikiCompletion() -> WikiCompletion? {
        guard let start = textView.suggestions?.start, let projection, projection.syntax != nil,
              !applyingSnapshot, !textView.isComposing, pendingEdit == nil,
              textView.selectedRanges.count == 1 else { return nil }
        return WikiCompletion(projection: projection, start: start, caret: textView.selectedRange())
    }

    /// Building the state of every command over thousands of selected lines
    /// can otherwise stall Select All, dragging and the subsequent keystroke.
    func inspectLongSelection(in tab: UUID, update: @escaping (FormattingStatus) -> Void) -> Task<Void, Never>? {
        let range = textView.selectedRange()
        guard range.length >= 8_192, textView.selectedRanges.count == 1, let projection,
              projection.syntax != nil, pendingEdit == nil else { return nil }
        return Task { [weak self, parser] in
            // Avoid queuing obsolete scans while dragging.
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled, let status = await parser.inspect(projection, in: range, tab: tab),
                  !Task.isCancelled, let self, self.textView.selectedRange() == range,
                  self.source?.sameUTF8(projection.source) == true else { return }
            update(status)
        }
    }

    func navigation(_ tab: UUID) -> NoteNavigation? {
        finishParsing()
        guard let projection, projection.syntax != nil, !textView.isComposing else { return nil }
        return NoteNavigation(tab: tab, projection: projection, sourceMode: sourceMode,
                              caret: textView.selectedRange().location)
    }

    func reveal(_ range: NSRange) {
        guard range.valid(in: textView.string) else { return }
        endTypingGroup()
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        textView.showFindIndicator(for: range)
    }

    private func moveTableCell(backwards: Bool) -> Bool {
        guard !sourceMode, !applyingSnapshot, pendingEdit == nil else { return false }
        let text = textView.string as NSString
        let start = textView.selectedRange().location
        guard start >= 0, start < text.length else { return false }
        let line = text.lineRange(for: NSRange(location: start, length: 0))
        guard line.length > 0, text.character(at: line.location) == 124 else { return false }
        finishParsing()
        let current = textView.selectedRange()
        guard let projection, let table = PreviewTable(projection, at: current.location),
              let target = table.destination(from: current, backwards: backwards, in: projection.visible as NSString),
              target.valid(in: textView.string) else { return false }
        endTypingGroup()
        textView.setSelectedRange(target)
        textView.scrollRangeToVisible(target)
        return true
    }

    private func toggleBox(at offset: Int) -> Bool {
        guard !sourceMode, !textView.isComposing, let projection,
              let item = MarkdownSelection(projection: projection, visible: NSRange(location: offset, length: 0)),
              let line = item.lines.first, let task = line.block.taskStatus,
              abs(item.range.location - line.range.location - task.offset) <= 1,
              let change = item.plan(.toggleTask).change else { return false }
        // A click is a control action. Leave the insertion point in the
        // label, where the writer can continue without editing the marker.
        let click = MarkdownChange(range: change.range, replacement: change.replacement,
                                   selection: NSRange(location: line.body.location, length: 0))
        return apply(click, to: item, name: MarkdownCommand.toggleTask.title)
    }

    func apply(_ change: MarkdownChange, to selection: MarkdownSelection, name: String,
               link: MarkdownLinkDraft? = nil) -> Bool {
        guard let projection, acceptsEdit?(projection.source) == true, !textView.isComposing,
              let updated = selection.applying(change, sourceMode: sourceMode, link: link) else { return false }
        endTypingGroup()
        let revision = MarkdownRevision(selections: sourceSelections)
        revision.record(change.range, before: projection.source, after: updated.source)
        registerUndo(revision, name: name)
        show(updated, selecting: [change.selection], restoreSelection: true)
        textView.scrollRangeToVisible(textView.selectedRange())
        textChanged?(updated.source)
        return true
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !applyingSnapshot else { return }
        previousModeSelection = nil
        lastFormatting = nil
        formattingChanged?()
    }

    func sync(path: VaultPath, text: String, sourceMode: Bool, pointSize: Int? = nil,
              openedDocument: NoteDocument? = nil) {
        let zoom = pointSize.map { $0 != textView.typography.size } == true && !textView.isComposing
        if zoom, let pointSize {
            scrollView.rememberLocation()
            textView.typography = EditorTypography.cached(pointSize)
            scrollView.needsLayout = true
        }
        let sourceChanged = projection.map { !$0.source.sameUTF8(text) } ?? true
        guard sourceChanged || self.path != path || self.sourceMode != sourceMode else {
            if zoom {
                finishParsing()
                if let projection { textView.styleMarkdown(projection, sourceMode: sourceMode, freshText: true) }
            }
            return
        }
        let selectedSource = sourceSelections
        let pathChanged = self.path != path
        let changingMode = !sourceChanged && !pathChanged && self.sourceMode != sourceMode
        let previous = changingMode && projection?.syntax != nil ? textView.selectedRanges.map(\.rangeValue) : nil
        let reading = changingMode ? scrollView.location() : nil
        let top = reading?.firstCharacter.flatMap { projection?.sourceRange(for: NSRange(location: $0, length: 0)) }
        if sourceChanged {
            // Previous undo operations refer to a different source revision.
            textView.editHistory.removeAllActions()
        }
        endTypingGroup()
        self.path = path
        self.sourceMode = sourceMode
        let next: MarkdownProjection
        if changingMode, let syntax = projection?.syntax {
            next = MarkdownProjection(syntax, sourceMode: sourceMode)
        } else if let openedDocument, openedDocument.path.value.sameUTF8(path.value),
                  openedDocument.markdown.sameUTF8(text) {
            // Opening the tab already parsed these exact bytes at this path.
            next = MarkdownProjection(MarkdownSyntax(openedDocument), sourceMode: sourceMode)
        } else {
            next = MarkdownProjection(text, at: path, sourceMode: sourceMode)
        }
        show(next, selecting: selectedSource, restoringVisible: changingMode ? previousModeSelection : nil,
             fullReplace: changingMode || pathChanged)
        previousModeSelection = previous
        // A link-heavy paragraph can move by whole screens. If the reader has
        // scrolled away from the caret, follow the text at the top instead.
        if let reading {
            if reading.visibleSelection != nil {
                textView.scrollRangeToVisible(textView.selectedRange())
            } else if let top {
                scrollView.restoreTop(at: next.visibleRange(for: top).location, offset: reading.lineOffset)
            }
        }
    }

    func endTypingGroup() {
        typing = nil
        typingRevision = nil
        draftEditGroup = nil
    }

    // Only on permanent tab closure. Changing tabs or windows keeps this
    // editor alive, including the undo chain and any in-flight parse.
    func discardHistory() {
        endTypingGroup()
        parsing?.cancel()
        parsing = nil
        textView.editHistory.removeAllActions()
    }

    func releaseCallbacks() {
        if lastLocation == nil { lastLocation = scrollView.location() }
        endTypingGroup()
        acceptsEdit = nil
        textChanged = nil
        formattingChanged = nil
        textView.cancelPaint()
        textView.paintSelection = nil
        textView.formatCommand = nil
        textView.followLink = nil
        textView.resolveWiki = nil
        textView.unresolvedWiki = nil
        textView.quickEditLink = nil
        textView.pdfDrop = nil
        textView.didCopy = nil
        textView.copiedText = nil
        textView.controlCommand = nil
        textView.continueList = nil
        textView.suggestions = nil
    }

    func updateDraft(before: String, after: String, group: UUID, name: String) {
        guard let path else { return }
        sync(path: path, text: before, sourceMode: sourceMode)
        let selections = sourceSelections
        if draftEditGroup != group {
            endTypingGroup()
            registerUndo(MarkdownRevision(selections: selections, snapshot: before), name: name)
            draftEditGroup = group
        }
        show(MarkdownProjection(after, at: path, sourceMode: sourceMode), selecting: selections)
    }

    func focus(atSourceOffset offset: Int) {
        guard let projection else { return }
        let source = NSRange(location: min(offset, projection.source.utf16.count), length: 0)
        let range = projection.visibleRange(for: source)
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
    }

    func showParagraph(_ source: NSRange, expectedText: String? = nil) {
        finishParsing()
        guard let projection, source.valid(in: projection.source),
              expectedText.map({ projection.source.sameUTF8($0) }) ?? true else { return }
        let visible = projection.visibleRange(for: source)
        guard visible.valid(in: textView.string) else { return }
        // A follow-up keystroke must not replace the entire found paragraph.
        textView.setSelectedRange(NSRange(location: visible.location, length: 0))
        textView.scrollRangeToVisible(visible)
        textView.showFindIndicator(for: visible)
    }

    private var sourceSelections: [NSRange] {
        let ranges = textView.selectedRanges.map(\.rangeValue)
        return projection.map { projection in ranges.map(projection.sourceSelection(for:)) } ?? ranges
    }

    private func show(_ projection: MarkdownProjection, selecting selectedSource: [NSRange],
                      restoreSelection: Bool = false, restoringVisible: [NSRange]? = nil,
                      afterTyping: Bool = false, fullReplace: Bool = false) {
        parsing?.cancel()
        parsing = nil
        if !afterTyping { textView.suggestions = nil }
        if !afterTyping { textView.cancelPaint() }
        applyingSnapshot = true
        previousModeSelection = nil
        defer { applyingSnapshot = false; formattingChanged?() }
        let scrollPosition = scrollView.contentView.bounds.origin
        let changed = !textView.markdownStorage.mutableString.isEqual(to: projection.visible)
        let previousProjection = self.projection
        let activeReflow = reflow
        reflow = nil
        var repaint: NSRange?
        if afterTyping, !changed, let pending = previousProjection {
            repaint = activeReflow?.affected(in: projection, pending: pending)
        }
        self.projection = projection
        var freshText = false
        if changed {
            if !fullReplace,
               let diff = Self.minimalReplacement(from: textView.markdownStorage.mutableString, to: projection.visible as NSString) {
                let storage = textView.markdownStorage
                storage.beginEditing()
                storage.replaceCharacters(in: diff.range, with: diff.text)
                storage.endEditing()
                let insertedLength = (diff.text as NSString).length
                if afterTyping {
                    repaint = activeReflow?.affected(
                        in: projection, afterReplacing: diff.range, withLength: insertedLength
                    )
                } else if let previousProjection {
                    let replaced = NSRange(location: diff.range.location, length: insertedLength)
                    repaint = MarkdownReflow.affected(
                        from: previousProjection, to: projection,
                        editedVisible: replaced, includePreviousLine: diff.range.length > 0,
                        verifyLinkSources: true
                    )
                }
            } else {
                textView.string = projection.visible
                freshText = true
            }
        }
        if let restoringVisible, restoringVisible.allSatisfy({ $0.valid(in: projection.visible) }) {
            textView.selectedRanges = restoringVisible.map(NSValue.init(range:))
        } else if changed || restoreSelection {
            let length = projection.source.utf16.count
            let ranges = selectedSource.map { range in
                let start = min(range.location, length)
                let clamped = NSRange(location: start, length: min(range.length, length - start))
                return NSValue(range: projection.visibleSelection(for: clamped))
            }
            textView.selectedRanges = ranges.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : ranges
        }
        textView.styleMarkdown(projection, sourceMode: sourceMode, repaint: repaint, freshText: freshText)
        if changed || restoreSelection { scrollView.scrollDocument(to: scrollPosition) }
    }

    private static func minimalReplacement(from old: NSString, to new: NSString) -> (range: NSRange, text: String)? {
        let oldLen = old.length
        let newLen = new.length
        guard oldLen > 0, newLen > 0 else { return nil }
        let limit = min(oldLen, newLen)
        let chunkSize = 2_048
        let unitBytes = MemoryLayout<unichar>.stride
        var left = [unichar](repeating: 0, count: chunkSize)
        var right = [unichar](repeating: 0, count: chunkSize)

        var prefix = 0
        while prefix < limit {
            let count = min(chunkSize, limit - prefix)
            old.getCharacters(&left, range: NSRange(location: prefix, length: count))
            new.getCharacters(&right, range: NSRange(location: prefix, length: count))
            if memcmp(left, right, count * unitBytes) == 0 {
                prefix += count
            } else {
                var i = 0
                while i < count && left[i] == right[i] { i += 1 }
                prefix += i
                break
            }
        }

        var suffix = 0
        let remaining = limit - prefix
        while suffix < remaining {
            let count = min(chunkSize, remaining - suffix)
            old.getCharacters(&left, range: NSRange(location: oldLen - suffix - count, length: count))
            new.getCharacters(&right, range: NSRange(location: newLen - suffix - count, length: count))
            if memcmp(left, right, count * unitBytes) == 0 {
                suffix += count
            } else {
                var i = 0
                while i < count && left[count - 1 - i] == right[count - 1 - i] { i += 1 }
                suffix += i
                break
            }
        }
        if prefix > 0 && prefix < oldLen {
            let seq = old.rangeOfComposedCharacterSequence(at: prefix)
            if seq.location < prefix { prefix = seq.location }
        }
        if prefix > 0 && prefix < newLen {
            let seq = new.rangeOfComposedCharacterSequence(at: prefix)
            if seq.location < prefix { prefix = seq.location }
        }
        while suffix > 0 {
            let oldPos = oldLen - suffix
            let newPos = newLen - suffix
            let oldSeq = oldPos < oldLen ? old.rangeOfComposedCharacterSequence(at: oldPos) : NSRange(location: oldPos, length: 0)
            let newSeq = newPos < newLen ? new.rangeOfComposedCharacterSequence(at: newPos) : NSRange(location: newPos, length: 0)
            if oldSeq.location < oldPos || newSeq.location < newPos {
                suffix -= 1
            } else {
                break
            }
        }
        suffix = min(suffix, limit - prefix)
        let removedLen = oldLen - prefix - suffix
        let insertedLen = newLen - prefix - suffix
        if max(oldLen, newLen) > 4_096 && removedLen + insertedLen > max(oldLen, newLen) / 2 {
            return nil
        }
        let range = NSRange(location: prefix, length: removedLen)
        let replacement = new.substring(with: NSRange(location: prefix, length: insertedLen))
        return (range, replacement)
    }

    func textView(
        _ textView: NSTextView, shouldChangeTextInRanges affectedRanges: [NSValue], replacementStrings: [String]?
    ) -> Bool {
        guard !applyingSnapshot, let projection else { return true }
        // A clean file can change underneath the other window during refresh.
        // Don't publish an edit against bytes the session has already replaced.
        guard acceptsEdit?(projection.source) == true else { return false }
        self.textView.cancelPaint()
        guard let replacementStrings else { return true }
        pendingEdit = nil
        let ranges = affectedRanges.map(\.rangeValue)
        let selections = ranges.map(projection.expandingLinkSelection)
        let deletingUnselectedLink = ranges.count == 1 && replacementStrings == [""]
            && textView.selectedRange().length == 0 && projection.includesRenderedLink(ranges[0])
        guard selections == ranges, !deletingUnselectedLink else {
            // A second deliberate edit can replace the selected link in full.
            endTypingGroup()
            textView.selectedRanges = selections.map { NSValue(range: $0) }
            return false
        }
        let edits = zip(ranges, replacementStrings).map { MarkdownProjection.Edit(range: $0, replacement: $1) }
        guard let after = projection.applying(edits) else { return false }

        let prior = sourceSelections
        let currentTyping = edits.count == 1 ? typing(for: edits[0], in: projection, before: prior) : nil
        let continues = currentTyping != nil && typing?.kind == currentTyping?.kind
            && (currentTyping?.kind == .composition ||
                (prior.first?.length == 0 && typing?.nextCaret == prior.first?.location))
        pendingEdit = PendingEdit(selections: prior, after: after, edit: edits.count == 1 ? edits[0] : nil,
                                  continuesTyping: continues, typing: currentTyping)
        return true
    }

    private func typing(for edit: MarkdownProjection.Edit, in projection: MarkdownProjection, before: [NSRange]) -> Typing? {
        let range = projection.sourceRange(for: edit.range)
        let nextCaret = range.location + edit.replacement.utf16.count
        if textView.isComposing { return Typing(kind: .composition, nextCaret: nextCaret) }
        guard let event = NSApp.currentEvent, event.type == .keyDown,
              !event.modifierFlags.contains(.command), let selection = before.first,
              before.count == 1 else { return nil }
        // The first keystroke over a selection starts a fresh typing group.
        // Following keystrokes belong to that same replacement.
        if range == selection, !edit.replacement.isEmpty, !edit.replacement.contains(where: \.isNewline) {
            return Typing(kind: .insert, nextCaret: nextCaret)
        }
        guard selection.length == 0, range.length > 0, edit.replacement.isEmpty else { return nil }
        let kind: Typing.Kind = range.location < selection.location ? .backwardDelete : .forwardDelete
        return Typing(kind: kind, nextCaret: nextCaret)
    }

    func textDidChange(_ notification: Notification) {
        guard !applyingSnapshot, let projection else { return }
        previousModeSelection = nil
        draftEditGroup = nil
        let pending = pendingEdit
        pendingEdit = nil
        let displayed = textView.markdownStorage.mutableString
        let matches = pending.map { displayed.isEqual(to: $0.after.visible) } == true
        let edited = matches ? pending?.after : projection.acceptingUnreportedChange(to: textView.string)
        guard let edited, acceptsEdit?(projection.source) == true else {
            // An unreported mutation crossed hidden markup. Restore the last safe view.
            show(projection, selecting: pending?.selections ?? [])
            return
        }
        if !projection.source.sameUTF8(edited.source) {
            if matches, let pending, let edit = pending.edit {
                let previous = pending.continuesTyping ? typingRevision : nil
                let revision = previous ?? MarkdownRevision(selections: pending.selections)
                revision.record(projection.sourceRange(for: edit.range), before: projection.source, after: edited.source)
                if previous == nil { registerUndo(revision, name: pending.typing != nil ? "Typing" : "Edit") }
                typing = pending.typing
                typingRevision = typing == nil ? nil : revision
                if reflow != nil { reflow?.add(edit) }
                else { reflow = MarkdownReflow(projection, edit: edit) }
            } else {
                endTypingGroup()
                let before = MarkdownRevision(selections: pending?.selections ?? [], snapshot: projection.source)
                registerUndo(before, name: "Edit")
                reflow = nil
            }
            self.projection = edited
            textView.trackLinks(in: edited)
            if !sourceMode, !textView.isComposing, let edit = pending?.edit,
               edit.replacement.contains(where: \.isNewline) {
                resetEmptyNewLineIfNeeded()
            }
            textView.syncTypingAttributes()
            textChanged?(edited.source)
        }
        scheduleRefresh()
    }

    /// Pressing Return after a heading, quote or list in the middle of a note
    /// leaves the displaced newline carrying that block's taller paragraph style
    /// until reprojection runs. Reset an empty non-code line immediately.
    private func resetEmptyNewLineIfNeeded() {
        let storage = textView.markdownStorage
        let caret = textView.selectedRange().location
        guard caret >= 0, caret < storage.length else { return }
        let text = storage.mutableString
        let line = text.lineRange(for: NSRange(location: caret, length: 0))
        guard line.location == caret, line.length <= 2 else { return }
        var contentEnd = 0
        text.getLineStart(nil, end: nil, contentsEnd: &contentEnd, for: line)
        guard contentEnd == line.location else { return }
        let current = storage.attribute(.paragraphStyle, at: line.location, effectiveRange: nil) as? NSParagraphStyle
        guard current != textView.typography.bodyParagraph, current != textView.typography.codeParagraph else { return }
        storage.beginEditing()
        storage.setAttributes(textView.typography.bodyAttributes, range: line)
        storage.endEditing()
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        finishParsing()
        guard let span = self.textView.link(atCharacter: charIndex), span.isRendered else { return true }
        self.textView.open(span)
        return true
    }

    private func scheduleRefresh() {
        parsing?.cancel()
        parsing = nil
        guard !refreshScheduled else { return }
        refreshScheduled = true
        // AppKit finalizes selection and marked-text ranges after its edit callbacks.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            guard !self.textView.isComposing, let path = self.path, let projection = self.projection,
                  projection.syntax == nil else { return }
            let source = projection.source
            let mode = self.sourceMode
            let bytes = source.utf8.count
            if bytes < 16_384 && projection.links.count < 128 {
                self.show(MarkdownProjection(source, at: path, sourceMode: mode),
                          selecting: self.sourceSelections, afterTyping: true)
                return
            }
            let delay = (bytes < 65_536 && projection.links.count < 512) ? 45 : 90
            self.parsing = Task { [weak self, parser = self.parser] in
                // Start after a short pause. Save and Undo already see the exact draft.
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled,
                      let fresh = await parser.parse(source, path: path, sourceMode: mode),
                      !Task.isCancelled, let self, self.path == path, self.sourceMode == mode,
                      !self.textView.isComposing, self.projection?.syntax == nil,
                      self.projection?.source.sameUTF8(source) == true else { return }
                self.show(fresh, selecting: self.sourceSelections, afterTyping: true)
            }
        }
    }

    private func registerUndo(_ revision: MarkdownRevision, name: String) {
        let undo = textView.editHistory
        let newGroup = !undo.isUndoing && !undo.isRedoing
        if newGroup { undo.beginUndoGrouping() }
        undo.registerUndo(withTarget: self) { editor in
            MainActor.assumeIsolated { editor.restore(revision, name: name) }
        }
        undo.setActionName(name)
        if newGroup { undo.endUndoGrouping() }
    }

    private func restore(_ revision: MarkdownRevision, name: String) {
        guard let path, let projection, acceptsEdit?(projection.source) == true,
              let (text, inverse) = revision.restoring(projection.source, selections: sourceSelections) else { return }
        endTypingGroup()
        registerUndo(inverse, name: name)
        show(MarkdownProjection(text, at: path, sourceMode: sourceMode), selecting: revision.selections,
             restoreSelection: true)
        textView.scrollRangeToVisible(textView.selectedRange())
        textChanged?(text)
    }
}
