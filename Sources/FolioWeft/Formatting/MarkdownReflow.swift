import FolioWeftCore
import Foundation

/// A slow parse must never acquire authority over a newer edit. One serial
/// reader per tab also bounds work if typing continues during a long parse.
actor MarkdownReparser {
    func parse(_ text: String, path: VaultPath, sourceMode: Bool) -> MarkdownProjection? {
        guard !Task.isCancelled else { return nil }
        return MarkdownProjection(text, at: path, sourceMode: sourceMode)
    }

    func inspect(_ projection: MarkdownProjection, in range: NSRange, tab: UUID) -> FormattingStatus? {
        guard !Task.isCancelled else { return nil }
        let selection = MarkdownSelection(projection: projection, visible: range)
        guard !Task.isCancelled else { return nil }
        return FormattingStatus(tab: tab, selection: selection)
    }
}

/// Between validated projections AppKit has already shifted the attributes of
/// unchanged text. Repaint whole edited paragraphs only if their neighbours
/// still have the same links, code boundaries and front matter.
struct MarkdownReflow {
    private let original: MarkdownProjection
    private var range: NSRange
    private var hadDeletion: Bool

    init?(_ previous: MarkdownProjection, edit: MarkdownProjection.Edit) {
        guard previous.syntax != nil else { return nil }
        original = previous
        range = NSRange(location: edit.range.location, length: edit.replacement.utf16.count)
        hadDeletion = edit.range.length > 0
    }

    mutating func add(_ edit: MarkdownProjection.Edit) {
        let start = min(range.location, edit.range.location)
        let end = max(NSMaxRange(range), NSMaxRange(edit.range))
        range = NSRange(location: start, length: end - start + edit.replacement.utf16.count - edit.range.length)
        if edit.range.length > 0 { hadDeletion = true }
    }

    func affected(in updated: MarkdownProjection, pending: MarkdownProjection) -> NSRange? {
        guard pending.links.count == updated.links.count,
              zip(pending.links, updated.links).allSatisfy({ $0.visibleRange == $1.visibleRange }) else {
            return Self.affected(from: original, to: updated, editedVisible: range, includePreviousLine: true)
        }
        return Self.affected(from: original, to: updated, editedVisible: range, includePreviousLine: hadDeletion)
    }

    func affected(
        in updated: MarkdownProjection,
        afterReplacing diffRange: NSRange,
        withLength insertedLength: Int
    ) -> NSRange? {
        let diffEnd = NSMaxRange(diffRange)
        let delta = insertedLength - diffRange.length
        func mapStart(_ pos: Int) -> Int {
            if pos <= diffRange.location { return pos }
            if pos >= diffEnd { return pos + delta }
            return diffRange.location
        }
        func mapEnd(_ pos: Int) -> Int {
            if pos <= diffRange.location { return pos }
            if pos >= diffEnd { return pos + delta }
            return diffRange.location + insertedLength
        }
        let mappedStart = mapStart(range.location)
        let mappedEnd = max(mappedStart, mapEnd(NSMaxRange(range)))
        let combinedStart = min(mappedStart, diffRange.location)
        let combinedEnd = max(mappedEnd, diffRange.location + insertedLength)
        let combined = NSRange(location: combinedStart, length: combinedEnd - combinedStart)
        return Self.affected(
            from: original, to: updated,
            editedVisible: combined,
            includePreviousLine: hadDeletion || diffRange.length > 0
        )
    }

