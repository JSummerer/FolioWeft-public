import Foundation
import PDFKit
import Testing
@testable import FolioWeftCore

struct WriterTests {
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let catalogPath = ".folioweft/sources.json"
    private let activityPath = ".folioweft/activity.jsonl"

    @Test func importingTheSamePDFReusesItsSourceAndConflictingBytesKeepBoth() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let fixture = DisposableVaultFixture.url.appendingPathComponent(source.value)
            let original = try Data(contentsOf: fixture)
            let originalCatalog = try catalog(in: root)
            #expect(try writer.importPDF(from: fixture) == source)
            #expect(try catalog(in: root) == originalCatalog)

            let pdf = try #require(PDFDocument(data: original))
            pdf.documentAttributes = [PDFDocumentAttribute.titleAttribute: "An annotated copy"]
            let updated = try #require(pdf.dataRepresentation())
            #expect(updated != original)
            let fixtureCopies = root.appendingPathComponent(".imports", isDirectory: true)
            try FileManager.default.createDirectory(at: fixtureCopies, withIntermediateDirectories: false)
            let collision = fixtureCopies.appendingPathComponent(source.name)
            try updated.write(to: collision)

            let imported = try writer.importPDF(from: collision)
            #expect(imported != source)
            #expect(imported.parent == VaultPath("Sources"))
            #expect(try Data(contentsOf: root.appendingPathComponent(source.value)) == original)
            #expect(try Data(contentsOf: root.appendingPathComponent(imported.value)) == updated)
            #expect(try writer.importPDF(from: collision) == imported)
            let registered = try catalog(in: root).sources
            #expect(registered.count == 2)
            #expect(registered.first { $0.path == source } == originalCatalog.sources.first)
            #expect(registered.first { $0.path == imported }?.sha256
                    == SourceObservation(path: imported, bytes: updated).sha256)
        }
    }

    @Test(arguments: ["Paper", "Überblick"])
    func missingPDFReservesItsCaseAliases(title: String) throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let bytes = try Data(contentsOf: root.appending(path: source.value))
            let input = root.appending(path: ".imports/\(title).pdf")
            try FileManager.default.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: false)
            let first = bytes + Data("\n% first book".utf8)
            try first.write(to: input)
            let original = try writer.importPDF(from: input)
            let capture = try writer.capture(source: original, page: 1, quote: "", reason: "", capturedWith: nil)
            let lower = title.lowercased()
            let aliases = FileManager.default.fileExists(atPath: root.appending(path: "Sources/\(lower).pdf").path)
            try FileManager.default.removeItem(at: root.appending(path: original.value))
            try FileManager.default.removeItem(at: input)
            let other = input.deletingLastPathComponent().appending(path: "\(lower).pdf")
            try (bytes + Data("\n% second book".utf8)).write(to: other)

            let imported = try writer.importPDF(from: other)
            #expect(imported.name == lower + (aliases ? " (2).pdf" : ".pdf"))
            let index = try VaultIndex(root: root)
            _ = try index.rebuild()
            let note = try #require(try index.nodes().first { $0.path == capture })
            #expect(note.source == nil)

            if aliases {
                let before = try catalog(in: root)
                try first.write(to: other)
                #expect(try writer.importPDF(from: other) == original)
                #expect(try catalog(in: root) == before)
            }
        }
    }

    @Test func restoringOneMissingPDFCannotClaimAnotherCaseVariant() throws {
        try DisposableVaultFixture.withCopy { root in
            // A catalog copied from a case-sensitive disk can remember both names.
            let alias = VaultPath(source.value.lowercased())!
            let aliases = FileManager.default.fileExists(atPath: root.appending(path: alias.value).path)
            let original = try catalog(in: root)
            let other = SourceRecord(id: UUID(), observation: SourceObservation(path: alias, bytes: Data("other".utf8)))
            try original.encodedUpdating(original.sources + [other]).write(to: root.appending(path: catalogPath))
            try FileManager.default.removeItem(at: root.appending(path: source.value))

            let input = DisposableVaultFixture.url.appending(path: source.value)
            let imported = try VaultWriter(root: root).importPDF(from: input)
            #expect(imported.name == (aliases ? "Field Reading Notes (2).pdf" : source.name))
        }
    }

    @Test func importUsesTheActualSpellingOfAnExistingSource() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let initialCatalog = try catalog(in: root)
            let imports = root.appendingPathComponent(".imports", isDirectory: true)
            try FileManager.default.createDirectory(at: imports, withIntermediateDirectories: false)
            let alias = imports.appendingPathComponent(source.name.uppercased())
            try FileManager.default.copyItem(at: root.appendingPathComponent(source.value), to: alias)
            let differentlyCased = try #require(VaultPath("Sources/\(alias.lastPathComponent)"))
            let volumeAlreadyResolvesAlias = FileManager.default.fileExists(
                atPath: root.appendingPathComponent(differentlyCased.value).path)

            let imported = try writer.importPDF(from: alias)
            if volumeAlreadyResolvesAlias {
                #expect(imported == source)
                #expect(try catalog(in: root) == initialCatalog)
            } else {
                #expect(imported == differentlyCased)
                #expect(try catalog(in: root).sources.count == initialCatalog.sources.count + 1)
            }
        }
    }

    @Test func captureWritesSeparateNotesAndLogsTheirOriginalBytesWithPageAndContext() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let activityURL = root.appendingPathComponent(activityPath)
            let previousActivity = try Data(contentsOf: activityURL)
            let sourceBytes = try Data(contentsOf: root.appendingPathComponent(source.value))
            let selectedQuote = "For each observation, record the sampling window before naming the result."
            let firstPath = try writer.capture(
                source: source, page: 2, quote: selectedQuote, reason: "For my methods", capturedWith: outline,
                expectedSourceBytes: sourceBytes)
            let secondPath = try writer.capture(
                source: source, page: 2, quote: "", reason: "", capturedWith: nil)
            #expect(firstPath != secondPath)
            #expect(firstPath.parent == VaultPath("Inbox"))
            #expect(secondPath.parent == VaultPath("Inbox"))

            let firstBytes = try Data(contentsOf: root.appendingPathComponent(firstPath.value))
            let secondBytes = try Data(contentsOf: root.appendingPathComponent(secondPath.value))
            let first = try NoteDocument(path: firstPath, bytes: firstBytes)
            let second = try NoteDocument(path: secondPath, bytes: secondBytes)
            #expect(first.metadata.id != second.metadata.id)
            #expect(first.metadata.capturedAt != nil)
            #expect(first.metadata.capturedWith == outline)
            #expect(first.reason == "For my methods")
            #expect(first.quote == selectedQuote)
            #expect(first.links.first?.target == source)
            #expect(first.links.first?.pdfPage == 2)
            #expect(second.reason == nil)
            #expect(second.quote == nil)
            #expect(second.links.first?.pdfPage == 2)
            let pdf = try #require(PDFDocument(url: root.appendingPathComponent(source.value)))
            #expect(pdf.page(at: 1)?.string?.contains(selectedQuote) == true)

            let activity = try Data(contentsOf: activityURL)
            #expect(activity.starts(with: previousActivity))
            let log = try VaultActivityLog(bytes: activity)
            let originalCount = try VaultActivityLog(bytes: previousActivity).records.count
            #expect(log.records.count == originalCount + 2)
            let registered = try #require(try catalog(in: root).sources.first { $0.path == source })
            for (record, note) in zip(log.records.suffix(2), [first, second]) {
                guard case let .capture(id, path, originalMarkdown, capturedSource) = record.event else {
                    Issue.record("Expected an immutable capture record.")
                    continue
                }
                #expect(id == note.metadata.id)
                #expect(path == note.path)
                #expect(capturedSource == registered)
                #expect(originalMarkdown.utf8.elementsEqual(note.markdown.utf8))
            }
        }
    }

    @Test func aCaptureStoresTheIDOfTheOpenNoteAndLeavesItAlone() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let id = UUID(), file = root.appendingPathComponent(outline.value)
            let before = try Data(contentsOf: file)
            for path in [
                try writer.capture(source: source, page: 2, quote: "", reason: "", capturedWith: outline, capturedWithID: id),
                try writer.captureText("A thought", capturedWith: outline, capturedWithID: id),
            ] {
                let written = try metadata(of: path, in: root)
                #expect(written.capturedWith == outline && written.capturedWithID == id && written.id != id)
            }
            #expect(try Data(contentsOf: file) == before)
            // An ID without a usable path says nothing.
            #expect(NoteDocument.captureMetadata(in: "---\ncaptured_with: \"../B.md\"\ncaptured_with_id: \(id)\n---\n").capturedWithID == nil)
        }
    }

    /// Search finds a capture by the note that was open. Another note under the former name isn't it.
    @Test func searchFollowsTheNoteThatWasOpen() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let index = try VaultIndex(root: root)
            let file = root.appendingPathComponent(outline.value)
            let id = UUID()
            try Data("---\nid: \(id)\n---\n# Porcupine\n\nText".utf8).write(to: file)
            let path = try writer.captureText("A thought", capturedWith: outline, capturedWithID: id)
            func finds(_ word: String) throws -> Bool { try index.search(word).contains { $0.path == path } }
            _ = try index.rebuild()
            #expect(try finds("Porcupine") && finds("Opening outline"))

            // One edit, then a rename with a newcomer under the old name. Both take the short way through the index.
            let text = try String(contentsOf: file, encoding: .utf8)
            try Data(text.replacing("Porcupine", with: "Hedgehog").utf8).write(to: file)
            _ = try index.refresh()
            #expect(try finds("Hedgehog") && !finds("Porcupine"))
            try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("Projects/Quills.md"))
            _ = try index.refresh()
            #expect(try finds("Hedgehog") && finds("Quills") && finds("Opening outline"))
            try Data("# Walrus\n\nText".utf8).write(to: file)
            _ = try index.refresh()
            #expect(try finds("Hedgehog") && !finds("Walrus"))
            _ = try index.rebuild()
            #expect(try finds("Hedgehog") && finds("Quills") && finds("Opening outline") && !finds("Walrus"))

            // A duplicate made in Finder has the same ID. The recorded path decides, as for "Open at capture".
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: root.appendingPathComponent("Projects/Quills.md"), to: file)
            let copy = root.appendingPathComponent("Projects/Copy.md")
            try Data("---\nid: \(id)\n---\n# Badger\n\nText".utf8).write(to: copy)
            _ = try index.refresh()
            #expect(try finds("Hedgehog") && !finds("Badger"))
            try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("Projects/Quills.md"))
            _ = try index.refresh()
            #expect(try !finds("Hedgehog") && !finds("Badger") && finds("Opening outline"))
        }
    }

    /// Finder and a synced file can spell the same accent in two ways.
    @Test func searchPicksTheOpenNoteBetweenDuplicatesInAnySpelling() throws {
        try DisposableVaultFixture.withCopy { root in
            let id = UUID(), note = VaultPath("Projects/Cafe\u{301}.md")!
            for (path, title) in [(note, "Hedgehog"), (VaultPath("Projects/Copy.md")!, "Badger")] {
                try Data("---\nid: \(id)\n---\n# \(title)\n\nText".utf8).write(to: root.appendingPathComponent(path.value))
            }
            let path = try VaultWriter(root: root, chooseBlind: { false })
                .captureText("A thought", capturedWith: VaultPath("Projects/Caf\u{e9}.md"), capturedWithID: id)
            let index = try VaultIndex(root: root)
            _ = try index.rebuild()
            #expect(try index.search("Hedgehog").contains { $0.path == path })
            #expect(try !index.search("Badger").contains { $0.path == path })
        }
    }

    @Test func captureKeepsTheObservedPDFVersionAcrossASamePathReplacement() throws {
        enum EarlierEvent: Decodable, Equatable {
            case capture(noteID: UUID, path: VaultPath, originalMarkdown: String)
        }
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let file = root.appendingPathComponent(source.value)
            let activity = root.appendingPathComponent(activityPath)
            let pdf = try #require(PDFDocument(url: file))
            let quote = try #require(pdf.page(at: 0)?.string)
            let path = try writer.capture(source: source, page: 1, quote: quote, reason: "", capturedWith: nil)
            let original = try #require(try catalog(in: root).sources.first { $0.path == source })
            let prefix = try Data(contentsOf: activity)
            pdf.removePage(at: 0)
            let replacement = try #require(pdf.dataRepresentation())
            try replacement.write(to: file, options: .atomic)
            let newQuote = try #require(pdf.page(at: 0)?.string)
            try writer.capture(source: source, page: 1, quote: newQuote, reason: "", capturedWith: nil)
            let updated = try #require(try catalog(in: root).sources.first { $0.path == source })
            #expect(updated.id == original.id && updated.sha256 != original.sha256)
            #expect(updated.sha256 == SourceObservation(path: source, bytes: replacement).sha256)
            let bytes = try Data(contentsOf: activity)
            #expect(bytes.starts(with: prefix))
            let events = try VaultActivityLog(bytes: bytes).records.suffix(2).map(\.event)
            guard case let .capture(id, oldPath, markdown, observed) = events.first,
                  case let .capture(_, _, _, latest) = events.last else {
                Issue.record("Expected a receipt for each PDF version.")
                return
            }
            #expect(oldPath == path && observed == original && latest == updated)
            let encoded = try JSONEncoder().encode(events[0])
            #expect(try JSONDecoder().decode(EarlierEvent.self, from: encoded)
                == .capture(noteID: id, path: path, originalMarkdown: markdown))
        }
    }

    @Test func capturesTheCitedPageWhenThePDFNameContainsUnicodeLineSeparators() throws {
        try DisposableVaultFixture.withCopy { root in
            let unusual = VaultPath("Sources/Field\u{2028}reading\u{2029}notes.pdf")!
            let sourceURL = root.appendingPathComponent(unusual.value)
            try FileManager.default.copyItem(at: root.appendingPathComponent(source.value), to: sourceURL)
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let bytes = try Data(contentsOf: sourceURL)
            let captured = try writer.capture(source: unusual, page: 2, quote: "", reason: "",
                                              capturedWith: nil, expectedSourceBytes: bytes)
            let note = try NoteDocument(path: captured, bytes: Data(contentsOf: root.appendingPathComponent(captured.value)))
            let citation = try #require(note.primaryCitation)
            #expect(citation.label == "Field reading notes, p. 2")
            #expect(citation.target == unusual)
            #expect(citation.pdfPage == 2)
            #expect(note.body.contains("Field%E2%80%A8reading%E2%80%A9notes.pdf#page=2"))

            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.passages(for: unusual).map(\.page) == [2])
        }
    }

    @Test func refusesCaptureWhenTheDisplayedPDFWasReplaced() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let sourceURL = root.appendingPathComponent(source.value)
            let renderedBytes = try Data(contentsOf: sourceURL)
            let replacement = try #require(PDFDocument(data: renderedBytes))
            let quote = try #require(replacement.page(at: 1)?.string)
            replacement.removePage(at: 1)
            let replacementBytes = try #require(replacement.dataRepresentation())
            try replacementBytes.write(to: sourceURL, options: .atomic)

            let activity = root.appendingPathComponent(activityPath)
            let originalActivity = try Data(contentsOf: activity)
            let originalCatalog = try catalog(in: root)
            let inbox = root.appendingPathComponent("Inbox").path
            let originalInbox = try FileManager.default.contentsOfDirectory(atPath: inbox).sorted()

            #expect(throws: VaultTransactionError.conflict(source)) {
                try writer.capture(source: source, page: 2, quote: quote, reason: "", capturedWith: nil,
                                   expectedSourceBytes: renderedBytes)
            }
            #expect(throws: VaultWriterError.unavailablePage(2)) {
                try writer.capture(source: source, page: 2, quote: quote, reason: "", capturedWith: nil,
                                   expectedSourceBytes: replacementBytes)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: inbox).sorted() == originalInbox)
            #expect(try Data(contentsOf: activity) == originalActivity)
            #expect(try catalog(in: root) == originalCatalog)
            #expect(try Data(contentsOf: sourceURL) == replacementBytes)
        }
    }

    @Test func addingAReasonKeepsOtherContentAndRejectsAnExternalEditCollision() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let path = try writer.capture(
                source: source, page: 1, quote: "A [quoted] café", reason: "", capturedWith: outline)
            let file = root.appendingPathComponent(path.value)
            let activityURL = root.appendingPathComponent(activityPath)
            let captureLog = try Data(contentsOf: activityURL)
            let original = try String(contentsOf: file, encoding: .utf8)

            let ownerEdit = original + "\nI added this after capture.\n"
            try Data(ownerEdit.utf8).write(to: file)
            #expect(throws: VaultTransactionError.conflict(path)) {
                try writer.setReason("For the talk", at: path, expectedMarkdown: original)
            }
            #expect(try Data(contentsOf: file) == Data(ownerEdit.utf8))

            try writer.setReason("For the talk", at: path, expectedMarkdown: ownerEdit)
            let expected = ownerEdit.replacingOccurrences(of: "\n\n> ", with: "\n\nFor the talk\n\n> ")
            let edited = try Data(contentsOf: file)
            #expect(edited == Data(expected.utf8))
            let note = try NoteDocument(path: path, bytes: edited)
            #expect(note.reason == "For the talk")
            #expect(note.quote == "A [quoted] café")
            #expect(note.metadata.capturedWith == outline)
            #expect(note.links.first?.target == source)
            #expect(note.links.first?.pdfPage == 1)
            #expect(try Data(contentsOf: activityURL).starts(with: captureLog))
        }
    }

    @Test func reasonEditsPreserveUntouchedAuthoredMarkdownAndAllowAnExplicitRemoval() throws {
        try DisposableVaultFixture.withCopy { root in
            let path = VaultPath("Inbox/The sampling window.md")!
            let file = root.appendingPathComponent(path.value)
            let pageOne = source.relativeLink(from: path, fragment: "page=1")
            let authoredLink = "[the slide example](\(pageOne) \"Slides\")"
            let reason = "Contrast this with \(authoredLink) before explaining the sampling window."
            let original = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(
                of: "Might fit my methods chapter where I explain the observation window.", with: reason)
            try Data(original.utf8).write(to: file)
            let writer = try VaultWriter(root: root)
            let started = try NoteDocument(path: path, bytes: Data(original.utf8))
            let draft = try #require(started.reason)
            #expect(started.links.compactMap(\.pdfPage) == [1, 2])

            let appended = draft + " Include dates."
            try writer.setReason(appended, at: path, expectedMarkdown: original)
            let firstSave = try Data(contentsOf: file)
            let afterAppend = try NoteDocument(path: path, bytes: firstSave)
            #expect(firstSave == Data(original.replacingOccurrences(of: reason, with: appended).utf8))
            #expect(afterAppend.links.compactMap(\.pdfPage) == [1, 2])
            #expect(afterAppend.primaryCitation?.pdfPage == 2)

            let edited = appended.replacingOccurrences(of: "Contrast this", with: "Compare this")
                .replacingOccurrences(of: "Include dates.", with: "Include times.")
            try writer.setReason(edited, at: path, expectedMarkdown: afterAppend.markdown)
            let afterTwoEdits = try NoteDocument(path: path, bytes: Data(contentsOf: file))
            #expect(afterTwoEdits.reason == edited)
            #expect(afterTwoEdits.markdown.contains(authoredLink))
            #expect(afterTwoEdits.links.compactMap(\.pdfPage) == [1, 2])
            #expect(afterTwoEdits.quote == started.quote)

            let pageTwo = source.relativeLink(from: path, fragment: "page=2")
            let retargetedLink = authoredLink.replacingOccurrences(of: pageOne, with: pageTwo)
            let retargeted = edited.replacingOccurrences(of: authoredLink, with: retargetedLink)
            try writer.setReason(retargeted, at: path, expectedMarkdown: afterTwoEdits.markdown)
            let afterRetarget = try NoteDocument(path: path, bytes: Data(contentsOf: file))
            #expect(afterRetarget.markdown.contains(retargetedLink))
            #expect(afterRetarget.links.compactMap(\.pdfPage) == [2, 2])
            #expect(afterRetarget.primaryCitation?.pdfPage == 2)

            let removed = retargeted.replacingOccurrences(of: retargetedLink, with: "the slide example")
            try writer.setReason(removed, at: path, expectedMarkdown: afterRetarget.markdown)
            let afterRemove = try NoteDocument(path: path, bytes: Data(contentsOf: file))
            #expect(afterRemove.reason == removed)
            #expect(afterRemove.links.compactMap(\.pdfPage) == [2])
            #expect(afterRemove.primaryCitation?.pdfPage == 2)
        }
    }

    @Test(arguments: ["> 50% responded", "```evidence", "~~~context"])
    func reasonEditsKeepNewLinkSyntaxAndExposedBlockMarkersLiteral(marker: String) throws {
        try DisposableVaultFixture.withCopy { root in
            let path = VaultPath("Inbox/The sampling window.md")!
            let file = root.appendingPathComponent(path.value)
            let original = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(
                of: "Might fit my methods chapter where I explain the observation window.", with: "Draft \(marker)")
            try Data(original.utf8).write(to: file)
            let started = try NoteDocument(path: path, bytes: Data(original.utf8))
            let pageOne = source.relativeLink(from: path, fragment: "page=1")
            let reason = "\(marker) with [literal text](\(pageOne))"

            try VaultWriter(root: root).setReason(reason, at: path, expectedMarkdown: original)
            let afterEdit = try NoteDocument(path: path, bytes: Data(contentsOf: file))
            #expect(afterEdit.reason == reason)
            #expect(afterEdit.quote == started.quote)
            #expect(afterEdit.links.compactMap(\.pdfPage) == [2])
            #expect(afterEdit.primaryCitation?.pdfPage == 2)
        }
    }

    @Test func noteTemplatesLeaveRoomForTypingWithoutParsingTheFilename() {
        let location = VaultPath("[[Other]].md")!
        let question = NoteTemplate.question.render(at: location)
        let answer = (question.markdown as NSString).replacingCharacters(
            in: NSRange(location: question.offset, length: 0), with: "Why?"
        )
        #expect(answer == "## Question\n\nWhy?\n\n## Evidence\n\n\n## Still unclear\n\n")
        #expect(NoteTemplate.blank.render(at: location).markdown.isEmpty)
    }

    @Test func noteTemplatesWriteOrdinaryLinksAndRejectStaleSources() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let before = try Data(contentsOf: root.appendingPathComponent(activityPath))
            let pdf = root.appendingPathComponent(source.value)
            let bytes = try Data(contentsOf: pdf)
            let page = NoteTemplate.readingNote(source: source, page: 2, bytes: bytes)
            try FileManager.default.removeItem(at: root.appendingPathComponent(catalogPath))
            let created = try writer.createNote(named: "Opening outline", in: outline.parent, template: page)
            #expect(created.value == "Projects/Talk/Opening outline (2).md")
            func read(_ path: VaultPath) throws -> NoteDocument {
                try NoteDocument(path: path, bytes: Data(contentsOf: root.appendingPathComponent(path.value)))
            }
            let reading = try read(created)
            #expect(reading.primaryCitation?.target == source && reading.primaryCitation?.pdfPage == 2)
            #expect(reading.frontMatter == nil && !reading.metadata.isCapture)
            let target = VaultPath("Idea [[Other]] (draft).md")!
            let original = root.appendingPathComponent(target.value)
            try Data("---\nid: 9ccfa2fb-f30c-4c65-90a0-2531a3e37614\n---\nPrivate body".utf8).write(to: original)
            let linked = NoteTemplate.linkedIdea(path: target, saved: try read(target).markdown)
            let idea = try read(writer.createNote(named: "[[Other]]", in: outline.parent, template: linked))
            #expect(idea.links.map(\.target) == [target] && idea.wikilinks.isEmpty)
            #expect(idea.frontMatter == nil && !idea.markdown.contains("Private body"))
            #expect(try Data(contentsOf: root.appendingPathComponent(activityPath)) == before)

            let renamed = VaultPath("Sources/Externally renamed.pdf")!
            try FileManager.default.moveItem(at: pdf, to: root.appendingPathComponent(renamed.value))
            let moves = try VaultMoves(index: VaultIndex(root: root))
            #expect(try moves.reconcileSources().isEmpty)
            let repaired = try read(created)
            #expect(repaired.primaryCitation?.target == renamed && repaired.primaryCitation?.pdfPage == 2)

            try Data("Replaced PDF".utf8).write(to: pdf)
            #expect(throws: VaultTransactionError.conflict(source)) {
                try writer.createNote(named: "Stale", in: nil, template: page)
            }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Stale.md").path))
            let renamedNote = root.appendingPathComponent(target.name.lowercased())
            try FileManager.default.moveItem(at: original, to: renamedNote)
            #expect(throws: VaultTransactionError.conflict(target)) {
                try writer.createNote(named: "Old spelling", in: nil, template: linked)
            }
            try FileManager.default.removeItem(at: renamedNote)
            #expect(throws: VaultTransactionError.conflict(target)) {
                try writer.createNote(named: target.name, in: nil, template: linked)
            }
            #expect(!FileManager.default.fileExists(atPath: original.path))
        }
    }

    @Test func createsUniqueOrdinaryMarkdownInTheRequestedVisibleFolder() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let folders = VaultPath("Projects/Talk")!
            let original = try Data(contentsOf: root.appendingPathComponent(outline.value))
            let nested = try writer.createNote(named: " Opening outline.md ", in: folders)
            let firstAtRoot = try writer.createNote(named: "Working notes", in: nil)
            let secondAtRoot = try writer.createNote(named: "Working notes", in: nil)
            #expect(nested == VaultPath("Projects/Talk/Opening outline (2).md"))
            #expect(firstAtRoot == VaultPath("Working notes.md"))
            #expect(secondAtRoot == VaultPath("Working notes (2).md"))
            #expect(try Data(contentsOf: root.appendingPathComponent(nested.value)).isEmpty)
            #expect(try Data(contentsOf: root.appendingPathComponent(outline.value)) == original)
            for name in ["..", ".hidden", "../outside.md", "sub/file", "multiple\nlines"] {
                #expect(throws: VaultWriterError.unsafeName) {
                    try writer.createNote(named: name, in: nil)
                }
            }
            let privateFolder = VaultPath(".folioweft")!
            #expect(throws: VaultWriterError.unavailableFolder(privateFolder)) {
                try writer.createNote(named: "Outside the visible vault", in: privateFolder)
            }
        }
    }

    @Test func savingAnEquivalentUnicodeNamePreservesTheExistingDirectoryEntry() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let path = try writer.createNote(named: "Café", in: nil)
            let files = try VaultTransaction(root: root)
            let actual = try #require(try files.resolvedPath(at: path))
            let other = VaultPath(actual.value.utf8.elementsEqual("Café.md".utf8) ? "Cafe\u{301}.md" : "Café.md")!
            // Determine alias support independently of the resolver under test.
            let hasAlias = FileManager.default.fileExists(atPath: root.appendingPathComponent(other.value).path)
            try writer.saveMarkdown(at: hasAlias ? other : actual, text: "First draft", expected: Data())
            let saved = try #require(try files.resolvedPath(at: path))
            #expect(saved.value.utf8.elementsEqual(actual.value.utf8))
            let wrongCase = VaultPath("CAFÉ.md")!
            #expect(throws: VaultTransactionError.conflict(wrongCase)) {
                try writer.saveMarkdown(at: wrongCase, text: "Second draft", expected: Data("First draft".utf8))
            }
            #expect(try files.read(path) == Data("First draft".utf8))
        }
    }

    @Test func savesExactMarkdownAndRefusesChangedOrDeletedFiles() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let url = root.appendingPathComponent(outline.value)
            let original = try Data(contentsOf: url)
            let authored = "# Outline\r\n\r\nCafe\u{301} [reading](../../Sources/Field%20Reading%20Notes.pdf#page=2)\r\n"
            try writer.saveMarkdown(at: outline, text: authored, expected: original)
            let written = try Data(contentsOf: url)
            #expect(written == Data(authored.utf8))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.search("Outline").contains(where: { $0.path == outline }))

            let ownerEdit = Data((authored + "\r\nExternal edit").utf8)
            try ownerEdit.write(to: url, options: .atomic)
            #expect(throws: VaultTransactionError.conflict(outline)) {
                try writer.saveMarkdown(at: outline, text: "My draft", expected: written)
            }
            #expect(try Data(contentsOf: url) == ownerEdit)

            try FileManager.default.removeItem(at: url)
            #expect(throws: VaultTransactionError.conflict(outline)) {
                try writer.saveMarkdown(at: outline, text: "My draft", expected: ownerEdit)
            }
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func savingMultipleDraftsDoesNotWriteTheFirstWhenTheNextChanged() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let second = VaultPath("Reading checklist.md")!
            let firstURL = root.appendingPathComponent(outline.value)
            let secondURL = root.appendingPathComponent(second.value)
            let firstOriginal = try Data(contentsOf: firstURL)
            let secondOriginal = try Data(contentsOf: secondURL)
            let external = Data("An external change".utf8)
            try external.write(to: secondURL, options: .atomic)

            #expect(throws: VaultTransactionError.conflict(second)) {
                try writer.saveMarkdown([
                    .init(path: outline, expected: firstOriginal, text: "First draft"),
                    .init(path: second, expected: secondOriginal, text: "Second draft"),
                ])
            }
            #expect(try Data(contentsOf: firstURL) == firstOriginal)
            #expect(try Data(contentsOf: secondURL) == external)
        }
    }

    @Test func movingANoteProtectsItsIDButAnUnrelatedYAMLIdentifierStaysEditable() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let original = try writer.createNote(named: "Observations", in: nil)
            let header = "---\nid: \(UUID().uuidString)\n---\n"
            try writer.saveMarkdown(at: original, text: header + "One", expected: Data())
            let revised = "---\nid: \(UUID().uuidString)\n---\nTwo"
            try writer.saveMarkdown(at: original, text: revised, expected: Data((header + "One").utf8))
            let moved = try VaultMoves(root: root).move(original, to: VaultPath("Thesis/Methods")!)
            let file = root.appendingPathComponent(moved.value)
            let current = try Data(contentsOf: file)
            #expect(current == Data(revised.utf8))
            #expect(throws: VaultWriterError.managedIdentity(moved)) {
                try writer.saveMarkdown(at: moved, text: header + "Three", expected: current)
            }
            #expect(try Data(contentsOf: file) == current)
            try writer.saveMarkdown(at: moved, text: revised + " more", expected: current)
            #expect(try Data(contentsOf: file) == Data((revised + " more").utf8))
        }
    }

    @Test func aKnownReplacementCannotVouchForAnOrphanedCaptureDraft() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let current = try writer.capture(source: source, page: 1, quote: "Known", reason: "", capturedWith: nil)
            let old = UUID()
            let draft = "---\nid: \(old.uuidString)\ncaptured_at: 2026-12-10T00:00:00Z\n---\nEarlier words."
            let copy = try writer.copyNote(markdown: draft, from: current)
            let file = root.appendingPathComponent(copy.value)
            let metadata = try NoteDocument(path: copy, bytes: Data(contentsOf: file)).metadata
            #expect(metadata.requiresCopyRecord && metadata.id != old && !metadata.isCapture)
            let log = try VaultActivityLog(bytes: Data(contentsOf: root.appendingPathComponent(activityPath)))
            #expect(!EvidenceAccess(log: log).allows(path: copy, documentID: metadata.id, isCapture: false))
        }
    }

    @Test func copyingADeletedDraftKeepsItsProseAndRetargetsTheRelativeCitation() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let activity = root.appendingPathComponent(activityPath)
            let path = try writer.capture(source: source, page: 2, quote: "Keep these words",
                                          reason: "An authored reason", capturedWith: outline, capturedWithID: UUID())
            let originalLog = try Data(contentsOf: activity)
            var markdown = try String(contentsOf: root.appendingPathComponent(path.value), encoding: .utf8)
            let opening = try #require(markdown.firstIndex(of: "\n"))
            markdown.insert(contentsOf: "topic: field notes\n", at: markdown.index(after: opening))
            try FileManager.default.removeItem(at: root.appendingPathComponent("Inbox"))
            let copy = try writer.copyNote(markdown: markdown + "\nDraft paragraph.\n", from: path)
            let document = try NoteDocument(path: copy, bytes: Data(contentsOf: root.appendingPathComponent(copy.value)))
            #expect(copy.parent == nil)
            #expect(document.metadata.id == nil)
            #expect(document.metadata.capturedAt == nil)
            #expect(document.metadata.capturedWith == nil && !document.markdown.contains("captured_with"))
            #expect(document.markdown.contains("> Keep these words"))
            #expect(document.markdown.contains("An authored reason"))
            #expect(document.markdown.contains("topic: field notes"))
            #expect(document.markdown.contains("Draft paragraph."))
            #expect(document.primaryCitation?.target == source)
            #expect(document.primaryCitation?.pdfPage == 2)
            #expect(try Data(contentsOf: activity) == originalLog)
        }
    }

    private func metadata(of path: VaultPath, in root: URL) throws -> NoteMetadata {
        NoteDocument.captureMetadata(in: try String(contentsOf: root.appendingPathComponent(path.value), encoding: .utf8))
    }

    private func catalog(in root: URL) throws -> SourceCatalog {
        try JSONDecoder().decode(SourceCatalog.self, from: Data(contentsOf: root.appendingPathComponent(catalogPath)))
    }
}
