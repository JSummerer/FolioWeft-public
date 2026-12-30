import Foundation
import GRDB
import Testing
@testable import FolioWeftCore

extension ConceptSearchTests {
    private func comparisonIndex(_ root: URL) throws -> VaultIndex {
        try write("Brackish", anchor, in: root)
        try write("Brackish tide.", original, in: root)
        try write("Conductivity tables.", target, in: root)
        try write(declaration(), glossary, in: root)
        let index = try VaultIndex(root: root)
        try index.rebuild()
        return index
    }

    private func cue(_ index: VaultIndex) throws -> ConceptCue {
        try #require(index.conceptChoices(for: anchor, focus: nil).cues.first)
    }

    @Test func aTermDoesNotBecomeAGraphAssertionOrModelInstruction() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try comparisonIndex(root)
            let graph = try index.edges()
            func context() throws -> Data {
                let selection = try index.explanation(first: anchor, second: original)
                return try ModelContextBuilder().explanation(selection, question: "Compare these notes.",
                    relationships: .included, modelID: "offline", budget: .init(contextTokens: 4096)).request.contextJSON
            }
            let before = try context()
            let search = try index.comparisonBatches(to: anchor, focus: nil, input: .concept(cue(index)),
                                                      mode: .combined, limit: 5, maxBytes: 16_384)
            #expect(search.alternative.evidence.matches.first?.path == target)
            #expect(try index.edges() == graph)
            #expect(try context() == before)
            for value in ["conductivity", "Field terms.md", "Field instruments", "folioweft_concept"] {
                #expect(before.range(of: Data(value.utf8)) == nil)
            }
        }
    }

    @Test func identicalBaselineAndManualControlWithReplaceOrCombine() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try comparisonIndex(root)
            let baseline = try index.discoveryEvidence(to: anchor, limit: 5, maxBytes: 16_384)
            let focus = try index.discoveryEvidence(to: anchor, focus: "conductivity", limit: 5, maxBytes: 16_384)
            #expect(baseline.matches.map(\.path) == [original])
            let suggestion = try cue(index)
            for input in [AlternativeInput.wording(" conductivity "), .concept(suggestion)] {
                let pair = try index.comparisonBatches(to: anchor, focus: nil, input: input,
                                                       mode: .replacement, limit: 5, maxBytes: 16_384)
                #expect(try pair.original.evidence.json() == baseline.json())
                let other = pair.alternative.evidence
                #expect(other.matches.map(\.path) == [target])
                #expect(other.matches.map(\.excerpt) == focus.matches.map(\.excerpt))
                #expect(other.comparison?.input == input)
                #expect(other.matches.first?.contribution?.source == input.source)
                let combined = try index.comparisonBatches(to: anchor, focus: nil, input: input,
                                                           mode: .combined, limit: 5, maxBytes: 16_384)
                let ranked = combined.alternative.evidence.matches
                #expect(ranked.map(\.path) == [target, original])
                #expect(ranked.map { $0.contribution?.original } == [nil, 1])
                #expect(ranked.map { $0.contribution?.other } == [1, nil])

                let originalFirst = RankFusion(name: "original-first-test") { original, _ in original == nil ? 0 : 1 }
                let changed = try index.comparisonBatches(to: anchor, focus: nil, input: input,
                                                         mode: .combined, limit: 5, maxBytes: 16_384, fusion: originalFirst)
                #expect(changed.alternative.evidence.matches == Array(ranked.reversed()))
                #expect(changed.alternative.evidence.comparison?.ordering == originalFirst.name)
                #expect(changed.original.evidence == baseline)
            }
        }
    }

    @Test func sharedHitsAreUniqueAndNoCombinationBypassesExclusions() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try comparisonIndex(root)
            let shared = VaultPath("Dual.md")!
            try write("Brackish conductivity", shared, in: root)
            try write("Brackish conductivity [out](Question.md)", VaultPath("Incoming.md")!, in: root)
            try write("Brackish conductivity", VaultPath("Linked.md")!, in: root)
            try write("Brackish [observation](Linked.md)", anchor, in: root)
            try index.refresh()
            let pair = try index.comparisonBatches(to: anchor, focus: "brackish", input: .concept(cue(index)),
                                                   mode: .combined, limit: 3, maxBytes: 16_384)
            let hits = pair.alternative.evidence.matches
            #expect(hits.count == 3 && Set(hits.map(\.path)) == [original, target, shared])
            #expect(hits.first?.path == shared)
            #expect(hits.first?.contribution?.original != nil && hits.first?.contribution?.other != nil)
            let control = try index.discoveryEvidence(to: anchor, focus: "brackish", limit: 3, maxBytes: 16_384)
            #expect(control == pair.original.evidence)
        }
    }

    @Test func combiningDoesNotRepeatAnAddressMatchOrClaimAnAddressForTypedWords() throws {
        try DisposableVaultFixture.withCopy { root in
            let url = "https://example.org/records?id=17"
            try write(url, anchor, in: root)
            try write("Conductivity\n\n[Appendix](\(url))", target, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let pair = try index.comparisonBatches(to: anchor, focus: nil, input: .wording("conductivity"),
                                                   mode: .combined, limit: 5, maxBytes: 16_384)
            #expect(pair.original.evidence.matches.map(\.basis) == [.sameWebAddress])
            #expect(pair.alternative.evidence.matches.map(\.basis) == [.matchingWords])
            let trace = try #require(pair.alternative.evidence.matches.first?.contribution)
            #expect(trace.original == 1 && trace.other == 1 && trace.source == nil)
        }
    }

    @Test func combinedRankingUsesTheSameURLAndWordCandidatesBeforeSizingThePreview() throws {
        try DisposableVaultFixture.withCopy { root in
            let address = "https://example.org/records?id=17"
            try write(address, anchor, in: root)
            // A ranks first by address but weakly by wording. G ranks seventh
            // by address and first by wording. Both ranks matter to the winner.
            for name in ["A", "B", "C", "D", "E", "F", "G"] {
                let text = switch name {
                case "A": address + "\nhydrograph" + String(repeating: " sediment", count: 160)
                case "G": address + "\n" + String(repeating: "hydrograph ", count: 10)
                default: address
                }
                try write(text, VaultPath("\(name).md")!, in: root)
            }
            for i in 1...7 {
                try write("hydrograph" + String(repeating: " river", count: 30), VaultPath("River \(i).md")!, in: root)
            }
            let index = try VaultIndex(root: root)
            try index.rebuild()
            func compare(_ limit: Int, bytes: Int = 16_384) throws -> ComparisonBatches {
                try index.comparisonBatches(to: anchor, focus: nil, input: .wording("hydrograph"),
                                            mode: .combined, limit: limit, maxBytes: bytes)
            }
            let wide = try compare(7)
            let first = try #require(wide.alternative.evidence.matches.first)
            #expect(first.path == VaultPath("G.md"))
            #expect(first.contribution?.original == 7 && first.contribution?.other == 1)
            let short = try compare(5)
            #expect(short.original.pool == wide.original.pool)
            #expect(short.alternative.pool == wide.alternative.pool)
            #expect(short.alternative.evidence.matches == Array(wide.alternative.evidence.matches.prefix(5)))
            let bytes = try compare(1).alternative.evidence.json().count
            let tight = try compare(7, bytes: bytes)
            #expect(tight.alternative.evidence.matches == [first])
            #expect(tight.alternative.pool == wide.alternative.pool)
        }
    }

    @Test func theLookaheadRowSignalsACutoffWithoutContributingAnExtraRank() throws {
        try DisposableVaultFixture.withCopy { root in
            let address = "https://example.org/records?id=17"
            try write(address, anchor, in: root)
            for i in 1...DiscoverySearch.rankingWindow {
                try write(address, VaultPath("Peer \(i).md")!, in: root)
            }
            let last = VaultPath("Z.md")!
            try write(address + "\nhydrograph", last, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let pair = try index.comparisonBatches(to: anchor, focus: nil, input: .wording("hydrograph"),
                                                   mode: .combined, limit: .max, maxBytes: .max)
            #expect(pair.original.evidence.hasMoreCandidates && pair.alternative.evidence.hasMoreCandidates)
            #expect(pair.original.pool.count == DiscoverySearch.rankingWindow)
            let match = try #require(pair.alternative.pool.first { $0.path == last })
            #expect(match.contribution?.original == nil && match.contribution?.other == 1)
            #expect(try index.relatedNotes(to: anchor, limit: .max).last?.path == last)
        }
    }

    @Test func budgetsIncludeTraceAndNeverConflateAnEmptyOrTruncatedSearch() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try comparisonIndex(root)
            let input = try AlternativeInput.concept(cue(index))
            func pair(_ limit: Int, bytes: Int = 16_384, alternative: AlternativeInput? = nil) throws -> ComparisonBatches {
                try index.comparisonBatches(to: anchor, focus: nil, input: alternative ?? input,
                                             mode: .combined, limit: limit, maxBytes: bytes)
            }
            #expect(throws: EvidenceError.invalidLimit) { try pair(-1) }
            #expect(throws: EvidenceError.insufficientBudget) { try pair(5, bytes: 1) }
            #expect(throws: EvidenceError.unavailable) { try pair(5, alternative: .wording(" \n")) }
            let none = try pair(0)
            #expect(none.original.evidence.matches.isEmpty && none.alternative.evidence.matches.isEmpty)
            #expect(none.alternative.evidence.omittedMatches == 2)
            let first = try pair(1).alternative.evidence
            let budget = try first.json().count
            let exact = try pair(5, bytes: budget)
            #expect(exact.alternative.evidence == first)
            #expect(try exact.original.evidence.json().count <= budget)
            #expect(try pair(5, bytes: budget - 1).alternative.evidence.matches.isEmpty)
            let empty = try pair(5, alternative: .wording("AI"))
            #expect(empty.alternative.evidence.comparison?.otherHasSearchableWords == false)
            #expect(empty.alternative.evidence.matches.map(\.path) == [original])
            for i in 1...40 {
                try write("Conductivity vial \(i)", VaultPath("Vial \(i).md")!, in: root)
            }
            try index.refresh()
            let limited = try pair(2)
            #expect(limited.alternative.evidence.hasMoreCandidates)
            #expect(limited.alternative.evidence.comparison?.otherLimited == true)
            #expect(!limited.original.evidence.hasMoreCandidates)
        }
    }

    @Test func optionalReceiptsDistinguishTheTwoPreviewsWithoutKeepingTheWords() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try comparisonIndex(root)
            let directory = root.deletingLastPathComponent().appendingPathComponent("History")
            let history = SuggestionHistory(index: index, directory: directory)
            let suggestion = try cue(index)
            func search() throws -> SearchComparison {
                try history.prepareComparison(for: anchor, focus: nil, input: .concept(suggestion), mode: .combined)
            }
            let off = try search()
            #expect(!off.original.canRecord && !off.alternative.canRecord)
            #expect(!FileManager.default.fileExists(atPath: history.store.file.path))
            try history.setLevel(.candidates)
            let queue = try #require(try history.store.open())
            // Fixed keys for reproducible membership queries.
            let fixed = HistorySettings(level: .candidates, seed: Data(repeating: 7, count: 32))
            try queue.write { db in
                try db.execute(sql: "UPDATE settings SET value = ?", arguments: [try JSONEncoder().encode(fixed)])
            }
            let pair = try search()
            #expect(try history.timeline().searches.isEmpty)
            #expect(try history.recordShown(pair.original, ranks: [1]))
            #expect(try history.recordShown(pair.alternative, ranks: [1]))
            let timeline = try history.timeline()
            #expect(timeline.searches.map(\.method) == [.combinedWords, .wordsAndAddresses])
            #expect(timeline.searches.first?.parent == pair.original.id)
            #expect(timeline.searches.first?.via == glossary)
            let new = try #require(timeline.targets.first { $0.id == target })
            let old = try #require(timeline.targets.first { $0.id == original })
            #expect(try history.report(pair.original.id, target: new) == .retrievalMiss)
            #expect(try history.report(pair.alternative.id, target: new) == .shown(rank: 1))
            #expect(try history.report(pair.alternative.id, target: old) == .outsideView(rank: 2))
            #expect(try history.recordShown(pair.alternative, ranks: [2]))
            // A prior report is a historical observation. Scrolling adds the
            // visible row, without rewriting the earlier outside-view report.
            #expect(try history.timeline().searches.first?.items.map(\.path) == [target, original])
            #expect(try history.report(pair.alternative.id, target: old) == .outsideView(rank: 2))
            #expect(try history.report(pair.alternative.id, target: old, passage: 0) == .shown(rank: 2))
            #expect(try history.timeline().searches.count == 2)
            let manual = try history.prepareComparison(for: anchor, focus: "brackish",
                input: .wording("conductivity PrivateIdeaOther"), mode: .replacement)
            #expect(try history.recordShown(manual.alternative))
            #expect(try history.timeline().searches.first?.parent == nil)
            let bytes = try Data(contentsOf: history.store.file)
            for value in ["PrivateIdeaOther", "Brackish", "brackish", "conductivity", "Field instruments",
                          "Field terms.md", "Conductivity.md", "Conductivity tables."] {
                #expect(bytes.range(of: Data(value.utf8)) == nil)
            }
            try write(declaration("related: salinity"), glossary, in: root)
            #expect(throws: EvidenceError.stale) { try history.recordShown(pair.alternative) }
        }
    }

    @Test func anUnrelatedOrStaleConceptCannotAuthorizeAnAction() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try comparisonIndex(root)
            let input = try AlternativeInput.concept(cue(index))
            func search(_ focus: String? = nil) throws -> ComparisonBatches {
                try index.comparisonBatches(to: anchor, focus: focus, input: input,
                                             mode: .replacement, limit: 5, maxBytes: 16_384)
            }
            #expect(throws: EvidenceError.stale) { try search("estuary") }
            let match = try #require(search().alternative.evidence.matches.first)
            let note = try NoteDocument(path: anchor, bytes: Data("Brackish".utf8))
            #expect(try index.draftLink(to: match, in: note).contains("[Conductivity](Conductivity.md)"))
            try write(declaration("related: salinity"), glossary, in: root)
            #expect(throws: EvidenceError.stale) { try index.validateMatch(match) }
            try index.refresh()
            #expect(throws: EvidenceError.stale) { try search() }
            #expect(throws: EvidenceError.stale) { try index.draftLink(to: match, in: note) }
            try write(declaration(), glossary, in: root)
            try write(declaration("related: salinity"), VaultPath("Other.md")!, in: root)
            try index.refresh()
            #expect(throws: EvidenceError.stale) { try index.validateMatch(match) }
            #expect(throws: EvidenceError.stale) { try search() }
        }
    }
}
