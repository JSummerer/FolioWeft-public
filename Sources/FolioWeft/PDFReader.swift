import AppKit
import CryptoKit
import FolioWeftCore
import PDFKit
import SwiftUI

@MainActor
@Observable
final class PDFReader: NSObject {
    struct Passage {
        let source: VaultPath
        let sourceBytes: Data
        let page: Int
        let quote: String
        let range: NSRange?
    }

    /// Only positions and a verification digest belong in a saved workspace.
    /// Even a different occurrence of the same words must fail verification.
    struct SavedSelection: Codable, Equatable, Sendable {
        let ranges: [NSRange]
        let digest: Data

        static let unavailable = Self(ranges: [], digest: Data())
    }

    fileprivate struct Edition {
        let source: VaultPath
        let bytes: Data
        let digest: String
        let document: PDFDocument
    }

    struct Prepared {
        fileprivate let edition: Edition
        var digest: String { edition.digest }
        fileprivate let page: Int
        fileprivate let destination: PDFPage

        var number: Int { page }
        var source: VaultPath { edition.source }
    }

    private var loaded: Edition?
    private var hidden = false
    private var visible: Edition? { hidden ? nil : loaded }
    @ObservationIgnored private var presentation: PDFView?
    @ObservationIgnored private var showingQuote = false
    @ObservationIgnored private var unmountedSelection: (value: PDFSelection, saved: SavedSelection)?
    private var unverifiedSelection: SavedSelection?
    var needsPageConfirmation: Bool { unverifiedSelection != nil }
    private(set) var hasSelection = false
    var document: PDFDocument? { visible?.document }
    var bytes: Data? { visible?.bytes }
    var digest: String? { visible?.digest }
    var source: VaultPath? { visible?.source }
    var pageCount: Int { document?.pageCount ?? 0 }
    private(set) var page = 1
    // A user can reopen the same path and page after Finder has replaced
    // the PDF, without changing tabs or publishing a new graph.
    private(set) var mountID = UUID()
    var find: PDFFind?

    // A session can follow a citation or restore a tab before its pane
    // appears. Keep the requested page without starting PDFKit's tile renderer.
    var view: PDFView {
        if let presentation { return presentation }
        let view = PDFView()
        view.displayMode = .singlePage
        view.backgroundColor = .underPageBackgroundColor
        view.document = document
        view.autoScales = true
        if let destination = document?.page(at: page - 1) { view.go(to: destination) }
        presentation = view
        // PDFKit registers for files only to refuse them. The window adds them.
        view.unregisterDraggedTypes()
        NotificationCenter.default.addObserver(
            self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: view
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(selectionChanged), name: .PDFViewSelectionChanged, object: view
        )
        if let pending = unmountedSelection {
            unmountedSelection = nil
            install(pending.value, verifying: pending.saved)
        }
        return view
    }

    func open(_ source: VaultPath, bytes: Data, page requestedPage: Int, fallbackToFirstPage: Bool = false) throws {
        show(try prepare(source, bytes: bytes, page: requestedPage, fallbackToFirstPage: fallbackToFirstPage))
    }

    /// Validate the advertised page before changing either the note or the reader.
    func prepare(_ source: VaultPath, bytes: Data, page requestedPage: Int,
                 fallbackToFirstPage: Bool = false, verifiedDigest: String? = nil) throws -> Prepared {
        let edition: Edition
        if let loaded, loaded.source.value.utf8.elementsEqual(source.value.utf8), loaded.bytes == bytes {
            edition = loaded
        } else {
            guard let document = PDFDocument(data: bytes) else {
                throw ReaderError.unreadablePDF(source.name)
            }
            let digest = verifiedDigest ?? SourceObservation(path: source, bytes: bytes).sha256
            edition = Edition(source: source, bytes: bytes, digest: digest, document: document)
        }
        return try prepare(edition, page: requestedPage, fallbackToFirstPage: fallbackToFirstPage)
    }

    /// Only the workspace can establish that this mounted file is unchanged.
    func reuse(_ path: VaultPath, digest: String, page: Int, fallbackToFirstPage: Bool) throws -> Prepared? {
        guard let loaded, loaded.source.value.utf8.elementsEqual(path.value.utf8), loaded.digest == digest else { return nil }
        return try prepare(loaded, page: page, fallbackToFirstPage: fallbackToFirstPage)
    }

    private func prepare(_ edition: Edition, page requestedPage: Int, fallbackToFirstPage: Bool) throws -> Prepared {
        guard !edition.document.isLocked, edition.document.pageCount > 0 else {
            throw ReaderError.unreadablePDF(edition.source.name)
        }
        let requestedPageExists = (1...edition.document.pageCount).contains(requestedPage)
        guard requestedPageExists || fallbackToFirstPage else { throw ReaderError.unavailablePage(requestedPage) }
        let page = requestedPageExists ? requestedPage : 1
        guard let destination = edition.document.page(at: page - 1) else {
            throw ReaderError.unreadablePDF(edition.source.name)
        }
        return Prepared(edition: edition, page: page, destination: destination)
    }

