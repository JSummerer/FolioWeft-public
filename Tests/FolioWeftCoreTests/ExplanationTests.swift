import Foundation
import Testing
@testable import FolioWeftCore

struct ExplanationTests {
    private let talk = VaultPath("Inbox/A recognizable observation.md")!
    private let methods = VaultPath("Inbox/The sampling window.md")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let protocolNote = VaultPath("Thesis/Methods/Observation protocol.md")!
    private let checklist = VaultPath("Reading checklist.md")!
    private let question = ExplanationService.compareUseQuestion

    @Test func sharedPDFIsAvailableWithTheModelOff() throws {
        try DisposableVaultFixture.withCopy { root in
            let service = try ExplanationService(root: root, model: nil)
            let pair = try service.selection(first: talk, second: methods)
            #expect(pair.sharedSources.map(\.path) == [source])
            #expect(pair.sharedSources.first?.title == "Field Reading Notes")
            let links = try #require(pair.sharedPDFLinks.first)
            #expect(links.path == source)
            #expect(links.first.pages == [1])
            #expect(links.second.pages == [2])
            #expect(!links.first.hasFileLink && !links.second.hasFileLink)
            #expect(try service.selection(first: talk, second: checklist).sharedSources.isEmpty)
            #expect(throws: ExplanationError.sameNote) { try service.selection(first: talk, second: talk) }
            #expect(throws: ExplanationError.missingNote(source)) {
                try service.selection(first: talk, second: source)
            }
            #expect(throws: ExplanationError.noModel) { try service.prepare(question: question, for: pair) }
        }
    }

    @Test func sharedLinksPreserveBothDirectionsAndSeparateFilesFromPages() throws {
        try DisposableVaultFixture.withCopy { root in
            let manager = FileManager.default
            let copy = VaultPath("Copies/Field Reading Notes.pdf")!
            try manager.createDirectory(at: root.appendingPathComponent("Copies"), withIntermediateDirectories: false)
            try manager.copyItem(at: root.appendingPathComponent(source.value),
                                 to: root.appendingPathComponent(copy.value))
            let a = VaultPath("A.md")!
            let b = VaultPath("B.md")!
            let c = VaultPath("C.md")!
            let original = source.relativeLink(from: a)
            let other = copy.relativeLink(from: a)
            let first = """
            [Unpaged](\(original)) [Later](\(original)#page=2) [Again](\(original)#page=2)
            [Opening](\(original)#page=1) [Copy](\(other)) [Other note](C.md)
            """
            let second = "[Opening](\(original)#page=1) [Copy](\(other)) [Other note](C.md)"
            for (file, body) in [(a, first), (b, second), (c, "[Copy](\(other)#page=2)")] {
                try Data(body.utf8).write(to: root.appendingPathComponent(file.value))
            }
            let service = try ExplanationService(root: root, model: nil)
            let pair = try service.selection(first: a, second: b)
            #expect(pair.sharedSources.map(\.path) == [source])
            let links = pair.sharedPDFLinks
            try #require(links.map(\.path) == [copy, source])
            #expect(links[0].first.pages.isEmpty && links[0].first.hasFileLink)
            #expect(links[0].second.pages.isEmpty && links[0].second.hasFileLink)
            #expect(links[1].first.pages == [1, 2] && links[1].first.hasFileLink)
            #expect(links[1].second.pages == [1] && !links[1].second.hasFileLink)
            let reversed = try service.selection(first: b, second: a).sharedPDFLinks
            #expect(reversed.map(\.first) == links.map(\.second))
            #expect(reversed.map(\.second) == links.map(\.first))
            let mixed = try service.selection(first: a, second: c)
            #expect(mixed.sharedSources.isEmpty)
            #expect(mixed.sharedPDFLinks.map(\.path) == [copy])
            #expect(mixed.sharedPDFLinks.first?.second.pages == [2])
        }
    }

    @Test(arguments: 0...2)
    func mockQuestionDoesNotGiveAwayTheNumberOfCommonPDFs(common: Int) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let first = VaultPath("First.md")!
            let second = VaultPath("Second.md")!
            let duplicate = VaultPath("Sources/Extra.pdf")!
            // Indexed paths count citation targets, even for identical bytes.
            try FileManager.default.copyItem(at: root.appendingPathComponent(source.value),
                                             to: root.appendingPathComponent(duplicate.value))
            let targets = Array([source, duplicate].prefix(common))
            for (note, page) in [(first, 1), (second, 2)] {
                let links = targets.map { "[Source](\($0.relativeLink(from: note, fragment: "page=\(page)")))" }
                let text = (["Check the observations."] + links).joined(separator: "\n")
                try Data(text.utf8).write(to: root.appendingPathComponent(note.value))
            }
            let model = MockExplanationModel()
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let service = try ExplanationService(index: index, model: model)
            let pair = try service.selection(first: first, second: second)
            #expect(Set(pair.sharedSources.map(\.path)) == Set(targets))
            #expect(await model.requests.isEmpty)
            for mode in [ExplanationRelationships.included, .excluded] {
                let request = try service.prepare(question: question, for: pair, relationships: mode)
                _ = try await service.explain(request)
                let sent = try #require(await request.lastAttemptedRequest)
                try checkExactUserMessage(sent)
                let context = try decode(sent)
                #expect(context.question == "What connects these notes, if anything? Compare how they use any shared evidence.")
                #expect(context.notes.map(\.path) == [first, second])
                if mode == .included {
                    let relations = try #require(context.relationships)
                    let links = relations.links
                    #expect(links.count == 2 * common)
                    #expect(Set(links.map(\.to)) == Set(targets))
                    #expect(relations.distinctPDFBytes == (common == 0 ? nil : 1))
                    #expect(relations.endpoints.compactMap(\.pdfBytesID) == Array(repeating: 1, count: common))
                    let digest = SourceObservation.digest(of: try Data(contentsOf: root.appending(path: source.value)))
                    #expect(!String(decoding: sent.contextJSON, as: UTF8.self).contains(digest))
                } else {
                    #expect(context.relationships == nil)
                }
            }
            if common == 2 {
                let waiting = try service.prepare(question: question, for: pair)
                try Data("Replaced PDF".utf8).write(to: root.appending(path: duplicate.value), options: .atomic)
                await #expect(throws: ExplanationError.unavailableForSelection) { try await service.explain(waiting) }
                #expect(await model.requests.count == 2)
            }
        }
    }

    @Test func comparisonSendsTheNeighborEdgeWithoutReadingItsHeadingIntoThePrompt() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let held = try writer.capture(source: source, page: 1, quote: "Pending evidence",
                                          reason: "Pending blind check", capturedWith: nil)
            let heading = "# [Unselected heading sentinel](\(held.relativeLink(from: held)))"
            let neighbor = try writer.captureText(heading, capturedWith: held)
            let url = root.appendingPathComponent(talk.value)
            let old = try Data(contentsOf: url)
            let link = "\n[Neighbor](\(neighbor.relativeLink(from: talk)))\n"
            try writer.saveMarkdown(at: talk, text: String(decoding: old, as: UTF8.self) + link, expected: old)
            let model = MockExplanationModel()
            let service = try ExplanationService(root: root, model: model)
            let pair = try service.selection(first: talk, second: methods)
            let comparison = try service.prepare(question: question, for: pair)
            _ = try await service.explain(comparison)
            let request = try #require(await comparison.lastAttemptedRequest)
            try checkExactUserMessage(request)
            let relations = try #require(try decode(request).relationships)
            #expect(relations.links.contains { $0.from == talk && $0.to == neighbor })
            #expect(relations.endpoints.contains { $0.path == neighbor })
            let payload = String(decoding: request.contextJSON, as: UTF8.self)
            #expect(!payload.contains("Unselected heading sentinel"))
            #expect(!payload.contains(held.relativeLink(from: held)))
        }
    }

    @Test func aNewPDFAliasInvalidatesTheOldResolutionButAnUnrelatedHoldDoesNot() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let first = VaultPath("First.md")!, second = VaultPath("Second.md")!
            let bytes = try Data(contentsOf: root.appending(path: source.value))
            try bytes.write(to: root.appending(path: "Sources/Paper.pdf"))
            for path in [first, second] {
                try Data("Use [[Paper.pdf#page=1]]".utf8).write(to: root.appending(path: path.value))
            }
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let model = MockExplanationModel()
            let service = try ExplanationService(index: index, model: model, contextTokenLimit: 4096)
            let pair = try service.selection(first: first, second: second)
            try #require(pair.sharedPDFLinks.first?.path.value == "Sources/Paper.pdf")
            let attempt = try service.prepare(question: question, for: pair)
            let waiting = try service.prepare(question: question, for: pair)
            _ = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "Held", reason: "Private", capturedWith: nil)
            try index.refresh()
            _ = try await service.explain(attempt)
            let sent = try #require(await attempt.lastAttemptedRequest)
            // Preparing a new selection must also produce byte-for-byte
            // identical context. A request prepared before the hold alone
            // would exercise only the reuse check.
            let fresh = try service.selection(first: first, second: second)
            let rebuilt = try service.prepare(question: question, for: fresh)
            _ = try await service.explain(rebuilt)
            let repeated = try #require(await rebuilt.lastAttemptedRequest)
            #expect(repeated.requestJSON == sent.requestJSON)
            // A note whose only link is a wikilink. Its destination belongs to the relationships.
            #expect(try decode(sent).notes.map(\.body) == ["Use", "Use"])

            try bytes.write(to: root.appending(path: "Thesis/Paper.pdf"))
            try index.refresh()
            try #require(try index.issues(in: first).contains { $0.reason == .ambiguous })
            #expect(throws: ExplanationError.unavailableForSelection) {
                try service.prepare(question: question, for: pair)
            }
            await #expect(throws: ExplanationError.unavailableForSelection) { try await service.explain(waiting) }
            #expect(await attempt.lastAttemptedRequest == nil)
            #expect(await rebuilt.lastAttemptedRequest == nil)
            #expect(await model.requests == [sent, repeated])
        }
    }

    @Test func aPageOnlyCaptureAndAnOrdinaryCopyShareTheSamePDFBytes() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let saved = try VaultWriter(root: root).capture(source: source, page: 2, quote: "",
                                                            reason: "Revisit the page", capturedWith: nil)
            let bytes = try Data(contentsOf: root.appending(path: source.value))
            try bytes.write(to: root.appending(path: "Sources/Copy.pdf"))
            let other = VaultPath("Other.md")!
            try Data("[Copy](Sources/Copy.pdf#page=1)".utf8).write(to: root.appending(path: other.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let service = try ExplanationService(index: index, model: MockExplanationModel())
            let pair = try service.selection(first: saved, second: other)
            let shared = try #require(pair.sharedPDFLinks.first)
            #expect(pair.sharedPDFLinks.count == 1)
            #expect(shared.first.paths == [source] && shared.first.pages == [2])
            #expect(shared.second.paths.map(\.value) == ["Sources/Copy.pdf"] && shared.second.pages == [1])
            let request = try service.prepare(question: question, for: pair)
            _ = try await service.explain(request)
            let sent = try #require(await request.lastAttemptedRequest)
            let relations = try #require(try decode(sent).relationships)
            #expect(relations.quoteAnchors.isEmpty)
            #expect(relations.distinctPDFBytes == 1 && (relations.unknownPDFPaths ?? 0) == 0)
            #expect(relations.endpoints.compactMap(\.pdfBytesID) == [1, 1])
            #expect(!String(decoding: sent.contextJSON, as: UTF8.self).contains(SourceObservation.digest(of: bytes)))
        }
    }

    @Test func mockReceivesTwoNotesKnownDirectionAndAnchorsWithoutNeighborBodies() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let talkURL = root.appendingPathComponent(talk.value)
            let note = try String(contentsOf: talkURL, encoding: .utf8)
            let target = checklist.relativeLink(from: talk, fragment: "verify")
            let added = note + "\n[Check details](\(target)). [Check details](\(target)).\n"
            try Data(added.utf8).write(to: talkURL)
            let model = MockExplanationModel()
            let service = try ExplanationService(root: root, model: model)
            let pair = try service.selection(first: talk, second: methods)
            let included = try service.prepare(question: question, for: pair)
            let excluded = try service.prepare(question: question, for: pair, relationships: .excluded)
            #expect(await included.lastAttemptedRequest == nil)
            #expect(await model.requests.isEmpty)
            #expect(try await service.explain(included) == MockExplanationModel.answer)
            #expect(try await service.explain(excluded) == MockExplanationModel.answer)

            let calls = await model.requests
            #expect(calls.count == 2)
            let first = try #require(calls.first)
            let second = try #require(calls.last)
            #expect(await included.lastAttemptedRequest == first)
            #expect(await excluded.lastAttemptedRequest == second)
            try checkExactUserMessage(first)
            try checkExactUserMessage(second)

            let withLinks = try decode(first)
            let withoutLinks = try decode(second)
            #expect(withLinks.notes.map(\.path) == [talk, methods])
            #expect(withLinks.notes == withoutLinks.notes)
            #expect(withLinks.question == question)
            #expect(withLinks.question == withoutLinks.question)
            #expect(first.modelID == second.modelID)
            #expect(withoutLinks.relationships == nil)
            #expect(included.omissions.isEmpty)
            #expect(excluded.omissions.isEmpty)
            let relations = try #require(withLinks.relationships)
            #expect(relations.links.count == 5)
            #expect(relations.endpoints.count == 4)
            #expect(Set(relations.endpoints.map(\.path)) == Set([source, outline, protocolNote, checklist]))
            #expect(relations.links.contains { $0.from == outline && $0.to == talk && $0.kind == "ordinary" })
            #expect(relations.links.contains { $0.from == protocolNote && $0.to == methods && $0.kind == "ordinary" })
            #expect(relations.links.contains {
                $0.from == talk && $0.to == checklist && $0.kind == "ordinary" && $0.fragment == "verify"
            })
            #expect(relations.links.contains {
                $0.from == talk && $0.to == source && $0.kind == "citation" && $0.origin == "markdown" && $0.page == 1
            })
            #expect(relations.quoteAnchors.map(\.page) == [1, 2])
            #expect(relations.quoteAnchors.allSatisfy { $0.source == source })
            #expect(withLinks.notes.first?.quote?.contains("already recognizes") == true)
            #expect(withLinks.notes.first?.body.contains("For my talk") == true)
            #expect(withLinks.notes.first?.body.contains("Check details") == true)
            let withJSON = String(decoding: first.contextJSON, as: UTF8.self)
            let withoutJSON = String(decoding: second.contextJSON, as: UTF8.self)
            #expect(!withJSON.contains("Keep the page number with anything"))
            #expect(!withJSON.contains("captured_with"))
            #expect(!withoutJSON.contains("Field Reading Notes"))
            #expect(!withoutJSON.contains(checklist.value))
            #expect(!withoutJSON.contains("#verify"))
        }
    }

    @Test func mockTightBudgetKeepsCitationEndpointsAndMatchesTheNoteTextInBothArms() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let extra = String(repeating: "A longer authored paragraph uses accented letters, quotes, and 🎯.\n", count: 100)
            for path in [talk, methods] {
                let url = root.appendingPathComponent(path.value)
                let prior = try String(contentsOf: url, encoding: .utf8)
                try Data((prior + "\n" + extra).utf8).write(to: url)
            }
            let model = MockExplanationModel(budget: LMStudioModel().explanationBudget)
            let tokenLimit = 3096
            let service = try ExplanationService(root: root, model: model, contextTokenLimit: tokenLimit)
            let pair = try service.selection(first: talk, second: methods)
            let included = try service.prepare(question: question, for: pair)
            let excluded = try service.prepare(question: question, for: pair, relationships: .excluded)
            _ = try await service.explain(included)
            _ = try await service.explain(excluded)
            let one = try #require(await included.lastAttemptedRequest)
            let two = try #require(await excluded.lastAttemptedRequest)
            let first = try decode(one)
            let second = try decode(two)
            #expect(!one.complete)
            #expect(!two.complete)
            #expect(!included.omissions.isEmpty)
            #expect(first.notes == second.notes)
            #expect(first.notes.allSatisfy { $0.omittedBodyBytes > 0 })
            #expect(first.notes.allSatisfy { $0.quote?.isEmpty == false })
            #expect(first.relationships?.quoteAnchors.map(\.page) == [1, 2])
            #expect(first.relationships?.endpoints.contains { $0.path == source } == true)
            let referenced = Set(first.relationships?.links.flatMap { [$0.from, $0.to] } ?? [])
            let retainedNodes = Set(first.notes.map(\.path) + (first.relationships?.endpoints.map(\.path) ?? []))
            #expect(referenced.isSubset(of: retainedNodes))
            #expect(one.requestJSON.count + model.budget.outputTokens + model.budget.framingTokens <= tokenLimit)

            let reversed = try service.selection(first: methods, second: talk)
            let repeated = try service.prepare(question: question, for: reversed)
            _ = try await service.explain(repeated)
            #expect(await repeated.lastAttemptedRequest == one)
        }
    }

    @Test func aCrowdedNeighborhoodCannotDisplaceTheTwoPurposesAndTheirEvidence() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            for i in 1...40 {
                try Data("[[A recognizable observation]]".utf8).write(to: root.appendingPathComponent("Ref \(i).md"))
            }
            let model = MockExplanationModel(budget: LMStudioModel().explanationBudget)
            let service = try ExplanationService(root: root, model: model)
            let pair = try service.selection(first: talk, second: methods)
            let request = try service.prepare(question: question, for: pair)
            _ = try await service.explain(request)
            let payload = try #require(await request.lastAttemptedRequest)
            let context = try decode(payload)
            #expect(payload.requestJSON.count <= model.explanationBudget.inputBytes)
            #expect(request.omissions.contains { if case .ordinaryLinks = $0 { true } else { false } })
            #expect(context.relationships?.quoteAnchors.map(\.page) == [1, 2])
            #expect(context.notes.allSatisfy { $0.omittedBodyBytes == 0 && $0.omittedQuoteBytes == 0 })
            #expect(context.notes.first?.body.contains("For my talk") == true)
            #expect(context.notes.last?.body.contains("methods chapter") == true)
        }
    }

    @Test(arguments: [false, true])
    func mockQuoteUsesItsStandaloneCitationAndKeepsInlinePDFLinkLabels(conflictingCitations: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let methodsURL = root.appendingPathComponent(methods.value)
            let pageOne = source.relativeLink(from: methods, fragment: "page=1")
            let original = try String(contentsOf: methodsURL, encoding: .utf8)
            let reason = "Contrast this with [the slide example](\(pageOne)) before explaining the sampling window."
            var edited = original.replacingOccurrences(
                of: "Might fit my methods chapter where I explain the observation window.", with: reason)
            if conflictingCitations { edited += "\n[Field Reading Notes, p. 1](\(pageOne))\n" }
            try Data(edited.utf8).write(to: methodsURL)

            let service = try ExplanationService(root: root, model: MockExplanationModel())
            let pair = try service.selection(first: talk, second: methods)
            #expect(pair.second.page == (conflictingCitations ? nil : 2))
            #expect(pair.second.source == (conflictingCitations ? nil : source))
            let included = try service.prepare(question: question, for: pair)
            let excluded = try service.prepare(question: question, for: pair, relationships: .excluded)
            _ = try await service.explain(included)
            _ = try await service.explain(excluded)
            let withLinks = try decode(#require(await included.lastAttemptedRequest))
            let withoutLinks = try decode(#require(await excluded.lastAttemptedRequest))
            let relations = try #require(withLinks.relationships)
            let body = try #require(withLinks.notes.first(where: { $0.path == methods }))
            #expect(withLinks.notes == withoutLinks.notes)
            #expect(body.body == "Contrast this with the slide example before explaining the sampling window.")
            #expect(body.omittedBodyBytes == 0)
            #expect(body.quote?.contains("record the sampling window") == true)
            #expect(relations.quoteAnchors.first(where: { $0.note == methods })?.page == (conflictingCitations ? nil : 2))
            let citedPages = relations.links.filter { $0.from == methods && $0.to == source }.compactMap(\.page)
            #expect(Set(citedPages) == [1, 2])
        }
    }

    @Test func mockExplanationWaitsForBlindChoiceAndKeepsFilingDataPrivate() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let path = try writer.capture(source: source, page: 1, quote: "A recognizable observation.",
                                          reason: "I might use this example.", capturedWith: outline)
            let log = root.appendingPathComponent(".folioweft/activity.jsonl")
            let beforeChoice = try Data(contentsOf: log)
            #expect(String(decoding: beforeChoice, as: UTF8.self).contains("blindFilingMarked"))

            let model = MockExplanationModel()
            let service = try ExplanationService(root: root, model: model)
            let pair = try service.selection(first: path, second: methods)
            let reverse = try service.selection(first: methods, second: path)
            let modes: [ExplanationRelationships] = [.included, .excluded]
            for selection in [pair, reverse] {
                #expect(selection.sharedSources.map(\.path) == [source])
                for mode in modes {
                    await #expect(throws: ExplanationError.unavailableForSelection) {
                        let invocation = try service.prepare(question: question, for: selection, relationships: mode)
                        _ = try await service.explain(invocation)
                    }
                }
            }
            #expect(await model.requests.isEmpty)

            let filing = try FilingService(root: root, model: nil)
            let review = try #require(try filing.prepare(path))
            _ = try filing.choose(.leaveInInbox, for: review)
            for mode in modes {
                let invocation = try service.prepare(question: question, for: pair, relationships: mode)
                _ = try await service.explain(invocation)
                let sent = try #require(await invocation.lastAttemptedRequest)
                let text = String(decoding: sent.contextJSON, as: UTF8.self)
                #expect(text.contains("I might use this example."))
                #expect(!text.contains("blindFiling"))
                #expect(!text.contains("candidateFolders"))
                #expect(!text.contains("suggestionWasShown"))
                #expect(!text.contains(outline.value))
            }
            #expect(await model.requests.count == 2)

            // Restore the unanswered log to check a prepared request cannot bypass the latest status.
            let prepared = try service.prepare(question: question, for: pair)
            try beforeChoice.write(to: log)
            await #expect(throws: ExplanationError.unavailableForSelection) { try await service.explain(prepared) }
            #expect(await prepared.lastAttemptedRequest == nil)
            #expect(await model.requests.count == 2)
        }
    }

    @Test(arguments: [true, false])
    func mockIncidentBlindEndpointInvalidatesPreparedRequestsAndReceipts(outgoing: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let other = try writer.capture(source: source, page: 1, quote: "Unanswered quote sentinel.",
                                           reason: "Incident endpoint.", capturedWith: nil)
            let from = outgoing ? talk : other
            let to = outgoing ? other : talk
            let url = root.appendingPathComponent(from.value)
            let existing = try String(contentsOf: url, encoding: .utf8)
            let target = to.relativeLink(from: from)
            try Data((existing + "\n[Incident link sentinel](\(target)).\n").utf8).write(to: url)

            let model = MockExplanationModel()
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let service = try ExplanationService(index: index, model: model)
            let pair = try service.selection(first: talk, second: methods)
            let attempted = try service.prepare(question: question, for: pair)
            _ = try await service.explain(attempted)
            let initial = try #require(await attempted.lastAttemptedRequest)
            #expect(String(decoding: initial.contextJSON, as: UTF8.self).contains(other.value))
            let waiting = try service.prepare(question: question, for: pair)

            let doc = try NoteDocument(path: other, bytes: Data(contentsOf: root.appendingPathComponent(other.value)))
            let id = try #require(doc.metadata.id)
            let logURL = root.appendingPathComponent(".folioweft/activity.jsonl")
            let log = try VaultActivityLog(bytes: Data(contentsOf: logURL))
            let mark = VaultActivity(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id))
            try log.appending(mark).write(to: logURL)
            expectBothArmsBlocked(service, pair)
            await #expect(throws: ExplanationError.unavailableForSelection) { try await service.explain(waiting) }
            #expect(await attempted.lastAttemptedRequest == nil)
            #expect(await waiting.lastAttemptedRequest == nil)
            #expect(await model.requests == [initial])

            let filing = try FilingService(index: index, model: nil)
            let review = try #require(try filing.prepare(other))
            _ = try filing.choose(.leaveInInbox, for: review)
            _ = try await service.explain(waiting)
            #expect(await waiting.lastAttemptedRequest == initial)
            #expect(await model.requests == [initial, initial])
        }
    }

    @Test(arguments: ["markdown", "wiki", "relativeWiki", "ambiguousWiki"])
    func aProtectedLinkLabelCannotReappearWhenTheIndexLosesItsEdge(syntax: String) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let other = try writer.capture(source: source, page: 1, quote: "Unanswered quote.",
                                           reason: "Incident endpoint.", capturedWith: nil)
            let label = "Unanswered label"
            let stem = String(other.name.dropLast(3))
            let link: String
            switch syntax {
            case "markdown": link = "[\(label)](\(other.relativeLink(from: talk)))"
            case "relativeWiki": link = "[[./\(stem)|\(label)]]"
            default: link = "[[\(stem)|\(label)]]"
            }
            let url = root.appendingPathComponent(talk.value)
            let existing = try String(contentsOf: url, encoding: .utf8)
            try Data((existing + "\n\(link)\n").utf8).write(to: url)
            if syntax == "ambiguousWiki" {
                try Data("Another note".utf8).write(to: root.appendingPathComponent("Thesis/" + other.name))
            } else {
                try Data([0xff]).write(to: root.appendingPathComponent(other.value))
            }
            let model = MockExplanationModel()
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let expected: IndexIssue.Reason = syntax == "ambiguousWiki" ? .ambiguous : .unreadableTarget
            try #require(try index.issues(in: talk).contains { $0.reason == expected })
            let service = try ExplanationService(index: index, model: model)
            let pair = try service.selection(first: talk, second: methods)
            expectBothArmsBlocked(service, pair)
            #expect(await model.requests.isEmpty)
            try Data((existing + "\n[[Unrelated missing note|An unrelated label]]\n").utf8).write(to: url)
            try index.refresh()
            let safe = try service.selection(first: talk, second: methods)
            _ = try service.prepare(question: question, for: safe)
        }
    }

    /// FolioWeft can't follow every link it can read. The label still tells what the note is about.
    @Test(arguments: ["[private answer](/Inbox/%.md)", "[private answer](/Inbox/%.md#part)", "[private answer](/Inbox/%.md \"title\")",
                      "[private answer](../Inbox/%.md?raw=1)", "[private answer](https://example.org/[x](../Inbox/%.md))",
                      "[private [answer]](../Inbox/%.md)", "[private answer](https://example.org/A(1) \"see [[Inbox/%.md]]\")",
                      "[private answer](https://example.org/A(1) \"see [x](../Inbox/%.md)\")",
                      "[<a href=\"/Inbox/%.md\">private answer</a>](/Sources/A(1).pdf)",
                      "[<a href=\"/Inbox/%.md\">private answer</a>](../Sources/A.pdf)",
                      "[the [private [answer]]](</Inbox/%.md> \"title\")", "[private answer](../Inbox/$.md)", "[private answer](../Inbox/%.md)"])
    func labelsOfLinksToHeldNotesStayProtected(form: String) throws {
        // A wiki link can't hold brackets.
        for name in ["Held", "Held(1)"] + (form.contains("[[") ? [] : ["Held[1]"]) {
            let held = VaultPath("Inbox/\(name).md")!, id = UUID()
            let markdown = try PassageNote(id: id, capturedAt: .now, capturedWith: nil, reason: "Private", quote: "",
                                           source: source, page: 1).render(at: held)
            var log = try VaultActivityLog()
            for event in [VaultActivity.Event.capture(noteID: id, path: held, originalMarkdown: String(decoding: markdown, as: UTF8.self)),
                          .blindFilingMarked(noteID: id)] {
                log = try VaultActivityLog(bytes: log.appending(VaultActivity(id: UUID(), occurredAt: .now, event: event)))
            }
            let access = EvidenceAccess(log: log)
            let escaped = name.replacingOccurrences(of: "(", with: "\\(").replacingOccurrences(of: ")", with: "\\)")
            let text = form.replacingOccurrences(of: "%", with: name).replacingOccurrences(of: "$", with: escaped)
            #expect(!access.allowsLinkLabels(in: Data(text.utf8), at: VaultPath("Notes/One.md")!), "\(text)")
            let other = text.replacingOccurrences(of: "Held", with: "Another")
            #expect(access.allowsLinkLabels(in: Data(other.utf8), at: VaultPath("Notes/One.md")!), "\(other)")
        }
    }

    @Test func mockRenamedHeldCopyAlsoProtectsAmbiguousLinkLabels() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let held = try writer.capture(source: source, page: 1, quote: "Unanswered", reason: "", capturedWith: nil)
            let copy = try writer.copyNote(markdown: "Protected draft", from: held)
            try FileManager.default.moveItem(at: root.appendingPathComponent(copy.value),
                                             to: root.appendingPathComponent("Thesis/Weather log.md"))
            try Data("Another".utf8).write(to: root.appendingPathComponent("Projects/Weather log.md"))
            let referring = VaultPath("Reference.md")!
            try Data("[[Weather log|Private label]]".utf8).write(to: root.appendingPathComponent(referring.value))
            let model = MockExplanationModel()
            let index = try VaultIndex(root: root)
            try index.rebuild()
            try #require(try index.issues(in: referring).contains { $0.reason == .ambiguous })
            let service = try ExplanationService(index: index, model: model)
            let pair = try service.selection(first: referring, second: checklist)
            expectBothArmsBlocked(service, pair)
            #expect(await model.requests.isEmpty)
        }
    }

    @Test func anEmbeddedAliasToAHeldNoteBlocksBothExplanationArms() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let held = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "Pending", reason: "", capturedWith: nil)
            try FileManager.default.moveItem(at: root.appending(path: held.value),
                                             to: root.appending(path: "Thesis/Unreviewed.md"))
            try Data("See ![[Unreviewed|Secret field]]".utf8).write(to: root.appending(path: checklist.value))
            let model = MockExplanationModel()
            let service = try ExplanationService(root: root, model: model)
            let pair = try service.selection(first: checklist, second: methods)
            expectBothArmsBlocked(service, pair)
            #expect(await model.requests.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func mockEditedBlindIdentityDoesNotBecomeEligible(removeFrontMatter: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let path = try writer.capture(source: source, page: 1, quote: "Protected quote sentinel.",
                                          reason: "Sensitive selection.", capturedWith: nil)
            let url = root.appendingPathComponent(path.value)
            let doc = try NoteDocument(path: path, bytes: Data(contentsOf: url))
            let id = try #require(doc.metadata.id)
            let edited = removeFrontMatter ? String(doc.body) :
                doc.markdown.replacingOccurrences(of: id.uuidString.lowercased(), with: UUID().uuidString)
            try Data(edited.utf8).write(to: url)
            let model = MockExplanationModel()
            let service = try ExplanationService(root: root, model: model)
            let pair = try service.selection(first: path, second: checklist)
            #expect(pair.first.body.contains("Protected quote sentinel."))
            #expect(throws: ExplanationError.unavailableForSelection) {
                try service.prepare(question: question, for: pair)
            }
            #expect(await model.requests.isEmpty)
            #expect(try Data(contentsOf: url) == Data(edited.utf8))
        }
    }

    @Test func mockProtectedDraftCopiesFollowMovesAndWaitForTheOriginalChoice() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let original = try writer.capture(source: source, page: 1, quote: "Protected draft sentinel.",
                                              reason: "My pending choice.", capturedWith: nil)
            let bytes = try Data(contentsOf: root.appendingPathComponent(original.value))
            let document = try NoteDocument(path: original, bytes: bytes)
            let copy = try writer.copyNote(markdown: String(document.body), from: original)
            let moved = try VaultMoves(root: root).move(copy, to: VaultPath("Projects/Talk")!)
            let movedText = try String(contentsOf: root.appendingPathComponent(moved.value), encoding: .utf8)
            let secondCopy = try writer.copyNote(markdown: movedText, from: moved)
            let model = MockExplanationModel()
            let service = try ExplanationService(root: root, model: model)

            for path in [moved, secondCopy] {
                let selection = try service.selection(first: path, second: checklist)
                #expect(selection.first.body.contains("Protected draft sentinel."))
                #expect(throws: ExplanationError.unavailableForSelection) {
                    try service.prepare(question: question, for: selection)
                }
            }
            #expect(await model.requests.isEmpty)
            let filing = try FilingService(root: root, model: nil)
            let review = try #require(try filing.prepare(original))
            _ = try filing.choose(.leaveInInbox, for: review)
            for path in [moved, secondCopy] {
                let selection = try service.selection(first: path, second: checklist)
                let request = try service.prepare(question: question, for: selection)
                _ = try await service.explain(request)
                let inspected = try #require(await request.lastAttemptedRequest)
                #expect(String(decoding: inspected.contextJSON, as: UTF8.self).contains("Protected draft sentinel."))
                #expect(!String(decoding: inspected.contextJSON, as: UTF8.self).contains("protectedDraftCopy"))
            }
            #expect(await model.requests.count == 2)
        }
    }

    @Test func mockMissingCaptureLogHoldsPassagesAndLeavesOrdinaryNotesEligible() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            try FileManager.default.removeItem(at: root.appendingPathComponent(".folioweft/activity.jsonl"))
            let model = MockExplanationModel()
            let service = try ExplanationService(root: root, model: model)
            let passage = try service.selection(first: talk, second: methods)
            #expect(passage.sharedSources.map(\.path) == [source])
            #expect(throws: ExplanationError.unavailableForSelection) {
                try service.prepare(question: question, for: passage)
            }
            #expect(await model.requests.isEmpty)

            let writer = try VaultWriter(root: root)
            let talkDraft = try String(contentsOf: root.appendingPathComponent(talk.value), encoding: .utf8)
            let copy = try writer.copyNote(markdown: talkDraft, from: talk)
            let copiedPassage = try service.selection(first: copy, second: checklist)
            #expect(throws: ExplanationError.unavailableForSelection) {
                try service.prepare(question: question, for: copiedPassage)
            }

            let imported = VaultPath("Imported note.md")!
            try Data("Imported ordinary prose.".utf8).write(to: root.appendingPathComponent(imported.value))
            let local = try service.selection(first: imported, second: checklist)
            let request = try service.prepare(question: question, for: local)
            _ = try await service.explain(request)
            #expect(await model.requests.count == 1)
        }
    }

    @Test func injectedExplanationRejectsAnUnindexedFrontMatterEditBeforeItBuildsARequest() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let model = MockExplanationModel()
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let service = try ExplanationService(index: index, model: model)
            let url = root.appendingPathComponent(talk.value)
            let original = try String(contentsOf: url, encoding: .utf8)
            let edited = original.replacingOccurrences(of: "captured_with:", with: "review_hint:")
            try Data(edited.utf8).write(to: url)
            let stale = try service.selection(first: talk, second: methods)
            #expect(throws: ExplanationError.unavailableForSelection) {
                try service.prepare(question: question, for: stale)
            }
            #expect(await model.requests.isEmpty)
            try index.rebuild()
            let fresh = try service.selection(first: talk, second: methods)
            let request = try service.prepare(question: question, for: fresh)
            _ = try await service.explain(request)
            #expect(await model.requests.count == 1)
        }
    }

    @Test(arguments: [true, false])
    func mockFailedOrInvalidResponseStillKeepsTheExactAttemptedPayload(failed: Bool) async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let model = MockExplanationModel(reply: "  \n", fail: failed)
            let service = try ExplanationService(root: root, model: model)
            let pair = try service.selection(first: talk, second: methods)
            let request = try service.prepare(question: question, for: pair)
            await #expect(throws: failed ? LocalModelError.unavailable : LocalModelError.invalidResponse) {
                try await service.explain(request)
            }
            let sent = try #require(await request.lastAttemptedRequest)
            #expect(await model.requests == [sent])
            try checkExactUserMessage(sent)
        }
    }

    @Test func changedIncomingReasoningCannotBeSentAsCurrentEvidence() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let url = root.appendingPathComponent(checklist.value)
            let original = "---\nreasoning:\n  - supports: \"\(talk.value)\"\n---\n# Earlier argument\n"
            try Data(original.utf8).write(to: url)
            let model = MockExplanationModel()
            let service = try ExplanationService(root: root, model: model)
            let pair = try service.selection(first: talk, second: methods)
            let request = try service.prepare(question: question, for: pair)
            _ = try await service.explain(request)
            let sent = try #require(await request.lastAttemptedRequest)
            let links = try #require(try decode(sent).relationships?.links)
            #expect(links.contains { $0.from == checklist && $0.to == talk && $0.kind == "supports"
                && $0.origin == "frontMatter" })
            let imported = try #require(links.first { $0.from == checklist }?.judgment)
            #expect(imported.author == "unknown" && !imported.ownerConfirmed && imported.standing == .unknown)
            try Data(original.replacingOccurrences(of: "supports", with: "contradicts").utf8).write(to: url)
            let stale = await request.lastAttemptedRequest
            #expect(stale == nil)
            #expect(await request.attempted)
            await #expect(throws: ExplanationError.unavailableForSelection) { try await service.explain(request) }
            #expect(await model.requests.count == 1)
        }
    }

    @Test func metadataOnlyReviewsBindTheActualRequestAndItsInspection() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let imported = "---\nreasoning:\n  - supports: '\(protocolNote.value)'\n---\nEvidence"
            let text = "🍃 Scope\n\nPrivate claim outside the two notes."
            let range = (text as NSString).range(of: "Private claim")
            try Data(imported.utf8).write(to: root.appending(path: checklist.value))
            try Data(text.utf8).write(to: root.appending(path: protocolNote.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let target = try #require(index.graph().node(at: protocolNote))
            let model = MockExplanationModel()
            let service = try ExplanationService(index: index, model: model)
            let pair = try service.selection(first: checklist, second: talk)
            let prior = try service.prepare(question: question, for: pair)
            let undo = try OwnerJudgments.apply(root: root, from: pair.first, to: target,
                                                kind: .supports, claimRange: range)
            await #expect(throws: ExplanationError.unavailableForSelection) { try await service.explain(prior) }
            #expect(await model.requests.isEmpty)
            let request = try service.prepare(question: question, for: pair)
            _ = try await service.explain(request)
            let sent = try #require(await request.lastAttemptedRequest)
            try checkExactUserMessage(sent)
            let links = try #require(try decode(sent).relationships?.links)
            let review = try #require(links.first { $0.from == checklist && $0.to == protocolNote }?.judgment)
            #expect(review.author == "unknown" && review.ownerConfirmed && review.standing == .confirmed)
            #expect(review.targetScope == "passage" && review.targetMarkdownUTF16 == range)
            #expect(!String(decoding: sent.contextJSON, as: UTF8.self).contains("Private claim"))
            #expect(links.allSatisfy { $0.origin == "frontMatter" || $0.judgment == nil })
            let excluded = try service.prepare(question: question, for: pair, relationships: .excluded)
            _ = try await service.explain(excluded)
            let without = try #require(await excluded.lastAttemptedRequest)
            #expect(try decode(without).relationships == nil)

            let revoking = MockExplanationModel(onSend: { try undo.apply(root: root) })
            let other = try ExplanationService(index: index, model: revoking)
            let fresh = try other.selection(first: checklist, second: talk)
            let waiting = try other.prepare(question: question, for: fresh)
            await #expect(throws: ExplanationError.unavailableForSelection) { try await other.explain(waiting) }
            #expect(await revoking.requests == [sent])
            #expect(await waiting.lastAttemptedRequest == nil)
            #expect(await request.lastAttemptedRequest == nil)
        }
    }

    actor MockExplanationModel: LocalModelProvider {
        static let answer = "Mock answer from the two notes."
        let modelID = "explicit-mock"
        let budget: ModelContextBudget
        let reply: String
        let fail: Bool
        let onSend: (@Sendable () throws -> Void)?
        private(set) var requests: [PreparedModelRequest] = []

        init(reply: String = MockExplanationModel.answer, fail: Bool = false,
             budget: ModelContextBudget = ModelContextBudget(contextTokens: 4096),
             onSend: (@Sendable () throws -> Void)? = nil) {
            self.reply = reply
            self.fail = fail
            self.budget = budget
            self.onSend = onSend
        }

        func complete(_ request: PreparedModelRequest) async throws -> String {
            requests.append(request)
            try onSend?()
            if fail { throw LocalModelError.unavailable }
            return reply
        }
    }

    private struct ExplanationContext: Decodable {
        struct Note: Decodable, Equatable {
            let path: VaultPath
            let body: String
            let quote: String?
            let revision: String
            let omittedBodyBytes: Int
            let omittedQuoteBytes: Int
        }

        struct Relations: Decodable {
            struct Endpoint: Decodable {
                let path: VaultPath
                let pdfBytesID: Int?
            }

            struct Link: Decodable {
                let from: VaultPath
                let to: VaultPath
                let kind: String
                let origin: String
                let page: Int?
                let fragment: String?
                let judgment: EvidenceLink.Judgment?
            }

            struct Anchor: Decodable {
                let note: VaultPath
                let source: VaultPath
                let page: Int
            }

            let endpoints: [Endpoint]
            let distinctPDFBytes: Int?
            let unknownPDFPaths: Int?
            let links: [Link]
            let quoteAnchors: [Anchor]
        }

        let question: String
        let notes: [Note]
        let relationships: Relations?
    }

    private func expectBothArmsBlocked(_ service: ExplanationService, _ pair: ExplanationSelection) {
        for mode in [ExplanationRelationships.included, .excluded] {
            #expect(throws: ExplanationError.unavailableForSelection, "Relationships: \(mode)") {
                try service.prepare(question: question, for: pair, relationships: mode)
            }
        }
    }

    private func decode(_ request: PreparedModelRequest) throws -> ExplanationContext {
        try JSONDecoder().decode(ExplanationContext.self, from: request.contextJSON)
    }

    private func checkExactUserMessage(_ request: PreparedModelRequest) throws {
        let envelope = try #require(try JSONSerialization.jsonObject(with: request.requestJSON) as? [String: Any])
        let messages = try #require(envelope["messages"] as? [[String: String]])
        let user = try #require(messages.first { $0["role"] == "user" }?["content"])
        #expect(Data(user.utf8) == request.contextJSON)
    }
}
