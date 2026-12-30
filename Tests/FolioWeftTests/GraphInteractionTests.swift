@testable import FolioWeft
@testable import FolioWeftCore
import SwiftUI
import Testing

struct GraphInteractionTests {
    private func graph(_ count: Int) -> IndexedGraph {
        let nodes = (0..<count).map { i in
            IndexedNode(path: VaultPath(i == 1 ? "Reading.pdf" : "Station \(i).md")!,
                        kind: i == 1 ? .source : .note, title: "Station \(i)", body: "",
                        documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                        isTextCapture: false, capturedWith: nil, source: nil, page: nil)
        }
        let edges = [3, 5].map { page in
            IndexedEdge(from: nodes[0].path, to: nodes[1].path, kind: .citation,
                        origin: .markdown, page: page, fragment: nil)
        } + [IndexedEdge(from: nodes[0].path, to: nodes[2].path, kind: .ordinary, origin: .markdown,
                         page: nil, fragment: nil)]
        return IndexedGraph(nodes: nodes, edges: edges)
    }

    @Test
    func findKeepsSceneOrderAndRestoresMatchesWhenThePhraseChanges() async {
        let nodes = graph(15).nodes
        let worker = GraphLayoutWorker()
        var matches = GraphMatches.empty
        for query in [" STATion 1 ", "Station 12", "Station 123", "Station 1", "Reading.pdf", "Station 0", ""] {
            let term = GraphNodeText.normalizedQuery(query)
            matches = await worker.matches(term, in: nodes, refining: matches)
            let expected = nodes.indices.filter { !term.isEmpty && GraphNodeText(nodes[$0]).contains(term) }
            #expect(matches.term == term)
            #expect(matches.indices == expected)
        }
    }

    /// A large graph takes a moment to search. Fast keys belong to the phrase they were typed for.
    @Test
    func findCountsKeysThatArriveBeforeTheMatches() {
        let found = GraphMatches(term: "tide", indices: [4, 7, 9])
        var cursor = GraphFindCursor()
        cursor.begin("tide")
        cursor.move(1, in: "tide")
        #expect(cursor.submit("tide") == nil)
        #expect(cursor.finish(found) == 7 && cursor.selected == 1)
        cursor.move(1, in: "tide")
        cursor.move(1, in: "tide")
        #expect(cursor.submit("tide") == 4)

        // Up has nowhere to go from the first row of a list that isn't there yet.
        cursor.move(-1, in: "tides")
        #expect(cursor.finish(GraphMatches(term: "tides", indices: [4, 7, 9])) == nil && cursor.selected == 0)
        cursor.move(1, in: "tidal")
        #expect(cursor.submit("tidal") == nil)
        cursor.begin("tid")
        #expect(cursor.finish(GraphMatches(term: "tid", indices: [2, 4])) == nil && cursor.selected == 0)
        cursor.move(-1, in: "x")
        _ = cursor.submit("x")
        #expect(cursor.finish(GraphMatches(term: "x", indices: [])) == nil && cursor.selected == 0)
    }

