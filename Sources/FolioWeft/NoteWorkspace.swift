import AppKit
import FolioWeftCore
import SwiftUI

private enum ControlWidth { case wide, compact, stacked }

struct NoteWorkspace<GraphContent: View>: View {
    private struct TabPresentation {
        var propertiesExpanded = false
        var propertyStructureVersion = 0
    }

    private struct PropertyPanel: Hashable {
        let tabID: UUID
        let version: Int
        let layout: NoteProperties.Layout
    }

    private struct PropertyFocus {
        let panel: PropertyPanel
        let field: NoteProperties.Field
    }

    let session: VaultSession
    let writing: WritingWindows
    @Environment(\.openWindow) private var openWindow
    @Environment(\.isEnabled) private var isEnabled
    @Bindable var editorConnection: MarkdownEditorConnection
    let newNote: () -> Void
    let browse: () -> Void
    let addPDF: () -> Void
    let pdfDrop: PDFDrop
    private var graphTab: GraphTabState { session.graphTab }
    let openLocalGraph: () -> Void
    @ViewBuilder let graphContent: () -> GraphContent
    @State private var controlWidth: ControlWidth = .wide
    private var compactControls: Bool { controlWidth != .wide }
    @State private var inspectorOpen = false
    @State private var reviewingHistory = false
    @State private var reviewedSearch: UUID?
    @State private var comparison: SearchComparisonRequest?
    @State private var editorFocus: EditorFocus?
    @State private var propertyFocus: PropertyFocus?
    @State private var tabPresentation: [UUID: TabPresentation] = [:]
    @AppStorage("formatBarVisible") private var showFormatting = false
    @AppStorage("editorPointSize") private var pointSize = EditorTypography.standard

    var body: some View {
        let openTabs = Set(session.tabPaths.compactMap { session.tabID(for: $0) })
        ZStack {
            noteContent
                .opacity(graphTab.isSelected ? 0 : 1)
                .disabled(graphTab.isSelected)
                .accessibilityHidden(graphTab.isSelected)
                .allowsHitTesting(!graphTab.isSelected)
            if graphTab != .closed {
                graphContent()
                    .opacity(graphTab.isSelected ? 1 : 0)
                    .disabled(!graphTab.isSelected)
                    .accessibilityHidden(!graphTab.isSelected)
                    .allowsHitTesting(graphTab.isSelected)
            }
        }
        .background(WorkspaceTheme.canvas)
        .focusedSceneValue(\.noteActions, isEnabled ? actions : nil)
        .sheet(isPresented: $reviewingHistory) {
            SuggestionHistoryView(session: session, initialSearch: reviewedSearch)
        }
        .sheet(item: $comparison) { request in
            SearchComparisonView(session: session, request: request, insertLink: insertLink)
        }
        .onGeometryChange(for: ControlWidth.self) {
            $0.size.width < 430 ? .stacked : $0.size.width < 530 ? .compact : .wide
        } action: { controlWidth = $0 }
        .sheet(item: $editorConnection.linkRequest) { request in
            MarkdownLinkSheet(request: request, session: session, editor: editorConnection)
                .onDisappear {
                    if !graphTab.isSelected, let path = session.activeTabPath, session.tabID(for: path) == request.tab {
                        editorFocus = EditorFocus(tabID: request.tab)
                    }
                }
        }
        .alert("Note Editor", isPresented: Binding(
            get: { editorConnection.notice != nil }, set: { if !$0 { editorConnection.notice = nil } }
        )) {
            Button("OK") { editorConnection.notice = nil }
        } message: { Text(editorConnection.notice ?? "") }
        .onChange(of: graphTab.isSelected) {
            if graphTab.isSelected {
                inspectorOpen = false
                editorConnection.navigation = nil
            }
        }
        .onChange(of: session.activeTabPath) {
            inspectorOpen = false
            editorFocus = nil
            propertyFocus = nil
        }
        .onChange(of: openTabs) {
            tabPresentation = tabPresentation.filter { openTabs.contains($0.key) }
            writing.keep(openTabs)
        }
    }

