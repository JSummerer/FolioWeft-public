import SwiftUI

/// One set of destinations for the welcome screen, File menu and sidebar.
@MainActor
struct VaultActions {
    let recent: RecentVaults
    let choose: () -> Void
    let open: (URL, RecentVault?) -> Void
    let close: () -> Void

    @ViewBuilder
    func recentItems(current: URL?) -> some View {
        let entries = recent.entries.filter { $0.path != current?.path }
        if !entries.isEmpty {
            Section("Recent Vaults") {
                ForEach(entries) { entry in
                    Button { open(entry.url, entry) } label: {
                        Text(verbatim: "\(entry.name) — \(entry.parent)")
                    }
                }
            }
        }
    }
}

/// Menu commands follow the front workspace and its visible tab.
struct WorkspaceActions {
    let session: VaultSession
    let graphSelected: Bool
    let searching: Bool
    @MainActor var canGoBack: Bool { session.navigationTarget(.back) != nil }
    @MainActor var canGoForward: Bool { session.navigationTarget(.forward) != nil }
    let navigate: (WorkspaceHistory.Direction) -> Void
    let newNote: () -> Void
    let newFolder: () -> Void
    let quickCapture: () -> Void
    let search: () -> Void
    let filesVisible: Bool
    let toggleFiles: () -> Void
    let openGraph: (GraphDimension?) -> Void
    let findInGraph: () -> Void
    let addPDF: () -> Void
    /// Nil without a note in front.
    let renameNote: (() -> Void)?
    let trashNote: (() -> Void)?
}

private struct WorkspaceFocusKey: FocusedValueKey {
    typealias Value = WorkspaceActions
}

extension FocusedValues {
    var workspaceActions: WorkspaceActions? {
        get { self[WorkspaceFocusKey.self] }
        set { self[WorkspaceFocusKey.self] = newValue }
    }
}

/// SwiftUI can leave the native shortcuts bound to the previously focused
/// window or the empty launch screen until someone opens the menu.
struct WorkspaceMenuValidation: ViewModifier {
    @FocusedValue(\.workspaceActions) private var workspace
    @FocusedValue(\.noteActions) private var note
    @State private var keyWindow: ObjectIdentifier?

    private struct Target: Equatable {
        let session: ObjectIdentifier?
        let window: ObjectIdentifier?
        let graph: Bool
        let searching: Bool
        let filesVisible: Bool
        let tab: UUID?
        let focusedEditor: UUID?
        // nil when idle, false while waiting for a destination, true to apply.
        let paintReady: Bool?
        let detached: Bool
        let hasSource: Bool
        let canGoBack: Bool
        let canGoForward: Bool
    }

    func body(content: Content) -> some View {
        let target = Target(
            session: workspace.map { ObjectIdentifier($0.session) },
            window: keyWindow,
            graph: workspace?.graphSelected == true, searching: workspace?.searching == true,
            filesVisible: workspace?.filesVisible == true, tab: note?.tab,
            focusedEditor: note?.editor.activeTab,
            paintReady: note?.editor.paintReady,
            detached: note?.detached == true, hasSource: workspace?.session.reader.source != nil,
            canGoBack: workspace?.canGoBack == true,
            canGoForward: workspace?.canGoForward == true
        )
        content
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
                // Quick Edit and Explain can switch directly, with the reader inactive throughout.
                keyWindow = (event.object as? NSWindow).map(ObjectIdentifier.init)
            }
            .task(id: target) {
                // During a switch the scene can already name the new tab while
                // AppKit still reports the old editor. Validate once they agree.
                if let editor = target.focusedEditor, editor != target.tab { return }
                // Let SwiftUI publish the command closures for this focus change.
                await Task.yield()
                guard !Task.isCancelled, let bar = NSApp.mainMenu else { return }
                for menu in bar.items.compactMap(\.submenu) { validate(menu) }
            }
    }

    private func validate(_ menu: NSMenu) {
        let owned = menu.title == "Vault" || menu.title == "Format"
        // Identify the system File menu by our own command in it.
        guard owned || menu.item(withTitle: WorkspaceCommands.saveTitle) != nil else { return }
        menu.delegate?.menuNeedsUpdate?(menu)
        // SwiftUI can publish a lowercase key even with Shift set. AppKit
        // matches the uppercase letter in the event, including ⇧⌘G.
        for item in menu.items where owned || item.title == WorkspaceCommands.passageTitle {
            let key = item.keyEquivalent
            guard item.keyEquivalentModifierMask == [.command, .shift],
                  key.count == 1, key.first?.isLowercase == true else { continue }
            item.keyEquivalent = key.uppercased()
        }
    }
}

