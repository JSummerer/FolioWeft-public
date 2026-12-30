import AppKit
import FolioWeftCore
import SwiftUI
import Testing
@testable import FolioWeft

/// Pictures of the Files pane for a design review, drawn inside the test process.
/// Set FOLIOWEFT_FILES_IMAGES to an existing folder. The window stays invisible
/// and takes no input. Open menus can't be drawn this way, and the hovered rows
/// come from `hoverPreview`, not from a pointer.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_FILES_IMAGES"] != nil))
struct FilesPaneImages {
    private struct Pane: View {
        let session: VaultSession
        let vaults: VaultActions
        @State var expanded: Set<VaultPath>
        var hovered: VaultPath?

        var body: some View {
            VaultLibrary(session: session, expandedFolders: $expanded,
                         visibleSource: session.reader.source, newNote: { _ in },
                         manage: NoteManagement(choose: { ChosenNote(path: $0, revision: nil) },
                                                rename: { _ in }, trash: { _ in }),
                         newFolder: { _ in }, vaults: vaults, didOpenItem: { _ in }, hoverPreview: hovered)
        }
    }

    private static let deepest = "Thesis/Methods/Sampling/Tides/Spring/Neap/Station A/Morning/Deepest note.md"
    private static let notes = [
        "Inbox/Salt marsh at low tide.md", "Inbox/Why the gauge drifted.md",
        "Projects/Talk/Slides.md", "Projects/Talk/Questions I expect from the audience after the second part.md",
        "Projects/Field season/Day 1.md", "Projects/Field season/Day 2.md", "Projects/Field season/Day 10.md",
        "Projects/Field season/Packing list.md", deepest,
        "Thesis/Results.md", "Thesis/Outline.md", "Ideas.md",
    ]

    private func picture(_ name: String, width: CGFloat, height: CGFloat, dark: Bool, _ view: some View) async throws {
        let folder = URL(filePath: try #require(ProcessInfo.processInfo.environment["FOLIOWEFT_FILES_IMAGES"]))
        NSApplication.shared.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Invisible on screen, so a desktop check running beside this one keeps its own picture.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: view.frame(width: width, height: height))
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(900))
        let content = try #require(window.contentView)
        let image = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:]))
            .write(to: folder.appending(path: "\(name).png"))
    }

    @Test func drawTheFilesPane() async throws {
        try await withWorkspaceCopy { fixture in
            let fm = FileManager.default
            for note in Self.notes {
                let file = fixture.root.appending(path: note)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                let title = (file.lastPathComponent as NSString).deletingPathExtension
                try Data("# \(title)\n\nA line of text.\n".utf8).write(to: file)
            }
            try fm.createDirectory(at: fixture.root.appending(path: "Archive"), withIntermediateDirectories: false)
            try fm.copyItem(at: fixture.root.appending(path: "Sources/Field Reading Notes.pdf"),
                            to: fixture.root.appending(path: "Sources/Tide tables 1998.pdf"))
            let writing = WritingWindows(), session = try await fixture.open(writing: writing)
            defer { session.stopRefreshing() }
            let vaults = VaultActions(recent: RecentVaults(directory: fixture.local.appending(path: "Recent")),
                                      choose: {}, open: { _, _ in }, close: {})
            @MainActor func open(_ path: String) throws {
                let node = try #require(session.graph.nodes.first { $0.path.value == path })
                #expect(session.open(node))
            }
            let folders = ["Projects", "Projects/Talk", "Projects/Field season", "Inbox", "Sources", "Archive", "Thesis"]
            let deep = ["Thesis", "Thesis/Methods", "Thesis/Methods/Sampling", "Thesis/Methods/Sampling/Tides",
                        "Thesis/Methods/Sampling/Tides/Spring", "Thesis/Methods/Sampling/Tides/Spring/Neap",
                        "Thesis/Methods/Sampling/Tides/Spring/Neap/Station A",
                        "Thesis/Methods/Sampling/Tides/Spring/Neap/Station A/Morning"]
            @MainActor func pane(_ folders: [String], hovered: String? = nil) -> Pane {
                Pane(session: session, vaults: vaults, expanded: Set(folders.compactMap { VaultPath($0) }),
                     hovered: hovered.flatMap { VaultPath($0) })
            }
            @MainActor func hovering(_ path: String) -> some View { pane(folders, hovered: path).frame(width: 214) }
            let question = "Projects/Talk/Questions I expect from the audience after the second part.md"
            let hovers = HStack(spacing: 8) {
                hovering("Projects/Field season")
                hovering(question)
                hovering("Projects/Talk/Opening outline.md")
            }
            // The pane reveals the selected note, so only a note at the top leaves every folder closed.
            try open("Ideas.md")
            try await picture("files-collapsed", width: 248, height: 360, dark: true, pane([]))
            try open("Projects/Talk/Opening outline.md")
            try await picture("files-dark", width: 248, height: 700, dark: true, pane(folders))
            try await picture("files-light", width: 248, height: 700, dark: false, pane(folders))
            try await picture("files-narrow", width: 182, height: 700, dark: true, pane(folders))
            try await picture("files-deep", width: 248, height: 520, dark: true, pane(deep))
            try await picture("files-hover-dark", width: 658, height: 600, dark: true, hovers)
            try await picture("files-hover-light", width: 658, height: 600, dark: false, hovers)
            try await picture("workspace-dark", width: 1180, height: 760, dark: true,
                              ReaderWorkspace(session: session, vaults: vaults, addPDF: { false }, writing: writing))
            try open("Sources/Tide tables 1998.pdf")
            try await picture("files-reader", width: 182, height: 700, dark: false,
                              pane(folders, hovered: "Sources"))
            try open(Self.deepest)
            try await picture("files-deepest", width: 182, height: 520, dark: true, pane(deep, hovered: deep.last))

            let empty = WorkspaceFixture(root: fixture.local.deletingLastPathComponent().appending(path: "New vault"),
                                         local: fixture.local.appending(path: "Empty"))
            try fm.createDirectory(at: empty.root.appending(path: ".folioweft"), withIntermediateDirectories: true)
            try Data().write(to: empty.root.appending(path: ".folioweft/disposable"))
            let unused = try await empty.open()
            defer { unused.stopRefreshing() }
            try await picture("files-empty", width: 182, height: 300, dark: true,
                              Pane(session: unused, vaults: vaults, expanded: []))
        }
    }
}
