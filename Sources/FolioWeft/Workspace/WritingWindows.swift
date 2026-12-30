import FolioWeftCore
import SwiftUI

/// A pop-out moves one editor. Its tab remains independently addressable even
/// when the reader opens a different note, a PDF or the graph.
@MainActor
@Observable
final class WritingWindows {
    static let windowID = "quick-edit"
    let main: MarkdownEditorConnection
    let quick: MarkdownEditorConnection
    let placement = QuickEditPlacement()
    var detached: UUID?
    var revealInReader = 0
    private var sources = Set<UUID>()

    init() {
        let tabs = MarkdownEditorConnection.Tabs()
        main = MarkdownEditorConnection(tabs: tabs)
        quick = MarkdownEditorConnection(tabs: tabs)
    }

    func readingPosition(for id: UUID) -> EditorReadingPosition? {
        main.tabs.readingPosition(for: id)
    }

    /// Seed both windows without constructing text views for background tabs.
    func restorePositions(_ positions: [UUID: EditorReadingPosition]) {
        main.tabs.pendingPositions = positions
        sources = Set(positions.compactMap { $0.value.sourceMode ? $0.key : nil })
    }

    func sourceMode(_ id: UUID) -> Binding<Bool> {
        Binding { self.sources.contains(id) } set: { enabled in
            if enabled { self.sources.insert(id) }
            else { self.sources.remove(id) }
        }
    }

    func keep(_ open: Set<UUID>) {
        sources.formIntersection(open)
        main.tabs.keep(open)
        main.forgetClosedTabs(keeping: open)
        quick.forgetClosedTabs(keeping: open)
        if let detached, !open.contains(detached) { self.detached = nil }
    }

    /// A sheet open in Quick Edit goes when its note is closed, and its text with it.
    func holdsSheet(for tab: UUID?) -> Bool {
        tab != nil && tab == detached && (quick.linkRequest != nil || quick.tableRequest != nil)
    }

    /// Brings the window with that sheet to the front, so that the owner can finish it first.
    func showsSheet(of tab: UUID?, openWindow: OpenWindowAction) -> Bool {
        guard holdsSheet(for: tab) else { return false }
        openWindow(id: Self.windowID)
        return true
    }

    /// Not while a sheet is open there. It would go with the window, and its text with it.
    func returnToTab() -> Bool {
        guard quick.canMove else { return false }
        quick.prepareToMove()
        detached = nil
        return true
    }

    /// Keep a detached note on its original tab while following a reference
    /// into the reader. A same-note fragment never needs to reopen the file.
    func follow(_ link: NoteLink, session: VaultSession, openWindow: OpenWindowAction) {
        switch (link.target.name as NSString).pathExtension.lowercased() {
        case "pdf":
            session.openCitation(link)
        case "md":
            let existing = session.tabID(for: link.target)
            if existing == nil || (existing != detached && session.activeTabPath != link.target) {
                guard session.openCapturedWith(link.target) else {
                    openWindow(id: "reader")
                    return
                }
            }
            guard let tab = session.tabID(for: link.target) else { return }
            if let fragment = link.editorAnchor {
                let focus = EditorFocus(tabID: tab, fragment: fragment)
                (detached == tab ? quick : main).linkFocus = focus
            }
            if detached == tab {
                openWindow(id: Self.windowID)
                return
            }
        default: return
        }
        revealInReader += 1
        openWindow(id: "reader")
    }
}

struct NoteActions {
    let editor: MarkdownEditorConnection
    let tab: UUID
    let detached: Bool
    let save: () -> Void
    let move: () -> Void
}

private struct NoteFocusKey: FocusedValueKey {
    typealias Value = NoteActions
}

extension FocusedValues {
    var noteActions: NoteActions? {
        get { self[NoteFocusKey.self] }
        set { self[NoteFocusKey.self] = newValue }
    }
}

struct EditingModePicker: View {
    @Binding var sourceMode: Bool
    var body: some View {
        Picker("Editing Mode", selection: $sourceMode) {
            Text("Live Preview").tag(false).accessibilityIdentifier("live-preview-mode")
            Text("Source").tag(true).accessibilityIdentifier("source-mode")
        }
        .pickerStyle(.segmented)
        .tint(WorkspaceTheme.accent)
        .controlSize(.small)
        .labelsHidden()
        .fixedSize()
        .accessibilityIdentifier("note-editing-mode")
    }
}

struct QuickEditWindow: View {
    let session: VaultSession
    @Bindable var writing: WritingWindows
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @State private var pinned = false
    @State private var active = true

