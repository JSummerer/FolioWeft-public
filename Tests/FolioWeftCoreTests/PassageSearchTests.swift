import Foundation
import Testing
import os
@testable import FolioWeftCore

struct PassageSearchTests {
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let note = VaultPath("Shoreline.md")!

    private struct MockExtractor: PDFTextExtractor {
        let run: @Sendable (Data) throws -> PDFPageText
        func extract(_ bytes: Data) throws -> PDFPageText { try run(bytes) }
    }

    /// A row shows the text that belongs to the page it opens.
    @Test func commentaryWithItsOwnCitationIsNotShownWithTheQuoteOfTheCapture() throws {
        try DisposableVaultFixture.withCopy { root in
            let other = VaultPath("Sources/Tides.pdf")!
            try FileManager.default.copyItem(at: root.appendingPathComponent(source.value), to: root.appendingPathComponent(other.value))
            let path = try VaultWriter(root: root, chooseBlind: { true })
                .capture(source: source, page: 1, quote: "A literal passage", reason: "For my talk", capturedWith: nil)
            let url = root.appendingPathComponent(path.value)
            let comments = "\nestuary erosion\n\nThe tide behaves differently, see [p. 2](../Sources/Tides.pdf#page=2).\n"
                + "\nCompare salinity on [the same page](../Sources/Field%20Reading%20Notes.pdf#page=1).\n"
            try (Data(contentsOf: url) + Data(comments.utf8)).write(to: url)
            let index = try VaultIndex(root: root)
            _ = try index.refreshNotes()
            let plain = try #require(try index.searchLibrary("estuary", limit: 5, filter: .savedPassages).rows.first)
            #expect(plain.path == path && plain.location?.page == nil)
            #expect(plain.excerpt == "estuary erosion")
            #expect(try index.searchLibrary("blindFilingMarked", limit: 5).rows.isEmpty)
            let same = try #require(try index.searchLibrary("salinity", limit: 5, filter: .savedPassages).rows.first)
            #expect(same.location?.page == PassageLocation.Page(source: source, number: 1))
            #expect(same.excerpt?.contains("salinity") == true)
            let comment = try #require(try index.searchLibrary("differently", limit: 5).rows.first)
            #expect(comment.location?.page == PassageLocation.Page(source: other, number: 2))
            #expect(comment.excerpt?.contains("differently") == true)
            // The passage itself is still shown as it was captured.
            let passage = try #require(try index.searchLibrary("literal", limit: 5).rows.first)
            #expect(passage.path == path && passage.node.quote == "A literal passage" && passage.excerpt == nil)
        }
    }

    @Test func demoPDFSearchReturnsTheMatchingPhysicalPage() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            _ = try index.refreshNotes()
            #expect(try index.pdfCoverage(for: source) == nil)
            #expect(try index.search("Recording").isEmpty)

