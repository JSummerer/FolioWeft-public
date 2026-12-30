@testable import FolioWeft
@testable import FolioWeftCore
import Foundation
import Testing

struct GraphSceneTests {
    @Test func zoomKeepsThePointerOverTheSameScenePositionAfterPanning() {
        var camera = GraphCamera(offset: CGSize(width: 65, height: -42), zoom: 1.5)
        let pivot = CGSize(width: -87, height: 24)
        let x = (pivot.width - camera.offset.width) / camera.zoom
        let y = (pivot.height - camera.offset.height) / camera.zoom
        camera.zoom(by: 12, maximum: 3, about: pivot)
        #expect(camera.zoom == 3)
        #expect(abs(x * camera.zoom + camera.offset.width - pivot.width) < 0.00001)
        #expect(abs(y * camera.zoom + camera.offset.height - pivot.height) < 0.00001)
    }

    @Test
    func layoutMatchesOnlyItsCurrentGraphScopeNoteAndDepth() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("FolioWeftGraph-\(UUID())", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let metadata = root.appendingPathComponent(".folioweft", isDirectory: true)
        try files.createDirectory(at: metadata, withIntermediateDirectories: false)
        try Data().write(to: metadata.appendingPathComponent("disposable"))
        let first = try #require(VaultPath("First.md"))
        let second = try #require(VaultPath("Second.md"))
        try Data("First note".utf8).write(to: root.appendingPathComponent(first.value))
        try Data("Second note".utf8).write(to: root.appendingPathComponent(second.value))

        let index = try VaultIndex(root: root)
        try index.rebuild()
        let graph = try index.graph()
        let firstLocal = try #require(GraphLayout.Request(graph: graph, scope: .local, activeNotePath: first, depth: 2))
        let secondLocal = try #require(GraphLayout.Request(graph: graph, scope: .local, activeNotePath: second, depth: 2))
        let firstLayout = GraphLayout(firstLocal)
        let secondLayout = GraphLayout(secondLocal)

        #expect(firstLayout.matches(firstLocal))
        #expect(!firstLayout.matches(secondLocal))
        #expect(firstLayout.scene.nodes.map(\.id) == [first])
        #expect(secondLayout.scene.nodes.map(\.id) == [second])
        #expect(!firstLayout.matches(GraphLayout.Request(graph: graph, scope: .local, activeNotePath: first, depth: 1)))
        #expect(!firstLayout.matches(GraphLayout.Request(graph: graph, scope: .global, activeNotePath: first, depth: 2)))
        let noActiveNote = GraphLayout.Request(graph: graph, scope: .local, activeNotePath: nil, depth: 2)
        #expect(noActiveNote == nil)
        #expect(!firstLayout.matches(noActiveNote))

        try Data("A revised first note".utf8).write(to: root.appendingPathComponent(first.value))
        try index.rebuild()
        let updatedGraph = try index.graph()
        #expect(!firstLayout.matches(GraphLayout.Request(graph: updatedGraph, scope: .local, activeNotePath: first, depth: 2)))
    }

