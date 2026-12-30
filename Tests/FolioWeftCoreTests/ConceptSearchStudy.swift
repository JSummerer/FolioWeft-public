import Foundation
import Testing
@testable import FolioWeftCore

extension ConceptSearchTests {
    /// Optional scale check. Exclude fixture construction and refresh from
    /// query timings. No pass/fail threshold based on machine speed.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_CONCEPT_SCALE"] == "1"))
    func terminologyLookupCost() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("Brackish", anchor, in: root)
            try write("Brackish tide.", original, in: root)
            try write("Conductivity tables.", target, in: root)
            try write(declaration(), glossary, in: root)
            let index = try VaultIndex(root: root)
            var size = 1
            for count in [1, 500, 2_000] {
                for i in size..<count {
                    let text = declaration("aliases: label\(i)\nrelated: term\(i)", label: "entry\(i)")
                        .replacingOccurrences(of: "id: water", with: "id: field\(i)")
                    try write(text, VaultPath("Term \(i).md")!, in: root)
                }
                size = count
                try index.refresh()
                let cues = try index.conceptChoices(for: anchor, focus: nil)
                let cue = try #require(cues.cues.first)
                let pair = try index.comparisonBatches(to: anchor, focus: nil, input: .concept(cue),
                                                       mode: .combined, limit: 5, maxBytes: 16_384)
                let lead = try #require(pair.alternative.evidence.matches.first)
                #expect(lead.path == target && cues.cues.count == 1)
                func measure(_ name: String, _ operation: () throws -> Void) throws {
                    let ms = try (0..<5).map { _ in
                        let start = DispatchTime.now()
                        try operation()
                        return Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
                    }
                    print("TERM_COST \(size) \(name) \(ms.sorted()[2]) \(ms)")
                }
                try measure("baseline") {
                    _ = try index.discoveryEvidence(to: anchor, limit: 5, maxBytes: 16_384)
                }
                try measure("choices") { _ = try index.conceptChoices(for: anchor, focus: nil) }
                try measure("combined") {
                    _ = try index.comparisonBatches(to: anchor, focus: nil, input: .concept(cue),
                                                    mode: .combined, limit: 5, maxBytes: 16_384)
                }
                try measure("open") { try index.validateMatch(lead) }
            }
        }
    }
}

extension OntologyBoundaryTests {
    /// Optional output from the existing synthetic fixture. Only the evaluator
    /// sees task IDs, relevance judgments or a reason for wanting a particular lead.
    func compareConceptSearches(in root: URL, index: VaultIndex, anchor: VaultPath, cues: [String],
                                before: [String: [String]]) throws {
        let edges = try index.edges()
        for (id, label, relation) in [("talk", "keynote", "aliases: lecture"),
                                       ("water", "brackish", "related: conductivity")] {
            let definition = """
                ---
                folioweft_concept:
                  scheme: lab
                  id: \(id)
                  version: "1"
                  language: en
                  label: \(label)
                  \(relation)
                ---
                """
            try Data(definition.utf8).write(to: root.appendingPathComponent("Terms \(id).md"))
        }
        try index.refresh()
        #expect(try index.edges() == edges)

        func names(_ batch: DiscoveryBatch) -> [String] {
            #expect(!batch.evidence.hasMoreCandidates && !batch.evidence.inputTruncated)
            #expect(batch.evidence.omittedMatches == 0)
            return batch.evidence.matches.map { String($0.path.name.dropLast(3)) }
        }

        // Reorder only. This variant cannot generate any extra candidate.
        let favorOriginal = RankFusion(name: "double-original-v1") { original, other in
            (original.map { 2 / Double($0) } ?? 0) + (other.map { 1 / Double($0) } ?? 0)
        }
        func compare(_ focus: String?, _ input: AlternativeInput, _ mode: AlternativeMode,
                     _ fusion: RankFusion = .reciprocal) throws -> [String] {
            let pair = try index.comparisonBatches(to: anchor, focus: focus, input: input, mode: mode,
                                                   limit: 5, maxBytes: 16_384, fusion: fusion)
            #expect(names(pair.original) == before[focus ?? "default"])
            return names(pair.alternative)
        }

        let saved = try #require(before["default"])
        var rows: [String: [String: [String]]] = [:]
        for cue in cues {
            let focus = try compare(nil, .wording(cue), .replacement)
            #expect(focus == before[cue])
            let choices = try index.conceptChoices(for: anchor, focus: cue)
            #expect(choices.cues.count <= 1)
            var offered = focus, typed = focus, eitherDirection = focus, combined = focus
            if let selected = choices.cues.first {
                let routed = try compare(cue, .concept(selected), .replacement)
                let manual = try compare(cue, .wording(selected.proposed.text), .replacement)
                #expect(routed == manual)
                eitherDirection = routed
                combined = try compare(cue, .concept(selected), .combined)
                if selected.matched.role == .preferred {
                    offered = routed
                    typed = manual
                }
            }
            rows[cue] = [
                "saved": saved, "focus": focus, "forward": offered, "manual": typed,
                "either": eitherDirection, "combine_terms": combined,
                "combine_saved": try compare(nil, .wording(cue), .combined),
                "favor_saved": try compare(nil, .wording(cue), .combined, favorOriginal)
            ]
        }
        let methods = try #require(rows.values.first).keys
        rows[""] = Dictionary(uniqueKeysWithValues: methods.map { ($0, saved) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print("FOLIO_SEARCH_COMPARISON " + String(decoding: try encoder.encode(rows), as: UTF8.self))
        #expect(try index.edges() == edges)
    }
}