    private var actions: NoteActions? {
        guard !graphTab.isSelected, let path = session.activeTabPath, let tab = session.tabID(for: path),
              writing.detached != tab else { return nil }
        return NoteActions(editor: editorConnection, tab: tab, detached: false,
                           save: { save(path, tab: tab) }, move: { moveEditor(tab) })
    }

    private func save(_ path: VaultPath, tab: UUID) {
        guard !graphTab.isSelected, session.activeTabPath == path, session.tabID(for: path) == tab,
              writing.detached != tab else { return }
        editorConnection.endTyping()
        session.saveAndContinueEditing(path)
    }

    private func moveEditor(_ tab: UUID) {
        guard let path = session.activeTabPath, session.tabID(for: path) == tab,
              !graphTab.isSelected, editorConnection.linkRequest == nil,
              writing.quick.canMove else { return }
        editorConnection.prepareToMove()
        writing.quick.prepareToMove()
        writing.placement.linkedFrom = nil
        writing.detached = tab
        openWindow(id: WritingWindows.windowID)
    }

    @discardableResult
    private func insertLink(_ match: RelatedNote) -> Bool {
        guard let focus = editorConnection.addLink(to: match, in: session) else { return false }
        inspectorOpen = false
        editorFocus = focus
        return true
    }

    private func editLinkedNote(_ link: NoteLink) {
        guard !graphTab.isSelected, editorConnection.linkRequest == nil, writing.quick.canMove,
              let tab = session.tabForQuickEdit(link.target) else { return }
        writing.quick.prepareToMove()
        writing.placement.linkedFrom = link.target == session.activeTabPath ? nil : editorConnection.host
        writing.quick.linkFocus = link.editorAnchor.map { EditorFocus(tabID: tab, fragment: $0) }
        writing.detached = tab
        openWindow(id: WritingWindows.windowID)
    }

