import Foundation
import Testing
@testable import FolioWeftCore

struct SourceUsesTests {
    private let pdf = VaultPath("Sources/Field Reading Notes.pdf")!
    private let capture = VaultPath("Inbox/The sampling window.md")!
    private let methods = VaultPath("Thesis/Methods/Observation protocol.md")!
    private let note = VaultPath("Claim.md")!
    private let direct = "[Paper](Sources/Field%20Reading%20Notes.pdf#page=2)"
    private let via = "[[The sampling window|Calibration]]"

    @Test func preservesEveryJumpAndFollowsOnlyTheSavedPassage() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let copy = VaultPath("Sources/Copy.pdf")!
            let original = try Data(contentsOf: root.appending(path: pdf.value))
            try original.write(to: root.appending(path: copy.value))
            let wiki = "[[Copy.pdf#page=2&selection=1,2,3,4|Table 1]]"
            let claim = "🔭 Conductivity. \(direct) \(direct)\r\nCompare \(via) and \(wiki)."
            let whole = "Overview [paper](Sources/Copy.pdf) and [[Field Reading Notes.pdf]]."
            let markdown = [
                "---", "description: \(direct)", "---", "# Revised tides", claim, "", whole,
                "", "A link two hops away [[Observation protocol]].", "", "Field Reading Notes (2026).",
                "", "~~~", direct, "~~~", "", "\u{60}\(via)\u{60}"
            ].joined(separator: "\r\n")
            try Data(markdown.utf8).write(to: root.appending(path: note.value))
            _ = try index.refreshNotes()
            let pending = try index.sourceUses(of: pdf)
            #expect(pending.digest == nil && pending.paths == [pdf])
            #expect(pending.places.first { $0.note == note }?.routes.count == 3)
            let protocolUse = try #require(pending.places.first { $0.note == methods })
            #expect(protocolUse.text.contains("Return to the [sampling passage]"))
            #expect(protocolUse.routes.map(\.via) == [capture])
            #expect(protocolUse.routes.first?.page == 2)
            let saved = try #require(pending.captures[capture])
            #expect(saved.reason?.hasPrefix("Might fit my methods") == true)
            #expect(saved.quote?.hasPrefix("For each observation") == true)
            #expect(pending.places.first { $0.note == capture }?.routes.first?.isCapture == true)

            try index.finishPDFIndex()
            let result = try index.sourceUses(of: copy)
            #expect(try index.sourceUses(of: pdf) == result)
            #expect(result.digest == SourceObservation.digest(of: original))
            #expect(Set(result.paths) == [pdf, copy])
            #expect(result.unmatched.isEmpty)
            let places = result.places.filter { $0.note == note }
            #expect(places.map(\.text) == [claim, whole])
            let first = try #require(places.first)
            #expect(first.title == "Revised tides")
            #expect(first.revision == SourceObservation.digest(of: Data(markdown.utf8)))
            let raw = markdown as NSString
            #expect(first.range == raw.range(of: claim))
            #expect(first.routes.map { raw.substring(with: $0.range) } == [direct, direct, via, wiki])
            #expect(first.routes.map(\.source) == [pdf, pdf, pdf, copy])
            #expect(first.routes.map(\.via) == [nil, nil, capture, nil])
            #expect(first.routes.allSatisfy { $0.page == 2 })
            #expect(places.last?.routes.map(\.page) == [nil, nil])
            #expect(try index.citationOccurrences(in: note).map(\.page) == [2, 2, 2])
            #expect(try index.edges().filter { $0.from == note && $0.kind == .citation }.count == 1)

