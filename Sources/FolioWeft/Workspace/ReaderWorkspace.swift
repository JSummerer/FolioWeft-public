import FolioWeftCore
import SwiftUI

struct ReaderWorkspace: View {
    // Opening a citation after writing alone can leave HSplitView at the
    // reader's minimum. Reserve enough page width for the actual window.
    private enum SplitSize: Equatable {
        case compact, regular, wide

        init(width: CGFloat) {
            self = width < 1_180 ? .compact : width < 1_300 ? .regular : .wide
        }

        var minimumPagePane: CGFloat {
            switch self {
            case .compact: 365
            case .regular: 403
            case .wide: 455
            }
        }
    }

    private struct MissingSource: Identifiable {
        let question: SourceQuestion
        var id: UUID { question.source.id }
    }

    private struct NewNoteLocation: Identifiable {
        let id = UUID()
        let folder: VaultPath?
        let templates: [NoteTemplate]
    }

    @Bindable var session: VaultSession
    private var tools = WorkspaceTools()
    let vaults: VaultActions
    let addPDF: () -> Bool
    @Environment(\.openWindow) private var openWindow
    @State private var sidebarVisible = true
    @State private var splitSize: SplitSize = .wide
    @State private var dividerMemory = ReadingDividers.Memory()
    @State private var showingDrawer = false
    @State private var searchPanel: LibrarySearchFocus?
    @State private var expandedFolders = Set<VaultPath>()
    private var graphTab: GraphTabState { session.graphTab }
    @State private var graphInspectorOpen = false
    @State private var graphOptionsOpen = false
    @State var graphExpanded = false
    @State private var graphFindRequest = 0
    @State private var closeTabRequest = 0
    @State private var showingActivity = false
    @State private var droppingPDFs = false
    @State private var newNoteLocation: NewNoteLocation?
    @State private var renamedNote: ChosenNote?
    @State private var trashedNote: ChosenNote?
    @State private var newFolderLocation: NewFolderLocation?
    @State private var missingSource: MissingSource?
    let writing: WritingWindows
    @Environment(\.dismissWindow) private var dismissWindow

    // Changing the selected document must not move the tab strip by the
    // width of the entire sidebar. Only resizing the window changes modes.
    private var usesDrawer: Bool { splitSize == .compact }

    private var fillingWindow: Bool { graphTab.isSelected && graphExpanded }

    private var showingConnections: Bool {
        // In a narrow window settings temporarily take the inspector's place.
        // Preserve the owner's visibility preference and divider position.
        !fillingWindow && graphInspectorOpen && session.activeNote != nil && !(splitSize == .compact && graphOptionsOpen)
    }

    private var readingWithQuickEdit: Bool {
        guard !graphTab.isSelected, session.reader.source != nil,
              let path = session.activeTabPath, let tab = session.tabID(for: path) else { return false }
        return writing.detached == tab
    }

    private var showsFiles: Bool { sidebarVisible && !usesDrawer && !fillingWindow }
    private var filesVisible: Bool { usesDrawer ? showingDrawer : showsFiles }
    private var showsPDF: Bool { !graphTab.isSelected && session.reader.source != nil }

    // Tabs belong to the whole reading surface. Only the area below them
    // should resize when following a citation or inspecting the graph.
    private var readingSurface: some View {
        VStack(spacing: 0) {
            WorkspaceTabs(session: session, writing: writing, closeTabRequest: closeTabRequest, navigate: navigate,
                          newNote: { askForNewNote(nil) })
            HSplitView {
                NoteWorkspace(
                    session: session, writing: writing, editorConnection: writing.main,
                    newNote: { askForNewNote(nil) }, browse: search, addPDF: importPDF, pdfDrop: pdfDrop,
                    openLocalGraph: { showGraph(.local) }, graphContent: { graphContent }
                )
                .frame(minWidth: readingWithQuickEdit ? 260 : (showsPDF ? 460 : 340),
                       maxWidth: readingWithQuickEdit ? QuickEditPlacement.columnLimit : .infinity, maxHeight: .infinity)
                .background {
                    if readingWithQuickEdit {
                        ReaderColumnAnchor(placement: writing.placement)
                    } else if showsPDF {
                        ReadingDividers(memory: dividerMemory, pane: .pdf(withFiles: showsFiles))
                    } else if graphTab.isSelected && showingConnections {
                        ReadingDividers(memory: dividerMemory, pane: .connections)
                    }
                }
                if graphTab.isSelected && showingConnections {
                    NoteInspector(session: session, showsFiling: false, didOpenItem: showNote)
                        .workspacePane(WorkspaceMetrics.connections)
                        .accessibilityIdentifier("graph-connections")
                } else if showsPDF {
                    WorkspacePDFPane(session: session)
                        .frame(minWidth: splitSize.minimumPagePane, idealWidth: usesDrawer ? 406 : 480)
                }
            }
        }
        .background {
            if showsFiles {
                // Changing the inner split to the graph can resize the file
                // pane without resizing its window. Restore its chosen width
                // on entry, just as when returning from the expanded map.
                ReadingDividers(memory: dividerMemory, pane: .files)
                    .id(graphTab.isSelected)
            }
        }
    }

