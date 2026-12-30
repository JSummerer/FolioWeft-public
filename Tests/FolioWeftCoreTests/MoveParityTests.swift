import Foundation
import Testing
@testable import FolioWeftCore

struct MoveParityTests {
    private let original = VaultPath("Inbox/Signal.md")!
    private let moved = VaultPath("Projects/Talk/Signal.md")!
    private let reciprocal = VaultPath("Inbox/Reciprocal.md")!
    private let markdown = VaultPath("Projects/Markdown witness.md")!
    private let wiki = VaultPath("Projects/Wiki witness.md")!
    private let reasoning = VaultPath("Projects/Reasoning witness.md")!
    private let normalized = VaultPath("Projects/Normalized witness.md")!
    private let future = VaultPath("Projects/Future witness.md")!
    private let unrelated = VaultPath("Projects/Unrelated.md")!
    private let unreadable = VaultPath("Thesis/Methods/Echo.md")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let noteID = UUID(uuidString: "4B8BAB9A-8865-44BB-B2B9-F5BCDEDD596F")!

    @Test func indexedMoveAndUndoMatchFullScanAndFullRebuild() throws {
        try DisposableVaultFixture.withCopy { indexedRoot in
            try DisposableVaultFixture.withCopy { scanRoot in
                try populate(indexedRoot)
                try populate(scanRoot)
                let initialNotes = try noteBytes(in: indexedRoot)
                let files = try VaultTransaction(root: indexedRoot)
                let caseAlias = VaultPath("inbox/signal.md")!
                let aliasResolves = try files.resolvedPath(at: caseAlias) == original
                let index = try VaultIndex(root: indexedRoot)
                let rebuilt = try VaultIndex(root: scanRoot)
                try index.rebuild()
                try rebuilt.rebuild()
                try expectSameIndex(index, rebuilt)
                #expect(try index.search("Quasar lattice").map(\.path) == [original])
                #expect(try index.issues(in: future).contains { $0.reason == .missing })

                let inputs = try #require(try index.moveInputs(for: original, to: moved, in: files.inventory()))
                let affected: Set<VaultPath> = [original, reciprocal, markdown, wiki, reasoning, normalized, future]
                #expect(inputs.isSuperset(of: affected))
                #expect(!inputs.contains(unrelated) && !inputs.contains(unreadable))
                let indexedMoves = try VaultMoves(index: index)
                let fullScanMoves = try VaultMoves(root: scanRoot)
                let folder = try #require(moved.parent)
                #expect(try indexedMoves.move(original, to: folder) == moved)
                #expect(try fullScanMoves.move(original, to: folder) == moved)
                let filed = try noteBytes(in: indexedRoot)
                #expect(filed == (try noteBytes(in: scanRoot)))
                #expect(filed[original] == nil && filed[moved] != nil)
                #expect(filed[future] == initialNotes[future])
                #expect(filed[unrelated] == initialNotes[unrelated])
                #expect(filed[unreadable] == initialNotes[unreadable])

                try index.refresh()
                try rebuilt.rebuild()
                try expectSameIndex(index, rebuilt)
                let edges = try index.edges()
                #expect(edges.contains { $0.from == moved && $0.to == moved && $0.fragment == "^local" })
                #expect(edges.contains { $0.from == moved && $0.to == reciprocal && $0.fragment == "Back" })
                #expect(edges.contains { $0.from == reciprocal && $0.to == moved && $0.fragment == "Peer" })
                #expect(edges.contains { $0.from == reasoning && $0.to == moved && $0.kind == .supports })
                #expect(edges.contains { $0.from == wiki && $0.to == moved && $0.fragment == "Unique" })
                #expect(edges.contains { $0.from == normalized && $0.to == moved && $0.fragment == "Normalized" })
                #expect(edges.contains { $0.from == markdown && $0.to == moved && $0.fragment == "Case" } == aliasResolves)
                #expect(edges.contains { $0.from == moved && $0.to == source && $0.page == 2 })
                #expect(edges.contains { $0.from == future && $0.to == moved && $0.fragment == "Pending" })
                #expect(try index.issues(in: future).isEmpty)
                #expect(try index.search("Quasar lattice").map(\.path).contains(future))
                #expect(Set(try index.issues(in: unrelated).map(\.reason)) == [.ambiguous, .missing, .unreadableTarget])
                #expect(try index.skippedNotes() == [unreadable])

                let move = VaultMove(noteID: noteID, from: original, to: moved)
                let indexedActivity = try #require(try indexedMoves.recentActivity().first)
                let scannedActivity = try #require(try fullScanMoves.recentActivity().first)
                #expect(indexedActivity.event == .move(move))
                #expect(scannedActivity.event == .move(move))
                let undoInputs = try #require(try index.moveInputs(for: moved, to: original, undoing: noteID, in: files.inventory()))
                #expect(undoInputs.contains(future) && !undoInputs.contains(unrelated))
                #expect(try indexedMoves.undo(indexedActivity.id) == original)
                #expect(try fullScanMoves.undo(scannedActivity.id) == original)
                let restored = try noteBytes(in: indexedRoot)
                #expect(restored == (try noteBytes(in: scanRoot)))
                #expect(restored[moved] == nil && restored[original] != nil)
                #expect(restored[unrelated] == initialNotes[unrelated])
                #expect(restored[unreadable] == initialNotes[unreadable])

                try index.refresh()
                try rebuilt.rebuild()
                try expectSameIndex(index, rebuilt)
                #expect(try index.search("Quasar lattice").map(\.path) == [original])
                #expect(try index.edges().contains { $0.from == future && $0.to == original && $0.fragment == "Pending" })
            }
        }
    }

