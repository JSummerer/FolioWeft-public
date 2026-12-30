import Foundation
import Testing
@testable import FolioWeftCore

struct WebDiscoveryTests {
    private let address = "https://research.example.org/guides/intake?draft=7#overview"
    private let reference = VaultPath("Reference.md")!

    @Test func aCapturedAddressFindsTheSameDestinationAcrossDifferentLabels() throws {
        try DisposableVaultFixture.withCopy { root in
            let anchor = try VaultWriter(root: root).captureText(address, capturedWith: nil)
            try write("[Reading list](\(address))", at: reference, in: root)
            let nonmatches = [
                "https://research.example.org/news",
                "http://research.example.org/guides/intake?draft=7#overview",
                "https://Research.example.org/guides/intake?draft=7#overview",
                "https://research.example.org/guides/Intake?draft=7#overview",
                "https://research.example.org/guides/intake?draft=8#overview",
                "https://research.example.org/guides/intake?draft=7#appendix",
                "```text\n\(address)\n```",
                "~~~md\n[Illustration](\(address))\n~~~",
                "    \(address)",
                "`[Sample](\(address))`",
                "[Handbook][ref]\n\n[ref]: \(address)",
                "Read \(address) for details.",
            ]
            for (offset, body) in nonmatches.enumerated() {
                try write(body, at: VaultPath("Other \(offset).md")!, in: root)
            }
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let matches = try index.relatedNotes(to: anchor, limit: 20)
            #expect(matches.map(\.path) == [reference])
            #expect(matches.map(\.basis) == [.sameWebAddress])
            #expect(matches.map(\.excerpt) == [""])
            let reverse = try #require(index.relatedNotes(to: reference, limit: 1).first)
            #expect(reverse.path == anchor && reverse.basis == .sameWebAddress)
        }
    }

    @Test func credentialBearingDestinationsAreExcludedInBothDirections() throws {
        try DisposableVaultFixture.withCopy { root in
            let anchor = VaultPath("Bookmark.md")!
            let lookalike = "https://research.example.org@archive.example.net/guides/intake?draft=7#overview"
            try write("[Archived copy](\(lookalike))", at: anchor, in: root)
            try write("[Intake handbook](<\(lookalike)>)", at: reference, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.relatedNotes(to: anchor, limit: 5).allSatisfy { $0.basis != .sameWebAddress })
            #expect(try index.relatedNotes(to: reference, limit: 5).allSatisfy { $0.basis != .sameWebAddress })
        }
    }

    @Test func aBareAddressIsSearchableButDoesNotSupplyWordsOrExcerpts() throws {
        try DisposableVaultFixture.withCopy { root in
            let anchor = VaultPath("Question.md")!
            let unrelated = VaultPath("Different.md")!
            let privateAddress = "https://magnetometer:DEMO-ONLY@abc.example/notes"
            try write("Magnetometer", at: anchor, in: root)
            try write("Magnetometer calibration\n\(privateAddress)", at: reference, in: root)
            try write(privateAddress, at: unrelated, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let words = try index.relatedNotes(to: anchor, limit: 3)
            #expect(words.map(\.path) == [reference])
            #expect(words.first?.excerpt.contains("DEMO") == false)
            #expect(try index.relatedNotes(to: unrelated, limit: 3).isEmpty)
            #expect(try index.search("DEMO").contains { $0.path == unrelated })
        }
    }

    @Test func exactDestinationOutranksWordsAndProducesOneReviewableSuggestion() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let anchor = try writer.captureText("\(address)\n\nCalibrating a magnetometer", capturedWith: nil)
            let words = VaultPath("Calibration log.md")!
            try write("Calibrating a magnetometer.", at: words, in: root)
            let link = "[Magnetometer](<\(address)> \"Reference guide\")"
            try write("\(link)\n\n\(link)", at: reference, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let before = try index.edges()
            let bytes = try Data(contentsOf: root.appendingPathComponent(anchor.value))
            let match = try #require(index.relatedNotes(to: anchor, limit: 1).first)
            #expect(match.path == reference && match.basis == .sameWebAddress)
            let matches = try index.relatedNotes(to: anchor, limit: 5)
            #expect(matches.map(\.path) == [reference, words])
            #expect(matches.map(\.basis) == [.sameWebAddress, .matchingWords])

            let note = try NoteDocument(path: anchor, bytes: bytes)
            let draft = try index.draftLink(to: match, in: note)
            #expect(try Data(contentsOf: root.appendingPathComponent(anchor.value)) == bytes)
            #expect(try index.edges() == before)
            try writer.saveMarkdown(at: anchor, text: draft, expected: bytes)
            try index.refresh()
            let edge = try #require(index.connections(of: anchor).first?.edge)
            #expect(edge.kind == .ordinary && edge.origin == .markdown && edge.to == reference)
            #expect(try index.relatedNotes(to: anchor, limit: 5).map(\.path) == [words])
            #expect(try index.relatedNotes(to: reference, limit: 5).allSatisfy { $0.path != anchor })
        }
    }