    /// Only the words of a label belong to its note. A link beside them stays reachable.
    @Test
    @MainActor func aShortNameLeavesTheCitationBesideItClickable() throws {
        let graph = graph(3)
        let scene = GraphScene(graph: graph, anchor: nil)
        let view = GraphViewport(size: CGSize(width: 940, height: 720),
                                 bounds: CGRect(x: -400, y: -320, width: 800, height: 640), zoom: 1, offset: .zero)
        let centers = [CGPoint(x: -100, y: -100), CGPoint(x: 60, y: 60), CGPoint(x: 250, y: -250)]
        let frame = GraphFrame(scene: scene, centers: centers, viewport: view, appearance: .init(), active: nil)
        let controls = GraphAnnotations(frame: frame, active: nil, found: nil, hovered: nil)
        var beside = 0
        for note in controls.nodes where note.showsLabel {
            #expect(note.labelFrame.contains(note.textFrame))
            #expect(controls.hit(at: CGPoint(x: note.textFrame.midX, y: note.textFrame.midY), in: frame)
                == .node(try #require(scene.index(of: note.id))))
            for link in frame.citations {
                for step in 1..<100 {
                    let point = link.point(at: CGFloat(step) / 100)
                    guard note.labelFrame.contains(point), !note.textFrame.contains(point),
                          frame.nearestNode(to: point) == nil,
                          !controls.badges.values.contains(where: { $0.contains(point) }) else { continue }
                    beside += 1
                    #expect(controls.hit(at: point, in: frame, includingCurves: true) != .node(try #require(scene.index(of: note.id))))
                }
            }
        }
        #expect(beside > 0)
    }

    @Test @MainActor
    func overviewDrawsAContradictionInTheColorOfTheLegend() throws {
        let nodes = Array(graph(3).nodes.prefix(2))
        for kind in [IndexedEdge.Kind.contradicts, .supports] {
            let edge = IndexedEdge(from: nodes[0].path, to: nodes[1].path, kind: kind, origin: .markdown, page: nil, fragment: nil)
            let scene = GraphScene(graph: IndexedGraph(nodes: nodes, edges: [edge]), anchor: nil)
            let view = GraphViewport(size: CGSize(width: 900, height: 600), bounds: scene.fittedBounds(scene.centers), zoom: 1, offset: .zero)
            let frame = GraphFrame(scene: scene, centers: scene.centers, viewport: view, appearance: .init(), active: nil)
            for theme in [ColorScheme.dark, .light] {
                var environment = EnvironmentValues()
                environment.colorScheme = theme
                let legend = kind.graphColor.resolve(in: environment)
                #expect(frame.ink(hovered: nil, colors: .empty, environment: environment).contains {
                    abs($0.rgba.x - legend.red) < 0.001 && abs($0.rgba.y - legend.green) < 0.001 && abs($0.rgba.z - legend.blue) < 0.001
                        && $0.style.x == 0
                }, "\(kind) in \(theme)")
            }
        }
    }

    @Test
    func pressKeepsGrabOffsetAtZoomAndCannotRevertToClick() {
        var press = GraphPress(hit: .node(42), start: CGPoint(x: 140, y: 210),
                               scale: 0.25, origin: CGPoint(x: 37, y: -64))
        #expect(press.update(CGPoint(x: 142, y: 212)) == nil)
        #expect(!press.moved)
        #expect(press.update(CGPoint(x: 150, y: 235)) == CGPoint(x: 77, y: 36))
        #expect(press.update(press.start) == press.origin)
        #expect(press.moved)
        #expect(press.hit == .node(42))
    }

    @Test
    func aClickOnlyOpensThePagesThatWereThereWhenItBegan() {
        let before = UUID(), after = UUID()
        var press = GraphPress(hit: .node(1), start: .zero, scale: 1, origin: .zero, reading: before)
        #expect(press.opens(from: before))
        #expect(!press.opens(from: after))
        _ = press.update(CGPoint(x: 20, y: 0))
        #expect(!press.opens(from: before))
    }

    @Test @MainActor
    func overviewBundlesPagesWithoutMergingDestinationsOrSprings() {
        let graph = graph(350)
        let scene = GraphScene(graph: graph, anchor: nil)
        let active = graph.nodes[0].path
        let view = GraphViewport(size: CGSize(width: 940, height: 720), bounds: scene.bounds, zoom: 1, offset: .zero)
        let frame = GraphFrame(scene: scene, centers: scene.centers, viewport: view,
                               appearance: GraphAppearance(), active: active)
        #expect(!frame.detail)
        #expect(scene.springs.count == 2)
        #expect(frame.citations.compactMap(\.index.page) == [3, 5])
        #expect(scene.routes.filter(\.isRepresentative).count == 2)
        let ink = frame.ink(hovered: 0, colors: .empty, environment: EnvironmentValues())
        #expect(ink.filter { $0.style.x == 0 }.count == 2)
        #expect(ink.filter { $0.style.x == 2 }.count == 1)
        #expect(ink.count == graph.nodes.count + 2)
        #expect(frame.nearestNode(to: frame.points[2]) == 2)
        #expect(frame.nearestNode(to: CGPoint(x: -200, y: -200)) == nil)

        // Zoom through the switch to individual paths and controls. A marker
        // must not shrink when magnified or change size just because of a pan.
        func atZoom(_ zoom: CGFloat) -> GraphFrame {
            let pane = GraphViewport(size: CGSize(width: 352, height: 300),
                                     bounds: CGRect(x: -580, y: -400, width: 1160, height: 800),
                                     zoom: zoom, offset: .zero)
            return GraphFrame(scene: scene, centers: scene.centers, viewport: pane,
                              appearance: GraphAppearance(), active: active)
        }
        let before = atZoom(0.999), after = atZoom(1.001)
        #expect(!before.detail && after.detail)
        #expect(before.radius(0) <= after.radius(0))
        #expect(after.detailAmount < 0.01)
        #expect(atZoom(1.3).detailAmount > after.detailAmount)
        #expect(atZoom(2.0).detailAmount == 1)
    }

    @Test
    func diagonalLinksOutsideThePaneCannotForceASparseViewBackIntoOverview() throws {
        let nodes = graph(1302).nodes
        let edges = (0..<650).map { index in
            IndexedEdge(from: nodes[2 * index].path, to: nodes[2 * index + 1].path, kind: .ordinary,
                        origin: .markdown, page: nil, fragment: nil)
        }
        let inside = IndexedEdge(from: nodes[1300].path, to: nodes[1301].path, kind: .ordinary,
                                 origin: .markdown, page: nil, fragment: nil)
        let scene = GraphScene(graph: .init(nodes: nodes, edges: edges + [inside]), anchor: nil)
        let viewport = GraphViewport(size: CGSize(width: 432, height: 332),
                                     bounds: CGRect(x: -200, y: -150, width: 400, height: 300),
                                     zoom: 1, offset: .zero)
        var points = (0..<1300).map { $0.isMultiple(of: 2) ? CGPoint(x: -1600, y: 80) : CGPoint(x: 80, y: -1600) }
        points += [CGPoint(x: -60, y: 0), CGPoint(x: 60, y: 0)]
        let frame = GraphFrame(scene: scene, centers: points, viewport: viewport, appearance: .init(), active: nil)
        #expect(frame.detail)
        #expect(frame.links.map(\.index) == [inside])
        points[1] = CGPoint(x: 1600, y: -80)
        let crossed = GraphFrame(scene: scene, centers: points, viewport: viewport, appearance: .init(), active: nil)
        #expect(crossed.links.map(\.index) == [edges[0], inside])
    }

    @Test
    @MainActor func draggedCitationGeometryBadgesAndPointerUseTheSameFrame() throws {
        let graph = graph(3)
        let scene = GraphScene(graph: graph, anchor: nil)
        let bounds = CGRect(x: -400, y: -320, width: 800, height: 640)
        let view = GraphViewport(size: CGSize(width: 940, height: 720), bounds: bounds, zoom: 1, offset: .zero)
        let moved = [CGPoint(x: -180, y: 50), CGPoint(x: 160, y: 140), CGPoint(x: 100, y: -180)]
        let active = graph.nodes[0].path
        let frame = GraphFrame(scene: scene, centers: moved, viewport: view, appearance: .init(), active: active)
        let controls = GraphAnnotations(frame: frame, active: active, found: nil, hovered: nil)
        #expect(frame.detail)
        #expect(controls.hit(at: view.point(moved[1]), in: frame) == .node(1))
        #expect(controls.pages.count == 2)
        for link in controls.pages {
            let framePoint = view.point(moved[1])
            #expect(hypot(link.end.x - framePoint.x, link.end.y - framePoint.y) < 30)
            let badge = try #require(controls.badges[link.id])
            #expect(controls.hit(at: CGPoint(x: badge.midX, y: badge.midY), in: frame) == .citation(link.id))
            let curve = link.point(at: 0.3)
            #expect(controls.hit(at: curve, in: frame, includingCurves: true) == .citation(link.id))
            #expect(scene.edges[link.id].page == link.index.page)
        }
    }

    @Test(arguments: [120, 360]) @MainActor
    func motionStopsWhenHiddenAndNoLateStepCanReplaceANewScene(count: Int) async throws {
        let large = GraphScene(graph: graph(count), anchor: nil)
        let small = GraphScene(graph: graph(3), anchor: nil)
        let motion = GraphMotion()
        var settings = GraphMotion.Settings(visible: true, animate: true, forces: .init())
        // Replace a scene before the cancelled task gets its first turn.
        motion.configure(scene: small, settings: settings)
        motion.configure(scene: large, settings: settings)
        let point = CGPoint(x: -400, y: 120)
        let bounds = motion.bounds
        let dragged = count - 2
        motion.drag(dragged, to: point)
        try await Task.sleep(for: .milliseconds(50))
        #expect(motion.centers[dragged] == point)
        #expect(motion.bounds == bounds)
        motion.release()
        #expect(motion.isRunning)
        settings.visible = false
        motion.configure(scene: large, settings: settings)
        #expect(!motion.isRunning)
        settings.visible = true
        motion.configure(scene: large, settings: settings)
        // This is an isolated note. A Global drag of it never restarts
        // the simulation of unrelated files, whatever the graph size.
        #expect(!motion.isRunning)
        #expect(motion.centers[dragged] == point)
        #expect(motion.bounds == bounds)
        settings.animate = false
        settings.forces.distance = 1.2
        motion.configure(scene: small, settings: settings)
        motion.startLayout()
        motion.drag(1, to: point)
        motion.release()
        motion.fit()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!motion.isRunning)
        #expect(motion.centers.count == 3)
        #expect(motion.centers[1] == point)
        #expect(motion.centers[0] == small.centers[0])
        #expect(motion.bounds.contains(point))
        settings.visible = false
        motion.configure(scene: small, settings: settings)
        settings.visible = true
        motion.configure(scene: small, settings: settings)
        #expect(!motion.isRunning)
    }
}