    /// "Unrecorded" and "Reciprocal" are names that other notes already link to.
    @Test(arguments: ["Station", "Unrecorded", "Plan"])
    func indexedRenameAndUndoMatchFullScanAndFullRebuild(_ name: String) throws {
        let renamed = VaultPath("Inbox/\(name).md")!
        let plan = VaultPath("Projects/Plan.md")!, planner = VaultPath("Thesis/Planner.md")!
        try DisposableVaultFixture.withCopy { indexedRoot in
            try DisposableVaultFixture.withCopy { scanRoot in
                for root in [indexedRoot, scanRoot] {
                    try populate(root)
                    try Data("# The plan".utf8).write(to: root.appendingPathComponent(plan.value))
                    try Data("# Planner\n[[Plan]] [[Plan#Steps|steps]]".utf8).write(to: root.appendingPathComponent(planner.value))
                }
                let index = try VaultIndex(root: indexedRoot), rebuilt = try VaultIndex(root: scanRoot)
                try index.rebuild()
                try rebuilt.rebuild()
                let before = try noteBytes(in: indexedRoot)
                let indexedMoves = try VaultMoves(index: index), fullScanMoves = try VaultMoves(root: scanRoot)
                #expect(try indexedMoves.renameNote(original, to: name) == renamed)
                #expect(try fullScanMoves.renameNote(original, to: name + ".md") == renamed)
                let after = try noteBytes(in: indexedRoot)
                #expect(after == (try noteBytes(in: scanRoot)))
                #expect(after[original] == nil && after[renamed] != nil)
                let links = try #require(after[wiki].flatMap { String(data: $0, encoding: .utf8) })
                #expect(links == (name == "Plan"
                    ? "# Wiki links\n[[Inbox/Plan#Unique|short alias]] [[Inbox/Plan#Qualified|qualified alias]]"
                    : "# Wiki links\n[[\(name)#Unique|short alias]] [[Inbox/\(name)#Qualified|qualified alias]]"))
                // A second note with that name must not take over links meant for the first.
                #expect(after[planner] == (name == "Plan"
                    ? Data("# Planner\n[[Projects/Plan]] [[Projects/Plan#Steps|steps]]".utf8) : before[planner]))
                try index.refresh()
                try rebuilt.rebuild()
                try expectSameIndex(index, rebuilt)
                #expect(try index.edges().contains { $0.from == unrelated && $0.to == renamed } == (name == "Unrecorded"))
                #expect(try index.edges().contains { $0.from == planner && $0.to == plan })

                let indexed = try #require(try indexedMoves.recentActivity().first)
                let scanned = try #require(try fullScanMoves.recentActivity().first)
                #expect(indexed.event == .move(VaultMove(noteID: noteID, from: original, to: renamed)))
                #expect(try indexedMoves.undo(indexed.id) == original)
                #expect(try fullScanMoves.undo(scanned.id) == original)
                let restored = try noteBytes(in: indexedRoot)
                #expect(restored == (try noteBytes(in: scanRoot)))
                #expect(Set(restored.keys) == Set(before.keys))
                try index.refresh()
                try rebuilt.rebuild()
                try expectSameIndex(index, rebuilt)
            }
        }
    }

    /// Nobody rewrites links after a rename in Finder. They go missing, or find another note.
    @Test(arguments: [("Inbox/Signal.md", "Inbox/Station.md"), ("Projects/Echo.md", "Projects/Unrecorded.md"),
                      ("Projects/Double.md", "Thesis/Single.md"),
                      // The letter before the dot joins it, so the last three characters are not ".md".
                      ("Projects/Aൎ.md", "Projects/B.md"), ("Inbox/Signal.md", "Inbox/Aൎ.md")])
    func aFinderRenameRefreshesLikeAFullRebuild(from: String, to: String) throws {
        try DisposableVaultFixture.withCopy { root in
            try populate(root)
            try Data("# Links\n[[Double]] [one](../Projects/Double.md) [two](../Projects/Aൎ.md)".utf8)
                .write(to: root.appendingPathComponent("Thesis/Doubles.md"))
            try Data("# Joined".utf8).write(to: root.appendingPathComponent("Projects/Aൎ.md"))
            for folder in ["Projects", "Inbox"] {
                try Data("# Double in \(folder)".utf8).write(to: root.appendingPathComponent("\(folder)/Double.md"))
            }
            let index = try VaultIndex(root: root)
            try index.rebuild()
            try FileManager.default.moveItem(at: root.appendingPathComponent(from), to: root.appendingPathComponent(to))
            try index.refresh()
            let nodes = try index.nodes(), edges = try index.edges(), issues = try index.issues()
            let found = try index.search("Quasar lattice")
            try index.rebuild()
            #expect(try index.nodes() == nodes)
            #expect(try index.edges() == edges)
            #expect(try index.issues() == issues)
            #expect(try index.search("Quasar lattice") == found)
        }
    }

    private func populate(_ root: URL) throws {
        let notes: [VaultPath: String] = [
            original: """
                ---
                id: \(noteID.uuidString.lowercased())
                reasoning:
                  - supports: Inbox/Reciprocal.md
                ---
                # Quasar lattice
                [[#^local]] [[Inbox/Signal#Self|self alias]]
                [[./Reciprocal|ally]] [reciprocal](./Reciprocal.md#Back)
                [source](../Sources/Field%20Reading%20Notes.pdf#page=2)
                """.replacingOccurrences(of: "\n", with: "\r\n"),
            reciprocal: "# Reciprocity\n[[./Signal#Peer|short]]",
            markdown: "# Markdown links\n[exact](../Inbox/Signal.md#Exact) [case alias](../inbox/signal.md#Case)",
            wiki: "# Wiki links\n[[Signal#Unique|short alias]] [[Inbox/Signal#Qualified|qualified alias]]",
            reasoning: "---\nreasoning:\n  - supports: 'Inbox/Signal.md' # keep this\n---\n# Owner reasoning",
            normalized: "# Normalized links\n[[../Inbox/unused/../Signal/.#Normalized|relative alias]]",
            future: "---\ncaptured_with: Projects/Talk/Signal.md\n---\n# Future links\n[prospective](Talk/Signal.md#Pending)",
            unrelated: "# Literal and unresolved\n`[[Inbox/Signal]]` [[Echo]] [[Unrecorded]]"
                + " [opaque](../Thesis/Methods/Echo.md)",
            VaultPath("Projects/Echo.md")!: "# A separate echo",
        ]
        for (path, note) in notes {
            try Data(note.utf8).write(to: root.appendingPathComponent(path.value))
        }
        try Data([0xff]).write(to: root.appendingPathComponent(unreadable.value))
    }

    private func noteBytes(in root: URL) throws -> [VaultPath: Data] {
        let files = try VaultTransaction(root: root)
        return try files.inventory().notes.reduce(into: [:]) { bytes, path in
            let content: Data = try #require(try files.read(path))
            bytes[path] = content
        }
    }

    private func expectSameIndex(_ first: VaultIndex, _ second: VaultIndex) throws {
        #expect(try first.nodes() == second.nodes())
        #expect(try first.edges() == second.edges())
        #expect(try first.issues() == second.issues())
        for query in ["", "Quasar lattice", "relative alias", "Field Reading Notes"] {
            #expect(try first.search(query) == second.search(query))
        }
    }
}
