import Foundation
import FolioWeftCore
import Testing
@testable import FolioWeft

@MainActor
struct WorkspaceResumeTests {
    private let home = VaultPath("Reading checklist.md")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let pdf = VaultPath("Sources/Field Reading Notes.pdf")!

    @Test func reopenRestoresOrderGraphAndEachTabsOwnPageWithoutSyntheticHistory() async throws {
        try await withWorkspaceCopy { vault in
            do {
                let session = try await vault.open()
                try #require(session.workspace?.rememberTabs == true && session.workspace?.keepDrafts == false)
                try #require(session.open(try #require(session.graph.node(at: pdf)), page: 2))
                try #require(session.open(try #require(session.graph.node(at: outline))))
                session.reader.go(to: 1)
                session.showGraph(.local)
                session.finishWorkspace()
                #expect(!FileManager.default.fileExists(atPath: vault.backup.path))
                let metadata = try String(contentsOf: vault.layout, encoding: .utf8)
                #expect(!metadata.contains("listeners have already seen"))
            }
            do {
                let reopened = try await vault.open()
                #expect(reopened.error == nil)
                #expect(reopened.tabPaths == [home, outline])
                #expect(reopened.activeTabPath == outline && reopened.graphTab.isSelected)
                #expect(reopened.graphScope == .local && reopened.reader.page == 1)
                #expect(reopened.navigationTarget(.back) == nil)
                reopened.selectTab(home)
                #expect(reopened.reader.source == pdf && reopened.reader.page == 2)
                reopened.closePDF()
                #expect(reopened.closeTab(outline))
                reopened.finishWorkspace()
            }
            let again = try await vault.open()
            #expect(again.tabPaths == [home] && again.reader.source == nil)
        }
    }

    @Test func stalePageAndMissingTabAreSkippedAndDisablingForgetsTheLayout() async throws {
        try await withWorkspaceCopy { vault in
            do {
                let session = try await vault.open()
                try #require(session.open(try #require(session.graph.node(at: pdf)), page: 2))
                try #require(session.open(try #require(session.graph.node(at: outline))))
                session.finishWorkspace()
            }
            try FileManager.default.removeItem(at: vault.root.appending(path: outline.value))
            let source = vault.root.appending(path: pdf.value)
            try (Data(contentsOf: source) + Data("\n% new edition".utf8)).write(to: source)
            do {
                let reopened = try await vault.open()
                #expect(reopened.tabPaths == [home])
                #expect(reopened.activeTabPath == home && reopened.reader.source == nil)
                reopened.configureWorkspace(rememberTabs: false, keepDrafts: false)
                try #require(reopened.open(try #require(reopened.graph.node(at: pdf)), page: 2))
                reopened.finishWorkspace()
                let record = try JSONDecoder().decode(WorkspaceRecord.self, from: Data(contentsOf: vault.layout))
                #expect(!record.rememberTabs && record.layout == nil)
            }
            let next = try await vault.open()
            #expect(next.workspace?.rememberTabs == false && next.reader.source == nil)
        }
    }

    @Test func interruptedWorkProtectsAnExternalEditAndRestoresQuickCaptureOnlyByChoice() async throws {
        try await withWorkspaceCopy { vault in
            let note = vault.root.appending(path: home.value)
            let draft = "Unfinished work e\u{301}\r\n"
            do {
                let session = try await vault.open()
                session.editorText = draft
                session.beginQuickCapture(fromGraph: false)
                session.quickCapture?.text = "One more idea"
                session.configureWorkspace(rememberTabs: false, keepDrafts: true)
                let attributes = try FileManager.default.attributesOfItem(atPath: vault.backup.path)
                #expect(attributes[.posixPermissions] as? Int == 0o600)
                #expect(try !String(contentsOf: vault.layout, encoding: .utf8).contains(draft))
                // Drop the session without the normal save/discard decision.
            }
            let external = Data("Edited elsewhere.\n".utf8)
            try external.write(to: note)
            do {
                _ = try await vault.open { count in
                    #expect(count == 2)
                    return .cancel
                }
                Issue.record("Cancel should leave the vault unopened.")
            } catch is CancellationError {}
            #expect(FileManager.default.fileExists(atPath: vault.backup.path))
            let recovered = try await vault.open { count in
                #expect(count == 2)
                return .recover
            }
            #expect(recovered.editorText.utf8.elementsEqual(draft.utf8))
            #expect(recovered.editorConflict && !recovered.saveEditor())
            #expect(recovered.quickCapture?.text == "One more idea" && recovered.quickCapture?.capturedWith == nil)
            try #require(recovered.saveEditorAsCopy())
            #expect(try Data(contentsOf: note) == external)
            let copy = try #require(recovered.activeTabPath)
            #expect(copy != home)
            #expect(try Data(contentsOf: vault.root.appending(path: copy.value)) == Data(draft.utf8))
            recovered.quickCapture = nil
            #expect(!FileManager.default.fileExists(atPath: vault.backup.path))
        }
    }

