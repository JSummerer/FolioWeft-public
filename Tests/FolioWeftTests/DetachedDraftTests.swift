import Foundation
import FolioWeftCore
import Testing
@testable import FolioWeft

@MainActor
struct DetachedDraftTests {
    private let checklist = VaultPath("Reading checklist.md")!
    private let passage = VaultPath("Inbox/A recognizable observation.md")!

    private func withTwoTabs(_ use: (VaultSession, UUID, UUID) async throws -> Void) async throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Reading Vault", isDirectory: true)
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("DetachedDraftTests-\(UUID().uuidString)")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let vault = folder.appendingPathComponent("Vault")
        try manager.copyItem(at: fixture, to: vault)
        try Data().write(to: vault.appendingPathComponent(".folioweft/disposable"))
        let session = try await VaultSession.open(root: vault, model: nil,
                                                  historyDirectory: folder.appendingPathComponent("History"))
        let detached = try #require(session.tabID(for: checklist))
        try #require(session.openCapturedWith(passage))
        let active = try #require(session.tabID(for: passage))
        try await use(session, detached, active)
    }

    @Test func savingTheDetachedDraftLeavesTheReaderDraftAndFileAlone() async throws {
        try await withTwoTabs { session, detached, active in
            let checklistURL = session.root.appendingPathComponent(checklist.value)
            let passageURL = session.root.appendingPathComponent(passage.value)
            let original = try Data(contentsOf: passageURL)
            await session.filing.preparation?.value
            let review = try #require(session.filing.review)
            let quickText = "# Checklist\r\n\r\n- [ ] Café\r\n"
            session.edit(quickText, at: checklist, tab: detached)
            #expect(session.filing.review?.id == review.id)
            let readerText = session.editorText + "\n**Keep this in the reader.**"
            session.edit(readerText, at: passage, tab: active)
            #expect(session.filing.review == nil)
            #expect(session.isDirty(checklist))
            #expect(session.isDirty(passage))
            #expect(!session.closeTab(checklist))

            try #require(session.saveTab(checklist))
            #expect(try Data(contentsOf: checklistURL) == Data(quickText.utf8))
            #expect(!session.isDirty(checklist))
            #expect(session.activeTabPath == passage)
            #expect(session.editorText == readerText)
            #expect(session.isDirty(passage))
            #expect(try Data(contentsOf: passageURL) == original)

            // Swift String equality would miss a byte-only change to the accent.
            let decomposed = quickText.decomposedStringWithCanonicalMapping
            session.edit(decomposed, at: checklist, tab: detached)
            #expect(session.isDirty(checklist))
            try #require(session.saveTab(checklist))
            #expect(try Data(contentsOf: checklistURL) == Data(decomposed.utf8))
            session.selectTab(checklist)
            #expect(session.editorText.utf8.elementsEqual(decomposed.utf8))
            #expect(session.draft(at: passage, tab: active) == readerText)
        }
    }

    @Test(arguments: [true, false])
    func externalEditSurvivesDetachedSaveAndCopyRecovery(refreshBeforeSave: Bool) async throws {
        try await withTwoTabs { session, detached, active in
            let url = session.root.appendingPathComponent(checklist.value)
            let local = "My **local** draft.\r\n"
            let external = "Edited elsewhere.\n"
            let readerText = session.editorText + "\nStill writing here."
            session.editorText = readerText
            session.edit(local, at: checklist, tab: detached)
            try Data(external.utf8).write(to: url, options: .atomic)

            if refreshBeforeSave {
                await session.refresh()
                #expect(session.activeTabPath == passage)
                #expect(!session.editorConflict)
                #expect(session.hasConflict(at: checklist))
            } else {
                #expect(!session.hasConflict(at: checklist))
            }
            #expect(!session.saveTab(checklist))
            #expect(session.hasConflict(at: checklist))
            #expect(!session.hasConflict(at: passage))
            #expect(session.draft(at: checklist, tab: detached) == local)
            #expect(try Data(contentsOf: url) == Data(external.utf8))

            session.error = nil
            session.selectTab(checklist)
            try #require(session.editorConflict)
            try #require(session.saveEditorAsCopy())
            let copy = try #require(session.activeTabPath)
            #expect(copy != checklist)
            #expect(try Data(contentsOf: session.root.appendingPathComponent(copy.value)) == Data(local.utf8))
            #expect(try Data(contentsOf: url) == Data(external.utf8))
            #expect(session.draft(at: checklist, tab: detached) == external)
            #expect(!session.hasConflict(at: checklist))
            #expect(!session.isDirty(checklist))
            #expect(session.draft(at: passage, tab: active) == readerText)
            #expect(session.isDirty(passage))
        }
    }

    @Test func leavingOnlyCoversTheExactDraftsAtTheTimeOfTheDecision() async throws {
        try await withTwoTabs { session, detached, _ in
            let clean = session.pendingDrafts
            let composed = "Café"
            session.edit(composed, at: checklist, tab: detached)
            let approved = session.pendingDrafts
            #expect(clean != approved)
            session.edit(composed.decomposedStringWithCanonicalMapping, at: checklist, tab: detached)
            #expect(approved != session.pendingDrafts)
            session.edit(composed, at: checklist, tab: detached)
            #expect(approved == session.pendingDrafts)
            session.quickCapture = QuickCaptureDraft(capturedWith: nil)
            session.quickCapture?.text = "Another draft"
            #expect(approved != session.pendingDrafts)
        }
    }

    private func settle(_ session: VaultSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !session.indexingEdits.isEmpty && session.error == nil && .now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(session.error == nil)
        try #require(session.indexingEdits.isEmpty)
    }

    @Test(arguments: [1, 5_000])
    func twoSavesPublishTheLatestFileAndLeaveMoreTypingAlone(lines: Int) async throws {
        try await withTwoTabs { session, detached, active in
            let url = session.root.appendingPathComponent(checklist.value)
            let text = String(repeating: "Draft with café and 🌊.\r\n", count: lines)
            let first = text + "[Draft](Projects/Talk/Opening%20outline.md)\r\n"
            let second = text + "[Second](Inbox/A%20recognizable%20observation.md)\r\n"
            session.edit(first, at: checklist, tab: detached)
            try #require(session.saveAndContinueEditing(checklist))
            #expect(try Data(contentsOf: url) == Data(first.utf8))
            #expect(session.indexingEdits.contains(checklist))
            #expect(!session.isDirty(checklist))
            let priorResult = try #require(session.graph.node(at: checklist))
            #expect(!session.openSearchResult(priorResult))
            await Task.yield()
            session.edit(second, at: checklist, tab: detached)
            let saved = session.saveAndContinueEditing(checklist)
            try #require(saved, "\(session.error ?? "Second save failed")")
            #expect(try Data(contentsOf: url) == Data(second.utf8))
            session.edit(second + "Still writing", at: checklist, tab: detached)
            let reader = session.editorText + "\nIndependent"
            session.edit(reader, at: passage, tab: active)
            try await settle(session)
            #expect(session.activeTabPath == passage)
            #expect(session.editorText == reader)
            #expect(session.draft(at: checklist, tab: detached) == second + "Still writing")
            #expect(session.isDirty(checklist))
            #expect(!session.hasConflict(at: checklist))
            #expect(session.connections.contains { $0.node.path == checklist })
            #expect(!session.openSearchResult(priorResult))
            #expect(try Data(contentsOf: url) == Data(second.utf8))
        }
    }

    @Test func externalChangeDuringPublicationDoesNotReplaceFurtherTyping() async throws {
        try await withTwoTabs { session, detached, _ in
            let url = session.root.appendingPathComponent(checklist.value)
            let text = String(repeating: "Large draft\n", count: 12_000)
            session.edit(text, at: checklist, tab: detached)
            try #require(session.saveAndContinueEditing(checklist))
            session.edit(text + "Local", at: checklist, tab: detached)
            try Data("Outside\n".utf8).write(to: url, options: .atomic)
            try await settle(session)
            #expect(session.hasConflict(at: checklist))
            #expect(session.draft(at: checklist, tab: detached) == text + "Local")
            #expect(!session.saveAndContinueEditing(checklist))
            #expect(try Data(contentsOf: url) == Data("Outside\n".utf8))
        }
    }

    @Test func aPreparedListingCannotPublishAnEarlierFilesLinks() async throws {
        try await withTwoTabs { session, _, _ in
            let url = session.root.appendingPathComponent(passage.value)
            let original = try Data(contentsOf: url)
            let index = try VaultIndex(root: session.root)
            let listing = try WorkspaceListing(index: index, folders: [])
            let prepared = try EditorRefresh(listing: listing, index: index,
                                             saved: [passage: original], active: passage)
            func check() throws -> NoteDocument? {
                try prepared.checkedNotes([passage]) { path, _ in
                    try? NoteDocument(path: path, bytes: Data(contentsOf: url))
                }[passage]
            }
            #expect(try check()?.markdown.utf8.elementsEqual(original) == true)
            try Data("[Log](../Reading%20checklist.md)\r\n".utf8).write(to: url, options: .atomic)
            #expect(throws: EditorRefresh.Superseded.self) { try check() }
            await session.refresh()
            #expect(session.activeNote?.markdown == "[Log](../Reading%20checklist.md)\r\n")
            #expect(session.connections.contains { $0.kind == .outgoing && $0.node.path == checklist })
            try FileManager.default.removeItem(at: url)
            #expect(throws: EditorRefresh.Superseded.self) { try check() }
        }
    }

    @Test(arguments: [false, true])
    func aJustSavedFileThatDisappearsKeepsARecoverableCopy(_ unreadable: Bool) async throws {
        try await withTwoTabs { session, detached, _ in
            let file = session.root.appendingPathComponent(checklist.value)
            let text = String(repeating: "Large draft 🎶\r\n", count: 10_000)
            session.edit(text, at: checklist, tab: detached)
            try #require(session.saveAndContinueEditing(checklist))
            try #require(session.isRefreshing)
            if unreadable {
                try Data([0xff, 0x80]).write(to: file, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: file)
            }
            try await settle(session)
            try #require(session.hasConflict(at: checklist))
            #expect(session.isDirty(checklist))
            #expect(!session.closeTab(checklist))
            #expect(session.draft(at: checklist, tab: detached)?.utf8.elementsEqual(text.utf8) == true)
            session.selectTab(checklist)
            try #require(session.saveEditorAsCopy(), "\(session.error ?? "Could not save copy")")
            let copy = try #require(session.activeTabPath)
            #expect(copy != checklist)
            #expect(session.editorText.hasSuffix(text))
            if unreadable {
                #expect(try Data(contentsOf: file) == Data([0xff, 0x80]))
            } else {
                #expect(!FileManager.default.fileExists(atPath: file.path))
            }
        }
    }

    @Test func editingALinkedNoteLeavesTheReaderAndItsDraftInPlace() async throws {
        try await withTwoTabs { session, _, active in
            let target = VaultPath("Projects/Talk/Opening outline.md")!
            let file = session.root.appendingPathComponent(target.value)
            let before = try Data(contentsOf: file)
            let page = session.reader.page
            let source = session.reader.source
            let connections = session.connectionsVersion
            let readerDraft = session.editorText + "\nKeep the comparison here."
            session.edit(readerDraft, at: passage, tab: active)
            let tab = try #require(session.tabForQuickEdit(target))
            let draft = String(decoding: before, as: UTF8.self) + "\nA small correction."
            session.edit(draft, at: target, tab: tab)
            #expect(session.tabForQuickEdit(target) == tab)
            #expect(session.draft(at: target, tab: tab) == draft)
            #expect(session.tabPaths.filter { $0 == target }.count == 1)
            #expect(session.connectionsVersion == connections)
            #expect(session.editorText == readerDraft)
            #expect(session.activeTabPath == passage)
            #expect(session.reader.page == page && session.reader.source == source)
            #expect(try Data(contentsOf: file) == before)
            #expect(session.tabForQuickEdit(VaultPath("Sources/Field Reading Notes.pdf")!) == nil)
            #expect(session.activeTabPath == passage)
        }
    }

    @Test func aLateCallbackCannotEditAnotherTabOrAReopenedPath() async throws {
        try await withTwoTabs { session, detached, active in
            let original = session.editorText
            session.edit("Wrong tab", at: passage, tab: detached)
            #expect(session.draft(at: passage, tab: detached) == nil)
            #expect(session.editorText == original)
            try #require(session.closeTab(checklist))
            session.edit("After close", at: checklist, tab: detached)
            #expect(session.tabID(for: checklist) == nil)
            #expect(!session.hasUnsavedChanges)

            try #require(session.openCapturedWith(checklist))
            let reopened = try #require(session.tabID(for: checklist))
            #expect(reopened != detached)
            session.edit("New draft", at: checklist, tab: reopened)
            session.edit("Old callback", at: checklist, tab: detached)
            #expect(session.draft(at: checklist, tab: detached) == nil)
            #expect(session.editorText == "New draft")
            #expect(session.draft(at: passage, tab: active) == original)
        }
    }
}