    @ViewBuilder
    private var noteContent: some View {
        VStack(spacing: 0) {
            if let path = session.activeTabPath, let tabID = session.tabID(for: path), writing.detached == tabID {
                detachedNote(path)
            } else if let path = session.activeTabPath, let tabID = session.tabID(for: path) {
                // Reuse the native text view's last complete parse. A large
                // draft can advance before its derived header catches up.
                let draft = session.isDirty(path) || session.indexingEdits.contains(path)
                    ? editorConnection.parsedDocument(for: tabID, path: path, text: session.editorText) ?? session.activeNote
                    : session.activeNote
                let current = draft?.markdown.sameUTF8(session.editorText) == true
                let presentation = presentation(for: tabID)
                let sourceMode = writing.sourceMode(tabID).wrappedValue
                breadcrumb(path, citation: session.primaryCitation(for: draft), current: current)
                if session.editorConflict {
                    conflictBar
                }
                editingControls(presentation, note: sourceMode ? nil : draft, path: path, tabID: tabID)
                MarkdownEditor(
                    id: tabID,
                    path: path,
                    text: session.editorText,
                    sourceMode: sourceMode,
                    focus: editorConnection.linkFocus ?? editorFocus,
                    textChanged: { text in
                        session.edit(text, at: path, tab: tabID)
                    },
                    follow: { writing.follow($0, session: session, openWindow: openWindow) },
                    connection: editorConnection,
                    isActive: !graphTab.isSelected,
                    isCurrent: { source in
                        !graphTab.isSelected && session.activeTabPath == path && session.tabID(for: path) == tabID
                            && session.editorText.sameUTF8(source)
                            && writing.detached != tabID && writing.sourceMode(tabID).wrappedValue == sourceMode
                    },
                    controls: EditorControls(formatting: $showFormatting, size: $pointSize,
                                             save: { save(path, tab: tabID) }, move: { moveEditor(tabID) }),
                    pointSize: pointSize,
                    ownsTab: { writing.detached != tabID && session.tabID(for: path) == tabID },
                    vaultFiles: { Set(session.graph.nodes.map(\.path)) },
                    history: { session.history },
                    fileExists: { FileManager.default.fileExists(atPath: session.root.appending(path: $0.value).path) },
                    quickEditLink: { link in editLinkedNote(link) },
                    openedDocument: current ? draft : nil,
                    pdfDrop: pdfDrop
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .noteFinder(editorConnection, tab: tabID, sourceMode: sourceMode)
                if let passage = session.returnReading.visible, passage.anchor == path {
                    ReturnPassageBar(session: session, passage: passage)
                }
                statusBar(path, draft: draft)
            } else {
                emptyWorkspace
            }
        }
    }

    private func detachedNote(_ path: VaultPath) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 27, weight: .light))
                .foregroundStyle(WorkspaceTheme.accent)
                .accessibilityHidden(true)
            Text("Editing in Quick Edit").font(.headline)
            Text(path.value)
                .lineLimit(2).truncationMode(.middle)
                .foregroundStyle(WorkspaceTheme.muted)
                .multilineTextAlignment(.center)
                .help(path.value)
            HStack(spacing: 8) {
                Button { openWindow(id: WritingWindows.windowID) } label: {
                    Text("Show Window").padding(.horizontal, 14).frame(height: 30).contentShape(Rectangle())
                }
                .buttonStyle(WorkspacePrimaryStyle())
                .accessibilityIdentifier("show-quick-editor")
                Button {
                    // Otherwise show the sheet that still needs an answer.
                    if !writing.returnToTab() { openWindow(id: WritingWindows.windowID) }
                } label: {
                    Text("Return to Tab").padding(.horizontal, 12).frame(height: 30).contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
                .accessibilityIdentifier("return-editor")
            }
            .font(.system(size: 13, weight: .medium))
            .fixedSize()
            .padding(.top, 6)
        }
        .frame(maxWidth: 340)
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func presentation(for tabID: UUID) -> Binding<TabPresentation> {
        Binding {
            tabPresentation[tabID, default: TabPresentation()]
        } set: { value in
            tabPresentation[tabID] = value
        }
    }

    private func breadcrumb(_ path: VaultPath, citation: NoteLink?, current: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                HStack(spacing: 6) {
                    PixelGlyph.folder
                        .foregroundStyle(WorkspaceTheme.muted)
                        .accessibilityHidden(true)
                    Text(path.parent?.value ?? session.root.lastPathComponent)
                        .font(WorkspaceTheme.metadata)
                        .foregroundStyle(WorkspaceTheme.muted)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Text("/")
                        .font(WorkspaceTheme.metadata)
                        .foregroundStyle(WorkspaceTheme.muted)
                        .accessibilityHidden(true)
                    Text((path.name as NSString).deletingPathExtension)
                        .fontWeight(.medium)
                        .foregroundStyle(WorkspaceTheme.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                        .accessibilityIdentifier("active-note-title")
                }
                .font(.system(size: 12))
                .accessibilityElement(children: .combine)
                .accessibilityLabel(path.value)
                .accessibilityIdentifier("active-note-path")
                .help(path.value)
                .layoutPriority(1)
                Spacer(minLength: 4)
                if let citation, let page = citation.pdfPage,
                   session.reader.source != citation.target || session.reader.page != page {
                    Button { session.openCitation(citation) } label: {
                        breadcrumbAction("Go to p. \(page)", icon: .pdf)
                    }
                    .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                    .help("Open \(session.title(for: citation.target)) at page \(page)")
                    .accessibilityLabel("Open cited page \(page)")
                    .accessibilityIdentifier("open-cited-page")
                    .disabled(!current)
                }
                if session.activeNote != nil {
                    let count = session.indexingEdits.isEmpty ? session.connections.count : 0
                    Button {
                        inspectorOpen.toggle()
                    } label: {
                        breadcrumbAction("Connections", icon: .nodes, count: count > 0 ? count : nil)
                    }
                    .buttonStyle(WorkspaceToolStyle(selected: inspectorOpen))
                    .help("Connections and filing")
                    .accessibilityLabel(count > 0 ? "Connections (\(count))" : "Connections")
                    .accessibilityIdentifier("open-note-details")
                    .popover(isPresented: $inspectorOpen, arrowEdge: .bottom) {
                        NoteInspector(session: session, openLocalGraph: {
                            inspectorOpen = false
                            openLocalGraph()
                        }, insertLink: { match in
                            insertLink(match)
                        }, reviewSearch: { search in
                            inspectorOpen = false
                            reviewedSearch = search
                            reviewingHistory = true
                        }, compareSearches: { focus in
                            inspectorOpen = false
                            comparison = SearchComparisonRequest(path: path, focus: focus)
                        }, didOpenItem: { inspectorOpen = false })
                        .frame(width: 400, height: 510)
                    }
                }
                if let tab = session.tabID(for: path) {
                    FindInNoteButton(editor: editorConnection, tab: tab)
                    WorkspaceTheme.line.frame(width: 1, height: 14).padding(.horizontal, 2)
                    Button { moveEditor(tab) } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 26, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(WorkspaceToolStyle())
                    .help("Move Note to Quick Edit (⌥⌘E)")
                    .accessibilityLabel("Move Note to Quick Edit")
                    .accessibilityIdentifier("pop-out-editor")
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .workspaceHeader()
        }
        .background(WorkspaceTheme.canvas)
    }

    private func breadcrumbAction(_ title: String, icon: PixelGlyph, count: Int? = nil) -> some View {
        Group {
            if compactControls {
                icon
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            } else {
                HStack(spacing: 5) {
                    icon
                    Text(title)
                    if let count {
                        Text(count, format: .number)
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(WorkspaceTheme.periwinkle)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(WorkspaceTheme.periwinkle.opacity(0.14), in: Capsule())
                    }
                }
                .padding(.horizontal, 7)
                .frame(height: 28)
                .fixedSize()
                .contentShape(Rectangle())
            }
        }
        .font(.system(size: 12, weight: .medium))
    }

    private func editingControls(
        _ presentation: Binding<TabPresentation>, note: NoteDocument?, path: VaultPath, tabID: UUID
    ) -> some View {
        let frontMatter = note?.frontMatter
        let properties = note.map { EditableProperties(
            markdown: $0.markdown, frontMatter: $0.frontMatter, historyID: session.activeHistoryID
        ) }
        let expanded = presentation.wrappedValue.propertiesExpanded
        let stack = controlWidth == .stacked
        let toolbar = stack
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 7))
            : AnyLayout(HStackLayout(spacing: 12))
        let modes = HStack(spacing: 9) {
            FormattingToggle(isShown: $showFormatting, editor: editorConnection)
            EditingModePicker(sourceMode: writing.sourceMode(tabID))
        }
        return VStack(alignment: .leading, spacing: 8) {
            toolbar {
                if stack { modes }
                if let properties {
                    propertyActions(presentation, properties: properties, frontMatter: frontMatter, path: path, tabID: tabID)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !stack { modes }
            }
            .frame(maxWidth: .infinity, alignment: stack ? .leading : .trailing)
            if let properties, frontMatter != nil, expanded {
                let panel = PropertyPanel(
                    tabID: tabID, version: presentation.wrappedValue.propertyStructureVersion,
                    layout: NoteProperties.Layout(properties)
                )
                NoteProperties(
                    properties: properties,
                    performShortcut: { performPropertyShortcut($0, path: path, panel: panel) },
                    changeValue: { row, item, value, editGroup in
                        changeProperty(row, item: item, value: value, editGroup: editGroup, path: path, panel: panel)
                    },
                    changeStructure: { changePropertyStructure($0, frontMatter: frontMatter, path: path, tabID: tabID) },
                    requestedFocus: Binding {
                        propertyFocus?.panel == panel ? propertyFocus?.field : nil
                    } set: { field in
                        guard propertyFocus?.panel == panel else { return }
                        propertyFocus = field.map { PropertyFocus(panel: panel, field: $0) }
                    }
                )
                .id(panel)
            }
            if showFormatting {
                FormattingBar(editor: editorConnection, tab: tabID)
            }
        }
        .writingHeader(pointSize: pointSize)
        .frame(maxWidth: .infinity)
    }

    private func propertyActions(
        _ presentation: Binding<TabPresentation>, properties: EditableProperties,
        frontMatter: Substring?, path: VaultPath, tabID: UUID
    ) -> some View {
        let expanded = presentation.wrappedValue.propertiesExpanded
        let hasTags = properties.rows.contains { $0.name?.lowercased() == "tags" }
        let rowCount = properties.rows.count
        return HStack(spacing: 6) {
            if frontMatter != nil {
                Button {
                    presentation.wrappedValue.propertiesExpanded.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                            .font(.system(size: 9, weight: .semibold))
                            .frame(width: 10)
                            .accessibilityHidden(true)
                        Text("Properties")
                        if rowCount > 0 {
                            Text("· \(rowCount)")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(WorkspaceTheme.muted)
                        }
                    }
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceToolStyle(selected: expanded))
                .accessibilityLabel("Properties")
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("note-properties-toggle")
            }
            AddPropertyButton(.property, offersTags: !hasTags) { name in
                changePropertyStructure(.addProperty(name), frontMatter: frontMatter, path: path, tabID: tabID)
            }
            .labelStyle(CompactPropertyLabel(iconOnly: controlWidth == .compact && frontMatter != nil))
            .disabled(!properties.canAddProperty)
            .help(properties.canAddProperty ? "Add a note property" : "Edit this front matter in Source mode")
            .id(tabID)
        }
    }

    private func performPropertyShortcut(
        _ shortcut: NoteProperties.Shortcut, path: VaultPath, panel: PropertyPanel
    ) -> Bool {
        let tabID = panel.tabID
        guard session.activeTabPath == path, session.tabID(for: path) == tabID else { return false }
        switch shortcut {
        case .saveNote:
            guard !session.editorConflict else { return false }
            save(path, tab: tabID)
        case .savePassage:
            guard !session.editorConflict, session.reader.source != nil else { return false }
            session.capture()
        case .history(let action):
            guard editorConnection.performHistory(action, tabID: tabID) else { return false }
            let layout = currentPropertyNote(path: path, tabID: tabID)?.frontMatter.map {
                NoteProperties.Layout(EditableProperties(frontMatter: $0, historyID: session.activeHistoryID))
            }
            if layout != panel.layout {
                // Undo can remove the focused field. Keep the next shortcut in the same note history.
                editorFocus = EditorFocus(tabID: tabID)
            }
        }
        return true
    }

    private func changeProperty(
        _ row: EditableProperties.Row, item: Int?, value: String, editGroup: UUID, path: VaultPath, panel: PropertyPanel
    ) {
        guard let note = currentPropertyNote(path: path, tabID: panel.tabID), let frontMatter = note.frontMatter,
              presentation(for: panel.tabID).wrappedValue.propertyStructureVersion == panel.version else { return }
        let properties = EditableProperties(frontMatter: frontMatter, historyID: session.activeHistoryID)
        // A field editor can submit while SwiftUI is replacing a row or list item.
        guard NoteProperties.Layout(properties) == panel.layout else { return }
        let updated = if let item {
            properties.replacingListItem(at: item, for: row.id, with: value)
        } else {
            properties.replacingValue(for: row.id, with: value)
        }
        guard let updated else {
            if row.name == "id", case .scalar = row.value, UUID(uuidString: value) != nil {
                session.error = "A different UUID would disconnect this note from its FolioWeft history."
            }
            return
        }
        applyProperties(updated, replacing: note.markdown, tabID: panel.tabID, editGroup: editGroup)
    }

    private func changePropertyStructure(
        _ change: NoteProperties.StructureChange, frontMatter expected: Substring?, path: VaultPath, tabID: UUID
    ) -> String? {
        guard let note = currentPropertyNote(path: path, tabID: tabID),
              note.frontMatter.map({ Data($0.utf8) }) == expected.map({ Data($0.utf8) }) else {
            return "The note changed. Open the control again."
        }
        let properties = EditableProperties(
            markdown: note.markdown, frontMatter: note.frontMatter, historyID: session.activeHistoryID
        )
        let updated: String?
        do {
            switch change {
            case .addProperty(let name): updated = try properties.addingProperty(named: name)
            case .removeProperty(let row): updated = properties.removingProperty(for: row)
            case .addTag(let tag, let row): updated = try properties.addingTag(tag, for: row)
            case .removeTag(let item, let row): updated = properties.removingTag(at: item, for: row)
            }
        } catch {
            return error.localizedDescription
        }
        guard let updated else { return "This property changed. Open the control again." }
        guard !updated.utf8.elementsEqual(note.markdown.utf8) else { return nil }
        let presentation = presentation(for: tabID)
        presentation.wrappedValue.propertyStructureVersion += 1
        if case .addProperty = change { presentation.wrappedValue.propertiesExpanded = true }
        applyProperties(updated, replacing: note.markdown, tabID: tabID, editGroup: UUID())
        if let updatedNote = currentPropertyNote(path: path, tabID: tabID), let frontMatter = updatedNote.frontMatter {
            let properties = EditableProperties(frontMatter: frontMatter, historyID: session.activeHistoryID)
            let panel = PropertyPanel(
                tabID: tabID, version: presentation.wrappedValue.propertyStructureVersion,
                layout: NoteProperties.Layout(properties)
            )
            propertyFocus = propertyField(after: change, in: properties.rows).map {
                PropertyFocus(panel: panel, field: $0)
            }
        } else {
            propertyFocus = nil
        }
        if propertyFocus == nil { editorFocus = EditorFocus(tabID: tabID) }
        return nil
    }

    private func propertyField(
        after change: NoteProperties.StructureChange, in rows: [EditableProperties.Row]
    ) -> NoteProperties.Field? {
        switch change {
        case .addProperty:
            return rows.last.flatMap(firstPropertyField)
        case .removeProperty(let row):
            return rows.dropFirst(row).lazy.compactMap(firstPropertyField).first
                ?? rows.prefix(row).reversed().lazy.compactMap(firstPropertyField).first
        case .addTag(_, let row):
            guard rows.indices.contains(row), case .list(let items) = rows[row].value, !items.isEmpty else { return nil }
            return NoteProperties.Field(row: row, item: items.count - 1)
        case .removeTag(let item, let row):
            guard rows.indices.contains(row), case .list(let items) = rows[row].value, !items.isEmpty else { return nil }
            return NoteProperties.Field(row: row, item: min(item, items.count - 1))
        }
    }

    private func firstPropertyField(in row: EditableProperties.Row) -> NoteProperties.Field? {
        switch row.value {
        case .scalar: NoteProperties.Field(row: row.id, item: nil)
        case .list(let items) where !items.isEmpty || !row.canEditTags: NoteProperties.Field(row: row.id, item: 0)
        default: nil
        }
    }

    private func currentPropertyNote(path: VaultPath, tabID: UUID) -> NoteDocument? {
        guard session.activeTabPath == path, session.tabID(for: path) == tabID,
              !writing.sourceMode(tabID).wrappedValue else { return nil }
        return try? NoteDocument(path: path, bytes: Data(session.editorText.utf8))
    }

    private func applyProperties(_ updated: String, replacing current: String, tabID: UUID, editGroup: UUID) {
        guard !updated.utf8.elementsEqual(current.utf8) else { return }
        editorConnection.updateDraft(tabID: tabID, before: current, after: updated, group: editGroup, name: "Edit Property")
        session.editorText = updated
    }

    private var conflictBar: some View {
        HStack(spacing: 10) {
            Label("Note changed on disk", systemImage: "exclamationmark.triangle")
                .foregroundStyle(WorkspaceTheme.gold)
                .accessibilityIdentifier("editor-conflict")
                .layoutPriority(1)
            Spacer(minLength: 0)
            Button("Save a Copy") { session.saveEditorAsCopy() }
                .accessibilityIdentifier("save-editor-copy")
            Button("Reload…") { reloadEditor() }
                .accessibilityIdentifier("reload-editor")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(WorkspaceTheme.gold.opacity(0.10))
    }

    private func statusBar(_ path: VaultPath, draft: NoteDocument?) -> some View {
        let dirty = session.isDirty(path)
        let updating = session.indexingEdits.contains(path)
        let canComment = draft?.passageEnd != nil && !session.editorConflict
        let needsReason = draft?.metadata.isPassage == true && draft?.reason == nil
            && draft?.body.first?.isNewline == true && !dirty
        // Keep the text viewport the same height through edits, saves and tab changes.
        return VStack(spacing: 0) {
            Rectangle().fill(WorkspaceTheme.line).frame(height: 1)
            HStack(spacing: 10) {
                if canComment, let tab = session.tabID(for: path) {
                    PassageCommentButton(editor: editorConnection, tab: tab)
                }
                if needsReason, let note = draft, let tabID = session.tabID(for: path) {
                    Button("Add Reason") {
                        editorFocus = EditorFocus(tabID: tabID, offset: note.body.startIndex.utf16Offset(in: note.markdown))
                    }
                    .buttonStyle(.borderless)
                    .tint(WorkspaceTheme.accent)
                    .help("Add why you saved this passage above the quote")
                    .accessibilityIdentifier("add-reason")
                }
                Spacer(minLength: 0)
                if dirty {
                    Text("Unsaved")
                        .font(WorkspaceTheme.metadata)
                        .foregroundStyle(WorkspaceTheme.gold)
                        .accessibilityIdentifier("editor-dirty")
                    Button {
                        if let tab = session.tabID(for: path) { save(path, tab: tab) }
                    } label: {
                        Text("Save Note")
                            .font(.system(size: 11.5, weight: .medium))
                            .padding(.horizontal, 7)
                            .frame(height: 24)
                    }
                    .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                    .help("Save Note (⌘S)")
                    .accessibilityIdentifier("save-note")
                } else if updating {
                    HStack(spacing: 6) {
                        Text(session.isRefreshing ? "Saved · Updating links…" : "Saved · Refresh needed")
                            .font(WorkspaceTheme.metadata)
                            .foregroundStyle(WorkspaceTheme.muted)
                            .accessibilityIdentifier("editor-updating")
                        if !session.isRefreshing {
                            Button { session.requestRefresh() } label: {
                                Text("Refresh")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .padding(.horizontal, 6)
                                    .frame(height: 22)
                            }
                            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                            .help("Refresh Vault (⌘R)")
                        }
                    }
                } else {
                    HStack(spacing: 5) {
                        PixelGlyph.check.foregroundStyle(WorkspaceTheme.mint).accessibilityHidden(true)
                        Text("Saved").font(WorkspaceTheme.metadata).foregroundStyle(WorkspaceTheme.muted)
                    }
                }
            }
            .font(.caption)
            .controlSize(.small)
            .padding(.horizontal, 14)
            .frame(height: 34)
        }
        .background(WorkspaceTheme.panel)
    }

    private var emptyWorkspace: some View {
        VStack(spacing: 18) {
            PixelGlyph.book
                .scaleEffect(4)
                .frame(width: 64, height: 52)
                .foregroundStyle(WorkspaceTheme.accent)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text("Open a note")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(WorkspaceTheme.text)
                    .accessibilityAddTraits(.isHeader)
                Text("Choose a note in Files or start a new one.")
                    .foregroundStyle(WorkspaceTheme.muted)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 8) {
                Button(action: newNote) {
                    Text("New Note…").padding(.horizontal, 14).frame(height: 32).contentShape(Rectangle())
                }
                .buttonStyle(WorkspacePrimaryStyle())
                .accessibilityIdentifier("new-note-empty")
                emptyAction("Search Vault", action: browse)
                    .accessibilityIdentifier("open-existing-note")
                if session.reader.source == nil {
                    emptyAction("Add PDF…", action: addPDF)
                        .disabled(session.isImportingPDF)
                        .accessibilityIdentifier("add-pdf-empty")
                }
            }
            .font(.system(size: 13, weight: .medium))
            .fixedSize()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).padding(.horizontal, 10).frame(height: 32).contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
        .background(WorkspaceTheme.muted.opacity(0.10), in: PixelPlate())
    }

    private func reloadEditor() {
        let alert = NSAlert()
        alert.messageText = "Reload the note from disk?"
        alert.informativeText = "This will discard the unsaved edits in this tab."
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1B}"
        alert.addButton(withTitle: "Reload").hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn { session.reloadEditor() }
    }

}

private struct CompactPropertyLabel: LabelStyle {
    let iconOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        if iconOnly {
            configuration.icon.frame(width: 24, height: 24).contentShape(Rectangle())
                .accessibilityLabel("Add property")
        } else {
            Label(configuration).labelStyle(.titleAndIcon)
        }
    }
}
