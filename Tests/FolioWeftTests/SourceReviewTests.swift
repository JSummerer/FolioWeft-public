import Foundation
import FolioWeftCore
import Testing
@testable import FolioWeft

@MainActor
struct SourceReviewTests {
    private let pdf = VaultPath("Sources/Field Reading Notes.pdf")!
    private let methods = VaultPath("Thesis/Methods/Observation protocol.md")!
    private let capture = VaultPath("Inbox/The sampling window.md")!
    private let field = VaultPath("Field record.md")!
    private let secondary = VaultPath("Survey.md")!
    private let citation = "[salinity](Sources/Field%20Reading%20Notes.pdf#page=2)"

    @Test func repeatedLinksFollowTheSelectedOccurrenceThroughUnsavedTextAndRefuseUncertainJumps() async throws {
        try await withWorkspaceCopy { vault in
            let writing = WritingWindows()
            let claim = "🐚 Compare \(citation) with \(citation) and [[Field Reading Notes.pdf#page=1]]."
            let saved = "# Field record\n\n" + claim + "\n"
            let url = vault.root.appending(path: field.value)
            try Data(saved.utf8).write(to: url)
            let session = try await vault.open(writing: writing)
            defer { session.stopRefreshing() }
            await session.waitForPDFSearch()
            let source = try #require(session.graph.node(at: pdf))
            let note = try #require(session.graph.node(at: field))
            try #require(session.open(note))
            let draft = "New tide 🌅\n\n" + saved
            session.editorText = draft
            try #require(session.open(source, page: 1))
            let uses = try await session.sourceUses(of: pdf)
            let page = SourceUseList(uses, page: 2)
            #expect(page.savedByPage == [2: [capture]])
            let place = try #require(page.writing.first { $0.use.note == field })
            #expect(place.paths.count == 2 && place.paths[0].id != place.paths[1].id)
            let route = try #require(place.paths.last?.route)
            try await session.followUse(place.use, route: route, in: uses, pdf: pdf)
            let focus = try #require(writing.main.linkFocus)
            #expect(focus.paragraph == (draft as NSString).range(of: citation, options: .backwards))
            #expect(focus.expectedText == draft && session.editorText == draft)
            #expect(session.isDirty(field) && session.reader.page == 2)
            #expect(try String(contentsOf: url, encoding: .utf8) == saved)

            for text in [draft + "\n" + claim, "~~~\n" + saved + "~~~", "New draft"] {
                session.editorText = text
                try #require(session.open(source, page: 1))
                await #expect(throws: SavedPlace.Changed.self) {
                    try await session.followUse(place.use, route: route, in: uses, pdf: pdf)
                }
                #expect(session.reader.page == 1 && session.editorText == text)
            }
            session.editorText = draft
            try Data("Changed on disk".utf8).write(to: url, options: .atomic)
            await #expect(throws: EvidenceError.self) {
                try await session.followUse(place.use, route: route, in: uses, pdf: pdf)
            }
            #expect(session.reader.page == 1 && session.editorText == draft)
        }
    }

    @Test func renamingEvidenceRetiresJudgmentUndo() async throws {
        try await withWorkspaceCopy { vault in
            for path in [field, secondary] {
                try Data(path.name.utf8).write(to: vault.root.appending(path: path.value))
            }
            let session = try await vault.open()
            defer { session.stopRefreshing() }
            let evidence = try #require(session.graph.node(at: field))
            let claim = try #require(session.graph.node(at: secondary))
            try session.changeJudgment(from: evidence, to: claim, kind: .supports, claim: nil)
            await session.refresh()
            try #require(session.judgmentUndo != nil)
            try session.renameNote(field, to: "Fieldwork", revision: session.revision(of: field))
            #expect(session.graph.judgments(from: VaultPath("Fieldwork.md")!).first?.to == secondary)
            #expect(session.judgmentUndo == nil)
        }
    }

    @Test func anUnrelatedRenameKeepsUndoUntilTheClaimChanges() async throws {
        try await withWorkspaceCopy { vault in
            let session = try await vault.open()
            defer { session.stopRefreshing() }
            let evidence = try #require(session.graph.node(at: capture))
            let claim = try #require(session.graph.node(at: methods))
            try session.changeJudgment(from: evidence, to: claim, kind: .supports, claim: nil)
            await session.refresh()
            let checklist = VaultPath("Reading checklist.md")!
            try session.renameNote(checklist, to: "Reading list", revision: session.revision(of: checklist))
            try #require(session.judgmentUndo != nil)
            let url = vault.root.appending(path: methods.value)
            try Data("Revised claim".utf8).write(to: url, options: .atomic)
            await session.refresh()
            #expect(session.judgmentUndo == nil)
            #expect(throws: EvidenceError.self) { try session.undoJudgment() }
            #expect(try String(contentsOf: url, encoding: .utf8) == "Revised claim")
        }
    }

    @Test func ownerGestureAndUndoFollowTheClaimWithoutEditingTheCitingNote() async throws {
        try await withWorkspaceCopy { vault in
            let writing = WritingWindows()
            let session = try await vault.open(writing: writing)
            defer { session.stopRefreshing() }
            await session.waitForPDFSearch()
            let source = try #require(session.graph.node(at: pdf))
            let note = try #require(session.graph.node(at: methods))
            let quote = try #require(session.graph.node(at: capture))
            let captureURL = vault.root.appending(path: capture.value)
            let original = try Data(contentsOf: captureURL)
            try #require(session.open(source, page: 1))
            let uses = try await session.sourceUses(of: pdf)
            let claim = try #require(uses.places.first { $0.note == methods && $0.routes.first?.via == capture })
            try session.changeJudgment(from: quote, to: note, kind: .supports, claim: claim.range)
            await session.refresh()
            let edge = try #require(session.graph.judgments(from: capture).first)
            #expect(edge.kind == .supports && edge.to == methods)
            #expect(session.judgmentStatus(edge).standing == .ownerSet)
            #expect(session.judgmentStatus(edge).claimRange == claim.range)
            #expect(session.graph.node(at: methods) == note)
            let updated = try await session.sourceUses(of: pdf)
            try await session.followJudgment(edge, in: updated, pdf: pdf)
            #expect(session.activeTabPath == methods && session.reader.page == 2)
            #expect(writing.main.linkFocus?.paragraph == claim.range)
            session.editorText += "An unsaved claim."
            #expect(throws: EvidenceError.self) { try session.undoJudgment() }
            session.editorText = try String(contentsOf: vault.root.appending(path: methods.value), encoding: .utf8)
            try session.undoJudgment()
            await session.refresh()
            #expect(session.graph.judgments(from: capture).isEmpty)
            #expect(try Data(contentsOf: captureURL) == original)
        }
    }

    @Test func aReopenLeadIsOptionalQuietDuringTypingAndDismissibleAcrossLaunches() async throws {
        try await withWorkspaceCopy { vault in
            // A new document isolates this pair from the example's two
            // captures, which correctly take priority over ordinary links.
            let bytes = try Data(contentsOf: vault.root.appending(path: pdf.value))
            try (bytes + Data("\n% new survey\n".utf8)).write(to: vault.root.appending(path: "Sources/Survey.pdf"))
            let survey = "[salinity](Sources/Survey.pdf#page=2)"
            let anchor = "Revisit the timing of the tide. \(survey)"
            let other = "Fluctuations followed the rainfall. \(survey)"
            try Data(anchor.utf8).write(to: vault.root.appending(path: field.value))
            try Data(other.utf8).write(to: vault.root.appending(path: secondary.value))
            do {
                let session = try await vault.open()
                defer { session.stopRefreshing() }
                try #require(session.open(try #require(session.graph.node(at: field))))
                let reading = session.returnReading
                await reading.waitForResult()
                #expect(session.workspace?.passages?.enabled == false && reading.visible == nil)
                session.configureReopenPassages(true)
                session.editorText += "Now writing."
                await reading.waitForResult()
                #expect(reading.visible == nil)
                session.editorText = anchor
                try #require(session.open(try #require(session.graph.node(at: VaultPath("Reading checklist.md")!))))
                session.selectTab(field)
                await reading.waitForResult()
                let result = try #require(reading.visible)
                #expect(result.note == secondary && result.reason == .samePage)
                reading.setDismissed(true, in: session)
                reading.setDismissed(false, in: session)
                #expect(!reading.dismissed && session.workspace?.passages?.dismissed.contains(result) == false)
                reading.setDismissed(true, in: session)
                #expect(session.finishWorkspace() == nil)
            }
            let writing = WritingWindows()
            let session = try await vault.open(writing: writing)
            defer { session.stopRefreshing() }
            await session.returnReading.waitForResult()
            #expect(session.activeTabPath == field && session.workspace?.passages?.enabled == true)
            #expect(session.returnReading.visible == nil)
            let updated = "Early estimates.\n\n" + other
            try Data(updated.utf8).write(to: vault.root.appending(path: secondary.value), options: .atomic)
            await session.refresh()
            try #require(session.open(try #require(session.graph.node(at: VaultPath("Reading checklist.md")!))))
            session.selectTab(field)
            await session.returnReading.waitForResult()
            let result = try #require(session.returnReading.visible)
            await session.followReturnPassage(result)
            #expect(session.activeTabPath == secondary && session.reader.page == 2)
            #expect(writing.main.linkFocus?.paragraph == (updated as NSString).range(of: other))
            await session.returnReading.waitForResult()
            #expect(session.returnReading.visible == nil)
            session.configureReopenPassages(false)
            #expect(session.returnReading.visible == nil)
        }
    }
}
