import Foundation
import GRDB
import Testing
@testable import FolioWeftCore

struct IndexTests {
    /// Each refresh puts a new file in the place of the index. The old one has no
    /// link left at that moment, and a note opened just then reported a blocked index.
    @Test func anIndexThatIsBeingReplacedIsNotABlockedOne() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            let folder = FileManager.default.temporaryDirectory.appending(path: "Index-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let index = folder.appending(path: "index.sqlite3")
            try Data("0".utf8).write(to: index)
            group.addTask {
                for number in 1...8_000 {
                    let next = folder.appending(path: "\(number)")
                    try Data("\(number)".utf8).write(to: next)
                    try #require(rename(next.path, index.path) == 0)
                }
            }
            group.addTask {
                while !Task.isCancelled { _ = try VaultIndex.requireSafeItem(at: index, allowRegularFile: true) }
            }
            try await group.next()
            group.cancelAll()
            try await group.waitForAll()
            // A second name for the index is still refused.
            try #require(link(index.path, folder.appending(path: "other").path) == 0)
            #expect(throws: VaultIndexError.self) { try VaultIndex.requireSafeItem(at: index, allowRegularFile: true) }
        }
    }

    private let fixture = DisposableVaultFixture.url
    private let talk = VaultPath("Inbox/A recognizable observation.md")!
    private let methods = VaultPath("Inbox/The sampling window.md")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let checklist = VaultPath("Reading checklist.md")!

    @Test func findsPurposeAndOtherRememberedTermsAcrossTheVault() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let outlineURL = root.appendingPathComponent(outline.value)
            let outlineText = try String(contentsOf: outlineURL, encoding: .utf8)
                .replacingOccurrences(of: "# Opening outline", with: "# Abendvortrag")
            try Data(outlineText.utf8).write(to: outlineURL)
            try index.rebuild()

            let found = try #require(index.search("Where was that passage for my talk?").first)
            #expect(try index.searchLibrary("Where was that passage for my talk?", limit: 10).terms == ["talk"])
            #expect(found.path == talk)
            #expect(found.reason?.hasPrefix("For my talk") == true)
            #expect(found.quote?.contains("already recognizes") == true)
            #expect(found.source == source)
            #expect(found.page == 1)
            #expect(try index.search("might fit my methods chapter").first?.path == methods)
            #expect(try index.search("Abendvortrag").first?.path == talk)
            #expect(try index.search("neighboring").map(\.path) == [checklist])
            #expect(try index.search("Opening outline").map(\.path).contains(outline))
            #expect(try index.search("Projects").map(\.path).contains(outline))
            #expect(Set(try index.search("Field Reading Notes").map(\.path)).isSuperset(of: [talk, methods, source]))
            #expect(try index.search("Where was my astronomy?").isEmpty)
            #expect(try index.search("???").isEmpty)
            #expect(try index.search(" \n ").map(\.path) == [methods, talk])
            #expect(try index.passages(for: source).map(\.page) == [2, 1])
            #expect(try index.search("", limit: 1).map(\.path) == [methods])
            let full = try index.search("Field Reading Notes")
            #expect(try index.search("Field Reading Notes", limit: 2) == Array(full.prefix(2)))
            #expect(try index.search("Field Reading Notes", limit: 0).isEmpty)

            let library = try index.searchLibrary("sampling", limit: 10).rows
            let ranked = try index.search("sampling")
            #expect(library.map(\.path) == ranked.map(\.path))
            let light = try index.graph(includingBodies: false)
            #expect(library.map(\.node) == ranked.compactMap { light.node(at: $0.path) })
            #expect(ranked.contains { !$0.body.isEmpty })
            #expect(library.allSatisfy { $0.node.body.isEmpty })
            #expect(library.first(where: { $0.path == methods })?.excerpt == nil)
            let excerpt = try #require(library.first(where: { $0.node.title == "Observation protocol" })?.excerpt)
            #expect(excerpt.contains("sampling passage"))
            #expect(!excerpt.contains(".md"))
            #expect(try index.searchLibrary("", limit: 1).rows.map(\.path) == [methods])
        }
    }

    @Test func libraryFiltersUseSavedFactsBeforeRankingAndPaging() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let quick = try VaultWriter(root: root).captureText("sampling window", capturedWith: nil)
            let file = root.appendingPathComponent(checklist.value)
            try Data("""
                A sampling window [[#Self]] [[Missing]] [[Also missing]]
                [one](Sources/Field%20Reading%20Notes.pdf#page=1)
                [two](Sources/Field%20Reading%20Notes.pdf#page=2)
                """.utf8).write(to: file)
            try index.rebuild()
            func paths(_ filter: LibraryFilter, _ query: String = "", limit: Int = 20) throws -> [VaultPath] {
                try index.searchLibrary(query, limit: limit, filter: filter).rows.map(\.path)
            }
            #expect(try paths(.quickCaptures) == [quick])
            #expect(try paths(.savedPassages) == [methods, talk])
            #expect(try paths(.pdfCitations) == [methods, talk, checklist])
            #expect(try paths(.unresolved) == [checklist])
            #expect(try paths(.all, "sampling", limit: 1) != [checklist])
            #expect(try paths(.unresolved, "sampling", limit: 1) == [checklist])
            #expect(try paths(.unresolved, "recognizable").isEmpty)
            let unlinked = try paths(.noBacklinks)
            #expect(unlinked.contains(checklist) && !unlinked.contains(talk) && !unlinked.contains(source))
            let ranked = try paths(.all, "sampling").filter { [methods, talk, checklist].contains($0) }
            #expect(try paths(.pdfCitations, "sampling") == ranked)
            try Data("No more links.".utf8).write(to: file)
            try index.refresh()
            #expect(try paths(.unresolved).isEmpty)
            #expect(try paths(.pdfCitations) == [methods, talk])
        }
    }

    @Test func aWeakCaptureMatchDoesNotBuryAnOrdinaryDecision() throws {
        try DisposableVaultFixture.withCopy { root in
            let note = "Decisions.md"
            try Data("# Sampling window decision\n\nWhy we changed the sampling window.".utf8)
                .write(to: root.appendingPathComponent(note))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.search("sampling window decision").first?.path.value == note)
        }
    }

    @Test func rebuildsFromCurrentFilesAndKeepsDirectAndSharedConnectionsDistinct() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let isolated = VaultPath("Sources/Isolated reader.pdf")!
            try FileManager.default.copyItem(
                at: root.appendingPathComponent(source.value), to: root.appendingPathComponent(isolated.value))
            try index.rebuild()
            let originalEdges = try index.edges()
            #expect(try index.nodes().count == 7)
            #expect(try index.connections(of: checklist).isEmpty)
            #expect(try index.connections(of: isolated).isEmpty)
            #expect(!originalEdges.contains { $0.from == talk && $0.to == outline })

            let connections = try index.connections(of: talk)
            #expect(connections.count == 3)
            let citation = try #require(connections.first { $0.kind == .outgoing }?.edge)
            #expect(citation.from == talk)
            #expect(citation.to == source)
            #expect(citation.kind == .citation)
            #expect(citation.origin == .markdown)
            #expect(citation.page == 1)
            #expect(citation.fragment == "page=1")
            let inbound = try #require(connections.first { $0.kind == .incoming })
            #expect(inbound.node.path == outline)
            #expect(inbound.edge?.from == outline)
            #expect(inbound.edge?.to == talk)
            #expect(inbound.edge?.kind == .ordinary)
            let shared = try #require(connections.first { $0.kind == .sharedSource })
            #expect(shared.node.path == methods)
            #expect(shared.sharedSource == source)

            let noteURL = root.appendingPathComponent(talk.value)
            let updated = try String(contentsOf: noteURL, encoding: .utf8)
                .replacingOccurrences(of: "For my talk", with: "For my résumé")
            try Data(updated.utf8).write(to: noteURL)
            try FileManager.default.removeItem(at: root.appendingPathComponent(VaultIndex.relativeDatabasePath))
            try index.rebuild()
            #expect(try index.search("What did I save for my resume?").first?.path == talk)
            #expect(try index.edges() == originalEdges)
            for path in [source.value, ".folioweft/activity.jsonl", ".folioweft/sources.json"] {
                #expect(try Data(contentsOf: root.appendingPathComponent(path))
                        == Data(contentsOf: fixture.appendingPathComponent(path)))
            }
        }
    }

    @Test func sourcePassageListUsesTheCaptureSourceAndOrdinaryNotesKeepTheirAvailableFallback() throws {
        try DisposableVaultFixture.withCopy { root in
            let supplemental = VaultPath("Sources/Supplemental reader.pdf")!
            let missing = VaultPath("Sources/Missing reader.pdf")!
            try FileManager.default.copyItem(
                at: root.appendingPathComponent(source.value), to: root.appendingPathComponent(supplemental.value))
            let methodsURL = root.appendingPathComponent(methods.value)
            let otherPage = supplemental.relativeLink(from: methods, fragment: "page=1")
            let edited = try String(contentsOf: methodsURL, encoding: .utf8).replacingOccurrences(
                of: "Might fit my methods chapter", with: "Compare with [this other reader](\(otherPage))")
            try Data(edited.utf8).write(to: methodsURL)
            let checklistURL = root.appendingPathComponent(checklist.value)
            let missingPage = missing.relativeLink(from: checklist, fragment: "page=1")
            let availablePage = supplemental.relativeLink(from: checklist, fragment: "page=2")
            let checklistBody = try String(contentsOf: checklistURL, encoding: .utf8)
                + "\n[Missing PDF](\(missingPage)) and [Supplemental PDF](\(availablePage)).\n"
            try Data(checklistBody.utf8).write(to: checklistURL)

            let index = try VaultIndex(root: root)
            try index.rebuild()
            let capture = try #require(index.search("this other reader").first(where: { $0.path == methods }))
            #expect(capture.source == source)
            #expect(capture.page == 2)
            #expect(try index.passages(for: source).map(\.path) == [methods, talk])
            #expect(try index.passages(for: supplemental).isEmpty)
            #expect(try index.connections(of: methods).contains {
                $0.kind == .outgoing && $0.node.path == supplemental && $0.edge?.page == 1
            })
            let ordinary = try #require(index.nodes().first(where: { $0.path == checklist }))
            #expect(ordinary.source == supplemental)
            #expect(ordinary.page == 2)
        }
    }

    @Test func skipsOnlyBadEncodingAndNeverRebindsItsLinksToAnotherNote() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let invalid = VaultPath("Invalid UTF-8.md")!
            let bytes = Data([0xff])
            try bytes.write(to: root.appendingPathComponent(invalid.value))
            try Data("Another".utf8).write(to: root.appendingPathComponent("Inbox/Invalid UTF-8.md"))
            let references = "[[Invalid UTF-8]] [bad](Invalid%20UTF-8.md) [[Absent]] [[Reading checklist]]"
            try Data(references.utf8).write(to: root.appendingPathComponent("Links.md"))
            try index.rebuild()
            #expect(try index.skippedNotes() == [invalid])
            let path = VaultPath("Links.md")!
            #expect(try index.issues(in: path).map(\.reason) == [.ambiguous, .missing, .unreadableTarget])
            #expect(try index.connections(of: path).map(\.node.path) == [checklist])
            #expect(try index.search("Where was that passage for my talk?").first?.path == talk)
            #expect(try Data(contentsOf: root.appendingPathComponent(invalid.value)) == bytes)
            try Data("Readable again".utf8).write(to: root.appendingPathComponent(invalid.value))
            try index.refresh()
            #expect(try index.skippedNotes().isEmpty)
            #expect(try index.connections(of: path).contains { $0.node.path == invalid })
        }
    }

    @Test func pendingTransactionCannotPublishAPartialGraph() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let prior = try index.graph()
            let journal = VaultPath(".folioweft/transaction.json")!
            try Data("changed".utf8).write(to: root.appendingPathComponent(talk.value))
            try Data().write(to: root.appendingPathComponent(journal.value))
            #expect(throws: VaultTransactionError.pendingRecovery(journal)) { try index.rebuild() }
            #expect(try index.graph() == prior)
            #expect(throws: VaultTransactionError.pendingRecovery(journal)) {
                try index.relationshipEvidence(around: checklist, limit: 5, maxBytes: 1024)
            }
        }
    }

    @Test func parallelReadsPreserveFileOrderAndHeaderBoundaries() throws {
        try DisposableVaultFixture.withCopy { root in
            let paths = (0..<19).map { VaultPath("Survey \($0).md")! }.sorted()
            for (i, path) in paths.enumerated() {
                let heading = i == 0 ? "  # Indented" : "# Site \(i)"
                let text = "\u{FEFF}---\r\nprivate_field: example\r\n---\r\n \t\r\n\(heading)\r\n[[Reading checklist]]\r\n---"
                try Data(text.utf8).write(to: root.appending(path: path.value))
            }
            // Check before SQL applies its own ordering.
            let snapshot = try VaultTransaction(root: root).withIndexAccess { inventory, read, resolve in
                try VaultIndexSnapshot(inventory: inventory, read: read, resolve: resolve)
            }
            let nodes = snapshot.entries.map(\.node).filter { paths.contains($0.path) }
            #expect(nodes.map(\.path) == paths)
            #expect(snapshot.edges.filter { paths.contains($0.from) }.map(\.from) == paths)
            let first = try #require(nodes.first)
            #expect(first.title == "Survey 0")
            #expect(first.body == " \t\r\n  # Indented\r\n[[Reading checklist]]\r\n---")
            #expect(nodes.last?.title == "Site 18")
        }
    }

    @Test func editedProjectionMatchesFullRebuildIncludingIncomingAndCapturedWith() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let text = """
                ---
                reasoning:
                  - supports: "Reading checklist.md"
                ---
                # RenamedTalkOutline

                [[Reading checklist#After|details]] [[Unavailable]]
                """
            try Data(text.utf8).write(to: root.appendingPathComponent(outline.value))
            try Data("[[Opening outline]]".utf8).write(to: root.appendingPathComponent(checklist.value))
            try index.refresh()
            let revised = try index.graph()
            #expect(revised.edges.contains { $0.from == outline && $0.to == checklist && $0.kind == .supports })
            #expect(revised.edges.contains { $0.from == outline && $0.fragment == "After" && $0.origin == .wikilink })
            #expect(!revised.edges.contains { $0.from == outline && $0.to == talk })
            let issues = try index.issues()
            #expect(issues.count == 1)
            let hits = try index.search("RenamedTalkOutline")
            #expect(Set(hits.map(\.path)) == Set([talk, outline]))
            try index.rebuild()
            #expect(try index.graph() == revised)
            #expect(try index.issues() == issues)
            #expect(try index.search("RenamedTalkOutline") == hits)
            // A new basename can turn yesterday's unique match into today's ambiguity.
            try Data().write(to: root.appendingPathComponent("Inbox/Reading checklist.md"))
            try index.refresh()
            #expect(try index.issues(in: outline).contains { $0.reason == .ambiguous })
            #expect(try !index.edges().contains { $0.from == outline && $0.origin == .wikilink })
            #expect(try index.edges().contains { $0.from == outline && $0.kind == .supports })
        }
    }

    @Test func additionsAndReciprocalEditsPreserveResolutionAndOrder() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            func put(_ path: String, _ text: String) throws {
                try Data(text.utf8).write(to: root.appendingPathComponent(path), options: .atomic)
            }
            try index.rebuild()
            try put("A.md", "[[B]]")
            try put("B.md", "[[A]]")
            try index.refresh()
            let a = VaultPath("A.md")!
            try put("A.md", """
                ---
                reasoning:
                  - supports: "Inbox/New.md"
                ---
                [[B]] [[Inbox/Other#heading]] [link](Future%20Note.md#part)
                """)
            try index.refresh()
            #expect(try index.issues(in: a).count == 3)
            #expect(try index.connections(of: a).map(\.kind) == [.outgoing, .incoming])
            try put("Future Note.md", "first")
            try put("Inbox/New.md", "second")
            try put("Inbox/Other.MD", "third")
            try index.refresh()
            let graph = try index.graph()
            let rows = try index.connections(of: a)
            #expect(rows.count == 5)
            #expect(try index.issues(in: a).isEmpty)
            try index.rebuild()
            #expect(try index.graph() == graph)
            #expect(try index.connections(of: a) == rows)
        }
    }

    @Test func equivalentUnicodeQueriesKeepTheIndexedSpellingAcrossReadersAndRefreshes() throws {
        try DisposableVaultFixture.withCopy { root in
            let cafe = VaultPath("Café.md")!
            let alternate = VaultPath("Cafe\u{301}.md")!
            let pdf = VaultPath("Sources/März.pdf")!
            let pdfAlternate = VaultPath("Sources/Ma\u{308}rz.pdf")!
            let bad = VaultPath("Ungültig.md")!
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            try FileManager.default.copyItem(at: root.appendingPathComponent(source.value),
                                             to: root.appendingPathComponent(pdf.value))
            let page = try writer.capture(source: pdf, page: 1, quote: "Unrelated.", reason: "", capturedWith: nil)
            try Data([0xff]).write(to: root.appendingPathComponent(bad.value))
            try index.rebuild()
            let text = "Observation [outline](Reading%20checklist.md) [[Unresolved reference]]"
            try Data(text.utf8).write(to: root.appendingPathComponent(cafe.value))
            try index.refresh()
            func verify(_ reader: VaultIndex) throws {
                let actual = try #require(try reader.nodes().first { $0.path == cafe }?.path)
                let expected = try reader.relationshipEvidence(around: actual, limit: 10, maxBytes: 8192)
                #expect(expected.links.map(\.to) == [checklist])
                for path in [cafe, alternate] {
                    let facts = try reader.relationshipEvidence(around: path, limit: 10, maxBytes: 8192)
                    #expect(try facts.json() == expected.json())
                    #expect(try reader.connections(of: path).map(\.node.path) == [checklist])
                    #expect(try reader.issues(in: path).map(\.destination) == ["Unresolved reference"])
                    #expect(try reader.relatedNotes(to: path, limit: 5).contains { $0.path == talk })
                    #expect(try reader.explanation(first: path, second: talk).first.path == actual)
                }
                #expect(try reader.passages(for: pdf).map(\.path) == [page])
                #expect(try reader.passages(for: pdfAlternate).map(\.path) == [page])
                #expect(try reader.issues(in: bad).map(\.reason) == [.invalidUTF8])
                #expect(try reader.connections(of: VaultPath("CAFÉ.md")!).isEmpty)
            }
            try verify(index)
            try verify(VaultIndex(root: root))
            try index.rebuild()
            try verify(index)
        }
    }

    @Test func equivalentSpellingsShareWordsWithoutChangingTheNoteOrRevision() throws {
        try DisposableVaultFixture.withCopy { root in
            let name = "Άρτεμις"
            let bytes = Data(name.decomposedStringWithCanonicalMapping.utf8)
            let first = VaultPath("First note.md")!
            let second = VaultPath("Second note.md")!
            try bytes.write(to: root.appendingPathComponent(first.value))
            try Data(name.utf8).write(to: root.appendingPathComponent(second.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let hits = try index.search(name)
            #expect(hits.map(\.path) == [first, second])
            #expect(try index.search(name.decomposedStringWithCanonicalMapping) == hits)
            let node = try #require(hits.first)
            #expect(Data(node.body.utf8) == bytes)
            #expect(node.revision == SourceObservation.digest(of: bytes))
            #expect(try index.relatedNotes(to: first, limit: 1).first?.path == second)
        }
    }

    @Test(arguments: ["Café", "Άρτεμις"])
    func captureContextFollowsCanonicalUnicodeSpellingOnInsertionAndEdit(name: String) throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let path = name + ".md"
            let provenance = path.decomposedStringWithCanonicalMapping
            let capture = root.appendingPathComponent(talk.value)
            let text = try String(contentsOf: capture, encoding: .utf8)
                .replacingOccurrences(of: outline.value, with: provenance)
            try Data(text.utf8).write(to: capture)
            try index.rebuild()
            for heading in ["FirstTerm", "ChangedTerm"] {
                try Data("# \(heading)".utf8).write(to: root.appendingPathComponent(path), options: .atomic)
                try index.refresh()
                let hits = try index.search(heading)
                #expect(hits.contains { $0.path == talk })
                let byName = try index.search(name)
                #expect(byName.contains { $0.path == talk })
                #expect(byName.contains { $0.path.value == path })
                #expect(try index.search(name.decomposedStringWithCanonicalMapping) == byName)
                try index.rebuild()
                #expect(try index.search(heading) == hits)
                #expect(try index.search(name) == byName)
            }
        }
    }

    @Test func onlyAPureReadOfAReplacedIndexCanRestart() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            try index.rebuild()
            // Replace the real file and inject the observed error at the read
            // boundary so the test doesn't depend on thread scheduling.
            let lostFile = DatabaseError(resultCode: .SQLITE_IOERR_VNODE)
            var attempts = 0
            let found = try index.readSnapshot { db -> Bool in
                attempts += 1
                if attempts == 1 {
                    try Data("New note".utf8).write(to: root.appending(path: "New.md"))
                    try index.rebuild()
                    throw lostFile
                }
                return try Int.fetchOne(db, sql: "SELECT count(*) FROM node WHERE path = 'New.md'") == 1
            }
            #expect(found && attempts == 2)

            attempts = 0
            #expect(throws: DatabaseError.self) {
                try index.readSnapshot { _ in
                    attempts += 1
                    throw lostFile
                }
            }
            #expect(attempts == 1)

            attempts = 0
            #expect(throws: DatabaseError.self) {
                try index.read { _ in
                    attempts += 1
                    try index.rebuild()
                    throw lostFile
                }
            }
            #expect(attempts == 1)
        }
    }

    @Test func excludesHiddenAndLinkedItemsAndRejectsUnsafeDatabasePaths() throws {
        #expect(throws: VaultConventionError.missingDisposableMarker) { try VaultIndex(root: fixture) }
        try DisposableVaultFixture.withCopy { root in
            let manager = FileManager.default
            let index = try VaultIndex(root: root)
            let original = fixture.appendingPathComponent(checklist.value)
            let baseline = try Data(contentsOf: original)
            try manager.createSymbolicLink(at: root.appendingPathComponent("Linked note.md"), withDestinationURL: original)
            try manager.createSymbolicLink(
                at: root.appendingPathComponent("Linked folder"), withDestinationURL: fixture)
            try manager.createSymbolicLink(
                at: root.appendingPathComponent("Sources/Linked source.pdf"),
                withDestinationURL: fixture.appendingPathComponent(source.value))
            try Data("# Invisible".utf8).write(to: root.appendingPathComponent(".Hidden.md"))
            try manager.createDirectory(at: root.appendingPathComponent("Projects/Talk/Empty"),
                                        withIntermediateDirectories: false)
            try manager.createDirectory(at: root.appendingPathComponent("Projects/.Hidden"),
                                        withIntermediateDirectories: false)

            let database = root.appendingPathComponent(VaultIndex.relativeDatabasePath)
            try manager.createSymbolicLink(at: database, withDestinationURL: original)
            #expect(throws: VaultIndexError.self) { try index.rebuild() }
            #expect(try Data(contentsOf: original) == baseline)
            try manager.removeItem(at: database)
            let sidecar = URL(fileURLWithPath: database.path + "-wal")
            try manager.createSymbolicLink(at: sidecar, withDestinationURL: root.appendingPathComponent("Missing"))
            #expect(throws: VaultIndexError.self) { try index.rebuild() }
            try manager.removeItem(at: sidecar)

            let folders = try index.rebuild()
            #expect(folders.map(\.value) == ["Inbox", "Projects", "Projects/Talk", "Projects/Talk/Empty",
                                             "Sources", "Thesis", "Thesis/Methods"])
            #expect(try index.nodes().count == 6)
            #expect(try index.search("Invisible").isEmpty)
            try manager.removeItem(at: root.appendingPathComponent(".folioweft/disposable"))
            #expect(throws: VaultConventionError.missingDisposableMarker) { try index.rebuild() }
        }
    }
}

enum DisposableVaultFixture {
    static let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Examples/Reading Vault", isDirectory: true)

    static func withCopy(_ use: (URL) throws -> Void) throws {
        let (temporary, root) = try makeCopy()
        defer { try? FileManager.default.removeItem(at: temporary) }
        try use(root)
    }

    static func withAsyncCopy(_ use: (URL) async throws -> Void) async throws {
        let (temporary, root) = try makeCopy()
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await use(root)
    }

    private static func makeCopy() throws -> (temporary: URL, root: URL) {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory.appendingPathComponent("FolioWeftTests-\(UUID().uuidString)")
        try manager.createDirectory(at: temporary, withIntermediateDirectories: false)
        let root = temporary.appendingPathComponent("Vault", isDirectory: true)
        do {
            try manager.copyItem(at: url, to: root)
            try Data().write(to: root.appendingPathComponent(".folioweft/disposable"))
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
        return (temporary, root)
    }
}
