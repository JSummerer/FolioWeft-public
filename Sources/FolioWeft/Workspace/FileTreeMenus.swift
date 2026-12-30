import AppKit
import FolioWeftCore
import SwiftUI

/// Right-clicking a row and its More tool offer the same items.
struct FolderMenu: View {
    let path: VaultPath
    let root: URL
    let tree: VaultFileTree
    let expanded: Set<VaultPath>
    let newNote: () -> Void
    let newFolder: () -> Void
    let expandInside: () -> Void
    let collapseInside: () -> Void

    var body: some View {
        let changes = tree.changes(inside: path, expanded: expanded)
        Button("New Note Here…", action: newNote)
            .accessibilityIdentifier("new-note-in-\(path.value)")
        Button("New Folder Here…", action: newFolder)
            .accessibilityIdentifier("new-folder-in-\(path.value)")
        if changes.expand || changes.collapse { Divider() }
        if changes.expand {
            Button("Expand All Inside", action: expandInside)
                .accessibilityIdentifier("expand-inside-\(path.value)")
        }
        if changes.collapse {
            Button("Collapse All Inside", action: collapseInside)
                .accessibilityIdentifier("collapse-inside-\(path.value)")
        }
        Divider()
        LocationItems(path: path, root: root)
    }
}

struct FileMenu: View {
    let node: IndexedNode
    let root: URL
    let manage: NoteManagement

    var body: some View {
        if node.kind == .note {
            let note = manage.choose(node.path)
            Button("Rename…") { manage.rename(note) }
                .accessibilityIdentifier("rename-\(node.path.value)")
            Divider()
            LocationItems(path: node.path, root: root)
            Divider()
            Button("Move to Trash…") { manage.trash(note) }
                .accessibilityIdentifier("trash-\(node.path.value)")
        } else {
            LocationItems(path: node.path, root: root)
        }
    }
}

/// For the empty area below the rows, and a vault without any.
struct VaultMenu: View {
    let root: URL
    let newNote: () -> Void
    let newFolder: () -> Void

    var body: some View {
        Button("New Note…", action: newNote)
        Button("New Folder…", action: newFolder)
        Divider()
        RevealVaultButton(root: root)
    }
}

struct RevealVaultButton: View {
    let root: URL

    var body: some View {
        Button("Reveal Vault in Finder") { FileLocation.reveal(root) }
            .accessibilityIdentifier("reveal-vault")
    }
}

private struct LocationItems: View {
    let path: VaultPath
    let root: URL

    var body: some View {
        Button("Reveal in Finder") { FileLocation.reveal(root.appending(path: path.value)) }
            .accessibilityIdentifier("reveal-\(path.value)")
        Button("Copy Path") { FileLocation.copy(path) }
            .accessibilityIdentifier("copy-path-\(path.value)")
    }
}

@MainActor
private enum FileLocation {
    static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func copy(_ path: VaultPath) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path.value, forType: .string)
    }
}