    private var library: some View {
        VaultLibrary(session: session, expandedFolders: $expandedFolders,
                     visibleSource: graphTab.isSelected ? nil : session.reader.source,
                     newNote: askForNewNote,
                     manage: noteManagement, newFolder: { newFolderLocation = NewFolderLocation(parent: $0) },
                     vaults: vaults, didOpenItem: didOpenItem)
            .opacity(searchPanel == nil ? 1 : 0.58)
    }

    private func didOpenItem(_ node: IndexedNode) {
        searchPanel = nil
        showNote()
        // A search result can reopen a page on the already selected tab,
        // where the editor won't receive a tab-switch focus event.
        if node.kind == .note, let tab = session.tabID(for: node.path), tab != writing.detached {
            writing.main.focus(tab)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let question = session.sourceQuestions.first {
                sourceQuestionBar(question)
                WorkspaceTheme.line.frame(height: 1)
            }
            HStack(spacing: 0) {
                WorkspaceRibbon(
                    session: session,
                    filesVisible: filesVisible,
                    graphOpen: graphTab.isSelected,
                    files: toggleFiles, quickCapture: quickCapture,
                    search: search, graph: { showGraph() },
                    importPDF: importPDF, activity: { showingActivity = true }
                )
                WorkspaceTheme.line.frame(width: 1)
                HSplitView {
                    if showsFiles { library.workspacePane(WorkspaceMetrics.files) }
                    readingSurface
                }
                .overlay {
                    if usesDrawer && showingDrawer {
                        ZStack(alignment: .leading) {
                            Color.black.opacity(0.08)
                                .onTapGesture { showingDrawer = false }
                            library
                                .frame(width: min(dividerMemory.files, 340))
                                .background(WorkspaceTheme.panel)
                                .shadow(color: .black.opacity(0.16), radius: 12, x: 4)
                                .onExitCommand { showingDrawer = false }
                        }
                    }
                }
            }
        }
        .background(WorkspaceTheme.canvas)
        // Preserve the actual split views, editor and graph underneath Search.
        // Their controls must not compete with results for clicks or VoiceOver.
        .disabled(searchPanel != nil)
        .accessibilityHidden(searchPanel != nil)
        .overlay {
            if let searchPanel {
                LibrarySearchPane(search: session.librarySearch, session: session, focus: searchPanel,
                                  exit: cancelSearch, didOpenItem: didOpenItem)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard searchPanel == nil, PDFDrop.arePDFs(urls), session.canAddPDFs else { return false }
            pdfDrop.add(urls)
            return true
        } isTargeted: {
            _ = pdfDrop.hover($0 && PDFDrop.files(on: NSPasteboard(name: .drag)) != nil)
        }
        .overlay {
            if droppingPDFs {
                Rectangle().strokeBorder(WorkspaceTheme.accent, lineWidth: 3).allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: SplitSize.self) { SplitSize(width: $0.size.width) } action: { splitSize = $0 }
        .onChange(of: usesDrawer) { showingDrawer = false }
        .onChange(of: graphTab) { if graphTab == .closed { graphExpanded = false } }
        .onChange(of: graphExpanded, initial: true) { session.workspace?.graphExpanded = graphExpanded }
        // Deactivate even when Search isn't mounted.
        .onChange(of: tools.searchFilters) {
            if !tools.searchFilters { session.librarySearch.clearFilters() }
        }
        .onChange(of: writing.revealInReader) { showNote() }
        .onChange(of: session.workspace?.warning, initial: true) {
            if session.error == nil, let warning = session.workspace?.warning { session.error = warning }
        }
        .onDisappear {
            dismissWindow(id: "explain-connection")
            if writing.detached != nil {
                writing.detached = nil
                dismissWindow(id: WritingWindows.windowID)
            }
        }
        .background(WorkspaceCloseGuard(session: session, closeSelectedTab: closeSelectedTab))
        .focusedSceneValue(\.workspaceActions, WorkspaceActions(
            session: session, graphSelected: graphTab.isSelected, searching: searchPanel != nil,
            navigate: navigate,
            newNote: { askForNewNote(nil) }, newFolder: { newFolderLocation = NewFolderLocation(parent: nil) },
            quickCapture: quickCapture, search: search, filesVisible: filesVisible, toggleFiles: toggleFiles,
            openGraph: { showGraph(dimension: $0) }, findInGraph: { graphFindRequest += 1 }, addPDF: importPDF,
            renameNote: graphTab.isSelected ? nil : session.activeTabPath.map { path in
                { askForNewName(choose(path)) }
            },
            trashNote: graphTab.isSelected ? nil : session.activeTabPath.map { path in
                { askToTrash(choose(path)) }
            }
        ))
        .alert("Move “\(trashedNote.map { session.title(for: $0.path) } ?? "")” to the Trash?", isPresented: Binding(
            get: { trashedNote != nil }, set: { if !$0 { trashedNote = nil } }
        ), presenting: trashedNote) { note in
            Button("Move to Trash", role: .destructive) {
                // This alert has to be gone before another one can report a problem.
                Task {
                    guard !showsOpenSheet(note.path) else { return }
                    session.trashNote(note.path, revision: note.revision)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { note in
            Text(trashMessage(note.path))
        }
        .sheet(isPresented: $showingActivity) { RecentActivity(session: session) }
        .alert("FolioWeft", isPresented: Binding(
            get: { session.error != nil },
            set: { if !$0 { session.error = nil } }
        )) {
            Button("OK") { session.error = nil }
        } message: {
            Text(session.error ?? "")
        }
        .sheet(item: $session.quickCapture) { draft in
            QuickCaptureSheet(draft: draft) {
                if session.saveQuickCapture() { showNote() }
            }
        }
        .sheet(item: $renamedNote) { note in
            NameDialog(title: "Rename Note", systemImage: "doc.text", identifier: "note", confirm: { name in
                do {
                    try session.renameNote(note.path, to: name, revision: note.revision)
                    return nil
                } catch {
                    return "Couldn’t rename the note. \(error.localizedDescription)"
                }
            }, filename: VaultMoves.editableName(of: note.path))
        }
        .sheet(item: $newFolderLocation) { location in
            NameDialog(newFolderIn: location.parent) { name in
                let folder = try session.createFolder(named: name, in: location.parent)
                if !filesVisible { toggleFiles() }
                if let parent = folder.parent { expandedFolders.insert(parent) }
            }
        }
        .sheet(item: $newNoteLocation) { location in
            NewNoteDialog(session: session, initialFolder: location.folder,
                          templates: location.templates) { path, template in
                showNote()
                if session.activeTabPath == path, let tab = session.tabID(for: path) {
                    let start = template.render(at: path)
                    if session.editorText.utf8.elementsEqual(start.markdown.utf8) {
                        writing.main.linkFocus = EditorFocus(tabID: tab, offset: start.offset)
                    }
                }
                newNoteLocation = nil
            }
        }
        .sheet(item: $missingSource) { item in
            MissingPDFDialog(session: session, question: item.question) { selected in
                missingSource = nil
                session.resolveSource(item.question, to: selected)
            }
        }
    }

    private var graphContent: some View {
        GraphView(
            graph: session.graph, memory: session.workspace?.graphMemory,
            activeNotePath: session.activeNote?.path, scope: Binding(
                get: { session.graphScope }, set: { session.showGraph($0) }
            ),
            dimension: $session.graphDimension,
            open: { node, page, heading in
                guard session.open(node, page: page) else { return }
                showNote()
                if let heading, let tab = session.tabID(for: node.path) {
                    let editor = tab == writing.detached ? writing.quick : writing.main
                    editor.linkFocus = EditorFocus(tabID: tab, fragment: heading)
                    if tab == writing.detached { openWindow(id: WritingWindows.windowID) }
                }
            },
            openLocal: { node in
                _ = session.open(node, asLocalGraph: true)
            },
            openUses: { node, page in
                if session.open(node, page: page), session.reader.source == node.path {
                    showNote()
                    session.showingSourceUses = true
                }
            },
            explain: { first, second in
                if session.selectExplanation(first: first, second: second) {
                    openWindow(id: "explain-connection")
                }
            },
            showingOptions: $graphOptionsOpen, findRequest: graphFindRequest, inspectorOpen: showingConnections,
            toggleInspector: session.activeNote == nil ? nil : { toggleGraphInspector() },
            expanded: graphExpanded, toggleExpansion: {
                graphExpanded.toggle()
                if graphExpanded { graphOptionsOpen = false }
            }
        )
        .environment(session)
        .environment(\.noteManagement, noteManagement)
        .currentConnections(in: session)
    }

    private func toggleGraphInspector() {
        let show = !showingConnections
        graphExpanded = false
        if splitSize == .compact { graphOptionsOpen = false }
        graphInspectorOpen = show
    }

    private func toggleFiles() {
        let show = !filesVisible
        if fillingWindow && !usesDrawer { graphExpanded = false }
        if usesDrawer { showingDrawer = show }
        else { sidebarVisible = show }
    }

    private func search() {
        if let searchPanel {
            searchPanel.request += 1
        } else {
            searchPanel = LibrarySearchFocus()
        }
    }

    private func cancelSearch() {
        guard let focus = searchPanel else { return }
        session.librarySearch.endNavigation()
        searchPanel = nil
        focus.restore()
    }

    private func showGraph(_ scope: GraphScope? = nil, dimension: GraphDimension? = nil) {
        showingDrawer = false
        if graphTab == .closed {
            graphInspectorOpen = !session.connections.isEmpty
            graphOptionsOpen = false
        }
        session.showGraph(scope, dimension: dimension)
    }

    private func navigate(_ direction: WorkspaceHistory.Direction) {
        showingDrawer = false
        session.navigate(direction)
    }

    private func closeSelectedTab() -> Bool {
        if searchPanel != nil {
            cancelSearch()
            return true
        }
        guard graphTab.isSelected || session.activeTabPath != nil || session.reader.source != nil else { return false }
        closeTabRequest += 1
        return true
    }

    private func showNote() {
        showingDrawer = false
        session.revealReader()
    }

    private func importPDF() {
        if addPDF() { showingDrawer = false }
    }

    private var pdfDrop: PDFDrop {
        PDFDrop(hover: { inside in
            droppingPDFs = searchPanel == nil && inside && session.canAddPDFs
            return droppingPDFs
        }, add: { files in
            guard searchPanel == nil else { return }
            session.addPDFs(files)
            showingDrawer = false
        })
    }

    private func quickCapture() {
        session.beginQuickCapture(fromGraph: graphTab.isSelected)
    }

    private var noteManagement: NoteManagement {
        NoteManagement(choose: choose, rename: askForNewName, trash: askToTrash)
    }

    private func choose(_ path: VaultPath) -> ChosenNote {
        ChosenNote(path: path, revision: session.revision(of: path))
    }

    private func askForNewName(_ note: ChosenNote) {
        if let obstacle = session.renameObstacle(note.path) {
            session.error = obstacle
        } else {
            renamedNote = note
        }
    }

    private func askToTrash(_ note: ChosenNote) {
        guard !showsOpenSheet(note.path) else { return }
        if let obstacle = session.trashObstacle(note.path) {
            session.error = obstacle
        } else {
            trashedNote = note
        }
    }

    /// A link or table being written in Quick Edit would go with the note.
    private func showsOpenSheet(_ path: VaultPath) -> Bool {
        writing.showsSheet(of: session.tabID(for: path), openWindow: openWindow)
    }

    private func trashMessage(_ path: VaultPath) -> String {
        let links = session.notesLinking(to: path)
        let consequence = switch links {
        case 0: ""
        case 1: "One note links to it. That link stops working. "
        default: "\(links) notes link to it. Those links stop working. "
        }
        // Files and the tabs show the file's name, the graph shows the heading.
        let differs = (path.name as NSString).deletingPathExtension != session.title(for: path)
        return (differs ? "The file is “\(path.name)”. " : "") + consequence + "You can put the note back from the Trash in Finder."
    }

    private func askForNewNote(_ folder: VaultPath?) {
        newNoteLocation = NewNoteLocation(folder: folder, templates: session.noteTemplates(fromGraph: graphTab.isSelected))
    }

    private func sourceQuestionBar(_ question: SourceQuestion) -> some View {
        HStack(spacing: 10) {
            Label("Missing PDF: \(question.source.path.name)", systemImage: "exclamationmark.triangle")
                .foregroundStyle(WorkspaceTheme.gold)
            Spacer()
            Button("Relink PDF…") { missingSource = MissingSource(question: question) }
                .accessibilityIdentifier("open-source-relink")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(WorkspaceTheme.gold.opacity(0.10))
    }
}
