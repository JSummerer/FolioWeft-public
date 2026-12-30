import FolioWeftCore
import SwiftUI

/// The graph is a single auxiliary tab. Reading a node backgrounds it until explicitly closed.
enum GraphTabState: String, Codable, Sendable {
    case closed, background, selected

    var isSelected: Bool { self == .selected }
}

struct WorkspaceTabs: View {
    private enum Selection: Hashable {
        case note(VaultPath)
        case graph
    }

    private final class StripMetrics {
        var tabWidth: CGFloat = 0
        var availableWidth: CGFloat = 0
    }

    let session: VaultSession
    let writing: WritingWindows
    let closeTabRequest: Int
    let navigate: (WorkspaceHistory.Direction) -> Void
    let newNote: () -> Void
    @Environment(\.openWindow) private var openWindow
    @State private var closingDraft: VaultPath?
    @State private var closingAllBut: VaultPath?
    @State private var hoveredTab: Selection?
    @State private var hasOverflow = false
    @State private var metrics = StripMetrics()

    private var graphState: GraphTabState { session.graphTab }

    private func updateOverflow() {
        let next = metrics.availableWidth > 0 && (metrics.tabWidth + 48) > metrics.availableWidth
        if next != hasOverflow { hasOverflow = next }
    }

    private var selection: Selection? {
        graphState.isSelected ? .graph : session.activeTabPath.map(Selection.note)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                HStack(spacing: 0) {
                    navigationButton(.back)
                    navigationButton(.forward)
                }
                .padding(.leading, 6)
                WorkspaceTheme.line.frame(width: 1, height: 16)
                tabStrip
            }
            .workspaceHeader()
        }
        .background(WorkspaceTheme.panel)
        .onChange(of: closeTabRequest) {
            if graphState.isSelected {
                session.closeGraph()
            } else if let path = session.activeTabPath {
                closeNote(path)
            } else if session.reader.source != nil {
                session.closePDF()
            }
        }
        .alert("Save changes to “\(closingDraft?.name ?? "")”?", isPresented: Binding(
            get: { closingDraft != nil },
            set: { if !$0 { closingDraft = nil } }
        ), presenting: closingDraft) { path in
            Button("Save and Close") {
                if !showsSheet(path), session.saveTab(path), session.closeTab(path) { closeRemaining() }
            }
            Button("Cancel", role: .cancel) { closingAllBut = nil }
            Button("Discard Changes", role: .destructive) {
                guard !showsSheet(path) else { return }
                session.discardChangesAndCloseTab(path)
                closeRemaining()
            }
        } message: { path in
            Text("Closing “\(path.value)” without saving will discard its edits.")
        }
    }

    private var newNoteButton: some View {
        Button(action: newNote) {
            PixelGlyph.plus
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle())
        .help("New Note (⌘N)")
        .accessibilityLabel("New Note")
        .accessibilityIdentifier("new-note-tab")
    }

    private var tabStrip: some View {
        HStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        HStack(spacing: 3) {
                            ForEach(session.tabPaths, id: \.self) { path in
                                noteTab(path).id(Selection.note(path))
                            }
                            if graphState != .closed { graphTab.id(Selection.graph) }
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                            metrics.tabWidth = width
                            updateOverflow()
                        }
                        if !hasOverflow {
                            newNoteButton
                                .padding(.leading, 2)
                        }
                    }
                    .padding(.horizontal, 7)
                }
                .scrollIndicators(.hidden)
                .accessibilityIdentifier("note-tabs")
                .onChange(of: hasOverflow ? selection : nil) { _, selected in
                    if let selected { proxy.scrollTo(selected) }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewport in
                    if metrics.tabWidth > viewport, let selection { proxy.scrollTo(selection) }
                }
            }
            if hasOverflow {
                Menu {
                    ForEach(session.tabPaths, id: \.self) { path in
                        Button { selectNote(path) } label: {
                            if selection == .note(path) {
                                Label(path.value, systemImage: "checkmark")
                            } else {
                                Text(verbatim: path.value)
                            }
                        }
                    }
                    if graphState != .closed {
                        Divider()
                        Button { session.showGraph() } label: {
                            if selection == .graph {
                                Label("Graph view", systemImage: "checkmark")
                            } else {
                                Text("Graph view")
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 26, height: 28)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(WorkspaceToolStyle())
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Show all open tabs")
                .accessibilityLabel("Show all open tabs")
                .accessibilityIdentifier("all-open-tabs")
                newNoteButton
                    .padding(.trailing, 6)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            metrics.availableWidth = width
            updateOverflow()
        }
    }

    private func navigationButton(_ direction: WorkspaceHistory.Direction) -> some View {
        let back = direction == .back
        let label = back ? "Back" : "Forward"
        let target = session.navigationTarget(direction)
        let destination = target.map(destinationName)
        let help = destination.map { "\(label) to \($0)" } ?? label
        return Button { navigate(direction) } label: {
            Image(systemName: back ? "chevron.backward" : "chevron.forward")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle())
        .disabled(target == nil)
        // The native menu can still have Forward disabled directly after
        // Back. Route the key through the visible control in that case.
        .keyboardShortcut(back ? .leftArrow : .rightArrow, modifiers: [.control, .command])
        .accessibilityLabel(label)
        .accessibilityValue(destination ?? "")
        .accessibilityIdentifier(back ? "navigate-back" : "navigate-forward")
        .help("\(help) (\(back ? "⌃⌘←" : "⌃⌘→"))")
    }

    private func destinationName(_ place: WorkspaceHistory.Place) -> String {
        let note = place.tab.flatMap(session.path(forTab:)).map { ($0.name as NSString).deletingPathExtension }
        if let scope = place.graph {
            return scope == .local ? "Local graph · \(note ?? "")" : "Vault graph"
        }
        let page = place.reader.map { "\($0.location.path.name), p. \($0.location.page)" }
        if let note, let page { return "\(note) · \(page)" }
        return note ?? page ?? "Empty workspace"
    }

    private func selectNote(_ path: VaultPath) {
        if !graphState.isSelected, session.activeTabPath == path, let id = session.tabID(for: path) {
            writing.main.linkFocus = EditorFocus(tabID: id)
        } else {
            session.selectTab(path)
        }
    }

    private func closeNote(_ path: VaultPath) {
        closingAllBut = nil
        if !showsSheet(path), !session.closeTab(path) { closingDraft = path }
    }

    private func showsSheet(_ path: VaultPath) -> Bool {
        writing.showsSheet(of: session.tabID(for: path), openWindow: openWindow)
    }

    private func closeOtherNotes(keeping kept: VaultPath) {
        closingDraft = session.closeOtherTabs(keeping: kept, sparing: writing.holdsSheet)
        closingAllBut = closingDraft == nil ? nil : kept
    }

    /// The alert has to be gone before it can ask about the next draft.
    private func closeRemaining() {
        guard let kept = closingAllBut else { return }
        Task { closeOtherNotes(keeping: kept) }
    }

    private var graphTab: some View {
        tab(
            id: .graph,
            title: "Graph view", icon: .nodes,
            selected: graphState.isSelected, dirty: false,
            selectID: "select-graph-tab", closeID: "close-graph-tab",
            select: { session.showGraph() }, close: session.closeGraph
        )
    }

    private func noteTab(_ path: VaultPath) -> some View {
        let selected = selection == .note(path)
        let pdf = session.readerPosition(for: path)
        let detail = pdf.map { "\($0.path.name), page \($0.page)" }
        return tab(
            id: .note(path),
            title: (path.name as NSString).deletingPathExtension,
            icon: pdf == nil ? .note : .split, detail: detail,
            selected: selected, dirty: session.isDirty(path),
            selectID: "select-tab-\(path.value)", closeID: selected ? "close-note" : "close-tab-\(path.value)",
            select: { selectNote(path) }, close: { closeNote(path) }
        )
        .contextMenu {
            Button("Close Note") { closeNote(path) }
            if session.tabPaths.count > 1 {
                Button("Close Other Tabs") { closeOtherNotes(keeping: path) }
            }
        }
        .help([path.value, detail].compactMap { $0 }.joined(separator: "\n"))
    }

    private func tab(
        id: Selection,
        title: String, icon: PixelGlyph, detail: String? = nil, selected: Bool, dirty: Bool, selectID: String, closeID: String,
        select: @escaping () -> Void, close: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 0) {
            Button(action: select) {
                HStack(spacing: 8) {
                    // Neither selection nor a first edit should shift the
                    // adjacent close targets under a stationary pointer.
                    Group {
                        if dirty {
                            Rectangle().fill(WorkspaceTheme.gold).frame(width: 6, height: 6)
                        } else {
                            icon.foregroundStyle(selected ? WorkspaceTheme.accent : WorkspaceTheme.muted)
                        }
                    }
                    .frame(width: 13)
                    .accessibilityHidden(true)
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(selected ? WorkspaceTheme.text : WorkspaceTheme.muted)
                }
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue([dirty ? "Unsaved changes" : nil, detail].compactMap { $0 }.joined(separator: ". "))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(selectID)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(WorkspaceTheme.muted)
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceToolStyle())
            .help("Close \(title)")
            .accessibilityLabel("Close \(title)")
            .accessibilityIdentifier(closeID)
            .padding(.trailing, 4)
        }
        .frame(maxWidth: 206)
        .background {
            if selected {
                PixelPlate()
                    .fill(WorkspaceTheme.raised)
                    .overlay(alignment: .top) {
                        WorkspaceTheme.accent.frame(height: 2).padding(.horizontal, 4)
                    }
            } else if hoveredTab == id {
                PixelPlate().fill(WorkspaceTheme.text.opacity(0.05))
            }
        }
        .onHover { hovering in
            if hovering { hoveredTab = id }
            else if hoveredTab == id { hoveredTab = nil }
        }
    }
}
