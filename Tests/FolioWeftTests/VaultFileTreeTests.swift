@testable import FolioWeft
@testable import FolioWeftCore
import Testing

struct VaultFileTreeTests {
    private let folders = ["Archive", "Projects", "Projects/Talk", "Projects/Talk/Drafts", "Projects/Unused",
                           "Sources"].map { VaultPath($0)! }
    private let files = ["Ideas.md", "Projects/Plan.md", "Projects/Talk/Slides.md", "Projects/Talk/Drafts/One.md",
                         "Projects/Talk/Drafts/Two.md", "Sources/Paper.pdf"]

    private func node(_ name: String) -> IndexedNode {
        IndexedNode(path: VaultPath(name)!, kind: name.hasSuffix(".pdf") ? .source : .note, title: name,
                    body: "", documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                    isTextCapture: false, capturedWith: nil, source: nil, page: nil)
    }

    private func counts(_ tree: VaultFileTree) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: folders.map { ($0.value, tree.fileCount(in: $0)) })
    }

    @Test func aFolderCountsNotesAndPDFsAtAnyDepth() {
        let tree = VaultFileTree(folders: folders, nodes: files.map(node))
        #expect(counts(tree) == ["Archive": 0, "Projects": 4, "Projects/Talk": 3, "Projects/Talk/Drafts": 2,
                                 "Projects/Unused": 0, "Sources": 1])
        #expect(tree.isEmpty(VaultPath("Archive")!) && !tree.isEmpty(VaultPath("Projects")!))
    }

    @Test(arguments: ["Projects/Talk/Drafts/Three.md", "Projects/Unused/First.md", "Sources/Atlas.pdf", "Root.md"])
    func insertingAFileMatchesAFullRebuild(_ added: String) {
        var tree = VaultFileTree(folders: folders, nodes: files.map(node))
        tree.insertFile(VaultPath(added)!)
        let full = VaultFileTree(folders: folders, nodes: (files + [added]).map(node))
        #expect(counts(tree) == counts(full))
        #expect(tree.visibleRows(expanded: Set(folders)).map(\.id) == full.visibleRows(expanded: Set(folders)).map(\.id))
    }

    @Test func aFolderWithoutEntriesCountsNothingWhileItsSubfolderIsNotListed() {
        let projects = VaultPath("Projects")!, outline = "Projects/Talk/Outline.md"
        let full = VaultFileTree(folders: [projects], nodes: [node(outline)])
        var grown = VaultFileTree(folders: [projects])
        grown.insertFile(VaultPath(outline)!)
        for tree in [full, grown] {
            #expect(tree.isEmpty(projects) && tree.fileCount(in: projects) == 0)
        }
    }

    @Test func foldersInsideReachEveryLevelAndLeaveOutTheFolderItself() {
        let tree = VaultFileTree(folders: folders, nodes: files.map(node))
        let projects = VaultPath("Projects")!, sources = VaultPath("Sources")!
        #expect(tree.folders(inside: projects).map(\.value)
                == ["Projects/Talk", "Projects/Talk/Drafts", "Projects/Unused"])
        #expect(tree.folders(inside: sources).isEmpty && tree.folders(inside: VaultPath("Archive")!).isEmpty)
    }

    @Test(arguments: [
        ("Projects", [], true, false),
        ("Projects", ["Projects"], true, false),
        ("Projects", ["Projects", "Projects/Talk"], true, true),
        ("Projects", ["Projects/Talk", "Projects/Talk/Drafts", "Projects/Unused"], true, false),
        ("Projects", ["Projects", "Projects/Talk", "Projects/Talk/Drafts", "Projects/Unused"], false, true),
        ("Sources", ["Projects/Talk"], false, false),
    ] as [(String, [String], Bool, Bool)])
    func expandAndCollapseInsideAreOfferedOnlyWhenTheyChangeSomething(
        folder: String, open: [String], expand: Bool, collapse: Bool
    ) {
        let tree = VaultFileTree(folders: folders, nodes: files.map(node))
        let changes = tree.changes(inside: VaultPath(folder)!, expanded: Set(open.map { VaultPath($0)! }))
        #expect(changes == (expand, collapse))
    }

    @Test func theGuideOfAFolderRunsThroughItsRowsOnly() throws {
        let tree = VaultFileTree(folders: folders, nodes: files.map(node))
        let talk = VaultPath("Projects/Talk")!
        let guides = tree.visibleRows(expanded: Set(folders)).reduce(into: [String: Int]()) {
            $0[$1.id.value] = $1.guide(from: talk)
        }
        #expect(guides == ["Projects/Talk/Drafts": 1, "Projects/Talk/Drafts/One.md": 1,
                           "Projects/Talk/Drafts/Two.md": 1, "Projects/Talk/Slides.md": 1])
        let slides = try #require(tree.visibleRows(expanded: Set(folders)).first { $0.id.name == "Slides.md" })
        #expect(slides.guide(from: VaultPath("Projects")) == 0 && slides.guide(from: nil) == nil)
    }
}
