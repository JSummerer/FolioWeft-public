import Foundation
import Testing
@testable import FolioWeftCore

struct NoteRelationshipTests {
    @Test func resolvesOnlyUniqueNoteTargetsAndLeavesLiteralMarkupAlone() throws {
        let source = VaultPath("Folder/Origin.md")!
        let target = VaultPath("Folder/Target.md")!
        let twins = [VaultPath("Folder/Twin.md")!, VaultPath("Other/Twin.md")!]
        let mixedCaseExtension = VaultPath("Folder/Upper.MD")!
        let markdown = #"""
        ---
        captured_with: Folder/Twin.md
        unrelated: "[[Folder/Twin]]"
        reasoning: # owner's only asserted reasoning
          - supports: "Folder/Target.md" # keep the annotation
          - unknown:
              - contradicts: Folder/Twin.md
          - contradicts: 'Other/Twin.md'
          - supports: Folder/Twin.md
            contradicts: Other/Twin.md
          - supports: Missing.md
          - supports: Sources/Leaf.pdf
        ---
        [[Target#First heading|display]] [[./Twin.md]] [[Folder/Twin]] [[Twin]] [[#^local]]
        [[Other/Twin.md]] [[../Other/Twin]] [[Missing]] [[target]] [[Upper]]
        ![[Folder/Target]] \[[Folder/Target]] `[[Folder/Target]]`
        code span ``spans a line
        [[Folder/Target]]`` and [cite](../Sources/Leaf.pdf#page=1 "[[Folder/Target]]")

            [[Folder/Target]]

        ~~~markdown
        [[Folder/Target]]
        ~~~

        - ```markdown
          [[Folder/Target]]
          ```
        """#
        let pdf = VaultPath("Sources/Leaf.pdf")!
        let resolver = NoteRelationshipResolver(notePaths: Set([source, target, pdf, mixedCaseExtension] + twins))
        let note = try NoteDocument(path: source, bytes: Data(markdown.utf8))
        let references = resolver.references(in: note)
        let wiki = references.filter { $0.origin == .wikilink }
        #expect(wiki.map(\.target) == [target, twins[0], twins[0], nil, source, twins[1], twins[1], nil, nil, mixedCaseExtension])
        #expect(wiki.map(\.destination) == ["Target", "./Twin.md", "Folder/Twin", "Twin", "", "Other/Twin.md",
                                           "../Other/Twin", "Missing", "target", "Upper"])
        #expect(wiki.map(\.fragment).compactMap { $0 } == ["First heading", "^local"])
        #expect(wiki.filter(\.ambiguous).map(\.destination) == ["Twin"])
        #expect(wiki.allSatisfy { $0.kind == .ordinary })
        let reasoning = references.filter { $0.origin == .frontMatter }
        #expect(reasoning.map(\.target) == [target, twins[1], nil, nil])
        #expect(reasoning.map(\.kind) == [.supports, .contradicts, .supports, .supports])
        #expect(note.links.map(\.target) == [pdf])
        #expect(note.linkSpans.count == 1)
    }

    @Test func explanationProseOmitsActiveDestinationsAndPreservesEscapedQuoteText() {
        let body = #"""
        Compare [[Secret/Target#Detail|the measured result]] with [[Secret/Other]].

        > Quoted [[Secret/Quote]] and \[[literal]]. [visible](Secret.md) \[literal\](Kept.md)
        """#
        #expect(NoteDocument.explanationBody(body, path: VaultPath("Card.md")!, isCapture: true) ==
                "Compare the measured result with .")
        #expect(NoteDocument.explanationQuote(body) == "Quoted  and [[literal]]. visible [literal](Kept.md)")
    }

    @Test func moveAndUndoKeepReferencesToTheSameNotesWithoutTouchingOtherBytes() throws {
        try DisposableVaultFixture.withCopy { root in
            let original = VaultPath("Inbox/A recognizable observation.md")!
            let duplicate = VaultPath("Thesis/Methods/A recognizable observation.md")!
            let outline = VaultPath("Projects/Talk/Opening outline.md")!
            let local = VaultPath("Inbox/Local.md")!
            let folder = VaultPath("Projects/Talk")!
            let moves = try VaultMoves(root: root)

            // Even an unreadable Markdown file participates in deciding whether a short name is ambiguous.
            try Data([0xff]).write(to: url(duplicate, in: root))
            try Data("# Local\n".utf8).write(to: url(local, in: root))
            let before = try String(contentsOf: url(original, in: root), encoding: .utf8)
            let links = "\r\n[[./Local#Evidence|nearby]] [[#^self]]\r\n"
            try Data((before + links).utf8).write(to: url(original, in: root))
            let incoming = """
                ---
                captured_with: Inbox/A recognizable observation.md
                reasoning:
                  - supports: 'Inbox/A recognizable observation.md' # comment
                  - contradicts: "Inbox/A recognizable observation.md"
                  - unknown: Inbox/A recognizable observation.md
                opaque:
                  - supports: Inbox/A recognizable observation.md
                ---
                [[Inbox/A recognizable observation #Evidence|keep this]] [[A recognizable observation]]
                `[[Inbox/A recognizable observation]]` [PDF](../../Sources/Field%20Reading%20Notes.pdf#page=2)
                """.replacingOccurrences(of: "\n", with: "\r\n")
            try Data(incoming.utf8).write(to: url(outline, in: root))

            let moved = try moves.move(original, to: folder)
            let filed = try read(moved, in: root)
            let incomingMoved = incoming
                .replacingOccurrences(of: "'Inbox/A recognizable observation.md'", with: "'Projects/Talk/A recognizable observation.md'")
                .replacingOccurrences(of: "\"Inbox/A recognizable observation.md\"", with: "\"Projects/Talk/A recognizable observation.md\"")
                .replacingOccurrences(of: "[[Inbox/A recognizable observation #", with: "[[Projects/Talk/A recognizable observation #")
            #expect(filed.markdown.hasSuffix("\r\n[[../../Inbox/Local#Evidence|nearby]] [[#^self]]\r\n"))
            #expect(filed.primaryCitation?.pdfPage == 1)
            #expect(try read(outline, in: root).markdown == incomingMoved)

            let noteEdit = "\r\nExternal edit: cafe\u{301}\r\n"
            let incomingEdit = "\r\n[[./A recognizable observation.md#Later|new link]]\r\n"
            try Data((filed.markdown + noteEdit).utf8).write(to: url(moved, in: root), options: .atomic)
            try Data((incomingMoved + incomingEdit).utf8).write(to: url(outline, in: root), options: .atomic)
            let activity = try #require(try moves.recentActivity().first)
            #expect(try moves.undo(activity.id) == original)
            #expect(try Data(contentsOf: url(original, in: root)) == Data((before + links + noteEdit).utf8))
            #expect(try Data(contentsOf: url(outline, in: root)) ==
                    Data((incoming + "\r\n[[../../Inbox/A recognizable observation.md#Later|new link]]\r\n").utf8))
            #expect(try Data(contentsOf: url(duplicate, in: root)) == Data([0xff]))
        }
    }

    @Test(arguments: ["Target.md", "'Target.md'", #""Target.md""#])
    func movingAReasoningTargetEscapesUnicodeLineSeparators(quotedDestination: String) throws {
        try DisposableVaultFixture.withCopy { root in
            let target = VaultPath("Target.md")!
            let authored = VaultPath("Assertion.md")!
            let folder = VaultPath("Projects/Owner's\u{2028}work\u{2029}archive")!
            try Data("# A target".utf8).write(to: root.appendingPathComponent(target.value))
            let noteURL = root.appendingPathComponent(authored.value)
            let note = "---\nreasoning:\n  - supports: \(quotedDestination) # keep this\n---\nAn assertion.\n"
            try Data(note.utf8).write(to: noteURL)
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder.value),
                                                    withIntermediateDirectories: false)
            let vault = try VaultMoves(root: root)

            let moved = try vault.move(target, to: folder)
            let document = try NoteDocument(path: authored, bytes: Data(contentsOf: noteURL))
            #expect(document.metadata.reasoning.map(\.target) == [moved])
            #expect(document.markdown.contains(#"  - supports: "Projects/Owner's\u2028work\u2029archive/Target.md" # keep this"#))
            #expect(document.body == "An assertion.\n")
        }
    }

    @Test func copyFromADeletedFolderKeepsRelativeWikiTargetsAndVaultRelativeReasoning() throws {
        try DisposableVaultFixture.withCopy { root in
            let original = VaultPath("Deleted/Draft.md")!
            let markdown = """
                ---
                reasoning:
                  - supports: "Reading checklist.md"
                ---
                [[../Reading checklist#First|checklist]] [[#^local]]
                """
            let copy = try VaultWriter(root: root).copyNote(markdown: markdown, from: original)
            #expect(copy.parent == nil)
            #expect(try read(copy, in: root).markdown == markdown.replacingOccurrences(
                of: "[[../Reading checklist#", with: "[[./Reading checklist#"
            ))
        }
    }

    private func url(_ path: VaultPath, in root: URL) -> URL {
        root.appendingPathComponent(path.value)
    }

    private func read(_ path: VaultPath, in root: URL) throws -> NoteDocument {
        try NoteDocument(path: path, bytes: Data(contentsOf: url(path, in: root)))
    }
}
