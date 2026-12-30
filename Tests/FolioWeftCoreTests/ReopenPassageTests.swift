import Foundation
import Testing
@testable import FolioWeftCore

struct ReopenPassageTests {
    private let anchor = VaultPath("Discussion.md")!
    private let source = VaultPath("Sources/Estuary.pdf")!
    private let peer = VaultPath("Z methods.md")!
    private let citation = "[study](Sources/Estuary.pdf#page=2)"

    /// Keep a valid two-page PDF, with a different digest from the demo's
    /// paper so unrelated demo passages cannot accidentally satisfy a test.
    private func prepare(_ root: URL) throws -> VaultIndex {
        let bytes = try Data(contentsOf: root.appending(path: "Sources/Field Reading Notes.pdf"))
        try (bytes + Data("\n% Estuary\n".utf8)).write(to: root.appending(path: source.value))
        return try VaultIndex(root: root)
    }

    private func write(_ text: String, _ path: VaultPath, in root: URL) throws {
        try Data(text.utf8).write(to: root.appending(path: path.value), options: .atomic)
    }

    private func reopen(_ index: VaultIndex, _ note: VaultPath? = nil) throws -> ReopenPassage? {
        let path = note ?? anchor
        let bytes = try #require(try VaultTransaction(root: index.root).read(path))
        return try index.reopenPassage(for: path, revision: SourceObservation.digest(of: bytes))
    }

    @Test func onlySavedPageEvidenceCanOfferAPassage() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try prepare(root)
            let copy = VaultPath("Sources/Copy.pdf")!
            try FileManager.default.copyItem(at: root.appending(path: source.value), to: root.appending(path: copy.value))
            let block = "Measure 🌊 salinity before noon. [[Copy.pdf#page=2|field data]]"
            let body = "---\ntitle: Tides\n---\n\nEarlier notes.\n\n" + block
            try write(body, peer, in: root)
            try write("Measure salinity before noon. [[Estuary.pdf]] [[Estuary.pdf#page=1]]", anchor, in: root)
            try index.rebuild()
            #expect(try reopen(index) == nil)
            try write("\(citation) \(citation) [[Copy.pdf#page=2]]", anchor, in: root)
            try index.refresh()
            let link = try #require(try reopen(index))
            #expect(link.note == peer && link.reason == .samePage && link.page == 2 && link.source == copy)
            #expect(link.range == (body as NSString).range(of: block))
            #expect(link.excerpt == "Measure 🌊 salinity before noon.")
            #expect(try index.reopenPassage(for: anchor, revision: "wrong") == nil)
            try index.rebuild()
            #expect(try reopen(index) == link)