    /// Compute the minimal visible line region to repaint between two validated
    /// projections when an edit modified `editedVisible` in `updated`.
    static func affected(
        from original: MarkdownProjection,
        to updated: MarkdownProjection,
        editedVisible range: NSRange,
        includePreviousLine: Bool = false,
        verifyLinkSources: Bool = false
    ) -> NSRange? {
        guard let old = original.syntax, let new = updated.syntax,
              original.hiddenPrefix == updated.hiddenPrefix,
              original.visibleBodyStart == updated.visibleBodyStart,
              range.location >= 0, NSMaxRange(range) <= updated.visible.utf16.count else { return nil }

        let text = updated.visible as NSString
        guard text.length > 0 else { return NSRange(location: 0, length: 0) }

        let startAnchor = includePreviousLine && range.location > 0
            ? min(range.location - 1, text.length - 1)
            : min(range.location, text.length - 1)
        let rawEnd = NSMaxRange(range)
        let endAnchor = min(rawEnd, text.length - 1)
        let first = text.lineRange(for: NSRange(location: startAnchor, length: 0))
        let last = text.lineRange(for: NSRange(location: max(startAnchor, endAnchor), length: 0))
        var region = PreviewTable.surrounding(NSUnionRange(first, last), in: text)

        let source = updated.sourceRange(for: region)
        let sourceDelta = updated.source.utf16.count - original.source.utf16.count
        let visibleDelta = updated.visible.utf16.count - original.visible.utf16.count
        let oldSourceEnd = NSMaxRange(source) - sourceDelta

        // A bullet can change later paragraphs without changing their text.
        // Compare line starts after accounting for the edit's effect on offsets.
        var previous = old.indentedListText
        previous.shift(startingAt: max(0, oldSourceEnd), by: sourceDelta)
        if let lastChanged = previous.symmetricDifference(new.indentedListText).last,
           lastChanged >= NSMaxRange(source) {
            let line = updated.visibleRange(for: NSRange(location: lastChanged, length: 0))
            region = NSUnionRange(region, text.lineRange(for: line))
        }

        let oldVisibleEnd = NSMaxRange(region) - visibleDelta
        guard linksMatchOutside(
            original: original, updated: updated,
            regionStart: region.location, oldRegionEnd: oldVisibleEnd,
            newRegionEnd: NSMaxRange(region), visibleDelta: visibleDelta,
            sourceDelta: sourceDelta, verifySources: verifyLinkSources
        ) else { return nil }

        // A fence or multiline backtick span can change the styles of
        // otherwise untouched lines, even in a note with no links.
        func staysOutside(_ span: NSRange, delta: Int) -> NSRange? {
            if NSMaxRange(span) <= source.location { return span }
            if span.location + delta >= NSMaxRange(source) {
                return NSRange(location: span.location + delta, length: span.length)
            }
            return nil
        }

        guard old.multilineCode.count == new.multilineCode.count,
              zip(old.multilineCode.rangeView, new.multilineCode.rangeView).allSatisfy({
                  staysOutside(NSRange($0), delta: sourceDelta) == NSRange($1)
              }),
              old.blocks.count == new.blocks.count,
              zip(old.blocks, new.blocks).allSatisfy({ before, after in
                  guard before.closed == after.closed else { return false }
                  guard staysOutside(before.opening, delta: sourceDelta) == after.opening else { return false }
                  if staysOutside(before.end, delta: sourceDelta) == after.end { return true }
                  // Editing the trailing line of an unclosed fence stays local.
                  return !before.closed && before.end.location >= source.location
                      && NSMaxRange(before.end) <= oldSourceEnd
                      && after.end.location >= source.location && NSMaxRange(after.end) <= NSMaxRange(source)
              }) else { return nil }
        return region
    }

    private static func linksMatchOutside(
        original: MarkdownProjection, updated: MarkdownProjection,
        regionStart: Int, oldRegionEnd: Int, newRegionEnd: Int,
        visibleDelta: Int, sourceDelta: Int, verifySources: Bool
    ) -> Bool {
        let old = original.links, new = updated.links
        let oldSource = verifySources ? original.source as NSString : nil
        let newSource = verifySources ? updated.source as NSString : nil
        func sameLinkSource(_ before: MarkdownProjection.Link, _ after: MarkdownProjection.Link) -> Bool {
            guard let oldSource, let newSource else { return true }
            return oldSource.substring(with: before.sourceRange) == newSource.substring(with: after.sourceRange)
        }
        var i = 0
        while i < old.count && i < new.count && NSMaxRange(old[i].visibleRange) <= regionStart {
            guard old[i].visibleRange == new[i].visibleRange,
                  old[i].sourceRange == new[i].sourceRange,
                  old[i].isRendered == new[i].isRendered,
                  sameLinkSource(old[i], new[i]) else { return false }
            i += 1
        }
        if i < old.count && old[i].visibleRange.location < regionStart { return false }
        if i < new.count && new[i].visibleRange.location < regionStart { return false }

        var j = i
        while i < old.count && NSMaxRange(old[i].visibleRange) <= oldRegionEnd { i += 1 }
        if i < old.count && old[i].visibleRange.location < oldRegionEnd { return false }

        while j < new.count && NSMaxRange(new[j].visibleRange) <= newRegionEnd { j += 1 }
        if j < new.count && new[j].visibleRange.location < newRegionEnd { return false }

        guard old.count - i == new.count - j else { return false }
        while i < old.count {
            let before = old[i], after = new[j]
            guard before.isRendered == after.isRendered,
                  before.visibleRange.length == after.visibleRange.length,
                  before.visibleRange.location + visibleDelta == after.visibleRange.location,
                  before.sourceRange.length == after.sourceRange.length,
                  before.sourceRange.location + sourceDelta == after.sourceRange.location,
                  sameLinkSource(before, after) else { return false }
            i += 1
            j += 1
        }
        return true
    }
}
