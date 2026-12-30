import Foundation
import Testing
@testable import FolioWeftCore

struct RelationshipEvidenceTests {
    private let idea = VaultPath("Idea.md")!
    private let methods = VaultPath("Inbox/The sampling window.md")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let talk = VaultPath("Inbox/A recognizable observation.md")!
    private let checklist = VaultPath("Reading checklist.md")!

    @Test func unlinkedIdeaCanReachAPassageWithoutMakingAnAssertionOrMovingIt() throws {
        try DisposableVaultFixture.withCopy { root in
            let bytes = Data("How should we record the sampling window?\r\n".utf8)
            let url = root.appendingPathComponent(idea.value)
            try bytes.write(to: url)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let before = try index.edges()
            let match = try #require(index.relatedNotes(to: idea, limit: 1).first)
            #expect(match.path == methods)
            #expect(match.source == source && match.page == 2)
            #expect(match.excerpt.contains("‹sampling›"))
            #expect(try index.connections(of: idea).isEmpty)
            let note = try NoteDocument(path: idea, bytes: bytes)
            let draft = try index.draftLink(to: match, in: note)
            #expect(draft.hasSuffix("\r\n\r\n[The sampling window](Inbox/The%20sampling%20window.md)\r\n"))
            #expect(try Data(contentsOf: url) == bytes)
            #expect(try index.edges() == before)

            try VaultWriter(root: root).saveMarkdown(at: idea, text: draft, expected: bytes)
            try index.refresh()
            let edge = try #require(index.connections(of: idea).first?.edge)
            #expect(edge.kind == .ordinary && edge.origin == .markdown && edge.to == methods)
            #expect(try !index.relatedNotes(to: idea, limit: 5).contains { $0.path == methods })
            #expect(try index.connections(of: methods).contains { $0.kind == .incoming && $0.node.path == idea })
            try index.rebuild()
            #expect(try index.connections(of: idea).first?.edge == edge)
        }
    }

    @Test(arguments: [1, 120])
    func repeatedLectureHeadersDoNotCrowdOutDistinctiveWordsAtTheEnd(_ copies: Int) throws {
        try DisposableVaultFixture.withCopy { root in
            let heading = "Universität Vorlesung heute gemeinsam lernen Dokumentation Kapitel Unterlagen " +
                "Übung Material Notizen Studiengang Abschluss Beispiel"
            let input = String(repeating: heading + "\n", count: copies) + "\nZurück zur Sedimentfracht."
            let saved = try VaultWriter(root: root).captureText(input, capturedWith: nil)
            try Data("Sedimentfracht im Flussbett.".utf8).write(to: root.appendingPathComponent("Research.md"))
            for index in 0..<8 {
                try Data(heading.utf8).write(to: root.appendingPathComponent("Lecture \(index).md"))
            }
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let best = try #require(index.relatedNotes(to: saved, limit: 1).first)
            #expect(best.path.name == "Research.md")
            #expect(best.excerpt.contains("‹Sedimentfracht›"))
            try Data("Different topic.".utf8).write(to: root.appendingPathComponent("Research.md"))
            try index.refresh()
            #expect(try !index.relatedNotes(to: saved, limit: 5).contains { $0.path.name == "Research.md" })
        }
    }

