@testable import FolioWeft
@testable import FolioWeftCore
import Foundation
import Testing

struct GraphProjectionTests {
    private let note = VaultPath("Talk.md")!
    private let source = VaultPath("Study.pdf")!

    private func scene() -> GraphScene {
        let nodes = [note, source].map { path in
            IndexedNode(path: path, kind: path == source ? .source : .note, title: path.name, body: "",
                        documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                        isTextCapture: false, capturedWith: nil, source: nil, page: nil)
        }
        let citations = [1, 2].map {
            IndexedEdge(from: note, to: source, kind: .citation, origin: .markdown, page: $0, fragment: nil)
        }
        let loop = IndexedEdge(from: note, to: note, kind: .ordinary, origin: .markdown, page: nil, fragment: nil)
        return GraphScene(graph: IndexedGraph(nodes: nodes, edges: citations + [loop]), anchor: note)
    }

    @Test
    func crossingCitationsRequireTheBadgeForAmbiguousPages() throws {
        let edges = scene().links.filter { $0.index.kind == .citation }
        func crossing(_ index: Int, rising: Bool) -> GraphScene.Link {
            let start = CGPoint(x: 0, y: rising ? 0 : 100)
            let end = CGPoint(x: 100, y: rising ? 100 : 0)
            return GraphScene.Link(id: index, index: edges[index].index, start: start,
                                   firstControl: start, secondControl: end, end: end)
        }
        let first = crossing(0, rising: true)
        let second = crossing(1, rising: false)
        let center = CGPoint(x: 50, y: 50)
        #expect(GraphScene.Link.citation(at: center, among: [first, second]) == nil)
        #expect(GraphScene.Link.citation(at: center, among: [second, first]) == nil)
        #expect(GraphScene.Link.citation(at: center, among: [first, crossing(0, rising: false)])?.index.page == 1)
        #expect(GraphScene.Link.citation(at: CGPoint(x: 90, y: 10), among: [first, second])?.index.page == 2)
        #expect(GraphScene.Link.citation(at: CGPoint(x: 50, y: 0), among: [first, second]) == nil)
    }

    @Test
    func findCentersTheRequestedNodeEvenAfterZoomAndPan() {
        let bounds = CGRect(x: -700, y: -300, width: 5400, height: 1900)
        let size = CGSize(width: 720, height: 540)
        var camera = GraphCamera(offset: CGSize(width: 97, height: -300), zoom: 2)
        let target = CGPoint(x: 3010, y: -170)
        let old = GraphViewport(size: size, bounds: bounds, zoom: camera.zoom, offset: camera.offset)
        camera.center(on: target, in: old, maximum: 4)
        #expect(camera.zoom == 4)
        let view = GraphViewport(size: size, bounds: bounds, zoom: camera.zoom, offset: camera.offset)
        #expect(abs(view.point(target).x - 360) < 0.001)
        #expect(abs(view.point(target).y - 270) < 0.001)

        let narrow = GraphViewport(size: CGSize(width: 432, height: 390), bounds: bounds,
                                   zoom: camera.zoom, offset: camera.offset)
        let oldOffset = view.centering(target, at: view.scale)
        let nextOffset = narrow.centering(target, at: narrow.scale)
        camera.followMatch(from: oldOffset, to: nextOffset)
        #expect(camera.offset == nextOffset)
        camera.offset.width += 32
        camera.followMatch(from: nextOffset, to: oldOffset)
        #expect(camera.offset.width == nextOffset.width + 32)
    }

    @Test
    func sourceBoundaryFollowsTheRoundedTipAndFlatSide() {
        let tip = GraphNodeKind.source.boundaryRadius(diameter: 100, direction: CGPoint(x: -1, y: 0))
        let diagonal = CGFloat(2).squareRoot()
        let flat = GraphNodeKind.source.boundaryRadius(diameter: 100,
                                                       direction: CGPoint(x: 1 / diagonal, y: -1 / diagonal))
        let corner = CGFloat(83) * 0.18
        #expect(abs(tip - ((41.5 - corner) * diagonal + corner)) < 0.001)
        #expect(abs(flat - 41.5) < 0.001)
    }

    @Test(arguments: [CGFloat(0.2), 1, 6], [CGFloat(0.5), 2])
    func parallelCitationsMeetTheSizedGlyphs(zoom: CGFloat, nodeSize: CGFloat) throws {
        let scene = scene()
        let viewport = GraphViewport(size: CGSize(width: 940, height: 720), bounds: scene.bounds,
                                     zoom: zoom, offset: CGSize(width: -62, height: 43))
        let from = try #require(scene.positionedNode(at: note))
        let to = try #require(scene.positionedNode(at: source))
        let origin = viewport.point(from.center), target = viewport.point(to.center)
        let noteRadius = max(4, from.diameter * min(2, viewport.scale)) * nodeSize / 2
        let side = max(4, to.diameter * min(2, viewport.scale)) * nodeSize * 0.83
        let citations = scene.links.filter { $0.index.kind == .citation }
        let projected = citations.map { $0.projected(in: viewport, scene: scene, nodeSize: nodeSize) }
        for (link, curve) in zip(citations, projected) {
            #expect(link.id == curve.id && link.index == curve.index)
            #expect(curve.firstControl == viewport.point(link.firstControl))
            #expect(curve.secondControl == viewport.point(link.secondControl))
            let startRadius = hypot(curve.start.x - origin.x, curve.start.y - origin.y)
            #expect(abs(startRadius - noteRadius - 2.5) < 0.001)

            // Step from the arrow tip toward the center, then undo the PDF's 45° rotation.
            let dx = curve.end.x - target.x, dy = curve.end.y - target.y
            let factor = (1 - 2.5 / hypot(dx, dy)) / CGFloat(2).squareRoot()
            let x = abs(dx + dy) * factor, y = abs(dx - dy) * factor
            let corner = side * 0.18
            let inner = side / 2 - corner
            let distance = hypot(max(0, x - inner), max(0, y - inner))
            #expect(abs(distance - corner) < 0.001)
        }
        #expect(projected.first?.point(at: 0.5) != projected.last?.point(at: 0.5))
    }

    @Test
    func overlappingMarkersHideReversedArrowsButKeepSelfLinks() throws {
        let scene = scene()
        let viewport = GraphViewport(size: CGSize(width: 60, height: 40), bounds: scene.bounds,
                                     zoom: GraphCamera.minimumZoom, offset: .zero)
        let citation = try #require(scene.links.first { $0.index.kind == .citation })
        let short = citation.projected(in: viewport, scene: scene, nodeSize: 2)
        #expect(short.end == short.secondControl)
        #expect(short.start == viewport.point(citation.point(at: 0.5)))

        let loop = try #require(scene.links.first { $0.index.from == $0.index.to })
        let curve = loop.projected(in: viewport, scene: scene, nodeSize: 2)
        #expect(curve.start != curve.end)
        #expect(curve.point(at: 0.5).y < min(curve.start.y, curve.end.y))
        #expect(curve.end.y > curve.secondControl.y)
    }
}
