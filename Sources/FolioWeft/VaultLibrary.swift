import Foundation
import FolioWeftCore
import SwiftUI

struct VaultLibrary: View {
    @Bindable var session: VaultSession
    @Binding var expandedFolders: Set<VaultPath>
    let visibleSource: VaultPath?
    let newNote: (VaultPath?) -> Void
    let manage: NoteManagement
    let newFolder: (VaultPath?) -> Void
    let vaults: VaultActions
    let didOpenItem: (IndexedNode) -> Void
    // Only for pictures, which have no pointer. Draws this row as if hovered.
    var hoverPreview: VaultPath?
    @State private var showSkipped = false
    @State private var revealRequest: VaultPath?

    var body: some View {
        VStack(spacing: 0) {
            header
            fileTree
            if !session.skippedNotes.isEmpty {
                SkippedNotesButton(paths: session.skippedNotes, showing: $showSkipped)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
            }
            vaultButton
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WorkspaceTheme.panel)
        .onChange(of: selectedFile, initial: true) { _, path in reveal(path) }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Text("Files")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WorkspaceTheme.text)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            headerTool("New Note", glyph: .newNote, hint: "New Note… (⌘N)", id: "files-new-note") { newNote(nil) }
            headerTool("New Folder", glyph: .newFolder, hint: "New Folder…", id: "new-folder") { newFolder(nil) }
            headerTool("Collapse All Folders", glyph: .collapseAll, hint: "Collapse All Folders",
                       id: "collapse-all-folders") { expandedFolders.removeAll() }
                .disabled(expandedFolders.isEmpty)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .workspaceHeader()
    }

    private func headerTool(_ label: String, glyph: PixelGlyph, hint: String, id: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            glyph
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.periwinkle))
        .help(hint)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    // Opening a PDF alongside a note leaves the note selected. In particular,
    // don't scroll away from a PDF the owner just clicked in a long tree.
    private var selectedFile: VaultPath? { session.activeTabPath ?? visibleSource }

    private var readyToReveal: VaultPath? {
        guard let path = revealRequest, path == selectedFile, session.graph.node(at: path) != nil else { return nil }
        var folder = path.parent
        while let parent = folder {
            guard expandedFolders.contains(parent) else { return nil }
            folder = parent.parent
        }
        return path
    }

    @ViewBuilder private var fileTree: some View {
        let rows = session.fileTree.visibleRows(expanded: expandedFolders)
        if rows.isEmpty {
            emptyVault
        } else {
            GeometryReader { pane in
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                switch row.entry {
                                case .folder(let path): folderRow(path, row: row, width: pane.size.width - 14)
                                case .file(let path):
                                    if let node = session.graph.node(at: path) {
                                        fileRow(node, row: row, width: pane.size.width - 14)
                                    }
                                }
                            }
                        }
                        .padding(7)
                        .frame(minHeight: pane.size.height, alignment: .top)
                        // Behind the rows, so that each row keeps its own menu.
                        .background { emptyArea }
                    }
                    // A new selection may need its parents or index entry first.
                    // A later manual expansion should leave the folder in place.
                    .onChange(of: readyToReveal, initial: true) { _, path in
                        guard let path else { return }
                        reader.scrollTo(path)
                        revealRequest = nil
                    }
                    .accessibilityIdentifier("vault-file-tree")
                }
            }
        }
    }

    private func folderRow(_ path: VaultPath, row: VaultFileTree.Row, width: CGFloat) -> some View {
        let tree = session.fileTree
        let expanded = expandedFolders.contains(path)
        // When an ancestor is folded it takes over the cue from the hidden folder.
        let current = expanded ? selectedFile?.parent == path : selectedFile?.value.hasPrefix(path.value + "/") == true
        return FolderRow(
            path: path, depth: row.depth, width: width, guide: row.guide(from: selectedFile?.parent),
            expanded: expanded, current: current, isEmpty: tree.isEmpty(path), files: tree.fileCount(in: path),
            previewsHover: hoverPreview == path,
            toggle: { expandedFolders.formSymmetricDifference([path]) },
            menu: FolderMenu(path: path, root: session.root, tree: tree, expanded: expandedFolders,
                             newNote: { newNote(path) }, newFolder: { newFolder(path) },
                             expandInside: { expandedFolders.formUnion([path] + session.fileTree.folders(inside: path)) },
                             collapseInside: { expandedFolders.subtract(session.fileTree.folders(inside: path)) })
        )
    }

    private func fileRow(_ node: IndexedNode, row: VaultFileTree.Row, width: CGFloat) -> some View {
        FileRow(
            node: node, depth: row.depth, width: width, guide: row.guide(from: selectedFile?.parent),
            selected: selectedFile == node.path, inReader: node.kind != .note && visibleSource == node.path,
            previewsHover: hoverPreview == node.path,
            open: { if session.open(node) { didOpenItem(node) } },
            menu: FileMenu(node: node, root: session.root, manage: manage)
        )
    }

    private func reveal(_ path: VaultPath?) {
        revealRequest = path
        var folder = path?.parent
        while let parent = folder {
            expandedFolders.insert(parent)
            folder = parent.parent
        }
    }

    private var emptyArea: some View {
        Color.clear
            .contentShape(Rectangle())
            .contextMenu {
                VaultMenu(root: session.root, newNote: { newNote(nil) }, newFolder: { newFolder(nil) })
            }
            .accessibilityHidden(true)
    }

    private var emptyVault: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No files yet")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WorkspaceTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 4)
            emptyAction("New Note…", glyph: .newNote, id: "empty-vault-new-note") { newNote(nil) }
            emptyAction("New Folder…", glyph: .newFolder, id: "empty-vault-new-folder") { newFolder(nil) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { emptyArea }
    }

    private func emptyAction(_ title: String, glyph: PixelGlyph, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                glyph.accessibilityHidden(true)
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
        .background(WorkspaceTheme.accent.opacity(0.09), in: PixelPlate())
        .accessibilityIdentifier(id)
    }

    private var vaultButton: some View {
        let name = session.root.lastPathComponent
        let sharedName = vaults.recent.entries.contains { $0.name == name && $0.path != session.root.path }
        let parent = (session.root.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        return Menu {
            Button("Open Vault…", action: vaults.choose)
            vaults.recentItems(current: session.root)
            Divider()
            RevealVaultButton(root: session.root)
            Button("Close Vault", action: vaults.close)
                .disabled(session.isImportingPDF)
        } label: {
            HStack(spacing: 8) {
                PixelGlyph.book
                    .foregroundStyle(WorkspaceTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WorkspaceTheme.text)
                    if sharedName {
                        Text(verbatim: parent)
                            .font(WorkspaceTheme.metadata)
                            .foregroundStyle(WorkspaceTheme.muted)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 0)
                VStack(spacing: 3) {
                    PixelGlyph.chevron.rotationEffect(.degrees(180))
                    PixelGlyph.chevron
                }
                .foregroundStyle(WorkspaceTheme.muted)
            }
            .padding(.horizontal, 13)
            .frame(height: sharedName ? 46 : 35)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
        }
        .menuStyle(.button)
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
        .menuIndicator(.hidden)
        .overlay(alignment: .top) {
            Rectangle().fill(WorkspaceTheme.line).frame(height: 1)
        }
        .help("Switch Vault · \(session.root.path)")
        .accessibilityLabel("Switch Vault")
        .accessibilityValue("\(name) — \(parent)")
        .accessibilityIdentifier("vault-name")
    }
}

struct SkippedNotesButton: View {
    let paths: [VaultPath]
    @Binding var showing: Bool

    var body: some View {
        Button { showing = true } label: {
            Label("Skipped notes (\(paths.count))", systemImage: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 8)
                .frame(height: 26)
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.gold))
        .accessibilityIdentifier("skipped-notes")
        .popover(isPresented: $showing) {
            VStack(alignment: .leading) {
                Text("These files aren’t UTF-8. Their original bytes are unchanged.")
                    .font(.callout)
                ScrollView {
                    ForEach(paths, id: \.self) { path in
                        Text(verbatim: path.value).textSelection(.enabled).font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(width: 320, height: 150)
            .padding(12)
        }
    }
}
