import Foundation
import PDFKit
import Testing
@testable import FolioWeftCore

struct ConventionTests {
    private let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Examples/Reading Vault", isDirectory: true)
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let passage = VaultPath("Inbox/A recognizable observation.md")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let noteID = UUID(uuidString: "299b0bba-5944-407d-bc55-3ca51ca6418a")!

    /// Papers are often called "Smith (2019).pdf". Other editors leave the parentheses as they are.
    @Test func linksMayContainBalancedParentheses() throws {
        func links(_ text: String) throws -> [String] {
            try NoteDocument(path: VaultPath("Notes/One.md")!, bytes: Data(text.utf8)).links.map {
                $0.target.value + ($0.fragment.map { "#" + $0 } ?? "")
            }
        }
        #expect(try links("See [Smith](../Sources/Smith%20(2019).pdf#page=2), then ([Two](Two.md)).")
                == ["Sources/Smith (2019).pdf#page=2", "Notes/Two.md"])
        #expect(try links("[a](A%20(b%20(c)).md) [b](Two.md (title)) [c](Three.md)") == ["Notes/A (b (c)).md", "Notes/Two.md", "Notes/Three.md"])
        #expect(try links("[a](Two(.md) [b](Two).md) [c](Two\\(x\\).md)") == ["Notes/Two"])
        // A broken link never takes the next one with it.
        #expect(try links("([a](A\\(b)[b](Two.md))") == ["Notes/Two.md"])
        #expect(try links("[x](https://a/[b](Two.md))") == ["Notes/Two.md"])
        #expect(try links("[x](One[1].md) [y](\"Two\") [z]( \"Two\")") == ["Notes/One[1].md"])
        let nested = try NoteDocument(path: VaultPath("Notes/One.md")!, bytes: Data("[a](x(1)[[Two]].md)".utf8))
        #expect(nested.links.isEmpty && nested.wikilinks.map(\.destination) == ["Two"])
    }

    @Test func aCitationWithParenthesesOpensItsPageAndSurvivesARename() throws {
        try DisposableVaultFixture.withCopy { root in
            let old = VaultPath("Sources/Field Reading Notes.pdf")!, paper = VaultPath("Sources/Smith (2019).pdf")!
            let note = VaultPath("Projects/Reading.md")!
            try FileManager.default.copyItem(at: root.appendingPathComponent(old.value), to: root.appendingPathComponent(paper.value))
            try Data("[p. 2](../Sources/Smith%20(2019).pdf#page=2)".utf8).write(to: root.appendingPathComponent(note.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.edges().contains { $0.from == note && $0.to == paper && $0.page == 2 })
            #expect(try index.issues(in: note).isEmpty)
            #expect(try VaultMoves(index: index).renamePDF(paper, to: "Smith 2019") == VaultPath("Sources/Smith 2019.pdf"))
            #expect(try String(contentsOf: root.appendingPathComponent(note.value), encoding: .utf8)
                    == "[p. 2](../Sources/Smith%202019.pdf#page=2)")
        }
    }

    @Test func sourceDigestUsesLowercaseSHA256WithLeadingZeroes() {
        #expect(SourceObservation(path: source, bytes: Data("abc".utf8)).sha256
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func exampleCapturesOpenTheirActualPDFPages() throws {
        let samples = [
            (passage, 1, "For my talk", outline),
            (VaultPath("Inbox/The sampling window.md")!, 2, "Might fit my methods chapter",
             VaultPath("Thesis/Methods/Observation protocol.md")!),
        ]
        let catalog = try JSONDecoder().decode(SourceCatalog.self, from: fixtureBytes(".folioweft/sources.json"))
        let record = try #require(catalog.sources.first)
        #expect(catalog.sources.count == 1)
        #expect(record.path == source)
        #expect(record.sha256 == SourceObservation(path: source, bytes: try fixtureBytes(source.value)).sha256)
        let pdf = try #require(PDFDocument(url: fixture.appendingPathComponent(source.value)))
        #expect(pdf.pageCount == 2)

        for (path, page, reason, openedWith) in samples {
            let note = try NoteDocument(path: path, bytes: fixtureBytes(path.value))
            let link = try #require(note.links.first)
            let quote = try #require(note.quote)
            #expect(note.metadata.id != nil)
            #expect(note.metadata.capturedAt != nil)
            #expect(note.metadata.capturedWith == openedWith)
            #expect(note.reason?.hasPrefix(reason) == true)
            #expect(note.links.count == 1)
            #expect(link.target == record.path)
            #expect(link.pdfPage == page)
            #expect(pdf.page(at: page - 1)?.string?.contains(quote) == true)
        }
    }

    @Test func captureWritesUTF8ReasonQuoteAndEncodedOneBasedCitation() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000.125)
        let extracted = "Warum? [a](fake.md) café ı `text`"
        let specialSource = VaultPath("Sources/Fuß #1 (50%).pdf")!
        let note = try NoteDocument(path: passage, bytes: PassageNote(
            id: noteID, capturedAt: at, capturedWith: outline, reason: "Für meinen Vortrag",
            quote: extracted, source: specialSource, page: 12
        ).render(at: passage))

        #expect(note.metadata.id == noteID)
        #expect(note.metadata.capturedAt == at)
        #expect(note.metadata.capturedWith == outline)
        #expect(note.reason == "Für meinen Vortrag")
        #expect(note.quote == extracted)
        #expect(note.links.count == 1)
        #expect(note.links.first?.target == specialSource)
        #expect(note.links.first?.pdfPage == 12)
        #expect(note.markdown.contains("../Sources/Fu%C3%9F%20%231%20%2850%25%29.pdf#page=12"))
        #expect(throws: VaultConventionError.invalidUTF8(passage)) {
            try NoteDocument(path: passage, bytes: Data([0xff]))
        }
        #expect(throws: VaultConventionError.invalidPassage) {
            try PassageNote(
                id: noteID, capturedAt: at, capturedWith: nil, reason: "",
                quote: "", source: specialSource, page: 0
            ).render(at: passage)
        }
    }

    @Test func textlessPageCanBeCapturedWithoutAReason() throws {
        let bytes = try PassageNote(
            id: noteID, capturedAt: .now, capturedWith: nil, reason: "", quote: "", source: source, page: 2
        ).render(at: passage)
        let note = try NoteDocument(path: passage, bytes: bytes)
        #expect(note.reason == nil)
        #expect(note.quote == nil)
        #expect(note.metadata.capturedWith == nil)
        #expect(note.primaryCitation?.pdfPage == 2)
        let updated = try NoteDocument(path: passage, bytes: note.replacingReason(with: "For my talk"))
        #expect(updated.quote == nil)
        #expect(updated.primaryCitation?.pdfPage == 2)
    }

    /// A scanned page has no text to quote. What the owner quotes below its citation is commentary.
    @Test(arguments: ["", "For my talk"], ["> My interpretation", "Some thoughts.\n\n> My interpretation\n> on two lines\n\nMore."])
    func commentaryNeverBecomesTheQuoteOfAScannedPage(reason: String, commentary: String) throws {
        let bytes = try PassageNote(
            id: noteID, capturedAt: .now, capturedWith: nil, reason: reason, quote: "", source: source, page: 2
        ).render(at: passage)
        let note = try NoteDocument(path: passage, bytes: bytes + Data("\n\(commentary)\n".utf8))
        #expect(note.quote == nil)
        #expect(note.primaryCitation?.pdfPage == 2 && note.primaryCitation?.target == source)
        #expect(note.reason == (reason.isEmpty ? nil : reason))
        #expect(NoteDocument.explanationQuote(String(note.body)) == nil)
    }

    /// The citation alone can't tell whether the text below it was quoted or added. The page is what counts.
    @Test func aCitationMovedAboveItsQuoteStillOpensThePage() throws {
        let bytes = try PassageNote(
            id: noteID, capturedAt: .now, capturedWith: nil, reason: "For my talk", quote: "A literal passage", source: source, page: 1
        ).render(at: passage)
        var lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\n")
        let from = try #require(lines.lastIndex { $0.contains("#page=1") }), quote = try #require(lines.firstIndex { $0.hasPrefix(">") })
        lines.insert(contentsOf: [lines.remove(at: from), ""], at: quote)
        let note = try NoteDocument(path: passage, bytes: Data(lines.joined(separator: "\n").utf8))
        #expect(note.primaryCitation?.pdfPage == 1 && note.primaryCitation?.target == source)
    }

    /// A citation above the quotation doesn't change which one the quotation has.
    @Test func anAddedCitationAboveTheQuoteKeepsTheQuote() throws {
        let bytes = try PassageNote(
            id: noteID, capturedAt: .now, capturedWith: nil, reason: "For my talk", quote: "A literal passage", source: source, page: 1
        ).render(at: passage)
        let text = String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\n> A literal", with: "\n[Other, p. 9](../Sources/Other.pdf#page=9)\n\n> A literal")
        let note = try NoteDocument(path: passage, bytes: Data(text.utf8))
        #expect(note.quote == "A literal passage")
        #expect(note.primaryCitation?.pdfPage == 1 && note.primaryCitation?.target == source)
        // Not even if the owner writes between the quote and its citation.
        let remark = text.replacingOccurrences(of: "> A literal passage\n", with: "> A literal passage\n\nAn observation.\n")
        try #require(remark != text)
        let edited = try NoteDocument(path: passage, bytes: Data(remark.utf8))
        #expect(edited.quote == "A literal passage")
        #expect(edited.primaryCitation?.pdfPage != 9)
        // Nor if the owner adds a word to the citation.
        let remarked = try NoteDocument(path: passage, bytes: Data((text.trimmingCharacters(in: .newlines) + " (emphasis added)\n").utf8))
        #expect(remarked.quote == "A literal passage")
        #expect(remarked.primaryCitation?.pdfPage != 9)
        // A web page is no citation of the vault.
        let citation = try #require(text.range(of: "[Field", options: .backwards))
        let web = String(text[..<citation.lowerBound]).replacingOccurrences(of: "../Sources/Other.pdf", with: "https://example.org/Other.pdf")
        #expect(try NoteDocument(path: passage, bytes: Data(web.utf8)).quote == "A literal passage")
    }

    @Test(arguments: ["> 50% responded", "```evidence", "~~~context"])
    func literalReasonKeepsItsTextAndDoesNotHideTheQuoteOrCitation(reason: String) throws {
        let bytes = try PassageNote(
            id: noteID, capturedAt: .now, capturedWith: nil, reason: reason,
            quote: "A literal passage", source: source, page: 1
        ).render(at: passage)
        let note = try NoteDocument(path: passage, bytes: bytes)
        #expect(note.reason == reason)
        #expect(note.quote == "A literal passage")
        #expect(note.links.first?.pdfPage == 1)
    }

    @Test func ownerReasoningIsSeparateFromInferredConnectionsAndCaptureProvenance() throws {
        let markdown = """
        ---
        captured_with: "Projects/Talk/Opening outline.md"
        reasoning:
          - supports: "Projects/Talk/Opening outline.md"
          - contradicts: 'Reading checklist.md'
          - cited_by: "Inbox/A recognizable observation.md"
        ---

        [plain](../Reading%20checklist.md)
        """
        let note = try NoteDocument(path: passage, bytes: Data(markdown.utf8))
        #expect(note.metadata.capturedWith == outline)
        #expect(note.metadata.reasoning.map(\.kind) == [.supports, .contradicts])
        #expect(note.metadata.reasoning.map(\.target) == [outline, VaultPath("Reading checklist.md")!])
        #expect(note.links.map(\.target) == [VaultPath("Reading checklist.md")!])
    }

    @Test func moveRepairsIncomingAndOutgoingLinksAndPreservesCurrentEditsInUndo() throws {
        let moved = VaultPath("Projects/Talk/Further reading/A recognizable observation.md")!
        let move = VaultMove(noteID: noteID, from: passage, to: moved)
        let original = try fixtureBytes(passage.value)
        let originalOutline = try fixtureBytes(outline.value)
        let plan = try VaultLinkRepair.rewrites(
            in: [passage: original, outline: originalOutline], relocating: move.from, to: move.to
        )
        let movedNote = try #require(plan.first { $0.newPath == moved })
        let changedOutline = try #require(plan.first { $0.newPath == outline })
        #expect(movedNote.originalBytes == original)
        let movedMarkdown = try NoteDocument(path: moved, bytes: movedNote.bytes)
        #expect(movedMarkdown.links.first?.target == source)
        #expect(movedMarkdown.links.first?.pdfPage == 1)
        #expect(movedMarkdown.metadata.capturedWith == outline)
        #expect(movedMarkdown.markdown.contains("../../../Sources/Field%20Reading%20Notes.pdf#page=1"))
        let movedOutline = try NoteDocument(path: outline, bytes: changedOutline.bytes)
        #expect(movedOutline.links.first?.target == moved)
        #expect(movedOutline.markdown.contains("Further%20reading/A%20recognizable%20observation.md"))

        let ownerEdit = Data("Rückblick: cafe\u{301}\r\n".utf8)
        let ownerBOM = Data([0xef, 0xbb, 0xbf])
        let current = ownerBOM + movedNote.bytes + ownerEdit
        let reverse = try move.undo(currentPath: moved, occupiedPaths: [moved, outline])
        let restoration = try VaultLinkRepair.rewrites(
            in: [moved: current, outline: changedOutline.bytes], relocating: reverse.from, to: reverse.to
        )
        #expect(restoration.first { $0.newPath == passage }?.bytes == ownerBOM + original + ownerEdit)
        #expect(restoration.first { $0.newPath == outline }?.bytes == originalOutline)
        #expect(throws: VaultConventionError.occupiedDestination(passage)) {
            try move.undo(currentPath: moved, occupiedPaths: [passage, moved])
        }
        #expect(throws: VaultConventionError.noteMovedAgain) {
            try move.undo(currentPath: VaultPath("Projects/A recognizable observation.md"), occupiedPaths: [])
        }
    }

    @Test func linkRepairPreservesNonDestinationsAndRenamesPDFAnchors() throws {
        let rename = VaultPath("Sources/Field Notes Revised.pdf")!
        let original = """
        [angle](<../Sources/Field Reading Notes.pdf#page=12> "keep title")
        [web](https://example.com/Field%20Reading%20Notes.pdf#page=4)
        [here](#heading)
        `[literal](../Sources/Field%20Reading%20Notes.pdf#page=6)`
        ```markdown
        [fenced](../Sources/Field%20Reading%20Notes.pdf#page=7)
        ```
        \t[tab-indented](../Sources/Field%20Reading%20Notes.pdf#page=8)
           \t[mixed indentation](../Sources/Field%20Reading%20Notes.pdf#page=9)
        > ```markdown
        > [quoted code](../Sources/Field%20Reading%20Notes.pdf#page=10)
        > ```
        [outside](../../Private.md)
        [vault metadata](../.folioweft/sources.json)
        """
        let edits = try VaultLinkRepair.rewrites(
            in: [passage: Data(original.utf8)], relocating: source, to: rename
        )
        let edit = try #require(edits.first)
        let expected = original.replacingOccurrences(
            of: "../Sources/Field Reading Notes.pdf#page=12", with: "../Sources/Field%20Notes%20Revised.pdf#page=12")
        #expect(edit.bytes == Data(expected.utf8))
        let restored = try NoteDocument(path: passage, bytes: edit.bytes)
        #expect(restored.links.map(\.target) == [rename, passage])
        #expect(restored.links.first?.pdfPage == 12)
    }

    /// Obsidian indents nested lists with tabs, others with two to four spaces.
    @Test(arguments: [
        "- a\n\t- [x](LINK)",
        "- a\n\t- b\n\t\t- [x](LINK)",
        "- a\n  - b\n    - [x](LINK)",
        "1. a\n    1. b\n        1. [x](LINK)",
        "- a\n\n\t- [x](LINK)",
        "- a\n\t- b\n\t  [x](LINK)",
        "- a\n\t- b\n\n\t  [x](LINK)",
        "> - a\n> \t- [x](LINK)",
        "- a\r\n\t- [x](LINK)\r\n",
        "- [ ] a\n\t- [ ] [x](LINK)",
        "- a\n\t```\n\tcode\n\t```\n\t- [x](LINK)",
        "- a\n\t\t- [x](LINK)",
        "- a\n\t- #tag\n\t\t- [x](LINK)",
        "- a\n\t- b\n\t\t~~~\n  # [x](LINK)",
        "- a\n\t- b\n\t  ```\ncode\n\t  ```\n\n[x](LINK)",
        "- a\n\t- b\n\n\t      code\n\n\t- [x](LINK)",
        "10. a\n\n    - [x](LINK)",
        "9. a\n10. b\n\n    - [x](LINK)",
        "- a\n    - b ` c\n- [x](LINK) `d`",
        "- b ` c\n- [x](LINK) `d`",
        "# b ` c\n[x](LINK) `d`",
        "- a\n\t-\t[x](LINK)",
        "- - a\n    - [x](LINK)",
        "- [x](LINK)",
        "-  [x](LINK)",
        "-   [x](LINK)",
        "-    [x](LINK)",
        "-\t [x](LINK)",
        "-     \n    [x](LINK)",
        "-    \n    [x](LINK)",
    ])
    func linksInNestedListsAreLinks(list: String) throws {
        let link = "../Sources/Field%20Reading%20Notes.pdf#page=4"
        let text = list.replacingOccurrences(of: "LINK", with: link)
        #expect(try NoteDocument(path: passage, bytes: Data(text.utf8)).links.map(\.pdfPage) == [4])
        let changes = try VaultLinkRepair.rewrites(in: [passage: Data(text.utf8)], relocating: source, to: VaultPath("Sources/Moved.pdf")!)
        #expect(changes.first?.bytes == Data(list.replacingOccurrences(of: "LINK", with: "../Sources/Moved.pdf#page=4").utf8))
        let wiki = list.replacingOccurrences(of: "[x](LINK)", with: "[[Opening outline]]")
        #expect(try NoteDocument(path: passage, bytes: Data(wiki.utf8)).wikilinks.map(\.destination) == ["Opening outline"])
    }

    @Test(arguments: [
        "text\n\n\t[x](LINK)",
        "text\n\n    - [x](LINK)",
        "- a\n\ntext\n\n    [x](LINK)",
        "- a\n\ntext\n\n    - [x](LINK)",
        "- a\n# Heading\n    [x](LINK)",
        "- a\n\n          [x](LINK)",
        "- a\n\t- b\n\n\t\t\t[x](LINK)",
        "- a\n\t```\n\t[x](LINK)\n\t```",
        "- a\n\t- b\n\n\t  ~~~\n\t  [x](LINK)\n\t  ~~~",
        "- a\n\t> ```\n\t> [x](LINK)\n\t> ```",
        "> - a\n\n    [x](LINK)",
        "- a\n---\n    [x](LINK)",
        "- a\n\n      syntax:\n      - [x](LINK)",
        "- a\n\n      syntax:\n\n      - [x](LINK)",
        "* * *\n\n    [x](LINK)",
        "- - -\n    - [x](LINK)",
        "- a\n  - b\n\n  c\n\n      [x](LINK)",
        "- # Heading\n      [x](LINK)",
        "100. a\n\n    - [x](LINK)",
        "- a\n\t- ~~~md\n\t\t[x](LINK)\n\t\t~~~",
        "- a\n    > ~~~\n    > [x](LINK)\n    > ~~~",
        "- a\n\t- b\n\t\t```\n\t\t[x](LINK)",
        "- a\n  10. b\n\n        [x](LINK)",
        "- a\n    -     [x](LINK)",
        "-     [x](LINK)",
        "+      [x](LINK)",
        "1.     [x](LINK)",
        "- -     [x](LINK)",
        "-\t  [x](LINK)",
        "   -\t\t[x](LINK)",
        "-    \n      [x](LINK)",
        "- a\n\t-\t\t[x](LINK)",
        "- a\n\t-     b\n\t      [x](LINK)",
        "- a `b\n  [x](LINK)`",
        "- a\n  ===\n      [x](LINK)",
        "- a\n    <!-- [x](LINK) -->",
    ])
    func codeInAndAroundListsStaysCode(text: String) throws {
        let text = text.replacingOccurrences(of: "LINK", with: "../Sources/Field%20Reading%20Notes.pdf#page=4")
        #expect(try NoteDocument(path: passage, bytes: Data(text.utf8)).links.isEmpty)
        #expect(try VaultLinkRepair.rewrites(in: [passage: Data(text.utf8)], relocating: source, to: VaultPath("Sources/Moved.pdf")!).isEmpty)
    }

    @Test(arguments: ["- ", "1. ", "> + "])
    func listFencesProtectLiteralLinksWithoutSwallowingFollowingCitations(prefix: String) throws {
        let quoted = prefix.hasPrefix("> ")
        let indentation = (quoted ? "> " : "") + String(repeating: " ", count: prefix.count - (quoted ? 2 : 0))
        let destination = "../Sources/Field%20Reading%20Notes.pdf"
        let text = """
        \(prefix)~~~markdown
        \(indentation)[literal](\(destination)#page=1) [[Reading checklist]]
        \(indentation)> [also literal](\(destination)#page=3) [[Reading checklist]]
        \(indentation)~~~

        [real](\(destination)#page=2) [[Opening outline]]
        """
        let bytes = Data(text.utf8)
        let note = try NoteDocument(path: passage, bytes: bytes)
        #expect(note.links.map(\.pdfPage) == [2])
        #expect(note.wikilinks.map(\.destination) == ["Opening outline"])
        let rename = VaultPath("Sources/Moved.pdf")!
        let changes = try VaultLinkRepair.rewrites(in: [passage: bytes], relocating: source, to: rename)
        let expected = text.replacingOccurrences(of: "\(destination)#page=2", with: "../Sources/Moved.pdf#page=2")
        #expect(changes.first?.bytes == Data(expected.utf8))
    }

    @Test func sourceIdentityPrefersPathThenUniqueHashAndOtherwiseRequestsChoice() throws {
        let first = Data("abc".utf8)
        let existing = SourceObservation(path: source, bytes: first)
        #expect(existing.sha256 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let registered = SourceRecord(id: UUID(), observation: existing)
        let catalog = try SourceCatalog(sources: [registered])
        let annotation = SourceObservation(path: source, bytes: Data("annotated".utf8))
        let moved = SourceObservation(path: VaultPath("Sources/New name.pdf")!, bytes: first)
        let duplicate = SourceObservation(path: VaultPath("Sources/Duplicate.pdf")!, bytes: first)

        #expect(catalog.resolutions(in: [annotation, moved]) == [
            .atRecordedPath(SourceRecord(id: registered.id, observation: annotation)),
        ])
        #expect(catalog.resolutions(in: [moved]) == [.renamed(SourceRecord(id: registered.id, observation: moved))])
        #expect(catalog.resolutions(in: []) == [.needsChoice(.init(source: registered, matchingPaths: []))])
        let both = SourceQuestion(source: registered, matchingPaths: [duplicate.path, moved.path])
        #expect(catalog.resolutions(in: [moved, duplicate]) == [.needsChoice(both)])
        let claimed = try SourceCatalog(sources: [registered, SourceRecord(id: UUID(), observation: moved)])
        #expect(claimed.resolutions(in: [moved]).first == .needsChoice(.init(source: registered, matchingPaths: [moved.path])))
    }

    @Test func logsPreserveTheCaptureAndAskOnlyOncePerUnresolvedSourceCase() throws {
        let prefix = try fixtureBytes(".folioweft/activity.jsonl")
        let log = try VaultActivityLog(bytes: prefix)
        #expect(log.records.count == 2)
        let capture = try #require(log.records.first)
        guard case let .capture(capturedID, path, originalMarkdown, capturedSource) = capture.event else {
            Issue.record("Expected the first activity to be a capture.")
            return
        }
        #expect(capturedID == noteID)
        #expect(capturedSource == nil)
        #expect(path == passage)
        #expect(Data(originalMarkdown.utf8) == (try fixtureBytes(passage.value)))

        let edited = originalMarkdown.replacingOccurrences(of: "For my talk", with: "For a new project")
        #expect(try NoteDocument(path: path, bytes: Data(edited.utf8)).reason?.hasPrefix("For a new project") == true)
        #expect(try VaultActivityLog(bytes: prefix).appending(capture) == prefix)

        let registered = SourceRecord(id: UUID(), observation: SourceObservation(path: source, bytes: Data()))
        let question = SourceQuestion(source: registered, matchingPaths: [])
        let request = VaultActivity(id: UUID(), occurredAt: .now, event: .sourceQuestion(question))
        #expect(log.shouldAsk(question))
        let pendingBytes = try log.appending(request)
        #expect(pendingBytes.starts(with: prefix))
        let pending = try VaultActivityLog(bytes: pendingBytes)
        #expect(!pending.shouldAsk(question))
        let choice = VaultActivity(
            id: UUID(), occurredAt: .now, event: .sourceChoice(sourceID: registered.id, chosenPath: nil)
        )
        let answered = try VaultActivityLog(bytes: pending.appending(choice))
        #expect(!answered.shouldAsk(question))
        #expect(answered.shouldAsk(.init(source: registered, matchingPaths: [VaultPath("Sources/Copy.pdf")!])))
        #expect(throws: VaultConventionError.invalidActivityLog) {
            try VaultActivityLog(bytes: Data(prefix.dropLast()))
        }
    }

    @Test func movesFilingChoicesAndUndoRoundTripAndRetryByEventID() throws {
        let folder = VaultPath("Projects/Talk")!
        let moved = VaultPath("Projects/Talk/A recognizable observation.md")!
        let move = VaultMove(noteID: noteID, from: passage, to: moved)
        let reversal = try move.undo(currentPath: moved, occupiedPaths: [moved])
        let movedEvent = VaultActivity(id: UUID(), occurredAt: .now, event: .move(move))
        let accepted = VaultActivity(
            id: UUID(), occurredAt: .now,
            event: .filingChoice(noteID: noteID, choice: .accepted(folder: folder), suggestionWasShown: true)
        )
        let choseAnother = VaultActivity(
            id: UUID(), occurredAt: .now,
            event: .filingChoice(noteID: noteID, choice: .choseAnother(folder: folder), suggestionWasShown: true)
        )
        let left = VaultActivity(
            id: UUID(), occurredAt: .now,
            event: .filingChoice(noteID: noteID, choice: .leftInInbox, suggestionWasShown: false)
        )
        let undoEvent = VaultActivity(id: UUID(), occurredAt: .now, event: .undo(moveID: movedEvent.id, reversal: reversal))
        let written = [movedEvent, accepted, choseAnother, left, undoEvent]
        var bytes = Data()
        for item in written {
            bytes = try VaultActivityLog(bytes: bytes).appending(item)
            #expect(try VaultActivityLog(bytes: bytes).appending(item) == bytes)
        }
        let decoded = try VaultActivityLog(bytes: bytes)
        #expect(decoded.records.map(\.id) == written.map(\.id))
        #expect(decoded.records.map(\.event) == written.map(\.event))
        #expect(throws: VaultConventionError.conflictingActivityID) {
            try decoded.appending(VaultActivity(id: movedEvent.id, occurredAt: .now, event: undoEvent.event))
        }
    }

    @Test func activityBatchMatchesSequentialAppendsAndRejectsConflictingIDs() throws {
        let prefix = Data(" \t".utf8) + (try fixtureBytes(".folioweft/activity.jsonl"))
        let log = try VaultActivityLog(bytes: prefix)
        let existing = try #require(log.records.first)
        let time = Date(timeIntervalSince1970: 1_700_000_000.0001)
        let first = VaultActivity(id: UUID(), occurredAt: time, event: .blindFilingMarked(noteID: noteID))
        let retry = VaultActivity(
            id: first.id, occurredAt: Date(timeIntervalSince1970: 1_700_000_000.0002), event: first.event
        )
        let second = VaultActivity(
            id: UUID(), occurredAt: time,
            event: .filingChoice(noteID: noteID, choice: .leftInInbox, suggestionWasShown: false)
        )
        let records = [first, existing, second, retry]
        var sequential = prefix
        for record in records {
            sequential = try VaultActivityLog(bytes: sequential).appending(record)
        }

        let batch = try log.appending(contentsOf: records)
        #expect(batch == sequential)
        #expect(batch.starts(with: prefix))
        let decoded = try VaultActivityLog(bytes: batch)
        #expect(decoded.records == log.records + [
            VaultActivity(id: first.id, occurredAt: Date(timeIntervalSince1970: 1_700_000_000), event: first.event),
            VaultActivity(id: second.id, occurredAt: Date(timeIntervalSince1970: 1_700_000_000), event: second.event),
        ])
        #expect(try decoded.appending(contentsOf: records) == batch)
        #expect(try log.appending(contentsOf: []) == prefix)

        for id in [existing.id, first.id] {
            let conflict = VaultActivity(id: id, occurredAt: time, event: second.event)
            #expect(throws: VaultConventionError.conflictingActivityID) {
                try log.appending(contentsOf: [first, conflict])
            }
        }
    }

    @Test(arguments: [nil, Data()] as [Data?])
    func emptyActivityChangesKeepTheExactFileExpectation(bytes: Data?) throws {
        let file = try VaultActivityFile(reading: { _ in bytes })
        let change = try file.change(appending: [])
        #expect(change.expected == bytes)
        #expect(change.replacement == bytes)
    }

    @Test func pathComponentsPreserveSpellingAndRejectControls() throws {
        let folder = "Papers/Cafe\u{301}"
        let name = "Re\u{301}sume\u{301}.md"
        let nested = try #require(VaultPath("\(folder)/\(name)"))
        let parent = try #require(nested.parent)
        #expect(parent.value.utf8.elementsEqual(folder.utf8))
        #expect(nested.name.utf8.elementsEqual(name.utf8))
        #expect(VaultPath(name)?.parent == nil)
        #expect(VaultPath("Papers/\u{7f}.md") == nil)
        #expect(VaultPath("Papers/\u{85}.md") == nil)
    }

    @Test func writeGateRejectsTheUnmarkedExampleAndProtectedPaths() {
        #expect(throws: VaultConventionError.missingDisposableMarker) {
            try VaultWriteGate.verifiedRoot(fixture)
        }
        #expect(VaultPath("../outside.md") == nil)
        #expect(VaultPath("/outside.md") == nil)
        #expect(VaultPath("sub//note.md") == nil)
        #expect(VaultPath(".folioweft/activity.jsonl")?.isMetadata == true)
        let home = URL(fileURLWithPath: "/synthetic/home", isDirectory: true)
        for place in ["Documents", "Desktop", "Library/Mobile Documents", "Library/CloudStorage/iCloudDrive"] {
            #expect(VaultWriteGate.isProtected(home.appendingPathComponent(place + "/Vault"), home: home))
        }
        #expect(!VaultWriteGate.isProtected(home.appendingPathComponent("Developer/Vault"), home: home))
        #expect(!VaultWriteGate.isProtected(home.appendingPathComponent("DocumentsCopy/Vault"), home: home))
    }

    private func fixtureBytes(_ path: String) throws -> Data {
        try Data(contentsOf: fixture.appendingPathComponent(path))
    }
}