    var body: some View {
        Group {
            if let tab = writing.detached, let path = session.path(forTab: tab) {
                QuickEditNote(session: session, writing: writing, editor: writing.quick, path: path,
                              tab: tab, pinned: $pinned, returnToReader: returnToReader)
                    .id(tab)
            } else {
                ContentUnavailableView("Quick Edit", systemImage: "macwindow.on.rectangle",
                                       description: Text("Open a note in the workspace to edit it here."))
            }
        }
        .frame(minWidth: 430, minHeight: 310)
        .background(WorkspaceTheme.canvas)
        .background(QuickEditFrame(aboveWorkspace: pinned && active, placement: writing.placement) {
            writing.quick.prepareToMove()
            writing.detached = nil
            pinned = false
        })
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            active = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            active = true
        }
        .onChange(of: writing.detached) {
            if writing.detached == nil { dismissWindow(id: WritingWindows.windowID) }
        }
    }

    private func returnToReader() {
        guard writing.returnToTab() else { return }
        dismissWindow(id: WritingWindows.windowID)
        openWindow(id: "reader")
    }
}

private struct QuickEditNote: View {
    let session: VaultSession
    let writing: WritingWindows
    @Bindable var editor: MarkdownEditorConnection
    let path: VaultPath
    let tab: UUID
    @Binding var pinned: Bool
    let returnToReader: () -> Void
    @AppStorage("formatBarVisible") private var showFormatting = false
    @AppStorage("editorPointSize") private var pointSize = EditorTypography.standard
    @State private var focus: EditorFocus?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let mode = writing.sourceMode(tab)
        let sourceMode = mode.wrappedValue
        let conflict = session.hasConflict(at: path)
        let dirty = session.isDirty(path)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button(action: returnToTab) {
                    ViewThatFits(in: .horizontal) {
                        Label("Return to Tab", systemImage: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 7)
                            .frame(height: 28)
                            .fixedSize()
                            .contentShape(Rectangle())
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 26, height: 28)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(WorkspaceToolStyle())
                .accessibilityLabel("Return to Tab")
                .help("Return to this note in the workspace (⌥⌘E)")
                .accessibilityIdentifier("dock-editor")
                Button { pinned.toggle() } label: {
                    Image(systemName: pinned ? "pin.fill" : "pin")
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(width: 26, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceToolStyle(selected: pinned))
                .help(pinned ? "Unpin Quick Edit" : "Keep Quick Edit above the workspace")
                .accessibilityLabel("Keep Quick Edit above the workspace")
                .accessibilityValue(pinned ? "Pinned" : "Unpinned")
                .accessibilityIdentifier("pin-editor")
                Spacer(minLength: 4)
                FindInNoteButton(editor: editor, tab: tab)
                FormattingToggle(isShown: $showFormatting, editor: editor)
                EditingModePicker(sourceMode: mode)
            }
            .padding(.horizontal, 12)
            .workspaceHeader()
            .background(WorkspaceTheme.canvas)
            if conflict {
                HStack(spacing: 10) {
                    Label("Note changed on disk", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WorkspaceTheme.gold)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    Button("Resolve in Workspace", action: returnToTab)
                        .accessibilityIdentifier("quick-edit-resolve")
                }
                .font(.callout)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(WorkspaceTheme.gold.opacity(0.10))
                .overlay(alignment: .bottom) { WorkspaceTheme.line.frame(height: 1) }
            }
            if showFormatting {
                FormattingBar(editor: editor, tab: tab)
                    .frame(maxWidth: EditorTypography.width(for: pointSize), alignment: .leading)
                    .padding(.horizontal, EditorTypography.inset)
                    .padding(.vertical, 8)
            }
            if let text = session.draft(at: path, tab: tab) {
                MarkdownEditor(
                    id: tab, path: path,
                    text: text, sourceMode: sourceMode, focus: editor.linkFocus ?? focus,
                    textChanged: { [session] value in session.edit(value, at: path, tab: tab) },
                    follow: { writing.follow($0, session: session, openWindow: openWindow) }, connection: editor,
                    isCurrent: { current in
                        writing.detached == tab && mode.wrappedValue == sourceMode
                            && session.draft(at: path, tab: tab)?.sameUTF8(current) == true
                    },
                    controls: EditorControls(formatting: $showFormatting, size: $pointSize, save: save, move: returnToTab),
                    pointSize: pointSize,
                    ownsTab: { writing.detached == tab && session.tabID(for: path) == tab },
                    vaultFiles: { Set(session.graph.nodes.map(\.path)) },
                    history: { session.history },
                    fileExists: { FileManager.default.fileExists(atPath: session.root.appending(path: $0.value).path) },
                    pdfDrop: PDFDrop(hover: { [session] in $0 && session.canAddPDFs },
                                     add: { [session] in session.addPDFs($0) })
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .noteFinder(editor, tab: tab, sourceMode: sourceMode)
            }
            VStack(spacing: 0) {
                Rectangle().fill(WorkspaceTheme.line).frame(height: 1)
                HStack(spacing: 10) {
                    if !conflict, editor.hasPassageEnd(for: tab) {
                        PassageCommentButton(editor: editor, tab: tab)
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 5) {
                        if !conflict && !dirty && !session.indexingEdits.contains(path) {
                            PixelGlyph.check.foregroundStyle(WorkspaceTheme.mint).accessibilityHidden(true)
                        }
                        Text(conflict ? "Changed on disk" : dirty ? "Unsaved" : savedStatus)
                            .font(WorkspaceTheme.metadata)
                            .foregroundStyle((conflict || dirty) ? WorkspaceTheme.gold : WorkspaceTheme.muted)
                            .accessibilityIdentifier("quick-edit-state")
                    }
                    if !conflict {
                        Button(action: save) {
                            Text("Save Note")
                                .font(.system(size: 11.5, weight: .medium))
                                .padding(.horizontal, 7)
                                .frame(height: 24)
                        }
                        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                        .disabled(!dirty)
                        .help("Save Note (⌘S)")
                        .accessibilityIdentifier("quick-edit-save")
                    }
                }
                .font(.caption)
                .controlSize(.small)
                .padding(.horizontal, 14)
                .frame(height: 34)
            }
            .background(WorkspaceTheme.panel)
        }
        .navigationTitle((path.name as NSString).deletingPathExtension)
        .navigationSubtitle(path.parent?.value ?? session.root.lastPathComponent)
        .focusedSceneValue(\.noteActions, NoteActions(editor: editor, tab: tab, detached: true,
                                                     save: save, move: returnToTab))
        .sheet(item: $editor.linkRequest) { request in
            MarkdownLinkSheet(request: request, session: session, editor: editor)
                .onDisappear { focus = EditorFocus(tabID: tab) }
        }
        .alert("Note Editor", isPresented: Binding(
            get: { editor.notice != nil }, set: { if !$0 { editor.notice = nil } }
        )) {
            Button("OK") { editor.notice = nil }
        } message: { Text(editor.notice ?? "") }
    }

