import AppKit
import FolioWeftCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct FolioWeftApp: App {
    @NSApplicationDelegateAdaptor(WorkspaceAppDelegate.self) private var appDelegate
    @State private var session: VaultSession?
    @State private var writing = WritingWindows()
    @State private var recent = RecentVaults()
    @State private var models = ModelPreferences.load()
    @State private var savingProvider = false
    @State private var settingsSection = WorkspaceSettings.Section.editor
    @State private var openError: String?
    @State private var opening: VaultOpening?
    @State private var recovery: VaultRecovery?
    @State private var processedLaunchArguments = false
    @State private var startExpanded = false
    @AppStorage("workspaceAppearance") private var appearance = WorkspaceAppearance.dark

    private var vaults: VaultActions {
        VaultActions(recent: recent, choose: chooseVault, open: { openVault($0, recent: $1) }, close: closeVault)
    }

    var body: some Scene {
        Window("FolioWeft", id: "reader") {
            Group {
                if let session {
                    ReaderWorkspace(session: session, vaults: vaults, addPDF: addPDF,
                                    graphExpanded: startExpanded, writing: writing)
                        .id(session.root)
                } else {
                    VaultWelcome(vaults: vaults, opening: opening)
                }
            }
            .frame(minWidth: 920, maxWidth: .infinity, minHeight: 580, maxHeight: .infinity)
            .background(WorkspaceTheme.canvas)
            .modifier(WorkspaceMenuValidation())
            .tint(WorkspaceTheme.accent)
            .preferredColorScheme(appearance.scheme)
            .alert("Open Vault", isPresented: Binding(
                get: { openError != nil },
                set: { if !$0 { openError = nil } }
            )) {
                Button("OK") { openError = nil }
            } message: {
                Text(openError ?? "")
            }
            .disabled(opening != nil)
            .overlay {
                if session != nil, let opening {
                    VaultWelcome(vaults: vaults, opening: opening)
                }
            }
            .sheet(item: $recovery) { report in
                VaultRecoverySheet(report: report, close: { recovery = nil }) {
                    recovery = nil
                    let checked = RecentVault(path: report.root.path, id: report.rootID, opened: .now)
                    openVault(report.root, recent: checked)
                }
            }
            .onAppear(perform: openLaunchVault)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if opening == nil, recovery == nil { session?.requestRefresh() }
            }
        }
        .defaultSize(width: 1420, height: 900)
        // The menu bar is shared. Focused values route one set of commands
        // to the active editor, Quick Edit window or graph.
        .commands {
            WorkspaceCommands(vaults: vaults, appearance: $appearance)
            CommandGroup(after: .importExport) {
                Button("Inspect Recovery Files…") {
                    guard let session else { return }
                    Task { await inspectRecovery(at: session.root) }
                }
                .disabled(session == nil || opening != nil || recovery != nil)
            }
            FormatCommands()
        }

        Window("Quick Edit", id: WritingWindows.windowID) {
            Group {
                if let session {
                    QuickEditWindow(session: session, writing: writing)
                        .id(session.root)
                        .disabled(opening != nil || recovery != nil)
                } else {
                    ContentUnavailableView("Open a Vault First", systemImage: "books.vertical")
                }
            }
            .background(WorkspaceTheme.canvas)
            .tint(WorkspaceTheme.accent)
            .preferredColorScheme(appearance.scheme)
        }
        .defaultSize(width: 620, height: 480)

        Settings {
            WorkspaceSettings(session: session, models: $models, savingProvider: $savingProvider, section: $settingsSection)
                .disabled(opening != nil || recovery != nil)
                .preferredColorScheme(appearance.scheme)
                .tint(WorkspaceTheme.accent)
        }

        Window("Explain Connection", id: "explain-connection") {
            Group {
                if let session {
                    ExplanationView(vault: session, selectModels: { settingsSection = .models })
                        .id(session.root)
                        .disabled(opening != nil || recovery != nil)
                } else {
                    ContentUnavailableView("Open a Vault First", systemImage: "books.vertical")
                }
            }
            .background(WorkspaceTheme.canvas)
            .tint(WorkspaceTheme.accent)
            .preferredColorScheme(appearance.scheme)
        }
        .defaultSize(width: 720, height: 610)
    }

    private func openLaunchVault() {
        guard !processedLaunchArguments else { return }
        processedLaunchArguments = true
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--vault") else { return }
        let next = arguments.index(after: flag)
        guard next < arguments.endIndex, arguments[next].hasPrefix("/") else {
            openError = "Use an absolute folder path with --vault."
            return
        }
        let graph: GraphDimension? = arguments.contains("--graph-3d") ? .spatial
            : arguments.contains("--global-graph") ? .flat : nil
        openVault(URL(fileURLWithPath: arguments[next], isDirectory: true), graph: graph)
    }

    private func chooseVault() {
        guard opening == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Open Vault"
        panel.message = "Choose a development vault containing .folioweft/disposable. Press ⇧⌘. to show hidden folders or ⇧⌘G to enter a path."
        panel.prompt = "Open Vault"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url { openVault(url) }
    }

    private func closeVault() {
        guard opening == nil, !savingProvider, let session, !session.isImportingPDF, WorkspaceCloseGuard.finish(session) else { return }
        session.stopRefreshing()
        writing.keep([])
        appDelegate.session = nil
        self.session = nil
        writing = WritingWindows()
    }

    private func openVault(_ url: URL, recent: RecentVault? = nil, graph: GraphDimension? = nil) {
        guard opening == nil, recovery == nil else { return }
        guard !savingProvider else {
            openError = "Finish saving the model provider before switching vaults."
            return
        }
        let request = VaultOpening(url)
        opening = request
        let current = session
        current?.holdsImports = true
        Task {
            defer {
                opening = nil
                current?.holdsImports = false
            }
            await loadVault(request, recent: recent, graph: graph)
        }
    }

    private func loadVault(_ request: VaultOpening, recent entry: RecentVault?, graph: GraphDimension?) async {
        do {
            let url = request.url
            let verified = try await Task.detached(priority: .userInitiated) { () -> URL? in
                let root = try VaultWriteGate.verifiedRoot(url)
                return entry?.matches(root) == false ? nil : root
            }.value
            guard let root = verified else {
                openError = "This folder has changed since your last visit. Use Open Vault to choose it again."
                return
            }
            if let session {
                guard await session.waitForPDFImport() else { return }
                if root == session.root {
                    try await Task.detached(priority: .userInitiated) {
                        try VaultTransaction(root: root).prepareForOpening()
                    }.value
                    await session.refresh()
                    if session.error == nil { recent.record(root) }
                    return
                }
                guard WorkspaceCloseGuard.mayLeave(session) else { return }
            }
            let approved = session?.pendingDrafts
            let nextWriting = WritingWindows()
            let workspace = WorkspaceContinuity(writing: nextWriting, choose: WorkspaceCloseGuard.recoveryChoice)
            let opened = try await VaultSession.open(root: root, models: models, workspace: workspace,
                                                     progress: request.report)
            if let session, session.hasUnsavedChanges, session.pendingDrafts != approved,
               !WorkspaceCloseGuard.mayLeave(session) {
                opened.stopRefreshing()
                return
            }
            if let session { WorkspaceCloseGuard.saveWorkspace(session) }
            session?.stopRefreshing()
            writing.keep([])
            writing = nextWriting
            startExpanded = graph != nil || opened.workspace?.graphExpanded == true
            if let graph { opened.showGraph(.global, dimension: graph) }
            session = opened
            appDelegate.session = opened
            recent.record(opened.root)
        } catch is CancellationError {
            return
        } catch VaultConventionError.missingDisposableMarker {
            openError = entry == nil
                ? "Choose a development vault containing the .folioweft/disposable marker."
                : "“\(request.url.lastPathComponent)” is unavailable or no longer marked as a development vault. Check the drive or use Open Vault to choose its new location."
        } catch VaultConventionError.protectedVaultPath {
            openError = "Choose a disposable vault outside Documents, Desktop and iCloud."
        } catch {
            await inspectRecovery(at: request.url, failure: error.localizedDescription)
        }
    }

    private func inspectRecovery(at url: URL, failure: String? = nil) async {
        do {
            let report = try await Task.detached(priority: .userInitiated) {
                try VaultTransaction(root: url).inspectRecovery()
            }.value
            if let failure, !report.needsRecovery {
                openError = failure
            } else if failure != nil || (session?.root == report.root && opening == nil) {
                recovery = report
            }
        } catch {
            openError = failure ?? error.localizedDescription
        }
    }

    private func addPDF() -> Bool {
        guard opening == nil, !savingProvider, let session, !session.isImportingPDF else { return false }
        let panel = NSOpenPanel()
        panel.title = "Add PDF"
        panel.prompt = "Add PDF"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        session.addPDF(url)
        return true
    }
}
