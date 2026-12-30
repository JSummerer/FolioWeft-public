import AppKit
import SwiftUI

@MainActor
final class WorkspaceAppDelegate: NSObject, NSApplicationDelegate {
    weak var session: VaultSession?

    private func finishForTermination(_ session: VaultSession) -> Bool {
        guard WorkspaceCloseGuard.finish(session) else { return false }
        session.stopRefreshing()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session else { return .terminateNow }
        if session.isImportingPDF {
            Task {
                let imported = await session.waitForPDFImport()
                sender.reply(toApplicationShouldTerminate: imported && finishForTermination(session))
            }
            return .terminateLater
        }
        return finishForTermination(session) ? .terminateNow : .terminateCancel
    }
}

/// Keep SwiftUI's window delegate in charge of window management while asking
/// about unsaved files on a native title-bar close, including the red close button.
struct WorkspaceCloseGuard: View {
    let session: VaultSession
    let closeSelectedTab: () -> Bool

    /// Reading `hasUnsavedChanges` inside this leaf view keeps `isDocumentEdited`
    /// synchronized without invalidating `ReaderWorkspace`.
    var body: some View {
        Bridge(session: session, hasUnsavedChanges: session.hasUnsavedChanges, closeSelectedTab: closeSelectedTab)
    }

    /// A popover can briefly clear SwiftUI focus while its workspace is still the key window.
    /// Route Command-W by the actual window so this transition cannot close the entire reader.
    static func closeTabOrWindow() {
        guard let window = NSApp.keyWindow else { return }
        if let guardView = window.delegate as? GuardView, guardView.closeSelectedTab?() == true { return }
        window.performClose(nil)
    }

    @MainActor
    static func mayLeave(_ session: VaultSession) -> Bool {
        guard session.hasUnsavedChanges else { return true }
        let alert = NSAlert()
        alert.messageText = "Save your changes?"
        alert.informativeText = "The workspace has unsaved drafts."
        alert.addButton(withTitle: "Save All")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return session.saveAllEditors()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    @MainActor
    static func finish(_ session: VaultSession) -> Bool {
        guard mayLeave(session) else { return false }
        saveWorkspace(session)
        return true
    }

    @MainActor
    static func saveWorkspace(_ session: VaultSession) {
        guard let warning = session.finishWorkspace() else { return }
        let alert = NSAlert()
        alert.messageText = "Couldn’t update the local workspace"
        alert.informativeText = warning
        alert.runModal()
    }

    @MainActor
    static func recoveryChoice(_ count: Int) -> WorkspaceContinuity.RecoveryChoice {
        let alert = NSAlert()
        alert.messageText = count == 1 ? "Recover an unsaved draft?" : "Recover \(count) unsaved drafts?"
        alert.informativeText = "FolioWeft closed before you finished editing. Recovered drafts stay unsaved. If a file changed, you can save a separate copy."
        alert.addButton(withTitle: "Recover")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: count == 1 ? "Discard Draft" : "Discard Drafts").hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .recover
        case .alertThirdButtonReturn: return .discard
        default: return .cancel
        }
    }

    private struct Bridge: NSViewRepresentable {
        let session: VaultSession
        let hasUnsavedChanges: Bool
        let closeSelectedTab: () -> Bool

        func makeNSView(context: Context) -> GuardView { GuardView() }

        func updateNSView(_ view: GuardView, context: Context) {
            view.session = session
            view.closeSelectedTab = closeSelectedTab
            view.isDocumentEdited = hasUnsavedChanges
            view.window?.isDocumentEdited = hasUnsavedChanges
        }

        static func dismantleNSView(_ view: GuardView, coordinator: ()) {
            view.detach()
        }
    }

    final class GuardView: NSView, NSWindowDelegate {
        weak var session: VaultSession?
        var closeSelectedTab: (() -> Bool)?
        var isDocumentEdited = false
        private weak var guardedWindow: NSWindow?
        // Objective-C queries selector support outside Swift’s actor annotations.
        nonisolated(unsafe) private weak var original: (any NSWindowDelegate)?

        func detach() {
            if let guardedWindow, guardedWindow.delegate === self {
                guardedWindow.delegate = original
                guardedWindow.isDocumentEdited = false
            }
            guardedWindow = nil
            original = nil
            closeSelectedTab = nil
            session = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== guardedWindow else {
                window?.isDocumentEdited = isDocumentEdited
                return
            }
            if let guardedWindow, guardedWindow.delegate === self {
                guardedWindow.delegate = original
                guardedWindow.isDocumentEdited = false
            }
            guardedWindow = window
            // Unwrap any outgoing GuardView during vault switches so SwiftUI's
            // underlying window delegate is never lost when the old view dismantles.
            var delegate = window?.delegate
            while let existing = delegate as? GuardView {
                if existing === self { delegate = nil; break }
                delegate = existing.original
            }
            original = delegate
            window?.delegate = self
            window?.isDocumentEdited = isDocumentEdited
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard original?.windowShouldClose?(sender) != false else { return false }
            guard let session else { return true }
            if session.isImportingPDF {
                Task {
                    if await session.waitForPDFImport(), self.session === session, sender.isVisible {
                        sender.performClose(nil)
                    }
                }
                return false
            }
            guard WorkspaceCloseGuard.finish(session) else { return false }
            session.discardAllChanges()
            return true
        }

        override nonisolated func responds(to selector: Selector!) -> Bool {
            if super.responds(to: selector) { return true }
            return original?.responds(to: selector) == true
        }

        override nonisolated func forwardingTarget(for selector: Selector!) -> Any? {
            original
        }
    }
}
