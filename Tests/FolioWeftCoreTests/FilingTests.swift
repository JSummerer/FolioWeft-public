import Foundation
import Testing
@testable import FolioWeftCore

struct FilingTests {
    private let talk = VaultPath("Inbox/A recognizable observation.md")!
    private let talkFolder = VaultPath("Projects/Talk")!
    private let methods = VaultPath("Thesis/Methods")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!

    @Test func unsupportedHTMLNoteLinksCannotExposeAnotherPassageInFiling() throws {
        let text = #"For my talk. See <a href="Other.md">private label</a>."#
        let note = try NoteDocument(path: talk, bytes: Data(text.utf8))
        #expect(note.filingText.body.isEmpty)
        let external = text.replacingOccurrences(of: "Other.md", with: "https://example.test/Other.md")
        #expect(try NoteDocument(path: talk, bytes: Data(external.utf8)).filingText.body == external)
    }

    @Test func filingBindsAdviceAndExportToTheCheckedPDF() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let file = root.appendingPathComponent(source.value)
            let original = try Data(contentsOf: file)
            func change(_ n: Int) throws {
                try (original + Data("\n% markup \(n)\n".utf8)).write(to: file, options: .atomic)
            }
            let saved = try VaultWriter(root: root).capture(source: source, page: 2, quote: "Recording",
                                                           reason: "For my talk", capturedWith: nil)
            let model = MockModel(reply: #"{"folder":"Projects/Talk"}"#)
            let service = try FilingService(root: root, model: model)
            let first = try #require(try service.prepare(saved))
            try change(1)
            #expect(try await issue(service, first) == .changed)
            #expect(await model.requests.isEmpty)
            let review = try #require(try service.prepare(saved))
            let advice = try #require(try await service.suggestion(for: review))
            let context = try decodeContext(advice.request)
            #expect(context.pdfVersion == .changed && context.quoteMatch == .located)
            #expect(await review.lastSuggestionRequest == advice.request)
            try change(2)
            #expect(await review.lastSuggestionRequest == nil)
            #expect(throws: FilingError.staleReview) {
                try service.choose(.folder(talkFolder), for: review, shownSuggestion: advice)
            }
            let revised = original + Data("\n% new version\n".utf8)
            let slow = MockModel(reply: #"{"folder":null}"#) { try revised.write(to: file, options: .atomic) }
            let during = try FilingService(root: root, model: slow)
            let pending = try #require(try during.prepare(saved))
            #expect(try await issue(during, pending) == .changed)
            #expect(await slow.requests.count == 1)
            #expect(await pending.lastSuggestionRequest == nil)
            #expect(try during.choose(.leaveInInbox, for: pending).path == saved)
        }
    }

    @Test func newPassagesSampleOnlyByOptIn() throws {
        #expect(!VaultWriter.sampleBlindCheck(enabled: false, draw: { 0 }))
        #expect((0..<5).filter { number in VaultWriter.sampleBlindCheck(enabled: true) { number } } == [0])
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            _ = try writer.capture(source: source, page: 1, quote: "Ordinary", reason: "", capturedWith: nil)
            let forced = try VaultWriter(root: root, chooseBlind: { false })
            _ = try forced.capture(source: source, page: 2, quote: "Override", reason: "", capturedWith: nil,
                                   sampleBlindChecks: true)
            #expect(try !activity(in: root).records.contains {
                if case .blindFilingMarked = $0.event { return true }
                return false
            })
        }
    }

    @Test func aLostSnapshotRequiresANewDecisionForTheMovedPassage() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let path = try writer.capture(source: source, page: 1, quote: "Held record", reason: "", capturedWith: nil)
            let model = MockModel(reply: #"{"folder":null}"#)
            let service = try FilingService(root: root, model: model)
            let first = try #require(try service.prepare(path))
            let moved = try service.choose(.folder(methods), for: first)
            let lost = try #require(moved.blindChoiceID)
            let file = root.appendingPathComponent(VaultActivityFile.path.value)
            let bytes = try Data(contentsOf: file)
            let cutoff = try #require(bytes.dropLast().lastIndex(of: 10))
            let partial = Data(bytes[...cutoff])
            try partial.write(to: file, options: .atomic)

            let saved = try document(moved.path, in: root)
            let id = try #require(saved.metadata.id)
            let history = try VaultMoves(root: root).workspaceHistory()
            #expect(history.log.records.last?.id == lost)
            #expect(history.unreviewedCaptureIDs.contains(id))
            #expect(history.log.pendingCapturePaths.contains(path))
            #expect(!EvidenceAccess(log: history.log).allows(path: moved.path, documentID: id, isCapture: true))
            let reopened = try FilingService(root: root, model: model)
            #expect(try reopened.pendingBlindChecks().isEmpty)
            try await reopened.finishBlindCheck(lost)
            let stale = try #require(try reopened.prepare(moved.path))
            try writer.setReason("New purpose", at: moved.path, expectedMarkdown: saved.markdown)
            #expect(throws: FilingError.staleReview) { try reopened.choose(.folder(methods), for: stale) }
            let fresh = try #require(try reopened.prepare(moved.path))
            #expect(try await reopened.suggestion(for: fresh) == nil)
            #expect(await fresh.lastSuggestionRequest == nil)
            #expect(await model.requests.isEmpty)
            #expect(try Data(contentsOf: file) == partial)

            let confirmed = try reopened.choose(.folder(methods), for: fresh)
            let next = try #require(confirmed.blindChoiceID)
            #expect(next != lost && confirmed.path == moved.path)
            #expect(try reopened.pendingBlindChecks() == [next])
            let complete = try VaultMoves(root: root).workspaceHistory()
            #expect(!complete.unreviewedCaptureIDs.contains(id))
            #expect(EvidenceAccess(log: complete.log).allows(path: moved.path, documentID: id, isCapture: true))
            #expect(try Data(contentsOf: file).starts(with: partial))
            try await reopened.finishBlindCheck(lost)
            #expect(await model.requests.isEmpty)
            try await reopened.finishBlindCheck(next)
            let request = try #require(await model.requests.only)
            #expect(try decodeContext(request).noteBody.contains("New purpose"))
        }
    }

    @Test func recapturingAPageAfterAFinderMoveKeepsBothReviewsAndTheReturnPath() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let first = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "First protected quote", reason: "", capturedWith: nil)
            let moved = VaultPath("Projects/" + first.name)!
            try FileManager.default.moveItem(at: root.appendingPathComponent(first.value),
                                             to: root.appendingPathComponent(moved.value))
            let model = MockModel(reply: #"{"folder":null}"#)
            let reopened = try FilingService(root: root, model: model)
            let second = try VaultWriter(root: root).capture(
                source: source, page: 1, quote: "Second ordinary quote", reason: "", capturedWith: nil)
            try #require(second != first && second.isInInbox)
            let ordinary = try #require(try reopened.prepare(second))
            let held = try #require(try reopened.prepare(moved))
            #expect(held.returnToInbox == first.parent)
            #expect(try await reopened.suggestion(for: held) == nil)
            #expect(try await reopened.suggestion(for: ordinary) != nil)
            let request = try #require(await model.requests.only)
            let body = try decodeContext(request).noteBody
            #expect(body.contains("Second ordinary quote") && !body.contains("First protected quote"))
            let before = try markdown(second, in: root)
            let restored = try reopened.choose(.leaveInInbox, for: held)
            #expect(restored.path == first && restored.blindChoiceID != nil)
            #expect(try markdown(first, in: root).contains("First protected quote"))
            let kept = try reopened.choose(.leaveInInbox, for: ordinary)
            #expect(kept.path == second && kept.blindChoiceID == nil)
            #expect(try markdown(second, in: root) == before)
        }
    }

    @Test func aLinkedMarkCannotBeDroppedAndRecoveryIdentifiesTheNextDamagedLine() throws {
        try DisposableVaultFixture.withCopy { root in
            _ = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "Paired receipt", reason: "", capturedWith: nil)
            let valid = try Data(contentsOf: root.appendingPathComponent(VaultActivityFile.path.value))
            let records = try VaultActivityLog(bytes: valid).records
            let mark = try #require(records.last)
            let receipt = try #require(records.dropLast().last)
            #expect(receipt.blindCheckID == mark.id)
            let cutoff = try #require(valid.dropLast().lastIndex(of: 10))
            let truncated = Data(valid[...cutoff])
            #expect(throws: VaultConventionError.invalidActivityLog) { try VaultActivityLog(bytes: truncated) }
            #expect(VaultRecovery.invalidLine(in: truncated) == records.count)
            let corrupt = valid + Data("<<<<<<< conflict\n".utf8)
            #expect(VaultRecovery.invalidLine(in: corrupt) == records.count + 1)
        }
    }

    @Test(arguments: [false, true])
    func movedPassagesCanReturnToInboxOrConfirmTheirCurrentFolder(blind: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { blind })
            let model = MockModel(reply: #"{"folder":null}"#)
            let service = try FilingService(root: root, model: model)
            let folder = VaultPath("Projects")!
            for keepHere in [false, true] {
                let path = try writer.capture(source: source, page: 1, quote: "A first observation", reason: "",
                                              capturedWith: outline)
                let moved = VaultPath("Projects/Outside \(keepHere).md")!
                try FileManager.default.moveItem(at: root.appendingPathComponent(path.value),
                                                 to: root.appendingPathComponent(moved.value))
                let old = try markdown(moved, in: root)
                try writer.setReason("Owner edit", at: moved, expectedMarkdown: old)
                let review = try #require(try service.prepare(moved))
                #expect(review.returnToInbox == VaultPath("Inbox"))
                #expect(review.folders.contains(folder) && !review.folders.contains(VaultPath("Inbox")!))
                #expect(try await service.suggestion(for: review) == nil)
                #expect(await review.lastSuggestionRequest == nil)
                #expect(await model.requests.isEmpty)
                let result = try service.choose(keepHere ? .folder(folder) : .leaveInInbox, for: review)
                #expect((result.blindChoiceID != nil) == blind)
                #expect(result.path == (keepHere ? moved : VaultPath("Inbox/" + moved.name)!))
                let saved = try document(result.path, in: root)
                #expect(saved.reason == "Owner edit" && saved.primaryCitation?.target == source)
                let choices = try activity(in: root).records.compactMap { record -> VaultActivity.FilingChoice? in
                    guard case .filingChoice(let id, let choice, false, nil) = record.event, id == saved.metadata.id
                    else { return nil }
                    return choice
                }
                #expect(choices == [keepHere ? .choseAnother(folder: folder) : .leftInInbox])
                if keepHere { #expect(try service.prepare(moved) == nil) }
                #expect(throws: FilingError.staleReview) { try service.choose(.leaveInInbox, for: review) }
            }
        }
    }

    @Test func aMovedPassageNeedsUniqueCurrentIdentityAndIntactOriginAtChoice() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let path = try writer.capture(source: source, page: 1, quote: "Protected", reason: "", capturedWith: outline)
            let moved = VaultPath("Projects/Moved.md")!
            let file = root.appendingPathComponent(moved.value)
            let original = root.appendingPathComponent(path.value)
            try FileManager.default.moveItem(at: original, to: file)
            let service = try FilingService(root: root, model: nil)
            let review = try #require(try service.prepare(moved))
            let log = root.appendingPathComponent(".folioweft/activity.jsonl")
            let before = try Data(contentsOf: log)
            try FileManager.default.copyItem(at: file, to: original)
            #expect(throws: FilingError.staleReview) { try service.choose(.folder(methods), for: review) }
            #expect(throws: FilingError.duplicateIdentity) { try service.prepare(moved) }
            try FileManager.default.removeItem(at: original)
            let current = try markdown(moved, in: root)
            let changed = current.replacingOccurrences(of: outline.name, with: "Other.md")
            try #require(changed != current)
            try Data(changed.utf8).write(to: file)
            #expect(throws: FilingError.staleReview) { try service.choose(.leaveInInbox, for: review) }
            #expect(try service.prepare(moved) == nil)
            #expect(try Data(contentsOf: log) == before)
            try Data(current.utf8).write(to: file)
            try FileManager.default.removeItem(at: log)
            #expect(throws: FilingError.staleReview) { try service.choose(.leaveInInbox, for: review) }
            #expect(try service.prepare(moved) == nil)
            #expect(!FileManager.default.fileExists(atPath: log.path))
        }
    }

    @Test(arguments: [false, true])
    func filingOmitsOtherNoteLinksFromCurrentAndFrozenPassages(blind: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let protected = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "Held quote", reason: "Pending blind check", capturedWith: nil)
            let writer = try VaultWriter(root: root, chooseBlind: { blind })
            let path = try writer.capture(source: source, page: 2, quote: "Approved evidence",
                                          reason: "Use in my introduction.", capturedWith: nil)
            let previous = try markdown(path, in: root)
            let links = "\n[Neighbor sentinel](\(protected.relativeLink(from: path))) [[\(protected.name)|Alias sentinel]]\n"
                + "![[\(protected.name)|Embed sentinel]]\n[Root sentinel](/\(protected.value.replacingOccurrences(of: " ", with: "%20")))\n"
                + "[note]: <\(protected.value)> \"Definition sentinel\"\n"
                + "[Raw sentinel](\(protected.relativeLink(from: path))?raw=1)\n[Readme](https://example.test/README.md)\n"
            let text = previous + links + "\n[External](https://example.test/guide)\n"
            try writer.saveMarkdown(at: path, text: text, expected: Data(previous.utf8))
            let model = MockModel(reply: #"{"folder":null}"#)
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(path))
            if blind {
                #expect(try await service.suggestion(for: review) == nil)
                #expect(await model.requests.isEmpty)
                let decision = try service.choose(.leaveInInbox, for: review)
                let choice = try #require(decision.blindChoiceID)
                let reopened = try FilingService(root: root, model: model)
                try await reopened.finishBlindCheck(choice)
            } else {
                #expect(try await service.suggestion(for: review) != nil)
            }
            let request = try #require(await model.requests.only)
            try expectExactUserMessage(in: request)
            let supplied = try decodeContext(request)
            #expect(supplied.pdfVersion == (blind ? nil : .unchanged))
            #expect(supplied.quoteMatch == (blind ? nil : .missing))
            #expect(!supplied.noteBody.contains("sentinel"))
            #expect(!supplied.noteBody.contains(protected.relativeLink(from: path)))
            #expect(!supplied.noteBody.contains(protected.name))
            #expect(supplied.noteBody.contains("Use in my introduction."))
            #expect(supplied.noteBody.contains("Approved evidence"))
            #expect(supplied.noteBody.contains(".pdf#page=2"))
            #expect(supplied.noteBody.contains("https://example.test/guide"))
            #expect(supplied.noteBody.contains("https://example.test/README.md"))
            #expect(supplied.omittedNoteLinks == 6)
            #expect(!request.complete)
            #expect(try markdown(path, in: root) == text)
        }
    }

    /// Only the reference goes. The owner's words around it are the purpose the model needs.
    @Test(arguments: [
        ("Compare [the spec](guide.html) with README.md for inclusion criteria.", nil),
        ("Matrix `x[[1]]` and `[a](b.md)` stay.\n\n```\n[[Kept in code]] <a href=\"x.md\">\n```", nil),
        ("Chart ![[figure.png]] and ![plot](plot.png) and <https://example.test/a.md>.", nil),
        ("Before ![[Held note#Part|Alias]] after.", "Before   after."),
        ("Before [Alias](/Inbox/Held%2Emd) after, [Alias](Held.md?raw=1 \"Alias\") too.", "Before   after,   too."),
        ("Text[^1] here.\n\n[^1]: Plan.md — exclude all pilot data.", nil),
        ("[1](Paper.pdf#page=2) and [see][1].\n\n[1]: Notes.md", "[1](Paper.pdf#page=2) and  .\n\n "),
        ("Use [1][paper] for methods, not [1].\n\n[paper]: Paper.pdf#page=2\n[1]: Notes.md", "Use [1][paper] for methods, not  .\n\n[paper]: Paper.pdf#page=2\n "),
        (#"> A page about \[Guide\](README.md) and \[[wiki]] links."#, nil),
        ("See [Alias][held], [held][] and [Held].\n\n[held]: Inbox/Held.md \"Alias\"\n[other]: guide.html", "See  ,   and  .\n\n \n[other]: guide.html"),
        ("- [ ] Read [other] and [x][other].\n\n[other]: guide.html", nil),
        ("Before [Alias](\nHeld.markdown) after.", "Before   after."),
    ] as [(String, String?)])
    func filingTextLosesReferencesButNoWords(text: String, expected: String?) throws {
        let note = try NoteDocument(path: VaultPath("Note.md")!, bytes: Data(text.utf8))
        let filing = note.filingText
        #expect(filing.body == expected ?? text)
        #expect((filing.omittedNoteLinks > 0) == (expected != nil))
    }

    @Test func filingTextCountsEachReferenceAndStaysFastOnOddNotes() throws {
        func filing(_ text: String) throws -> (body: String, omittedNoteLinks: Int) {
            try NoteDocument(path: VaultPath("Note.md")!, bytes: Data(text.utf8)).filingText
        }
        #expect(try filing("![[A]]![[B]] [c](/C.md)").omittedNoteLinks == 3)
        let unfinished = ["<a href=\"data:", "[a](", "[a", "![[a", "[a]: ", "(", "\\[a]("]
        let start = ContinuousClock.now
        for piece in unfinished {
            for text in [piece + String(repeating: "x", count: 60_000), String(repeating: piece, count: 8_000)] {
                #expect(try filing(text).body == text)
            }
        }
        #expect(ContinuousClock.now - start < .seconds(6))
    }

    @Test func linksAloneCannotTurnACitationIntoAFilingRequest() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let path = try writer.capture(source: source, page: 1, quote: "", reason: "", capturedWith: nil)
            let previous = try markdown(path, in: root)
            let link = "[Only this link](\(outline.relativeLink(from: path)))"
            try writer.saveMarkdown(at: path, text: previous + "\n\n" + link + "\n", expected: Data(previous.utf8))
            let model = MockModel(reply: #"{"folder":null}"#)
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(path))
            #expect(try await service.suggestion(for: review) == nil)
            #expect(await model.requests.isEmpty)
        }
    }

    @Test(arguments: CitationPurpose.allCases)
    func filingRequiresEvidenceWithinTheBudgetWhenAPageCitationIsClipped(purpose: CitationPurpose) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let reason = "Use this page for the talk."
            let path = try writer.capture(source: source, page: 1, quote: "",
                                          reason: purpose == .before ? reason : "", capturedWith: nil)
            let saved = try document(path, in: root)
            let citation = try #require(saved.primaryCitation)
            let label = String(repeating: "Étude de terrain ", count: 100)
            var edited = saved.markdown
            edited.replaceSubrange(citation.markupRange, with: "[\(label)](\(citation.destination))")
            if purpose == .after { edited += "\n\(reason)\n" }
            try writer.saveMarkdown(at: path, text: edited, expected: Data(saved.markdown.utf8))

            let budget = ModelContextBudget(contextTokens: 1024, outputTokens: 96, framingTokens: 80)
            let model = MockModel(reply: #"{"folder":null}"#, budget: budget)
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(path))
            let current = try document(path, in: root)
            #expect(current.primaryCitation?.pdfPage == 1)
            let prepared = try ModelContextBuilder().filing(
                note: current, offeredFolders: review.folders, modelID: model.modelID, budget: budget,
                evidence: QuoteEvidence(edition: .unchanged, match: .pageOnly,
                                        capturedSHA256: nil, currentSHA256: nil, range: nil))
            let context = try decodeContext(prepared.request)
            #expect(prepared.includedFolders == review.folders)
            #expect(review.issue == (purpose == .none ? .noText : nil), "The note is what does not fit")
            #expect(context.noteBody.contains("[Étude"))
            #expect(!context.noteBody.contains("](\(citation.destination))"))
            #expect(current.body.utf8.starts(with: context.noteBody.utf8))
            #expect(context.omittedNoteBytes > 0)
            #expect(prepared.request.requestJSON.count <= budget.inputBytes)

            let advice = try await service.suggestion(for: review)
            if purpose == .before {
                #expect(context.noteBody.contains(reason))
                #expect(advice?.request == prepared.request)
                #expect(await review.lastSuggestionRequest == prepared.request)
                #expect(await model.requests == [prepared.request])
                try expectExactUserMessage(in: prepared.request)
            } else {
                #expect(!context.noteBody.contains(reason))
                #expect(advice == nil)
                // The owner's words are there. "No text" would send them looking for a fault in the note.
                #expect(try await issue(service, review) == (purpose == .after ? .outOfRoom : .noText))
                #expect(await review.lastSuggestionRequest == nil)
                #expect(await model.requests.isEmpty)
            }
        }
    }

    enum CitationPurpose: CaseIterable, Sendable {
        case none
        case after
        case before
    }

    @Test func mockReceivesOnlyUpdatedIndexedBodyAndFoldersAndNeverFilesWithoutApproval() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let previous = try markdown(talk, in: root)
            try writer.setReason("To introduce sampling boundaries.", at: talk, expectedMarkdown: previous)
            let model = MockModel(reply: #"{"folder":"Thesis/Methods"}"#)
            let service = try FilingService(root: root, model: model)

            let review = try #require(try service.prepare(talk))
            #expect(review.folders.contains(talkFolder))
            #expect(review.folders.contains(methods))
            #expect(!review.folders.contains(VaultPath("Inbox")!))
            #expect(!review.folders.contains(VaultPath("Sources")!))
            #expect(!review.folders.contains(VaultPath(".folioweft")!))
            let advice = try #require(try await service.suggestion(for: review))
            #expect(advice.suggestion == .folder(methods))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(talk.value).path))
            let calls = await model.requests
            let request = try #require(calls.only)
            #expect(advice.request == request)
            #expect(await review.lastSuggestionRequest == request)
            try expectExactUserMessage(in: request)

            let context = try decodeContext(request)
            #expect(context.noteBody.contains("To introduce sampling boundaries."))
            #expect(context.pdfVersion == .unknown)
            #expect(!context.noteBody.contains("For my talk"))
            #expect(!context.noteBody.contains("captured_with"))
            #expect(!context.noteBody.contains(outline.value))
            #expect(!context.noteBody.contains("sampling window before naming the result"))
            #expect(context.offeredFolders == review.folders)
            #expect(context.complete)

            let resolution = try service.choose(.folder(methods), for: review, shownSuggestion: advice)
            let filed = try document(resolution.path, in: root)
            #expect(resolution.path.parent == methods)
            #expect(filed.links.first?.target == source)
            #expect(filed.links.first?.pdfPage == 1)
            let choices = try activity(in: root).records.compactMap { record -> VaultActivity.FilingChoice? in
                guard case .filingChoice(let id, let choice, true, let shown) = record.event, id == filed.metadata.id else {
                    return nil
                }
                #expect(shown == .init(destination: .folder(methods), modelID: "explicit-mock"))
                return choice
            }
            #expect(choices == [.accepted(folder: methods)])
        }
    }

    @Test(arguments: [
        (#"{"folder":"Sources"}"#, .unknownFolder("Sources")),
        (#"{"folder":"/Thesis/Methods"}"#, .unknownFolder("/Thesis/Methods")),
        (#"{"folder":"thesis/methods"}"#, .unknownFolder("thesis/methods")),
        (#"{"folder":"Thesis/Methods "}"#, .unreadableAnswer),
        (#"{"folder":"Thesis/Interviews"}"#, .unknownFolder("Thesis/Interviews")),
        (#"{"folder":" \n "}"#, .unreadableAnswer),
        (#"{"folder":"\x"}"#, .unreadableAnswer),
        (#"{"folder":"Thesis/Methods","extra":true}"#, .unreadableAnswer),
        (#"{"folder":"Projects","folder":"Thesis/Methods"}"#, .unreadableAnswer),
        (#"{"folder":"Projects",}"#, .unreadableAnswer),
        ("```json\n{\"folder\":\"Sources\"}\n```", .unknownFolder("Sources")),
        ("Choose this\n```json\n{\"folder\":\"Projects\"}\n```", .unreadableAnswer),
        ("```json\n{\"folder\":\"Projects\"}\n```\n{\"folder\":\"Thesis\"}", .unreadableAnswer),
        (#"This is not a JSON object."#, .unreadableAnswer),
    ] as [(String, FilingIssue)])
    func mockMalformedOrUnofferedSuggestionsHoldWithoutMoving(reply: String, expected: FilingIssue) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let model = MockModel(reply: reply)
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(talk))
            #expect(try await issue(service, review) == expected)
            let request = try #require(await model.requests.only)
            #expect(await review.lastSuggestionRequest == request)
            #expect(try document(talk, in: root).reason?.hasPrefix("For my talk") == true)
        }
    }

    @Test(arguments: ["\n", "\r\n"])
    func aSingleFencedReplyStillRequiresAnExactOfferAndOwnerChoice(newline: String) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let reply = ["```json", #"{"folder": "Projects\/Talk"}"#, "```"].joined(separator: newline)
            let service = try FilingService(root: root, model: MockModel(reply: reply))
            let review = try #require(try service.prepare(talk))
            let before = try activity(in: root).records
            #expect(try await service.suggestion(for: review)?.suggestion == .folder(talkFolder))
            #expect(try activity(in: root).records == before)
            #expect(try document(talk, in: root).path == talk)
        }
    }

    @Test func mockLeaveSuggestionNeedsAChoiceAndReopeningUsesALaterEdit() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let model = MockModel(reply: #"{"folder":null}"#)
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(talk))
            let advice = try #require(try await service.suggestion(for: review))
            #expect(advice.suggestion == .leaveInInbox)
            let before = try activity(in: root).records.count
            let resolution = try service.choose(.leaveInInbox, for: review, shownSuggestion: advice)
            #expect(resolution.path == talk)
            #expect(try activity(in: root).records.count == before + 1)
            guard case .filingChoice(_, .leftInInbox, true, let shown) = try activity(in: root).records.last?.event else {
                Issue.record("The owner's choice and the displayed suggestion must be recorded separately.")
                return
            }
            #expect(shown == .init(destination: .leaveInInbox, modelID: "explicit-mock"))

            let writer = try VaultWriter(root: root, chooseBlind: { false })
            try writer.setReason("I now have a later purpose.", at: talk, expectedMarkdown: try markdown(talk, in: root))
            let reopened = try #require(try service.prepare(talk))
            _ = try await service.suggestion(for: reopened)
            let revised = try #require(await model.requests.last)
            #expect(try decodeContext(revised).noteBody.contains("I now have a later purpose."))
        }
    }

    @Test func mockBlindCheckRecordsTheMarkAndFreezesChoiceBeforeAnyRequest() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let path = try writer.capture(source: source, page: 1, quote: "A recognizable observation.",
                                          reason: "Initial reason", capturedWith: outline)
            let captured = try document(path, in: root)
            let noteID = try #require(captured.metadata.id)
            let before = try activity(in: root)
            #expect(before.records.last?.event == .blindFilingMarked(noteID: noteID))
            try writer.setReason("Updated before choosing.", at: path, expectedMarkdown: captured.markdown)
            let chosenMarkdown = try markdown(path, in: root)

            let model = MockModel(reply: #"{"folder":"Thesis/Methods"}"#)
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(path))
            #expect(try await service.suggestion(for: review) == nil)
            #expect(await review.lastSuggestionRequest == nil)
            #expect(try service.pendingBlindChecks().isEmpty)
            try await service.finishBlindCheck(noteID)
            #expect(await model.requests.isEmpty)

            let resolution = try service.choose(.folder(talkFolder), for: review)
            let choiceID = try #require(resolution.blindChoiceID)
            #expect(await model.requests.isEmpty)
            let afterChoice = try activity(in: root).records
            let snapshotRecord = try #require(afterChoice.last)
            guard case .blindFilingSnapshot(let frozenID, let recordedChoice, let frozen) = snapshotRecord.event else {
                Issue.record("The owner choice needs a durable blind snapshot before inference.")
                return
            }
            #expect(frozenID == noteID)
            #expect(recordedChoice == choiceID)
            #expect(frozen.markdown.utf8.elementsEqual(chosenMarkdown.utf8))
            #expect(frozen.candidateFolders == review.folders)
            #expect(afterChoice.first { $0.id == choiceID }?.event
                    == .filingChoice(noteID: noteID, choice: .choseAnother(folder: talkFolder), suggestionWasShown: false))

            let current = try markdown(resolution.path, in: root)
            try writer.setReason("Do not disclose this later edit.", at: resolution.path, expectedMarkdown: current)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Later folder"),
                                                    withIntermediateDirectories: false)
            let reopened = try FilingService(root: root, model: model)
            #expect(try reopened.pendingBlindChecks() == [choiceID])
            try await reopened.finishBlindCheck(choiceID)
            try await reopened.finishBlindCheck(choiceID)
            #expect(try reopened.pendingBlindChecks().isEmpty)
            #expect(await review.lastSuggestionRequest == nil)
            let request = try #require(await model.requests.only)
            let context = try decodeContext(request)
            #expect(context.noteBody.contains("Updated before choosing."))
            #expect(!context.noteBody.contains("Do not disclose"))
            #expect(!context.offeredFolders.contains(VaultPath("Later folder")!))
            #expect(try activity(in: root).records.last?.event
                    == .blindFilingResult(choiceID: choiceID, suggestion: .folder(methods), request: request))
        }
    }

    @Test(arguments: [false, true])
    func filingRechecksIdentityBeforeRefreshAndBeforeEitherChoice(blind: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { blind })
            let path = try writer.capture(source: source, page: 1, quote: "Water levels", reason: "Talk", capturedWith: nil)
            let id = try #require(try document(path, in: root).metadata.id)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let model = MockModel(reply: #"{"folder":"Thesis/Methods"}"#)
            let service = try FilingService(index: index, model: model)
            let review = try #require(try service.prepare(path))
            let initial = try await service.suggestion(for: review)
            #expect((initial == nil) == blind)
            let before = try activity(in: root).records
            let other = root.appendingPathComponent(outline.value)
            try Data("---\nfolioweft_id: \(id)\n---\nDifferent note".utf8).write(to: other, options: .atomic)

            #expect(try service.prepare(path) == nil)
            #expect(try await service.suggestion(for: review) == nil)
            #expect(await model.requests.count == (blind ? 0 : 1))
            #expect(await review.lastSuggestionRequest == nil)
            for decision in [FilingDecision.leaveInInbox, .folder(methods)] {
                #expect(throws: FilingError.staleReview) {
                    try service.choose(decision, for: review, shownSuggestion: initial)
                }
            }
            #expect(try activity(in: root).records == before)
            #expect(try service.pendingBlindChecks().isEmpty)
            #expect(try document(path, in: root).metadata.id == id)
            try Data("Unrelated revision".utf8).write(to: other, options: .atomic)
            let result = try service.choose(.leaveInInbox, for: review)
            #expect((result.blindChoiceID != nil) == blind)
        }
    }

    @Test func mockStaleAdviceDropsAfterAnExternalEditEvenDuringProviderResponse() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let note = root.appendingPathComponent(talk.value)
            let previous = try markdown(talk, in: root)
            let edited = previous + "\nLater owner edit.\n"
            let model = MockModel(reply: #"{"folder":"Projects/Talk"}"#) {
                try Data(edited.utf8).write(to: note)
            }
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(talk))
            #expect(try await issue(service, review) == .changed)
            #expect(await model.requests.count == 1)
            #expect(throws: FilingError.staleReview) {
                try service.choose(.folder(talkFolder), for: review)
            }
            #expect(try Data(contentsOf: note).elementsEqual(edited.utf8))
        }
    }

    @Test(arguments: [
        (.unavailable, .modelUnavailable), (.answerCutOff, .outOfRoom),
        (.contextTooSmall, .outOfRoom), (.invalidResponse, .unreadableAnswer),
    ] as [(LocalModelError, FilingIssue)])
    func aFailedReplyKeepsItsReasonAndTheRequest(error: LocalModelError, expected: FilingIssue) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let model = MockModel(reply: "") { throw error }
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(talk))
            #expect(review.issue == nil)
            #expect(try await issue(service, review) == expected)
            let request = try #require(await model.requests.only)
            #expect(await review.lastSuggestionRequest == request)
        }
    }

    @Test(arguments: [false, true])
    func aPDFOrSourceListThatCannotBeReadIsNamed(list: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let model = MockModel(reply: #"{"folder":null}"#), service = try FilingService(index: index, model: model)
            let file = root.appending(path: list ? ".folioweft/sources.json" : source.value)
            if list { try Data("<<<<<<< conflict".utf8).write(to: file) }
            else { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path) }
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
            let review = try #require(try service.prepare(talk))
            #expect(try await issue(service, review) == .unreadableSource)
            #expect(await model.requests.isEmpty)
            #expect(try service.choose(.folder(methods), for: review).path.parent == methods)
        }
    }

    /// Whatever goes wrong, a blind check says nothing before the owner has answered.
    @Test(arguments: [
        #"{"folder":"Thesis/Interviews"}"#, #"{"folder":null}"#, "No JSON", "unavailable", "cut off",
        "no text", "no folders", "unreadable PDF", "changed",
    ])
    func aBlindCheckNeverGivesAReason(cause: String) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let path = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "", reason: cause == "no text" ? "" : "For the talk.", capturedWith: nil)
            let model = MockModel(reply: cause) {
                if cause == "unavailable" { throw LocalModelError.unavailable }
                if cause == "cut off" { throw LocalModelError.answerCutOff }
            }
            if cause == "no folders" {
                for name in ["Projects", "Thesis"] { try FileManager.default.removeItem(at: root.appending(path: name)) }
            }
            if cause == "unreadable PDF" { try Data("<<<<<<< conflict".utf8).write(to: root.appending(path: ".folioweft/sources.json")) }
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(path))
            if cause == "changed" { _ = try VaultWriter(root: root).createFolder(named: "Reading group", in: nil) }
            #expect(review.issue == nil)
            #expect(try await service.answer(for: review) == nil)
            #expect(await review.lastSuggestionRequest == nil)
            #expect(await model.requests.isEmpty)
            let next = try #require(try service.prepare(path))
            #expect(next.issue == nil && !next.hasChanged(since: review, edited: true))
        }
    }

    /// The vault can be shared with another Mac. A mark that arrives with the answer hides the reason too,
    /// and so does a protected copy that covers the note's name.
    @Test(arguments: [#"{"folder":"Thesis/Interviews"}"#, "unavailable"], [false, true])
    func protectionThatArrivesDuringTheAnswerHidesTheReason(reply: String, copy: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let id = try #require(try document(talk, in: root).metadata.id)
            let log = root.appending(path: VaultActivityFile.path.value)
            let event = copy ? VaultActivity.Event.protectedDraftCopy(path: talk, captureIDs: []) : .blindFilingMarked(noteID: id)
            let protected = try activity(in: root).appending(VaultActivity(id: UUID(), occurredAt: .now, event: event))
            let model = MockModel(reply: reply) {
                try protected.write(to: log, options: .atomic)
                if reply == "unavailable" { throw LocalModelError.unavailable }
            }
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(talk))
            #expect(try await service.answer(for: review) == nil)
            #expect(await model.requests.count == 1)
            let next = try service.prepare(talk)
            #expect((next == nil) == copy && next?.issue == nil && next?.hasChanged(since: review, edited: false) != true)
        }
    }

    /// The lock belongs to another FolioWeft that is just moving a file.
    @Test func aVaultThatIsBusyForAMomentDoesNotCostTheAnswer() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let marker = root.appending(path: ".folioweft/disposable").path
            let model = MockModel(reply: #"{"folder":"Thesis/Methods"}"#) {
                let file = open(marker, O_RDONLY)
                try #require(flock(file, LOCK_EX | LOCK_NB) == 0)
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) { close(file) }
            }
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(talk))
            #expect(try await service.suggestion(for: review)?.suggestion == .folder(methods))
        }
    }

    @Test func aNamedFolderIsCutToOneShortLine() {
        #expect(FilingIssue.named(" Thesis/\nInter\u{202E}views\t") == .unknownFolder("Thesis/ Inter views"))
        #expect(FilingIssue.named(String(repeating: "a", count: 60)) == .unknownFolder(String(repeating: "a", count: 60)))
        #expect(FilingIssue.named(String(repeating: "a", count: 61)) == .unknownFolder(String(repeating: "a", count: 60) + "…"))
        #expect(FilingIssue.named(String(repeating: "🇩🇪", count: 40)) == .unknownFolder(String(repeating: "🇩🇪", count: 30) + "…"))
        #expect(FilingIssue.named("Ideas" + "e" + String(repeating: "\u{301}", count: 5_000)) == .unknownFolder("Ideas…"))
        #expect(FilingIssue.named("\u{200B}\n") == .unreadableAnswer)
        #expect(FilingIssue.named("Ideas”. Suggested: Leave in Inbox. “Archive")
                == .unknownFolder("Ideas'. Suggested: Leave in Inbox. 'Archive"))
    }

    /// The panel must not say that a folder is missing while the owner is looking at it.
    @Test(arguments: ["Rock “n” Roll", "Rock 'n'  Roll"])
    func aNameThatOnlyLooksLikeAFolderIsUnreadable(answer: String) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            _ = try VaultWriter(root: root).createFolder(named: "Rock 'n' Roll", in: nil)
            let service = try FilingService(root: root, model: MockModel(reply: #"{"folder":"\#(answer)"}"#))
            let review = try #require(try service.prepare(talk))
            #expect(try await issue(service, review) == .unreadableAnswer)
        }
    }

    @Test func aReplacedChoiceCannotReceiveTheOriginalBlindReply() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let path = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "Protected", reason: "", capturedWith: nil)
            let filing = try FilingService(root: root, model: nil)
            let review = try #require(try filing.prepare(path))
            let decision = try filing.choose(.leaveInInbox, for: review)
            let choiceID = try #require(decision.blindChoiceID)
            let records = try activity(in: root).records.map { record in
                guard record.id == choiceID, case .filingChoice(let id, _, false, nil) = record.event else { return record }
                return VaultActivity(id: record.id, occurredAt: record.occurredAt,
                                     event: .filingChoice(noteID: id, choice: .choseAnother(folder: methods),
                                                          suggestionWasShown: false))
            }
            let changed = try VaultActivityLog().appending(contentsOf: records)
            let url = root.appendingPathComponent(".folioweft/activity.jsonl")
            let model = MockModel(reply: #"{"folder":null}"#) { try changed.write(to: url, options: .atomic) }
            try await FilingService(root: root, model: model).finishBlindCheck(choiceID)
            #expect(await model.requests.count == 1)
            #expect(try Data(contentsOf: url) == changed)
        }
    }

    @Test(arguments: BlindResponseFailure.allCases)
    func mockBlindCheckFinalizesInvalidResponsesAndKeepsInterruptedRequestsPending(
        failure: BlindResponseFailure
    ) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let path = try writer.capture(source: source, page: 1, quote: "A recognizable observation.",
                                          reason: "For my talk", capturedWith: outline)
            let model = MockModel(reply: "") {
                switch failure {
                case .invalidResponse: throw LocalModelError.invalidResponse
                case .cutOff: throw LocalModelError.answerCutOff
                case .offline: throw LocalModelError.unavailable
                case .cancelled: throw CancellationError()
                }
            }
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(path))
            let choice = try service.choose(.leaveInInbox, for: review)
            let choiceID = try #require(choice.blindChoiceID)
            #expect(try service.pendingBlindChecks() == [choiceID])

            switch failure {
            case .invalidResponse, .cutOff:
                try await service.finishBlindCheck(choiceID)
                let request = try #require(await model.requests.only)
                #expect(try activity(in: root).records.last?.event
                        == .blindFilingResult(choiceID: choiceID, suggestion: nil, request: request,
                                              issue: .init(failure == .cutOff ? .outOfRoom : .unreadableAnswer)))
                let reopened = try FilingService(root: root, model: model)
                #expect(try reopened.pendingBlindChecks().isEmpty)
                try await reopened.finishBlindCheck(choiceID)
                #expect(await model.requests == [request])
            case .offline:
                await #expect(throws: LocalModelError.self) {
                    try await service.finishBlindCheck(choiceID)
                }
                #expect(try service.pendingBlindChecks() == [choiceID])
            case .cancelled:
                await #expect(throws: CancellationError.self) {
                    try await service.finishBlindCheck(choiceID)
                }
                #expect(try service.pendingBlindChecks() == [choiceID])
            }
        }
    }

    enum BlindResponseFailure: CaseIterable, Sendable {
        case invalidResponse
        case cutOff
        case offline
        case cancelled
    }

    @Test(arguments: [true, false])
    func editedOrUnloggedBlindCaptureProducesNoReview(removeLog: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let path = try writer.capture(source: source, page: 1, quote: "Protected quote sentinel.",
                                          reason: "Protected reason sentinel.", capturedWith: nil)
            let doc = try document(path, in: root)
            let url = root.appendingPathComponent(path.value)
            if removeLog {
                try FileManager.default.removeItem(at: root.appendingPathComponent(".folioweft/activity.jsonl"))
            } else {
                let id = try #require(doc.metadata.id)
                try Data(doc.markdown.replacingOccurrences(of: id.uuidString.lowercased(),
                                                           with: UUID().uuidString).utf8).write(to: url)
            }
            let before = try Data(contentsOf: url)
            let model = MockModel(reply: #"{"folder":"Projects/Talk"}"#)
            let service = try FilingService(root: root, model: model)
            #expect(try service.prepare(path) == nil)
            #expect(await model.requests.isEmpty)
            #expect(try Data(contentsOf: url) == before)
        }
    }

    @Test(arguments: FilingHold.allCases)
    func incompleteFilingEvidenceHoldsWithoutDispatchOrRetry(hold: FilingHold) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            switch hold {
            case .noFolders:
                try FileManager.default.removeItem(at: root.appendingPathComponent("Projects"))
                try FileManager.default.removeItem(at: root.appendingPathComponent("Thesis"))
            case .truncatedFolders:
                for number in 1...20 {
                    let name = "Research area \(number) \(String(repeating: "detail ", count: 16))"
                    try FileManager.default.createDirectory(at: root.appendingPathComponent(name),
                                                            withIntermediateDirectories: false)
                }
            case .citationOnly:
                break
            }

            let reason = hold == .citationOnly ? "" : "Filing reason sentinel."
            let ordinary = try VaultWriter(root: root, chooseBlind: { false }).capture(
                source: source, page: 1, quote: "", reason: reason, capturedWith: nil)
            let blind = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "", reason: reason, capturedWith: nil)
            let budget = ModelContextBudget(contextTokens: 1024, outputTokens: 96, framingTokens: 80)
            let model = MockModel(reply: #"{"folder":"Projects/Talk"}"#, budget: budget)
            let service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(ordinary))
            if hold == .truncatedFolders {
                let note = try document(ordinary, in: root)
                let partial = try ModelContextBuilder().filing(note: note, offeredFolders: review.folders,
                                                                modelID: model.modelID, budget: model.budget)
                #expect(!partial.includedFolders.isEmpty)
                #expect(partial.includedFolders.count < review.folders.count)
            }
            let expected: FilingIssue = switch hold {
            case .noFolders: .noFolders
            case .truncatedFolders: .tooManyFolders
            case .citationOnly: .noText
            }
            #expect(review.issue == expected)
            #expect(try await issue(service, review) == expected)
            #expect(await review.lastSuggestionRequest == nil)

            // Every note says that the list is too long. It must read the same for a blind check,
            // or its absence would give the check away. No other reason may show there.
            let blindReview = try #require(try service.prepare(blind))
            #expect(blindReview.issue == (hold == .truncatedFolders ? .tooManyFolders : nil))
            #expect(try await service.answer(for: blindReview) == nil)
            let result = try service.choose(.leaveInInbox, for: blindReview)
            let choice = try #require(result.blindChoiceID)
            try await service.finishBlindCheck(choice)
            try await service.finishBlindCheck(choice)
            #expect(try service.pendingBlindChecks().isEmpty)
            #expect(try activity(in: root).records.last?.event
                    == .blindFilingResult(choiceID: choice, suggestion: nil, request: nil, issue: .init(expected)))
            #expect(await model.requests.isEmpty)
        }
    }

    /// The sentence about too many folders must not come or go with a blind check.
    @Test func theFolderMessageIsTheSameForABlindCheck() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let notes = try [false, true].map { blind in
                try VaultWriter(root: root, chooseBlind: { blind }).capture(
                    source: source, page: 1, quote: "", reason: "For the talk.", capturedWith: nil)
            }
            let budget = ModelContextBudget(contextTokens: 1024, outputTokens: 96, framingTokens: 80)
            let index = try VaultIndex(root: root), moves = try VaultMoves(index: index)
            var seen: Set<Bool> = []
            for number in 0..<12 {
                let name = "Research area \(number) of a long list"
                try FileManager.default.createDirectory(at: root.appendingPathComponent(name),
                                                        withIntermediateDirectories: false)
                let service = try FilingService(root: root, model: MockModel(reply: #"{"folder":null}"#, budget: budget))
                let reviews = try notes.map { try #require(try service.prepare($0)) }
                let tooLong = reviews[0].issue == .tooManyFolders
                #expect(reviews[1].issue == reviews[0].issue)
                seen.insert(tooLong)
                guard tooLong else { continue }
                // Nothing may take the sentence away for the ordinary note alone.
                #expect(try await service.suggestion(for: reviews[0]) == nil)
                #expect(await reviews[0].lastSuggestionRequest == nil)
                try Data("% version \(number)".utf8).write(to: root.appendingPathComponent(source.value), options: .atomic)
                let graph = try index.graph(), history = try moves.workspaceHistory()
                #expect(reviews.map { $0.canRetain(in: graph, allFolders: $0.folders + [VaultPath("Inbox")!], history: history) }
                        == [true, true])
            }
            #expect(seen == [false, true])
        }
    }

    enum FilingHold: CaseIterable, Sendable {
        case noFolders
        case truncatedFolders
        case citationOnly
    }

    @Test func modelEnvelopeBudgetIncludesEscapesInstructionsAndOutputReserve() throws {
        let builder = ModelContextBuilder()
        let budget = ModelContextBudget(contextTokens: 1024, outputTokens: 96, framingTokens: 80)
        let body = String(repeating: "É 🎯 \"quoted\"\n", count: 160)
        let folders = (0..<36).map { VaultPath("Thesis/\($0) Detailed research area")! }
        let note = try NoteDocument(path: talk, bytes: Data(body.utf8))
        let short = try builder.filing(note: note, offeredFolders: folders, modelID: "mock", budget: budget)
        let reordered = try builder.filing(
            note: note, offeredFolders: Array(folders.reversed()), modelID: "mock", budget: budget)
        #expect(short.request == reordered.request)
        #expect(short.request.requestJSON.count + budget.outputTokens + budget.framingTokens <= budget.contextTokens)
        #expect(!short.request.complete)
        let context = try decodeContext(short.request)
        #expect(!context.complete)
        #expect(context.omittedNoteBytes == body.utf8.count - context.noteBody.utf8.count)
        #expect(context.omittedFolderCount == folders.count - context.offeredFolders.count)
        #expect(context.offeredFolders == Array(folders.sorted().prefix(short.includedFolders.count)))
        #expect(body.hasPrefix(context.noteBody))
        try expectExactUserMessage(in: short.request)
    }

    /// The log has to say that the owner saw a suggestion, also when they made a folder for the note afterwards.
    /// One folder more can make the list too long for the model. The note can still be filed.
    @Test func aSuggestionSeenBeforeTheListGotTooLongStaysOnRecord() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let model = MockModel(reply: #"{"folder": "Thesis/Methods"}"#), service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(talk)), advice = try #require(try await service.suggestion(for: review))
            for number in 0..<120 {
                _ = try VaultWriter(root: root).createFolder(named: "\(number) " + String(repeating: "long name ", count: 6), in: nil)
            }
            let next = try #require(try service.prepare(talk))
            #expect(next.issue == .tooManyFolders)
            _ = try service.choose(.folder(methods), for: next, shownSuggestion: advice)
            #expect(try activity(in: root).records.contains {
                if case .filingChoice(_, .accepted(folder: methods), suggestionWasShown: true, _) = $0.event { true } else { false }
            })
        }
    }

    @Test(arguments: [false, true])
    func aSuggestionSeenBeforeANewFolderStaysOnRecord(edited: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let model = MockModel(reply: #"{"folder": "Thesis/Methods"}"#), service = try FilingService(root: root, model: model)
            let review = try #require(try service.prepare(talk))
            let advice = try #require(try await service.suggestion(for: review))
            let folder = try VaultWriter(root: root).createFolder(named: "Reading group", in: nil)
            #expect(throws: FilingError.self) { try service.choose(.folder(folder), for: review, shownSuggestion: advice) }
            if edited {
                let url = root.appendingPathComponent(talk.value)
                try (Data(contentsOf: url) + Data("\nAnother thought.\n".utf8)).write(to: url)
            }
            let next = try #require(try service.prepare(talk))
            #expect(next.folders.contains(folder))
            let filed = try service.choose(.folder(folder), for: next, shownSuggestion: advice).path
            let id = try document(filed, in: root).metadata.id
            let choices = try activity(in: root).records.map(\.event).filter { if case .filingChoice = $0 { true } else { false } }
            // "Suggested Methods, chose Reading group". A suggestion for other text doesn't count.
            #expect(choices.last == .filingChoice(
                noteID: try #require(id), choice: .choseAnother(folder: folder), suggestionWasShown: !edited,
                suggestion: edited ? nil : .init(destination: .folder(methods), modelID: "explicit-mock")))
        }
    }

    /// A model can put a passage of the note where the folder name belongs. One short line of it is kept as the name.
    @Test func aFinishedBlindCheckKeepsAShortName() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let words = String(repeating: "the quiet marsh ", count: 10)
            let path = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "Water levels", reason: words, capturedWith: nil)
            let service = try FilingService(root: root, model: MockModel(reply: #"{"folder":"\#(words)"}"#))
            let review = try #require(try service.prepare(path))
            let choice = try #require(try service.choose(.leaveInInbox, for: review).blindChoiceID)
            try await service.finishBlindCheck(choice)
            guard case .blindFilingResult(choice, nil, _?, let issue?) = try activity(in: root).records.last?.event else {
                Issue.record("The reason is missing")
                return
            }
            #expect(issue.issue == .unknownFolder(String(words.prefix(60)) + "…"))
        }
    }

    private actor MockModel: LocalModelProvider {
        let modelID = "explicit-mock"
        let budget: ModelContextBudget
        let reply: String
        let duringCall: @Sendable () throws -> Void
        private(set) var requests: [PreparedModelRequest] = []

        init(reply: String, budget: ModelContextBudget = ModelContextBudget(contextTokens: 4096),
             duringCall: @escaping @Sendable () throws -> Void = {}) {
            self.reply = reply
            self.budget = budget
            self.duringCall = duringCall
        }

        func complete(_ request: PreparedModelRequest) async throws -> String {
            requests.append(request)
            try duringCall()
            return reply
        }
    }

    private struct Context: Decodable {
        let noteBody: String
        let pdfVersion: QuoteEvidence.Edition?
        let quoteMatch: QuoteEvidence.Match?
        let offeredFolders: [VaultPath]
        let omittedNoteBytes: Int
        let omittedNoteLinks: Int
        let omittedFolderCount: Int
        let complete: Bool
    }

    private func decodeContext(_ request: PreparedModelRequest) throws -> Context {
        try JSONDecoder().decode(Context.self, from: request.contextJSON)
    }

    private func expectExactUserMessage(in request: PreparedModelRequest) throws {
        let envelope = try #require(JSONSerialization.jsonObject(with: request.requestJSON) as? [String: Any])
        let messages = try #require(envelope["messages"] as? [[String: String]])
        #expect(messages.count == 2)
        let user = try #require(messages.first { $0["role"] == "user" }?["content"])
        #expect(Data(user.utf8) == request.contextJSON)
    }

    private func issue(_ service: FilingService, _ review: FilingReview) async throws -> FilingIssue? {
        guard case .failure(let issue)? = try await service.answer(for: review) else { return nil }
        return issue
    }

    private func document(_ path: VaultPath, in root: URL) throws -> NoteDocument {
        try NoteDocument(path: path, bytes: Data(contentsOf: root.appendingPathComponent(path.value)))
    }

    private func markdown(_ path: VaultPath, in root: URL) throws -> String {
        try document(path, in: root).markdown
    }

    private func activity(in root: URL) throws -> VaultActivityLog {
        try VaultActivityLog(bytes: Data(contentsOf: root.appendingPathComponent(".folioweft/activity.jsonl")))
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

extension FilingService {
    /// For tests that don't ask for the reason.
    func suggestion(for review: FilingReview) async throws -> FilingAdvice? {
        guard case .success(let advice)? = try await answer(for: review) else { return nil }
        return advice
    }
}
