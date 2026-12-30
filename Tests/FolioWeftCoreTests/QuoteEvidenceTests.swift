import Foundation
import PDFKit
import Testing
@testable import FolioWeftCore

struct QuoteEvidenceTests {
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let other = VaultPath("Reading checklist.md")!
    private let question = ExplanationService.compareUseQuestion

    @Test func selectTheRightRepeatAndNeverTransferAnOffsetAcrossEditions() throws {
        let quote = "🔍 Tide"
        let text = "Low \(quote) at noon. High \(quote) at dusk."
        let second = (text as NSString).range(of: quote, options: .backwards)
        #expect(QuoteLocation.capture(in: text, page: 2, quote: quote, preferred: nil) == nil)
        let recorded = try #require(QuoteLocation.capture(in: text, page: 2, quote: quote, preferred: second))
        #expect(recorded.range == second)
        let same = QuoteLocation.locate(in: text, page: 2, quote: quote, recorded: recorded, sameEdition: true)
        #expect(same.match == .located && same.range == second)
        let duplicates = QuoteLocation.locate(in: quote + " or " + quote, page: 2, quote: quote,
                                              recorded: recorded, sameEdition: false)
        #expect(duplicates.match == .ambiguous && duplicates.range == nil)
        let shifted = "New page header. " + String(repeating: "x", count: 40) + " \(quote) at dusk."
        let long = String(shifted.dropFirst(17))
        let window = QuoteLocation.capture(in: long, page: 2, quote: quote, preferred: nil)
        let relocated = QuoteLocation.locate(in: shifted, page: 2, quote: quote, recorded: window, sameEdition: false)
        #expect(relocated.match == .located && relocated.range == (shifted as NSString).range(of: quote))
        #expect(QuoteLocation.locate(in: "Changed \(quote)", page: 2, quote: quote,
                                    recorded: recorded, sameEdition: false).match == .nearbyTextChanged)
        #expect(QuoteLocation.locate(in: "aaa", page: 2, quote: "aa", recorded: nil, sameEdition: false).match == .ambiguous)
        #expect(QuoteLocation.capture(in: text, page: 2, quote: quote,
                                      preferred: NSRange(location: Int.max, length: Int.max)) == nil)
        let original = "🌊\r\nA\r\nB\r\n"
        let position = (original as NSString).range(of: "A\r\nB")
        let lines = QuoteLocation.capture(in: original, page: 1, quote: "A\r\nB", preferred: position)
        let multiline = QuoteLocation.locate(in: original, page: 1, quote: "A\nB", recorded: lines, sameEdition: false)
        #expect(multiline.match == .located && multiline.range == position)
    }

    private struct Payload: Decodable {
        struct Note: Decodable {
            let path: VaultPath
            let pdfVersion: QuoteEvidence.Edition?
            let quoteMatch: QuoteEvidence.Match?
        }
        struct Relationships: Decodable {
            struct Anchor: Decodable {
                let source: VaultPath
                let page: Int
                let citationChanged: Bool?
                let capturedSHA256: String?
                let rangeUTF16: NSRange?
            }
            struct Endpoint: Decodable { let currentSHA256: String? }
            let quoteAnchors: [Anchor]
            let endpoints: [Endpoint]
        }
        let notes: [Note]
        let relationships: Relationships?
    }

    @Test func aConcurrentFilingReviewCannotRevokeAnUnchangedComparison() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let first = VaultPath("Inbox/A recognizable observation.md")!
            let second = VaultPath("Inbox/The sampling window.md")!
            let index = try VaultIndex(root: root)
            _ = try index.refreshNotes()
            let model = ExplanationTests.MockExplanationModel(budget: .init(contextTokens: 8192))
            let service = try ExplanationService(index: index, model: model)
            let filing = try FilingService(index: index, model: nil)
            let selection = try service.selection(first: first, second: second)
            let request = try service.prepare(question: question, for: selection)
            _ = try await service.explain(request)
            let original = try #require(await request.lastAttemptedRequest)
            try await withThrowingTaskGroup(of: Void.self) { jobs in
                jobs.addTask { try index.finishPDFIndex() }
                for _ in 0..<4 {
                    jobs.addTask { _ = try #require(try filing.prepare(first)) }
                    jobs.addTask { #expect(await request.lastAttemptedRequest == original) }
                }
                try await jobs.waitForAll()
            }
            #expect(index.pendingPDFCount == 0)
        }
    }

    @Test func receiptSurvivesBothMovesAndAChangedPDFInvalidatesAnAttempt() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let model = ExplanationTests.MockExplanationModel(budget: .init(contextTokens: 8192))
            let files = try VaultTransaction(root: root)
            let bytes = try #require(try files.read(source))
            let text = try #require(PDFDocument(data: bytes)?.page(at: 0)?.string)
            let quote = String(text.prefix(12))
            let range = (text as NSString).range(of: quote)
            let saved = try VaultWriter(root: root).capture(source: source, page: 1, quote: quote, reason: "Purpose",
                                                          capturedWith: nil, selectionRange: range)
            let moves = try VaultMoves(root: root)
            let passage = try moves.move(saved, to: VaultPath("Thesis")!)
            let pdf = try moves.renamePDF(source, to: "Relocated.pdf")
            let history = try VaultActivityLog(bytes: try #require(try files.read(VaultActivityFile.path)))
            let note = try NoteDocument(path: passage, bytes: try #require(try files.read(passage)))
            let id = try #require(note.metadata.id)
            let location = try #require(history.captureReceipt(id)?.quoteLocation)
            #expect(location.range == range && !location.after.isEmpty)

            let service = try ExplanationService(root: root, model: model)
            func select() throws -> ExplanationSelection { try service.selection(first: passage, second: other) }
            let selection = try select()
            let request = try service.prepare(question: question, for: selection)
            _ = try await service.explain(request)
            let original = try #require(await request.lastAttemptedRequest)
            #expect(await model.requests == [original])
            let payload = try JSONDecoder().decode(Payload.self, from: original.contextJSON)
            let first = try #require(payload.notes.first { $0.path == passage })
            #expect(first.pdfVersion == .unchanged && first.quoteMatch == .located)
            let anchor = try #require(payload.relationships?.quoteAnchors.first)
            #expect(anchor.page == 1 && anchor.rangeUTF16 == range)
            #expect(anchor.capturedSHA256 == SourceObservation.digest(of: bytes))
            #expect(!String(decoding: original.contextJSON, as: UTF8.self).contains(location.after.prefix(15)))

            let waiting = try service.prepare(question: question, for: selection)
            let replacement = bytes + Data("\n% metadata edit\n".utf8)
            try replacement.write(to: root.appending(path: pdf.value), options: .atomic)
            #expect(throws: ExplanationError.unavailableForSelection) {
                try service.prepare(question: question, for: selection)
            }
            await #expect(throws: ExplanationError.unavailableForSelection) { try await service.explain(waiting) }
            #expect(await request.lastAttemptedRequest == nil)
            #expect(await model.requests.count == 1)

            let current = try select()
            for mode in [ExplanationRelationships.included, .excluded] {
                let fresh = try service.prepare(question: question, for: current, relationships: mode)
                _ = try await service.explain(fresh)
                let attempt = try #require(await fresh.lastAttemptedRequest)
                let context = try JSONDecoder().decode(Payload.self, from: attempt.contextJSON)
                let changed = try #require(context.notes.first { $0.path == passage })
                #expect(changed.pdfVersion == .changed && changed.quoteMatch == .located)
                if mode == .included {
                    #expect(context.relationships?.quoteAnchors.first?.capturedSHA256 == anchor.capturedSHA256)
                    #expect(context.relationships?.endpoints.compactMap(\.currentSHA256) == [SourceObservation.digest(of: replacement)])
                } else {
                    #expect(context.relationships == nil)
                    #expect(!String(decoding: attempt.contextJSON, as: UTF8.self).contains("SHA256"))
                }
            }
        }
    }

    @Test func projectingALinkInTheQuoteCannotHideAChangedCitation() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let saved = try VaultWriter(root: root).capture(source: source, page: 1, quote: "original",
                                                            reason: "Recheck", capturedWith: nil)
            let bytes = try Data(contentsOf: root.appending(path: source.value))
            let replacement = VaultPath("Sources/Other.pdf")!
            let changed = bytes + Data("\n% a different file\n".utf8)
            try changed.write(to: root.appending(path: replacement.value))
            let url = root.appending(path: saved.value)
            let text = try String(contentsOf: url, encoding: .utf8)
                .replacingOccurrences(of: "> original", with: "> [original](\(other.relativeLink(from: saved)))")
                .replacingOccurrences(of: source.markdownLink(from: saved, page: 1),
                                      with: replacement.markdownLink(from: saved, page: 2))
            try Data(text.utf8).write(to: url)
            let note = try NoteDocument(path: saved, bytes: Data(text.utf8))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let evidence = try #require(try index.verifyQuote(
                in: note, source: replacement, sourceID: nil, digest: SourceObservation.digest(of: changed),
                page: 2, text: nil))
            #expect(evidence.match == .citationChanged)
            let model = ExplanationTests.MockExplanationModel()
            let filing = try ModelContextBuilder().filing(note: note, offeredFolders: [], modelID: model.modelID,
                                                          budget: model.budget, evidence: evidence)
            struct Filing: Decodable { let quoteMatch: QuoteEvidence.Match }
            #expect(try JSONDecoder().decode(Filing.self, from: filing.request.contextJSON).quoteMatch == .citationChanged)

            let service = try ExplanationService(index: index, model: model)
            let pair = try service.selection(first: saved, second: other)
            let request = try service.prepare(question: question, for: pair)
            _ = try await service.explain(request)
            let sent = try #require(await request.lastAttemptedRequest)
            let context = try JSONDecoder().decode(Payload.self, from: sent.contextJSON)
            #expect(context.notes.first { $0.path == saved }?.quoteMatch == .citationChanged)
            let anchor = try #require(context.relationships?.quoteAnchors.first)
            #expect(anchor.source == replacement && anchor.page == 2 && anchor.citationChanged == true)
            #expect(anchor.capturedSHA256 == nil && anchor.rangeUTF16 == nil)
            #expect(!String(decoding: sent.contextJSON, as: UTF8.self).contains(SourceObservation.digest(of: bytes)))
        }
    }

    @Test func legacyUnknownEditedMissingAndUnavailableQuotesRemainDistinct() throws {
        try DisposableVaultFixture.withCopy { root in
            let bytes = try #require(try VaultTransaction(root: root).read(source))
            let hash = SourceObservation.digest(of: bytes)
            let saved = try VaultWriter(root: root).capture(source: source, page: 1, quote: "A field note",
                                                          reason: "Compare", capturedWith: nil)
            let files = try VaultTransaction(root: root)
            let note = try NoteDocument(path: saved, bytes: try #require(try files.read(saved)))
            let receipt = try #require(try VaultActivityFile(reading: files.read).log.captureReceipt(note.metadata.id!))
            func verify(_ receipt: VaultActivity?, quote: String = "A field note", page: Int = 1,
                        digest: String? = hash, text: String = "A field note") -> QuoteEvidence {
                QuoteEvidence.check(receipt: receipt, noteID: note.metadata.id, capturedAt: note.metadata.capturedAt,
                                    quote: quote, source: source, sourceID: nil, page: page, digest: digest, pageText: text)
            }
            #expect(verify(nil).edition == .unknown)
            #expect(verify(nil).match == .textOnly)
            #expect(verify(receipt, quote: "Edited").match == .edited)
            #expect(verify(receipt, page: 2).match == .citationChanged)
            #expect(verify(receipt, digest: nil).edition == .unavailable)
            #expect(verify(receipt, text: "Other").match == .missing)
        }
    }
}