    @Test(arguments: [true, false])
    func repeatedLinesNearEitherEndLeaveRoomForNewEvidence(nearEnd: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let repeated = String(repeating: "Seminarplan und Hausaufgaben\r\n", count: 48)
            let other = (0..<180).map { "Section \($0) draft notes" }.joined(separator: "\n")
            let lines = nearEnd ? [other, "Feuchtgebiet", repeated] : [repeated, "Feuchtgebiet", other]
            let input = "Eisberg\n" + lines.joined(separator: "\n") + "\nGletscher"
            let saved = try VaultWriter(root: root).captureText(input, capturedWith: nil)
            for term in ["Eisberg", "Feuchtgebiet", "Gletscher"] {
                try Data(term.utf8).write(to: root.appendingPathComponent(term + ".md"))
            }
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let names = try index.relatedNotes(to: saved, limit: 5).map(\.path.name)
            #expect(Set(["Eisberg.md", "Feuchtgebiet.md", "Gletscher.md"]).isSubset(of: names))
        }
    }

    @Test func lexicalEvidenceDoesNotComeFromADestinationOrGeneratedCitation() throws {
        try DisposableVaultFixture.withCopy { root in
            try Data("Zephyr".utf8).write(to: root.appendingPathComponent(idea.value))
            let falseHits = "[details](Zephyr.md) [[Zephyr]]"
            try Data(falseHits.utf8).write(to: root.appendingPathComponent("Other.md"))
            try Data("---\ncaptured_at: 2026-12-09T08:18:00.000Z\n---\n[Zephyr, p. 1](Zephyr.pdf#page=1)".utf8)
                .write(to: root.appendingPathComponent("Passage.md"))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.relatedNotes(to: idea, limit: 5).isEmpty)
            #expect(try !index.search("Zephyr").contains { $0.path.name == "Passage.md" })
            try Data("[Zephyr](About.md)".utf8).write(to: root.appendingPathComponent("Other.md"))
            try index.refresh()
            #expect(try index.relatedNotes(to: idea, limit: 5).map(\.path.name) == ["Other.md"])
        }
    }

    @Test(arguments: [true, false])
    func draftRefusesEitherStaleRevision(changeAnchor: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let bytes = Data("record the sampling window".utf8)
            try bytes.write(to: root.appendingPathComponent(idea.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let match = try #require(index.relatedNotes(to: idea, limit: 1).first)
            let changed = changeAnchor ? idea : match.path
            try Data("changed".utf8).write(to: root.appendingPathComponent(changed.value))
            let note = try NoteDocument(path: idea, bytes: bytes)
            #expect(throws: EvidenceError.stale) { try index.draftLink(to: match, in: note) }
        }
    }

    @Test func directedExportCountsPathsNotOccurrencesAndDisclosesItsBudget() throws {
        try DisposableVaultFixture.withCopy { root in
            let note = """
                ---
                reasoning:
                  - supports: "Reading checklist.md"
                ---
                Private body never in export.
                [[Reading checklist#Details|read this]]
                [one](Sources/Field%20Reading%20Notes.pdf#page=1)
                [again](Sources/Field%20Reading%20Notes.pdf#page=1)
                [two](Sources/Field%20Reading%20Notes.pdf#page=2)
                """
            try Data(note.utf8).write(to: root.appendingPathComponent(idea.value))
            try Data("---\nreasoning:\n  - contradicts: 'Idea.md'\n---\n".utf8)
                .write(to: root.appendingPathComponent(checklist.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let all = try index.relationshipEvidence(around: idea, limit: 20, maxBytes: 8192)
            let data = try all.json()
            #expect(all.links.count == 5 && all.omittedLinks == 0)
            #expect(all.links.contains { $0.kind == .supports && $0.to == checklist && $0.origin == .frontMatter })
            #expect(all.links.contains { $0.origin == .wikilink && $0.fragment == "Details" })
            #expect(all.counts.contains { $0.kind == .citation && $0.links == 2 && $0.distinctNeighbors == 1 })
            #expect(!String(decoding: data, as: UTF8.self).contains("Private body"))
            #expect(try JSONDecoder().decode(RelationshipEvidence.self, from: data) == all)
            let incoming = try index.relationshipEvidence(around: idea, direction: .incoming, kinds: [.contradicts],
                                                          limit: 1, maxBytes: 1024)
            #expect(incoming.links.map(\.from) == [checklist])
            let summary = try index.relationshipEvidence(around: idea, limit: 0, maxBytes: 8192)
            #expect(summary.counts == all.counts && summary.links.isEmpty && summary.omittedLinks == 5)
            let smaller = try index.relationshipEvidence(around: idea, limit: 20, maxBytes: data.count - 1)
            #expect(smaller.omittedLinks == 1)
            #expect(try smaller.json().count < data.count)
            #expect(throws: EvidenceError.insufficientBudget) {
                try index.relationshipEvidence(around: idea, limit: 4, maxBytes: 2)
            }
            try index.rebuild()
            #expect(try index.relationshipEvidence(around: idea, limit: 20, maxBytes: 8192).json() == data)
        }
    }

    @Test func replacingHistoryAtTheSameLengthChangesAccessWithoutReindexing() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let logURL = root.appendingPathComponent(VaultActivityFile.path.value)
            let original = try Data(contentsOf: logURL)
            let log = try VaultActivityLog(bytes: original)
            func marking(_ path: VaultPath) throws -> Data {
                let bytes = try Data(contentsOf: root.appendingPathComponent(path.value))
                let note = try NoteDocument(path: path, bytes: bytes)
                let id = try #require(note.metadata.id)
                return try log.appending(.init(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id)))
            }
            func visible() throws -> Set<VaultPath> {
                let facts = try index.relationshipEvidence(around: source, limit: 10, maxBytes: 8192)
                return Set(facts.links.map(\.from))
            }
            let holdingTalk = try marking(talk)
            let holdingMethods = try marking(methods)
            #expect(holdingTalk.count == holdingMethods.count)
            #expect(try visible() == [talk, methods])
            try holdingTalk.write(to: logURL)
            #expect(try visible() == [methods])
            #expect(throws: EvidenceError.unavailable) { try index.relatedNotes(to: talk, limit: 5) }
            try holdingMethods.write(to: logURL)
            #expect(try visible() == [talk])
            #expect(throws: EvidenceError.unavailable) { try index.relatedNotes(to: methods, limit: 5) }
            try Data(holdingMethods.dropLast()).write(to: logURL)
            #expect(throws: VaultConventionError.invalidActivityLog) { try visible() }
            try original.write(to: logURL)
            #expect(try visible() == [talk, methods])
            try Data().write(to: logURL)
            #expect(try visible().isEmpty)
        }
    }

    @Test func indexedPDFCountsPreservePathsAndJudgmentsFollowTheWrittenDirection() throws {
        try DisposableVaultFixture.withCopy { root in
            let bytes = try Data(contentsOf: root.appending(path: source.value))
            try bytes.write(to: root.appending(path: "Sources/Copy.pdf"))
            let links = "[one](Sources/Copy.pdf#page=1) [two](Sources/Field%20Reading%20Notes.pdf#page=2)"
            try Data(links.utf8).write(to: root.appending(path: idea.value))
            let index = try VaultIndex(root: root)
            _ = try index.refreshNotes()
            func counts() throws -> RelationshipEvidence.Count {
                let summary = try index.relationshipEvidence(around: idea, kinds: [.citation], limit: 0, maxBytes: 1024)
                return try #require(summary.counts.first)
            }
            let pending = try counts()
            #expect(pending.distinctIndexedPDFs == 0 && pending.unindexedPDFPaths == 2)
            try index.finishPDFIndex()
            let current = try counts()
            #expect(current.links == 2 && current.distinctNeighbors == 2)
            #expect(current.distinctIndexedPDFs == 1 && current.unindexedPDFPaths == 0)

            let graph = try index.graph()
            _ = try OwnerJudgments.apply(root: root, from: #require(graph.node(at: idea)),
                                         to: #require(graph.node(at: checklist)), kind: .contradicts)
            try index.refresh()
            func exported(_ path: VaultPath) throws -> EvidenceLink.Judgment {
                let facts = try index.relationshipEvidence(around: path, kinds: [.contradicts], limit: 1, maxBytes: 1024)
                let data = try facts.json()
                let decoded = try JSONDecoder().decode(RelationshipEvidence.self, from: data)
                let detail = try #require(decoded.details.first)
                #expect(detail.edge.from == idea && detail.edge.to == checklist)
                return try #require(detail.judgment)
            }
            let judgment = try exported(idea)
            #expect(judgment.author == "owner" && judgment.ownerConfirmed && judgment.targetScope == "note")
            #expect(try exported(checklist) == judgment)
            try Data("Different wording".utf8).write(to: root.appending(path: checklist.value))
            #expect(throws: EvidenceError.stale) { try exported(idea) }
            try index.refresh()
            let stale = try exported(idea)
            #expect(stale.standing == .stale && !stale.ownerConfirmed && stale.targetScope == nil)
        }
    }

    @Test func byteBoundedReadKeepsTheExactPrefixThroughEscapedAndMultibytePaths() throws {
        try DisposableVaultFixture.withCopy { root in
            let hub = VaultPath("Wörter und „Zitate“.md")!
            var text = ""
            for n in 0..<32 {
                let target = VaultPath("Weg \"\(n)\" 🗺️.md")!
                try Data("Map".utf8).write(to: root.appendingPathComponent(target.value))
                text += "[Karte](\(target.relativeLink(from: hub, fragment: "Aussicht-\(n)")))\n"
            }
            try Data(text.utf8).write(to: root.appendingPathComponent(hub.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            func export(_ budget: Int) throws -> RelationshipEvidence {
                try index.relationshipEvidence(around: hub, limit: Int.max, maxBytes: budget)
            }
            let all = try export(Int.max)
            #expect(all.links.count == 32)
            for count in [1, 2, 8, 22, 23, 31, 32] {
                let expected = try index.relationshipEvidence(around: hub, limit: count, maxBytes: Int.max)
                let bytes = try expected.json().count
                #expect(try export(bytes) == expected)
                let shorter = try export(bytes - 1)
                #expect(shorter.links == Array(all.links.prefix(count - 1)))
                #expect(shorter.omittedLinks == all.links.count - count + 1)
                #expect(shorter.counts == all.counts)
            }
            #expect(throws: EvidenceError.insufficientBudget) { try export(Int.min) }
        }
    }

    @Test func blindEligibilityPrecedesCountsAndCandidateLimit() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let blind = try writer.capture(source: source, page: 1, quote: "Sentinelword", reason: "Sentinelword",
                                           capturedWith: nil)
            try Data("Sentinelword".utf8).write(to: root.appendingPathComponent(idea.value))
            try Data("Other visible text about Sentinelword".utf8).write(to: root.appendingPathComponent(checklist.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.relatedNotes(to: idea, limit: 1).map(\.path) == [checklist])
            #expect(throws: EvidenceError.unavailable) { try index.relatedNotes(to: blind, limit: 1) }
            #expect(throws: EvidenceError.unavailable) {
                try index.relationshipEvidence(around: blind, limit: 10, maxBytes: 8192)
            }
            let facts = try index.relationshipEvidence(around: source, limit: 10, maxBytes: 8192)
            #expect(Set(facts.links.map(\.from)) == [talk, methods])
            #expect(facts.counts.map(\.links) == [2])
            #expect(facts.omittedLinks == 0)
            #expect(try index.search("Sentinelword").contains { $0.path == blind })
        }
    }
}
