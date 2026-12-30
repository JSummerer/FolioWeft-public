import Foundation
import PDFKit
import SwiftUI

/// Words in the open PDF. Matches are marked on the page. They are never
/// selected, so Save Passage still saves what the owner chose.
@MainActor
@Observable
final class PDFFind {
    struct Match: Equatable {
        let page: Int
        let range: NSRange
    }

    var query = ""
    fileprivate(set) var focusRequest = 0
    private(set) var matches: [Match] = []
    /// Nil until the owner goes to a match, and again after turning the page by hand.
    fileprivate(set) var selected: Int?
    private var searched: String?
    private var hasText = true
    /// Return can come before a long search is done. It counts only for the same words,
    /// and only until the owner selects text, turns the page or changes the tab.
    var pending: (step: Int, words: String)?
    @ObservationIgnored fileprivate var isMarking = false
    @ObservationIgnored fileprivate let document: PDFDocument
    @ObservationIgnored private var texts: [Int: PageText] = [:]

    fileprivate init(document: PDFDocument) { self.document = document }

    fileprivate var words: String { query.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    fileprivate var isDone: Bool { searched == words }

    var status: String? {
        if words.isEmpty { return nil }
        if !isDone { return "Searching…" }
        if !hasText { return "No text in this PDF" }
        if let selected { return "\(selected + 1) of \(matches.count)" }
        return matches.isEmpty ? "No matches" : matches.count == 1 ? "1 match" : "\(matches.count) matches"
    }

    /// PDFKit reads text on the main thread, about two milliseconds for a full page.
    /// Short slices keep typing and scrolling smooth in a long document.
    fileprivate func search() async -> Bool {
        let words = words
        guard searched != words else { return true }
        var found = [Match](), anyText = words.isEmpty
        let clock = ContinuousClock()
        var pause = clock.now + .milliseconds(8)
        for index in 0..<(words.isEmpty ? 0 : document.pageCount) {
            if clock.now >= pause {
                try? await Task.sleep(for: .milliseconds(1))
                guard !Task.isCancelled, words == self.words else { return false }
                pause = clock.now + .milliseconds(8)
            }
            let text = texts[index] ?? PageText(document.page(at: index)?.string ?? "")
            texts[index] = text
            anyText = anyText || !text.isEmpty
            found += text.ranges(of: words).map { Match(page: index + 1, range: $0) }
        }
        matches = found
        selected = nil
        hasText = anyText
        searched = words
        return true
    }

    fileprivate func next(_ step: Int, from page: Int) -> Int? {
        guard !matches.isEmpty else { return nil }
        if let selected { return (selected + step + matches.count) % matches.count }
        return step > 0 ? matches.firstIndex { $0.page >= page } ?? 0
            : matches.lastIndex { $0.page < page } ?? matches.count - 1
    }
}

/// A page's text with each run of spaces and line breaks as one space. A phrase is
/// found across a line break, and `offsets` lead back to the page's own text.
struct PageText {
    private let text: NSString
    private let offsets: [Int]
    var isEmpty: Bool { text.length == 0 || text as String == " " }

    init(_ string: String) {
        var units = [UInt16](), offsets = [Int]()
        for (offset, unit) in string.utf16.enumerated() {
            let space = Unicode.Scalar(unit)?.properties.isWhitespace == true
            if space, units.last == 32 { continue }
            units.append(space ? 32 : unit)
            offsets.append(offset)
        }
        text = String(decoding: units, as: UTF16.self) as NSString
        self.offsets = offsets
    }

    func ranges(of words: String) -> [NSRange] {
        var found = [NSRange](), start = 0
        while start < text.length {
            let match = text.range(of: words, options: [.caseInsensitive, .diacriticInsensitive],
                                   range: NSRange(location: start, length: text.length - start))
            guard match.location != NSNotFound, match.length > 0 else { break }
            start = NSMaxRange(match)
            let first = offsets[match.location]
            found.append(NSRange(location: first, length: offsets[start - 1] + 1 - first))
        }
        return found
    }
}

extension PDFReader {
    func openFind() {
        guard let document else { return }
        if find == nil { find = PDFFind(document: document) }
        find?.focusRequest += 1
    }

    func closeFind() {
        guard let find else { return }
        self.find = nil
        if find.isMarking { showMatches([]) }
        view.window?.makeFirstResponder(view)
    }

    func runFind() async {
        guard let find, await find.search(), self.find === find else { return }
        markMatches()
        if let pending = find.pending {
            find.pending = nil
            if pending.words == find.words { stepFind(pending.step) }
        }
    }

    func stepFind(_ step: Int) {
        guard let find else { return }
        guard find.isDone else {
            find.pending = (step, find.words)
            return
        }
        guard let index = find.next(step, from: page) else { return }
        let match = find.matches[index]
        go(to: match.page)
        find.selected = index
        markMatches()
        guard let current = document?.page(at: match.page - 1),
              let bounds = current.selection(for: match.range)?.bounds(for: current),
              !view.bounds.contains(view.convert(bounds, from: current)) else { return }
        view.go(to: bounds, on: current)
    }

    /// Called again for each page the reader turns to.
    func pageTurnedDuringFind() {
        guard let find else { return }
        find.pending = nil
        find.selected = nil
        markMatches()
    }

    private func markMatches() {
        guard let find, let current = document?.page(at: page - 1) else { return }
        let marks = find.matches.enumerated().filter { $1.page == page }.compactMap { index, match in
            current.selection(for: match.range).map { (selection: $0, isSelected: index == find.selected) }
        }
        guard find.isMarking || !marks.isEmpty else { return }
        find.isMarking = !marks.isEmpty
        showMatches(marks)
    }
}

struct PDFFindBar: View {
    let reader: PDFReader
    @Bindable var find: PDFFind

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceTheme.muted)
                WorkspaceSearchField(text: $find.query, focusRequest: find.focusRequest, prompt: "Find in PDF",
                                     identifier: "pdf-find-query", move: reader.stepFind,
                                     submit: { reader.stepFind(1) }, cancel: reader.closeFind)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .workspaceField(focused: true, radius: 6)
            if let status = find.status {
                Text(status).monospacedDigit().lineLimit(1).fixedSize()
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier("pdf-find-count")
            }
            step("Previous Match", icon: "chevron.up", by: -1)
            step("Next Match", icon: "chevron.down", by: 1)
            Button(action: reader.closeFind) {
                Text("Done").padding(.horizontal, 6).frame(height: 26)
            }
            .buttonStyle(WorkspaceToolStyle())
            .help("Close Find (Esc)")
            .accessibilityIdentifier("close-pdf-find")
        }
        .font(.callout)
        .foregroundStyle(WorkspaceTheme.muted)
        .padding(.horizontal, 12)
        .frame(height: 40)
        .onExitCommand(perform: reader.closeFind)
        .task(id: find.query) { await reader.runFind() }
    }

    private func step(_ title: String, icon: String, by step: Int) -> some View {
        Button { reader.stepFind(step) } label: {
            Image(systemName: icon).font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle())
        .disabled(find.matches.isEmpty)
        .help(title)
        .accessibilityLabel(title)
    }
}