struct WorkspaceCommands: Commands {
    fileprivate static let saveTitle = "Save Note"
    fileprivate static let passageTitle = "Save Passage"
    @FocusedValue(\.workspaceActions) private var reader
    @FocusedValue(\.noteActions) private var note
    let vaults: VaultActions
    @Binding var appearance: WorkspaceAppearance

    // Keep ⌘F and Refresh available, without acting on a covered tab.
    private var workspace: WorkspaceActions? { reader?.searching == true ? nil : reader }

    private var findingInGraph: Bool { workspace?.graphSelected == true && note?.detached != true }
    private var editingNote: Bool { note.map { $0.editor.activeTab == $0.tab } == true }
    private var findingInPDF: Bool {
        !findingInGraph && !editingNote && note?.detached != true && workspace?.session.reader.source != nil
    }

    private var closeTitle: String {
        if note?.detached == true { return "Close Quick Edit" }
        if reader?.searching == true { return "Close Search" }
        guard let workspace else { return "Close Window" }
        if workspace.graphSelected { return "Close Graph Tab" }
        if workspace.session.activeTabPath != nil { return "Close Note Tab" }
        return workspace.session.reader.source == nil ? "Close Window" : "Close PDF"
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Note…") { workspace?.newNote() }
                .keyboardShortcut("n")
                .disabled(workspace == nil)
            Button("New Folder…") { workspace?.newFolder() }
                .disabled(workspace == nil)
            Button("Quick Capture…") { workspace?.quickCapture() }
                .keyboardShortcut("k")
                .disabled(workspace == nil)
            Button("Open Vault…", action: vaults.choose)
                .keyboardShortcut("o")
            Menu("Open Recent") {
                vaults.recentItems(current: reader?.session.root)
                Divider()
                Button("Clear Recent Vaults", action: vaults.recent.clear)
            }
            .disabled(vaults.recent.entries.isEmpty)
            Button("Add PDF…") { workspace?.addPDF() }
                .keyboardShortcut("i")
                .disabled(workspace?.session.isImportingPDF != false)
        }
        CommandGroup(replacing: .saveItem) {
            Button(Self.saveTitle) { note?.save() }
                .keyboardShortcut("s")
                .disabled(note == nil)
            Button(Self.passageTitle) { workspace?.session.capture() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(workspace?.session.reader.source == nil || workspace?.graphSelected == true)
            Button("Rename Note…") { workspace?.renameNote?() }
                .disabled(workspace?.renameNote == nil)
            Button("Move Note to Trash…") { workspace?.trashNote?() }
                .disabled(workspace?.trashNote == nil)
            Button(closeTitle, action: WorkspaceCloseGuard.closeTabOrWindow)
                .keyboardShortcut("w")
            Button("Close Vault", action: vaults.close)
                .disabled(workspace?.session.isImportingPDF != false)
        }
        CommandMenu("Vault") {
            Button("Back") { workspace?.navigate(.back) }
                .keyboardShortcut(.leftArrow, modifiers: [.control, .command])
                .disabled(workspace?.canGoBack != true || note?.detached == true)
            Button("Forward") { workspace?.navigate(.forward) }
                .keyboardShortcut(.rightArrow, modifiers: [.control, .command])
                .disabled(workspace?.canGoForward != true || note?.detached == true)
            Divider()
            // The note comes first while its text has the focus. Otherwise the open PDF is meant.
            Button(findingInGraph ? "Find in Graph…" : findingInPDF ? "Find in PDF…" : "Find in Note…") {
                if findingInGraph { workspace?.findInGraph() }
                else if findingInPDF { workspace?.session.reader.openFind() }
                else if let note, note.editor.isEditing(note.tab) { note.editor.find(in: note.tab) }
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(!findingInGraph && !findingInPDF && !editingNote)
            Button(note?.detached == true ? "Return to Tab" : "Move Note to Quick Edit") {
                if let note, note.editor.isEditing(note.tab) { note.move() }
            }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(note?.editor.activeTab != note?.tab || note == nil)
            Divider()
            Button(reader?.filesVisible == true ? "Hide Files" : "Show Files") { workspace?.toggleFiles() }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(workspace == nil || note?.detached == true)
            Button("Search Vault") { reader?.search() }
                .keyboardShortcut("f")
                .disabled(reader == nil)
            Button("Vault Graph") { workspace?.openGraph(nil) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(workspace == nil)
            Button("3D Graph") { workspace?.openGraph(.spatial) }
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled(workspace == nil)
            Button("Refresh Vault") { reader?.session.requestRefresh() }
                .keyboardShortcut("r")
                .disabled(reader == nil)
            Divider()
            Picker("Appearance", selection: $appearance) {
                ForEach(WorkspaceAppearance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        }
    }
}