    @Test func aCommonURLLeavesRoomForADistinctWordMatchAtEveryLimitAboveOne() throws {
        try DisposableVaultFixture.withCopy { root in
            let anchor = try VaultWriter(root: root).captureText("Urban nighttime cooling\n\(address)", capturedWith: nil)
            let peers = (1...6).map { VaultPath("Handbook \($0).md")! }
            for peer in peers {
                // Even a strong word match beyond the first page belongs to the address set.
                let label = peer == peers.last ? "Urban nighttime cooling" : "Handbook"
                try write("[\(label)](\(address))", at: peer, in: root)
            }
            try write("Nighttime cooling from trees.", at: reference, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let all = try index.relatedNotes(to: anchor, limit: 20)
            #expect(all.map(\.path) == [peers[0], reference] + Array(peers.dropFirst()))
            #expect(all.filter { $0.basis == .matchingWords }.map(\.path) == [reference])
            for limit in 0...all.count {
                #expect(try index.relatedNotes(to: anchor, limit: limit) == Array(all.prefix(limit)))
            }
            try write("Unrelated diagrams.", at: reference, in: root)
            try index.refresh()
            #expect(try index.relatedNotes(to: anchor, limit: 5).map(\.path) == Array(peers.prefix(5)))
        }
    }

    @Test func anOrdinaryAddressPreviewDoesNotReadTheWholeComparisonWindow() throws {
        try DisposableVaultFixture.withCopy { root in
            let anchor = try VaultWriter(root: root).captureText(address, capturedWith: nil)
            let peers = (1...7).map { VaultPath("Peer \($0).md")! }
            for peer in peers { try write(address, at: peer, in: root) }
            let index = try VaultIndex(root: root)
            try index.rebuild()
            try write("Changed after indexing", at: peers[6], in: root)
            let batch = try index.wordBatch(to: anchor, focus: nil, limit: 5, maxBytes: 16_384)
            #expect(batch.evidence.matches.map(\.path) == Array(peers.prefix(5)))
            #expect(batch.pool.map(\.path) == Array(peers.prefix(6)))
            #expect(batch.evidence.hasMoreCandidates)
            #expect(throws: EvidenceError.stale) {
                try index.comparisonBatches(to: anchor, focus: nil, input: .wording("hydrograph"),
                                            mode: .combined, limit: 5, maxBytes: 16_384)
            }
        }
    }

    @Test func currentAddressesReplaceOldAddressesOnRefreshAndRebuild() throws {
        try DisposableVaultFixture.withCopy { root in
            let anchor = try VaultWriter(root: root).captureText(address, capturedWith: nil)
            try write("<\(address)>", at: reference, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let original = try index.relatedNotes(to: anchor, limit: 1)
            #expect(original.map(\.path) == [reference])
            #expect(original.map(\.basis) == [.sameWebAddress])

            let changed = "http://research.example.org/guides/intake@archive?draft=7#other"
            try write("<\(changed)>", at: reference, in: root)
            try index.refresh()
            #expect(try index.relatedNotes(to: anchor, limit: 1).isEmpty)
            let newAnchor = try VaultWriter(root: root).captureText(changed, capturedWith: nil)
            try index.refresh()
            let updated = try index.relatedNotes(to: newAnchor, limit: 1)
            #expect(updated.map(\.path) == [reference])
            #expect(updated.map(\.basis) == [.sameWebAddress])
            try index.rebuild()
            #expect(try index.relatedNotes(to: anchor, limit: 1).isEmpty)
            #expect(try index.relatedNotes(to: newAnchor, limit: 1) == updated)
        }
    }

    @Test func aWebReferenceFollowsAMoveAndUndoWithoutNormalizingURLBytes() throws {
        try DisposableVaultFixture.withCopy { root in
            let link = "https://example.org/caf\u{e9}"
            let other = "https://example.org/cafe\u{301}"
            let anchor = try VaultWriter(root: root).captureText(link, capturedWith: nil)
            try write("[Link](\(link))", at: reference, in: root)
            try write(other, at: VaultPath("Other.md")!, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let matches = try index.relatedNotes(to: anchor, limit: 3)
            #expect(matches.map(\.path) == [reference])
            let moves = try VaultMoves(index: index)
            let newPath = try moves.move(reference, to: VaultPath("Thesis")!)
            try index.refresh()
            let moved = try index.relatedNotes(to: anchor, limit: 3)
            #expect(moved.map(\.path) == [newPath])
            let receipt = try #require(moves.recentActivity().first)
            try moves.undo(receipt.id)
            try index.refresh()
            let restored = try index.relatedNotes(to: anchor, limit: 3)
            #expect(restored.map(\.path) == [reference])
            try index.rebuild()
            #expect(try index.relatedNotes(to: anchor, limit: 3) == restored)
        }
    }

    @Test func heldCapturesDoNotFillTheExactAddressCandidateLimit() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let source = VaultPath("Sources/Field Reading Notes.pdf")!
            let held = try writer.capture(source: source, page: 1, quote: "A sample observation.", reason: "",
                                          capturedWith: nil)
            let bytes = try Data(contentsOf: root.appendingPathComponent(held.value))
            let note = try NoteDocument(path: held, bytes: bytes)
            let id = try #require(note.metadata.id)
            let edited = String(decoding: bytes, as: UTF8.self) + "\n\(address)\n"
            try writer.saveMarkdown(at: held, text: edited, expected: bytes)
            let anchor = try writer.captureText(address, capturedWith: nil)
            try write("[Library](\(address))", at: reference, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let before = try index.relatedNotes(to: anchor, limit: 1)
            #expect(before.map(\.path) == [held])
            #expect(before.map(\.basis) == [.sameWebAddress])

            let logURL = root.appendingPathComponent(VaultActivityFile.path.value)
            let log = try VaultActivityLog(bytes: Data(contentsOf: logURL))
            let marked = try log.appending(.init(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id)))
            try marked.write(to: logURL, options: .atomic)
            let matches = try index.relatedNotes(to: anchor, limit: 1)
            #expect(matches.map(\.path) == [reference])
            #expect(matches.map(\.basis) == [.sameWebAddress])
            #expect(throws: EvidenceError.unavailable) {
                try index.relatedNotes(to: held, limit: 1)
            }
        }
    }

    private func write(_ body: String, at path: VaultPath, in root: URL) throws {
        try Data(body.utf8).write(to: root.appendingPathComponent(path.value), options: .atomic)
    }
}
