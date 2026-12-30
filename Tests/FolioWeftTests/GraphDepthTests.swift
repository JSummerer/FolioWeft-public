import Foundation
import Testing
@testable import FolioWeft
@testable import FolioWeftCore

struct GraphDepthTests {
    private let methods = VaultPath("Thesis/Methods/Observation protocol.md")!
    private let passage = VaultPath("Inbox/The sampling window.md")!
    private let pdf = VaultPath("Sources/Field Reading Notes.pdf")!
    private let isolated = VaultPath("Reading checklist.md")!

    private func map(_ graph: IndexedGraph, anchor: VaultPath? = nil, filter: GraphFilter = .init()) -> GraphDepthMap {
        let request = GraphLayout.Request(graph: graph, scope: anchor == nil ? .global : .local,
                                          activeNotePath: anchor, depth: 2, filter: filter)!
        let layout = GraphLayout(request)
        return GraphDepthMap(layout: layout, centers: layout.scene.centers)
    }

    @Test @MainActor func treeAndLinkDistancesReproduceTheStudyOnAnIndexedCopy() async throws {
        try await withWorkspaceCopy { vault in
            let session = try await vault.open()
            let graph = session.graph
            let map = map(graph)
            let start = try #require(map.scene.index(of: methods))
            let end = try #require(map.scene.index(of: passage))
            let source = try #require(map.scene.index(of: pdf))
            let unlinked = try #require(map.scene.index(of: isolated))
            #expect(map.items[map.root].files == 6)
            #expect(map.items[map.root].level == 0)
            #expect(map.items[start].level == 3)
            #expect(map.items[end].level == 2)
            #expect(map.treePath(from: start, to: end).map { map.items[$0].name } ==
                    ["Observation protocol", "Methods", "Thesis", "Vault", "Inbox", "The sampling window"])
            #expect(map.treePath(from: start, to: start) == [start])
            let links = GraphDepthLinks(map: map, anchor: start)
            #expect(links.steps[end] == 1)
            #expect(links.path(to: end, in: map) == [start, end])
            #expect(links.path(to: source, in: map) == [start, end, source])
            #expect(links.steps[unlinked] == nil)
            #expect(links.path(to: unlinked, in: map).isEmpty)
            let slice = GraphDepthSlice(map: map, links: links, query: .init(axis: .links, through: 1), capacity: 12)
            #expect(slice.visible.count == 6)
            #expect(slice.levels[unlinked] == slice.unreachable)
            #expect(slice.levels[start] == 0)
            #expect(slice.levels[source] == 2)
            #expect(graph.identity == session.graph.identity)
            #expect(graph.edges.filter { $0.to == pdf }.compactMap(\.page).sorted() == [1, 2])
            let reverse = GraphDepthLinks(map: map, anchor: source)
            #expect(reverse.path(to: start, in: map) == [source, end, start])
            let routes = map.routes(along: reverse.path(to: start, in: map))
            #expect(routes.map(\.from) == [end, start])
            #expect(routes.map(\.to) == [source, end])
            #expect(routes.map { map.scene.edges[$0.id].page } == [2, nil])
        }
    }

    @Test @MainActor func localAndFilteredGraphsCannotTraverseHiddenFiles() async throws {
        try await withWorkspaceCopy { vault in
            let session = try await vault.open()
            let graph = session.graph
            let local = map(graph, anchor: methods)
            #expect(local.scene.index(of: pdf) != nil)
            #expect(local.scene.index(of: isolated) == nil)
            let filtered = map(graph, filter: GraphFilter(showPDFs: false))
            #expect(filtered.scene.index(of: pdf) == nil)
            #expect(!filtered.items.contains { $0.path == "Sources" })
            let start = try #require(filtered.scene.index(of: methods))
            let other = try #require(filtered.scene.index(of: VaultPath("Inbox/A recognizable observation.md")!))
            let links = GraphDepthLinks(map: filtered, anchor: start)
            #expect(links.steps[other] == nil)
            let tree = GraphDepthSlice(map: filtered, links: links, query: .init(through: 1), capacity: 12)
            #expect(tree.visible.count == 5)
            #expect(tree.grouped && tree.arrows.count == 2)
            #expect(links.steps[other] == nil, "The common folder must not create a link.")
        }
    }

    @Test func foldingNeverJoinsDifferentMiddleFilesOrChangesDirectionsKindsAndPages() throws {
        let files = ["A/first.md", "B/in.md", "B/out.md", "C/pdf.pdf"].map { name in
            IndexedNode(path: VaultPath(name)!, kind: name.hasSuffix(".pdf") ? .source : .note, title: name,
                        body: "", documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                        isTextCapture: false, capturedWith: nil, source: nil, page: nil)
        }
        func edge(_ from: Int, _ to: Int, _ kind: IndexedEdge.Kind, _ page: Int? = nil) -> IndexedEdge {
            IndexedEdge(from: files[from].path, to: files[to].path, kind: kind,
                        origin: kind == .supports ? .frontMatter : .markdown, page: page, fragment: nil)
        }
        let edges = [edge(0, 1, .ordinary), edge(1, 0, .supports), edge(1, 0, .ordinary),
                     edge(2, 3, .citation, 1), edge(2, 3, .citation, 4), edge(2, 2, .ordinary)]
        let map = map(IndexedGraph(nodes: files, edges: edges))
        let links = GraphDepthLinks(map: map, anchor: 0)
        let slice = GraphDepthSlice(map: map, links: links, query: .init(axis: .tree, through: 1), capacity: 12)
        let a = map.ancestor(0, through: 1), b = map.ancestor(1, through: 1), c = map.ancestor(3, through: 1)
        #expect(map.ancestor(2, through: 1) == b)
        #expect(map.items[b].files == 2)
        #expect(slice.grouped)
        #expect(slice.arrows == [.init(from: a, to: b, kind: .ordinary), .init(from: b, to: a, kind: .supports),
                                 .init(from: b, to: a, kind: .ordinary), .init(from: b, to: c, kind: .citation)])
        #expect(slice.internalLinks == 1)
        let arrows = slice.arrows
        #expect(Set(arrows.filter { $0.from == b && $0.to == a }.map(\.bend)).count == 2)
        #expect(map.crossings(of: b).map(\.inside) == [1, 1, 1, 2, 2])
        #expect(map.crossings(of: b).map(\.outside) == [0, 0, 0, 3, 3])
        #expect(map.crossings(of: c).map { map.scene.edges[$0.edge].page } == [1, 4])
        #expect(map.routes(along: [1, 0]).map(\.id) == [0, 1, 2])
        #expect(map.routes(along: [3, 2]).map(\.id) == [3, 4])
        #expect(map.routes(along: [0, 2]).isEmpty)
        #expect(links.steps[3] == nil)
        #expect(map.scene.edges == edges)
        let unfolded = GraphDepthSlice(map: map, links: links, query: .init(axis: .tree, through: 2), capacity: 12)
        #expect(!unfolded.grouped)
        #expect(unfolded.visible.count == 8)
    }

    @Test @MainActor func labelsStayUnderThePointerAndAvoidOtherTargetsInTheReadingVault() async throws {
        try await withWorkspaceCopy { vault in
            let session = try await vault.open()
            let map = map(session.graph)
            let anchor = try #require(map.scene.index(of: isolated))
            let links = GraphDepthLinks(map: map, anchor: anchor)
            let slice = GraphDepthSlice(map: map, links: links, query: .init(axis: .tree, through: .max), capacity: 12)
            let inbox = try #require(map.items.firstIndex { $0.path == "Inbox" })
            for size in [CGSize(width: 1070, height: 644), CGSize(width: 692.5, height: 444)] {
                let frame = GraphDepthFrame(map: map, slice: slice, camera: GraphDepthCamera(), size: size,
                                            appearance: GraphAppearance())
                let base = frame.labels(selected: anchor, hovered: nil, anchor: anchor)
                let boxes = Dictionary(uniqueKeysWithValues: base.map { ($0.id, $0.rect) })
                let routing = GraphDepthRouting(boxes: boxes, levels: slice.levels)
                for edge in slice.arrows {
                    let arc = routing.arc(from: edge.from, to: edge.to, a: frame.points[edge.from], b: frame.points[edge.to],
                                          bend: edge.bend, sameShelf: slice.levels[edge.from] == slice.levels[edge.to])
                    for other in base where other.id != edge.from && other.id != edge.to {
                        let hit = (1..<128).contains { other.rect.contains(arc.point(CGFloat($0) / 128)) }
                        #expect(!hit, "\(map.items[edge.from].title) to \(map.items[edge.to].title) crosses \(other.text) at \(size)")
                    }
                }
                let folderBox = try #require(base.first { $0.id == inbox }?.rect)
                let chevron = CGPoint(x: folderBox.maxX - 10, y: folderBox.midY)
                let center = CGPoint(x: folderBox.midX, y: folderBox.midY)
                #expect(frame.hit(chevron, labels: base) == .init(id: inbox, disclosure: true))
                #expect(frame.hit(center, labels: base) == .init(id: inbox))
                for id in map.scene.nodes.indices {
                    let label = try #require(base.first { $0.id == id })
                    let hover = frame.labels(selected: anchor, hovered: id, anchor: anchor)
                    #expect(hover.first { $0.id == id }?.rect == label.rect)
                    let point = CGPoint(x: label.rect.midX, y: label.rect.midY)
                    #expect(frame.hit(point, labels: hover) == .init(id: id))
                    #expect(frame.hit(frame.points[id], labels: hover) == .init(id: id))
                    #expect(!base.contains { other in other.id != id && other.rect.intersects(label.rect) })
                }
                let overview = GraphDepthSlice(map: map, links: links, query: .init(content: .overview), capacity: 12)
                let top = GraphDepthFrame(map: map, slice: overview, camera: GraphDepthCamera(.map), size: size,
                                          appearance: GraphAppearance(), selected: inbox)
                #expect(top.indices.contains(inbox))
                #expect(!top.indices.contains(map.root))
                #expect(top.points[inbox] == top.projection.point(map.items[inbox].plane, level: 1))
                #expect(top.points[inbox] != .zero)
            }
        }
    }

    @Test func cameraUsesAllThreeCoordinatesAndZoomKeepsThePointerFixed() {
        let size = CGSize(width: 940, height: 760)
        func plot(_ camera: GraphDepthCamera) -> GraphDepthProjection {
            GraphDepthProjection(camera: camera, size: size, maximum: 3)
        }
        let point = CGPoint(x: -0.5, y: 0.6)
        let side = plot(GraphDepthCamera(.side))
        #expect(side.point(point, level: 2).y == side.point(.zero, level: 2).y)
        #expect(side.point(point, level: 1).y < side.point(point, level: 2).y)
        let flat = plot(GraphDepthCamera(.map))
        #expect(flat.point(point, level: 0) == flat.point(point, level: 3))
        var camera = GraphDepthCamera()
        let before = plot(camera).point(point, level: 2)
        camera.drag(dx: 65, dy: -45, shift: false)
        let rotated = plot(camera).point(point, level: 2)
        #expect(before.x != rotated.x && before.y != rotated.y)
        camera.drag(dx: 28, dy: 17, shift: true)
        let moved = plot(camera).point(point, level: 2)
        #expect(abs(moved.x - rotated.x - 28) < 0.001 && abs(moved.y - rotated.y - 17) < 0.001)
        camera.zoom(by: 1.8, around: CGSize(width: moved.x - size.width / 2, height: moved.y - size.height / 2))
        let zoomed = plot(camera).point(point, level: 2)
        #expect(hypot(zoomed.x - moved.x, zoomed.y - moved.y) < 0.001)
        camera = GraphDepthCamera(.map)
        camera.focus(on: 1, files: 400)
        let centered = GraphDepthProjection(camera: camera, size: size, maximum: 3, origin: point).point(point, level: 2)
        #expect(camera.pan.zoom == 3)
        #expect(hypot(centered.x - size.width / 2, centered.y - size.height / 2) < 0.001)
    }

    @Test @MainActor func projectionFollowsTabRestorationAndLeavesOlderLayoutsReadable() async throws {
        try await withWorkspaceCopy { vault in
            do {
                let session = try await vault.open()
                #expect(session.graphDimension == .flat)
                session.showGraph(.local, dimension: .spatial)
                session.showGraph(.global)
                let layout = WorkspaceLayout(session: session, editors: [:], reader: nil)
                let data = try JSONEncoder().encode(layout)
                var previous = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(previous.removeValue(forKey: "dimension") as? String == "3D")
                let old = try JSONDecoder().decode(WorkspaceLayout.self,
                                                   from: JSONSerialization.data(withJSONObject: previous))
                #expect(old.dimension == nil && old.graph.isSelected && old.scope == .global)
                session.finishWorkspace()
            }
            do {
                let next = try await vault.open()
                #expect(next.graphTab.isSelected && next.graphScope == .global && next.graphDimension == .spatial)
                next.closeGraph()
                #expect(next.graphDimension == .flat)
                next.finishWorkspace()
            }
            do {
                let closed = try await vault.open()
                #expect(closed.graphTab == .closed && closed.graphDimension == .flat)
                closed.showGraph(.global, dimension: .spatial)
                closed.configureWorkspace(rememberTabs: false, keepDrafts: false)
                closed.finishWorkspace()
            }
            let fresh = try await vault.open()
            #expect(fresh.graphDimension == .flat && fresh.graphTab == .closed)
        }
    }
}
