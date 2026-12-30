import Foundation
import Testing
@testable import FolioWeftCore

struct OntologyBoundaryTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_SYNTHETIC_PROBE"] == "1"))
    func phraseContinuityAtEveryWordAndParagraphBoundary() throws {
        let key = HistoryKey(Data(repeating: 7, count: 32))
        let note = key.digest("note", "boundary")
        var counts: [String: [String: [String: Int]]] = [:]
        func passages(_ parts: [String]) -> SearchablePassages {
            SearchablePassages(parts.joined(separator: "\n\n"), note: note, key: key)
        }
        for length in [5, 6, 9, 12, 15, 24, 48] {
            let words = (0..<length).map { "word\($0)" }
            let body = words.joined(separator: " ")
            let old = passages(["Heading", body, "After"])
            let alone = passages([body])
            func count(_ name: String, _ match: SearchablePassages.Continuity) {
                counts[String(length), default: [:]][name, default: [:]][String(describing: match), default: 0] += 1
            }
            for i in words.indices {
                var edited = words
                edited[i] = "changed"
                let revision = edited.joined(separator: " ")
                let changed = passages(["Heading", revision, "After"])
                let copied = passages(["Heading", revision, "After", "Archive", body])
                count("singleEdit", changed.continuity(at: 1, with: old.fingerprints))
                count("noAnchor", passages([revision]).continuity(at: 0, with: alone.fingerprints))
                count("copy", copied.continuity(at: 1, with: old.fingerprints))
                guard i > 0 else { continue }
                let parts = [words[..<i], words[i...]].map { $0.joined(separator: " ") }
                let split = passages(["Heading"] + parts + ["After"])
                for j in [1, 2] {
                    count("split", split.continuity(at: j, with: old.fingerprints))
                }
                count("merge", old.continuity(at: 1, with: split.fingerprints))
                let wrap = passages(["Heading", parts.joined(separator: "\n"), "After"])
                count("softWrap", wrap.continuity(at: 1, with: old.fingerprints))
            }
            let moved = passages(["Other", body, "After"])
            count("newHeading", moved.continuity(at: 1, with: old.fingerprints))
            let twice = passages(["Heading", body, body, "After"])
            count("duplicate", twice.continuity(at: 1, with: old.fingerprints))
            let observed = try #require(counts[String(length)])
            for kind in ["copy", "duplicate", "noAnchor", "split", "merge"] {
                #expect(observed[kind]?.count == 1 && observed[kind]?["uncertain"] != nil)
            }
            #expect(observed["softWrap"] == ["exact": length - 1])
            #expect(observed["newHeading"] == ["exact": 1])
            #expect(observed["singleEdit"]?["exact"] == nil)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(counts)
        print("FOLIO_CONTINUITY " + String(decoding: data, as: UTF8.self))
    }

    @Test func passageContinuityDoesNotGuaranteeClaimContinuity() {
        let key = HistoryKey(Data(repeating: 7, count: 32))
        let note = key.digest("id", "field-trial")
        let claim = "Adding a daily reminder does reduce the risk of missing an appointment in this population."
        let reversed = claim.replacingOccurrences(of: "does reduce", with: "does not reduce")
        func body(_ statement: String, heading: String = "Trial one") -> SearchablePassages {
            SearchablePassages(heading + "\n\n" + statement + "\n\nFollow-up.", note: note, key: key)
        }
        let previous = body(claim).fingerprints
        let changed = body(reversed)
        #expect(changed.fingerprints[1].exact != previous[1].exact)
        #expect(changed.continuity(at: 1, with: previous) == .likelyRevision)
        // Even a verbatim sentence can acquire a different referent.
        #expect(body(claim, heading: "Trial two").continuity(at: 1, with: previous) == .exact)
        #expect(body(claim + "\n\n" + claim).continuity(at: 1, with: previous) == .uncertain)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_SYNTHETIC_PROBE"] == "1"))
    func unrelatedMembershipQueriesCanReturnPositives() throws {
        // Exercise the shipped filter at several loads. Counts describe
        // this deterministic input. The product never relies on a rate.
        let key = HistoryKey(Data(repeating: 7, count: 32))
        let queries = (0..<50_000).map { key.digest("revision", "other-\($0)") }
        var rows: [[String: Int]] = []
        for count in [1, 16, 128, 1_000] {
            let members = (0..<count).map { key.digest("revision", "member-\($0)") }
            let filter = MembershipFilter(members)
            let absent = members.filter { !filter.mayContain($0) }.count
            let positives = queries.filter(filter.mayContain).count
            #expect(absent == 0)
            rows.append(["inserted": count, "filter_bytes": filter.bits.count, "negatives_on_members": absent,
                         "nonmembers": queries.count, "positives_on_nonmembers": positives])
        }
        #expect(rows.contains { ($0["positives_on_nonmembers"] ?? 0) > 0 })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print("FOLIO_FILTER " + String(decoding: try encoder.encode(rows), as: UTF8.self))
    }

    @Test func aPlacementAndTopicLookingFieldsDoNotCreateAssertions() throws {
        try DisposableVaultFixture.withCopy { root in
            let note = VaultPath("Probe.md")!
            let target = VaultPath("Target.md")!
            let source = VaultPath("Sources/Field Reading Notes.pdf")!
            let text = """
            ---
            about: Target.md
            broader: Target.md
            purpose: seminar
            status: draft
            tags: [Fieldwork]
            ---
            [Context](Target.md)
            [First](Sources/Field%20Reading%20Notes.pdf#page=1)
            [Second](Sources/Field%20Reading%20Notes.pdf#page=2)
            """
            let file = root.appendingPathComponent(note.value)
            try Data(text.utf8).write(to: file)
            try Data("Two separate claims.".utf8).write(to: root.appendingPathComponent(target.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            func evidence(at path: VaultPath) throws -> RelationshipEvidence {
                try index.relationshipEvidence(around: path, direction: .outgoing, limit: 10, maxBytes: 8192)
            }
            let initial = try evidence(at: note)
            #expect(initial.links.count == 3)
            #expect(initial.links.contains { $0.kind == .ordinary && $0.to == target })
            #expect(initial.counts.contains { $0.kind == .citation && $0.links == 2 && $0.distinctNeighbors == 1 })

            let changed = text.replacingOccurrences(of: "seminar", with: "methods")
            try Data(changed.utf8).write(to: file)
            try index.refresh()
            let relabelled = try evidence(at: note)
            #expect(initial.links == relabelled.links)
            #expect(initial.revision != relabelled.revision)

            let assertion = changed.replacingOccurrences(of: "status: draft", with: "reasoning:\n  - supports: Target.md")
            try Data(assertion.utf8).write(to: file)
            try index.refresh()
            let before = try evidence(at: note)
            #expect(before.links.count == 4)
            let moved = try VaultMoves(index: index).move(note, to: VaultPath("Projects/Talk")!)
            try index.refresh()
            let after = try evidence(at: moved)
            #expect(after.counts == before.counts)
            #expect(after.links.allSatisfy { $0.from == moved })
            #expect(after.links.contains { $0.kind == .supports && $0.origin == .frontMatter && $0.to == target })
            #expect(after.links.filter { $0.to == source }.compactMap(\.page).sorted() == [1, 2])
            #expect(try index.nodes().contains { $0.path == moved && $0.kind == .note })
            try index.rebuild()
            #expect(try evidence(at: moved) == after)
        }
    }

    @Test func aPurposeCueAndAChosenBridgeChangeWhichLeadsAreReachable() throws {
        try DisposableVaultFixture.withCopy { root in
            // Deliberately artificial shared vocabulary. No relevance key is available to retrieval.
            let bodies = [
                "Prompt": "Pelagoscope\n\n[Deltafoil](F.md)",
                "A": "Pelagoscope. Protocol for repeatable depth calibration.\n\n[Appendix](D.md)",
                "B": "Pelagoscope. Lecture illustration with a hand drawn diagram.",
                "C": "Pelagoscope Pelagoscope. Replacement batteries.",
                "D": "Conductivity estimates corrected for salinity.",
                "E": "Iconography of medieval gardens.",
                "F": "Pelagoscope. Fieldbook with raw measurements."
            ]
            for (name, body) in bodies {
                try Data(body.utf8).write(to: root.appendingPathComponent("\(name).md"))
            }
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let prompt = VaultPath("Prompt.md")!
            let edges = try index.edges()
            func names(_ evidence: DiscoveryEvidence) -> [String] {
                #expect(!evidence.hasMoreCandidates && !evidence.inputTruncated && evidence.omittedMatches == 0)
                return evidence.matches.map { String($0.path.name.dropLast(3)) }
            }
            let ordinary = try index.discoveryEvidence(to: prompt, limit: 12, maxBytes: 8192)
            var results = ["default": names(ordinary)]
            #expect(Set(names(ordinary)) == ["A", "B", "C"])
            let linked = try index.relationshipEvidence(around: prompt, direction: .outgoing,
                                                        kinds: [.ordinary], limit: 12, maxBytes: 8192)
            #expect(linked.links.map(\.to.name) == ["F.md"])
            results["linked"] = linked.links.map { String($0.to.name.dropLast(3)) }
            let bridge = try #require(ordinary.matches.first { $0.path.name == "A.md" })
            let deeper = try index.linkedEvidence(through: bridge, limit: 12, maxBytes: 8192)
            #expect(deeper.matches.first?.witness?.edge.from == bridge.path)
            #expect(names(deeper) == ["D"])
            results["via-A"] = names(deeper)
            let cues = ["protocol", "lecture", "calibration", "keynote", "conductivity",
                        "brackish", "batteries", "fieldbook", "iconography", "pelagoscope", "consent"]
            let reportStudy = ProcessInfo.processInfo.environment["FOLIOWEFT_SYNTHETIC_PROBE"] == "1"
            for cue in cues {
                let focus = try index.discoveryEvidence(to: prompt, focus: cue, limit: 12, maxBytes: 8192)
                results[cue] = names(focus)
                // Ordinary search can reach an already linked note. Compare it only on
                // this synthetic vault: the reader's search is not an inference input.
                if cue == "fieldbook" || reportStudy {
                    results["find-" + cue] = try index.search(cue, limit: 12).map { String($0.path.name.dropLast(3)) }
                }
            }
            // The example collection also has an Observation protocol note.
            #expect(results["protocol"]?.contains("A") == true)
            #expect(results["lecture"] == ["B"])
            #expect(results["fieldbook"] == [])
            #expect(results["find-fieldbook"] == ["F"])
            #expect(results["conductivity"] == ["D"])
            #expect(results["brackish"] == [])
            #expect(try index.edges() == edges)
            if ProcessInfo.processInfo.environment["FOLIOWEFT_COMPARE_SEARCHES"] == "1" {
                try compareConceptSearches(in: root, index: index, anchor: prompt, cues: cues, before: results)
            }
            if reportStudy {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                print("FOLIO_PROBE " + String(decoding: try encoder.encode(results), as: UTF8.self))
            }
        }
    }
}
