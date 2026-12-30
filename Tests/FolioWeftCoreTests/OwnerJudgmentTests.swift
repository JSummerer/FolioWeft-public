import Foundation
import Testing
@testable import FolioWeftCore

struct OwnerJudgmentTests {
    private let passage = VaultPath("Inbox/A recognizable observation.md")!
    private let claim = VaultPath("Thesis/Methods/Observation protocol.md")!
    private let other = VaultPath("Reading checklist.md")!

    private func write(_ text: String, to path: VaultPath, in root: URL) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path.value), options: .atomic)
    }

    private func graph(_ root: URL) throws -> IndexedGraph {
        let index = try VaultIndex(root: root)
        try index.rebuild()
        return try index.graph()
    }

    private func status(_ from: VaultPath, _ to: VaultPath, in root: URL) throws -> JudgmentStatus {
        let graph = try graph(root)
        let edge = try #require(graph.edges.first { $0.from == from && $0.to == to && $0.origin == .frontMatter })
        let source = try #require(graph.node(at: from))
        let target = try #require(graph.node(at: to))
        return try VaultTransaction(root: root).withStableRead { read in
            try OwnerJudgments(reading: read).status(for: edge, fromRevision: source.revision, toRevision: target.revision)
        }
    }

    @Test func ownerSetIsDirectedScopedAndPortableWithNoCopiedProse() throws {
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let activity = try files.read(VaultActivityFile.path)
            let original = try #require(try files.read(passage))
            let prose = "A private claim 🍂."
            let text = "---\r\ntags: [field]\r\n---\r\n\(prose)\r\n\r\n\(prose)"
            let range = (text as NSString).range(of: prose, options: .backwards)
            try write(text, to: claim, in: root)
            let graph = try graph(root)
            let source = try #require(graph.node(at: passage))
            let target = try #require(graph.node(at: claim))
            let undo = try OwnerJudgments.apply(root: root, from: source, to: target, kind: .supports, claimRange: range)
            let updated = try #require(try files.read(passage))
            #expect(try NoteDocument(path: passage, bytes: updated).metadata.reasoning == [.init(kind: .supports, target: claim)])
            #expect(try status(passage, claim, in: root) == JudgmentStatus(standing: .ownerSet, claimRange: range))
            let reverse = IndexedEdge(from: claim, to: passage, kind: .supports, origin: .frontMatter, page: nil, fragment: nil)
            #expect(try OwnerJudgments(root: root).status(for: reverse, fromRevision: target.revision,
                                                       toRevision: SourceObservation.digest(of: updated)) == .unknown)
            let log = try #require(try files.read(OwnerJudgments.path))
            #expect(!String(decoding: log, as: UTF8.self).contains("private claim"))
            #expect(try files.read(VaultActivityFile.path) == activity)
            try undo.apply(root: root)
            #expect(try files.read(passage) == original)
            #expect(try files.read(OwnerJudgments.path)?.starts(with: log) == true)
            try updated.write(to: root.appendingPathComponent(passage.value))
            #expect(try status(passage, claim, in: root) == .unknown)
            #expect(throws: JudgmentError.self) { try undo.apply(root: root) }
        }
    }

    @Test func importedWordingRequiresConfirmationAndAnEditRequiresAnotherReview() throws {
        try DisposableVaultFixture.withCopy { root in
            let imported = "---\r\ntitle: 'Study'\r\nreasoning: # owner?\r\n    - supports: '\(claim.value)' # old\r\n---\r\nText"
            try write(imported, to: other, in: root)
            let files = try VaultTransaction(root: root)
            #expect(try status(other, claim, in: root) == .unknown)
            #expect(try files.read(OwnerJudgments.path) == nil)
            let before = try graph(root)
            let source = try #require(before.node(at: other))
            let target = try #require(before.node(at: claim))
            let confirmation = try OwnerJudgments.apply(root: root, from: source, to: target, kind: .supports)
            #expect(try files.read(other) == Data(imported.utf8))
            #expect(try status(other, claim, in: root).standing == .confirmed)
            try write("New claim", to: claim, in: root)
            #expect(try status(other, claim, in: root).standing == .stale)
            #expect(throws: VaultTransactionError.conflict(claim)) { try confirmation.apply(root: root) }
            #expect(throws: VaultTransactionError.conflict(claim)) {
                _ = try OwnerJudgments.apply(root: root, from: source, to: target, kind: .contradicts)
            }
            let refreshed = try #require(try graph(root).node(at: claim))
            let review = try OwnerJudgments.apply(root: root, from: source, to: refreshed, kind: .supports)
            #expect(try status(other, claim, in: root).standing == .confirmed)
            let withdrawal = try OwnerJudgments.apply(root: root, from: source, to: refreshed, kind: nil)
            let withdrawn = try #require(try files.read(other))
            #expect(String(decoding: withdrawn, as: UTF8.self) == "---\r\ntitle: 'Study'\r\n # owner?\r\n     # old\r\n---\r\nText")
            try withdrawal.apply(root: root)
            #expect(try status(other, claim, in: root).standing == .confirmed)
            #expect(throws: JudgmentError.self) { try review.apply(root: root) }
            _ = try OwnerJudgments.apply(root: root, from: source, to: refreshed, kind: nil)
            try write(imported, to: other, in: root)
            #expect(try status(other, claim, in: root) == .unknown)
        }
    }

    @Test func aRepairedPDFLinkKeepsProvenanceButCopyingTheNoteDoesNot() throws {
        try DisposableVaultFixture.withCopy { root in
            let view = try graph(root)
            let source = try #require(view.node(at: passage))
            let target = try #require(view.node(at: claim))
            _ = try OwnerJudgments.apply(root: root, from: source, to: target, kind: .supports)
            let pdf = try #require(source.source)
            _ = try VaultMoves(root: root).renamePDF(pdf, to: "Relocated")
            #expect(try status(passage, claim, in: root).standing == .ownerSet)
            let copy = VaultPath("Copy.md")!
            let original = try #require(try VaultTransaction(root: root).read(passage))
            try original.write(to: root.appendingPathComponent(copy.value))
            #expect(try status(copy, claim, in: root) == .unknown)
        }
    }

    @Test func aSecondJudgmentAndMoveRepairsPreserveTheReviewedPairOnly() throws {
        try DisposableVaultFixture.withCopy { root in
            let plain = VaultPath("Inbox/Plain.md")!
            try write("A plain note.", to: plain, in: root)
            let text = "🍃\n\nObservation [nearby](../../Inbox/Plain.md)."
            try write(text, to: claim, in: root)
            let original = try graph(root)
            let target = try #require(original.node(at: claim))
            let prefix = "🍃\n\n".utf16.count
            let range = NSRange(location: prefix, length: text.utf16.count - prefix)
            _ = try OwnerJudgments.apply(root: root, from: #require(original.node(at: plain)), to: target,
                                         kind: .contradicts, claimRange: range)
            let reviewed = try graph(root)
            let source = try #require(reviewed.node(at: plain))
            #expect(source.documentID == nil)
            _ = try OwnerJudgments.apply(root: root, from: source, to: #require(reviewed.node(at: other)), kind: .supports)
            #expect(try status(plain, claim, in: root).claimRange == range)
            let moves = try VaultMoves(root: root)
            let filed = try moves.move(plain, to: VaultPath("Projects/Talk")!)
            let moved = try moves.move(claim, to: VaultPath("Projects")!)
            let carried = try status(filed, moved, in: root)
            #expect(carried.standing == .ownerSet)
            let newRange = try #require(carried.claimRange)
            let saved = try String(contentsOf: root.appendingPathComponent(moved.value), encoding: .utf8)
            #expect((saved as NSString).substring(with: newRange) == "Observation [nearby](Talk/Plain.md).")
            let undoID = try #require(try moves.recentActivity().first?.id)
            #expect(try moves.undo(undoID) == claim)
            #expect(try status(filed, claim, in: root).standing == .ownerSet)
            #expect(try status(filed, other, in: root).standing == .ownerSet)
            let updated = try String(contentsOf: root.appendingPathComponent(filed.value), encoding: .utf8)
            try write(updated + "\nExternal edit", to: filed, in: root)
            let again = try moves.move(filed, to: VaultPath("Thesis")!)
            #expect(try status(again, claim, in: root) == .stale)
            #expect(try status(again, other, in: root) == .stale)
        }
    }

    @Test func refusesConflictingBytesBadScopeAndDamagedHistory() throws {
        try DisposableVaultFixture.withCopy { root in
            let view = try graph(root)
            let from = try #require(view.node(at: passage))
            let to = try #require(view.node(at: claim))
            let files = try VaultTransaction(root: root)
            let initial = try #require(try files.read(passage))
            #expect(throws: JudgmentError.self) {
                _ = try OwnerJudgments.apply(root: root, from: from, to: to, kind: .supports,
                                             claimRange: NSRange(location: NSNotFound, length: 1))
            }
            try write("{", to: OwnerJudgments.path, in: root)
            #expect(throws: JudgmentError.self) {
                _ = try OwnerJudgments.apply(root: root, from: from, to: to, kind: .supports)
            }
            #expect(try files.read(passage) == initial)
            try write("", to: OwnerJudgments.path, in: root)
            let undo = try OwnerJudgments.apply(root: root, from: from, to: to, kind: .supports)
            try write("External edit", to: passage, in: root)
            #expect(throws: VaultTransactionError.conflict(passage)) { try undo.apply(root: root) }
            #expect(throws: VaultTransactionError.conflict(passage)) {
                _ = try OwnerJudgments.apply(root: root, from: from, to: to, kind: .contradicts)
            }
            #expect(try files.read(passage) == Data("External edit".utf8))
        }
    }

    @Test func editsOneListItemWithoutReformattingOtherProperties() throws {
        let original = "\u{FEFF}---\r\ntitle: 'Unchanged'\r\nreasoning:\r\n    - supports: '\(claim.value)' # idea\r\n---\r\n# Title\r\n"
        let note = try NoteDocument(path: passage, bytes: Data(original.utf8))
        let changed = try note.settingJudgment(.contradicts, to: claim)
        #expect(changed == Data(original.replacingOccurrences(of: "supports:", with: "contradicts:").utf8))
        let added = try note.settingJudgment(.supports, to: other)
        let expanded = try NoteDocument(path: passage, bytes: added)
        #expect(expanded.markdown.contains("    - supports: \"Reading checklist.md\"\r\n"))
        #expect(try expanded.settingJudgment(nil, to: other) == Data(original.utf8))
        let plain = Data("\u{FEFF}# Plain\r\n".utf8)
        let set = try NoteDocument(path: passage, bytes: plain).settingJudgment(.supports, to: claim)
        #expect(try NoteDocument(path: passage, bytes: set).settingJudgment(nil, to: claim) == plain)
    }

    @Test(arguments: [
        "reasoning: []", "'reasoning': []", "reasoning:\n  - supports: Target.md\n  - contradicts: Target.md",
        "reasoning:\n  - supports: Target.md\n  - other: Unknown.md", "reasoning:\n  - supports: Paper.pdf",
        "reasoning:\n  - supports: Target.md\nreasoning:\n  - supports: More.md", "<<: *fields",
    ])
    func refusesAmbiguousHeaders(_ header: String) throws {
        let note = try NoteDocument(path: passage, bytes: Data("---\n\(header)\n---\nBody".utf8))
        #expect(throws: JudgmentError.self) { try note.settingJudgment(.supports, to: claim) }
    }
}