    @Test func optOutAndDiscardRemoveDraftsAndTheOldDirectoryCannotClaimANewVault() async throws {
        try await withWorkspaceCopy { vault in
            do {
                let session = try await vault.open()
                session.editorText = "Secret"
                session.configureWorkspace(rememberTabs: true, keepDrafts: true)
                #expect(FileManager.default.fileExists(atPath: vault.backup.path))
                session.configureWorkspace(rememberTabs: true, keepDrafts: false)
                #expect(!FileManager.default.fileExists(atPath: vault.backup.path))
                session.configureWorkspace(rememberTabs: true, keepDrafts: true)
            }
            do {
                let next = try await vault.open { _ in .discard }
                #expect(!next.hasUnsavedChanges && !FileManager.default.fileExists(atPath: vault.backup.path))
                next.editorText = "Another draft"
                next.configureWorkspace(rememberTabs: true, keepDrafts: true)
            }
            let old = vault.root.deletingLastPathComponent().appending(path: "Old")
            try FileManager.default.moveItem(at: vault.root, to: old)
            try FileManager.default.copyItem(at: old, to: vault.root)
            let clean = try await vault.open()
            #expect(!clean.hasUnsavedChanges && clean.workspace?.keepDrafts == false)
        }
    }

    @Test func disablingRecoverySurvivesInterruptedCleanupAndSwitchingBackReleasesTheLock() async throws {
        try await withWorkspaceCopy { vault in
            let session = try await vault.open()
            session.editorText = "No longer retained"
            session.configureWorkspace(rememberTabs: true, keepDrafts: true)
            let snapshot = try Data(contentsOf: vault.backup)
            session.configureWorkspace(rememberTabs: true, keepDrafts: false)
            session.finishWorkspace()
            session.stopRefreshing()
            // Simulate interruption between recording opt-out and unlinking.
            try snapshot.write(to: vault.backup)
            let next = try await vault.open()
            #expect(next.workspace?.keepDrafts == false && !next.hasUnsavedChanges)
            #expect(!FileManager.default.fileExists(atPath: vault.backup.path))
            #expect(session.workspace?.available == false)
        }
    }

    @Test func restoringAStandalonePDFDoesNotSelectABackgroundTab() async throws {
        try await withWorkspaceCopy { vault in
            do {
                let session = try await vault.open()
                try #require(session.closeTab(home))
                try #require(session.open(try #require(session.graph.node(at: pdf)), page: 2))
                try #require(session.open(try #require(session.graph.node(at: outline))))
                session.navigate(.back)
                try #require(session.activeTabPath == nil && session.reader.page == 2)
                session.finishWorkspace()
            }
            let reopened = try await vault.open()
            #expect(reopened.activeTabPath == nil && reopened.tabPaths == [outline])
            #expect(reopened.reader.source == pdf && reopened.reader.page == 2)
            #expect(reopened.navigationTarget(.back) == nil)
        }
    }