    func show(_ prepared: Prepared, restoring selection: SavedSelection? = nil) {
        mountID = UUID()
        find?.pending = nil
        clearQuoteHighlight()
        let samePage = document === prepared.edition.document && page == prepared.page
            && (presentation == nil || presentation?.currentPage === prepared.destination)
        let keepSelection = samePage && !needsPageConfirmation && savedSelection == selection
        if !keepSelection { resetSelection() }
        if !samePage { presentation?.highlightedSelections = nil }
        if loaded?.document !== prepared.edition.document {
            loaded = prepared.edition
            find = nil
        }
        if hidden { hidden = false }
        if let view = presentation, view.document !== prepared.edition.document {
            view.document = prepared.edition.document
            view.autoScales = true
        }
        go(to: prepared.page, destination: prepared.destination)
        if let selection, !keepSelection { restore(selection, on: prepared.destination) }
    }

    func go(to number: Int) {
        guard let document, (1...document.pageCount).contains(number),
              let destination = document.page(at: number - 1) else { return }
        go(to: number, destination: destination)
    }

    private func go(to number: Int, destination: PDFPage) {
        guard let view = presentation else {
            if number != page { resetSelection() }
            page = number
            return
        }
        if view.currentPage != destination {
            view.clearSelection()
            view.go(to: destination)
        }
        pageChanged()
    }

    /// A plain tab has no capture target. Leave the last page mounted in PDFKit
    /// so a return to the same verified file need not start with a blank tile.
    func hide() {
        guard visible != nil else { return }
        hidden = true
        find = nil
        resetSelection()
        presentation?.highlightedSelections = nil
        page = 1
    }

    func clear() {
        guard loaded != nil else { return }
        find = nil
        resetSelection()
        presentation?.highlightedSelections = nil
        loaded = nil
        hidden = false
        page = 1
        presentation?.document = nil
    }

    var currentSelection: PDFSelection? {
        guard let document else { return nil }
        guard let presentation else { return unmountedSelection?.value }
        guard presentation.document === document else { return nil }
        return presentation.currentSelection
    }

    var savedSelection: SavedSelection? {
        if let pending = unmountedSelection { return pending.saved }
        guard let selection = currentSelection else { return unverifiedSelection }
        return bookmark(selection) ?? .unavailable
    }

    func passage(selection: PDFSelection?, confirmingWholePage: Bool = false) throws -> Passage {
        guard let source, let bytes, let document, let current = document.page(at: page - 1) else {
            throw ReaderError.noPage
        }
        // Never fall back to a whole-page capture when a mounted view
        // shows a different page or document.
        if let presentation {
            guard presentation.document === document, presentation.currentPage === current else {
                throw ReaderError.noPage
            }
        }
        if !confirmingWholePage, let selection = selection ?? currentSelection {
            guard selection.pages.count == 1, selection.pages.first === current else {
                throw ReaderError.selectionOutsidePage
            }
            guard let text = selection.string, !text.allSatisfy(\.isWhitespace) else {
                unverifiedSelection = .unavailable
                throw ReaderError.selectionNeedsConfirmation
            }
            let range = Self.verifiedRange(of: selection, on: current)
            return Passage(source: source, sourceBytes: bytes, page: page, quote: text, range: range)
        }
        guard confirmingWholePage || !needsPageConfirmation else { throw ReaderError.selectionNeedsConfirmation }
        let text = current.string ?? ""
        return Passage(source: source, sourceBytes: bytes, page: page, quote: text,
                       range: text.isEmpty ? nil : NSRange(location: 0, length: text.utf16.count))
    }

    @objc private func pageChanged() {
        guard let document, let view = presentation, view.document === document,
              let current = view.currentPage else { return }
        let index = document.index(for: current)
        if index < document.pageCount && page != index + 1 {
            resetSelection()
            view.highlightedSelections = nil
            page = index + 1
            pageTurnedDuringFind()
        }
    }
}

extension PDFReader {
    private func resetSelection() {
        unmountedSelection = nil
        unverifiedSelection = nil
        presentation?.clearSelection()
        if hasSelection { hasSelection = false }
    }

    private func updateHasSelection() {
        let next: Bool
        if let current = document?.page(at: page - 1),
           let selection = currentSelection,
           selection.pages.count == 1, selection.pages.first === current,
           let text = selection.string, !text.allSatisfy(\.isWhitespace) {
            next = true
        } else {
            next = false
        }
        if hasSelection != next { hasSelection = next }
    }

    @objc func selectionChanged() {
        updateHasSelection()
        if hasSelection { find?.pending = nil }
        guard needsPageConfirmation, let selection = currentSelection, bookmark(selection) != nil else { return }
        unverifiedSelection = nil
    }