            try index.finishPDFIndex()
            let coverage = try #require(try index.pdfCoverage(for: source))
            #expect(coverage.pages == 2 && coverage.searchable == 2 && coverage.problem == nil)
            let match = try #require(try index.searchLibrary("Recording", limit: 5).rows.first)
            #expect(match.path == source)
            #expect(match.hits.count == 1)
            #expect(match.location?.page == PassageLocation.Page(source: source, number: 2))
            #expect(match.excerpt?.localizedCaseInsensitiveContains("Recording") == true)
            let bytes = try Data(contentsOf: root.appendingPathComponent(source.value))
            #expect(match.location?.pdfDigest == SourceObservation(path: source, bytes: bytes).sha256)
        }
    }

    @Test func aCleanLocalReopenReusesOnlyUnchangedPDFsAndAlwaysRebuildsTheWriting() throws {
        try DisposableVaultFixture.withCopy { root in
            let first = try VaultIndex(root: root)
            _ = try first.openNotes(reusingPDFs: nil, reporting: nil)
            #expect(first.pdfCheckpoint == nil)
            try first.finishPDFIndex()
            let checkpoint = try #require(first.pdfCheckpoint)
            let link = "Updated findings. [[Field Reading Notes.pdf#page=2]]"
            try Data(link.utf8).write(to: root.appending(path: note.value))
            let next = try VaultIndex(root: root)
            _ = try next.openNotes(reusingPDFs: checkpoint, reporting: nil)
            #expect(next.pendingPDFCount == 0)
            #expect(try next.sourceUses(of: source).places.contains { $0.note == note && $0.text == link })
            #expect(try next.search("Recording").contains { $0.path == source })
            let stamp = try #require(next.pdfCheckpoint)
            let database = root.appending(path: VaultIndex.relativeDatabasePath)
            let bytes = try Data(contentsOf: database)
            try Data(repeating: 0, count: bytes.count).write(to: database)
            let repaired = try VaultIndex(root: root)
            _ = try repaired.openNotes(reusingPDFs: stamp, reporting: nil)
            #expect(repaired.pendingPDFCount == 1)
            try repaired.finishPDFIndex()
            let clean = try #require(repaired.pdfCheckpoint)
            let file = root.appending(path: source.value)
            let original = try Data(contentsOf: file)
            var changed = original
            changed[changed.endIndex - 1] ^= 1
            try changed.write(to: file)
            let replacement = try VaultIndex(root: root)
            _ = try replacement.openNotes(reusingPDFs: clean, reporting: nil)
            #expect(replacement.pendingPDFCount == 1)
            #expect(try replacement.pdfCoverage(for: source) == nil)
            #expect(try replacement.sourceUses(of: source).digest == nil)
        }
    }

    @Test func replacingAPDFDuringReopenCannotPublishItsPreviousText() throws {
        try DisposableVaultFixture.withCopy { root in
            let first = try VaultIndex(root: root)
            try first.rebuild()
            let checkpoint = try #require(first.pdfCheckpoint)
            let file = root.appending(path: source.value)
            let next = try VaultIndex(root: root)
            let replacement = Data("replacement PDF".utf8)
            _ = try next.openNotes(reusingPDFs: checkpoint) { phase in
                if case .preparingSearch = phase, (try? Data(contentsOf: file)) != replacement {
                    do { try replacement.write(to: file, options: .atomic) }
                    catch { Issue.record(error) }
                }
            }
            #expect(next.pendingPDFCount == 1)
            #expect(try next.pdfCoverage(for: source) == nil)
            #expect(try !next.search("Recording").contains { $0.path == source })
        }
    }

    @Test func identicalPDFsShareExtractionUntilOnePathChanges() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let copy = VaultPath("Sources/Copy.pdf")!
            let url = root.appendingPathComponent(copy.value)
            try FileManager.default.copyItem(at: root.appendingPathComponent(source.value), to: url)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let replacement = Data("textless mock PDF".utf8)
            let extractor = MockExtractor { bytes in
                calls.withLock { $0 += 1 }
                if bytes == replacement {
                    return PDFPageText(count: 1, pages: [], problem: "No selectable text")
                }
                return PDFPageText(count: 3, pages: [(2, "Soundings"), (3, "Soundings")], problem: nil)
            }
            _ = try index.refreshNotes()
            try index.finishPDFIndex(extractor: extractor)
            #expect(calls.withLock { $0 } == 1)
            let rows = try index.searchLibrary("Soundings", limit: 2).rows
            #expect(Set(rows.map(\.path)) == [source, copy])
            for row in rows {
                #expect(row.hits.compactMap { $0.location.page?.number } == [2, 3])
                #expect(row.hits.allSatisfy { $0.location.page?.source == row.path })
            }

            try replacement.write(to: url, options: .atomic)
            _ = try index.refreshNotes()
            #expect(try index.pdfCoverage(for: copy) == nil)
            #expect(try index.search("Soundings").map(\.path) == [source])
            try index.finishPDFIndex(extractor: extractor)
            #expect(calls.withLock { $0 } == 2)
            let coverage = try #require(try index.pdfCoverage(for: copy))
            #expect(coverage.searchable == 0 && coverage.problem != nil)
            #expect(try index.search("Soundings").map(\.path) == [source])
        }
    }

    @Test func replacingTheOnlyIndexedCopyDuringExtractionPreservesThePendingDuplicate() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let file = root.appendingPathComponent(source.value)
            let duplicate = VaultPath("Sources/B.pdf")!
            let other = VaultPath("Sources/C.pdf")!
            let original = Data("Shoalwaters".utf8)
            try original.write(to: file, options: .atomic)
            let extractor = MockExtractor { bytes in
                let words = String(decoding: bytes, as: UTF8.self)
                // B can reuse the original digest until C's extraction triggers a new publication.
                if words == "Sidechannel", try Data(contentsOf: file) == original {
                    try Data("Breakwater".utf8).write(to: file, options: .atomic)
                    _ = try index.refreshNotes()
                }
                return PDFPageText(count: 1, pages: [(1, words)], problem: nil)
            }
            _ = try index.refreshNotes()
            try index.finishPDFIndex(extractor: extractor)
            #expect(try index.search("Shoalwaters").map(\.path) == [source])

            try original.write(to: root.appendingPathComponent(duplicate.value))
            try Data("Sidechannel".utf8).write(to: root.appendingPathComponent(other.value))
            _ = try index.refreshNotes()
            try index.finishPDFIndex(extractor: extractor)
            #expect(index.pendingPDFCount == 0)
            #expect(try index.search("Shoalwaters").map(\.path) == [duplicate])
            #expect(try index.search("Breakwater").map(\.path) == [source])
            #expect(try index.search("Sidechannel").map(\.path) == [other])
        }
    }

    @Test(arguments: [false, true])
    func replacingTheNextBookReplansOnlyAfterARefresh(refreshed: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let second = VaultPath("Sources/Z.pdf")!
            let url = root.appendingPathComponent(second.value)
            let original = Data("Intertidal".utf8)
            try original.write(to: url)
            _ = try index.refreshNotes()
            let extractor = MockExtractor { bytes in
                // Replace a later book before the worker gets to it.
                if try Data(contentsOf: url) == original {
                    try Data("Deepwater".utf8).write(to: url, options: .atomic)
                    if refreshed { _ = try index.refreshNotes() }
                }
                let words = bytes.starts(with: "%PDF".utf8) ? "Sandbar" : String(decoding: bytes, as: UTF8.self)
                return PDFPageText(count: 1, pages: [(1, words)], problem: nil)
            }
            if !refreshed {
                #expect(throws: EvidenceError.stale) { try index.finishPDFIndex(extractor: extractor) }
                #expect(try index.search("Sandbar").isEmpty)
                #expect(try index.search("Deepwater").isEmpty)
                _ = try index.refreshNotes()
            }
            try index.finishPDFIndex(extractor: extractor)
            #expect(index.pendingPDFCount == 0)
            #expect(try index.search("Sandbar").map(\.path) == [source])
            #expect(try index.search("Deepwater").map(\.path) == [second])
            #expect(try index.search("Intertidal").isEmpty)
        }
    }

    @Test func exactWordsOutrankGermanCompoundPrefixes() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let body = "Ordnerbeschreibungen im Archiv.\n\nOrdner im Archiv."
            try Data(body.utf8).write(to: root.appendingPathComponent(note.value))
            _ = try index.refreshNotes()
            func paragraphs(_ query: String) throws -> [Int] {
                let rows = try index.searchLibrary(query, limit: 5).rows
                return rows.first { $0.path == note }?.hits.compactMap { $0.location.paragraph } ?? []
            }
            #expect(try paragraphs("Ordner") == [2, 1])
            let exact = try index.search("Ordner", limit: 5, display: true, includingPrefixes: false)
            #expect(exact.rows.first?.hits.compactMap { $0.location.paragraph } == [2])
            #expect(try paragraphs("Ordnerbeschreibungen") == [1])
            #expect(try paragraphs("Or").isEmpty)
        }
    }

    @Test func anExcerptNamesAnUnlabelledWikilinkThatNeverMatches() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let question = VaultPath("Question.md")!, long = VaultPath("Long.md")!
            func write(_ text: String, to path: VaultPath) throws {
                try Data(text.utf8).write(to: root.appendingPathComponent(path.value))
            }
            func hits(_ query: String, in path: VaultPath) throws -> [PassageHit] {
                try index.searchLibrary(query, limit: 20).rows.first { $0.path == path }?.hits ?? []
            }
            try write("""
                The tide record and the notes disagree here. See [[Reading checklist]] for the talk.

                Tide talk checklists. See [[Reading checklist|the list]].
                """, to: note)
            try write("Why does the tide record disagree?", to: question)
            let words = (1...30).map { "w\($0)x" }
            try write("[[Start#Part]] " + words[..<11].joined(separator: " ") + " [[Café\u{301}| ]] "
                + words[11..<20].joined(separator: " ") + " [[Late]] " + words[20...].joined(separator: " ")
                + "\r\n[[End]]\r\nhttps://example.org/[[Address]]", to: long)
            _ = try index.refreshNotes()

            #expect(try hits("disagree", in: note).map(\.excerpt)
                == ["The tide record and the notes disagree here. See Reading checklist for the talk."])
            // The name neither finds the paragraph nor moves it above a better match.
            #expect(try hits("Reading", in: note).isEmpty)
            #expect(try hits("checklist", in: note).map(\.location.paragraph) == [2])
            #expect(try hits("tide checklist talk", in: note).map(\.location.paragraph) == [2, 1])
            #expect(try hits("checklists", in: note).map(\.excerpt) == ["Tide talk checklists. See the list."])

            // SQLite cuts fourteen words. A link at the cut belongs to the ellipsis.
            #expect(try hits("w1x", in: long).map(\.excerpt)
                == ["Start#Part " + words[..<11].joined(separator: " ") + " Café\u{301}  " + words[11..<14].joined(separator: " ") + "…"])
            #expect(try hits("w17x w30x", in: long).map(\.excerpt)
                == ["…" + words[16..<20].joined(separator: " ") + " Late " + words[20...].joined(separator: " ") + "\nEnd"])

            // A name with the query's word in it does not hide the text that matched.
            try write("Background: [[Tide gauges in the North Sea]], [[Harbour sediment survey]], "
                + "[[Notes from the second season]] before I write why the tide turns.", to: long)
            // Normalization joins the accent to the word before the link.
            try write("The cafe[[Paris]]\u{301} ebbs.", to: VaultPath("Accent.md")!)
            _ = try index.refreshNotes()
            #expect(try hits("tide", in: long).map(\.excerpt)
                == ["…Notes from the second season before I write why the tide turns."])
            #expect(try hits("ebbs", in: VaultPath("Accent.md")!).map(\.excerpt) == ["The cafeParis\u{301} ebbs."])

            // Suggestions and the evidence for a model keep the indexed text.
            let evidence = try index.discoveryEvidence(to: question, limit: 20, maxBytes: .max)
            let match = try #require(evidence.matches.first { $0.path == note })
            #expect(match.excerpt == "The ‹tide› ‹record› and the notes ‹disagree› here. See  for the talk.")
            #expect(!String(decoding: try evidence.json(), as: UTF8.self).contains("See Reading"))
        }
    }

    @Test func paragraphHitsKeepCitationOccurrencesThroughEdits() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let file = root.appendingPathComponent(note.value)
            let first = "[Opening](Sources/Field%20Reading%20Notes.pdf#page=1)"
            let second = "[Inlet](Sources/Field%20Reading%20Notes.pdf#page=2)"
            let inlet = "Bathymetry at the inlet. \(second) and \(second)"
            let body = "🌊 Opening \(first)\r\n\r\nSediment levels varied.\r\n\r\n\(inlet)"
            try Data(body.utf8).write(to: file)
            _ = try index.refreshNotes()

            let match = try #require(try index.searchLibrary("Bathymetry", limit: 5).rows.first)
            #expect(match.node.page == 1)
            let location = try #require(match.location)
            #expect(location.page == PassageLocation.Page(source: source, number: 2))
            #expect(!location.ambiguous && location.paragraph == 3)
            #expect(location.range == (body as NSString).range(of: inlet))
            let sediment = try #require(try index.searchLibrary("Sediment", limit: 5).rows.first?.location)
            #expect(sediment.pageIssue == nil && sediment.page == nil)

            let uses = try index.citationOccurrences(in: note)
            #expect(uses.map(\.page) == [1, 2, 2])
            let text = body as NSString
            #expect(uses.map(\.range) == [text.range(of: first), text.range(of: second),
                                         text.range(of: second, options: .backwards)])
            #expect(try index.edges().filter { $0.from == note && $0.kind == .citation }.count == 2)

            let wiki = "[[Field Reading Notes.pdf#page=2|Inlet]]"
            let edited = "🦀 Bathymetry compared \(first) with \(wiki)"
            try Data(edited.utf8).write(to: file, options: .atomic)
            _ = try index.refreshNotes()
            #expect(try index.search("Sediment").isEmpty)
            let revised = try #require(try index.searchLibrary("Bathymetry", limit: 5).rows.first?.location)
            #expect(revised.pageIssue == .multiple && revised.page == nil)
            #expect(revised.range == NSRange(location: 0, length: edited.utf16.count))
            let current = try index.citationOccurrences(in: note)
            #expect(current.map(\.origin) == [.markdown, .wikilink])
            #expect(current.last?.range == (edited as NSString).range(of: wiki))
        }
    }

    @Test func noteRefreshDuringExtractionSurvivesPagePublication() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let file = root.appendingPathComponent(note.value)
            try Data("Ebbtide".utf8).write(to: file)
            _ = try index.refreshNotes()
            let gate = NSLock()
            // Interleave a complete save while extraction is in flight, without a timing race.
            let extractor = MockExtractor { _ in
                try #require(gate.try())
                defer { gate.unlock() }
                try Data("Floodtide".utf8).write(to: file, options: .atomic)
                _ = try index.refreshNotes()
                return PDFPageText(count: 1, pages: [(1, "Tidewater")], problem: nil)
            }
            try index.finishPDFIndex(serializingWith: gate, extractor: extractor)
            #expect(index.pendingPDFCount == 0)
            #expect(try index.search("Ebbtide").isEmpty)
            #expect(try index.search("Floodtide").map(\.path) == [note])
            #expect(try index.search("Tidewater").map(\.path) == [source])
        }
    }
}