    private var savedStatus: String {
        guard session.indexingEdits.contains(path) else { return "Saved" }
        return session.isRefreshing ? "Saved · Updating links…" : "Saved · Refresh needed"
    }

    private func save() {
        guard writing.detached == tab, session.tabID(for: path) == tab else { return }
        editor.endTyping()
        if session.hasConflict(at: path) || !session.saveAndContinueEditing(path) { returnToTab() }
    }

    private func returnToTab() {
        guard session.tabID(for: path) == tab else { return }
        if session.activeTabPath != path { session.selectTab(path) }
        writing.revealInReader += 1
        returnToReader()
    }

}

/// Scope the floating level to FolioWeft while it is active. The window stays
/// a regular resizable document window, including on macOS 14.
private struct QuickEditFrame: NSViewRepresentable {
    let aboveWorkspace: Bool
    let placement: QuickEditPlacement
    let onClose: () -> Void

    final class Handle: NSView {
        var pinned = false { didSet { applyLevel() } }
        var onClose: (() -> Void)?
        weak var placement: QuickEditPlacement?
        private var arranged = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // A SwiftUI Window can retain its content after a red-button or
            // Command-W close. onDisappear does not identify that transition.
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            center.removeObserver(self, name: NSWindow.willMoveNotification, object: nil)
            center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(willClose),
                                   name: NSWindow.willCloseNotification, object: window)
                center.addObserver(self, selector: #selector(willMove),
                                   name: NSWindow.willMoveNotification, object: window)
                center.addObserver(self, selector: #selector(didBecomeKey),
                                   name: NSWindow.didBecomeKeyNotification, object: window)
                if window.isKeyWindow { arrange() }
            }
            applyLevel()
        }

        @objc private func willClose(_ notification: Notification) {
            arranged = false
            placement?.pending = nil
            onClose?()
        }

        @objc private func willMove(_ notification: Notification) {
            if NSApp.currentEvent?.type == .leftMouseDragged { placement?.movedByUser = true }
        }

        @objc private func didBecomeKey(_ notification: Notification) { arrange() }

        private func arrange() {
            guard !arranged else { return }
            arranged = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.arranged, let window = self.window else { return }
                self.placement?.arrange(window)
            }
        }

        private func applyLevel() {
            guard let window else { return }
            let level: NSWindow.Level = pinned ? .floating : .normal
            if window.level != level { window.level = level }
        }
    }

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {
        view.onClose = onClose
        view.placement = placement
        view.pinned = aboveWorkspace
    }
}