    private func bookmark(_ selection: PDFSelection) -> SavedSelection? {
        guard let digest, let current = document?.page(at: page - 1), selection.pages.count == 1,
              selection.pages.first === current, let text = selection.string, !text.allSatisfy(\.isWhitespace)
        else { return nil }
        let count = selection.numberOfTextRanges(on: current)
        guard count > 0 else { return nil }
        let ranges = (0..<count).map { selection.range(at: $0, on: current) }
        var hash = SHA256()
        hash.update(data: Data("\(digest)/\(page)/\(ranges.count)/".utf8))
        for range in ranges {
            hash.update(data: Data("\(range.location):\(range.length)/".utf8))
        }
        hash.update(data: Data(text.utf8))
        return SavedSelection(ranges: ranges, digest: Data(hash.finalize()))
    }

    private func restore(_ saved: SavedSelection, on destination: PDFPage) {
        // Keep the unresolved intent across further switches. Failure must not
        // turn a partial selection into an implicit whole-page capture.
        unverifiedSelection = saved
        guard let document, !saved.ranges.isEmpty, let text = destination.string,
              saved.ranges.count <= text.utf16.count else { return }
        var parts = [PDFSelection]()
        for range in saved.ranges {
            guard Self.valid(range, in: text), let part = destination.selection(for: range) else { return }
            parts.append(part)
        }
        let selection = PDFSelection(document: document)
        selection.add(parts)
        guard bookmark(selection) == saved else { return }
        install(selection, verifying: saved)
    }

    private func install(_ selection: PDFSelection, verifying saved: SavedSelection) {
        if let presentation { presentation.setCurrentSelection(selection, animate: false) }
        else { unmountedSelection = (selection, saved) }
        guard let mounted = currentSelection, bookmark(mounted) == saved else {
            resetSelection()
            unverifiedSelection = saved
            return
        }
        unverifiedSelection = nil
        updateHasSelection()
    }

    private static func valid(_ range: NSRange, in text: String) -> Bool {
        let count = text.utf16.count
        return range.location >= 0 && range.length > 0 && range.location < count
            && range.length <= count - range.location
    }

    private static func verifiedRange(of selection: PDFSelection, on page: PDFPage) -> NSRange? {
        guard selection.numberOfTextRanges(on: page) == 1, let text = page.string, let quote = selection.string
        else { return nil }
        let range = selection.range(at: 0, on: page)
        guard valid(range, in: text), (text as NSString).substring(with: range).utf8.elementsEqual(quote.utf8)
        else { return nil }
        return range
    }

    /// Search results and verified quotes decorate the page. They never
    /// select text for Save Passage.
    func highlightSearch(terms: Set<String>) {
        showingQuote = false
        guard let current = document?.page(at: page - 1), let text = current.string as NSString? else {
            presentation?.highlightedSelections = nil
            return
        }
        var hits = IndexSet()
        for term in terms where !term.isEmpty {
            var start = 0
            while start < text.length {
                let match = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive],
                                       range: NSRange(location: start, length: text.length - start))
                guard match.location != NSNotFound, match.length > 0 else { break }
                hits.insert(integersIn: match.location..<NSMaxRange(match))
                start = NSMaxRange(match)
            }
        }
        let highlights = hits.rangeView.compactMap { current.selection(for: NSRange($0)) }
        showHighlights(highlights)
    }

    @discardableResult
    func highlightQuote(range: NSRange) -> Bool {
        showingQuote = true
        guard let current = document?.page(at: page - 1), let text = current.string,
              Self.valid(range, in: text), let selection = current.selection(for: range),
              Self.verifiedRange(of: selection, on: current) == range else {
            presentation?.highlightedSelections = nil
            return false
        }
        return showHighlights([selection])
    }

    func clearQuoteHighlight() {
        guard showingQuote else { return }
        showingQuote = false
        presentation?.highlightedSelections = nil
    }

    func selectableText(on number: Int) -> String? {
        guard let document, document.allowsCopying, number > 0, number <= document.pageCount else { return nil }
        return document.page(at: number - 1)?.string
    }

    func showMatches(_ matches: [(selection: PDFSelection, isSelected: Bool)]) {
        showingQuote = false
        guard showHighlights(matches.map(\.selection)) else { return }
        // PDFKit draws the colour a selection has when it is handed over.
        for match in matches where match.isSelected {
            match.selection.color = NSColor.systemOrange.withAlphaComponent(0.8)
        }
        view.highlightedSelections = matches.map(\.selection)
    }

    @discardableResult
    private func showHighlights(_ highlights: [PDFSelection]) -> Bool {
        guard !highlights.isEmpty, let document, view.document === document,
              view.currentPage === document.page(at: page - 1) else {
            presentation?.highlightedSelections = nil
            return false
        }
        for selection in highlights { selection.color = NSColor.systemYellow.withAlphaComponent(0.55) }
        view.highlightedSelections = highlights
        return true
    }
}

struct NativePDFView: NSViewRepresentable {
    let reader: PDFReader

    func makeNSView(context: Context) -> PDFView { reader.view }

    func updateNSView(_ view: PDFView, context: Context) {}
}