            try index.rebuild()
            #expect(try index.sourceUses(of: pdf) == result)
            try (original + Data("\n% new metadata\n".utf8)).write(to: root.appending(path: copy.value), options: .atomic)
            try index.refresh()
            #expect(try index.sourceUses(of: pdf).paths == [pdf])
            #expect(try index.sourceUses(of: copy).captures.isEmpty)
        }
    }

    @Test func reportsUncertainNamesWithoutChoosingAPDFOrPassage() throws {
        try DisposableVaultFixture.withCopy { root in
            let other = VaultPath("Inbox/Field Reading Notes.pdf")!
            let bytes = try Data(contentsOf: root.appending(path: pdf.value))
            try (bytes + Data("\n% other PDF\n".utf8)).write(to: root.appending(path: other.value))
            let ambiguous = "[[Field Reading Notes.pdf#page=1|Which one?]]"
            let markdown = """
            \(direct) \(ambiguous) and \(via).

            Invalid [zero](Sources/Field%20Reading%20Notes.pdf#page=0) and [[Sources/Field Reading Notes.pdf#page=99]].

            Missing [other](Elsewhere/Field%20Reading%20Notes.pdf#page=1).
            """
            try Data(markdown.utf8).write(to: root.appending(path: note.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.sourceUses(of: pdf).places.first { $0.note == note }?.routes.count == 2)
            // Turning a unique bare name into an ambiguity must reindex the
            // referring note, even though its bytes haven't changed.
            try Data("Another window".utf8).write(to: root.appending(path: "The sampling window.md"))
            _ = try index.refreshNotes()
            let result = try index.sourceUses(of: pdf)
            let matched = result.places.filter { $0.note == note }.flatMap(\.routes)
            #expect(matched.count == 1 && matched.first?.destination == "Sources/Field%20Reading%20Notes.pdf#page=2")
            let unresolved = result.unmatched.filter { $0.note == note }.flatMap(\.routes)
            #expect(unresolved.map(\.issue) == [.ambiguous, .ambiguous, .invalidPage, .invalidPage])
            #expect(unresolved.map(\.page) == [1, nil, nil, 99])
            #expect(unresolved.prefix(2).allSatisfy { $0.source == nil && $0.via == nil })
            #expect(unresolved.first?.destination == "Field Reading Notes.pdf#page=1")
            let second = try index.sourceUses(of: other)
            #expect(second.places.isEmpty)
            #expect(second.unmatched.flatMap(\.routes) == Array(unresolved.prefix(1)))
        }
    }

    @Test func separatesAdjacentItemsHeadingsAndRowsAndUpdatesOffsetsOnSave() throws {
        try DisposableVaultFixture.withCopy { root in
            let blocks = [
                "## Salinity \(direct)", "- First observation\n  at the inlet \(via)",
                "2. Second observation \(direct)", "| Third | \(direct) |", "Fourth|\(via)",
                "[^tide]: A footnote \(direct)"
            ]
            let body = blocks.joined(separator: "\n") + "\n- Uncited sediments\n~~~\nFenced marking\n~~~"
            let url = root.appending(path: note.value)
            try Data(body.utf8).write(to: url)
            let index = try VaultIndex(root: root)
            _ = try index.refreshNotes()
            let initial = try index.sourceUses(of: pdf).places.filter { $0.note == note }
            #expect(initial.map(\.text) == blocks)
            for term in ["Uncited", "Fenced"] {
                let result = try #require(try index.searchLibrary(term, limit: 10).rows.first { $0.path == note })
                let location = try #require(result.location)
                #expect(location.page == nil && location.pageIssue == nil)
            }
            let revision = "🐚\n\n\(blocks[1])"
            try Data(revision.utf8).write(to: url, options: .atomic)
            _ = try index.refreshNotes()
            let updated = try index.sourceUses(of: pdf).places.filter { $0.note == note }
            #expect(updated.map(\.text) == [blocks[1]])
            #expect(updated.first?.revision != initial.first?.revision)
            #expect(updated.first?.routes.first?.range == (revision as NSString).range(of: via))
        }
    }

    @Test func scopesStandaloneCitationToSavedReasonAndQuoteAndChecksTheReceipt() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let writer = try VaultWriter(root: root)
            let saved = try writer.capture(source: pdf, page: 1, quote: "Quoted passage", reason: "Original purpose",
                                           capturedWith: note)
            let page = try writer.capture(source: pdf, page: 2, quote: "", reason: "Textless purpose", capturedWith: nil)
            let url = root.appending(path: saved.value)
            let original = try Data(contentsOf: url)
            try (original + Data("\n\nAfterthought beyond the quote.".utf8)).write(to: url)
            try Data("Opening \(direct)\n\nUncited commentary.".utf8).write(to: root.appending(path: note.value))
            try index.rebuild()
            func location(_ word: String, in path: VaultPath) throws -> PassageLocation? {
                try index.searchLibrary(word, limit: 20).rows.first { $0.path == path }?.location
            }
            #expect(try location("Original", in: saved)?.page?.number == 1)
            #expect(try location("Quoted", in: saved)?.page?.number == 1)
            #expect(try location("Textless", in: page)?.page?.number == 2)
            let outside = try #require(try location("Afterthought", in: saved))
            let commentary = try #require(try location("Uncited", in: note))
            #expect(outside.page == nil && outside.pageIssue == nil)
            #expect(commentary.page == nil && commentary.pageIssue == nil)
            let before = try index.sourceUses(of: pdf)
            #expect(before.captures[saved]?.edition == .unchanged)
            #expect(before.captures[page]?.match == .pageOnly)
            #expect(before.captures[capture]?.edition == .unknown)

            let source = root.appending(path: pdf.value)
            let replacement = try Data(contentsOf: source) + Data("\n% annotation\n".utf8)
            try replacement.write(to: source, options: .atomic)
            try index.refresh()
            #expect(try index.sourceUses(of: pdf).captures[saved]?.edition == .changed)
            let edited = String(decoding: original, as: UTF8.self).replacingOccurrences(of: "#page=1", with: "#page=2")
            try Data(edited.utf8).write(to: url, options: .atomic)
            _ = try index.refreshNotes()
            let relinked = try index.sourceUses(of: pdf)
            #expect(relinked.captures[saved]?.edition == .changed)
            #expect(relinked.captures[saved]?.match == .citationChanged)
            try Data(edited.utf8).write(to: root.appending(path: "Duplicate identity.md"))
            _ = try index.refreshNotes()
            #expect(try index.sourceUses(of: pdf).captures[saved]?.edition == .unknown)
        }
    }
}