    @Test(arguments: [0, 280])
    func keepsIndexedRelationshipsAndCitationPages(isolates: Int) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("FolioWeftGraph-\(UUID())", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let metadata = root.appendingPathComponent(".folioweft", isDirectory: true)
        try files.createDirectory(at: metadata, withIntermediateDirectories: false)
        try Data().write(to: metadata.appendingPathComponent("disposable"))

        let sources = root.appendingPathComponent("Sources", isDirectory: true)
        try files.createDirectory(at: sources, withIntermediateDirectories: false)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Reading Vault/Sources/Field Reading Notes.pdf")
        try files.copyItem(at: fixture, to: sources.appendingPathComponent("Study.pdf"))
        let first = """
        ---
        reasoning:
          - supports: "Second.md"
        ---
        [Second](Second.md)
        [Self](First.md)
        [Page one](Sources/Study.pdf#page=1)
        [Page two](Sources/Study.pdf#page=2)
        """
        let second = """
        ---
        reasoning:
          - contradicts: "First.md"
        ---
        [First](First.md)
        """
        try Data(first.utf8).write(to: root.appendingPathComponent("First.md"))
        try Data(second.utf8).write(to: root.appendingPathComponent("Second.md"))
        for offset in 0..<isolates {
            try Data("An isolated note".utf8).write(to: root.appendingPathComponent("Isolated-\(offset).md"))
        }

        let index = try VaultIndex(root: root)
        try index.rebuild()
        let graph = try index.graph()
        let anchor = try #require(VaultPath("First.md"))
        let other = try #require(VaultPath("Second.md"))
        let scene = GraphScene(graph: graph, anchor: anchor)
        let repeated = GraphScene(graph: graph, anchor: anchor)
        #expect(scene.usesOverviewLayout == (isolates > 0))
        #expect(scene.nodes.map(\.id) == graph.nodes.map(\.path))
        #expect(scene.links.map(\.index) == graph.edges)
        #expect(scene.nodes.count == isolates + 3)
        #expect(scene.nodes.map(\.center) == repeated.nodes.map(\.center))
        #expect(scene.nodes.first { $0.id == anchor }?.center == .zero)
        #expect(scene.nodes.allSatisfy { scene.bounds.contains($0.center) })
        #expect(scene.edgeKinds == [.ordinary, .citation, .supports, .contradicts])
        #expect(scene.links.contains { $0.index.from == anchor && $0.index.to == other && $0.index.kind == .supports })
        #expect(scene.links.contains { $0.index.from == other && $0.index.to == anchor && $0.index.kind == .contradicts })

        let loop = try #require(scene.links.first { $0.index.from == anchor && $0.index.to == anchor })
        #expect(loop.bounds.contains(loop.point(at: 0.5)))
        #expect(loop.start != loop.end)
        let citations = scene.links.filter { $0.index.kind == .citation }
        #expect(citations.compactMap { $0.index.page }.sorted() == [1, 2])
        let firstCitation = try #require(citations.first)
        let secondCitation = try #require(citations.last)
        #expect(firstCitation.point(at: 0.5) != secondCitation.point(at: 0.5))
        let sourcePath = try #require(VaultPath("Sources/Study.pdf"))
        let source = try #require(scene.node(at: sourcePath))
        #expect(source.kind == .source)
    }

    @Test
    func placesLargeLocalHubAmongItsNeighbors() throws {
        let paths = try (0..<320).map { try #require(VaultPath("Note-\($0).md")) }
        let anchor = try #require(paths.first)
        let nodes = paths.map {
            IndexedNode(path: $0, kind: .note, title: $0.value, body: "",
                        documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                        isTextCapture: false, capturedWith: nil, source: nil, page: nil)
        }
        let edges = paths.dropFirst().map {
            IndexedEdge(from: anchor, to: $0, kind: .ordinary, origin: .markdown, page: nil, fragment: nil)
        }
        let graph = IndexedGraph(nodes: nodes, edges: edges)
        let scene = GraphScene(graph: graph, anchor: anchor)
        let hub = try #require(scene.nodes.first)
        let neighbors = scene.nodes.dropFirst()

        #expect(scene.usesOverviewLayout)
        #expect(hub.center == .zero)
        #expect(neighbors.allSatisfy { hub.diameter > $0.diameter })
        #expect(scene.links.map(\.index) == edges)
        for xSign: CGFloat in [-1, 1] {
            for ySign: CGFloat in [-1, 1] {
                #expect(neighbors.contains { $0.center.x * xSign > 0 && $0.center.y * ySign > 0 })
            }
        }
        for (index, node) in scene.nodes.enumerated() {
            #expect(scene.nodes.dropFirst(index + 1).allSatisfy { next in
                hypot(node.center.x - next.center.x, node.center.y - next.center.y)
                    >= (node.diameter + next.diameter) / 2
            })
        }
    }
}
