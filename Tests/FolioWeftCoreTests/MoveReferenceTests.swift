import Foundation
import Testing
@testable import FolioWeftCore

struct MoveReferenceTests {
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let note = VaultPath("Inbox/Report.md")!
    private let folder = VaultPath("Projects/Talk")!

    private func write(_ text: String, to path: VaultPath, in root: URL) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path.value), options: .atomic)
    }

    private func read(_ path: VaultPath, in root: URL) throws -> NoteDocument {
        try NoteDocument(path: path, bytes: Data(contentsOf: root.appendingPathComponent(path.value)))
    }

    @Test func pdfWikiEditsRetainSpansThroughRenameExternalRelocationMoveAndUndo() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let moves = try VaultMoves(index: index)
            let body = "[[Field Reading Notes.pdf#page=2|intro]]\r\n"
                + "[[ Sources/Field Reading Notes.pdf #page=2|章]]\r\n"
                + "[[../Sources/Field Reading Notes.pdf#page=1&selection=1,2,3,4|sample]]"
            try write("No links yet.", to: note, in: root)
            #expect(throws: VaultMovesError.unsavedLink(note)) {
                try moves.protecting([note: body]).renamePDF(source, to: "New title")
            }
            try write(body, to: note, in: root)
            #expect(try moves.renamePDF(source, to: source.name) == source)
            #expect(throws: VaultMovesError.unsavedLink(note)) {
                try moves.protecting([note: "unsaved deletion"]).renamePDF(source, to: "New title")
            }
            let renamed = try moves.renamePDF(source, to: "New title")
            #expect(try read(note, in: root).markdown == body.replacingOccurrences(of: source.name, with: renamed.name))

            let external = VaultPath("Projects/Water (new).pdf")!
            try FileManager.default.moveItem(at: root.appendingPathComponent(renamed.value),
                                             to: root.appendingPathComponent(external.value))
            #expect(try moves.reconcileSources().isEmpty)
            let expected = body.replacingOccurrences(of: source.value, with: external.value)
                .replacingOccurrences(of: source.name, with: external.name)
            #expect(try read(note, in: root).markdown == expected)
            try index.rebuild()
            #expect(try index.issues(in: note).isEmpty)
            let edges = try index.edges().filter { $0.from == note }
            #expect(edges.count == 2 && edges.allSatisfy { $0.to == external && $0.origin == .wikilink })
            #expect(edges.contains { $0.kind == .citation && $0.page == 2 })
            #expect(edges.contains { $0.kind == .ordinary && $0.fragment == "page=1&selection=1,2,3,4" })
            let references = try index.graph().pdfReferences(to: external)
            #expect(Set(references.links.filter { $0.note.path == note }.compactMap(\.page)) == [1, 2])

            let moved = try moves.move(note, to: folder)
            let document = try read(moved, in: root)
            #expect(document.body.contains("[[../Water (new).pdf#page=1&selection=1,2,3,4|sample]]"))
            let links = document.editorWikiLinks.compactMap { document.editorWikiLink(at: $0.location, files: [external]) }
            #expect(links.compactMap(\.editorPage) == [2, 2, 1])
            try write(document.markdown + "\r\nedited externally", to: moved, in: root)
            let activity = try #require(try moves.recentActivity().first)
            #expect(try moves.undo(activity.id) == note)
            #expect(try read(note, in: root).markdown.hasSuffix(expected + "\r\nedited externally"))
        }
    }

    /// Text that only looks like a link must not hold up a move. A link that would break must.
    @Test func onlyLinksThatWouldBreakStopAMove() throws {
        try DisposableVaultFixture.withCopy { root in
            let note = VaultPath("Projects/Web.md")!, pdf = VaultPath("Sources/Field Reading Notes.pdf")!
            let folder = VaultPath("Thesis/Methods")!
            func write(_ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(note.value)) }
            let vault = try VaultMoves(root: root)
            try write("[web](https://example.org \"see [file](Local.md) [paper](../Sources/Field%20Reading%20Notes.pdf)\")")
            #expect(try vault.move(note, to: folder).parent == folder)
            try write("[web](https://example.org/O'Brien \"see [file](Local.md?raw=1)\")")
            let again = VaultPath("Thesis")!
            #expect(try vault.move(note, to: again).parent == again)
            #expect(try vault.renamePDF(pdf, to: "Renamed").name == "Renamed.pdf")
            for (number, text) in [#"\[paper](../Sources/%.pdf)"#, "Use x] or type ](../Sources/%.pdf)"].enumerated() {
                let name = number == 0 ? "Renamed" : "Renamed \(number)"
                try write(text.replacingOccurrences(of: "%", with: name.replacingOccurrences(of: " ", with: "%20")))
                let renamed = try vault.renamePDF(VaultPath("Sources/\(name).pdf")!, to: "Renamed \(number + 1)")
                #expect(renamed.name == "Renamed \(number + 1).pdf", "\(text)")
            }
            _ = try vault.renamePDF(VaultPath("Sources/Renamed 2.pdf")!, to: "Renamed")

            try write("| [ | [ref] | ](../Sources/Renamed.pdf) |")
            #expect(try vault.renamePDF(VaultPath("Sources/Renamed.pdf")!, to: "O'Brien").name == "O'Brien.pdf")
            // An address from the vault's root is never repaired, so it has to be reported.
            let numbered = VaultPath("Sources/A(1).pdf")!
            try FileManager.default.copyItem(at: root.appendingPathComponent("Sources/O'Brien.pdf"),
                                             to: root.appendingPathComponent(numbered.value))
            for address in ["/Sources/A(1).pdf#page=2", "/Sources/A%281%29.pdf", "</Sources/A(1).pdf>", "/Sources/A%281%29.pdf \"title\""] {
                try write("Before.\n\n[p](\(address)) and [q](//example.org/A(1).pdf)")
                #expect(throws: VaultMovesError.atRiskReferences([.init(path: note, line: 3, kind: "inline link")]), "\(address)") {
                    try vault.renamePDF(numbered, to: "B")
                }
            }
            // Moving the note itself does not change what such an address means.
            let moved = try vault.move(note, to: VaultPath("Projects/Talk")!)
            #expect(try vault.move(moved, to: VaultPath("Projects")!) == note)
            // The text of a link can hold an address of its own.
            for address in ["/Sources/A(1).pdf", "/Sources/A%281%29.pdf", "../Sources/A%281%29.pdf"] {
                try write("[<img src=\"thumb.png\" width=\"100\">](\(address))")
                #expect(throws: VaultMovesError.atRiskReferences([.init(path: note, line: 1, kind: "HTML link")]), "\(address)") {
                    try vault.move(note, to: VaultPath("Projects/Talk")!)
                }
            }
            try write("[![cover](../Sources/O'Brien.pdf)](Index.md)")
            #expect(throws: VaultMovesError.atRiskReferences([.init(path: note, line: 1, kind: "inline link")])) {
                try vault.renamePDF(VaultPath("Sources/O'Brien.pdf")!, to: "Renamed")
            }
        }
    }

    @Test func ambiguousNamesRequireAnExplicitPathAndNewCollisionsKeepBothTargets() throws {
        try DisposableVaultFixture.withCopy { root in
            let duplicate = VaultPath("Projects/Field Reading Notes.pdf")!
            let other = VaultPath("Projects/New title.pdf")!
            for path in [duplicate, other] {
                try FileManager.default.copyItem(at: root.appendingPathComponent(source.value),
                                                 to: root.appendingPathComponent(path.value))
            }
            let moves = try VaultMoves(root: root)
            try write("[[Field Reading Notes.pdf#page=1]]", to: note, in: root)
            #expect(throws: VaultMovesError.atRiskReferences([.init(path: note, line: 1, kind: "ambiguous wikilink")])) {
                try moves.renamePDF(source, to: "New title")
            }
            try write("[[Sources/Field Reading Notes.pdf#page=1]] [[New title.pdf|other]]", to: note, in: root)
            try moves.renamePDF(source, to: "New title")
            #expect(try read(note, in: root).markdown == "[[Sources/New title.pdf#page=1]] [[Projects/New title.pdf|other]]")
        }
    }

    @Test func indexedMoveWarnsOnlyAboutAffectedLinksAndCanRetryWithoutChangingLiterals() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let moves = try VaultMoves(index: index)
            let watcher = VaultPath("Witness.md")!
            let literals = #"""
            ![[Inbox/Unrelated]] [other]: Projects/Report.md
            \![[Inbox/Report]] `![[Inbox/Report]]`
            ```
            ![[Inbox/Report]]
            ```
                ![[Inbox/Report]]
            """#
            let unsupported = #"""
            ---
            related: "[[Inbox/Report]]"
            ---
            ![[Inbox/Report#Intro]]
            [ref]: <Inbox/Report.md> "a title"
            | [[Inbox/Report\|name]] |
            <a href="Inbox/Report.md">here</a>
            """#
            try write("Original.", to: note, in: root)
            try write(unsupported + "\n" + literals, to: watcher, in: root)
            try index.rebuild()
            let risks: [ReferenceRisk] = [
                .init(path: watcher, line: 2, kind: "property link"),
                .init(path: watcher, line: 4, kind: "embed"),
                .init(path: watcher, line: 5, kind: "reference definition"),
                .init(path: watcher, line: 6, kind: "table link"),
                .init(path: watcher, line: 7, kind: "HTML link"),
            ]
            #expect(throws: VaultMovesError.atRiskReferences(risks)) { try moves.move(note, to: folder) }
            #expect(try moves.recentActivity().isEmpty)
            #expect(try read(note, in: root).markdown == "Original.")
            #expect(try read(watcher, in: root).markdown == unsupported + "\n" + literals)
            try write(literals, to: watcher, in: root)
            let moved = try moves.move(note, to: folder)
            #expect(try read(watcher, in: root).markdown == literals)
            let activity = try #require(try moves.recentActivity().first)
            let changed = try read(moved, in: root).markdown + "\n![[../../Inbox/Local.png]]"
            try write(changed, to: moved, in: root)
            #expect(throws: VaultMovesError.self) { try moves.undo(activity.id) }
            #expect(try read(moved, in: root).markdown == changed)
        }
    }

    @Test func blockedExternalRepairKeepsTheCatalogAndOtherCitationsForRetry() throws {
        try DisposableVaultFixture.withCopy { root in
            let moves = try VaultMoves(root: root)
            let catalog = root.appendingPathComponent(".folioweft/sources.json")
            let before = try Data(contentsOf: catalog)
            let link = "![[Field Reading Notes.pdf#page=2]]"
            try write(link, to: note, in: root)
            let risk = VaultMovesError.atRiskReferences([.init(path: note, line: 1, kind: "embed")])
            #expect(throws: risk) { try moves.renamePDF(source, to: "New") }
            let external = VaultPath("Sources/New.pdf")!
            try FileManager.default.moveItem(at: root.appendingPathComponent(source.value),
                                             to: root.appendingPathComponent(external.value))
            #expect(throws: risk) { try moves.reconcileSources() }
            #expect(try Data(contentsOf: catalog) == before)
            let capture = VaultPath("Inbox/A recognizable observation.md")!
            #expect(try read(capture, in: root).primaryCitation?.target == source)
            try write(String(link.dropFirst()), to: note, in: root)
            #expect(try moves.reconcileSources().isEmpty)
            #expect(try read(note, in: root).markdown == "[[New.pdf#page=2]]")
            #expect(try read(capture, in: root).primaryCitation?.target == external)
        }
    }

    @Test func malformedDeclarationsAreReportedUntilCorrectedWithoutCreatingAssertions() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let valid = "reasoning:\n  - supports: Reading checklist.md\n"
            let invalid = "---\n" + valid + valid + "folioweft_concept:\n  label: incomplete\n---\n"
            try write(invalid, to: note, in: root)
            try index.rebuild()
            #expect(try index.issues(in: note).map(\.reason) == [.malformedConcept, .malformedReasoning])
            #expect(try !index.edges().contains { $0.from == note })
            #expect(try read(note, in: root).markdown == invalid)
            try write("---\n" + valid + "  - unknown: Reading checklist.md\n---", to: note, in: root)
            try index.refresh()
            #expect(try index.issues(in: note).map(\.reason) == [.malformedReasoning])
            #expect(try index.edges().filter { $0.from == note }.map(\.kind) == [.supports])
            try write("---\n" + valid + "other:\n  folioweft_concept: unrelated\n---", to: note, in: root)
            try index.refresh()
            #expect(try index.issues(in: note).isEmpty)
        }
    }
}