    @Test func aReplayedCaptureReceiptAndASavedNoteDoNotReturnAsDrafts() async throws {
        try await withWorkspaceCopy { vault in
            let text = "Save once."
            do {
                let session = try await vault.open()
                session.editorText = "Committed"
                session.beginQuickCapture(fromGraph: false)
                session.quickCapture?.text = text
                let id = try #require(session.quickCapture?.id)
                session.configureWorkspace(rememberTabs: true, keepDrafts: true)
                // Leave the local copy intact as if interrupted after commit.
                let writer = try VaultWriter(root: vault.root)
                try writer.captureText(text, capturedWith: home, id: id)
                let current = try Data(contentsOf: vault.root.appending(path: home.value))
                try writer.saveMarkdown([.init(path: home, expected: current, text: session.editorText)])
            }
            let reopened = try await vault.open()
            #expect(!reopened.hasUnsavedChanges && reopened.editorText == "Committed")
            #expect(!FileManager.default.fileExists(atPath: vault.backup.path))
            // A new, intentional capture of the same words has a different identity.
            reopened.beginQuickCapture(fromGraph: false)
            reopened.quickCapture?.text = text
            #expect(reopened.saveQuickCapture())
            let deadline = ContinuousClock.now + .seconds(10)
            while reopened.isRefreshing, .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(!reopened.isRefreshing)
            #expect(reopened.graph.nodes.filter(\.isTextCapture).count == 2)
        }
    }

    @Test func recoverBeforeRepairingALinkPresentOnlyInTheDraft() async throws {
        try await withWorkspaceCopy { vault in
            let link = "[Page](Sources/Field%20Reading%20Notes.pdf#page=2)"
            do {
                let session = try await vault.open()
                session.editorText += link
                session.configureWorkspace(rememberTabs: true, keepDrafts: true)
            }
            try FileManager.default.moveItem(at: vault.root.appending(path: pdf.value),
                                             to: vault.root.appending(path: "Sources/Moved.pdf"))
            let restored = try await vault.open { _ in .recover }
            #expect(restored.editorText.hasSuffix(link))
            #expect(restored.error?.contains("PDF moved") == true)
            try #require(restored.saveEditor())
            restored.error = nil
            await restored.refresh()
            #expect(restored.error == nil && restored.editorText.contains("Sources/Moved.pdf#page=2"))
            #expect(!FileManager.default.fileExists(atPath: vault.backup.path))
        }
    }

    @Test func aMissingFileSchedulesRecoveryAndCannotBeOverwritten() async throws {
        try await withWorkspaceCopy { vault in
            let source = vault.root.appending(path: home.value)
            let original = try Data(contentsOf: source)
            do {
                let session = try await vault.open()
                session.configureWorkspace(rememberTabs: true, keepDrafts: true)
                try FileManager.default.removeItem(at: source)
                await session.refresh()
                try #require(session.editorConflict)
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                while !FileManager.default.fileExists(atPath: vault.backup.path), .now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                try #require(FileManager.default.fileExists(atPath: vault.backup.path))
            }
            let restored = try await vault.open { _ in .recover }
            #expect(restored.editorConflict && Data(restored.editorText.utf8) == original)
            #expect(!restored.saveEditor())
            #expect(!FileManager.default.fileExists(atPath: source.path))
        }
    }

    @Test func aSecondInstanceAndAnInterruptedLocalWriteLeaveTheCompleteDraftIntact() async throws {
        try await withWorkspaceCopy { vault in
            let temp = vault.backup.appendingPathExtension("tmp")
            do {
                let session = try await vault.open()
                session.editorText = "Complete"
                session.configureWorkspace(rememberTabs: true, keepDrafts: true)
                let other = WorkspaceResume.load(root: vault.root, directory: vault.local)
                #expect(other.store == nil && other.drafts.count == 0 && other.warning != nil)
                try Data("Partial".utf8).write(to: temp)
            }
            let reopened = try await vault.open { _ in .recover }
            #expect(reopened.editorText == "Complete")
            #expect(!FileManager.default.fileExists(atPath: temp.path))
            reopened.discardAllChanges()
            #expect(!FileManager.default.fileExists(atPath: vault.backup.path))
        }
    }
}
