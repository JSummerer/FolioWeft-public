import Foundation
import NaturalLanguage
import Testing
@testable import FolioWeftCore

struct DiscoveryTests {
    private let anchor = VaultPath("Discovery question.md")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!

    @Test func permittedPassagesRankBeforeClippingWithAndWithoutAHold() throws {
        try DisposableVaultFixture.withCopy { root in
            let target = VaultPath("Zz calibration.md")!
            let cue = "calibration drift hypervariance"
            try write(cue, at: anchor, in: root)
            try write("calibration drift", at: target, in: root)
            for number in 0..<60 {
                try write("calibration\n\ndrift", at: VaultPath("Aa \(number).md")!, in: root)
            }
            let index = try VaultIndex(root: root)
            try index.rebuild()
            func preview() throws -> DiscoveryEvidence {
                let result = try index.discoveryEvidence(to: anchor, limit: 5, maxBytes: .max)
                #expect(result.matches.first?.path == target)
                #expect(result.hasMoreCandidates)
                #expect(try index.relatedNotes(to: anchor, limit: 50).prefix(5).elementsEqual(result.matches))
                return result
            }
            _ = try preview()
            let held = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: "Unrelated zircon", reason: "", capturedWith: nil)
            try index.refresh()
            let before = try preview()
            let bytes = try Data(contentsOf: root.appendingPathComponent(held.value))
            let replacement = String(decoding: bytes, as: UTF8.self)
                .replacingOccurrences(of: "Unrelated zircon", with: String(repeating: cue + " ", count: 100))
            try write(replacement, at: held, in: root)
            try index.refresh()
            #expect(try preview().json() == before.json())
            let service = try FilingService(index: index, model: nil)
            let review = try #require(try service.prepare(held))
            let choice = try service.choose(.leaveInInbox, for: review)
            #expect(choice.blindChoiceID != nil)
            #expect(try index.relatedNotes(to: anchor, limit: 5).first?.path == held)
        }
    }

    @Test func unrelatedHoldsCannotExhaustTheQueryWithUnsharedWords() throws {
        try DisposableVaultFixture.withCopy { root in
            let target = VaultPath("Late overlap.md")!
            let noise = (0..<18).map { "novelty\($0)" }.joined(separator: " ")
            try write(noise + " bathymetry", at: anchor, in: root)
            try write("Bathymetry at inlet", at: target, in: root)
            let held = try VaultWriter(root: root, chooseBlind: { true }).capture(
                source: source, page: 1, quote: noise, reason: "", capturedWith: nil)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let before = try index.discoveryEvidence(to: anchor, limit: 1, maxBytes: .max)
            #expect(before.matches.first?.path == target)
            #expect(before.terms == ["bathymetry"])
            let original = try String(contentsOf: root.appendingPathComponent(held.value), encoding: .utf8)
            try write(original.replacingOccurrences(of: noise, with: "Changed"), at: held, in: root)
            try index.refresh()
            #expect(try index.discoveryEvidence(to: anchor, limit: 1, maxBytes: .max).json() == before.json())
        }
    }

    @Test func aHiddenTermAndARenamedHeldTargetCannotBeProbed() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let held = try writer.capture(source: source, page: 1, quote: "Glaucophane", reason: "Fieldwork", capturedWith: nil)
            let newPath = VaultPath("External rename.md")!
            let indirect = VaultPath("Reference.md")!
            try write("Mineralogy", at: anchor, in: root)
            try write("[Crossreference](External%20rename.md)", at: indirect, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            try FileManager.default.moveItem(at: root.appendingPathComponent(held.value),
                                             to: root.appendingPathComponent(newPath.value))
            try index.refresh()
            #expect(throws: EvidenceError.unavailable) {
                try index.discoveryEvidence(to: indirect, limit: 1, maxBytes: .max)
            }
            let focus = "Mineralogy crossreference glaucophane"
            let before = try index.discoveryEvidence(to: anchor, focus: focus, limit: 5, maxBytes: .max)
            #expect(before.matches.isEmpty)
            let url = root.appendingPathComponent(newPath.value)
            let markdown = try String(contentsOf: url, encoding: .utf8)
            try write(markdown.replacingOccurrences(of: "Glaucophane", with: "Phengite"), at: newPath, in: root)
            try index.refresh()
            let after = try index.discoveryEvidence(to: anchor, focus: focus, limit: 5, maxBytes: .max)
            #expect(before == after)
        }
    }

    @Test func aNewlyResolvedDirectLinkInvalidatesARetainedMatch() throws {
        try DisposableVaultFixture.withCopy { root in
            let duplicate = VaultPath("Thesis/Common.md")!
            let question = "Lysimeter [[Common]]"
            try write(question, at: anchor, in: root)
            try write("Lysimeter", at: VaultPath("Projects/Common.md")!, in: root)
            try write("Other", at: duplicate, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let match = try #require(index.relatedNotes(to: anchor, limit: 1).first)
            try FileManager.default.removeItem(at: root.appendingPathComponent(duplicate.value))
            try index.refresh()
            let document = try NoteDocument(path: anchor, bytes: Data(question.utf8))
            #expect(throws: EvidenceError.stale) { try index.draftLink(to: match, in: document) }
        }
    }

    @Test func chosenLinkExpansionKeepsRecordedDirectionAndRejectsStaleWitnesses() throws {
        try DisposableVaultFixture.withCopy { root in
            let via = VaultPath("Projects/Watershed notes.md")!
            let upstream = VaultPath("Thesis/Wetland measurements.md")!
            let downstream = VaultPath("Thesis/Runoff Findings.md")!
            let known = VaultPath("Existing observation.md")!
            let question = "Which lysimeter observations are useful? [Known](Existing%20observation.md)"
            let intermediate = """
                Lysimeter observations.
                [Runoff findings](../Thesis/Runoff%20Findings.md#Results)
                [Established observation](../Existing%20observation.md)
                """
            try write(question, at: anchor, in: root)
            try write(intermediate, at: via, in: root)
            try write("[[Watershed notes#Study|Previous study]]", at: upstream, in: root)
            try write("Runoff depths.", at: downstream, in: root)
            try write("Lysimeter summary.", at: known, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()

            let first = try index.discoveryEvidence(to: anchor, focus: "lysimeter", limit: 10, maxBytes: .max)
            #expect(first.matches.map(\.path) == [via])
            let chosen = try #require(first.matches.first)
            let graph = try index.edges()
            let request = DiscoveryRequest.links(chosen)
            #expect(throws: EvidenceError.stale) {
                try index.discoveryBatch(request, for: known, limit: 10, maxBytes: .max)
            }
            let expanded = try index.linkedEvidence(through: chosen, limit: 10, maxBytes: .max)
            #expect(try index.discoveryBatch(request, for: anchor, limit: 10, maxBytes: .max).evidence == expanded)
            #expect(expanded.method == .linkedNotes)
            #expect(Set(expanded.matches.map(\.path)) == [upstream, downstream])
            #expect(expanded.matches.allSatisfy { $0.basis == .linkedNote && $0.anchor == anchor })
            let incoming = try #require(expanded.matches.first { $0.path == upstream })
            let outgoing = try #require(expanded.matches.first { $0.path == downstream })
            let incomingWitness = try #require(incoming.witness)
            let outgoingWitness = try #require(outgoing.witness)
            #expect(incomingWitness.path == via && incomingWitness.revision == chosen.revision)
            #expect(incomingWitness.edge.from == upstream && incomingWitness.edge.to == via)
            #expect(incomingWitness.edge.origin == .wikilink && incomingWitness.edge.fragment == "Study")
            #expect(outgoingWitness.edge.from == via && outgoingWitness.edge.to == downstream)
            #expect(outgoingWitness.edge.origin == .markdown && outgoingWitness.edge.fragment == "Results")
            #expect(graph.contains(incomingWitness.edge) && graph.contains(outgoingWitness.edge))
            let document = try NoteDocument(path: anchor, bytes: Data(question.utf8))
            let draft = try index.draftLink(to: incoming, in: document)
            #expect(draft.contains("Thesis/Wetland%20measurements.md"))
            #expect(try index.edges() == graph)

            try write(intermediate + "\nUnindexed edit.", at: via, in: root)
            #expect(throws: EvidenceError.stale) { try index.validateMatch(outgoing) }
            #expect(throws: EvidenceError.stale) { try index.linkedEvidence(through: chosen, limit: 10, maxBytes: .max) }
            try write(intermediate, at: via, in: root)
            try write("Same basename, different path.", at: VaultPath("Thesis/Watershed notes.md")!, in: root)
            try index.refresh()
            #expect(try index.issues(in: upstream).contains { $0.reason == .ambiguous })
            #expect(throws: EvidenceError.stale) { try index.draftLink(to: incoming, in: document) }
            try index.validateMatch(outgoing)
            let afterRefresh = try index.linkedEvidence(through: chosen, limit: 10, maxBytes: .max)
            #expect(afterRefresh.matches == [outgoing])
            try index.rebuild()
            #expect(try index.linkedEvidence(through: chosen, limit: 10, maxBytes: .max) == afterRefresh)
        }
    }

    @Test func heldProseAndItsLinkLabelsCannotCrowdOutVisibleEvidence() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let held = try writer.capture(source: source, page: 1, quote: "Sintering", reason: "Private observation",
                                          capturedWith: nil)
            let stem = String(held.name.dropLast(3))
            let firstContaminated = VaultPath("Contaminated 0.md")!
            let visible = VaultPath("Visible example.md")!
            try write("Sintering fixtures", at: anchor, in: root)
            try write("Unrelated duplicate basename.", at: VaultPath("Thesis/" + held.name)!, in: root)
            for number in 0..<40 {
                try write("[[\(stem)|Sintering]]", at: VaultPath("Contaminated \(number).md")!, in: root)
            }
            let padding = String(repeating: "Record the process and note its conditions. ", count: 40)
            try write(padding + "\nSintering example.", at: visible, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()

            #expect(try index.issues(in: firstContaminated).contains { $0.reason == .ambiguous })
            let local = try index.search("Sintering").map(\.path)
            #expect(local.contains(held) && local.contains(firstContaminated))
            let discovery = try index.discoveryEvidence(to: anchor, focus: "sintering", limit: 1, maxBytes: .max)
            #expect(discovery.matches.map(\.path) == [visible])
            #expect(discovery.omittedMatches == 0 && !discovery.hasMoreCandidates)
            #expect(throws: EvidenceError.unavailable) {
                try index.discoveryEvidence(to: firstContaminated, focus: "sintering", limit: 1, maxBytes: .max)
            }
            #expect(throws: EvidenceError.unavailable) {
                try index.semanticEvidence(to: held, focus: "Sintering under pressure", limit: 1, maxBytes: .max)
            }
            #expect(throws: EvidenceError.unavailable) {
                try index.semanticEvidence(to: firstContaminated, focus: "Sintering under pressure",
                                           limit: 1, maxBytes: .max)
            }
        }
    }

    @Test func longCandidateWithAConcentratedPassageSurvivesManySingleWordHits() throws {
        try DisposableVaultFixture.withCopy { root in
            let terms = ["epitaxial", "annealing", "lattice"]
            let target = VaultPath("Process journal.md")!
            try write(terms.joined(separator: " "), at: anchor, in: root)
            for term in terms {
                for number in 0..<15 {
                    try write(term, at: VaultPath("Short \(term) \(number).md")!, in: root)
                }
            }
            let preamble = String(repeating: "Routine notes describe a separate maintenance operation.\n", count: 500)
            try write(preamble + "\nEpitaxial annealing lattice measurements follow.", at: target, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()

            let small = try index.discoveryEvidence(to: anchor, limit: 1, maxBytes: .max)
            let wide = try index.discoveryEvidence(to: anchor, limit: 40, maxBytes: .max)
            let best = try #require(small.matches.first)
            #expect(best.path == target && best.basis == .matchingWords)
            #expect(terms.allSatisfy { best.excerpt.lowercased().contains($0) })
            #expect(small.matches == Array(wide.matches.prefix(1)))
            try index.rebuild()
            #expect(try index.discoveryEvidence(to: anchor, limit: 1, maxBytes: .max) == small)
        }
    }

    @Test func focusUsesItsOwnWordsAndKeepsTheExactEncodedPrefixThatFits() throws {
        try DisposableVaultFixture.withCopy { root in
            let bookmark = VaultPath("Shared bookmark.md")!
            let address = "https://research.example.org/guides/discovery"
            try write("Glaciology log\n\n\(address)", at: anchor, in: root)
            try write(address, at: bookmark, in: root)
            let focus = "rhéologie basalte"
            let candidates = [
                VaultPath("Rhéologie \"étude\".md")!,
                VaultPath("Étude du basalte.md")!,
                VaultPath("Basalte en fusion 🗻.md")!,
            ]
            for path in candidates {
                try write("La rhéologie du basalte. \"Mesures contrôlées.\"", at: path, in: root)
            }
            let index = try VaultIndex(root: root)
            try index.rebuild()

            let fromNote = try index.discoveryEvidence(to: anchor, limit: 10, maxBytes: .max)
            #expect(fromNote.matches.map(\.path) == [bookmark])
            #expect(fromNote.matches.first?.basis == .sameWebAddress)
            func focused(_ budget: Int) throws -> DiscoveryEvidence {
                try index.discoveryEvidence(to: anchor, focus: focus, limit: 10, maxBytes: budget)
            }
            let all = try focused(.max)
            #expect(all.method == .focusedWords && !all.inputTruncated)
            #expect(Set(all.matches.map(\.path)) == Set(candidates))
            #expect(all.matches.allSatisfy { $0.basis == .matchingWords })
            let fullBytes = try all.json().count
            #expect(try focused(fullBytes) == all)
            let cap = fullBytes - 1
            let shorter = try focused(cap)
            #expect(try index.discoveryBatch(.words(focus), for: anchor, limit: 10, maxBytes: cap).evidence == shorter)
            #expect(try shorter.json().count <= cap)
            #expect(shorter.matches == Array(all.matches.dropLast()))
            #expect(shorter.omittedMatches == all.omittedMatches + 1)
            #expect(shorter.terms == all.terms && shorter.revision == all.revision)
            #expect(throws: EvidenceError.insufficientBudget) { try focused(0) }

            let longFocus = String(repeating: focus + " ", count: 5_000)
            let truncated = try index.discoveryEvidence(to: anchor, focus: longFocus, limit: 1, maxBytes: .max)
            #expect(truncated.inputTruncated)
            #expect(Set(truncated.terms) == Set(all.terms))
            #expect(truncated.matches.count == 1)
        }
    }

    @Test func semanticScopeRejectsAnOversizedEligibleDocumentBeforeRequestingAnEncoder() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("Evaporation of surface water.", at: anchor, in: root)
            let large = String(repeating: "Dissolved minerals remain after water evaporates from the collection pan.\n",
                               count: 10_000)
            try write(large, at: VaultPath("Projects/Lengthy field record.md")!, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()

            #expect(throws: SemanticError.tooLarge) {
                try index.semanticEvidence(to: anchor, folder: VaultPath("Projects"), limit: 1, maxBytes: .max)
            }
        }
    }

    /// Invisible characters have no vector. "Compared 0 passages" would sound like a result.
    @Test(.enabled(if: NLEmbedding.sentenceEmbedding(for: .english) != nil))
    func aComparisonWithoutAnyReadablePassageSaysSo() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("Evaporation of surface water.", at: anchor, in: root)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Odd"), withIntermediateDirectories: true)
            try write("\u{200B}", at: VaultPath("Odd/Invisible.md")!, in: root)
            let index = try VaultIndex(root: root), odd = VaultPath("Odd")!, phrase = "Evaporation of surface water"
            try index.rebuild()
            #expect(throws: SemanticError.unavailable) {
                try index.semanticEvidence(to: anchor, focus: phrase, folder: odd, limit: 5, maxBytes: .max)
            }
            try write("Water turns into vapour.", at: VaultPath("Odd/Readable.md")!, in: root)
            try index.rebuild()
            let found = try index.semanticEvidence(to: anchor, focus: phrase, folder: odd, limit: 5, maxBytes: .max)
            #expect(found.matches.map(\.path) == [VaultPath("Odd/Readable.md")!] && found.semantic?.passages == 1)
        }
    }

    private func write(_ text: String, at path: VaultPath, in root: URL) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path.value), options: .atomic)
    }
}