            let other = root.appending(path: "Thesis/Copy.pdf")
            try FileManager.default.copyItem(at: root.appending(path: copy.value), to: other)
            #expect(throws: EvidenceError.stale) { try index.verifyPublishedReferences() }
            try index.refresh()
            #expect(try reopen(index) == nil)
        }
    }

    @Test func changedQuoteOutranksOtherUsesAndFollowsBothRenames() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try prepare(root)
            let saved = try VaultWriter(root: root).capture(source: source, page: 2, quote: "Sampling window",
                                                           reason: "When to measure", capturedWith: nil)
            let moves = try VaultMoves(root: root)
            let capture = try moves.move(saved, to: VaultPath("Thesis")!)
            try write("Review [timing](\(capture.relativeLink(from: anchor)))", anchor, in: root)
            try write("Measure at low tide. \(citation)", peer, in: root)
            let pdf = try moves.renamePDF(source, to: "Relocated.pdf")
            try index.rebuild()
            let first = try #require(try reopen(index))
            #expect(first.note == peer && first.witnesses == [capture])
            let url = root.appending(path: pdf.value)
            let changed = try Data(contentsOf: url) + Data("\n% annotation\n".utf8)
            try changed.write(to: url, options: .atomic)
            #expect(throws: EvidenceError.stale) { try reopen(index) }
            try index.refresh()
            let lead = try #require(try reopen(index))
            #expect(lead.reason == .changedPDF && lead.note == capture && lead.source == pdf)
            #expect(lead.excerpt == "Sampling window" && lead.pdfDigest == SourceObservation.digest(of: changed))
            #expect(try reopen(index, capture)?.reason == .changedPDF)
            let markdown = try String(contentsOf: root.appending(path: capture.value), encoding: .utf8)
            #expect((markdown as NSString).substring(with: lead.range).contains("> Sampling window"))
            try write(markdown.replacingOccurrences(of: "Sampling window", with: "Edited quote"), capture, in: root)
            #expect(throws: EvidenceError.stale) { try reopen(index) }
            try index.refresh()
            #expect(try reopen(index) == nil)
        }
    }

    @Test func anUnlinkedQuoteNeedsAnUnambiguousReceiptAndTheSameEdition() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try prepare(root)
            let quote = "At dawn the current reverses."
            let capture = try VaultWriter(root: root).capture(source: source, page: 2, quote: quote,
                                                             reason: "For my methods", capturedWith: nil)
            try write(quote, anchor, in: root)
            try index.rebuild()
            #expect(try reopen(index) == nil)
            try write(citation, anchor, in: root)
            try index.refresh()
            let lead = try #require(try reopen(index))
            #expect(lead.note == capture && lead.excerpt == quote && lead.witnesses.isEmpty)
            let original = try String(contentsOf: root.appending(path: capture.value), encoding: .utf8)
            let edited = original.replacingOccurrences(of: #"captured_at: [^\n]+"#,
                                                       with: "captured_at: 2020-01-03T08:00:00.000Z",
                                                       options: .regularExpression)
                .replacingOccurrences(of: quote, with: "Words added by a different editor.")
            try write(edited, capture, in: root)
            try index.refresh()
            #expect(try reopen(index) == nil)
            try write(original, capture, in: root)
            let duplicate = root.appending(path: "Inbox/Duplicate.md")
            try FileManager.default.copyItem(at: root.appending(path: capture.value), to: duplicate)
            try index.refresh()
            #expect(try reopen(index) == nil)
            try FileManager.default.removeItem(at: duplicate)
            let pdf = root.appending(path: source.value)
            let replacement = try Data(contentsOf: pdf) + Data("\n% Another edition\n".utf8)
            try replacement.write(to: pdf, options: .atomic)
            try index.refresh()
            #expect(try reopen(index) == nil)
            #expect(try reopen(index, capture)?.reason == .changedPDF)
        }
    }

    @Test(arguments: ["[[Unreviewed|Secret field]]", "![[Unreviewed|Secret field]]",
                      "[Secret field]: Thesis/Unreviewed.md"])
    func editingAHoldCannotChangeTheAnswerOrExposeItsAlias(link: String) throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try prepare(root)
            let held = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 2, quote: "Secret window", reason: "Secret reason", capturedWith: nil)
            let renamed = VaultPath("Thesis/Unreviewed.md")!
            try FileManager.default.moveItem(at: root.appending(path: held.value), to: root.appending(path: renamed.value))
            try write(citation, anchor, in: root)
            try write("Public observations. \(citation)", peer, in: root)
            let alias = "Other findings \(link)"
            try write("\(alias) \(citation)", VaultPath("A first.md")!, in: root)
            try index.rebuild()
            let original = try #require(try reopen(index))
            #expect(original.note == peer && original.excerpt == "Public observations.")
            #expect(try reopen(index, renamed) == nil)
            let text = try String(contentsOf: root.appending(path: renamed.value), encoding: .utf8)
            try write(text.replacingOccurrences(of: "Secret window", with: "Different private text"), renamed, in: root)
            #expect(try reopen(index) == original)
            try index.refresh()
            #expect(try reopen(index) == original)
            try write("\(alias) \(citation)", anchor, in: root)
            try index.refresh()
            #expect(try reopen(index) == nil)
        }
    }

    @Test func indirectUseAndDismissalAreBoundToTheSavedRevisions() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try prepare(root)
            let capture = try VaultWriter(root: root).capture(source: source, page: 2, quote: "One observation",
                                                             reason: "For my methods", capturedWith: nil)
            let link = "[window](\(capture.relativeLink(from: anchor)))"
            try write(link, anchor, in: root)
            try write("Watch for the tide. \(link)", peer, in: root)
            try index.rebuild()
            let files = try VaultTransaction(root: root)
            let history = try files.read(VaultActivityFile.path)
            let lead = try #require(try reopen(index))
            #expect(lead.note == peer && lead.witnesses == [capture] && lead.excerpt == "Watch for the tide.")
            var dismissed = ReopenDismissals()
            dismissed.dismiss(lead)
            let bytes = try JSONEncoder().encode(dismissed)
            let encoded = String(decoding: bytes, as: UTF8.self)
            for value in [lead.anchor.value, lead.note.value, lead.source.value, lead.excerpt, lead.revision, lead.pdfDigest] {
                #expect(!encoded.contains(value))
            }
            var restored = try JSONDecoder().decode(ReopenDismissals.self, from: bytes)
            try index.rebuild()
            let rebuilt = try #require(try reopen(index))
            #expect(restored.contains(rebuilt))
            restored.undo(lead)
            #expect(!restored.contains(lead))
            try write("New observations. \(link)", peer, in: root)
            try index.refresh()
            let changedTarget = try #require(try reopen(index))
            #expect(!dismissed.contains(changedTarget))
            try write("Watch for the tide. \(link)", peer, in: root)
            try write("Revisit this \(link)", anchor, in: root)
            try index.refresh()
            let changedAnchor = try #require(try reopen(index))
            #expect(!dismissed.contains(changedAnchor))
            #expect(try files.read(VaultActivityFile.path) == history)
        }
    }
}
